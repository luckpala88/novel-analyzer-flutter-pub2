import 'package:flutter_test/flutter_test.dart';
import 'package:novel_analyzer/models/chat_session.dart';
import 'package:novel_analyzer/utils/chat_io.dart';

void main() {
  test('v1744 导出→导入往返：用户/AI/工具楼层角色保真', () {
    final now = DateTime.now().millisecondsSinceEpoch;
    final src = [
      ChatMessage(role: 'user', content: '弧线1怎么改编？', ts: 1),
      ChatMessage(role: 'assistant', content: '我先查一下。', ts: 2),
      ChatMessage(role: 'tool', content: '⚙ 弧线1场景清单…', ts: 3),
      ChatMessage(role: 'assistant', content: '建议按新设定重写场景3。', ts: 4),
    ];
    final out = ChatIO.build('弧线1改编讨论', src);
    final back = ChatIO.parse(out, now);
    expect(back.length, 4);
    for (var i = 0; i < 4; i++) {
      expect(back[i].role, src[i].role, reason: '第$i条角色');
      expect(back[i].content, src[i].content, reason: '第$i条内容');
    }
  });

  test('旧版导出（工具楼层标AI）仍可导入', () {
    final old = '【会话】x\n【导出】2026-12-10 15:00:00\n--- 用户 ---\n你好\n--- AI ---\n⚙ 工具结果\n--- AI ---\n回答';
    final back = ChatIO.parse(old, 0);
    expect(back.map((m) => m.role).toList(), ['user', 'assistant', 'assistant']);
    expect(back[0].content, '你好');
    expect(back[2].content, '回答');
  });

  test('无分隔符=整段一条用户消息；空白内容=空', () {
    expect(ChatIO.parse('随便一段话', 0).single.role, 'user');
    expect(ChatIO.parse('   ', 0), isEmpty);
  });

  test('文件名去掉非法字符', () {
    expect(ChatIO.exportFileName('弧线1/改编:讨论'), 'chat_弧线1_改编_讨论.txt');
  });
}
