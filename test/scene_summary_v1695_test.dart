// v1695沙盒锁定：场景扫描三字段化（主题+基调+情节概述），分析维度下沉分镜层
// ——场景prompt禁再产出六字段；分镜prompt禁再"对照场景概述字段"。
import 'package:flutter_test/flutter_test.dart';
import 'package:novel_analyzer/utils/prompt_builder.dart';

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
    // 拆镜依据自含化声明
    expect(sys, contains('分析维度下沉分镜层'));
    // 旧对照语清零
    expect(sys.contains('场景概述（六字段'), isFalse);
    expect(sys.contains('已给出本场景的字段结构'), isFalse);
    expect(sys.contains('概述里标"无"的字段跳过'), isFalse);
    // 节拍标签清单保留（分镜层职责）
    expect(sys, contains('隐藏信息'));
    expect(sys, contains('B故事补偿'));
    expect(sys, contains('触底反弹'));
    // 意外vs异常判定保留
    expect(sys, contains('进程被外来因素中断'));
  });

  test('分镜概念库（v1696）——定义+判例+命名规程齐备', () {
    final sys = PromptBuilder.buildShotSystemPrompt(true, false);
    // 概念库段在位
    expect(sys, contains('## 概念库'));
    // 12概念每个都有定义句（＝号定义形态）
    for (final c in ['异常＝', '意外＝', '对策＝', '结果＝', '触底反弹＝', '铺垫＝',
      '认知差＝', '反转＝', '牺牲交换＝', '目标动机＝', '隐藏信息＝', 'B故事补偿＝']) {
      expect(sys, contains(c), reason: '$c 定义缺失');
    }
    // 命名规程：先白描再贴标签+库是底不是顶
    expect(sys, contains('白描'));
    expect(sys, contains('库是底不是顶'));
    expect(sys, contains('自创准确名'));
    // 本体说明：标签=对作者编排动作的命名
    expect(sys, contains('对作者编排动作的命名'));
  });

  test('意外定义拓宽+开场反默认贴异常（v1697）', () {
    final sys = PromptBuilder.buildShotSystemPrompt(true, false);
    // 意外=出乎主角或读者意料的事件（不限于阻力，意料之外的帮助/机遇也算）
    expect(sys, contains('出乎主角或读者意料的事件'));
    expect(sys, contains('不限于阻力'));
    expect(sys, contains('意料之外的帮助'));
    // 开场反默认贴异常警告
    expect(sys, contains('开场不默认贴异常'));
    // 意料之外的判例（帮助也是意外）
    expect(sys, contains('反而替他解决了妖兽'));
    // 两条拆镜指令同步
    final instr = PromptBuilder.buildShotInstruction(_FakeScene());
    final user = PromptBuilder.buildShotUserPrompt(_FakeScene(), '原文');
    for (final p in [instr, user]) {
      expect(p, contains('出乎主角或读者意料的事件=意外'));
      expect(p, contains('开场不默认贴异常'));
    }
  });

  test('分镜指令/用户prompt带概念库指引（v1696）', () {
    final instr = PromptBuilder.buildShotInstruction(_FakeScene());
    final user = PromptBuilder.buildShotUserPrompt(_FakeScene(), '原文');
    for (final p in [instr, user]) {
      expect(p, contains('铺垫N'));
      expect(p, contains('认知差N'));
      expect(p, contains('概念库与定义见系统提示'));
      expect(p, contains('自创准确名'));
    }
  });

  test('分镜指令/用户prompt不再引场景概述字段', () {
    final instr = PromptBuilder.buildShotInstruction(_FakeScene());
    final user = PromptBuilder.buildShotUserPrompt(_FakeScene(), '原文');
    for (final p in [instr, user]) {
      expect(p, contains('标签直接从正文自判'));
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
