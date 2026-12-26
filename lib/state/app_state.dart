import 'dart:async';
import 'dart:convert';
import 'dart:isolate';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/api_config.dart';
import '../models/chapter.dart';
import '../models/arc.dart';
import '../models/scene.dart';
import '../models/chat_session.dart'; // v833
import '../utils/json_repair.dart';
import '../utils/prompt_builder.dart';
import '../utils/text_cleaner.dart';
import '../utils/v469_style.dart'; // v1719：界面字体override同步
import '../utils/task_scope.dart'; // v1732：任务来源（终端分页+多页并发）
import '../models/world_book.dart';
import '../models/writing.dart';
import '../models/preset.dart';
import '../services/storage_service.dart';
import 'dart:convert';
import '../services/api_service.dart';
import '../services/cloud_sync_service.dart';
import '../services/tts_service.dart';

/// 全局应用状态
/// 对应原版JS的 var state = {...} 和 NativeBridge
/// v1147：三tab独立温度组（弧线续写/场景续写/分镜续写各自开关+帮想+草稿）
class ChoreoTempGroup {
  bool on = false;
  double suggest = 2.0; // 帮想（短输出规划，高温去套路）
  double draft = 1.2; // 草稿（长输出，低温稳语义）

  void load(StorageService storage, String p, String prefix) {
    on = storage.readFile('${p}${prefix}_temp_on.flag') == 'true';
    suggest = double.tryParse(
            storage.readFile('${p}${prefix}_suggest_temp.flag') ?? '') ??
        suggest;
    draft = double.tryParse(
            storage.readFile('${p}${prefix}_draft_temp.flag') ?? '') ??
        draft;
  }

  void save(StorageService storage, String p, String prefix) {
    storage.writeFile('${p}${prefix}_temp_on.flag', on ? 'true' : 'false');
    storage.writeFile('${p}${prefix}_suggest_temp.flag', suggest.toStringAsFixed(2));
    storage.writeFile('${p}${prefix}_draft_temp.flag', draft.toStringAsFixed(2));
  }
}

/// v1196：鸿沟理论底座——期望与现实的裂缝是故事核心材质（用户2026-10-10定稿）。
/// 作为所有作家档案的共同基础常驻创作链注入；四层循环=故事引擎运转方式
const String storyGapFoundation = '''
## ⚡ 故事引擎底座：鸿沟理论（所有作家的共同基础）
流水账的本质：主角行动后世界的反应完全符合预期，读者预测被不断满足，大脑进入低唤醒状态开始走神。而大语言模型的训练目标就是给出符合预期的回应——"符合预期"恰是故事的反面，所以AI写作必须靠本底座对抗默认倾向。
鸿沟=期望与现实之间的裂缝，是故事的核心材质。它不是主角遇到可预判的困难，而是世界的反应完全出乎意料、不可预测。
故事引擎四层循环：
1. 明确欲望+最小保守行动——欲望必须清晰具体（"三天宗门大比进入前十"而非"我想变强"）；主角出于本能选风险最低的方式，不先亮底牌。
2. 世界的反应出乎意料——行动得到的结果打破主角预期、根据前文推不出来，制造强烈戏剧张力；意外方向双向：惊恐（更糟/树敌招祸）、惊喜（意外援手/超额回报/险中得福）、复杂化（表好实坏/表坏实好）皆可，唯独不能"正如预期"。
3. 被迫调整策略+加大赌注——主角不能原地不动，必须更换策略且下一轮的风险/赌注高于上一次（不是"每次更惨"：正面意外让主角敢下更大的注、暴露实力引来觊觎，同样推高赌注）；若低风险行动还能解决问题，说明上次鸿沟不够深。
4. 新行动挖出新的意外，循环往复——赌注不断升级、张力持续累积，正负意外交替/混杂推进（连续全负面=引擎失衡，角色一直被虐读者也会疲劳），读者投入感随之飙升。
写作自检：每写一段问"世界的反应读者能预测吗？"——能预测就重写；每轮升级问"这次的风险比上次更大吗？"——没有就是在写流水账。
''';

class AppState extends ChangeNotifier {
  /// v264：伪JSON连击计数（运行时，不持久化）——同会话连续坏格式≥2=中转
  /// 稳定剥response_format，跳过格式重试直接剥壳抢救（gcli中转实测3/3）
  int pseudoJsonStreak = 0;

  final StorageService storage = StorageService();

  // ===== UI状态持久化（per-book：books/{书}/ui_state.json）=====
  /// 读当前书某页面状态（如 state.uiGet('analysis', 'expandedShots')）
  dynamic uiGet(String page, String key) {
    final raw = storage.readBookData('ui_state') as Map<String, dynamic>?;
    if (raw == null) return null;
    final pageMap = raw[page];
    if (pageMap is! Map) return null;
    return pageMap[key];
  }

  /// 写当前书某页面状态（合并写入；页面状态变更时调用）
  void uiSet(String page, String key, dynamic value) {
    try {
      final raw =
          storage.readBookData('ui_state') as Map<String, dynamic>? ?? {};
      final pageMap = (raw[page] is Map)
          ? raw[page] as Map<String, dynamic>
          : <String, dynamic>{};
      pageMap[key] = value;
      raw[page] = pageMap;
      storage.writeBookData('ui_state', raw);
    } catch (_) {}
  }

  final ApiService api = ApiService();
  final CloudSyncService cloudSync = CloudSyncService();
  final TTSService tts = TTSService();

  // ===== API配置 =====
  // 主页API
  ApiConfig mainApi = ApiConfig();
  // 创作API
  ApiConfig writingApi = ApiConfig();
  // 审核API
  ApiConfig detectApi = ApiConfig();
  ApiConfig chatApi = ApiConfig(); // v833：聊天页独立API配置
  // v840：agent工具钩子——分镜页initState注册批量拆分入口，聊天agent经确认后调用
  Future<void> Function()? batchShotStarter;
  // v843：agent创作钩子——创作页initState注册单场景续写入口(arcKey,场景idx0基)
  Future<bool> Function(String arcKey, int sceneIdx)? continueWriteStarter;
  // 世界书API
  ApiConfig wbApi = ApiConfig();
  // 场景API
  ApiConfig sceneApi = ApiConfig();
  ApiConfig arcApi = ApiConfig();
  // 拆解API
  ApiConfig analysisApi = ApiConfig();

  // 预设列表
  List<Preset> presets = [];

  // ===== 书目管理 =====
  String currentBook = '';
  List<String> bookList = [];
  /// v1199：书目最近打开时间戳(毫秒)——书目面板按"最近打开在前"排序，SharedPreferences持久化(覆盖安装不丢)
  Map<String, int> bookLastOpened = {};

  // ===== 章节数据 =====
  List<Chapter> chapters = [];

  // ===== 弧线扫描 =====
  ArcScan? arcScan;
  // v431：全局场景流——场景脱离弧线独立存在，按章流窗口划分，弧线分组引用
  List<Scene> globalScenes = [];
  // v1874：补扫金句断点——已检到的场景下标（0-based，受限于已有场景；
  // 新扫描的场景超出断点=下次增量自然纳入；重扫场景流不清它也无妨
  // ——缺金句判定按summary实际内容，重复检只是多查一遍）
  int goldenBackfilledUpTo = 0;
  int globalSceneScannedUpTo = 0; // 已划分到的章节（1-based，失败停机续跑锚点）
  // v534：字符级续切锚点——剪断时按保留末场景切片精确算出的章索引+章内偏移，
  // 重扫窗口直接从该偏移喂文本，不做任何文本搜索（短句indexOf会被两更重头骗）
  int sceneResumeChapIdx = -1;
  int sceneResumeOffset = 0;
  int globalGroupedUpTo = 0; // v439：已分组场景数（弧线分组断点，增量生成锚点）
  int sceneStepSize = 4; // v455：场景扫描步进（每批章数，默认4）
  bool sceneSingleStep = false; // v1785：场景扫描单步开关——开=批量只跑一步（步进N章）即暂停
  // v461：全局场景/分组busy——单一事实源（此前各页State字段+闭包翻转，
  // 多重翻转/漏翻转导致终止后卡true进度条走、生成时无动画等连环状态错乱）
  bool sceneStreamBusy = false;
  /// v1679b：在跑AI任务计数（callApi进出自动++/--）——终端全局走条信号，
  /// 任何页面生成时终端走条（切到哪页都知道有任务在走）。走Notifier不notify
  final ValueNotifier<int> aiInflight = ValueNotifier(0);
  // v1679：弧线分组独立busy——v461此前分组与场景扫描共用sceneStreamBusy，
  // 分组跑起来场景页进度条也跟着走，分不清哪个页在工作；各页进度条只响本页任务
  bool groupingBusy = false;
  int groupBatchSize = 30; // v441：弧线分组步进（每批场景数）
  bool groupSingleStep = false; // v1785：弧线分组单步开关——开=批量只分一批（步进N场景）即暂停
  int scanStepSize = 4; // v346：默认步进4（v345实测步进2太慢；B首句语义下步进与切点精度解耦）
  // v345：字数步进移除——大章书自动退化单章无意义，章数模式足够（用户裁决）
  bool isScanning = false;

  // ===== 场景划分 =====
  Map<String, List<Scene>> arcScenes = {}; // key: arc number
  bool isDividingScenes = false;

  // ===== 弧线分析（分镜） =====
  Map<String, ArcAnalysis> arcAnalyses = {}; // key: arc number
  List<Map<String, dynamic>> stateLedger = []; // v1154：世界状态账本（实体状态单一事实源，滚动对账）
  List<Map<String, dynamic>> foreshadowLedger = []; // v1245：独立伏笔账本（种下→回收跨弧线生命周期，对账顺带滚动）
  bool isAnalyzing = false;
  // 分析元数据：跟踪哪些弧线已拆解
  Map<String, dynamic> reportMeta = {}; // {analyzedArcNumbers: []}
  String lastOverallSummary = '';
  // 叙事线分类
  List<Map<String, dynamic>> narrativeLines = [];

  // ===== 世界书 =====
  WorldBook? worldBook;
  bool isGeneratingWB = false;

  // ===== 创作文档 =====
  Map<String, WritingItem> writings = {}; // key: writing key
  bool isGeneratingWriting = false;
  // 创作提示词
  String writingPrompt = '';
  Map<String, String> writingScenePrompts = {}; // key: arcKey_sceneIdx
  List<Map<String, dynamic>> writingAttachments = [];
  bool writingPromptPreview = false;
  bool writingImitateAuthor = false; // v313：模仿原文作者（创作时注入弧线原文范文）
  bool writingPlagiarismCheck = true; // v755：防抄袭检测开关（关=不检测不比较）
  bool writingPostCheck = true; // v758：分镜校验开关（正文是否按分镜维度创作；字数只是其中一项）
  bool writingDeAi = false; // v1933：去AI味开关——开=续写链注入去AI味规则（改编/二创链恒注强化版不受开关限制）
  bool writingFreeMode = false; // v545：自由创作——不注入世界书分镜结构（其余照注）
  bool writingFreeContinue = false; // v792：自由分支二选一——true=续写链，false=改编链
  bool writingXuFree = false; // v1063：续写链自由子开关——false=沿分镜(条目可能有分镜)，true=自由续写
  bool writingLastSceneSample = false; // v1067：末篇范文——范文=场景页最后一个场景正文切片（续写模式）
  bool writingLeanShots = false; // v592：精简分镜
  int writingShotStep = 1; // v642：逐镜批量步进（每次API生成N镜，1=传统逐镜）——屏蔽投放信息/文笔节奏/语感/笔墨（v612转场手法移出：它是镜间衔接指令）
  bool writingModelNote = true; // v870：默认开（用户实测flag丢失=txt备注消失，备注应是默认行为）
  bool nameReplaceEnabled = false; // v388：二创页按映射表替换原著名（flag持久化）
  /// v266：逐镜分步生成开关（默认开）——每镜单独API，结构行由代码从
  /// 世界书确定性插入，AI只输出纯正文（用户架构方案：信息与正文天然
  /// 分离，格式问题源头消失）
  bool writingShotByShot = true;
  // v469对齐：各功能预览开关（scene/shot/wb/detect）
  bool scenePromptPreview = false;
  bool shotPromptPreview = false;
  bool scanPromptPreview = false; // v1157：弧线页词链开关（分组/零件提取/目的分析共用）
  bool wbPromptPreview = false;
  bool detectPromptPreview = false;
  bool chatPromptPreview = false; // v1545：聊天词链开关——Gemini误判敏感词时人工检查prompt
  // v1041：概述/规划文言文开关（用户实测文言阅读困难，关=通俗白话）
  bool promptWenyan = true;
  // v1048：设计自审开关——生成草稿后独立AI审核设计是否落实为符合作家风格的（v1218原"编排自审"）
  // 具体情节，不合格推翻重来（默认开，关=零API成本）
  // v1817：默认关（TA裁决：改编自审烧API且当前词链有分层缺陷，关闭=不调用审核直接过）
  bool choreoSelfReview = false;
  // v1147：三tab独立温度组——弧线续写/场景续写/分镜续写各自独立
  // （v1140书级单组被弧线卡与场景卡复用=联动，用户实测点名拆分）
  final arcTemp = ChoreoTempGroup(); // 弧线续写tab：弧线帮想/弧线条目草稿
  final sceneTemp = ChoreoTempGroup(); // 场景续写tab：场景帮想/场景条目草稿
  final shotTemp = ChoreoTempGroup(); // 分镜续写tab：分镜规划

  void setChoreoSelfReview(bool v) {
    choreoSelfReview = v;
    storage.writeFile(
      '${storage.bookPath}choreo_self_review.flag',
      v ? 'true' : 'false',
    );
    notifyListeners();
  }

  // v1147：tab温度组保存（页面setState触发UI刷新，这里只落盘）
  void saveTempGroup(ChoreoTempGroup g, String prefix) {
    g.save(storage, storage.bookPath, prefix);
    notifyListeners();
  }

  /// v1041：叙述风格子句（注入各续写规划/细化prompt）
  String get wenyanNarrate => promptWenyan
      ? '叙述用浅近文言（信息密度高省上下文，AI按义理解）'
      : '叙述用通俗白话（不用文言腔）';

  void setPromptWenyan(bool v) {
    promptWenyan = v;
    storage.writeFile(
      '${storage.bookPath}prompt_wenyan.flag',
      v ? 'true' : 'false',
    );
    notifyListeners();
  }

  // ===== 审核文件 =====
  List<String> detectFiles = [];

  // ===== UI状态 =====
  bool isLoading = false;
  String loadingMessage = '';
  String currentTab = ''; // 一次性跳页指令：switchTab写入→AppShell消费后清''；空=无指令
  String mainFormatMode = 'compatible'; // 'json' or 'compatible'
  bool tokenLength = false; // 分镜篇幅标注
  bool funcAbstract = true; // v295：分镜功能抽象标注默认必选（开关已从场景/弧线页移除，分镜页prompt恒用）

  // ===== v1330：通用词面净化（章节库零污染方案）=====
  // 开=送审原文（扫描窗口/分镜切片/零件提取切片/弧线分组场景行）先过词表；
  // 关=原文直送。AI产出入库净化恒开（另一层兜底，不受此开关控）
  bool sanitizeEnabled = true;
  bool nightMode = false; // v1549：夜间模式（全局存储，根watch切ThemeMode）
  String uiFont = ''; // v1719：界面字体（''=系统默认；复用画图打包字体族）
  String sanitizePairsText = ''; // 每行"敏感词=替换词"；空=用TextCleaner.defaultPairsText
  bool jitterEnabled = true; // v1333：句内标点微空格扰动（每次请求token序列随机，分类器漂移+判重失效）

  /// v1549：夜间模式开关（全局存储）
  void setNightMode(bool v) {
    nightMode = v;
    storage.writeGlobal('night_mode_flag', v ? '1' : '0');
    // v1562：状态栏/导航栏图标明暗跟随主题（边到边下内容透出）
    SystemChrome.setSystemUIOverlayStyle(SystemUiOverlayStyle(
      statusBarColor: Colors.transparent,
      systemNavigationBarColor: Colors.transparent,
      statusBarIconBrightness: v ? Brightness.light : Brightness.dark,
      systemNavigationBarIconBrightness:
          v ? Brightness.light : Brightness.dark,
    ));
    notifyListeners();
  }

  /// v1719：界面字体切换（全局存储；根listener重建主题+V469Style.override生效）
  void setUiFont(String v) {
    uiFont = v;
    storage.writeGlobal('ui_font', v);
    V469Style.setUiFontOverride(v);
    notifyListeners();
  }

  void setSanitizeEnabled(bool v) {
    sanitizeEnabled = v;
    storage.writeGlobal('sanitize_enabled', v ? '1' : '0');
    notifyListeners();
  }

  bool disclaimerEnabled = true; // v1334：虚构研究声明（system末尾语境锚）
  bool chatImageGen = true; // v1338：聊天页插图生成（pollinations野生API，AI输出img标签）
  String chatImageEngine = 'silicon'; // v1342：画图引擎 'pollination'|'silicon'
  String chatSiliconKey = ''; // v1342：硅基流动key（聊天画图独立存储）
  String chatCfKey = ''; // v1348：Cloudflare Workers AI key
  String chatCfAccount = ''; // v1348：CF账户ID
  String chatMjBase = 'https://ai.trueai.org'; // v1383：MJ公益接口地址（trueai-org/midjourney-proxy，免key）
  String chatMjProKey = ''; // v1385：MJ企付费引擎key（环网关api.huanwangai.com，Bearer）
  DateTime? chatEngineSwitchAt; // v1388：引擎切换时刻——此前楼层不自动重绘（用户回复/重答才画）
  int chatPageOpenedAt = 0; // v1414b：进聊天页时刻（页面级会话起点）——组件级会随切引擎重建失效，致旧楼层被判"新楼层"每引擎重画一轮

  void setChatCf(String key, String account) {
    chatCfKey = key.trim();
    chatCfAccount = account.trim();
    storage.writeGlobal('chat_cf_key', chatCfKey);
    storage.writeGlobal('chat_cf_account', chatCfAccount);
    notifyListeners();
  }

  void setChatMjProKey(String v) {
    chatMjProKey = v.trim();
    storage.writeGlobal('chat_mjpro_key', chatMjProKey);
    notifyListeners();
  }

  void setChatMjBase(String v) {
    chatMjBase = v.trim().replaceAll(RegExp(r'/+$'), '');
    storage.writeGlobal('chat_mj_base', chatMjBase);
    notifyListeners();
  }

  void setChatImageEngine(String v) {
    chatImageEngine = v;
    chatEngineSwitchAt = DateTime.now(); // v1388：此前楼层不自动重绘
    storage.writeGlobal('chat_engine_switch_at',
        chatEngineSwitchAt!.millisecondsSinceEpoch.toString()); // v1409：持久化
    storage.writeGlobal('chat_image_engine', v);
    notifyListeners();
  }

  void setChatSiliconKey(String v) {
    chatSiliconKey = v.trim();
    storage.writeGlobal('chat_silicon_key', chatSiliconKey);
    notifyListeners();
  }

  void setChatImageGen(bool v) {
    chatImageGen = v;
    storage.writeGlobal('chat_image_gen', v ? '1' : '0');
    notifyListeners();
  }

  void setDisclaimerEnabled(bool v) {
    disclaimerEnabled = v;
    ApiService.disguiseEnabled = v; // v1340：同步全局伪装通道
    storage.writeGlobal('disclaimer_enabled', v ? '1' : '0');
    notifyListeners();
  }

  void setJitterEnabled(bool v) {
    jitterEnabled = v;
    storage.writeGlobal('jitter_enabled', v ? '1' : '0');
    notifyListeners();
  }

  Future<void> saveSanitizePairs(String text) async {
    sanitizePairsText = text.trim();
    storage.writeGlobal('sanitize_pairs', sanitizePairsText);
    TextCleaner.updateFromText(
        sanitizePairsText.isEmpty ? TextCleaner.defaultPairsText : sanitizePairsText);
    notifyListeners();
  }

  void setFuncAbstract(bool v) {
    funcAbstract = v;
    storage.writeGlobal('func_abstract', v ? '1' : '0');
    notifyListeners();
  }

  // ===== API日志 =====
  List<String> apiLogs = [];
  // v1732：与apiLogs等长平行的来源标签（页面key，见TaskScope）——终端按当前页过滤
  List<String> apiLogScopes = [];
  File? _logFile; // v1475：日志落盘文件
  bool _logWriteFailed = false; // v1482：写盘失败标记（只报一次）
  // v1476：日志与全局notify彻底解耦——08:12死机日志实证：四格onTap的apiLog
  // 去抖100ms后notifyListeners→context.watch<AppState>()（chat_page:712+
  // home_page:364）全页rebuild重走MJ楼层渲染链→主线程卡死→全屏builder从未
  // build（"全屏builder构建"日志缺位）。apiLogs消费端只有终端组件，改用
  // 独立ValueNotifier精准刷新，任何日志都不再牵动聊天页。
  final logRevision = ValueNotifier<int>(0);
  bool terminalPinned = false; // 终端常显（点过清理后保持显示空终端，不再自动隐藏）
  // API计时器状态
  // v203：计时器ValueNotifier化——原Timer每100ms notifyListeners让全App
  // （8个keep-alive重页面）每秒整体重建10次，UI线程饱和=生成任务中
  // 翻页点击经常无效的元凶。现在tick只更新Notifier，只有计时文本局部重建
  final ValueNotifier<bool> apiTimerRunning = ValueNotifier(false);

  /// v224：用户主动终止标志（终端abort按钮）——页面级批量循环统一检查，
  /// 任任务启动时清零。终端按钮此前只断当前请求，循环继续发下一请求
  // v1732：用户终止标记按任务来源隔离（原全局bool——停一页会停所有页）
  final Set<String> _userAbortedScopes = {};
  bool get userAborted => _userAbortedScopes.contains(TaskScope.current);
  set userAborted(bool v) {
    final sc = TaskScope.current;
    if (v) {
      if (!_userAbortedScopes.add(sc)) return;
    } else {
      if (!_userAbortedScopes.remove(sc)) return;
    }
    notifyListeners(); // 终止事件（低频）保持全局刷新
  }

  /// v1732：终端按当前页取可见日志（本页+系统类；showAll=全部）
  List<String> visibleLogs(String viewScope, {required bool showAll}) {
    final out = <String>[];
    for (var i = 0; i < apiLogs.length; i++) {
      final sc = i < apiLogScopes.length ? apiLogScopes[i] : TaskScope.system;
      if (TaskScope.visible(sc, viewScope, showAll: showAll)) out.add(apiLogs[i]);
    }
    return out;
  }
  // v1221：朱雀AI浓度检测Key（腾讯EdgeOne Makers，手动按钮触发非自动烧）
  String zhuqueKey = '';
  // v1637：GLM-4V屏捕提取Key（智谱）——持久化，屏捕页不再每次重填
  String zhipuVisionKey = '';
  final ValueNotifier<double> apiTimerSeconds = ValueNotifier(0);
  // 生成状态（前台服务）
  int generationCount = 0;
  String generationMessage = '';

  /// 初始化
  // v1759/v1761：启动黑匣子+分级安全模式——boot_step.txt同步写盘留痕：
  // 'ok'=上次启动走完；'booting:N:步骤'=上次死在该步骤（N=连续崩溃计数）
  // 安全模式（崩过1次）：跳过章节解析+强制落回主页
  // 极简模式（崩过≥2次）：只保UI落地——loadAllData/loadSettings/cloudSync全跳过
  bool bootSafeMode = false;
  bool bootUltraMode = false;
  String bootReport = ''; // v1764：极简模式排障屏文本

