import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:tree_ui_default/ui/metrics/row_metrics.dart';
import 'package:tree_ui_default/ui/models/message.dart';
import 'package:tree_ui_default/ui/widgets/message_list.dart';

import 'support/message_feed_test_utils.dart';

/// 就地展开的**方向**（用户 2026-11-28：「现在的折叠、提问等的展开是向上的（期望向下展开）」）。
///
/// 反向列表里每个 item 是**底边锚定**的：item 一变高，内容会往上顶。所以"就地展开"
/// （提问块 / 系统提示）必须像折叠组那样补一次 `pixels`（列表侧 `_armAnchor`），
/// 否则用户看到的展开就是向上的。这条用例钉住：**头行顶边不动、子内容在它下方**。
void main() {
  final DateTime base = DateTime(2026, 11, 28, 10);

  ChatMessage text(int i) => ChatMessage(
    id: 't$i',
    role: 'agent',
    content: '正文消息 $i',
    timestamp: base.add(Duration(milliseconds: i)),
  );

  ChatMessage ask() => ChatMessage(
    id: 'q1',
    role: 'agent',
    content: '部署到哪台？',
    timestamp: base.add(const Duration(seconds: 1)),
    kind: 'ask_user_question',
    questions: const <AskQuestionItem>[
      AskQuestionItem(question: '部署到哪台？', options: <String>['A 机', 'B 机']),
    ],
  );

  testWidgets('提问块展开：头行钉住、选项出现在它下方（向下展开）',
      (WidgetTester tester) async {
    RowExpandStore.instance.clear();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: 620,
            height: 600,
            child: MessageList(
              feed: feedOf(<ChatMessage?>[
                for (int i = 0; i < 30; i++) text(i),
                ask(),
                for (int i = 30; i < 40; i++) text(i),
              ]),
              revision: 1,
              // 用列表自带的定位把提问块拉进视口（反向窗口里它可能在窗口外）
              scrollToMessageId: 'q1',
              scrollToRevision: 1,
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final ScrollPosition pos =
        tester.state<ScrollableState>(find.byType(Scrollable).first).position;

    final Finder head = find.text('请回答 1 个问题');
    expect(head, findsOneWidget, reason: '前提：提问块在视口里');
    // 未作答默认展开（提问要用户动手）：先收起，再从收起态测"展开方向"
    expect(find.text('A 机'), findsOneWidget, reason: '前提：未作答默认展开');
    await tester.tap(head);
    await tester.pumpAndSettle();
    expect(find.text('A 机'), findsNothing, reason: '已收起');

    final double headTop = tester.getTopLeft(head).dy;
    await tester.tap(head);
    await tester.pumpAndSettle();

    expect(find.text('A 机'), findsOneWidget, reason: '展开后出现选项');
    final double drift = (tester.getTopLeft(head).dy - headTop).abs();
    // ignore: avoid_print
    print('[EXPAND] 提问块展开：头行漂移 ${drift.toStringAsFixed(2)}px，'
        'pixels=${pos.pixels.toStringAsFixed(1)}');
    expect(drift, lessThan(0.5), reason: '头行必须钉住（否则就是"向上展开"）');
    expect(
      tester.getTopLeft(find.text('A 机')).dy,
      greaterThan(tester.getTopLeft(head).dy),
      reason: '子内容必须在头行**下方**',
    );
  });
}
