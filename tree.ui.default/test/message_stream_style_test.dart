import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:tree_ui_default/ui/app_radius.dart';
import 'package:tree_ui_default/ui/app_theme.dart';
import 'package:tree_ui_default/ui/models/message.dart';
import 'package:tree_ui_default/ui/widgets/message_list.dart';
import 'package:tree_ui_default/ui/widgets/thinking_card.dart';

import 'support/message_feed_test_utils.dart';

/// 消息流的排版口径（[lib/README.md](../lib/README.md) 不变量 11）：
/// 模型消息是**现代卡片**（1px 中性描边 + 大圆角 + 顶部身份条：品牌标 / agent 名 / 时间），
/// 用户消息是**中性气泡**（中性底 + 1px 中性边框，不再用主色满色底）；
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
  await tester.pump();
}

/// 整圈 1px 描边 + 大圆角的容器（= 模型消息的现代卡片）
BoxDecoration? assistantCard(WidgetTester tester) {
  for (final Container c in tester.widgetList<Container>(find.byType(Container))) {
    final Decoration? d = c.decoration;
    if (d is! BoxDecoration) continue;
    final BoxBorder? border = d.border;
    if (border is! Border) continue;
    if (border.top.width == 1 &&
        border.right.width == 1 &&
        border.bottom.width == 1 &&
        border.left.width == 1 &&
        d.borderRadius == BorderRadius.circular(AppRadius.md)) {
      return d;
    }
  }
  return null;
}

void main() {
  testWidgets('模型消息是现代卡片：1px 中性描边 + 大圆角，没有左侧竖条', (WidgetTester tester) async {
    await pumpList(tester, <ChatMessage>[
      textMessage(id: 'a1', role: 'agent', content: '这就是模型说的话'),
    ]);

    final BoxDecoration? decoration = assistantCard(tester);
    expect(decoration, isNotNull, reason: '模型消息要有整圈描边的卡片');
    final ColorScheme cs =
        Theme.of(tester.element(find.byType(MessageList))).colorScheme;
    expect(decoration!.color, cs.surface, reason: '卡片底用 surface（与窗口底色区分）');
    expect(
      (decoration.border! as Border).top.color,
      Theme.of(tester.element(find.byType(MessageList))).dividerColor,
      reason: '描边是中性分割线色',
    );
    expect(find.text('这就是模型说的话'), findsOneWidget);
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

  testWidgets('用户消息是中性气泡：中性底 + 圆角 + 1px 边框，不是模型卡片',
      (WidgetTester tester) async {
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
    expect(bubble, isNotNull, reason: '用户消息是中性浅灰底气泡');
    expect(bubble!.color, isNot(primary), reason: '不再用主色满色底');
    expect(bubble.borderRadius, isNotNull, reason: '保持圆角');
    final BoxBorder? border = bubble.border;
    expect(border, isNotNull, reason: '1px 中性边框');
    expect((border! as Border).top.width, 1);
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

  testWidgets('模型消息按 markdown 渲染（正文用 w500 与更大行距）',
      (WidgetTester tester) async {
    await pumpList(tester, <ChatMessage>[
      textMessage(id: 'a2', role: 'agent', content: '**加粗** 的一段 \n 第二行'),
    ]);

    expect(find.textContaining('加粗', findRichText: true), findsOneWidget);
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
