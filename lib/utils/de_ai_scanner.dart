/// v1933：本地AI痕迹扫描——novel-creator-skill humanizer方法论落地（TA 18:24裁决）。
/// 零API成本：词表正则命中+弱化副词密度统计，检出可定位到具体词；
/// 与朱雀模型判色互补（规则=可解释可定位，朱雀=整段判色）。
/// AI味根源=模型倾向选"最说得过去"的表达→文字安全中性可预测；
/// 改法标准：抽象套话→具体细节，状态描述→行动。
library;

class DeAiHit {
  final String word;
  final String reason;
  final int count;
  final List<String> contexts;
  const DeAiHit(this.word, this.reason, this.count, this.contexts);
}

class DeAiScan {
  /// 高频AI词（词, 为什么是AI特征）
  static const List<(String, String)> vocab = [
    ('不禁', '主体性剥夺——直接写角色行动'),
    ('不由自主', '主体性剥夺——改为主动发出行动'),
    ('情不自禁', '主体性剥夺——改为主动发出行动'),
    ('映入眼帘', '陈词滥调视觉过渡——直接写看到了什么'),
    ('心中暗道', '内心独白套话——删除或改为行动'),
    ('暗自思忖', '内心独白套话——删除或改为行动'),
    ('只见', '场景过渡套话——直接切换场景'),
    ('此时此刻', '过渡套话——直接删除'),
    ('嘴角微扬', '微笑套话（AI特征极强）——"他笑了"或删'),
    ('勾起一抹弧度', '微笑套话（AI特征极强）——"他笑了"或删'),
    ('目光如炬', '眼睛描写套话——写眼睛看向哪里'),
    ('目光深邃', '眼睛描写套话——写眼睛看向哪里'),
    ('意义深远', '意义膨胀——写具体后续影响'),
    ('前所未有', '意义膨胀——写具体发生了什么'),
    ('可谓', '意义膨胀——删掉直接陈述'),
    ('未来可期', '通用结论套话——用悬念或行动收尾'),
    ('前途无量', '通用结论套话——用悬念或行动收尾'),
    ('不难看出', '论文式段落开头——段落以行动/感知/对话开头'),
    ('由此可见', '论文式段落开头——段落以行动/感知/对话开头'),
    ('值得注意的是', '论文式段落开头——删除'),
    ('与此同时', '正式语体入侵——改为口语化/行动化'),
    ('于是乎', '正式语体入侵——改为口语化/行动化'),
    ('诚然', '正式语体入侵——删除'),
    ('沉声道', '对话标签膨胀——统一用"说"或删标签'),
    ('缓缓说道', '对话标签膨胀——统一用"说"或删标签'),
    ('淡淡地说', '对话标签膨胀——统一用"说"或删标签'),
  ];

  /// 弱化副词（单个无害，密集=AI特征）
  static const List<String> weakAdverbs = [
    '微微', '淡淡', '缓缓', '轻轻', '悄悄',
    '默默', '暗暗', '隐隐', '渐渐', '徐徐',
  ];

  /// 每千字超过此数量即触发（humanizer规范）
  static const int adverbThresholdPerThousand = 3;

