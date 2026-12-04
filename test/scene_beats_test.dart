// v1704沙盒锁定：scene_beats解析容错——序号锚定主键+名字容错兜底
// （v1703首版纯名字精确等值匹配，AI照抄清单行"场景1：名｜摘要"带前缀=0命中，
// 拍子链整行不显示，用户01:12实测）。
import 'package:flutter_test/flutter_test.dart';
import 'package:novel_analyzer/utils/scene_beats.dart';

void main() {
  test('标准形态：index+scene+beat', () {
    final r = normalizeSceneBeats([
      {'index': 1, 'scene': '残酷的求学门槛', 'beat': '意外+结果'},
      {'index': 2, 'scene': '虚假的希望与无底深渊', 'beat': '铺垫'},
    ]);
    expect(r.length, 2);
    expect(r[0].globalIndex, 1);
    expect(r[0].name, '残酷的求学门槛');
    expect(r[0].beat, '意外+结果');
  });

  test('v1703事故形态：scene带"场景N："前缀+｜摘要尾巴', () {
    final r = normalizeSceneBeats([
      {'scene': '场景1：残酷的求学门槛｜底层学霸原身在重点高中面试中连环碰壁', 'beat': '意外'},
      {'scene': '场景 2：虚假的希望与无底深渊', 'beat': '对策'},
    ]);
    // index从前缀文本提取
    expect(r[0].globalIndex, 1);
    expect(r[0].name, '残酷的求学门槛');
    expect(r[1].globalIndex, 2);
    expect(r[1].name, '虚假的希望与无底深渊');
  });

  test('序号Only形态（无index键、scene="场景3"）', () {
    final r = normalizeSceneBeats([
      {'scene': '场景3', 'beat': '结果'},
    ]);
    expect(r[0].globalIndex, 3);
    expect(r[0].name, '');
  });

  test('键名漂移容错：name/beat_class', () {
    final r = normalizeSceneBeats([
      {'index': 5, 'name': '体面伪装下的同病相怜', 'beat_class': '铺垫'},
    ]);
    expect(r[0].globalIndex, 5);
    expect(r[0].beat, '铺垫');
  });

  test('对象形态：{"场景名": "拍类"}', () {
    final r = normalizeSceneBeats({
      '残酷的求学门槛': '意外',
      '场景2：虚假的希望与无底深渊': '铺垫',
    });
    expect(r.length, 2);
    expect(r[0].name, '残酷的求学门槛');
    expect(r[0].beat, '意外');
    expect(r[1].globalIndex, 2);
  });

  test('空白容错（jitter）与非法形态', () {
    final r = normalizeSceneBeats([
      {'index': 4, 'scene': '体面伪装下的 同病相怜', 'beat': '意外+对策'},
    ]);
    expect(r[0].name, '体面伪装下的同病相怜'); // 去空白后可匹配原名
    // 空beat丢弃
    expect(normalizeSceneBeats([
      {'index': 1, 'beat': ''}
    ]), isEmpty);
    // null形态
    expect(normalizeSceneBeats(null), isEmpty);
  });

  test('sceneNameFromRaw剥层', () {
    expect(sceneNameFromRaw('场景7：无药可打的炼体课｜第2章'), '无药可打的炼体课');
    expect(sceneNameFromRaw('1 残酷的求学门槛'), '残酷的求学门槛');
    expect(sceneNameFromRaw('绝境中的异界苏醒'), '绝境中的异界苏醒');
  });
}
