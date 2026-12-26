import 'dart:async';
import 'dart:convert';
import 'dart:io' show Platform;
import 'dart:typed_data';
import 'package:flutter/services.dart' show Clipboard, ClipboardData;

import 'package:flutter/material.dart';

import '../widgets/slice_viewer_sheet.dart';
import '../utils/task_scope.dart'; // v1732：任务来源打标（终端分页+多页并发）
import '../models/world_book.dart' show WBEntry;
import 'package:provider/provider.dart';
import 'package:share_plus/share_plus.dart'; // v1898：查看器导出txt

import '../services/file_picker_service.dart';
import '../utils/encoding_detector.dart';
import '../utils/app_version.dart';
import '../state/app_state.dart';
import '../models/writing.dart';
import '../models/arc.dart'; // v792
import '../models/api_config.dart';
import '../services/api_service.dart' show ApiResult, ZhuqueSeg;
import '../utils/prompt_builder.dart';
import '../widgets/v_scroll_bar.dart'; // v792
import '../utils/prompt_preview.dart';
import '../utils/text_cleaner.dart';
import '../widgets/api_config_panel.dart';
import '../utils/v469_style.dart';
import '../widgets/api_log_panel.dart';
import '../widgets/v119_ui.dart';
import '../widgets/req_field.dart';
import '../widgets/content_font.dart';

class WritingPage extends StatefulWidget {
  const WritingPage({super.key});

  @override
  State<WritingPage> createState() => _WritingPageState();
}

class _WritingPageState extends State<WritingPage>
    with AutomaticKeepAliveClientMixin {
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

  /// inline浏览当前正文（v469单页样式：不跳页，创作页内展开）
  String? _viewerKey;
  WritingItem? _viewerOverride; // v377b：历史版本只读查看（不在writings列表里，key查不到）
  double _viewerFontSize = 15;

  /// v1902：查看器字号持久化（global/writing_viewer_style.json）
  void _saveViewerFontSize() {
    try {
      AppState.instance.storage.writeGlobalJson('writing_viewer_style', {
        'fs': _viewerFontSize,
      });
    } catch (_) {}
  }
  bool _viewerEditing = false;
  final TextEditingController _viewerCtrl = TextEditingController();
  // v1225：朱雀检测迁入正文Tab（v1222-v1223放阅读器=测原著无意义，用户纠偏）
  // key=_viewerKey；着色走行文本匹配（渲染层text2经修复与content偏移不对齐）
  final Map<String, List<ZhuqueSeg>> _zhuqueResults = {};
  bool _zhuqueBusy = false;

  // 单分镜操作：编辑中的分镜key（wkey_shotIdx）+生成中标志
  String? _shotEditKey;
  bool _shotGenBusy = false;
  final TextEditingController _shotEditCtrl = TextEditingController();
  // 保存按钮反馈：true=显示"✓已保存"（1.5s后自动还原）
  bool _viewerSavedFlash = false;
  bool _shotSavedFlash = false;

  /// 按分镜头切块（分镜N：独立行+9维度行+正文段，到下一分镜头）
  List<({int idx, String header, int start, int end})> _splitShots(
    String content,
  ) {
    // v256：分镜头形态容忍+括号/【】/#装饰（（分镜1：/【分镜1】/分镜1：）
    // v265：\s*→[^\S\n]*——\s*吃换行符导致块头匹配吞掉分镜头前的空行
    // （^锚到空行+\s*吞\n落到"分镜"上），块从空行开始→structEnd行0=空行
    // 行1=真分镜头（非维度行→break）→keptStruct空→单分镜生成把整块
    // 结构删光只留新正文（用户v264实测症状）
    final re = RegExp(
      r'^[^\u4e00-\u9fa5\n]*[\[（(【]*#*[^\S\n]*[\[（(【]?分[镜景](头)?[^\S\n]*(\d+[^\S\n]*[\]）)】]?[^\S\n]*[：:]?|[\]）)】]?[^\S\n]*[：:])',
      multiLine: true,
    );
    final ms = re.allMatches(content).toList();
    final out = <({int idx, String header, int start, int end})>[];
    for (var i = 0; i < ms.length; i++) {
      final m = ms[i];
      final end = i + 1 < ms.length ? ms[i + 1].start : content.length;
      final headerLine = content.substring(m.start, m.end);
      out.add((idx: i, header: headerLine, start: m.start, end: end));
    }
    return out;
  }

  /// 分镜结构行（header+维度行）从块里提取
  /// 规则：跳过空行后，从首行（分镜头）起连续收集结构行（分镜头/维度行），遇正文段停
  /// 写回世界书用——零正文内容（正文不进世界书）
  /// v369fix：按标签提取维度行值（标签容错对齐_shotStructLines——
  /// emoji前缀/中文/英文/中英括号包装全兼容；v369首版正则要求英文标签
  /// 必现导致全空转，前置分镜节整个不出现的根因）
  String _dimValue(String block, List<String> labels) {
    final labelAlt = labels.join('|');
    final re = RegExp(
      '^[^一-鿿\\n]*($labelAlt)(\\s*[(（][A-Za-z /]+[)）])?\\s*[：:]\\s*(.+)\$',
    );
    for (final line in block.split('\n')) {
      final m = re.firstMatch(line.trim());
      if (m != null) return m.group(3)!.trim();
    }
    return '';
  }

  String _shotStructLines(String block) {
    final lines = block.split('\n');
    final struct = <String>[];
    var started = false;
    final structRe = RegExp(
      r'^[^\u4e00-\u9fa5\n]*(投放信息|投放|作者意图|意图|转场手法|转场|篇幅|文笔节奏|功能抽象|焦点|镜头类型|视角|镜头子类型|叙述|语感|笔墨|语感锚|笔墨配额|叙事功能|段落|Paras|手法)(\s*[(（][A-Za-z /]+[)）])?\s*(/\s*[A-Za-z /]+)?\s*[：:]',
    );
    final enRe = RegExp(
      r'^[^\u4e00-\u9fa5\n]*(Focus|Shot Type|POV|Info|Intent|Transition|Length|Prose Style|Abstract|Voice|Ink|Trick)\s*[：:]',
      caseSensitive: false,
    );
    for (var i = 0; i < lines.length; i++) {
      final t = lines[i].trim();
      if (t.isEmpty && !started) continue; // 头部空行跳过
      if (!started) {
        // 首个非空行必须是分镜头行（分镜N：/【分镜N】/（分镜1：…）
        /// 括号形态——v256：AI把结构行括号包装（(分镜1：xxx)），此前
        /// 匹配失败→struct空→保存后不写回世界书）
        if (t.contains('分镜') &&
            RegExp(
              r'^[^\u4e00-\u9fa5\n]*[\[（(【]?分[镜景](头)?\s*\d*\s*[\]）)】]?\s*[：:]?',
            ).hasMatch(t)) {
          // 剥外层括号包装（（分镜1：xxx）→分镜1：xxx）
          var headLine = lines[i];
          if (RegExp(r'^[（(]').hasMatch(t) && RegExp(r'[）)]\s*$').hasMatch(t)) {
            headLine = t.substring(1, t.length - 1).trim();
          }
          struct.add(headLine);
          started = true;
        } else {
          break; // 块头不是分镜头行（异常结构），放弃提取
        }
        continue;
      }
      // 已开始：维度行继续收，空行跳过，正文段停
      // v259/v262：污染"维度行"=正文以维度值身份藏身，视为正文段停止收
      // 集——防止污染结构写回世界书（污染闭环源头）。阈值=共享判定
      var dimVal = '';
      final dm = structRe.firstMatch(t) ?? enRe.firstMatch(t);
      if (dm != null) {
        dimVal = t.substring(dm.end).trim();
      }
      if ((structRe.hasMatch(t) || enRe.hasMatch(t)) &&
          !TextCleaner.dimValuePolluted(dimVal)) {
        struct.add(lines[i]);
      } else if (t.isNotEmpty) {
        break; // 首个正文段后停（含污染行）
      }
    }
    return struct.join('\n');
  }

  /// 分镜结构写回世界书（整块替换：分镜N：+9维度行，边界到下一分镜行）
  bool _writeShotBackToWB(
    AppState state,
    WritingItem w,
    int shotIdx,
    String newStruct,
  ) {
    final wb = state.worldBook;
    if (wb == null) {
      _addLog('⚠️ 世界书为空，写回跳过');
      return false;
    }
    // v259/v262：写回防火墙终检（共享判定）——newStruct任何行的维度值
    // 污染（正文以维度值身份藏身），拒绝写回防污染世界书（闭环源头堵断）
    for (final line in newStruct.split('\n')) {
      final t = line.trim();
      final dm = RegExp(
        r'^[^\u4e00-\u9fa5\n]*(投放信息|投放|作者意图|意图|转场手法|转场|篇幅|文笔节奏|功能抽象|焦点|镜头类型|视角|镜头子类型|叙述|语感|笔墨|语感锚|笔墨配额|叙事功能|段落|Paras|手法|Focus|Shot Type|POV|Info|Intent|Transition|Length|Prose Style|Abstract|Voice|Ink|Trick)(\s*[(（][A-Za-z /]+[)）])?\s*[：:]\s*(.*)$',
      ).firstMatch(t);
      if (dm != null && TextCleaner.dimValuePolluted(dm.group(3) ?? '')) {
        _addLog('⚠️ 分镜${shotIdx + 1}结构维度值疑似正文混入（${(dm.group(1) ?? '')}），拒绝写回世界书');
        return false;
      }
    }
    final arcKey = w.arcKey;
    final sceneTag = '${w.arcKey}_${w.sceneIdx}';
    // 匹配条目数诊断
    var arcMatched = 0;
    for (final e in wb.entries.values) {
      if (e.arcKey != arcKey) continue;
      arcMatched++;
      // 单条目结构（v135+）或旧场景散条目
      final isArcEntry = e.sceneTag == null || e.sceneTag!.isEmpty;
      if (!isArcEntry && e.sceneTag != sceneTag) continue;
      // v276：读侧拆粘连（历史bug写入的"维度行…分镜N："粘连形态——
      // 拆行修复偏移计算，修复后的内容随本次saveWorldBook持久化）
      final content = TextCleaner.repairGluedShotEntry(e.content);
      // 定位场景块（旧散条目=整个content）
      int searchFrom = 0, searchTo = content.length;
      if (isArcEntry) {
        final sm = RegExp('场景\\s*${w.sceneIdx + 1}\\s*[：:]')
            .firstMatch(content);
        if (sm == null) {
          _addLog('⚠️ 条目里定位不到场景${w.sceneIdx + 1}头（场景块丢失？）');
          continue;
        }
        final nextRe = RegExp(
          r'场景\s*\d+\s*[：:]|【世界观设定】|【人设】|【矛盾冲突】|【伏笔】|【弧线功能】|【不可逆变化】|【情绪曲线】|【作者脑洞】',
        );
        final nm = nextRe
            .allMatches(content)
            .where((m) => m.start >= sm.end)
            .toList();
        searchFrom = sm.end;
        searchTo = nm.isEmpty ? content.length : nm.first.start;
      }
      final block = content.substring(searchFrom, searchTo);
      final shotRe = RegExp(
        // v265：\s*→[^\S\n]*与_splitShots同步（不吃换行，定位一致）
        r'^[^\u4e00-\u9fa5\n【】\[\]#*]*#*[^\S\n]*[\[【]?分[镜景](头)?[^\S\n]*(\d+[^\S\n]*[\]】]?[^\S\n]*[：:]?|[\]】]?[^\S\n]*[：:])',
        multiLine: true,
      );
      final allShots = shotRe.allMatches(block).toList();
      // 分镜定位：编号优先，超界按出现顺序（group(2)=编号/冒号段，从中剥数字）
      RegExpMatch? target;
      for (final m in allShots) {
        final numStr = RegExp(r'\d+').firstMatch(m.group(2) ?? '')?.group(0);
        if (int.tryParse(numStr ?? '') == shotIdx + 1) {
          target = m;
          break;
        }
      }
      target ??= shotIdx < allShots.length ? allShots[shotIdx] : null;
      if (target == null) {
        _addLog(
          '⚠️ 场景${w.sceneIdx + 1}块内定位不到分镜${shotIdx + 1}（块内${allShots.length}个分镜）',
        );
        continue;
      }
      // 目标分镜块边界：该分镜行起点→下一分镜行/场景块尾（v153多行结构整块替换）
      final tStart = target.start;
      final nexts = shotRe
          .allMatches(block)
          .where((m) => m.start > tStart)
          .toList();
      final endAbs = nexts.isEmpty ? searchTo : searchFrom + nexts.first.start;
      // 编辑框结构行原样写回（多行：分镜头行+维度行，无转换）
      final structLines = newStruct
          .split('\n')
          .map((l) => l.trim())
          .where((l) => l.isNotEmpty)
          .toList();
      if (structLines.isEmpty) {
        _addLog('⚠️ 编辑框结构为空，写回跳过');
        return false;
      }
      final edited = structLines.join('\n');
      // v261：维度数降级守卫——新结构维度行数少于世界书原分镜块的维度
      // 行数=写回会让世界书丢维度（粘行内容被_shotStructLines提前截断
      // 的形态：正文粘维度行→收集停→结构缺尾部维度），拒绝写回防降级
      final dimLineRe = RegExp(
        r'^[^\u4e00-\u9fa5\n]*(投放信息|投放|作者意图|意图|转场手法|转场|篇幅|文笔节奏|功能抽象|焦点|镜头类型|视角|镜头子类型|叙述|语感|笔墨|语感锚|笔墨配额|叙事功能|段落|Paras|手法|Focus|Shot Type|POV|Info|Intent|Transition|Length|Prose Style|Abstract|Voice|Ink|Trick)(\s*[(（][A-Za-z /]+[)）])?\s*[：:]',
      );
      int dimCount(List<String> ls) =>
          ls.where((l) => dimLineRe.hasMatch(l.trim())).length;
      final origBlock = content.substring(searchFrom + tStart, endAbs);
      final origDims = dimCount(origBlock.split('\n'));
      final newDims = dimCount(structLines);
      if (newDims < origDims) {
        _addLog('⚠️ 分镜${shotIdx + 1}新结构${newDims}条维度<世界书原有${origDims}条（疑似正文粘行截断），拒绝写回防丢维度');
        return false;
      }
      // v276：尾部换行修复——替换区间[分镜N行→分镜N+1行start)包含分镜
      // N+1行前的换行符，join不带尾换行=换行被吃掉→下一分镜头粘到末条
      // 维度行（用户实测'分镜2的字跟到了分镜1的内容末尾'+编辑框
      /// '功能抽象:…aaa分镜2:'粘连形态）。补'\n'恢复分隔
      e.content =
          content.substring(0, searchFrom + target.start) +
          edited +
          '\n' +
          content.substring(endAbs);
      state.saveWorldBook();
      _addLog('✓ 分镜${shotIdx + 1}结构已写回世界书');
      return true;
    }
    _addLog(
      arcMatched == 0
          ? '⚠️ 世界书里没有arcKey=$arcKey的条目（写回失败）'
          : '⚠️ 分镜${shotIdx + 1}未在世界书条目中找到',
    );
    return false;
  }

  /// 全文保存：分镜结构行变化写回世界书+全文写json+纯正文写txt
  /// 返回写回世界书的分镜数
  int _saveFullWriting(AppState state, WritingItem w, String oldContent) {
    var written = 0;
    // diff每个分镜块：编辑前后的结构行不同→写回世界书
    final oldShots = _splitShots(oldContent);
    final newShots = _splitShots(w.content);
    final n = newShots.length < oldShots.length
        ? newShots.length
        : oldShots.length;
    for (var i = 0; i < n; i++) {
      final oldStruct = _shotStructLines(
        oldContent.substring(oldShots[i].start, oldShots[i].end),
      );
      final newStruct = _shotStructLines(
        w.content.substring(newShots[i].start, newShots[i].end),
      );
      if (oldStruct.trim() != newStruct.trim() && newStruct.trim().isNotEmpty) {
        if (_writeShotBackToWB(state, w, i, newStruct)) written++;
      }
    }
    // 正文+全文持久化：json（完整对象）+txt（纯正文）
    state.saveWritings();
    var txt = TextCleaner.indentParagraphs(
      TextCleaner.stripShotHeaders(w.content),
    ); // v874：txt正文层缩进
    final note = _txtNote(state, model: w.model, temp: w.temperature);
    if (note != null) txt = '$note\n\n$txt';
    final path = state.storage.getWritingPath(
      w.arcKey,
      w.sceneIdx,
      w.sceneName,
      w.chapterRange,
      w.version,
    );
    state.storage.writeFile(path, txt);
    return written;
  }

  /// 单分镜正文生成（分镜卡✨按钮）：只生成该分镜的正文段落，替换块内正文部分
  /// v269：弧线概述提取（逐镜上下文）——弧线条目content里的概述段
  /// （首个"场景N："前的概要文本，500字内）或独立概述条目
  String _arcSummaryForShot(AppState state, String arcKey) {
    final wb = state.worldBook;
    if (wb == null) return '';
    // 优先：弧线主条目首个场景块之前的内容（概述+九件套开头的概要）
    final arcEntry = wb.entries.values
        .where(
          (e) => e.arcKey == arcKey && (e.sceneTag == null || e.sceneTag!.isEmpty),
        )
        .toList();
    if (arcEntry.isNotEmpty) {
      final c = arcEntry.first.content;
      final sm = RegExp(r'场景\s*\d+\s*[：:]').firstMatch(c);
      final head = sm == null ? c : c.substring(0, sm.start);
      // 剥九件套标记段（标记+其后内容整段删——只要首个【标记】前的
      // 叙述性概述；split只删标记不删内容会把癖好/世界观并进概述）
      final firstMark = RegExp('【[^】]{2,12}】').firstMatch(head);
      final summary = (firstMark == null ? head : head.substring(0, firstMark.start)).trim();
      return summary;
    }
    // 兜底：独立概述条目（"弧线N概述"）
    final ov = wb.entries.values
        .where(
          (e) =>
              (e.arcKey ?? '').isEmpty &&
              (e.comment?.contains('概述') ?? false) &&
              ((e.key.contains('弧线$arcKey')) ||
                  (e.comment.contains('弧线$arcKey'))),
        )
        .toList();
    return ov.isEmpty ? '' : ov.first.content.trim();
  }

  /// v1109：镜检人设基准提取——弧线条目content里【人设】标记块（OOC判定
  /// 参照物。此前镜检第6条OOC无参照物=空判，用户实测严重OOC点名全链强化）
  String _personaBlockForCheck(AppState state, String arcKey) {
    final wb = state.worldBook;
    if (wb == null) return '';
    final arcEntry = wb.entries.values
        .where(
          (e) => e.arcKey == arcKey && (e.sceneTag == null || e.sceneTag!.isEmpty),
        )
        .toList();
    if (arcEntry.isEmpty) return '';
    final c = arcEntry.first.content;
    final i = c.indexOf('【人设】');
    if (i < 0) return '';
    var rest = c.substring(i);
    final nxt = RegExp(r'\n\s*【').firstMatch(rest.substring(4));
    if (nxt != null) rest = rest.substring(0, 4 + nxt.start);
    return rest.trim();
}

  /// v269：笔墨癖好提取（逐镜上下文）——弧线条目content里【笔墨癖好】
  /// 标记行后的内容（痴迷点/快进点/啰嗦点，300字内）
  String _inkHabitForShot(AppState state, String arcKey) {
    final wb = state.worldBook;
    if (wb == null) return '';
    final arcEntry = wb.entries.values
        .where(
          (e) => e.arcKey == arcKey && (e.sceneTag == null || e.sceneTag!.isEmpty),
        )
        .toList();
    if (arcEntry.isEmpty) return '';
    final c = arcEntry.first.content;
    final m = RegExp('【笔墨癖好】').firstMatch(c);
    if (m == null) return '';
    // 到下一个【标记】或文末
    final nm = RegExp('【[^】]{2,12}】').allMatches(c).where((x) => x.start > m.end).toList();
    final seg = c.substring(m.end, nm.isEmpty ? c.length : nm.first.start).trim();
    return seg;
  }

  /// v640：文风指纹提取（逐镜上下文）——弧线条目content里【文风指纹】
  /// 标记行后的量化指标（平均句长/短句占比/动词密度/对话占比…），200字内
  String _styleDnaForShot(AppState state, String arcKey) {
    final wb = state.worldBook;
    if (wb == null) return '';
    final arcEntry = wb.entries.values
        .where(
          (e) => e.arcKey == arcKey && (e.sceneTag == null || e.sceneTag!.isEmpty),
        )
        .toList();
    if (arcEntry.isEmpty) return '';
    final c = arcEntry.first.content;
    final m = RegExp('【文风指纹】').firstMatch(c);
    if (m == null) return '';
    final nm = RegExp('【[^】]{2,12}】').allMatches(c).where((x) => x.start > m.end).toList();
    final seg = c.substring(m.end, nm.isEmpty ? c.length : nm.first.start).trim();
    return seg.length > 200 ? seg.substring(0, 200) : seg;
  }

  /// v642：步进分块结果切分——按"分镜N："标记切段，逐段剥结构行取正文
  List<String> _splitChunkProse(String resp, int expect) {
    final t = resp.trim();
    if (t.isEmpty) return const [''];
    final segRe = RegExp(r'(?=分[镜景]\s*\d+\s*[：:])');
    final segs = t.split(segRe).where((x) => x.trim().isNotEmpty).toList();
    if (segs.length <= 1) {
      // AI没按结构输出——整段当单镜正文处理
      final whole = TextCleaner.stripShotHeaders(
        TextCleaner.stripDecorativeEmoji(
          TextCleaner.stripWrapQuotes(t),
        ),
      ).trim();
      return [whole];
    }
    final out = <String>[];
    for (final seg in segs) {
      final prose = TextCleaner.stripShotHeaders(
        TextCleaner.stripDecorativeEmoji(
          TextCleaner.stripWrapQuotes(
            TextCleaner.normalizeAiOutput(seg),
          ),
        ),
      ).trim();
      if (prose.isNotEmpty) out.add(prose);
    }
    if (out.length != expect) {
      _addLog('⚠️ 切分${out.length}段≠预期$expect镜——按序对应，缺口当空镜（可补缺失）');
    }
    return out;
  }

  /// v268→v271：补缺失分镜（增量生成）——逐镜生成失败停机/中止后，
  /// 已保存的创作里结构在正文空的分镜逐个补齐。v271改循环扫描式：
  /// 此前一次性预计算missing索引，但每镜生成后w.content被替换（长度/
  /// 块边界变化），后续镜_genSingleShot里shotIdx>=shots.length静默
  /// return无日志=用户实测'补分镜实际没工作，终端就显示补完了'。
  /// 改为每镜后重新扫描找下一个缺失镜（索引永远对当前content），
  /// 连续2镜无进展（生成失败/替换无效）自动停止防死循环
Future<void> _fillMissingShots(AppState state, WritingItem w) => TaskScope.run('writing', () => _fillMissingShotsZoned(state, w)); // v1732：任务来源打标（终端分页+多页并发）
/// v1732：被上方 [TaskScope.run] 包装器调用——整条异步链在任务来源zone内
  Future<void> _fillMissingShotsZoned(AppState state, WritingItem w) async {
    if (_shotGenBusy || _isGenerating) return;
    state.api.clearAbort();
    state.userAborted = false;
    // 当前content的缺失镜定位（每次重扫）
    int? findMissing() {
      final shots = _splitShots(w.content);
      for (var i = 0; i < shots.length; i++) {
        final block = w.content.substring(shots[i].start, shots[i].end);
        final struct = _shotStructLines(block).trim();
        if (struct.isNotEmpty && block.trim() == struct) return i;
      }
      return null;
    }

    final total = _splitShots(w.content).length;
    if (findMissing() == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('没有缺失正文的分镜'), duration: Duration(seconds: 1)),
      );
      return;
    }
    _addLog('补缺失开始（共$total镜，逐镜扫描增量生成）');
    setState(() => _shotGenBusy = true);
    var done = 0;
    // v274：跳过表——失败镜不再卡死整轮（findMissing返回第一个缺失，
    // 某镜反复失败=循环原地空转2次全停=用户实测'前面有的分镜没生成，
    // 后面有的先生成'的中部空洞+乱序观感）。无进展镜进跳过表，补后面的，
    /// 结束时报告哪些镜没补上（可重进补缺失再试或单镜补）
    final skipped = <int>[];
    int? findMissingNotSkipped() {
      final shots = _splitShots(w.content);
      for (var i = 0; i < shots.length; i++) {
        if (skipped.contains(i)) continue;
        final block = w.content.substring(shots[i].start, shots[i].end);
        final struct = _shotStructLines(block).trim();
        if (struct.isNotEmpty && block.trim() == struct) return i;
      }
      return null;
    }

    try {
      while (true) {
        if (state.api.isAborted || state.userAborted) {
          _addLog('⏹ 补缺失中止（已补$done镜）');
          break;
        }
        final target = findMissingNotSkipped();
        if (target == null) {
          if (skipped.isEmpty) {
            _addLog('✅ 补缺失全部完成（共补$done镜）');
          } else {
            _addLog('✅ 补缺失结束：成功$done镜，失败${skipped.length}镜（分镜${skipped.map((x) => x + 1).join('/')}——可再点补缺失重试或单镜生成）');
          }
          break;
        }
        final beforeLen = w.content.length;
        setState(() => _shotGenBusy = true); // 单镜finally会清，每镜重置
        await _genSingleShot(state, w, target, skipBusyCheck: true);
        final changed = w.content.length != beforeLen;
        if (changed) {
          done++;
        } else {
          // 无进展=该镜失败（API错误/定位失败）——跳过补后面的，不再卡死
          skipped.add(target);
          _addLog('⚠️ 分镜${target + 1}补生成失败，跳过（已补$done镜，剩余继续）');
        }
      }
    } finally {
      if (mounted) setState(() => _shotGenBusy = false);
    }
  }

