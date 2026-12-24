import 'dart:convert';
import 'package:flutter/services.dart' show rootBundle;
import '../models/scene.dart';
import '../models/world_book.dart';
import '../state/app_state.dart';
import '../utils/prompt_builder.dart'; // v1746：改编讨论三件套复用改编侧原著全貌

/// v840：聊天agent工具层——AI按约定JSON输出指令，本文件解析执行
/// 读类工具静默执行；写类工具（切书/启动批量任务）由调用方弹确认后执行

class AgentToolResult {
  final String tool;
  final bool ok;
  final String message; // 回喂AI的结果文本
  AgentToolResult(this.tool, this.ok, this.message);
}

/// 工具清单说明（注入聊天system）
const String agentToolDoc = '''
【你可以使用APP工具】需要执行操作时，单独输出一行JSON指令（不要同时输出其他正文）：
{"tool":"工具名","args":{参数}}
可用工具：
1. {"tool":"get_books"} —— 列出全部书目
2. {"tool":"switch_book","args":{"name":"书名"}} —— 切换当前书目（需用户确认）
3. {"tool":"get_progress"} —— 当前书进度（章数/场景数/弧线数/已拆分镜场景数/分组断点）
4. {"tool":"get_arcs"} —— 弧线列表（编号/标题/闭合状态/场景范围）
5. {"tool":"query_worldbook","args":{"keyword":"关键词"}} —— 世界书条目检索（返回命中条目名与摘要）
6. {"tool":"start_batch_shots"} —— 启动批量拆分镜（全部已划分未拆场景；需用户确认；长任务，去分镜页盯终端进度）
7. {"tool":"write_scene","args":{"arc":1,"scene":1}} —— 创作指定弧线第N个场景的续写正文（需用户确认；前提：世界书已有该场景条目；长任务，正文写到创作页）
8. {"tool":"verify_data","args":{"target":"trick","arc":210}} —— 数据诊断（只读）：target=trick查镜内表述字段落库情况（弧线总纲+逐场景统计，可带arc过滤单条弧线）；target=trick查手法维度（已拆分镜中trick非空的镜数统计，可带arc过滤）——用于验证新版本功能是否落库。注意：choreo/trick分别是"生成弧线(分组)"和"拆分镜"步骤的产物，重扫场景不会产生它们；choreo缺失应重新分组，trick缺失应重拆分镜
9. {"tool":"save_adapt_req","args":{"layer":"arc","arc":3,"requirement":"聊定的改编设定全文"}} —— 把聊定的改编设定写入用户改编设定（需用户确认）。layer="arc"写弧线改编设定；layer="scene"另带"scene":M写场景改编设定（写什么）；layer="shot"另带"scene":M写分镜改编设定（怎么写：节奏/语感/详略/庸笔妙笔，情节内容不在此层定）。续写页讨论另用：layer="continue_arc"写全局续写方向AI稿；layer="continue_scene"带"scene":M写弧线M的新场景规划AI稿；layer="continue_shot"带"scene":M写弧线M场景M分镜规划草稿。requirement=纯要求文本，禁止夹带客套/解释/讨论过程
10. {"tool":"get_styles","args":{"name":"作家名"}} —— 个人风格档案（只读）：无name=列全部档案清单；有name=返回该档案全文。档案=某位"作家"的写作风格记忆（文风/句式/trick偏好/讲法习惯），创作/改编/二创页可选用来注入
11. {"tool":"collect_style"} —— 汇总当前书表述层语料（只读）：弧线目的样本+逐场景目的样本+trick维度样本+文风DNA+用户全局要求（v1205）——供你总结/完善风格档案的素材
12. {"tool":"update_style","args":{"name":"作家名","content":"档案markdown全文","mode":"append|overwrite|delete"}} —— 风格档案写入（需用户确认）。mode=append(默认,追加合并,新名=新建)/overwrite(整篇覆盖——用户说"修改/重写/精简某档案"用)/delete(删除档案,content可空)。追加时先get_styles读旧档再拼全文；overwrite时content即新档案全文（可基于旧档修改）
13. {"tool":"get_scene","args":{"scene":1,"full":"0"}} —— 读场景（只读）：scene=全局场景序号（1-based，与弧线页"场景N"对应）。返回场景名/章节范围/概述/正文切片（默认前600字，full="1"返回完整切片）。用户说"读一下第N个场景/第一个场景的内容/某个切片"用这个
14. {"tool":"get_shots","args":{"arc":1,"scene":2}} —— 读分镜（只读）：arc=弧线号，scene=该弧线内场景序号。返回该场景全部分镜的field/how/end_text清单。用户说"看某弧线某场景的分镜"用这个；读切片用get_scene
15. {"tool":"search_content","args":{"keyword":"关键词","field":"all","scope":"scenes"}} —— 内容搜索（只读）。scope="scenes"(默认)=已扫描场景流（48章场景切片+概述）；scope="book"=全书章节库原文（含未扫描章节，返回命中章号+摘录，覆盖1670章全库）。field可选"text"/"summary"/"all"(默认，仅scenes模式)。用户问"哪里提到XX/某情节在第几章/找关于XX的场景"用这个——已扫章节优先搜scenes（有场景定位），未扫内容或全书范围用scope="book"；没命中换同义词再搜
16. {"tool":"query_help","args":{"topic":"关键词"}} —— 查《功能说明书》（只读）：topic=功能关键词（如"改编""画图""云同步""路径""续写"）；省略topic=返回章节目录。返回1-2个最相关章节全文（含用法+注意点）。用户问"某功能怎么用/要注意什么/文件存哪/和同事解释某功能"时先查手册再回答，答案以手册为准，禁止凭空编造功能细节
17. {"tool":"get_adapt_context","args":{"arc":1,"scene":2,"layer":"scene"}} —— 改编讨论
18. {"tool":"get_writings"} —— 列出已生成正文（只读）：每条=弧线/场景号+场景名+字数+生成模式+版本数+创建时间。用户说"列一下已创作的正文/哪些场景写过了"用这个
19. {"tool":"get_writing","args":{"arc":1,"scene":2,"full":"0"}} —— 读已生成正文（只读）：arc=弧线号，scene=该弧线内场景序号；返回的永远是当前最新版本（v号在输出里）；默认只回前800字+总字数+分镜结构行摘要，full="1"返回全文。用户说"看看创作的正文/最新的正文/场景N写得怎么样/把某场景正文给我看"用这个——必须现场调用取最新，禁止引用对话早前提到的版本内容；读分析侧切片用get_scene、读原著分镜用get_shots
20. {"tool":"save_draft_txt","args":{"title":"标题","content":"正文全文"}} —— 讨论稿落盘（写txt）：把聊定的讨论稿正文完整写入当前书的writings目录，文件名带"讨论"前缀+模型名，txt头部注明讨论稿标题/生成模型/温度/时间/字数。用户说"把这段讨论稿存下来/生成讨论稿正文写成txt"时用这个；content必须是完整正文全文（可长），title是简短标题三件套（只读，v1746；v1821按层分流）：返回该弧线的原著输入+上层已改编数据（弧线改编条目，带scene时附该场景改编块）+当前改编设定（全局/弧线/场景/映射表）+前情提要（弧线1到N-1已改编内容）。arc必填；scene=该弧线内场景序号（可省）；layer=原著输入分层（可省：带scene默认scene层=弧线概述+命题链+本场景概述与分镜拍类链；不带scene默认arc层=弧线概述+命题链；layer="shot"=分镜页全文含拍名·主题·扣题·庸笔·妙笔——只有分镜层讨论才需要）。讨论改编、聊改编设定、问"原著这道题怎么换设定写"时先调这个，弧线层讨论别用layer=shot翻分镜笔法
21. {"tool":"get_name_map"} —— 读名称映射表（只读）：全书级"原著名→新名（定位）"对照表全文+起名要求+手动锁定行清单+二创替换开关。用户问"现在的名字映射是什么/谁被映射成了什么名"时用
22. {"tool":"set_name_map","args":{"op":"add|update|delete|set","from":"原著名","to":"新名（定位）","text":"整表全文(set专用)"}} —— 改名称映射表（写类，需用户确认）：add=加一行（已有同左列则覆盖右列）；update=改右列（没有该左列则新增）；delete=按左列删行；set=整表替换。聊天里改动过的行自动锁定（映射重拟时右列不动）。用户说"把X映射成Y/把映射表里X的名字改成Y/删掉X的映射"时用
23. {"tool":"get_wb_entry","args":{"name":"弧线1"}} —— 读世界书条目（只读）：name=条目名（支持模糊匹配），留空=列出全部条目清单；命中多条或没命中时返回候选名单；返回条目完整content（超4000字截断并注明总字数——修改时不必读全文，直接用edit_wb_entry的find/replace精准修改）
24. {"tool":"edit_wb_entry","args":{"name":"场景2","op":"replace|append|set_comment","find":"条目里的原文片段","replace":"替换后的新文本","text":"追加内容或新条目名"}} —— 修改世界书条目（写类，需用户确认）：replace=把条目content里的"find"片段替换为replace（find必须在条目里唯一命中，零命中或多处命中都会报错并提示补充上下文）；append=在content末尾另起一段追加text；set_comment=把条目名改为text。用户说"把世界书里某条目的某某改成某某/给某条目补一段/把某条目改名"时用；改之前先用get_wb_entry看一眼条目内容形态再动手
规则：一次只发一个指令，发出后停止等待结果；任务完成后用自然语言汇报结果；用户闲聊时不要发指令；问功能用法/注意点/文件路径时先用query_help查手册再答。
''';

