// v1825：映射表拉不到底根治沙盒锁定（TA 18:32手机实测v1815仍复发）
// v1815结构缺陷：45%屏高盒+上方各行总高>弹窗可视高（手机窄屏说明文字
// 折行更多，平板没超=没问题）→盒底被弹窗裁成盲区，内滚到底也看不见。
// v1825对齐账本弹层范式：外层SingleChildScrollView退役，Column(min)直受
// maxHeight约束+TextField套Flexible——盒高=剩余可视空间，盒底永远在
// 可视区内，内滚到底末行必可见
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('Flexible盒高=剩余可视空间：内滚到底末行可见且盒底不出界', (tester) async {
    tester.view.physicalSize = const Size(1080, 2400); // 手机竖屏
    tester.view.devicePixelRatio = 3.0;
    addTearDown(tester.view.reset);
    final ctrl = TextEditingController(
      text: List.generate(40, (i) => '火球符→野火令$i（定位$i）').join('\n'),
    );
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: Align(
          alignment: Alignment.topCenter,
          child: ConstrainedBox(
            // 模拟弹窗可视高（屏高−标题/动作区/内边距）
            constraints: const BoxConstraints(maxHeight: 620, maxWidth: 380),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(height: 200, color: Colors.blue), // 模拟上方各行
                Flexible(
                  child: TextField(
                    controller: ctrl,
                    minLines: 4,
                    maxLines: null,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    ));
    await tester.pumpAndSettle();

    // ① 盒底必须落在可视区内（v1815盲区所在）——盒底=Column底≤620
    final boxBottom = tester.getBottomRight(find.byType(TextField)).dy;
    expect(
      boxBottom <= 620.5,
      isTrue,
      reason: 'TextField盒底不得超出弹窗可视区（v1815手机盲区）：'
          'boxBottom=$boxBottom',
    );
    // ② 反复向上拖到滚不动——末行必须可见（内滚工作）
    final state = tester.state<EditableTextState>(find.byType(EditableText));
    final re = state.renderEditable;
    for (var i = 0; i < 8; i++) {
      await tester.drag(find.byType(TextField), const Offset(0, -400));
      await tester.pumpAndSettle();
    }
    final endRect =
        re.getLocalRectForCaret(TextPosition(offset: ctrl.text.length));
    expect(
      endRect.bottom <= re.size.height + 0.5,
      isTrue,
      reason: '滚动到底后末行必须落在可视框内：'
          'endRect.bottom=${endRect.bottom} boxHeight=${re.size.height}',
    );
    // ③ 内容超盒必须产生内部滚动量（拖拽驱动的是唯一滚动宿主=内滚）
    expect(re.offset.pixels, greaterThan(0), reason: '内容超盒必须产生内部滚动量');
  });
}
