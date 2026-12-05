import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:tree_ui_default/ui/app_theme.dart';
import 'package:tree_ui_default/ui/metrics/row_metrics.dart';
import 'package:tree_ui_default/ui/models/message.dart';
import 'package:tree_ui_default/ui/text/markdown/render.dart';
import 'package:tree_ui_default/ui/text/markdown/styles.dart';
import 'package:tree_ui_default/ui/widgets/collapsed_run_row.dart';
import 'package:tree_ui_default/ui/widgets/message_list.dart';
import 'package:tree_ui_default/ui/widgets/thinking_card.dart';
import 'package:tree_ui_default/ui/widgets/tool_call_card.dart';

import 'support/message_feed_test_utils.dart';

/// 标尺**逐类行**的校准台：把每一类行的"标尺预测"与"屏幕实测"摆在一起。
///
/// 为什么要这一层：文本部分是可精确预测的（`TextPainter`），但行里还有非文本控件
/// （输入框 / 按钮 / 图标 / 缩进）。它们的高度不由我们决定——除非我们**把尺寸钉成
/// [RowStyle] 常量并让控件服从常量**。这个文件就是那条纪律的门禁：
/// 任何一类行的偏差超过 1px，就说明"标尺在猜、渲染在自然排"，S3 的布局期预算不可信。
void main() {
  const double width = 520;

  setUp(RowExpandStore.instance.clear);

  Widget listOf(List<ChatMessage> messages) => MaterialApp(
    theme: AppTheme.light(const Color(0xFF00FF8C)),
    home: Scaffold(
      body: SizedBox(
        width: width,
        height: 900,
        child: MessageList(feed: feedOf(messages), revision: 1),
      ),
    ),
  );

  /// 一行的实测高度（含行间留白，由 `message-row-<id>` 这个 key 取到）。
  double measuredRow(WidgetTester tester, String id) =>
      tester.getSize(find.byKey(ValueKey<String>('message-row-$id'))).height;

  MdStyles stylesOf(WidgetTester tester) => MdStyles.of(
    tester.element(find.byType(MessageList)),
    fontSize: 14,
    height: 1.55,
    weight: FontWeight.w500,
  );

  /// 标尺给出的"这一行 + 留白"。
  double predictedRow(WidgetTester tester, ChatMessage message) {
    final double inner = width - 32; // 列表左右各 16
    final RowKind kind = RowMetrics.kindOf(message);
    final bool expanded = RowExpandStore.instance.isExpanded(
      message.id,
      fallback: kind == RowKind.ask && !message.answered,
    );
    return RowMetrics.rowHeight(
          message: message,
          kind: kind,
          width: inner,
          styles: stylesOf(tester),
          expanded: expanded,
        ) +
        RowMetrics.gapOf(kind);
  }

  ChatMessage ask({
    required String id,
    int questions = 2,
    bool answered = false,
    List<String> answers = const <String>[],
    bool withOptions = true,
  }) => ChatMessage(
    id: id,
    role: 'agent',
    content: '第一题？',
    timestamp: DateTime(2026, 11, 27),
    kind: 'ask_user_question',
    questions: <AskQuestionItem>[
      for (int i = 0; i < questions; i++)
        AskQuestionItem(
          question: '第 ${i + 1} 个问题：要不要继续？',
          options: withOptions ? <String>['A 机', 'B 机'] : const <String>[],
        ),
    ],
    answers: answers,
    answered: answered,
  );

  ChatMessage notice(String id) => ChatMessage(
    id: id,
    role: 'agent',
    content:
        '[terminal hook] 后台命令已结束：dart test foo.dart\n'
        'task_id: hook_1｜退出码 0\n'
        '日志文件：.output/a.log（用 read 查看完整输出）\n'
        '--- 日志尾部 ---\n'
        '00:32 +709: All tests passed!\n'
        '[terminal hook] 结束：退出码 0，耗时 36s',
    timestamp: DateTime(2026, 11, 27),
    kind: 'notice',
  );

  testWidgets('工具行 / 思考行 / 折叠控制条：标尺 = 实测（≤1px）', (WidgetTester tester) async {
    final double expected = RowMetrics.timelineRowHeight();
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light(const Color(0xFF00FF8C)),
        home: Scaffold(
          body: SizedBox(
            width: width,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                ToolCallCard(
                  message: ChatMessage(
                    id: 't1',
                    role: 'agent',
                    content: '',
                    timestamp: DateTime(2026, 11, 27),
                    kind: 'tool',
                    toolName: 'read',
                    toolArguments: const <String, dynamic>{
                      'file_path': 'docs/a.md',
                    },
                  ),
                ),
                ThinkingCard(
                  message: ChatMessage(
                    id: 'k1',
                    role: 'agent',
                    content: '先看看字段',
                    timestamp: DateTime(2026, 11, 27),
                    kind: 'thinking',
                  ),
                ),
                CollapsedRunRow(
                  toolCount: 8,
                  thinkingCount: 3,
                  toolCountsByLabel: const <String, int>{'读取': 3, '编辑': 5},
                  expanded: false,
                  onTap: () {},
                ),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    for (final Type type in <Type>[ToolCallCard, ThinkingCard, CollapsedRunRow]) {
      expect(
        tester.getSize(find.byType(type)).height,
        moreOrLessEquals(expected, epsilon: 1),
        reason: '$type 的标尺与实测不一致',
      );
    }
  });

  testWidgets('编辑 / 写入的两行块：标尺 = 实测（≤1px）', (WidgetTester tester) async {
    // 两行块（首行动作 + 缩进明细行）是 2026-12-05 的排版：行高标尺必须跟着变成
    // 「单行 + 明细行」，否则滚动补偿会按一行算、每个编辑块偏一整行的高度。
    ChatMessage tool(String id, String name, Map<String, dynamic> args) =>
        ChatMessage(
          id: id,
          role: 'agent',
          content: '',
          timestamp: DateTime(2026, 11, 27),
          kind: 'tool',
          toolName: name,
          toolArguments: args,
        );
    final ChatMessage edit = tool('e1', 'edit', <String, dynamic>{
      'file_path': 'lib/a.dart',
      'old_text': 'a\nb',
      'new_text': 'a\nb\nc',
    });
    final ChatMessage write = tool('w1', 'write', <String, dynamic>{
      'file_path': 'lib/b.dart',
      'content': 'x\n',
    });
    // 没有文件名（参数被截断的历史数据）⇒ 退回单行
    final ChatMessage editNoPath = tool('e2', 'edit', <String, dynamic>{
      'old_text': 'a',
      'new_text': 'b',
    });
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light(const Color(0xFF00FF8C)),
        home: Scaffold(
          body: SizedBox(
            width: width,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                for (final ChatMessage m in <ChatMessage>[
                  edit,
                  write,
                  editNoPath,
                ])
                  ToolCallCard(message: m),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final List<Size> sizes = tester
        .widgetList<ToolCallCard>(find.byType(ToolCallCard))
        .map((ToolCallCard card) {
          return tester.getSize(
            find.byWidget(card),
          );
        })
        .toList();
    final List<ChatMessage> messages = <ChatMessage>[
      edit,
      write,
      editNoPath,
    ];
    for (int i = 0; i < messages.length; i++) {
      expect(
        sizes[i].height,
        moreOrLessEquals(RowMetrics.toolRowHeight(messages[i]), epsilon: 1),
        reason: '${messages[i].id} 的行高标尺与实测不一致',
      );
    }
    // 有文件名的两行块比单行高出一整条明细行；没文件名的仍是单行
    expect(
      RowMetrics.toolRowHeight(edit) - RowMetrics.timelineRowHeight(),
      moreOrLessEquals(RowMetrics.toolDetailLineHeight(), epsilon: 0.01),
    );
    expect(
      RowMetrics.toolRowHeight(editNoPath),
      moreOrLessEquals(RowMetrics.timelineRowHeight(), epsilon: 0.01),
    );
  });

  testWidgets('agent 正文：标尺 = 实测（≤1px）', (WidgetTester tester) async {
    const String content =
        '# 标题\n\n第一段正文，带 `行内代码`，长度足够折一到两行。\n\n- 甲\n- 乙\n';
    final ChatMessage message = ChatMessage(
      id: 'a1',
      role: 'agent',
      content: content,
      timestamp: DateTime(2026, 11, 27),
    );
    await tester.pumpWidget(listOf(<ChatMessage>[message]));
    await tester.pumpAndSettle();
    expect(
      measuredRow(tester, 'a1'),
      moreOrLessEquals(predictedRow(tester, message), epsilon: 1),
      reason: 'agent 正文（markdown 预排）标尺',
    );
    expect(find.byType(MarkdownText), findsOneWidget);
  });

  testWidgets('系统提示：收起态与展开态都要准（≤1px）', (WidgetTester tester) async {
    final ChatMessage message = notice('n1');
    await tester.pumpWidget(listOf(<ChatMessage>[message]));
    await tester.pumpAndSettle();
    expect(
      measuredRow(tester, 'n1'),
      moreOrLessEquals(predictedRow(tester, message), epsilon: 1),
      reason: '系统提示收起态（一行头）标尺',
    );

    await tester.tap(find.byKey(const ValueKey<String>('notice-marker-n1')));
    await tester.pumpAndSettle();
    expect(
      measuredRow(tester, 'n1'),
      moreOrLessEquals(predictedRow(tester, message), epsilon: 1),
      reason: '系统提示展开态（命令 + 日志尾部）标尺',
    );
  });

  testWidgets('提问块：收起态与展开态都要准（≤1px）', (WidgetTester tester) async {
    final ChatMessage message = ask(id: 'q1');
    await tester.pumpWidget(listOf(<ChatMessage>[message]));
    await tester.pumpAndSettle();
    expect(
      measuredRow(tester, 'q1'),
      moreOrLessEquals(predictedRow(tester, message), epsilon: 1),
      reason: '提问块展开态（未作答默认展开：题 + 选项 + 输入 + 提交）标尺',
    );

    // 收起
    await tester.tap(find.byKey(const ValueKey<String>('ask-marker-q1')));
    await tester.pumpAndSettle();
    expect(
      measuredRow(tester, 'q1'),
      moreOrLessEquals(predictedRow(tester, message), epsilon: 1),
      reason: '提问块收起态（一行头）标尺',
    );
  });

  testWidgets('提问块：已作答（逐题答案）也要准（≤1px）', (WidgetTester tester) async {
    final ChatMessage message = ask(
      id: 'q2',
      answered: true,
      answers: <String>['A 机', ''],
    );
    await tester.pumpWidget(listOf(<ChatMessage>[message]));
    await tester.pumpAndSettle();
    // 已作答默认收起
    expect(
      measuredRow(tester, 'q2'),
      moreOrLessEquals(predictedRow(tester, message), epsilon: 1),
      reason: '已作答收起态标尺',
    );
    await tester.tap(find.byKey(const ValueKey<String>('ask-marker-q2')));
    await tester.pumpAndSettle();
    expect(
      measuredRow(tester, 'q2'),
      moreOrLessEquals(predictedRow(tester, message), epsilon: 1),
      reason: '已作答展开态（逐题答案）标尺',
    );
  });

  test('行间距与列表同源', () {
    expect(RowMetrics.gapOf(RowKind.tool), RowStyle.gapTool);
    expect(RowMetrics.gapOf(RowKind.thinking), RowStyle.gapThinking);
    expect(RowMetrics.gapOf(RowKind.notice), RowStyle.gapNotice);
    expect(RowMetrics.gapOf(RowKind.ask), RowStyle.gapAsk);
    expect(RowMetrics.gapOf(RowKind.text), RowStyle.gapText);
    expect(RowMetrics.gapOf(RowKind.user), RowStyle.gapUser);
  });
}
