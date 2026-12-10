import '../models/chat_session.dart';

/// v1744：聊天会话导出/导入的纯文本编解码（从chat_page抽出来，沙盒可测）
/// 形态：首两行【会话】【导出】抬头 + 每条消息"--- 用户/AI/工具结果 ---"分段
/// 向后兼容：旧导出里工具楼层标的是AI，照旧按AI解析
class ChatIO {
  static final _sep = RegExp(r'^--- (用户|AI|工具结果) ---\s*$', multiLine: true);
  static final _badName = RegExp(r'[\\/:*?"<>|]');

  static String roleName(String role) =>
      role == 'user' ? '用户' : (role == 'tool' ? '工具结果' : 'AI');

  static String build(String title, List<ChatMessage> msgs) {
    final sb = StringBuffer();
    sb.writeln('【会话】$title');
    sb.writeln('【导出】${DateTime.now().toString().substring(0, 19)}');
    for (final m in msgs) {
      sb.writeln('--- ${roleName(m.role)} ---');
      sb.writeln(m.content);
    }
    return sb.toString();
  }

  static String exportFileName(String title) =>
      'chat_${title.replaceAll(_badName, '_')}.txt';

  /// 返回解析出的消息（ts统一取now）；无分隔符=整段作为一条用户消息
  static List<ChatMessage> parse(String content, int nowMs) {
    final msgs = <ChatMessage>[];
    final matches = _sep.allMatches(content).toList();
    if (matches.isEmpty) {
      final body = content.trim();
      if (body.isEmpty) return msgs;
      msgs.add(ChatMessage(role: 'user', content: body, ts: nowMs));
      return msgs;
    }
    for (var i = 0; i < matches.length; i++) {
      final start = matches[i].end;
      final end = i + 1 < matches.length ? matches[i + 1].start : content.length;
      final body = content.substring(start, end).trim();
      if (body.isEmpty) continue;
      final name = matches[i].group(1);
      msgs.add(ChatMessage(
        role: name == '用户' ? 'user' : (name == '工具结果' ? 'tool' : 'assistant'),
        content: body,
        ts: nowMs,
      ));
    }
    return msgs;
  }
}