/// v1898：讨论稿落盘——聊天AI把讨论稿正文写成txt（只写文件不动writings/
/// worldbook），文件名"讨论_标题_模型_时间"，头部注明模型/温度/时间/字数
AgentToolResult _saveDraftTxt(AppState state, String tool, Map<String, dynamic> args) {
  final title = '${args['title'] ?? ''}'.trim();
  final content = '${args['content'] ?? ''}';
  if (title.isEmpty || content.trim().isEmpty) {
    return AgentToolResult(tool, false,
        '缺title/content参数（title=简短标题，content=完整正文全文）');
  }
  final cfg = state.chatApi;
  final now = DateTime.now();
  final stamp =
      '${now.month.toString().padLeft(2, '0')}${now.day.toString().padLeft(2, '0')}'
      '_${now.hour.toString().padLeft(2, '0')}${now.minute.toString().padLeft(2, '0')}';
  final safeModel = cfg.effectiveModel.replaceAll(RegExp(r'[\\/:*?"<>| ]'), '-');
  final safeTitle = title.replaceAll(RegExp(r'[\\/:*?"<>| ]'), '-');
  final header = '【讨论稿】$title\n'
      '生成模型：${cfg.effectiveModel}｜温度：${cfg.temperature}｜'
      '生成时间：$now｜字数：${content.trim().length}\n\n';
  final path = '${state.storage.bookPath}writings/讨论_${safeTitle}_${safeModel}_$stamp.txt';
  state.storage.writeFile(path, header + content);
  state.apiLog('📝 [聊天] 讨论稿已落盘：$path（${content.trim().length}字）');
  return AgentToolResult(tool, true,
      '已写入txt：${path.split('/').last}（${content.trim().length}字，头部已注明模型参数）；'
      '路径：$path');
}

/// v1894：列出已生成正文（创作页产出，只读）——TA 18:56：聊天要能查生成的正文
AgentToolResult _writingsList(AppState state, String tool) {
  final items = state.writings.values.toList()
    ..sort((a, b) => ((a.arcKey == '' ? '0' : a.arcKey).padLeft(6, '0') +
            a.sceneIdx.toString().padLeft(6, '0'))
        .compareTo((b.arcKey == '' ? '0' : b.arcKey).padLeft(6, '0') +
            b.sceneIdx.toString().padLeft(6, '0')));
  if (items.isEmpty) {
    return AgentToolResult(tool, true, '当前书还没有已生成的正文（创作页产出为空）');
  }
  final buf = StringBuffer();
  buf.writeln('共${items.length}条已生成正文：');
  for (final w in items) {
    buf.writeln(
        '- 弧线${w.arcKey} 场景${w.sceneIdx + 1}「${w.sceneName}」${w.content.length}字'
        '${w.genMode.isNotEmpty ? '（${w.genMode}）' : ''}'
        '${w.versions.length > 1 ? ' v1-${w.version}' : ''}'
        ' key=arc:${w.arcKey},scene:${w.sceneIdx + 1}');
  }
  return AgentToolResult(tool, true, buf.toString().trim());
}

