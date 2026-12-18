import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'v119_ui.dart';

import '../models/scene.dart';
import '../utils/v469_style.dart';

/// v441：老版场景卡片行（v193分行布局——徽章+名称/概述完整/章范围+操作区）
/// 场景页场景流与弧线页弧线卡片共用，保证视觉一致
/// v1673：概述区默认折叠（用户要求——九字段后概述变长，卡多时占满屏；
/// 点场景名行展开/收起，对齐v1017交手回合折叠模式+v1028精确回位）
class SceneCardItem extends StatefulWidget {
  final Scene scene;
  final int index; // 显示序号（1-based）
  final VoidCallback? onView; // 切片查看
  final VoidCallback? onCutResume; // v462：从此场景剪断重扫
  final VoidCallback? onRegenSummary; // v819：单场景概述重生成（切片重喂，边界/弧线不动）
  final Widget? trailing; // 行1右侧自定义区（默认分镜状态徽章）
  // v1249：scenePurpose参数废除（逐场景目的删，因果链概述承担）——字段保留兼容既有调用签名
  final String scenePurpose;

  const SceneCardItem({
    super.key,
    required this.scene,
    required this.index,
    this.onView,
    this.onCutResume,
    this.onRegenSummary,
    this.trailing,
    this.scenePurpose = '',
  });

  @override
  State<SceneCardItem> createState() => _SceneCardItemState();
}

class _SceneCardItemState extends State<SceneCardItem> {
  // v1673：概述折叠态——默认收起（卡多浏览清爽），点场景名行toggle
  bool _sumOpen = false;
  /// v1798（TA 13:27）：场景卡字段标签缩短显示——【场景主题】【诉求】【场景基调】
  /// 【情节概述】→【主题】【动机】【基调】【情节】；仅卡面显示层，prompt/解析/复制不动
  static String _shortFieldLabels(String s) => s
      .replaceAll('【场景主题】', '【看点】') // v1803：存量场景主题→看点
      .replaceAll('【诉求】', '【动机】')
      .replaceAll('【场景基调】', '【基调】')
      .replaceAll('【情节概述】', '【情节】');

  // v1674：场景主题行提取——收起态卡片直接显示主题内容（弧线卡式副标题）
  String get _themeLine {
    // v1800：捕获止于换行或下一个【——单行摘要时旧式"抓到换行为止"会把
    // 后三字段全抓进折叠副标题（整段橙红跑出来，平板14:09实测实证）
    // v1803：折叠副标题改显【看点】（命题太抽象不带梗），存量回落【场景主题】
    final m = RegExp('【爽点】([^\\n【]*)').firstMatch(widget.scene.summary) ??
        RegExp('【看点】([^\\n【]*)').firstMatch(widget.scene.summary) ??
        RegExp('【场景主题】([^\\n【]*)').firstMatch(widget.scene.summary);
    return (m?.group(1) ?? '').trim();
  }

  // v1847：折叠副标题带字段标签（TA 16:54：前面加一个【爽点】，与字段名对齐一眼可辨）
  String get _subLabel {
    final t = widget.scene.summary;
    if (t.contains('【爽点】')) return '【爽点】';
    if (t.contains('【看点】')) return '【看点】';
    return '【主题】';
  }
  // v1028同款：内容Key+实测高度——收起时"滚动位置-内容高度"精确回位
  final GlobalKey _contentKey = GlobalKey();
  double _contentHeight = 0;

