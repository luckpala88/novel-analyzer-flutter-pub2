// v1750沙盒锁定：场景框架裸"概述"归一（TA截图：概述整段掉进分镜折叠区）
import 'package:flutter_test/flutter_test.dart';
import 'package:novel_analyzer/utils/prompt_builder.dart';

void main() {
  test('裸概述+多行正文并成一行，到分镜行为止', () {
    final out = PromptBuilder.normalizeSceneOverview(
      '弧线1概述：甲。\n场景1：看热闹（第1章）\n【场景主题】看热闹\n概述\n\n在东关晨市，合租摊位。'
      '\n丁小丁拿真品忽悠。\n\n银衫美女付了灵石。\n分镜1：客套（意外）\n  扣题：立标尺',
    );
    expect(
      out,
      '弧线1概述：甲。\n场景1：看热闹（第1章）\n【场景主题】看热闹\n概述：在东关晨市，合租摊位。'
      '丁小丁拿真品忽悠。银衫美女付了灵石。\n分镜1：客套（意外）\n  扣题：立标尺',
    );
  });

  test('正常"概述：正文"与无概述的原样返回', () {
    const a = '场景1：甲（第1章）\n概述：正文一句。\n分镜1：x';
    expect(PromptBuilder.normalizeSceneOverview(a), a);
    const b = '弧线1概述：甲';
    expect(PromptBuilder.normalizeSceneOverview(b), b);
  });
}
