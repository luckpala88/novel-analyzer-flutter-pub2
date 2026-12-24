import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:novel_analyzer/models/world_book.dart';
import 'package:novel_analyzer/state/app_state.dart';
import 'package:novel_analyzer/services/chat_agent.dart';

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
  AppState make() {
    final st = AppState();
    st.worldBook = WorldBook(entries: {});
    st.worldBook!.entries['a1'] = WBEntry(
        uid: 'a1',
        key: '李大开',
        comment: '弧线1',
        content: '【弧线命题】垂暮穿越者的聚财求仙\n【虐点】年过半百仍一事无成\n【目标】借青楼聚仙财');
    st.worldBook!.entries['a2'] = WBEntry(
        uid: 'a2', key: '假僧', comment: '场景2', content: '开场：假僧讨彩头');
    return st;
  }

  test('get_wb_entry 列清单/读全文/候选', () async {
    final st = make();
    var r = await runTool(st, 'get_wb_entry', {});
    expect(r.ok, true);
    expect(r.message.contains('2条'), true);
    r = await runTool(st, 'get_wb_entry', {'name': '弧线1'});
    expect(r.ok, true);
    expect(r.message.contains('【虐点】年过半百仍一事无成'), true);
    r = await runTool(st, 'get_wb_entry', {'name': '场景'});
    expect(r.ok, true); // 模糊只命中「场景2」一条=直接返回全文
    r = await runTool(st, 'get_wb_entry', {'name': '不存在的条目'});
    expect(r.ok, false);
    expect(r.message.contains('现有条目'), true);
  });

  test('edit_wb_entry replace 唯一命中才动手', () async {
    final st = make();
    var r = await runTool(st, 'edit_wb_entry', {
      'name': '弧线1',
      'op': 'replace',
      'find': '年过半百仍一事无成',
      'replace': '年过半百仍靠猎妖糊口',
    });
    expect(r.ok, true);
    expect(st.worldBook!.entries['a1']!.content.contains('靠猎妖糊口'), true);
    // 多命中拒绝
    r = await runTool(st, 'edit_wb_entry', {
      'name': '弧线1',
      'op': 'replace',
      'find': '聚',
      'replace': 'X',
    });
    expect(r.ok, false);
    expect(st.worldBook!.entries['a1']!.content.contains('聚财'), true);
    // 零命中拒绝
    r = await runTool(st, 'edit_wb_entry', {
      'name': '弧线1',
      'find': '查无此句',
      'replace': 'Y',
    });
    expect(r.ok, false);
    // 歧义条目名拒绝
    r = await runTool(st, 'edit_wb_entry', {
      'name': '场景',
      'find': '开场',
      'replace': 'Z',
    });
    expect(r.ok, true); // 场景 只命中1条（场景2）
  });

  test('edit_wb_entry append与set_comment', () async {
    final st = make();
    var r = await runTool(st, 'edit_wb_entry', {
      'name': '场景2',
      'op': 'append',
      'text': '【拍类】虐点·铺垫',
    });
    expect(r.ok, true);
    expect(st.worldBook!.entries['a2']!.content.endsWith('【拍类】虐点·铺垫'), true);
    r = await runTool(st, 'edit_wb_entry', {
      'name': '场景2',
      'op': 'set_comment',
      'text': '场景2：青楼开业',
    });
    expect(r.ok, true);
    expect(st.worldBook!.entries['a2']!.comment, '场景2：青楼开业');
  });
}
