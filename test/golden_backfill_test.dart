import 'package:flutter_test/flutter_test.dart';
import 'package:novel_analyzer/utils/prompt_builder.dart';

/// v1874：补扫金句——prompt定义锁定（金句定义/照抄纪律/无金句出口/不净化）
void main() {
  test('补扫金句prompt含v1831定义与纪律', () {
    final sys = PromptBuilder.buildGoldenLineBackfillSystemPrompt();
    expect(sys, contains('台词/旁白/内心独白'));
    expect(sys, contains('照抄原文'));
    expect(sys, contains('签名档'));
    expect(sys, contains('无'));
    final user = PromptBuilder.buildGoldenLineBackfillUserPrompt(
      sceneNo: 3,
      name: '遇袭索赔',
      summary: '【命题】测试\n【情节概述】x',
      src: '原文内容……',
    );
    expect(user, contains('场景3「遇袭索赔」'));
    expect(user, contains('场景概述'));
    expect(user, contains('场景原文'));
    expect(user, contains('没有就输出：无'));
  });

  test('场景扫描prompt金句为末尾必检（v1874升级）', () {
    final sys = PromptBuilder.buildGlobalSceneSystemPrompt();
    expect(sys, contains('末尾【金句】必检'));
    expect(sys, contains('不计入字数'));
    final user = PromptBuilder.buildGlobalSceneUserPrompt(
      windowText: 'x',
      fromChapter: 1,
      toChapter: 2,
    );
    expect(user, contains('【金句】末尾必检'));
    expect(user, contains('不计入字数'));
  });

  test('改编端注入金句模仿令', () {
    final frame = PromptBuilder.buildSceneFrameSystemPrompt(true);
    expect(frame, contains('金句模仿令'));
    expect(frame, contains('原句引用'));
    expect(frame, contains('禁硬凑'));
  });
}
