// v1703沙盒锁定：弧线概述两段式（主题+因果链叙事，七维演进字段废除）
// +scene_beats场景拍类（场景=弧线的大拍子，同构定稿）。
import 'package:flutter_test/flutter_test.dart';
import 'package:novel_analyzer/utils/prompt_builder.dart';
import 'package:novel_analyzer/models/scene.dart';

void main() {
  test('弧线概述两段式（v1703）——七字段废除', () {
    final sys = PromptBuilder.buildArcStoryPartsSystemPrompt();
    // 两段式在位
    expect(sys, contains('【弧线主题】'));
    expect(sys, contains('【内容概述】'));
    expect(sys, contains('因果链叙事'));
    // 七维演进字段全部清零
    for (final w in [
      '【开端】', '【期望演进】', '【动机演变】', '【压力阶梯】',
      '【信息差演进】', '【B线轨迹】', '【推进驱动】'
    ]) {
      expect(sys.contains(w), isFalse, reason: '$w 仍在弧线概述spec');
    }
    // scene_beats四分法
    expect(sys, contains('scene_beats'));
    expect(sys, contains('场景=弧线的大拍子'));
    expect(sys, contains('铺垫=为弧线后段蓄势'));
    // JSON示例带scene_beats键
    expect(sys, contains('"scene_beats"'));
  });

  test('全景合并prompt同步（v1703）', () {
    final sys = PromptBuilder.buildArcFullExtractSystemPrompt();
    expect(sys, contains('scene_beats'));
    expect(sys, contains('场景=弧线的大拍子'));
    for (final w in ['【开端】', '【期望演进】', '【压力阶梯】', '【B线轨迹】']) {
      expect(sys.contains(w), isFalse, reason: '$w 仍在全景合并spec');
    }
    expect(sys, contains('"scene_beats"'));
  });

  test('Scene模型arcBeatClass序列化（v1703）', () {
    final sc = Scene.fromJson({'name': '测试场景', 'arc_beat_class': '意外+结果'});
    expect(sc.arcBeatClass, '意外+结果');
    expect(sc.toJson()['arc_beat_class'], '意外+结果');
    // 空值不落键（存量兼容）
    final sc2 = Scene.fromJson({'name': '旧场景'});
    expect(sc2.arcBeatClass, '');
    expect(sc2.toJson().containsKey('arc_beat_class'), isFalse);
  });
}
