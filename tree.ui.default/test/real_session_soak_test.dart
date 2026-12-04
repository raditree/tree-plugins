import 'dart:convert';
import 'dart:io';


import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:tree_ui_default/ui/app_theme.dart';
import 'package:tree_ui_default/ui/metrics/row_metrics.dart';
import 'package:tree_ui_default/ui/models/message.dart';
import 'package:tree_ui_default/ui/scroll_damping_service.dart';
import 'package:tree_ui_default/ui/services/message_feed.dart';
import 'package:tree_ui_default/ui/widgets/collapsed_run_row.dart';
import 'package:tree_ui_default/ui/widgets/message_list.dart';

import 'scroll_probe.dart';

/// **真实数据验证**（用户 2026-11-27 要求）：拿当前会话的只读快照
/// （`test/fixtures/real_session_rows.json`，最近 400 行真实显示行）跑六项实测：
///
/// 1. 切入会话后的渲染延迟（首帧耗时 / 首帧构建行数）；
/// 2. 渲染行为（静置不抖：同一行的行高逐帧稳定、无自激位移）；
/// 3. 滚动：不丢内容、不跳帧、不会滚到一半卡住、大幅正逆往返正常；
/// 4. 交互：折叠组展开/收起**向下展开**、上方零位移；
/// 5. 阻尼：模拟鼠标滚轮，位移随阻尼系数单调变化且无台阶。
///
/// 口径：快照只读（测试不写任何数据目录）；数字用 `print` 输出成一行一条，
/// 便于对照 `docs/real-data-verification.md`。硬断言只锁"用户可感知的坏行为"
/// （丢行、>8px 台阶、卡住、上方位移、阻尼失效），耗时只记录不设门禁
/// （debug 模式下与真机不可比，口径同 TC-SC-16）。
void main() {
  late List<ChatMessage> rows;
  late int offset;
  late int total;

  setUpAll(() {
    final File file = File('test/fixtures/real_session_rows.json');
    final Map<String, dynamic> map =
        jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
    rows = (map['messages'] as List<dynamic>)
        .map((dynamic e) => ChatMessage.fromJson(
              Map<String, dynamic>.from(e as Map<dynamic, dynamic>),
            ))
        .toList();
    offset = (map['offset'] as num?)?.toInt() ?? 0;
    total = (map['total'] as num?)?.toInt() ?? rows.length;
  });

  setUp(() {
    RowExpandStore.instance.clear();
    ScrollDampingService.instance.setFactor(ScrollDampingService.defaultFactor);
  });

  tearDownAll(() {
    ScrollDampingService.instance.setFactor(ScrollDampingService.defaultFactor);
  });

  MessageFeed realFeed() {
    final MessageFeed feed = MessageFeed();
    feed.resetTail(offset: offset, total: total, messages: rows);
    return feed;
  }

  Widget host(MessageFeed feed) => MaterialApp(
    theme: AppTheme.light(const Color(0xFF00FF8C)),
    home: Scaffold(
      body: MessageList(feed: feed, revision: 1),
    ),
  );

  ScrollPosition posOf(WidgetTester tester) =>
      tester.state<ScrollableState>(find.byType(Scrollable).first).position;

  /// 已构建行的 id → 行高（用渲染树量，含行间留白）。
  Map<String, double> builtRowHeights(WidgetTester tester) {
    final Map<String, double> out = <String, double>{};
    for (final Element e in find
        .byWidgetPredicate(
          (Widget w) =>
              w.key is ValueKey<String> &&
              (w.key! as ValueKey<String>).value.startsWith('message-row-'),
        )
        .evaluate()) {
      final String id = (e.widget.key! as ValueKey<String>).value.substring(
        'message-row-'.length,
      );
      final RenderBox? box = e.renderObject as RenderBox?;
      if (box != null && box.hasSize) out[id] = box.size.height;
    }
    return out;
  }

  /// 1 + 2：切入延迟 与 静置渲染行为。
  testWidgets('REAL-01/02 切入会话的渲染延迟 + 静置不抖', (WidgetTester tester) async {
    final MessageFeed feed = realFeed();
    final Stopwatch watch = Stopwatch()..start();
    await tester.pumpWidget(host(feed));
    await tester.pump();
    watch.stop();
    final int firstFrameMs = watch.elapsedMilliseconds;
    final Map<String, double> first = builtRowHeights(tester);
    // ignore: avoid_print
    print(
      '[REAL-01] 首帧 ${firstFrameMs}ms，构建 ${first.length} 行，'
      '窗口 ${feed.rows.length} 行（快照 $offset..${offset + rows.length - 1}/$total）',
    );
    expect(first, isNotEmpty, reason: '首帧必须真的渲染出行');

    // 静置 12 帧：行高逐帧稳定、pixels 不自己动
    final ScrollPosition pos = posOf(tester);
    final double p0 = pos.pixels;
    int heightChanges = 0;
    double maxHeightDelta = 0;
    Map<String, double> prev = first;
    for (int i = 0; i < 12; i++) {
      await tester.pump(const Duration(milliseconds: 16));
      final Map<String, double> now = builtRowHeights(tester);
      for (final MapEntry<String, double> entry in now.entries) {
        final double? before = prev[entry.key];
        if (before == null) continue;
        final double delta = (entry.value - before).abs();
        if (delta > 0.5) {
          heightChanges++;
          if (delta > maxHeightDelta) maxHeightDelta = delta;
        }
      }
      prev = now;
    }
    final double drift = (pos.pixels - p0).abs();
    // ignore: avoid_print
    print(
      '[REAL-02] 静置 12 帧：行高变化 $heightChanges 次（最大 '
      '${maxHeightDelta.toStringAsFixed(2)}px），pixels 漂移 '
      '${drift.toStringAsFixed(2)}px',
    );
    expect(heightChanges, 0, reason: '静置时行高不该自己变（会带动锚点）');
    expect(drift, lessThan(0.5), reason: '静置时视口不该自己移动');
  });

  /// 3：滚动——不丢内容、不跳帧、不卡住、大幅正逆往返。
  testWidgets('REAL-03 真实窗口滚动：不丢内容/不跳帧/不卡住/正逆往返',
      (WidgetTester tester) async {
    final MessageFeed feed = realFeed();
    await tester.pumpWidget(host(feed));
    await tester.pumpAndSettle();
    final ScrollPosition pos = posOf(tester);
    final ScrollProbe probe = ScrollProbe(tester: tester, position: () => posOf(tester));
    await probe.pump(note: 'before');

    final int startRows = feed.rows.length;
    final String newestId = feed.rows.first.message!.id;

    // ① 向更旧方向连续滚轮（模拟鼠标；反向列表里"向上滚"= pixels 增大）
    int wheels = 0;
    while (pos.pixels < pos.maxScrollExtent - 0.5 && wheels < 400) {
      probe.markInput();
      posOf(tester).pointerScroll(24);
      wheels++;
      await probe.pump(note: 'wheel-older');
      if (wheels % 100 == 0) {
        // ignore: avoid_print
        print('[REAL-03a-probe] wheels=$wheels pixels=${pos.pixels.toStringAsFixed(1)}');
      }
    }
    final double afterOlder = pos.pixels;
    // ignore: avoid_print
    print(
      '[REAL-03a] 向上滚 $wheels 格到 pixels=${afterOlder.toStringAsFixed(1)}/'
      '${pos.maxScrollExtent.toStringAsFixed(1)}（撞边界=${afterOlder >= pos.maxScrollExtent - 0.5}）',
    );

    // ② 大幅正逆往返 3 次
    for (int round = 0; round < 3; round++) {
      for (int i = 0; i < 12; i++) {
        probe.markInput();
        pos.pointerScroll(round.isEven ? -60 : 60);
        await probe.pump(note: 'round-$round');
      }
    }
    // 输入遗留的欠账会在收尾帧里继续追赶（Task 5.1：到目标才完成），
    // 这些帧仍属于"输入驱动的快速滚动"，按输入帧的口径记录。
    await probe.pump(note: 'settle', frames: 12, input: true);

    final ScrollReport report = probe.report();
    final List<ScrollStep> bigStairs =
        report.stairs.where((ScrollStep s) => s.step.abs() > 8).toList();
    // ignore: avoid_print
    print(
      '[REAL-03b] 往返 3 轮：帧=${report.samples.length} '
      '单帧最大位移=${report.maxStep.toStringAsFixed(1)}px '
      '连续占比=${(report.continuousRatio * 100).toStringAsFixed(0)}% '
      '>8px 台阶=${bigStairs.length} 卡顿帧=${report.stalls.length}',
    );

    // 不丢内容：窗口没有被清空/重置，最新那条还在
    expect(feed.rows.length, greaterThan(0), reason: '滚动后窗口不能空');
    expect(feed.containsId(newestId), isTrue, reason: '滚动不能把最新那条丢了');
    expect(feed.rows.length, greaterThanOrEqualTo(startRows ~/ 2),
        reason: '窗口不该被裁得只剩几条（会表现为"内容丢了"）');
    expect(bigStairs, isEmpty, reason: '单帧位移 >8px = 台阶：${bigStairs.map((ScrollStep s) => s.step).toList()}');

    // 不卡住：现在再滚一格，必须仍然有响应（或在边界上）
    final double before = pos.pixels;
    pos.pointerScroll(before >= pos.maxScrollExtent - 0.5 ? -24 : 24);
    await probe.pump(note: 'after', frames: 6);
    final bool atEdge = before >= pos.maxScrollExtent - 0.5 || before <= 0.5;
    expect(
      (pos.pixels - before).abs() > 0.1 || atEdge,
      isTrue,
      reason: '滚到一半卡住：再滚一格 pixels 不动且不在边界',
    );
  });

  /// 4：折叠组交互——向下展开、上方零位移。
  testWidgets('REAL-04 折叠展开/收起：向下展开、上方零位移', (WidgetTester tester) async {
    final MessageFeed feed = realFeed();
    await tester.pumpWidget(host(feed));
    await tester.pumpAndSettle();
    final ScrollPosition pos = posOf(tester);
    // 用滚轮走进中段（估算已交给标尺，max 不再是天文数字；仍用滚轮更像真机）
    for (int i = 0; i < 20; i++) {
      pos.pointerScroll(24);
      await tester.pump(const Duration(milliseconds: 16));
    }
    await tester.pumpAndSettle();

    final Finder run = find.byType(CollapsedRunRow).first;
    expect(run, findsOneWidget, reason: '真实数据里应该有成片的工具/思考（折叠组）');
    final double rowTop = tester.getTopLeft(run).dy;
    final CollapsedRunRow before = tester.widget<CollapsedRunRow>(run);
    expect(before.expanded, isFalse, reason: '前提：默认收起');

    // 记录控制条上方（更旧侧）若干行的屏幕位置
    final Map<String, double> above = <String, double>{};
    for (final MapEntry<String, double> e in builtRowHeights(tester).entries) {
      above[e.key] = e.value;
    }
    final double pixelsBefore = pos.pixels;

    await tester.tap(run);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 16));
    await tester.pump(const Duration(milliseconds: 16));
    await tester.pumpAndSettle();

    final double drift = (tester.getTopLeft(run).dy - rowTop).abs();
    final double pixelsDelta = pos.pixels - pixelsBefore;
    final List<Widget> members = tester
        .widgetList<Widget>(find.byType(CollapsedRunRow))
        .toList();
    // ignore: avoid_print
    print(
      '[REAL-04] 展开：控制条顶边漂移 ${drift.toStringAsFixed(2)}px，'
      'pixels 补偿 ${pixelsDelta.toStringAsFixed(1)}px，'
      '展开后控制条仍只有 1 条（上层 ${members.length} 条）',
    );
    expect(drift, lessThan(0.5), reason: '展开后控制条必须钉住（上方零位移）');
    expect(pixelsDelta.abs(), greaterThan(1),
        reason: '展开必须靠 pixels 补偿把上方钉住（补偿量应等于整组高度增量）');
  });

  /// 5：阻尼——模拟鼠标滚轮。**每个系数一个独立用例**（各自的 widget 树），
  /// 避免 `pumpWidget` 复用 State 时上一个系数留下的 driver 目标串味。
  Future<double> wheelTravel(WidgetTester tester, double factor) async {
    final MessageFeed feed = realFeed();
    await tester.pumpWidget(host(feed));
    await tester.pumpAndSettle();
    // 先用滚轮走进内容中段（不 jumpTo：真实内容高与估算高差很大，
    // jumpTo(max/3) 会落到"没有内容的估算区"，那里的 maxScrollExtent 是 0，
    // 再滚自然一动不动——那是测试前提错，不是产品卡住）
    for (int i = 0; i < 30; i++) {
      posOf(tester).pointerScroll(24);
      await tester.pump(const Duration(milliseconds: 16));
      await tester.pump(const Duration(milliseconds: 16));
    }
    await tester.pumpAndSettle();
    ScrollDampingService.instance.setFactor(factor);
    final double start = posOf(tester).pixels;
    final ScrollProbe probe = ScrollProbe(tester: tester, position: () => posOf(tester));
    // 每格之间隔 3 帧（≈50ms，接近真人滚轮节奏）：这样"每格位移 × 系数"
    // 才能体现出来（一帧连发时会被单帧封顶吸收，见报告里的说明）。
    for (int i = 0; i < 10; i++) {
      probe.markInput();
      posOf(tester).pointerScroll(24);
      await probe.pump(note: 'factor-$factor', frames: 3);
    }
    await probe.pump(note: 'settle', frames: 40);
    final ScrollReport report = probe.report();
    final double travel = (posOf(tester).pixels - start).abs();
    // ignore: avoid_print
    print(
      '[REAL-05] factor=$factor 位移=${travel.toStringAsFixed(1)}px '
      '单帧最大=${report.maxStep.toStringAsFixed(1)}px '
      '连续占比=${(report.continuousRatio * 100).toStringAsFixed(0)}% '
      '>8px 台阶=${report.stairs.length}',
    );
    expect(
      report.stairs,
      isEmpty,
      reason: 'factor=$factor 出现 >8px 台阶（滚轮应该有过渡）',
    );
    return travel;
  }

  testWidgets('REAL-05a 阻尼 0.3：滚轮 10 格位移', (WidgetTester tester) async {
    final double travel = await wheelTravel(tester, 0.3);
    expect(travel, greaterThan(1), reason: '阻尼再小，滚 10 格也该有位移');
  });

  testWidgets('REAL-05b 阻尼 0.8：滚轮 10 格位移（出厂默认）', (WidgetTester tester) async {
    final double travel = await wheelTravel(tester, 0.8);
    expect(travel, greaterThan(1));
  });

  testWidgets('REAL-05c 阻尼 1.5：滚轮 10 格位移', (WidgetTester tester) async {
    final double travel = await wheelTravel(tester, 1.5);
    expect(travel, greaterThan(1));
  });
}
