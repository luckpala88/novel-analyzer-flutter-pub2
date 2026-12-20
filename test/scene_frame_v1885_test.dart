// v1885沙盒：改编场景框架prompt=五字段账目概述段（TA 13:06：改编与扫描
// 同构，诉求/目标那些不再丢失）+ 拍类账目·手法双层锁
import 'package:flutter_test/flutter_test.dart';
import 'package:novel_analyzer/utils/prompt_builder.dart';

void main() {
  test('单场景框架prompt（有设定）=五字段账目概述段', () {
    final sys = PromptBuilder.buildSceneFrameSystemPrompt(false);
    // 五字段齐备
    expect(sys, contains('【命题】'));
    expect(sys, contains('【虐点】'));
    expect(sys, contains('【目标】'));
    expect(sys, contains('【希望】'));
    expect(sys, contains('【爽点】'));
    expect(sys, contains('【情节概述】'));
    // 仍禁分镜明细
    expect(sys, contains('禁止分镜明细'));
    // 概述硬性要求落到情节概述
    expect(sys, contains('情节概述写300字'));
  });

  test('单场景框架prompt（无设定）=原著逐字搬运不五字段化', () {
    final sys = PromptBuilder.buildSceneFrameSystemPrompt(false,
        hasRequirements: false);
    expect(sys, contains('逐字搬运'));
    expect(sys.contains('【虐点】本场的憋屈'), isFalse);
  });

  test('两步制弧线条目prompt（换皮+推演）=场景框架五字段', () {
    // 换皮/原著模式（buildWBUserPrompt注入链）与推演模式（buildWBDeduceUserPrompt）
    // 两处两步制结构都改为五字段——直接断言prompt_builder源串太多绕，
    // 这里锁推演模式user侧（五参签名）
    final user = PromptBuilder.buildWBDeduceUserPrompt(
      <String, dynamic>{},
      1,
      1,
      '【改编设定】测试',
      <String, dynamic>{},
    );
    expect(user, contains('【命题】'));
    expect(user, contains('【虐点】'));
    expect(user, contains('【目标】'));
    expect(user, contains('【希望】'));
    expect(user, contains('【爽点】'));
    expect(user, contains('【情节概述】'));
  });

  test('分镜拆解prompt=拍类账目·手法双层（v1885）', () {
    final sys = PromptBuilder.buildShotSystemPrompt(true, false);
    // 账目段在前六分法
    expect(sys, contains('账目段六分法'));
    expect(sys, contains('"beat_class":"虐点（处境设定）·铺垫"'));
    expect(sys, contains('"beat_class":"希望（凭借）·对策"'));
    expect(sys, contains('"beat_class":"爽中埋虐·结果"'));
    // 旧形态（手法段在前）示例清零
    expect(sys.contains('"beat_class":"铺垫·虐'), isFalse);
    expect(sys.contains('"beat_class":"对策·希望'), isFalse);
    expect(sys.contains('"beat_class":"结果·爽中埋虐'), isFalse);
  });
}
