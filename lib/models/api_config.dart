/// API配置模型
class ApiConfig {
  bool useCustom;
  String provider;

  /// 内置提供商per-provider stash：切换不清key（v469 provider_key_xxx对齐），{provider: {'apiKey':..,'model':..}}
  Map<String, dynamic> builtinStash; // zhipu, custom
  String apiKey;
  String model;
  String apiBase;
  String customApiKey;
  String customModel;
  // 自定义2（第二中转）：独立key/base/model，与自定义1并存可快速切换
  String custom2ApiKey;
  String custom2ApiBase;
  String custom2Model;
  String customSlot; // useCustom=true时选哪个槽：'custom'(默认)/'custom2'
  // v1930：余额查询网址（填接口前缀，双协议自动探测：billing两段式/neko令牌式）
  String balanceUrl; // 擎天覆盖（空=内置qingtianBalanceUrl）
  String customBalanceUrl; // 自定义1
  String custom2BalanceUrl; // 自定义2
  double temperature;
  int maxTokens;
  String formatMode; // 'json' or 'compatible'
  // v1575：传输方式独立开关（与formatMode解耦）——true=流式（默认，防CF 100s
  // 掐长回复连接524），false=整包；json严格模式强制流式不受此开关影响
  bool streamEnabled;
  // v1591：联网搜索通道（仅聊天页开关）——开=请求强制改走DeepSeek官方
  // 直连deepseek-flash+服务端搜索工具（模型自主决定何时搜，搜索5元/千次）
  bool webSearch;
  String apiType; // 'openai' or 'claude'
  int rpmLimit; // 每分钟最大请求数（0=不限流；中转站RPM限制用）
  // v679：per-provider参数stash——{providerId: {temperature,maxTokens,formatMode,apiType,rpmLimit}}
  // 切换供应商时旧参数入stash、新参数从stash恢复，参数跟着供应商走不再全局
  Map<String, dynamic> paramStash;
  /// 当前供应商唯一标识：内置=zhipu/deepseek/gemini；自定义=custom/custom2
  String get providerId =>
      useCustom ? (customSlot == 'custom2' ? 'custom2' : 'custom') : provider;
  /// 当前供应商参数入stash（在改参数后/切走前调用）
  void stashParams() {
    paramStash[providerId] = {
      'temperature': temperature,
      'maxTokens': maxTokens,
      'formatMode': formatMode,
      'streamEnabled': streamEnabled,
      'apiType': apiType,
      'rpmLimit': rpmLimit,
    };
  }

  /// 从stash恢复当前供应商参数（切到新供应商时调用；没有→保持现值=首次使用）
  void loadParams() {
    final p = paramStash[providerId];
    if (p is! Map) return;
    if (p['temperature'] != null) temperature = (p['temperature'] as num).toDouble();
    if (p['maxTokens'] != null) maxTokens = p['maxTokens'] as int;
    if (p['formatMode'] != null) formatMode = p['formatMode'] as String;
    if (p['streamEnabled'] != null) streamEnabled = p['streamEnabled'] as bool;
    if (p['apiType'] != null) apiType = p['apiType'] as String;
    if (p['rpmLimit'] != null) rpmLimit = p['rpmLimit'] as int;
  }

  ApiConfig({
    this.useCustom = false,
    this.provider = 'zhipu',
    this.apiKey = '',
    this.model = '',
    Map<String, dynamic>? builtinStash,
    this.apiBase = '',
    this.customApiKey = '',
    this.customModel = '',
    this.custom2ApiKey = '',
    this.custom2ApiBase = '',
    this.custom2Model = '',
    this.customSlot = 'custom',
    this.balanceUrl = '',
    this.customBalanceUrl = '',
    this.custom2BalanceUrl = '',
    this.temperature = 0.3,
    this.maxTokens = 8192,
    this.formatMode = 'compatible',
    this.streamEnabled = true,
    this.webSearch = false,
    this.apiType = 'openai',
    this.rpmLimit = 5,
    Map<String, dynamic>? paramStash,
  }) : builtinStash = builtinStash ?? {},
       paramStash = paramStash ?? {};

  factory ApiConfig.fromJson(Map<String, dynamic> json) {
    return ApiConfig(
      useCustom: json['useCustom'] ?? false,
      provider: json['provider'] ?? 'zhipu',
      apiKey: json['apiKey'] ?? '',
      model: json['model'] ?? '',
      builtinStash: json['builtinStash'] is Map
          ? Map<String, dynamic>.from(json['builtinStash'])
          : {},
      apiBase: json['apiBase'] ?? '',
      customApiKey: json['customApiKey'] ?? '',
      customModel: json['customModel'] ?? '',
      custom2ApiKey: json['custom2ApiKey'] ?? '',
      custom2ApiBase: json['custom2ApiBase'] ?? '',
      custom2Model: json['custom2Model'] ?? '',
      customSlot: json['customSlot'] ?? 'custom',
      balanceUrl: json['balanceUrl'] ?? '',
      customBalanceUrl: json['customBalanceUrl'] ?? '',
      custom2BalanceUrl: json['custom2BalanceUrl'] ?? '',
      temperature: (json['temperature'] ?? 0.3).toDouble(),
      maxTokens: json['maxTokens'] ?? 8192,
      formatMode: json['formatMode'] ?? 'compatible',
      streamEnabled: json['streamEnabled'] ?? true,
      webSearch: json['webSearch'] == true,
      apiType: json['apiType'] ?? 'openai',
      rpmLimit: json['rpmLimit'] ?? 5,
      paramStash: json['paramStash'] is Map
          ? Map<String, dynamic>.from(json['paramStash'])
          : {},
    );
  }

