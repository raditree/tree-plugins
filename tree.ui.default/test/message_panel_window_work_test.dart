// 中栏面板在**反向窗口模型**（路线 2，用户 2026-11-22）下的帧级约束：
//
// ① 首屏只拉末尾 [kInitialDisplayRows] 条显示行；更早段由**末尾哨兵**触发
//    `before=` 单链补拉（滑到哪加载哪）；
// ② 向上补页只追加在窗口末尾 ⇒ 视口像素与可见锚点零位移（不再有
//    padAboveStamp / contentShiftStamp 那套补偿）；
// ③ 页与本地窗口接不上（下标漂移）⇒ **保留窗口 + 最旧端缺口占位 + 退避重试**，
//    不整窗重载、不跳底；空页 ⇒ 记一笔不再空转；
// ④ 热重启 / 兜底轮询要让运行态与末尾页按落库真值重对齐。
//
// 面板是静态 ApiService 直连核心的：这里起一个**假核心**（本机 HttpServer，含 WS 升级），
// 摘掉 flutter_test 的 HttpOverrides 让请求真发出去（与 test/file_editor_test.dart 同一套路）。
// 真 socket ⇒ 要用 `tester.runAsync` 让 I/O 真的跑起来，再 `pump` 看帧。
// 历史响应还带一道**闸门**（`closeGate`/`openGate`），这样"补页落地哪一帧"是测试说了算。

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tree_ui_default/io/api_service.dart';
import 'package:tree_ui_default/io/legacy_frame_bus.dart';
import 'package:tree_ui_default/io/websocket_service.dart';
import 'package:tree_ui_default/ui/models/agent.dart';
import 'package:tree_ui_default/ui/models/message.dart';
import 'package:tree_ui_default/ui/services/message_feed.dart';
import 'package:tree_ui_default/ui/widgets/message_list.dart';
import 'package:tree_ui_default/ui/widgets/message_panel.dart';

/// 假核心：会话列表 + 历史分页（可闸门）+ WS 升级（其余端点一律 `{success:true}`）。
class _FakeCore {
  _FakeCore._(this._http);

  final HttpServer _http;

  /// 会话一共多少条（真机规模：几千条）
  int total = 3000;

  /// 一页多少条（= 面板的 `_historyPageSize`）
  int pageSize = 51;

  /// 收到的历史请求查询串（按到达顺序）
  final List<String> queries = <String>[];

  /// 历史响应闸门：关着时请求悬着，直到 [openGate]
  bool _gateOpen = true;
  final List<Completer<void>> _gateWaiters = <Completer<void>>[];

  /// 某一页的 id 列表覆盖（`(start, count) → ids`；null / 返回 null = 按 index 生成）。
  ///
  /// 用途：造「页与本地窗口接不上」（返回比 count 少一条的 id 列表），
  /// 或「服务端说这一段没有」（返回空列表）。
  List<String>? Function(int start, int count)? idsFor;

  void closeGate() => _gateOpen = false;

  void openGate() {
    _gateOpen = true;
    for (final Completer<void> waiter in _gateWaiters) {
      if (!waiter.isCompleted) waiter.complete();
    }
    _gateWaiters.clear();
  }

  Future<void> _throughGate() async {
    if (_gateOpen) return;
    final Completer<void> waiter = Completer<void>();
    _gateWaiters.add(waiter);
    await waiter.future;
  }

  static Future<_FakeCore> start() async {
    final HttpServer http = await HttpServer.bind(
      InternetAddress.loopbackIPv4,
      0,
    );
    final _FakeCore core = _FakeCore._(http);
    http.listen(core._handle);
    return core;
  }

  String get baseUrl => 'http://127.0.0.1:${_http.port}';

  Future<void> close() => _http.close(force: true);

  static Map<String, dynamic> _messageWithId(String id, int index) =>
      <String, dynamic>{
        'id': id,
        'role': 'agent',
        'content': '第 $index 条',
        'timestamp': DateTime(2026, 1, 1).millisecondsSinceEpoch,
      };

