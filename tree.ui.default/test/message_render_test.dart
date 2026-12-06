import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:tree_ui_default/ui/app_theme.dart';
import 'package:tree_ui_default/ui/metrics/row_metrics.dart';
import 'package:tree_ui_default/ui/models/message.dart';
import 'package:tree_ui_default/ui/text/markdown/render.dart';
import 'package:tree_ui_default/ui/widgets/collapsed_run_row.dart';
import 'package:tree_ui_default/ui/widgets/markdown_view.dart';
import 'package:tree_ui_default/ui/widgets/message_list.dart';
import 'package:tree_ui_default/ui/widgets/thinking_card.dart';
import 'package:tree_ui_default/ui/widgets/timeline_row.dart';
import 'package:tree_ui_default/ui/widgets/tool_call_card.dart';

import 'support/message_feed_test_utils.dart';

/// RENDER M1：中栏"纯文本 + 轻交互"的渲染口径
/// （计划 `docs/message-render-plan.md` §2 / §4 / §5）。
///
/// 锁五件事：
/// 1. agent 消息**没有卡片底**（底色 / 描边 / 投影全无），用户消息只保留一档轻量底色；
/// 2. 正文换成自研引擎（`MarkdownText`），中栏不再出现 `MarkdownView`
///    （文件预览在 M1 仍用它，所以只断言"消息里没有"）；
/// 3. 折叠行文案 = `类别×n · … · 思考×n` + 行尾 `>`（展开后 `V`）；
/// 4. 展开的组员带时间线竖线（`│`）缩进；
/// 5. 代码块保留浅底 + 等宽 + 语言标签，**没有复制键**（R-D2）。
void main() {
  final DateTime base = DateTime(2026, 11, 26, 10);

  ChatMessage text(int i, {bool user = false, String? content}) => ChatMessage(
    id: 'm$i',
    role: user ? 'user' : 'agent',
    content: content ?? '正文消息 $i',
    timestamp: base.add(Duration(milliseconds: i)),
  );

  ChatMessage tool(int i, String name) => ChatMessage(
    id: 'm$i',
    role: 'agent',
    content: '',
    timestamp: base.add(Duration(milliseconds: i)),
    kind: 'tool',
    toolName: name,
    preview: '参数 $i',
  );

  ChatMessage thinking(int i) => ChatMessage(
    id: 'm$i',
    role: 'agent',
    content: '思考内容 $i',
    timestamp: base.add(Duration(milliseconds: i)),
    kind: 'thinking',
  );

  Future<void> pumpList(WidgetTester tester, List<ChatMessage?> messages) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light(const Color(0xFF00FF8C)),
        home: Scaffold(body: MessageList(feed: feedOf(messages), revision: 1)),
      ),
    );
    await tester.pumpAndSettle();
  }

  /// 所有带装饰的 Container（断言"没有卡片底"用）。
  Iterable<BoxDecoration> decorations(WidgetTester tester) sync* {
    for (final Container c in tester.widgetList<Container>(
      find.byType(Container),
    )) {
      final Decoration? d = c.decoration;
      if (d is BoxDecoration) yield d;
    }
  }

  testWidgets('agent 消息是纯文本：没有卡片底 / 描边 / 投影', (WidgetTester tester) async {
    await pumpList(tester, <ChatMessage?>[text(1, content: '这就是模型说的话')]);

    expect(find.text('这就是模型说的话'), findsOneWidget);
    expect(find.byType(MarkdownText), findsOneWidget,
        reason: '正文走自研引擎');
    expect(find.byType(MarkdownView), findsNothing,
        reason: '中栏不再用 flutter_markdown_plus');
    expect(find.byType(SelectionArea), findsOneWidget,
        reason: '一条消息一个选区（跨段落一次拖选）');

    final ThemeData theme = Theme.of(tester.element(find.byType(MessageList)));
    for (final BoxDecoration d in decorations(tester)) {
      expect(d.boxShadow, isNull, reason: '卡片投影已随卡片一起取消');
      final BoxBorder? border = d.border;
      if (border is Border) {
        expect(
          border.top.width == 1 &&
              border.left.width == 1 &&
              border.right.width == 1 &&
              border.bottom.width == 1,
          isFalse,
          reason: '不许再画整圈描边的卡片',
        );
      }
      expect(d.color, isNot(theme.colorScheme.surface),
          reason: '不许再铺 surface 卡片底');
    }
  });

  testWidgets('用户消息保留轻量底色，但不再描边', (WidgetTester tester) async {
    await pumpList(tester, <ChatMessage?>[text(1, user: true, content: '这是我说的')]);

    expect(find.text('这是我说的'), findsOneWidget);
    final BoxDecoration? bubble = decorations(tester)
        .where((BoxDecoration d) => d.color == AppTheme.userBubbleLight)
        .firstOrNull;
    expect(bubble, isNotNull, reason: '用户消息保留一档轻量底色（R-D2）');
    expect(bubble!.border, isNull, reason: '轻底不再配描边');
  });

  testWidgets('消息没有「复制」键：hover 也不出现（复制走选区）',
      (WidgetTester tester) async {
    await pumpList(tester, <ChatMessage?>[text(1, content: '一段正文')]);
    expect(find.text('复制'), findsNothing);
    expect(find.byIcon(Icons.copy), findsNothing);

    final TestGesture g =
        await tester.createGesture(kind: PointerDeviceKind.mouse);
    await g.addPointer(location: Offset.zero);
    await tester.pump();
    await g.moveTo(tester.getCenter(find.byType(MarkdownText)));
    await tester.pumpAndSettle();
    expect(find.text('复制'), findsNothing, reason: '复制键已随卡片动作行一起撤掉');
    expect(find.text('已复制'), findsNothing);

    await g.removePointer();
    await tester.pumpAndSettle();
  });

  testWidgets('工具行 / 思考行没有卡片壳：同一个纯文本行组件',
      (WidgetTester tester) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light(const Color(0xFF00FF8C)),
        home: Scaffold(
          body: ListView(
            children: <Widget>[
              ToolCallCard(message: tool(1, 'read')),
              ThinkingCard(message: thinking(2)),
            ],
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    for (final Type type in <Type>[ToolCallCard, ThinkingCard]) {
      final Finder row = find.byType(type);
      expect(
        find.descendant(of: row, matching: find.byType(Material)),
        findsNothing,
        reason: '$type 里不该再有 Material 卡片壳',
      );
      expect(
        find.descendant(of: row, matching: find.byType(InkWell)),
        findsNothing,
        reason: '$type 里不该再有 InkWell 卡片壳',
      );
    }
    expect(find.byType(TimelineRow), findsNWidgets(2),
        reason: '工具行与思考行走同一个纯文本行（无底色块 / 无圆角 / 无横向内边距）');
  });

  testWidgets('折叠行文案：类别×n · 思考×n + 行尾 `>`（展开变 `V`）',
      (WidgetTester tester) async {
    await pumpList(tester, <ChatMessage?>[
      text(0, user: true),
      tool(1, 'read'),
      tool(2, 'read'),
      tool(3, 'read'),
      thinking(4),
      text(5),
    ]);

    expect(find.byType(CollapsedRunRow), findsOneWidget);
    expect(find.text('读取×3 · 思考×1'), findsOneWidget,
        reason: '工具按 short name 计数，思考固定追加在末尾（R-D5）');
    expect(
      tester.widget<Text>(find.byKey(const ValueKey<String>('collapsed-run-marker'))).data,
      '>',
      reason: '收起态行尾是 `>`',
    );

    await tester.tap(find.byType(CollapsedRunRow));
    await tester.pumpAndSettle();
    expect(
      tester.widget<Text>(find.byKey(const ValueKey<String>('collapsed-run-marker'))).data,
      'V',
      reason: '展开态行尾是 `V`',
    );
    expect(find.byType(ToolCallCard), findsNWidgets(3));
    expect(find.byType(ThinkingCard), findsOneWidget);
  });

  testWidgets('纯思考组：文案只有 `思考×n`', (WidgetTester tester) async {
    await pumpList(tester, <ChatMessage?>[
      text(0),
      thinking(1),
      thinking(2),
      text(3),
    ]);
    expect(find.text('思考×2'), findsOneWidget);
  });

  testWidgets('展开的组员带时间线竖线缩进', (WidgetTester tester) async {
    await pumpList(tester, <ChatMessage?>[
      text(0, user: true),
      tool(1, 'read'),
      tool(2, 'read'),
      text(3),
    ]);

    final Finder line = find.byWidgetPredicate((Widget w) {
      if (w is! Container) return false;
      final Decoration? d = w.decoration;
      if (d is! BoxDecoration) return false;
      final BoxBorder? border = d.border;
      return border is Border &&
          border.left.width == RowStyle.indentWidth &&
          border.top.width == 0 &&
          border.right.width == 0 &&
          border.bottom.width == 0;
    });
    expect(line, findsNothing, reason: '收起态没有竖线');

    await tester.tap(find.byType(CollapsedRunRow));
    await tester.pumpAndSettle();

    // 每个展开的组员一行竖线（连接线是 CustomPaint，不在这条谓词里；
    // 这里数"包住整个 ToolCallCard 的"缩进框）
    expect(
      find.ancestor(of: find.byType(ToolCallCard), matching: line),
      findsNWidgets(2),
      reason: '每个展开的组员一行竖线',
    );
    final double rowLeft = tester.getTopLeft(find.byType(CollapsedRunRow)).dx;
    final double memberLeft = tester.getTopLeft(find.byType(ToolCallCard).first).dx;
    expect(
      memberLeft,
      greaterThan(rowLeft + 10),
      reason: '组员要缩进到控制条右侧（竖线 + 一段缩进）',
    );
    expect(
      tester.getTopLeft(line.first).dx,
      moreOrLessEquals(rowLeft, epsilon: 0.5),
      reason: '竖线贴着控制条的左边起（整组的左边框，不是压字）',
    );
  });

  testWidgets('相邻时间线行由竖向连接线串起（是连接，不是层级缩进）',
      (WidgetTester tester) async {
    await pumpList(tester, <ChatMessage?>[
      text(0),
      tool(1, 'read'),
      thinking(2),
      text(3),
    ]);
    // 有工具/思考就折叠成组：展开后才看得到组员行本身
    await tester.tap(find.byType(CollapsedRunRow));
    await tester.pumpAndSettle();

    expect(
      find.ancestor(
        of: find.byType(ToolCallCard),
        matching: find.byType(TimelineSpine),
      ),
      findsOneWidget,
      reason: '工具行走连接线容器',
    );
    expect(
      find.ancestor(
        of: find.byType(ThinkingCard),
        matching: find.byType(TimelineSpine),
      ),
      findsOneWidget,
      reason: '思考行走连接线容器',
    );
    // 组内这一对是相邻的时间线行 ⇒ 至少有一条线要往下穿过留白
    expect(
      tester
          .widgetList<TimelineSpine>(find.byType(TimelineSpine))
          .any((TimelineSpine s) => s.down),
      isTrue,
      reason: '相邻时间线行之间必须有连接线',
    );
    // 连接线**不改变横向位置**：工具行与思考行左边缘对齐（不是"下一级"缩进）
    expect(
      tester.getTopLeft(find.byType(ToolCallCard)).dx,
      moreOrLessEquals(
        tester.getTopLeft(find.byType(ThinkingCard)).dx,
        epsilon: 0.5,
      ),
      reason: '连接线只是连接，不是层级缩进',
    );
  });

  testWidgets('代码块：浅底 + 等宽 + 语言标签，没有复制键', (WidgetTester tester) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light(const Color(0xFF00FF8C)),
        home: Scaffold(
          body: Padding(
            padding: const EdgeInsets.all(16),
            child: MarkdownText(
              data: '先看代码：\n\n```dart\nvoid main() {}\n```\n',
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Dart'), findsOneWidget, reason: '围栏语言标签还在');
    // R-D2 反转（用户 2026-11-28）：代码块的「复制」键加回来了
    expect(find.text('复制'), findsOneWidget, reason: '代码块带复制键');
    expect(find.byIcon(Icons.copy), findsOneWidget);

    final Text code = tester.widget<Text>(
      find.textContaining('void main').first,
    );
    expect(code.textSpan?.style?.fontFamily, 'Consolas', reason: '代码块用等宽');
  });
}
