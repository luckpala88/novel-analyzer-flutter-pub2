// v1815：映射表列表滚动修复沙盒锁定
// 结构=ConstrainedBox(有界maxHeight)直包TextField(maxLines:null)——
// 内部滚动滚到底时，内容末行必须落在可视框内（修复：内层
// SingleChildScrollView滚到底手势仍被消费+视口底部被弹窗裁掉=末行永远不可见）
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('有界TextField内部滚动到底=末行可见', (tester) async {
    final ctrl = TextEditingController(
      text: List.generate(40, (i) => '火球符→野火令$i（定位$i）').join('\n'),
    );
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: Align(
          alignment: Alignment.topCenter,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 200, maxWidth: 300),
            child: TextField(
              controller: ctrl,
              minLines: 4,
              maxLines: null,
            ),
          ),
        ),
      ),
    ));
    await tester.pumpAndSettle();

    final state = tester.state<EditableTextState>(find.byType(EditableText));
    final re = state.renderEditable;
    // 反复向上拖到滚不动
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
    // 且确实发生了滚动（offset>0证明内部滚动在工作）
    expect(re.offset.pixels, greaterThan(0),
        reason: '内容超框必须产生内部滚动量');
  });
}
