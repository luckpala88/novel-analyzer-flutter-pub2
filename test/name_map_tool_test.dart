import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:novel_analyzer/models/world_book.dart';
import 'package:novel_analyzer/state/app_state.dart';
import 'package:novel_analyzer/services/chat_agent.dart';

AppState make() {
  final st = AppState();
  st.worldBook = WorldBook()
    ..nameMapping = '魏索→陈默（散修主角）\n阿妖→小妖（妖修）';
  return st;
}

void main() {
  // AppState构造会拉起TTSService(AudioPlayer)——platform通道mock（sync_pack同款）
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
  test('get_name_map 返回映射全文+锁定行', () async {
    final st = make()..nameReplaceEnabled = true;
    st.worldBook!.nameMapManual.add('魏索');
    final r = await runTool(st, 'get_name_map', {});
    expect(r.ok, true);
    expect(r.message.contains('魏索→陈默（散修主角）'), true);
    expect(r.message.contains('2行'), true);
    expect(r.message.contains('手动锁定行（重拟右列时不动）：魏索'), true);
    expect(r.message.contains('替换开关：开'), true);
  });

  test('set_name_map add/update/delete/set', () async {
    final st = make();
    var r = await runTool(
        st, 'set_name_map', {'op': 'add', 'from': '老矿头', 'to': '矿叔（老矿工）'});
    expect(r.ok, true);
    expect(st.worldBook!.nameMapping.contains('老矿头→矿叔（老矿工）'), true);
    expect(st.worldBook!.nameMapManual.contains('老矿头'), true); // 锁定
    r = await runTool(st, 'set_name_map',
        {'op': 'update', 'from': '阿妖', 'to': '青妖（妖修同伴）'});
    expect(r.ok, true);
    expect(st.worldBook!.nameMapping.contains('阿妖→青妖（妖修同伴）'), true);
    r = await runTool(st, 'set_name_map', {'op': 'delete', 'from': '老矿头'});
    expect(r.ok, true);
    expect(st.worldBook!.nameMapping.contains('老矿头'), false);
    expect(st.worldBook!.nameMapManual.contains('老矿头'), false);
    r = await runTool(st, 'set_name_map', {'op': 'set', 'text': '魏索→陈默（散修主角）'});
    expect(r.ok, true);
    expect(st.worldBook!.nameMapping, '魏索→陈默（散修主角）');
  });

  test('set_name_map 异常路径', () async {
    final st = make();
    expect((await runTool(st, 'set_name_map', {'op': 'bad'})).ok, false);
    expect((await runTool(st, 'set_name_map', {'op': 'delete', 'from': '不存在'})).ok,
        false);
    expect((await runTool(st, 'set_name_map', {'op': 'set'})).ok, false);
  });
}
