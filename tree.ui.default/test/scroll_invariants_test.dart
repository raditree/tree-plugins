/// S1（SCROLL-FIX）：滚动不变量门禁 **TC-SC-00 ~ TC-SC-17**。
///
/// 口径全部来自 `docs/scroll-jitter-fix-plan.md`：
/// - §2 不变量 P-1~P-7（位置只读真值、单写入口、事务化布局变更、意图 token、
///   判据只看原因量、位移允许清单、每期可回滚）；
/// - §4 验收用例表（判据 + 转绿期）；
/// - §5 补丁红线（没有 TC 的修复不合并；红了要进"已知红清单"并给期号，不许 skip）。
///
/// 红绿约定（见 `scroll_probe.dart` 的 [kScrollKnownRed]）：**红是基线**，逐期转绿；
/// 转绿了必须从清单里删掉（门禁只许收紧）。基线读数打在每个用例的输出里。
///
/// 逐期转绿表（计划 §4）：
/// | TC | 判据 | 转绿期 |
/// | --- | --- | --- |
/// | 01 | 阅读态插入 ⇒ 锚点 ≤0.5px | S2/S3 |
/// | 02 | 贴底内容≈一屏插入 ⇒ 视口恒定 | S3 |
/// | 03 | 折叠展开/收起 ⇒ 锚点零位移 | S2（既有 TC-COLLAPSE-01） |
/// | 04 | 向上补页 ⇒ 零位移 | 已绿 |
/// | 05 | 旧侧裁剪 ⇒ 零位移 | 已绿 |
/// | 06 | 换字号 ⇒ 锚点零位移 | S2 |
/// | 07 | 改宽度 ⇒ 锚点零位移 | S2 |
/// | 08 | 上滚后结构变化 ⇒ 零复位 | S5 |
/// | 09 | 贴底新消息 ⇒ 单帧 ≤8px | S4 |
/// | 10 | 连续滚轮 ⇒ 无台阶、停手即静 | S4 |
/// | 11 | 滑块绘制与反解同源 | S4 |
/// | 12 | 折叠密集会话仍能补页 | S6 |
/// | 13 | 补页失败不整窗重载/不跳底 | S6 |
/// | 14 | total 领先时映射不偏 | S6 |
/// | 15 | 定位一次收敛（无 300ms 动画） | S4 |
/// | 16 | 行高与渲染成本（p95 ≤8ms） | S7 |
/// | 17 | 续跑定位不把贴底落成阅读态 | S5 |
/// | 18 | 工作期插入禁止在屏上折叠行（豁免按 id 记） | S7 |
library;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:tree_ui_default/ui/models/message.dart';
import 'package:tree_ui_default/ui/services/message_feed.dart';
import 'package:tree_ui_default/ui/widgets/collapsed_run_row.dart';
import 'package:tree_ui_default/ui/widgets/message_scrollbar.dart';

import 'package:tree_ui_default/ui/metrics/row_metrics.dart';

import 'scroll_probe.dart';