/// v1894：读已生成正文（只读）——默认截断防撑上下文，full="1"全文
AgentToolResult _writingRead(AppState state, String tool, Map<String, dynamic> args) {
  final arcNum = int.tryParse('${args['arc'] ?? ''}');
  final scn = int.tryParse('${args['scene'] ?? ''}');
  if (arcNum == null || scn == null || scn < 1) {
    return AgentToolResult(tool, false,
        '缺arc/scene参数（弧线号与场景号；已生成列表用get_writings查）');
  }
  final w = state.writings['${arcNum}_${scn - 1}'];
  if (w == null) {
    return AgentToolResult(tool, true,
        '弧线$arcNum场景$scn没有已生成正文（列表用get_writings查）');
  }
  // 结构行（分镜N：…）摘要——AI看结构不占正文截断额度
  final structLines = w.content
      .split('\n')
      .where((l) => RegExp(r'^[^一-龥\n]*分[镜景]\s*\d+\s*[：:]').hasMatch(l.trim()))
      .toList();
  final full = '${args['full'] ?? ''}' == '1';
  final body = full
      ? w.content
      : (w.content.length <= 800
          ? w.content
          : '${w.content.substring(0, 800)}\n…（全文共${w.content.length}字，full="1"取全文）');
  return AgentToolResult(tool, true,
      '弧线$arcNum场景$scn「${w.sceneName}」（${w.chapterRange}）'
      '${w.genMode.isNotEmpty ? '·${w.genMode}' : ''}·v${w.version}（当前最新版）'
      '${w.draft ? '·草稿' : ''}\n'
      '${structLines.isNotEmpty ? '结构行：\n${structLines.join('\n')}\n' : ''}'
      '正文：\n$body');
}

/// v1746（TA 17:22）：改编讨论三件套——与改编生成侧同一份输入：
/// ①原著全貌（弧线分镜页全文=buildArcOriginalBlock，三层改编共用那份）
/// ②上层已改编数据（弧线改编条目全文；带scene时附该场景改编块）
/// ③当前改编设定（全局+弧线+场景）
AgentToolResult _adaptContext(AppState state, String tool, Map<String, dynamic> args) {
  final wb = state.worldBook;
  final arcNum = int.tryParse('${args['arc'] ?? ''}');
  if (arcNum == null || arcNum < 1) {
    return AgentToolResult(tool, false, '缺arc参数（弧线号，弧线列表用get_arcs查）');
  }
  final arcKey = '$arcNum';
  final arc = state.allArcs.where((a) => a.number.toString() == arcKey).toList();
  if (arc.isEmpty) {
    return AgentToolResult(tool, false, '弧线$arcNum不存在（弧线列表用get_arcs查）');
  }
  // 场景源与改编侧_arcScenesOf一致：全局场景流切片优先，其次弧线零件场景
  final gs = state.globalScenes;
  final a0 = arc.first;
  final scenes = (a0.sceneFrom >= 1 && a0.sceneTo >= a0.sceneFrom && gs.length >= a0.sceneTo)
      ? gs.sublist(a0.sceneFrom - 1, a0.sceneTo)
      : (state.arcScenes[arcKey] ?? state.arcAnalyses[arcKey]?.scenes ?? <Scene>[]);
  final an = state.arcAnalyses[arcKey];
  final detailed = ((an?.metadata?['arc_summary_detailed'] ?? '') as String?)?.trim() ?? '';
  final sum = detailed.isNotEmpty
      ? detailed
      : (an?.arcSummary.isNotEmpty == true ? an!.arcSummary : a0.summary);
  final scnArg = args['scene'];
  final scn = scnArg == null ? -1 : (int.tryParse('$scnArg') ?? -1);
  final buf = StringBuffer();
  // v1821：原著输入按层分流（与改编生成侧同规矩）——弧线层讨论只发题目层，
  // 场景层讨论发结构层，显式layer=shot才发分镜页全文
  final layerArg = '${args['layer'] ?? ''}';
  final layer = layerArg == 'shot' || layerArg == 'scene' || layerArg == 'arc'
      ? layerArg
      : (scn >= 1 ? 'scene' : 'arc');
  buf.writeln('【原著输入（v1821按讨论层分流——$layer层）】');
  buf.writeln(PromptBuilder.buildArcOriginalBlock(
    arcNumber: a0.number,
    title: a0.title,
    arcSummary: sum,
    scenes: scenes,
    focusSceneIdx: scn - 1,
    layer: layer,
  ));
  // ②上层已改编数据
  String? arcEntryKey;
  String? sceneEntryKey;
  wb?.entries.forEach((k, e) {
    if (e.arcKey != arcKey) return;
    if (e.sceneTag == null || e.sceneTag!.isEmpty) {
      arcEntryKey ??= k;
    } else if (scn >= 1 &&
        (e.sceneTag == '${arcKey}_$scn' || e.sceneTag == '${arcKey}_${scn - 1}')) {
      sceneEntryKey ??= k;
    }
  });
  buf.writeln('【上层已改编数据】');
  final arcContent = arcEntryKey == null ? null : wb!.entries[arcEntryKey]!.content;
  if (arcContent == null || arcContent.trim().isEmpty) {
    buf.writeln('（弧线$arcNum还没有改编数据——先在改编页生成弧线改编概述；讨论可基于原著全貌和改编设定进行）');
  } else {
    buf.writeln('◆ 弧线$arcNum改编条目全文（含弧线新概述/人设/冲突/伏笔九件套+各场景新框架）：');
    buf.writeln(arcContent);
  }
  if (scn >= 1) {
    if (sceneEntryKey != null) {
      buf.writeln('◆ 场景$scn独立改编条目：');
      buf.writeln(wb!.entries[sceneEntryKey]!.content);
    } else if (arcContent != null) {
      final thisMatch = RegExp(r'场景\s*$scn\s*[：:]').firstMatch(arcContent);
      if (thisMatch == null) {
        buf.writeln('（弧线条目里还没有场景$scn的新框架——该场景尚未改编）');
      } else {
        final nextRe = RegExp(
          r'场景\s*\d+\s*[：:]|【世界观设定】|【人设】|【矛盾冲突】|【伏笔】|【弧线功能】|【不可逆变化】|【情绪曲线】|【作者脑洞】',
        );
        final after = arcContent.substring(thisMatch.end);
        final next = nextRe.allMatches(after).isEmpty ? null : nextRe.allMatches(after).first;
        final end = thisMatch.end + (next?.start ?? after.length);
        buf.writeln('◆ 场景$scn改编块（弧线条目内，含新框架与已填分镜）：');
        buf.writeln(arcContent.substring(thisMatch.start, end).trim());
      }
    }
  }
  // ③改编设定
  buf.writeln('【当前改编设定】');
  final g = (wb?.requirements ?? '').trim();
  final ar = (wb?.arcRequirements[arcKey] ?? '').trim();
  // v1920：场景键与写入端对齐（save_adapt_req/UI都是0-based——scn为1-based
  // 工具参数，读取必须-1。此前读'${arcKey}_$scn'错位一位=聊定写进'1_0'查
  // '1_1'永远（无），TA 09:46实测对不上）
  final sr = scn >= 1 ? (wb?.sceneRequirements['${arcKey}_${scn - 1}'] ?? '').trim() : '';
  final shotR = scn >= 1 ? (wb?.shotRequirements['${arcKey}_${scn - 1}'] ?? '').trim() : '';
  buf.writeln('全局要求：${g.isEmpty ? '（无）' : g}');
  buf.writeln('弧线$arcNum改编设定：${ar.isEmpty ? '（无）' : ar}');
  if (scn >= 1) buf.writeln('场景$scn改编设定：${sr.isEmpty ? '（无）' : sr}');
  if (scn >= 1) buf.writeln('场景$scn分镜改编设定（怎么写）：${shotR.isEmpty ? '（无）' : shotR}');
  final map = (wb?.nameMapping ?? '').trim();
  if (map.isNotEmpty) {
    buf.writeln('改编映射表（全书级）：');
    buf.writeln(map);
  }
  // v1749：故事圣经不再下发（前情提要已含前弧线完整改编内容，圣经=二手总结）
  // v1747：前情提要——前面已改编弧线在世界书里的已有内容（与改编生成侧同源）
  final prior = state.priorAdaptedContext(arcNum);
  if (prior.isNotEmpty) {
    buf.writeln('【前情提要（弧线1-${arcNum - 1}改编后的世界书已有内容：新概述+九件套+各场景新框架，讨论须与之连续）】');
    buf.writeln(prior);
  }
  final ctx = buf.toString();
  return AgentToolResult(tool, true, ctx);
}

