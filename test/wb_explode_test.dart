import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:novel_analyzer/models/world_book.dart';
import 'package:novel_analyzer/pages/worldbook_page.dart';
import 'package:novel_analyzer/state/app_state.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// v1869：世界书页弧线炸开——弧线组头带标题+概述卡+场景卡列表（默认折叠，
/// 点开=概述+分镜折叠）+零件卡；显示层改动，条目content/导出不受影响
/// v1869b：概述卡剥"弧线N概述："前缀；零件卡逐行分行
/// v1872：伏笔大括号键值拆色逐对分行；人设"｜"竖条拆行；功能抽象暗斜体
/// v1873：人设段→角色卡（👤名字+字段键着色+边框卡）
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  for (final ch in [
    'xyz.luan/audioplayers.global',
    'xyz.luan/audioplayers.global/events',
    'xyz.luan/audioplayers',
  ]) {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(MethodChannel(ch), (m) => null);
  }

  // RichText（FieldColoredText）/EditableText（SelectableText.rich）双覆盖
  Finder rt(String frag) => find.byWidgetPredicate((w) {
        if (w is RichText) return w.text.toPlainText().contains(frag);
        if (w is EditableText) return w.controller.text.contains(frag);
        return false;
      });

  testWidgets('弧线炸开+零件卡：伏笔拆色+功能抽象+角色卡', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final st = AppState.instance;
    final wb = WorldBook.fromJson({});
    wb.entries['a1'] = WBEntry(
      uid: 'a1',
      key: '弧线1',
      comment: '弧线1：觉醒金手指并结盟',
      content: '弧线1概述：底层散修觉醒金手指。\n'
          '场景1：遇袭索赔\n'
          '概述：魏索摆摊被连累索赔巨款。\n'
          '世界观设定：\n'
          '- 修真界弱肉强食\n'
          '[地理体系] 坊市与山岭\n'
          '功能抽象/Abstract: 确立资源约束\n'
          '伏笔账本：\n'
          '- [种下位置:场景1（坊市） ｜ 内容:玉佩来历 ｜ 预期回报:寻仇]\n'
          '人设：\n'
          '- 魏索，身份=底层散修 ｜ 定位=主角 ｜ 性格=滑头\n'
          '- 银衫美女，身份=世家女 ｜ 定位=对手',
      arcKey: '1',
      disable: false,
    );
    st.worldBook = wb;
    await tester.pumpWidget(
      ChangeNotifierProvider<AppState>.value(
        value: st,
        child: const MaterialApp(home: WorldBookPage()),
      ),
    );
    await tester.pumpAndSettle();
    // 组头带弧线标题（原条目comment——炸开后标题只在这一处显示）
    expect(find.text('📖 弧线1：觉醒金手指并结盟'), findsOneWidget);
    // 概述卡+概述内容
    expect(find.text('📝 弧线概述'), findsOneWidget);
    expect(rt('底层散修觉醒金手指'), findsWidgets);
    // v1869b：卡标题已是"弧线概述"，正文首行的"弧线1概述："前缀剥掉
    expect(rt('弧线1概述'), findsNothing);
    // 零件卡——先滚到可视区（ListView懒构建）
    // v1879b：分区大卡包裹后滚到内容行本体（懒构建视口缓存外不构建）
    await tester.scrollUntilVisible(
      rt('修真界弱肉强食').first, 200,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();
    expect(find.text('🧩 弧线零件'), findsOneWidget);
    expect(rt('修真界弱肉强食'), findsWidgets);
    // v1879b：零件分区各自成大卡（🌐世界观/👤人设均有边框容器）
    final secFinder = find.byWidgetPredicate((w) {
      if (w is! Container) return false;
      final d = w.decoration;
      return d is BoxDecoration &&
          d.border != null &&
          w.child is Column &&
          (w.child! as Column)
              .children
              .any((c) =>
                  c is Text &&
                  ((c.data ?? '').startsWith('🌐') ||
                      (c.data ?? '').startsWith('👤')));
    });
    expect(secFinder, findsNWidgets(2));
    // v1869b：零件卡逐行分行（"- "项与[体系]行之间有换行，不再连排）
    final tailEdit = find.byWidgetPredicate(
        (w) => w is EditableText && w.controller.text.contains('弱肉强食'));
    expect(tailEdit, findsWidgets);
    final txt = (tester.widget<EditableText>(tailEdit.first)).controller.text;
    expect(txt, contains('弱肉强食\n[地理体系]'));
    // v1872：伏笔整条大括号键值拆色+逐对分行（不再通体紫色一段）
    final foreEdit = find.byWidgetPredicate(
        (w) => w is EditableText && w.controller.text.contains('种下位置'));
    expect(foreEdit, findsWidgets);
    final foreTxt =
        (tester.widget<EditableText>(foreEdit.first)).controller.text;
    expect(foreTxt, contains('种下位置：场景1（坊市）'));
    expect(foreTxt, contains('内容：玉佩来历'));
    expect(foreTxt, contains('预期回报：寻仇'));
    expect(foreTxt.contains('｜'), false, reason: '键值对拆行后不应残留竖条');
    // v1872：功能抽象行走暗斜体分支（独立渲染行存在；样式渲染层断言略）
    expect(rt('功能抽象/Abstract'), findsWidgets);
    // v1873：人设→角色卡（👤名字卡头+字段键着色+边框容器）
    expect(find.text('👤 魏索'), findsOneWidget);
    expect(find.text('👤 银衫美女'), findsOneWidget);
    // v1879b：分区大卡包裹后，人设大卡的Column首子=Padding头部——
    // 角色小卡的Column首子才是👤名字Text，据此区分
    final cardFinder = find.byWidgetPredicate((w) {
      if (w is! Container) return false;
      final d = w.decoration;
      return d is BoxDecoration &&
          d.border != null &&
          w.child is Column &&
          (w.child! as Column).children.isNotEmpty &&
          (w.child! as Column).children.first is Text &&
          ((w.child! as Column).children.first as Text)
              .data!
              .startsWith('👤');
    });
    expect(cardFinder, findsNWidgets(2));
    final persEdit = find.byWidgetPredicate(
        (w) => w is EditableText && w.controller.text.contains('定位'));
    expect(persEdit, findsWidgets);
    final persTxt =
        (tester.widget<EditableText>(persEdit.first)).controller.text;
    expect(persTxt, contains('定位：主角'));
    expect(persTxt.contains('｜'), false);
    // 场景卡标题行（折叠态：名称可见）
    expect(find.textContaining('遇袭索赔'), findsOneWidget);
    // 场景卡默认折叠：概述不可见
    expect(rt('摆摊被连累索赔'), findsNothing);
  });

  testWidgets('v1878b：无场景块条目也炸开=概述卡+零件卡+多行块人设卡', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final st = AppState.instance;
    final wb = WorldBook.fromJson({});
    // 无场景N头的条目（TA 09:33平板实测：直写人设多行块格式）——
    // 旧行为=整条卡平铺（无🧩弧线零件/无人设卡/名字不着色）
    wb.entries['a1'] = WBEntry(
      uid: 'a1',
      key: '弧线1',
      comment: '弧线1：觉醒结盟',
      content: '弧线1概述：底层散修觉醒金手指。\n'
          '【弧线命题】底层散修靠手艺撬出生路\n'
          '世界观设定：\n'
          '- 修真界弱肉强食\n'
          '人设：\n'
          '绿袍老头\n'
          '身份：万年残魂\n'
          '定位：盟友\n'
          '银衫美女\n'
          '身份：世家女修\n'
          '定位：对手\n',
      arcKey: '1',
      disable: false,
    );
    st.worldBook = wb;
    await tester.pumpWidget(
      ChangeNotifierProvider<AppState>.value(
        value: st,
        child: const MaterialApp(home: WorldBookPage()),
      ),
    );
    await tester.pumpAndSettle();
    // 不再回退整条卡：组头+概述卡仍在
    expect(find.text('📖 弧线1：觉醒结盟'), findsOneWidget);
    expect(find.text('📝 弧线概述'), findsOneWidget);
    expect(rt('底层散修靠手艺撬出生路'), findsWidgets);
    // 零件卡区存在（无场景卡层）
    // v1879b：分区大卡包裹后滚到内容行本体（懒构建视口缓存外不构建）
    await tester.scrollUntilVisible(
      rt('修真界弱肉强食').first, 200,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();
    expect(find.text('🧩 弧线零件'), findsOneWidget);
    expect(rt('修真界弱肉强食'), findsWidgets);
    // v1879b：零件分区各自成大卡（🌐世界观/👤人设均有边框容器）
    final secFinder = find.byWidgetPredicate((w) {
      if (w is! Container) return false;
      final d = w.decoration;
      return d is BoxDecoration &&
          d.border != null &&
          w.child is Column &&
          (w.child! as Column)
              .children
              .any((c) =>
                  c is Text &&
                  ((c.data ?? '').startsWith('🌐') ||
                      (c.data ?? '').startsWith('👤')));
    });
    expect(secFinder, findsNWidgets(2));
    // 多行块人设→角色卡（裸名字行进卡头，不再漏成普通文本）
    expect(find.text('👤 绿袍老头'), findsOneWidget);
    expect(find.text('👤 银衫美女'), findsOneWidget);
    final persEdit = find.byWidgetPredicate(
        (w) => w is EditableText && w.controller.text.contains('万年残魂'));
    expect(persEdit, findsWidgets);
    final persTxt =
        (tester.widget<EditableText>(persEdit.first)).controller.text;
    expect(persTxt, contains('身份：万年残魂'));
    expect(persTxt, contains('定位：盟友'));
    // 两个角色字段不串卡
    expect(persTxt.contains('世家女修'), false);
    // 角色卡带边框（与人设行普通渲染区分）
    // v1879b：分区大卡包裹后，人设大卡的Column首子=Padding头部——
    // 角色小卡的Column首子才是👤名字Text，据此区分
    final cardFinder = find.byWidgetPredicate((w) {
      if (w is! Container) return false;
      final d = w.decoration;
      return d is BoxDecoration &&
          d.border != null &&
          w.child is Column &&
          (w.child! as Column).children.isNotEmpty &&
          (w.child! as Column).children.first is Text &&
          ((w.child! as Column).children.first as Text)
              .data!
              .startsWith('👤');
    });
    expect(cardFinder, findsNWidgets(2));
    // 条目原数据不受显示层影响
    expect(wb.entries['a1']!.content, contains('绿袍老头\n身份：万年残魂'));
  });

  testWidgets('v1881b：混合格式人设全成卡（裸字段主角+\'- \u5b57\u6bb5\u914d\u89d2，TA 11:08实测首角色成卡后续漏）', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final st = AppState.instance;
    final wb = WorldBook.fromJson({});
    // TA 11:08截图实录形态：同一段人设里AI首角色用裸字段、后续角色
    // 换'- '字段行——v1880分组要求裸名字下一行是裸键值行才开卡，
    // 配角名字全部漏成普通文本
    wb.entries['a1'] = WBEntry(
      uid: 'a1',
      key: '弧线1',
      comment: '弧线1：觉醒结盟',
      content: '弧线1概述：底层散修觉醒金手指。\n'
          '人设：\n'
          '陆志星（主角）\n'
          '阿kiang（盟友）\n'
          '陆志星\n'
          '身份：问津邑坊市底层修复系散修，与丁小丁合租摊位\n'
          '定位：主角\n'
          '本弧线状态：赤贫遭连累背负四百下品灵石债务→荒野设局脱身\n'
          '三观与理想人格：\n'
          '世界观：方外界规矩看似体面实则弱肉强食\n'
          '阿kiang\n'
          '- 身份：陆志星饲养的会说话土狗\n'
          '- 定位：盟友\n'
          '银衫美女\n'
          '- 身份：独自外出历练的高阶修真世家女修\n'
          '- 定位：对手\n',
      arcKey: '1',
      disable: false,
    );
    st.worldBook = wb;
    await tester.pumpWidget(
      ChangeNotifierProvider<AppState>.value(
        value: st,
        child: const MaterialApp(home: WorldBookPage()),
      ),
    );
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(
      rt('会说话土狗').first, 200,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();
    // 三个角色都成卡（名字进卡头，不再漏普通文本）
    expect(find.text('👤 陆志星'), findsOneWidget);
    // 名单行（只有名字无字段）渲染回普通文本，不成空壳卡
    expect(find.text('👤 陆志星（主角）'), findsNothing);
    expect(find.text('👤 阿kiang'), findsOneWidget);
    expect(find.text('👤 银衫美女'), findsOneWidget);
    // 字段不串卡：阿kiang的身份在卡内
    final persEdit = find.byWidgetPredicate(
        (w) => w is EditableText && w.controller.text.contains('会说话土狗'));
    expect(persEdit, findsWidgets);
    // 修复前漏渲染形态：'- 身份：'被拆成一个个'👤 身份'假卡——不再出现
    expect(find.text('👤 身份'), findsNothing);
  });

  testWidgets('点开场景卡=概述常显+分镜折叠，点分镜键=明细展开', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final st = AppState.instance;
    final wb = WorldBook.fromJson({});
    wb.entries['a1'] = WBEntry(
      uid: 'a1',
      key: '弧线1',
      comment: '弧线1：觉醒金手指并结盟',
      content: '弧线1概述：底层散修觉醒金手指。\n'
          '场景1：遇袭索赔\n'
          '概述：魏索摆摊被连累索赔巨款。\n'
          '分镜1：魏索摆摊\n'
          '分镜2：银衫美女索赔\n',
      arcKey: '1',
      disable: false,
    );
    st.worldBook = wb;
    await tester.pumpWidget(
      ChangeNotifierProvider<AppState>.value(
        value: st,
        child: const MaterialApp(home: WorldBookPage()),
      ),
    );
    await tester.pumpAndSettle();
    // 点开场景卡
    await tester.tap(find.textContaining('遇袭索赔'));
    await tester.pumpAndSettle();
    expect(rt('摆摊被连累索赔'), findsWidgets);
    expect(find.text('分镜/Shots 2 条'), findsOneWidget);
    // 分镜明细默认折叠，点键展开（'【分镜2】'=wbLineFix渲染形态，避开概述同名词）
    expect(rt('【分镜2】'), findsNothing);
    await tester.tap(find.text('分镜/Shots 2 条'));
    await tester.pumpAndSettle();
    expect(rt('【分镜2】'), findsWidgets);
    // 条目原数据未被显示层改动（ST导出同源）
    expect(wb.entries['a1']!.content, contains('场景1：遇袭索赔'));
    expect(wb.entries['a1']!.content, contains('分镜2：银衫美女索赔'));
  });
}
