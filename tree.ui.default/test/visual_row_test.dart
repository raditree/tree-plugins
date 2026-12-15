import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:tree_ui_default/ui/models/message.dart';
import 'package:tree_ui_default/ui/run_window_service.dart';
import 'package:tree_ui_default/ui/services/message_feed.dart';
import 'package:tree_ui_default/ui/widgets/collapsed_run_row.dart';
import 'package:tree_ui_default/ui/widgets/message_list.dart';
import 'package:tree_ui_default/ui/widgets/tool_call_card.dart';

import 'scroll_probe.dart';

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

  testWidgets('实时尾段并入紧邻的服务端 run 单元：一根折叠条（不单开一组）', (
    WidgetTester tester,
  ) async {
    final MessageFeed feed = MessageFeed();
    final RunSummary run = runOf(
      id: 'run:0-23',
      fromSeq: 0,
      toSeq: 23,
      tools: 3,
      name: 'read',
    );
    run.members.addAll(<ChatMessage>[
      for (int i = 0; i < 3; i++) tool('h$i', 'read'),
    ]);
    run.membersLoaded = true;
    // 首屏从 /units 拿到的历史：最后一个单元是这个 run；之后实时到达的连续
    // 工具行（t1 / t2）落在它**更新**的那一侧（units 按最旧在前给）。
    feed.resetTailUnits(
      offset: 0,
      total: 3,
      units: <FeedRow>[
        FeedRow(
          message: null,
          globalIndex: 0,
          run: run,
          unitId: run.runId,
          span: 3,
        ),
        FeedRow(message: tool('t1', 'read'), globalIndex: 1, unitId: 'msg:t1'),
        FeedRow(message: tool('t2', 'grep'), globalIndex: 2, unitId: 'msg:t2'),
      ],
      hasMore: false,
    );

    await tester.pumpWidget(
      MaterialApp(home: Scaffold(body: MessageList(feed: feed))),
    );
    await tester.pumpAndSettle();

    expect(find.byType(CollapsedRunRow), findsOneWidget,
        reason: '实时到达的连续工具行要并入紧邻的 run 单元，不另开一根折叠条');
    // 控制条计数含并入的实时尾段：3 读 + 1 读 + 1 搜索（grep）
    expect(find.textContaining('读取×4'), findsOneWidget);
    expect(find.textContaining('搜索×1'), findsOneWidget);

    await tester.tap(find.byType(CollapsedRunRow));
    await tester.pumpAndSettle();
    // 展开窗口里既有服务端组员，也有并入的实时尾段
    expect(find.byType(ToolCallCard), findsNWidgets(5));
    expect(
      find.byKey(ValueKey<String>('run-window-${run.runId}')),
      findsOneWidget,
    );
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

  testWidgets('展开 50 条工具：落在一块固定高度窗口里，不再有「展开更多」', (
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

    // 展开 = 控制条下面多一扇**窗口**（key 带 runId），全程没有「展开更多」按钮
    expect(
      find.byKey(ValueKey<String>('run-window-${run.runId}')),
      findsOneWidget,
      reason: '展开组员落在一块固定高度的窗口里',
    );
    expect(find.textContaining('展开更多'), findsNothing);
    expect(find.byType(Divider), findsNothing, reason: '窗口里不再画分段线');

    // 窗口内是懒构建的：50 条不会一次全进树，但最新端那几条看得见
    final int shown = find.byType(ToolCallCard).evaluate().length;
    expect(shown, greaterThan(0));
    expect(shown, lessThan(50), reason: '窗口只按高度铺满，剩下的在窗口里滚');

    // 窗口高度 = 内容高夹到设置值（这里 50×~29 > 400 ⇒ 顶到设置值）
    final Size window = tester.getSize(
      find.byKey(ValueKey<String>('run-window-${run.runId}')),
    );
    expect(window.height, closeTo(RunWindowService.instance.height, 1.0));
  });

  testWidgets('unit 最旧端补页：maxScrollExtent 增长且还能继续向上滚', (
    WidgetTester tester,
  ) async {
    tester.view.physicalSize = const Size(800, 600);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final MessageFeed feed = MessageFeed();
    final RunSummary run = runOf(
      id: 'run:0-499',
      fromSeq: 0,
      toSeq: 499,
      tools: 500,
    );
    // 窗口最旧端是一个长 run（折叠成 1 行），更旧的一页还在服务端。
    feed.resetTailUnits(
      offset: 30,
      total: 200,
      units: <FeedRow>[
        FeedRow(
          message: null,
          globalIndex: 30,
          run: run,
          unitId: run.runId,
          span: 500,
        ),
        for (int i = 31; i <= 90; i++) messageRow('m$i', i),
      ],
      hasMore: true,
    );

    final GlobalKey<ScrollHarnessState> key = GlobalKey<ScrollHarnessState>();
    bool appended = false;
    bool armed = false;
    await tester.pumpWidget(
      ScrollHarness(
        key: key,
        feed: feed,
        onNeedOlder: () {
          // 首帧的估算偏低会先请求一次；用例要的是"滚到最旧端时补的那一页"。
          if (!armed || appended) return;
          appended = true;
          feed.appendOlderUnits(
            offset: 0,
            total: 200,
            units: <FeedRow>[
              for (int i = 0; i < 30; i++) messageRow('m$i', i),
            ],
            hasMore: true,
          );
          key.currentState?.structuralChange();
        },
      ),
    );
    await tester.pumpAndSettle();

    ScrollPosition pos() =>
        tester.state<ScrollableState>(find.byType(Scrollable)).position;
    final double maxBefore = pos().maxScrollExtent;

    // 一点点滚到最旧端：一旦触发补页就停下，留着"继续向上滚"的空间。
    armed = true;
    int guard = 0;
    while (!appended && guard++ < 40) {
      await tester.drag(find.byType(ListView), const Offset(0, 300));
      await tester.pump();
    }
    await tester.pumpAndSettle();

    expect(appended, isTrue, reason: '滚到最旧端附近要补更旧的一页');
    expect(feed.rows.length, 91, reason: '补回的 30 个单元都进窗口了');
    expect(
      pos().maxScrollExtent,
      greaterThan(maxBefore + 1),
      reason: '补页后 maxScrollExtent 必须增长（不是假顶端）',
    );

    final double pixelsAtAppend = pos().pixels;
    final double maxAtAppend = pos().maxScrollExtent;

    // 无输入 20 帧：补页不能连锁触发。
    final int calls = key.currentState!.needOlderCalls;
    for (int i = 0; i < 20; i++) {
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(
      key.currentState!.needOlderCalls - calls,
      lessThanOrEqualTo(1),
      reason: '无用户输入 20 帧内补页请求 ≤1',
    );

    // 继续向上滚：pixels 还能增大（更旧的消息在上面）。
    await tester.drag(find.byType(ListView), const Offset(0, 400));
    await tester.pumpAndSettle();
    expect(
      pos().pixels,
      greaterThan(pixelsAtAppend + 100),
      reason: '补页后还能继续向上滚',
    );
    expect(maxAtAppend, greaterThan(pixelsAtAppend), reason: '补页时视口不在顶端');
  });

  testWidgets('unit 模式滚轮：scrollDelta 向上（负）把 pixels 推大', (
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
      total: 121,
      units: <FeedRow>[
        FeedRow(
          message: null,
          globalIndex: 0,
          run: run,
          unitId: run.runId,
          span: 500,
        ),
        for (int i = 1; i <= 120; i++) messageRow('m$i', i),
      ],
      hasMore: false,
    );

    await tester.pumpWidget(
      MaterialApp(home: Scaffold(body: MessageList(feed: feed))),
    );
    await tester.pumpAndSettle();

    final ScrollPosition pos =
        tester.state<ScrollableState>(find.byType(Scrollable)).position;
    expect(pos.pixels, 0);
    expect(pos.maxScrollExtent, greaterThan(500));

    // 反向列表里框架会把滚动方向翻一次：scrollDelta.dy < 0 = 向更旧。
    final TestPointer pointer = TestPointer(1, PointerDeviceKind.mouse);
    await tester.sendEventToBinding(
      pointer.hover(tester.getCenter(find.byType(ListView))),
    );
    await tester.sendEventToBinding(pointer.scroll(const Offset(0, -200)));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    expect(pos.pixels, greaterThan(10), reason: '滚轮必须真的推动视口');
  });

  testWidgets('unit 多页连续滚轮：补页链走完前视口不中途卡住', (
    WidgetTester tester,
  ) async {
    tester.view.physicalSize = const Size(900, 700);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    const int total = 260;
    const int pageSize = 50;
    final MessageFeed feed = MessageFeed();
    // 首屏只有末尾一页（模拟真实会话：更旧的还在服务端）。
    feed.resetTailUnits(
      offset: total - pageSize,
      total: total,
      units: <FeedRow>[
        for (int i = total - pageSize; i < total; i++) messageRow('m$i', i),
      ],
      hasMore: true,
    );

    final GlobalKey<ScrollHarnessState> key = GlobalKey<ScrollHarnessState>();
    bool loading = false;
    int appends = 0;

    // 面板侧 `_loadOlder` 的等价物：**异步**补页（网络延迟 40ms），到货后
    // `appendOlderUnits` + revision 递增。连续滚轮期间请求会被 loading 挡住，
    // 这正是真机上的时序。
    void scheduleOlder() {
      if (loading || !feed.hasOlder) return;
      loading = true;
      final int oldest = feed.oldestIndex;
      Future<void>.delayed(const Duration(milliseconds: 40), () {
        loading = false;
        if (!feed.hasOlder) return;
        final int start = oldest > pageSize ? oldest - pageSize : 0;
        final bool ok = feed.appendOlderUnits(
          offset: start,
          total: total,
          units: <FeedRow>[
            for (int i = start; i < oldest; i++) messageRow('m$i', i),
          ],
          hasMore: start > 0,
        );
        if (!ok) return;
        appends++;
        key.currentState?.structuralChange();
      });
    }

    await tester.pumpWidget(
      ScrollHarness(key: key, feed: feed, onNeedOlder: scheduleOlder),
    );
    await tester.pumpAndSettle();

    final ScrollPosition pos =
        tester.state<ScrollableState>(find.byType(Scrollable)).position;
    final TestPointer pointer = TestPointer(7, PointerDeviceKind.mouse);
    await tester.sendEventToBinding(
      pointer.hover(tester.getCenter(find.byType(ListView))),
    );

    double last = pos.pixels;
    int stalls = 0;
    for (int i = 0; i < 400; i++) {
      await tester.sendEventToBinding(pointer.scroll(const Offset(0, -200)));
      for (int f = 0; f < 4; f++) {
        await tester.pump(const Duration(milliseconds: 16));
      }
      // 还有更旧的没加载 / 没到顶，却在连续滚轮下**一点没动** = 卡住。
      if (pos.pixels - last < 0.5 && pos.pixels < pos.maxScrollExtent - 0.5) {
        stalls++;
      }
      last = pos.pixels;
    }

    expect(
      appends,
      greaterThanOrEqualTo(4),
      reason: '更旧的多页必须被补页链全部拉回（当前 appends=$appends）',
    );
    expect(feed.exhausted, isTrue, reason: '补到全局下标 0 才算走到最旧端');
    expect(feed.rows.length, total);
    expect(
      pos.pixels,
      greaterThan(pos.maxScrollExtent - 1),
      reason: '连续上滚必须能到达最旧端（卡在 pixels=${pos.pixels} / '
          'max=${pos.maxScrollExtent}，卡顿帧=$stalls）',
    );
  });
}
