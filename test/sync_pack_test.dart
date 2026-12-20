// v1688沙盒：实证云同步打包链——chat_sessions.json（v1664清单）与根目录
// 作家档案 styles.json/writer_style.selected（v1688补）真的进包；
// unpackSyncData写回：书目录聊天+根目录档案路径正确。
// 背景：TA 12-03 01:08实测恢复无聊天记录/作家档案，v1664修复后从未实证。
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:novel_analyzer/state/app_state.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  for (final ch in const [
    MethodChannel('xyz.luan/audioplayers.global'),
    MethodChannel('xyz.luan/audioplayers.global/events'),
    MethodChannel('xyz.luan/audioplayers'),
  ]) {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(ch, (m) async => null);
  }
  SharedPreferences.setMockInitialValues({});

  test('packageSyncChunks块尺寸硬顶：书界缓冲+大书切片不产生超限块（v1880b修413）', () async {
    final dir = await Directory.systemTemp.createTemp('sync_chunk_test');
    // 两本书：第一本编码后≈10.5M字符（卡在块界留残留），第二本≈15M字符
    // （emitBig大切片）——旧版emit写入后才查溢出=书界残留+10M整块
    // 拼同块，块可达~20M字符（TA 10:58实测块6=20.8M字符53.7MB→413）
    String bigContent(int chars) {
      // 构造近似chars长的合法JSON文本（重复键值）
      final buf = StringBuffer('[');
      var i = 0;
      while (buf.length < chars - 2) {
        buf.write('"第${i}章：${"妖" * 200}",');
        i++;
      }
      buf.write(']');
      return buf.toString();
    }

    for (final spec in [('切界书A', 10 * 1024 * 1024 + 500000),
                        ('大书B', 15 * 1024 * 1024)]) {
      final bookDir = Directory('${dir.path}/books/${spec.$1}');
      bookDir.createSync(recursive: true);
      File('${bookDir.path}/chapters.json')
          .writeAsStringSync(bigContent(spec.$2));
    }

    final st = AppState();
    st.storage.forTest(dir, book: '切界书A');
    st.bookList
      ..clear()
      ..addAll(['切界书A', '大书B']);
    final chunks = await st.packageSyncChunks(
      includeGlobal: false,
      onLog: (_) {},
    );
    expect(chunks.isNotEmpty, isTrue);
    const cap = 10 * 1024 * 1024;
    for (var i = 0; i < chunks.length; i++) {
      expect(chunks[i].length <= cap + 64,
          true,
          reason: '块${i + 1}=${chunks[i].length}字符，超chunkChars硬顶'
              '（旧版书界残留+整块切片=块翻倍→53MB字节413）');
    }
    // 内容完整性：拼回后仍是合法JSON且两本书都在
    final joined = chunks.join();
    final pkg = jsonDecode(joined) as Map<String, dynamic>;
    final books = pkg['books'] as Map<String, dynamic>;
    expect(books.containsKey('切界书A'), isTrue);
    expect(books.containsKey('大书B'), isTrue);
    dir.deleteSync(recursive: true);
  });

  test('packageSyncData打包：聊天记录+根目录作家档案进包；unpack写回路径正确',
      () async {
    final dir = await Directory.systemTemp.createTemp('sync_pack_test');
    final bookDir = Directory('${dir.path}/books/测试书');
    bookDir.createSync(recursive: true);
    File('${bookDir.path}/chat_sessions.json')
        .writeAsStringSync('[{"id":"s1","title":"t","messages":[]}]');
    File('${bookDir.path}/chapters.json').writeAsStringSync('{}');
    // 根目录作家档案（v1688修复目标——不带bookPath）
    File('${dir.path}/styles.json')
        .writeAsStringSync('[{"name":"鲁迅","content":"冷峻白描","updatedAt":"x"}]');
    File('${dir.path}/writer_style.selected').writeAsStringSync('鲁迅');
    // global段对照
    Directory('${dir.path}/global').createSync(recursive: true);
    File('${dir.path}/global/chat_api.json').writeAsStringSync('{}');

    final st = AppState();
    st.storage.forTest(dir, book: '测试书');
    st.bookList.add('测试书');

    // ---- 打包 ----
    final pkgStr = await st.packageSyncData();
    final pkg = jsonDecode(pkgStr) as Map<String, dynamic>;
    final books = pkg['books'] as Map<String, dynamic>;
    final bookData = books['测试书'] as Map<String, dynamic>;
    expect(bookData['chat_sessions.json'], isNotNull,
        reason: 'v1664清单：聊天记录必须进包（书目录内）');
    final global = pkg['global'] as Map<String, dynamic>;
    expect(global['styles.json'], isNotNull,
        reason: 'v1688：根目录styles.json必须进包');
    expect(global['writer_style.selected'], '鲁迅',
        reason: 'v1688：选中作家必须进包');
    expect(global['chat_api.json'], isNotNull, reason: 'global目录照旧');

    // ---- 清盘后恢复 ----
    File('${bookDir.path}/chat_sessions.json').deleteSync();
    File('${dir.path}/styles.json').deleteSync();
    File('${dir.path}/writer_style.selected').deleteSync();
    final n = await st.unpackSyncData(pkgStr);
    expect(n, 1, reason: '恢复1本书');
    expect(File('${bookDir.path}/chat_sessions.json').existsSync(), isTrue,
        reason: '聊天记录写回书目录');
    expect(File('${dir.path}/styles.json').existsSync(), isTrue,
        reason: '作家档案写回根目录（非global/子目录）');
    expect(File('${dir.path}/writer_style.selected').readAsStringSync(), '鲁迅',
        reason: '选中作家写回根目录');
    // global段API配置不落根目录
    expect(File('${dir.path}/global/chat_api.json').existsSync(), isTrue,
        reason: 'global目录文件仍写global/');

    // ---- 恢复后内存刷新 ----
    expect(st.styleProfiles.isNotEmpty, isTrue, reason: '档案已重读进内存');
    expect(st.selectedWriterStyle, '鲁迅', reason: '选中作家已重读');

    dir.deleteSync(recursive: true);
  });
}
