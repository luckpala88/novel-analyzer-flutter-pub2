import 'dart:io';
import 'dart:typed_data';
import 'dart:convert';

import 'package:flutter/material.dart';
import '../utils/app_version.dart';
import 'package:provider/provider.dart';
import '../utils/text_cleaner.dart'; // v799
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import 'package:open_filex/open_filex.dart';

import '../state/app_state.dart';
import '../utils/v469_style.dart';
import '../models/chapter.dart';
import '../models/preset.dart';
import '../services/chapter_parser.dart';
import '../services/file_picker_service.dart';
import '../utils/encoding_detector.dart';
import '../widgets/api_config_panel.dart';
import '../widgets/cloud_sync_panel.dart';
import '../widgets/chapter_reader_inline.dart';
import '../widgets/v119_ui.dart';

/// v1359：诊断日志token顶层引用（api_terminal_widget import用）
const String diagTokenRef = _HomePageState.diagToken;


class HomePage extends StatefulWidget {
  const HomePage({super.key});

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage>
    with AutomaticKeepAliveClientMixin {
  @override
  bool get wantKeepAlive => true; // 页面滑出PageView时保持State：生成任务不中断/表单不清空

  // v190：启动静默检查更新，有新版时"检查更新"项亮红标
  int? _latestRemoteBuild;

  @override
  void initState() {
    super.initState();
    // v854：启动引导——公共目录模式缺"所有文件访问"授权时弹引导（卸载重装后必触发）
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted) return;
      await Future.delayed(const Duration(milliseconds: 800));
      if (!mounted) return;
      final st = context.read<AppState>();
      if (!st.storage.needsPublicGrant()) return;
      final go = await showDialog<bool>(
        context: context,
        builder: (d) => AlertDialog(
          title: const Text('需要存储权限'),
          content: const Text(
              '检测到公共目录模式但缺少"所有文件访问"授权\n\n'
              '没有它APP将无法读写书籍数据（卸载重装后常见）\n\n'
              '点"去授权"跳转系统开关页，打开后返回即可。'),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(d, false),
                child: const Text('改用专属目录')),
            FilledButton(
                onPressed: () => Navigator.pop(d, true),
                child: const Text('去授权')),
          ],
        ),
      );
      if (!mounted) return;
      if (go == true) {
        await st.storage.ensurePublicWritable();
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
              content: Text('授权后请回到存储模式重新选择"公共目录"'),
              duration: Duration(seconds: 5)));
        }
      } else {
        final ok = await st.storage.setStorageMode('appprivate');
        AppState.instance.apiLog(ok
            ? '已切换到专属目录（无需权限；卸载APP会清除此目录数据）'
            : '切换失败');
      }
    });

    _silentCheckUpdate();
  }

  /// 启动静默检查（无弹窗，仅点亮红标）
  /// 启动静默检查（无弹窗，仅点亮红标；v302双仓库取最高版本）
  Future<void> _silentCheckUpdate() async {
    final best = await _queryBestRelease(silent: true);
    if (best != null && best.build > _appVersion && mounted) {
      setState(() => _latestRemoteBuild = best.build);
    }
  }

  @override
  Widget build(BuildContext context) {
    super.build(context); // AutomaticKeepAlive必须
    final state = context.watch<AppState>();
    return Scaffold(
      body: SafeArea(
        bottom: false,
        child: Column(
          children: [
            // 顶行：书名+操作（唯一一行，空态也显示——新书空章节时可切回旧书/加载文本）
            Padding(
              padding: const EdgeInsets.fromLTRB(8, 4, 8, 2),
              // Wrap：桌面8栏窄栏宽下自动换行不挤爆
              // v1553：Align左对齐（顶层Column默认center会居中Wrap）
              child: Align(
                alignment: Alignment.centerLeft,
                child: Wrap(
                spacing: 4,
                runSpacing: 2,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  // v1560：书名+章数并入书目胶囊（最小字号9），原左侧110宽文字块删除
                  Material(
                    color: Colors.transparent,
                    borderRadius: BorderRadius.circular(12),
                    child: InkWell(
                      onTap: () => _showBookDialog(state),
                      borderRadius: BorderRadius.circular(12),
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 8, vertical: 4),
                        decoration: BoxDecoration(
                          border: Border.all(
                            color: Theme.of(context)
                                .colorScheme
                                .outline
                                .withOpacity(0.5),
                          ),
                          borderRadius: BorderRadius.circular(12),
                        ),
                        child: Text(
                          state.currentBook.isNotEmpty
                              ? (state.currentBook.length > 8
                                      ? '${state.currentBook.substring(0, 8)}…'
                                      : state.currentBook) +
                                  ' · ${state.chapters.length}章'
                              : '书目',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 9,
                            fontWeight: FontWeight.w500,
                            color: V469Style.textSec,
                          ),
                        ),
                      ),
                    ),
                  ),
                  PopupMenuButton<String>(
                    position: PopupMenuPosition.under,
                    onSelected: (v) {
                      if (v == 'file') _uploadFile(state);
                      if (v == 'paste') _pasteText(state);
                    },
                    child: const MiniButton(label: '加载 ▾', primary: false, enabled: true), // v1560统一描边 // v993：PopupMenu包裹onTap=null，强制可用外观
                    itemBuilder: (ctx) => [
                      const PopupMenuItem(
                        value: 'file',
                        height: 40,
                        child: Text('从文件加载', style: TextStyle(fontSize: 13)),
                      ),
                      const PopupMenuItem(
                        value: 'paste',
                        height: 40,
                        child: Text('粘贴文本', style: TextStyle(fontSize: 13)),
                      ),
                    ],
                  ),
                  const SizedBox(width: 4),
                  // v1330：词面净化开关+词表面板（开=送审原文过通用词表替换）
                  // v1549：文字固定'净化'，金底=开（颜色表达开关态）
                  MiniButton(
                    label: '净化',
                    primary: state.sanitizeEnabled,
                    onTap: () => _showSanitizeDialog(context, state),
                  ),
                  // v1354：版本更新快捷键（有新版时红底高亮——免进设置三层点击）
                  MiniButton(
                    label: _latestRemoteBuild != null ? '更新v$_latestRemoteBuild' : '更新',
                    primary: _latestRemoteBuild != null,
                    danger: _latestRemoteBuild != null,
                    onTap: () => _checkUpdate(),
                  ),
                  // v1547：设置文字→齿轮图标（同MiniButton边框胶囊规格）
                  Material(
                    color: Colors.transparent,
                    borderRadius: BorderRadius.circular(12),
                    child: InkWell(
                      onTap: () => _showSettingsDialog(state),
                      borderRadius: BorderRadius.circular(12),
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 10, vertical: 4),
                        decoration: BoxDecoration(
                          border: Border.all(
                            color: Theme.of(context)
                                .colorScheme
                                .outline
                                .withOpacity(0.5),
                          ),
                          borderRadius: BorderRadius.circular(12),
                        ),
                        child: Icon(
                          Icons.settings_outlined,
                          size: 15,
                          color: Theme.of(context).colorScheme.onSurface,
                        ),
                      ),
                    ),
                  ),
                  // v1549：夜间模式键（月亮；金底=夜间开）
                  Material(
                    color: Colors.transparent,
                    borderRadius: BorderRadius.circular(12),
                    child: InkWell(
                      onTap: () =>
                          context.read<AppState>().setNightMode(
                              !state.nightMode),
                      borderRadius: BorderRadius.circular(12),
                      child: Container(
                        // v1552：紧凑化——不挤出行
                        padding: const EdgeInsets.symmetric(
                            horizontal: 6, vertical: 3),
                        decoration: BoxDecoration(
                          color: state.nightMode
                              ? Theme.of(context).colorScheme.primaryContainer
                              : Colors.transparent,
                          border: Border.all(
                            color: Theme.of(context)
                                .colorScheme
                                .outline
                                .withOpacity(0.5),
                          ),
                          borderRadius: BorderRadius.circular(12),
                        ),
                        child: Icon(
                          Icons.dark_mode_outlined,
                          size: 13,
                          color: state.nightMode
                              ? Theme.of(context).colorScheme.primary
                              : Theme.of(context).colorScheme.onSurface,
                        ),
                      ),
                    ),
                  ),
                ],
                ),
              ),
            ),
            // 正文：空态=加载引导；有章节=阅读器
            Expanded(
              child: state.chapters.isEmpty
                  ? _buildEmpty(state)
                  : ChapterReaderInline(
                      key: ValueKey('reader_${state.currentBook}'),
                      chapters: state.chapters,
                    ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildEmpty(AppState state) {
    return Center(
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Icon(Icons.menu_book, size: 64, color: Colors.grey[400]),
          const SizedBox(height: 16),
          Text('暂无章节', style: TextStyle(color: Colors.grey[600])),
          const SizedBox(height: 8),
          Text(
            '点击上方"加载 ▾"导入小说文本，或点"书目"切换其他书',
            style: TextStyle(color: Colors.grey[500], fontSize: 13),
          ),
          const SizedBox(height: 24),
          FilledButton.icon(
            icon: const Icon(Icons.file_upload),
            label: const Text('从文件加载'),
            onPressed: () => _uploadFile(state),
          ),
          const SizedBox(height: 8),
          OutlinedButton.icon(
            icon: const Icon(Icons.content_paste),
            label: const Text('粘贴文本'),
            onPressed: () => _pasteText(state),
          ),
        ],
      ),
    );
  }

  // ===== 书目管理 =====
  void _showBookDialog(AppState state) {
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      // builder内watch：删除/切换书目后列表立即刷新（原一次性闭包不响应notifyListeners）
      builder: (ctx) {
        final live = ctx.watch<AppState>();
        // v1199：最近打开在前（时间戳desc；没记过时间的保持原顺序垫底）
        final sortedBooks = List<String>.from(live.bookList)
          ..sort((a, b) {
            final ta = live.bookLastOpened[a] ?? 0;
            final tb = live.bookLastOpened[b] ?? 0;
            if (ta != tb) return tb.compareTo(ta);
            return live.bookList.indexOf(a).compareTo(live.bookList.indexOf(b));
          });
        return SizedBox(
          // v1202：高度90%——全屏顶到状态栏时header三连被吞（v1199/1200/1201实证：
          // 弹窗route与全面屏下top padding全不可信），留10%空隙让header永远落在屏幕安全区
          height: MediaQuery.of(ctx).size.height * 0.8,
          child: Column(
            children: [
              // v1201：自定义header行（AppBar在sheet里不可靠）
              Row(
                children: [
                  IconButton(
                    icon: const Icon(Icons.close),
                    onPressed: () => Navigator.pop(ctx),
                  ),
                  Expanded(
                    child: Text(
                      '书目 (${live.bookList.length})',
                      style: const TextStyle(
                        fontSize: 18,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  // v1199：加号旁补文字，整体可点（按钮用文字不用图标惯例）
                  TextButton.icon(
                    icon: const Icon(Icons.add, size: 20),
                    label: const Text('添加书籍'),
                    onPressed: () => _showCreateBookDialog(state),
                  ),
                  const SizedBox(width: 16),
                ],
              ),
              Expanded(
                // v1200：分隔线列表（indent避开图标）+字号14→16，行高不变
                child: ListView.separated(
                  itemCount: sortedBooks.length,
                  separatorBuilder: (_, __) => Divider(
                    height: 1,
                    thickness: 0.5,
                    indent: 52,
                    endIndent: 16,
                    color: Colors.grey.shade300,
                  ),
                  itemBuilder: (ctx, i) {
                    final b = sortedBooks[i];
                    return ListTile(
                          dense: true, // v1199：行高压缩
                          visualDensity: VisualDensity.compact,
                          leading: const Icon(Icons.book_outlined, size: 20),
                          // v1199：完整书名自动换行（不截断）；当前书行内标记替代subtitle（subtitle撑高行）
                          title: Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Flexible(
                                child: Text(
                                  b,
                                  style: const TextStyle(fontSize: 16),
                                ),
                              ),
                              if (b == live.currentBook) ...[
                                const SizedBox(width: 6),
                                Padding(
                                  padding: const EdgeInsets.only(top: 2),
                                  child: Text(
                                    '当前',
                                    style: TextStyle(
                                      fontSize: 12,
                                      color: Colors.green.shade700,
                                    ),
                                  ),
                                ),
                              ],
                            ],
                          ),
                          // v1784：复制书目键（整书拷贝为新书名，原书保留）+删除键
                          trailing: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              IconButton(
                                icon: Icon(
                                  Icons.file_copy_outlined,
                                  size: 20,
                                  color: Colors.blue.shade600,
                                ),
                                tooltip: '复制书目并重命名',
                                onPressed: () =>
                                    _showCopyBookDialog(state, b),
                              ),
                              IconButton(
                                icon: Icon(
                                  Icons.delete_outline,
                                  size: 20,
                                  color: Colors.red.shade400,
                                ),
                                tooltip: '删除书目',
                                onPressed: () => _confirmDeleteBook(ctx, state, b),
                              ),
                            ],
                          ),
                          onTap: () async {
                            final ok = await state.selectBook(b);
                            if (!ok) {
                              if (ctx.mounted) {
                                AppState.instance.apiLog('有生成任务运行中，不能切换书目');
                              }
                              return;
                            }
                            if (ctx.mounted) Navigator.pop(ctx);
                          },
                        );
                  },
                ),
              ),
            // 敏感词警示（Android公共存储MediaProvider会拦截敏感词目录名）
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
              child: Text(
                '⚠️ 请勿用敏感词作书目名（如脏话等），否则系统存储层会拦截，导致书目数据无法保存。',
                style: TextStyle(
                  fontSize: 10,
                  color: Colors.orange.shade700,
                  height: 1.4,
                ),
              ),
            ),
          ],
          ),
        );
      },
    );
  }

  /// 删除书目确认（二次确认才删；当前书有任务运行会被拒绝并提示）
  void _confirmDeleteBook(BuildContext sheetCtx, AppState state, String name) {
    showDialog<bool>(
      context: sheetCtx,
      builder: (ctx) => AlertDialog(
        title: const Text('删除书目'),
        content: Text('确定删除「$name」？该书的章节/扫描/拆解/世界书/创作数据将全部删除，不可恢复。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: Colors.red),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('删除'),
          ),
        ],
      ),
    ).then((confirmed) async {
      if (confirmed != true) return;
      final ok = await state.deleteBook(name);
      if (!ok && sheetCtx.mounted) {
        AppState.instance.apiLog('当前书有任务运行中，不能删除');;
      }
    });
  }

  /// v1784：复制书目并重命名——弹窗输入新书名（默认「原名-副本」），整书拷贝后登记为新书目
  void _showCopyBookDialog(AppState state, String source) {
    final controller = TextEditingController(text: '$source-副本');
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('复制书目并重命名'),
        content: TextField(
          controller: controller,
          decoration: InputDecoration(
            labelText: '新书名（复制自「$source」）',
            helperText: '整书拷贝为新书目，原书保留不变；当前书不切换。',
            helperMaxLines: 3,
            border: const OutlineInputBorder(),
          ),
          autofocus: true,
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () async {
              final name = controller.text.trim();
              if (name.isEmpty) return;
              // 同创建书目：特殊字符会被Android存储层静默拒绝
              final badChars = RegExp(r'''[!！:：?？*|<>/"']''');
              if (badChars.hasMatch(name) || name == source) {
                if (ctx.mounted) Navigator.pop(ctx);
                if (mounted) {
                  AppState.instance.apiLog(name == source
                      ? '新书名不能与原书名相同'
                      : '书名不能含 ! ！ : ： ? ？ * 等特殊字符——存储系统会静默拒绝写入。请去掉特殊字符');
                }
                return;
              }
              final dup = state.bookList.contains(name);
              final ok = !dup && await state.copyBook(source, name);
              if (ctx.mounted) Navigator.pop(ctx);
              if (!ok && mounted) {
                AppState.instance.apiLog(dup
                    ? '书目「$name」已存在，换一个名字'
                    : '复制失败：源书有任务运行中，或存储写入异常（看终端日志）');
              }
            },
            child: const Text('复制'),
          ),
        ],
      ),
    );
  }

  void _showCreateBookDialog(AppState state) {
    final controller = TextEditingController();
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('创建新书目'),
        content: TextField(
          controller: controller,
          decoration: const InputDecoration(
            labelText: '书目名称',
            hintText: '如：凡人修仙传',
            border: OutlineInputBorder(),
          ),
          autofocus: true,
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () async {
              final name = controller.text.trim();
              if (name.isEmpty) return;
              // v221：书名特殊字符预检——!：?*等会被Android存储层静默拒绝
              // （创建成功但写入失败=切换/重启后书目数据消失的根因）
              final badChars = RegExp(r'''[!！:：?？*|<>/"']''');
              if (badChars.hasMatch(name)) {
                if (ctx.mounted) Navigator.pop(ctx);
                if (mounted) {
                  AppState.instance.apiLog('书名不能含 ! ！ : ： ? ？ * 等特殊字符——存储系统会静默拒绝写入，导致书目数据消失。请去掉特殊字符');;
                }
                return;
              }
              final ok = await state.createBook(name);
              if (ctx.mounted) Navigator.pop(ctx);
              if (!ok && mounted) {
                AppState.instance.apiLog('书目已存在');;
              }
            },
            child: const Text('创建'),
          ),
        ],
      ),
    );
  }

  // ===== 加载章节 =====
  Future<void> _uploadFile(AppState state) async {
    final result = await FilePickerService.pickTextFile();
    if (result == null) return;

    state.setLoading(true, '正在解析文件...');
    try {
      final bytes = await result.readAsBytes();
      final text = EncodingDetector.decode(Uint8List.fromList(bytes));
      final chapters = ChapterParser.parseChapters(text);

      if (chapters.isEmpty) {
        chapters.add(
          Chapter(
            title: '全文',
            content: text,
            wordCount: text.length,
            number: 1,
          ),
        );
      }

      state.addChaptersBatch(chapters);
      if (mounted) {
        AppState.instance.apiLog('已加载 ${chapters.length} 章');;
      }
    } catch (e) {
      if (mounted) {
        AppState.instance.apiLog('解析失败: $e');;
      }
    }
    state.setLoading(false);
  }

  void _pasteText(AppState state) {
    final controller = TextEditingController();
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('粘贴文本'),
        content: SizedBox(
          width: double.maxFinite,
          height: 300,
          child: TextField(
            controller: controller,
            maxLines: null,
            expands: true,
            decoration: const InputDecoration(
              hintText: '粘贴小说文本...',
              border: OutlineInputBorder(),
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () {
              final text = controller.text;
              if (text.isEmpty) return;
              final chapters = ChapterParser.parseChapters(text);
              if (chapters.isEmpty) {
                chapters.add(
                  Chapter(
                    title: '全文',
                    content: text,
                    wordCount: text.length,
                    number: 1,
                  ),
                );
              }
              state.addChaptersBatch(chapters);
              Navigator.pop(ctx);
              AppState.instance.apiLog('已加载 ${chapters.length} 章');;
            },
            child: const Text('加载'),
          ),
        ],
      ),
    );
  }

  // ===== 设置弹窗（API配置+备份+预设+检查更新） =====
  /// v1330：词面净化面板——开关+通用词表编辑（每行"敏感词=替换词"）
  /// 开=送审原文（扫描窗口/分镜切片/零件切片/分组场景行）先过词表；
  /// 章节库零污染（原文不动），end_text定位与切片物化都在净化文本上自洽
  void _showSanitizeDialog(BuildContext dialogCtx, AppState state) {
    final ctrl = TextEditingController(
      text: state.sanitizePairsText.isEmpty
          ? TextCleaner.defaultPairsText
          : state.sanitizePairsText,
    );
    var enabled = state.sanitizeEnabled;
    showDialog(
      context: dialogCtx,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setD) => Dialog(
          insetPadding: const EdgeInsets.symmetric(horizontal: 8, vertical: 24),
          child: SizedBox(
            width: double.maxFinite,
            height: MediaQuery.of(dialogCtx).size.height * 0.8,
            child: Column(
              children: [
                AppBar(
                  title: const Text('词面净化'),
                  actions: [
                    IconButton(
                      icon: const Icon(Icons.close),
                      onPressed: () => Navigator.pop(ctx),
                    ),
                  ],
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(12, 4, 12, 0),
                  child: Row(
                    children: [
                      const Expanded(
                        child: Text(
                          '净化开关（开=送AI前替换敏感词，章节原文不动）',
                          style: TextStyle(fontSize: 12),
                        ),
                      ),
                      Switch(value: enabled, onChanged: (v) => setD(() => enabled = v)),
                    ],
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(12, 0, 12, 0),
                  child: Row(
                    children: [
                      const Expanded(
                        child: Text(
                          '标点扰动（v1333：标点后随机空格，token序列每次变——分类器漂移+判重失效，切片库零接触）',
                          style: TextStyle(fontSize: 12),
                        ),
                      ),
                      Switch(
                          value: state.jitterEnabled,
                          onChanged: (v) {
                            state.setJitterEnabled(v);
                            setD(() {});
                          }),
                    ],
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(12, 0, 12, 0),
                  child: Row(
                    children: [
                      const Expanded(
                        child: Text(
                          '预设护盾（v1335：复刻酒馆4.25已验证组合=万字system稀释+定性+声明，实证过审关键）',
                          style: TextStyle(fontSize: 12),
                        ),
                      ),
                      Switch(
                          value: state.disclaimerEnabled,
                          onChanged: (v) {
                            state.setDisclaimerEnabled(v);
                            setD(() {});
                          }),
                    ],
                  ),
                ),
                const Padding(
                  padding: EdgeInsets.symmetric(horizontal: 12),
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: Text('词表（每行"敏感词=替换词"语义替换；只写词不加=自动插/打码如卖/身——通用词库整包粘贴用）',
                        style: TextStyle(fontSize: 11, color: Colors.grey)),
                  ),
                ),
                Expanded(
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(12, 4, 12, 8),
                    child: TextField(
                      controller: ctrl,
                      maxLines: null,
                      expands: true,
                      textAlignVertical: TextAlignVertical.top,
                      style: const TextStyle(fontSize: 12, height: 1.4),
                      decoration: const InputDecoration(
                        border: OutlineInputBorder(),
                        isDense: true,
                      ),
                    ),
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
                  child: Row(
                    children: [
                      TextButton(
                        onPressed: () {
                          setD(() => ctrl.text = TextCleaner.defaultPairsText);
                        },
                        child: const Text('恢复默认词表'),
                      ),
                      const Spacer(),
                      FilledButton(
                        onPressed: () {
                          state.setSanitizeEnabled(enabled);
                          state.saveSanitizePairs(ctrl.text);
                          Navigator.pop(ctx);
                        },
                        child: const Text('保存'),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  void _showSettingsDialog(AppState state) {
    showDialog(
      context: context,
      // v986：StatefulBuilder——删除/应用预设后setD立即刷新（此前改state.presets
      // 不触发弹窗rebuild：删除不消失、应用无反馈像失灵）
      builder: (ctx) => StatefulBuilder(builder: (ctx, setD) => Dialog(
        // v204：宽度占满（原默认inset 40水平边距太窄，对齐API设置面板的宽度感）
        insetPadding: const EdgeInsets.symmetric(
          horizontal: 8,
          vertical: 24,
        ),
        child: SizedBox(
          width: double.maxFinite,
          height: MediaQuery.of(context).size.height * 0.85,
          child: Column(
            children: [
              AppBar(
                title: const Text('设置'),
                // v204：关闭键移右上角
                actions: [
                  IconButton(
                    icon: const Icon(Icons.close),
                    onPressed: () => Navigator.pop(ctx),
                  ),
                ],
              ),
              Expanded(
                child: ListView(
                  padding: const EdgeInsets.all(16),
                  children: [
                    // v1719：界面字体（复用画图调字打包字体，零体积成本）
                    Text(
                      '界面',
                      style: Theme.of(context).textTheme.titleMedium,
                    ),
                    const SizedBox(height: 8),
                    Card(
                      child: ListTile(
                        leading: const Icon(Icons.font_download),
                        title: const Text('界面字体'),
                        subtitle: Text(
                            '${_kUiFontLabel(state.uiFont)}（重启保留，选中即全局生效）'),
                        onTap: () => _pickUiFont(ctx, state),
                      ),
                    ),
                    const Divider(height: 32),
                    // 预设
                    Text(
                      'API预设',
                      style: Theme.of(context).textTheme.titleMedium,
                    ),
                    const SizedBox(height: 4),
                    Text(
                      'API配置在各功能页顶部设置',
                      style: Theme.of(context).textTheme.bodySmall
                          ?.copyWith(color: Colors.grey),
                    ),
                    const SizedBox(height: 8),
                    if (state.presets.isEmpty)
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 8),
                        child: Text(
                          '暂无预设。在API配置面板中保存当前配置为预设。',
                          style: TextStyle(
                            color: Colors.grey[500],
                            fontSize: 13,
                          ),
                        ),
                      )
                    else
                      ...state.presets.map(
                        (p) => Card(
                          child: ListTile(
                            leading: const Icon(
                              Icons.bookmark,
                              color: Color(0xFF8B6914),
                            ),
                            title: Text(p.name),
                            subtitle: Text(
                              '${p.useCustom ? '自定义' : '智谱'} · ${p.model}',
                            ),
                            trailing: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                IconButton(
                                  icon: const Icon(
                                    Icons.drive_file_move,
                                    size: 18,
                                  ),
                                  tooltip: '应用到主页API',
                                  onPressed: () { _applyPreset(state, p); setD(() {}); },
                                ),
                                IconButton(
                                  icon: const Icon(
                                    Icons.delete_outline,
                                    size: 18,
                                    color: Colors.red,
                                  ),
                                  tooltip: '删除预设',
                                  onPressed: () async {
                    if (await _deletePreset(state, p)) setD(() {});
                  },
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    // v982：预设JSON导出/导入
                    const SizedBox(height: 8),
                    Row(
                      children: [
                        OutlinedButton.icon(
                          icon: const Icon(Icons.upload_file, size: 16),
                          label: const Text('导出预设'),
                          onPressed: () => _exportPresets(state),
                        ),
                        const SizedBox(width: 8),
                        OutlinedButton.icon(
                          icon: const Icon(Icons.download, size: 16),
                          label: const Text('导入预设'),
                          onPressed: () async {
                          await _importPresets(state);
                          setD(() {}); // v988：导入完成立即刷新列表
                        },
                        ),
                      ],
                    ),
                    const Divider(height: 32),
                    // 数据备份
                    Text(
                      '数据备份',
                      style: Theme.of(context).textTheme.titleMedium,
                    ),
                    const SizedBox(height: 4),
                    Text(
                      '备份格式与v318互通',
                      style: Theme.of(context).textTheme.bodySmall
                          ?.copyWith(color: Colors.grey),
                    ),
                    const SizedBox(height: 8),
                    Card(
                      child: ListTile(
                        leading: const Icon(Icons.cloud_upload),
                        title: const Text('备份当前书目'),
                        onTap: () => _backupBook(state),
                      ),
                    ),
                    Card(
                      child: ListTile(
                        leading: const Icon(Icons.backup),
                        title: const Text('备份全部书目'),
                        onTap: () => _backupAll(state),
                      ),
                    ),
                    Card(
                      child: ListTile(
                        leading: const Icon(Icons.cloud_download),
                        title: const Text('从备份恢复'),
                        onTap: () => _restoreBackup(state),
                      ),
                    ),
                    const Divider(height: 32),
                    // 云同步（v285：直接平铺不折叠）
                    Padding(
                      padding: const EdgeInsets.fromLTRB(12, 0, 0, 0),
                      child: Text(
                        '云同步',
                        style: Theme.of(context).textTheme.titleSmall,
                      ),
                    ),
                    CloudSyncPanel(state: state),
                    const Divider(height: 32),
                    // 存储+更新
                    Card(
                      child: ListTile(
                        leading: const Icon(Icons.folder_outlined),
                        title: const Text('存储模式'),
                        subtitle: Text(
                          state.storage.storageMode == 'public'
                              ? '公共目录'
                              : state.storage.storageMode == 'appprivate'
                              ? '专属目录'
                              : state.storage.storageMode,
                        ),
                        onTap: () => _showStorageModeDialog(state),
                      ),
                    ),
                    Card(
                      child: ListTile(
                        leading: const Icon(Icons.refresh),
                        title: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            const Text('检查更新'),
                            // v190：有新版时红标提示
                            if (_latestRemoteBuild != null) ...[
                              const SizedBox(width: 6),
                              Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 6,
                                  vertical: 1,
                                ),
                                decoration: BoxDecoration(
                                  color: Colors.red,
                                  borderRadius: BorderRadius.circular(8),
                                ),
                                child: Text(
                                  '新v$_latestRemoteBuild',
                                  style: const TextStyle(
                                    fontSize: 10,
                                    color: Colors.white,
                                    fontWeight: FontWeight.w500,
                                  ),
                                ),
                              ),
                            ],
                          ],
                        ),
                        subtitle: Text(
                          _latestRemoteBuild != null
                              ? '发现新版本 v$_latestRemoteBuild，点击更新'
                              : '检查并下载最新版本',
                        ),
                        onTap: () => _checkUpdate(),
                      ),
                    ),
                    const SizedBox(height: 32),
                    Center(
                      child: Column(
                        children: [
                          Text(
                            'Designed by luckpala',
                            style: Theme.of(context).textTheme.bodySmall
                                ?.copyWith(color: Colors.grey),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            '接下来的一百年，我将为您拆解人类脑洞的光辉！',
                            style: Theme.of(context).textTheme.bodySmall
                                ?.copyWith(
                                  color: Colors.grey[400],
                                  fontSize: 9,
                                ),
                          ),
                          const SizedBox(height: 4),
                          Text(
                            'Flutter v$_appVersionStr',
                            style: Theme.of(context).textTheme.bodySmall
                                ?.copyWith(
                                  color: Colors.grey[400],
                                  fontSize: 11,
                                ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
      ),
    );
  }

  String _apiSubtitle(AppState state, String section) {
    final config = state.getApiConfig(section);
    final isFallback =
        config.effectiveApiKey == state.mainApi.effectiveApiKey &&
        section != 'main';
    final provider = config.useCustom ? '自定义' : '智谱';
    final status = config.effectiveApiKey.isEmpty ? '未设置' : '已设置';
    final fallback = isFallback ? ' · 使用主页API' : '';
    return '$provider · ${config.effectiveModel} · $status$fallback';
  }

  // ===== v1719：界面字体选择（复用画图调字打包字体，零体积成本） =====
  // v1720：内置阅读向免费字体MiSans/思源宋体；文楷子集升级为GB2312全量（7741字，旧Lite仅3835字）
  static const _kUiFontOptions = <(String, String)>[
    ('', '系统默认（黑体）'),
    ('MiSans', 'MiSans黑体（方正脸·阅读推荐）'),
    ('WenKai', '霞鹜文楷（阅读推荐）'),
    ('WenKaiScreen', '文楷屏幕阅读版（中等黑）'), // v1729
    ('WenKaiBold', '霞鹜臻楷（文楷加黑）'), // v1728
    ('SourceHanSerif', '思源宋体（正文衬线）'),
    ('KaiShu', '楷书'),
    ('QiuHong', '秋鸿楷'),
    ('YouRan', '悠然'),
    ('XingShu', '行书'),
    ('CaoShu', '草书'),
    ('MaShanZheng', '马善政'),
  ];

  static String _kUiFontLabel(String v) => _kUiFontOptions
      .firstWhere((o) => o.$1 == v, orElse: () => ('', '系统默认（黑体）'))
      .$2;

  Future<void> _pickUiFont(BuildContext context, AppState state) {
    return showModalBottomSheet(
      context: context,
      builder: (ctx) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: [
            const Padding(
              padding: EdgeInsets.fromLTRB(16, 12, 16, 4),
              child: Text(
                '内置字体：霞鹜文楷/思源宋体（OFL开源）· MiSans（小米免费商用）· 楷书行草为画图调字同款；行书/草书类连笔多不适合正文阅读',
                style: TextStyle(fontSize: 12, color: Colors.grey),
              ),
            ),
            for (final (v, label) in _kUiFontOptions)
              ListTile(
                dense: true,
                title: Text(
                  label,
                  style: TextStyle(
                      fontSize: 17, fontFamily: v.isEmpty ? null : v),
                ),
                subtitle: Text(
                  '山高路远 看世界 0123',
                  style: TextStyle(fontFamily: v.isEmpty ? null : v),
                ),
                trailing: state.uiFont == v
                    ? const Icon(Icons.check, color: Color(0xFF8B6914))
                    : null,
                onTap: () {
                  state.setUiFont(v);
                  Navigator.pop(ctx);
                },
              ),
          ],
        ),
      ),
    );
  }

  // ===== v982：API预设JSON导出/导入 =====
  Future<void> _exportPresets(AppState state) async {
    if (state.presets.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('暂无预设可导出')),
      );
      return;
    }
    // v1353：v2结构附带画图key（硅基/CF）——导入端兼容旧List格式
    final payload = {
      'type': 'api_presets_v2',
      'presets': state.presets.map((p) => p.toJson()).toList(),
      'imageKeys': {
        'silicon': state.chatSiliconKey,
        'cf_key': state.chatCfKey,
        'cf_account': state.chatCfAccount,
        'engine': state.chatImageEngine,
      },
    };
    final json = const JsonEncoder.withIndent('  ').convert(payload);
    final filename =
        'api_presets_${DateTime.now().toIso8601String().substring(0, 10)}.json';
    final path = state.storage.getBackupPath(filename);
    final ok = state.storage.writeFile(path, json);
    AppState.instance.apiLog(ok ? '✓ 预设已导出到$path' : '❌ 预设导出失败：$path');
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(ok ? '✓ 已导出${state.presets.length}个预设（backups/目录）' : '❌ 导出失败：$path'),
        ),
      );
    }
  }

  Future<void> _importPresets(AppState state) async {
    final result = await FilePickerService.pickTextFile();
    if (result == null) return;
    try {
      final bytes = await result.readAsBytes();
      var start = 0;
      // v982：UTF-8 BOM剥离（0xEF,0xBB,0xBF，对齐备份恢复链路）
      if (bytes.length >= 3 &&
          bytes[0] == 0xEF && bytes[1] == 0xBB && bytes[2] == 0xBF) {
        start = 3;
      }
      final json = utf8.decode(bytes.sublist(start));
      final decoded = jsonDecode(json);
      // v1353：v2 Map格式（含imageKeys画图key）与旧List格式兼容
      late final List list;
      if (decoded is Map && decoded['presets'] is List) {
        list = decoded['presets'] as List;
        final ik = decoded['imageKeys'];
        if (ik is Map) {
          state.setChatSiliconKey('${ik['silicon'] ?? ''}');
          state.setChatCf('${ik['cf_key'] ?? ''}', '${ik['cf_account'] ?? ''}');
          if (ik['engine'] is String) state.setChatImageEngine(ik['engine'] as String);
          AppState.instance.apiLog('✓ 画图key已恢复（硅基/CF）');
        }
      } else if (decoded is List) {
        list = decoded;
      } else {
        throw const FormatException('不是预设数组');
      }
      var added = 0, merged = 0;
      for (final e in list) {
        if (e is! Map) continue;
        final p = Preset.fromJson(Map<String, dynamic>.from(e));
        if (p.name.isEmpty) continue;
        final idx = state.presets.indexWhere((x) => x.name == p.name);
        if (idx >= 0) {
          state.presets[idx] = p; // 同名覆盖
          merged++;
        } else {
          state.presets.add(p);
          added++;
        }
      }
      await state.savePresets();
      setState(() {});
      AppState.instance.apiLog('✓ 预设导入完成：新增$added，覆盖$merged');
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('✓ 导入完成：新增$added，覆盖$merged')),
        );
      }
    } catch (e) {
      AppState.instance.apiLog('❌ 预设导入失败：$e');
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('❌ 导入失败：$e'), duration: const Duration(seconds: 4)),
        );
      }
    }
  }

  // ===== 备份 =====
  // v386：备份统一走异步——先确保存储权限（老手机公共目录必须运行时授权），
  // writeFile结果如实反馈（此前失败也打"已备份"=用户看到"没反应"）
  Future<void> _backupBook(AppState state) async {
    final ok = await _doBackup(
      state,
      'novel_backup_${state.currentBook}_${DateTime.now().toIso8601String().substring(0, 10)}.json',
      () => state.packageSyncData(
            onlyBook: state.currentBook,
            includeGlobal: false, // v801：本地备份不含API设置（用户定稿）
          ),
    );
    if (mounted && ok) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('✓ 备份完成（backups/目录）')),
      );
    }
  }

  Future<void> _backupAll(AppState state) async {
    final ok = await _doBackup(
      state,
      'novel_backup_all_${DateTime.now().toIso8601String().substring(0, 10)}.json',
      () => state.packageSyncData(includeGlobal: false), // v801：全部书目，不含API设置
    );
    if (mounted && ok) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('✓ 全部书目备份完成（backups/目录）')),
      );
    }
  }

  Future<bool> _doBackup(
    AppState state,
    String filename,
    Future<String> Function() build,
  ) async {
    // 公共目录模式：先确保运行时存储权限（老手机Android<=9必须，拒绝=写不进去）
    final writable = await state.storage.ensurePublicWritable();
    if (!writable) {
      AppState.instance.apiLog('❌ 备份失败：存储权限被拒绝（请在系统设置授予存储权限，或切换到专属目录模式）');
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('❌ 备份失败：存储权限被拒绝——请在系统设置授权，或改用专属目录模式'),
            duration: Duration(seconds: 4),
          ),
        );
      }
      return false;
    }
    final json = await build();
    final path = state.storage.getBackupPath(filename);
    final ok = state.storage.writeFile(path, json);
    if (ok) {
      // v799：导出自检——读回扫描mojibake特征，污染则报警
      final back = state.storage.readFile(path) ?? '';
      final stats = TextCleaner.mojibakeStats(back);
      if (TextCleaner.looksLikeMojibake(back)) {
        AppState.instance
            .apiLog('❌ 备份自检异常（疑似编码污染，$stats）——此备份文件不要使用！');
      } else {
        AppState.instance.apiLog('✓ 已备份到$path（自检正常，$stats）');
      }
    } else {
      AppState.instance.apiLog('❌ 备份失败：$path 写入失败（权限/空间不足？）');
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('❌ 备份失败：$path 写入失败'),
            duration: const Duration(seconds: 4),
          ),
        );
      }
    }
    return ok;
  }

  void _restoreBackup(AppState state) async {
    final result = await FilePickerService.pickTextFile();
    if (result == null) return;
    try {
      final bytes = await result.readAsBytes();
      // v803：UTF-8解码+BOM剥离——此前String.fromCharCodes按Latin1逐字节转
      // 字符（每个中文3字节→3个çæå乱码字符），Win/安卓导入备份乱码根因
      var start = 0;
      if (bytes.length >= 3 &&
          bytes[0] == 0xEF && bytes[1] == 0xBB && bytes[2] == 0xBF) {
        start = 3;
      }
      String json;
      try {
        json = utf8.decode(bytes.sublist(start));
      } catch (_) {
        json = utf8.decode(bytes.sublist(start), allowMalformed: true);
      }
      // v803：解码后强制打印污染统计（Latin1区+FFFD计数）
      AppState.instance
          .apiLog('📖 恢复数据解码统计：${TextCleaner.mojibakeStats(json)}');
      // v803：格式分流——云同步格式（version:1）走unpackSyncData（已验证无乱码
      // 的恢复链路）；旧backupData格式（含_scope）fallback走restoreFromJson
      final isSyncFormat =
          !json.contains('_scope') && json.contains('"books"');
      bool ok;
      if (isSyncFormat) {
        final bookCount = await state.unpackSyncData(json);
        AppState.instance.apiLog(
            bookCount > 0 ? '✓ 恢复成功：$bookCount本书目（云同步格式）' : '恢复失败：数据格式错误');
        ok = bookCount > 0;
        if (bookCount > 0) {
          await state.loadSettings();
          if (state.bookList.isNotEmpty) {
            await state.selectBook(state.bookList.first);
          }
        }
      } else {
        // v803：旧格式污染守卫——含mojibake特征的备份拒绝写入书库
        if (TextCleaner.looksLikeMojibake(json)) {
          AppState.instance.apiLog(
              '❌ 恢复中止：备份文件疑似编码污染（${TextCleaner.mojibakeStats(json)}）——请从干净数据源重新导出');
          if (mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(
                content: Text('❌ 备份文件疑似编码污染，已拒绝恢复（详见日志）'),
                duration: Duration(seconds: 4),
              ),
            );
          }
          return;
        }
        ok = await state.restoreFromJson(json);
        if (ok && mounted) {
          AppState.instance.apiLog('恢复成功');
        }
      }
      if (mounted && !ok) {
        AppState.instance.apiLog('恢复失败：格式错误');
      }
    } catch (e) {
      if (mounted) AppState.instance.apiLog('恢复失败: $e');
    }
  }

  // ===== 存储模式 =====
  void _showStorageModeDialog(AppState state) {
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('选择存储模式'),
        content: const Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text('选择数据存储位置：'),
            SizedBox(height: 12),
            Text('• 公共目录：文件管理器可见，方便管理'),
            SizedBox(height: 8),
            Text('• 专属目录：Android/data/下，无需权限，所有版本兼容'),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('取消'),
          ),
          FilledButton.tonal(
            onPressed: () async {
              Navigator.pop(ctx); // v851：先关弹窗——授权页会盖上来
              // v851：先确保"所有文件访问"授权（未授权→跳系统授权页+返回false）
              final writable = await state.storage.ensurePublicWritable();
              if (!writable) {
                AppState.instance.apiLog('ℹ 已跳转"所有文件访问"授权页——请允许后重新选择公共目录');
                if (mounted) {
                  ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
                      content: Text('请在授权页允许"所有文件访问"后，重新选择公共目录'),
                      duration: Duration(seconds: 5)));
                }
                return;
              }
              final ok = await state.storage.setStorageMode('public');
              AppState.instance.apiLog(ok ? '已切换到公共目录' : '公共目录不可写——请确认授权或重启手机后重试');
              state.refresh();
            },
            child: const Text('公共目录'),
          ),
          FilledButton(
            onPressed: () async {
              final ok = await state.storage.setStorageMode('appprivate');
              if (ctx.mounted) {
                Navigator.pop(ctx);
                AppState.instance.apiLog(ok ? '已切换到专属目录' : '切换失败');;
                state.refresh();
              }
            },
            child: const Text('专属目录'),
          ),
        ],
      ),
    );
  }

  // ===== 检查更新 =====
  static const int _appVersion = AppVersion.build; // v1755：单源化（AppVersion）
  static const String _appVersionStr = AppVersion.v; // v1378：显示版（与APK文件名一致，b后缀进显示）
  // v497：token占位符——私有仓存占位符，镜像仓Actions编译时用secret注入
  // （公开镜像源码零token；APK下载仍走私有仓Release）
  static const String _updateToken = '__UPD_TOKEN_OLD__';
  static const String _updateTokenNew = '__UPD_TOKEN__';
  /// v1359：诊断日志上传token（复用私有仓token，Actions注入）
  static const String diagToken = _updateTokenNew;
  static const Map<String, String> _updateRepos = {
    'luckpala88/novel-analyzer-flutter': _updateTokenNew,
    'luckpala/novel-analyzer-flutter': _updateToken,
  };
  
  /// v302: 双仓库查询latest release，取版本号最高的仓库（token与仓库配对）
  /// v1532：改查releases列表取tag数值最大——不再依赖/releases/latest的
  /// published_at排序（v1531实证：三版并发转存时release创建顺序与tag数值
  /// 脱钩，晚创建的v1530盖住v1531的"最新"标，APP端更新检查拿错版本）
  /// 返回null=两个仓库都失败；silent=true不写apiLog（启动静默检查用）
  Future<({String repo, String token, int build, String notes})?> _queryBestRelease(
      {bool silent = false}) async {
    String? bestRepo;
    String? bestToken;
    int bestBuild = 0;
    String bestNotes = ''; // v1776：最大版本release的说明（CI写入的更新内容）    
    for (final entry in _updateRepos.entries) {
      try {
        final resp = await http
            .get(
              Uri.parse(
                'https://api.github.com/repos/${entry.key}/releases?per_page=15&_ts=${DateTime.now().millisecondsSinceEpoch}',
              ),
              headers: {
                'Authorization': 'token ${entry.value}',
                'Accept': 'application/vnd.github.v3+json',
              },
            )
            .timeout(const Duration(seconds: 30));
        if (resp.statusCode != 200) {
          if (!silent && mounted)
            AppState.instance
                .apiLog('${entry.key} 检查失败: HTTP ${resp.statusCode}');
          continue;
        }
        // 读release列表里tag数值最大的（非draft），而非latest的published_at排序
        final arr = jsonDecode(resp.body) as List;
        int repoMax = 0;
        String repoNotes = ''; // v1776：最大版本自身的说明        
        for (final item in arr) {
          if (item is! Map) continue;
          if (item['draft'] == true) continue; // 草稿不可下载，跳过
          final tagName = item['tag_name'] as String? ?? '';
          final match = RegExp(r'^v(\d+)$').firstMatch(tagName.trim());
          if (match == null) continue;
          final b = int.tryParse(match.group(1)!) ?? 0;
          if (b > repoMax) {
            repoMax = b;
            // v1776：记最大版本自身的说明（body字段此前一直没取）
            repoNotes = (item['body'] as String? ?? '').trim();
          }
        }
        if (!silent && mounted) AppState.instance.apiLog('${entry.key}: HTTP ${resp.statusCode} ${arr.length}条 最大v$repoMax');
        if (repoMax > bestBuild) {
          bestBuild = repoMax;
          bestNotes = repoNotes;          
          bestRepo = entry.key;
          bestToken = entry.value;
        }
      } catch (e) {
        if (!silent && mounted)
          AppState.instance.apiLog('${entry.key} 检查失败: $e');
      }
    }
    if (bestRepo == null || bestToken == null) return null;
    return (repo: bestRepo, token: bestToken, build: bestBuild, notes: bestNotes);
  }

  /// v1776：release说明纯文本化（去markdown粗体/反引号；占位文案与空=未附说明）
  static String _cleanNotes(String raw) {
    final t = raw.replaceAll('**', '').replaceAll('`', '').trim();
    if (t.isEmpty || t == 'CI build via pub mirror') return '（本版本未附更新说明）';
    return t;
  }

  void _checkUpdate() async {
    final best = await _queryBestRelease();
    if (best == null) {
      if (mounted) AppState.instance.apiLog('所有仓库检查更新均失败');
      return;
    }
    if (best.build > _appVersion) {
      if (!mounted) return;
      final shouldUpdate = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('发现新版本'),
          // v1776：更新弹窗带本版更新内容（release说明=CI从提交标题生成；占位/空=老版本没附）
          content: SingleChildScrollView(
            child: Text(
              'v${best.build} 更新内容：\n${_cleanNotes(best.notes)}\n\n'
              '远程版本：v${best.build}\n当前版本：v$_appVersionStr\n来源：${best.repo}\n\n是否下载并安装更新？',
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('下载更新'),
            ),
          ],
        ),
      );
      if (shouldUpdate == true) {
        await _downloadAndInstall(
          best.build,
          repo: best.repo,
          token: best.token,
        );
      }
    } else {
      if (mounted) AppState.instance.apiLog('已是最新版本 v$_appVersionStr');
    }
  }

  /// 公共断点续传下载器（Android APK与win zip共用，v186从Android路径抽出）
  /// Range请求续传 + 302跟随 + 失败自动重试3次 + 实时速度/剩余时间
  /// ⚠️指纹校验：残留文件必须和目标asset同源（v版本#assetId一致）才续传。
  /// 旧版完整文件残留被当作续传基底时=旧头+新尾=损坏包
  Future<void> _downloadAssetWithResume({
    required int remoteBuild,
    required String repo,
    required String token,
    required int assetId,
    required int assetSize,
    required String filePath,
    required ValueNotifier<double> progressNotifier,
    required ValueNotifier<String> statusNotifier,
  }) async {
    final file = File(filePath);
    final downloadUrl =
        'https://api.github.com/repos/$repo/releases/assets/$assetId';
    statusNotifier.value =
        '开始下载 (${(assetSize / 1024 / 1024).toStringAsFixed(1)}MB)...';

    var downloaded = 0;
    final metaFile = File('$filePath.meta');
    final expectMeta = 'v$remoteBuild#$assetId';
    final lastMeta = metaFile.existsSync()
        ? await metaFile.readAsString()
        : '';
    if (lastMeta != expectMeta) {
      // 换版本了或首次：清掉旧残留
      if (file.existsSync()) file.deleteSync();
      if (metaFile.existsSync()) metaFile.deleteSync();
    }
    if (file.existsSync()) {
      downloaded = await file.length();
      // 残留异常（超目标大小或为0），重下
      if (downloaded >= assetSize || downloaded == 0) {
        file.deleteSync();
        downloaded = 0;
      } else {
        statusNotifier.value =
            '发现未完成下载，从 ${(downloaded / 1024 / 1024).toStringAsFixed(1)}MB 处续传...';
      }
    }
    if (!metaFile.existsSync()) {
      await metaFile.writeAsString(expectMeta);
    }
    var sink = file.openWrite(mode: FileMode.append); // 追加模式支持续传（200全量时需重开）
    final client = http.Client();

    // 速度计算：滑动窗口
    var speedStart = DateTime.now();
    var speedBytes = downloaded;

    try {
      var attempt = 0;
      while (downloaded < assetSize) {
        attempt++;
        try {
          final streamedRequest = http.Request('GET', Uri.parse(downloadUrl));
          streamedRequest.headers['Authorization'] = 'token $token';
          streamedRequest.headers['Accept'] = 'application/octet-stream';
          if (downloaded > 0) {
            streamedRequest.headers['Range'] = 'bytes=$downloaded-'; // 断点续传
          }

          var response = await client
              .send(streamedRequest)
              .timeout(const Duration(seconds: 30));

          // 手动跟随302重定向（Dart http不自动跟POST/带头的302）
          var hop = 0;
          while (response.statusCode == 302 || response.statusCode == 301) {
            if (++hop > 3) throw Exception('重定向次数过多');
            final location = response.headers['location'];
            if (location == null) throw Exception('重定向缺少location');
            await response.stream.listen(null).cancel();
            final redirectReq = http.Request('GET', Uri.parse(location));
            if (downloaded > 0)
              redirectReq.headers['Range'] = 'bytes=$downloaded-';
            response = await client
                .send(redirectReq)
                .timeout(const Duration(seconds: 30));
          }

          // 200=全量（服务器不支持Range或从头开始）；206=续传成功
          if (response.statusCode != 200 && response.statusCode != 206) {
            throw Exception('HTTP ${response.statusCode}');
          }
          if (response.statusCode == 200 && downloaded > 0) {
            // 服务器忽略Range给了全量，重置到文件头
            await sink.flush();
            await sink.close();
            file.deleteSync();
            downloaded = 0;
            sink = file.openWrite(mode: FileMode.append);
          }

          final total = assetSize;
          speedStart = DateTime.now();
          speedBytes = downloaded;

          await for (final chunk in response.stream) {
            sink.add(chunk);
            downloaded += chunk.length;
            final progress = total > 0 ? downloaded / total : 0.0;
            // 速度（每500ms更新一次UI，避免每chunk刷屏）
            final now = DateTime.now();
            if (now.difference(speedStart).inMilliseconds >= 500) {
              final secs = now.difference(speedStart).inMilliseconds / 1000.0;
              final speed = (downloaded - speedBytes) / secs; // bytes/s
              speedStart = now;
              speedBytes = downloaded;
              final speedStr = speed > 1024 * 1024
                  ? '${(speed / 1024 / 1024).toStringAsFixed(1)}MB/s'
                  : '${(speed / 1024).toStringAsFixed(0)}KB/s';
              var eta = '';
              if (speed > 0 && total > downloaded) {
                final remainSec = ((total - downloaded) / speed).round();
                eta = remainSec > 60
                    ? ' 约${(remainSec / 60).toStringAsFixed(0)}分钟'
                    : ' 约${remainSec}秒';
              }
              progressNotifier.value = progress;
              statusNotifier.value =
                  '下载中 ${(progress * 100).toInt()}% · $speedStr$eta '
                  '(${(downloaded / 1024 / 1024).toStringAsFixed(1)}/${(total / 1024 / 1024).toStringAsFixed(1)}MB)';
            }
          }
          await sink.flush();
        } catch (e) {
          // 网络中断：已下载部分保留在文件里，重试续传
          if (downloaded < assetSize && attempt < 3) {
            statusNotifier.value =
                '网络中断，第$attempt次重试（已下${(downloaded / 1024 / 1024).toStringAsFixed(1)}MB，断点续传）...';
            await Future.delayed(Duration(seconds: 2 * attempt));
            continue;
          }
          rethrow;
        }
      }
    } finally {
      await sink.close();
      client.close();
    }

    // 下载完成：meta使命完成（残留文件已完整，重进时大小==assetSize会被重下逻辑处理）
    if (metaFile.existsSync()) metaFile.deleteSync();
    progressNotifier.value = 1.0;
    statusNotifier.value = '下载完成';
  }

  /// Windows在线更新：下载win zip→解压到update_new→生成批处理（等待退出→替换→重启）→重启自身
  Future<void> _downloadAndUpdateWindows(
    int remoteBuild,
    String repo,
    String token,
    ValueNotifier<double> progressNotifier,
    ValueNotifier<String> statusNotifier,
  ) async {
    // exe所在目录
    final exePath = Platform.resolvedExecutable;
    final appDir = File(exePath).parent;

    statusNotifier.value = '获取版本信息...';
    final releaseResp = await http
        .get(
          Uri.parse(
            'https://api.github.com/repos/$repo/releases/tags/v$remoteBuild',
          ),
          headers: {
            'Authorization': 'token $token',
            'Accept': 'application/vnd.github.v3+json',
          },
        )
        .timeout(const Duration(seconds: 30));
    if (releaseResp.statusCode != 200) {
      throw Exception('获取版本信息失败: HTTP ${releaseResp.statusCode}');
    }
    final releaseJson = jsonDecode(releaseResp.body) as Map<String, dynamic>;
    final assets = releaseJson['assets'] as List? ?? [];
    // 找win zip（Actions上传名为novel_analyzer_win.zip）
    Map<String, dynamic>? winAsset;
    for (final a in assets) {
      if (a is Map && (a['name'] as String? ?? '').contains('win')) {
        winAsset = Map<String, dynamic>.from(a);
        break;
      }
    }
    if (winAsset == null) {
      throw Exception('该版本没有Windows包（novel_analyzer_win.zip）');
    }
    final assetId = winAsset['id'];
    final assetSize = winAsset['size'] as int? ?? 0;

    // 下载zip（公共断点续传下载器：Android APK与win zip共用）
    final zipPath = '${appDir.path}\\update_new.zip';
    await _downloadAssetWithResume(
      remoteBuild: remoteBuild,
      repo: repo,
      token: token,
      assetId: assetId as int,
      assetSize: assetSize,
      filePath: zipPath,
      progressNotifier: progressNotifier,
      statusNotifier: statusNotifier,
    );

    progressNotifier.value = 1.0;
    statusNotifier.value = '下载完成，准备安装...';
    if (mounted) Navigator.pop(context);

    // 升级批处理：等1秒（本进程退出）→删旧exe目录文件→copy新文件→重启
    // 注意不能用r''原始字符串包${}——插值不生效会写出字面量"${appDir.path}\update.bat"（v187修复）
    final batPath = '${appDir.path}\\update.bat';
    final bat =
        '''
@echo off
timeout /t 2 /nobreak >nul
taskkill /f /im novel_analyzer.exe >nul 2>&1
cd /d "${appDir.path}"
xcopy /e /y "update_new\\" .
del /q update_new.zip >nul 2>&1
rmdir /s /q update_new >nul 2>&1
start "" novel_analyzer.exe
del /q update.bat
''';
    File(batPath).writeAsStringSync(bat.replaceAll('\n', '\r\n'));

    // 解压zip到update_new（用PowerShell Expand-Archive）
    final extractResult = await Process.run('powershell', [
      '-NoProfile',
      '-Command',
      'Expand-Archive -Path "' +
          zipPath +
          '" -DestinationPath "' +
          appDir.path +
          r'\' +
          'update_new" -Force',
    ]);
    if (extractResult.exitCode != 0) {
      throw Exception('解压失败: ${extractResult.stderr}');
    }

    // 启动升级脚本并退出APP
    await Process.start('cmd', [
      '/c',
      batPath,
    ], mode: ProcessStartMode.detached);
    exit(0);
  }

  Future<void> _downloadAndInstall(int remoteBuild,
      {required String repo, required String token}) async {
    // 用ValueNotifier驱动进度更新
    final progressNotifier = ValueNotifier<double>(0);
    final statusNotifier = ValueNotifier<String>('准备下载...');

    // 显示下载进度对话框
    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AlertDialog(
        title: const Text('下载更新'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ValueListenableBuilder<double>(
              valueListenable: progressNotifier,
              builder: (ctx, val, _) =>
                  LinearProgressIndicator(value: val > 0 ? val : null),
            ),
            const SizedBox(height: 8),
            ValueListenableBuilder<String>(
              valueListenable: statusNotifier,
              builder: (ctx, val, _) =>
                  Text(val, style: const TextStyle(fontSize: 13)),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () {
              Navigator.pop(ctx);
            },
            child: const Text('取消'),
          ),
        ],
      ),
    );

    try {
      // Windows版：下载novel_analyzer_win.zip→解压→升级脚本替换重启
      if (Platform.isWindows) {
        await _downloadAndUpdateWindows(
          remoteBuild,
          repo,
          token,
          progressNotifier,
          statusNotifier,
        );
        return;
      }
      // 用外部存储目录（安装器能访问），不用内部缓存
      Directory? dir = await getExternalStorageDirectory();
      if (dir == null) dir = await getTemporaryDirectory();
      final filePath = '${dir.path}/novel_analyzer_update.apk';
      final file = File(filePath);

      // 私有仓库：先用GitHub API获取asset的下载URL（需要token认证）
      statusNotifier.value = '获取下载链接...';
      final releaseResp = await http
          .get(
            Uri.parse(
              'https://api.github.com/repos/$repo/releases/tags/v$remoteBuild',
            ),
            headers: {
              'Authorization': 'token $token',
              'Accept': 'application/vnd.github.v3+json',
            },
          )
          .timeout(const Duration(seconds: 30));
      if (releaseResp.statusCode != 200) {
        throw Exception('获取版本信息失败: HTTP ${releaseResp.statusCode}');
      }
      final releaseJson = jsonDecode(releaseResp.body) as Map<String, dynamic>;
      final assets = releaseJson['assets'] as List? ?? [];
      if (assets.isEmpty) {
        throw Exception('该版本没有可下载的APK文件');
      }
      // v1058：按.apk后缀精确匹配（Release挂了apk+win zip两个asset，
      // assets[0]硬取会下到win zip——实测在线更新下到13.5MB的win包）
      final apkAssets = assets
          .where((a) => (a['name'] as String? ?? '').toLowerCase().endsWith('.apk'))
          .toList();
      if (apkAssets.isEmpty) {
        throw Exception('该版本没有APK文件（只有win包）');
      }
      final assetId = apkAssets.first['id'];
      final assetName = apkAssets.first['name'];
      final assetSize = apkAssets.first['size'] as int? ?? 0;

      // 公共断点续传下载器（Android APK与win zip共用）
      await _downloadAssetWithResume(
        remoteBuild: remoteBuild,
        repo: repo,
        token: token,
        assetId: assetId as int,
        assetSize: assetSize,
        filePath: filePath,
        progressNotifier: progressNotifier,
        statusNotifier: statusNotifier,
      );

      statusNotifier.value = '下载完成，正在安装...';
      if (mounted) Navigator.pop(context);

      // 检查文件是否存在且大小正确
      if (!file.existsSync()) {
        if (mounted)
          AppState.instance.apiLog('下载文件不存在');;
        return;
      }
      final fileSize = await file.length();
      debugPrint('APK downloaded: $filePath ($fileSize bytes)');

      // 调起系统安装器
      final result = await OpenFilex.open(filePath);
      debugPrint('OpenFilex result: ${result.type} ${result.message}');
      if (result.type != ResultType.done) {
        if (mounted)
          AppState.instance.apiLog('安装提示: ${result.message} (文件: ${(fileSize / 1024 / 1024).toStringAsFixed(1)}MB)');;
      }
    } catch (e) {
      progressNotifier.dispose();
      statusNotifier.dispose();
      if (mounted) {
        Navigator.pop(context);
        AppState.instance.apiLog('下载更新失败: $e');;
      }
    }
  }

  // ===== 预设管理 =====
  // v987：应用预设先选目标页面——各功能页⚙独立配置，用户决定应用到哪（可多选）
  static const Map<String, String> _presetTargets = {
    'main': '主页',
    'writing': '创作',
    'detect': '正文/检测',
    'wb': '世界书',
    'scene': '场景',
    'arc': '弧线',
    'analysis': '分析',
    'chat': '聊天',
  };

  void _applyPreset(AppState state, Preset preset) {
    final selected = <String>{};
    showDialog(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setD) => AlertDialog(
          title: Text('应用预设「${preset.name}」到'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              for (final e in _presetTargets.entries)
                CheckboxListTile(
                  dense: true,
                  title: Text(e.value, style: const TextStyle(fontSize: 14)),
                  value: selected.contains(e.key),
                  onChanged: (v) => setD(() =>
                      v == true ? selected.add(e.key) : selected.remove(e.key)),
                ),
            ],
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('取消')),
            FilledButton(
              onPressed: selected.isEmpty
                  ? null
                  : () {
                      Navigator.pop(ctx);
                      final config = preset.toApiConfig();
                      for (final sec in selected) {
                        state.saveApiConfig(sec, config);
                      }
                      final names = selected.map((k) => _presetTargets[k]).join('、');
                      AppState.instance.apiLog('✓ 已应用预设「${preset.name}」到$names');
                      if (mounted) {
                        ScaffoldMessenger.of(context).showSnackBar(
                          SnackBar(content: Text('✓ 已应用到$names')),
                        );
                      }
                    },
              child: const Text('应用'),
            ),
          ],
        ),
      ),
    );
  }

  // v988：返回是否真删了——调用方await后setD刷新列表（v986的setD在点击瞬间
  // 就跑了，真正删除完成后反而没刷新=用户看到的"删除不消失"）
  Future<bool> _deletePreset(AppState state, Preset preset) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('删除预设'),
        content: Text('确定删除预设「${preset.name}」？'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          TextButton(
            style: TextButton.styleFrom(foregroundColor: Colors.red),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (ok != true) return false;
    state.presets.removeWhere((p) => p.name == preset.name);
    await state.savePresets();
    return true;
  }
}
