import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:tree_ui_default/ui/metrics/row_metrics.dart';
import 'package:tree_ui_default/ui/models/message.dart';
import 'package:tree_ui_default/ui/run_window_service.dart';
import 'package:tree_ui_default/ui/services/message_feed.dart';
import 'package:tree_ui_default/ui/widgets/collapsed_run_row.dart';
import 'package:tree_ui_default/ui/widgets/message_list.dart';
import 'package:tree_ui_default/ui/widgets/tool_call_card.dart';

/// 展开组的**固定高度滑动窗口**（用户 2026-12-06：「现在这个是用展开更多，用起来
/// 不舒服，改成展开折叠的固定窗口大小 + 窗口内滚动，不用这个展开更多的按钮了」
/// 「固定高度，高度可在设置页外观中配置」「不用套一层边界/壳」）。
///
/// 钉住的四件事：
/// 1. 展开 = 控制条下面**一扇窗口**，没有「展开更多」按钮、没有分段线；
/// 2. 高度 = 内容高**夹到**设置值（小组缩到内容高，长组停在设置值）；
/// 3. 窗口高度跟着设置值即时变（[RunWindowService]）；
/// 4. 工作期**最底下那组默认展开**（原「底部 N 张豁免折叠」的替代），非最新组不自动开。
void main() {
  setUp(() {
    // 展开态是进程内共享状态（标尺也读它），每个用例从干净状态开始
    RowExpandStore.instance.clear();
    RunWindowService.instance.setHeight(RunWindowService.defaultHeight);
  });
  tearDown(() {
    RunWindowService.instance.setHeight(RunWindowService.defaultHeight);
  });

  ChatMessage text(String id) => ChatMessage(
        id: id,
        role: 'agent',
        content: '正文 $id',
        timestamp: DateTime(2026, 1, 1),
      );

  ChatMessage tool(String id) => ChatMessage(
        id: id,
        role: 'agent',
        content: '',
        timestamp: DateTime(2026, 1, 1),
        kind: 'tool',
        toolName: 'read',
        preview: 'read $id',
      );

  /// 一个 run 单元（组员按需拉：这里可以给 0 条 = 还没到货）
  FeedRow runRow({
    required String id,
    required int globalIndex,
    required int count,
    required List<ChatMessage> members,
    bool loaded = true,
    bool hasMore = false,
  }) {
    final RunSummary run = RunSummary(
      runId: id,
      fromSeq: 0,
      toSeq: count,
      toolCount: count,
      thinkingCount: 0,
      messageCount: count,
      toolCountsByName: <String, int>{'read': count},
      anchorId: 'a$globalIndex',
    );
    run.members.addAll(members);
    run.membersLoaded = loaded;
    run.membersHasMore = hasMore;
    return FeedRow(
      message: null,
      globalIndex: globalIndex,
      run: run,
      unitId: id,
      span: count,
    );
  }

  Widget app(MessageFeed feed, {bool working = false}) => MaterialApp(
        home: Scaffold(
          body: MessageList(feed: feed, working: working, revision: 1),
        ),
      );

  double windowHeight(WidgetTester tester, String runId) => tester
      .getSize(find.byKey(ValueKey<String>('run-window-$runId')))
      .height;

  testWidgets('长组：展开成固定高度窗口，窗口内滚，没有「展开更多」', (
    WidgetTester tester,
  ) async {
    tester.view.physicalSize = const Size(1000, 2000);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final MessageFeed feed = MessageFeed();
    feed.resetTailUnits(
      offset: 0,
      total: 1,
      units: <FeedRow>[
        runRow(
          id: 'run:0-59',
          globalIndex: 0,
          count: 60,
          members: <ChatMessage>[for (int i = 0; i < 60; i++) tool('t$i')],
        ),
      ],
      hasMore: false,
    );

    await tester.pumpWidget(app(feed));
    await tester.pumpAndSettle();
    await tester.tap(find.byType(CollapsedRunRow));
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey<String>('run-window-run:0-59')),
        findsOneWidget);
    expect(find.textContaining('展开更多'), findsNothing);
    expect(find.text('V'), findsOneWidget, reason: '控制条行尾变成已展开');
    expect(
      windowHeight(tester, 'run:0-59'),
      closeTo(RunWindowService.defaultHeight, 1.0),
      reason: '60 条远超窗口 ⇒ 停在设置高度',
    );
    final int shown = find.byType(ToolCallCard).evaluate().length;
    expect(shown, greaterThan(0));
    expect(shown, lessThan(60), reason: '窗口内懒构建，不一次摊完');
  });

  testWidgets('小组：窗口缩到内容高，不留一块空白', (WidgetTester tester) async {
    tester.view.physicalSize = const Size(1000, 2000);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final MessageFeed feed = MessageFeed();
    feed.resetTailUnits(
      offset: 0,
      total: 1,
      units: <FeedRow>[
        runRow(
          id: 'run:0-2',
          globalIndex: 0,
          count: 3,
          members: <ChatMessage>[tool('a'), tool('b'), tool('c')],
        ),
      ],
      hasMore: false,
    );

    await tester.pumpWidget(app(feed));
    await tester.pumpAndSettle();
    await tester.tap(find.byType(CollapsedRunRow));
    await tester.pumpAndSettle();

    expect(find.byType(ToolCallCard), findsNWidgets(3));
    final double window = windowHeight(tester, 'run:0-2');
    expect(window, lessThan(RunWindowService.defaultHeight),
        reason: '3 条组员 ⇒ 窗口缩到内容高');
    expect(window, greaterThan(0));
  });

  testWidgets('设置值改了：窗口高度当场跟着变（不用重启 / 重开）', (
    WidgetTester tester,
  ) async {
    tester.view.physicalSize = const Size(1000, 2400);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final MessageFeed feed = MessageFeed();
    feed.resetTailUnits(
      offset: 0,
      total: 1,
      units: <FeedRow>[
        runRow(
          id: 'run:0-99',
          globalIndex: 0,
          count: 100,
          members: <ChatMessage>[for (int i = 0; i < 100; i++) tool('t$i')],
        ),
      ],
      hasMore: false,
    );

    await tester.pumpWidget(app(feed));
    await tester.pumpAndSettle();
    await tester.tap(find.byType(CollapsedRunRow));
    await tester.pumpAndSettle();
    expect(windowHeight(tester, 'run:0-99'),
        closeTo(RunWindowService.defaultHeight, 1.0));

    // 「设置 → 外观 → 工具组展开窗口」拖到 240px（列表自己监听服务，不用重开）
    RunWindowService.instance.setHeight(240);
    await tester.pumpAndSettle();
    expect(windowHeight(tester, 'run:0-99'), closeTo(240, 1.0),
        reason: '窗口高度读的就是设置值，改完当场生效');
  });

  testWidgets('组员还没到货：按条数先估一块，不撑满设置值再缩回去', (
    WidgetTester tester,
  ) async {
    tester.view.physicalSize = const Size(1000, 2000);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final MessageFeed feed = MessageFeed();
    feed.resetTailUnits(
      offset: 0,
      total: 1,
      units: <FeedRow>[
        // 2 条组员、还没拉到（members 空）
        runRow(
          id: 'run:0-1',
          globalIndex: 0,
          count: 2,
          members: const <ChatMessage>[],
          loaded: false,
          hasMore: true,
        ),
      ],
      hasMore: false,
    );

    await tester.pumpWidget(app(feed));
    await tester.pumpAndSettle();
    await tester.tap(find.byType(CollapsedRunRow));
    await tester.pumpAndSettle();

    final double window = windowHeight(tester, 'run:0-1');
    expect(window, lessThan(RunWindowService.defaultHeight),
        reason: '2 条的组不撑满 400px');
    expect(find.textContaining('上滑加载更早的组员'), findsOneWidget);
  });

  testWidgets('工作期最底下那组默认展开；更上面的组不自动展开', (
    WidgetTester tester,
  ) async {
    tester.view.physicalSize = const Size(1000, 2000);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final MessageFeed feed = MessageFeed();
    feed.resetTailUnits(
      offset: 0,
      total: 4,
      units: <FeedRow>[
        // 单元按**升序**（最旧在前）灌入：feed 内部逐条插到最新端
        FeedRow(
          message: text('m3'),
          globalIndex: 3,
          unitId: 'msg:m3',
        ),
        runRow(
          id: 'run:0-1',
          globalIndex: 2,
          count: 2,
          members: <ChatMessage>[tool('c'), tool('d')],
        ),
        FeedRow(
          message: text('m2'),
          globalIndex: 1,
          unitId: 'msg:m2',
        ),
        runRow(
          id: 'run:2-3',
          globalIndex: 0,
          count: 2,
          members: <ChatMessage>[tool('a'), tool('b')],
        ),
      ],
      hasMore: false,
    );

    await tester.pumpWidget(app(feed));
    await tester.pumpAndSettle();
    // 不工作：两个组都收起
    expect(find.byType(ToolCallCard), findsNothing);

    await tester.pumpWidget(app(feed, working: true));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey<String>('run-window-run:2-3')),
        findsOneWidget,
        reason: '最底下那组默认展开');
    expect(find.byKey(const ValueKey<String>('run-window-run:0-1')),
        findsNothing,
        reason: '更上面的组不自动展开');
    expect(find.byType(ToolCallCard), findsNWidgets(2));
  });
}
