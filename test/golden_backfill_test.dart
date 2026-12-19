import 'package:flutter_test/flutter_test.dart';
import 'package:novel_analyzer/utils/prompt_builder.dart';
import 'package:novel_analyzer/services/scene_stream.dart';

/// v1874：补扫金句——prompt定义锁定 + v1877b批量与JSON残留清洗单测
void main() {
  test('补扫金句prompt含v1831定义与纪律（v1877b批量）', () {
    final sys = PromptBuilder.buildGoldenLineBackfillSystemPrompt();
    expect(sys, contains('多个场景'));
    expect(sys, contains('台词/旁白/内心独白'));
    expect(sys, contains('照抄原文'));
    expect(sys, contains('签名档'));
    expect(sys, contains('禁把一个场景的金句安到另一个场景头上'));
    expect(sys, contains('只输出JSON'));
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

  test('cleanGoldenLine剥JSON残留（v1877b，TA 06:01截图实锤）', () {
    // 字面\n转义还原为真换行
    final esc = cleanGoldenLine('"第一行\\n第二行"');
    expect(esc, contains('\n'));
    expect(esc, isNot(contains(r'\n')));
    // 首尾包裹引号剥离（英文双引/中文弯引/直角引）
    expect(esc, isNot(startsWith('"')));
    expect(esc, '第一行\n第二行');
    expect(cleanGoldenLine('“中文弯引内容”'), '中文弯引内容');
    expect(cleanGoldenLine('「直角引内容」'), '直角引内容');
    // 纯"无"与围栏/标签残留
    expect(cleanGoldenLine('无'), '无');
    expect(cleanGoldenLine('```\n金句内容\n```'), '金句内容');
    expect(cleanGoldenLine('【金句】：内容'), '内容');
    // 正文内的中文引号保留（照抄原文纪律）
    expect(cleanGoldenLine('他说"不行"就走了'), '他说"不行"就走了');
    // 转义引号还原
    expect(cleanGoldenLine(r'他说\"不行\"就走了'), '他说"不行"就走了');
  });
}
