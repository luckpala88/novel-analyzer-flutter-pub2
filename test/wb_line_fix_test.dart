import 'package:flutter_test/flutter_test.dart';
import 'package:novel_analyzer/widgets/v119_ui.dart';

void main() {
  test('wbLineFix 人设名单逐个换行且不粘角色详情', () {
    final out = wbLineFix('陆志星（主角） 残魂老头（盟友） 阿kiang（盟友）陆志星:枕流城散修,修为二层；性格精明。与阿kiang是损友。');
    final lines = out.split('\n');
    expect(lines.length, 4);
    expect(lines[0], '陆志星（主角）');
    expect(lines[3], '陆志星:枕流城散修,修为二层；性格精明。与阿kiang是损友。');
    // 正文里的（定位:主角）不被误切
    expect(wbLineFix('……脸色偏黑（定位:主角）。性格市井精明'), '……脸色偏黑（定位:主角）。性格市井精明');
  });
  test('wbLineFix 功能行独立', () {
    final out = wbLineFix('可用三次）。✳ 功能抽象/Abstract：建立生存压力,为翻身提供标尺。');
    final lines = out.split('\n');
    expect(lines.length, 2);
    expect(lines[1], startsWith('✳ 功能抽象/Abstract：'));
    final out2 = wbLineFix('[经济体系] 货币为灵石，物价翻倍。功能：确立交易尺度');
    expect(out2.split('\n').length, 2);
    expect(out2.split('\n')[1], '功能：确立交易尺度');
  });
  test('wbLineFix 分镜六维逐维换行', () {
    final out = wbLineFix('分镜1：一人一狗相声扯淡（铺垫）｜主题：市井生态｜扣题：铺垫看热闹｜庸笔：旁白说明｜妙笔：伏笔埋下');
    final lines = out.split('\n');
    expect(lines.length, 5);
    expect(lines[1], '　｜主题：市井生态');
    expect(lines[4], '　｜妙笔：伏笔埋下');
  });
  test('wbLineFix 账本行与普通文本不受影响', () {
    const t = '铁钳｜在魏索手里｜更新于弧线1';
    expect(wbLineFix(t), t);
    const n = '【内容概述】魏索被骗十三颗灵石。';
    expect(wbLineFix(n), n);
  });
}