  Map<String, dynamic> toJson() => {
    'useCustom': useCustom,
    'provider': provider,
    'apiKey': apiKey,
    'model': model,
    'apiBase': apiBase,
    'customApiKey': customApiKey,
    'customModel': customModel,
    'custom2ApiKey': custom2ApiKey,
    'custom2ApiBase': custom2ApiBase,
    'custom2Model': custom2Model,
    'customSlot': customSlot,
    if (balanceUrl.isNotEmpty) 'balanceUrl': balanceUrl,
    if (customBalanceUrl.isNotEmpty) 'customBalanceUrl': customBalanceUrl,
    if (custom2BalanceUrl.isNotEmpty) 'custom2BalanceUrl': custom2BalanceUrl,
    'temperature': temperature,
    'maxTokens': maxTokens,
    'formatMode': formatMode,
    'streamEnabled': streamEnabled,
    'webSearch': webSearch,
    'rpmLimit': rpmLimit,
    'apiType': apiType,
    'builtinStash': builtinStash,
    'paramStash': paramStash,
  };

  /// 获取实际生效的API配置
  /// useCustom=false→内置；true→按customSlot选槽（custom/custom2）
  String get effectiveApiKey => !useCustom
      ? apiKey
      : (customSlot == 'custom2' ? custom2ApiKey : customApiKey);
  String get effectiveModel => !useCustom
      ? model
      : (customSlot == 'custom2' ? custom2Model : customModel);

  /// v1930：余额查询网址——擎天空=内置默认；自定义槽=用户填的前缀；
  /// 其它内置提供商不支持（面板不显示输入框）
  String get effectiveBalanceUrl {
    if (!useCustom) {
      return provider == 'qingtian'
          ? (balanceUrl.trim().isNotEmpty ? balanceUrl.trim() : qingtianBalanceUrl)
          : '';
    }
    return (customSlot == 'custom2' ? custom2BalanceUrl : customBalanceUrl).trim();
  }

  /// 内置提供商官方端点（v469 BUILTIN_PROVIDERS对齐+Gemini官方OpenAI兼容层）
  /// v1224：+硅基流动/OpenRouter/公益站×3（公益站默认base相同，允许修改）
  static const Map<String, String> builtinBases = {
    'zhipu': 'https://open.bigmodel.cn/api/paas/v4',
    'deepseek': 'https://api.deepseek.com/v1',
    'gemini': 'https://generativelanguage.googleapis.com/v1beta/openai',
    'siliconflow': 'https://api.siliconflow.cn/v1',
    'openrouter': 'https://openrouter.ai/api/v1',
    'gyz1': 'https://gcli.ggchan.dev/',
    'gyz2': 'https://gcli.ggchan.dev/',
    'gyz3': 'https://gcli.ggchan.dev/',
    'qingtian': 'http://www.qingtian.pro/v1',
  };

  /// v1928：擎天余额查询端点——官方查询页 qingtian.pro/chaxun 同款接口
  /// （GET {base}subscription+usage，Bearer头→总额度/已用，剩余=总-已用；
  /// 旧chaxun-zongzhan端点v1529已废弃）
  static const String qingtianBalanceUrl =
      'https://qingtian.pro/chaxun/api/3000/';

  /// baseUrl允许修改的内置提供商（公益站）：修改值存builtinStash[provider]['baseUrl']
  static const Set<String> editableBaseProviders = {'gyz1', 'gyz2', 'gyz3', 'qingtian'};

  /// 内置提供商显示名（单一事实源：面板chips/摘要/标签统一引用）
  static const Map<String, String> providerLabels = {
    'zhipu': '智谱',
    'deepseek': 'DeepSeek',
    'gemini': 'Gemini',
    'siliconflow': '硅基流动',
    'openrouter': 'OpenRouter',
    'gyz1': '公益站1',
    'gyz2': '公益站2',
    'gyz3': '公益站3',
    'qingtian': '擎天',
  };

  /// 读取指定内置提供商的可编辑baseUrl（公益站用），空=未改过
  String stashBaseUrl(String pid) {
    final saved = builtinStash[pid];
    if (saved is Map) {
      final b = saved['baseUrl'];
      if (b is String && b.isNotEmpty) return b;
    }
    return '';
  }

  String get effectiveApiBase {
    if (useCustom && customSlot == 'custom2') {
      return custom2ApiBase.isNotEmpty ? custom2ApiBase : apiBase;
    }
    if (useCustom && apiBase.isNotEmpty) return apiBase;
    if (editableBaseProviders.contains(provider)) {
      // 公益站：改过用改的，没改用默认（builtinBases）
      final custom = stashBaseUrl(provider);
      return custom.isNotEmpty ? custom : builtinBases[provider]!;
    }
    if (builtinBases.containsKey(provider)) return builtinBases[provider]!;
    return apiBase;
  }

  String get effectiveApiType => useCustom ? apiType : 'openai';
}