Future<void> _genSingleShot( AppState state, WritingItem w, int shotIdx, { bool skipBusyCheck = false, }) => TaskScope.run('writing', () => _genSingleShotZoned(state, w, shotIdx, skipBusyCheck: skipBusyCheck)); // v1732：任务来源打标（终端分页+多页并发）
/// v1732：被上方 [TaskScope.run] 包装器调用——整条异步链在任务来源zone内
  Future<void> _genSingleShotZoned(     AppState state,     WritingItem w,     int shotIdx, {     bool skipBusyCheck = false,   }) async {
    if (!skipBusyCheck && (_shotGenBusy || _isGenerating)) return;
    final shots = _splitShots(w.content);
    if (shotIdx >= shots.length) {
      _addLog('⚠️ 分镜${shotIdx + 1}定位不到（正文切出${shots.length}镜）——跳过');
      return;
    }
    final sh = shots[shotIdx];
    final block = w.content.substring(sh.start, sh.end);
    // v731：精简功能移除——恒全维结构
    final structText = _shotStructLines(block);
    // 前文衔接：本镜之前的场景内已生成正文全量注入（v375用户裁决：
    // 连戏完整优于token节省；v376撤4000上限）
    final prevTail = w.content.substring(0, sh.start);
    // v369：前置分镜概要——本镜之前各镜的focus+镜头类型（结构连戏），
    // 开头不够数有多少列多少
    final prevShots = <String>[];
    for (var pi = 0; pi < shotIdx; pi++) {
      final pBlock = w.content.substring(shots[pi].start, shots[pi].end);
      final pFocus = _dimValue(pBlock, ['焦点', 'Focus']);
      final pShot = _dimValue(pBlock, ['镜头类型', 'Shot Type']);
      if (pFocus.isNotEmpty || pShot.isNotEmpty) {
        prevShots.add('分镜${pi + 1}：${pFocus.isNotEmpty ? pFocus : '（无focus）'}｜$pShot');
      }
    }
    // 场景头（条目里的场景框架做背景）
    String sceneHeader = '弧线${w.arcKey} 场景${w.sceneIdx + 1} ${w.sceneName}';
    final wbEntry = state.worldBook?.entries.values
        .where(
          (e) =>
              e.arcKey == w.arcKey &&
              (e.sceneTag == null || e.sceneTag!.isEmpty),
        )
        .toList();
    if (wbEntry != null && wbEntry.isNotEmpty) {
      final m = RegExp('场景\\s*${w.sceneIdx + 1}\\s*[：:].*')
          .firstMatch(wbEntry.first.content);
      if (m != null) sceneHeader = m.group(0)!;
    }
    setState(() => _shotGenBusy = true);
    state.api.clearAbort(); state.userAborted = false; // 清除上次abort残留（v187：终止残留会让callApi秒回"用户中断"）
    _addLog('━━ 单独生成分镜${shotIdx + 1}正文（${w.sceneName}）');
    try {
      // v362：单镜也注入范文（此前遗漏——逐镜有单镜没有）。
      // 镜级均分已否决（无镜级锚点，均分错位不如全场景）——统一用场景切片前1000字
      final styleSample = state.writingImitateAuthor
          ? _shotTextOnly(state, w.arcKey, w.sceneIdx, shotIdx) // v752
          : '';
      if (styleSample.isNotEmpty) {
        _addLog('✓ 注入范文${styleSample.length}字（镜级切片）');
      }
      final sys = PromptBuilder.buildSingleShotWriteSystemPrompt(
        strategyBlock: _buildStrategyBlock(state, w.arcKey, w.sceneIdx),
      ) +
          state.writerStyleBlock +
          PromptBuilder.styleNoteAsk; // v879：策略库注入+v952风格卡+搭便车沉淀
      final user = PromptBuilder.buildSingleShotWriteUserPrompt(
        sceneHeader: sceneHeader,
        shotInfo: structText,
        prevTail: TextCleaner.stripShotHeaders(prevTail),
        extraPrompt: state.writingPrompt,
        arcSummary: _arcSummaryForShot(state, w.arcKey),
        inkHabit: _inkHabitForShot(state, w.arcKey),
        styleDna: _styleDnaForShot(state, w.arcKey), // v640
        styleSample: styleSample,
        prevShots: prevShots,
      );
      if (state.writingPromptPreview && mounted) {
        final ok = await PromptPreview.maybePreview(
          context,
          sysPrompt: sys,
          userPrompt: user,
          title: '单分镜正文生成词链预览 — 分镜${shotIdx + 1}',
          enabled: true,
        );
        if (!ok) {
          _addLog('已取消发送');
          return;
        }
      }
      final config = state.getApiConfig('writing');
      var result = await state.api.callApi(
        task: '自由创作·单发',  // v824任务级反馈
        systemPrompt: sys,
        userPrompt: user,
        apiConfig: config,
      );
      var retry = 0;
      while (result.statusCode == 503 && retry < 3 && !state.api.isAborted || state.userAborted) {
        retry++;
        _addLog('503模型过载，${20 * retry}s后自动重试（第$retry/3次）...');
        await Future.delayed(Duration(seconds: 20 * retry));
        if (state.api.isAborted) break;
        result = await state.api.callApi(
          systemPrompt: sys,
          userPrompt: user,
          apiConfig: config,
        );
      }
      if (!result.isSuccess) {
        _addLog('❌ 分镜${shotIdx + 1}生成失败：${result.error}');
        return;
      }
      // v259：json模式格式坏重试+剥壳抢救（同批量创作链路——上层判定接线）
      var fmtRetry = 0;
      while (config.formatMode == 'json' &&
          TextCleaner.jsonFormatBad(result.content) &&
          fmtRetry < 2 &&
          !state.api.isAborted) {
        fmtRetry++;
        _addLog('⚠️ 分镜${shotIdx + 1}输出伪JSON格式坏，10s后重试（第$fmtRetry/2次）...');
        await Future.delayed(const Duration(seconds: 10));
        if (state.api.isAborted) break;
        result = await state.api.callApi(
          systemPrompt: sys,
          userPrompt: user,
          apiConfig: config,
        );
        if (!result.isSuccess) {
          _addLog('❌ 分镜${shotIdx + 1}重试失败：${result.error}');
          return;
        }
      }
      var normalizedShot = TextCleaner.normalizeAiOutput(
        result.content,
        jsonMode: config.formatMode == 'json',
      );
      if (config.formatMode == 'json' &&
          TextCleaner.jsonFormatBad(result.content)) {
        normalizedShot = TextCleaner.salvagePseudoJson(result.content);
        _addLog('⚠️ 分镜${shotIdx + 1}格式仍坏，已剥壳抢救（内容建议抽查）');
      }
      // 替换块：header+维度行保留，正文部分换新生成（v254归一化+emoji清洗）
      // v256：①AI无视"只输出正文"时自带结构（分镜N：/维度行/括号头）——
      // 用stripShotHeaders剥干净只留纯正文（此前结构行混进body=内容膨胀
      // 重复+括号残留）②structEnd维度正则补语感/笔墨/语感锚/笔墨配额
      ///（此前缺这4项→语感笔墨行被判成正文边界→原结构行从keptStruct
      /// 截断丢失=分镜内容消失的根因）
      var body = TextCleaner.stripWrapQuotes(
        TextCleaner.decodeLiteralNewlines(
          TextCleaner.stripShotHeaders(
            TextCleaner.stripDecorativeEmoji(normalizedShot),
          ),
        ),
      );
      body = body.trim();
      final nl = block.indexOf('\n');
      // 找结构行结束位置
      var structEnd = 0;
      final lines = block.split('\n');
      // v265：前导空行跳过（结构行判定从首个非空行起——空行计入
      // structEnd保留位置，防御块头带空行的边缘形态）
      var firstContent = 0;
      while (firstContent < lines.length && lines[firstContent].trim().isEmpty) {
        firstContent++;
      }
      for (var i = 0; i < lines.length; i++) {
        final t = lines[i].trim();
        if (i < firstContent) {
          structEnd += lines[i].length + 1; // 前导空行保留
          continue;
        }
        // v259/v262：维度行isStruct加污染守卫（共享判定）——污染行
        // （正文藏身）不算结构边界，让正文保留在body里
        final dimM = RegExp(
          r'^[^\u4e00-\u9fa5\n]*(投放信息|投放|作者意图|意图|转场手法|转场|篇幅|文笔节奏|功能抽象|焦点|镜头类型|视角|镜头子类型|叙述|语感|笔墨|语感锚|笔墨配额|叙事功能|段落|Paras|手法)(\s*[(（][A-Za-z /]+[)）])?\s*(/\s*[A-Za-z /]+)?\s*[：:]\s*(.*)$',
        ).firstMatch(t);
        final dimValOk = dimM != null &&
            !TextCleaner.dimValuePolluted(dimM.group(4) ?? '');
        final isStruct = i == 0 || dimValOk;
        if (isStruct) {
          structEnd += lines[i].length + 1;
        } else {
          break;
        }
      }
      final keptStruct = structEnd > 0
          ? block.substring(0, structEnd).trimRight()
          : '';
      final newBlock = '$keptStruct\n\n$body\n\n';
      w.content =
          w.content.substring(0, sh.start) +
          newBlock +
          w.content.substring(sh.end);
      state.saveWritings();
      var txt = TextCleaner.indentParagraphs(
      TextCleaner.stripShotHeaders(w.content),
    ); // v874：txt正文层缩进
      final note = _txtNote(state, model: w.model, temp: w.temperature);
      if (note != null) txt = '$note\n\n$txt';
      final path = state.storage.getWritingPath(
        w.arcKey,
        w.sceneIdx,
        w.sceneName,
        w.chapterRange,
        w.version,
      );
      state.storage.writeFile(path, txt);
      _addLog('✓ 分镜${shotIdx + 1}正文已生成（${body.length}字）');
      if (mounted) setState(() {});
    } catch (e) {
      _addLog('分镜${shotIdx + 1}生成异常：$e');
    } finally {
      setState(() => _shotGenBusy = false);
    }
  }

  /// 单分镜块就地保存（✎编辑💾）：结构行写回世界书+正文更新写作txt
  /// 定位：编辑框首行的分镜编号优先（数据块数与渲染序错位时兜底），fallback位置索引
  void _saveShotEdit(AppState state, WritingItem w, int shotIdx) {
    final shots = _splitShots(w.content);
    if (shots.isEmpty) {
      _addLog('⚠️ 保存失败：正文里定位不到分镜块');
      setState(() => _shotEditKey = null);
      return;
    }
    // 编辑框首行分镜编号提取（"分镜N："或"【分镜N】"）
    final headNum = RegExp(r'分[镜景](头)?\s*(\d+)')
        .firstMatch(_shotEditCtrl.text.trim())
        ?.group(2);
    var targetIdx = shotIdx;
    if (headNum != null) {
      final n = int.tryParse(headNum) ?? 0;
      for (var i = 0; i < shots.length; i++) {
        final blk = w.content.substring(shots[i].start, shots[i].end);
        final blkNum = RegExp(r'分[镜景](头)?\s*(\d+)').firstMatch(blk)?.group(2);
        if (blkNum != null && int.tryParse(blkNum) == n) {
          targetIdx = i;
          break;
        }
      }
    }
    if (targetIdx >= shots.length) targetIdx = shots.length - 1;
    final sh = shots[targetIdx];
    final edited = _shotEditCtrl.text.trim();
    if (edited.isNotEmpty) {
      w.content =
          w.content.substring(0, sh.start) +
          edited +
          '\n\n' +
          w.content.substring(sh.end);
      state.saveWritings();
      var txt = TextCleaner.indentParagraphs(
      TextCleaner.stripShotHeaders(w.content),
    ); // v874：txt正文层缩进
      final note3 = _txtNote(state, model: w.model, temp: w.temperature);
      if (note3 != null) txt = '$note3\n\n$txt';
      final path = state.storage.getWritingPath(
        w.arcKey,
        w.sceneIdx,
        w.sceneName,
        w.chapterRange,
        w.version,
      );
      state.storage.writeFile(path, txt);
      // 结构行写回世界书（编辑框首行=分镜头，随后维度行）
      final structText = _shotStructLines(edited);
      final wbOk = structText.trim().isEmpty
          ? false
          : _writeShotBackToWB(state, w, targetIdx, structText);
      _addLog(
        '✓ 分镜${targetIdx + 1}已保存（正文txt${wbOk ? '+结构写回世界书' : '（结构无变化或定位失败）'}）',
      );
      if (mounted) {
        setState(() => _shotSavedFlash = true);
        Future.delayed(const Duration(milliseconds: 1500), () {
          if (mounted) setState(() => _shotSavedFlash = false);
        });
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('分镜${targetIdx + 1}已保存${wbOk ? '（结构已写回世界书）' : ''}'),
            duration: const Duration(milliseconds: 1200),
          ),
        );
      }
    }
    setState(() => _shotEditKey = null);
  }

  @override
  bool get wantKeepAlive => true; // 页面滑出PageView时保持State：生成任务不中断/表单不清空

  bool _isGenerating = false;
  String _statusText = '';
  final List<String> _logs = [];
  int _viewMode = 0; // 0=场景创作 1=草稿（原已创作，v644改名）
  bool _toolbarCollapsed = false; // v992：顶栏按键折叠——收起第二/三行
  // 正在创作的场景key（arcKey_si），显示行内进度
  final Set<String> _activeKeys = {};
  // 展开的弧线
  final Set<String> _expandedArcs = {};
  // v288：场景创作字号（本页独立；已创作查看器有自己的_viewerFontSize不动）
  double _fontScale = 1.0;

  @override
  final ScrollController _sceneListCtl = ScrollController(); // v792：主列表滚动
  final ScrollController _writingsListCtl =
      ScrollController(); // v1911：已创作列表滚动条
  final ScrollController _viewerBodyCtl =
      ScrollController(); // v1911：查看器正文滚动条
  Timer? _scrollSaveTimer;

  void initState() {
    super.initState();
    // v1902：查看器字号持久化（TA 23:46：每次重开回15）——阅读器v351早有，
    // 这里补齐同款机制
    try {
      final st = AppState.instance.storage.readGlobalJson('writing_viewer_style');
      if (st is Map && st['fs'] is num) {
        _viewerFontSize = (st['fs'] as num).toDouble().clamp(10, 28);
      }
    } catch (_) {}
    // v843：注册agent创作钩子——聊天经确认后远程触发单场景续写
    Future.microtask(() {
      final st = context.read<AppState>();
      st.continueWriteStarter =
          (String arcKey, int si) => _createSceneWriting(st, arcKey, si, batch: true);
    });
    ContentFont.load('writing_scene').then((v) {
      if (mounted) setState(() => _fontScale = v);
    });
    // v792：创作页浏览位置持久化（书级，对齐续写页v784）
    _sceneListCtl.addListener(() => _scheduleScrollSave(_sceneListCtl));
    // v1074：弧线展开状态持久化（重启记住展开的弧线；无存档保持全收起）
    final savedFolds =
        (AppState.instance.storage
                    .readFile('${AppState.instance.storage.bookPath}writing_arc_folds.flag') ??
                '')
            .split(',')
            .where((e) => e.isNotEmpty)
            .toSet();
    _expandedArcs.addAll(savedFolds);
    WidgetsBinding.instance.addPostFrameCallback(
        (_) => _restoreScroll(retries: 8)); // v1074：1.2s不够大书挂载，放宽3.2s
  }

  /// v1074：弧线展开状态持久化
  void _saveArcFolds() {
    AppState.instance.storage.writeFile(
      '${AppState.instance.storage.bookPath}writing_arc_folds.flag',
      _expandedArcs.join(','),
    );
  }

  void _scheduleScrollSave(ScrollController ctl) {
    if (!ctl.hasClients) return;
    _scrollSaveTimer?.cancel();
    _scrollSaveTimer = Timer(const Duration(milliseconds: 500), () {
      final st = AppState.instance;
      st.storage.writeFile(
        '${st.storage.bookPath}writing_scene_off.flag',
        ctl.offset.toStringAsFixed(0),
      );
    });
  }

  void _restoreScroll({required int retries}) {
    final st = AppState.instance;
    final v = double.tryParse(
        st.storage.readFile('${st.storage.bookPath}writing_scene_off.flag') ??
            '');
    if (v == null) return;
    if (!_sceneListCtl.hasClients) {
      if (retries > 0) {
        Future.delayed(
            const Duration(milliseconds: 400),
            () => _restoreScroll(retries: retries - 1));
      }
      return;
    }
    final target = v.clamp(0.0, _sceneListCtl.position.maxScrollExtent);
    if ((_sceneListCtl.offset - target).abs() > 1) {
      _sceneListCtl.jumpTo(target);
    }
  }

  void _addLog(String msg) {
    setState(() {
      _logs.add(msg);
      if (_logs.length > 100) _logs.removeAt(0);
    });
    AppState.instance.apiLog(msg); // 页面日志同步全局终端（信息出口合一）
  }

  @override
  void dispose() {
    // v1068：销毁前立即落盘（防抖窗口内切书/回收=丢最后位置）
    if (_sceneListCtl.hasClients) {
      AppState.instance.storage.writeFile(
        '${AppState.instance.storage.bookPath}writing_scene_off.flag',
        _sceneListCtl.offset.toStringAsFixed(0),
      );
    }
    _scrollSaveTimer?.cancel();
    _sceneListCtl.dispose();
    _writingsListCtl.dispose();
    _viewerBodyCtl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    super.build(context); // AutomaticKeepAlive必须
    final state = context.watch<AppState>();
    final writings = state.writings.values.toList()
      ..sort((a, b) => (b.createdAt ?? DateTime.fromMillisecondsSinceEpoch(0))
          .compareTo(a.createdAt ??
              DateTime.fromMillisecondsSinceEpoch(0))); // v761：时间倒序最新最上
    final arcs = _writingArcs(state);

    return Scaffold(
      body: SafeArea(
        bottom: false,
        child: Column(
          children: [
            // v357：顶栏两行——第一行操作键，第二行四个开关（颜色表开关态）
            Padding(
              padding: const EdgeInsets.fromLTRB(8, 4, 8, 0),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                Expanded(
                  child: Wrap(
                  spacing: 5,
                  runSpacing: 4,
                  children: [
                  // v1567：API键并入工具行（省一行，Wrap自动换行）
                  ApiModelButton(config: state.writingApi, section: 'writing', title: 'API设置 · 创作'),
                  MiniButton(
                    label: '批量',
                    primary: false, // v1560统一描边：颜色只留给开关态胶囊
                    onTap: _isGenerating || arcs.isEmpty
                        ? null
                        : () => _showBatchDialog(state),
                  ),
                  // v288：场景创作字号（已创作查看器有自己的A-/A+不受影响）
                  ContentFontButtons(
                    pageKey: 'writing_scene',
                    scale: _fontScale,
                    onChanged: (v) {
                      setState(() => _fontScale = v);
                      ContentFont.save('writing_scene', v);
                    },
                  ),
                  CapsuleSegment<int>(
                  options: const [
                    SegOption(0, '撰写'),
                    SegOption(1, '草稿'),
                  ],
                  selected: _viewMode,
                  onChanged: (v) {
                      // v1088：切走时场景列表整棵移出树（position detach=丢位置）
                      // ——切走前立即落盘当前offset，切回撰写时postFrame恢复
                      if (_viewMode == 0 && _sceneListCtl.hasClients) {
                        final st = AppState.instance;
                        st.storage.writeFile(
                          '${st.storage.bookPath}writing_scene_off.flag',
                          _sceneListCtl.offset.toStringAsFixed(0),
                        );
                      }
                      _scrollSaveTimer?.cancel();
                      setState(() {
                        _viewMode = v;
                        _viewerKey = null; // 切视图收起viewer
                        _viewerEditing = false;
                        _viewerOverride = null;
                      });
                      if (v == 0) {
                        WidgetsBinding.instance.addPostFrameCallback(
                            (_) => _restoreScroll(retries: 8));
                      }
                  },
                ),
                  // v1568：折叠键去外框并入Wrap末尾（省宽度让撰写|草稿上首行）
                  GestureDetector(
                    onTap: () =>
                        setState(() => _toolbarCollapsed = !_toolbarCollapsed),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 2),
                      child: Text(
                        _toolbarCollapsed ? '▼' : '▲',
                        style: TextStyle(
                            fontSize: 14, color: V469Style.textSec),
                      ),
                    ),
                  ),
                  ],
                  ),
                ),
                ],
              ),
            ),
            // v357：第二行开关——颜色表开关态（亮=开/灰=关），紧凑单行（v992可折叠）
            if (!_toolbarCollapsed)
            Padding(
              padding: const EdgeInsets.fromLTRB(8, 4, 8, 2),
              // v1553：Align左对齐（顶层Column默认center会居中Wrap）
              child: Align(
                alignment: Alignment.centerLeft,
                child: Wrap(
                  spacing: 5,
                  runSpacing: 6,
                  children: [
                  // v1571：模式二选一提到折叠栏第一位（用户裁决）
                  // v814：顶层模式二选一（用户定稿）——改编创作/续写创作，无第三态，默认改编创作
                  // v999：模式二选一粘连对（用户定稿：去"创作"字样+二选一粘连）
                  _ModePair(
                    isXu: state.writingFreeMode && state.writingFreeContinue,
                    onSelectAdapt: () {
                      state.setWritingFreeMode(false);
                      state.setWritingFreeContinue(false);
                      _addLog('🔀 创作模式→改编（条目链：语料不注入，原著切片只作文风参考）');
                    },
                    onSelectXu: () {
                      state.setWritingFreeMode(true);
                      state.setWritingFreeContinue(true);
                      _addLog('🔀 创作模式→续写（独立续写链：续写语料+衔接锚点+原著切片）');
                    },
                  ),
                  MiniButton(
                    label: '逐镜',
                    primary: state.writingShotByShot,
                    // v1895：补本地setState——TA实测notify后顶栏不刷新（要点
                    // 弧线折叠才见状态变），双保险强制本页重建
                    onTap: () => setState(() => state.setWritingShotByShot(
                          !state.writingShotByShot,
                        )),
                  ),
                  writerStyleButton(context, state), // v952：作家风格选择
                  MiniButton(
                    label: '原范文',
                    primary: state.writingImitateAuthor,
                    onTap: () => setState(() => state.setWritingImitateAuthor(
                          !state.writingImitateAuthor,
                        )),
                  ),
                  // v1067：末篇范文（仅续写模式）——范文=场景页最后一个场景正文切片
                  if (state.writingFreeContinue)
                    MiniButton(
                      label: '末篇范文',
                      primary: state.writingLastSceneSample,
                      onTap: () => setState(() =>
                          state.setWritingLastSceneSample(
                            !state.writingLastSceneSample,
                          )),
                    ),
                  MiniButton(
                    label: '防抄',
                    primary: state.writingPlagiarismCheck,
                    onTap: () => setState(() =>
                        state.setWritingPlagiarismCheck(
                          !state.writingPlagiarismCheck,
                        )),
                  ),
                  MiniButton(
                    label: '去AI味',
                    primary: state.writingDeAi,
                    onTap: () => setState(() =>
                        state.setWritingDeAi(!state.writingDeAi)),
                  ),
                  MiniButton(
                    label: '校验',
                    primary: state.writingPostCheck,
                    onTap: () => setState(() => state.setWritingPostCheck(
                          !state.writingPostCheck,
                        )),
                  ),
                  MiniButton(
                    label: '词链',
                    primary: state.writingPromptPreview,
                    onTap: () => setState(() => state.setWritingPromptPreview(
                          !state.writingPromptPreview,
                        )),
                  ),
                  MiniButton(
                    label: '备注模型',
                    primary: state.writingModelNote,
                    onTap: () => setState(() => state.setWritingModelNote(
                          !state.writingModelNote,
                        )),
                  ),
                  // v415：清残渣移到第二行（第一行API键被挤出）
                  MiniButton(
                    label: '清残渣',
                    onTap: _isGenerating
                        ? null
                        : () => _cleanAllWritings(state),
                  ),
                  // v1063：自由子开关两链都可用——续写链下条目可能有分镜（分镜续写
                  // 层写入），不再强制自由：自由关=沿分镜，自由开=自由续写
                  MiniButton(
                    label: '自由',
                    primary: state.writingFreeContinue
                        ? state.writingXuFree
                        : state.writingFreeMode,
                    // v1895：补本地setState双保险（与逐镜/原范文等同批）
                    onTap: () => setState(() {
                      // v1086：先算新值再set再打日志（原写法set后取反打印的是旧值=日志反了）
                      if (state.writingFreeContinue) {
                        final nv = !state.writingXuFree;
                        state.setWritingXuFree(nv);
                        _addLog('🔀 续写链自由子开关→${nv ? '开（自由续写）' : '关（沿分镜）'}');
                      } else {
                        final nv = !state.writingFreeMode;
                        state.setWritingFreeMode(nv);
                        _addLog('🔀 改编链自由子开关→${nv ? '开（不注入分镜结构）' : '关（沿分镜）'}');
                      }
                    }),
                  ),
                  ],
                ),
              ),
            ),
            // 进度条（细条，状态文字在终端里）
            if (_isGenerating)
              const Padding(
                padding: EdgeInsets.symmetric(horizontal: 12, vertical: 2),
                child: LinearProgressIndicator(minHeight: 2),
              ),
            Expanded(
              // v288：只缩放场景创作分支；已创作查看器有自己的字号不动
              child: _viewMode == 0
                  ? ContentFont.area(
                      context,
                      scale: _fontScale,
                      child: _buildSceneList(context, state, arcs, writings),
                    )
                  : writings.isEmpty
                  ? _buildEmpty(context, state)
                  : Builder(
                    // v264：已创作视图滚动定版——与创作页（场景ListView，
                    // 实测可滚）完全同款结构。viewer关=全局面板+文件卡全
                    // 在一个ListView流里整页滚动（v258同款）；viewer开=
                    // 正文独占整个视图区（阅读器式，✕关闭回列表）。不再用
                    // 嵌套滚动窗（v259/v262双窗结构实测滚不动——同页场景
                    // ListView可滚而Column+SingleChildScrollView组合不滚，
                    // 悬疑在手势/父约束，直接换已验证模式最稳）
                    builder: (ctx) {
                      final sel = writings
                          .where(
                            (w) =>
                                '${w.arcKey}_${w.sceneIdx}_${w.version}' ==
                                _viewerKey,
                          )
                          .toList();
                      // v377b：历史版本只读旁路（快照不在writings里）
                      final item = sel.isNotEmpty
                          ? sel.first
                          : (_viewerOverride != null &&
                                    '${_viewerOverride!.arcKey}_${_viewerOverride!.sceneIdx}_${_viewerOverride!.version}' ==
                                        _viewerKey
                                ? _viewerOverride
                                : null);
                      return SelectionArea(
                        child: item != null
                            ? _buildInlineViewer(state, item)
                            // v379：已创作列表独立滚动窗（全局要求固定顶部，
                            // 文件多时列表内部滚，不再整页搅动）
                            : Column(
                                children: [
                                  _buildGlobalReqPanel(state),
                                  Expanded(
                                    // v1911：垂直滚动条（与日志面板同款）
                                    child: Scrollbar(
                                      controller: _writingsListCtl,
                                      child: ListView(
                                        controller: _writingsListCtl,
                                        children: [
                                          for (final w in writings)
                                            _buildWritingCard(
                                              context,
                                              state,
                                              w,
                                            ),
                                        ],
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                      );
                    },
                  ),
            ),
            // 统一终端（日志+计时+终止）— v468 api-step-log
          ],
        ),
      ),
    );
  }

  /// 全局创作要求面板（ListView头部：展开超高也能滚动，修复页面不能上划）
  /// v414：批量清洗已创作正文——stripJsonShells清嵌入式JSON壳/符号残渣。
  /// 内存+磁盘+历史版本同步（磁盘按getWritingPath重写当前版本）
  Future<void> _cleanAllWritings(AppState state) async {
    var changed = 0;
    final keys = state.writings.keys.toList();
    for (final k in keys) {
      final w = state.writings[k]!;
      var cleaned = TextCleaner.stripJsonShells(w.content);
      // v609：分镜顺序修复——首个分镜块前的孤立正文段挪回块后（先正文后分镜的存量自愈）
      final ordered = TextCleaner.fixShotBodyOrder(cleaned);
      if (ordered != cleaned) {
        changed++;
        cleaned = ordered;
        _addLog('🔧 ${w.sceneName}: 分镜1前孤立正文已挪回分镜块后');
      }
      if (cleaned != w.content) {
        changed++;
        w.content = cleaned;
      }
      // 磁盘txt无条件按纯正文管线重写（存量坏txt自愈：维度行/JSON壳全剥）
      // v608：重写时补回备注行——此前无条件纯正文重写=备注消失的真凶
      var fixedTxt = TextCleaner.indentParagraphs(
        TextCleaner.stripShotHeaders(cleaned),
      ); // v874：txt正文层缩进
      final note4 = _txtNote(state, model: w.model, temp: w.temperature);
      if (note4 != null) fixedTxt = '$note4\n\n$fixedTxt';
      state.storage.writeFile(
        state.storage.getWritingPath(
          w.arcKey,
          w.sceneIdx,
          w.sceneName,
          w.chapterRange,
          w.version,
        ),
        fixedTxt,
      );
      for (final v in w.versions) {
        final cv = TextCleaner.stripJsonShells(v.content);
        if (cv != v.content) {
          v.content = cv;
          // v871b：历史版本重写必须带备注（用版本自身model/temp快照，与
          // 生成时一致）——此前无备注重写=清残渣后历史版本txt备注消失
          // 的真凶（用户实测：刚创作有备注，之后"不能持久"）
          final vNote = _txtNote(state,
              model: v.model, temp: v.temperature, build: v.appBuild); // v1903
          var vTxt = TextCleaner.indentParagraphs(
            TextCleaner.stripShotHeaders(cv),
          ); // v874：txt正文层缩进
          if (vNote != null) vTxt = '$vNote\n\n$vTxt';
          state.storage.writeFile(
            state.storage.getWritingPath(
              v.arcKey,
              v.sceneIdx,
              v.sceneName,
              v.chapterRange,
              v.version,
            ),
            vTxt,
          );
        }
      }
    }
    if (changed > 0) {
      state.saveWritings();
      state.refresh();
    }
    _addLog('✓ 清残渣完成：$changed/${keys.length} 篇有残留已清理');
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('✓ 已清理$changed篇（共${keys.length}篇）')),
      );
    }
  }

  Widget _buildGlobalReqPanel(AppState state) {
    // v379：不再折叠——ReqField（改编页同款紧凑输入框）+素材按钮平铺
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
          child: ReqField(
            controller: TextEditingController(text: state.writingPrompt)
              ..selection = TextSelection.collapsed(
                offset: state.writingPrompt.length,
              ),
            labelText: '全局创作要求（可选，对所有场景生效；留空AI自由创作）',
            hintText: '如：以第一人称视角改写\n文风偏向热血爽文\n每个场景不少于2000字',
            fontSize: 13,
            onChanged: (v) => state.setWritingPrompt(v),
          ),
        ),
        // v469对齐：文风素材+内容素材（文风学笔触不抄内容/内容素材自然融入正文）
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
          child: Row(
            children: [
              OutlinedButton.icon(
                onPressed: () => _pickAttachment('style'),
                icon: const Icon(Icons.brush, size: 14),
                label: const Text('添加文风素材', style: TextStyle(fontSize: 12)),
                style: OutlinedButton.styleFrom(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 4,
                  ),
                  minimumSize: const Size(0, 30),
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
              ),
            ],
          ),
        ),
        // 素材列表（类型徽章+文件名+字数+删除，限高滚动v469对齐）
        if (state.writingAttachments.isNotEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 0, 12, 4),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 170),
              child: SingleChildScrollView(
                child: Column(
                  children: [
                    for (
                      var ai = 0;
                      ai < state.writingAttachments.length;
                      ai++
                    )
                      _buildAttachmentRow(state, ai),
                  ],
                ),
              ),
            ),
          ),
      ],
    );
  }

  /// 场景创作列表：每弧线折叠 → 场景行（状态+per-scene要求+创作按钮）
  /// 选择素材文件（v469对齐：文风学笔触/内容素材融入正文，读取后入库全局使用）
  Future<void> _pickAttachment(String type, {String? wkey}) async {
    final result = await FilePickerService.pickTextFile();
    if (result == null) return;
    try {
      final bytes = await result.readAsBytes();
      final text = EncodingDetector.decode(Uint8List.fromList(bytes));
      if (text.trim().isEmpty) {
        if (mounted) {
          ScaffoldMessenger.of(context)
              .showSnackBar(const SnackBar(content: Text('文件内容为空')));
        }
        return;
      }
      final name = result.name;
      // v357：内容素材=per-scene（wkey必传）；文风素材=全局
      if (type != 'style' && wkey != null) {
        context.read<AppState>().addSceneAttachment(wkey, {
          'name': name,
          'content': text,
          'type': type,
        });
      } else {
        context.read<AppState>().addWritingAttachment({
          'name': name,
          'content': text,
          'type': type,
        });
      }
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              '已添加${type == 'style' ? '文风' : '内容'}素材：$name（${text.length}字）',
            ),
          ),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('读取失败: $e')));
      }
    }
  }

  /// 素材行：类型徽章+文件名+字数+删除（v469 renderWritingAttachments对齐）
  Widget _buildAttachmentRow(AppState state, int index) {
    final att = state.writingAttachments[index];
    final isStyle = att['type'] == 'style';
    final name = att['name']?.toString() ?? '';
    final len = att['content']?.toString().length ?? 0;
    return Padding(
      padding: const EdgeInsets.only(bottom: 4),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        decoration: BoxDecoration(
          color: V469Style.surfaceAlt,
          border: Border.all(color: V469Style.border),
          borderRadius: BorderRadius.circular(6),
        ),
        child: Row(
          children: [
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
              decoration: BoxDecoration(
                color: isStyle ? V469Style.accentBg : const Color(0xFFF0FDF4),
                borderRadius: BorderRadius.circular(3),
              ),
              child: Text(
                isStyle ? '文风' : '内容',
                style: TextStyle(
                  fontSize: 10,
                  color: isStyle ? V469Style.accent : const Color(0xFF16A34A),
                ),
              ),
            ),
            const SizedBox(width: 6),
            Expanded(
              child: Text(
                '$name（$len字）',
                style: TextStyle(fontSize: 11, color: V469Style.textMain),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            GestureDetector(
              onTap: () => state.removeWritingAttachment(index),
              child: Icon(
                Icons.close,
                size: 14,
                color: V469Style.textMuted,
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// 创作弧线列表（四级数据源，v469 getWBAllArcs对齐+世界书兜底）：
  /// ①arcScan中有拆解的弧线 ②arcAnalyses直接 ③世界书条目arcKey集合
  /// ——删章节/重扫清掉扫描数据后，只要世界书还在就能继续创作
  List<dynamic> _writingArcs(AppState state) {
    // v404：世界书空=列表空（创作的依据是世界书——世界书清空后①②级fallback
    // 还在显示旧扫描列表，造成"还能创作"假象，点进去worldBookEntries为空）
    if (state.worldBook == null || state.worldBook!.entries.isEmpty) {
      return [];
    }
    final result = <dynamic>[];
    final seen = <String>{};
    // ① 扫描弧线+有拆解（Primary，v469同款）
    for (final a in state.completedArcs) {
      final k = a.number.toString();
      if (state.arcAnalyses.containsKey(k)) {
        result.add(a);
        seen.add(k);
      }
    }
    // ② arcAnalyses直接（扫描数据被清但拆解还在）
    if (result.isEmpty && state.arcAnalyses.isNotEmpty) {
      final keys = state.arcAnalyses.keys.toList()
        ..sort(
          (a, b) => (int.tryParse(a) ?? 0).compareTo(int.tryParse(b) ?? 0),
        );
      for (final k in keys) {
        if (seen.contains(k)) continue;
        result.add(_PseudoArc(int.tryParse(k) ?? 0, '弧线$k', ''));
        seen.add(k);
      }
    }
    // ③ 世界书条目arcKey集合——v787：不再门槛result.isEmpty，
    // 缺的弧线（🧩续写generated弧线/新加条目）一律补进列表尾
    {
      final keys = <String>{};
      final titles = <String, String>{};
      for (final e in state.worldBook!.entries.values) {
        final ak = (e.arcKey ?? '').trim();
        if (ak.isNotEmpty) {
          keys.add(ak);
          titles[ak] ??= e.comment;
        }
      }
      final sorted = keys.toList()
        ..sort(
          (a, b) => (int.tryParse(a) ?? 0).compareTo(int.tryParse(b) ?? 0),
        );
      for (final k in sorted) {
        if (seen.contains(k)) continue;
        var t = (titles[k] ?? '弧线$k').trim();
        while (t.isNotEmpty &&
            (t.startsWith('"') ||
                t.startsWith('“') ||
                t.startsWith(':') ||
                t.endsWith('"') ||
                t.endsWith('”'))) {
          t = (t.startsWith(':')
                  ? t.substring(1)
                  : t.substring(1).substring(0))
              .trim();
        }
        result.add(_PseudoArc(
          int.tryParse(k) ?? 0,
          t.startsWith('弧线') ? t : '弧线$k $t',
          '续写',
        ));
        seen.add(k);
      }
    }
    return result;
  }

  /// 场景列表（世界书解析优先，v469 useAdapted）：
  /// 从该弧线全部世界书条目content解析改编后场景名+章节范围，fallback到arcScenes
  List<(String, String)> _writingScenes(AppState state, String arcKey) {
    // ① 世界书条目content解析（改编后场景）
    if (state.worldBook != null) {
      final buf = StringBuffer();
      for (final e in state.worldBook!.entries.values) {
        if ((e.arcKey ?? '').trim() == arcKey) buf.writeln(e.content);
      }
      final adapted = PromptBuilder.parseScenesFromWBContent(buf.toString());
      if (adapted.isNotEmpty) return adapted;
    }
    // ② 场景划分数据（未改编或解析失败）
    final scenes = state.arcScenes[arcKey] ?? [];
    return scenes.map((s) => (s.name, s.chapterRange)).toList();
  }

  Widget _buildSceneList(
    BuildContext context,
    AppState state,
    dynamic arcs,
    List<WritingItem> writings,
  ) {
    if (arcs.isEmpty) {
      return Center(
        child: Text(
          '请先完成弧线扫描并在改编页生成世界书',
          style: TextStyle(color: Colors.grey[600]),
        ),
      );
    }
    return Stack(
      children: [
        ListView.builder(
          controller: _sceneListCtl, // v792
          padding: const EdgeInsets.only(bottom: 8, right: 12),
          itemCount: arcs.length + 1,
      itemBuilder: (ctx, i) {
        if (i == 0) return _buildGlobalReqPanel(state);
        i -= 1;
        final arc = arcs[i];
        final arcKey = arc.number.toString();
        // 场景列表：世界书解析优先（改编后场景名），fallback场景划分（v469 useAdapted）
        final scenes = _writingScenes(state, arcKey);
        final createdCount = scenes
            .asMap()
            .entries
            .where((en) => state.writings.containsKey('${arcKey}_${en.key}'))
            .length;
        final expanded = _expandedArcs.contains(arcKey);
        return Column(
          children: [
            ListTile(
              dense: true,
              contentPadding: const EdgeInsets.symmetric(horizontal: 12),
              leading: const Icon(
                Icons.book,
                size: 18,
                color: Color(0xFF3B82F6),
              ),
              title: Text(
                '弧线${arc.number} ${arc.title}',
                style: const TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                ),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              subtitle: Text(
                '$createdCount/${scenes.length}已创作',
                style: const TextStyle(fontSize: 11, color: Colors.grey),
              ),
              trailing: Icon(expanded ? Icons.expand_less : Icons.expand_more),
              onTap: () => setState(() {
                expanded
                    ? _expandedArcs.remove(arcKey)
                    : _expandedArcs.add(arcKey);
                _saveArcFolds(); // v1074：展开状态持久化
              }),
            ),
            if (expanded) ...[
              for (var si = 0; si < scenes.length; si++)
                _buildSceneRow(state, arcKey, si, scenes[si]),
            ],
            const Divider(height: 1),
          ],
        );
      },
      ), // v792：ListView闭合
      Positioned(
        right: 0,
        top: 0,
        bottom: 0,
        child: VScrollBar(_sceneListCtl),
      ),
      ],
    );
  }

  /// v313：模仿原文作者——弧线物化正文按场景序号确定性取样
  /// v1067：末篇范文——场景页最后一个场景的正文切片前1000字
  /// （续写模式文风锚定最新正文：写到哪，范文取哪）
  String _lastSceneSliceSample(AppState state) {
    if (state.globalScenes.isEmpty) return '';
    final st = state.globalScenes.last.text;
    if (st.isEmpty) return '';
    final end = 1000 > st.length ? st.length : 1000;
    return st.substring(0, end);
  }

  /// 写场景n(si=n-1)时从弧线原文第1+(n-1)*1000字处截1000字；越界取尾部1000字。
  /// 优先读arcScan全量弧线（含未闭合），fallback completedArcs
  String _buildStyleSample(AppState state, String arcKey, int si) {
    // v1067：末篇范文开关（续写模式）——范文=场景页最后一个场景切片
    if (state.writingLastSceneSample && state.writingFreeContinue) {
      final last = _lastSceneSliceSample(state);
      if (last.isNotEmpty) return last;
      _addLog('⚠️ 末篇范文开关开但场景页无切片——回退本场景切片');
    }
    // v353：范文=本场景锚定切片前1000字（与创作内容同段同源）。
    // ①si*1000旧公式是弧线正文顺序排布时代的产物，对独立切片会跳过前段/取到末尾
    // ②弧线正文兜底移除（用户裁决）——无切片=旧数据，提示重新划分而非瞎取
    final scenes = state.arcScenes[arcKey] ?? const [];
    if (si < scenes.length && scenes[si].text.isNotEmpty) {
      final st = scenes[si].text;
      final end = 1000 > st.length ? st.length : 1000;
      return st.substring(0, end);
    }
    // v502：老路径无切片→fallback全局场景流（v500架构的物化切片按sceneFrom-1+si定位）
    final slice = _sceneSlice(state, arcKey, si);
    if (slice.isNotEmpty) {
      final end = 1000 > slice.length ? slice.length : 1000;
      return slice.substring(0, end);
    }
    return '';
  }

  /// v502：场景原文切片——优先arcScenes（划分物化），fallback全局场景流
  /// （弧线sceneFrom为1-based全局场景序号，si为弧线内0-based序号）
  String _sceneSlice(AppState state, String arcKey, int si) {
    final scenes = state.arcScenes[arcKey] ?? const [];
    if (si < scenes.length && scenes[si].text.isNotEmpty) {
      return scenes[si].text;
    }
    final arcs = state.completedArcs;
    for (final a in arcs) {
      if (a.number.toString() == arcKey && a.sceneFrom >= 0) {
        final gi = a.sceneFrom - 1 + si;
        if (gi >= 0 && gi < state.globalScenes.length) {
          return state.globalScenes[gi].text;
        }
        break;
      }
    }
    return '';
  }

  /// v879：创作策略库——从全书已拆解数据提炼trick/choreo，按当前场景类型
  /// 关键词优先+随机补足，限6条。只学做法不学情节（结构层描述零污染），
  /// 续写/开新书没有逐镜范文时这是"同命题优秀解法"的注入通道
  String _buildStrategyBlock(AppState state, String arcKey, int si) {
    final tricks = <String>[];
    // v1272：交手回合样本注入废除（分析已停，不再消耗存量choreo；回滚=解注释choreos段）
    final choreos = <String>[]; // v1272：恒空
    state.arcAnalyses.forEach((k, an) {
      for (final sc in an.scenes) {
        // if (sc.choreo.isNotEmpty) choreos.add(sc.choreo);
        // v1686：三段式craft（妙笔）=镜级手法（语义对位旧trick）；旧存量兜底
        for (final sh in sc.shots) {
          if (sh.craft.isNotEmpty) {
            tricks.add(sh.craft);
          } else if (sh.trick.isNotEmpty) {
            tricks.add(sh.trick);
          }
        }
      }
    });
    if (tricks.isEmpty && choreos.isEmpty) return '';
    tricks.shuffle();
    choreos.shuffle();
    final buf = StringBuffer();
    var n = 0;
    for (final t in tricks.take(4)) {
      n++;
      buf.writeln('$n. [镜级手法] $t');
    }
    // for (final c in choreos.take(2)) {
    //   n++;
    //   buf.writeln('$n. [交手回合] $c');
    // }
    return n == 0 ? '' : buf.toString().trim();
  }

  /// v363：镜级范文——优先本镜锚定切片（拆解物化的shot.text），
  /// 旧数据无镜级锚点→回退场景切片前1000字（与v353行为一致）
  /// v642：步进分块范文——本步N镜的原文切片按序组装（文风连续参考）
  String _buildChunkSample(
    AppState state,
    String arcKey,
    int si,
    int cStart,
    int cEnd,
  ) {
    final scenes = state.arcScenes[arcKey] ?? const [];
    final parts = <String>[];
    if (si < scenes.length) {
      for (var j = cStart; j < cEnd; j++) {
        if (j < scenes[si].shots.length &&
            scenes[si].shots[j].text.isNotEmpty) {
          parts.add(scenes[si].shots[j].text);
        }
      }
    }
    if (parts.isNotEmpty) return parts.join('\n');
    // v650：镜级切片缺失——回退场景切片并说明原因（用户实测"范文不是按
    // 分镜切片组装"就是静默走了这里：该场景未拆分镜/扫描数据未加载）
    _addLog('ℹ️ 镜级切片缺失（场景${si + 1}未拆分镜或扫描数据未加载）——范文回退场景切片');
    return _buildStyleSample(state, arcKey, si);
  }

  /// v752：逐镜范文只认镜级切片——无镜级锚点返回空不注入（用户裁决：
  /// 1000字场景切片是原著素材，镜级切片在时不叠加、不在时不回退）
  String _shotTextOnly(AppState state, String arcKey, int si, int shotIdx) {
    // v1067：末篇范文开关（续写模式）——单镜范文也换成场景页最后一个场景切片
    if (state.writingLastSceneSample && state.writingFreeContinue) {
      final last = _lastSceneSliceSample(state);
      if (last.isNotEmpty) return last;
      _addLog('⚠️ 末篇范文开关开但场景页无切片——回退镜级切片');
    }
    final scenes = state.arcScenes[arcKey] ?? const [];
    if (si < scenes.length &&
        shotIdx < scenes[si].shots.length &&
        scenes[si].shots[shotIdx].text.isNotEmpty) {
      return scenes[si].shots[shotIdx].text;
    }
    return '';
  }

  String _buildShotLevelSample(AppState state, String arcKey, int si, int shotIdx) {
    final scenes = state.arcScenes[arcKey] ?? const [];
    if (si < scenes.length &&
        shotIdx < scenes[si].shots.length &&
        scenes[si].shots[shotIdx].text.isNotEmpty) {
      return scenes[si].shots[shotIdx].text;
    }
    return _buildStyleSample(state, arcKey, si);
  }

  /// v363：分镜切片预览——优先镜级切片（shot.text），无锚点回退场景切片
  void _previewShotSlice(
    BuildContext context,
    AppState state,
    String arcKey,
    int si,
    int shotIdx,
  ) {
    final scenes = state.arcScenes[arcKey] ?? const [];
    final hasShot = si < scenes.length &&
        shotIdx < scenes[si].shots.length &&
        scenes[si].shots[shotIdx].text.isNotEmpty;
    if (hasShot) {
      showSliceViewerSheet(
        context,
        title: '分镜${shotIdx + 1} 切片（镜级锚定）— 弧线$arcKey 场景${si + 1}',
        text: scenes[si].shots[shotIdx].text,
      );
      return;
    }
    // v505b：回退用完整场景切片（v503c的_sceneSlice含全局场景流fallback）——
    // 旧回退_buildStyleSample只取前1000字=内容"不对"的主因
    final sceneSample = _sceneSlice(state, arcKey, si);
    if (sceneSample.isEmpty) {
      // v541：失效可见化——切片数据被级联清空/场景未划分时按钮不再"没反应"
      AppState.instance.apiLog('分镜${shotIdx + 1}无切片（arcScenes与全局场景流均无）——请重新划分场景');
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('分镜${shotIdx + 1}无切片数据——场景划分已被清空或未划分，请到场景页重新划分并重生成弧线')),
      );
      return;
    }
    showSliceViewerSheet(
      context,
      title: '分镜${shotIdx + 1}（无镜级锚点，回退场景切片${sceneSample.length}字）— 弧线$arcKey 场景${si + 1}',
      text: sceneSample,
    );
  }

  /// v363：范文预览对话框（场景行"范文"按键）
  void _previewStyleSample(
    BuildContext context,
    AppState state,
    String arcKey,
    int si,
  ) {
    final sample = _buildStyleSample(state, arcKey, si);
    if (sample.isEmpty) {
      // v541：失效可见化（同切片按钮）
      AppState.instance.apiLog('场景${si + 1}无切片（arcScenes与全局场景流均无）——范文不可预览');
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('无范文切片——场景划分已被清空或未划分，请到场景页重新划分')),
      );
      return;
    }
    // v502：预览显示完整场景切片（含全局场景流fallback），注入AI仍取前1000字
    final fullSlice = _sceneSlice(state, arcKey, si);
    final preview = fullSlice.isNotEmpty ? fullSlice : sample;
    // v352：统一切片查看底板（全宽+A-/A+字号记忆）
    showSliceViewerSheet(
      context,
      title: fullSlice.isNotEmpty
          ? '场景${si + 1} 文风范文（场景切片全文${preview.length}字）'
          : '场景${si + 1} 文风范文（场景切片前${sample.length}字）',
      text: preview,
      emptyHint: '（范文为空）',
    );
  }

  /// v548：生成时间显示（本地时区=北京时间，yyyy-MM-dd HH:mm）
  String _fmtDateTime(DateTime t) {
    String p(int n) => n.toString().padLeft(2, '0');
    return '${t.year}-${p(t.month)}-${p(t.day)} ${p(t.hour)}:${p(t.minute)}';
  }

  /// 单场景行（v468：场景名+✓+章节范围+本场景要求+创作按钮）
  /// scene兼容三种：Scene对象/(String name, String range)元组/Map
  Widget _buildSceneRow(AppState state, String arcKey, int si, dynamic scene) {
    final wkey = '${arcKey}_$si';
    final existing = state.writings[wkey];
    final hasCreated = existing != null;
    final isActive = _activeKeys.contains(wkey);
    final scenePrompt = state.writingScenePrompts[wkey] ?? '';
    var sceneName = '';
    var chapterRange = '';
    if (scene is (String, String)) {
      sceneName = scene.$1;
      chapterRange = scene.$2;
    } else if (scene is Map) {
      sceneName = scene['name']?.toString() ?? '';
      chapterRange = scene['chapterRange']?.toString() ?? '';
    }
    // v545：场景概述（拆解场景摘要——展示+注入双用途的数据源）
    var sceneSummary = '';
    final arcAnalysis = state.arcAnalyses[arcKey.toString()];
    if (arcAnalysis != null && si < arcAnalysis.scenes.length) {
      sceneSummary = arcAnalysis.scenes[si].summary;
    }

    return Container(
      margin: const EdgeInsets.fromLTRB(12, 4, 12, 4),
      padding: const EdgeInsets.all(8),
      decoration: BoxDecoration(
        // v469对齐：已创作=complete绿左边条，未创作=incomplete红左边条
        color: V469Style.surface,
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: V469Style.border),
      ),
      child: Container(
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(6),
          border: Border(
            left: BorderSide(
              color: hasCreated ? V469Style.complete : V469Style.incomplete,
              width: 3,
            ),
          ),
        ),
        padding: const EdgeInsets.only(left: 5),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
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
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        sceneName,
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                          color: V469Style.textMain,
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      // v545：场景概述（两行折叠，与创作注入同源）
                      if (sceneSummary.trim().isNotEmpty)
                        Text(
                          sceneSummary.trim(),
                          style: TextStyle(
                            fontSize: 10,
                            color: V469Style.textMuted,
                          ),
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                        ),
                    ],
                  ),
                ),
                if (hasCreated)
                  V469Style.badge(
                    '✅ 已创作',
                    V469Style.complete,
                    V469Style.completeBg,
                  )
                else
                  V469Style.badge(
                    '未创作',
                    V469Style.textMuted,
                    V469Style.surfaceAlt,
                  ),
                const SizedBox(width: 4),
                Text(
                  chapterRange,
                  style: TextStyle(
                    fontSize: 10,
                    color: V469Style.textMuted,
                  ),
                ),
              ],
            ),
            // per-scene创作要求（与全局综合生效）
            _AutoExpandField(
              controller: TextEditingController(text: scenePrompt)
                ..selection = TextSelection.collapsed(
                  offset: scenePrompt.length,
                ),
              style: const TextStyle(fontSize: 11),
              hintText: '本场景创作要求（与全局综合生效）...',
              hintStyle: const TextStyle(fontSize: 10),
              borderSide: const BorderSide(width: 0.5),
              contentPadding: const EdgeInsets.symmetric(
                horizontal: 6,
                vertical: 6,
              ),
              onChanged: (v) => state.setScenePrompt(wkey, v),
            ),
            // v357：内容素材移到场景行（per-scene，仅本场景创作注入）
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  InkWell(
                    onTap: () => _pickAttachment('content', wkey: wkey),
                    borderRadius: BorderRadius.circular(4),
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 6,
                        vertical: 2,
                      ),
                      decoration: BoxDecoration(
                        border: Border.all(color: V469Style.border),
                        borderRadius: BorderRadius.circular(4),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(Icons.menu_book, size: 12, color: V469Style.textMuted),
                          const SizedBox(width: 3),
                          Text(
                            '内容素材${(state.sceneAttachments[wkey] ?? []).isNotEmpty ? "(${(state.sceneAttachments[wkey] ?? []).length})" : ""}',
                            style: TextStyle(
                              fontSize: 10,
                              color: V469Style.textSec,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                  for (
                    var mi = 0;
                    mi < (state.sceneAttachments[wkey] ?? []).length;
                    mi++
                  )
                    Padding(
                      padding: const EdgeInsets.only(top: 2),
                      child: Row(
                        children: [
                          Expanded(
                            child: Text(
                              '· ${(state.sceneAttachments[wkey] ?? [])[mi]['name']}（${((state.sceneAttachments[wkey] ?? [])[mi]['content'] ?? '').toString().length}字）',
                              style: TextStyle(
                                fontSize: 10,
                                color: V469Style.textMuted,
                              ),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                          GestureDetector(
                            onTap: () =>
                                state.removeSceneAttachment(wkey, mi),
                            child: Icon(
                              Icons.close,
                              size: 12,
                              color: V469Style.textMuted,
                            ),
                          ),
                        ],
                      ),
                    ),
                ],
              ),
            ),
            const SizedBox(height: 4),
            SizedBox(
              width: double.infinity,
              height: 30,
              child: hasCreated
                  ? Row(
                      children: [
                        // v352：已创作后保留范文按键（创作一次就消失=没法对照原文）
                        Expanded(
                          child: OutlinedButton(
                            style: OutlinedButton.styleFrom(
                              padding: EdgeInsets.zero,
                              textStyle: const TextStyle(fontSize: 11),
                            ),
                            onPressed: () => _previewStyleSample(
                              context,
                              state,
                              arcKey,
                              si,
                            ),
                            child: Text(
                              state.writingImitateAuthor ? '范文' : '范文(未开)',
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                        ),
                        const SizedBox(width: 6),
                        Expanded(
                          child: OutlinedButton(
                            style: OutlinedButton.styleFrom(
                              padding: EdgeInsets.zero,
                              textStyle: const TextStyle(fontSize: 11),
                            ),
                            onPressed: _isGenerating
                                ? null
                                : () => _viewWriting(context, existing),
                            child: Text('查看${existing.content.length}字'),
                          ),
                        ),
                        const SizedBox(width: 6),
                        Expanded(
                          child: FilledButton.tonal(
                            style: FilledButton.styleFrom(
                              padding: EdgeInsets.zero,
                              textStyle: const TextStyle(fontSize: 11),
                            ),
                            onPressed: _isGenerating
                                ? null
                                : () => _createSceneWriting(state, arcKey, si),
                            child: Text('重新创作(v${existing.version})'),
                          ),
                        ),
                      ],
                    )
                  : Row(
                      children: [
                        Expanded(
                          child: FilledButton.icon(
                            style: FilledButton.styleFrom(
                              padding: EdgeInsets.zero,
                              textStyle: const TextStyle(fontSize: 11),
                            ),
                            icon: isActive
                                ? const SizedBox(
                                    width: 12,
                                    height: 12,
                                    child: CircularProgressIndicator(
                                      strokeWidth: 2,
                                    ),
                                  )
                                : const Icon(Icons.edit, size: 14),
                            label: Text(isActive ? '创作中...' : '创作正文'),
                            onPressed: _isGenerating
                                ? null
                                : () => _createSceneWriting(state, arcKey, si),
                          ),
                        ),
                        const SizedBox(width: 6),
                        Expanded(
                          child: OutlinedButton(
                            style: OutlinedButton.styleFrom(
                              padding: EdgeInsets.zero,
                              textStyle: const TextStyle(fontSize: 11),
                            ),
                            onPressed: () => _previewStyleSample(
                              context,
                              state,
                              arcKey,
                              si,
                            ),
                            child: Text(
                              state.writingImitateAuthor ? '范文' : '范文(未开)',
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                        ),
                      ],
                    ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildEmpty(BuildContext context, AppState state) {
    return Center(
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Icon(Icons.edit_note, size: 64, color: Colors.grey[400]),
          const SizedBox(height: 16),
          Text('暂无创作内容', style: TextStyle(color: Colors.grey[600])),
          const SizedBox(height: 8),
          Text(
            '在"场景创作"视图点击创作按钮',
            style: TextStyle(color: Colors.grey[500], fontSize: 13),
          ),
        ],
      ),
    );
  }

  Widget _buildWritingCard(
    BuildContext context,
    AppState state,
    WritingItem w,
  ) {
    return Card(
      margin: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
      child: ListTile(
        dense: true,
        leading: const Icon(Icons.article, size: 20),
        title: Text(
          // v259：文件名全显不截断（v95规则：章节/文件标题必须全显）——
          // maxLines 1→2，长场景名换行显示
          '弧线${w.arcKey} · ${w.sceneName.isNotEmpty ? w.sceneName : '场景${w.sceneIdx + 1}'}',
          style: const TextStyle(fontSize: 13),
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
        ),
        subtitle: Text(
          '${w.chapterRange} · ${w.content.length}字 · 草稿v${w.version} · v${w.appBuild > 0 ? w.appBuild : AppVersion.v}'
          '${w.createdAt != null ? ' · ${_fmtDateTime(w.createdAt!)}' : ''}'
          // v639：显示模型@温度（老条目model为空则不显示，不编造）
          '${w.model.isNotEmpty ? ' · ${w.model}@${w.temperature}' : ''}'
          '${w.genMode.isNotEmpty ? ' · ${w.genMode}' : ''}'
          '${w.draft ? ' · 草稿' : ''}',
          style: const TextStyle(fontSize: 11),
        ),
        trailing: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (w.versions.isNotEmpty)
              IconButton(
                icon: const Icon(Icons.history, size: 18, color: Colors.amber),
                tooltip: '历史版本(${w.versions.length})',
                onPressed: () => _showVersions(state, w),
              ),
            IconButton(
              icon: const Icon(Icons.delete, size: 18, color: Colors.red),
              onPressed: () {
                state.writings.remove(w.key);
                state.saveWritings();
              },
            ),
          ],
        ),
        onTap: () => _viewWriting(context, w),
      ),
    );
  }

  /// 历史版本查看
  void _showVersions(AppState state, WritingItem w) {
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('历史版本（${w.versions.length}）'),
        content: SizedBox(
          width: double.maxFinite,
          height: 300,
          child: ListView.builder(
            itemCount: w.versions.length,
            itemBuilder: (c, i) {
              final v = w.versions[i];
              return ListTile(
                dense: true,
                title: Text(
                  'v${v.version} · ${v.content.length}字',
                  style: const TextStyle(fontSize: 13),
                ),
                subtitle: Text(
                  v.createdAt?.toString().substring(0, 16) ?? '',
                  style: const TextStyle(fontSize: 11),
                ),
                onTap: () {
                  Navigator.pop(ctx);
                  _viewWriting(context, v);
                },
              );
            },
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('关闭'),
          ),
        ],
      ),
    );
  }

  /// 批量创作对话框（v468三选：仅未创作/全部重创/取消）
  void _showBatchDialog(AppState state) {
    if (state.worldBook == null || state.worldBook!.entries.isEmpty) {
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('请先生成世界书条目')));
      return;
    }
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('批量创作'),
        content: const Text('逐场景调用API创作正文，选择范围：'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('取消'),
          ),
          OutlinedButton(
            onPressed: () {
              Navigator.pop(ctx);
              _generateAll(state, skipCreated: true);
            },
            child: const Text('仅未创作场景'),
          ),
          FilledButton(
            onPressed: () {
              Navigator.pop(ctx);
              _generateAll(state, skipCreated: false);
            },
            child: const Text('全部重新创作'),
          ),
        ],
      ),
    );
  }

  /// v266：逐镜分步生成（用户架构方案：每镜单独API调用）——分镜结构
  /// 行由代码从世界书确定性插入（不进AI输出=粘连/伪JSON/长输出衰减的
  /// 源头全部消失），AI只输出该镜纯正文（300-600字短输出，格式纪律
  /// 天然好）。前文衔接用已生成正文尾部。失败重试2次→该镜正文空缺
  /// （结构保留，可单镜补生成）。返回组装好的场景正文；世界书结构
  /// 解析不出（无分镜）返回null→调用方fallback整场景模式
  /// v1933：去AI味规则注入——改编/二创链恒注强化版（TA：二创时更要遵循）；
  /// 续写链受"去AI味"开关注普通版
  String _deAiFor(AppState state, {required bool adaptChain}) {
    if (adaptChain) return PromptBuilder.deAiBlock(strict: true);
    return state.writingDeAi ? PromptBuilder.deAiBlock() : '';
  }

  Future<String?> _generateShotByShot(
    AppState state,
    ApiConfig config,
    String arcKey,
    int si,
    String sceneName, {
    String styleSample = '',
    bool batch = false, // v366b：批量时不弹词链预览（与整场景路径统一）
    String sceneChapterRange = '', // v548：草稿元数据
  }) async {
    final wb = state.worldBook;
    if (wb == null) {
      _addLog('逐镜转整场景：世界书为空');
      return null;
    }
    // v268：两种条目结构支持——单弧线条目（sceneTag空，场景块从
    // "场景N："定位切出）+场景散条目（sceneTag=arcKey_si，整条即场景
    // 块——新生成的世界书可能是散结构，此前只认弧线条目→静默fallback
    // 整场景模式=用户实测"json模式没分步"的根因，散条目+原因日志补齐）
    final arcEntries = wb.entries.values
        .where(
          (e) =>
              e.arcKey == arcKey &&
              (e.sceneTag == null || e.sceneTag!.isEmpty),
        )
        .toList();
    final sceneEntries = wb.entries.values
        .where((e) => e.arcKey == arcKey && e.sceneTag == '${arcKey}_$si')
        .toList();
    String sceneBlock;
    if (arcEntries.isNotEmpty) {
      final content = arcEntries.first.content;
      // 场景块定位（场景si+1：到下一场景/九件套标记——与写回定位同款）
      final sm = RegExp('场景\\s*${si + 1}\\s*[：:]').firstMatch(content);
      if (sm == null) {
        if (sceneEntries.isEmpty) {
          _addLog('逐镜转整场景：弧线条目里定位不到场景${si + 1}头');
          return null;
        }
        sceneBlock = sceneEntries.first.content; // 散条目兜底
      } else {
        final nextRe = RegExp(
          r'场景\s*\d+\s*[：:]|【世界观设定】|【人设】|【矛盾冲突】|【伏笔】|【弧线功能】|【不可逆变化】|【情绪曲线】|【作者脑洞】',
        );
        final nm = nextRe
            .allMatches(content)
            .where((m) => m.start >= sm.end)
            .toList();
        sceneBlock = content.substring(
          sm.start,
          nm.isEmpty ? content.length : nm.first.start,
        );
      }
    } else if (sceneEntries.isNotEmpty) {
      sceneBlock = sceneEntries.first.content; // 散条目：整条即场景块
    } else {
      _addLog('逐镜转整场景：世界书没有arcKey=$arcKey的条目');
      return null;
    }
    // v276：读侧拆粘连（世界书里的"维度行…分镜N："粘连行——不拆则
    // shotRe行锚定找不到分镜边界→块合并错位→粘连复制进正文）
    sceneBlock = TextCleaner.repairGluedShotEntry(sceneBlock);
    // v703：JSON壳维度行修复（世界书条目里"焦点(Focus)":"xxx",壳化行
    // 照抄进草稿=大量符号残渣——组装前先规范化）
    sceneBlock = TextCleaner.repairJsonDimLines(sceneBlock);
    // 分镜块切分（v265修复版：不吃换行，块从分镜行开始）
    final shotRe = RegExp(
      r'^[^\u4e00-\u9fa5\n]*[\[（(【]*#*[^\S\n]*[\[（(【]?分[镜景](头)?[^\S\n]*(\d+[^\S\n]*[\]）)】]?[^\S\n]*[：:]?|[\]）)】]?[^\S\n]*[：:])',
      multiLine: true,
    );
    final shotMatches = shotRe.allMatches(sceneBlock).toList();
    if (shotMatches.isEmpty) {
      _addLog('世界书场景${si + 1}无分镜块，fallback整场景模式');
      return null;
    }
    _addLog('逐镜生成模式：${shotMatches.length}个分镜，结构由世界书插入');
    // 场景头+概述区（首个分镜前的内容原样保留）
    final sb = StringBuffer();
    sb.writeln(sceneBlock.substring(0, shotMatches.first.start).trimRight());
    // v548：逐镜实时保存——每镜完成即更新草稿WritingItem（含中止/停机
    // 路径），中断后部分成果不再丢失。finalize时caller复用该草稿（draft
    // 置false），不重复抬版本号
    final wkey0 = '${arcKey}_$si';
    WritingItem? draftItem;
    Future<void> savePartial() async {
      final content = TextCleaner.decodeLiteralNewlines(
        TextCleaner.stripDecorativeEmoji(sb.toString()),
      );
      if (draftItem == null) {
        final old = state.writings[wkey0];
        var version = 1;
        final versions = <WritingItem>[];
        if (old != null) {
          version = old.version + 1;
          // v1898：历史版本不再累积（TA 08:08裁决只留最新）——重要版本靠
          // 每版自动落盘的txt与导出按键，versions字段仅存兼容旧数据
        }
        draftItem = WritingItem(
          key: wkey0,
          appBuild: AppVersion.build, // v1903
          arcKey: arcKey,
          sceneIdx: si,
          sceneName: sceneName,
          chapterRange: sceneChapterRange,
          content: content,
          createdAt: DateTime.now(),
          version: version,
          versions: versions,
          model: config.effectiveModel,
          temperature: config.temperature,
          draft: true,
          genMode: '逐镜 · ${_genModeLabel(state)}',
        );
      } else {
        draftItem!.content = content;
        draftItem!.createdAt = DateTime.now();
      }
      state.writings[wkey0] = draftItem!;
      state.saveWritings();
      _addLog('💾 实时保存（${content.length}字，草稿）');
    }
    // 场景头行（衔接prompt用，v268：从sceneBlock首行取——散条目/弧线
    // 条目统一，场景N：头或首行）
    final lineEnd = sceneBlock.indexOf('\n');
    final sceneHead = sceneBlock
        .substring(0, lineEnd < 0 ? sceneBlock.length : lineEnd)
        .trim();
    var failed = 0;
    var stopped = false; // v268失败停机标记
    // v731：步进功能移除——逐镜一律一步一镜（用户裁决）
    const shotStep = 1;
    List<String> chunkBodies = const [];
    var chunkEnd = -1; // 本chunk覆盖 shotMatches[i..chunkEnd-1]（exclusive）
    var chunkStart = -1; // v650：chunk起点显式记录——此前从chunkBodies.length反推,切分段数≠预期时算出负索引(RangeError -4)
    for (var i = 0; i < shotMatches.length; i++) {
      if (state.api.isAborted || state.userAborted) {
        // 中止：剩余分镜结构照抄（正文空缺可后补），返回已生成部分
        for (var j = i; j < shotMatches.length; j++) {
          final be = j + 1 < shotMatches.length
              ? shotMatches[j + 1].start
              : sceneBlock.length;
          sb.writeln(sceneBlock.substring(shotMatches[j].start, be).trimRight());
        }
        _addLog('⏹ 逐镜生成中止：分镜${i + 1}起正文空缺（结构已保留）');
        await savePartial(); // v548：中止也保住已生成部分
        return sb.toString();
      }
      final blockEnd = i + 1 < shotMatches.length
          ? shotMatches[i + 1].start
          : sceneBlock.length;
      final shotBlock = sceneBlock
          .substring(shotMatches[i].start, blockEnd)
          .trimRight();
      // 前文衔接：已组装正文全量注入（v376用户裁决，与单镜统一——
      // 每镜一次API请求，本镜看到之前所有镜的完整正文）
      final prevTail = sb.toString();
      // v369：前置分镜概要（本镜之前各镜的focus+镜头类型，连戏）
      final prevShots = <String>[];
      for (var pi = 0; pi < i; pi++) {
        final psBlock = sceneBlock
            .substring(shotMatches[pi].start, shotMatches[pi].end)
            .trimRight();
        final pFocus = _dimValue(psBlock, ['焦点', 'Focus']);
        final pShot = _dimValue(psBlock, ['镜头类型', 'Shot Type']);
        if (pFocus.isNotEmpty || pShot.isNotEmpty) {
          prevShots.add('分镜${pi + 1}：${pFocus.isNotEmpty ? pFocus : '（无focus）'}｜$pShot');
        }
      }
      // v642：到达chunk边界——一次API生成本步N镜并切分缓存
      var chunkRetried = false;
      // v736：步进已移除(恒1镜/步)——分块分支永久关闭，一律走单镜路径
      // (v731曾因条件i>=chunkEnd(-1)恒真让每镜都进分块prompt路径，
      //  其输出模板致AI正文写在结构块前=草稿"先正文后分镜"倒序)
      if (shotStep > 1 && i >= chunkEnd) {
        final cStart = i;
        chunkEnd = (i + shotStep < shotMatches.length) ? i + shotStep : shotMatches.length;
        final cBlocks = <String>[];
        for (var j = cStart; j < chunkEnd; j++) {
          final be = j + 1 < shotMatches.length
              ? shotMatches[j + 1].start
              : sceneBlock.length;
          cBlocks.add(sceneBlock.substring(shotMatches[j].start, be).trimRight());
        }
        final combined =
            '（⚠️ 本批共${chunkEnd - cStart}镜连写：按顺序输出每一镜的完整结构块（照抄下方原块，维度行一行不落）+ 该镜正文；镜与镜直接连续，禁止省略结构块、禁止合并各镜正文）\n\n${cBlocks.join('\n\n')}';
        final cUser = PromptBuilder.buildSingleShotWriteUserPrompt(
          sceneHeader: sceneHead,
          shotInfo: combined,
          prevTail: TextCleaner.stripShotHeaders(sb.toString()),
          extraPrompt: state.writingPrompt,
          arcSummary: _arcSummaryForShot(state, arcKey),
          inkHabit: _inkHabitForShot(state, arcKey),
          styleDna: _styleDnaForShot(state, arcKey),
            styleSample: state.writingImitateAuthor
              ? _buildChunkSample(state, arcKey, si, cStart, chunkEnd)
              : '',
          styleAtts: state.writingAttachments,
          contentAtts: state.sceneAttachments['${arcKey}_$si'] ?? const [],
          prevShots: prevShots,
        );
        if (state.writingPromptPreview && mounted) {
          final ok = await PromptPreview.maybePreview(
            context,
            sysPrompt: PromptBuilder.buildSingleShotWriteSystemPrompt(),
            userPrompt: cUser,
            title: '步进分块词链预览 — 场景${si + 1} 分镜${cStart + 1}-${chunkEnd}',
            enabled: true,
          );
          if (!ok) {
            state.userAborted = true;
            _addLog('⏹ 已取消发送，批量终止');
            return null;
          }
        }
        final cResult = await state.api.callApi(
          task: '分镜式续写',  // v824任务级反馈
          systemPrompt: PromptBuilder.buildSingleShotWriteSystemPrompt() +
              _deAiFor(state, adaptChain: !state.writingFreeContinue),
          userPrompt: cUser,
          apiConfig: config,
        );
        if (!cResult.isSuccess) {
          // v649：524家族退避重试一次（连写请求更长更易被中转CDN掐）
          final cdn = cResult.statusCode != null &&
              [520, 522, 524, 525, 527].contains(cResult.statusCode);
          if (cdn && !chunkRetried) {
            chunkRetried = true;
            _addLog('⚡ 分块HTTP ${cResult.statusCode}（中转CDN），45s后重试一次...');
            await Future.delayed(const Duration(seconds: 45));
            i = cStart - 1; // 回退到本chunk起点重走（continue后i++回到cStart）
            continue;
          }
          _addLog('⛔ 步进分块生成失败：${cResult.error ?? cResult.statusCode}——停机');
          for (var j = i; j < shotMatches.length; j++) {
            final be = j + 1 < shotMatches.length
                ? shotMatches[j + 1].start
                : sceneBlock.length;
            sb.writeln(sceneBlock.substring(shotMatches[j].start, be).trimRight());
          }
          await savePartial();
          stopped = true;
          break;
        }
        chunkBodies = _splitChunkProse(cResult.content, chunkEnd - cStart);
        _addLog('⚡ 本步${chunkEnd - cStart}镜一次生成（切分${chunkBodies.length}段）');
        if (chunkBodies.length != chunkEnd - cStart) {
          // v650：AI没按结构逐镜输出（如全并成1段）——缓存作废回退逐镜API。
          // 此前"按序对应"会把整段并文错归属到第1镜+缺口算负索引崩溃
          _addLog('⚠️ 切分段数≠${chunkEnd - cStart}镜——本批缓存作废，回退逐镜生成');
          chunkBodies = const [];
        }
        chunkStart = cStart;
      }
      final sys = PromptBuilder.buildSingleShotWriteSystemPrompt(
        strategyBlock: _buildStrategyBlock(state, arcKey, si),
      ) +
          state.writerStyleBlock +
          PromptBuilder.styleNoteAsk; // v879：策略库+v952风格卡+搭便车沉淀
      final user = PromptBuilder.buildSingleShotWriteUserPrompt(
        sceneHeader: sceneHead,
        shotInfo: shotBlock, // 整镜结构块（分镜头行+维度行）作生成依据
        prevTail: TextCleaner.stripShotHeaders(prevTail),
        extraPrompt: state.writingPrompt,
        // v269：弧线级上下文（用户确认补——此前逐镜只有场景块+单镜
        // 结构+前文，弧线概述/笔墨癖好/文风素材真空）
        arcSummary: _arcSummaryForShot(state, arcKey),
        inkHabit: _inkHabitForShot(state, arcKey),
        styleDna: _styleDnaForShot(state, arcKey), // v640
        // v363：镜级范文优先（有镜级锚点时注入本镜原文段落，无→回退场景切片）
        styleSample: state.writingImitateAuthor
            ? _shotTextOnly(state, arcKey, si, i) // v752
            : '',
        styleAtts: state.writingAttachments,
        // v357：本场景内容素材
        contentAtts: state.sceneAttachments['${arcKey}_$si'] ?? const [],
        prevShots: prevShots,
      );
      // v368：批量也弹词链（用户裁决：连弹可以接受，能终止就行）；
      // 取消=置userAborted让批量循环干净停（返回null上层判失败即停）
      if (state.writingPromptPreview && mounted) {
        final ok = await PromptPreview.maybePreview(
          context,
          sysPrompt: sys,
          userPrompt: user,
          title: '逐镜生成词链预览 — 弧线$arcKey 场景${si + 1} 分镜${i + 1}',
          enabled: true,
        );
        if (!ok) {
          state.userAborted = true;
          _addLog('⏹ 已取消发送，批量终止');
          return null;
        }
      }
      var body = '';
      var shotRetry = 0;
      final cached = (chunkBodies.isNotEmpty && i >= chunkStart && i < chunkEnd)
          ? chunkBodies[i - chunkStart]
          : null;
      if (cached != null) {
        body = cached; // v642：步进缓存直接取本镜正文（跳过API）
      } else
      while (true) {
        final result = await state.api.callApi(
          systemPrompt: sys,
          userPrompt: user,
          apiConfig: config,
        );
        if (!result.isSuccess) {
          // v649：524家族（中转CDN掐Gemini思考期）与503同列自动重试
          final cdnErr = result.statusCode != null &&
              [520, 522, 524, 525, 527].contains(result.statusCode);
          if ((result.statusCode == 503 || cdnErr) && shotRetry < 2) {
            shotRetry++;
            _addLog('分镜${i + 1}：HTTP ${result.statusCode}${cdnErr ? "（中转CDN）" : "过载"}，${20 * shotRetry}s后重试...');
            await Future.delayed(Duration(seconds: 20 * shotRetry));
            continue;
          }
          _addLog('❌ 分镜${i + 1}生成失败：${result.error}');
          // v268：失败停机（用户要求"某一步失败应该停下来，后面增量
          // 生成"）——不再继续烧后续分镜的API，剩余分镜结构照抄保留
          // （渲染显示结构+空正文），点"补缺失"按钮增量生成
          _addLog('⏹ 已停机：前${i}镜完成，剩余${shotMatches.length - i}镜结构保留待补');
          await savePartial(); // v548：停机保住已生成部分
          for (var j = i; j < shotMatches.length; j++) {
            final be = j + 1 < shotMatches.length
                ? shotMatches[j + 1].start
                : sceneBlock.length;
            sb.writeln(sceneBlock.substring(shotMatches[j].start, be).trimRight());
            sb.writeln();
          }
          stopped = true;
          break;
        }
        var shotContent = result.content;
        var normalized = TextCleaner.normalizeAiOutput(
          shotContent,
          jsonMode: config.formatMode == 'json',
        );
        if (config.formatMode == 'json' &&
            TextCleaner.jsonFormatBad(shotContent)) {
          normalized = TextCleaner.salvagePseudoJson(shotContent);
        }
        // 单镜短输出：剥emoji+结构残留（AI无视指令带结构行时）+外层
        // 包裹引号（v273：AI把整段正文当字符串值输出"……"的包装形态）
        body = TextCleaner.stripParagraphWrapQuotes( // v750：段级包裹引号
          TextCleaner.stripWrapQuotes(
            TextCleaner.stripShotHeaders(
              TextCleaner.stripDecorativeEmoji(normalized),
            ),
          ),
        ).trim();
        break;
      }
      // v760：AI维度校验+校验重写（替代v539篇幅单独比较——字数只是
      // 校验项之一；校验开关关=整段跳过不烧API）
      if (state.writingPostCheck && body.isNotEmpty && !state.api.isAborted) {
        final chk = await state.api.callApi(
          systemPrompt: PromptBuilder.buildShotCheckSystemPrompt(),
          userPrompt: PromptBuilder.buildShotCheckUserPrompt(
            shotBlock: shotBlock,
            body: body,
            styleBlock: state.writerStyleBlock, // v1065：风格卡注入（作家标准）
            characterBlock: _personaBlockForCheck(state, arcKey), // v1109：人设基准（OOC判定参照）
          ),
          apiConfig: config,
        );
        var reason = '';
        if (chk.isSuccess) {
          final raw = TextCleaner.normalizeAiOutput(
            chk.content,
            jsonMode: config.formatMode == 'json',
          );
          final pm = RegExp(r'"pass"\s*:\s*(true|false)').firstMatch(raw);
          if (pm != null && pm.group(1) == 'false') {
            final rm = RegExp(r'"reason"\s*:\s*"([^"]*)"').firstMatch(raw);
            reason = rm?.group(1) ?? '维度未落实';
          }
        } else {
          _addLog('ℹ️ 校验请求失败（${chk.error ?? chk.statusCode}）——本镜跳过校验');
        }
        if (reason.isNotEmpty) {
          _addLog('🔎 分镜${i + 1}校验未过：$reason——校验重写一次');
          final retakeUser = PromptBuilder.buildSingleShotWriteUserPrompt(
            sceneHeader: sceneHead,
            shotInfo: shotBlock,
            prevTail: TextCleaner.stripShotHeaders(prevTail),
            extraPrompt:
                '【校验重写】上一稿未通过分镜维度校验：$reason。请重写本镜正文——严格落实结构块每个维度（焦点/镜头类型/视角/投放信息/篇幅±20%/笔墨分块），其余要求不变。',
            arcSummary: _arcSummaryForShot(state, arcKey),
            inkHabit: _inkHabitForShot(state, arcKey),
            styleDna: _styleDnaForShot(state, arcKey),
                styleSample: state.writingImitateAuthor
                ? _shotTextOnly(state, arcKey, si, i) // v752
                : '',
            styleAtts: state.writingAttachments,
            contentAtts: state.sceneAttachments['${arcKey}_$si'] ?? const [],
            prevShots: prevShots,
          );
          final r2 = await state.api.callApi(
            systemPrompt: PromptBuilder.buildSingleShotWriteSystemPrompt() +
                _deAiFor(state, adaptChain: !state.writingFreeContinue),
            userPrompt: retakeUser,
            apiConfig: config,
          );
          if (r2.isSuccess && r2.content.trim().isNotEmpty) {
            var nb = TextCleaner.stripParagraphWrapQuotes(
              TextCleaner.stripWrapQuotes(
                TextCleaner.stripShotHeaders(
                  TextCleaner.stripDecorativeEmoji(
                    TextCleaner.normalizeAiOutput(
                      r2.content,
                      jsonMode: config.formatMode == 'json',
                    ),
                  ),
                ),
              ),
            ).trim();
            if (nb.isNotEmpty) {
              body = nb;
              _addLog('✓ 分镜${i + 1}校验重写完成（${body.length}字）');
            }
          } else {
            _addLog('⚠️ 分镜${i + 1}校验重写失败，保留原稿');
          }
        } else if (chk.isSuccess) {
          _addLog('✓ 分镜${i + 1}维度校验通过');
        }
      }
      // v1064：单镜自审——独立AI终审（事件驱动执行/对白纪律/作家风格），
      // FAIL带意见重写一次（二稿直接采纳）；choreoSelfReview开关关=零成本。
      // 用户裁决：逐镜每镜都审，不担心API调用过多
      // v1829：虐爽账目强制把关（TA裁决必须强制——脱离自审开关，单镜
      // 正文生成后必审；FAIL带意见修订最多2轮）
      if (body.trim().length > 100 && !state.api.isAborted) {
        body = await PromptBuilder.nueShuangGuard(
          api: state.api,
          config: config,
          kind: '分镜正文',
          draft: body,
          contextBlock: '【分镜结构】\n$shotBlock',
          log: _addLog,
          aborted: () => state.api.isAborted || state.userAborted,
        );
      }
      if (state.choreoSelfReview && body.trim().length > 100 && !state.api.isAborted) {
        setState(() => _isGenerating = true);
        try {
          _addLog('🤖 分镜${i + 1}自审中…');
          final rvSys = '你是资深网文主编，对刚创作的单镜正文做终审。逐条审核（任一不过=FAIL）：\n'
              '1.事件驱动执行：剧情以角色行动/对话交锋/角色互动/心理活动/势力矛盾关系的演变推进——'
              '出现手指动作/微表情/眼神闪动等细碎文艺特写或成段静态环境外貌描写=FAIL\n'
              '角色活动与互动细节充分：关键交锋/协作/试探/对抗要有具体的动作、具体台词、来回回合的展开（至少2-3个回合），一笔带过、只给结论、直接跳过过程=FAIL\n'
              '2.对白纪律：对白用引号写具体台词，出现"他愤怒地指责"式概括转述=FAIL\n'
              '3.维度落实：正文符合该镜的焦点/投放信息/作者意图，篇幅不跑出±50%\n'
              '4.风格符合【作家风格卡】特征\n'
              '5.角色OOC与全知穿帮（硬伤）：角色言行符合原著人设与当下信息边界——角色不该知道的事不能知道/不能说（未被告知的名字、秘密、事件），没被介绍认识的角色不能被直接叫出名字（全知穿帮），性格立场崩坏=OOC\n'              '6.3b.韩编检查（硬性）：压力阶梯——得失成对（小收益附带新代价）逐级逼近底线，一路顺风平推=FAIL；信息差——关键信息不提前交底，三层标注（牵挂/钩子/潜意识）与规划一致，提前剧透=FAIL；B故事——A线冲突间有支点戏对照，长期缺B线=FAIL\n'
              '输出格式：第一行只写PASS或FAIL；FAIL时从第二行写具体问题清单';
          final rvUsr =
              '${state.writerStyleBlock.isEmpty ? '' : '${state.writerStyleBlock}\n\n'}【分镜结构】\n$shotBlock\n\n【待审正文】\n$body';
          final rvOk = await PromptPreview.maybePreview(
            context,
            sysPrompt: rvSys,
            userPrompt: rvUsr,
            title: '单镜自审词链预览 — 场景${si + 1} 分镜${i + 1}',
            enabled: state.writingPromptPreview,
          );
          if (rvOk) {
            final rvResult = await state.api.callApi(
              task: '单镜自审',
              systemPrompt: rvSys,
              userPrompt: rvUsr,
              apiConfig: config,
            );
            if (rvResult.isSuccess) {
              final rvOut =
                  TextCleaner.normalizeAiOutput(rvResult.content).trim();
              if (rvOut.toUpperCase().startsWith('PASS')) {
                _addLog('✅ 分镜${i + 1}自审通过');
              } else if (rvOut.toUpperCase().startsWith('FAIL')) {
                final reason = rvOut.substring(4).trim();
                _addLog('⛔ 分镜${i + 1}自审不合格——带意见重写一次');
                if (reason.isNotEmpty) _addLog('自审意见：$reason');
                final rwUser =
                    '$user\n\n## ⚠️ 上一稿被主编自审否决，必须针对以下问题重写本镜正文：\n$reason';
                final rwResult = await state.api.callApi(
                  task: '单镜重写',
                  systemPrompt: sys,
                  userPrompt: rwUser,
                  apiConfig: config,
                );
                if (rwResult.isSuccess) {
                  final nb = TextCleaner.stripParagraphWrapQuotes(
                    TextCleaner.stripWrapQuotes(
                      TextCleaner.stripShotHeaders(
                        TextCleaner.stripDecorativeEmoji(
                          TextCleaner.normalizeAiOutput(
                            rwResult.content,
                            jsonMode: config.formatMode == 'json',
                          ),
                        ),
                      ),
                    ),
                  ).trim();
                  if (nb.length > 100) {
                    body = nb;
                    _addLog('✅ 分镜${i + 1}已按自审意见重写（${nb.length}字，第二稿直接采纳）');
                  } else {
                    _addLog('⚠️ 重写稿异常——保留首稿');
                  }
                } else {
                  _addLog('⚠️ 重写请求失败——保留首稿');
                }
              }
            } else {
              _addLog('ℹ️ 分镜${i + 1}自审请求失败——跳过');
            }
          }
        } finally {
          if (mounted) setState(() => _isGenerating = false);
        }
      }
      // 组装：结构照抄（世界书原样）+空行+正文+空行
      sb.writeln(shotBlock);
      sb.writeln();
      if (body.isNotEmpty) {
        // v513：原文相似度检测——镜级切片对照（名称外抄袭率>10%自动改写一轮）
        // v755：逐镜对照源=本镜原著切片（检测关=不对照）；不再回退场景切片
        final originSlice = state.writingPlagiarismCheck
            ? _shotTextOnly(state, arcKey, si, i)
            : '';
        if (originSlice.isNotEmpty) {
          final legitVocabBuf =
              StringBuffer(state.worldBook?.requirements ?? '');
          for (final e in state.worldBook!.entries.values) {
            legitVocabBuf.write(e.content);
          }
          final (ratio, hits) = PromptBuilder.copiedRatio(
            originSlice,
            body,
            legitVocab: legitVocabBuf.toString(),
          );
          _addLog(
            '📊 分镜${i + 1}原文相似度：${(ratio * 100).toStringAsFixed(1)}%（阈值10%）',
          );
          if (ratio > 0.10) {
            _addLog('⚠️ 抄袭片段：${hits.take(5).join(' / ')}');
            _addLog('🔄 自动改写中（要求：保持情节，名称外全部换说法）…');
            final rwSys =
                '你是网文改写助手。任务：把给定正文改写为原创表达——保持全部情节信息/人物/因果不变，但除人名/地名/专有名词外，与原文片段相同的句子必须换句式、换措辞重新表达。直接输出改写后的完整正文，不要任何说明。';
            final rwUser =
                '【需要改写的正文】\n$body\n\n【与原文雷同的片段（必须全部换说法）】\n${hits.take(8).join('\n')}';
            final rwResult = await state.api.callApi(
              systemPrompt: rwSys +
                  _deAiFor(state, adaptChain: !state.writingFreeContinue),
              userPrompt: rwUser,
              apiConfig: config,
            );
            if (rwResult.isSuccess) {
              // v551：改写输出先过归一化+JSON壳剥离（AI把改写结果包成
              // {"rewritten_text":"..."}回来，截图实证残渣进正文）
              final newBody = TextCleaner.stripWrapQuotes(
                TextCleaner.stripShotHeaders(
                  TextCleaner.stripDecorativeEmoji(
                    TextCleaner.normalizeAiOutput(
                      rwResult.content,
                      jsonMode: config.formatMode == 'json',
                    ),
                  ),
                ),
              ).trim();
              if (newBody.length >= body.length ~/ 2) {
                final (r2, _) = PromptBuilder.copiedRatio(
                  originSlice,
                  newBody,
                  legitVocab: legitVocabBuf.toString(),
                );
                _addLog(
                  '📊 改写后相似度：${(r2 * 100).toStringAsFixed(1)}%'
                  '${r2 <= 0.10 ? '（✓达标）' : '（⚠️仍超阈值，建议手动调整）'}',
                );
                body = newBody;
              } else {
                _addLog('⚠️ 改写返回过短（${newBody.length}字），保留原稿');
              }
            } else {
              _addLog('⚠️ 改写请求失败（${rwResult.statusCode}），保留原稿');
            }
          }
        }
        sb.writeln(body);
        sb.writeln();
      } else {
        failed++;
      }
      _addLog('✓ 分镜${i + 1}/${shotMatches.length}完成（正文${body.length}字）');
      await savePartial(); // v548：每镜实时保存
    }
    if (failed > 0) {
      _addLog('⚠️ 本场景${failed}个分镜正文空缺（结构保留，可"补缺失"增量生成）');
    }
    if (stopped) {
      _addLog('💡 已保存部分创作，打开后点"补缺失分镜"继续增量生成');
    }
    // v275：去重兜底（世界书条目自身带重复分镜时防止复制进正文）
    return TextCleaner.dedupeShotBlocks(sb.toString());
  }

  /// 单场景创作（v468 createSceneWriting：版本管理+保存txt）
