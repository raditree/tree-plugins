import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:tree_ui_default/ui/app_theme.dart';
import 'package:tree_ui_default/ui/models/message.dart';
import 'package:tree_ui_default/ui/text/markdown/render.dart';
import 'package:tree_ui_default/ui/widgets/message_list.dart';
import 'package:tree_ui_default/ui/widgets/thinking_card.dart';

import 'support/message_feed_test_utils.dart';

/// 消息流的排版口径（[lib/README.md](../lib/README.md) 不变量 11）：
///
/// **RENDER M1（用户 2026-11-26）之后**：agent 消息是**纯文本**（无卡片底 / 描边 /
/// 投影，正文走自研 Markdown 引擎），用户消息保留一档轻量底色 + 收角；
/// 工具调用 / 思考各占一行（见 tool_row_detail_test.dart）。
ChatMessage textMessage({
  required String id,
  required String role,
  required String content,
  bool streaming = false,
}) =>
    ChatMessage(
      id: id,
      role: role,
      content: content,
      timestamp: DateTime(2026, 10, 2, 21, 39),
      isStreaming: streaming,
    );

Future<void> pumpList(
  WidgetTester tester,
  List<ChatMessage> messages, {
  String assistantName = '',
}) async {
  await tester.pumpWidget(MaterialApp(
    home: Scaffold(
      body: MessageList(feed: feedOf(messages), assistantName: assistantName),
    ),
  ));
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('agent 消息没有卡片装饰：无整圈描边、无投影、无卡片底',
      (WidgetTester tester) async {
    await pumpList(tester, <ChatMessage>[
      textMessage(id: 'a1', role: 'agent', content: '这就是模型说的话'),
    ]);

    final ThemeData theme = Theme.of(tester.element(find.byType(MessageList)));
    for (final Container c in tester.widgetList<Container>(
      find.byType(Container),
    )) {
      final Decoration? d = c.decoration;
      if (d is! BoxDecoration) continue;
      expect(d.boxShadow, isNull, reason: '卡片投影随卡片一起取消');
      final BoxBorder? border = d.border;
      if (border is Border) {
        expect(
          border.top.width == 1 && border.left.width == 1,
          isFalse,
          reason: '不许再画卡片描边',
        );
      }
      expect(d.color, isNot(theme.colorScheme.surface),
          reason: '不许再铺 surface 卡片底');
    }
    expect(find.text('这就是模型说的话'), findsOneWidget);
    expect(find.byType(MarkdownText), findsOneWidget);
  });

  testWidgets('模型卡片顶部有身份条：品牌标 + agent 名 + 时间', (WidgetTester tester) async {
    await pumpList(tester, <ChatMessage>[
      textMessage(id: 'u1', role: 'user', content: '问题'),
      textMessage(id: 'a1', role: 'agent', content: '正文'),
    ]);
    expect(find.text('TREE'), findsOneWidget, reason: '名字为空时退回品牌名');
    expect(find.textContaining('10-02 21:39'), findsWidgets, reason: '时间在身份条右侧');

    await pumpList(
      tester,
      <ChatMessage>[
        textMessage(id: 'u2', role: 'user', content: '问题'),
        textMessage(id: 'a2', role: 'agent', content: '正文'),
      ],
      assistantName: '小助手',
    );
    expect(find.text('小助手'), findsOneWidget, reason: '有 agent 名时显示 agent 名');
    expect(find.text('TREE'), findsNothing);
  });

  testWidgets('用户消息是轻量底色气泡：中性底 + 收角，不描边', (WidgetTester tester) async {
    await pumpList(tester, <ChatMessage>[
      textMessage(id: 'u1', role: 'user', content: '这是我说的'),
    ]);

    final ThemeData theme = Theme.of(tester.element(find.byType(MessageList)));
    final Color primary = theme.colorScheme.primary;
    BoxDecoration? bubble;
    for (final Container c in tester.widgetList<Container>(
      find.byType(Container),
    )) {
      final Decoration? d = c.decoration;
      if (d is BoxDecoration && d.color == AppTheme.userBubbleLight) {
        bubble = d;
        break;
      }
    }
    expect(bubble, isNotNull, reason: '用户消息保留一档轻量底色（R-D2）');
    expect(bubble!.color, isNot(primary), reason: '不用主色满色底');
    expect(bubble.borderRadius, isNotNull, reason: '保持圆角');
    expect(bubble.border, isNull, reason: '轻底不再配描边');
    expect(find.text('这是我说的'), findsOneWidget);
  });

  testWidgets('身份条只出现在整轮回复起始格（工具行开头也算）', (WidgetTester tester) async {
    await pumpList(tester, <ChatMessage>[
      textMessage(id: 'u1', role: 'user', content: '问题'),
      textMessage(id: 'a1', role: 'agent', content: '第一段'),
      textMessage(id: 'a2', role: 'agent', content: '第二段'),
    ]);
    expect(find.text('TREE'), findsOneWidget, reason: '一轮多段正文只顶一次身份条');

    await pumpList(tester, <ChatMessage>[
      textMessage(id: 'u2', role: 'user', content: '问题'),
      ChatMessage(
        id: 't1',
        role: 'agent',
        content: '',
        timestamp: DateTime(2026, 10, 2, 21, 39),
        kind: 'tool',
        toolName: 'read',
        toolArguments: const <String, dynamic>{'file_path': 'a.dart'},
      ),
      textMessage(id: 'a3', role: 'agent', content: '结论'),
    ]);
    expect(
      find.text('TREE'),
      findsOneWidget,
      reason: '这一轮从工具行开始：身份条顶在工具行上方，正文不再重复',
    );
  });

  testWidgets('模型消息按 markdown 渲染（正文 w500 / 行距 1.55）',
      (WidgetTester tester) async {
    await pumpList(tester, <ChatMessage>[
      textMessage(id: 'a2', role: 'agent', content: '**加粗** 的一段\n\n第二段'),
    ]);

    // 纯文本段落：样式直接落在 Text.style 上
    final Text plain = tester.widget<Text>(find.text('第二段'));
    expect(plain.style?.fontWeight, FontWeight.w500, reason: '正文口径沿用 w500');
    expect(plain.style?.height, 1.55, reason: '行距沿用 1.55（滚动补偿基线）');

    // 带行内标记的段落：基样式落在 TextSpan 上（`**加粗**` 只是它里面的一个子 span）
    final Text rich = tester.widget<Text>(find.textContaining('加粗'));
    expect(rich.textSpan?.style?.fontWeight, FontWeight.w500);
    expect(rich.textSpan?.style?.height, 1.55);
  });

  testWidgets('思考行摘要不是斜体（与工具调用条一致）', (WidgetTester tester) async {
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: ListView(
          children: <Widget>[
            ThinkingCard(
              message: textMessage(
                id: 'k1',
                role: 'assistant',
                content: '先看看 team 的字段，再决定怎么改',
              ),
            ),
          ],
        ),
      ),
    ));

    final Text summary = tester.widget<Text>(
      find.text('先看看 team 的字段，再决定怎么改'),
    );
    expect(
      summary.style?.fontStyle,
      isNot(FontStyle.italic),
      reason: '思考摘要不斜体（用户 2026-10-19：与工具调用条的字重/样式一致）',
    );
  });
}