  Future<void> init() async {
    await storage.init();
    storage.errorLog = apiLog; // v857：写盘异常透传终端
    // 黑匣子读取（必须在写'booting'之前）——同步IO防进程被杀丢痕
    final bsFile = File('${storage.baseDirPath}/boot_step.txt');
    String prevBs = '';
    try {
      prevBs = bsFile.readAsStringSync();
    } catch (_) {}
    final pm = RegExp(r'^booting:(\d+):(.*)').firstMatch(prevBs.trim());
    final crashCount = pm == null ? 0 : int.parse(pm.group(1)!);
    final diedStep = pm?.group(2) ?? '';
    bootSafeMode = pm != null;
    bootUltraMode = bootSafeMode && crashCount >= 2;
    void bsStep(String step) {
      try {
        bsFile.writeAsStringSync('booting:${crashCount + 1}:$step');
      } catch (_) {}
    }

    if (bootUltraMode) {
      // v1764：极简模式=最小存活路径——跳过一切数据/书单/日志回填，只带
      // 死机步骤+日志尾部4KB进纯文本排障屏（连主界面都不build）
      try {
        final lf = File('${storage.baseDirPath}/api_log.txt');
        final raf = await lf.open(mode: FileMode.read);
        final len = await raf.length();
        await raf.setPosition(len > 4096 ? len - 4096 : 0);
        final chunk = await raf.read(len > 4096 ? 4096 : len);
        await raf.close();
        final tailText = utf8.decode(chunk, allowMalformed: true);
        bootReport = '极简排障模式：连续崩溃$crashCount次，上次死在步骤=[$diedStep]'
            '\n本模式跳过全部数据加载（书单/数据/设置/云同步/日志回填），只显示本屏。'
            '\n若本屏能进=凶手在数据加载链或主界面构建；本屏也崩=Dart之前层面（需数据线抓日志）。'
            '\n\n--- 死机前日志尾部（4KB）---\n$tailText';
      } catch (e) {
        bootReport = '极简排障模式：连续崩溃$crashCount次，上次死在步骤=[$diedStep]'
            '\n（日志尾部读取失败：$e）';
      }
      try {
        bsFile.writeAsStringSync('booting:$crashCount:ultra-screen');
      } catch (_) {}
      return;
    }
    currentBook = storage.currentBook;
    await _loadBookLastOpened();
    if (currentBook.isNotEmpty) _touchBookLastOpened(currentBook);
    bsStep('booklist');
    await loadBookList();
    if (bootSafeMode) {
      // 安全/极简模式不落回上次页（TA推断：崩溃页=上次停留的续写页=死循环）
      try {
        final prefs = await SharedPreferences.getInstance();
        await prefs.setInt('last_tab', 0);
      } catch (_) {}
    }
    bsStep('loadAllData');
    await loadAllData();
    bsStep('loadSettings');
    await loadSettings();
    bsStep('cloudSync');
    await cloudSync.init();
    bsStep('styleProfiles');
    loadStyleProfiles(); // v944：全局风格档案（跨书，聊天迭代+创作/改编选用）
    _setupApiCallbacks();
    bsStep('logPersistence');
    await initLogPersistence(); // v1475：日志落盘初始化+死机前日志回填
    try {
      bsFile.writeAsStringSync('ok');
    } catch (_) {}
    if (bootSafeMode) {
      apiLog('🛟 安全模式启动完成（上次死在步骤=[$diedStep]）——章节已跳过重载入；'
          '终端回填的死机前日志可定位真凶，排障后正常重启即恢复');
    }
  }

  /// v1475：日志文件初始化——启动时读回api_log.txt尾部200条（死机前日志不丢）
  /// v1763：根治启动OOM嫌疑——api_log.txt只增不减（数月累积可达上百MB），
  /// 全量readAsString=每次启动内存spike，超限即进程被杀（v1758-v1762安全/极简
  /// 模式全灭实证：每种模式都死在读日志这一步）。改RandomAccessFile只读尾部
  /// 256KB并把文件截尾重写——任何体积都是恒定内存
  Future<void> initLogPersistence() async {
    try {
      final f = File('${storage.baseDirPath}/api_log.txt');
      _logFile = f;
      if (await f.exists()) {
        final raf = await f.open(mode: FileMode.append);
        final len = await raf.length();
        const tailBytes = 256 * 1024;
        await raf.setPosition(len > tailBytes ? len - tailBytes : 0);
        final chunk = await raf.read(len > tailBytes ? tailBytes : len);
        await raf.close();
        var text = utf8.decode(chunk, allowMalformed: true);
        // 尾读起点可能切断一行——丢弃首个不完整行
        final firstNl = text.indexOf('\n');
        if (len > tailBytes && firstNl >= 0) text = text.substring(firstNl + 1);
        final lines =
            text.split('\n').where((l) => l.trim().isNotEmpty).toList();
        if (lines.length > 200) lines.removeRange(0, lines.length - 200);
        apiLogs.addAll(lines);
        apiLogScopes.addAll(List.filled(lines.length, TaskScope.system)); // 回填日志无来源=全局可见
        // 文件截尾重写——防继续膨胀
        try {
          await f.writeAsString(lines.join('\n') + '\n');
        } catch (_) {}
      }
    } catch (_) {}
  }

  // ===== v944：个人风格档案（全局多"作家"——聊天页迭代，创作/改编页选用）=====
  // 存全局根 styles.json（不带bookPath——个人风格跨书复用）；JSON壳+markdown
  // 内容体；AI不直接写文件——聊天页协议块由upsertStyleProfile代码落盘
  List<Map<String, String>> styleProfiles = []; // {name, content, updatedAt}
  String selectedWriterStyle = ''; // 创作页/改编页选中的作家名（''=不启用）

  void loadStyleProfiles() {
    final j = storage.readFile('styles.json');
    if (j != null && j.isNotEmpty) {
      try {
        final list = (jsonDecode(j) as List)
            .map((e) => Map<String, String>.from(e as Map))
            .toList();
        styleProfiles
          ..clear()
          ..addAll(list);
      } catch (_) {}
    }
  }

  void saveStyleProfiles() {
    storage.writeFile('styles.json', jsonEncode(styleProfiles));
    notifyListeners();
  }

  /// 聊天页协议落盘：同名更新（AI增量条目追加到content尾部）/新建
  bool upsertStyleProfile(String name, String content) {
    final n = name.trim();
    final c = content.trim();
    if (n.isEmpty || c.isEmpty) return false;
    final ts =
        DateTime.now().toIso8601String().substring(0, 16).replaceAll('T', ' ');
    final i = styleProfiles.indexWhere((s) => s['name'] == n);
    if (i >= 0) {
      styleProfiles[i]['content'] =
          '${styleProfiles[i]['content']!.trimRight()}\n\n$c';
      styleProfiles[i]['updatedAt'] = ts;
    } else {
      styleProfiles.add({'name': n, 'content': c, 'updatedAt': ts});
    }
    saveStyleProfiles();
    return true;
  }

  /// v1197：覆盖写入风格档案（聊天工具update_style mode=overwrite）——
  /// 追加模式改不了旧内容，覆盖=以content全文替换
  bool overwriteStyleProfile(String name, String content) {
    if (name.isEmpty || content.isEmpty) return false;
    final ts =
        DateTime.now().toIso8601String().substring(0, 16).replaceAll('T', ' ');
    final i = styleProfiles.indexWhere((s) => s['name'] == name);
    if (i >= 0) {
      styleProfiles[i]['content'] = content;
      styleProfiles[i]['updatedAt'] = ts;
    } else {
      styleProfiles.add({'name': name, 'content': content, 'updatedAt': ts});
    }
    saveStyleProfiles();
    return true;
  }

  void deleteStyleProfile(String name) {
    styleProfiles.removeWhere((s) => s['name'] == name);
    if (selectedWriterStyle == name) selectedWriterStyle = '';
    saveStyleProfiles();
  }

  /// 选中作家档案的markdown全文（供prompt注入；未选/不存在返回空串）
  String get writerStylePrompt {
    if (selectedWriterStyle.isEmpty) return '';
    final s = styleProfiles
        .firstWhere((e) => e['name'] == selectedWriterStyle,
            orElse: () => {})
        ;
    return s['content'] ?? '';
  }

  /// v952：作家风格卡块（页面级拼进各创作sys——创作/续写/改编框架/分镜填充/
  /// 二创；未选作家仅注入底座。维度行硬约束优先于风格卡）
  /// v1196：鸿沟理论底座——用户2026-10-10定稿，作为各作家档案的共同基础。
  /// 大模型训练目标="满足预期"恰是流水账根源；底座常驻（代码层一处维护，
  /// 换作家档案不丢，AI风格沉淀<style-note>也不会重复抄录理论）
  String get writerStyleBlock {
    final s = writerStylePrompt;
    final style = s.isEmpty
        ? ''
        : '\n## 🎭 作家风格卡（当前作家：$selectedWriterStyle）\n'
            '以下是这位作家的风格记忆（文风/句式/trick偏好/讲法习惯），写作时参照执行：\n'
            '$s\n'
            '（注：世界书条目的分镜维度行是硬约束，风格卡与之冲突时维度优先）\n';
    return storyGapFoundation + style;
  }

  /// v952：剥离AI输出尾部的搭便车风格沉淀块——返回(正文, 心得或空)。
  /// 心得非空且已选作家→追加进该档案（静默零成本收集）
  (String, String) stripStyleNote(String text) {
    final m =
        RegExp(r'<style-note>([\s\S]*?)</style-note>').firstMatch(text);
    if (m == null) return (text, '');
    final note = m.group(1)!.trim();
    final body = text.replaceFirst(m.group(0)!, '').trimRight();
    return (body, note);
  }

  /// v952：搭便车心得落档（选中作家时追加一条记忆条目）
  void depositStyleNote(String note) {
    final n = note.trim();
    if (n.isEmpty || selectedWriterStyle.isEmpty) return;
    final ts = DateTime.now();
    final stamp =
        '${ts.month}/${ts.day} ${ts.hour.toString().padLeft(2, '0')}:${ts.minute.toString().padLeft(2, '0')}';
    upsertStyleProfile(selectedWriterStyle, '- [$stamp] $n');
    apiLog('🎭 风格沉淀→「$selectedWriterStyle」+1条：$n');
  }

  /// 全局单例引用（页面_addLog不经过build也能写全局日志）
  static AppState instance = AppState();

  /// 公开日志入口：页面级日志（_addLog）也汇入全局终端，实现信息出口合一
  void apiLog(String msg) {
    final ts = DateTime.now();
    final tsStr =
        '${ts.hour.toString().padLeft(2, '0')}:'
        '${ts.minute.toString().padLeft(2, '0')}:'
        '${ts.second.toString().padLeft(2, '0')}.'
        '${ts.millisecond.toString().padLeft(3, '0').substring(0, 2)}';
    final line = '[$tsStr] $msg';
    apiLogs.add(line);
    apiLogScopes.add(TaskScope.current); // v1732：日志来源=任务所在页
    if (apiLogs.length > 200) { apiLogs.removeAt(0); apiLogScopes.removeAt(0); }
    // v1476：不再notifyListeners（去抖也废除）——v1475实证去抖只是把全页
    // rebuild推迟100ms，四格开全屏的第一帧窗口期照样引爆卡死。终端组件
    // 监听logRevision独立刷新，聊天页从此不被日志牵动。
    logRevision.value++;
    // v1475刀②：异步落盘append——死机后日志不丢（启动回填见initLogPersistence）
    // v1482：写盘失败不再静默——失败一次就在终端标记（日志丢失=排查盲区）
    _logFile
        ?.writeAsString('$line\n', mode: FileMode.append)
        .catchError((e) {
      if (!_logWriteFailed) {
        _logWriteFailed = true;
        apiLogs.add('⚠️⚠️ 日志写盘失败: $e');
        apiLogScopes.add(TaskScope.system); // v1732：同步长度
      }
    });
  }

  /// v1581：擎天请求收尾自动查得的余额——有变动才落新记录（与v1536面板去重同规则），
  /// 同key掩码隔离，最多存5条；落盘后notifyListeners——页顶API胶囊余额即时刷新
  void _recordQingtianBalanceAuto(String apiKey, double remaining) {
    try {
      final masked = apiKey.length <= 8
          ? '•' * apiKey.length
          : '${apiKey.substring(0, 4)}••••${apiKey.substring(apiKey.length - 4)}';
      final now = DateTime.now();
      final t =
          '${now.month.toString().padLeft(2, '0')}-${now.day.toString().padLeft(2, '0')} '
          '${now.hour.toString().padLeft(2, '0')}:${now.minute.toString().padLeft(2, '0')}';
      dynamic raw = storage.readGlobalJson('qingtian_balance_history');
      var list = (raw is List)
          ? raw
                .whereType<Map>()
                .map((e) => Map<String, dynamic>.from(e))
                .toList()
          : <Map<String, dynamic>>[];
      // 换key：旧历史差额对比无意义→重置
      if (list.isNotEmpty && list.last['key'] != masked) list = [];
      final prev = list.isNotEmpty
          ? (list.last['v'] as num).toDouble()
          : null;
      if (prev == remaining) return; // 无变动：不落盘不刷新
      list.add({'v': remaining, 't': t, 'key': masked});
      while (list.length > 5) {
        list.removeAt(0);
      }
      storage.writeGlobalJson('qingtian_balance_history', list);
      notifyListeners(); // 页顶API胶囊（ApiModelButton）build时直读历史→立即显示新余额
    } catch (_) {}
  }

  void _setupApiCallbacks() {
    // v1581：擎天请求收尾自动查余额——变动才落盘（与面板手动查询同一份历史）
    api.onQingtianBalance = _recordQingtianBalanceAuto;
    api.onLog = (msg) {
      final ts = DateTime.now();
      final tsStr =
          '${ts.hour.toString().padLeft(2, '0')}:'
          '${ts.minute.toString().padLeft(2, '0')}:'
          '${ts.second.toString().padLeft(2, '0')}.'
          '${ts.millisecond.toString().padLeft(3, '0').substring(0, 2)}';
      apiLogs.add('[$tsStr] $msg');
      apiLogScopes.add(TaskScope.current);
      if (apiLogs.length > 200) { apiLogs.removeAt(0); apiLogScopes.removeAt(0); }
      logRevision.value++; // v1476：同apiLog——不再全局notify
    };
    api.onStartTimer = () {
      apiTimerRunning.value = true;
      apiTimerSeconds.value = 0;
      // 启动定时器每100ms更新（v203：只更新Notifier，不notifyListeners）
      _apiTimerStopwatch?.reset();
      _apiTimerStopwatch = Stopwatch()..start();
      _apiTimerTimer?.cancel();
      // v224：100ms→1秒（用户建议）——计时显示到0.1秒无意义，
      // 1秒刷新再降10倍开销；stopwatch保证精度不受影响
      _apiTimerTimer = Timer.periodic(const Duration(seconds: 1), (_) {
        if (apiTimerRunning.value && _apiTimerStopwatch != null) {
          apiTimerSeconds.value =
              _apiTimerStopwatch!.elapsedMilliseconds / 1000.0;
        }
      });
      notifyListeners(); // 开始事件（低频）保持全局刷新
    };
    // v224：用户主动终止广播——页面级批量循环（扫描/拆解/生成）监听此标志
    api.onUserAbort = (scope) {
      // v1732：只停本来源的页面循环（其他页任务不受影响）
      if (_userAbortedScopes.add(scope)) notifyListeners();
    };

    api.onStopTimer = () {
      apiTimerRunning.value = false;
      if (_apiTimerStopwatch != null) {
        apiTimerSeconds.value =
            _apiTimerStopwatch!.elapsedMilliseconds / 1000.0;
        _apiTimerStopwatch!.stop();
      }
      _apiTimerTimer?.cancel();
      notifyListeners(); // 结束事件（低频）保持全局刷新
    };
    api.onStartGen = (msg) {
      generationCount++;
      if (generationCount == 1) {
        generationMessage = msg;
        // 启动前台服务：息屏/后台保持CPU+WiFi（通知栏显示生成中）
        _genChannel.invokeMethod('startGen', {'msg': msg}).catchError((_) {});
        notifyListeners();
      }
    };
    api.onStopGen = () {
      if (generationCount > 0) generationCount--;
      if (generationCount == 0) {
        generationMessage = '';
        // 最后一个任务结束→停前台服务释放WakeLock/WiFiLock
        _genChannel.invokeMethod('stopGen').catchError((_) {});
        notifyListeners();
      }
    };
  }

  /// 清空API终端日志+计时归零（信息终端的"清理"按钮）
  void clearApiLogs() {
    terminalPinned = true; // 清屏但终端保持显示
    apiLogs.clear();
    apiLogScopes.clear();
    _logFile?.writeAsString('', mode: FileMode.write).catchError((_) {}); // v1475：落盘同步清
    apiTimerRunning.value = false;
    apiTimerSeconds.value = 0;
    _apiTimerTimer?.cancel();
    _apiTimerStopwatch?.stop();
    _apiTimerStopwatch?.reset();
    logRevision.value++; // v1476：清屏只刷终端，不再全局notify
  }

  /// 生成任务前台服务通道（Android原生）
  static const _genChannel = MethodChannel(
    'com.luckpala/novel_analyzer/gen_service',
  );

  Stopwatch? _apiTimerStopwatch;
  Timer? _apiTimerTimer;

  /// 加载书目列表
  Future<void> loadBookList() async {
    // 先从全局文件读取book_list
    final savedList = storage.readGlobal('book_list');
    if (savedList != null && savedList.isNotEmpty) {
      try {
        final list = jsonDecode(savedList) as List;
        bookList = list
            .map((e) => e.toString())
            .where((e) => e.isNotEmpty)
            .toList();
      } catch (e) {
        bookList = [];
      }
    } else {
      // 文件没有 → SharedPreferences兜底（覆盖安装/目录切换防丢）
      try {
        final prefs = await SharedPreferences.getInstance();
        final raw = prefs.getString('book_list');
        if (raw != null && raw.isNotEmpty) {
          final list = jsonDecode(raw) as List;
          bookList = list
              .map((e) => e.toString())
              .where((e) => e.isNotEmpty)
              .toList();
        }
      } catch (_) {}
      if (bookList.isEmpty) {
        // 没有book_list文件，从目录扫描
        bookList = storage.listBooks();
      }
      if (bookList.isNotEmpty) {
        // 保存扫描结果到全局文件+prefs
        _persistBookList();
        _syncBookListPrefs();
      }
    }

    // 检查目录中有但book_list中没有的书目（可能是其他版本创建的）
    final dirBooks = storage.listBooks();
    var dirAdded = false;
    for (final b in dirBooks) {
      if (b.isNotEmpty && !bookList.contains(b)) {
        bookList.add(b);
        dirAdded = true;
      }
    }
    if (dirAdded) {
      _persistBookList();
      _syncBookListPrefs();
    }

    if (bookList.isEmpty && currentBook.isEmpty) {
      await createBook('默认');
    }
    // 一致性保护：currentBook存在但不在列表（book_list写入失败/时序）→目录补录+持久化
    if (currentBook.isNotEmpty && !bookList.contains(currentBook)) {
      final dirs = storage.listBooks();
      if (dirs.contains(currentBook) ||
          storage.readGlobal('book_list') == null) {
        bookList.add(currentBook);
        _persistBookList();
        _syncBookListPrefs();
      }
    }
    notifyListeners();
  }