Future<bool> _createSceneWriting( AppState state, String arcKey, int si, { bool batch = false, }) => TaskScope.run('writing', () => _createSceneWritingZoned(state, arcKey, si, batch: batch)); // v1732：任务来源打标（终端分页+多页并发）
/// v1732：被上方 [TaskScope.run] 包装器调用——整条异步链在任务来源zone内
  Future<bool> _createSceneWritingZoned(     AppState state,     String arcKey,     int si, {     bool batch = false,   }) async {
    state.api.clearAbort(); state.userAborted = false; // 清除上次abort残留（v187：含batch调用，防止批量中途终止残留传染）
    // 场景数据源同列表：世界书解析优先（保证列表与创作一致）
    final scenes = _writingScenes(state, arcKey);
    if (si >= scenes.length) return false;
    final scene = scenes[si];
    final sceneName = scene.$1;
    final wkey = '${arcKey}_$si';

    if (!batch) {
      setState(() => _isGenerating = true);
    }
    setState(() => _activeKeys.add(wkey));
    setState(() => _statusText = '正在创作：弧线$arcKey 场景${si + 1} $sceneName');
    _addLog('━━ 创作弧线$arcKey场景${si + 1}：$sceneName');

    try {
      // v313：模仿原文作者——按场景序号取样弧线原文范文
      String styleSample = '';
      String copyCheckSource = ''; // v754/v755：搬运检测对照源=完整场景切片（仅整场景）
      if (state.writingImitateAuthor) {
        styleSample = _buildStyleSample(state, arcKey, si);
        if (state.writingShotByShot) {
          // v755：逐镜不取场景切片——检测用镜级切片，prompt范文=镜级切片
        } else if (styleSample.isNotEmpty) {
          _addLog('✓ 注入文风范文${styleSample.length}字（场景切片前${styleSample.length}字）');
        } else {
          _addLog('⚠ 场景${si + 1}无锚定切片（旧数据）——未注入文风范文，请重新划分场景');
        }
      } else {
        // v813：改编模式——原著切片只作文风参考，不做衔接锚点（用户定稿：改编原理上不存在失忆）
        final ref = _buildStyleSample(state, arcKey, si);
        if (ref.isNotEmpty) {
          styleSample = ref;
          _addLog('✓ 改编模式：原著切片注入文风参考${ref.length}字（仅校准笔法）');
        }
      }
      // v755：防抄袭检测开关+逐镜不用场景切片对照
      if (state.writingPlagiarismCheck && !state.writingShotByShot) {
        copyCheckSource = _sceneSlice(state, arcKey, si);
      }
      // v313：范文搬运检测——合法词汇=世界书条目+创作要求（改编沿用的原著专名豁免）
      final legitVocabBuf = StringBuffer(state.worldBook?.requirements ?? '');
      state.worldBook?.entries.values.forEach((e) {
        legitVocabBuf.write(e.content);
      });
      final legitVocab = legitVocabBuf.toString();
      void checkSampleCopy(String content) {
        if (copyCheckSource.isEmpty) return;
        final hits = PromptBuilder.findCopiedPhrases(
          copyCheckSource,
          content,
          legitVocab: legitVocab,
        );
        if (hits.isNotEmpty) {
          _addLog(
            '⚠ 范文搬运检测：正文与范文疑似雷同${hits.length}处——${hits.take(5).join('、')}（非设定词汇请手动改写）',
          );
        } else {
          _addLog('✓ 范文搬运检测通过');
        }
      }
      // v570：映射表注入创作端（改编分镜为依据+映射兜底一致性）
      final mapTable = state.worldBook!.nameMapping.trim();
      final creationReq = mapTable.isEmpty
          ? state.worldBook!.requirements.trim()
          : '【改编映射表（全书级，最高优先级强制执行）】\n'
              '⚠️ 人物名一律保留原著名（换名由输出层映射表统一处理），禁止使用新名或自行改名；'
              '设定/规则类映射是语义替换，必须执行。'
              '映射表未收录的原著名同样保留原名照抄。\n$mapTable'
              '${state.worldBook!.requirements.trim().isEmpty ? '' : '\n\n${state.worldBook!.requirements.trim()}'}';
      final hasAdaptation = creationReq.isNotEmpty;
      // v582：条目无分镜结构（只改编到弧线层）自动转自由模式——
      // 免得prompt硬要求"按分镜逐一创作"而条目里没有分镜，AI要么拒写要么照抄范文
      final sceneEntryContent = state.worldBook!.entries.values
          .where((e) =>
              e.arcKey == arcKey.toString() &&
              (e.sceneTag == null || e.sceneTag!.isEmpty))
          .map((e) => e.content)
          .join('\n');
      final hasShotStruct =
          RegExp('分镜\\s*0*[1-9]').hasMatch(sceneEntryContent);
      final effectiveFree = (state.writingFreeContinue
              ? state.writingXuFree
              : state.writingFreeMode) ||
          !hasShotStruct;
      if (!state.writingFreeMode && !hasShotStruct) {
        _addLog('ℹ️ 条目无分镜结构（只改编到弧线层）——自动自由创作模式');
      }
      // v816/v1063：顶层模式分流——自由续写链（续写+自由开）/其余（沿分镜，
      // 续写条目有分镜走buildWritingSystemPrompt，续写语料usr照注）
      final isContinue =
          state.writingFreeContinue && state.writingXuFree;
      final String systemPrompt;
      if (isContinue) {
        systemPrompt = PromptBuilder.buildContinueWritingSystemPrompt() +
            _deAiFor(state, adaptChain: false) +
            state.writerStyleBlock +
            PromptBuilder.styleNoteAsk; // v952：续写链+风格卡+搭便车沉淀
        _addLog('🟦 续写创作链：独立续写system prompt（无分镜逻辑）');
      } else {
        var sp = PromptBuilder.buildWritingSystemPrompt(
          hasAdaptation: hasAdaptation,
          continueShots: state.writingFreeContinue, // v1063：续写沿分镜说明
        );
        // v545：自由改编——系统prompt末尾追加覆盖令（v816：仅改编链）
        if (effectiveFree && !state.writingFreeContinue) {
          sp += PromptBuilder.freeModeOverride();
        }
        systemPrompt = sp +
            _deAiFor(state, adaptChain: true) +
            state.writerStyleBlock +
            PromptBuilder.styleNoteAsk; // v952：风格卡+搭便车沉淀
        _addLog('🟧 改编创作链：改编system prompt${effectiveFree ? '（自由改编覆盖令）' : '（沿分镜）'}');
      }
      // v469对齐：前一场景正文结尾300字（衔接用）
      // v792：首场景/前一场景未写时——原著切片兜底（前一条弧线优先，本弧线次之）
      // 修续写弧线场景1断层：之前零上下文，AI凭条目硬写
      var prevEnding = '';
      var prevSource = '';
      if (si > 0) {
        final prev = state.writings['${arcKey}_${si - 1}'];
        if (prev != null && prev.content.isNotEmpty) {
          prevEnding = prev.content;
          prevSource = '前一场景正文';
        }
      }
      // v813：原著切片兜底仅限续写模式（改编模式衔接只靠已创作正文+世界书）
      if (prevEnding.isEmpty && state.writingFreeContinue) {
        final myNum = int.tryParse(arcKey.toString()) ?? 0;
        Arc? prevArc;
        for (final a in state.arcScan?.arcs ?? const <Arc>[]) {
          if (a.number == myNum - 1) {
            prevArc = a;
            break;
          }
        }
        final slice = (prevArc != null && prevArc.text.trim().isNotEmpty)
            ? prevArc.text
            : (state.arcScan?.arcs
                    .where((a) => a.number == myNum)
                    .firstWhere((a) => a.text.trim().isNotEmpty,
                        orElse: () => Arc(number: 0, title: '', chapterRange: ''))
                    .text ??
                '');
        if (slice.trim().isNotEmpty) {
          prevEnding = slice;
          prevSource = '原著前文切片';
        }
      }
      // v812：自由续写——最近场景（si-1）原著切片喂完整；再往前（si-2）喂概述
      String sliceContext = '';
      if (state.writingFreeContinue) {
        final an = state.arcAnalyses[arcKey.toString()];
        if (an != null) {
          final k1 = si - 1;
          if (k1 >= 0 && k1 < an.scenes.length &&
              an.scenes[k1].text.trim().isNotEmpty) {
            sliceContext += '【前一场景原著切片（完整）】\n${an.scenes[k1].text.trim()}\n\n';
          }
          final k2 = si - 2;
          if (k2 >= 0 && k2 < an.scenes.length &&
              an.scenes[k2].summary.trim().isNotEmpty) {
            sliceContext += '【前二场景概述】\n${an.scenes[k2].summary.trim()}\n\n';
          }
        } else {
          // v1097：续写弧线无原著拆解（an==null）——取原著最近有拆解弧线的
          // 尾场景正文做讲法实况参照（改编好=有原著实况托底，续写此前全凭
          // 层层推演的抽象指令硬写=结论性流水账；只学讲法，剧情以规划为准）
          for (final a in (state.arcScan?.arcs ?? const <Arc>[]).reversed) {
            if (a.chapterRange == '续写') continue;
            final aan = state.arcAnalyses[a.number.toString()];
            if (aan == null) continue;
            final scenes = aan.scenes
                .where((sc) => sc.text.trim().isNotEmpty)
                .toList();
            if (scenes.isEmpty) continue;
            final t = scenes.last.text.trim();
            sliceContext +=
                '【原著讲法实况参照（只学表述密度/对话节奏/细节呈现——剧情严格以续写规划为准）】\n${t.length > 2500 ? t.substring(t.length - 2500) : t}\n\n';
            break;
          }
        }
      }
      // v469对齐：弧线标题（从扫描结果找）
      var arcTitle = '';
      for (final a in state.completedArcs) {
        if (a.number.toString() == arcKey.toString()) {
          arcTitle = a.title;
          break;
        }
      }
      // v749/v751：场景概述只取改编条目场景头区（场景头→首个分镜间，
      // 与逐镜草稿开头同源）——禁止回退原著summary（素材污染）
      var sceneSummary = '';
      final wb = state.worldBook;
      final arcKeyStr = arcKey.toString();
      String? entryContent;
      if (wb != null) {
        final sceneEntries = wb.entries.values
            .where((e) => e.arcKey == arcKeyStr && e.sceneTag == '${arcKeyStr}_$si')
            .toList();
        if (sceneEntries.isNotEmpty) {
          entryContent = sceneEntries.first.content;
        } else {
          final arcEntries = wb.entries.values
              .where(
                (e) =>
                    e.arcKey == arcKeyStr &&
                    (e.sceneTag == null || e.sceneTag!.isEmpty),
              )
              .toList();
          if (arcEntries.isNotEmpty) {
            final content = arcEntries.first.content;
            final sm = RegExp('场景\\s*${si + 1}\\s*[：:]').firstMatch(content);
            if (sm != null) {
              final nextRe = RegExp(
                r'场景\s*\d+\s*[：:]|【世界观设定】|【人设】|【矛盾冲突】|【伏笔】|【弧线功能】|【不可逆变化】|【情绪曲线】|【作者脑洞】',
              );
              final nm = nextRe
                  .allMatches(content)
                  .where((m) => m.start >= sm.end)
                  .toList();
              entryContent = content.substring(
                sm.start,
                nm.isEmpty ? content.length : nm.first.start,
              );
            }
          }
        }
      }
      if (entryContent != null) {
        final lines = entryContent
            .split('\n')
            .skip(1) // 跳过场景头行
            .toList();
        final headLines = <String>[];
        for (final l in lines) {
          final t = l.trim();
          if (t.isEmpty) continue;
          if (RegExp(
            r'^[^\u4e00-\u9fa5\n]*[\[【]?分[镜景](头)?\s*\d+',
          ).hasMatch(t)) {
            break; // 到分镜1为止
          }
          headLines.add(t);
        }
        sceneSummary = headLines.join('\n').trim();
        if (sceneSummary.length > 500) {
          sceneSummary = sceneSummary.substring(0, 500);
        }
      }
      // v751：禁止回退原著summary（用户裁决：只能取改编后的场景概述，
      // 取不到就提示——原著摘要混入创作端=素材污染）
      if (sceneSummary.isEmpty) {
        _addLog('⚠️ 场景${si + 1}改编条目里没有场景概述（场景头→分镜1之间为空）——本场景概述不注入');
      }
      // v813：自由续写创作——条目注入换成统一续写语料（不再喂整条弧线条目全文）
      var wbEntriesForPrompt = state.worldBook!.entries;
      if (state.writingFreeContinue && state.writingXuFree) {
        final corpus = state.continueCorpus(arcKey.toString(), includeAnchor: false);
        if (corpus.isNotEmpty) {
          wbEntriesForPrompt = {
            'corpus_$arcKey': WBEntry(
              uid: 'corpus_$arcKey',
              key: '续写语料',
              comment: '续写统一语料',
              content: corpus,
              arcKey: arcKey.toString(),
            ),
          };
        }
      }
      if (isContinue) {
        final corpus = state.continueCorpus(arcKey.toString(), includeAnchor: false);
        _addLog('🟦 续写语料组装完成：${corpus.length}字（锚点${prevEnding.length}字·来源$prevSource·切片段${sliceContext.length}字·文风范文${styleSample.length}字）');
      }
      String userPrompt; // v1771：非final——生成后追加改编账本块
      if (isContinue) {
        userPrompt = PromptBuilder.buildContinueWritingUserPrompt(
          corpus: state.continueCorpus(arcKey.toString(), includeAnchor: false),
          prevEnding: prevEnding,
          prevSource: prevSource,
            sceneName: scene.$1,
          sceneChapterRange: scene.$2,
          sceneSummary: sceneSummary,
          requirements: creationReq,
          writingPrompt: state.writingPrompt,
          scenePrompt: state.writingScenePrompts[wkey] ?? '',
          arcTitle: arcTitle,
          styleSample: styleSample,
          attachments: [
            ...state.writingAttachments,
            ...(state.sceneAttachments[wkey] ?? const []),
          ],
          sceneIdx: si,
        );
      } else {
        userPrompt = PromptBuilder.buildWritingUserPrompt(
        arcKey,
        si,
        worldBookEntries: wbEntriesForPrompt,
        freeShotMode: effectiveFree,
        leanShots: false, // v731：精简功能移除
        sceneSummary: sceneSummary,
        requirements: creationReq,
        writingPrompt: state.writingPrompt,
        scenePrompt: state.writingScenePrompts[wkey] ?? '',
        arcTitle: arcTitle,
        prevEnding: prevEnding,
        prevSource: prevSource,
        sceneName: scene.$1,
        sceneChapterRange: scene.$2,
        // v357：attachments=全局文风素材+本场景内容素材
        attachments: [
          ...state.writingAttachments,
          ...(state.sceneAttachments[wkey] ?? const []),
        ],
        worldbuildingSystems: state.worldBook?.systems,
        styleSample: styleSample,
        );
      }
      // v1771：改编账本注入（截至本弧线之前——改编后世界的实体状态/未回收伏笔唯一事实源）
      final lgArc = int.tryParse(arcKey) ?? 0;
      final lg = state.adaptLedgerBlock(state.adaptLedgerBefore(lgArc), untilArc: lgArc - 1);
      if (lg.isNotEmpty) userPrompt = '$userPrompt\n\n$lg';

      final config = state.getApiConfig('writing');
      // v469对齐：提示词预览开关开启时，先弹预览确认后才发送（批量模式跳过——无人值守）
      // v368：批量也弹词链；取消=置userAborted让批量循环干净停
      // v511b：逐镜模式跳过场景级预览（那是整场景fallback路的prompt，
      // 逐镜不消费它=死预览误导"发的是这套"；逐镜每镜在内部自己弹）
      if (!state.writingShotByShot &&
          state.writingPromptPreview &&
          mounted) {
        final confirmed = await _showWritingPromptPreview(
          systemPrompt,
          userPrompt,
          '创作词链预览 — ${sceneName.isNotEmpty ? sceneName : '弧线$arcKey 场景${si + 1}'}',
        );
        if (!confirmed) {
          state.userAborted = true;
          _addLog('⏹ 已取消发送，批量终止');
          return false;
        }
      }
      _addLog('模型：${config.effectiveModel}');
      // v266：逐镜分步生成优先（结构由代码插入+AI只出纯正文——格式
      // 问题源头消失）；失败/无分镜自动fallback整场景老路
      if (state.writingShotByShot) {
        final shotByShotContent = await _generateShotByShot(
          state,
          config,
          arcKey,
          si,
          sceneName,
          styleSample: styleSample,
          batch: batch,
          sceneChapterRange: scene.$2,
        );
        if (shotByShotContent != null) {
        // v503c：内存content保留结构态（穿插渲染靠分镜头/场景头行）——
        // v415误剥回归修正：磁盘txt在下方txtContent单独剥，结构不进磁盘
        final (noteBody, styleNote) = state.stripStyleNote(shotByShotContent);
        if (styleNote.isNotEmpty) state.depositStyleNote(styleNote);
        final cleanContent = TextCleaner.decodeLiteralNewlines(
          TextCleaner.stripDecorativeEmoji(noteBody),
        );
          _addLog('逐镜生成完成：${cleanContent.length}字');
          // v548：逐镜草稿复用——实时保存已建draft时就地finalize
          // （内容更新+draft置false），不重复抬版本号
          final old = state.writings[wkey];
          WritingItem writing;
          if (old != null && old.draft) {
            writing = old;
            writing.content = cleanContent;
            writing.draft = false;
            writing.createdAt = DateTime.now();
          } else {
            var version = 1;
            final versions = <WritingItem>[];
            if (old != null) {
              version = old.version + 1;
              // v1898：历史版本不再累积（TA 08:08裁决只留最新）
            }
            writing = WritingItem(
              appBuild: AppVersion.build, // v1903
              key: wkey,
              arcKey: arcKey,
              sceneIdx: si,
              sceneName: sceneName,
              chapterRange: scene.$2,
              content: TextCleaner.fixShotBodyOrder(cleanContent),
              createdAt: DateTime.now(),
              version: version,
              versions: versions,
              model: config.effectiveModel,
              temperature: config.temperature,
              genMode: '逐镜 · ${_genModeLabel(state)}',
            );
          }
          state.writings[wkey] = writing;
          state.saveWritings();
          checkSampleCopy(cleanContent);
          var txtContent = TextCleaner.indentParagraphs(
            TextCleaner.stripQuotedFragment(
              TextCleaner.stripShotHeaders(cleanContent),
            ),
          ); // v880：孤儿引号清理补写盘链 // v874：txt正文层缩进（拷贝出来也带）
          if (state.writingModelNote && config.effectiveModel.isNotEmpty) {
            txtContent = '[模型：${config.effectiveModel} · 温度${config.temperature} · v${AppVersion.v}]\n\n$txtContent';
          }
          final path = state.storage.getWritingPath(
            arcKey,
            si,
            sceneName,
            scene.$2,
            writing.version,
          );
          state.storage.writeFile(path, txtContent);
          _addLog('✓ 已保存 v${writing.version}（${txtContent.length}字 → $path）');
          state.refresh();
          return true;
        }
      }
      var result = await state.api.callApi(
        task: '场景续写',  // v824任务级反馈
        systemPrompt: systemPrompt,
        userPrompt: userPrompt,
        apiConfig: config,
      );
      // 503模型过载自动重试（临时高负载，最多3次，间隔20s）；429配额问题重试无用直接报
      var retryCount = 0;
      while (result.statusCode == 503 &&
          retryCount < 3 &&
          !state.api.isAborted || state.userAborted) {
        retryCount++;
        _addLog('503模型过载，${20 * retryCount}s后自动重试（第$retryCount/3次）...');
        await Future.delayed(Duration(seconds: 20 * retryCount));
        if (state.api.isAborted) break;
        result = await state.api.callApi(
          systemPrompt: systemPrompt,
          userPrompt: userPrompt,
          apiConfig: config,
        );
      }

      // v264：连击计数——同会话伪JSON连续≥2次=中转稳定剥壳（gcli实测
      // 3/3全坏），重试纯属烧时间，跳过直接抢救；好输出归零计数
      if (result.isSuccess && config.formatMode == 'json') {
        state.pseudoJsonStreak = TextCleaner.jsonFormatBad(result.content)
            ? state.pseudoJsonStreak + 1
            : 0;
      }
      if (result.isSuccess &&
          config.formatMode == 'json' &&
          TextCleaner.jsonFormatBad(result.content) &&
          state.pseudoJsonStreak >= 2) {
        _addLog('同会话伪JSON已连击${state.pseudoJsonStreak}次（中转稳定剥壳），跳过重试直接抢救');
      }
      // v259：json模式格式坏重试（v256留的"上层hasError判定"钩子接线——
      // 伪JSON解不出时normalize返回原文，此前isSuccess只判HTTP成功，坏输出
      // 带着{和字面\n直接入库→提纯正则按真换行分行全部空转=提纯不了的根因）
      var fmtRetry = 0;
      while (result.isSuccess &&
          config.formatMode == 'json' &&
          TextCleaner.jsonFormatBad(result.content) &&
          fmtRetry < 2 &&
          state.pseudoJsonStreak < 2 &&
          !state.api.isAborted) {
        fmtRetry++;
        _addLog('⚠️ AI输出伪JSON格式坏（中转可能剥了response_format），10s后重试（第$fmtRetry/2次）...');
        await Future.delayed(const Duration(seconds: 10));
        if (state.api.isAborted) break;
        result = await state.api.callApi(
          systemPrompt: systemPrompt,
          userPrompt: userPrompt,
          apiConfig: config,
        );
      }
      if (result.isSuccess) {
        // v952：搭便车剥离——AI尾部<style-note>心得剥出落作家档案（不进正文）
        final (styleBody, styleNote) = state.stripStyleNote(result.content);
        if (styleNote.isNotEmpty) {
          result = ApiResult(
            content: styleBody,
          );
          state.depositStyleNote(styleNote);
        }
        // 入库清洗：v254先归一化（json/兼容混合输出：字面\n、JSON包装、
        // pair链、游离引号——23735字混合输出直接进正文的实测修复）再剥emoji
        var normalized = TextCleaner.normalizeAiOutput(
          result.content,
          jsonMode: config.formatMode == 'json',
        );
        // v259：重试后仍坏→伪JSON剥壳抢救（确定性变换：剥{壳+content前缀残片
        // +字面\n解码——不丢弃已生成内容，2.4万字白等一分多钟成本太高）
        if (config.formatMode == 'json' &&
            TextCleaner.jsonFormatBad(result.content)) {
          normalized = TextCleaner.salvagePseudoJson(result.content);
          _addLog('⚠️ 格式重试后仍坏，已剥壳抢救入库（${normalized.length}字）——内容建议抽查');
        }
        // v275：分镜块去重（整场景AI长输出重复退化——4万字输出实测
        /// 分镜9-73后从6复读一遍，去重保留首次）
        // v503c：同上，内存content保留结构态（穿插渲染依赖），磁盘txt单独剥
        var cleanContent = TextCleaner.stripParagraphWrapQuotes( // v750
          TextCleaner.decodeLiteralNewlines(
            TextCleaner.stripDecorativeEmoji(
              TextCleaner.dedupeShotBlocks(normalized),
            ),
          ),
        );
        // v741：顺序违规检测+判废重试（整场景AI漂移：正文写到分镜1结构块
        // 之前——v714判定式指令教AI在块附近写判定文、v738末位重申仍压不住，
        // 代码级兜底：结构块前检出>=40字正文=拒收，带违规说明重试一次）
        final headRe741 = RegExp(
          r'^[^\u4e00-\u9fa5\n]*#*\s*[\[【]?分[镜景](头)?\s*\d+\s*[\]】]?',
          multiLine: true,
        );
        String leadProseOf(String t) {
          final hm = headRe741.firstMatch(t);
          if (hm == null) return '';
          var lead = t.substring(0, hm.start);
          lead = lead.replaceAll(
            RegExp(r'^\[模型[：:].*?\]\s*$', multiLine: true),
            '',
          );
          lead = lead.replaceAll(
            RegExp(r'^[^\u4e00-\u9fa5\n]*场景\s*\d+\s*[：:].*$', multiLine: true),
            '',
          );
          // v743：场景头后的单段≤150字=场景概述，放行不算违规
          // （v738铁律误伤概述——v12起草稿头部概述消失）
          final paras = lead
              .split(RegExp(r'\n\s*\n'))
              .where((e) => e.trim().isNotEmpty)
              .toList();
          if (paras.length <= 1 && lead.length <= 150) return '';
          return lead.trim();
        }

        var leadProse = leadProseOf(cleanContent);
        if (leadProse.length >= 40) {
          _addLog('⚠️ 顺序违规：分镜1结构块前有${leadProse.length}字正文（判废拒收），重试一次...');
          final retryUser =
              '$userPrompt\n\n## ⚠️ 上一次输出已拒收：你把正文写在了分镜1结构块之前。'
              '请重新输出完整内容：第一行=场景头，之后每个分镜必须【结构块行在前→该镜正文在后】，'
              '任何正文不得出现在"分镜1"行之前，严禁先写正文再补结构块。';
          final rRetry = await state.api.callApi(
            systemPrompt: systemPrompt,
            userPrompt: retryUser,
            apiConfig: config,
          );
          if (rRetry.isSuccess) {
            var n2 = TextCleaner.normalizeAiOutput(
              rRetry.content,
              jsonMode: config.formatMode == 'json',
            );
            n2 = TextCleaner.decodeLiteralNewlines(
              TextCleaner.stripDecorativeEmoji(
                TextCleaner.dedupeShotBlocks(n2),
              ),
            );
            if (leadProseOf(n2).length < 40) {
              cleanContent = n2;
              _addLog('✓ 重试输出顺序合规，已采用（${n2.length}字）');
            } else {
              _addLog('⚠️ 重试仍违规，保留原输出——请用分镜卡手动修复顺序');
            }
          } else {
            _addLog('重试请求失败：${rRetry.error ?? rRetry.statusCode}，保留原输出');
          }
        }
        _addLog('API返回：${result.content.length}字');
        // v513b：整场景原文相似度检测——场景切片对照
        // v613：自动改写停用（全场景重写效果差，语气/衔接易打断）——只报相似度，
        // 抄袭严重的镜用分镜卡"✨重写"单镜修复；逐镜模式的单镜自动改写保留
        const autoRewriteScene = false;
        final originSlice = _sceneSlice(state, arcKey, si);
        if (originSlice.isNotEmpty) {
          final legitVocabBuf =
              StringBuffer(state.worldBook?.requirements ?? '');
          for (final e in state.worldBook!.entries.values) {
            legitVocabBuf.write(e.content);
          }
          final (ratio, hits) = PromptBuilder.copiedRatio(
            originSlice,
            cleanContent,
            legitVocab: legitVocabBuf.toString(),
          );
          _addLog(
            '📊 整场景原文相似度：${(ratio * 100).toStringAsFixed(1)}%（阈值10%）',
          );
          if (ratio > 0.10) {
            _addLog('⚠️ 抄袭片段：${hits.take(5).join(' / ')}');
            // v613：整场景自动改写屏蔽（改写全场景效果差，整体语气/衔接易被打断）
            // ——只报相似度，抄袭严重的镜留待手动单镜重写（分镜卡✨改写保留）
            _addLog('💡 整场景自动改写已停用——请用分镜卡"✨重写"单镜修复抄袭片段');
          }
          if (autoRewriteScene && ratio > 0.10) {
            final rwSys =
                '你是网文改写助手。任务：把给定创作正文改写为原创表达——保持全部情节信息/人物/因果/场景结构不变；以"场景N："或"分镜N"开头的结构行原样保留；其余正文段落中，除人名/地名/专有名词外，与原文片段相同的句子必须换句式、换措辞重新表达。直接输出改写后的完整内容，不要任何说明。';
            final rwUser =
                '【需要改写的正文】\n$cleanContent\n\n【与原文雷同的片段（必须全部换说法）】\n${hits.take(8).join('\n')}';
            final rwResult = await state.api.callApi(
              systemPrompt: rwSys +
                  _deAiFor(state, adaptChain: !state.writingFreeContinue),
              userPrompt: rwUser,
              apiConfig: config,
            );
            if (rwResult.isSuccess) {
              final newContent = TextCleaner.stripWrapQuotes(
                TextCleaner.stripDecorativeEmoji(rwResult.content),
              ).trim();
              if (newContent.length >= cleanContent.length ~/ 2) {
                final (r2, _) = PromptBuilder.copiedRatio(
                  originSlice,
                  newContent,
                  legitVocab: legitVocabBuf.toString(),
                );
                _addLog(
                  '📊 改写后相似度：${(r2 * 100).toStringAsFixed(1)}%'
                  '${r2 <= 0.10 ? '（✓达标）' : '（⚠️仍超阈值，建议手动调整）'}',
                );
                cleanContent = newContent;
              } else {
                _addLog('⚠️ 改写返回过短（${newContent.length}字），保留原稿');
              }
            } else {
              _addLog('⚠️ 改写请求失败（${rwResult.statusCode}），保留原稿');
            }
          }
        }
        final old = state.writings[wkey];
        var version = 1;
        final versions = <WritingItem>[];
        if (old != null) {
          // v1898：历史版本不再累积（TA 08:08裁决只留最新），版本号保留递增
          version = old.version + 1;
        }
        // v1057：正文自审——独立AI终审（事件驱动执行/对白纪律/概述分镜对齐/作家风格），
        // FAIL带意见重写一次（二稿直接采纳）；choreoSelfReview开关关=零成本跳过
        if (state.choreoSelfReview && cleanContent.trim().length > 300) {
          setState(() => _isGenerating = true);
          try {
            _addLog('🤖 正文自审中…');
            final rvSys = '你是资深网文主编，对刚创作的场景正文做终审。逐条审核（任一不过=FAIL）：\n'
                '1.事件驱动执行：剧情以角色行动/对话交锋/角色互动/心理活动/势力矛盾关系的演变推进——'
                '出现成段的手指动作/微表情/眼神闪动/静态环境外貌描写=FAIL\n'
                '角色活动与互动细节充分：关键交锋/协作/试探/对抗要有具体的动作、具体台词、来回回合的展开（至少2-3个回合），一笔带过、只给结论、直接跳过过程=FAIL\n'
                '6.角色OOC与全知穿帮（硬伤）：角色言行符合原著人设与当下信息边界——角色不该知道的事不能知道/不能说（未被告知的名字、秘密、事件），没被介绍认识的角色不能被直接叫出名字（全知穿帮），性格立场崩坏=OOC\n'                '7.3b.韩编检查（硬性）：压力阶梯——得失成对（小收益附带新代价）逐级逼近底线，一路顺风平推=FAIL；信息差——关键信息不提前交底，三层标注（牵挂/钩子/潜意识）与规划一致，提前剧透=FAIL；B故事——A线冲突间有支点戏对照，长期缺B线=FAIL\n'
                '2.对白纪律：对白用引号写具体台词，出现"他愤怒地指责"式概括转述=FAIL\n'
                '3.对齐：正文符合场景概述与分镜序列，未跳镜未烂尾\n'
                '4.风格符合【作家风格卡】特征\n'
                '输出格式：第一行只写PASS或FAIL；FAIL时从第二行写具体问题清单';
            final rvUsr =
                '${state.writerStyleBlock.isEmpty ? '' : '${state.writerStyleBlock}\n\n'}【待审正文】\n$cleanContent';
            final rvOk = await PromptPreview.maybePreview(
              context,
              sysPrompt: rvSys,
              userPrompt: rvUsr,
              title: '正文自审词链预览',
              enabled: state.wbPromptPreview,
            );
            if (rvOk) {
              final rvResult = await state.api.callApi(
                task: '正文自审',
                systemPrompt: rvSys,
                userPrompt: rvUsr,
                apiConfig: config,
              );
              if (rvResult.isSuccess) {
                final rvOut =
                    TextCleaner.normalizeAiOutput(rvResult.content).trim();
                if (rvOut.toUpperCase().startsWith('PASS')) {
                  _addLog('✅ 正文自审通过');
                } else if (rvOut.toUpperCase().startsWith('FAIL')) {
                  final reason = rvOut.substring(4).trim();
                  _addLog('⛔ 正文自审不合格——带意见重写一次');
                  if (reason.isNotEmpty) _addLog('自审意见：$reason');
                  final rwUser =
                      '$userPrompt\n\n## ⚠️ 上一稿被主编自审否决，必须针对以下问题重写：\n$reason';
                  final rwResult = await state.api.callApi(
                    task: '正文重写',
                    systemPrompt: systemPrompt,
                    userPrompt: rwUser,
                    apiConfig: config,
                  );
                  if (rwResult.isSuccess) {
                    final (rwBody, rwNote) =
                        state.stripStyleNote(rwResult.content);
                    if (rwNote.isNotEmpty) state.depositStyleNote(rwNote);
                    final n2 = TextCleaner.stripParagraphWrapQuotes(
                      TextCleaner.decodeLiteralNewlines(
                        TextCleaner.stripDecorativeEmoji(
                          TextCleaner.dedupeShotBlocks(
                            TextCleaner.normalizeAiOutput(
                              rwBody,
                              jsonMode: config.formatMode == 'json',
                            ),
                          ),
                        ),
                      ),
                    );
                    if (n2.trim().length > 200) {
                      cleanContent = n2;
                      _addLog('✅ 已按自审意见重写（${n2.length}字，第二稿直接采纳）');
                    } else {
                      _addLog('⚠️ 重写稿异常——保留首稿');
                    }
                  } else {
                    _addLog('⚠️ 重写请求失败——保留首稿');
                  }
                }
              } else {
                _addLog('⚠️ 自审调用失败——按首稿采纳');
              }
            }
          } finally {
            if (mounted) setState(() => _isGenerating = false);
          }
        }
        final writing = WritingItem(
          appBuild: AppVersion.build, // v1903
          key: wkey,
          arcKey: arcKey,
          sceneIdx: si,
          sceneName: sceneName,
          chapterRange: scene.$2,
          content: cleanContent,
          createdAt: DateTime.now(),
          version: version,
          versions: versions,
          model: config.effectiveModel,
          temperature: config.temperature,
          genMode: '整场景 · ${_genModeLabel(state)}',
        );
        state.writings[wkey] = writing;
        state.saveWritings();
        checkSampleCopy(cleanContent);

        // 保存txt（纯正文，可选模型备注）
        // v259：导出前存量伪JSON剥壳（坏格式导出=提纯失败另一半）
        var txtContent = TextCleaner.indentParagraphs(
          TextCleaner.stripQuotedFragment(
            TextCleaner.stripShotHeaders(
              (config.formatMode == 'json' &&
                      TextCleaner.jsonFormatBad(cleanContent))
                  ? TextCleaner.salvagePseudoJson(cleanContent)
                  : cleanContent,
            ),
          ),
        ); // v880：补缩进(v875漏改)+孤儿引号清理(v870只挂了查看器,写盘链漏了)
        final note = _txtNote(
          state,
          model: config.effectiveModel,
          temp: config.temperature,
        );
        if (note != null) txtContent = '$note\n\n$txtContent';
        final path = state.storage.getWritingPath(
          arcKey,
          si,
          sceneName,
          scene.$2,
          version,
        );
        state.storage.writeFile(path, txtContent);
        _addLog('✓ 已保存 v$version（${txtContent.length}字 → $path）');
        state.refresh();
        return true;
      } else {
        _addLog('API错误：${result.error}');
        return false;
      }
    } catch (e) {
      if (state.api.isAborted || state.userAborted) {
        _addLog('⏹ 已终止');
      } else {
        _addLog('异常：$e');
      }
      return false;
    } finally {
      setState(() => _activeKeys.remove(wkey));
      if (!batch) {
        setState(() {
          _isGenerating = false;
          _statusText = '';
        });
      }
    }
  }

  /// 批量创作（v468：逐场景串行，可终止，失败即停）
