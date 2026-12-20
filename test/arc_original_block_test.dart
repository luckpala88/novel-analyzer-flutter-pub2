// v1745沙盒锁定：三层统一原著输入（弧线分镜页全文）——弧线/场景/分镜三层改编共用
import 'package:flutter_test/flutter_test.dart';
import 'package:novel_analyzer/models/scene.dart';
import 'package:novel_analyzer/utils/prompt_builder.dart';

void main() {
  final mk = (String sum) => Scene.fromJson({
        'name': '峡谷夺猎',
        'chapter_range': '第1-3章',
        'arc_beat_class': '意外+结果',
        'summary': sum,
        'shots': [
          {
            'field': '客套话刚出口就被冷脸打断',
            'beat_class': '意外',
            'theme': '体面被当场戳破',
            'point': '立标尺：先把双方地位差摆出来',
            'plain': '直接写两人吵起来',
            'craft': '用一句客套话被截断来交代强弱',
          },
        ],
      });
  final sum = '【场景主题】强夺争端中靠耍赖全身而退\n【情节概述】魏索被搅局后解开裤带要赖。';

  test('换皮模式：弧线概述+场景概述+分镜拍名（拍类）主题扣题庸笔妙笔全下发', () {
    final out = PromptBuilder.buildArcOriginalBlock(
      arcNumber: 1,
      title: '金手指的觉醒与契约',
      arcSummary: '【弧线主题】觉醒残缺器灵并立下互助契约\n【内容概述】魏索砸罐唤出器灵。',
      scenes: [mk(sum)],
      focusSceneIdx: 0,
    );
    expect(out, contains('觉醒残缺器灵并立下互助契约'));
    expect(out, contains('场景1：峡谷夺猎（第1-3章·意外+结果） ← 本次要改编的场景'));
    expect(out, contains('分镜1：客套话刚出口就被冷脸打断（意外）｜主题：体面被当场戳破'));
    expect(out, contains('扣题：立标尺'));
    expect(out, contains('庸笔：直接写两人吵起来'));
    expect(out, contains('妙笔：用一句客套话'));
    expect(out, contains('以题目为准'));
  });

  test('推演模式：只给题目链，原著概述与分镜内容零暴露', () {
    final out = PromptBuilder.buildArcOriginalBlock(
      arcNumber: 1,
      title: '金手指的觉醒与契约',
      arcSummary: '【弧线主题】觉醒残缺器灵并立下互助契约\n【内容概述】魏索砸罐唤出器灵。',
      scenes: [mk(sum)],
      focusSceneIdx: 0,
      themesOnly: true,
    );
    expect(out, contains('弧线命题：觉醒残缺器灵并立下互助契约'));  // v1805改名：输出链标'弧线命题'（输入存量【弧线主题】回落合法）
    expect(out, contains('场景1：强夺争端中靠耍赖全身而退（意外+结果） ← 本次要改编的场景'));
    expect(out, contains('分镜1镜，拍类顺序：意外'));
    expect(out, isNot(contains('魏索')));
    expect(out, isNot(contains('客套话刚出口')));
    expect(out, isNot(contains('扣题')));
  });
}
