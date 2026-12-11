/// v739：APP版本号单一来源——txt备注行[模型：…·vN]用
/// ⚠️ 每次发版与pubspec.yaml version同步递增
class AppVersion {
  static const int build = 1766; // 单一版本源（home_page/备注/更新检查都引用这里，防再犯v1217写死事故）
  static const String v = '1766';
}
