import 'package:flutter_test/flutter_test.dart';
import 'package:novel_analyzer/utils/prompt_builder.dart';

/// v1736：命题抽取——同一道题写不同的作文（改编设定没改主题→按原著主题）
void main() {
  test('从概述首行抽主题；无主题=空串', () {
    expect(PromptBuilder.themeOf('【弧线主题】金手指的觉醒与契约\n【内容概述】……'), '金手指的觉醒与契约');
    expect(PromptBuilder.themeOf('【场景主题】被打破的日常\n【场景基调】……'), '被打破的日常');
    expect(PromptBuilder.themeOf('【场景基调】热血\n【情节概述】xx'), '');
    expect(PromptBuilder.themeOf(''), '');
    expect(PromptBuilder.themeOf('【场景主题】'), '');
  });
}
