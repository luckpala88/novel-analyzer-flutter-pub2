// v1765沙盒：空书目切续写页必崩（TA 12-31/12-40实测两次，与数据无关）
// 目的：空数据构建改编页·续写模式，锁定"构建不抛不卡不崩"。
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:novel_analyzer/models/world_book.dart';
import 'package:novel_analyzer/pages/adapt_page.dart';
import 'package:novel_analyzer/state/app_state.dart';
import 'package:novel_analyzer/utils/v469_style.dart';
import 'package:provider/provider.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('空书目：续写模式三tab逐一构建不崩', (tester) async {
    final st = AppState.instance;
    final errors = <Object>[];
    final oldOnError = FlutterError.onError;
    FlutterError.onError = (d) {
      // debug专属外观警告（ListTile底色/墨水可见性）不算崩：交回测试框架
      // 记账，测试末尾takeException消费掉
      if (d.exceptionAsString().startsWith('ListTile background color')) {
        oldOnError?.call(d);
        return;
      }
      errors.add(d.exception);
    };
    addTearDown(() => FlutterError.onError = oldOnError);

    // 直接锁定白天值（v1765：白天分支曾是 V469Style.arcBody 自调用=栈溢出）
    V469Style.setNight(false);
    expect(V469Style.arcBody, const Color(0xFF5B7A99));
    V469Style.setNight(true);
    expect(V469Style.arcBody, const Color(0xFFA3C7EA));
    V469Style.setNight(false); // 白天模式构建（事故现场=重装后夜间开关被清回白天）

    final wb = WorldBook(pageMode: 'continue');
    st.worldBook = wb; // 空条目/空continuePlans

    await tester.binding.setSurfaceSize(const Size(400, 820));
    await tester.pumpWidget(ChangeNotifierProvider<AppState>.value(
        value: st,
        child: const MaterialApp(home: Scaffold(body: AdaptPage()))));
    await tester.pump();
    // ignore: avoid_print
    print('构建完成 errors=${errors.length}');
    // 逐个切到三个tab（TabBarView邻页也会被构建）
    for (var i = 0; i < 3; i++) {
      final tabs = find.descendant(
        of: find.byType(TabBar),
        matching: find.byType(Tab),
      );
      if (tabs.evaluate().length > i) {
        await tester.tap(tabs.at(i));
        await tester.pump(const Duration(milliseconds: 400));
      }
      // 滚动到底，把懒构建的列表项全拉出来
      await tester.drag(find.byType(ListView).first, const Offset(0, -600));
      await tester.pump(const Duration(milliseconds: 200));
    }
    await tester.pump();
    tester.takeException(); // 消费debug外观警告的记账
    // ignore: avoid_print
    print('三tab完成 errors=${errors.length}');
    expect(errors, isEmpty, reason: '续写页构建期抛错：${errors.map((e) => '$e').take(3)}');
    expect(find.byType(TabBar), findsWidgets);
    // 排空页面自身的滚动恢复有限重试链（_restoreScroll retries递减，非bug）
    for (var i = 0; i < 8; i++) {
      await tester.pump(const Duration(milliseconds: 600));
    }
  });
}