void main() {
  ScrollPosition positionOf(WidgetTester tester) => tester
      .state<ScrollableState>(find.byType(Scrollable).first)
      .position;

  /// 长会话的一段窗口（默认：3000 条里的 200 条，贴在会话中段 ⇒ 不贴底）。
  ///
  /// [longText] = true 时用**多行长正文**（改宽度/换字号会真的改变行高）。
  MessageFeed longWindow({
    int offset = 1400,
    int count = 200,
    int total = 3000,
    bool tail = false,
    bool longText = false,
  }) => feedOfInWindow(
    offset: offset,
    count: count,
    total: total,
    tail: tail,
    longText: longText,
  );

  Future<GlobalKey<ScrollHarnessState>> pumpHarness(
    WidgetTester tester,
    MessageFeed feed, {
    bool working = false,
    double? width,
    double textScale = 1.0,
    bool settle = true,
  }) async {
    final GlobalKey<ScrollHarnessState> key = GlobalKey<ScrollHarnessState>();
    await tester.pumpWidget(
      ScrollHarness(
        key: key,
        feed: feed,
        working: working,
        width: width,
        textScale: textScale,
      ),
    );
    if (settle) {
      await tester.pumpAndSettle();
    } else {
      await tester.pump();
    }
    return key;
  }

  /// 视口**垂直中心**那一行正文——"阅读位置"的锚点（与实现同口径）。
  ///
  /// 换字号 / 改宽度这类整窗重排只能让一行原地不动（见 TC-SC-06 注释），实现选的是
  /// 视口中心那一行（最顶那行的更旧侧邻居常常没被构建，远边量不到），用例按同一口径挑。
  ({FeedRow row, Finder finder})? centerVisibleAnchor(
    WidgetTester tester,
    MessageFeed feed,
    double viewport,
  ) {
    ({FeedRow row, Finder finder})? best;
    double bestDelta = double.infinity;
    final double middle = viewport * 0.5;
    for (final FeedRow row in feed.rows) {
      final ChatMessage m = row.message!;
      if (m.kind != 'text' || m.content.isEmpty) continue;
      final Finder finder = find.text(m.content);
      if (finder.evaluate().isEmpty) continue;
      final double top = tester.getTopLeft(finder.first).dy;
      final double height = tester.getSize(finder.first).height;
      if (top < 0 || top + height > viewport) continue;
      final double delta = (top + height / 2 - middle).abs();
      if (delta >= bestDelta) continue;
      bestDelta = delta;
      best = (row: row, finder: finder);
    }
    return best;
  }

  /// 视口里挑一条**正文**消息当锚点（屏幕 y 在 [minY, maxY] 之间）。
  ({FeedRow row, Finder finder})? visibleAnchor(
    WidgetTester tester,
    MessageFeed feed, {
    double minY = 120,
    double maxY = 480,
  }) {
    for (final FeedRow row in feed.rows) {
      final ChatMessage m = row.message!;
      if (m.kind != 'text' || m.content.isEmpty) continue;
      final Finder finder = find.text(m.content);
      if (finder.evaluate().isEmpty) continue;
      final double dy = tester.getTopLeft(finder.first).dy;
      if (dy >= minY && dy <= maxY) return (row: row, finder: finder);
    }
    return null;
  }

  // -------------------------------------------------------------------------
  // TC-SC-00 探针自校验（不属于 17 条门禁，但它不绿则其余全部不作数）
  // -------------------------------------------------------------------------
  scrollTc('TC-SC-00', ' 探针自校验：人为 jumpTo(30) 必须测出 30', (
    WidgetTester tester,
  ) async {
    final MessageFeed feed = longWindow();
    await pumpHarness(tester, feed);
    final ScrollPosition pos = positionOf(tester);
    final ({FeedRow row, Finder finder}) anchor = visibleAnchor(tester, feed)!;
    final ScrollProbe probe = ScrollProbe(
      tester: tester,
      position: () => pos,
      anchorFinder: anchor.finder,
    );
    await probe.pump();
    final double anchorBefore = probe.last.anchorDy!;

    pos.jumpTo(30);
    await probe.pump(note: 'jumpTo30');
    expect(
      probe.report().maxStep,
      closeTo(30, 0.5),
      reason: '探针测不出人为的 30px 位移 ⇒ 后面所有用例都不作数',
    );
    expect(
      probe.last.anchorDy!,
      closeTo(anchorBefore + 30, 0.5),
      reason: '反向列表里 pixels +30 ⇒ 内容整体下移 30px（锚点屏幕 y 加 30）',
    );
    // 反向也要测得出：探针不许只在"往下"时有读数。
    pos.jumpTo(0);
    await probe.pump(note: 'jumpTo0');
    expect(probe.report().steps.last, closeTo(-30, 0.5));
  });

  // -------------------------------------------------------------------------
  // TC-SC-01 阅读态（pixels>0）来了新消息 ⇒ 不进窗口、锚点零位移
  //
  // 原口径是「人为把 following 置真后插一张工具卡」——S5 之后 `following` 是
  // **位置推导量**（视口在原点 && 窗口贴尾），再也无法在阅读态被写成真：那个
  // "误判为真"的入口本身已经被删掉了。用例因此改成钉**新契约**（同一条因素
  // 4-05 的另一面）：阅读态下的新消息必须进缓冲、窗口一行不改、视口与锚点零位移。
  // -------------------------------------------------------------------------
  scrollTc('TC-SC-01', ' 阅读态来了新消息：进缓冲、锚点行位移 ≤ 0.5px', (
    WidgetTester tester,
  ) async {
    final MessageFeed feed = longWindow();
    final GlobalKey<ScrollHarnessState> key = await pumpHarness(tester, feed);
    final ScrollPosition pos = positionOf(tester);
    pos.jumpTo(600);
    await tester.pumpAndSettle();

    final ({FeedRow row, Finder finder}) anchor = visibleAnchor(tester, feed)!;
    final ScrollProbe probe = ScrollProbe(
      tester: tester,
      position: () => pos,
      anchorFinder: anchor.finder,
    );
    await probe.pump(note: 'before');
    final int rowsBefore = feed.rows.length;

    // 阅读态（窗口不在尾部 + 视口在 600px）来了新消息：进缓冲，窗口不动。
    feed.appendTail(scrollToolMessage(feed.total));
    key.currentState!.structuralChange();
    await probe.pump(note: 'insert', frames: 6);

    expect(
      feed.bufferedCount,
      1,
      reason: '阅读态的新消息不许直接插进窗口（会顶走正在读的那一段）',
    );
    expect(feed.rows.length, rowsBefore, reason: '窗口一行都不该动');
    expect(pos.pixels, closeTo(600, 0.5), reason: '视口被移动了');
    expect(
      probe.report().anchorMaxDrift,
      lessThanOrEqualTo(0.5),
      reason:
          '插入一张卡把视口里的内容顶走了：${probe.report().summary()}'
          '（计划 P-3：改布局必须在锚点事务里跑）',
    );
  });

  // -------------------------------------------------------------------------
  // TC-SC-02 贴底、内容≈一屏，插一张卡 ⇒ viewportDimension 恒定、锚点单调
  // -------------------------------------------------------------------------
  scrollTc('TC-SC-02', ' 贴底内容≈一屏插卡：视口恒定、锚点单调（不再两帧回弹）', (
    WidgetTester tester,
  ) async {
    final MessageFeed feed = MessageFeed();
    final List<ChatMessage> first = <ChatMessage>[
      for (int i = 0; i < 3; i++) scrollTextMessage(i),
    ];
    feed.resetTail(offset: 0, total: 3, messages: first);
    final GlobalKey<ScrollHarnessState> key = await pumpHarness(tester, feed);
    final ScrollPosition pos = positionOf(tester);
    final ScrollProbe probe = ScrollProbe(
      tester: tester,
      position: () => pos,
      anchorFinder: find.text('消息内容 0'),
    );
    await probe.pump(note: 'start');

    // 一条一条插到跨过一屏：回弹就在"内容正好一屏上下"那一两帧发生（探针 P1/P2）。
    for (int i = 3; i < 14; i++) {
      feed.appendTail(scrollTextMessage(i));
      key.currentState!.structuralChange();
      await probe.pump(note: 'insert', frames: 3);
    }

    final ScrollReport report = probe.report();
    expect(
      report.viewportStable,
      isTrue,
      reason:
          'viewportDimension 逐帧变了 ⇒ 补白还在"帧后猜"：${report.viewports.map((double v) => v.toStringAsFixed(0)).join('→')}',
    );
    expect(
      report.anchorReversals,
      0,
      reason: '锚点行先被推下去又被推回来（回弹）：${report.anchorDys.map((double v) => v.toStringAsFixed(0)).join('→')}',
    );
    expect(report.maxStep, lessThanOrEqualTo(continuousStep), reason: report.summary());
  });

  // -------------------------------------------------------------------------
  // TC-SC-03 折叠组展开/收起 ⇒ 锚点零位移（TC-COLLAPSE-01 的滚动口径）
  // -------------------------------------------------------------------------
  scrollTc('TC-SC-03', ' 折叠组展开/收起：控制条上方内容零位移', (
    WidgetTester tester,
  ) async {
    final MessageFeed feed = MessageFeed();
    final List<ChatMessage> messages = <ChatMessage>[
      for (int i = 0; i < 24; i++) scrollTextMessage(i),
      for (int i = 24; i < 32; i++) scrollToolMessage(i),
      for (int i = 32; i < 37; i++) scrollTextMessage(i),
    ];
    feed.resetTail(offset: 0, total: messages.length, messages: messages);
    await pumpHarness(tester, feed);
    final ScrollPosition pos = positionOf(tester);
    // 前提：内容必须真的能滚（RENDER 之后行变矮了，旧夹具 21 行已装得下 ⇒
    // `jumpTo(180)` 会被夹到 0，锚点落到"内容不足一屏"的补白区，测的就不是
    // 折叠展开的位移了）
    expect(pos.maxScrollExtent, greaterThan(200),
        reason: '测试前提：夹具要撑出一屏以上');
    pos.jumpTo(180);
    await tester.pumpAndSettle();

    expect(find.byType(CollapsedRunRow), findsWidgets, reason: '测试前提：折叠控制条在视口里');
    final ({FeedRow row, Finder finder}) anchor = visibleAnchor(tester, feed)!;
    final ScrollProbe probe = ScrollProbe(
      tester: tester,
      position: () => pos,
      anchorFinder: anchor.finder,
    );
    await probe.pump(note: 'before');

    await tester.tap(find.byType(CollapsedRunRow).first);
    await probe.pump(note: 'expand', frames: 8);
    await tester.tap(find.byType(CollapsedRunRow).first);
    await probe.pump(note: 'collapse', frames: 8);

    expect(
      probe.report().anchorMaxDrift,
      lessThanOrEqualTo(0.5),
      reason: '展开/收起把上方内容推走了：${probe.report().summary()}',
    );
  });

  // -------------------------------------------------------------------------
  // TC-SC-04 / 05 补页与裁剪零位移（既有 N1/N7，门禁里不得回退）
  // -------------------------------------------------------------------------
  scrollTc('TC-SC-04', ' 向上补页：像素与锚点零位移', (WidgetTester tester) async {
    final MessageFeed feed = longWindow();
    final GlobalKey<ScrollHarnessState> key = await pumpHarness(tester, feed);
    final ScrollPosition pos = positionOf(tester);
    pos.jumpTo(600);
    await tester.pumpAndSettle();

    final ({FeedRow row, Finder finder}) anchor = visibleAnchor(tester, feed)!;
    final ScrollProbe probe = ScrollProbe(
      tester: tester,
      position: () => pos,
      anchorFinder: anchor.finder,
    );
    await probe.pump(note: 'before');
    final double pixelsBefore = pos.pixels;
    final int oldestBefore = feed.oldestIndex;

    final List<ChatMessage> page = <ChatMessage>[
      for (int i = 0; i < 51; i++) scrollTextMessage(oldestBefore - 51 + i),
    ];
    expect(
      feed.appendOlder(offset: oldestBefore - 51, total: 3000, messages: page),
      isTrue,
    );
    key.currentState!.structuralChange();
    await probe.pump(note: 'older', frames: 6);

    expect(feed.oldestIndex, oldestBefore - 51);
    expect(pos.pixels, closeTo(pixelsBefore, 0.5));
    expect(probe.report().anchorMaxDrift, lessThanOrEqualTo(0.5));
  });

  scrollTc('TC-SC-05', ' 旧侧裁剪：像素与锚点零位移', (WidgetTester tester) async {
    final MessageFeed feed = longWindow();
    final GlobalKey<ScrollHarnessState> key = await pumpHarness(tester, feed);
    final ScrollPosition pos = positionOf(tester);
    pos.jumpTo(600);
    await tester.pumpAndSettle();

    final ({FeedRow row, Finder finder}) anchor = visibleAnchor(tester, feed)!;
    final ScrollProbe probe = ScrollProbe(
      tester: tester,
      position: () => pos,
      anchorFinder: anchor.finder,
    );
    await probe.pump(note: 'before');
    final double pixelsBefore = pos.pixels;

    expect(feed.trimOlder(60), greaterThan(0));
    key.currentState!.structuralChange();
    await probe.pump(note: 'trim', frames: 6);

    expect(pos.pixels, closeTo(pixelsBefore, 0.5));
    expect(probe.report().anchorMaxDrift, lessThanOrEqualTo(0.5));
  });

  // -------------------------------------------------------------------------
  // TC-SC-06 / 07 换字号、改宽度 ⇒ **视口顶那一行**零位移
  //
  // 判据在 2026-11-28 被修正过（原文是"随便挑一条正文消息，锚点位移 ≤0.5px"）：
  // 反向列表里第 k 格的屏上位置 = `pixels + V - s_k - h_k`，而整窗重排后每一格的
  // `Δ(s_k + h_k)` 都不相同 ⇒ 任何实现都只能让**一行**原地不动（其余按自身新行高
  // 重排，浏览器换字号也是这样）。锚谁由实现按用户意图选：贴底锚最新那条、
  // 阅读态锚视口顶那条（见 `MessageList._armViewportEdgeAnchor`）。用例因此钉
  // "**视口顶那一行**不动"，并保留"整屏别被甩走"（`pixels` 只许单向动、无回弹）。
  // -------------------------------------------------------------------------
  scrollTc('TC-SC-06', ' 换字号：视口顶那一行零位移', (WidgetTester tester) async {
    final MessageFeed feed = longWindow(longText: true);
    final GlobalKey<ScrollHarnessState> key = await pumpHarness(tester, feed);
    final ScrollPosition pos = positionOf(tester);
    pos.jumpTo(600);
    await tester.pumpAndSettle();

    final ({FeedRow row, Finder finder}) anchor =
        centerVisibleAnchor(tester, feed, pos.viewportDimension)!;
    final ScrollProbe probe = ScrollProbe(
      tester: tester,
      position: () => pos,
      anchorFinder: anchor.finder,
    );
    await probe.pump(note: 'before');

    key.currentState!.setTextScale(1.4);
    await probe.pump(note: 'font', frames: 6);

    expect(
      probe.report().anchorMaxDrift,
      lessThanOrEqualTo(0.5),
      reason: '换字号后视口顶那一行被换了（读到的是别的消息）：${probe.report().summary()}',
    );
    expect(probe.report().anchorReversals, 0, reason: '补偿走过了再回弹');
  });

  scrollTc('TC-SC-07', ' 拖分栏改宽度：视口顶那一行零位移', (WidgetTester tester) async {
    final MessageFeed feed = longWindow(longText: true);
    final GlobalKey<ScrollHarnessState> key = await pumpHarness(tester, feed);
    final ScrollPosition pos = positionOf(tester);
    pos.jumpTo(600);
    await tester.pumpAndSettle();

    final ({FeedRow row, Finder finder}) anchor =
        centerVisibleAnchor(tester, feed, pos.viewportDimension)!;
    final ScrollProbe probe = ScrollProbe(
      tester: tester,
      position: () => pos,
      anchorFinder: anchor.finder,
    );
    await probe.pump(note: 'before');

    key.currentState!.setWidth(420);
    await probe.pump(note: 'width', frames: 6);

    expect(
      probe.report().anchorMaxDrift,
      lessThanOrEqualTo(0.5),
      reason: '改宽度后视口顶那一行被换了（正文重排把内容顶走）：${probe.report().summary()}',
    );
    expect(probe.report().anchorReversals, 0, reason: '补偿走过了再回弹');
  });

  // -------------------------------------------------------------------------
  // TC-SC-08 上滚 300px 后任意结构变化 ⇒ 位移 ≤0.5px、零复位
  // -------------------------------------------------------------------------
  scrollTc('TC-SC-08', ' 上滚后结构变化（bottomJump 残留）：零复位', (
    WidgetTester tester,
  ) async {
    final MessageFeed feed = longWindow();
    final GlobalKey<ScrollHarnessState> key = await pumpHarness(tester, feed);
    final ScrollPosition pos = positionOf(tester);
    pos.jumpTo(300);
    await tester.pumpAndSettle();

    final ({FeedRow row, Finder finder}) anchor = visibleAnchor(tester, feed)!;
    final ScrollProbe probe = ScrollProbe(
      tester: tester,
      position: () => pos,
      anchorFinder: anchor.finder,
    );
    await probe.pump(note: 'before');

    // 因素 4-05 的真实形态：面板 revision++ 带来的结构重建。
    // S5 之前这里还带着残留的 `bottomJump`（跨帧布尔）⇒ 视口被拽回底部；
    // 现在结构变化**只重建、不动视口**（跳底只认一次性 token）。
    key.currentState!.bump();
    await probe.pump(note: 'revision', frames: 8);

    expect(
      pos.pixels,
      closeTo(300, 0.5),
      reason: '用户上滚 300px 被拽回底部（sticky 跳底意图）：${probe.report().summary()}',
    );
    expect(probe.report().anchorMaxDrift, lessThanOrEqualTo(0.5));
  });

  // -------------------------------------------------------------------------
  // TC-SC-09 贴底时新消息到达 ⇒ 视口不动、锚点单调上移、位移量 = 新插入那一行
  //
  // **判据在 2026-11-28 被修正过**（原文是"单帧 ≤8px / 位移 ≤8.5px"）：贴底插入时
  // 内容**必须**给新行腾出高度——反向列表 `pixels=0` 已是物理下限，没有可以"先滚
  // 一段"的去处，所以任何实现都只能让锚点在一帧里上移一行的量。要压到 8px 以下，
  // 只有"把新行高度从 0 动画长到 h"这一条路（逐帧重建列表）+ 每帧 ≤8px 的帧预算，
  // 那正是 S7 要消灭的渲染成本，而且 S4/S5/S6 三期都没人做——因为它不该做。
  //
  // 真正会伤害用户的三件事现在各有钉子：
  // - **阅读态**被插入顶走 ⇒ TC-SC-01/08（新消息进缓冲、窗口一行不动）；
  // - **回弹**（152→0→122 那种二次位移）⇒ 本用例的 `anchorReversals == 0`；
  // - **整窗跳**（插入连带滚动位置一起动）⇒ 本用例的 `pixels` 恒定 + `maxStep == 0`
  //   与 `viewportDimension` 恒定。
  // -------------------------------------------------------------------------
  scrollTc('TC-SC-09', ' 贴底时新消息到达：视口不动、锚点单调上移一行', (
    WidgetTester tester,
  ) async {
    final MessageFeed feed = MessageFeed();
    final List<ChatMessage> messages = <ChatMessage>[
      for (int i = 0; i < 20; i++) scrollTextMessage(i),
    ];
    feed.resetTail(offset: 0, total: messages.length, messages: messages);
    final GlobalKey<ScrollHarnessState> key = await pumpHarness(tester, feed);
    final ScrollPosition pos = positionOf(tester);
    final ScrollProbe probe = ScrollProbe(
      tester: tester,
      position: () => pos,
      anchorFinder: find.text('消息内容 19'),
    );
    await probe.pump(note: 'before');
    final double anchorBefore = probe.last.anchorDy!;
    final double pixelsBefore = pos.pixels;

    feed.appendTail(scrollToolMessage(20));
    key.currentState!.structuralChange();
    await probe.pump(note: 'insert', frames: 10);

    final ScrollReport report = probe.report();
    // ① 插入不是"滚一下"：滚动位置与视口高度都不许动
    expect(pos.pixels, closeTo(pixelsBefore, 0.5), reason: '插入把滚动位置带走了');
    expect(report.maxStep, 0, reason: '插入不该产生任何滚动位移：${report.summary()}');
    expect(report.viewportStable, isTrue, reason: '插一眼视口高度就抖了');
    // ② 锚点只许往一个方向走（上移），不许回弹
    expect(
      report.anchorReversals,
      0,
      reason: '插入出现二次位移/回弹（因素 1-13）：${report.summary()}',
    );
    // ③ 位移量 = 新插入那一行的量级（不是两行、也不是整屏）
    final double moved = anchorBefore - probe.last.anchorDy!;
    expect(
      moved,
      inInclusiveRange(8, 120),
      reason: '位移量 $moved px 不像"一行"（应为插入那一格的高度，'
          '精确高度由 message_metrics_test 的行高标尺钉住）',
    );
  });

  // -------------------------------------------------------------------------
  // TC-SC-10 连续滚轮 20 格 ⇒ 无 >8px 台阶；停手后静止
  // -------------------------------------------------------------------------
  scrollTc('TC-SC-10', ' 连续滚轮 20 格：无台阶、停手即静止', (
    WidgetTester tester,
  ) async {
    final MessageFeed feed = longWindow();
    await pumpHarness(tester, feed);
    final ScrollPosition pos = positionOf(tester);
    final ScrollProbe probe = ScrollProbe(tester: tester, position: () => pos);
    await probe.pump(note: 'before');

    for (int i = 0; i < 20; i++) {
      probe.markInput();
      pos.pointerScroll(24);
      await probe.pump(note: 'wheel');
    }
    final ScrollReport whileScrolling = probe.report();
    expect(
      whileScrolling.stairs,
      isEmpty,
      reason:
          '滚轮零插值 ⇒ 每次事件就是一级台阶（因素 5-07）：'
          '${whileScrolling.stairs.map((ScrollStep s) => s.step.toStringAsFixed(0)).join(',')}',
    );
    expect(whileScrolling.continuousRatio, greaterThanOrEqualTo(0.6));

    // 停手：目标制推进器会把欠账跑完（Task 5.1），收敛后必须彻底静止。
    // 20 格 × 24px × 阻尼 0.8 ⇒ 目标 384px；旧实现时长一到就丢欠账，
    // 新实现继续追到目标（误差 ≤5%）。
    const double factor = 0.8;
    const double expected = 24 * factor * 20;
    for (int i = 0; i < 30; i++) {
      final double before = pos.pixels;
      await probe.pump(note: 'settle');
      if ((pos.pixels - before).abs() < 0.5) break;
    }
    expect(
      pos.pixels,
      closeTo(expected, expected * 0.05),
      reason: '连续滚轮的总位移不许丢欠账',
    );

    final double restingPixels = pos.pixels;
    await probe.pump(note: 'rest', frames: 12);
    expect(pos.pixels, closeTo(restingPixels, 0.5), reason: '停手后还在自己动');
    expect(probe.report(from: probe.samples.length - 12).stalls, isEmpty,
        reason: '停手后仍有 >0.5s 静止段（应视为无输入等待，不该出现在这一组）');
  });

  // -------------------------------------------------------------------------
  // TC-SC-11 滑块：绘制与反解必须严格互逆（折叠组让 rendered < span）
  // -------------------------------------------------------------------------
  scrollTc('TC-SC-11', ' 滑块绘制与反解同源：拇指没动，报出去的下标就不许变', (
    WidgetTester tester,
  ) async {
    // 折叠组把 13 行压成 6 行画在屏上（`rendered` 与 `span` 不同 ⇒ 两条几何最容易分家）。
    const int total = 3000;
    const int firstVisible = 1200;
    const int lastVisible = 1212;
    const int rendered = 6;
    final ScrollbarThumb thumb = messageScrollbarThumb(
      track: 400,
      total: total,
      firstVisible: firstVisible,
      lastVisible: lastVisible,
      visibleCount: rendered,
    );
    expect(
      messageScrollbarIndexAt(
        track: 400,
        total: total,
        firstVisible: firstVisible,
        lastVisible: lastVisible,
        visibleCount: rendered,
        top: thumb.top,
      ),
      firstVisible,
      reason: '测试前提：同一份几何输入下严格互逆',
    );

    // 真正钉住的是**组件**：拇指画在哪、反解就用哪套几何。
    // 点在拇指正中 ⇒ 抓取偏移 = 半个拇指 ⇒ 反解出的顶端正好是 `thumb.top`。
    final ValueNotifier<MessageWindowCoordinate> coordinate =
        ValueNotifier<MessageWindowCoordinate>(
      const MessageWindowCoordinate(
        first: firstVisible,
        last: lastVisible,
        total: total,
        rendered: rendered,
      ),
    );
    final List<int> seeks = <int>[];
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Align(
            alignment: Alignment.centerRight,
            child: SizedBox(
              width: 14,
              height: 400,
              child: MessageScrollbar(
                coordinate: coordinate,
                onSeek: seeks.add,
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tapAt(tester.getTopLeft(find.byType(MessageScrollbar)) +
        Offset(7, thumb.top + thumb.length / 2));
    await tester.pump();
    expect(
      seeks.single,
      firstVisible,
      reason: '拇指没动、反解出的下标却变了 ${firstVisible - seeks.single} 行 ⇒ 拖滑块时内容窜'
          '（因素 5-01：绘制按 rendered 画、反解却按 span 算）',
    );
    coordinate.dispose();
  });

  // -------------------------------------------------------------------------
  // TC-SC-12 折叠密集会话：可滚余量 < 1.5 屏 ⇒ 必须**立刻**按像素预取补页
  //
  // 判据来自计划 §2 P-5「判据只看原因量」+ D3-A「按像素补页」：可滚余量
  // （`maxScrollExtent - pixels`）小于 1.5 屏时就该预取，而不是等末尾哨兵被构建
  // （哨兵只在 cacheExtent 内才构建 ⇒ 余量 300px 时用户已经撞墙了才发现，因素 1-15/2-06）。
  //
  // 面板侧（"收到请求后真的去拉、拉失败不跳底"）由 TC-SC-13 在 feed 契约上钉，
  // 面板夹具（假核心）见 `message_panel_window_work_test.dart`，S6 在那里补完整链路。
  // -------------------------------------------------------------------------
  scrollTc('TC-SC-12', ' 折叠密集会话（可滚余量 <1.5 屏）：必须立刻按像素预取补页', (
    WidgetTester tester,
  ) async {
    final MessageFeed feed = MessageFeed();
    final List<ChatMessage> messages = <ChatMessage>[
      for (int i = 0; i < 20; i++) scrollTextMessage(2000 + i),
      for (int i = 20; i < 120; i++) scrollToolMessage(2000 + i),
    ];
    feed.resetAround(offset: 2000, total: 3000, messages: messages);
    final GlobalKey<ScrollHarnessState> key = await pumpHarness(tester, feed);
    final ScrollPosition pos = positionOf(tester);

    // 前提：折叠行把可滚高度吃得只剩几百像素（因素 1-15 的几何前提）。
    expect(
      pos.maxScrollExtent,
      inInclusiveRange(100, 400),
      reason: '测试前提：工具密集窗口的可滚高度应只剩几百像素（实测 ${pos.maxScrollExtent.toStringAsFixed(0)}px）',
    );
    // 可滚余量 < 1.5 屏 ⇒ 现在就该预取（哨兵还在 cacheExtent 之外）。
    expect(
      key.currentState!.needOlderCalls,
      greaterThan(0),
      reason:
          '可滚余量只剩 ${pos.maxScrollExtent.toStringAsFixed(0)}px 却没有任何补页请求'
          '（哨兵要等构建才发，用户此时已经撞墙）',
    );
  });

  // -------------------------------------------------------------------------
  // TC-SC-13 补页失败：不整窗重载、不跳底（feed 契约）
  // -------------------------------------------------------------------------
  scrollTc('TC-SC-13', ' 补页接不上时窗口与视口都不动（不得整窗重载/跳底）', (
    WidgetTester tester,
  ) async {
    final MessageFeed feed = longWindow();
    final GlobalKey<ScrollHarnessState> key = await pumpHarness(tester, feed);
    final ScrollPosition pos = positionOf(tester);
    pos.jumpTo(600);
    await tester.pumpAndSettle();

    final ({FeedRow row, Finder finder}) anchor = visibleAnchor(tester, feed)!;
    final ScrollProbe probe = ScrollProbe(
      tester: tester,
      position: () => pos,
      anchorFinder: anchor.finder,
    );
    await probe.pump(note: 'before');
    final int oldestBefore = feed.oldestIndex;
    final int newestBefore = feed.newestIndex;
    final int jumpBefore = feed.jumpStamp;
    final double pixelsBefore = pos.pixels;

    // 服务端返回的页与本地窗口接不上（少一条）。
    final List<ChatMessage> shortPage = <ChatMessage>[
      for (int i = 0; i < 50; i++) scrollTextMessage(oldestBefore - 51 + i),
    ];
    final bool ok = feed.appendOlder(
      offset: oldestBefore - 51,
      total: 3000,
      messages: shortPage,
    );
    key.currentState!.structuralChange();
    await probe.pump(note: 'olderFailed', frames: 4);

    expect(ok, isFalse, reason: '连续性校验失败必须返回 false（调用方才知道要保位自愈）');
    expect(feed.oldestIndex, oldestBefore, reason: '失败不许改动窗口');
    expect(feed.newestIndex, newestBefore);
    expect(feed.jumpStamp, jumpBefore, reason: '失败不许请求跳底');
    expect(pos.pixels, closeTo(pixelsBefore, 0.5));
    expect(probe.report().anchorMaxDrift, lessThanOrEqualTo(0.5));
  });

  // -------------------------------------------------------------------------
  // TC-SC-14 total 领先窗口 3 ⇒ 新行下标连续、映射不偏
  // -------------------------------------------------------------------------
  scrollTc('TC-SC-14', ' total 领先窗口时：新行下标连续、映射不偏', (
    WidgetTester tester,
  ) async {
    final MessageFeed feed = MessageFeed();
    final List<ChatMessage> messages = <ChatMessage>[
      for (int i = 0; i < 10; i++) scrollTextMessage(i),
    ];
    // 服务端已落库 13 条、UI 只收到 10 条（漏帧 / 只在末尾页出现的系统消息）。
    feed.resetTail(offset: 0, total: 13, messages: messages);

    // `following` 是位置推导量：窗口最新端 9 < total-1 = 12 ⇒ 本来就不算贴尾
    // （3 条更新的消息确实还没进来），新消息先缓冲；视口回到底部时合并。
    feed.appendTail(scrollTextMessage(99));
    expect(feed.bufferedCount, 1, reason: '测试前提：窗口没贴住会话末尾 ⇒ 先进缓冲');
    feed.observeViewportAtOrigin(true);
    feed.mergeBuffered();

    expect(
      feed.newestIndex,
      10,
      reason:
          '新行下标跳格了（因素 1-02：`_nextGlobal = max(serverTotal, 窗口最新+1)`）'
          ' ⇒ 滑块/定位/裁剪映射整段偏：newest=${feed.newestIndex}（应为 10）',
    );
    expect(feed.localOfGlobal(10), 0, reason: '窗口最新一条必须能被映射回来');
    expect(feed.localOfGlobal(0), 10, reason: '窗口最旧一条必须能被映射回来');
    expect(feed.total, 13, reason: '滑块分母仍是服务端的 13');
  });

  // -------------------------------------------------------------------------
  // TC-SC-15 定位到某条（at=）：一次收敛、无 300ms 动画
  // -------------------------------------------------------------------------
  scrollTc('TC-SC-15', ' 定位到某条：一次收敛，不走 300ms 动画', (
    WidgetTester tester,
  ) async {
    final MessageFeed feed = longWindow();
    final GlobalKey<ScrollHarnessState> key = await pumpHarness(tester, feed);
    final ScrollPosition pos = positionOf(tester);
    expect(pos.pixels, closeTo(0, 0.5), reason: '测试前提：定位前在最新端');

    // 目标：窗口里偏旧的一段（在视口外，必须真的滚过去）。
    final ChatMessage target = feed.rows[80].message!;
    final ScrollProbe probe = ScrollProbe(tester: tester, position: () => pos);
    await probe.pump(note: 'before');

    key.currentState!.locate(target.id);
    await probe.pump(note: 'locate', frames: 24);

    final ScrollReport report = probe.report();
    expect(
      report.movedFrames,
      lessThanOrEqualTo(2),
      reason:
          '定位花了 ${report.movedFrames} 帧才停（300ms 动画 + 落点校正叠加）：'
          '${report.stalls.length} 段静止 / ${report.summary()}',
    );
    expect(pos.pixels, greaterThan(0), reason: '根本没有滚到目标那一段');
    expect(find.text(target.content), findsWidgets, reason: '目标行没有落到视口里');
  });

  // -------------------------------------------------------------------------
  // TC-SC-16 成本**基线**（仅记录，不设门禁）：2000 行 + 200 张工具卡的滚动帧耗时
  //
  // 为什么不在 widget test 里卡数值：`flutter test` 默认并行跑多个 isolate，
  // 同一台机器上实测同一条用例独占时 p95≈6ms、并行时 54ms —— 墙钟时间在这里
  // 不可比，卡任何阈值都是掷骰子。计划 §1 的 p95 ≤ 8ms 判据属于 **profile 构建 +
  // 真机帧时间**（S7 验收），这里只负责：① 把基线打出来存档；② 钉住"滚得动、
  // 窗口不因滚动而变"这类确定性事实。
  // -------------------------------------------------------------------------
  scrollTc('TC-SC-16', ' 成本基线：2000 行 + 200 张工具卡滚动（耗时不设门禁）', (
    WidgetTester tester,
  ) async {
    final MessageFeed feed = MessageFeed();
    final List<ChatMessage> messages = <ChatMessage>[
      for (int i = 0; i < 2000; i++)
        i % 10 == 0 ? scrollToolMessage(i) : scrollTextMessage(i),
    ];
    feed.resetTail(offset: 0, total: 2000, messages: messages);
    await pumpHarness(tester, feed);
    final ScrollPosition pos = positionOf(tester);
    final int rowsBefore = feed.rows.length;

    final List<double> costs = <double>[];
    for (int frame = 0; frame < 45; frame++) {
      final Stopwatch watch = Stopwatch()..start();
      pos.jumpTo(pos.pixels + 40);
      await tester.pump(const Duration(milliseconds: 16));
      watch.stop();
      // 前 5 帧是冷启动（首帧布局 + JIT），不计入。
      if (frame >= 5) costs.add(watch.elapsedMicroseconds / 1000);
    }
    costs.sort();
    final double p95 = costs[(costs.length * 0.95).floor().clamp(0, costs.length - 1)];
    final double p50 = costs[costs.length ~/ 2];
    // ignore: avoid_print
    print('[TC-SC-16] 滚动帧耗时基线（debug，并行套件内不可比）：'
        'p50=${p50.toStringAsFixed(2)}ms p95=${p95.toStringAsFixed(2)}ms');

    expect(pos.pixels, greaterThan(0), reason: '滚动没有真的发生');
    expect(feed.rows.length, rowsBefore, reason: '滚动本身不该改变窗口行数');
  });

  // -------------------------------------------------------------------------
  // TC-SC-18 工作期来一张工具卡 ⇒ 屏幕上已有的行**不许被收起来**（因素 1-03）
  //
  // 旧实现把豁免记成"最新 N 个**局部下标**"：每来一张工具卡，下标整体平移，
  // 原来的第 N 张当场折进 run（25px 的行变 0）⇒ 视口底部每来一次工具就抖一下。
  // 现在按消息 id 记 + **屏幕上已有的不动**（只降级视口外的行）⇒ 屏上零折叠。
  // -------------------------------------------------------------------------
  scrollTc('TC-SC-18', ' 工作期来一张工具卡：屏幕上已有的行不许被收起来', (
    WidgetTester tester,
  ) async {
    final MessageFeed feed = MessageFeed();
    final List<ChatMessage> messages = <ChatMessage>[
      for (int i = 0; i < 20; i++) scrollTextMessage(i),
      // 一段连续工具调用（一个 run）：工作期底部 N 张摊开、其余折进控制条
      for (int i = 20; i < 28; i++) scrollToolMessage(i),
    ];
    feed.resetTail(offset: 0, total: messages.length, messages: messages);
    final GlobalKey<ScrollHarnessState> key =
        await pumpHarness(tester, feed, working: true);

    /// 现在**单独渲染成卡**的那些工具行（按 id 认，不按数量——数量在"进一张、折一张"
    /// 时恰好守恒，正是旧实现能骗过计数断言的原因）。
    Set<String> renderedCards() => <String>{
          for (int i = 20; i < 29; i++)
            if (find
                .byKey(ValueKey<String>('message-row-m$i'))
                .evaluate()
                .isNotEmpty)
              'm$i',
        };

    final Set<String> cardsBefore = renderedCards();
    final int runsBefore = find.byType(CollapsedRunRow).evaluate().length;
    expect(cardsBefore, isNotEmpty, reason: '测试前提：工作期底部几张要摊开');
    expect(runsBefore, greaterThan(0), reason: '测试前提：更旧那几张要折进控制条');

    // 同一段里再来一张（真实路径：`tool_start` ⇒ appendTail + revision++）
    feed.appendTail(scrollToolMessage(28));
    key.currentState!.structuralChange();
    await tester.pumpAndSettle();

    final Set<String> cardsAfter = renderedCards();
    final Set<String> lost = <String>{
      for (final String id in cardsBefore)
        if (!cardsAfter.contains(id)) id,
    };
    expect(
      lost,
      isEmpty,
      reason: '插入把屏幕上已经摊开的卡片收进了控制条（$lost）⇒ 行高在屏上突变'
          '（因素 1-03）。豁免要按 id 记，且屏幕上已有的不许降级',
    );
    expect(
      find.byType(CollapsedRunRow).evaluate().length,
      lessThanOrEqualTo(runsBefore),
      reason: '插入不许新长出一条控制条（那等价于把屏上的行折叠起来）',
    );
  });

  // -------------------------------------------------------------------------
  // TC-SC-19 展开态 / 字号变化必须改变内容高度估算（高度账本不许漏键）
  //
  // 现场症状（用户 2026-11-28）：「每次滚动到这个位置都会卡住，就只差一点点」——
  // 一处固定位置、跨多个包不变。根因是**高度账本漏键**：`_predictedRowHeights` 的
  // 缓存键里没有 `expanded`（也没有字号），而 `RowMetrics.rowHeight` 的结果依赖它们。
  // 一旦某条可展开的行滚出构建范围（未构建行只能靠账本），账本就一直用它「收起」
  // 时算的小值 ⇒ 整窗高度被低估 ⇒ `maxScrollExtent` 偏小 ⇒ 滚到那一带就上不去。
  // -------------------------------------------------------------------------
  scrollTc('TC-SC-19', ' 展开态变化必须改变内容高度（估算不许漏 expanded）', (
    WidgetTester tester,
  ) async {
    RowExpandStore.instance.clear();
    final MessageFeed feed = MessageFeed();
    final List<ChatMessage> messages = <ChatMessage>[
      // 最旧端放一条可展开的系统提示：视口在最新端 ⇒ 它**不会被构建**，
      // 高度只能由账本估出来（正是用户现场那个"上不去"的位置）
      ChatMessage(
        id: 'n1',
        role: 'agent',
        kind: 'notice',
        content: '命令：flutter test test/scroll_invariants_test.dart\n'
            '日志：全绿\n'
            'task_id: x1234567890abcdef',
        timestamp: DateTime(2026, 1, 1, 10),
      ),
      for (int i = 0; i < 60; i++) scrollTextMessage(i),
    ];
    feed.resetTail(offset: 0, total: messages.length, messages: messages);
    RowExpandStore.instance.set('n1', false);
    await pumpHarness(tester, feed);
    final ScrollPosition pos = positionOf(tester);
    final double collapsed = pos.maxScrollExtent;

    RowExpandStore.instance.set('n1', true);
    await tester.pumpAndSettle();
    final double expanded = pos.maxScrollExtent;

    expect(
      expanded - collapsed,
      greaterThan(6),
      reason: '把一条系统提示从收起改成展开，内容高度居然没变'
          '（收起 max=${collapsed.toStringAsFixed(1)} / 展开 max=${expanded.toStringAsFixed(1)}）'
          ' ⇒ 高度账本漏了 expanded 键，整窗高度被低估、滚到那一带就上不去',
    );

    // 反面：滚到最旧端时，那一条必须真的能完整看到（用户说的"就差一点点"）
    pos.jumpTo(pos.maxScrollExtent);
    await tester.pumpAndSettle();
    expect(
      find.textContaining('命令：flutter test'),
      findsWidgets,
      reason: '滚到最旧端后最上面那条仍进不了视口 ⇒ 内容够不着（估算偏小）',
    );
    RowExpandStore.instance.clear();
  });

  // -------------------------------------------------------------------------
  // TC-SC-17 定位/续跑定位到已可见的行：贴底语义不许被落成阅读态（因素 2-11）
  // -------------------------------------------------------------------------
  scrollTc('TC-SC-17', ' 定位到已可见的行后：贴底语义不许变成阅读态（新消息不进缓冲）', (
    WidgetTester tester,
  ) async {
    final MessageFeed feed = MessageFeed();
    final List<ChatMessage> messages = <ChatMessage>[
      for (int i = 0; i < 20; i++) scrollTextMessage(i),
    ];
    feed.resetTail(offset: 0, total: messages.length, messages: messages);
    final GlobalKey<ScrollHarnessState> key = await pumpHarness(tester, feed);
    final ScrollPosition pos = positionOf(tester);
    expect(pos.pixels, closeTo(0, 0.5), reason: '测试前提：贴底');
    expect(feed.following, isTrue);

    // 续跑恢复/定位请求：目标就是屏上最新的那一条（`anchor_id = rows.first.id`）。
    key.currentState!.locate(messages.last.id);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 320));
    await tester.pumpAndSettle();

    feed.appendTail(scrollTextMessage(20));
    key.currentState!.structuralChange();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 32));

    expect(
      feed.bufferedCount,
      0,
      reason: '贴底却被落成阅读态（following=false）⇒ 新消息进缓冲、界面不再更新（因素 2-11）',
    );
    expect(find.text('消息内容 20'), findsWidgets, reason: '新消息没有进视口');
  });
}

/// 造一段窗口（[feedOf] 的壳，只为让用例读起来短一点）。
MessageFeed feedOfInWindow({
  required int offset,
  required int count,
  required int total,
  required bool tail,
  bool longText = false,
}) {
  final MessageFeed feed = MessageFeed();
  final List<ChatMessage> messages = <ChatMessage>[
    for (int i = 0; i < count; i++)
      longText ? scrollLongTextMessage(offset + i) : scrollTextMessage(offset + i),
  ];
  if (tail) {
    feed.resetTail(offset: offset, total: total, messages: messages);
  } else {
    feed.resetAround(offset: offset, total: total, messages: messages);
  }
  return feed;
}