  Future<void> _handle(HttpRequest request) async {
    final String path = Uri.decodeComponent(request.uri.path);
    // WS：面板会连上来（连不上会走重连定时器，测试里没必要）
    if (WebSocketTransformer.isUpgradeRequest(request)) {
      final WebSocket socket = await WebSocketTransformer.upgrade(request);
      socket.listen((dynamic _) {}, onError: (Object _) {}, cancelOnError: true);
      return;
    }
    final Map<String, String> q = request.uri.queryParameters;
    Map<String, dynamic> payload = <String, dynamic>{'success': true};
    if (path.endsWith('/sessions')) {
      payload = <String, dynamic>{
        'sessions': <Map<String, dynamic>>[
          <String, dynamic>{
            'session_id': 'session_default',
            'title': '默认会话',
            'message_count': total,
          },
        ],
      };
    } else if (path.contains('/messages/')) {
      // 单条详情（面板补上下文 usage 用）：不占用分页请求口径。
      payload = <String, dynamic>{'success': true};
    } else if (path.contains('/conversations/')) {
      queries.add(request.uri.query);
      await _throughGate();
      final int limit = int.tryParse(q['limit'] ?? '') ?? pageSize;
      final int? from = int.tryParse(q['from'] ?? '');
      final String? before = q['before'];
      final String? at = q['at'];
      int start;
      if (before != null && before.startsWith('m')) {
        // 向上补页（`before=` 单链）：比它更早的一页，offset + count == before 的下标
        final int index = int.tryParse(before.substring(1)) ?? total;
        start = (index - limit).clamp(0, total);
      } else if (from != null) {
        start = from.clamp(0, total);
      } else if (at != null && at.startsWith('m')) {
        final int index = int.tryParse(at.substring(1)) ?? 0;
        start = (index - limit ~/ 2).clamp(0, total);
      } else {
        start = (total - limit).clamp(0, total);
      }
      final int count = limit.clamp(0, total - start);
      final List<String> ids = idsFor?.call(start, count) ??
          <String>[for (int i = 0; i < count; i++) 'm${start + i}'];
      payload = <String, dynamic>{
        'agent_id': 'a1',
        'session_id': q['session_id'] ?? 'session_default',
        'messages': <Map<String, dynamic>>[
          for (int i = 0; i < ids.length; i++)
            _messageWithId(ids[i], start + i),
        ],
        'total': total,
        'offset': start,
        'has_more': start > 0,
      };
    }
    request.response.statusCode = 200;
    request.response.headers.contentType = ContentType.json;
    request.response.write(jsonEncode(payload));
    await request.response.close();
  }
}

