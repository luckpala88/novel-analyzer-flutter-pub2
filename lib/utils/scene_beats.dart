/// v1704：scene_beats写侧归一化——AI输出的键名/形态会漂移
/// （scene|name、beat|beat_class、数组|对象、"场景3：名"前缀、
/// index内嵌文本），统一归一化成（全局场景序号?, 场景名, 拍类）三元组。
/// 序号=主匹配键（数字永不漂移）；名字匹配做剥前缀/尾巴/去空白容错兜底。
library;

class SceneBeatEntry {
  final int? globalIndex;
  final String name;
  final String beat;
  const SceneBeatEntry(this.globalIndex, this.name, this.beat);
}

/// 归一化AI输出的scene_beats：List<Map>标准形态 / Map对象形态 / 键名漂移全容错
List<SceneBeatEntry> normalizeSceneBeats(dynamic raw) {
  final out = <SceneBeatEntry>[];
  if (raw is List) {
    for (final e in raw.whereType<Map>()) {
      final sceneRaw =
          (e['scene'] ?? e['name'] ?? e['scene_name'] ?? '').toString().trim();
      final beat = (e['beat'] ?? e['beat_class'] ?? e['class'] ?? e['拍类'])
          .toString()
          .trim();
      if (beat.isEmpty) continue;
      final idx = int.tryParse((e['index'] ?? '').toString()) ??
          _indexFromText(sceneRaw);
      out.add(SceneBeatEntry(idx, sceneNameFromRaw(sceneRaw), beat));
    }
  } else if (raw is Map) {
    raw.forEach((k, v) {
      final sceneRaw = k.toString().trim();
      final beat = v.toString().trim();
      if (beat.isEmpty || sceneRaw.isEmpty) return;
      out.add(
          SceneBeatEntry(_indexFromText(sceneRaw), sceneNameFromRaw(sceneRaw), beat));
    });
  }
  return out;
}

/// 从"场景3""场景3：xxx"式文本提取全局序号
int? _indexFromText(String v) {
  final m = RegExp(r'场景\s*(\d+)').firstMatch(v) ??
      RegExp(r'^\s*(\d+)\s').firstMatch(v);
  return m == null ? null : int.tryParse(m.group(1)!);
}

/// 剥"场景N："前缀（冒号可缺——"场景3"序号Only形态）、"N "行头、"｜摘要"尾巴、全部空白（jitter容错）
String sceneNameFromRaw(String v) => v
    .replaceFirst(RegExp(r'^场景\s*\d+\s*[：:]?'), '')
    .replaceFirst(RegExp(r'^\d+\s*[：.、]?\s*'), '')
    .split('｜')
    .first
    .split('|')
    .first
    .replaceAll(RegExp(r'\s'), '');
