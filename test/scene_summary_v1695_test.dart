// v1695沙盒锁定：场景扫描三字段化（主题+基调+情节概述），分析维度下沉分镜层
// ——场景prompt禁再产出六字段；分镜prompt禁再"对照场景概述字段"。
import 'package:flutter_test/flutter_test.dart';
import 'package:novel_analyzer/utils/prompt_builder.dart';
import 'package:novel_analyzer/models/scene.dart';

void main() {
  test('场景扫描prompt=v1695三字段（主题+基调+情节概述）', () {
    final sys = PromptBuilder.buildGlobalSceneSystemPrompt();
    // 三字段必须齐备
    expect(sys, contains('【场景主题】'));
    expect(sys, contains('【场景基调】'));
    expect(sys, contains('【情节概述】'));
    // 旧四字段必须清零（不再作为场景summary输出字段）
    expect(sys.contains('【目标动机】'), isFalse);
    expect(sys.contains('【情节思路】'), isFalse);
    expect(sys.contains('【隐藏信息】'), isFalse);
    expect(sys.contains('【B故事补偿】'), isFalse);
    // 概述吸收目标动机/B故事叙事
    expect(sys, contains('目标动机与B故事线'));
    expect(sys, contains('不设独立字段'));
    // 字数硬顶300
    expect(sys, contains('summary全文≤300字'));
    // 六字段字样不再出现
    expect(sys.contains('六字段'), isFalse);
  });

  test('场景扫描user prompt同步三字段', () {
    final user = PromptBuilder.buildGlobalSceneUserPrompt(
        windowText: '原文', fromChapter: 1, toChapter: 2, prevTail: null);
    expect(user, contains('【情节概述】'));
    expect(user, contains('全文≤300字'));
    expect(user.contains('【情节思路】'), isFalse);
    expect(user.contains('【隐藏信息】'), isFalse);
    expect(user.contains('【B故事补偿】'), isFalse);
    expect(user.contains('【目标动机】'), isFalse);
  });

  test('分镜prompt=自含拆镜（不再对照场景概述字段）', () {
    final sys = PromptBuilder.buildShotSystemPrompt(true, false);
    // 旧对照语清零
    expect(sys.contains('场景概述（六字段'), isFalse);
    expect(sys.contains('已给出本场景的字段结构'), isFalse);
    expect(sys.contains('概述里标"无"的字段跳过'), isFalse);
    expect(sys.contains('对照场景概述字段'), isFalse);
  });

  test('分镜prompt零预置（v1698）——不暗示任何标签词表', () {
    final sys = PromptBuilder.buildShotSystemPrompt(true, false);
    // 命名规程在位
    expect(sys, contains('零预置'));
    expect(sys, contains('白描'));
    expect(sys, contains('归纳成一个易读的短句'));
    expect(sys, contains('从内容里长出来'));
    // v1700：短句易读令
    expect(sys, contains('主谓完整'));
    expect(sys, contains('缩略词式四字拼接'));
    // v1701：拍类四分法（意外/对策=beat_class分类层合法词，不再全禁）
    expect(sys, contains('beat_class'));
    expect(sys, contains('四大类'));
    expect(sys, contains('固定分类层'));
    expect(sys, contains('"beat_class":"意外"'));
    // 细理论标签词清零（拍类四分法之外无词表）
    for (final w in ['异常', '触底反弹', '认知差', '牺牲交换',
      '隐藏信息', 'B故事补偿', '目标动机', '概念库', '八字段']) {
      expect(sys.contains(w), isFalse, reason: '$w 仍预置在分镜系统提示');
    }
    // 输出示例field=内容型命名（非理论标签）
    expect(sys, contains('蹲守即将得手时被搅局1'));
    // 一拍一镜+全覆盖自查保留
    expect(sys, contains('一拍一镜'));
    expect(sys, contains('切片全覆盖自查'));
  });

  test('分镜指令/用户prompt零预置同步（v1698）', () {
    final instr = PromptBuilder.buildShotInstruction(_FakeScene());
    final user = PromptBuilder.buildShotUserPrompt(_FakeScene(), '原文');
    for (final p in [instr, user]) {
      expect(p, contains('易读短句'));
      expect(p, contains('客套话刚出口就被冷脸打断'));
      expect(p, contains('一拍一镜'));
      // v1701：拍类四分法同步进指令
      expect(p, contains('beat_class'));
      expect(p, contains('铺垫/意外/对策/结果'));
      expect(p.contains('异常N'), isFalse);
      expect(p.contains('概念库'), isFalse);
    }
  });

  test('分镜六维（v1699+v1701）——主题并入扣题+拍类四分法', () {
    final sys = PromptBuilder.buildShotSystemPrompt(true, false);
    // 六维清单
    expect(sys, contains('六维'));
    // theme维度删除
    expect(sys.contains('theme（v1670分镜主题）'), isFalse);
    expect(sys.contains('命题作文式题目'), isFalse);
    expect(sys.contains('"theme"'), isFalse);
    // 扣题白话化（v1702）：哪一点+怎么扣的，工序词头废除
    expect(sys, contains('扣的是**场景主题**的哪一点'));
    expect(sys, contains('一句白话'));
    expect(sys.contains('工序动词'), isFalse);
    expect(sys.contains('立标尺/翻定性'), isFalse);
    // 指令侧同步
    final instr = PromptBuilder.buildShotInstruction(_FakeScene());
    final user = PromptBuilder.buildShotUserPrompt(_FakeScene(), '原文');
    for (final p in [instr, user]) {
      expect(p.contains('theme（分镜主题）'), isFalse);
      expect(p.contains('"theme"'), isFalse);
      expect(p, contains('哪一点'));
    }
    // 拍类模型序列化（v1701）
    final shot = Shot.fromJson({'field': '测试拍', 'beat_class': '意外+对策'});
    expect(shot.beatClass, '意外+对策');
    expect(shot.toJson()['beat_class'], '意外+对策');
  });

  test('分镜指令/用户prompt不再引场景概述字段', () {
    final instr = PromptBuilder.buildShotInstruction(_FakeScene());
    final user = PromptBuilder.buildShotUserPrompt(_FakeScene(), '原文');
    for (final p in [instr, user]) {
      expect(p.contains('对照场景概述字段'), isFalse);
      expect(p.contains('概述标"无"的字段跳过'), isFalse);
      expect(p.contains('概述标\\"无\\"的字段跳过'), isFalse);
    }
  });
}

class _FakeScene {
  String get name => '被打破的日常';
  String get chapterRange => '第1-2章';
}
