import 'dart:async';

/// v1732：任务来源（页面）标记——多页面并发改造
/// TA 15:43/15:52：去掉全局唯一任务限制，允许多页面同时跑任务（唯一限制=不能切书目），
/// 终端默认只显示本页交互信息。
///
/// 机制：页面任务入口用 [TaskScope.run] 包住整条异步链，链内所有日志/请求/终止判断
/// 通过 [current] 读到自己的来源，服务层(api_service/scene_stream)不用逐个调用点传参。
/// 未打标的调用一律归 system（终端所有页面都显示，宁多勿漏）。
class TaskScope {
  static const system = 'system';
  static const home = 'home';
  static const scene = 'scene';
  static const scan = 'scan';
  static const analysis = 'analysis';
  static const adapt = 'adapt';
  static const worldbook = 'worldbook';
  static const writing = 'writing';
  static const prose = 'prose';
  static const chat = 'chat';

  static const _key = #taskScope;

  static String get current => Zone.current[_key] as String? ?? system;

  static R run<R>(String scope, R Function() body) =>
      runZoned(body, zoneValues: {_key: scope});

  /// 终端显示用的中文名
  static String get label => labels[current] ?? current;

  static const labels = <String, String>{
    system: '系统',
    home: '主页',
    scene: '场景',
    scan: '弧线',
    analysis: '分镜',
    adapt: '改续',
    worldbook: '世界',
    writing: '创作',
    prose: '正文',
    chat: '聊天',
  };

  /// 日志是否该在某个页面视图下显示：本页的 + 系统的（系统类全局可见，防漏看报错）
  static bool visible(String logScope, String viewScope, {required bool showAll}) {
    if (showAll) return true;
    if (logScope == system || viewScope == system) return true;
    return logScope == viewScope;
  }
}