Future<void> _generateAll(AppState state, {required bool skipCreated}) => TaskScope.run('writing', () => _generateAllZoned(state, skipCreated: skipCreated)); // v1732：任务来源打标（终端分页+多页并发）
/// v1732：被上方 [TaskScope.run] 包装器调用——整条异步链在任务来源zone内
  Future<void> _generateAllZoned(AppState state, {required bool skipCreated}) async {
    state.api.clearAbort(); state.userAborted = false; // 清除上次abort残留（v187）
    final arcs = _writingArcs(state);
    if (state.worldBook == null) return;

    // 收集待创作场景
    final pending = <String, List<int>>{};
    for (final arc in arcs) {
      final arcKey = arc.number.toString();
      final scenes = _writingScenes(state, arcKey);
      if (scenes.isEmpty) continue;
      final list = <int>[];
      for (var si = 0; si < scenes.length; si++) {
        if (skipCreated && state.writings.containsKey('${arcKey}_$si'))
          continue;
        list.add(si);
      }
      if (list.isNotEmpty) pending[arcKey] = list;
    }
    if (pending.isEmpty) {
      _addLog('没有需要创作的场景');
      return;
    }
    final totalScenes = pending.values.fold<int>(0, (a, b) => a + b.length);
    setState(() => _isGenerating = true);
    _addLog(
      '批量创作开始：${pending.length}条弧线 $totalScenes个场景${skipCreated ? '（跳过已创作）' : '（全部重创）'}',
    );

    var done = 0;
    var failed = 0;
    // v368：全程try/finally——异常逃逸进度条永久卡死（v285同款病）
    try {
      for (final entry in pending.entries) {
        if (state.api.isAborted || state.userAborted) {
          _addLog('⏹ 批量创作被终止');
          break;
        }
        for (final si in entry.value) {
          if (state.api.isAborted || state.userAborted) {
            _addLog('⏹ 批量创作被终止');
            break;
          }
          done++;
          setState(() => _statusText = '批量创作：$done/$totalScenes');
          final ok = await _createSceneWriting(state, entry.key, si, batch: true);
          if (state.api.isAborted || state.userAborted) break; // 终止优先
          if (!ok) {
            failed++;
            _addLog('❌ 终止批量（连续失败）');
            break;
          }
        }
        if (failed > 0) break;
      }
      _addLog('批量创作完成：成功${done - failed} 失败$failed');
    } finally {
      if (!mounted) return;
      setState(() {
        _isGenerating = false;
        _statusText = '';
      });
    }
  }

  /// v469对齐：创作提示词预览对话框（SYSTEM PROMPT折叠+USER PROMPT格式化高亮）
  /// 返回true=确认发送
  Future<bool> _showWritingPromptPreview(
    String sysPrompt,
    String userPrompt,
    String title,
  ) async {
    final result = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AlertDialog(
        title: Text(title, style: const TextStyle(fontSize: 15)),
        contentPadding: const EdgeInsets.fromLTRB(12, 12, 12, 0),
        content: SizedBox(
          width: double.maxFinite,
          height: MediaQuery.of(ctx).size.height * 0.7,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              // SYSTEM PROMPT（折叠）
              ExpansionTile(
                tilePadding: EdgeInsets.zero,
                dense: true,
                title: const Text(
                  'SYSTEM PROMPT（点击展开/折叠）',
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w600,
                    color: V469Style.accent,
                  ),
                ),
                children: [
                  Container(
                    width: double.infinity,
                    constraints: const BoxConstraints(maxHeight: 200),
                    padding: const EdgeInsets.all(8),
                    decoration: BoxDecoration(
                      color: V469Style.surfaceAlt,
                      borderRadius: BorderRadius.circular(4),
                    ),
                    child: SingleChildScrollView(
                      child: SelectableText(
                        sysPrompt,
                        style: TextStyle(
                          fontSize: 10.5,
                          height: 1.5,
                          color: V469Style.textMuted,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              // USER PROMPT（格式化）
              const Text(
                'USER PROMPT',
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w600,
                  color: V469Style.accent,
                ),
              ),
              const SizedBox(height: 6),
              Expanded(
                child: Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(8),
                  decoration: BoxDecoration(
                    color: V469Style.surfaceAlt,
                    borderRadius: BorderRadius.circular(4),
                    border: Border.all(color: V469Style.border),
                  ),
                  child: SingleChildScrollView(
                    child: _formatUserPromptForPreview(userPrompt),
                  ),
                ),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('确认发送'),
          ),
        ],
      ),
    );
    return result ?? false;
  }

  /// v469 formatUserPromptForPreview：USER PROMPT逐行格式化
  /// 场景头红、##标题金棕、分镜头slate卡（含[维度]解析）、字段行图标+色、普通行灰
  Widget _formatUserPromptForPreview(String text) {
    final lines = text.split('\n');
    final widgets = <Widget>[];
    var shotCount = 0;
    for (final raw in lines) {
      var t = raw.trim();
      // markdown头剥离
      final md = RegExp(r'^(#{1,4})\s+(.+)').firstMatch(t);
      if (md != null) t = md.group(2)!.trim();
      if (t.isEmpty) {
        widgets.add(const SizedBox(height: 6));
        continue;
      }
      // 场景头：场景N：名称（范围）
      final sc = RegExp(r'^[^\u4e00-\u9fa5\n]*场[景面]\s*(\d+)\s*[：:]\s*(.+)')
          .firstMatch(t);
      if (sc != null) {
        widgets.add(
          Padding(
            padding: const EdgeInsets.only(top: 6, bottom: 3),
            child: Text.rich(
              TextSpan(
                children: [
                  TextSpan(
                    text: '场景${sc.group(1)}：',
                    style: TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w700,
                      color: V469Style.sceneHeadDeep,
                    ),
                  ),
                  TextSpan(
                    text: sc.group(2),
                    style: TextStyle(
                      fontSize: 11.5,
                      color: V469Style.sceneHeadName,
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
        shotCount = 0;
        continue;
      }
      // 分镜头：分镜N：内容 [维度] ...
      // AI输出格式漂移容错（v91实测：后半段分镜编号/冒号漂移）：编号可选fallback序号，容忍分镜头
      // v606：容忍｜分隔（inline格式"分镜1｜焦点…"）
      final sh = RegExp(r'^[^\u4e00-\u9fa5\n]*分[镜头]头?\s*(\d+)?\s*[：:｜]\s*(.*)')
          .firstMatch(t);
      if (sh != null) {
        shotCount++;
        widgets.add(
          Container(
            margin: const EdgeInsets.symmetric(vertical: 2),
            padding: const EdgeInsets.all(5),
            decoration: BoxDecoration(
              color: V469Style.shotBg,
              borderRadius: BorderRadius.circular(4),
              border: Border.all(color: V469Style.shotBorder),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text.rich(
                  TextSpan(
                    children: [
                      TextSpan(
                        text: '分镜${sh.group(1) ?? shotCount} ',
                        style: TextStyle(
                          fontSize: 10,
                          fontWeight: FontWeight.w700,
                          color: V469Style.shotBadgeFg,
                        ),
                      ),
                      TextSpan(
                        text: sh.group(2) ?? '',
                        style: TextStyle(
                          fontSize: 10.5,
                          color: V469Style.shotBadgeFg,
                          height: 1.4,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        );
        continue;
      }
      // 字段行：标签：值（焦点/镜头/视角/投放/意图/转场/篇幅/文笔节奏）
      final fld = RegExp(
        r'^(焦点|镜头类型|镜头子类型|视角|投放信息?|意图|转场|篇幅|文笔节奏|语感|笔墨|语感锚|笔墨配额|功能抽象|叙事功能|段落|Paras|内容|关键词|条目)\s*[：:]\s*(.*)',
      ).firstMatch(t);
      if (fld != null) {
        final label = fld.group(1)!;
        final value = fld.group(2) ?? '';
        final (icon, color) = switch (label) {
          '焦点' => ('🎯', const Color(0xFF1E40AF)),
          '镜头类型' || '镜头子类型' => ('🎬', const Color(0xFF475569)),
          '视角' => ('👁', const Color(0xFF3730A3)),
          '投放信息' || '投放' => ('📋', const Color(0xFF475569)),
          '意图' => ('💡', const Color(0xFF92400E)),
          '转场' => ('✂️', const Color(0xFF0F766E)),
          '篇幅' => ('📏', const Color(0xFF7C3AED)),
          '文笔节奏' => ('✍', const Color(0xFFDB2777)),
          '语感' => ('🎙', const Color(0xFFB45309)),
          '笔墨' => ('🖌', const Color(0xFF0369A1)),
          '功能抽象' || '叙事功能' || '段落' || 'Paras' => ('🧩', const Color(0xFF0F766E)),
          '条目' => ('📖', const Color(0xFF8B6914)),
          '关键词' => ('🔑', const Color(0xFF6B5D54)),
          _ => ('▸', const Color(0xFF475569)),
        };
        widgets.add(
          Container(
            margin: const EdgeInsets.only(top: 2),
            padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
            decoration: BoxDecoration(
              color: color.withOpacity(0.08),
              borderRadius: BorderRadius.circular(3),
            ),
            child: Text.rich(
              TextSpan(
                children: [
                  TextSpan(
                    text: '$icon ${fld.group(1)}：',
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                      color: V469Style.brighten(color), // v1888夜间提亮
                    ),
                  ),
                  TextSpan(
                    text: value,
                    style: TextStyle(
                      fontSize: 11,
                      color: V469Style.textSec,
                      height: 1.4,
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
        continue;
      }
      // ## 标题行（章节范围参考/创作要求等）
      if (md != null) {
        widgets.add(
          Padding(
            padding: const EdgeInsets.only(top: 6, bottom: 2),
            child: Text(
              t,
              style: const TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w700,
                color: V469Style.accent,
              ),
            ),
          ),
        );
        continue;
      }
      // 普通行（含⚠️警示行）
      final isWarn =
          t.startsWith('⚠') || t.startsWith('这是该弧线') || t.startsWith('该场景');
      widgets.add(
        Padding(
          padding: const EdgeInsets.only(top: 1.5),
          child: Text(
            t,
            style: TextStyle(
              fontSize: 10.5,
              height: 1.5,
              color: isWarn
                  ? V469Style.brighten(const Color(0xFFB45309))
                  : V469Style.textSec,
              fontWeight: isWarn ? FontWeight.w500 : FontWeight.w400,
            ),
          ),
        ),
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: widgets,
    );
  }


  /// inline正文浏览卡（v469单页样式）：标题全显+A-/A+/✎编辑/✕关闭+穿插渲染+编辑保存同步txt
  Widget _buildInlineViewer(AppState state, WritingItem w) {
    // v379：历史版本快照=严格只读——禁止编辑/写回世界书（只有当前版可回写）
    final readOnly = identical(w, _viewerOverride);
    final title =
        '弧线${w.arcKey} · 场景${w.sceneIdx + 1}'
        '${w.chapterRange.isNotEmpty ? " · ${w.chapterRange.replaceAll("第", "").replaceAll("章", "")}" : ""}';
    return Container(
      height: MediaQuery.of(context).size.height * 0.78,
      margin: const EdgeInsets.fromLTRB(8, 4, 8, 4),
      decoration: BoxDecoration(
        // v1554：夜间跟随
        color: Theme.of(context).scaffoldBackgroundColor,
        border: Border.all(color: V469Style.border),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Column(
        children: [
          // 标题行（全显wrap）+工具栏
          Padding(
            padding: const EdgeInsets.fromLTRB(10, 8, 6, 0),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  w.sceneName.isNotEmpty ? w.sceneName : title,
                  style: const TextStyle(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w700,
                    height: 1.3,
                  ),
                ),
                // v1909：元信息独占一行+工具按钮Wrap自动换行（TA 09:08
                // 手机截图：单行Row超宽，测浓度截出屏幕）——按键同步改小
                Text(
                        '${w.chapterRange} · ${w.content.length}字 · 草稿v${w.version} · v${w.appBuild > 0 ? w.appBuild : AppVersion.v}'
                        '${w.createdAt != null ? " · ${_fmtDateTime(w.createdAt!)}" : ""}'
                        // v639：查看器同步显示模型@温度
                        '${w.model.isNotEmpty ? " · ${w.model}@${w.temperature}" : ""}'
                        '${w.genMode.isNotEmpty ? " · ${w.genMode}" : ""}'
                        '${w.draft ? " · 草稿" : ""}',
                        style: TextStyle(
                          fontSize: 10.5,
                          color: V469Style.textMuted,
                        ),
                        // v873：2行全显——1行截断=版本号/模式被吃（用户实测）
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                    const SizedBox(height: 2),
                    Wrap(
                      spacing: 2,
                      runSpacing: 0,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                    TextButton(
                      onPressed: () => setState(
                        () {
                          _viewerFontSize = (_viewerFontSize - 1).clamp(
                            10,
                            28,
                          );
                          _saveViewerFontSize(); // v1902
                        },
                      ),
                      style: TextButton.styleFrom(
                        minimumSize: const Size(30, 26),
                        padding: const EdgeInsets.symmetric(horizontal: 5),
                      ),
                      child: const Text('A-', style: TextStyle(fontSize: 12)),
                    ),
                    TextButton(
                      onPressed: () => setState(
                        () {
                          _viewerFontSize = (_viewerFontSize + 1).clamp(
                            10,
                            28,
                          );
                          _saveViewerFontSize(); // v1902
                        },
                      ),
                      style: TextButton.styleFrom(
                        minimumSize: const Size(30, 26),
                        padding: const EdgeInsets.symmetric(horizontal: 5),
                      ),
                      child: const Text('A+', style: TextStyle(fontSize: 12)),
                    ),
                    readOnly
                        ? const SizedBox.shrink()
                        : TextButton(
                      onPressed: () {
                        if (_viewerEditing) {
                          // 💾保存：分镜结构变化写回世界书+全文写json+纯正文写txt
                          final oldContent = w.content;
                          w.content = _viewerCtrl.text;
                          final written = _saveFullWriting(
                            state,
                            w,
                            oldContent,
                          );
                          setState(() {
                            _viewerEditing = false;
                            _viewerSavedFlash = true;
                          });
                          Future.delayed(
                            const Duration(milliseconds: 1500),
                            () {
                              if (mounted) {
                                setState(() => _viewerSavedFlash = false);
                              }
                            },
                          );
                          _addLog(
                            '✓ 已保存（分镜${written > 0 ? "结构变化已写回世界书$written条，" : "结构无变化，"}正文已覆盖txt）',
                          );
                          ScaffoldMessenger.of(context).showSnackBar(
                            SnackBar(
                              content: Text(
                                written > 0
                                    ? '已保存（$written条分镜结构写回世界书+正文覆盖txt）'
                                    : '已保存（正文已覆盖txt）',
                              ),
                              duration: const Duration(seconds: 1),
                            ),
                          );
                        } else {
                          _viewerCtrl.text = w.content;
                          setState(() => _viewerEditing = true);
                        }
                      },
                      style: TextButton.styleFrom(
                        minimumSize: const Size(0, 26),
                        padding: const EdgeInsets.symmetric(horizontal: 5),
                      ),
                      child: Text(
                        _viewerSavedFlash
                            ? '✓已保存'
                            : _viewerEditing
                            ? '💾保存'
                            : '✎编辑',
                        style: TextStyle(
                          fontSize: 11.5,
                          color: _viewerSavedFlash
                              ? const Color(0xFF16A34A)
                              : null,
                          fontWeight: _viewerSavedFlash
                              ? FontWeight.w700
                              : null,
                        ),
                      ),
                    ),
                    // v608：复制纯正文（不含备注行/分镜结构行）
                    TextButton(
                      onPressed: () async {
                        final pure = TextCleaner.stripShotHeaders(
                          _viewContent(w, state),
                        ).trim();
                        await Clipboard.setData(ClipboardData(text: pure));
                        if (context.mounted) {
                          ScaffoldMessenger.of(context).showSnackBar(
                            SnackBar(
                              content: Text('已复制纯正文（${pure.length}字，不含备注/结构行）'),
                              duration: const Duration(seconds: 1),
                            ),
                          );
                        }
                      },
                      style: TextButton.styleFrom(
                        minimumSize: const Size(0, 26),
                        padding: const EdgeInsets.symmetric(horizontal: 5),
                      ),
                      child: const Text(
                        '📋复制',
                        style: TextStyle(fontSize: 11.5),
                      ),
                    ),
                    // v1898：导出（share_plus分享当前版txt）——TA 08:08：
                    // 重要版本靠导出保留
                    TextButton(
                      onPressed: () async {
                        final pure = TextCleaner.stripShotHeaders(
                          _viewContent(w, state),
                        ).trim();
                        final path = state.storage.getWritingPath(
                          w.arcKey,
                          w.sceneIdx,
                          w.sceneName,
                          w.chapterRange,
                          w.version,
                        );
                        final note = _txtNote(
                          state,
                          model: w.model,
                          temp: w.temperature,
                        );
                        state.storage.writeFile(
                          path,
                          '${note ?? ''}\n\n$pure'.trim(),
                        );
                        await Share.shareXFiles([XFile(path)],
                            text: '${w.sceneName} v${w.version}');
                      },
                      style: TextButton.styleFrom(
                        minimumSize: const Size(0, 26),
                        padding: const EdgeInsets.symmetric(horizontal: 5),
                      ),
                      child: const Text('📤导出',
                          style: TextStyle(fontSize: 11.5)),
                    ),
                    // v1898：导入txt成为本场景最新版本（历史版本已停累积）
                    TextButton(
                      onPressed: (_viewerEditing || _isGenerating)
                          ? null
                          : () async {
                              final pick = await FilePickerService.pickTextFile();
                              if (pick == null) return;
                              final bytes = await pick.readAsBytes();
                              final impText = EncodingDetector.decode(
                                  Uint8List.fromList(bytes));
                              if (impText.trim().isEmpty) return;
                              final old = state.writings[w.key];
                              final nv = (old?.version ?? 0) + 1;
                              state.writings[w.key] = WritingItem(
                                key: w.key,
                                appBuild: AppVersion.build, // v1903：导入时刻
                                arcKey: w.arcKey,
                                sceneIdx: w.sceneIdx,
                                sceneName: w.sceneName,
                                chapterRange: w.chapterRange,
                                content: impText,
                                createdAt: DateTime.now(),
                                version: nv,
                                model: '导入',
                                genMode: '导入txt（${impText.length}字）',
                              );
                              state.saveWritings();
                              if (mounted) {
                                setState(() {
                                  _viewerSavedFlash = true;
                                });
                                Future.delayed(
                                    const Duration(seconds: 1), () {
                                  if (mounted) {
                                    setState(() => _viewerSavedFlash = false);
                                  }
                                });
                              }
                              _addLog('📥 已导入txt→v$nv（${impText.length}字 → ${pick.path}）');
                            },
                      style: TextButton.styleFrom(
                        minimumSize: const Size(0, 26),
                        padding: const EdgeInsets.symmetric(horizontal: 5),
                      ),
                      child: const Text('📥导入',
                          style: TextStyle(fontSize: 11.5)),
                    ),
                    // v1225：朱雀AI浓度检测（只测纯正文，结果直接着色正文段落）
                    TextButton(
                      onPressed: (_zhuqueBusy || _viewerEditing)
                          ? null
                          : () => _zhuqueCheck(w, state),
                      style: TextButton.styleFrom(
                        minimumSize: const Size(0, 26),
                        padding: const EdgeInsets.symmetric(horizontal: 5),
                      ),
                      child: Text(
                        _zhuqueBusy ? '⏳检测中' : '🔬测浓度',
                        style: const TextStyle(fontSize: 11.5),
                      ),
                    ),
                    // v268：补缺失分镜按钮（结构在正文空的分镜逐个
                    // 增量生成——逐镜停机/中止后续写入口）
                    Builder(
                      builder: (ctx) {
                        final ws = _splitShots(w.content);
                        var miss = 0;
                        for (var i = 0; i < ws.length; i++) {
                          final blk = w.content.substring(ws[i].start, ws[i].end);
                          final st = _shotStructLines(blk).trim();
                          if (st.isNotEmpty && blk.trim() == st) miss++;
                        }
                        if (miss == 0 || _viewerEditing || readOnly) {
                          return const SizedBox.shrink();
                        }
                        return TextButton(
                          onPressed: (_shotGenBusy || _isGenerating)
                              ? null
                              : () => _fillMissingShots(state, w),
                          style: TextButton.styleFrom(
                            minimumSize: const Size(0, 26),
                            padding: const EdgeInsets.symmetric(horizontal: 5),
                          ),
                          child: Text(
                            _shotGenBusy ? '⏳补缺失' : '补缺失$miss镜',
                            style: const TextStyle(
                              fontSize: 12,
                              color: Color(0xFFB45309),
                            ),
                          ),
                        );
                      },
                    ),
                    IconButton(
                      icon: const Icon(Icons.close, size: 16),
                      tooltip: '关闭浏览',
                      onPressed: () => setState(() {
                        _viewerKey = null;
                        _viewerEditing = false;
                        _viewerOverride = null;
                      }),
                    ),
                  ],
                ),
              ],
            ),
          ),
          const Divider(height: 1),
          // 正文：编辑态=TextField；浏览态=穿插渲染滚动
          Expanded(
            child: _viewerEditing
                ? Padding(
                    padding: const EdgeInsets.all(10),
                    child: TextField(
                      controller: _viewerCtrl,
                      maxLines: null,
                      expands: true,
                      textAlign: TextAlign.start,
                      style: TextStyle(
                        fontSize: _viewerFontSize.clamp(10, 16),
                        height: 1.7,
                      ),
                      decoration: InputDecoration(
                        border: const OutlineInputBorder(),
                        filled: true,
                        fillColor: V469Style.inputPaper, // v1569：夜间改深
                      ),
                    ),
                  )
                : Builder(builder: (ctx) {
                    // v601b：残留修复前置——字面\n/伪JSON在数据层解码归位
                    // （此前只在显示层解码，编辑/保存还用原始文本=偏移错位
                    // +编辑框里全是字面\n符号）。修复一次后raw==view全链路一致
                    final fixed = _viewContent(w, state);
                    if (fixed != w.content) {
                      w.content = fixed;
                      state.saveWritings();
                    }
                    return Scrollbar(
                      controller: _viewerBodyCtl,
                      child: ListView(
                        controller: _viewerBodyCtl,
                        padding: const EdgeInsets.all(14),
                        children: [
                        // v873：正文顶部备注行（txt同款格式，模型空不显示）
                        if (w.model.isNotEmpty)
                          Padding(
                            padding: const EdgeInsets.only(bottom: 6),
                            child: Text(
                              '[模型：${w.model} · 温度${w.temperature}'
                              '${w.genMode.isNotEmpty ? " · ${w.genMode}" : ""}'
                              // v1903：版本=生成时刻（appBuild），升级后不再跟变
                              // v1907：补稿v号=草稿版本（与正文txt文件名_vNN对应）
                              ' · 稿v${w.version} · v${w.appBuild > 0 ? w.appBuild : AppVersion.v}]',
                              style: TextStyle(
                                fontSize: 11,
                                color: V469Style.textMuted,
                              ),
                            ),
                          ),
                        ..._buildInterleavedView(
                          w.content,
                          _viewerFontSize,
                          item: w,
                          appState: state,
                        ),
                        ],
                      ),
                    );
                  }),
          ),
        ],
      ),
    );
  }

  /// v731：txt备注行（模型·温度·逐镜/整场景·自由/标准）
  /// v1063：创作模式标签——续写链区分沿分镜/自由续写
  String _genModeLabel(AppState state) {
    if (state.writingFreeContinue) {
      return state.writingXuFree ? '自由续写' : '续写沿分镜';
    }
    return state.writingFreeMode ? '自由改编' : '沿分镜';
  }

  /// writingModelNote开关控制；model空=不备注。复制功能不复制此行
  String? _txtNote(AppState state,
      {String model = '', Object? temp, int? build}) {
    if (!state.writingModelNote || model.isEmpty) return null;
    final mode = [
      state.writingShotByShot ? '逐镜' : '非逐镜',
      _genModeLabel(state),
    ].join('·');
    // v1903：build=生成时存的APP版本（历史版本txt重写用它），null=当前
    return '[模型：$model · 温度$temp · $mode · v${build ?? AppVersion.v}]';
  }

  /// v597：查看层内容归一化（渲染与分镜编辑定位必须同源）——
  /// 此前编辑按钮用原始item.content定位分镜，字面\n/伪JSON残留时
  /// 正则匹配不到→"实际0镜"误报，而渲染层归一化后显示正常
  String _viewContent(WritingItem? item, AppState? appState) {
    if (item == null) return '';
    final text = item.content;
    final jsonMode =
        appState?.getApiConfig('writing').formatMode == 'json';
    if (jsonMode && TextCleaner.jsonFormatBad(text)) {
      return TextCleaner.salvagePseudoJson(text); // 存量伪JSON剥壳+解码
    } else if (text.contains(r'\n')) {
      // 兼容模式存量字面\n（中转假流式残留）——仅解码不做其它变换
      return text.replaceAll(r'\n', '\n').replaceAll(r'\"', '"');
    }
    // v870：孤儿引号兜底自愈（段首单边英文"无配对→剥，纯格式修复随写回落盘）
    final orph = TextCleaner.stripQuotedFragment(text);
    return orph == text ? text : orph;
  }

  /// 穿插渲染（从_WritingViewerPage抽出共用：v469 formatWritingContent对齐）
  List<Widget> _buildInterleavedView(
    String text,
    double fontSize, {
    WritingItem? item,
    AppState? appState,
  }) {
    // v1890：分镜区文字随查看字号缩放——分镜文字=正文字号-1（TA 17:03：
    // 草稿页A-/A+只放大了正文段，分镜卡/维度行全是硬编码字号不动）
    final shotFs = fontSize - 1;
    // v267：渲染层归一化降级为显示级修复——v256把全量语义归一化放进
    // 渲染层是分层错误：续行合并会撤销用户编辑加的换行（用户手动拆
    // 粘连行保存→渲染归一化把它合并回去=编辑白做"还是属于分镜内容"，
    // 合并后超长行再触发污染判定→维度行从分镜卡消失="分镜丢失"）。
    // 渲染=忠实显示：只做①存量伪JSON剥壳②字面\n解码（纯格式修复，
    // 零语义变换——续行合并/去重/canonical只在AI输出入库时跑）
    var text2 = text;
    // v275：重复分镜块去重+残渣剥除（存量整场景重复退化输出——显示
    // 层治，重复块丢弃+"}碎片清理）
    text2 = TextCleaner.dedupeShotBlocks(text2);
    // v703：JSON壳维度行修复（存量数据渲染兜底——引号壳行归位维度行）
    text2 = TextCleaner.repairJsonDimLines(text2);
    // v606：inline单行分镜预切行——改编输出把分镜1｜焦点…全并一行时，
    // 渲染按行识别分镜头会整段退化纯文本；在分镜N｜前插换行还原分行
    text2 = text2.replaceAll(
      RegExp('([^\\n])\\s*(分[镜景]\\s*\\d+\\s*｜)'),
      '\$1\n\$2',
    );
    final widgets = <Widget>[];
    var shotCount = 0;
    // 分镜块收集器：分镜头行+维度行收进同一浅蓝容器（等正文段/下一分镜时打包输出+按钮）
    List<Widget>? pendingShotBox;
    int pendingShotIdx = -1;

    // 挂按钮widget（生成分镜正文+编辑，放在分镜信息下面）
    // si=渲染序号（0基，与pendingShotIdx一致）；编辑key与渲染判断key同源（shotCount+1）
    Widget shotButtons(int si) => Row(
      children: [
        TextButton(
          style: TextButton.styleFrom(
            visualDensity: VisualDensity.compact,
            padding: const EdgeInsets.symmetric(horizontal: 6),
            minimumSize: const Size(0, 26),
          ),
          onPressed: (_shotGenBusy || appState == null || item == null)
              ? null
              : () {
                  // v541：失效可见化——busy卡死不再静默
                  if (_shotGenBusy || _isGenerating) {
                    ScaffoldMessenger.of(context).showSnackBar(
                      const SnackBar(content: Text('有分镜正文正在生成，请等完成或终止后再试')),
                    );
                    return;
                  }
                  _genSingleShot(appState, item, si);
                },
          child: Text(
            _shotGenBusy ? '⏳生成中' : '✨生成分镜正文',
            style: const TextStyle(fontSize: 11),
          ),
        ),
        TextButton(
          style: TextButton.styleFrom(
            visualDensity: VisualDensity.compact,
            padding: const EdgeInsets.symmetric(horizontal: 6),
            minimumSize: const Size(0, 26),
          ),
          onPressed: item == null
              ? null
              : () {
                  // 初始化编辑框=该分镜块全文（v601b：残留已在数据层修复，raw==view）
                  final shots = _splitShots(item.content);
                  if (si < shots.length) {
                    final blk = item.content.substring(
                      shots[si].start,
                      shots[si].end,
                    );
                    _shotEditCtrl.text = blk.trimRight();
                    setState(() => _shotEditKey = '${item.key}_${si + 1}');
                  } else {
                    // v541：失效可见化——渲染序号与实际块数不一致要说话
                    ScaffoldMessenger.of(context).showSnackBar(
                      SnackBar(content: Text('定位不到分镜${si + 1}（实际${shots.length}镜）——文档分镜块可能残缺，用上方编辑全文排查')),
                    );
                  }
                },
          child: const Text('✎编辑', style: TextStyle(fontSize: 11)),
        ),
        // v363：分镜切片预览（本镜锚定切片=真实原文段落；旧数据回退场景切片）
        TextButton(
          style: TextButton.styleFrom(
            visualDensity: VisualDensity.compact,
            padding: const EdgeInsets.symmetric(horizontal: 6),
            minimumSize: const Size(0, 26),
          ),
          onPressed: (appState == null || item == null)
              ? null
              : () => _previewShotSlice(
                    context,
                    appState,
                    item.arcKey,
                    item.sceneIdx,
                    si,
                  ),
          child: const Text('切片', style: TextStyle(fontSize: 11)),
        ),
      ],
    );

    // v1892：交叉重排（TA 17:38：先显示分镜再显示正文）——正文段一律
    // 先扣进heldProse，等本镜分镜卡输出后紧跟其后（任何原始顺序都归一
    // 成"卡→正文"交叉）；概述行豁免直出（场景头区不属于任何镜）
    final heldProse = <Widget>[];
    void flushShotUnit() {
      if (pendingShotBox != null) {
        widgets.add(
          _shotBlockCard([...pendingShotBox!, shotButtons(pendingShotIdx)]),
        );
        pendingShotBox = null;
        pendingShotIdx = -1;
      }
      if (heldProse.isNotEmpty) {
        widgets.addAll(heldProse);
        heldProse.clear();
      }
    }

    for (final raw in text2.split('\n')) {
      final t = raw.trim();
      if (t.isEmpty) {
        widgets.add(const SizedBox(height: 8));
        continue;
      }
      // 章节标题：第X章 → 蓝横幅（左边条）
      if (RegExp(r'^第[一二三四五六七八九十百千零\d]+章(\s|$)').hasMatch(t)) {
        widgets.add(
          Container(
            width: double.infinity,
            margin: const EdgeInsets.only(top: 10, bottom: 6),
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
            decoration: BoxDecoration(
              color: V469Style.draftBannerBg,
              borderRadius: BorderRadius.circular(4),
              border: Border(
                left: BorderSide(color: V469Style.draftBannerBar, width: 4),
              ),
            ),
            child: Text(
              t,
              style: TextStyle(
                fontSize: 14,
                fontWeight: FontWeight.w700,
                color: V469Style.draftBannerFg,
              ),
            ),
          ),
        );
        continue;
      }
      // 场景头：场景N：名称（范围）→ 红
      final sc = RegExp(r'^[^\u4e00-\u9fa5\n]*场[景面]\s*(\d+)\s*[：:]\s*(.+)')
          .firstMatch(t);
      if (sc != null) {
        flushShotUnit(); // v1892：场景边界闭合上一镜（卡+扣住的正文）
        var name = sc.group(2) ?? '';
        var range = '';
        final cm = RegExp(r'[（(]([^）)]+)[）)]\s*$').firstMatch(name);
        if (cm != null) {
          range = cm.group(1) ?? '';
          name = name.replaceAll(RegExp(r'[（(][^）)]+[）)]\s*$'), '');
        }
        widgets.add(
          Padding(
            padding: const EdgeInsets.only(top: 8, bottom: 4),
            child: Text.rich(
              TextSpan(
                children: [
                  TextSpan(
                    text: '场景${sc.group(1)}：',
                    style: TextStyle(
                      fontSize: 13.5,
                      fontWeight: FontWeight.w700,
                      color: V469Style.sceneHeadDeep,
                    ),
                  ),
                  TextSpan(
                    text: name,
                    style: TextStyle(
                      fontSize: 13.5,
                      color: V469Style.sceneHeadName,
                    ),
                  ),
                  if (range.isNotEmpty)
                    TextSpan(
                      text: ' ($range)',
                      style: TextStyle(
                        fontSize: 12,
                        color: V469Style.textMuted,
                      ),
                    ),
                ],
              ),
            ),
          ),
        );
        shotCount = 0;
        continue;
      }
      // 分镜头行：分镜N：（v153独立行，sRest空=正常）
      final sh = RegExp(r'^[^\u4e00-\u9fa5\n]*分[镜头]头?\s*(\d+)?\s*[：:]\s*(.*)')
          .firstMatch(t);
      if (sh != null) {
        // 上一镜打包输出（下一分镜紧跟无正文段的情况）
        // v1892：flushShotUnit同时吐出扣住的正文——卡在前正文在后
        flushShotUnit();
        shotCount++;
        if (shotCount == 1) {
          widgets.add(
            Padding(
              padding: const EdgeInsets.only(top: 6, bottom: 3),
              child: Text(
                '📷 叙事分镜',
                style: TextStyle(
                  fontSize: shotFs - 1,
                  color: const Color(0xFF64748B),
                ),
              ),
            ),
          );
        }
        final rest = sh.group(2) ?? '';
        // v153新格式：分镜N：独立行（rest空）；有内容=AI没按格式，纯文本展示
        // v1892：一行制维度段拆行——｜后跟维度标签的段各占一行
        // （竖条分隔改换行显示，TA 17:38）
        final dimSegRe = RegExp(
          '｜\\s*(?=(主题|扣题|庸笔|妙笔|焦点|镜头类型|镜头子类型|视角|投放信息|'
          '作者意图|意图|转场手法|转场|篇幅|文笔节奏|语感锚|语感|笔墨配额|笔墨|'
          '功能抽象|叙事功能|段落|文风|手法|Trick|内容|关键词|条目)[：:])',
        );
        final dimSegs = rest.isEmpty
            ? <String>[]
            : rest.split(dimSegRe);
        final inline = <InlineSpan>[
          TextSpan(
            text: '【分镜${sh.group(1) ?? shotCount}】',
            style: TextStyle(
              fontSize: shotFs,
              fontWeight: FontWeight.w700,
              color: V469Style.shotBadgeFg,
            ),
          ),
        ];
        if (dimSegs.isNotEmpty && dimSegs.first.trim().isNotEmpty) {
          inline.add(
            TextSpan(
              text: ' ${dimSegs.first.trim()}',
              style: TextStyle(fontSize: shotFs),
            ),
          );
        }
        // 单分镜操作区：编辑态=整块TextField；浏览态=分镜卡+按钮行
        final shotKey = item == null ? '' : '${item.key}_$shotCount';
        final isEditing = shotKey.isNotEmpty && _shotEditKey == shotKey;
        if (isEditing && item != null) {
          widgets.add(
            Container(
              margin: const EdgeInsets.symmetric(vertical: 3),
              padding: const EdgeInsets.all(8),
              decoration: BoxDecoration(
                // v1904：夜间跟随（TA 00:25截图：白底+夜间浅字没法看）
                color: V469Style.isNight ? Colors.black : Colors.white,
                borderRadius: BorderRadius.circular(4),
                border: Border.all(color: V469Style.accent),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '编辑分镜（首行=分镜头，随后维度行；保存时结构写回世界书）',
                    style: TextStyle(fontSize: shotFs - 1, color: V469Style.textMuted),
                  ),
                  const SizedBox(height: 4),
                  TextField(
                    controller: _shotEditCtrl,
                    maxLines: null,
                    minLines: 4,
                    // v1904：文字色夜间跟随（暖白/深蓝灰），不再依赖主题默认
                    style: TextStyle(
                      fontSize: shotFs,
                      height: 1.5,
                      color: V469Style.bodyText,
                    ),
                    decoration: InputDecoration(
                      isDense: true,
                      border: const OutlineInputBorder(),
                      // v1904：夜间填充分框底色防系统默认灰底突兀
                      fillColor: V469Style.isNight
                          ? const Color(0xFF14110E)
                          : Colors.white,
                      filled: V469Style.isNight,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Row(
                    children: [
                      TextButton(
                        onPressed: appState == null
                            ? null
                            : () =>
                                  _saveShotEdit(appState, item, shotCount - 1),
                        child: Text(
                          _shotSavedFlash ? '✓已保存' : '💾保存',
                          style: TextStyle(
                            fontSize: 12,
                            color: _shotSavedFlash
                                ? const Color(0xFF16A34A)
                                : null,
                            fontWeight: _shotSavedFlash
                                ? FontWeight.w700
                                : null,
                          ),
                        ),
                      ),
                      TextButton(
                        onPressed: () => setState(() => _shotEditKey = null),
                        child: Text(
                          '✕取消',
                          style: TextStyle(fontSize: shotFs),
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          );
          continue;
        }
        // flush上一镜（下一分镜紧跟无正文段的情况）
        if (pendingShotBox != null) {
          widgets.add(
            _shotBlockCard([...pendingShotBox!, shotButtons(pendingShotIdx)]),
          );
          pendingShotBox = null;
        }
        // 新收集器：分镜头行开块
        pendingShotBox = [
          Padding(
            padding: const EdgeInsets.only(bottom: 2),
            child: Text.rich(TextSpan(children: inline)),
          ),
        ];
        // v1892：一行制维度段各自成行（图标+色标，与世界书分镜区同款）
        for (var di = 1; di < dimSegs.length; di++) {
          final seg = dimSegs[di].trim();
          if (seg.isNotEmpty) {
            pendingShotBox!.add(_oneLineDimRow(seg, shotFs));
          }
        }
        pendingShotIdx = shotCount - 1;
        continue;
      }
      // 维度行：图标+色+缩进（AI漂移容错v91）
      // v259/v262：污染形态=正文以维度值身份藏身（截图实证'正文被解析
      // 到分镜的功能抽象里面'）——按正文段渲染不进维度卡片。v262阈值
      // 换共享判定dimValuePolluted（>200字或≥3句读），60字误伤语感例句
      // /笔墨配额等真长维度值=用户实测'功能抽象内容反过来混入正文'
      final fld = RegExp(
        r'^[^\u4e00-\u9fa5\n]*(投放信息|投放|作者意图|意图|转场手法|转场|篇幅|文笔节奏|功能抽象|焦点|镜头类型|视角|语感|笔墨|语感锚|笔墨配额|叙事功能|段落|Paras|文风|手法|Trick)(\s*[(（][A-Za-z /]+[)）])?\s*[：:]\s*(.*)',
      ).firstMatch(t);
      // v703：文风行豁免——三段式例句合法含句读，误判污染会剥标签把
      // 质感=…|标尺=…|例句=…整段漏进正文（用户截图实证，与txt导出同款）
      // v970：'手法'豁免——trick四问值（特质隐忍→呈现：…｜多职：…｜批次：…）
      // 天然含多个冒号引号且常超200字，被dimValuePolluted误判污染→剥标签
      // 按正文渲染（截图实证：🎭手法/Trick标签消失无法识别）
      final isStyleDim =
          {'文风', '手法', 'Trick'}.contains(fld?.group(1) ?? '');
      if (fld != null &&
          !isStyleDim &&
          TextCleaner.dimValuePolluted(fld.group(3) ?? '')) {
        // 污染行：剥标签的正文按正文段渲染（正文不再被吞）
        // v1892：扣进heldProse等本镜卡输出后紧跟
        heldProse.add(
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
            child: Text(
              (fld.group(3) ?? '').trim(),
              style: TextStyle(
                fontSize: fontSize,
                height: 1.8,
                color: V469Style.draftBodyFg, // v1219纯黑白天不变（夜间跟随v1891）
                textBaseline: TextBaseline.ideographic,
              ),
              textAlign: TextAlign.justify,
            ),
          ),
        );
        continue;
      }
      if (fld != null) {
        final label = fld.group(1)!;
        final val = fld.group(3) ?? '';
        // 中英标签（对齐世界书维度名规范）
        final enLabel = switch (label) {
          '焦点' => '焦点/Focus',
          '镜头类型' => '镜头类型/Shot Type',
          '视角' => '视角/POV',
          '投放信息' || '投放' => '投放信息/Info',
          '作者意图' || '意图' => '作者意图/Intent',
          '转场手法' || '转场' => '转场手法/Transition',
          '手法' => '手法/Trick', // v945：trick维度行渲染（v878加维度时漏了映射）
          'Trick' => '手法/Trick', // v1096：AI漂移纯英文键行（用户实测认不到）
          '篇幅' => '篇幅/Length',
          '文笔节奏' => '文笔节奏/Prose Style',
          '文风' => '文风/Style', // v680：量化标尺维度行进分镜卡
          '语感' || '语感锚' => '语感/Voice',
          '笔墨' || '笔墨配额' => '笔墨/Ink',
          '功能抽象' || '叙事功能' || '段落' || 'Paras' => '功能抽象/Abstract',
          _ => label,
        };
        final (icon, color) = switch (label) {
          '焦点' => ('🎯', const Color(0xFF1E40AF)),
          '镜头类型' => ('🎬', const Color(0xFF475569)),
          '视角' => ('👁', const Color(0xFF3730A3)),
          '投放信息' || '投放' => ('📋', const Color(0xFF475569)),
          '作者意图' || '意图' => ('💡', const Color(0xFF92400E)),
          '转场手法' || '转场' => ('✂️', const Color(0xFF0F766E)),
          '手法' => ('🎭', const Color(0xFF9D174D)), // v945：trick渲染映射
          'Trick' => ('🎭', const Color(0xFF9D174D)), // v1096
          '篇幅' => ('📏', const Color(0xFF7C3AED)),
          '文笔节奏' => ('✍', const Color(0xFFDB2777)),
          '文风' => ('📊', const Color(0xFF6D28D9)), // v680
          '段落' || 'Paras' => ('📄', const Color(0xFF475569)), // v711
'语感' || '语感锚' => ('🎙', const Color(0xFFB45309)),
          '笔墨' || '笔墨配额' => ('🖌', const Color(0xFF0369A1)),
          '功能抽象' => ('🧩', const Color(0xFF0F766E)),
          _ => ('▸', V469Style.textSec),
        };
        (pendingShotBox ??= []).add(
          Padding(
            padding: const EdgeInsets.only(left: 8, top: 1, bottom: 1),
            child: Text.rich(
              TextSpan(
                children: [
                  TextSpan(
                    text: '$icon ',
                    style: TextStyle(
                      fontSize: shotFs,
                      color: color,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  TextSpan(
                    text: '$enLabel：',
                    style: TextStyle(
                      fontSize: shotFs,
                      color: color,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  TextSpan(
                    text: val,
                    style: TextStyle(
                      fontSize: shotFs,
                      color: V469Style.textSec,
                      fontWeight: FontWeight.w400,
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
        continue;
      }
      // 默认正文段落：缩进（v469 text-indent:2em）
      // v273：存量外层引号壳渲染时剥（首尾同一对引号才剥，内部对白不动）
      {
        final raw2 = TextCleaner.stripWrapQuotes(raw);
        if (!identical(raw2, raw) && raw2 != raw) {
          // v1225：朱雀着色（行级文本匹配）
          final zc = _zhuqueLineColor(
              raw2, _viewerKey == null ? null : _zhuqueResults[_viewerKey]);
          heldProse.add(
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
              child: Text(
                raw2, // v877：显示即原样（用户裁决撤渲染缩进兜底）
                style: TextStyle(
                  fontSize: fontSize,
                  height: 1.8,
                  color: V469Style.draftBodyFg, // v1219纯黑白天不变（夜间跟随v1891）
                  backgroundColor: zc,
                  textBaseline: TextBaseline.ideographic,
                ),
                textAlign: TextAlign.justify,
              ),
            ),
          );
          continue;
        }
      }
      // v1892：概述行=场景头区数据直出；其余正文段扣住等本镜卡
      if (t.startsWith('概述')) {
        flushShotUnit();
        widgets.add(
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
            child: Text(
              raw,
              style: TextStyle(
                fontSize: fontSize,
                height: 1.8,
                color: V469Style.draftBodyFg,
                textBaseline: TextBaseline.ideographic,
              ),
              textAlign: TextAlign.justify,
            ),
          ),
        );
        continue;
      }
      heldProse.add(
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
          child: Text(
            raw, // v877：显示即原样（用户裁决撤渲染缩进兜底）
            style: TextStyle(
              fontSize: fontSize,
              height: 1.8,
              color: V469Style.draftBodyFg, // v1219纯黑白天不变（夜间跟随v1891）
              // v1225：朱雀着色（行级文本匹配）
              backgroundColor: _zhuqueLineColor(
                  raw, _viewerKey == null ? null : _zhuqueResults[_viewerKey]),
              textBaseline: TextBaseline.ideographic,
            ),
            textAlign: TextAlign.justify,
          ),
        ),
      );
    }
    // 尾部分镜没有后续正文段：打包输出（v1892：含扣住的正文）
    flushShotUnit();
    return widgets;
  }

  /// 分镜块卡片：全部信息（分镜头行+维度行）合成一个浅蓝容器（按钮由收集器内联）
  /// v1892：一行制分镜维度段拆行渲染——图标+色标+值（竖条改换行显示）
  Widget _oneLineDimRow(String seg, double fs) {
    final m = RegExp('^([^：:]{1,14})[：:]\\s*(.*)\$').firstMatch(seg);
    final label = (m?.group(1) ?? seg).trim();
    final val = (m?.group(2) ?? '').trim();
    final (icon, color) = switch (label) {
      '主题' => ('🧭', const Color(0xFF0F766E)),
      '扣题' => ('🎯', const Color(0xFF1E40AF)),
      '庸笔' => ('🪨', const Color(0xFF475569)),
      '妙笔' => ('✨', const Color(0xFFB45309)),
      '焦点' => ('🎯', const Color(0xFF1E40AF)),
      '镜头类型' || '镜头子类型' => ('🎬', const Color(0xFF475569)),
      '视角' => ('👁', const Color(0xFF3730A3)),
      '投放信息' || '投放' => ('📋', const Color(0xFF475569)),
      '作者意图' || '意图' => ('💡', const Color(0xFF92400E)),
      '转场手法' || '转场' => ('✂️', const Color(0xFF0F766E)),
      '篇幅' => ('📏', const Color(0xFF7C3AED)),
      '文笔节奏' => ('✍', const Color(0xFFDB2777)),
      '语感' || '语感锚' => ('🎙', const Color(0xFFB45309)),
      '笔墨' || '笔墨配额' => ('🖌', const Color(0xFF0369A1)),
      '功能抽象' => ('🧩', const Color(0xFF0F766E)),
      '文风' => ('📊', const Color(0xFF6D28D9)),
      '手法' || 'Trick' => ('🎭', const Color(0xFF9D174D)),
      _ => ('▸', V469Style.textSec),
    };
    return Padding(
      padding: const EdgeInsets.only(left: 8, top: 1, bottom: 1),
      child: Text.rich(
        TextSpan(
          children: [
            TextSpan(
              text: '$icon ',
              style: TextStyle(
                fontSize: fs,
                color: V469Style.brighten(color),
              ),
            ),
            TextSpan(
              text: '$label：',
              style: TextStyle(
                fontSize: fs,
                color: V469Style.brighten(color),
                fontWeight: FontWeight.w700,
              ),
            ),
            TextSpan(
              text: val,
              style: TextStyle(fontSize: fs, color: V469Style.textSec),
            ),
          ],
        ),
      ),
    );
  }

  Widget _shotBlockCard(List<Widget> children) {
    return Container(
      margin: const EdgeInsets.symmetric(vertical: 3),
      padding: const EdgeInsets.all(8),
      decoration: BoxDecoration(
        color: V469Style.draftShotBoxBg, // 浅蓝背景整块区分正文（夜间跟随v1888）
        borderRadius: BorderRadius.circular(4),
        border: Border.all(color: V469Style.shotBorder),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: children,
      ),
    );
  }

  // v1225：朱雀浓度检测（迁自阅读器v1222-v1223，落位正文Tab测创作产物）
  // 只测纯正文：剥头部[模型:…]备注行；结果直接着色正文段落（去弹层裁决）
  Future<void> _zhuqueCheck(WritingItem w, AppState state) async {
    if (_zhuqueBusy) return;
    if (state.zhuqueKey.isEmpty) {
      _showZhuqueKeySheet();
      return;
    }
    if (_viewerEditing) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
          content: Text('先退出编辑态再检测'), duration: Duration(seconds: 1)));
      return;
    }
    // 只检测纯正文：剥头部[模型:…]备注行及后随空行（备注行不计入AI浓度）
    var text = _viewContent(w, state);
    final head = RegExp(r'^\s*\[[^\]]*\]\s*').firstMatch(text);
    if (head != null) text = text.substring(head.end);
    // 结构行不送检（分镜N｜维度行是创作管线结构，混入污染浓度）
    text = TextCleaner.stripShotHeaders(text).trim();
    if (text.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
          content: Text('无纯正文可检测'), duration: Duration(seconds: 1)));
      return;
    }
    setState(() => _zhuqueBusy = true);
    final r = await state.api.zhuqueClassify(apiKey: state.zhuqueKey, text: text);
    if (!mounted) return;
    setState(() => _zhuqueBusy = false);
    if (r == null) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
          content: Text('检测失败（终端看原因）'), duration: Duration(seconds: 2)));
      return;
    }
    final key = '${w.arcKey}_${w.sceneIdx}_${w.version}';
    setState(() => _zhuqueResults[key] = r.segments);
    AppState.instance.apiLog(
        '🔬 朱雀·${w.sceneName.isNotEmpty ? w.sceneName : key}：人工${(r.human * 100).toStringAsFixed(0)}%｜疑似AI ${(r.suspect * 100).toStringAsFixed(0)}%｜AI ${(r.ai * 100).toStringAsFixed(0)}%（纯正文${text.length}字，实扣${r.usedTokens}token）');
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(
            '正文已着色：🟥AI${(r.ai * 100).toStringAsFixed(0)}% 🟧疑似${(r.suspect * 100).toStringAsFixed(0)}% 🟩人工${(r.human * 100).toStringAsFixed(0)}%'),
        duration: const Duration(seconds: 4)));
  }

  /// v1225：朱雀Key配置弹层（全局持久化）
  void _showZhuqueKeySheet() {
    final state = context.read<AppState>();
    final ctrl = TextEditingController(text: state.zhuqueKey);
    showV119Sheet(
      context,
      title: '🔑 配置朱雀检测Key',
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text('腾讯云 EdgeOne 控制台 → Makers → Models → API Key 创建（免费额度50万token/月）',
            style: TextStyle(fontSize: 11.5, color: Colors.grey)),
          const SizedBox(height: 10),
          TextField(
            controller: ctrl,
            obscureText: true,
            decoration: const InputDecoration(
              hintText: 'sk-…',
              border: OutlineInputBorder(),
              isDense: true,
            ),
          ),
          const SizedBox(height: 10),
          Row(children: [
            FilledButton(
              onPressed: () {
                state.setZhuqueKey(ctrl.text);
                Navigator.pop(context);
              },
              child: const Text('保存'),
            ),
            const SizedBox(width: 8),
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('取消'),
            ),
          ]),
        ],
      ),
    );
  }

  /// v1225：朱雀行级底色——seg.text与行文本匹配判定。
  /// 不用position偏移：渲染层text2经去重/修复/插换行与content偏移不对齐，
  /// 文本匹配避漂移；短行（<8字）与短seg不判，防误染结构行。
  /// v1226b：粒度兜底——朱雀is_merge=false返回句级seg，一段含多seg时
  /// 整行vs单句互不contains=漏染无色（用户实测中间描写段全白）；改用
  /// 行前16字/seg前16字片段包含判定，命中即上色
  Color? _zhuqueLineColor(String line, List<ZhuqueSeg>? segs) {
    if (segs == null || segs.isEmpty) return null;
    final t = line.trim();
    if (t.length < 8) return null;
    final tHead = t.substring(0, t.length < 16 ? t.length : 16);
    for (final s in segs) {
      final st = s.text.trim();
      if (st.length < 8) continue;
      final stHead = st.substring(0, st.length < 16 ? st.length : 16);
      if (st.contains(t) ||
          t.contains(st) ||
          (tHead.length >= 8 && (st.contains(tHead) || t.contains(stHead)))) {
        return s.label == 1
            ? const Color(0xFFFFCDD2) // 红=AI
            : s.label == 2
                ? const Color(0xFFFFE0B2) // 橙=疑似
                : const Color(0xFFC8E6C9); // 绿=人工
      }
    }
    return null;
  }

  void _viewWriting(BuildContext context, WritingItem w) {
    // v469单页样式：创作页内inline展开浏览（不跳页，列表可继续切换）
    final key = '${w.arcKey}_${w.sceneIdx}_${w.version}';
    setState(() {
      // v352：查看器只挂在"已创作"视图——场景视图点查看要切过去，否则按键无响应
      _viewMode = 1;
      _viewerKey = _viewerKey == key ? null : key; // 再点同一篇=收起
      _viewerEditing = false;
      // v377b：历史版本快照不在writings列表里，走只读旁路
      _viewerOverride = state_writings_contains(w) ? null : w;
    });
  }

  bool state_writings_contains(WritingItem w) {
    return (AppState.instance.writings[w.key]?.version ?? -1) == w.version;
  }

  void _editWriting(AppState state, WritingItem w) {
    // 就地编辑：打开inline阅读器并直接进入编辑态（替代弹窗）
    final key = '${w.arcKey}_${w.sceneIdx}_${w.version}';
    setState(() {
      _viewerKey = key;
      _viewerEditing = true;
    });
  }
}

/// 兜底弧线对象（扫描数据被清但世界书/拆解还在时，用编号构造）
class _PseudoArc {
  final int number;
  final String title;
  final String chapterRange;
  const _PseudoArc(this.number, this.title, this.chapterRange);
}

/// v564：创作页自动增高输入框——编辑态撑开显示全部文字(maxLines=null)，
/// 点框外收缩单行；框内拖动不收缩（对齐改编页_CollapseReqField逻辑）
class _AutoExpandField extends StatefulWidget {
  const _AutoExpandField({
    required this.controller,
    this.style,
    this.hintText,
    this.hintStyle,
    this.borderSide,
    this.contentPadding,
    this.onChanged,
  });
  final TextEditingController controller;
  final TextStyle? style;
  final String? hintText;
  final TextStyle? hintStyle;
  final BorderSide? borderSide;
  final EdgeInsetsGeometry? contentPadding;
  final ValueChanged<String>? onChanged;

  @override
  State<_AutoExpandField> createState() => _AutoExpandFieldState();
}

class _AutoExpandFieldState extends State<_AutoExpandField> {
  final _focus = FocusNode();
  bool _expanded = false;
  // v1507b：内部稳定controller+外部基准值——调用点传inline新建controller
  // （每次rebuild换实例掐断输入法合成）；_lastExt只在外部text相对上次真的
  // 变了（程序化填充/清空）才同步进内部，防稳定外部controller把用户输入
  // 逐键抹回旧值（v1226按text不等就同步的逻辑漏洞真凶）
  TextEditingController? _ownCtrl;
  String? _lastExt;

  TextEditingController get _ctrl {
    if (_ownCtrl == null) {
      _ownCtrl = TextEditingController(text: widget.controller.text);
      _lastExt = widget.controller.text; // v1507b：创建时记基准，防首帧update误同步
    }
    return _ownCtrl!;
  }

  @override
  void didUpdateWidget(covariant _AutoExpandField oldWidget) {
    super.didUpdateWidget(oldWidget);
    final ext = widget.controller.text;
    if (_ownCtrl != null && ext != _lastExt) {
      _lastExt = ext;
      if (ext != _ownCtrl!.text) _ownCtrl!.text = ext;
    } else if (_lastExt == null) {
      _lastExt = ext;
    }
  }

  @override
  void initState() {
    super.initState();
    _focus.addListener(() {
      if (mounted && _focus.hasFocus) setState(() => _expanded = true);
    });
  }

  @override
  void dispose() {
    _ownCtrl?.dispose();
    _focus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return TextField(
      controller: _ctrl,
      focusNode: _focus,
      style: widget.style,
      maxLines: _expanded ? null : 1,
      minLines: 1,
      keyboardType: TextInputType.multiline,
      onTapOutside: (_) {
        if (mounted) setState(() => _expanded = false); // 点框外才缩回
      },
      decoration: InputDecoration(
        isDense: true,
        hintText: widget.hintText,
        hintStyle: widget.hintStyle,
        border: OutlineInputBorder(borderSide: widget.borderSide ?? const BorderSide()),
        contentPadding: widget.contentPadding ?? const EdgeInsets.all(8),
      ),
      onChanged: widget.onChanged,
    );
  }
}


/// v999：创作模式二选一粘连对（改编|续写）——选中侧primaryContainer高亮，
/// 外侧圆角/内侧直角粘连，视觉一体（用户定稿）
class _ModePair extends StatelessWidget {
  final bool isXu;
  final VoidCallback onSelectAdapt;
  final VoidCallback onSelectXu;
  const _ModePair({
    required this.isXu,
    required this.onSelectAdapt,
    required this.onSelectXu,
  });

  Widget _side(BuildContext context, String label, bool selected, VoidCallback onTap,
      {required bool left}) {
    final cs = Theme.of(context).colorScheme;
    final radius = BorderRadius.horizontal(
      left: left ? const Radius.circular(12) : Radius.zero,
      right: left ? Radius.zero : const Radius.circular(12),
    );
    return Material(
      color: selected ? cs.primaryContainer : Colors.transparent,
      borderRadius: radius,
      child: InkWell(
        onTap: onTap,
        borderRadius: radius,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 3),
          decoration: BoxDecoration(
            border: Border.all(
              color: selected ? cs.primaryContainer : cs.outline.withOpacity(0.5),
            ),
            borderRadius: radius,
          ),
          child: Text(
            label,
            style: TextStyle(
              fontSize: 10,
              fontWeight: FontWeight.w500,
              color: selected ? cs.primary : cs.onSurface,
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        _side(context, '改编', !isXu, onSelectAdapt, left: true),
        _side(context, '续写', isXu, onSelectXu, left: false),
      ],
    );
  }
}