/// 解析AI回复中的工具指令（返回null=非指令）
({String tool, Map<String, dynamic> args})? parseToolCall(String text) {
  final m = RegExp(r'\{"tool"\s*:\s*"([a-z_]+)"[^{}]*(?:\{[^{}]*\}[^{}]*)*\}')
      .firstMatch(text.trim());
  if (m == null) return null;
  try {
    final obj = const JsonDecoder().convert(m.group(0)!)
        as Map<String, dynamic>;
    if (obj['tool'] is! String) return null;
    return (
      tool: obj['tool'] as String,
      args: (obj['args'] as Map<String, dynamic>?) ?? {},
    );
  } catch (_) {
    return null;
  }
}

/// 是否写类工具（需确认）
const List<String> writeTools = ['switch_book', 'start_batch_shots', 'update_style', 'set_name_map', 'edit_wb_entry'];

/// 执行工具（已过确认环节）
Future<AgentToolResult> runTool(AppState state, String tool,
    Map<String, dynamic> args) async {
  switch (tool) {
    case 'get_books':
      final names = state.bookList;
      return AgentToolResult(tool, true,
          '共${names.length}本书：${names.join('、')}。当前：${state.currentBook}');
    case 'switch_book':
      final name = (args['name'] ?? '').toString();
      if (name.isEmpty) return AgentToolResult(tool, false, '缺少name参数');
      if (name == state.currentBook) {
        return AgentToolResult(tool, true, '当前已是《$name》，无需切换');
      }
      final ok = await state.selectBook(name);
      return AgentToolResult(
          tool,
          ok,
          ok
              ? '已切换到《$name》（共${state.chapters.length}章）'
              : '切换失败：书目列表中找不到《$name》（可先get_books核对名称）');
    case 'get_progress':
      final arcs = state.allArcs;
      final analyzed = state.arcAnalyses.values
          .where((a) => a.scenes.any((sc) => sc.shots.isNotEmpty))
          .length;
      return AgentToolResult(
          tool,
          true,
          '《${state.currentBook}》：${state.chapters.length}章，'
          '${state.globalScenes.length}个场景，${arcs.length}条弧线，'
          '已拆分镜弧线$analyzed条，分组断点场景${state.globalGroupedUpTo}');
    case 'get_arcs':
      final arcs = state.allArcs;
      if (arcs.isEmpty) {
        return AgentToolResult(tool, true, '当前书尚无弧线（先在弧线页批量分组）');
      }
      final lines = <String>[];
      for (final a in arcs.take(60)) {
        lines.add(
            '弧线${a.number}「${a.title}」场景${a.sceneFrom}-${a.sceneTo} ${a.status}');
      }
      return AgentToolResult(tool, true, lines.join('\n'));
    case 'query_worldbook':
      var kw = (args['keyword'] ?? '').toString();
      // v868：符号清洗——去残留引号、全角数字转半角（AI输出符号污染导致检索不中）
      kw = kw.replaceAll('"', '').replaceAll('“', '').replaceAll('”', '').trim();
      kw = kw.replaceAllMapped(RegExp(r'[０-９]'),
          (m) => String.fromCharCode(m[0]!.runes.first - 0xFEE0));
      if (kw.isEmpty) return AgentToolResult(tool, false, '缺少keyword参数');
      final wb = state.worldBook;
      if (wb == null || wb.entries.isEmpty) {
        return AgentToolResult(tool, true, '当前书世界书为空');
      }
      final hits = <String>[];
      wb.entries.forEach((uid, e) {
        final hay = '${e.key} ${e.comment} ${e.content}';
        if (kw.isEmpty || hay.contains(kw)) {
          // v868：附带条目内场景清单行——此前brief只取前120字=只有概述，
          // 场景清单在条目后半段，agent"查不到已有场景"的根因
          final sceneLines = RegExp(r'^场景\d+.*$', multiLine: true)
              .allMatches(e.content)
              .map((m2) => m2.group(0)!)
              .take(30)
              .join('\n');
          final brief = e.content.length > 150
              ? e.content.substring(0, 150)
              : e.content;
          hits.add('【${e.key}】${e.comment}\n$brief…'
              '${sceneLines.isNotEmpty ? '\n已有场景：\n$sceneLines' : '\n（条目内暂无场景清单）'}');
        }
      });
      if (hits.isEmpty) {
        return AgentToolResult(tool, true, '世界书无「$kw」命中条目');
      }
      return AgentToolResult(tool, true,
          '命中${hits.length}条（取前10）：\n${hits.take(10).join('\n\n')}');
    case 'get_scene': // v1344：读场景（切片/概述）
      final gs = state.globalScenes;
      if (gs.isEmpty) {
        return AgentToolResult(tool, true, '当前书场景流为空（先扫描场景）');
      }
      final sn = int.tryParse('${args['scene'] ?? ''}') ?? 1;
      if (sn < 1 || sn > gs.length) {
        return AgentToolResult(tool, false, '场景序号越界（1-${gs.length}）');
      }
      final sc = gs[sn - 1];
      final full = '${args['full'] ?? ''}' == '1';
      final txt = sc.text;
      final showText = full || txt.length <= 600
          ? txt
          : '${txt.substring(0, 600)}\n…（切片共${txt.length}字，要完整内容可在args加"full":"1"）';
      return AgentToolResult(tool, true,
          '场景$sn「${sc.name}」（${sc.chapterRange}）${sc.arcBeatClass.isNotEmpty ? '（拍类：${sc.arcBeatClass}）' : ''}\n概述：${sc.summary}\n切片（${txt.length}字）：\n$showText');
    case 'get_shots': // v1344：读分镜
      final an = int.tryParse('${args['arc'] ?? ''}') ?? 0;
      final scenes = state.arcScenes['$an'] ?? const <Scene>[];
      if (scenes.isEmpty) {
        return AgentToolResult(tool, false, '弧线$an无场景数据（检查弧线号，弧线列表可用get_arcs查）');
      }
      final scn = int.tryParse('${args['scene'] ?? ''}') ?? 1;
      if (scn < 1 || scn > scenes.length) {
        return AgentToolResult(tool, false, '场景序号越界（弧线$an共${scenes.length}个场景）');
      }
      final sc = scenes[scn - 1];
      if (sc.shots.isEmpty) {
        return AgentToolResult(tool, true, '弧线$an场景$scn「${sc.name}」还没有分镜（先拆分镜）');
      }
      final buf = StringBuffer();
      for (var i = 0; i < sc.shots.length; i++) {
        final sh = sc.shots[i];
        final how = sh.how.length > 220 ? '${sh.how.substring(0, 220)}…' : sh.how;
        // v1741：拍类括号+扣题/庸笔/妙笔一并发给AI
        buf.writeln('分镜${i + 1}【${sh.field}】${sh.beatClass.isNotEmpty ? '（${sh.beatClass}）' : ''}'
            '${sh.point.isNotEmpty ? '\n扣题：${sh.point}' : ''}'
            '${sh.plain.isNotEmpty ? '\n庸笔：${sh.plain}' : ''}'
            '${sh.craft.isNotEmpty ? '\n妙笔：${sh.craft}' : ''}'
            '\nhow：$how\nend_text：${sh.endText}');
      }
      return AgentToolResult(tool, true,
          '弧线$an场景$scn「${sc.name}」（${sc.chapterRange}）共${sc.shots.length}个分镜：\n\n$buf');
    case 'get_adapt_context': // v1746：改编讨论三件套
      return _adaptContext(state, tool, args);
    case 'get_writings': // v1894：列出已生成正文（创作页产出）
      return _writingsList(state, tool);
    case 'save_draft_txt': // v1898：讨论稿正文写入txt（TA 08:08：标题注明讨论+模型参数）
      return _saveDraftTxt(state, tool, args);
    case 'get_writing': // v1894：读已生成正文
      return _writingRead(state, tool, args);
    case 'search_content': // v1345：全书内容搜索
      final kw = '${args['keyword'] ?? ''}'.trim();
      if (kw.isEmpty) {
        return AgentToolResult(tool, false, '缺keyword参数');
      }
      final field = '${args['field'] ?? 'all'}';
      // v1346：scope="book"=全书章节库原文搜索（含未扫描章节）
      if ('${args['scope'] ?? 'scenes'}' == 'book') {
        return _searchBook(state, tool, kw);
      }
      final gs = state.globalScenes;
      if (gs.isEmpty) {
        return AgentToolResult(tool, true, '当前书场景流为空（先扫描场景）');
      }
      final hits = <String>[];
      for (var i = 0; i < gs.length; i++) {
        final sc = gs[i];
        final inName = sc.name.contains(kw);
        final inSummary = sc.summary.contains(kw);
        final inText = sc.text.contains(kw);
        if (field == 'summary' && !inSummary) continue;
        if (field == 'text' && !inText) continue;
        if (field == 'all' && !inName && !inSummary && !inText) continue;
        // 命中上下文：切片中关键词前后各40字
        var ctx = '';
        if (inText) {
          final pos = sc.text.indexOf(kw);
          final st = pos > 40 ? pos - 40 : 0;
          ctx = sc.text.substring(st, (pos + kw.length + 40).clamp(0, sc.text.length))
              .replaceAll('\n', ' ');
        } else if (inSummary) {
          final pos = sc.summary.indexOf(kw);
          final st = pos > 40 ? pos - 40 : 0;
          ctx = sc.summary.substring(st, (pos + kw.length + 40).clamp(0, sc.summary.length));
        }
        final tag = [if (inName) '名称', if (inSummary) '概述', if (inText) '正文'].join('+');
        hits.add('场景${i + 1}「${sc.name}」（${sc.chapterRange}）[$tag]\n${ctx.isNotEmpty ? ctx : sc.summary.substring(0, sc.summary.length.clamp(0, 100))}');
        if (hits.length >= 20) break;
      }
      if (hits.isEmpty) {
        return AgentToolResult(tool, true, '已扫描场景流无「$kw」命中（field=$field）——可换同义词再搜，或用scope="book"搜全书章节原文（含未扫描章节）');
      }
      return AgentToolResult(tool, true,
          '「$kw」命中${hits.length}条${hits.length >= 20 ? '（截断，可加限定词缩小）' : ''}：\n\n${hits.join('\n\n')}');
    case 'verify_data':
      // v883b：数据诊断（只读）——验证类测试交给agent：字段是否落库一查便知
      final target = (args['target'] ?? '').toString();
      final arcFilter = (args['arc'] as num?)?.toInt();
      if (target == 'trick') {
        var withTrick = 0, totalShots = 0;
        final perArc = <String>[];
        for (final a in state.allArcs) {
          if (arcFilter != null && a.number != arcFilter) continue;
          final an = state.arcAnalyses[a.number.toString()];
          var t = 0, tot = 0;
          for (final sc in an?.scenes ?? <Scene>[]) {
            for (final sh in sc.shots) {
              tot++;
              if (sh.trick.isNotEmpty) t++;
            }
          }
          totalShots += tot;
          withTrick += t;
          if (tot > 0) perArc.add('弧线${a.number}: $t/$tot镜有trick');
        }
        return AgentToolResult(tool, true,
            'trick落库诊断：$totalShots镜中$withTrick镜有\n${perArc.join('\n')}');
      }
      return AgentToolResult(
          tool, false, '未知target：$target（可选trick）');
    case 'write_scene':
      final arc = (args['arc'] as num?)?.toInt() ?? 0;
      final sc = ((args['scene'] as num?)?.toInt() ?? 1) - 1; // UI场景号1基→0基
      if (state.continueWriteStarter == null) {
        return AgentToolResult(
            tool, false, '创作页尚未打开过——请用户先切到创作页一次，再重试');
      }
      final ok = await state.continueWriteStarter!('$arc', sc);
      return AgentToolResult(tool, ok,
          ok ? '弧线$arc场景${sc + 1}续写正文已完成（结果在创作页）' : '创作失败（场景不存在或生成报错，详情见终端）');
    case 'get_styles': // v951：个人风格档案（只读）
      final name = (args['name'] ?? '').toString().trim();
      if (state.styleProfiles.isEmpty) {
        return AgentToolResult(tool, true,
            '风格档案为空（可用collect_style取语料后，update_style新建第一个档案）');
      }
      if (name.isEmpty) {
        final lines = state.styleProfiles
            .map((s) =>
                '「${s['name']}」（${s['updatedAt']}更新，${s['content']?.length ?? 0}字）')
            .join('\n');
        return AgentToolResult(
            tool, true, '共${state.styleProfiles.length}个风格档案：\n$lines\n（带name参数可看全文）');
      }
      final hit = state.styleProfiles.firstWhere(
        (s) => s['name'] == name,
        orElse: () => {},
      );
      if (hit.isEmpty) {
        return AgentToolResult(
            tool, false, '无「$name」档案（get_styles无参列清单核对）');
      }
      return AgentToolResult(tool, true, '【${hit['name']}】\n${hit['content']}');
    case 'collect_style': // v951：表述层语料汇总（总结风格档案的素材）
      final buf = <String>[];
      // v1249：弧线目的样本块废除（目的层删）
      // 交手回合+trick样本（取前4条）
      var sampleN = 0;
      for (final a in state.allArcs) {
        if (sampleN >= 4) break;
        final an = state.arcAnalyses[a.number.toString()];
        for (final sc in an?.scenes ?? const <Scene>[]) {
          if (sampleN >= 4) break;
          for (final sh in sc.shots) {
            if (sampleN >= 4) break;
            if (sh.trick.isNotEmpty) {
              buf.add('【trick样本】弧线${a.number}${sc.name}分镜：${sh.trick}');
              sampleN++;
            }
          }
        }
      }
      // 文风DNA
      final styleDna = state.arcAnalyses.values
          .map((a) => a.metadata?['style_dna']?.toString() ?? '')
          .where((s) => s.isNotEmpty)
          .take(2)
          .join('\n');
      if (styleDna.isNotEmpty) buf.add('【文风DNA】$styleDna');
      // 用户全局要求
      final req = state.worldBook?.requirements.trim() ?? '';
      if (req.isNotEmpty) {
        buf.add('【用户全局要求】${req.length > 400 ? req.substring(0, 400) : req}');
      }
      if (buf.isEmpty) {
        return AgentToolResult(tool, true,
            '当前书暂无表述层语料（trick/文风DNA均空）——先拆分镜或跑交手回合分析');
      }
      return AgentToolResult(tool, true,
          '语料汇总（${buf.length}段，供总结风格档案）：\n${buf.join('\n\n')}');
    case 'update_style': // v951：写风格档案（写类，已过确认）
      // v1197：mode三模式——append(默认,兼容旧行为)/overwrite(覆盖全文,
      // 修旧内容)/delete(删档案,content可空)
      final name = (args['name'] ?? '').toString().trim();
      final mode = (args['mode'] ?? 'append').toString().trim().toLowerCase();
      if (name.isEmpty) return AgentToolResult(tool, false, '缺少name参数');
      if (mode == 'delete') {
        final existed = state.styleProfiles.any((s) => s['name'] == name);
        if (!existed) {
          return AgentToolResult(tool, false, '无「$name」档案（get_styles无参列清单核对）');
        }
        state.deleteStyleProfile(name);
        return AgentToolResult(tool, true, '已删除风格档案「$name」');
      }
      final content = (args['content'] ?? '').toString().trim();
      if (content.isEmpty) {
        return AgentToolResult(tool, false, '缺少content参数');
      }
      if (mode == 'overwrite') {
        state.overwriteStyleProfile(name, content);
        return AgentToolResult(tool, true,
            '已覆盖写入风格档案「$name」（现${state.styleProfiles.firstWhere((s) => s['name'] == name)['content']?.length ?? 0}字）');
      }
      final existed = state.styleProfiles.any((s) => s['name'] == name);
      state.upsertStyleProfile(name, content);
      return AgentToolResult(tool, true,
          '${existed ? "已合并进" : "已新建"}风格档案「$name」（现${state.styleProfiles.firstWhere((s) => s['name'] == name)['content']?.length ?? 0}字）');
    case 'start_batch_shots':
      if (state.batchShotStarter == null) {
        return AgentToolResult(tool, false,
            '分镜页尚未打开过——请用户先切到分镜页一次，再重试');
      }
      await state.batchShotStarter!();
      return AgentToolResult(tool, true, '批量拆分镜已执行完毕（结果见分镜页/终端）');
    case 'query_help': // v1522：查《功能说明书》assets离线手册（只读）
      final topic = (args['topic'] ?? '').toString().trim().toLowerCase();
      final raw = await rootBundle.loadString('assets/docs/help_manual.md');
      final sections = raw.split(RegExp(r'(?=\n## )'));
      final catalog = sections
          .map((e) => e.trim().split('\n').first.replaceFirst('## ', '').trim())
          .where((t) => t.isNotEmpty && t != 'APP功能说明书（聊天助手按需查阅）')
          .join('、');
      if (topic.isEmpty) {
        return AgentToolResult(tool, true, '手册章节目录：$catalog。可按关键词再查');
      }
      final hits = sections
          .where((e) => e.toLowerCase().contains(topic))
          .take(2)
          .toList();
      if (hits.isEmpty) {
        return AgentToolResult(tool, true, '手册无“$topic”相关章节。可用章节：$catalog');
      }
      return AgentToolResult(tool, true, hits.join('\n---\n'));
    case 'save_adapt_req': // v1507：改编讨论聊定要求写回用户改编设定
      final layer = (args['layer'] ?? 'arc').toString();
      final reqArc = (args['arc'] as num?)?.toInt() ?? 0;
      final req = (args['requirement'] ?? '').toString().trim();
      if (reqArc <= 0 || req.isEmpty) {
        return AgentToolResult(tool, false, '缺少arc或requirement参数');
      }
      final wb = state.worldBook ?? WorldBook();
      if (layer == 'continue_arc' || layer == 'continue_scene' || layer == 'continue_shot') {
        // v1754：续写页讨论写回continuePlans（方向/新场景规划/分镜规划）
        final wbk = state.worldBook ?? WorldBook();
        if (layer == 'continue_arc') {
          wbk.continuePlans['req_opt'] = req;
        } else {
          final reqScene = (args['scene'] as num?)?.toInt() ?? 0;
          if (reqScene < 1) {
            return AgentToolResult(tool, false, 'layer=$layer缺少scene参数');
          }
          if (layer == 'continue_scene') {
            wbk.continuePlans['scene_plan_opt_$reqArc'] = req;
          } else {
            wbk.continuePlans['shot_plan_${reqArc}_$reqScene'] = req;
          }
        }
        state.saveWorldBook();
        state.refresh();
        return AgentToolResult(tool, true,
            '已写入弧线$reqArc${layer == 'continue_arc' ? '全局续写方向' : '场景${(args['scene'] as num?)?.toInt()}${layer == 'continue_scene' ? '新场景规划' : '分镜规划'}'}（${req.length}字）');
      }
      if (layer == 'scene' || layer == 'shot') {
        final reqScene = (args['scene'] as num?)?.toInt() ?? 0;
        if (reqScene < 1) {
          return AgentToolResult(tool, false, 'layer=$layer缺少scene参数');
        }
        // v1751：layer=shot写分镜层独立要求（怎么写）；scene写场景要求（写什么）
        if (layer == 'shot') {
          wb.shotRequirements['${reqArc}_${reqScene - 1}'] = req;
        } else {
          wb.sceneRequirements['${reqArc}_${reqScene - 1}'] = req;
        }
      } else {
        wb.arcRequirements['$reqArc'] = req;
      }
      state.saveWorldBook();
      state.refresh(); // v1526：世界书直写落盘即刷新
      return AgentToolResult(tool, true,
          '已写入弧线$reqArc${layer == 'scene' || layer == 'shot' ? '${layer == 'shot' ? '分镜' : '场景'}${(args['scene'] as num?)?.toInt()}' : ''}用户改编设定（${req.length}字）——改编页可见');
    case 'get_name_map': // v1919：读名称映射表（只读）
      return _getNameMap(state, tool);
    case 'set_name_map': // v1919：改名称映射表（写类，UI侧确认）
      return _setNameMap(state, tool, args);
    case 'get_wb_entry': // v1927：读世界书条目（只读）
      return _getWbEntry(state, tool, args);
    case 'edit_wb_entry': // v1927：改世界书条目（写类，UI侧确认）
      return _editWbEntry(state, tool, args);
    default:
      return AgentToolResult(tool, false, '未知工具：$tool');
  }
}


