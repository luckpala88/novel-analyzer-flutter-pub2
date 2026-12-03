// v1694：场景summary九字段→六字段存量迁移沙盒测试
// 锁定行为：目标动机合并、情节思路吸收压力阶梯/开场/概述退化链、幂等
import 'package:flutter_test/flutter_test.dart';
import 'package:novel_analyzer/state/app_state.dart';

void main() {
  test('v1694 九字段完整迁移为六字段', () {
    const legacy = '【场景主题】被打破的日常\n'
        '【场景基调】荒诞喜剧——世家女把打劫当施舍\n'
        '【开场】面试要求入学前绝育（异常）\n'
        '【外在期望】张羽想通过面试考入名牌高中\n'
        '【深层动机】渴望跨越底层阶级不辜负母亲\n'
        '【压力阶梯】面试要求绝育（异常）→承诺尽快绝育（对策）→简历被扔备选篓（结果）→他校门槛更离谱（意外）→苦读沦为笑话（触底反弹）\n'
        '【隐藏信息】牵挂型：张羽以为有希望，实则已被扔进废纸篓\n'
        '【B故事补偿】母亲发消息宽慰，表示会帮凑手术费\n'
        '【推进驱动】内驱——张羽主动参加多场面试\n'
        '【内容概述】郊区初中全校第一的张羽参加嵩阳高中面试，不料面试官提出绝育等荒诞门槛。\n';
    final out = AppState.migrateSummaryText(legacy);
    expect(out, contains('【目标动机】张羽想通过面试考入名牌高中；渴望跨越底层阶级不辜负母亲'));
    expect(out, contains('【情节思路】面试要求绝育（异常）→承诺尽快绝育（对策）→简历被扔备选篓（结果）→他校门槛更离谱（意外）→苦读沦为笑话（触底反弹）'));
    expect(out, contains('【场景主题】被打破的日常'));
    expect(out, contains('【隐藏信息】'));
    expect(out, contains('【B故事补偿】'));
    // 旧字段全清零
    expect(out.contains('【开场】'), isFalse);
    expect(out.contains('【外在期望】'), isFalse);
    expect(out.contains('【深层动机】'), isFalse);
    expect(out.contains('【压力阶梯】'), isFalse);
    expect(out.contains('【推进驱动】'), isFalse);
    expect(out.contains('【内容概述】'), isFalse);
    // 六字段顺序：主题→基调→目标动机→情节思路→隐藏→B故事
    final iTheme = out.indexOf('【场景主题】');
    final iTone = out.indexOf('【场景基调】');
    final iGoal = out.indexOf('【目标动机】');
    final iPlot = out.indexOf('【情节思路】');
    final iHide = out.indexOf('【隐藏信息】');
    final iB = out.indexOf('【B故事补偿】');
    expect(iTheme < iTone, isTrue);
    expect(iTone < iGoal, isTrue);
    expect(iGoal < iPlot, isTrue);
    expect(iPlot < iHide, isTrue);
    expect(iHide < iB, isTrue);
  });

  test('v1694 幂等——已是新格式不动', () {
    const fresh = '【场景主题】被打破的日常\n'
        '【场景基调】荒诞压抑\n'
        '【目标动机】想考入名校；不辜负母亲\n'
        '【情节思路】面试要求绝育（异常）→承诺绝育（对策）\n'
        '【隐藏信息】无\n'
        '【B故事补偿】无';
    expect(AppState.migrateSummaryText(fresh), fresh);
  });

  test('v1694 期望动机皆无→目标动机写无；压力阶梯无→退化用开场', () {
    const legacy = '【场景主题】日常铺垫\n'
        '【场景基调】温情日常\n'
        '【开场】母亲深夜兼职归家（破常）\n'
        '【外在期望】无\n'
        '【深层动机】无\n'
        '【压力阶梯】无\n'
        '【隐藏信息】无\n'
        '【B故事补偿】母亲端来热汤';
    final out = AppState.migrateSummaryText(legacy);
    expect(out, contains('【目标动机】无'));
    expect(out, contains('【情节思路】母亲深夜兼职归家（破常）'));
    expect(out, contains('【B故事补偿】母亲端来热汤'));
  });
}
