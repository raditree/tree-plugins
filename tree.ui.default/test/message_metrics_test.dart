import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:tree_ui_default/ui/app_theme.dart';
import 'package:tree_ui_default/ui/metrics/row_metrics.dart';
import 'package:tree_ui_default/ui/models/message.dart';
import 'package:tree_ui_default/ui/text/markdown/render.dart';
import 'package:tree_ui_default/ui/text/markdown/styles.dart';
import 'package:tree_ui_default/ui/widgets/collapsed_run_row.dart';
import 'package:tree_ui_default/ui/widgets/hook_notice_card.dart';
import 'package:tree_ui_default/ui/widgets/message_list.dart';
import 'package:tree_ui_default/ui/widgets/thinking_card.dart';
import 'package:tree_ui_default/ui/widgets/tool_call_card.dart';

import 'support/message_feed_test_utils.dart';

/// 中栏**全套行高标尺**（`lib/ui/metrics/row_metrics.dart`）与实际渲染的一致性。
///
/// 这是滚动修复（S3：补白改成布局期一次算定）的前提：标尺算出来的高度必须就是
/// 屏幕上那一行的高度，否则补白会算错、锚点会漂。容差 2px（字体度量的整像素取整）。
void main() {
  const double width = 520;

  Widget host(Widget child) => MaterialApp(
    theme: AppTheme.light(const Color(0xFF00FF8C)),
    home: Scaffold(
      body: Align(
        alignment: Alignment.topLeft,
        child: SizedBox(width: width, child: child),
      ),
    ),
  );

  ChatMessage tool(String name) => ChatMessage(
    id: 't1',
    role: 'agent',
    content: '',
    timestamp: DateTime(2026, 11, 27),
    kind: 'tool',
    toolName: name,
    toolArguments: const <String, dynamic>{'file_path': 'docs/a.md'},
  );

  ChatMessage thinkingMsg() => ChatMessage(
    id: 'k1',
    role: 'agent',
    content: '先看看 team 的字段，再决定怎么改',
    timestamp: DateTime(2026, 11, 27),
    kind: 'thinking',
  );

  testWidgets('工具行 / 思考行 / 折叠控制条：标尺 = 实测（单行类）', (WidgetTester tester) async {
    final double expected = RowMetrics.timelineRowHeight();

    await tester.pumpWidget(host(ToolCallCard(message: tool('read'))));
    await tester.pumpAndSettle();
    expect(
      tester.getSize(find.byType(ToolCallCard)).height,
      moreOrLessEquals(expected, epsilon: 2),
      reason: '工具行标尺',
    );

    await tester.pumpWidget(host(ThinkingCard(message: thinkingMsg())));
    await tester.pumpAndSettle();
    expect(
      tester.getSize(find.byType(ThinkingCard)).height,
      moreOrLessEquals(expected, epsilon: 2),
      reason: '思考行标尺',
    );

    await tester.pumpWidget(
      host(
        CollapsedRunRow(
          toolCount: 8,
          thinkingCount: 3,
          toolCountsByLabel: const <String, int>{'读取': 3, '编辑': 5},
          expanded: false,
          onTap: () {},
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(
      tester.getSize(find.byType(CollapsedRunRow)).height,
      moreOrLessEquals(expected, epsilon: 2),
      reason: '折叠控制条标尺',
    );
  });

  testWidgets('系统提示：收起态标尺 = 实测（一行头）', (WidgetTester tester) async {
    await tester.pumpWidget(
      host(
        HookNoticeCard(
          message: ChatMessage(
            id: 'n1',
            role: 'agent',
            content:
                '[terminal hook] 后台命令已结束：dart test foo.dart\n'
                'task_id: hook_1｜退出码 0\n'
                '日志文件：.output/a.log（用 read 查看完整输出）',
            timestamp: DateTime(2026, 11, 27),
            kind: 'notice',
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(
      tester.getSize(find.byType(HookNoticeCard)).height,
      moreOrLessEquals(
        RowMetrics.noticeRowHeight(
          width: width,
          expanded: false,
          content: '',
        ),
        epsilon: 2,
      ),
      reason: '系统提示收起 = 一行头',
    );
  });

  testWidgets('正文类行：agent 消息 / 用户消息的标尺 = 实测', (WidgetTester tester) async {
    const String content =
        '# 标题\n\n第一段正文，带 `行内代码`，长度足够折一到两行。\n\n- 甲\n- 乙\n';

    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light(const Color(0xFF00FF8C)),
        home: Scaffold(
          body: MessageList(
            feed: feedOf(<ChatMessage?>[
              ChatMessage(
                id: 'a1',
                role: 'agent',
                content: content,
                timestamp: DateTime(2026, 11, 27),
              ),
            ]),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final BuildContext context = tester.element(find.byType(MarkdownText));
    final MdStyles styles = MdStyles.of(
      context,
      fontSize: 14,
      height: 1.55,
      weight: FontWeight.w500,
    );
    // 列表左右各留 16px（见 message_list 的 _listPadding）
    final double inner = width - 32;
    expect(
      tester.getSize(find.byType(MarkdownText)).height,
      moreOrLessEquals(
        RowMetrics.textRowHeight(content, inner, styles),
        epsilon: 2,
      ),
      reason: 'agent 正文标尺',
    );
  });

  testWidgets('行间距只在一处：列表用的 gap 与标尺同源', (WidgetTester tester) async {
    expect(RowMetrics.gapOf(RowKind.tool), RowStyle.gapTool);
    expect(RowMetrics.gapOf(RowKind.thinking), RowStyle.gapThinking);
    expect(RowMetrics.gapOf(RowKind.notice), RowStyle.gapNotice);
    expect(RowMetrics.gapOf(RowKind.ask), RowStyle.gapAsk);
    expect(RowMetrics.gapOf(RowKind.text), RowStyle.gapText);
    expect(RowMetrics.gapOf(RowKind.user), RowStyle.gapUser);
    expect(RowMetrics.kindOf(tool('read')), RowKind.tool);
    expect(RowMetrics.kindOf(thinkingMsg()), RowKind.thinking);
  });
}