/// v1919：聊天读名称映射表（只读）——映射行+起名要求+手动锁定行+二创替换开关
AgentToolResult _getNameMap(AppState state, String tool) {
  final wb = state.worldBook ?? WorldBook();
  final map = wb.nameMapping.trim();
  final rows = map.isEmpty
      ? 0
      : RegExp(r'^\s*([^\s→>]+?)\s*[→>]\s*(.+)$', multiLine: true)
          .allMatches(map)
          .length;
  final buf = StringBuffer()
    ..writeln('名称映射表（$rows行）：')
    ..writeln(map.isEmpty ? '（空——尚未生成映射表）' : map);
  final req = wb.nameMapReq.trim();
  buf.writeln('起名要求：${req.isEmpty ? '（无）' : req}');
  if (wb.nameMapManual.isNotEmpty) {
    buf.writeln('手动锁定行（重拟右列时不动）：${wb.nameMapManual.join('、')}');
  }
  buf.writeln('二创名称替换开关：${state.nameReplaceEnabled ? '开' : '关'}');
  return AgentToolResult(tool, true, buf.toString().trim());
}

/// v1919：聊天改名称映射表——add/update/delete/set四种操作；聊天改动自动
/// 进nameMapManual锁定（与UI手动添加同待遇：映射重拟时右列不动，防覆盖）
AgentToolResult _setNameMap(
  AppState state,
  String tool,
  Map<String, dynamic> args,
) {
  final wb = state.worldBook ?? WorldBook();
  final op = (args['op'] ?? '').toString().trim();
  final from = (args['from'] ?? '').toString().trim();
  final to = (args['to'] ?? '').toString().trim();
  final text = (args['text'] ?? '').toString().trim();
  final rowRe = RegExp(r'^\s*([^\s→>]+?)\s*[→>]\s*(.+)$', multiLine: true);
  final lines = wb.nameMapping.split('\n');
  var done = '';
  switch (op) {
    case 'set':
      if (text.isEmpty) {
        return AgentToolResult(tool, false, 'op=set缺少text（整表全文）');
      }
      wb.nameMapping = text.trim();
      done = '整表替换';
      break;
    case 'add':
    case 'update':
      if (from.isEmpty || to.isEmpty) {
        return AgentToolResult(tool, false, 'op=$op缺少from或to参数');
      }
      var hit = false;
      final out = <String>[];
      for (final line in lines) {
        final m = rowRe.firstMatch(line);
        if (m != null && m.group(1)!.trim() == from) {
          out.add('$from→$to'); // 已有同左列：覆盖右列
          hit = true;
        } else {
          out.add(line);
        }
      }
      if (!hit) out.add('$from→$to'); // 新增行（add或update未命中）
      wb.nameMapping = out.join('\n');
      wb.nameMapManual.add(from); // 锁定：重拟右列时不动
      done = '${op == 'add' ? '新增' : '更新'}「$from→$to」（已锁定，重拟右列时不动）';
      break;
    case 'delete':
      if (from.isEmpty) {
        return AgentToolResult(tool, false, 'op=delete缺少from');
      }
      final out = <String>[];
      var hit = 0;
      for (final line in lines) {
        final m = rowRe.firstMatch(line);
        if (m != null && m.group(1)!.trim() == from) {
          hit++;
          continue;
        }
        out.add(line);
      }
      if (hit == 0) {
        return AgentToolResult(tool, false, '映射表中没有左列「$from」的行');
      }
      wb.nameMapping = out.join('\n');
      wb.nameMapManual.remove(from);
      done = '删除「$from」（$hit行）';
      break;
    default:
      return AgentToolResult(tool, false, '未知op：$op（可用add/update/delete/set）');
  }
  state.saveWorldBook();
  state.refresh(); // v1526：世界书直写落盘即刷新
  final rows = rowRe.allMatches(wb.nameMapping).length;
  return AgentToolResult(tool, true, '映射表已$done，现共$rows行');
}

