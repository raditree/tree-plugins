import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:tree_ui_default/ui/models/message.dart';
import 'package:tree_ui_default/ui/services/message_feed.dart';
import 'package:tree_ui_default/ui/widgets/collapsed_run_row.dart';
import 'package:tree_ui_default/ui/widgets/message_list.dart';
import 'package:tree_ui_default/ui/widgets/tool_call_card.dart';

/// unit 模式的视觉行投影（规格 Task 3）：
/// - 折叠组只占 **1 个**列表子项（500 条工具不建 500 个空盒子）；
/// - 单元分页按 `unit_id` 连续，`total` / `offset` 以单元计；
/// - 展开时组员向下摊在控制条下面，收起后释放。
void main() {
  ChatMessage text(String id) => ChatMessage(
        id: id,
        role: 'agent',
        content: '正文 $id',
        timestamp: DateTime(2026, 1, 1),
      );

  ChatMessage tool(String id, String name) => ChatMessage(
        id: id,
        role: 'agent',
        content: '',
        timestamp: DateTime(2026, 1, 1),
        kind: 'tool',
        toolName: name,
        preview: '$name $id',
      );

  FeedRow messageRow(String id, int index) => FeedRow(
        message: text(id),
        globalIndex: index,
        unitId: 'msg:$id',
      );

  RunSummary runOf({
    required String id,
    required int fromSeq,
    required int toSeq,
    required int tools,
    String name = 'read',
  }) =>
      RunSummary(
        runId: id,
        fromSeq: fromSeq,
        toSeq: toSeq,
        toolCount: tools,
        thinkingCount: 0,
        messageCount: tools,
        toolCountsByName: <String, int>{name: tools},
        anchorId: 'm$fromSeq',
      );

  test('单元分页：total/offset 以单元计，before 用 oldestUnitId', () {
    final MessageFeed feed = MessageFeed();
    feed.resetTailUnits(
      offset: 3,
      total: 5,
      units: <FeedRow>[
        messageRow('m3', 3),
        messageRow('m4', 4),
      ],
      hasMore: true,
    );
    expect(feed.unitMode, isTrue);
    expect(feed.total, 5);
    expect(feed.oldestIndex, 3);
    expect(feed.newestIndex, 4);
    expect(feed.oldestUnitId, 'msg:m3');
    expect(feed.newestUnitId, 'msg:m4');
    expect(feed.hasOlder, isTrue);

    final bool ok = feed.appendOlderUnits(
      offset: 1,
      total: 5,
      units: <FeedRow>[messageRow('m1', 1), messageRow('m2', 2)],
      hasMore: false,
    );
    expect(ok, isTrue);
    expect(feed.oldestIndex, 1);
    expect(feed.oldestUnitId, 'msg:m1');
    expect(feed.exhausted, isTrue);
  });

  test('单元分页：接不上时一行都不改', () {
    final MessageFeed feed = MessageFeed();
    feed.resetTailUnits(
      offset: 3,
      total: 5,
      units: <FeedRow>[messageRow('m3', 3)],
      hasMore: true,
    );
    final bool ok = feed.appendOlderUnits(
      offset: 0,
      total: 5,
      units: <FeedRow>[messageRow('m0', 0)],
    );
    expect(ok, isFalse);
    expect(feed.oldestIndex, 3);
    expect(feed.rows.length, 1);
  });

  testWidgets('500 条折叠工具 = 1 个视觉行：不构建 500 张工具卡', (
    WidgetTester tester,
  ) async {
    final MessageFeed feed = MessageFeed();
    final RunSummary run = runOf(
      id: 'run:0-499',
      fromSeq: 0,
      toSeq: 499,
      tools: 500,
    );
    feed.resetTailUnits(
      offset: 0,
      total: 1,
      units: <FeedRow>[
        FeedRow(
          message: null,
          globalIndex: 0,
          run: run,
          unitId: run.runId,
          span: 500,
        ),
      ],
      hasMore: false,
    );

    await tester.pumpWidget(
      MaterialApp(home: Scaffold(body: MessageList(feed: feed))),
    );
    await tester.pumpAndSettle();

    expect(find.byType(CollapsedRunRow), findsOneWidget);
    expect(find.text('读取×500'), findsOneWidget);
    expect(find.byType(ToolCallCard), findsNothing,
        reason: '折叠态不许构建组员卡片');
  });

  testWidgets('展开 run 单元：组员摊在控制条下面，收起后释放', (
    WidgetTester tester,
  ) async {
    final MessageFeed feed = MessageFeed();
    final RunSummary run = runOf(
      id: 'run:0-2',
      fromSeq: 0,
      toSeq: 2,
      tools: 3,
    );
    run.members.addAll(<ChatMessage>[
      tool('m0', 'read'),
      tool('m1', 'grep'),
      tool('m2', 'edit'),
    ]);
    run.membersLoaded = true;
    feed.resetTailUnits(
      offset: 0,
      total: 2,
      units: <FeedRow>[
        FeedRow(
          message: null,
          globalIndex: 0,
          run: run,
          unitId: run.runId,
          span: 3,
        ),
        messageRow('m9', 1),
      ],
      hasMore: false,
    );

    await tester.pumpWidget(
      MaterialApp(home: Scaffold(body: MessageList(feed: feed))),
    );
    await tester.pumpAndSettle();
    expect(find.byType(ToolCallCard), findsNothing);

    await tester.tap(find.byType(CollapsedRunRow));
    await tester.pumpAndSettle();
    expect(find.byType(ToolCallCard), findsNWidgets(3));
    expect(find.text('V'), findsOneWidget);

    await tester.tap(find.byType(CollapsedRunRow));
    await tester.pumpAndSettle();
    expect(find.byType(ToolCallCard), findsNothing);
    expect(find.text('读取×3'), findsOneWidget);
  });

  testWidgets('实时尾部：连续完成的工具/思考消息单元本地折叠成 1 行', (
    WidgetTester tester,
  ) async {
    final MessageFeed feed = MessageFeed();
    feed.resetTailUnits(
      offset: 0,
      total: 4,
      units: <FeedRow>[
        FeedRow(message: tool('t0', 'read'), globalIndex: 0, unitId: 'msg:t0'),
        FeedRow(message: tool('t1', 'grep'), globalIndex: 1, unitId: 'msg:t1'),
        FeedRow(message: tool('t2', 'read'), globalIndex: 2, unitId: 'msg:t2'),
        FeedRow(message: text('m3'), globalIndex: 3, unitId: 'msg:m3'),
      ],
      hasMore: false,
    );

    await tester.pumpWidget(
      MaterialApp(home: Scaffold(body: MessageList(feed: feed))),
    );
    await tester.pumpAndSettle();

    expect(find.byType(CollapsedRunRow), findsOneWidget,
        reason: '服务端没给 run 单元时，连续工具行要在本地合成折叠组');
    expect(find.textContaining('读取×2'), findsOneWidget);
    expect(find.byType(ToolCallCard), findsNothing);

    await tester.tap(find.byType(CollapsedRunRow));
    await tester.pumpAndSettle();
    expect(find.byType(ToolCallCard), findsNWidgets(3),
        reason: '展开后组员用窗口里已有的消息行，不再打服务端请求');
    expect(find.text('V'), findsOneWidget);

    await tester.tap(find.byType(CollapsedRunRow));
    await tester.pumpAndSettle();
    expect(find.byType(ToolCallCard), findsNothing);
    expect(find.byType(CollapsedRunRow), findsOneWidget);
  });

  testWidgets('展开 run 单元：控制条与上方内容零位移', (
    WidgetTester tester,
  ) async {
    final MessageFeed feed = MessageFeed();
    final RunSummary run = runOf(
      id: 'run:30-32',
      fromSeq: 30,
      toSeq: 32,
      tools: 3,
    );
    run.members.addAll(<ChatMessage>[
      tool('m30', 'read'),
      tool('m31', 'read'),
      tool('m32', 'read'),
    ]);
    run.membersLoaded = true;
    feed.resetTailUnits(
      offset: 0,
      total: 32,
      units: <FeedRow>[
        for (int i = 0; i < 30; i++) messageRow('o$i', i),
        FeedRow(
          message: null,
          globalIndex: 30,
          run: run,
          unitId: run.runId,
          span: 3,
        ),
        messageRow('n0', 31),
      ],
      hasMore: false,
    );

    await tester.pumpWidget(
      MaterialApp(home: Scaffold(body: MessageList(feed: feed))),
    );
    await tester.pumpAndSettle();

    final Finder older =
        find.byKey(const ValueKey<String>('message-row-o29'));
    expect(older, findsOneWidget);
    final double olderBefore = tester.getTopLeft(older).dy;
    final double controlBefore =
        tester.getTopLeft(find.byType(CollapsedRunRow)).dy;

    await tester.tap(find.byType(CollapsedRunRow));
    await tester.pumpAndSettle();

    expect(find.text('V'), findsOneWidget, reason: '组已展开');
    expect(find.byType(ToolCallCard), findsAtLeastNWidgets(1));
    expect(
      tester.getTopLeft(older).dy,
      closeTo(olderBefore, 1.0),
      reason: '控制条上方的内容不许移动',
    );
    expect(
      tester.getTopLeft(find.byType(CollapsedRunRow)).dy,
      closeTo(controlBefore, 1.0),
      reason: '控制条钉住，组员向下展开',
    );
  });

  testWidgets('展开 50 条工具：每 20 条一条分段线', (
    WidgetTester tester,
  ) async {
    tester.view.physicalSize = const Size(1000, 2400);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final MessageFeed feed = MessageFeed();
    final RunSummary run = runOf(
      id: 'run:0-49',
      fromSeq: 0,
      toSeq: 49,
      tools: 50,
    );
    run.members.addAll(<ChatMessage>[
      for (int i = 0; i < 50; i++) tool('t$i', 'read'),
    ]);
    run.membersLoaded = true;
    feed.resetTailUnits(
      offset: 0,
      total: 1,
      units: <FeedRow>[
        FeedRow(
          message: null,
          globalIndex: 0,
          run: run,
          unitId: run.runId,
          span: 50,
        ),
      ],
      hasMore: false,
    );

    await tester.pumpWidget(
      MaterialApp(home: Scaffold(body: MessageList(feed: feed))),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byType(CollapsedRunRow));
    await tester.pumpAndSettle();

    expect(find.byType(ToolCallCard), findsNWidgets(50));
    expect(
      find.byType(Divider),
      findsNWidgets(2),
      reason: '50 条 = 20 / 40 两条分段线，避免一堵 25px 行距的墙',
    );
  });
}
