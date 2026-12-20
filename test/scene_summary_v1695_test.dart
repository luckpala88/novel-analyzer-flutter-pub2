// v1695沙盒：场景扫描/分镜prompt结构锁定——随代际演进更新断言
// （v1839扫描六字段+可选金句；v1885拍类=账目·手法双层）
// 注：prompt正文里允许出现旧字段名的"裁决说明"（如"v1839删【场景基调】"），
// 只禁"输出字段指令"形态，故旧字段名不做全文absent断言。
import 'package:flutter_test/flutter_test.dart';
import 'package:novel_analyzer/utils/prompt_builder.dart';
import 'package:novel_analyzer/models/scene.dart';

void main() {
  test('场景扫描prompt=六字段账目结构（v1839定稿）', () {
    final sys = PromptBuilder.buildGlobalSceneSystemPrompt();
    // 六字段必须齐备（v1830七字段，v1839删基调）
    expect(sys, contains('【命题】'));
    expect(sys, contains('【虐点】'));
    expect(sys, contains('【目标】'));
    expect(sys, contains('【希望】'));
    expect(sys, contains('【爽点】'));
    expect(sys, contains('【情节概述】'));
    // 字数硬顶350（v1806放宽档）
    expect(sys, contains('全文≤350字'));
    // 旧字段不再作为输出指令（禁"输出【旧字段】"式指令形态）
    for (final w in ['输出【场景主题】', '输出【场景基调】', '输出【目标动机】',
      '输出【情节思路】', '输出【隐藏信息】', '输出【B故事补偿】']) {
      expect(sys.contains(w), isFalse, reason: '$w 仍以输出指令形态出现');
    }
  });

  test('场景扫描user prompt同步六字段', () {
    final user = PromptBuilder.buildGlobalSceneUserPrompt(
        windowText: '原文', fromChapter: 1, toChapter: 2, prevTail: null);
    expect(user, contains('【情节概述】'));
    expect(user, contains('全文≤350字'));
    expect(user.contains('输出【情节思路】'), isFalse);
    expect(user.contains('输出【隐藏信息】'), isFalse);
    expect(user.contains('输出【B故事补偿】'), isFalse);
    expect(user.contains('输出【目标动机】'), isFalse);
  });

  test('分镜prompt=自含拆镜（不再对照场景概述字段）', () {
    final sys = PromptBuilder.buildShotSystemPrompt(true, false);
    // 旧对照语清零
    expect(sys.contains('场景概述（六字段'), isFalse);
    expect(sys.contains('已给出本场景的字段结构'), isFalse);
    expect(sys.contains('概述里标"无"的字段跳过'), isFalse);
    expect(sys.contains('对照场景概述字段'), isFalse);
  });

  test('分镜prompt零预置（v1698）——账目·手法双层（v1885）', () {
    final sys = PromptBuilder.buildShotSystemPrompt(true, false);
    // 命名规程在位
    expect(sys, contains('零预置'));
    expect(sys, contains('白描'));
    expect(sys, contains('归纳成一个易读的短句'));
    expect(sys, contains('从内容里长出来'));
    // v1700：短句易读令
    expect(sys, contains('主谓完整'));
    expect(sys, contains('缩略词式四字拼接'));
    // v1885：拍类账目·手法双层
    expect(sys, contains('beat_class'));
    expect(sys, contains('账目·手法双层'));
    expect(sys, contains('固定分类层'));
    expect(sys, contains('"beat_class":"虐点（处境设定）·铺垫"'));
    // 细理论标签词清零（账目六分法+手法五分法之外无词表；'异常'自v1813为合法手法段）
    for (final w in ['触底反弹', '认知差', '牺牲交换', '隐藏信息',
      'B故事补偿', '目标动机', '概念库', '八字段']) {
      expect(sys.contains(w), isFalse, reason: '$w 仍预置在分镜系统提示');
    }
    // 输出示例field=内容型命名（非理论标签）
    expect(sys, contains('蹲守即将得手时被搅局1'));
    // 一拍一镜+全覆盖自查保留
    expect(sys, contains('一拍一镜'));
    expect(sys, contains('切片全覆盖自查'));
  });

  test('分镜指令/用户prompt零预置同步（v1885）', () {
    final instr = PromptBuilder.buildShotInstruction(_FakeScene());
    final user = PromptBuilder.buildShotUserPrompt(_FakeScene(), '原文');
    for (final p in [instr, user]) {
      expect(p, contains('易读短句'));
      expect(p, contains('客套话刚出口就被冷脸打断'));
      expect(p, contains('一拍一镜'));
      // v1885：拍类双层同步进指令
      expect(p, contains('beat_class'));
      expect(p, contains('账目·手法双层'));
      expect(p.contains('概念库'), isFalse);
    }
  });

  test('分镜六维（v1699+v1701）——主题并入扣题+拍类双层', () {
    final sys = PromptBuilder.buildShotSystemPrompt(true, false);
    // 六维清单
    expect(sys, contains('六维'));
    // theme维度删除
    expect(sys.contains('theme（v1670分镜主题）'), isFalse);
    expect(sys.contains('命题作文式题目'), isFalse);
    expect(sys.contains('"theme"'), isFalse);
    // 扣题白话化（v1702→v1803命题改名）
    expect(sys, contains('场景命题'));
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
    // 拍类模型序列化（v1701；字符串不透明——v1885双层格式语义在prompt层）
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