  /// 扫描正文，返回可读报告（空文本返回空串）
  static String scan(String text) {
    if (text.trim().isEmpty) return '';
    final len = text.length;
    final kb = len / 1000;
    final lines = <String>[];
    final bad = <String>[];
    final warn = <String>[];

    // 1. 高频AI词
    final vocabHits = <DeAiHit>[];
    var vocabTotal = 0;
    for (final (w, reason) in vocab) {
      final hits = _findContexts(text, w, 2);
      if (hits.isEmpty) continue;
      vocabHits.add(DeAiHit(w, reason, hits.length, hits));
      vocabTotal += hits.length;
    }
    if (vocabHits.isNotEmpty) {
      bad.add('高频AI词命中 $vocabTotal 处');
      for (final h in vocabHits) {
        lines.add('🔴 「${h.word}」×${h.count}（${h.reason}）');
        for (final c in h.contexts) {
          lines.add('    …$c…');
        }
      }
    }

    // 2. 弱化副词密度
    final advHits = <String, List<String>>{};
    var advTotal = 0;
    for (final a in weakAdverbs) {
      final hits = _findContexts(text, a, 2);
      if (hits.isEmpty) continue;
      advHits[a] = hits;
      advTotal += hits.length;
    }
    final density = kb > 0 ? advTotal / kb : 0.0;
    final over = density > adverbThresholdPerThousand;
    if (advTotal > 0) {
      final msg = '弱化副词 $advTotal 个（每千字${density.toStringAsFixed(1)}，'
          '阈值$adverbThresholdPerThousand${over ? '=超标' : '内'}）';
      (over ? bad : warn).add(msg);
      lines.add(
          '${over ? '🔴' : '🟡'} $msg——Top：${advHits.entries.map((e) => '${e.key}×${e.value.length}').take(4).join(' ')}');
    }

    // 3. 比喻密度（仿佛/宛如/宛若 每千字>1.5=过多）
    var simiTotal = 0;
    for (final w in ['仿佛', '宛如', '宛若']) {
      simiTotal += RegExp(w).allMatches(text).length;
    }
    final simiDensity = kb > 0 ? simiTotal / kb : 0.0;
    if (simiTotal > 0 && simiDensity > 1.5) {
      bad.add('比喻过多 $simiTotal 处（每千字${simiDensity.toStringAsFixed(1)}）');
      lines.add('🔴 比喻（仿佛/宛如）$simiTotal 处——每千字'
          '${simiDensity.toStringAsFixed(1)}，超过1.5=过多，用具体感知替代');
    }

    // 4. 正式语体补充词
    final formal = <String, int>{};
    for (final w in ['因而', '一方面', '从而', '固然']) {
      final n = RegExp(RegExp.escape(w)).allMatches(text).length;
      if (n > 0) formal[w] = n;
    }
    if (formal.isNotEmpty) {
      warn.add('正式语体词 ${formal.entries.map((e) => '${e.key}×${e.value}').join(' ')}');
      lines.add('🟡 正式语体入侵：${formal.entries.map((e) => '${e.key}×${e.value}').join(' ')}');
    }

    // 5. 章末通用结论套话（最后200字）
    final tail = text.substring(
        text.length > 200 ? text.length - 200 : 0);
    for (final w in ['充满希望', '未来可期', '前途无量', '崭新的篇章']) {
      if (tail.contains(w)) {
        warn.add('结尾套话「$w」');
        lines.add('🟡 章末200字出现通用结论「$w」——改用悬念/未解决冲突/下一步行动收尾');
        break;
      }
    }

    // 汇总
    final head = StringBuffer('📖 AI痕迹扫描（${text.length}字）');
    if (bad.isEmpty && warn.isEmpty) {
      head.write('——🟢 未命中词表问题项');
    } else {
      head.write(bad.isEmpty ? '' : '——🔴 ${bad.length}项超标');
      head.write(warn.isEmpty ? '' : '（另${warn.length}项提醒）');
    }
    return '$head\n${lines.join('\n')}'
        '${lines.isEmpty ? '' : '\n\n改法标准：抽象套话→具体细节；状态描述→行动'}';
  }

  /// 找词全部出现位置+上下文（每个词最多取maxCtx处示例）
  static List<String> _findContexts(String text, String word, int maxCtx) {
    final out = <String>[];
    var start = 0;
    while (true) {
      final i = text.indexOf(word, start);
      if (i < 0) break;
      final a = i > 18 ? i - 18 : 0;
      final b = (i + word.length + 18) > text.length
          ? text.length
          : i + word.length + 18;
      final ctx = text
          .substring(a, b)
          .replaceAll('\n', ' ')
          .trim();
      out.add(ctx);
      if (out.length >= maxCtx) break;
      start = i + word.length;
    }
    return out;
  }
}
