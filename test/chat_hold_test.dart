// v1766：聊天记录"未加载禁止写盘"行为锁定
// 事故：安全模式/大文件跳过加载→内存空列表→一动聊天saveChatSessions就把磁盘旧记录覆盖
// （TA 12-11云包100M+→80M嫌疑）
import 'dart:convert';
import 'dart:io';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:novel_analyzer/models/chat_session.dart';
import 'package:novel_analyzer/state/app_state.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  // AppState单例构造会拉起TTS插件通道——沙盒里没有安卓实现，打桩
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(
          const MethodChannel('xyz.luan/audioplayers.global'),
          (call) async => null);
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(
          const MethodChannel('xyz.luan/audioplayers'),
          (call) async => null);

  test('未加载时保存不落盘；加载后恢复落盘', () async {
    final st = AppState.instance;
    final dir = await Directory.systemTemp.createTemp('chathold');
    st.storage.forTest(dir, book: '测试书');
    const rel = 'books/测试书/chat_sessions.json';

    // 盘上放一条"旧记录"
    final old = ChatSession(
        id: 'old1', title: '旧会话', messages: [], createdAt: 1);
    st.storage.writeFile(rel, jsonEncode([old.toJson()]));
    final before = File('${dir.path}/$rel').readAsStringSync();
    expect(before.contains('旧会话'), isTrue);

    // 跳过加载（安全模式/解析中）→ 新建会话触发保存 → 盘上文件必须原样
    st.chatSessions = [];
    st.chatHoldUnloaded = true;
    st.newChatSession();
    expect(File('${dir.path}/$rel').readAsStringSync(), before,
        reason: '未加载状态写盘=覆盖旧聊天记录');

    // 正常加载 → 恢复保存
    st.loadChatSessions();
    expect(st.chatHoldUnloaded, isFalse);
    expect(st.chatSessions.map((s) => s.id), contains('old1'));
    st.newChatSession();
    final after = File('${dir.path}/$rel').readAsStringSync();
    expect(after.contains('旧会话'), isTrue, reason: '旧记录保留');
    expect(after != before, isTrue, reason: '新会话已落盘');
    expect(after.contains('新会话'), isTrue);
  });
}