  /// v1028同款：收起——滚动位置精确回退"内容实测高度"，
  /// 视线落回顾本被概述占据的起点（不依赖标题context存活）
  void _collapseSummary() {
    final scrollable = Scrollable.maybeOf(context);
    final pos = scrollable?.position;
    final before = pos?.pixels;
    final removed = _contentHeight;
    setState(() => _sumOpen = false);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (pos == null || before == null) return;
      if (!pos.hasPixels || !pos.hasContentDimensions) return;
      pos.jumpTo((before - removed).clamp(0.0, pos.maxScrollExtent));
    });
  }

  @override
  Widget build(BuildContext context) {

    final scene = widget.scene;
    final index = widget.index;
    final onView = widget.onView;
    final onCutResume = widget.onCutResume;
    final onRegenSummary = widget.onRegenSummary;
    final trailing = widget.trailing;
    final hasShots = scene.shots.isNotEmpty;
    // v1028同款：展开期间逐帧实测内容高度（收起时按此精确回退滚动位置）
    if (_sumOpen) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || !_sumOpen) return;
        final ctx = _contentKey.currentContext;
        if (ctx != null) {
          _contentHeight = ctx.size?.height ?? 0;
        }
      });
    }
    // v1677：整卡点击折叠/展开概述（点卡片空白处也可展开）——卡内子按钮
    // （切片/分镜徽章/重概述/剪断重扫/▲收起）是嵌套GestureDetector子级，
    // 手势竞技场子级优先，互不干扰
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: scene.summary.isEmpty
          ? null
          : () {
              if (_sumOpen) {
                _collapseSummary();
                return;
              }
              setState(() => _sumOpen = true);
            },
      child: Container(
      margin: const EdgeInsets.fromLTRB(12, 6, 12, 0),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: V469Style.surface,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: V469Style.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // 行1：场景徽章+名称（完整换行显示；v1677整卡点击折叠/展开概述）
          Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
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
                  '${index}',
                  style: const TextStyle(
                    fontSize: 10,
                    color: Colors.white,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text.rich(
                  TextSpan(
                    text: scene.name,
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                      color: V469Style.textMain,
                    ),
                    children: [
                      // v1707：场景拍类随标题显示（TA 13:34——弧线卡独立拍子链行废除，
                      // 括号标注在场景标题上即拍子链）
                      if (scene.arcBeatClass.isNotEmpty)
                        TextSpan(
                          text: '（${scene.arcBeatClass}）',
                          style: TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.w600,
                            color: V469Style.accent,
                          ),
                        ),
                    ],
                  ),
                ),
              ),
              // v1673：概述折叠箭头（收起▸/展开▾）
              if (scene.summary.isNotEmpty) ...[
                Text(
                  _sumOpen ? '▲' : '▼',
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w700,
                    color: V469Style.textMuted,
                  ),
                ),
                const SizedBox(width: 2),
              ],
              // v1722：切片/分镜徽章挪底部行（TA 13:09——标题行腾宽给标题+括号一行显示）
              if (trailing != null) ...[
                trailing!,
                const SizedBox(width: 2),
              ],
            ],
          ),
          // 行2：概述（v1673默认折叠——点场景名行展开；v1028 contentKey精确回位）
          if (_sumOpen && scene.summary.isNotEmpty) ...[
            KeyedSubtree(
              key: _contentKey,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
            const SizedBox(height: 5),
            const Text(
              '📋 场景概述',
              style: TextStyle(
                fontSize: 10,
                fontWeight: FontWeight.w700,
                color: Color(0xFF475569),
              ),
            ),
            const SizedBox(height: 2),
            FieldColoredText(
              // v1798（TA 13:27）：卡面字段标签缩短省宽——只改显示，数据/复制/解析仍全名
              text: _shortFieldLabels(scene.summary),
              fontSize: 11.5,
              height: 1.5,
              baseColor: V469Style.textSec,
            ),
            // v1008同款：长内容底部收起键——浏览到尾不用滚回顶部
            GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: _collapseSummary,
              child: Padding(
                padding: const EdgeInsets.only(top: 5),
                child: Text(
                  '▲ 收起',
                  style: TextStyle(
                    fontSize: 10,
                    fontWeight: FontWeight.w700,
                    color: V469Style.textMuted,
                  ),
                ),
              ),
            ),
                ],
              ),
            ),
          // v1249：场景目的展示块废除（逐场景目的删）；v882：逐场景目的标注（分组产出，v1218原"编排"名）
          // v1017：默认折叠——点标题展开+底部收起键（对齐分镜页v1006）
          // v1272：交手回合展示废除（分析已停，存量数据不再显示；回滚=解注释）
          // if (scene.choreo.isNotEmpty) ...[
          //   _ChoreoFoldSection(choreo: scene.choreo),
          // ],
          ],
          // v1674：收起态主题行——卡片上直接可见场景主题内容（弧线卡式副标题，
          // 金棕对齐FieldColoredText场景字段色）；展开态概述里已有【场景主题】不重复
          if (!_sumOpen && _themeLine.isNotEmpty) ...[
            const SizedBox(height: 4),
            Padding(
              padding: const EdgeInsets.only(left: 2),
              child: Text(
                '$_subLabel$_themeLine',
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  // v1823：命题行金棕→深青绿（TA 14:32点名共享单车teal色，
                  // 深一点保白天对比；夜间提亮版不刺眼）
                  color: V469Style.isNight
                      ? const Color(0xFF45C7B6)
                      : const Color(0xFF0D9488),
                ),
              ),
            ),
          ],
          // 行3：章节范围+剪断重扫键
          const SizedBox(height: 6),
          Row(
            children: [
              Text(
                scene.chapterRange,
                style: TextStyle(
                    fontSize: 10, color: V469Style.textMuted),
              ),
              const Spacer(),
              // v1793：复制键（TA 10:50：方便把扫描内容复制出去）——放在切片键左边，
              // 复制「场景N 名称」+概述全文
              GestureDetector(
                onTap: () async {
                  // v1797：index本身就是1-based显示序号（标题行'场景$index'同源）——
                  // 复制键误加1（TA 12:50实测：场景1复制显示"场景2"）
                  final txt = '场景$index ${scene.name}\n${scene.summary.trim()}';
                  await Clipboard.setData(ClipboardData(text: txt));
                  if (context.mounted) {
                    ScaffoldMessenger.of(context).showSnackBar(
                      SnackBar(
                        content: Text('已复制场景$index的名称与概述'),
                        duration: const Duration(seconds: 1),
                      ),
                    );
                  }
                },
                child: Container(
                  padding: const EdgeInsets.symmetric(
                      horizontal: 6, vertical: 2),
                  decoration: BoxDecoration(
                    color: const Color(0xFF2563EB).withOpacity(0.12),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: const Text(
                    '复制',
                    style: TextStyle(
                      fontSize: 9,
                      color: Color(0xFF2563EB),
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 4),
              // v1722：切片胶囊+分镜徽章挪到底部行（标题行腾宽）；分镜数字号9缩小
              if (onView != null)
                GestureDetector(
                  onTap: onView,
                  child: Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                    decoration: BoxDecoration(
                      color: scene.text.isNotEmpty
                          ? V469Style.accent.withOpacity(0.12)
                          : Colors.grey.withOpacity(0.15),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Text(
                      scene.text.isNotEmpty ? '切片' : '切片(无)',
                      style: TextStyle(
                        fontSize: 9,
                        color: scene.text.isNotEmpty
                            ? V469Style.accent
                            : V469Style.textMuted,
                      ),
                    ),
                  ),
                ),
              const SizedBox(width: 4),
              // v1691：分镜徽章点击入口删除（弹层只是分镜内容拷贝，看分镜去分镜页）
              // v1692：纯状态徽章（未拆=灰「未拆」，已拆=绿「N分镜」，均不可点）
              Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 5, vertical: 1.5),
                decoration: BoxDecoration(
                  color: hasShots
                      ? Colors.green.withOpacity(0.12)
                      : Colors.grey.withOpacity(0.15),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Text(
                  hasShots ? '${scene.shots.length}分镜' : '未拆',
                  style: TextStyle(
                    fontSize: 9,
                    color: hasShots ? Colors.green.shade700 : Colors.grey,
                  ),
                ),
              ),
              const SizedBox(width: 4),
              // v1677：重概述按钮废除（用户裁决：没什么用了）——v819单场景概述重生成
              // 回滚=解注释下方块+调用点scene_page传参
              // if (onRegenSummary != null)
              //   GestureDetector(
              //     onTap: onRegenSummary,
              //     child: const Padding(
              //       padding: EdgeInsets.symmetric(horizontal: 5),
              //       child: Text(
              //         '↻ 重概述',
              //         style: TextStyle(
              //           fontSize: 10,
              //           color: Color(0xFF0E7490),
              //         ),
              //       ),
              //     ),
              //   ),
              if (onCutResume != null)
                GestureDetector(
                  onTap: onCutResume,
                  child: const Padding(
                    padding: EdgeInsets.symmetric(horizontal: 5),
                    child: Text(
                      '✂ 剪断重扫',
                      style: TextStyle(
                        fontSize: 10,
                        color: Color(0xFFB45309),
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ],
      ),
      ),
    );
  }
}


/// v1017：场景卡交手回合折叠区——默认折叠，点标题行展开，底部'▲收起'
/// （场景页+弧线页共用，本地内存态；卡多时默认收起=浏览清爽）
class _ChoreoFoldSection extends StatefulWidget {
  final String choreo;
  const _ChoreoFoldSection({required this.choreo});
  @override
  State<_ChoreoFoldSection> createState() => _ChoreoFoldSectionState();
}

class _ChoreoFoldSectionState extends State<_ChoreoFoldSection> {
  bool _open = false;
  // v1020：标题Key——展开后锚定视线
  final GlobalKey _headerKey = GlobalKey();
  // v1028：内容Key+实测高度——收起时用"滚动位置-内容高度"精确回位
  // （ensureVisible方案在长内容下会失效：收起后标题被惰性列表回收，
  //   currentContext==null锚定静默失效——v1020实测没修好的根因）
  final GlobalKey _contentKey = GlobalKey();
  double _contentHeight = 0;
  @override
  Widget build(BuildContext context) {
    final paras = widget.choreo
        .split('\n')
        .map((p) => p.trim())
        .where((p) => p.isNotEmpty)
        .toList();
    // v1028：展开期间逐帧实测内容高度（收起时按此精确回退滚动位置）
    if (_open) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || !_open) return;
        final ctx = _contentKey.currentContext;
        if (ctx != null) {
          _contentHeight = ctx.size?.height ?? 0;
        }
      });
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const SizedBox(height: 5),
        GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () {
            if (_open) {
              _collapse(); // 收起走精确回位（v1028）
              return;
            }
            setState(() => _open = true);
            // v1020：展开——标题就在屏上，直接锚回标题行
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (_headerKey.currentContext != null) {
                Scrollable.ensureVisible(_headerKey.currentContext!,
                    alignment: 0.0,
                    duration: const Duration(milliseconds: 150));
              }
            });
          },
          child: KeyedSubtree(
              key: _headerKey,
              child: Row(
            children: [
              Text(_open ? '▾' : '▸',
                  style: TextStyle(
                    fontSize: 10,
                    fontWeight: FontWeight.w700,
                    color: Colors.brown.shade600,
                  )),
              const SizedBox(width: 4),
              const Expanded(
                child: Text('🎞 交手回合（场景交手回合记录）',
                    style: TextStyle(
                      fontSize: 10,
                      fontWeight: FontWeight.w700,
                      color: Color(0xFFB45309),
                    )),
              ),
            ],
          ),
          ),
        ),
        if (_open) ...[
          KeyedSubtree(
            key: _contentKey,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
          const SizedBox(height: 3),
          for (var i = 0; i < paras.length; i++) ...[
            if (i > 0) const SizedBox(height: 3),
            Text(paras[i],
                style: TextStyle(
                  fontSize: 11,
                  height: 1.4,
                  color: Colors.brown.shade600,
                )),
          ],
          // v1008同款：长内容底部收起键——浏览到尾不用滚回顶部
          GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () => _collapse(),
            child: Padding(
              padding: const EdgeInsets.only(top: 5),
              child: Text('▲ 收起',
                  style: TextStyle(
                    fontSize: 10,
                    fontWeight: FontWeight.w700,
                    color: Colors.brown.shade600,
                  )),
            ),
          ),
              ],
            ),
          ),
        ],
      ],
    );
  }

  /// v1028：收起——滚动位置精确回退"内容实测高度"，
  /// 视线落回顾本被展开内容占据的起点（不依赖标题context存活）
  void _collapse() {
    final scrollable = Scrollable.maybeOf(context);
    final pos = scrollable?.position;
    final before = pos?.pixels;
    final removed = _contentHeight;
    setState(() => _open = false);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (pos == null || before == null) return;
      if (!pos.hasPixels || !pos.hasContentDimensions) return;
      pos.jumpTo((before - removed).clamp(0.0, pos.maxScrollExtent));
    });
  }
}
