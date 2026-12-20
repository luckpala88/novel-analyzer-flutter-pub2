// v1703沙盒：弧线概述结构锁定——随代际演进更新断言
// （v1805【弧线主题】→【弧线命题】；v1857【诉求】拆【虐点】+【目标】；
//  v1885 scene_beats拍类=账目·手法双层）
import 'package:flutter_test/flutter_test.dart';
import 'package:novel_analyzer/utils/prompt_builder.dart';
import 'package:novel_analyzer/models/scene.dart';

void main() {
  test('弧线概述四段式（v1857）——七字段废除', () {
    final sys = PromptBuilder.buildArcStoryPartsSystemPrompt();
    // 四段式在位（v1703两段式→v1779三段式→v1857四段式）
    expect(sys, contains('【弧线命题】'));
    expect(sys, contains('【虐点】'));
    expect(sys, contains('【目标】'));
    expect(sys, contains('【内容概述】'));
    expect(sys, contains('因果链叙事'));
    // 七维演进字段全部清零
    for (final w in [
      '【开端】', '【期望演进】', '【动机演变】', '【压力阶梯】',
      '【信息差演进】', '【B线轨迹】', '【推进驱动】'
    ]) {
      expect(sys.contains(w), isFalse, reason: '$w 仍在弧线概述spec');
    }
    // scene_beats拍类（v1885账目·手法双层）
    expect(sys, contains('scene_beats'));
    expect(sys, contains('场景=弧线的大拍子'));
    expect(sys, contains('铺垫=为弧线后段蓄势'));
    // JSON示例带scene_beats键
    expect(sys, contains('"scene_beats"'));
    // v1885：示例beat=账目段在前
    expect(sys, contains('"beat":"虐点（资源不对等）·事端（被动）+对策"'));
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

  test('arc_beat_class模型序列化（不透透字符串）', () {
    final sc = Scene.fromJson({
      'name': '测试场景',
      'arc_beat_class': '意外+结果',
    });
    expect(sc.arcBeatClass, '意外+结果');
    expect(sc.toJson()['arc_beat_class'], '意外+结果');
    final sc2 = Scene.fromJson({'name': '测试场景2'});
    expect(sc2.arcBeatClass, '');
    expect(sc2.toJson().containsKey('arc_beat_class'), isFalse);
  });
}