/// v1346：全书章节库原文搜索（含未扫描章节）
AgentToolResult _searchBook(AppState state, String tool, String kw) {
  final chs = state.chapters;
  if (chs.isEmpty) {
    return AgentToolResult(tool, true, '章节库为空');
  }
  final hits = <String>[];
  for (var i = 0; i < chs.length; i++) {
    final ch = chs[i];
    final n = ch.number > 0 ? ch.number : i + 1;
    final pos = ch.content.indexOf(kw);
    if (pos < 0) continue;
    final st = pos > 50 ? pos - 50 : 0;
    final end = (pos + kw.length + 60).clamp(0, ch.content.length);
    final ctx = ch.content.substring(st, end).replaceAll('\n', ' ');
    final cnt = kw.allMatches(ch.content).length;
    hits.add('第$n章「${ch.title}」（出现$cnt次）：…$ctx…');
    if (hits.length >= 30) break;
  }
  if (hits.isEmpty) {
    return AgentToolResult(tool, true, '全书${chs.length}章原文无「$kw」命中——可换同义词再搜');
  }
  return AgentToolResult(tool, true,
      '「$kw」在章节库命中${hits.length}章${hits.length >= 30 ? '（截断）' : ''}：\n\n${hits.join('\n\n')}');
}

/// v1927：按条目名定位世界书条目——精确匹配优先，其次模糊（comment包含）；
/// 零命中/多命中返回候选名单让AI消歧
List<WBEntry> _locateWbEntries(WorldBook wb, String name) {
  final exact = <WBEntry>[];
  final fuzzy = <WBEntry>[];
  wb.entries.forEach((_, e) {
    if (e.comment == name) {
      exact.add(e);
    } else if (e.comment.contains(name)) {
      fuzzy.add(e);
    }
  });
  return exact.isNotEmpty ? exact : fuzzy;
}

