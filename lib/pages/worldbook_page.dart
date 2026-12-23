import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:share_plus/share_plus.dart';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../state/app_state.dart';
import '../models/scene.dart';
import '../models/world_book.dart';
import '../utils/text_cleaner.dart';
import '../utils/name_map.dart';
import '../utils/v469_style.dart';
import '../widgets/api_config_panel.dart';
import '../widgets/v_scroll_bar.dart'; // v771
import '../services/adapt_ledger.dart';
import '../services/file_picker_service.dart';
import '../utils/encoding_detector.dart';
import '../widgets/v119_ui.dart';
import '../widgets/arc_parts_view.dart';
import '../widgets/content_font.dart';

/// 世界书页 — 照抄v468 worldbook-card
/// 浏览侧：条目预览（可编辑/删除）+ 导出（JSON/MD/SillyTavern）
class WorldBookPage extends StatefulWidget {
  const WorldBookPage({super.key});

  @override
  State<WorldBookPage> createState() => _WorldBookPageState();
}

class _WorldBookPageState extends State<WorldBookPage>
    with AutomaticKeepAliveClientMixin {
  final ScrollController _wbListCtl =
      ScrollController(); // v771：世界书列表垂直滚动条
  // 折叠置顶：tile的GlobalKey注册表（展开时头部自动滚到可视区顶，便于随时折叠）
  final Map<String, GlobalKey> _tileKeys = {};
  GlobalKey _tileKey(String id) => _tileKeys.putIfAbsent(id, () => GlobalKey());
  void _scrollTileToTop(String id) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final ctx = _tileKeys[id]?.currentContext;
      if (ctx != null) {
        Scrollable.ensureVisible(
          ctx,
          alignment: 0.0,
          duration: const Duration(milliseconds: 250),
        );
      }
    });
  }

  // 按场景/弧线折叠分组（纯显示层，不影响ST导出——导出走entries原数据）
  // 持久化到ui_state（重启恢复浏览状态）
  Set<String> _collapsedGroups = {};
  // 条目内容按场景折叠分镜明细（默认折叠，点击展开；纯显示层，ST导出走content原文零影响）
  Set<String> _expandedScenes = {};
  // v1869：场景卡开态（默认折叠，点开=概述+分镜；持久化ui_state）
  Set<String> _wbSceneOpen = {};
  bool _restoredUi = false;
  // v1045：浏览位置持久化（防抖落盘+启动恢复，无记录默认跳最新=列表底部）
  Timer? _wbScrollTimer;

  @override
  // v288：生成内容字号（本页独立，0.8~1.6）
  double _fontScale = 1.0;

  void initState() {
    super.initState();
    ContentFont.load('wb').then((v) {
      if (mounted) setState(() => _fontScale = v);
    });
    _restoreUiState();
    _wbListCtl.addListener(_scheduleWbScrollSave);
    WidgetsBinding.instance.addPostFrameCallback(
        (_) => _restoreWbScroll(retries: 8)); // v1133：4次1.6s不够大书挂载，对齐v1073放宽到8次
  }

  /// v1045：滚动位置防抖落盘（书级flag文件）
  void _scheduleWbScrollSave() {
    _wbScrollTimer?.cancel();
    _wbScrollTimer = Timer(const Duration(milliseconds: 600), () {
      final st = AppState.instance;
      if (!_wbListCtl.hasClients) return;
      st.storage.writeFile('${st.storage.bookPath}wb_list_off.flag',
          _wbListCtl.offset.toStringAsFixed(1));
    });
  }

  /// v1045：启动恢复浏览位置+默认展开最新弧线
  void _restoreWbScroll({required int retries}) {
    final st = AppState.instance;
    // 默认展开最新弧线：最新弧线组从折叠集移除（展开状态本就持久化，这里只保证最新弧线不折叠）
    var maxAk = 0;
    st.worldBook?.entries.forEach((k, e) {
      final n = int.tryParse(e.arcKey ?? '') ?? 0;
      if (n > maxAk) maxAk = n;
    });
    if (maxAk > 0 && _collapsedGroups.remove('arc_$maxAk')) {
      _saveUiState();
    }
    if (!_wbListCtl.hasClients) {
      if (retries > 0) {
        Future.delayed(const Duration(milliseconds: 400),
            () => _restoreWbScroll(retries: retries - 1));
      }
      return;
    }
    final v = double.tryParse(st.storage
            .readFile('${st.storage.bookPath}wb_list_off.flag') ??
        '');
    if (v == null) {
      // 无记录（从没滚过）——默认跳最新（列表底部）
      if (_wbListCtl.position.maxScrollExtent > 1) {
        _wbListCtl.jumpTo(_wbListCtl.position.maxScrollExtent);
      }
      return;
    }
    final target = v.clamp(0.0, _wbListCtl.position.maxScrollExtent);
    if ((_wbListCtl.offset - target).abs() > 1) _wbListCtl.jumpTo(target);
  }

  void _restoreUiState() {
    try {
      final saved = AppState.instance.uiGet('worldbook', 'uiFold');
      if (saved is Map) {
        final cg = saved['collapsedGroups'];
        if (cg is List) {
          _collapsedGroups = cg.map((e) => e.toString()).toSet();
        }
        final es = saved['expandedScenes'];
        if (es is List) {
          _expandedScenes = es.map((e) => e.toString()).toSet();
        }
        final so = saved['wbSceneOpen'];
        if (so is List) {
          _wbSceneOpen = so.map((e) => e.toString()).toSet();
        }
      }
      _restoredUi = true;
    } catch (_) {
      _restoredUi = true;
    }
  }

  void _saveUiState() {
    if (!_restoredUi) return;
    AppState.instance.uiSet('worldbook', 'uiFold', {
      'collapsedGroups': _collapsedGroups.toList(),
      'expandedScenes': _expandedScenes.toList(),
      'wbSceneOpen': _wbSceneOpen.toList(),
    });
  }

  // 就地编辑状态（替代弹窗）：_editingUid为null=浏览态，非null=该条目进入编辑
  String? _editingUid;
  bool _mapPreview = false; // v702：浏览层换名预览（纯显示层套映射表，数据/ST导出仍原文）
  final _editContentCtrl = TextEditingController();
  final _editCommentCtrl = TextEditingController();
  final _editKeyCtrl = TextEditingController();

  @override
  bool get wantKeepAlive => true; // 页面滑出PageView时保持State：生成任务不中断/表单不清空

  @override
  void dispose() {
    // v1068：销毁前立即落盘（防抖窗口内切书/回收=丢最后位置）
    if (_wbListCtl.hasClients) {
      AppState.instance.storage.writeFile(
        '${AppState.instance.storage.bookPath}wb_list_off.flag',
        _wbListCtl.offset.toStringAsFixed(0),
      );
    }
    _wbScrollTimer?.cancel(); // v1045
    _wbListCtl.dispose();
    _editContentCtrl.dispose();
    _editCommentCtrl.dispose();
    _editKeyCtrl.dispose();
    super.dispose();
  }

  /// 进入就地编辑模式（替代弹窗_editEntry）
  void _startEdit(WBEntry entry) {
    _editContentCtrl.text = entry.content;
    _editCommentCtrl.text = entry.comment;
    _editKeyCtrl.text = entry.key;
    setState(() => _editingUid = entry.uid);
  }

  /// 保存编辑
  void _saveEdit(AppState state, WBEntry entry) {
    entry.content = TextCleaner.stripDecorativeEmoji(_editContentCtrl.text);
    entry.comment = _editCommentCtrl.text.trim();
    entry.key = _editKeyCtrl.text.trim();
    state.saveWorldBook();
    state.refresh();
    setState(() => _editingUid = null);
  }

  /// 取消编辑
  void _cancelEdit() {
    setState(() => _editingUid = null);
  }

  /// v630b：添加自定义条目（从改编页撤回世界书页——本页本来就是条目管理入口）
  void _addCustomEntry(AppState state) {
    final uid = 'custom_${DateTime.now().millisecondsSinceEpoch}';
    state.worldBook!.entries[uid] = WBEntry(
      uid: uid,
      key: '自定义条目',
      comment: '自定义条目',
      content: '',
      constant: false,
      selective: false,
      disable: false,
      order: 9,
    );
    state.saveWorldBook();
    state.refresh();
    // 建完直接进就地编辑，省一次点击
    final entry = state.worldBook!.entries[uid]!;
    _startEdit(entry);
    setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    super.build(context); // AutomaticKeepAlive必须
    final state = context.watch<AppState>();
    // v1294：故事圣经屏蔽——列表不显示story_bible条目（数据保留，导出不受影响）
    final entries = state.worldBook?.entries.values.where((e) => e.uid != 'story_bible').toList() ?? [];

    return Scaffold(
      body: SafeArea(
        bottom: false,
        child: Column(
          children: [
            // 顶行：清空+导出+⚙
            Padding(
              padding: const EdgeInsets.fromLTRB(8, 4, 8, 2),
              // v1553：Align左对齐（顶层Column默认center会居中Wrap）
              child: Align(
                alignment: Alignment.centerLeft,
                child: Wrap(
                spacing: 4,
                runSpacing: 6,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  MiniButton(
                    label: '换名预览',
                    primary: _mapPreview,
                    onTap: () => setState(() => _mapPreview = !_mapPreview),
                  ),
                  MiniButton(
                    label: '清空',
                    danger: true,
                    onTap: () {
                      showDialog(
                        context: context,
                        builder: (ctx) => AlertDialog(
                          title: const Text('清空世界书'),
                          content: const Text('确定删除所有条目？'),
                          actions: [
                            TextButton(
                              onPressed: () => Navigator.pop(ctx),
                              child: const Text('取消'),
                            ),
                            TextButton(
                              style: TextButton.styleFrom(
                                foregroundColor: Colors.red,
                              ),
                              onPressed: () {
                                state.worldBook?.entries.clear();
                                state.worldBook?.arcStatus.clear();
                                // v628b：圣经字段同步清空——否则adaptBible残留会让下次生成误走回流分支，原著圣经永不触发
                                state.worldBook?.adaptBible = '';
                                state.worldBook?.originalBible = '';
                                state.saveWorldBook();
                                state.refresh();
                                Navigator.pop(ctx);
                              },
                              child: const Text('清空'),
                            ),
                          ],
                        ),
                      );
                    },
                  ),
                  MiniButton(
                    label: '添加条目',
                    onTap: () => _addCustomEntry(state),
                  ),
                  MiniButton(
                    label: '导入',
                    onTap: () => _importWorldBook(state),
                  ),
                  MiniButton(
                    label: '导出',
                    onTap: () => _exportSillyTavern(state),
                  ),
                  // v1771：改编账本（改编/续写后世界的实体状态+未回收伏笔）
                  MiniButton(
                    label: '📒改编账本',
                    onTap: () => showAdaptLedger(context, state),
                  ),
                                    // v288：生成内容字号（本页独立）
                  ContentFontButtons(
                    pageKey: 'wb',
                    scale: _fontScale,
                    onChanged: (v) {
                      setState(() => _fontScale = v);
                      ContentFont.save('wb', v);
                    },
                  ),
const SizedBox(width: 8), // Wrap内Spacer失效，用定宽占位
                ],
                ),
              ),
            ),
            // 条目列表
            Expanded(
              child: ContentFont.area(context, scale: _fontScale, child: entries.isEmpty
                  ? Center(
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          Icon(
                            Icons.menu_book,
                            size: 64,
                            color: Colors.grey[400],
                          ),
                          const SizedBox(height: 16),
                          const Text(
                            '暂无世界书条目',
                            style: TextStyle(color: Colors.grey),
                          ),
                          const SizedBox(height: 8),
                          Text(
                            '请到「改编」页生成世界书条目。',
                            textAlign: TextAlign.center,
                            style: TextStyle(
                              color: Colors.grey[500],
                              fontSize: 13,
                              height: 1.6,
                            ),
                          ),
                        ],
                      ),
                    )
                  : Builder(
                      builder: (ctx) {
                        // 只分组一次，builder复用（每行重复分组是O(n²)）
                        final items = _groupedItems(state, entries);
                        return Stack(
                          children: [
                            ListView.builder(
                              // 底部留白=底部导航(80)+终端胶囊(40)+安全区——
                              // v225：120→200（用户反馈仍被遮挡）
                              // v239：160→240（用户反馈展开长条目后底部内容
                              // 仍被底部导航+终端胶囊叠加遮挡，宁多勿遮）
                              controller: _wbListCtl,
                              padding: EdgeInsets.only(
                                bottom:
                                    240 + MediaQuery.of(context).padding.bottom,
                              ),
                              itemCount: items.length,
                              itemBuilder: (c, i) => items[i],
                            ),
                            Positioned(
                              right: 0,
                              top: 0,
                              bottom: 0,
                              child: VScrollBar(_wbListCtl),
                            ),
                          ],
                        );
                      },
                    ),
            )),
          ],
        ),
      ),
    );
  }

  /// v1869：弧线条目炸开——概述卡+场景卡列表+零件卡（TA 20:06：对齐分镜页
  /// 结构）。纯显示层：条目content/ST导出走entries原数据不受影响；
  /// 编辑态/无场景块条目回退_buildEntryCard整条卡
  List<Widget> _arcExploded(AppState state, WBEntry e, String akStr) {
    if (_editingUid == e.uid) return [_buildEntryCard(state, e)];
    final b = _parseEntryBlocks(e);
    final scenes = b['scenes'] as List<Map<String, dynamic>>;
    // v1878b：无场景块不再回退整条卡——仍炸开成概述卡+零件卡（只是没有
    // 场景卡层），与有场景块的条目观感统一（TA 09:33平板实测平铺难读）
    final out = <Widget>[];
    // 概述卡（头部=弧线概述，编辑入口）
    final hw = _headWidget(b, stripLabel: true);
    out.add(
      Container(
        margin: const EdgeInsets.only(left: 12, right: 8, bottom: 6, top: 6),
        padding: const EdgeInsets.all(8),
        decoration: BoxDecoration(
          color: V469Style.surface,
          borderRadius: BorderRadius.circular(8),
          border: Border.all(
            color: const Color(0xFFB45309).withOpacity(0.35),
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Text(
                  '📝 弧线概述',
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w700,
                    color: Color(0xFFB45309),
                  ),
                ),
                const Spacer(),
                // v1918：删除放左编辑放右（远离角落误触）+图标再加大间距拉开
                GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: () async {
                    final ok = await showDialog<bool>(
                      context: context,
                      builder: (dctx) => AlertDialog(
                        title: const Text('删除该条目？'),
                        content: Text(e.comment,
                            style: const TextStyle(fontSize: 12)),
                        actions: [
                          TextButton(
                            onPressed: () => Navigator.pop(dctx, false),
                            child: const Text('取消'),
                          ),
                          TextButton(
                            onPressed: () => Navigator.pop(dctx, true),
                            child: const Text('删除',
                                style: TextStyle(color: Colors.red)),
                          ),
                        ],
                      ),
                    );
                    if (ok != true) return;
                    state.worldBook!.entries.remove(e.uid);
                    if (e.uid == 'story_bible') {
                      state.worldBook!.adaptBible = '';
                    }
                    if (e.uid == 'original_bible') {
                      state.worldBook!.originalBible = '';
                    }
                    state.saveWorldBook();
                    state.refresh();
                  },
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 9,
                      vertical: 6,
                    ),
                    child: Icon(
                      Icons.delete_outline,
                      size: 23,
                      color: Colors.red.withOpacity(0.75),
                    ),
                  ),
                ),
                // v1881c：炸开路径补删除入口——v1869炸开渲染替换了原
                // ExpansionTile条目卡（编辑/删除按钮行没了，TA 12:24
                // 实测找不到删除）
                const SizedBox(width: 18),
                GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: () => _startEdit(e),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 9,
                      vertical: 6,
                    ),
                    child: Icon(
                      Icons.edit,
                      size: 23,
                      color: V469Style.textSec,
                    ),
                  ),
                ),
              ],
            ),
            if (hw != null) hw,
          ],
        ),
      ),
    );
    // 场景卡列表
    for (var si = 0; si < scenes.length; si++) {
      out.add(_wbSceneCard(state, e, b, si, scenes[si], akStr));
    }
    // 零件卡（尾部：世界观/人设/伏笔账本；orig条目走ArcParts同分镜页）
    final tw = _tailWidgets(b);
    if (tw.isNotEmpty) {
      out.add(
        Container(
          margin: const EdgeInsets.only(left: 12, right: 8, bottom: 6),
          padding: const EdgeInsets.all(8),
          decoration: BoxDecoration(
            color: V469Style.surface,
            borderRadius: BorderRadius.circular(8),
            border: Border.all(
              color: const Color(0xFFB45309).withOpacity(0.35),
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                '🧩 弧线零件',
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w700,
                  color: Color(0xFFB45309),
                ),
              ),
              ...tw,
            ],
          ),
        ),
      );
    }
    return out;
  }

  /// v1869：场景卡（分镜页_buildSceneCard同款视觉：▸/▾+场景N徽章+名称+
  /// 章节范围；点开=场景概述常显+分镜折叠明细）。折叠态持久化ui_state
  Widget _wbSceneCard(
    AppState state,
    WBEntry e,
    Map<String, dynamic> b,
    int si,
    Map sc,
    String akStr,
  ) {
    // 场景头文本："场景N：名称"
    final hdr = (sc['header'] as String)
        .replaceFirst('【', '')
        .replaceFirst(RegExp(r'】$'), '');
    final hm = RegExp(r'场[景面]?\s*(\d+)\s*[：:】\]]\s*(.*)$').firstMatch(hdr);
    var name = (hm?.group(2) ?? '').trim();
    var chapterRange = '';
    // v1915：剥离标题尾部（第X章/第X-Y章）——改编框架标题行自带章节
    // 括注，与下方arcScenes落章范围重复（（第1章）（第1章）双括注）
    final chM = RegExp(
      '[（(]第[0-9一二三四五六七八九十百千\\-—~、]+章[）)]\\s*\$',
    ).firstMatch(name);
    if (chM != null && chM.end >= name.length - 1) {
      chapterRange = name.substring(chM.start + 1, chM.end - 1);
      name = name.substring(0, chM.start).trim();
    }
    final scenes = state.arcScenes[akStr] ?? [];
    if (si < scenes.length) {
      if (name.isEmpty) name = scenes[si].name;
      chapterRange = scenes[si].chapterRange;
    }
    if (name.isEmpty) name = '场景${si + 1}';
    // v1916：拍类账目标注——框架拍类行优先（改编可调整），缺省继承
    // 原著场景arcBeatClass；与原著不同=改编调了节奏，用青蓝变色提示
    final origCls = si < scenes.length ? scenes[si].arcBeatClass : '';
    final frameCls = (sc['beat'] as String? ?? '').trim();
    final beatCls = frameCls.isNotEmpty ? frameCls : origCls;
    final beatChanged =
        frameCls.isNotEmpty &&
        origCls.isNotEmpty &&
        frameCls.replaceAll(RegExp(r'\s+'), '') !=
            origCls.replaceAll(RegExp(r'\s+'), '');
    final sKey = '${b['entryId']}\|$si';
    final cardKey = 'wbSc_${e.uid}_$si';
    // v1869：默认折叠（分镜页同款），点开持久化
    final open = _wbSceneOpen.contains(cardKey);
    return Padding(
      padding: const EdgeInsets.only(left: 12),
      child: Container(
        margin: const EdgeInsets.only(right: 8, bottom: 12, top: 4),
        padding: const EdgeInsets.all(8),
        decoration: BoxDecoration(
          color: V469Style.surface,
          borderRadius: BorderRadius.circular(8),
          border: Border.all(
            color: const Color(0xFFB45309).withOpacity(0.35),
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: () => setState(() {
                if (_wbSceneOpen.contains(cardKey)) {
                  _wbSceneOpen.remove(cardKey);
                } else {
                  _wbSceneOpen.add(cardKey);
                }
                _saveUiState();
              }),
              child: Row(
                children: [
                  Text(
                    open ? '▾' : '▸',
                    style: const TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w700,
                      color: Color(0xFFB45309),
                    ),
                  ),
                  const SizedBox(width: 4),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 7,
                      vertical: 1.5,
                    ),
                    decoration: BoxDecoration(
                      color: V469Style.accent,
                      borderRadius: BorderRadius.circular(11),
                    ),
                    child: Text(
                      '场景${si + 1}',
                      style: const TextStyle(
                        fontSize: 10,
                        fontWeight: FontWeight.w700,
                        color: Colors.white,
                      ),
                    ),
                  ),
                  const SizedBox(width: 7),
                  Expanded(
                    child: Text.rich(
                      TextSpan(
                        children: [
                          TextSpan(
                            text: name,
                            style: TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w600,
                              color: V469Style.textMain,
                            ),
                          ),
                          if (chapterRange.isNotEmpty)
                            TextSpan(
                              text: ' ($chapterRange)',
                              style: TextStyle(
                                fontSize: 11,
                                color: V469Style.textMuted,
                                fontWeight: FontWeight.w400,
                              ),
                            ),
                          // v1916：拍类账目标注——金色=与分镜页一致，
                          // 青蓝=改编调整过的拍类（一眼看出哪个改了）
                          if (beatCls.isNotEmpty)
                            TextSpan(
                              text: '（$beatCls）',
                              style: TextStyle(
                                fontSize: 11,
                                fontWeight: FontWeight.w600,
                                color: beatChanged
                                    ? const Color(0xFF3AA0C9)
                                    : V469Style.accent,
                              ),
                            ),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),
            if (open)
              Padding(
                padding: const EdgeInsets.only(left: 2, top: 4),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: _sceneBodyWidgets(sc, sKey),
                ),
              ),
          ],
        ),
      ),
    );
  }

  /// v1868：两级层级浏览（TA 17:44：像分镜页一样方便——弧线卡展开=该弧线
  /// 的弧线条目+场景卡片列表，点开场景卡=场景条目）。纯显示层，ST导出走
  /// entries原数据。折叠键沿用旧ui_state存量（arc_N/tag），重启恢复兼容
  List<Widget> _groupedItems(AppState state, List<WBEntry> entries) {
    final widgets = <Widget>[];

    // 分桶：sceneTag有值=场景条目（归到tag首段的弧线下）；
    // 否则arcKey有值=弧线级条目；都没有=全局
    final arcEntries = <String, List<WBEntry>>{};
    final sceneGroups = <String, List<WBEntry>>{};
    final globals = <WBEntry>[];
    for (final e in entries) {
      final st = e.sceneTag ?? '';
      final ak = e.arcKey ?? '';
      if (st.isNotEmpty) {
        sceneGroups.putIfAbsent(st, () => []).add(e);
      } else if (ak.isNotEmpty) {
        arcEntries.putIfAbsent(ak, () => []).add(e);
      } else {
        globals.add(e);
      }
    }

    // sceneTag格式"arcKey_sceneIdx"
    int arcOf(String tag) => int.tryParse(tag.split('_').first) ?? 0;
    int idxOf(String tag) =>
        tag.split('_').length > 1 ? int.tryParse(tag.split('_').last) ?? 0 : 0;

    // 弧线集合=有弧线级条目的弧线 ∪ 有场景条目的弧线
    final arcNums = <int>{};
    for (final k in arcEntries.keys) {
      arcNums.add(int.tryParse(k) ?? 0);
    }
    for (final t in sceneGroups.keys) {
      arcNums.add(arcOf(t));
    }
    final sortedArcs = arcNums.toList()..sort();

    for (final ak in sortedArcs) {
      final akStr = '$ak';
      final arcList = arcEntries[akStr] ?? [];
      final scenesOfArc = sceneGroups.keys
          .where((t) => arcOf(t) == ak)
          .toList()
        ..sort((a, b) => idxOf(a).compareTo(idxOf(b)));
      var chapterRange = '';
      final arc = state.completedArcs
          .where((a) => a.number == ak)
          .firstOrNull;
      if (arc != null) chapterRange = arc.chapterRange;
      final sceneEntryCnt = scenesOfArc.fold<int>(
          0, (a, t) => a + (sceneGroups[t]?.length ?? 0));
      // v1869：组头带弧线标题（条目comment=弧线N：标题——炸开后标题
      // 只在这一处显示，不再出现两个弧线1重复）
      var arcTitle = '弧线$ak';
      final firstE = arcList.firstOrNull;
      if (firstE != null && firstE.comment.trim().isNotEmpty) {
        arcTitle = firstE.comment.trim();
      }
      // v1871：展开时蓝色边框包围本弧线全部内容（TA 21:43：多条弧线时
      // 边界一眼可辨）；收起时只渲染组头
      final inArc = <Widget>[
        _groupHeader(
          '📖 $arcTitle',
          chapterRange,
          Colors.blue.shade700,
          'arc_$akStr',
          arcList.length + sceneEntryCnt,
        ),
      ];
      if (!_collapsedGroups.contains('arc_$akStr')) {
        // v1869：弧线级条目炸开——概述卡+场景卡列表+零件卡（分镜页同款结构）
        for (final e in arcList) {
          inArc.addAll(_arcExploded(state, e, akStr));
        }
        // 场景卡片列表（缩进一级示层级）
        for (final tag in scenesOfArc) {
          final list = sceneGroups[tag]!;
          final sceneIdx = idxOf(tag);
          var sceneName = '场景${sceneIdx + 1}';
          var sceneRange = '';
          final scenes = state.arcScenes[akStr] ?? [];
          if (sceneIdx < scenes.length) {
            sceneName = scenes[sceneIdx].name;
            sceneRange = scenes[sceneIdx].chapterRange;
          }
          inArc.add(
            Padding(
              padding: const EdgeInsets.only(left: 14),
              child: _groupHeader(
                '🎬 $sceneName',
                sceneRange,
                Colors.green.shade700,
                tag,
                list.length,
              ),
            ),
          );
          if (_collapsedGroups.contains(tag)) continue;
          for (final e in list) {
            inArc.add(
              Padding(
                padding: const EdgeInsets.only(left: 14),
                child: _buildEntryCard(state, e),
              ),
            );
          }
        }
        inArc.add(const SizedBox(height: 6));
      }
      widgets.add(
        Container(
          margin: const EdgeInsets.only(left: 2, right: 8, top: 4, bottom: 10),
          decoration: BoxDecoration(
            border: Border.all(color: Colors.blue.shade700.withOpacity(0.35)),
            borderRadius: BorderRadius.circular(10),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: inArc,
          ),
        ),
      );
    }

    // 全局（🌐）
    if (globals.isNotEmpty) {
      widgets.add(
        _groupHeader(
          '🌐 全局条目',
          '',
          Colors.grey.shade700,
          '__global',
          globals.length,
        ),
      );
      if (!_collapsedGroups.contains('__global')) {
        for (final e in globals) {
          widgets.add(_buildEntryCard(state, e));
        }
      }
    }

    return widgets;
  }

  /// 条目内容按场景折叠渲染：
  /// 解析content文本按"场景N："行切块，每块=场景头（常显可点击）+分镜明细（可折叠）
  /// 纯显示层——ST导出用entry.content原文，此处仅渲染拆分
  /// v1869：条目内容切块（头块/场景块s/尾块）——原_sceneFoldableContent的
  /// 解析段抽出（弧线炸开成概述卡+场景卡+零件卡后与旧整卡渲染共用，
  /// 防两套解析漂移）
  Map<String, dynamic> _parseEntryBlocks(WBEntry entry) {
    // v1294：直写条目镜像分镜页——零件区直接用ArcParts.build渲染（用户裁决：
    // 一套组件两处复用，不再维护两套解析渲染导致样式漂移）；content文本仍
    // 写入，只留给ST导出
    // v1296b：镜像收回orig_wb_前缀（v1295放宽实证错误：改编条目arcKey也命中
    // 但arcAnalyses存的是原著分析≠改编条目content的改编数据=显示错数据）
    // 改编条目走文本渲染（生成端facts已同步[体系]打头新格式，紫标签命中）
    ArcAnalysis? origAn;
    final ak0 = entry.arcKey ?? '';
    final isOrigEntry = entry.uid.startsWith('orig_wb_');
    if (isOrigEntry && ak0.isNotEmpty) {
      origAn = context.read<AppState>().arcAnalyses[ak0];
    }
    // v702：换名预览开启时显示层套映射表（数据/ST导出仍entry.content原文）
    final displayText = _mapPreview
        ? NameMap.applyMapping(
            entry.content,
            context.read<AppState>().worldBook?.nameMapping ?? '',
          )
        : TextCleaner.decodeLiteralNewlines(
            TextCleaner.repairJsonDimLines(entry.content),
          ); // v703：JSON壳维度行修复 + v725：字面\n解码（存量圣经显示兜底）
    // v1303：换行兜底——AI把多段挤成一坨（【标记】前无换行/概述标签后无换行）
    final fixed = displayText
        .replaceAll(RegExp('([^\\n])【'), '\n【')
        .replaceAllMapped(RegExp('(弧线\\d+概述[：:])(?=[^\\n])'), (m) => '${m[1]}\n');
    final lines = fixed.split('\n');
    // 切块：头块 / 场景块s / 尾块
    final head = <String>[];
    final scenes = <Map<String, dynamic>>[]; // {header, overview, lines:[]}
    final tail = <String>[];
    final sceneRe = RegExp(r'^[^\u4e00-\u9fa5\n]*场[景面]?\s*(\d+)\s*[：:】\]]');
    final overviewRe = RegExp(r'^[^\u4e00-\u9fa5\n]*概[述说][：:]');
    // v938：交手回合段提取常显——v936/v937已落库但解析器不认"编排："行，
    // 落进lines分镜明细折叠区=场景块常显区看不见（用户实测截图实锤）
    // v1077：行识别放宽——原只认"编排："（改编链格式），直写条目的
    // "编排策略——本场景："不匹配→掉进分镜折叠区（用户截图实锤）；同时
    // 兼容存量条目的"场景内分镜编排策略(Choreo)："
    // v1218：新段名"交手回合："（分析层）与"设计："（改编菜单，原"编排："）必须兼容
    final choreoRe = RegExp(
        // v1218：+"设计"（改编菜单行，原"编排"）
        r'^[^\u4e00-\u9fa5\n]*(弧线内场景|场景内分镜)?(交手回合|编排|设计)(策略)?(——本场景)?(\(Choreo\))?[：:]');
    // v1878b：无场景块条目也拆块（TA 09:33裁决）——零件段（世界观/人设
    // /伏笔等）从head分离进tail，炸开渲染=概述卡+零件卡（无场景卡层）。
    // 注意head阶段排除"概述/弧线概述"标记（那是概述卡本体的行，不是零件）
    var headInTail = false;
    for (final raw in lines) {
      final t = raw.trim();
      if (sceneRe.hasMatch(t)) {
        scenes.add({'header': t, 'overviewLines': <String>[], 'choreo': '', 'beat': '', 'lines': <String>[]});
      } else if (scenes.isEmpty) {
        // 场景前的概述/改编说明进head（条目头部常显）
        final isTailMark = _isTailSection(t) &&
            !RegExp(r'^[^\u4e00-\u9fa5\n]*(弧线\d*概述|概[述说])').hasMatch(t);
        if (isTailMark) {
          tail.add(raw);
          headInTail = true;
        } else if (headInTail) {
          tail.add(raw);
        } else {
          head.add(raw);
        }
      } else if (scenes.isNotEmpty) {
        // v1287：概述行+七字段行提取常显（不折进分镜明细）——直写条目场景概述是
        // 七字段多行（【异常】…【内容概述】），旧解析只认概述单行=其余行
        // 全部掉进分镜折叠区（用户实测截图实锤）
        final sceneFieldRe = RegExp(
          // v1695：场景三字段（情节概述）+旧六/九字段名兼容（存量未迁移数据）
          r'^[^\u4e00-\u9fa5\n]*【(命题|虐点|目标|希望|爽点|金句|看点|诉求|场景主题|弧线命题|弧线主题|异常|开场|场景基调|情节概述|事件经过|事件链|目标动机|情节思路|外在期望|深层动机|压力阶梯|隐藏信息|B故事补偿|推进驱动|内容概述)】',
        );
        if (overviewRe.hasMatch(t) && scenes.last['inTail'] != true) {
          (scenes.last['overviewLines'] as List<String>).add(t.trim());
        } else if (sceneFieldRe.hasMatch(t) && scenes.last['inTail'] != true) {
          (scenes.last['overviewLines'] as List<String>).add(t.trim());
        } else if (choreoRe.hasMatch(t) && scenes.last['inTail'] != true) {
          // v938：编排行单独提取常显（场景级表述层核心数据，不折叠）
          scenes.last['choreo'] = t.replaceFirst(choreoRe, '').trim();
        } else if (RegExp(r'^[^一-龥\n]*拍类[：:]').hasMatch(t) &&
            scenes.last['inTail'] != true) {
          // v1916：拍类行提取（框架阶段产物，改编可调整——显示层与
          // 原著arcBeatClass比对变色）
          scenes.last['beat'] = t
              .replaceFirst(RegExp(r'^[^一-龥\n]*拍类[：:]'), '')
              .trim();
        } else if (_isTailSection(t)) {
          tail.add(raw);
          scenes.last['inTail'] = true;
        } else if (scenes.last['inTail'] == true) {
          tail.add(raw);
        } else if (_bareOverviewRe.hasMatch(t)) {
          // v1750（TA截图实锤）：AI漂移写不带冒号的裸"概述"+正文另起多行，此前整段
          // 掉进"分镜/Shots 0条"折叠区——裸概述行开启续行收集，正文并入常显概述区
          (scenes.last['overviewLines'] as List<String>).add('概述：');
          scenes.last['bareOv'] = true;
        } else if (scenes.last['bareOv'] == true && t.isNotEmpty) {
          if (t.startsWith('分镜')) {
            scenes.last['bareOv'] = false;
            scenes.last['lines'].add(raw);
          } else {
            (scenes.last['overviewLines'] as List<String>).add(t);
          }
        } else {
          scenes.last['lines'].add(raw);
        }
      }
    }
    final entryId = identityHashCode(entry).toString();
    return {
      'head': head,
      'scenes': scenes,
      'tail': tail,
      'isOrigEntry': isOrigEntry,
      'origAn': origAn,
      'ak0': ak0,
      'entryId': entryId,
    };
  }

  /// v1869：头块渲染（弧线概述；orig条目从analysis直取同分镜页）
  Widget? _headWidget(Map<String, dynamic> b, {bool stripLabel = false}) {
    // v1869b：炸开路径卡标题已是"弧线概述"——剥掉正文首行的"弧线N概述："前缀
    var head = b['head'] as List<String>;
    if (stripLabel && head.isNotEmpty) {
      head = List<String>.from(head);
      head[0] = head[0].replaceFirst(RegExp(r'^[^\u4e00-\u9fa5\n]*弧线\d+概述[：:]\s*'), '');
      if (head[0].trim().isEmpty) head.removeAt(0);
    }
    if (head.any((l) => l.trim().isNotEmpty)) {
      // v1296：orig条目弧线概述从analysis数据直取（与分镜页同源）——
      // content里的概述是直写时点快照，弧线重拆/重概述后会过期不同步
      Widget headChild;
      if (b['isOrigEntry'] == true && b['origAn'] != null) {
        final detail =
            ((b['origAn'] as ArcAnalysis).metadata?['arc_summary_detailed']?.toString() ?? '')
                .trim();
        final sum = detail.isNotEmpty
            ? detail
            : ((b['origAn'] as ArcAnalysis).arcSummary.trim().isNotEmpty
                ? (b['origAn'] as ArcAnalysis).arcSummary.trim()
                : head.join('\n'));
        final sumTxt = stripLabel
            ? sum.replaceFirst(RegExp(r'^[^\u4e00-\u9fa5\n]*弧线\d+概述[：:]\s*'), '')
            : (sum.startsWith('弧线') ? sum : '弧线${b['ak0']}概述：\n$sum');
        headChild = FieldColoredText(
          text: sumTxt,
          fontSize: 11,
          height: 1.4,
          baseColor: V469Style.textMain,
          variant: 'arc',
        );
      } else {
        headChild = FieldColoredText(
          text: head.join('\n'),
          fontSize: 11,
          height: 1.4,
          baseColor: V469Style.textMain,
          variant: 'arc',
        );
      }
      return SelectionArea(child: headChild);
    }
    return null;
  }

  /// v1869：场景头标题行（旧整卡内嵌渲染用；场景卡列表用_wbSceneCard）
  Widget _sceneHeaderWidget(Map sc) {
      // v946：场景头纯标题展示——折叠键拆出去（放分镜区上方独立行，
      // 用户实测：折叠键跟着场景标题挤在一行=标题长时键和计数显示乱）
    return
        Container(
          margin: const EdgeInsets.only(top: 4),
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
          decoration: BoxDecoration(
            color: V469Style.incompleteBg.withOpacity(0.4),
            borderRadius: BorderRadius.circular(4),
          ),
          child: Text(
            (sc['header'] as String)
                .replaceFirst('【', '')
                .replaceFirst(RegExp(r'】$'), ''),
            style: const TextStyle(
              fontSize: 11.5,
              fontWeight: FontWeight.w700,
              color: Color(0xFF991B1B),
            ),
          ),
        );
  }

  /// v1869：场景块体渲染——概述常显+编排+分镜折叠键+分镜明细
  /// （v1869从旧整卡抽出，_wbSceneCard与旧_sceneFoldableContent共用）
  List<Widget> _sceneBodyWidgets(Map sc, String sKey) {
    final collapsed = !_expandedScenes.contains(sKey);
    // v509b：分镜N后分隔符可选（逐镜组装的"分镜1"独立行无冒号=此前恒0）
    final shotCount = (sc['lines'] as List<String>)
        .where(
          (l) =>
            RegExp(r'^[^\u4e00-\u9fa5\n]*分[镜景](头)?\s*\d+\s*[：:】\]]?')
                    .hasMatch(l.trim()),
        )
        .length;
    final out = <Widget>[];
      // 场景概述（常显，不折叠——对齐分析页：场景头下紧跟概述）
      // v946：标签独立一行+内容换行跟（用户要求：概述改为场景概述）
      final overview = (sc['overviewLines'] as List<String>).join('\n');
      if (overview.isNotEmpty) {
        out.add(
          Padding(
            padding: const EdgeInsets.only(left: 8, top: 2),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  // v1879b：去浅色底块（TA 10:40：白块难看）——反差色文字
                  '📝 场景概述/Summary：',
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w700,
                    color: V469Style.accent,
                  ),
                ),
                FieldColoredText(
                  text: (sc['overviewLines'] as List<String>)
                      .join('\n')
                      .replaceFirst(RegExp(r'^概[述说][：:]\s*'), ''),
                  fontSize: 11,
                  height: 1.4,
                  baseColor: V469Style.textMain,
                  variant: 'scene',
                ),
              ],
            ),
          ),
        );
      }
      // v938/v946：编排段常显+标签独立行内容换行（与概述同格式）
      final choreoTxt = (sc['choreo'] as String?) ?? '';
      if (choreoTxt.isNotEmpty) {
        out.add(
          Padding(
            padding: const EdgeInsets.only(left: 8, top: 2),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  '🎞 场景设计：', // v1758：交手回合废除，此槽现只承接设计段（存量交手回合行兼容渲染）
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w700,
                    color: V469Style.accent,
                  ),
                ),
                Text(
                  choreoTxt,
                  style: TextStyle(
                    fontSize: 11,
                    height: 1.4,
                    color: V469Style.textMain,
                  ),
                ),
              ],
            ),
          ),
        );
      }
      // v946：分镜折叠键独立行（分镜1上方——▶/▾+“分镜 N条”标签，点击切换）
      if ((sc['lines'] as List<String>).isNotEmpty) {
        out.add(
          GestureDetector(
            onTap: () => setState(() {
              collapsed
                  ? _expandedScenes.add(sKey)
                  : _expandedScenes.remove(sKey);
              _saveUiState();
            }),
            child: Container(
              margin: const EdgeInsets.only(top: 3, bottom: 1),
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
              decoration: BoxDecoration(
                color: V469Style.incompleteBg.withOpacity(0.3),
                borderRadius: BorderRadius.circular(4),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    collapsed ? '▶' : '▾',
                    style: const TextStyle(
                      fontSize: 10,
                      color: V469Style.incomplete,
                    ),
                  ),
                  const SizedBox(width: 4),
                  Text(
                    '分镜/Shots $shotCount 条',
                    style: TextStyle(
                      fontSize: 10.5,
                      fontWeight: FontWeight.w700,
                      color: V469Style.textSec,
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      }
      // 分镜明细（展开时）
      if (!collapsed && (sc['lines'] as List<String>).isNotEmpty) {
        out.add(
          Padding(
            padding: const EdgeInsets.only(left: 8, top: 2),
            child: SelectableText.rich(
              TextSpan(
                children: V469Style.contentSpans(
                  wbLineFix((sc['lines'] as List<String>).join('\n')),
                  fontSize: 11,
                ),
              ),
            ),
          ),
        );
      }
    return out;
  }

  /// v1869：尾部渲染（弧线零件：世界观/人设/伏笔账本；orig条目走ArcParts）
  List<Widget> _tailWidgets(Map<String, dynamic> b) {
    final tail = b['tail'] as List<String>;
    final out = <Widget>[];
    // 尾部（弧线总结：世界观设定/人设/矛盾冲突/伏笔等，标记行加粗着色对齐分析页样式）
    if (tail.any((l) => l.trim().isNotEmpty)) {
      final tailWidgets = <Widget>[];
      // 按标记行分段渲染
      final titleRe = RegExp(
        // v1879b：加人物详述/表/一览+允许"本弧线/新增/登场"CJK前缀——
        // "本弧线人物："这类标题此前匹配不到=人设整段漏角色卡（TA 10:40
        // 平板实测：人名无色无卡整段平铺）
        r'^[^\u4e00-\u9fa5\n]*(?:本弧线|新增|登场)?(人物详述|人物表|人物一览|伏笔账本|弧线概述|概述|世界观设定|改编事项|人[物设]|角色|矛盾冲突|冲突|伏笔|弧线功能|不可逆变化|不可逆|情绪曲线|作者脑洞|脑洞)[：:】\]]',
      );
      final iconMap = {
        '弧线概述': '📋',
        '世界观设定': '🌐',
        '改编事项': '✏️',
        '人设': '👤',
        '人物': '👤',
        '角色': '👤',
        '矛盾冲突': '⚔️',
        '冲突': '⚔️',
        '伏笔': '🌱',
        '伏笔账本': '📒',
        '弧线功能': '🧩',
        '不可逆': '💎',
        '情绪曲线': '📈',
        '作者脑洞': '💡',
        '脑洞': '💡',
      };
      String? currentTitle;
      final buf = <String>[];
      // v1879b：每个零件分区单独一个大卡片（TA 10:40：每个弧线零件
      // 都要单独大卡，人设大卡内再按角色分小卡）
      final secW = <Widget>[];
      const sectionBorder = <String, Color>{
        '🌐': Color(0xFF0D9488),
        '👤': Color(0xFF0E7490),
        '⚔️': Color(0xFFB91C1C),
        '🌱': Color(0xFF15803D),
        '📒': Color(0xFFB45309),
        '✏️': Color(0xFFC2410C),
      };
      void flushSection() {
        if (secW.isEmpty) return;
        if (currentTitle == null) {
          tailWidgets.addAll(secW);
        } else {
          final icon = iconMap.entries
              .where((e) => currentTitle!.contains(e.key))
              .map((e) => e.value)
              .firstOrNull ??
              '📌';
          tailWidgets.add(
            Container(
              margin: const EdgeInsets.only(top: 6, bottom: 8),
              padding: const EdgeInsets.all(8),
              decoration: BoxDecoration(
                color: V469Style.surface,
                borderRadius: BorderRadius.circular(8),
                border: Border.all(
                  color: (sectionBorder[icon] ?? const Color(0xFF3B82F6))
                      .withOpacity(0.4),
                ),
              ),
              // ⚠️必须传副本：secW是复用列表，clear()会同步清空已挂进
              // 树的Column（v1879b首版白屏根因）
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: List<Widget>.of(secW),
              ),
            ),
          );
        }
        secW.clear();
      }

      void flush() {
        if (buf.isEmpty) return;
        // v1873：人设/角色段→角色卡渲染（名字+字段着色+边框卡）
        if (currentTitle != null &&
            (currentTitle!.contains('人设') ||
                currentTitle!.contains('角色') ||
                currentTitle!.contains('人物'))) {
          _personaCards(buf, secW);
          buf.clear();
          flushSection();
          return;
        }
        if (currentTitle != null) {
          final icon =
              iconMap.entries
                  .where((e) => currentTitle!.contains(e.key))
                  .map((e) => e.value)
                  .firstOrNull ??
              '📌';
          // v1085：标题样式对齐分镜页_metaTitle（accent色）
          secW.add(
            Padding(
              padding: const EdgeInsets.only(top: 10, bottom: 4),
              child: Text(
                '$icon $currentTitle',
                style: const TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: V469Style.accent,
                  letterSpacing: 0.3,
                ),
              ),
            ),
          );
        }
        // v1085：零件项对齐分镜页_metaItem——"- "行显示"▸ "前缀+textSec，
        // 世界观facts行[系统]标签紫色加粗+功能行缩进灰字（同_buildArcParts）
        final spans = <InlineSpan>[];
        for (final raw in buf) {
          // v1872：人设等处的"｜"竖条=AI字段分隔符（非表格）——显示层拆行
          final t = wbLineFix(raw).trim().replaceAll('｜', '\n');
          if (t.isEmpty) continue;
          final isItem = t.startsWith('- ') || t.startsWith('-');
          final body = isItem ? t.replaceFirst(RegExp(r'^-\s*'), '') : t;
          // v1869b：逐行分行（此前非"- "项不换行连排成一大段——TA截图实锤）
          if (spans.isNotEmpty) spans.add(const TextSpan(text: '\n'));
          final fm = RegExp(r'^\[([^\]]+)\]\s*(.*)$').firstMatch(body);
          // v1872：整条缩在一对方括号里且带键值（伏笔账本行）——键紫粗/
          // 值米白逐对分行，不再整条通体紫色（TA 22:18截图实锤）
          final fmInner = (fm?.group(2) ?? '').trim();
          if (fm != null &&
              fmInner.isEmpty &&
              (fm.group(1)!.contains('：') ||
                  fm.group(1)!.contains(':') ||
                  fm.group(1)!.contains('\n'))) {
            final segs = fm.group(1)!.split('\n');
            for (var gi = 0; gi < segs.length; gi++) {
              final seg = segs[gi].trim();
              if (seg.isEmpty) continue;
              final sm = RegExp(r'^([^：:]{1,12})[：:]\s*(.*)$').firstMatch(seg);
              if (sm != null) {
                spans.add(
                  TextSpan(
                    text: '${sm.group(1)}：',
                    style: const TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w700,
                      color: Color(0xFF8B5CF6),
                    ),
                  ),
                );
                spans.add(
                  TextSpan(
                    text: sm.group(2),
                    style: TextStyle(
                      fontSize: 11.5,
                      color: V469Style.textMain,
                      height: 1.5,
                    ),
                  ),
                );
              } else {
                spans.add(
                  TextSpan(
                    text: seg,
                    style: TextStyle(
                      fontSize: 11.5,
                      color: V469Style.textMain,
                      height: 1.5,
                    ),
                  ),
                );
              }
              if (gi < segs.length - 1) {
                spans.add(const TextSpan(text: '\n'));
              }
            }
          } else if (fm != null) {
            spans.add(
              TextSpan(
                text: '[${fm.group(1)}] ',
                style: const TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w600,
                  color: Color(0xFF8B5CF6),
                ),
              ),
            );
            spans.add(
              TextSpan(
                text: fm.group(2),
                style: TextStyle(
                  fontSize: 11.5,
                  color: V469Style.textSec,
                  height: 1.5,
                ),
              ),
            );
          } else if (!isItem && t.startsWith('功能抽象')) {
            // v1872：功能抽象/Abstract行暗色斜体（TA 22:18：亮度降下来）
            spans.add(
              TextSpan(
                text: t,
                style: TextStyle(
                  fontSize: 10.5,
                  color: V469Style.textSec.withOpacity(0.85),
                  fontStyle: FontStyle.italic,
                  height: 1.5,
                ),
              ),
            );
          } else if (!isItem &&
              (t.startsWith('功能：') || t.startsWith('功能:'))) {
            // v1292：facts功能行灰字缩进（对齐分镜页样式——用户截图需求）
            spans.add(const TextSpan(text: '\n　'));
            spans.add(TextSpan(
              text: t,
              style: TextStyle(
                fontSize: 10.5,
                color: V469Style.textSec,
                height: 1.5,
              ),
            ));
          } else if (isItem &&
              currentTitle != null &&
              (currentTitle.contains('人设') || currentTitle.contains('角色'))) {
            // v1163：人设条目行名字高亮（用户需求：角色名加粗区分）——
            // 名字=行首到首个分隔符，textMain加粗；其余textSec
            final nm = RegExp(r'^([^，,：:]{1,12})[，,：:]\s*(.*)$').firstMatch(body);
            if (nm != null) {
              spans.add(TextSpan(
                text: '▸ ${nm.group(1)}',
                style: TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w700,
                  color: V469Style.textMain,
                ),
              ));
              spans.add(TextSpan(
                text: '，${nm.group(2)}',
                style: TextStyle(
                  fontSize: 11,
                  color: V469Style.textSec,
                  height: 1.5,
                ),
              ));
            } else {
              spans.addAll(
                V469Style.contentSpans('▸ $body', fontSize: 11),
              );
            }
          } else {
            spans.addAll(
              V469Style.contentSpans(isItem ? '▸ $body' : body, fontSize: 11),
            );
          }
        }
        secW.add(
          Padding(
            padding: const EdgeInsets.only(left: 4, top: 2),
            child: SelectableText.rich(TextSpan(children: spans)),
          ),
        );
        buf.clear();
        flushSection();
      }

      for (final l in tail) {
        final m = titleRe.firstMatch(l.trim());
        if (m != null) {
          flush();
          currentTitle = m.group(1);
          // v253：标记行只当标题不进buf——此前标记行既生成标题又留在
          // 内容buf里原样渲染=每个标记双显（标题🧩弧线功能+原文📖弧线
          // 功能两行）。行内式"名称：内容"只把内容部分进buf
          final rest = l.trim().substring(m.end).trim();
          if (rest.isNotEmpty) buf.add(rest);
        } else {
          buf.add(l);
        }
      }
      flush();
      // v1294：orig条目镜像分镜页——零件区用ArcParts.build（数据同源），
      // tail文本解析渲染跳过（content文本只留给ST导出）
      if (b['isOrigEntry'] == true && b['origAn'] != null) {
        out.add(
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: ArcParts.build(b['origAn'] as ArcAnalysis),
            ),
          ),
        );
      } else {
        out.add(
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: tailWidgets,
            ),
          ),
        );
      }
    }
    return out;
  }

  /// v1873：人设段→角色卡列表（TA 23:53：角色名与字段着色+每角色边框卡
  /// 便于阅读）。"｜"竖条=AI字段分隔符拆行；键=值/键：值键着色值常规
  void _personaCards(List<String> buf, List<Widget> out) {
    const keyColor = Color(0xFF0E7490);
    const nameColor = Color(0xFFB45309);
    final keyRe0 = RegExp(r'^[^，,\n=：:]{1,12}[=：:]');
    // v1878b：先归组——①"- "条目行=老格式单行卡（名字与字段串内多行）；
    // ②裸名字行+后续"键：值"行=多行块卡（AI直写人设不带"- "，TA 09:33
    // 平板实测整段漏渲染）；③无名字的键值行=普通文本（如"理想人格：…"）
    final seq = <List<dynamic>>[]; // [body, isItem]
    for (final raw in buf) {
      final line = wbLineFix(raw).trim().replaceAll('｜', '\n');
      if (line.isEmpty) continue;
      final isItem = line.startsWith('- ') || line.startsWith('-');
      final body = isItem ? line.replaceFirst(RegExp(r'^-\s*'), '') : line;
      seq.add([body, isItem]);
    }
    final cards = <List<String>>[];
    final plains = <String>[];
    var cur = <String>[];
    void flushCur() {
      if (cur.isNotEmpty) cards.add(cur);
      cur = <String>[];
    }

    for (var i = 0; i < seq.length; i++) {
      final body = seq[i][0] as String;
      final isItem = seq[i][1] as bool;
      if (isItem) {
        // v1879b：名字卡开着且本行带键=字段行并入当前卡（AI直写人设
        // "名字（定位）"行后跟"- 字段：值"混合格式——TA 10:40平板实测）
        if (cur.isNotEmpty && keyRe0.hasMatch(body.split('\n').first)) {
          cur.add(body);
        } else {
          flushCur();
          cards.add(body.split('\n'));
        }
        continue;
      }
      final hasKey = keyRe0.hasMatch(body.split('\n').first);
      if (hasKey) {
        if (cur.isNotEmpty) {
          cur.add(body);
        } else {
          plains.add(body);
        }
        continue;
      }
      // v1881b：裸名字行一律开新卡——不再要求下一行是裸键值行。
      // TA 11:08实测：AI写人设首角色用裸字段、后续角色换'- '字段行，
      // 旧判定下配角名字全漏成普通文本（只有首角色成卡）
      flushCur();
      cur = <String>[body];
    }
    flushCur();

    // 卡外普通行（段说明等）按普通文本渲染
    for (final pl in plains) {
      out.add(
        Padding(
          padding: const EdgeInsets.only(top: 2),
          child: SelectableText.rich(
            TextSpan(children: V469Style.contentSpans(pl, fontSize: 11)),
          ),
        ),
      );
    }

    for (final lines in cards) {
      // 首段=角色名，其余=字段行
      final nmEnd = lines.first.indexOf(RegExp(r'[：:=，,]'));
      final name =
          nmEnd > 0 ? lines.first.substring(0, nmEnd).trim() : lines.first;
      final restFirst =
          nmEnd > 0 ? lines.first.substring(nmEnd + 1).trim() : '';
      final fieldLines = <String>[
        if (restFirst.isNotEmpty) restFirst,
        ...lines.sublist(1),
      ];
      // v1881c：无字段的裸行渲染回普通文本——人设区"名单+详情"结构
      // （v1770 prompt：第一部分=角色名单每行"名（定位）"）里名单行
      // 不成空卡（v1882裸行一律开卡后名单行会变一排空壳卡）
      if (fieldLines.isEmpty) {
        out.add(
          Padding(
            padding: const EdgeInsets.only(top: 2),
            child: SelectableText.rich(
              TextSpan(
                  children: V469Style.contentSpans(lines.first, fontSize: 11)),
            ),
          ),
        );
        continue;
      }
      final spans = <InlineSpan>[];
      for (final fl in fieldLines) {
        final f = fl.trim();
        if (f.isEmpty) continue;
        if (spans.isNotEmpty) spans.add(const TextSpan(text: '\n'));
        final cursor0 = spans.length;
        // 行内键着色：键=值/键：值（键≤10字不含分隔符）
        final keyRe = RegExp(r'([^，,\n=：:]{1,10})[=：:]');
        var cursor = 0;
        for (final m in keyRe.allMatches(f)) {
          if (m.start > cursor) {
            spans.add(
              TextSpan(
                text: f.substring(cursor, m.start),
                style: TextStyle(
                  fontSize: 11.5,
                  color: V469Style.textSec,
                  height: 1.5,
                ),
              ),
            );
          }
          spans.add(
            TextSpan(
              text: '${m.group(1)}：',
              style: TextStyle(
                fontSize: 11.5,
                fontWeight: FontWeight.w700,
                color: V469Style.brighten(keyColor),
              ),
            ),
          );
          cursor = m.end;
        }
        if (cursor < f.length) {
          spans.add(
            TextSpan(
              text: f.substring(cursor),
              style: TextStyle(
                fontSize: 11.5,
                color: V469Style.textSec,
                height: 1.5,
              ),
            ),
          );
        }
        if (spans.length == cursor0) {
          // 整行没匹配到键——整行普通色
          spans.add(
            TextSpan(
              text: f,
              style: TextStyle(
                fontSize: 11.5,
                color: V469Style.textSec,
                height: 1.5,
              ),
            ),
          );
        }
      }
      out.add(
        Container(
          margin: const EdgeInsets.only(left: 4, top: 4, bottom: 6),
          padding: const EdgeInsets.all(8),
          decoration: BoxDecoration(
            color: V469Style.surface,
            borderRadius: BorderRadius.circular(8),
            border: Border.all(
              color: V469Style.brighten(keyColor).withOpacity(0.4),
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '👤 $name',
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w700,
                  color: V469Style.brighten(nameColor),
                ),
              ),
              if (spans.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: 3),
                  child: SelectableText.rich(TextSpan(children: spans)),
                ),
            ],
          ),
        ),
      );
    }
  }

  /// 条目内容按场景折叠渲染（独立场景条目/全局条目/无场景块条目用；
  /// 弧线级条目已炸开成场景卡列表——_arcExploded）
  Widget _sceneFoldableContent(WBEntry entry) {
    final b = _parseEntryBlocks(entry);
    final scenes = b['scenes'] as List<Map<String, dynamic>>;
    final widgets = <Widget>[];
    final hw = _headWidget(b);
    if (hw != null) widgets.add(hw);
    for (var si = 0; si < scenes.length; si++) {
      widgets.add(_sceneHeaderWidget(scenes[si]));
      widgets.addAll(_sceneBodyWidgets(scenes[si], '${b['entryId']}\|$si'));
    }
    widgets.addAll(_tailWidgets(b));
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: widgets,
    );
  }


  /// 尾部段落标记（场景块结束后的弧线总结：世界观/人设/冲突/伏笔等）
  static final _bareOverviewRe = RegExp(r'^概[述说]\s*[：:]?\s*$'); // v1750

  bool _isTailSection(String t) {
    return RegExp(
      r'^[^\u4e00-\u9fa5\n]*(?:本弧线|新增|登场)?(人物详述|人物表|人物一览|伏笔账本|弧线概述|概述|世界观设定|改编事项|人[物设]|角色|矛盾冲突|冲突|伏笔|弧线功能|不可逆变化|不可逆|情绪曲线|作者脑洞|脑洞)[：:】\]]',
    ).hasMatch(t);
  }

  /// 分组头（可点击折叠/展开组内条目，▶/▾指示+条目数）
  Widget _groupHeader(
    String title,
    String chapterRange,
    Color color,
    String groupKey,
    int count,
  ) {
    final collapsed = _collapsedGroups.contains(groupKey);
    return Container(
      margin: const EdgeInsets.fromLTRB(8, 10, 8, 2),
      decoration: BoxDecoration(
        color: color.withOpacity(0.06),
        borderRadius: BorderRadius.circular(5),
        border: Border(bottom: BorderSide(color: color.withOpacity(0.3))),
      ),
      child: InkWell(
        borderRadius: BorderRadius.circular(5),
        onTap: () => setState(() {
          collapsed
              ? _collapsedGroups.remove(groupKey)
              : _collapsedGroups.add(groupKey);
          _saveUiState();
        }),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
          child: Row(
            children: [
              Text(
                collapsed ? '▶' : '▾',
                style: TextStyle(fontSize: 10, color: color),
              ),
              const SizedBox(width: 4),
              Expanded(
                child: Text(
                  title,
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    color: color,
                  ),
                ),
              ),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
                decoration: BoxDecoration(
                  color: color.withOpacity(0.12),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Text(
                  '$count条',
                  style: TextStyle(fontSize: 10, color: color),
                ),
              ),
              if (chapterRange.isNotEmpty) ...[
                const SizedBox(width: 6),
                Text(
                  '📍 $chapterRange',
                  style: const TextStyle(fontSize: 10, color: Colors.grey),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  /// 条目卡片（可展开查看/就地编辑/删除）
  Widget _buildEntryCard(AppState state, WBEntry entry) {
    final isEditing = _editingUid == entry.uid;
    return Card(
      margin: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
      child: ExpansionTile(
        key: _tileKey('wb_entry_${entry.uid}'),
        // v1917：编辑态默认展开（TA截图实锤：点✏️进入编辑卡还折叠着
        // 很怪异——initiallyExpanded随isEditing走，保存/取消回落折叠）
        initiallyExpanded: isEditing,
        onExpansionChanged: (v) {
          if (v) _scrollTileToTop('wb_entry_${entry.uid}');
        },
        dense: true,
        tilePadding: const EdgeInsets.symmetric(horizontal: 12),
        // v469语义图标：🎬场景条目/📖弧线条目/⭐常驻/🔖普通
        leading: Text(
          entry.beatTag != null && entry.beatTag!.isNotEmpty
              ? '🎬'
              : (entry.arcKey ?? '').isNotEmpty
              ? '📖'
              : (entry.constant ? '⭐' : '🔖'),
          style: const TextStyle(fontSize: 16),
        ),
        // v1915：编辑态头=静态提示（原把名称/触发词TextField塞title/
        // subtitle，浮动标签与输入框挤叠没法看——输入框挪进children）
        title: isEditing
            ? Text(
                '✏️ 编辑中：${entry.comment}',
                style: const TextStyle(fontSize: 13),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              )
            : Text(entry.comment, style: const TextStyle(fontSize: 13)),
        subtitle: isEditing
            ? Text(
                '在下方修改名称 / 触发词 / 内容',
                style: TextStyle(
                  fontSize: 10,
                  color: V469Style.accent,
                ),
              )
            : Text(
                'order:${entry.order}'
                '${entry.arcKey != null && entry.arcKey!.isNotEmpty ? " · 弧线${entry.arcKey}" : ""}'
                '${entry.sceneTag != null ? " · ${entry.sceneTag}" : ""}',
                style: const TextStyle(fontSize: 10),
              ),
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                // v1915：编辑态名称/触发词输入框（从title/subtitle挪入，
                // Outline描边+间距，不再挤叠）
                if (isEditing) ...[
                  TextField(
                    controller: _editCommentCtrl,
                    decoration: const InputDecoration(
                      labelText: '名称',
                      isDense: true,
                      border: OutlineInputBorder(),
                    ),
                    style: const TextStyle(fontSize: 13),
                  ),
                  const SizedBox(height: 8),
                  TextField(
                    controller: _editKeyCtrl,
                    decoration: const InputDecoration(
                      labelText: '触发词（逗号分隔）',
                      isDense: true,
                      border: OutlineInputBorder(),
                    ),
                    style: const TextStyle(fontSize: 11),
                  ),
                  const SizedBox(height: 8),
                ],
                if (!isEditing && entry.key.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 4),
                    child: Text(
                      '触发词: ${entry.key}',
                      style: const TextStyle(fontSize: 10, color: Colors.grey),
                    ),
                  ),
                // 内容区：编辑态=TextField可写；浏览态=整体展开随外层滚动
                // v249：去maxHeight嵌套滚动（0.7屏+内层SingleChildScrollView
                // 嵌套滚动——内层滚到底手势不接力外层，条目尾部内容永远
                // 够不着=用户"上划程度不够下面看不到"的根因；整体展开后
                // 长条目随外层ListView自然滚动）
                Container(
                  width: double.infinity,
                  constraints: const BoxConstraints(maxWidth: 620),
                  padding: const EdgeInsets.all(8),
                  decoration: BoxDecoration(
                    color: V469Style.shotBg,
                    borderRadius: BorderRadius.circular(4),
                    border: Border.all(color: V469Style.shotBorder),
                  ),
                  child: isEditing
                      ? TextField(
                          controller: _editContentCtrl,
                          maxLines: null,
                          minLines: 8,
                          style: const TextStyle(fontSize: 11, height: 1.5),
                          decoration: const InputDecoration.collapsed(
                            hintText: '',
                          ),
                        )
                      : _sceneFoldableContent(entry),
                ),
                // 操作按钮行
                Row(
                  mainAxisAlignment: MainAxisAlignment.end,
                  children: [
                    if (isEditing) ...[
                      TextButton.icon(
                        icon: const Icon(Icons.close, size: 13),
                        // v1917：按钮紧凑化+两键拉开间距（TA 10:43）
                        style: TextButton.styleFrom(
                          visualDensity: VisualDensity.compact,
                          minimumSize: const Size(0, 30),
                          padding: const EdgeInsets.symmetric(horizontal: 8),
                        ),
                        label: const Text('取消', style: TextStyle(fontSize: 11)),
                        onPressed: _cancelEdit,
                      ),
                      const SizedBox(width: 14),
                      FilledButton.icon(
                        icon: const Icon(Icons.check, size: 13),
                        style: FilledButton.styleFrom(
                          visualDensity: VisualDensity.compact,
                          minimumSize: const Size(0, 30),
                          padding: const EdgeInsets.symmetric(horizontal: 8),
                        ),
                        label: const Text('保存', style: TextStyle(fontSize: 11)),
                        onPressed: () => _saveEdit(state, entry),
                      ),
                    ] else ...[
                      // v1918：删除放左编辑放右（防误触删除）+加大+拉开
                      TextButton.icon(
                        icon: const Icon(
                          Icons.delete,
                          size: 17,
                          color: Colors.red,
                        ),
                        label: const Text(
                          '删除',
                          style: TextStyle(fontSize: 13, color: Colors.red),
                        ),
                        onPressed: () {
                          state.worldBook!.entries.remove(entry.uid);
                          // v628b：删圣经条目时同步清字段（条目与字段是两份存储，只删条目会让初始化判断失效）
                          if (entry.uid == 'story_bible') state.worldBook!.adaptBible = '';
                          if (entry.uid == 'original_bible') state.worldBook!.originalBible = '';
                          state.saveWorldBook();
                          state.refresh();
                        },
                      ),
                      const SizedBox(width: 10),
                      TextButton.icon(
                        icon: const Icon(Icons.edit, size: 17),
                        label: const Text('编辑', style: TextStyle(fontSize: 13)),
                        onPressed: () => _startEdit(entry),
                      ),
                    ],
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  // ===== 导出 =====
  /// SillyTavern格式导出（v469 exportWorldBookJSON对齐：
  /// 完整字段集vectorized/addMemo/preventRecursion/delayUntilRecursion/canToggle/canToggleOff/characterUUID/extensions、
  /// selective=constant?false:true、keysecondary数组或null、uid数字重排、文件名worldbook_书名_日期.json）
  /// v1868：世界书导入——兼容酒馆SillyTavern格式（entries为map或list）
  /// 与本APP自导出的JSON同构，WBEntry.fromJson本就容错key数组/数字uid
  Future<void> _importWorldBook(AppState state) async {
    final result = await FilePickerService.pickTextFile();
    if (result == null) return;
    try {
      final bytes = await result.readAsBytes();
      final text = EncodingDetector.decode(bytes);
      final data = jsonDecode(text);
      List<dynamic> list;
      if (data is Map && data['entries'] is Map) {
        list = (data['entries'] as Map).values.toList();
      } else if (data is Map && data['entries'] is List) {
        list = data['entries'] as List;
      } else if (data is List) {
        list = data;
      } else {
        throw const FormatException('未找到entries字段');
      }
      var n = 0;
      final ts = DateTime.now().millisecondsSinceEpoch;
      for (final raw in list) {
        if (raw is! Map) continue;
        final e = WBEntry.fromJson(raw.map((k, v) => MapEntry(k.toString(), v)));
        if (e.content.trim().isEmpty && e.key.trim().isEmpty) continue;
        // uid防撞：导入条目统一换新前缀
        e.uid = 'st_${ts}_$n';
        state.worldBook!.entries[e.uid] = e;
        n++;
      }
      if (n == 0) {
        throw const FormatException('文件里没有有效条目');
      }
      state.saveWorldBook();
      state.refresh();
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('✓ 已导入 $n 条世界书条目')),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('❌ 导入失败：不是有效的世界书JSON（$e）')),
      );
    }
  }

  void _exportSillyTavern(AppState state) {
    final wb = state.worldBook;
    if (wb == null || wb.entries.isEmpty) {
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('暂无条目，请先生成')));
      return;
    }
    final entries = <String, dynamic>{};
    var uid = 0;
    for (final e in wb.entries.values) {
      final keys = e.key
          .split(',')
          .map((k) => k.trim())
          .where((k) => k.isNotEmpty)
          .toList();
      final ksec = (e.keySecondary == null || e.keySecondary!.trim().isEmpty)
          ? null
          : e.keySecondary!
                .split(',')
                .map((k) => k.trim())
                .where((k) => k.isNotEmpty)
                .toList();
      entries[uid.toString()] = {
        'uid': uid,
        'key': keys,
        'keysecondary': ksec,
        'comment': e.comment,
        // 导出兜底清洗：剥AI自加装饰emoji（入库已清洗，旧数据兜底）
        'content': TextCleaner.stripDecorativeEmoji(e.content),
        'constant': e.constant,
        'vectorized': false,
        'selective': e.constant ? false : true,
        'selectiveLogic': 0,
        'addMemo': null,
        'order': e.order,
        'position': e.position,
        'disable': e.disable,
        'excludeRecursion': false,
        'preventRecursion': false,
        'delayUntilRecursion': false,
        'probability': 100,
        'useProbability': true,
        'canToggle': true,
        'canToggleOff': true,
        'characterUUID': null,
        'extensions': <String, dynamic>{},
      };
      // v1868：导入时留存的ST专有字段合并回去（extra只有模型不认的键，
      // 直接覆盖导出默认值——进出不丢）
      e.extra.forEach((k, v) => entries[uid.toString()]![k] = v);
      uid++;
    }
    final data = {
      'entries': entries,
      'originalData': null,
      'name': '${state.currentBook}_世界书',
    };
    final now = DateTime.now();
    final date =
        '${now.year}-${now.month.toString().padLeft(2, '0')}-${now.day.toString().padLeft(2, '0')}';
    final filename = 'worldbook_${state.currentBook}_$date.json';
    final path = state.storage.getExportPath(filename);
    state.storage.writeFile(
      path,
      const JsonEncoder.withIndent('  ').convert(data),
    );
    // v385：专属目录模式下Android/data文件管理器进不去——加分享出口+全路径提示
    final file = File('${state.storage.baseDirPath}/$path');
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        duration: const Duration(seconds: 6),
        content: Text(
          '已导出 $uid 条条目\n$path\nSillyTavern：World Info → Import 导入',
        ),
        action: SnackBarAction(
          label: '分享',
          onPressed: () {
            try {
              Share.shareXFiles(
                [XFile(file.path)],
                subject: filename,
                text: 'SillyTavern世界书（World Info → Import 导入）',
              );
            } catch (e) {
              ScaffoldMessenger.of(context).showSnackBar(
                SnackBar(content: Text('分享失败：$e')),
              );
            }
          },
        ),
      ),
    );
  }
}