void main() {
  late _FakeCore core;

  setUp(() async {
    // flutter_test 默认装了 HttpOverrides（请求被拦成 400）；这里要真打本机假核心
    HttpOverrides.global = null;
    core = await _FakeCore.start();
    ApiService.baseUrl = core.baseUrl;
    ApiService.setToken('test-token');
    // 面板的 WS 走 WebSocketService 自己的 baseUrl（main.dart 里由握手设置）
    WebSocketService.baseUrl = core.baseUrl.replaceFirst('http://', 'ws://');
  });

  tearDown(() async {
    await core.close();
    ApiService.setToken(null);
    ApiService.baseUrl = 'http://127.0.0.1:0';
    WebSocketService.baseUrl = 'ws://127.0.0.1:0';
  });

  Agent agent() => Agent(id: 'a1', name: 'A1', type: 'normal', lastMessage: '');

  /// 让真 socket 上的请求飞完（fake async 不会推进真实 I/O），并各推进一帧。
  Future<void> flyIO(WidgetTester tester, {int rounds = 6}) async {
    for (int i = 0; i < rounds; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 25)),
      );
      await tester.pump();
    }
  }

  /// 反复飞 I/O 直到 [done] 成立（真 socket 的完成轮次不可预知，靠轮询而不是赌轮数）。
  Future<void> until(
    WidgetTester tester,
    bool Function() done, {
    int maxRounds = 40,
  }) async {
    for (int i = 0; i < maxRounds && !done(); i++) {
      await flyIO(tester, rounds: 1);
    }
  }

  /// 收尾：把面板里 5s 超时兜底之类的定时器烧掉，再摘掉组件（不留 pending timer）
  Future<void> closePanel(WidgetTester tester) async {
    await tester.pump(const Duration(seconds: 6));
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 6));
  }

  MessageList listOf(WidgetTester tester) =>
      tester.widget<MessageList>(find.byType(MessageList));

  MessageFeed feedOfPanel(WidgetTester tester) => listOf(tester).feed;

  ScrollPosition positionOf(WidgetTester tester) {
    final Finder list = find
        .descendant(
          of: find.byType(MessageList),
          matching: find.byType(ListView),
        )
        .first;
    return tester
        .state<ScrollableState>(
          find.descendant(of: list, matching: find.byType(Scrollable)).first,
        )
        .position;
  }

  Future<void> pumpPanel(WidgetTester tester, {int rounds = 10}) async {
    await tester.pumpWidget(
      MaterialApp(home: Scaffold(body: MessagePanel(selectedAgent: agent()))),
    );
    // 会话列表 + 首屏显示行 = 两趟真 I/O，多飞几轮再断言
    await flyIO(tester, rounds: rounds);
  }

  List<String> beforeQueries() => <String>[
        for (final String q in core.queries)
          if (q.contains('before=')) q,
      ];

  testWidgets('首屏只拉末尾一段显示行（limit=200），更早段由末尾哨兵用 before= 补拉',
      (WidgetTester tester) async {
    // 规格 §3.1.4（现场 AppHang 后的口径）：首屏**只热末尾一段**轻量显示行，
    // 不把整份会话装进窗口——真消息铺满时列表要从下标 0 顺序布局几千条。
    await pumpPanel(tester);
    final MessageFeed feed = feedOfPanel(tester);
    expect(feed.rows.length, lessThanOrEqualTo(kInitialDisplayRows),
        reason: '首屏最多只热末尾一段（$kInitialDisplayRows）');
    expect(feed.rows.length, greaterThan(0), reason: '末尾一段要落地');
    expect(feed.newestIndex, core.total - 1, reason: '末尾那一条在窗口里');
    expect(core.queries.first, contains('limit=$kInitialDisplayRows'),
        reason: '首屏请求形状：只拉末尾常量级一段');
    expect(core.queries.first, isNot(contains('from=')));
    expect(core.queries.first, isNot(contains('before=')));

    final int rowsBefore = feed.rows.length;
    final ScrollPosition pos = positionOf(tester);
    pos.jumpTo(pos.maxScrollExtent); // 滑到已加载窗口的最旧端 ⇒ 哨兵进视口
    await tester.pump();
    await flyIO(tester, rounds: 4);

    expect(beforeQueries(), isNotEmpty,
        reason: '更早段由末尾哨兵的 before= 单链补拉');
    expect(feed.rows.length, greaterThan(rowsBefore));
    expect(feed.rows.length, lessThan(core.total),
        reason: '一次只补一页，不许把整份会话装进来');
    core.closeGate();
    await closePanel(tester);
  });

  testWidgets('主消息流每一发取页都带 view=main（漏一处就混口径）',
      (WidgetTester tester) async {
    // 数据面过滤（docs/subagent-out-of-main-feed-plan.md §3.3）：主面板所有页面
    // 请求必须同口径——只要有一处回的是"全部行"，`total` 与页面下标就分属两套
    // 行集，滑块分母、`from=` 重锚、`at=` 定位全部会偏（R1）。
    await pumpPanel(tester);
    expect(core.queries, isNotEmpty);
    for (final String q in core.queries) {
      expect(q, contains('view=main'), reason: '取页没带 view=main：$q');
    }

    // 再触发一次向上补页（before= 单链），仍必须同口径
    final ScrollPosition pos = positionOf(tester);
    pos.jumpTo(pos.maxScrollExtent);
    await tester.pump();
    await flyIO(tester, rounds: 6);
    expect(beforeQueries(), isNotEmpty, reason: '这一发要真的补页才谈得上一致');
    for (final String q in core.queries) {
      expect(q, contains('view=main'), reason: '取页没带 view=main：$q');
    }

    core.closeGate();
    await closePanel(tester);
  });

  testWidgets('向上补页：视口像素与最旧一条的屏幕位置零位移', (WidgetTester tester) async {
    core.total = 12000;
    await pumpPanel(tester, rounds: 24);
    final MessageFeed feed = feedOfPanel(tester);
    final ScrollPosition pos = positionOf(tester);

    pos.jumpTo(pos.maxScrollExtent);
    await tester.pumpAndSettle();
    final int anchorIndex = feed.oldestIndex;
    final double pixelsBefore = pos.pixels;
    final double dyBefore = tester
        .getTopLeft(find.text('第 $anchorIndex 条').first)
        .dy;

    core.closeGate();
    await flyIO(tester, rounds: 2); // 请求悬着
    core.openGate();
    await until(tester, () => feed.oldestIndex < anchorIndex);
    await tester.pumpAndSettle();

    expect(pos.pixels, closeTo(pixelsBefore, 0.5),
        reason: '旧页只追加在窗口末尾：不需要也不允许补偿滚动位置');
    final double dyAfter = tester
        .getTopLeft(find.text('第 $anchorIndex 条').first)
        .dy;
    expect((dyAfter - dyBefore).abs(), lessThan(1.0),
        reason: '锚点被推走了：before=$dyBefore after=$dyAfter');

    core.closeGate();
    await closePanel(tester);
  });

  // 热重启自愈：重启发生在生成轮次中间时，`tool_end` 可能一条都没到 UI
  // （旧一世已退出、新一世的事件站订阅还没接上）。`plugin.state` → `plugin_state`
  // 帧就是「新一世已就绪」的信号：运行态与末尾页都要按落库真值重对齐一次。
  testWidgets('plugin_state（tree.agent ready）⇒ 末尾页原地换成本地落库版本',
      (WidgetTester tester) async {
    core.total = 300;
    await pumpPanel(tester, rounds: 8);
    final int queriesBefore = core.queries.length;
    final MessageFeed feed = feedOfPanel(tester);
    // 真 socket 的完成轮次不可预知（并行跑全量时 8 轮可能还没落地）：等末尾段到位再取前提
    await until(tester, () => feed.newestIndex == core.total - 1);
    final int newest = feed.newestIndex;
    final ChatMessage? before = feed.byId('m$newest');
    expect(before, isNotNull, reason: '测试前提：末尾那一条已加载');

    LegacyFrameBus.emit(<String, dynamic>{
      'type': 'plugin_state',
      'plugin_id': 'tree.agent',
      'lifecycle': 'ready',
      'previous': 'restarting',
      'generation': 2,
    });
    await until(tester, () => core.queries.length > queriesBefore);
    expect(core.queries.length, greaterThan(queriesBefore),
        reason: 'ready ⇒ 末尾页要重拉一次（丢失的 tool_end 只能从落库历史恢复）');
    await until(
      tester,
      () => !identical(feed.byId('m$newest'), before),
    );
    final ChatMessage? after = feed.byId('m$newest');
    expect(after, isNotNull);
    expect(identical(before, after), isFalse,
        reason: '同一 id 要被落库版本顶掉（工具卡从「执行中」恢复成结束态）');
    expect(feed.rows.length, lessThanOrEqualTo(kInitialDisplayRows),
        reason: '原地合并：不许整窗膨胀、也不许多出重复卡片');
    expect(feed.newestIndex, core.total - 1);
    await closePanel(tester);
  });

  // 兜底：任何事件通道都失效时，只要界面还自认有人在跑，就按固定节拍要真值。
  testWidgets('兜底轮询：本地 working 与快照全 idle 不一致 ⇒ 对齐并重拉末尾页',
      (WidgetTester tester) async {
    core.total = 200;
    await pumpPanel(tester, rounds: 8);
    final int queriesBefore = core.queries.length;
    // 生成中：随后 `tool_end` / `agent_status(idle)` 全丢（重启窗口里的典型形状）
    LegacyFrameBus.emit(<String, dynamic>{
      'type': 'agent_status',
      'data': <String, dynamic>{
        'agent_id': 'a1',
        'status': 'working',
        'own_running': true,
      },
    });
    await tester.pump();
    // 12s 兜底节拍：快照说全部空闲 ⇒ 工作集合变化 ⇒ 末尾页重对齐
    await tester.pump(const Duration(seconds: 12));
    await until(tester, () => core.queries.length > queriesBefore);

    expect(core.queries.length, greaterThan(queriesBefore),
        reason: '本地 working 与快照 idle 不一致 = 缺口发生过 ⇒ 要重拉末尾页');
    await closePanel(tester);
  });

  testWidgets('补页接不上（下标漂移）⇒ 保留窗口 + 缺口占位，不整窗重载、不跳底',
      (WidgetTester tester) async {
    core.total = 12000;
    await pumpPanel(tester, rounds: 24);
    final MessageFeed feed = feedOfPanel(tester);
    final int tailStart = core.total - kInitialDisplayRows;
    expect(feed.newestIndex, core.total - 1);
    expect(feed.oldestIndex, greaterThanOrEqualTo(tailStart),
        reason: '首屏窗口落在末尾一段内（随后按"视口外多留一页"裁过旧侧）');

    // 所有"更早段"（一页 51 条那种）都少回一条 ⇒ offset + 条数 != 本地最旧下标
    // ⇒ appendOlder 失败（首屏那种 200 条的请求不受影响）
    core.idsFor = (int start, int count) => count < kInitialDisplayRows
        ? <String>[for (int i = 0; i < count - 1; i++) 'm${start + i}']
        : null;
    core.closeGate();
    final ScrollPosition pos = positionOf(tester);
    pos.jumpTo(pos.maxScrollExtent);
    await tester.pump();
    await flyIO(tester, rounds: 2);
    core.openGate();

    /// 首屏那种"末尾一段"请求（limit=200、不带 before/from/at）出现了几次。
    bool isTailQuery(String q) =>
        q.contains('limit=$kInitialDisplayRows') &&
        !q.contains('before=') &&
        !q.contains('from=') &&
        !q.contains('at=');
    int tailQueries() => core.queries.where(isTailQuery).length;

    final int mark = core.queries.length;
    final int tailBefore = tailQueries();
    final int newestBefore = feed.newestIndex;
    final int oldestBefore = feed.oldestIndex;
    final double pixelsBefore = pos.pixels;

    // S6（因素 2-01）：接不上 ⇒ **保留窗口**，只在最旧端记一笔缺口。
    // （旧实现先 at= 保位自愈、再失败就重载末尾页 ⇒ 正读到历史的人被甩回底部。）
    await until(tester, () => feed.hasGap);
    expect(feed.hasGap, isTrue, reason: '接不上 ⇒ 记一笔缺口（列表据此画占位行）');
    // 请求收尾（`_loadingOlder` 落回 false）之后占位行才从"正在重试"变回可点
    await until(tester, () => !listOf(tester).loadingOlder);
    // 模型口径：窗口一行都没动、没跳底、没重载末尾页
    expect(feed.newestIndex, newestBefore, reason: '失败不许改动窗口');
    expect(feed.oldestIndex, oldestBefore, reason: '失败不许改动窗口');
    expect(pos.pixels, closeTo(pixelsBefore, 0.5), reason: '失败不许跳底');
    expect(tailQueries(), tailBefore, reason: '失败不许整窗重载末尾页');
    expect(
      core.queries.where((String q) => q.contains('at=')),
      isEmpty,
      reason: '不再走 at= 一次性自愈（它会换掉整个窗口）',
    );
    expect(core.queries.length, greaterThan(mark));

    // 占位行就画在列表最旧端：把视口送回最旧端看一眼
    pos.jumpTo(pos.maxScrollExtent);
    await tester.pump();
    expect(find.textContaining('更早的消息'), findsOneWidget,
        reason: '缺口占位要画在列表最旧端');

    // 服务端修好 ⇒ 退避重试（1s）自己接上，占位消失、窗口向前长出去
    core.idsFor = null;
    final int rowsBeforeRetry = feed.rows.length;
    await tester.pump(const Duration(seconds: 1));
    await until(tester, () => !feed.hasGap);
    expect(feed.hasGap, isFalse, reason: '退避重试成功后缺口要清掉');
    expect(feed.rows.length, greaterThan(rowsBeforeRetry),
        reason: '这一页真的接上了（窗口向前长出去）');

    core.closeGate();
    await closePanel(tester);
  });

  testWidgets('空页（服务端说这里没有）⇒ 记一笔不再空转（防死循环这条不许被削掉）',
      (WidgetTester tester) async {
    core.total = 12000;
    await pumpPanel(tester, rounds: 24);
    final MessageFeed feed = feedOfPanel(tester);
    core.idsFor = (int start, int count) => <String>[]; // 所有补页都回"这一段没有"
    core.closeGate();
    final ScrollPosition pos = positionOf(tester);
    pos.jumpTo(pos.maxScrollExtent);
    await tester.pump();
    await flyIO(tester, rounds: 2);
    core.openGate();
    await flyIO(tester, rounds: 8);

    final List<String> asked = beforeQueries();
    expect(asked, isNotEmpty, reason: '测试前提：确实问过更早的一页');
    expect(feed.exhausted, isTrue, reason: '空页 = 更旧的方向到头');

    // 视口**不动**，只多跑几帧：同一个 before 不该再被问第二次
    await flyIO(tester, rounds: 16);
    final Map<String, int> counts = <String, int>{};
    for (final String q in beforeQueries()) {
      counts[q] = (counts[q] ?? 0) + 1;
    }
    final List<String> repeated = <String>[
      for (final MapEntry<String, int> e in counts.entries)
        if (e.value > 1) e.key,
    ];
    expect(repeated, isEmpty,
        reason: '空页之后 must stop：$repeated（否则每帧都在问同一个必然为空的页）');

    core.idsFor = null;
    core.closeGate();
    await closePanel(tester);
  });
}