/// v1927：聊天读世界书条目（只读）——name空=列清单；命中=返回完整content
/// （超4000字截断注明总长，修改走find/replace无需读全文）
AgentToolResult _getWbEntry(AppState state, String tool, Map<String, dynamic> args) {
  final wb = state.worldBook;
  if (wb == null || wb.entries.isEmpty) {
    return AgentToolResult(tool, true, '当前书世界书为空');
  }
  final name = (args['name'] ?? '').toString().trim();
  if (name.isEmpty) {
    final names = wb.entries.values.map((e) => '「${e.comment}」(${e.content.length}字)').toList();
    final shown = names.length > 100 ? names.take(100).join('\n') + '\n…（共${names.length}条，其余略）' : names.join('\n');
    return AgentToolResult(tool, true, '世界书共${names.length}条：\n$shown');
  }
  final hits = _locateWbEntries(wb, name);
  if (hits.isEmpty) {
    final names = wb.entries.values.map((e) => e.comment).take(30).join('、');
    return AgentToolResult(tool, false, '没有找到条目「$name」。现有条目（前30）：$names');
  }
  if (hits.length > 1) {
    return AgentToolResult(tool, false,
        '「$name」命中${hits.length}条：「${hits.map((e) => e.comment).take(8).join('」「')}」…——请用更完整的条目名');
  }
  final e = hits.first;
  var c = e.content;
  if (c.length > 4000) c = '${c.substring(0, 4000)}…（后略，共${e.content.length}字——修改不必读全文，直接edit_wb_entry精准替换）';
  return AgentToolResult(tool, true, '条目「${e.comment}」（触发词：${e.key}｜${e.content.length}字）\n——\n$c');
}

