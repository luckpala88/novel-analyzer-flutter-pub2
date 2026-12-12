import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:novel_analyzer/models/world_book.dart';
import 'package:novel_analyzer/services/adapt_ledger.dart';
import 'package:novel_analyzer/state/app_state.dart';
import 'package:novel_analyzer/widgets/ledger_dialog.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// v1774：账本弹层A-/A+——正文随倍率放大，头部按钮不被缩放；两个账本共用倍率并落盘
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  for (final ch in [
    'xyz.luan/audioplayers.global',
    'xyz.luan/audioplayers.global/events',
    'xyz.luan/audioplayers',
  ]) {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(MethodChannel(ch), (m) async => null);
  }
  const snapEntity = {'category': '角色', 'name': '魏索', 'state': '欠灵石一百', 'lastArc': 3};

  double effSize(WidgetTester tester, String text) {
    final f = find.textContaining(text).first;
    final t = tester.widget<Text>(f);
    return (t.style?.fontSize ?? 14) * MediaQuery.textScalerOf(tester.element(f)).scale(1);
  }

  Future<void> open(WidgetTester tester, void Function(BuildContext) show) async {
    await tester.pumpWidget(MaterialApp(home: Builder(
      builder: (c) => TextButton(onPressed: () => show(c), child: const Text('open')),
    )));
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
  }

  testWidgets('分析侧账本：A+后正文放大，头部不放大，倍率落盘', (tester) async {
    SharedPreferences.setMockInitialValues({});
    await open(tester, (c) => showStateLedger(c, AppState.instance, snapshot: [snapEntity]));
    final before = effSize(tester, '欠灵石一百');
    await tester.tap(find.text('A+'));
    await tester.pumpAndSettle();
    expect(effSize(tester, '欠灵石一百'), greaterThan(before * 1.05));
    expect(MediaQuery.textScalerOf(tester.element(find.text('复制'))).scale(1), closeTo(1.0, 0.001),
        reason: '头部在缩放子树外');
    final p = await SharedPreferences.getInstance();
    expect(p.getDouble('font_scale_ledger'), 1.1);
  });

  testWidgets('改编账本：沿用同一倍率，A-后正文变小', (tester) async {
    final st = AppState.instance;
    final wb = WorldBook.fromJson({});
    wb.entries['u1'] = WBEntry(uid: 'u1', key: '弧线1', comment: '弧线1：题', content: 'x', arcKey: '1', disable: false);
    wb.adaptLedger['1'] = {
      'entities': [snapEntity],
      'fore': [{'content': '玉佩来历', 'plantedAt': '场景2', 'status': 'open'}],
    };
    st.worldBook = wb;
    SharedPreferences.setMockInitialValues({'flutter.font_scale_ledger': 1.3});
    await open(tester, (c) => showAdaptLedger(c, st));
    final before = effSize(tester, '欠灵石一百');
    await tester.tap(find.text('A-'));
    await tester.pumpAndSettle();
    final after = effSize(tester, '欠灵石一百');
    expect(after, lessThan(before));
    expect(after / before, closeTo(1.2 / 1.3, 0.02), reason: '1.3→1.2');
    final p = await SharedPreferences.getInstance();
    expect(p.getDouble('font_scale_ledger'), 1.2);
  });
}