  /// 书目列表双写SharedPreferences（覆盖安装防丢）
  Future<void> _syncBookListPrefs() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('book_list', jsonEncode(bookList));
    } catch (_) {}
  }

  /// 创建新书
  /// v222：book_list持久化加固——writeGlobal失败（HTML版遗留文件的
  /// 属主权限拒绝）时，删旧文件重建（新文件归自己，后续可写），再不行写prefs
  void _persistBookList() {
    final json = jsonEncode(bookList);
    final ok = storage.writeGlobal('book_list', json);
    if (!ok) {
      // 属主权限拒绝：删除旧文件（可能失败）→强制重建
      storage.deleteFile('global/book_list.txt');
      storage.writeGlobal('book_list', json);
    }
    _syncBookListPrefs(); // prefs永远双写（最终兜底）
  }

  Future<bool> createBook(String name) async {
    name = name.trim();
    if (name.isEmpty) return false;
    if (bookList.contains(name)) return false;
    storage.createBook(name);
    // v222：目录校验降级为警告——v221的硬拦截误伤正常建书（Android公共目录
    // listSync对新目录有延迟，校验误判"创建失败"→不登记→"建了书列表却没有"
    // 用户实测踩中）。现在：重试一次仍不见→照常登记但终端警告（宁可幽灵可删，
    // 不可吞书）
    if (!storage.listBooks().contains(name)) {
      storage.createBook(name);
      if (!storage.listBooks().contains(name)) {
        debugPrint('[Book] 目录暂未见于列表（可能延迟或特殊字符被拒）：$name——已登记，若数据异常请在终端查看警告');
      }
    }
    if (!bookList.contains(name)) bookList.add(name);
    // 保存book_list到全局文件+prefs双写（任一成功即可，loadBookList有兜底）
    _persistBookList();
    _syncBookListPrefs();
    // 任务运行中：书目创建+登记，但不切换（防止生成数据写进新书）
    if (generationCount > 0 || apiTimerRunning.value) {
      notifyListeners();
      return true;
    }
    await selectBook(name);
    return true;
  }

  /// 切换书目
  /// v783：生成状态强制复位（泄漏自愈）——计数/计时器/前台服务全归零
  void forceResetGenerationState() {
    generationCount = 0;
    generationMessage = '';
    apiTimerRunning.value = false;
    _apiTimerTimer?.cancel();
    _genChannel.invokeMethod('stopGen').catchError((_) {});
    notifyListeners();
  }

  // ===== v1199：书目最近打开时间（书目面板排序用）=====
  Future<void> _loadBookLastOpened() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString('book_last_opened');
      if (raw != null && raw.isNotEmpty) {
        final m = jsonDecode(raw) as Map;
        bookLastOpened = m.map(
          (k, v) => MapEntry(k as String, (v as num).toInt()),
        );
      }
    } catch (_) {}
  }

  Future<void> _touchBookLastOpened(String book) async {
    bookLastOpened[book] = DateTime.now().millisecondsSinceEpoch;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('book_last_opened', jsonEncode(bookLastOpened));
    } catch (_) {}
  }

  /// 切换书目（有生成任务时禁止——防扫描/生成循环把数据写进新书，v162跨书污染根因）
  Future<bool> selectBook(String name) async {
    // v222：切书时目录真实性校验+模糊找回（book_list里的脏名→真实目录名）
    var target = name;
    if (!bookList.contains(target)) {
      String strip(String n) => n
          .replaceAll(' ', '')
          .replaceAll('\u3000', '')
          .replaceAll(RegExp(r'[!！:：?？*]'), '');
      final norm = strip(target);
      final match = bookList.where((b) => strip(b) == norm).toList();
      if (match.isEmpty) return false;
      target = match.first;
    }
    name = target;
    // v775：切书被拒不再静默——日志说明原因（此前静默false=用户以为切换成功）
    // v783：泄漏自愈——计数/计时器>0但API实际空闲=中断残留（如进程异常），
    // 自动复位放行；API真忙才拒绝（防生成数据写进新书）
    if (generationCount > 0 && !api.isBusy) {
      apiLog('⚠️ 检测到生成计数泄漏（$generationCount）且API实际空闲——自动复位后切书');
      forceResetGenerationState();
    }
    if (apiTimerRunning.value && !api.isBusy) {
      apiLog('⚠️ API计时器残留且实际空闲——自动归零后切书');
      forceResetGenerationState();
    }
    if (generationCount > 0) {
      apiLog('⚠️ 切换书目被拒：仍有生成任务在跑（计数$generationCount）——先终止或等完成');
      return false;
    }
    if (apiTimerRunning.value) {
      apiLog('⚠️ 切换书目被拒：API计时器未归零——重启可复位');
      return false;
    }
    currentBook = name;
    _touchBookLastOpened(name); // v1199：记最近打开时间（不await，不拖慢切书）
    await storage.setBook(name);
    await loadAllData();
    notifyListeners();
    return true;
  }

  /// v1784：复制书目并重命名——整目录拷贝后以新书名登记（原书保留，当前书不切换）。
  /// 返回false=拒绝（名称非法/已存在/源书有任务正在写入/拷贝失败）
  Future<bool> copyBook(String from, String newName) async {
    newName = newName.trim();
    if (from.isEmpty || newName.isEmpty || newName == from) return false;
    if (bookList.contains(newName)) return false;
    // 源书有任务在写=可能拷到半截文件，拒绝
    if (from == currentBook &&
        (generationCount > 0 || apiTimerRunning.value)) {
      return false;
    }
    final ok = await storage.copyBook(from, newName);
    if (!ok) return false;
    bookList.add(newName);
    _persistBookList();
    _syncBookListPrefs();
    _touchBookLastOpened(newName); // 不await，排到书目列表前面
    apiLog('📚 已复制书目「$from」→「$newName」（原书保留，未切换）');
    notifyListeners();
    return true;
  }

  /// 删除当前书目
  /// 删除书目（任意书可删；删的是当前书才切到剩余第一本）
  /// 返回false=拒绝（当前书有任务运行中）
  Future<bool> deleteBook(String name) async {
    if (name.isEmpty || !bookList.contains(name)) return false;
    if (name == currentBook &&
        (generationCount > 0 || apiTimerRunning.value)) {
      return false;
    }
    storage.deleteBook(name);
    bookList.remove(name);
    _persistBookList();
    _syncBookListPrefs();
    // v1899：先notify刷列表再走后续——删当前书时selectBook要加载数秒，
    // notify押到最后=弹窗列表迟迟不变（TA 09:18：确认后没变化重开才变）
    notifyListeners();
    if (name == currentBook) {
      if (bookList.isNotEmpty) {
        await selectBook(bookList.first);
      } else {
        currentBook = '';
        await storage.setBook('');
        chapters = [];
        arcScan = null;
        arcScenes = {};
        arcAnalyses = {};
        stateLedger = [];
        foreshadowLedger = []; // v1245：独立伏笔账本同步清
        worldBook = null;
        writings = {};
      }
    }
    notifyListeners();
    return true;
  }

  /// v221：截断的chapters.json修复——栈式补全闭合括号后逐章提取
  /// （大文件写入中断的尾巴是残缺的，完整前缀部分按"]"截断点丢弃最后半个对象）
  List<Chapter> _repairChaptersJson(String raw) {
    try {
      var s = raw.trim();
      // 栈式补闭合：追踪{}[]深度与字符串状态
      var inStr = false;
      var escape = false;
      final stack = <String>[];
      for (var i = 0; i < s.length; i++) {
        final c = s[i];
        if (escape) {
          escape = false;
          continue;
        }
        if (c == '\\') {
          if (inStr) escape = true;
          continue;
        }
        if (c == '"') {
          inStr = !inStr;
          continue;
        }
        if (inStr) continue;
        if (c == '{' || c == '[') {
          stack.add(c);
        } else if (c == '}' || c == ']') {
          if (stack.isNotEmpty) stack.removeLast();
        }
      }
      // 回退到字符串外（截断点在字符串中间时丢掉尾巴）
      if (inStr) {
        final lastQuote = s.lastIndexOf('"');
        if (lastQuote > 0) s = s.substring(0, lastQuote);
      }
      // 找最后一个完整的顶层对象边界（数组内最后一个}后补]）
      final lastObjEnd = s.lastIndexOf('}');
      if (lastObjEnd < 0) return [];
      s = s.substring(0, lastObjEnd + 1);
      // 按栈逆序闭合
      var inStr2 = false;
      var escape2 = false;
      final stack2 = <String>[];
      for (var i = 0; i < s.length; i++) {
        final c = s[i];
        if (escape2) {
          escape2 = false;
          continue;
        }
        if (c == '\\') {
          if (inStr2) escape2 = true;
          continue;
        }
        if (c == '"') {
          inStr2 = !inStr2;
          continue;
        }
        if (inStr2) continue;
        if (c == '{' || c == '[') {
          stack2.add(c);
        } else if (c == '}' || c == ']') {
          if (stack2.isNotEmpty) stack2.removeLast();
        }
      }
      final closer = {'{': '}', '[': ']'};
      final sb = StringBuffer(s);
      for (var i = stack2.length - 1; i >= 0; i--) {
        sb.write(closer[stack2[i]]);
      }
      final fixed = sb.toString();
      final list = jsonDecode(fixed) as List;
      return list
          .map((e) => Chapter.fromJson(e as Map<String, dynamic>))
          .toList();
    } catch (_) {
      return [];
    }
  }

  /// 加载当前书目的所有数据
  Future<void> loadAllData() async {
    if (currentBook.isEmpty) return;
    final p = storage.bookPath;
    // v222诊断：切书加载全链路日志（真机定位"切换后0章"）
    debugPrint('[Load] currentBook="$currentBook" bookPath="$p" baseDir=${storage.basePath}');

    if (bootSafeMode) {
      // v1759：安全模式——跳过章节Isolate解析（大头内存/CPU），其余账本照常（都很小）
      apiLog('🛟 安全模式：章节解析已跳过（$currentBook）——扫描/阅读等功能等正常重启后恢复');
      chapters = [];
    } else {
    // 加载章节（v221：解析失败不再静默清空——大文件写入中断产生截断JSON时，
    // 按栈式修复救回完整前缀部分并报警。用户案例：chapters.json 9MB切书后
    // "消失"但弧线还在=解析失败被chapters=[]吞掉）
    // v1473：章节读+解析整体进Isolate——3.2MB文件同步读+jsonDecode主线程跑数秒
    // =启动/切书ANR真凶（02:40实证"章节文件3232KB解析中"后无响应）
    final absChaptersPath = '${storage.baseDirPath}/${p}chapters.json';
    apiLog('[$currentBook] 章节文件解析中（Isolate后台）...');
    try {
      final list = await compute(_parseChaptersIsolate, absChaptersPath);
      chapters = list
          .map((e) => Chapter.fromJson(e as Map<String, dynamic>))
          .toList();
      apiLog('[$currentBook] 章节解析完成：${chapters.length}章');
    } catch (e) {
      debugPrint('Load chapters error: $e');
      // v221：截断修复（低频损坏路径暂留主线程）
      final chaptersJson = storage.readFile('${p}chapters.json');
      chapters =
          chaptersJson == null ? [] : _repairChaptersJson(chaptersJson);
      if (chapters.isEmpty) {
        apiLog('❌ 章节数据损坏无法读取——文件可能写入时被中断。备份在磁盘未删除，可尝试重新上传');
      } else {
        apiLog('⚠️ 章节数据部分损坏，已修复救回${chapters.length}章——建议重新上传完整txt以补全');
        saveChapters();
      }
    }
    } // v1759安全模式else收尾

    // v455：加载全局场景流——必须无条件（此前误放arc_scan.json块内，
    // 没扫过旧弧线的书永不加载=重启场景流清空大bug）
    loadGlobalScenes();

    // 加载弧线扫描
    final scanJson = storage.readFile('${p}arc_scan.json');
    if (scanJson != null && scanJson.isNotEmpty) {
      try {
      arcScan = ArcScan.fromJson(
          jsonDecode(scanJson) as Map<String, dynamic>,
        );
      } catch (e) {
        debugPrint('Load arcScan error: $e');
        arcScan = null;
      }
    } else {
      arcScan = null;
    }

    // 加载场景划分
    final scenesJson = storage.readFile('${p}arc_scenes.json');
    if (scenesJson != null && scenesJson.isNotEmpty) {
      try {
        final map = jsonDecode(scenesJson) as Map<String, dynamic>;
        arcScenes = map.map(
          (k, v) => MapEntry(
            k,
            (v as List)
                .map((e) => Scene.fromJson(e as Map<String, dynamic>))
                .toList(),
          ),
        );
      } catch (e) {
        arcScenes = {};
      }
    } else {
      arcScenes = {};
    }

    // 加载弧线分析
    final analysesJson = storage.readFile('${p}arc_analyses.json');
    if (analysesJson != null && analysesJson.isNotEmpty) {
      try {
        final map = jsonDecode(analysesJson) as Map<String, dynamic>;
        arcAnalyses = map.map(
          (k, v) =>
              MapEntry(k, ArcAnalysis.fromJson(v as Map<String, dynamic>)),
        );
      } catch (e) {
        arcAnalyses = {};
      }
    } else {
      arcAnalyses = {};
    }

    // v1209：弧线分析换代——旧模板（v1205状态账格式）存量一次性清空
    // （用户2026-10-18定稿：arc_choreo=弧线目的，scene_choreos=逐场景目的/水文）。
    // 书级标记文件防重复清；场景交手回合Scene.choreo保留不动（v1218改名）
    final choreoWipeFlag = '${p}choreo_wiped_v1209.txt';
    if (storage.readFile(choreoWipeFlag) == null) {
      var wiped = 0;
      if (arcScan != null) {
        for (final a in arcScan!.arcs) {
          if (a.arcChoreo.isNotEmpty) {
            a.arcChoreo = '';
            wiped++;
          }
        }
      }
      for (final an in arcAnalyses.values) {
        an.metadata?.remove('arc_choreo');
        an.metadata?.remove('scene_choreos');
      }
      if (wiped > 0) saveArcScan();
      if (arcAnalyses.isNotEmpty) saveArcAnalyses();
      storage.writeFile(choreoWipeFlag, 'v1205');
      if (wiped > 0) {
        apiLog('↻ v1205编排换代：已清空旧版弧线目的存量（v1218统一叫"目的"）（$wiped条弧线+分析metadata）——重新跑弧线目的分析即按新模板生成');
      }
    }

    // v1676：存量弧线概述补主题行——AI长输出漂移丢【弧线主题】首行（用户实测
    // 弧线1/2六维演进在但缺首行），加载时用arc.title（功能名主题）幂等补齐；
    // v1805改标签为【弧线命题】（存量【弧线主题】放行防重复补行）
    if (arcScan != null && arcAnalyses.isNotEmpty) {
      var patched = 0;
      for (final a in arcScan!.arcs) {
        final d = arcAnalyses[a.number.toString()]
            ?.metadata?['arc_summary_detailed']
            ?.toString();
        final t = d?.trimLeft() ?? '';
        if (t.isNotEmpty &&
            !t.startsWith('【弧线命题】') &&
            !t.startsWith('【弧线主题】')) {
          arcAnalyses[a.number.toString()]!.metadata![
                  'arc_summary_detailed'] =
              '【弧线命题】${a.title}\n$t';
          patched++;
        }
      }
      if (patched > 0) {
        saveArcAnalyses();
        apiLog('↻ v1676：$patched条弧线概述已补【弧线命题】首行（用弧线标题兜底）');
      }
    }

    // v1718：存量概述去场景编号形态（v1708按场景换行+（场景N）行首标注已废——TA 01:18
    // 读起来不连贯）：幂等剥行首编号标并把断行接回连贯段落（内容不改，重跑零件才是新形态）
    if (arcScan != null && arcAnalyses.isNotEmpty) {
      var stripped = 0;
      final tag = RegExp(r'^[（(]场景\d+(?:-\d+)?[）)]\s*');
      for (final a in arcScan!.arcs) {
        final m = arcAnalyses[a.number.toString()]?.metadata;
        if (m == null) continue;
        for (final k in ['arc_summary_detailed', 'arc_summary']) {
          final t = m[k]?.toString();
          if (t == null || !tag.hasMatch(t)) continue;
          final lines = t.split('\n');
          final out = <String>[];
          for (final l in lines) {
            final r = l.replaceFirst(tag, '');
            if (r.isEmpty) continue;
            if (out.isNotEmpty && !out.last.startsWith('【') && !r.startsWith('【')) {
              out[out.length - 1] = out.last + r;
            } else {
              out.add(r);
            }
          }
          m[k] = out.join('\n');
          stripped++;
        }
      }
      if (stripped > 0) {
        saveArcAnalyses();
        apiLog('↻ v1718：$stripped处概述已剥场景编号标接回连贯段（重跑零件即得300-400字新形态）');
      }
    }

    // v1154：世界状态账本
    final ledgerJson = storage.readFile('${p}state_ledger.json');
    if (ledgerJson != null && ledgerJson.isNotEmpty) {
      try {
        final list = jsonDecode(ledgerJson) as List;
        stateLedger = list
            .whereType<Map>()
            .map((e) => e.map((k, v) => MapEntry(k.toString(), v)))
            .toList();
      } catch (e) {
        stateLedger = [];
      }
    } else {
      stateLedger = [];
    }

    // v1245：独立伏笔账本（条目：id/content/plantedAt/plantedArc/status/payoff）
    final foreJson = storage.readFile('${p}foreshadow_ledger.json');
    if (foreJson != null && foreJson.isNotEmpty) {
      try {
        final list = jsonDecode(foreJson) as List;
        foreshadowLedger = list
            .whereType<Map>()
            .map((e) => e.map((k, v) => MapEntry(k.toString(), v)))
            .toList();
      } catch (e) {
        foreshadowLedger = [];
      }
    } else {
      foreshadowLedger = [];
    }

    // v916：场景数据单一事实源——重绑analysis.scenes为globalScenes子列表
    // **引用**（按弧线sceneFrom/To切片）。重载后fromJson会产生独立实例=
    // 场景页/弧线页/分镜页三份数据脱钩（v893/v898/v915三次撞墙），重绑后
    // 运行期所有容器指向同一Scene实例：任何页面修改，所有页面即时一致
    if (arcScan != null && globalScenes.isNotEmpty) {
      var shotsMigrated = false;
      for (final an in arcAnalyses.values) {
        final arc = arcScan!.arcs.firstWhere(
          (a) => a.number == an.arcNumber,
          orElse: () => Arc(number: an.arcNumber, title: '', chapterRange: ''),
        );
        if (arc.sceneFrom >= 1 &&
            arc.sceneTo >= arc.sceneFrom &&
            globalScenes.length >= arc.sceneTo) {
          final slice = globalScenes.sublist(arc.sceneFrom - 1, arc.sceneTo);
          // v997：分镜迁移——一步拆解的shots只写进了arcAnalyses实例，重绑用
          // globalScenes切片覆盖=分镜全丢（升级后"分镜数据没了"的根因）。
          // 迁移：an（arc_analyses.json）是分镜权威源——非空即覆盖切片。
          // v1318修复：原逻辑只救"切片空an有"，防不住反向——global_scenes.json
          // 里残留旧副本shots（非空）时盖回新拆解（v1317重启后新7条变旧32条实证）
          for (var i = 0; i < slice.length && i < an.scenes.length; i++) {
            if (an.scenes[i].shots.isNotEmpty) {
              if (!identical(slice[i].shots, an.scenes[i].shots)) {
                slice[i].shots = an.scenes[i].shots;
                shotsMigrated = true;
              }
            }
          }
          an.scenes = slice;
        }
      }
      if (shotsMigrated) saveGlobalScenes();
      // arcScenes容器同样重绑（批量拆解等历史消费点）
      arcScenes.updateAll((k, v) {
        final arc = arcScan!.arcs.firstWhere(
          (a) => a.number.toString() == k,
          orElse: () => Arc(number: -1, title: '', chapterRange: ''),
        );
        if (arc.sceneFrom >= 1 &&
            arc.sceneTo >= arc.sceneFrom &&
            globalScenes.length >= arc.sceneTo) {
          final slice = globalScenes.sublist(arc.sceneFrom - 1, arc.sceneTo);
          // v1318：v（arc_scenes.json）同样是拆解直写的持久化值——非空即覆盖
          // 切片，防global_scenes旧副本盖回（与上方an优先同源修复）
          for (var i = 0; i < slice.length && i < v.length; i++) {
            if (v[i].shots.isNotEmpty) {
              slice[i].shots = v[i].shots;
            }
          }
          return slice;
        }
        return v;
      });
    }

    // v201方案A：场景划分的优质概述自动回写弧线页（幂等，只覆盖不清除）
    final synced = syncArcSummariesFromAnalyses();
    if (synced > 0) saveArcScan();

    // v833：聊天会话随书加载
    // v1763：chat_sessions.json巨文件保险——安全模式跳过（v1766：跳过=禁止写盘）
    // （聊天记录可长可大，jsonDecode全量=启动内存spike嫌疑之二；v1766大文件改Isolate解析）
    if (bootSafeMode) {
      apiLog('🛟 安全模式：聊天会话记录跳过加载（本轮聊天不落盘防覆盖旧记录，正常重启后恢复）');
      chatSessions = [];
      chatHoldUnloaded = true; // v1766：未加载=禁止saveChatSessions写盘
    } else {
      try {
        final csFile = File('${storage.baseDirPath}/${storage.bookPath}chat_sessions.json');
        final csLen = await csFile.length();
        if (csLen > 3 * 1024 * 1024) {
          // v1766：原跳过加载=聊天页空白且一存就覆盖旧文件（TA 14:50云包
          // 100M+→80M嫌疑）——改Isolate后台解析：主线程不卡，记录照常用
          apiLog('⏳ 聊天记录较大（${(csLen / 1024 / 1024).toStringAsFixed(1)}MB>3MB）——后台线程解析，记录照常可用');
          await loadChatSessionsIsolated();
        } else {
          loadChatSessions();
        }
      } catch (_) {
        loadChatSessions();
      }
    }

    // v210自愈：两步拆解历史上不写analyzedArcNumbers（只有一步拆解写）——
    // 有分镜数据却没标记的弧线补标记，否则v209严格化后改编页看不到这些弧线
    for (final e in arcAnalyses.values) {
      if (e.scenes.any((sc) => sc.shots.isNotEmpty)) {
        if (!isArcAnalyzed(e.arcNumber)) markArcAnalyzed(e.arcNumber);
      }
    }

    // 加载世界书
    final wbJson = storage.readFile('${p}worldbook.json');
    if (wbJson != null && wbJson.isNotEmpty) {
      try {
        worldBook = WorldBook.fromJson(
          jsonDecode(wbJson) as Map<String, dynamic>,
        );
      } catch (e) {
        worldBook = null;
      }
      // v1868：存量修剪——改编账本快照只留最近2份（加载时清一次旧累积）
      trimAdaptLedger();
    } else {
      worldBook = null;
    }

    // 加载创作文档列表：优先writings.json（完整对象含分镜标记），fallback扫描txt（旧数据）
    writings = {};
    final wj = storage.readFile('${p}writings.json');
    var loadedFromJson = false;
    if (wj != null && wj.isNotEmpty) {
      try {
        final map = jsonDecode(wj);
        if (map is Map && map.isNotEmpty) {
          for (final e in map.entries) {
            try {
              final item = WritingItem.fromJson(
                e.value as Map<String, dynamic>,
              );
              writings[e.key] = item;
            } catch (_) {}
          }
          loadedFromJson = writings.isNotEmpty;
        }
      } catch (_) {}
    }
    // v1905：版本号自愈——txt文件名_vNN后缀是版本事实源。v1896起
    // writings.json走异步编码保存（治平板ANR），保存窗口内杀APP/保存失败
    // =json版本回滚，下次生成重编同号覆盖上一版txt（TA 08:04实证：json停
    // 在v44，gemini重生成又编v45覆盖deepseek的v45.txt）。此处扫目录取每键
    // 最大txt版本抬平json，保下次生成必定递增
    if (loadedFromJson) {
      try {
        for (final fname in storage.listFiles('${p}writings')) {
          final head = RegExp(r'^弧线(.+?)_场景(\d+)_').firstMatch(fname);
          if (head == null) continue;
          final vm = RegExp(r'_v(\d+)\.txt$').firstMatch(fname);
          final v = vm != null
              ? int.tryParse(vm.group(1)!) ?? 1
              : 1; // v1无后缀
          final key =
              '${head.group(1)}_${(int.tryParse(head.group(2)!) ?? 1) - 1}';
          final it = writings[key];
          if (it != null && v > it.version) it.version = v;
        }
      } catch (_) {}
    }
    if (!loadedFromJson) {
      final wFiles = storage.listFiles('${p}writings');
      for (final fname in wFiles) {
        if (fname.isEmpty || !fname.endsWith('.txt')) continue;
        final content = storage.readFile('${p}writings/$fname');
        if (content != null && content.isNotEmpty) {
          final key = fname.replaceAll('.txt', '');
          writings[key] = WritingItem(
            key: key,
            arcKey: '',
            sceneIdx: 0,
            content: content,
          );
        }
      }
    }

    // 加载创作提示词
    final wp = storage.readFile('${p}writing_prompt.txt');
    if (wp != null) writingPrompt = wp;
    // v469对齐：提示词预览开关+模型名备注开关（flag文件）
    writingPromptPreview =
        storage.readFile('${p}writing_prompt_preview.flag') == 'true';
    // v870：默认开——flag文件不存在（换机/清数据）时不再静默回退false
    writingModelNote =
        storage.readFile('${p}writing_model_note.flag') != 'false';
    nameReplaceEnabled =
        storage.readFile('${p}name_replace.flag') == 'true';
    // v313：模仿原文作者开关
    writingImitateAuthor =
        storage.readFile('${p}writing_imitate_author.flag') == 'true';
    // v952：选中作家风格持久化（全局styles.json里的档案名；''=不启用）
    selectedWriterStyle = storage.readFile('writer_style.selected') ?? '';
    // v1221：朱雀AI浓度检测Key（全局，独立于LLM提供商；腾讯EdgeOne Makers）
    zhuqueKey = storage.readFile('zhuque.key') ?? '';
    // v1637：屏捕提取Key持久化
    zhipuVisionKey = storage.readFile('zhipu_vision.key') ?? '';
    // v755：防抄袭检测开关（默认开——旧装无flag文件时保持开启）
    writingPlagiarismCheck =
        storage.readFile('${p}writing_plagiarism_check.flag') != 'false';
    // v758：分镜校验开关（默认开）
    writingPostCheck =
        storage.readFile('${p}writing_post_check.flag') != 'false';
    // v1933：去AI味开关（默认关）
    writingDeAi = storage.readFile('${p}writing_de_ai.flag') == 'true';
    // v545：自由创作开关
    writingFreeMode =
        storage.readFile('${p}writing_free_mode.flag') == 'true';
    writingFreeContinue =
        storage.readFile('${p}writing_free_continue.flag') == 'true'; // v792
    writingXuFree =
        storage.readFile('${p}writing_xu_free.flag') == 'true'; // v1063
    // v1242用户裁决：无首字换模型重试废除——开关及持久化删除
    writingLastSceneSample =
        storage.readFile('${p}writing_last_scene_sample.flag') == 'true'; // v1067
    // v592：精简分镜开关
    writingLeanShots =
        storage.readFile('${p}writing_lean_shots.flag') == 'true';
    // v642：逐镜批量步进（默认1=传统逐镜）
    writingShotStep = int.tryParse(
          storage.readFile('${p}writing_shot_step.flag') ?? '',
        ) ??
        1;
    // v266：逐镜生成开关（默认true：flag文件缺失=开）
    writingShotByShot =
        storage.readFile('${p}writing_shot_by_shot.flag') != 'false';
    scenePromptPreview =
        storage.readFile('${p}scene_prompt_preview.flag') == 'true';
    shotPromptPreview =
        storage.readFile('${p}shot_prompt_preview.flag') == 'true';
    scanPromptPreview =
        storage.readFile('${p}scan_prompt_preview.flag') == 'true';
    wbPromptPreview = storage.readFile('${p}wb_prompt_preview.flag') == 'true';
    // v1041：文言开关（默认true保持原行为，用户可关）
    promptWenyan =
        storage.readFile('${p}prompt_wenyan.flag') != 'false';
    // v1048：设计自审开关（v1817改默认关：flag缺失=关，显式'true'才开）
    choreoSelfReview =
        storage.readFile('${p}choreo_self_review.flag') == 'true';
    // v1136：帮想/草稿独立温度（默认关=用API温度；值默认1.8）
    // v1147：三tab温度组——scene组兼容旧choreo_*flag（旧值优先读，只做迁移源）
    arcTemp.load(storage, p, 'arc');
    shotTemp.load(storage, p, 'shot');
    sceneTemp.load(storage, p, 'scene');
    final legacyOn =
        storage.readFile('${p}choreo_temp_on.flag') == 'true';
    final legacySuggest = double.tryParse(
        storage.readFile('${p}choreo_temp.flag') ?? '');
    final legacyDraft = double.tryParse(
        storage.readFile('${p}choreo_draft_temp.flag') ?? '');
    if (legacyOn && !sceneTemp.on) {
      sceneTemp.on = true;
      if (legacySuggest != null) sceneTemp.suggest = legacySuggest;
      if (legacyDraft != null) sceneTemp.draft = legacyDraft;
      sceneTemp.save(storage, p, 'scene');
    }
    detectPromptPreview =
        storage.readFile('${p}detect_prompt_preview.flag') == 'true';
    chatPromptPreview =
        storage.readFile('${p}chat_prompt_preview.flag') == 'true';
    final wsp = storage.readFile('${p}writing_scene_prompts.json');
    if (wsp != null && wsp.isNotEmpty) {
      try {
        final map = jsonDecode(wsp) as Map<String, dynamic>;
        writingScenePrompts = map.map((k, v) => MapEntry(k, v.toString()));
      } catch (e) {}
    }
    final wa = storage.readFile('${p}writing_attachments.json');
    if (wa != null && wa.isNotEmpty) {
      try {
        writingAttachments = (jsonDecode(wa) as List)
            .cast<Map<String, dynamic>>();
      } catch (e) {}
    }
    loadSceneAttachments(); // v357：per-scene内容素材

    // 加载报告元数据
    final rm = storage.readFile('${p}report_meta.json');
    if (rm != null && rm.isNotEmpty) {
      try {
        reportMeta = jsonDecode(rm) as Map<String, dynamic>;
      } catch (e) {}
    }

    // 加载叙事线
    final nl = storage.readFile('${p}narrative_lines.json');
    if (nl != null && nl.isNotEmpty) {
      try {
        narrativeLines = (jsonDecode(nl) as List).cast<Map<String, dynamic>>();
      } catch (e) {}
    }

    notifyListeners();
  }

  /// 加载设置（全局配置）
  /// 优先读global/文件；文件缺失（如更新后目录检测变化）时从SharedPreferences恢复并回写文件
  Future<void> loadSettings() async {
    // 全局API配置（6个分页）: 文件 → prefs fallback
    final sections = <String, ApiConfig?>{
      'main': null,
      'writing': null,
      'detect': null,
      'wb': null,
      'scene': null,
      'arc': null,
      'analysis': null,
      'chat': null, // v833
    };
    final cfgMap = <String, ApiConfig>{
      'main': mainApi,
      'writing': writingApi,
      'detect': detectApi,
      'wb': wbApi,
      'scene': sceneApi,
      'arc': arcApi,
      'analysis': analysisApi,
      'chat': chatApi,
    };
    for (final section in sections.keys.toList()) {
      var cfg = _loadApiConfigFromFile('${section}_api', cfgMap[section]!);
      if (cfg == null) {
        // 文件没有 → 从SharedPreferences恢复（在线更新防丢）
        cfg = await _restoreApiFromPrefs(section);
        if (cfg != null) {
          storage.saveGlobalJson('${section}_api', cfg.toJson()); // 回写文件
        }
      }
      if (cfg != null) sections[section] = cfg;
    }
    mainApi = sections['main'] ?? mainApi;
    writingApi = sections['writing'] ?? writingApi;
    detectApi = sections['detect'] ?? detectApi;
    wbApi = sections['wb'] ?? wbApi;
    sceneApi = sections['scene'] ?? sceneApi;
    arcApi = sections['arc'] ?? arcApi;
    analysisApi = sections['analysis'] ?? analysisApi;
    chatApi = sections['chat'] ?? chatApi;

    // 预设（文件 → prefs fallback）
    final presetsJson = storage.readGlobalJson('saved_presets');
    if (presetsJson != null) {
      try {
        final list = presetsJson as List;
        presets = list
            .map((e) => Preset.fromJson(e as Map<String, dynamic>))
            .toList();
      } catch (e) {
        presets = [];
      }
    } else {
      // 文件没有 → 从SharedPreferences恢复预设
      try {
        final prefs = await SharedPreferences.getInstance();
        final raw = prefs.getString('api_cfg_presets');
        if (raw != null && raw.isNotEmpty) {
          final list = jsonDecode(raw) as List;
          presets = list
              .map((e) => Preset.fromJson(e as Map<String, dynamic>))
              .toList();
          // 回写文件
          storage.saveGlobalJson(
            'saved_presets',
            presets.map((e) => e.toJson()).toList(),
          );
        }
      } catch (e) {}
    }

    // 扫描步进
    final stepSizeStr = storage.readGlobal('scan_step_size');
    if (stepSizeStr != null && stepSizeStr.isNotEmpty) {
      scanStepSize = int.tryParse(stepSizeStr) ?? 4;
    }


    // 格式模式
    final fm = storage.readGlobal('main_format_mode');
    if (fm != null && fm.isNotEmpty) mainFormatMode = fm;

    // 篇幅标注
    final tl = storage.readGlobal('token_length');
    tokenLength = tl == '1';

    // 功能抽象标注（分镜第10维度：类型层功能描述，推演模式依赖）
    final fa = storage.readGlobal('func_abstract');
    funcAbstract = fa != '0'; // 默认必选：仅显式存过'0'的极旧存档才关

    // v1330：词面净化开关+词表（默认开；词表空=用内置默认表）
    final se = storage.readGlobal('sanitize_enabled');
    sanitizeEnabled = se != '0';
    nightMode = storage.readGlobal('night_mode_flag') == '1';
    // v1719：界面字体启动即应用（夜间模式同款链路）
    uiFont = storage.readGlobal('ui_font') ?? '';
    V469Style.setUiFontOverride(uiFont);
    final sp = storage.readGlobal('sanitize_pairs');
    if (sp != null) sanitizePairsText = sp;
    TextCleaner.updateFromText(
        sanitizePairsText.isEmpty ? TextCleaner.defaultPairsText : sanitizePairsText);

    // v1333：标点微空格扰动开关（默认开）
    final je = storage.readGlobal('jitter_enabled');
    jitterEnabled = je != '0';
    // v1334：虚构声明开关（默认开）
    final de = storage.readGlobal('disclaimer_enabled');
    disclaimerEnabled = de != '0';
    ApiService.disguiseEnabled = disclaimerEnabled; // v1340：同步全局伪装通道
    // v1338：聊天插图开关（默认开）
    final cig = storage.readGlobal('chat_image_gen');
    chatImageGen = cig != '0';
    // v1342：画图引擎+硅基key（默认硅基流动）
    final cie = storage.readGlobal('chat_image_engine');
    chatImageEngine = (cie == null || cie.isEmpty) ? 'silicon' : cie;
    final csk = storage.readGlobal('chat_silicon_key');
    if (csk != null) chatSiliconKey = csk;
    final cfk = storage.readGlobal('chat_cf_key');
    if (cfk != null) chatCfKey = cfk;
    final cfa = storage.readGlobal('chat_cf_account');
    final mjb = storage.readGlobal('chat_mj_base');
    if (mjb != null && mjb.isNotEmpty) chatMjBase = mjb;
    final mjpk = storage.readGlobal('chat_mjpro_key');
    if (mjpk != null) chatMjProKey = mjpk;
    final esa = storage.readGlobal('chat_engine_switch_at');
    if (esa != null) {
      chatEngineSwitchAt =
          DateTime.fromMillisecondsSinceEpoch(int.parse(esa));
    }
    if (cfa != null) chatCfAccount = cfa;

    // TTS配置
    final ttsEngine = storage.readGlobal('tts_engine');
    tts.engine = ttsEngine ?? 'silicon';
    final ttsKey = storage.readGlobal('silicon_tts_key');
    tts.siliconKey =
        ttsKey ?? 'sk-ucstyxvfruuyjfxrexssgfgihkadxhyfgfadbvpcbayfirfz';
    final ttsVoice = storage.readGlobal('silicon_voice');
    tts.siliconVoice = ttsVoice ?? 'alex';

    notifyListeners();
  }

  /// 保存API配置
  /// 双写：global/文件（备份/云同步用）+ SharedPreferences（覆盖安装不丢）
  Future<void> saveApiConfig(String section, ApiConfig config) async {
    storage.saveGlobalJson('${section}_api', config.toJson());
    // 双写SharedPreferences，防止在线更新后存储目录检测变化导致配置丢失
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('api_cfg_$section', jsonEncode(config.toJson()));
    } catch (e) {
      debugPrint('saveApiConfig prefs error: $e');
    }
    switch (section) {
      case 'main':
        mainApi = config;
        break;
      case 'writing':
        writingApi = config;
        break;
      case 'detect':
        detectApi = config;
        break;
      case 'wb':
        wbApi = config;
        break;
      case 'scene':
        sceneApi = config;
        break;
      case 'arc':
        arcApi = config;
        break;
      case 'analysis':
        analysisApi = config;
        break;
      case 'chat': // v835：补chat分支——漏掉导致聊天API设置不生效
        chatApi = config;
        break;
    }
    notifyListeners();
  }

  /// 从SharedPreferences恢复某section的API配置（文件丢失时用）
  Future<ApiConfig?> _restoreApiFromPrefs(String section) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString('api_cfg_$section');
      if (raw == null || raw.isEmpty) return null;
      return ApiConfig.fromJson(jsonDecode(raw) as Map<String, dynamic>);
    } catch (e) {
      return null;
    }
  }

  /// 从global/文件读API配置
  ApiConfig? _loadApiConfigFromFile(String key, ApiConfig fallback) {
    final json = storage.readGlobalJson(key);
    if (json == null) return null;
    try {
      return ApiConfig.fromJson(json);
    } catch (e) {
      return null;
    }
  }

  /// 保存预设（双写文件+prefs防丢）
  Future<void> savePresets() async {
    final jsonStr = jsonEncode(presets.map((e) => e.toJson()).toList());
    storage.saveGlobalJson(
      'saved_presets',
      presets.map((e) => e.toJson()).toList(),
    );
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('api_cfg_presets', jsonStr);
    } catch (e) {}
    notifyListeners();
  }

  // ===== 章节操作 =====

  /// 添加章节
  void addChapter(Chapter chapter) {
    chapters.add(chapter);
    chapters.sort((a, b) => a.number.compareTo(b.number));
    saveChapters();
    notifyListeners();
  }

  /// 批量添加章节（去重）
  void addChaptersBatch(List<Chapter> newChapters) {
    // 去重判据：number+title双匹配才跳过（同文件重复导入防护）
    // 仅number匹配不放行：不同txt各自从"第一章"编号，会被误杀成"已存在"→总数不增
    final existingKeys = chapters.map((e) => '${e.number}|${e.title}').toSet();
    final incoming = <Chapter>[];
    for (final ch in newChapters) {
      final key = '${ch.number}|${ch.title}';
      if (!existingKeys.contains(key)) {
        incoming.add(ch);
        existingKeys.add(key); // 批内去重
      }
    }
    chapters.addAll(incoming);
    chapters.sort((a, b) => a.number.compareTo(b.number));
    saveChapters();
    notifyListeners();
  }

  /// 删除章节
  void removeChapter(int index) {
    if (index < 0 || index >= chapters.length) return;
    chapters.removeAt(index);
    saveChapters();
    notifyListeners();
  }

  /// 保存章节（v221：落盘失败明示——书名特殊字符导致写盘静默失败时，
  /// 界面显示已加载但数据没落盘=切换/重启后消失的根因）
  void saveChapters() {
    final p = storage.bookPath;
    final ok = storage.writeFile(
      '${p}chapters.json',
      jsonEncode(chapters.map((e) => e.toJson()).toList()),
    );
    if (!ok) {
      debugPrint('[Save] chapters.json写入失败：$p');
      apiLog('❌ 章节保存失败（路径：$p）——书名含特殊字符（!：等）可能导致存储层拒绝写入，建议换不带特殊字符的书名重建');
    }
  }

  // ===== 弧线扫描操作 =====

  /// 保存弧线扫描结果
  /// bookGuard=任务开始时的书名：书已切走→写回原书目录（防扫描循环跨书污染）
  void saveArcScan({String? bookGuard}) {
    if (arcScan != null) {
      var p = storage.bookPath;
      if (bookGuard != null &&
          bookGuard.isNotEmpty &&
          currentBook != bookGuard) {
        p = 'books/$bookGuard/'; // 写回任务所属原书
      }
      storage.writeFile('${p}arc_scan.json', jsonEncode(arcScan!.toJson()));
    } else {
      // v1672：null分支此前静默跳过——内存清了但磁盘旧arc_scan.json原样保留，
      // 重启/装新版读回=旧弧线复活（重扫场景入口实测）。null=清空语义，落盘同步清
      storage.deleteFile('${storage.bookPath}arc_scan.json');
    }
  }

  // ===== v833：AI聊天会话（书级持久化chat_sessions.json，独立ApiService不被busy锁互斥） =====
  List<ChatSession> chatSessions = [];
  String chatActiveId = ''; // 当前会话id
  // v1766：聊天记录本轮未加载（安全模式/解析中）=saveChatSessions禁止写盘——
  // 否则内存空列表覆盖磁盘旧记录（TA 12-11云包100M+→80M嫌疑：今天多次
  // 崩溃重启进安全模式后一动聊天就存）
  bool chatHoldUnloaded = false;

  ChatSession? get chatActive {
    for (final s in chatSessions) {
      if (s.id == chatActiveId) return s;
    }
    return null;
  }

  void saveChatSessions() {
    if (chatHoldUnloaded) {
      apiLog('🛑 聊天记录本轮未加载——不写盘（防覆盖旧记录）；本条消息重启后不保留，正常重启即恢复');
      return;
    }
    storage.writeFile(
      '${storage.bookPath}chat_sessions.json',
      jsonEncode(chatSessions.map((s) => s.toJson()).toList()),
    );
  }

  /// v1766：大文件（>3MB）Isolate解析——主线程不卡；解析期间挂起写盘
  static List<dynamic> _decodeChatJson(String raw) => jsonDecode(raw) as List;

  Future<void> loadChatSessionsIsolated() async {
    chatHoldUnloaded = true;
    final raw = storage.readFile('${storage.bookPath}chat_sessions.json');
    chatSessions = [];
    chatActiveId = '';
    try {
      if (raw != null && raw.isNotEmpty) {
        _applyChatSessions(await compute(_decodeChatJson, raw));
      }
    } catch (e) {
      apiLog('聊天记录后台解析失败：$e');
    }
    chatHoldUnloaded = false;
  }

  void loadChatSessions() {
    chatHoldUnloaded = false; // v1766：同步加载完成=恢复正常写盘
    final raw = storage.readFile('${storage.bookPath}chat_sessions.json');
    chatSessions = [];
    chatActiveId = '';
    try {
      if (raw != null && raw.isNotEmpty) {
        _applyChatSessions(jsonDecode(raw) as List);
      }
    } catch (e) {
      debugPrint('Load chat_sessions error: $e');
      chatSessions = [];
    }
  }

  /// v846防御+v1766抽公共：列表→内存（同步/Isolate两路共用）
  void _applyChatSessions(List<dynamic> list) {
    // v846：启动防御——坏数据隔离（单会话>200条/单消息>1MB截断丢弃，防启动build死循环）
    final all = ChatSession.listFromJson(list);
    final kept = <ChatSession>[];
    for (final s in all.take(30)) {
      final msgs = s.messages.take(200).toList();
        for (final m in msgs) {
          if (m.content.length > 1000000) m.content = m.content.substring(0, 1000000);
          // 坏附件隔离：data超8MB或图片base64非法→丢弃附件保文字
          m.attachments.removeWhere((a) =>
              a.data.length > 8 * 1024 * 1024 ||
              (a.isImage && a.data.length < 100));
        }
        kept.add(ChatSession(
            id: s.id, title: s.title, messages: msgs, createdAt: s.createdAt));
      }
    chatSessions = kept;
    if (chatSessions.isNotEmpty) chatActiveId = chatSessions.first.id;
  }

  String newChatSession() {
    final s = ChatSession(
      id: 'chat_${DateTime.now().millisecondsSinceEpoch}',
      title: '新会话',
      messages: [],
      createdAt: DateTime.now().millisecondsSinceEpoch,
    );
    chatSessions.insert(0, s);
    chatActiveId = s.id;
    saveChatSessions();
    return s.id;
  }

  void deleteChatSession(String id) {
    chatSessions.removeWhere((s) => s.id == id);
    if (chatActiveId == id) {
      chatActiveId = chatSessions.isNotEmpty ? chatSessions.first.id : '';
    }
    saveChatSessions();
  }

  /// v461：场景流/分组busy统一入口（notifyListeners驱动两页UI）
  void setSceneStreamBusy(bool v) {
    if (sceneStreamBusy == v) return;
    sceneStreamBusy = v;
    notifyListeners();
  }

  /// v1679：弧线分组独立busy入口（只驱动弧线页进度条/按钮态）
  void setGroupingBusy(bool v) {
    if (groupingBusy == v) return;
    groupingBusy = v;
    notifyListeners();
  }

  /// v537：弧线数据级联清空——弧线作废时连坐其下游消费数据：分镜拆解
  /// (arcAnalyses，含场景/分镜正文切片)/场景归属(arcScenes)/弧线正文
  /// (arc.text随arcScan)。世界书有独立清理入口不在此动。世界书/创作文档
  /// 与弧线的绑定键(arcKey)残留无害——弧线清了列表自然不显示。
  /// arcNumbers=null→全部清空；否则只清指定弧线号（部分剪断场景）
  void clearArcCascade({Set<String>? arcNumbers}) {
    final partial = arcNumbers != null;
    if (!partial) {
      arcScan = null;
      globalGroupedUpTo = 0;
      arcAnalyses.clear();
      arcScenes.clear();
      stateLedger.clear();
      foreshadowLedger.clear(); // v1251：伏笔账本与实体账本同步清
      saveForeshadowLedger();
    } else {
      // v651：闭包显式(Arc a)——?.链上未标类型的闭包被推成(dynamic)=>dynamic,
      // 运行期撞List<Arc>的test校验抛subtype异常(v647同款,剪断重分必炸)
      arcScan?.arcs.removeWhere((Arc a) => arcNumbers.contains('${a.number}'));
      if (arcScan != null && arcScan!.arcs.isNotEmpty) {
        if (globalGroupedUpTo > arcScan!.arcs.last.sceneTo) {
          globalGroupedUpTo = arcScan!.arcs.last.sceneTo;
        }
      }
      arcAnalyses.removeWhere((k, _) => arcNumbers.contains(k));
      arcScenes.removeWhere((k, _) => arcNumbers.contains(k));
    }
    saveArcScan();
    saveArcAnalyses();
    saveArcScenes();

    // v1155：全局账本回滚到剩余最新弧线快照（防删弧线后"未来状态"残留）
    rollbackLedgerToLatestSnapshot();
  }

  /// v1175：全局账本回滚到剩余最新弧线快照（从clearArcCascade提取公共——
  /// 剪断重分不走cascade，同样需要回滚，防"未来状态"残留倒灌增量重提）
  /// v1251：伏笔账本同步回滚（找剩余最新foreshadow_ledger_snapshot，两账本
  /// 快照弧线可能不同——某弧线可能只更新了其中一个）
  void rollbackLedgerToLatestSnapshot() {
    var bestN = -1;
    String? bestKey;
    var bestF = -1;
    String? bestFKey;
    for (final k in arcAnalyses.keys) {
      final n = int.tryParse(k);
      if (n == null) continue;
      if (n > bestN &&
          (arcAnalyses[k]!.metadata?['state_ledger_snapshot'] as List? ?? [])
              .isNotEmpty) {
        bestN = n;
        bestKey = k;
      }
      if (n > bestF &&
          (arcAnalyses[k]!.metadata?['foreshadow_ledger_snapshot'] as List? ?? [])
              .isNotEmpty) {
        bestF = n;
        bestFKey = k;
      }
    }
    if (bestKey != null) {
      final snap =
          arcAnalyses[bestKey]!.metadata!['state_ledger_snapshot'] as List;
      stateLedger = snap
          .whereType<Map>()
          .map((e) => e.map((k, v) => MapEntry(k.toString(), v)))
          .toList();
    } else {
      stateLedger.clear();
    }
    saveStateLedger();
    // v1251：伏笔账本回滚（快照含全量条目，直接采用）
    if (bestFKey != null) {
      final fsnap = arcAnalyses[bestFKey]!
              .metadata!['foreshadow_ledger_snapshot'] as List;
      foreshadowLedger = fsnap
          .whereType<Map>()
          .map((e) => e.map((k, v) => MapEntry(k.toString(), v)))
          .toList();
    } else {
      foreshadowLedger.clear();
    }
    saveForeshadowLedger();
  }

  /// v431：保存全局场景流
  void saveGlobalScenes() {
    final p = storage.bookPath;
    final ok = storage.writeFile(
      '${p}global_scenes.json',
      jsonEncode({
        'scanned_up_to': globalSceneScannedUpTo,
        'resume_chap_idx': sceneResumeChapIdx,
        'resume_offset': sceneResumeOffset,
        'grouped_up_to': globalGroupedUpTo,
        'scene_step': sceneStepSize,
        'group_batch': groupBatchSize,
        'scene_single_step': sceneSingleStep, // v1785
        'group_single_step': groupSingleStep,
        'golden_up_to': goldenBackfilledUpTo, // v1874
        'scenes': globalScenes.map((e) => e.toJson()).toList(),
      }),
    );
    if (!ok) debugPrint('[Save] global_scenes.json写入失败：$p');
  }

  /// v431：加载全局场景流
  void loadGlobalScenes() {
    final p = storage.bookPath;
    final raw = storage.readFile('${p}global_scenes.json');
    if (raw == null || raw.isEmpty) {
      globalScenes = [];
      globalSceneScannedUpTo = 0;
      sceneResumeChapIdx = -1;
      sceneResumeOffset = 0;
      return;
    }
    try {
      final data = jsonDecode(raw) as Map<String, dynamic>;
      globalSceneScannedUpTo = (data['scanned_up_to'] as num?)?.toInt() ?? 0;
      sceneResumeChapIdx = (data['resume_chap_idx'] as num?)?.toInt() ?? -1;
      sceneResumeOffset = (data['resume_offset'] as num?)?.toInt() ?? 0;
      globalGroupedUpTo = (data['grouped_up_to'] as num?)?.toInt() ?? 0;
      sceneStepSize = (data['scene_step'] as num?)?.toInt() ?? 4;
      groupBatchSize = (data['group_batch'] as num?)?.toInt() ?? 30;
      sceneSingleStep = data['scene_single_step'] == true; // v1785
      groupSingleStep = data['group_single_step'] == true;
      goldenBackfilledUpTo = (data['golden_up_to'] as int?) ?? 0; // v1874
      globalScenes = (data['scenes'] as List? ?? [])
          .map((e) => Scene.fromJson(e as Map<String, dynamic>))
          .toList();
      // v1694：存量场景summary九字段→六字段迁移（用户定稿：目标动机=期望+
      // 动机合并、情节思路=吸收开场+压力阶梯、删推进驱动/内容概述）
      final migrated = _migrateLegacySceneSummaries();
      if (migrated > 0) {
        saveGlobalScenes();
        apiLog('↻ v1694：$migrated个场景概述已迁移为六字段（目标动机/情节思路）');
      }
    } catch (e) {
      debugPrint('[Load] global_scenes.json解析失败：$e');
      globalScenes = [];
      globalSceneScannedUpTo = 0;
      sceneResumeChapIdx = -1;
      sceneResumeOffset = 0;
      globalGroupedUpTo = 0;
    }
  }

  /// v1694：存量场景summary九字段→六字段迁移（幂等——已是新格式跳过）
  /// 旧：【场景主题】【场景基调】【开场】【外在期望】【深层动机】【压力阶梯】
  /// 【隐藏信息】【B故事补偿】【推进驱动】+【内容概述】
  /// 新：【场景主题】【场景基调】【目标动机】【情节思路】【隐藏信息】【B故事补偿】
  static String migrateSummaryText(String s) {
    final legacyRe = RegExp('【(开场|外在期望|深层动机|压力阶梯|推进驱动|内容概述)】');
    if (s.isEmpty || !legacyRe.hasMatch(s)) return s;
    final lines =
        s.split('\n').map((l) => l.trim()).where((l) => l.isNotEmpty);
    final fields = <String, String>{};
    String plain = '';
    for (final l in lines) {
      final m = RegExp('【([^】]+)】(.*)').firstMatch(l);
      if (m != null) {
        fields[m.group(1)!.trim()] = m.group(2)!.trim();
      } else {
        // 无字段头的行（旧概述等）顺次拼接为plain（情节思路退化兜底用）
        plain = plain.isEmpty ? l : '$plain$l';
      }
    }
    final exp = fields['外在期望'] ?? '';
    final mot = fields['深层动机'] ?? '';
    final goalMot = (exp.isEmpty || exp == '无') && (mot.isEmpty || mot == '无')
        ? '无'
        : [
            if (exp.isNotEmpty && exp != '无') exp,
            if (mot.isNotEmpty && mot != '无') mot,
          ].join('；');
    // 情节思路优先取旧压力阶梯（本就是带标签链）；退化用开场；再退化用概述
    var plot = fields['压力阶梯'] ?? '';
    if (plot.isEmpty || plot == '无') plot = fields['开场'] ?? '';
    if (plot.isEmpty || plot == '无') plot = plain;
    if (plot.isEmpty || plot == '无') plot = '无';
    final out = <String>[
      if (fields['场景主题']?.isNotEmpty == true) '【场景主题】${fields['场景主题']}',
      if (fields['场景基调']?.isNotEmpty == true) '【场景基调】${fields['场景基调']}',
      '【目标动机】$goalMot',
      '【情节思路】$plot',
      if (fields['隐藏信息']?.isNotEmpty == true) '【隐藏信息】${fields['隐藏信息']}',
      if (fields['B故事补偿']?.isNotEmpty == true)
        '【B故事补偿】${fields['B故事补偿']}',
    ];
    return out.join('\n');
  }

  int _migrateLegacySceneSummaries() {
    var migrated = 0;
    for (final sc in globalScenes) {
      final migratedText = migrateSummaryText(sc.summary);
      if (migratedText != sc.summary) {
        sc.summary = migratedText;
        migrated++;
      }
    }
    return migrated;
  }

  /// 保存场景划分
  void saveArcScenes() {
    final p = storage.bookPath;
    final map = <String, dynamic>{};
    arcScenes.forEach((k, v) => map[k] = v.map((e) => e.toJson()).toList());
    storage.writeFile('${p}arc_scenes.json', jsonEncode(map));
  }

  /// v201方案A：场景划分的优质概述（50-150字）回写弧线页概述（扫描时一句话摸底）
  /// 只覆盖不清除：arcSummary非空才写——没划分场景的弧线原概述绝不动
  /// 返回回写条数（0=无变化）
  int syncArcSummariesFromAnalyses() {
    if (arcScan == null) return 0;
    var changed = 0;
    for (final an in arcAnalyses.values) {
      final s = an.arcSummary.trim();
      if (s.isEmpty) continue; // 空概述不回写（防清空）
      for (final arc in arcScan!.arcs) {
        if (arc.number == an.arcNumber && arc.summary != s) {
          arc.summary = s;
          changed++;
        }
      }
    }
    return changed;
  }

  /// 保存弧线分析
  void saveArcAnalyses() {
    final p = storage.bookPath;
    final map = <String, dynamic>{};
    arcAnalyses.forEach((k, v) => map[k] = v.toJson());
    storage.writeFile('${p}arc_analyses.json', jsonEncode(map));
  }

  /// v1154：保存世界状态账本
  void saveStateLedger() {
    final p = storage.bookPath;
    storage.writeFile('${p}state_ledger.json', jsonEncode(stateLedger));
  }

  /// v1245：保存独立伏笔账本
  void saveForeshadowLedger() {
    final p = storage.bookPath;
    storage.writeFile('${p}foreshadow_ledger.json', jsonEncode(foreshadowLedger));
  }

  /// 保存世界书
  void saveWorldBook() {
    if (worldBook != null) {
      final p = storage.bookPath;
      storage.writeFile('${p}worldbook.json', jsonEncode(worldBook!.toJson()));
      // v923：实时刷新（用户实测：清空/写入要重启才看到变化——此前
      // saveWorldBook不通知，依赖各调用方记得refresh，漏了就假死）
      notifyListeners();
    }
  }

  /// 保存创作文档
  void saveWriting(WritingItem item) {
    writings[item.key] = item;
    final path = storage.getWritingPath(
      item.arcKey,
      item.sceneIdx,
      item.sceneName,
      item.chapterRange,
      1,
    );
    // v871b：agent创作链txt也带备注（对齐创作页_txtNote格式，版本号固定v1）
    final model = item.model.isNotEmpty ? item.model : '';
    final note = model.isEmpty
        ? null
        : '[模型：$model · 温度${item.temperature} · v${item.version}]';
    final body = TextCleaner.indentParagraphs(item.content); // v874：txt正文层缩进
    storage.writeFile(path, note == null ? body : '$note\n\n$body');
    notifyListeners();
  }

  /// 保存创作提示词
  void saveWritingPrompt(String prompt) {
    writingPrompt = prompt;
    final p = storage.bookPath;
    storage.writeFile('${p}writing_prompt.txt', prompt);
  }

  /// UI即时保存入口（防抖由调用方TextField处理）
  void setWritingPrompt(String prompt) => saveWritingPrompt(prompt);

  /// 素材附件增删（v469对齐：文风/内容素材，全局存储）
  void addWritingAttachment(Map<String, dynamic> att) {
    writingAttachments.add(att);
    saveWritingAttachments();
    notifyListeners();
  }

  void removeWritingAttachment(int index) {
    if (index >= 0 && index < writingAttachments.length) {
      writingAttachments.removeAt(index);
      saveWritingAttachments();
      notifyListeners();
    }
  }

  // v357：per-scene内容素材（wkey=arcKey_si → 素材列表），随书存scene_attachments.json
  final Map<String, List<Map<String, dynamic>>> sceneAttachments = {};

  void loadSceneAttachments() {
    try {
      final raw = storage.readBookData('scene_attachments');
      if (raw is Map) {
        sceneAttachments.clear();
        raw.forEach((k, v) {
          if (v is List) {
            sceneAttachments[k.toString()] = v
                .whereType<Map>()
                .map((m) => Map<String, dynamic>.from(m))
                .toList();
          }
        });
      }
    } catch (_) {}
  }

  void saveSceneAttachments() {
    storage.writeBookData('scene_attachments', sceneAttachments);
  }

  void addSceneAttachment(String wkey, Map<String, dynamic> att) {
    sceneAttachments.putIfAbsent(wkey, () => []).add(att);
    saveSceneAttachments();
    notifyListeners();
  }

  void removeSceneAttachment(String wkey, int index) {
    final list = sceneAttachments[wkey];
    if (list != null && index >= 0 && index < list.length) {
      list.removeAt(index);
      if (list.isEmpty) sceneAttachments.remove(wkey);
      saveSceneAttachments();
      notifyListeners();
    }
  }

  /// v469对齐：提示词预览开关持久化
  void setWritingPromptPreview(bool v) {
    writingPromptPreview = v;
    storage.writeFile(
      '${storage.bookPath}writing_prompt_preview.flag',
      v ? 'true' : 'false',
    );
    notifyListeners();
  }

  /// v592：精简分镜开关持久化
  void setWritingShotStep(int v) { // v642
    writingShotStep = v.clamp(1, 10);
    storage.writeFile(
      '${storage.bookPath}writing_shot_step.flag',
      '$writingShotStep',
    );
    notifyListeners();
  }

  void setWritingLeanShots(bool v) {
    writingLeanShots = v;
    storage.writeFile(
      '${storage.bookPath}writing_lean_shots.flag',
      v ? 'true' : 'false',
    );
    notifyListeners(); // v597：v594补的notify插到了方法外没生效——挪进方法内
  }

  /// v1067：末篇范文开关持久化
  void setWritingLastSceneSample(bool v) {
    writingLastSceneSample = v;
    storage.writeFile(
      '${storage.bookPath}writing_last_scene_sample.flag',
      v ? 'true' : 'false',
    );
    notifyListeners();
  }

  /// v1063：续写链自由子开关持久化
  void setWritingXuFree(bool v) {
    writingXuFree = v;
    storage.writeFile(
      '${storage.bookPath}writing_xu_free.flag',
      v ? 'true' : 'false',
    );
    notifyListeners();
  }

  /// v792：自由续写分支持久化
  void setWritingFreeContinue(bool v) {
    writingFreeContinue = v;
    storage.writeFile(
      '${storage.bookPath}writing_free_continue.flag',
      v ? 'true' : 'false',
    );
    notifyListeners();
  }

  /// v545：自由创作开关持久化
  void setWritingFreeMode(bool v) {
    writingFreeMode = v;
    storage.writeFile(
      '${storage.bookPath}writing_free_mode.flag',
      v ? 'true' : 'false',
    );
    notifyListeners();
  }

  /// v758：分镜校验开关持久化
  void setWritingPostCheck(bool v) {
    writingPostCheck = v;
    storage.writeFile(
      '${storage.bookPath}writing_post_check.flag',
      v ? 'true' : 'false',
    );
    notifyListeners();
  }

  /// v1933：去AI味开关持久化
  void setWritingDeAi(bool v) {
    writingDeAi = v;
    storage.writeFile(
      '${storage.bookPath}writing_de_ai.flag',
      v ? 'true' : 'false',
    );
    notifyListeners();
  }

  /// v755：防抄袭检测开关持久化
  void setWritingPlagiarismCheck(bool v) {
    writingPlagiarismCheck = v;
    storage.writeFile(
      '${storage.bookPath}writing_plagiarism_check.flag',
      v ? 'true' : 'false',
    );
    notifyListeners();
  }

  /// v1221：朱雀检测Key持久化（全局）
  void setZhuqueKey(String v) {
    zhuqueKey = v.trim();
    storage.writeFile('zhuque.key', zhuqueKey);
    notifyListeners();
  }

  /// v1637：屏捕GLM-4V提取Key持久化（智谱，独立于聊天提供商）
  void setZhipuVisionKey(String v) {
    zhipuVisionKey = v.trim();
    storage.writeFile('zhipu_vision.key', zhipuVisionKey);
    notifyListeners();
  }

  /// v313：模仿原文作者开关持久化
  void setWritingImitateAuthor(bool v) {
    writingImitateAuthor = v;
    storage.writeFile(
      '${storage.bookPath}writing_imitate_author.flag',
      v ? 'true' : 'false',
    );
    notifyListeners();
  }

  /// v952：选中作家风格持久化（跨页共享——创作/改编/二创同一位作家）
  void setWriterStyle(String name) {
    selectedWriterStyle = name;
    storage.writeFile('writer_style.selected', name);
    notifyListeners();
  }

  /// v266：逐镜生成开关持久化
  void setWritingShotByShot(bool v) {
    writingShotByShot = v;
    storage.writeFile(
      '${storage.bookPath}writing_shot_by_shot.flag',
      v ? 'true' : 'false',
    );
    notifyListeners();
  }

  /// v469对齐：保存txt时备注模型名称持久化
  void setWritingModelNote(bool v) {
    writingModelNote = v;
    storage.writeFile(
      '${storage.bookPath}writing_model_note.flag',
      v ? 'true' : 'false',
    );
    notifyListeners();
  }

  /// v388b：映射表增量抽取——总结条目/场景划分/分镜填充每步成功后调用
  /// v707（用户裁决）：①独立API调用（与改编主任务分开，AI负担不叠加）
  /// ②大切片分批——超9000字拆2-3批逐批调用（每批独立请求，批间合并去重）
  /// ③采集范围恢复三份改编设定文本（用户稿+AI优化稿+声明，v705升格等同用户拟名）
  /// v765：改编页是否处于续写模式
  bool get pageModeContinue => worldBook?.pageMode == 'continue';

  Future<void> extractNameMapIncrement(
    String sourceContent, {
    bool adaptedInput = false,
    String sourceLabel = '', // v676：采集源标签（终端可见读了什么）
  }) async {
    try {
      if (worldBook == null) return;
      // v766：续写模式照常采集，但规则不同——禁止拟新名，只登用户新名
      final config = wbApi.effectiveApiKey.isNotEmpty || wbApi.useCustom
          ? wbApi
          : mainApi;
      if (config.effectiveApiKey.isEmpty && !config.useCustom) return;
      // v707：分批切分——按段落边界近似均分，最多3批
      const maxBatch = 9000;
      final len = sourceContent.length;
      final nBatches = len <= maxBatch
          ? 1
          : (len / maxBatch).ceil().clamp(2, 3);
      final chunks = <String>[];
      if (nBatches == 1) {
        chunks.add(sourceContent);
      } else {
        final size = (len / nBatches).ceil();
        var start = 0;
        for (var i = 0; i < nBatches; i++) {
          var end = (start + size).clamp(0, len);
          if (i < nBatches - 1 && end < len) {
            final nl = sourceContent.lastIndexOf('\n', end);
            if (nl > start + 100) end = nl + 1; // 段落边界切，不腰斩句
          }
          chunks.add(sourceContent.substring(start, end));
          start = end;
        }
      }
      for (var bi = 0; bi < chunks.length; bi++) {
        if (api.isAborted) break;
        final tag = chunks.length > 1 ? '第${bi + 1}/${chunks.length}批' : '';
        final ok = await _extractMapBatch(
          chunks[bi],
          config,
          adaptedInput: adaptedInput,
          sourceLabel: sourceLabel,
          batchTag: tag,
          continueMode: pageModeContinue, // v766
        );
        if (!ok) break; // 失败终止（告警已在批内打出），后续批不再继续
      }
    } catch (e) {
      apiLog('⚠ 映射表增量抽取失败（不影响主流程）：$e');
    }
  }

  /// v574：映射表右列新名清单（防改编产物二次映射）
  List<String> _mapRightColumnNames() {
    final names = <String>[];
    final rowRe = RegExp(
      r'^\s*([^\s→>]+?)\s*[→>]\s*([^\s（(]+)',
      multiLine: true,
    );
    for (final m in rowRe.allMatches(worldBook!.nameMapping)) {
      final right = m.group(2)!.trim();
      if (right.isNotEmpty) names.add(right);
    }
    return names;
  }

  /// v707：单批抽取+合并（返回false=本批失败终止）
  Future<bool> _extractMapBatch(
    String sourceContent,
    dynamic config, {
    bool adaptedInput = false,
    String sourceLabel = '',
    String batchTag = '',
    bool continueMode = false, // v766：续写采集规则
  }) async {
    apiLog(
      '📖 映射表增量抽取${batchTag.isEmpty ? "" : "（$batchTag）"}（采集源${sourceLabel.isEmpty ? "" : "：$sourceLabel"}，${sourceContent.length}字）…',
    );
    final existing = worldBook!.nameMapping;
    // v677：抽取请求失败重试1次（524族掐思考期同主流程待遇）
    Future<ApiResult> nmCall() => api.call(
      apiType: config.effectiveApiType,
      baseUrl: config.effectiveApiBase,
      apiKey: config.effectiveApiKey,
      model: config.effectiveModel,
      systemPrompt: PromptBuilder.buildNameMapIncrementSystemPrompt(
        continueMode: continueMode,
      ),
      userPrompt: PromptBuilder.buildNameMapIncrementUserPrompt(
        existing,
        sourceContent,
        nameReq: worldBook!.nameMapReq,
        // v1507：用户稿注入（AI优化稿/声明已废除）
        // 等同用户拟名）——新名出处与配对判定依据
        allRequirements: [
          worldBook!.requirements,
          ...worldBook!.arcRequirements.values,
          ...worldBook!.sceneRequirements.values,
        ].where((t) => t.trim().isNotEmpty).join('\n\n'),
        // v635：A方案下改编产物全部用原著原名，素材按原著口径抽取；
        // 右列新名禁收卫兵始终生效防二次映射
        forbiddenNames: _mapRightColumnNames(),
      ),
      temperature: config.temperature, // v1220：跟随API面板（此前写死0.3绕开面板配置）
      maxTokens: config.maxTokens,
    );
    var response = await nmCall();
    var nmRetry = 0;
    while (!response.isSuccess && nmRetry < 1 && !api.isAborted) {
      nmRetry++;
      apiLog('📖 映射表抽取请求失败（${response.error ?? "HTTP ${response.statusCode}"}），重试第$nmRetry/1次…');
      await Future.delayed(const Duration(seconds: 5));
      response = await nmCall();
    }
    if (!response.isSuccess || response.content.trim().isEmpty) {
      apiLog('⛔ 映射表增量抽取失败，已终止${batchTag.isEmpty ? "" : "（$batchTag）"}（采集源：${sourceLabel.isEmpty ? "${sourceContent.length}字" : sourceLabel}）：${response.error ?? "返回为空"}——本次改编成果不受影响，但该批未进映射表');
      return false;
    }
    var raw = response.content.trim();
    if (config.formatMode == 'json') {
      raw = TextCleaner.normalizeAiOutput(raw, jsonMode: true);
    } else {
      raw = TextCleaner.normalizeAiOutput(raw);
    }
    // 解析"原著名→新名"行，合并去重（原著名已存在=跳过，用户手改不动）
    final existingNow = worldBook!.nameMapping;
    final have = RegExp(
      r'^\s*([^\s→>]+?)\s*[→>]\s*([^\s（(]+)',
      multiLine: true,
    ).allMatches(existingNow).map((m) => m.group(1)!).toSet();
    final rights = RegExp(
      r'^\s*([^\s→>]+?)\s*[→>]\s*([^\s（(]+)',
      multiLine: true,
    ).allMatches(existingNow).map((m) => m.group(2)!).toSet();
    final nameReqText = worldBook!.nameMapReq;
    // v1507：判定语料（用户稿；AI优化稿/声明已废除）
    final reqAllText = [
      worldBook!.requirements,
      ...worldBook!.arcRequirements.values,
      ...worldBook!.sceneRequirements.values,
    ].where((t) => t.trim().isNotEmpty).join('\n\n');
    // v636：原著正文语料——"原著名"判定依据（原著出处 > 改编设定）
    final origCorpus = chapters.isEmpty
        ? ''
        : chapters.map((c) => '${c.title}\n${c.content}').join('\n');
    final added = <String>[];
    final doubts = <String>[];
    final rejected = <String>[];
    final registered = <String>[];
    final buf = StringBuffer(existingNow.trim().isEmpty ? '' : existingNow.trimRight() + '\n');
    for (final line in raw.split('\n')) {
      final t = line.trim();
      final doubt = RegExp(
        r'^？\s*(.+?)\s*[（(]疑似=([^）)]+)[）)]$',
      ).firstMatch(t);
      if (doubt != null) {
        doubts.add('${doubt.group(1)}→${doubt.group(2)}');
        continue;
      }
      final m = RegExp(
        r'^\s*([^\s→>]+?)\s*[→>]\s*([^\s（(]+)',
      ).firstMatch(t);
      if (m == null) continue;
      final from = m.group(1)!.trim();
      if (from.isEmpty || have.contains(from)) continue;
      // v636：合法新名判定——出自要求文本且原著正文无出处=新名（登记右列恒等保留）
      // 原著正文有出处→原著词，放行。优先级：原著出处 > 要求文本
      final isLegalNewName =
          (nameReqText.contains(from) || reqAllText.contains(from)) &&
          !origCorpus.contains(from);
      if (isLegalNewName) {
        if (!rights.contains(from) && !added.contains(from)) {
          buf.writeln('$from→$from（用户新名·原样保留）');
          rights.add(from);
          have.add(from);
          registered.add(from);
          worldBook!.nameMapManual.add(from); // v710：新元素行锁定
        }
        continue;
      }
      if (rights.contains(from)) {
        rejected.add(from);
        continue;
      }
      have.add(from);
      buf.writeln(t);
      added.add(from);
      // v710：右列新名出自改编设定文本（用户稿/AI优化稿/声明）=等同用户
      // 拟名，进锁定集——AI重拟新名时与手动添加同优先级原样保留
      final rightName =
          RegExp(r'^([^\s（(]+)').firstMatch(m.group(2)!.trim())?.group(1) ?? '';
      if (rightName.isNotEmpty &&
          reqAllText.contains(rightName) &&
          !origCorpus.contains(rightName)) {
        worldBook!.nameMapManual.add(from);
      }
    }
    if (added.isNotEmpty) {
      worldBook!.nameMapping = buf.toString();
      saveWorldBook();
      apiLog('📖 映射表追加${added.length}条：${added.take(8).join('、')}${added.length > 8 ? "…" : ""}');
    }
    if (registered.isNotEmpty) {
      if (added.isEmpty) {
        worldBook!.nameMapping = buf.toString();
        saveWorldBook();
      }
      apiLog('🔖 用户新名登记进右列（恒等保留）：${registered.take(8).join('、')}${registered.length > 8 ? "…" : ""}');
    }
    if (rejected.isNotEmpty) {
      apiLog('🛡 已拦截疑似改编新名混入映射表左列：${rejected.take(8).join('、')}${rejected.length > 8 ? "…" : ""}');
    }
    if (doubts.isNotEmpty) {
      apiLog('❓ 疑似别名待确认（映射表弹窗人工处理）：${doubts.take(8).join('；')}${doubts.length > 8 ? "…" : ""}');
    }
    return true;
  }

  /// v388：二创页换名开关持久化
  void setNameReplaceEnabled(bool v) {
    nameReplaceEnabled = v;
    storage.writeFile(
      '${storage.bookPath}name_replace.flag',
      v ? 'true' : 'false',
    );
    notifyListeners();
  }

  /// v469对齐：各功能预览开关持久化（统一模式）
  void _setPreviewFlag(String name, bool v) {
    storage.writeFile(
      '${storage.bookPath}${name}_prompt_preview.flag',
      v ? 'true' : 'false',
    );
    notifyListeners();
  }

  void setScenePromptPreview(bool v) {
    scenePromptPreview = v;
    _setPreviewFlag('scene', v);
  }

  void setShotPromptPreview(bool v) {
    shotPromptPreview = v;
    _setPreviewFlag('shot', v);
  }

  void setScanPromptPreview(bool v) {
    scanPromptPreview = v;
    _setPreviewFlag('scan', v);
  }

  void setWbPromptPreview(bool v) {
    wbPromptPreview = v;
    _setPreviewFlag('wb', v);
  }

  void setDetectPromptPreview(bool v) {
    detectPromptPreview = v;
    _setPreviewFlag('detect', v);
  }

  /// v1545：聊天词链开关
  void setChatPromptPreview(bool v) {
    chatPromptPreview = v;
    _setPreviewFlag('chat', v);
  }

  /// 保存单场景创作要求
  void setScenePrompt(String key, String val) {
    writingScenePrompts[key] = val;
    saveWritingScenePrompts();
  }

  /// 保存创作正文（writings.json）
  // v1896：保存链——多次触发串行排队，防并发写文件乱序
  Future<void> _writingsSaveChain = Future.value();

  /// v1896：writings整包jsonEncode挪后台Isolate（TA平板20:06实测：点查看
  /// 草稿触发saveWritings→UI线程同步编码153MB级writings=冻结几十秒→系统
  /// 弹"novel_analyzer没有响应"ANR，编码完恢复=还能用）。快照在主线程
  /// 建（toJson只引用大串零拷贝），编码+写盘在Isolate链上跑；notify立即
  /// 发保持UI即时刷新语义不变
  void saveWritings() {
    notifyListeners();
    final p = storage.bookPath;
    // v1896b：快照显式新建——Map.map若返回惰性视图会携带this无法发isolate
    // v1898：存量历史版本一并修剪（TA 08:08裁决只留最新——旧版本已各自
    // 落盘txt，json里不再保留versions=大书瘦身主刀）
    // v1899：内存态同步清——修剪此前只清磁盘快照，历史版本弹窗读内存
    // list=保存后弹窗仍显示43条旧版本（TA 09:18截图实证）
    for (final w in writings.values) {
      if (w.versions.isNotEmpty) w.versions.clear();
    }
    final data = <String, Map<String, dynamic>>{};
    writings.forEach((k, v) {
      final d = v.toJson();
      d['versions'] = <Map<String, dynamic>>[];
      data[k] = d;
    });
    _writingsSaveChain = _writingsSaveChain
        // v1896b：编码走顶层函数——方法内闭包的上下文链会传递捕获AppState
        // 实例与chain Future（TA 00:19日志实证：object is unsendable
        // _Future/AppState），顶层函数上下文无实例即可发送
        .then((_) => encodeWritingsJson(data))
        .then((encoded) {
      storage.writeFile('${p}writings.json', encoded);
    }).catchError((Object e) {
      apiLog('⚠ writings保存失败：$e');
    });
  }

  void saveWritingScenePrompts() {
    final p = storage.bookPath;
    storage.writeFile(
      '${p}writing_scene_prompts.json',
      jsonEncode(writingScenePrompts),
    );
  }

  void saveWritingAttachments() {
    final p = storage.bookPath;
    storage.writeFile(
      '${p}writing_attachments.json',
      jsonEncode(writingAttachments),
    );
  }

  /// 保存报告元数据
  void saveReportMeta() {
    final p = storage.bookPath;
    storage.writeFile('${p}report_meta.json', jsonEncode(reportMeta));
  }

  /// 保存叙事线
  void saveNarrativeLines() {
    final p = storage.bookPath;
    storage.writeFile('${p}narrative_lines.json', jsonEncode(narrativeLines));
  }

  /// 检查弧线是否已拆解
  bool isArcAnalyzed(int arcNumber) {
    final analyzed = reportMeta['analyzedArcNumbers'] as List?;
    if (analyzed == null) return false;
    return analyzed.any((e) => e.toString() == arcNumber.toString());
  }

  /// 标记弧线已拆解
  void markArcAnalyzed(int arcNumber) {
    if (!reportMeta.containsKey('analyzedArcNumbers')) {
      reportMeta['analyzedArcNumbers'] = <int>[];
    }
    final list = (reportMeta['analyzedArcNumbers'] as List).cast<int>();
    if (!list.contains(arcNumber)) {
      list.add(arcNumber);
      reportMeta['analyzedArcNumbers'] = list;
      saveReportMeta();
    }
  }

  /// 合并单条弧线的一步拆解结果到统一存储（arcAnalyses+arcScenes相互覆盖）
  /// 弧线页批量一步拆解 / 场景页"去拆解分镜"（v469 analyzeSingleArc）共用
  bool mergeStepAnalysis(
    String content,
    dynamic arc,
    void Function(String) log,
  ) {
    final json = JsonRepair.parseResponse(content);
    if (json == null) {
      log('错误：JSON解析失败');
      return false;
    }
    final arcsJson = json['arcs'] as List? ?? [];
    Map<String, dynamic>? arcMap;
    if (arcsJson.isNotEmpty) {
      arcMap = arcsJson[0] as Map<String, dynamic>;
    } else if (json['scenes'] != null) {
      arcMap = json; // 有些模型直接返回顶层
    }
    if (arcMap == null) {
      log('错误：未解析到弧线数据');
      return false;
    }

    final arcKey = arc.number.toString();
    final analysis = ArcAnalysis(
      arcNumber: arc.number,
      arcTitle: arcMap['title']?.toString() ?? arc.title,
      arcSummary: arcMap['summary']?.toString() ?? '',
      scenes: <Scene>[],
    );
    // 弧线零件
    analysis.metadata = {
      'characters': arcMap['characters'],
      'conflicts': arcMap['conflicts'],
      'foreshadowing': arcMap['foreshadowing'],
      'arc_functions': arcMap['arc_functions'],
      'irreversible_changes': arcMap['irreversible_changes'],
      'emotional_curve': arcMap['emotional_curve'],
      'author_fantasy': arcMap['author_fantasy'],
      'worldbuilding_facts': arcMap['worldbuilding_facts'],
      // v219：笔墨癖好（作者注意力画像——痴迷点/快进点/啰嗦点，推演写作的权重基准）
      'ink_hobby': arcMap['ink_hobby'],
    };
    // 场景+分镜（统一格式）
    final scenesJson = arcMap['scenes'] as List? ?? [];
    for (final scJson in scenesJson) {
      analysis.scenes.add(Scene.fromJson(scJson as Map<String, dynamic>));
    }
    // 覆盖写入统一存储（一步拆解结果与两步拆解相互覆盖对应内容）
    arcAnalyses[arcKey] = analysis;
    arcScenes[arcKey] = analysis.scenes;
    // v997：shots同步进globalScenes实例——重绑以globalScenes切片为准，
    // 不同步=重启后分镜全丢（v916单一事实源的写侧缺口）
    if (arc.sceneFrom >= 1 &&
        arc.sceneTo >= arc.sceneFrom &&
        globalScenes.length >= arc.sceneTo) {
      final slice = globalScenes.sublist(arc.sceneFrom - 1, arc.sceneTo);
      for (var i = 0; i < slice.length && i < analysis.scenes.length; i++) {
        if (analysis.scenes[i].shots.isNotEmpty) {
          slice[i].shots = analysis.scenes[i].shots;
          slice[i].text = analysis.scenes[i].text;
        }
      }
      saveGlobalScenes();
    }
    saveArcAnalyses();
    saveArcScenes();
    // v201方案A：优质概述回写弧线页（只覆盖不清除）
    if (syncArcSummariesFromAnalyses() > 0) {
      saveArcScan();
      log('✓ 弧线概述已同步到弧线页');
    }
    log(
      '✓ 弧线${arc.number}：${analysis.scenes.length}场景，'
      '${analysis.scenes.where((s) => s.shots.isNotEmpty).length}场景有分镜',
    );
    // 自动汇总世界观设定facts到世界书体系条目
    // 注意：拆解的facts只存在arcAnalyses.metadata（分析层，原著参照）
    // 世界书体系设定在「生成世界书」时才汇总创建（改编层）——职责分离
    return true;
  }

  /// 从所有已拆解弧线的worldbuilding_facts汇总到worldBook.systems
  /// ⚠️ 只在生成世界书时调用（adapt_page），拆解时不再自动写入
  /// 按体系类型分组，每个体系一条WorldbuildingSystem
  /// 体系名归一化：AI输出变体名（"经济"/"功法体系"/"社会政治"等）映射到10个标准名
  /// 防同一体系分裂成多条（曾出现4标准+12变体=16条的bug）
  static String normalizeSystemName(String raw) {
    final s = raw.replaceAll(RegExp(r'[/\s]'), '');
    if (s.contains('经济') || s.contains('货币') || s.contains('物价')) return '经济体系';
    if (s.contains('修炼') ||
        s.contains('境界') ||
        s.contains('等级') && !s.contains('装备'))
      return '修炼境界体系';
    if (s.contains('功法') || s.contains('技能') || s.contains('武学'))
      return '功法/技能体系';
    if (s.contains('社会') || s.contains('政治') || s.contains('阶层'))
      return '社会/政治体系';
    if (s.contains('地理') || s.contains('世界') || s.contains('地图'))
      return '地理/世界体系';
    if (s.contains('法宝') ||
        s.contains('物品') ||
        s.contains('装备') ||
        s.contains('炼器'))
      return '法宝/物品体系';
    if (s.contains('丹药') || s.contains('灵草') || s.contains('炼丹'))
      return '丹药/灵草体系';
    if (s.contains('种族') ||
        s.contains('生物') ||
        s.contains('妖兽') ||
        s.contains('魔兽'))
      return '种族/生物体系';
    if (s.contains('组织') ||
        s.contains('势力') ||
        s.contains('门派') ||
        s.contains('宗门'))
      return '组织/势力体系';
    if (s.contains('历史') ||
        s.contains('传说') ||
        s.contains('预言') ||
        s.contains('禁忌'))
      return '历史/传说体系';
    return raw; // 无法识别的原名保留（自定义体系）
  }

  void summarizeWorldbuildingFacts(String currentArcKey) {
    if (worldBook == null) worldBook = WorldBook();
    // 收集所有弧线的facts（体系名归一化，防变体名分裂）
    final allFacts = <Map<String, dynamic>>[];
    for (final entry in arcAnalyses.entries) {
      final facts = entry.value.metadata?['worldbuilding_facts'];
      if (facts is List) {
        for (final f in facts) {
          if (f is Map) {
            allFacts.add({
              'system': normalizeSystemName(f['system']?.toString() ?? '其他'),
              'rule': f['rule']?.toString() ?? '',
              'function': f['function']?.toString() ?? '',
              'arcKey': entry.key,
            });
          }
        }
      }
    }
    if (allFacts.isEmpty) return;
    // 按体系类型分组（同时收集每体系涉及的弧线）
    final grouped = <String, List<Map<String, dynamic>>>{};
    final sysArcKeys = <String, Set<String>>{};
    for (final f in allFacts) {
      final sys = f['system'] as String;
      grouped.putIfAbsent(sys, () => []).add(f);
      sysArcKeys.putIfAbsent(sys, () => {}).add(f['arcKey'] as String);
    }
    // 生成/更新体系条目（保留用户已改编的内容）
    final existingByName = {for (final s in worldBook!.systems) s.name: s};
    final newSystems = <WorldbuildingSystem>[];
    for (final entry in grouped.entries) {
      final sysName = entry.key;
      final facts = entry.value;
      final existing = existingByName[sysName];
      // 汇总原著规则
      final rulesBuf = StringBuffer();
      final funcBuf = StringBuffer();
      for (var i = 0; i < facts.length; i++) {
        final f = facts[i];
        final rule = f['rule'] as String;
        final func = f['function'] as String;
        if (rule.isNotEmpty) rulesBuf.writeln('- $rule');
        if (func.isNotEmpty) funcBuf.writeln('- $func');
      }
      if (existing != null) {
        // 已存在：更新原著规则和功能，保留用户的改编内容
        existing.originalRules = rulesBuf.toString().trim();
        existing.functions = funcBuf.toString().trim();
        existing.arcKeys = sysArcKeys[sysName]?.toList() ?? [];
        newSystems.add(existing);
      } else {
        // 新建
        newSystems.add(
          WorldbuildingSystem(
            id: '${sysName}_${DateTime.now().millisecondsSinceEpoch}',
            name: sysName,
            originalRules: rulesBuf.toString().trim(),
            functions: funcBuf.toString().trim(),
            arcKey: currentArcKey,
            arcKeys: sysArcKeys[sysName]?.toList() ?? [],
          ),
        );
      }
    }
    // 保留未被本次facts覆盖的已有体系（用户手动添加的）
    final newNames = newSystems.map((s) => s.name).toSet();
    for (final s in worldBook!.systems) {
      if (!newNames.contains(s.name)) newSystems.add(s);
    }
    worldBook!.systems = newSystems;
    saveWorldBook();
  }

  /// 构建分析对象（对应HTML版 buildAnalysisObject）
  Map<String, dynamic> buildAnalysisObject() {
    final arcs = <Map<String, dynamic>>[];
    final keys = arcAnalyses.keys.toList()
      ..sort((a, b) => (int.tryParse(a) ?? 0).compareTo(int.tryParse(b) ?? 0));
    for (final key in keys) {
      final item = arcAnalyses[key];
      if (item != null && item.arc != null) {
        arcs.add(item.arc!.toJson());
      }
    }
    final result = <String, dynamic>{'arcs': arcs};
    return result;
  }

  /// 设置加载状态
  void setLoading(bool loading, [String message = '']) {
    isLoading = loading;
    loadingMessage = message;
    notifyListeners();
  }

  /// 切换Tab
  void switchTab(String tab) {
    currentTab = tab;
    notifyListeners();
  }

  /// v1747（TA 17:46）：前情提要——改编弧线N时，前面已改编弧线在世界书里的已有内容。
  /// 每条=弧线条目的概述段（弧线新概述+人设/冲突/伏笔九件套）+各场景新框架行（场景头+概述，
  /// 不带分镜）。v571只发概述段，v1747补场景框架；批量改编/单场景改编/讨论工具三处同源。
  String priorAdaptedContext(int arcNum) {
    final wb = worldBook;
    if (wb == null || arcNum <= 1) return '';
    final sceneRe = RegExp(r'^场景\s*\d+\s*[：:]');
    final buf = StringBuffer();
    for (var n = 1; n < arcNum; n++) {
      String? key;
      wb.entries.forEach((k, e) {
        if (e.arcKey == '$n' && (e.sceneTag == null || e.sceneTag!.isEmpty)) {
          key ??= k;
        }
      });
      final c = key == null ? '' : wb.entries[key]?.content ?? '';
      if (c.trim().isEmpty) continue;
      final first = sceneRe.firstMatch(c);
      buf.writeln('【弧线$n前情】');
      buf.writeln((first == null ? c.trim() : c.substring(0, first.start)).trim());
      if (first == null) continue;
      final frames = <String>[];
      var keep = false;
      for (final raw in c.substring(first.start).split('\n')) {
        final t = raw.trim();
        if (sceneRe.hasMatch(t)) {
          frames.add(t);
          keep = true;
        } else if (t.startsWith('分镜') || t.startsWith('【')) {
          keep = false; // 分镜明细与结构块不带（只发框架）
        } else if (keep && t.isNotEmpty) {
          frames.add(t);
        }
      }
      for (final f in frames) {
        buf.writeln('  $f');
      }
      buf.writeln();
    }
    // v1771：前情提要末尾带改编账本（截至N-1——实体状态+未回收伏笔的唯一事实源）
    final lg = adaptLedgerBefore(arcNum);
    if (lg != null) {
      final b = adaptLedgerBlock(lg, untilArc: arcNum - 1);
      if (b.isNotEmpty) {
        buf.writeln();
        buf.writeln(b);
      }
    }
    return buf.toString().trimRight();
  }

  // ===== v1771：改编账本（改编/续写后世界的实体状态+伏笔，按弧线快照存
  // worldbook.adaptLedger——条目生成后对账滚动，随worldbook.json存盘/同步）=====
  /// v1868：改编账本快照修剪——只留弧线号最大的2份（TA裁决）
  void trimAdaptLedger() {
    final wb = worldBook;
    if (wb == null || wb.adaptLedger.length <= 2) return;
    final nums = wb.adaptLedger.keys
        .map((k) => int.tryParse(k) ?? 0)
        .toList()
      ..sort();
    while (nums.length > 2) {
      wb.adaptLedger.remove('${nums.removeAt(0)}');
    }
    apiLog('📒 改编账本快照已修剪至最近2份');
  }

  /// 某弧线的改编账本快照（该弧线世界书条目必须仍在——条目删了快照即失效）
  Map<String, List<Map<String, dynamic>>>? adaptLedgerAt(int arcNum) {
    final wb = worldBook;
    if (wb == null) return null;
    final raw = wb.adaptLedger['$arcNum'];
    if (raw is! Map) return null;
    final hasEntry = wb.entries.values.any((e) => e.arcKey == '$arcNum');
    if (!hasEntry) return null;
    List<Map<String, dynamic>> pick(String k) {
      final v = raw[k];
      if (v is! List) return [];
      return [
        for (final x in v)
          if (x is Map) x.map((a, b) => MapEntry(a.toString(), b)),
      ];
    }
    return {'entities': pick('entities'), 'fore': pick('fore')};
  }

  /// v1771：改编弧线N的「当前账本」=N之前最近一条已改编弧线的快照
  /// （始终从N-1快照重算不叠加——重改编幂等；续写/创作弧线N正文时同理：
  /// N的剧情在正文里尚未发生，只能看到N-1的账）
  Map<String, List<Map<String, dynamic>>>? adaptLedgerBefore(int arcNum) {
    for (var n = arcNum - 1; n >= 1; n--) {
      final s = adaptLedgerAt(n);
      if (s != null) return s;
    }
    return null;
  }

  /// v1771：最新改编账本（全库最大弧线号的快照，弧线页/世界书页查看用）
  int adaptLedgerLatestNum() {
    final wb = worldBook;
    if (wb == null) return 0;
    var maxN = 0;
    for (final k in wb.adaptLedger.keys) {
      final n = int.tryParse(k) ?? 0;
      if (n > maxN && adaptLedgerAt(n) != null) maxN = n;
    }
    return maxN;
  }

  Map<String, List<Map<String, dynamic>>>? adaptLedgerLatest() {
    final n = adaptLedgerLatestNum();
    return n == 0 ? null : adaptLedgerAt(n);
  }

  /// v1771：账本文本块（注入prompt用；snap空返回空串）
  String adaptLedgerBlock(
    Map<String, List<Map<String, dynamic>>>? snap, {
    int untilArc = 0,
  }) {
    if (snap == null) return '';
    final es = snap['entities'] ?? const [];
    final fs = (snap['fore'] ?? const [])
        .where((e) => (e['status'] ?? 'open').toString() != 'paid')
        .toList();
    if (es.isEmpty && fs.isEmpty) return '';
    final buf = StringBuffer();
    buf.writeln(
      '【改编账本（截至弧线$untilArc——改编后世界的实体状态与未回收伏笔，唯一事实源：后续剧情必须与之连续，死亡/易主/结盟/位置迁移不得无故复原，未回收伏笔须有交代，禁与账本矛盾）】',
    );
    if (es.isNotEmpty) {
      buf.writeln('实体（类别｜名称｜当前状态｜更新于弧线M）：');
      for (final e in es) {
        buf.writeln(
          '- ${e['category'] ?? '其他'}｜${e['name'] ?? ''}｜${e['state'] ?? ''}｜弧线${e['lastArc'] ?? ''}',
        );
      }
    }
    if (fs.isNotEmpty) {
      buf.writeln('未回收伏笔（种下未兑现，后续须回收或推进）：');
      var i = 0;
      for (final f in fs) {
        i++;
        buf.writeln('  F$i. ${f['content'] ?? ''}（${f['plantedAt'] ?? ''}种下）');
      }
    }
    return buf.toString().trimRight();
  }

  /// v1507：改编讨论——从改编页弧线/场景行跳聊天页，自动建定向会话
  /// （带目标上下文首条消息；AI聊定后用save_adapt_req工具写回用户改编设定）
  Future<void> openAdaptChat({required bool isScene, required String arcKey,
      int sceneIdx = -1, bool isShot = false, BuildContext? dialogContext,
      String continueKind = ''}) async {
    final wb = worldBook;
    Arc? arc;
    for (final a in allArcs) {
      if (a.number.toString() == arcKey) {
        arc = a;
        break;
      }
    }
    final buf = StringBuffer();
    String title;
    if (continueKind.isNotEmpty) {
      // v1754（TA 22:58）：续写页讨论三态——弧线方向/新场景/分镜规划，
      // 聊定写回continuePlans（save_adapt_req layer=continue_*），复用同弧线讨论记录
      final wbk = worldBook;
      String? entryContent;
      wbk?.entries.forEach((k, e) {
        if (e.arcKey == arcKey && (e.sceneTag == null || e.sceneTag!.isEmpty)) {
          entryContent ??= e.content;
        }
      });
      if (continueKind == 'arc') {
        title = '弧线$arcKey续写讨论';
        buf.writeln('【讨论目标】弧线$arcKey（新弧线）的续写方向——接下来写什么：收束哪条线/开什么新线/主角怎么变强变富');
        if (allArcs.isNotEmpty) {
          buf.writeln('【世界书现有弧线（标题｜概述前80字）】');
          for (final a in allArcs.take(30)) {
            final ov = a.summary.trim().isEmpty
                ? ''
                : '｜${a.summary.trim().length > 80 ? '${a.summary.trim().substring(0, 80)}…' : a.summary.trim()}';
            buf.writeln('弧线${a.number}：${a.title}$ov');
          }
        }
        final raw = (wbk?.continueReq ?? '').trim();
        final opt = (wbk?.continuePlans['req_opt'] ?? '').trim();
        if (raw.isNotEmpty) buf.writeln('【当前全局续写方向（用户稿）】\n$raw');
        if (opt.isNotEmpty) buf.writeln('【当前全局续写方向（AI稿，可覆盖）】\n$opt');
        buf.writeln(
            '\n【讨论思路（v1856）】改编/续写的设计思路要学习原著围绕命题编排四件账目的手法：先看本层命题要还什么账，再推虐点（处境设定/反衬设定/轻慢言行/事件阻力四类来源都要想到）→目标由虐点逼出→希望写清凭借什么撬动虐点→爽点按拍类揭晓；原著的账目编排结构是学习样本，具体桥段必须换新；原著场景带【金句】行的（get_adapt_context的概述里有），讨论时明确是否引用/仿写、落在哪个场景哪一拍（情境等价可原句引用，或仿句式味道换新表达；没有合适的就明说不用，不硬凑）。\n【任务】先调用 get_adapt_context（参数 arc=$arcKey）了解原著与已改编/已续写全貌，'
            '再与作者多轮讨论续写方向，聊具体（收束什么/开什么新线/新弧线的钩子是什么）。'
            '聊定后（作者确认）用save_adapt_req工具写入：'
            '{"tool":"save_adapt_req","args":{"layer":"continue_arc","arc":$arcKey,"requirement":"聊定的方向全文"}}。');
      } else if (continueKind == 'scene') {
        final nextScene = _maxSceneNumInEntryStatic(entryContent) + 1;
        title = '弧线$arcKey场景$nextScene续写讨论';
        buf.writeln('【讨论目标】弧线$arcKey 新场景（场景$nextScene）写什么——新场景规划');
        if (entryContent != null && entryContent!.trim().isNotEmpty) {
          final head = entryContent!.split(RegExp(r'场景\\s*\\d+\\s*[：:]')).first.trim();
          final h = head.length > 400 ? '${head.substring(0, 400)}…' : head;
          buf.writeln('【该弧线条目概述（前400字）】\n$h');
        }
        final raw = (wbk?.continuePlans['scene_plan_raw_$arcKey'] ?? '').trim();
        final opt = (wbk?.continuePlans['scene_plan_opt_$arcKey'] ?? '').trim();
        final mat = (wbk?.continuePlans['scene_plan_mat_$arcKey'] ?? '').trim();
        if (raw.isNotEmpty) buf.writeln('【当前新场景规划（用户稿）】\n$raw');
        if (opt.isNotEmpty) buf.writeln('【当前新场景规划（AI稿，可覆盖）】\n$opt');
        if (mat.isNotEmpty) buf.writeln('【素材（须有机融入）】\n$mat');
        buf.writeln(
            '\n【讨论思路（v1856）】改编/续写的设计思路要学习原著围绕命题编排四件账目的手法：先看本层命题要还什么账，再推虐点（处境设定/反衬设定/轻慢言行/事件阻力四类来源都要想到）→目标由虐点逼出→希望写清凭借什么撬动虐点→爽点按拍类揭晓；原著的账目编排结构是学习样本，具体桥段必须换新；原著场景带【金句】行的（get_adapt_context的概述里有），讨论时明确是否引用/仿写、落在哪个场景哪一拍（情境等价可原句引用，或仿句式味道换新表达；没有合适的就明说不用，不硬凑）。\n【任务】先调用 get_adapt_context（参数 arc=$arcKey）了解原著与已续写全貌，'
            '再与作者多轮讨论这个新场景写什么（情节走向/登场人物/埋的钩子），聊具体。'
            '聊定后（作者确认）用save_adapt_req工具写入：'
            '{"tool":"save_adapt_req","args":{"layer":"continue_scene","arc":$arcKey,"scene":$nextScene,"requirement":"聊定的规划全文"}}。');
      } else {
        // continueKind == 'shot'：sceneIdx=目标场景号-1
        final scn = sceneIdx + 1;
        title = '弧线$arcKey场景$scn分镜续写讨论';
        buf.writeln('【讨论目标】弧线$arcKey 场景$scn 的分镜规划——这个场景怎么拍（写法层：镜间节奏/详略/转场/钩子位）');
        if (entryContent != null && entryContent!.trim().isNotEmpty) {
          final spans = RegExp(r'场景\\s*(\\d+)\\s*[：:]').allMatches(entryContent!).toList();
          for (final m in spans) {
            if ((RegExp(r'\\d+').firstMatch(m.group(0)!)?.group(0) ?? '') ==
                scn.toString()) {
              final i = spans.indexOf(m);
              final end = i + 1 < spans.length
                  ? spans[i + 1].start
                  : entryContent!.length;
              final block = entryContent!.substring(m.start, end).trim();
              final b = block.length > 700 ? '${block.substring(0, 700)}…' : block;
              buf.writeln('【该场景现有条目块（含分镜规划，前700字）】\n$b');
              break;
            }
          }
        }
        final plan = (wbk?.continuePlans['shot_plan_${arcKey}_$scn'] ?? '').trim();
        if (plan.isNotEmpty) buf.writeln('【当前分镜规划草稿（可覆盖）】\n$plan');
        buf.writeln(
            '\n【讨论思路（v1856）】改编/续写的设计思路要学习原著围绕命题编排四件账目的手法：先看本层命题要还什么账，再推虐点（处境设定/反衬设定/轻慢言行/事件阻力四类来源都要想到）→目标由虐点逼出→希望写清凭借什么撬动虐点→爽点按拍类揭晓；原著的账目编排结构是学习样本，具体桥段必须换新；原著场景带【金句】行的（get_adapt_context的概述里有），讨论时明确是否引用/仿写、落在哪个场景哪一拍（情境等价可原句引用，或仿句式味道换新表达；没有合适的就明说不用，不硬凑）。\n【任务】先调用 get_adapt_context（参数 arc=$arcKey、scene=$scn）了解原著与已续写全貌，'
            '再与作者多轮讨论该场景的分镜规划（分镜怎么分、每镜拍什么、庸笔妙笔怎么安排），聊具体。'
            '聊定后（作者确认）用save_adapt_req工具写入：'
            '{"tool":"save_adapt_req","args":{"layer":"continue_shot","arc":$arcKey,"scene":$scn,"requirement":"聊定的规划全文"}}。');
      }
    } else if (isScene && isShot) {
      // v1751：分镜层独立讨论（TA 20:38定稿：分镜解决怎么写，弧线/场景解决写什么）
      title = '弧线$arcKey场景${sceneIdx + 1}分镜改编讨论';
      buf.writeln('【讨论目标】弧线$arcKey 场景${sceneIdx + 1} 的分镜改编设定（怎么写：节奏/语感/详略/庸笔妙笔对照；情节内容不在此层定，以场景改编条目为准）');
      final cur = wb?.shotRequirements['${arcKey}_$sceneIdx'] ?? '';
      if (cur.trim().isNotEmpty) buf.writeln('【当前分镜改编设定】\n$cur');
      buf.writeln(
          '\n【分工】弧线/场景改编设定解决写什么（已在改编条目里物化），本层只聊怎么写——'
          '原著该场景各分镜的拍名/拍类/扣题/庸笔/妙笔是笔法参照，讨论其改编版怎么拍：'
          '镜间节奏与转场、语感锚、详略配额、哪里照搬原著笔法哪里换新写法。');
      buf.writeln(
          '\n【讨论思路（v1856）】改编/续写的设计思路要学习原著围绕命题编排四件账目的手法：先看本层命题要还什么账，再推虐点（处境设定/反衬设定/轻慢言行/事件阻力四类来源都要想到）→目标由虐点逼出→希望写清凭借什么撬动虐点→爽点按拍类揭晓；原著的账目编排结构是学习样本，具体桥段必须换新；原著场景带【金句】行的（get_adapt_context的概述里有），讨论时明确是否引用/仿写、落在哪个场景哪一拍（情境等价可原句引用，或仿句式味道换新表达；没有合适的就明说不用，不硬凑）。\n【任务】讨论前先调用 get_adapt_context（参数 arc=$arcKey、scene=${sceneIdx + 1}、layer="shot"）拿分镜页全貌（v1821：只有分镜层讨论才发分镜笔法）、上层已改编数据（弧线改编+本场景改编块）和当前要求（与分镜生成侧同一份输入），'
          '再与作者多轮讨论，把本场景的分镜改编设定聊具体、聊透。'
          '聊定后（作者确认）用save_adapt_req工具写入：'
          '{"tool":"save_adapt_req","args":{"layer":"shot","arc":$arcKey,"scene":${sceneIdx + 1},"requirement":"聊定的要求全文"}}。'
          '写入内容=纯要求文本，禁止夹带客套与解释。');
    } else if (isScene) {
      title = '弧线$arcKey场景${sceneIdx + 1}改编讨论';
      buf.writeln('【讨论目标】弧线$arcKey 场景${sceneIdx + 1} 的场景改编设定');
      Scene? sc;
      final list = arcAnalyses[arcKey]?.scenes ?? const [];
      if (sceneIdx >= 0 && sceneIdx < list.length) sc = list[sceneIdx];
      if (sc != null) {
        buf.writeln('【场景名】${sc.name}${sc.arcBeatClass.isNotEmpty ? '（拍类：${sc.arcBeatClass}）' : ''}'); // v1742
        if (sc.summary.isNotEmpty) buf.writeln('【原著场景概述】${sc.summary}');
        final scTheme = PromptBuilder.themeOf(sc.summary); // v1736
        if (scTheme.isNotEmpty) buf.writeln('【原著场景命题】$scTheme');
        if (sc.text.isNotEmpty) {
          final t = sc.text.length > 600 ? '${sc.text.substring(0, 600)}…' : sc.text;
          buf.writeln('【原著切片（前600字）】\n$t');
        }
      }
      final cur = wb?.sceneRequirements['${arcKey}_$sceneIdx'] ?? '';
      if (cur.trim().isNotEmpty) buf.writeln('【当前用户改编设定】\n$cur');
      buf.writeln(
          '\n【命题思路（v1736）】改编=同一道题写不同的作文：原著命题是题目，人物/设定/事件全换但新内容扣同一道题；作者明确要改题的才换题。讨论围绕"这道题换到新设定怎么写"展开。'
      );
      buf.writeln(
          '\n【讨论思路（v1856）】改编/续写的设计思路要学习原著围绕命题编排四件账目的手法：先看本层命题要还什么账，再推虐点（处境设定/反衬设定/轻慢言行/事件阻力四类来源都要想到）→目标由虐点逼出→希望写清凭借什么撬动虐点→爽点按拍类揭晓；原著的账目编排结构是学习样本，具体桥段必须换新；原著场景带【金句】行的（get_adapt_context的概述里有），讨论时明确是否引用/仿写、落在哪个场景哪一拍（情境等价可原句引用，或仿句式味道换新表达；没有合适的就明说不用，不硬凑）。\n【任务】讨论前先调用 get_adapt_context（参数 arc=$arcKey、scene=${sceneIdx + 1}）拿原著输入（v1821默认scene层：弧线概述+命题链+本场景概述，勿带layer=shot）、上层已改编数据（弧线改编+本场景改编块）和当前要求（v1746：与改编生成侧同一份输入），再与作者多轮讨论，把本场景的改编设定聊具体、聊透（参考改编纪律：冲突形式具体化/禁照搬原著情节模式/新元素沿用原代称禁自拟名/性格内核不变）。'
          '聊定后（作者确认）用save_adapt_req工具写入：'
          '{"tool":"save_adapt_req","args":{"layer":"scene","arc":$arcKey,"scene":${sceneIdx + 1},"requirement":"聊定的要求全文"}}。'
          '写入内容=纯要求文本，禁止夹带客套与解释。');
    } else {
      title = '弧线$arcKey改编讨论';
      buf.writeln('【讨论目标】弧线$arcKey 的弧线改编设定');
      // v1820：首条消息只带题目层（TA 12:45裁决：命题+诉求保留，概述不贴——
      // 旧分组概述是v1736残留，详细版v1737所加，两份都冗余；内容层AI先调
      // get_adapt_context按需取，场景具体改编在场景tab聊）
      // v1736：命题链（弧线主题+各场景主题，只带题目不带概述）——讨论锚在"同一道题换设定怎么写"
      // v1737：主题源与改编侧同序（详细概述→拆解概述→分组概述），与弧线卡显示一致；都没有用标题兜底
      final an = arcAnalyses[arcKey];
      final detailed =
          ((an?.metadata?['arc_summary_detailed'] ?? '') as String?)?.trim() ?? '';
      final arcTheme = PromptBuilder.themeOf(detailed.isNotEmpty
          ? detailed
          : (an?.arcSummary.isNotEmpty == true ? an!.arcSummary : arc?.summary ?? ''));
      buf.writeln('【原著弧线命题】${arcTheme.isNotEmpty ? arcTheme : '${arc?.title ?? ''}（弧线标题即命题缩写）'}');
      // v1857：弧线层同构——【诉求】拆成【虐点】（多行块）+【目标】；存量回落【诉求】
      final arcSrc =
          detailed.isNotEmpty ? detailed : (arc?.summary ?? '');
      final nueM = RegExp('【虐点】([\\s\\S]*?)(?=\\n【|\\s*\$)').firstMatch(arcSrc);
      if (nueM != null) {
        buf.writeln('【原著弧线虐点（全弧总账，场景级虐点另见各场景）】${nueM.group(1)?.trim()}');
      }
      final reqM = RegExp('【(?:目标|诉求)】\\s*([^\\n]+)').firstMatch(arcSrc);
      if (reqM != null) {
        buf.writeln('【原著弧线目标】${reqM.group(1)?.trim()}');
      }
      final scList = arcAnalyses[arcKey]?.scenes ?? const [];
      if (scList.isNotEmpty) {
        buf.writeln('【弧线内各场景命题（按顺序；括号=场景拍类：场景是弧线的大拍子）】');
        for (var i = 0; i < scList.length; i++) {
          final t = PromptBuilder.themeOf(scList[i].summary);
          final bc = scList[i].arcBeatClass; // v1742：拍类随场景主题下发
          buf.writeln('场景${i + 1}：${t.isNotEmpty ? t : scList[i].name}${bc.isNotEmpty ? '（$bc）' : ''}');
        }
      }
      final cur = wb?.arcRequirements[arcKey] ?? '';
      if (cur.trim().isNotEmpty) buf.writeln('【当前用户改编设定】\n$cur');
      buf.writeln(
          '\n【命题思路（v1736）】改编=同一道题写不同的作文：原著弧线命题与各场景命题是题目，人物/设定/事件全换但新内容扣同一道题；作者明确要改题的才换题。讨论围绕"这道题换到新设定怎么写"展开。'
      );
      buf.writeln(
          '\n【讨论思路（v1856）】改编/续写的设计思路要学习原著围绕命题编排四件账目的手法：先看本层命题要还什么账，再推虐点（处境设定/反衬设定/轻慢言行/事件阻力四类来源都要想到）→目标由虐点逼出→希望写清凭借什么撬动虐点→爽点按拍类揭晓；原著的账目编排结构是学习样本，具体桥段必须换新；原著场景带【金句】行的（get_adapt_context的概述里有），讨论时明确是否引用/仿写、落在哪个场景哪一拍（情境等价可原句引用，或仿句式味道换新表达；没有合适的就明说不用，不硬凑）。\n【任务】讨论前先调用 get_adapt_context（参数 arc=$arcKey）拿原著输入（v1821默认arc层：只有弧线概述+命题链，场景列表只到命题——勿带layer=shot）、已改编数据和当前要求（v1746：与改编生成侧同一份输入），再与作者多轮讨论，把本弧线的改编设定聊定（参考改编纪律：禁照搬原著情节模式/新元素沿用原代称禁自拟名/性格内核不变）。\n【本层层界（v1823硬令）】弧线层讨论只产弧线级内容：命题保留/换题方向、虐点与目标（弧线级总账，不逐场景罗列）、人物与世界观设定、行当与金手指载体、全书基调风格、弧线级冲突与不可逆落点方向。各场景命题只判「照搬/微调/换题」并一句话给调整方向——\n禁止规划场景级情节：具体桥段、破局方式、场景怎么开怎么收、笑点设计，全部属于场景层讨论；分镜笔法更不归本层。聊出的设定文本里禁出现逐场景情节清单。'
          '聊定后（作者确认）用save_adapt_req工具写入：'
          '{"tool":"save_adapt_req","args":{"layer":"arc","arc":$arcKey,"requirement":"聊定的要求全文"}}。'
          '写入内容=纯要求文本，禁止夹带客套与解释。');
    }
    // v1752（TA 22:48定稿）：同一弧线的讨论（弧线/场景/分镜）默认进同一条创作讨论
    // 记录——有记录时弹窗询问，默认继续；无记录直接新建
    final adaptRe = RegExp('^弧线$arcKey(场景\\d+)?(分镜)?(改编|续写)?讨论\$');
    final candidates = chatSessions
        .where((c) => adaptRe.hasMatch(c.title))
        .toList();
    int lastTs(ChatSession c) =>
        c.messages.isEmpty ? c.createdAt : c.messages.last.ts;
    candidates.sort((a, b) => lastTs(b) - lastTs(a));
    var id = '';
    if (candidates.isNotEmpty && dialogContext != null) {
      final c = candidates.first;
      final reuse = await showDialog<bool>(
        context: dialogContext,
        builder: (ctx) => AlertDialog(
          title: const Text('创作讨论记录'),
          content: Text(
              '弧线$arcKey已有讨论记录「${c.title}」（${c.messages.length}条消息）。\n'
              '继续将把本次讨论追加进该记录；新建则开一条新记录。'),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('新建记录'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('继续上次讨论'),
            ),
          ],
        ),
      );
      if (reuse == null) {
        return; // 用户取消（点外部关闭弹窗）
      }
      if (reuse == true) {
        id = c.id;
        // 记录挪到列表首位并激活（与新会话同待遇）
        chatSessions.removeWhere((x) => x.id == id);
        chatSessions.insert(0, c);
        chatActiveId = id;
        saveChatSessions();
      } else {
        // v1796：选「新建记录」(false)必须真正新建会话——v1795只删了return但
        // 没补newChatSession，id留空串=后面循环匹配不到任何会话，照样到不了新建页
        id = newChatSession();
      }
    } else if (candidates.isNotEmpty) {
      // 无dialogContext（防御）：直接复用最近记录
      id = candidates.first.id;
      chatSessions.removeWhere((x) => x.id == id);
      chatSessions.insert(0, candidates.first);
      chatActiveId = id;
      saveChatSessions();
    } else {
      id = newChatSession();
    }
    for (final s in chatSessions) {
      if (s.id == id) {
        s.title = title;
        s.messages.add(ChatMessage(
          role: 'user',
          content: buf.toString(),
          ts: DateTime.now().millisecondsSinceEpoch,
        ));
        break;
      }
    }
    saveChatSessions();
    currentTab = 'chat';
    notifyListeners();
  }

  /// v1754：续写讨论用——条目content里最大场景号（无条目=0）
  static int _maxSceneNumInEntryStatic(String? content) {
    if (content == null) return 0;
    var max = 0;
    for (final m in RegExp(r'场景\s*(\d+)\s*[：:]').allMatches(content)) {
      final n = int.tryParse(m.group(1)!) ?? 0;
      if (n > max) max = n;
    }
    return max;
  }

  /// 获取已闭合弧线
  List<Arc> get completedArcs {
    if (arcScan == null) return [];
    return arcScan!.arcs.where((a) => a.status == 'complete').toList();
  }

  /// 获取未闭合弧线
  List<Arc> get incompleteArcs {
    if (arcScan == null) return [];
    return arcScan!.arcs.where((a) => a.status != 'complete').toList();
  }

  /// 获取所有弧线
  List<Arc> get allArcs {
    if (arcScan == null) return [];
    return arcScan!.arcs;
  }

  /// 公开触发刷新（外部页面修改state后调用）
  void refresh() => notifyListeners();

  /// 获取API配置，未配置时fallback到mainApi
  ApiConfig getApiConfig(String section) {
    ApiConfig config;
    switch (section) {
      case 'main':
        return mainApi;
      case 'writing':
        config = writingApi;
        break;
      case 'detect':
        config = detectApi;
        break;
      case 'wb':
        config = wbApi;
        break;
      case 'scene':
        config = sceneApi;
        break;
      case 'arc':
        config = arcApi;
        break;
      case 'analysis':
        config = analysisApi;
        break;
      case 'chat': // v833
        config = chatApi;
        break;
      default:
        return mainApi;
    }
    // v485用户裁决：去掉main fallback——每页用自己的配置，没配置就空配置
    // （callApi会报"API Key为空"，引导用户到本页⚙设置）
    return config;
  }

  // ===== 备份/恢复（和v318格式互通）=====

  /// v318兼容的书目数据文件列表
  static const List<String> bookDataFiles = [
    'chapters.json', 'arc_scan.json', 'arc_analyses.json',
    'state_ledger.json', // v1154：世界状态账本
    'foreshadow_ledger.json', // v1245：独立伏笔账本
    'global_scenes.json', // v431：全局场景流
    'arc_scenes.json', 'narrative_lines.json',
    'report.md', 'report_meta.json', 'worldbook.json',
    'writings.json',
    'styles.json', // v952：全局作家风格档案（跨书）
    'writer_style.selected', // v952：选中作家名
    'writing_prompt.txt',
    'writing_scene_prompts.json',
    'writing_attachments.json',
    'scene_attachments.json', // v357：per-scene内容素材
    // v469对齐：各功能开关flag（备份/恢复同步）
    'writing_imitate_author.flag',
    'writing_prompt_preview.flag', 'writing_model_note.flag',
    'scene_prompt_preview.flag', 'shot_prompt_preview.flag',
    'scan_prompt_preview.flag', // v1157：弧线页词链
    'wb_prompt_preview.flag', 'detect_prompt_preview.flag',
    'chat_sessions.json', // v1664：聊天会话随书备份/恢复（TA 09:19实测平板恢复无聊天记录——清单漏了此文件）
  ];

  /// v318兼容的全局key列表
  static const List<String> globalKeys = [
    'zhipu_api_key',
    'zhipu_model',
    'api_provider',
    'api_base',
    'api_type',
    'custom_api_key',
    'custom_model_name',
    'api_temperature',
    'api_max_tokens',
    'scan_step_size',
  ];

  /// v800：mojibake检测（委托TextCleaner）
  bool looksLikeMojibake(String s) => TextCleaner.looksLikeMojibake(s);

  /// 备份数据（和v318格式互通）
  /// [backupAll] true=全部书目+全局设置, false=仅当前书目
  Map<String, dynamic> backupData({bool backupAll = false}) {
    final data = <String, dynamic>{
      '_version': 3,
      '_scope': backupAll ? 'all' : 'book',
      '_backupDate': DateTime.now().toIso8601String(),
    };

    // 全局文件（v59+）：global/目录全部文件，含各分页API配置/预设/格式模式等
    // v292：书目备份也带（restoreData对_scope不设限，恢复当前书目也能找回API配置）
    final gFiles = storage.listFiles('global');
    if (gFiles.isNotEmpty) {
      final globalFiles = <String, dynamic>{};
      for (final fname in gFiles) {
        if (fname.isEmpty) continue;
        final v = storage.readFile('global/$fname');
        if (v != null && v.isNotEmpty) globalFiles[fname] = v;
      }
      if (globalFiles.isNotEmpty) data['_global_files'] = globalFiles;
    }
    // v1893：根目录朱雀Key补打包（zhuque.key此前不在名单=恢复即丢）
    for (final fn in ['zhuque.key']) {
      final v = storage.readFile(fn);
      if (v != null && v.isNotEmpty) {
        (data['_global_files'] ??= <String, dynamic>{})[fn] = v;
      }
    }
    // v1688：根目录作家档案（styles.json/writer_style.selected）补进_global_files
    // ——存根目录不带bookPath，books/书名/清单读不到（v952空挂同云同步）
    for (final fn in ['styles.json', 'writer_style.selected']) {
      final v = storage.readFile(fn);
      if (v != null && v.isNotEmpty) {
        (data['_global_files'] ??= <String, dynamic>{})[fn] = v;
      }
    }

    if (backupAll) {
      // 全局设置（旧格式兼容：白名单key平铺在顶层）
      for (final k in globalKeys) {
        final v = storage.readGlobal(k);
        if (v != null && v.isNotEmpty) data[k] = v;
      }
      // 书目列表
      data['book_list'] = jsonEncode(bookList);
    }

    // 书目数据
    final booksToBackup = backupAll
        ? bookList
        : (currentBook.isNotEmpty ? [currentBook] : <String>[]);

    for (final bookId in booksToBackup) {
      final bookData = <String, dynamic>{};
      final bookPath = 'books/$bookId';

      // 标准书目文件
      for (final fn in bookDataFiles) {
        final v = storage.readFile('$bookPath/$fn');
        if (v != null && v.isNotEmpty) bookData[fn] = v;
      }

      // 创作文档目录
      final writings = <String, dynamic>{};
      final wFiles = storage.listFiles('$bookPath/writings');
      for (final fname in wFiles) {
        if (fname.isEmpty) continue;
        final v = storage.readFile('$bookPath/writings/$fname');
        if (v != null && v.isNotEmpty) writings[fname] = v;
      }
      if (writings.isNotEmpty) bookData['_writings'] = writings;

      if (bookData.isNotEmpty) {
        data['book:$bookId'] = bookData;
      }
    }

    // v800：逐书书名污染检测——书名乱码的书其数据必然来自被污染的恢复，
    // 备份会把污染继续传播（v798通天之路事故），点名警告
    final polluted = data.keys
        .where((k) => k.startsWith('book:') && looksLikeMojibake(k.substring(5)))
        .map((k) => k.substring(5))
        .toList();
    if (polluted.isNotEmpty) {
      data['_polluted_books'] = polluted.join('|');
    }

    return data;
  }

  /// 备份为JSON字符串
  String backupToJson({bool backupAll = false}) {
    return const JsonEncoder.withIndent('  ')
        .convert(backupData(backupAll: backupAll));
  }

  // ===== 云同步数据打包/解包（v318格式）=====

  /// v813：续写统一语料（用户定稿固定组成）——所有续写生成任务共用：
  /// ①衔接锚点（最新已创作正文结尾300字，无正文→最近场景完整原著切片）
  /// ②本弧线全部零件 ③本弧线已规划场景概述列表 ④前面各弧线概述
  /// ⑤未回收伏笔汇总 ⑥人物基准（最近弧线完整人设+更早弧线人设前段防自拟）
  String continueCorpus(String arcKey, {bool includeAnchor = true, int recentArcs = 3}) {
    final myNum = int.tryParse(arcKey) ?? 0;
    final sb = StringBuffer();
    if (includeAnchor) {
      // v958用户裁决：续写衔接前文唯一来源=条目规划链+拆解链，禁止读writings
      // 创作正文（含改编模式残留——数据混装不可信，读谁都是乱取）
      final cur = _continueEntryOf(myNum);
      var anchored = false;
      if (cur != null && cur.isNotEmpty) {
        final spans = RegExp(r'^场景\d+：', multiLine: true).allMatches(cur).toList();
        if (spans.isNotEmpty) {
          final last = spans.last;
          final block = cur.substring(last.start).trim();
          final b = block.length > 400 ? block.substring(0, 400) : block;
          sb.writeln('【衔接锚点·本弧线最后已规划场景（${RegExp(r'\d+').firstMatch(last.group(0)!)?.group(0)}）】');
          sb.writeln(b);
          anchored = true;
        }
      }
      if (!anchored) {
        final sc = (arcAnalyses[arcKey]?.scenes ?? arcScenes[arcKey] ?? const []);
        if (sc.isNotEmpty) {
          final last = sc.last;
          sb.writeln('【衔接锚点·本弧线最后拆解场景（${last.name}）】');
          sb.writeln(last.summary.isEmpty ? last.name : last.summary);
          anchored = true;
        }
      }
      if (anchored) sb.writeln();
    }
    // v1192：账本消费端切换（用户裁决）——续写编的是原著没发生的新内容，
    // 没有原文兜底，硬状态必须外部注入。账本=全历史实体最新落点（比近3弧线
    // 条目快照更全更准）；N-1拆解零件人设=性格/关系细节（账本只有一句状态）
    if (stateLedger.isNotEmpty) {
      sb.writeln('【世界状态账本（实体当前状态硬约束——生死/归属/立场以此为准，禁止死人复活/已毁物品凭空回来）】');
      for (final e in stateLedger) {
        sb.writeln(
            '${e['category'] ?? ''}｜${e['name'] ?? ''}｜${e['state'] ?? ''}（更新于弧线${e['lastArc'] ?? '?'}）');
      }
      sb.writeln();
    }
    final prevMd = arcAnalyses['${myNum - 1}']?.metadata;
    if (prevMd != null) {
      final ch = prevMd['characters'];
      if (ch is List && ch.isNotEmpty) {
        sb.writeln('【上一弧线（弧线${myNum - 1}）拆解零件·人设（性格/关系细节以此衔接，账本没有这些）】');
        sb.writeln(ch.toString());
        sb.writeln();
      }
      final cf = prevMd['conflicts'];
      if (cf is List && cf.isNotEmpty) {
        sb.writeln('【上一弧线（弧线${myNum - 1}）拆解零件·矛盾冲突（冲突走向衔接）】');
        sb.writeln(cf.toString());
        sb.writeln();
      }
    }
    final core = continueArcCoreBlock(arcKey);
    if (core.isNotEmpty) {
      sb.writeln('【本弧线零件】');
      sb.writeln(core);
      sb.writeln();
    }
    // v1249：弧线目的/逐场景目的语料块废除（目的层删，因果链概述承担编排策略）
    final cur = _continueEntryOf(myNum);
    if (cur != null && cur.isNotEmpty) {
      final lines = RegExp(r'^(场景\d+：[^\n]*)(\n概述：[^\n]*)?', multiLine: true)
          .allMatches(cur)
          .map((m) => m.group(0)!.trim())
          .toList();
      if (lines.isNotEmpty) {
        sb.writeln('【本弧线已规划场景】');
        for (final l in lines) {
          sb.writeln(l);
        }
        sb.writeln();
      }
    }
    final prevSummaries = StringBuffer();
    for (var n = 1; n < myNum; n++) {
      final c = _continueEntryOf(n);
      if (c == null || c.isEmpty) continue;
      final s = extractMarkedBlock(c, '弧线概述');
      if (s.isNotEmpty) {
        prevSummaries.writeln(
            '弧线$n：${s.replaceFirst('【弧线概述】', '').trim()}');
      }
    }
    if (prevSummaries.toString().trim().isNotEmpty) {
      sb.writeln('【前情概述（前面各弧线）】');
      sb.write(prevSummaries.toString());
      sb.writeln();
    }
    final fb = StringBuffer();
    for (var n = 1; n < myNum; n++) {
      final c = _continueEntryOf(n);
      if (c == null || c.isEmpty) continue;
      final block = extractMarkedBlock(c, '伏笔');
      if (block.isEmpty) continue;
      for (final line in block.split('\n')) {
        final l = line.trim();
        if (l.isEmpty || l.startsWith('【')) continue;
        if (l.contains('待回收') || l.contains('未回收')) {
          fb.writeln('弧线$n：$l');
        }
      }
    }
    if (fb.toString().trim().isNotEmpty) {
      sb.writeln('【未回收伏笔（续写时注意回收，不要烂尾）】');
      sb.write(fb.toString());
      sb.writeln();
    }
    // v1192：近3条目人设全量→仅N-1（账本+拆解零件已覆盖，防语料膨胀）
    for (var n = myNum - 1; n >= myNum - 1 && n >= 1; n--) {
      final c = _continueEntryOf(n);
      if (c == null || c.isEmpty) continue;
      final b = extractMarkedBlock(c, '人设');
      if (b.isNotEmpty) sb.writeln(b);
    }
    final before = myNum - recentArcs;
    if (before >= 1) {
      final names = StringBuffer();
      for (var n = 1; n < before; n++) {
        final c = _continueEntryOf(n);
        if (c == null || c.isEmpty) continue;
        final b = extractMarkedBlock(c, '人设');
        if (b.isEmpty) continue;
        var head = b.length > 400 ? b.substring(0, 400) : b;
        names.writeln('弧线$n：${head.replaceAll('\n', ' / ')}');
      }
      if (names.toString().trim().isNotEmpty) {
        sb.writeln('【人物基准（更早弧线，登场角色须在此列，禁止自拟新人物）】');
        sb.write(names.toString());
        sb.writeln();
      }
    }
    return sb.toString().trim();
  }

  /// v813：最新已创作正文结尾（多版本取当前版content即最新；全书按弧线+场景号排序）
  String _latestWritingTail(int len) {
    WritingItem? last;
    writings.forEach((k, w) {
      if (w.content.trim().isEmpty) return;
      if (last == null) {
        last = w;
        return;
      }
      final a = int.tryParse(last!.arcKey) ?? 0;
      final b = int.tryParse(w.arcKey) ?? 0;
      if (b > a || (b == a && w.sceneIdx > last!.sceneIdx)) last = w;
    });
    final w = last;
    if (w == null || w.content.trim().isEmpty) return '';
    final c = w.content.trim();
    return c.length > len ? c.substring(c.length - len) : c;
  }

  /// v813：最近场景原著切片（前一条弧线切片优先，本弧线次之，完整）
  String _latestSlice(int myNum) {
    Arc? prevArc;
    Arc? myArc;
    for (final a in arcScan?.arcs ?? const <Arc>[]) {
      if (a.number == myNum - 1) prevArc = a;
      if (a.number == myNum) myArc = a;
    }
    if (prevArc != null && prevArc.text.trim().isNotEmpty) return prevArc.text;
    if (myArc != null && myArc.text.trim().isNotEmpty) return myArc.text;
    return '';
  }

  /// v810：抽取条目中【标记】块（到下一个行首【或结尾；无则空串）
  String extractMarkedBlock(String content, String mark) {
    final i = content.indexOf('【$mark】');
    if (i < 0) return '';
    var rest = content.substring(i);
    final nxt =
        RegExp(r'\n\s*【').firstMatch(rest.substring(mark.length + 2));
    if (nxt != null) rest = rest.substring(0, mark.length + 2 + nxt.start);
    return rest.trim();
  }

  /// v810：当前弧线九件套零件块（概述/人设/矛盾冲突/伏笔/情绪曲线/作者脑洞/不可逆变化）
  String continueArcCoreBlock(String arcKey) {
    final myNum = int.tryParse(arcKey) ?? 0;
    final cur = _continueEntryOf(myNum);
    if (cur == null || cur.isEmpty) return '';
    final sb = StringBuffer();
    for (final m in const [
      '弧线概述',
      '人设',
      '矛盾冲突',
      '伏笔',
      '情绪曲线',
      '作者脑洞',
      '不可逆变化',
    ]) {
      final b = extractMarkedBlock(cur, m);
      if (b.isNotEmpty) sb.writeln(b);
    }
    final out = sb.toString().trim();
    if (out.isNotEmpty) return out;
    // v978：兜底——AI输出的条目标记格式漂移（如标记粘连/换行缺失）会导致
    // 七块全提取失败→续写链路只拿到弧线标题。兜底返回条目全文（截2000字），
    // 弧线九件套内容无论如何都要喂给AI
    return cur.length > 2000 ? cur.substring(0, 2000) : cur;
  }

  /// v810：当前弧线第si场（0-based）的场景块（场景头+概述/正文规划）
  String continueSceneBlock(String arcKey, int si) {
    final myNum = int.tryParse(arcKey) ?? 0;
    final cur = _continueEntryOf(myNum);
    if (cur == null || cur.isEmpty) return '';
    final spans =
        RegExp(r'^场景\d+：', multiLine: true).allMatches(cur).toList();
    for (var i = 0; i < spans.length; i++) {
      final n = RegExp(r'\d+').firstMatch(spans[i].group(0)!)?.group(0);
      if (n == '${si + 1}') {
        final end = i + 1 < spans.length
            ? spans[i + 1].start
            : _nextMarkAfter(cur, spans[i + 1 < spans.length ? i + 1 : i].end);
        return cur.substring(spans[i].start,
                i + 1 < spans.length ? spans[i + 1].start : cur.length).trim();
      }
    }
    return '';
  }

  int _nextMarkAfter(String c, int from) {
    final m = RegExp(r'\n\s*【').firstMatch(c.substring(from));
    return m == null ? c.length : from + m.start;
  }

  /// v810：续写前情块——最近N弧线（概述/人设/矛盾冲突/伏笔）+更早弧线人设基准
  /// +当前弧线已规划场景概述列表（供创作/规划时"记住前面说了什么"）
  String continuePrevBlock(String arcKey, {int recentArcs = 3}) {
    final myNum = int.tryParse(arcKey) ?? 0;
    final sb = StringBuffer();
    // 当前弧线已规划场景概述列表
    final cur = _continueEntryOf(myNum);
    if (cur != null && cur.isNotEmpty) {
      final sceneLines = RegExp(r'^(场景\d+：[^\n]*)(\n概述：[^\n]*)?',
              multiLine: true)
          .allMatches(cur)
          .map((m) => m.group(0)!.trim())
          .toList();
      if (sceneLines.isNotEmpty) {
        sb.writeln('【当前弧线$myNum已规划场景】');
        for (final l in sceneLines) {
          sb.writeln(l);
        }
        sb.writeln();
      }
    }
    // 最近弧线：概述+人设+矛盾冲突+伏笔
    for (var n = myNum - 1; n >= myNum - recentArcs && n >= 1; n--) {
      final c = _continueEntryOf(n);
      if (c == null || c.isEmpty) continue;
      sb.writeln('【弧线$n（前情）】');
      for (final m in const ['弧线概述', '人设', '矛盾冲突', '伏笔']) {
        final b = extractMarkedBlock(c, m);
        if (b.isNotEmpty) sb.writeln(b);
      }
      sb.writeln();
    }
    // v811（必选）：最近正文切片结尾——前一条弧线切片优先，本弧线次之（尾部500字）
    Arc? prevArc;
    Arc? myArc;
    for (final a in arcScan?.arcs ?? const <Arc>[]) {
      if (a.number == myNum - 1) prevArc = a;
      if (a.number == myNum) myArc = a;
    }
    String slice = '';
    if (prevArc != null && prevArc.text.trim().isNotEmpty) {
      slice = prevArc.text;
    } else if (myArc != null && myArc.text.trim().isNotEmpty) {
      slice = myArc.text;
    }
    if (slice.trim().isNotEmpty) {
      sb.writeln('【最近正文切片（完整，衔接锚点）】');
      sb.writeln(slice);
      sb.writeln();
    }
    // v811（辅助）：关键设定——当前+最近弧线的【世界观设定】块
    for (var n = myNum; n >= myNum - recentArcs && n >= 1; n--) {
      final c = _continueEntryOf(n);
      if (c == null || c.isEmpty) continue;
      final b = extractMarkedBlock(c, '世界观设定');
      if (b.isNotEmpty) {
        sb.writeln('【关键设定·弧线$n】');
        sb.writeln(b);
        sb.writeln();
      }
    }
    // v811（辅助）：映射表（截3000字）
    final mt = worldBook?.nameMapping ?? '';
    if (mt.isNotEmpty) {
      sb.writeln('【映射表】');
      sb.writeln(mt.length > 3000 ? mt.substring(0, 3000) : mt);
      sb.writeln();
    }
    // 更早弧线：人设基准（密度控制：只留人设）
    final before = myNum - recentArcs;
    if (before >= 1) {
      final sb2 = StringBuffer();
      String? tailKey;
      var tailNum = -1;
      worldBook?.entries.forEach((k, e) {
        final ak = int.tryParse(e.arcKey ?? '') ?? -1;
        if (ak < 0 || ak >= before) return;
        if (e.sceneTag != null && e.sceneTag!.isNotEmpty) return;
        if (ak > tailNum) {
          tailNum = ak;
          tailKey = k;
        }
        final i = e.content.indexOf('【人设】');
        if (i < 0) return;
        var block = e.content.substring(i);
        final nxt =
            RegExp(r'\n\s*【').firstMatch(block.substring(4));
        if (nxt != null) block = block.substring(0, 4 + nxt.start);
        sb2.writeln('弧线$ak人设：${block.trim()}');
        sb2.writeln();
      });
      var d = sb2.toString().trim();
      if (d.length > 6000) d = d.substring(d.length - 6000);
      if (d.isNotEmpty) {
        sb.writeln('【更早弧线人设基准】');
        sb.writeln(d);
      }
    }
    return sb.toString().trim();
  }

  String? _continueEntryOf(int n) {
    for (final e in worldBook!.entries.values) {
      if (e.arcKey == '$n' && (e.sceneTag == null || e.sceneTag!.isEmpty)) {
        return e.content;
      }
    }
    return null;
  }

  /// 打包云同步数据为分块列表（v1866）
  /// 返回按[chunkChars]切好的JSON分块——不再在内存里拼整包串：
  /// v1864实测22本660M字符，整包join+插值要再拷贝两份，平板直接卡死在
  /// 编码完成之后。现在逐书编码完即切块释放，内存峰值≈当前书+当前块
  Future<List<String>> packageSyncChunks({
    int chunkChars = 10 * 1024 * 1024,
    String? onlyBook,
    bool includeGlobal = true,
    void Function(String msg)? onLog,
  }) async {
    final ts = DateTime.now().millisecondsSinceEpoch;
    final chunks = <String>[];
    final sb = StringBuffer();
    var buffered = 0;
    var totalChars = 0;
    void flush() {
      if (buffered > 0) {
        chunks.add(sb.toString());
        sb.clear();
        buffered = 0;
      }
    }

    void emit(String s) {
      sb.write(s);
      buffered += s.length;
      totalChars += s.length;
      if (buffered >= chunkChars) flush();
    }

    // 超大段（单书编码串可达百M字符）按块切片喂入，切片拷贝有界
    // v1880b：按剩余空间精确切片+先清缓冲——修块尺寸翻倍溢出（TA
    // 10:58实测块6=20787217字符/53.7MB字节→413 EntityTooLarge：旧版
    // emit写入后才查溢出，书界缓冲残留+下一个10M整块拼进同块=块可达
    // 2×chunkChars）。现在每块保证<=chunkChars字符
    void emitBig(String s) {
      flush();
      var i = 0;
      while (i < s.length) {
        final room = chunkChars - buffered;
        if (room <= 0) {
          flush();
          continue;
        }
        final end = i + room > s.length ? s.length : i + room;
        final piece = s.substring(i, end);
        sb.write(piece);
        buffered += piece.length;
        totalChars += piece.length;
        i = end;
        if (buffered >= chunkChars) flush();
      }
    }

    emit('{"version":1,"timestamp":$ts,"books":{');
    var first = true;
    // v800：书名污染守卫——乱码书名的书跳过（其数据来自被污染的恢复）
    var bookNo = 0;
    for (final bookId in bookList) {
      if (bookId.isEmpty) continue;
      if (onlyBook != null && bookId != onlyBook) continue;
      if (looksLikeMojibake(bookId)) {
        apiLog('⚠️ 跳过污染书目（书名乱码，数据来自被污染的恢复）——不纳入备份');
        continue;
      }
      final bookData = <String, dynamic>{};
      final bookPath = 'books/$bookId';
      bookNo++;
      onLog?.call('📦 打包中：第$bookNo本「$bookId」');

      // 书目文件
      for (final fn in bookDataFiles) {
        final v = storage.readFile('$bookPath/$fn');
        if (v != null && v.isNotEmpty) bookData[fn] = v;
      }

      // 创作文档
      final wFiles = storage.listFiles('$bookPath/writings');
      if (wFiles.isNotEmpty) {
        final writings = <String, dynamic>{};
        for (final fname in wFiles) {
          if (fname.isEmpty) continue;
          final v = storage.readFile('$bookPath/writings/$fname');
          if (v != null && v.isNotEmpty) writings[fname] = v;
        }
        if (writings.isNotEmpty) bookData['_writings'] = writings;
      }

      if (bookData.isNotEmpty) {
        // v1689资产自证随逐书打包打
        final chatRaw = bookData['chat_sessions.json'];
        var chatCount = '无文件';
        if (chatRaw != null) {
          try {
            chatCount = '${(jsonDecode(chatRaw.toString()) as List).length}会话';
          } catch (_) {
            chatCount = '解析失败';
          }
        }
        apiLog('📦 打包「$bookId」：聊天$chatCount');
        // v1867：单书体积构成自证——top3文件（TA 15:25问通天之路为什么
        // 这么大，云端日志直接给答案，不用猜）
        int fsize(dynamic v) => v is String
            ? v.length
            : v is Map
                ? v.values.fold<int>(0, (a, x) => a + (x?.toString().length ?? 0))
                : (v?.toString().length ?? 0);
        final sizes = bookData.entries
            .map((e) => MapEntry(e.key, fsize(e.value)))
            .toList()
          ..sort((a, b) => b.value - a.value);
        onLog?.call('   体积top：' +
            sizes
                .take(3)
                .map((e) =>
                    '${e.key} ${(e.value / 1024 / 1024).toStringAsFixed(1)}MB')
                .join('，'));
        // v1863：单书编码进isolate（最肥的书十几MB，UI线程编会顿）
        final enc = await Isolate.run(() => jsonEncode(bookData));
        onLog?.call('✓ 「$bookId」编好 ${(enc.length / 1024 / 1024).toStringAsFixed(1)}MB');
        if (!first) emit(',');
        first = false;
        emit(jsonEncode(bookId));
        emit(':');
        emitBig(enc);
      }
      // 让出UI线程，逐书刷新进度
      await Future<void>.delayed(Duration.zero);
    }
    emit('}');

    // 收集全局文件
    // v801：本地备份不含global/API设置（用户定稿），仅云同步打包
    if (includeGlobal) {
      final globalMap = <String, dynamic>{};
      final gFiles = storage.listFiles('global');
      for (final fname in gFiles) {
        if (fname.isEmpty) continue;
        final v = storage.readFile('global/$fname');
        if (v != null && v.isNotEmpty) {
          globalMap[fname] = v;
        }
      }
      // v1893：根目录资产补打包——朱雀Key随v1688同款机制入包
      // （zhuque.key存根目录，此前不在名单=卸载重装/恢复即丢，TA实测）
      for (final fn in ['zhuque.key']) {
        final v = storage.readFile(fn);
        if (v != null && v.isNotEmpty) {
          globalMap[fn] = v;
        }
      }
      // v1688：根目录作家档案补打包——styles.json/writer_style.selected存根目录
      // （不带bookPath跨书复用），bookDataFiles挂books/书名/路径读不到=云同步
      // 自v952起空挂。global段保留原键名，旧包无此两键不受影响
      for (final fn in ['styles.json', 'writer_style.selected']) {
        final v = storage.readFile(fn);
        if (v != null && v.isNotEmpty) {
          globalMap[fn] = v;
        }
      }
      // v1689：作家档案自证（书级自证已随逐书打包打）
      final stylesRaw = globalMap['styles.json'];
      var styleCount = '无文件';
      if (stylesRaw != null) {
        try {
          styleCount = '${(jsonDecode(stylesRaw.toString()) as List).length}个作家';
        } catch (_) {
          styleCount = '解析失败';
        }
      }
      apiLog('📦 打包作家档案：$styleCount');
      // global段小，直接编
      emit(',"global":');
      emit(jsonEncode(globalMap));
    }
    emit('}');
    flush();
    onLog?.call(
        '🧮 打包完成（${(totalChars / 1024 / 1024).toStringAsFixed(1)}MB字符，共${chunks.length}块），开始上传');
    return chunks;
  }

  /// 打包云同步数据（整串版——本地备份/测试用；云上传链走packageSyncChunks）
  Future<String> packageSyncData({
    String? onlyBook,
    bool includeGlobal = true,
    void Function(String msg)? onLog,
  }) async {
    final chunks = await packageSyncChunks(
      onlyBook: onlyBook,
      includeGlobal: includeGlobal,
      onLog: onLog,
    );
    return chunks.join();
  }

  /// 解包云同步数据到本地（对应v318的unpackSyncData）
  /// 返回恢复的书目数量
  Future<int> unpackSyncData(String jsonStr) async {
    try {
      final pkg = jsonDecode(jsonStr) as Map<String, dynamic>;
      if (pkg['version'] != 1) {
        debugPrint('Invalid sync data format: version=${pkg['version']}');
        return 0;
      }

      int bookCount = 0;
      int failCount = 0; // v855：自检失败计数

      // 写入书目数据
      final books = pkg['books'] as Map<String, dynamic>? ?? {};
      books.forEach((bookId, bookDataRaw) {
        if (bookId.isEmpty) return;
        final bookData = bookDataRaw as Map<String, dynamic>;
        storage.createBook(bookId);
        if (!bookList.contains(bookId)) bookList.add(bookId);

        final bookPath = 'books/$bookId';

        // v1865：逐文件写盘失败留痕——此前单文件OOM失败书仍报"✓已恢复"
        final failedFiles = <String>[];
        // 标准文件
        bookData.forEach((fname, content) {
          if (fname == '_writings') return;
          if (!storage.writeFile('$bookPath/$fname', content.toString())) {
            failedFiles.add(fname);
          }
        });

        // 创作文档
        if (bookData.containsKey('_writings')) {
          final writings = bookData['_writings'] as Map<String, dynamic>;
          writings.forEach((fname, content) {
            if (!storage
                .writeFile('$bookPath/writings/$fname', content.toString())) {
              failedFiles.add('writings/$fname');
            }
          });
        }
        if (failedFiles.isNotEmpty) {
          apiLog('⚠️「$bookId」${failedFiles.length}个文件写盘失败：'
              '${failedFiles.take(3).join('、')}'
              '${failedFiles.length > 3 ? '…' : ''}');
        }
        // v802：恢复落盘自检——目录与关键文件必须真实存在，否则不计成功并报错
        // v855：bookCount只在自检通过时计数——此前无条件++，写盘全挂也报"恢复成功"（用户实测误导）
        final restored = storage.listFiles(bookPath);
        if (restored.isEmpty || failedFiles.isNotEmpty) {
          apiLog('❌ 恢复自检失败：「$bookId」目录未创建或为空——'
              '写盘异常：${storage.lastWriteError ?? '未知（见上方❌行）'}。'
              '⚠️ 手动修复：系统设置→应用→网文拆解器→特殊访问权限→所有文件访问→允许，然后重新恢复');
          failCount++;
        } else {
          bookCount++;
          final chapLen =
              (storage.readFile('$bookPath/chapters.json') ?? '').length;
          apiLog('✓ 已恢复「$bookId」（${restored.length}个文件，chapters.json ${chapLen ~/ 1024}KB 校验通过）');
        }      });

      // 写入全局文件
      final globalFiles = pkg['global'] as Map<String, dynamic>? ?? {};
      // v1688：根目录作家档案（styles.json/writer_style.selected）写回根目录
      // 而非global/子目录——与loadStyleProfiles/setWriterStyle读写路径一致
      // v1893：朱雀Key同款特判写回根目录
      final rootFiles = ['styles.json', 'writer_style.selected', 'zhuque.key'];
      globalFiles.forEach((fname, content) {
        final dest = rootFiles.contains(fname) ? fname : 'global/$fname';
        storage.writeFile(dest, content.toString());
      });
      // 恢复后重读作家档案（内存刷新——恢复前已loadStyleProfiles读过旧盘）
      loadStyleProfiles();
      selectedWriterStyle =
          storage.readFile('writer_style.selected') ?? '';
      // v1893：恢复后重读朱雀Key进内存
      zhuqueKey = storage.readFile('zhuque.key') ?? '';
      // 云同步恢复后同步双写API配置到SharedPreferences（防丢）
      for (final section in [
        'main',
        'writing',
        'detect',
        'wb',
        'scene',
        'arc', // v849：补漏——此前arc/chat恢复后prefs缺失
        'analysis',
        'chat', // v849
      ]) {
        if (globalFiles.containsKey('${section}_api.json')) {
          try {
            final cfg = ApiConfig.fromJson(
              jsonDecode(globalFiles['${section}_api.json'].toString())
                  as Map<String, dynamic>,
            );
            final prefs = await SharedPreferences.getInstance();
            await prefs.setString('api_cfg_$section', jsonEncode(cfg.toJson()));
          } catch (e) {}
        }
      }

      // 保存书目列表
      _persistBookList();
      _syncBookListPrefs();

      // v855：结果如实汇报——失败数非0时明确警示
      if (failCount > 0) {
        apiLog('⚠️ 恢复结果：成功$bookCount本，失败$failCount本（写盘异常）——'
            '失败的书数据未恢复！常见原因：公共目录缺"所有文件访问"授权');
      }
      return bookCount;
    } catch (e) {
      debugPrint('unpackSyncData error: $e');
      return 0;
    }
  }

  /// 恢复数据（和v318格式互通）
  Future<bool> restoreData(Map<String, dynamic> data) async {
    try {
      final version = data['_version'] ?? 3;
      debugPrint('Restoring backup v$version, date=${data['_backupDate']}');

      // 恢复全局设置（旧格式兼容：顶层白名单key）
      for (final k in globalKeys) {
        if (data.containsKey(k)) {
          storage.writeGlobal(k, data[k].toString());
        }
      }

      // 恢复全局文件（v59+格式：global/目录全部文件，含各分页API配置/预设等）
      if (data.containsKey('_global_files')) {
        final globalFiles = data['_global_files'] as Map<String, dynamic>;
        // v1688：根目录作家档案写回根目录（与云同步unpack同款特判）
        final rootFiles = ['styles.json', 'writer_style.selected', 'zhuque.key'];
        globalFiles.forEach((fname, content) {
          final dest = rootFiles.contains(fname) ? fname : 'global/$fname';
          storage.writeFile(dest, content.toString());
        });
        loadStyleProfiles();
        selectedWriterStyle =
            storage.readFile('writer_style.selected') ?? '';
        // v1893：恢复后重读朱雀Key进内存
        zhuqueKey = storage.readFile('zhuque.key') ?? '';
        // 恢复后同步双写到SharedPreferences（API配置防丢）
        for (final section in [
          'main',
          'writing',
          'detect',
          'wb',
          'scene',
          'analysis',
        ]) {
          if (globalFiles.containsKey('${section}_api.json')) {
            try {
              final cfg = ApiConfig.fromJson(
                jsonDecode(globalFiles['${section}_api.json'].toString())
                    as Map<String, dynamic>,
              );
              final prefs = await SharedPreferences.getInstance();
              await prefs.setString(
                'api_cfg_$section',
                jsonEncode(cfg.toJson()),
              );
            } catch (e) {}
          }
        }
      }

      // 恢复书目列表
      if (data.containsKey('book_list')) {
        try {
          final list = jsonDecode(data['book_list'] as String) as List;
          final restoredBookList = list.map((e) => e.toString()).toList();
          for (final b in restoredBookList) {
            if (b.isNotEmpty && !bookList.contains(b)) {
              storage.createBook(b);
              bookList.add(b);
            }
          }
        } catch (e) {}
      }

      // 恢复书目数据
      // v800：书名污染守卫——乱码书名的书=被污染数据的产物，拒绝创建
      // （防污染备份再次进书库传播，v798通天之路事故）
      final pollutedNames = <String>{};
      data.keys.where((k) => k.startsWith('book:')).forEach((key) {
        final bookId = key.substring(5);
        if (bookId.isEmpty) return;
        if (looksLikeMojibake(bookId)) {
          pollutedNames.add(bookId);
          apiLog('❌ 跳过污染书目「\${bookId.length}字乱码名」——其数据来自被污染的恢复，请勿使用该备份');
          return;
        }
        storage.createBook(bookId);
        if (!bookList.contains(bookId)) bookList.add(bookId);

        final bookData = data[key] as Map<String, dynamic>;
        final bookPath = 'books/$bookId';

        // 标准文件
        for (final fn in bookDataFiles) {
          if (bookData.containsKey(fn)) {
            storage.writeFile('$bookPath/$fn', bookData[fn].toString());
          }
        }

        // 创作文档
        if (bookData.containsKey('_writings')) {
          final writings = bookData['_writings'] as Map<String, dynamic>;
          writings.forEach((fname, content) {
            storage.writeFile('$bookPath/writings/$fname', content.toString());
          });
        }
      });

      // 重新加载
      await loadSettings();
      if (bookList.isNotEmpty) {
        await selectBook(bookList.first);
      }
      notifyListeners();
      return true;
    } catch (e) {
      debugPrint('Restore error: $e');
      return false;
    }
  }

  /// 从JSON字符串恢复
  Future<bool> restoreFromJson(String jsonStr) async {
    try {
      final data = jsonDecode(jsonStr) as Map<String, dynamic>;
      return restoreData(data);
    } catch (e) {
      debugPrint('Restore from JSON error: $e');
      return false;
    }
  }
}


/// v1473：章节json读+解码跑后台Isolate（compute要求顶层/静态函数）
/// 返回原始List<Map>，主线程只做Chapter.fromJson映射
List<dynamic> _parseChaptersIsolate(String absPath) {
  final file = File(absPath);
  if (!file.existsSync()) return [];
  var bytes = file.readAsBytesSync(); // Isolate内同步读=不卡主线程
  if (bytes.length >= 3 &&
      bytes[0] == 0xEF &&
      bytes[1] == 0xBB &&
      bytes[2] == 0xBF) {
    bytes = bytes.sublist(3); // 剥UTF-8 BOM（与readFile同规则）
  }
  final s = utf8.decode(bytes, allowMalformed: true);
  final list = jsonDecode(s) as List;
  return list;
}

/// v1896b：writings快照编码（顶层函数）——Isolate.run闭包在此创建，上下文
/// 链只有库级作用域不含AppState实例（方法内闭包会传递捕获实例=不可发送）
Future<String> encodeWritingsJson(Map<String, Map<String, dynamic>> data) {
  return Isolate.run(() => jsonEncode(data));
}