/// v1927：聊天改世界书条目（写类）——replace（find片段唯一命中才动手）/
/// append（末尾另起一段）/set_comment；改完落盘+刷新
AgentToolResult _editWbEntry(AppState state, String tool, Map<String, dynamic> args) {
  final wb = state.worldBook;
  if (wb == null || wb.entries.isEmpty) {
    return AgentToolResult(tool, false, '当前书世界书为空，没有可改的条目');
  }
  final name = (args['name'] ?? '').toString().trim();
  final op = (args['op'] ?? 'replace').toString().trim();
  final find = (args['find'] ?? '').toString();
  final replace = (args['replace'] ?? '').toString();
  final text = (args['text'] ?? '').toString().trim();
  if (name.isEmpty) {
    return AgentToolResult(tool, false, '缺少name参数（条目名）');
  }
  final hits = _locateWbEntries(wb, name);
  if (hits.isEmpty) {
    return AgentToolResult(tool, false, '没有找到条目「$name」——先用get_wb_entry列清单确认条目名');
  }
  if (hits.length > 1) {
    return AgentToolResult(tool, false,
        '「$name」命中${hits.length}条：「${hits.map((e) => e.comment).take(8).join('」「')}」…——请用更完整的条目名');
  }
  final e = hits.first;
  final before = e.content.length;
  switch (op) {
    case 'append':
      if (text.isEmpty) return AgentToolResult(tool, false, 'append需要text参数（追加内容）');
      e.content = e.content.endsWith('\n') || e.content.isEmpty
          ? '${e.content}$text'
          : '${e.content}\n$text';
      break;
    case 'set_comment':
      if (text.isEmpty) return AgentToolResult(tool, false, 'set_comment需要text参数（新条目名）');
      final old = e.comment;
      e.comment = text;
      state.saveWorldBook();
      state.refresh();
      return AgentToolResult(tool, true, '已把条目「$old」改名为「$text」');
    case 'replace':
      if (find.trim().isEmpty || replace.isEmpty) {
        return AgentToolResult(tool, false, 'replace需要find（原文片段）和replace（新文本）参数');
      }
      final n = find.allMatches(e.content).length;
      if (n == 0) {
        return AgentToolResult(tool, false,
            'find片段在「${e.comment}」里零命中——先用get_wb_entry读条目原文，给更准确的片段');
      }
      if (n > 1) {
        return AgentToolResult(tool, false,
            'find片段在「${e.comment}」里命中$n处——补充上下文让片段唯一后再改');
      }
      e.content = e.content.replaceFirst(find, replace);
      break;
    default:
      return AgentToolResult(tool, false, '未知op=$op（可用：replace/append/set_comment）');
  }
  state.saveWorldBook();
  state.refresh(); // 世界书直写落盘即刷新
  return AgentToolResult(tool, true,
      '已修改条目「${e.comment}」（$op，${before}字→${e.content.length}字）——世界书已更新');
}
