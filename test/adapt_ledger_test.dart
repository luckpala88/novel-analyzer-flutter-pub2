import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:novel_analyzer/models/world_book.dart';
import 'package:novel_analyzer/services/adapt_ledger.dart';
import 'package:novel_analyzer/state/app_state.dart';

/// v1771：改编账本行为锁定——存储随世界书、按弧线快照、条目没了快照即失效、
/// 改编N只看N-1的账（重改编幂等）、前情提要末尾自动带账本块。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  // AppState构造链触发audioplayers初始化——mock掉插件副作用（同log_decouple_test）
  for (final ch in [
    MethodChannel('xyz.luan/audioplayers.global'),
    MethodChannel('xyz.luan/audioplayers.global/events'),
    MethodChannel('xyz.luan/audioplayers'),
  ]) {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(ch, (m) async => null);
  }
  final st = AppState.instance;
  WBEntry e(int n) => WBEntry(
        uid: 'u$n', key: '弧线$n', comment: '弧线$n：标题',
        content: '弧线$n概述：\n【弧线主题】题$n\n【人设】\n甲:散修（定位:主角）\n【伏笔】\n内容:钩子$n',
        arcKey: '$n', disable: false,
      );
  Map<String, dynamic> snap(String name, int last) => {
        'entities': [{'category': '角色', 'name': name, 'state': '欠债一百两', 'lastArc': last}],
        'fore': [{'content': '神秘玉佩来历', 'plantedAt': '场景2', 'status': 'open'}],
      };
  // entries默认const{}不可写（存量设计）——带条目的用例走fromJson拿可变map
  setUp(() => st.worldBook = WorldBook.fromJson({}));

  test('默认账本可写+序列化往返+清派生数据同清', () {
    final wb = WorldBook();
    wb.adaptLedger['3'] = snap('甲', 3); // 默认const{}会在这里抛UnsupportedError
    final back = WorldBook.fromJson(wb.toJson());
    expect(((back.adaptLedger['3'] as Map)['entities'] as List).length, 1);
    back.clearAdaptDerived();
    expect(back.adaptLedger, isEmpty);
    expect(WorldBook.fromJson(WorldBook().toJson()).adaptLedger, isEmpty, reason: '空账本不写盘');
  });

  test('快照读取：条目删了即失效；Before取N之前最近；Latest取最大', () {
    final wb = st.worldBook!;
    wb.entries['1'] = e(1);
    wb.entries['2'] = e(2);
    wb.adaptLedger['1'] = snap('甲', 1);
    wb.adaptLedger['2'] = snap('乙', 2);
    wb.adaptLedger['5'] = snap('丙', 5); // 弧线5无条目=失效快照
    expect(st.adaptLedgerAt(5), isNull);
    expect(st.adaptLedgerLatestNum(), 2);
    expect(st.adaptLedgerBefore(3)!['entities']!.first['name'], '乙');
    expect(st.adaptLedgerBefore(2)!['entities']!.first['name'], '甲', reason: '改编/创作弧线2只看弧线1的账');
    expect(st.adaptLedgerBefore(1), isNull);
    wb.entries.remove('2');
    expect(st.adaptLedgerBefore(3)!['entities']!.first['name'], '甲', reason: '条目2删了→回落弧线1');
    final b = st.adaptLedgerBlock(st.adaptLedgerBefore(2), untilArc: 1);
    expect(b, contains('【改编账本（截至弧线1'));
    expect(b, contains('角色｜甲｜欠债一百两｜弧线1'));
    expect(b, contains('F1. 神秘玉佩来历（场景2种下）'));
  });

  test('前情提要在世界书条目之后自动带账本块（三处调用点同源）', () {
    final wb = st.worldBook!;
    wb.entries['1'] = e(1);
    final noLedger = st.priorAdaptedContext(2);
    expect(noLedger, isNot(contains('改编账本')));
    wb.adaptLedger['1'] = snap('甲', 1);
    final withLedger = st.priorAdaptedContext(2);
    expect(withLedger.indexOf('【弧线1前情】'), lessThan(withLedger.indexOf('【改编账本（截至弧线1')));
    expect(st.priorAdaptedContext(1), '', reason: '弧线1无前情');
  });

  test('对账输入块：去分镜行、保零件', () {
    final block = buildAdaptLedgerBlock('弧线1概述：\n【人设】\n甲:散修\n分镜1：拍名（铺垫）｜主题：x\n【分镜2】y\n场景1：名\n概述：z');
    expect(block, isNot(contains('分镜1')));
    expect(block, isNot(contains('【分镜2】')));
    expect(block, contains('甲:散修'));
    expect(block, contains('概述：z'));
    final long = List.generate(4000, (i) => '行$i内容内容内容内容').join('\n');
    expect(buildAdaptLedgerBlock(long).length, lessThan(17000));
    expect(buildAdaptLedgerBlock(long), contains('（中略）'));
  });
}
