import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tree_ui_default/io/api_service.dart';
import 'package:tree_ui_default/io/websocket_service.dart';
import 'package:tree_ui_default/ui/pages/main_page.dart';
import 'package:tree_ui_default/ui/services/session_list_bridge.dart';
import 'package:tree_ui_default/ui/widgets/message_panel.dart';
import 'package:tree_ui_default/ui/widgets/session_list_panel.dart';

import 'support/personalization_test_utils.dart';

/// 左栏改造的回归测试（用户 2026-11-22）：
///
/// > 「大多数情况下，用户根本不用这个列表（用户更倾向于创建会话），希望改成点击
/// > agent 列表后在左侧弹 agent 列表，现在 agent 列表的位置放会话，支持创建等操作
/// > 各类，选择后折叠该页」
///
/// 定稿口径（同一轮追问确认）：
/// 1. **挤位式**：Agent 列表插在活动栏与会话列表之间，会话列表被往右挤；
/// 2. 活动栏第一颗键是「会话」，第二颗才是「Agent 列表」（点它弹 / 再点收）；
/// 3. **选中 Agent 后自动收起 Agent 列表**，回到会话列表；
/// 4. 会话项 = 标题 + 最后活跃时间。
///
/// 会话的真源在中栏（`MessagePanel` → `SessionListBridge`），所以这里真起一个
/// 假核心喂 `/api/agents` 与 `/api/agents/{id}/sessions`，让"选中 agent → 会话列表
/// 跟着换 → 新建会话"整条链在真布局里跑一遍。
void main() {
  const Size desktop = Size(1400, 900);

  /// 与 `_MainPageState` 同口径的常量
  const double rail = 48;
  const double leftInit = 260;
  const double agentColumnPreferred = 240;
  const double agentColumnMin = 160;

  late _FakeCore core;

  setUpAll(() {
    // flutter_test 默认给进程装了 HttpOverrides：请求会被拦成 400、不真发出去
    HttpOverrides.global = null;
  });

  setUp(() async {
    // 个性化里会改初始形态的开关（出厂全开）要关掉：本文件钉的是左栏/Agent 列形态
    await resetPersonalizationForLayoutTests();
    core = await _FakeCore.start();
    ApiService.baseUrl = core.baseUrl;
    ApiService.setToken('test-token');
    // 中栏会连 WS：指向假核心（它接受升级），否则连接失败会漏成测试里的未捕获异常
    WebSocketService.baseUrl = core.baseUrl.replaceFirst('http://', 'ws://');
  });

  tearDown(() async {
    await core.close();
    ApiService.setToken(null);
    ApiService.baseUrl = 'http://127.0.0.1:0';
    WebSocketService.baseUrl = 'ws://127.0.0.1:0';
    final Object? owner = SessionListBridge.instance.owner;
    if (owner != null) SessionListBridge.instance.release(owner);
  });

  /// 让真 socket 上的请求飞完（fake async 不推进真实 I/O），并各推进一帧
  Future<void> flyIO(WidgetTester tester, {int rounds = 8}) async {
    for (int i = 0; i < rounds; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 25)),
      );
      await tester.pump();
    }
  }

  /// 等到 [done] 成立（真 I/O 的完成时刻不受控：全量跑时更慢，不能只等固定轮数）
  Future<void> waitFor(
    WidgetTester tester,
    bool Function() done, {
    String what = '异步结果',
    int rounds = 60,
  }) async {
    for (int i = 0; i < rounds; i++) {
      if (done()) return;
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 25)),
      );
      await tester.pump();
    }
    fail('等不到$what（$rounds 轮仍未就绪）');
  }

  Future<void> pumpMainPage(WidgetTester tester, {Size size = desktop}) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(const MaterialApp(home: MainPage()));
    // agent 列表 / 会话列表都是异步拉的：让请求真的飞完再断言
    await flyIO(tester);
  }

  /// Agent 选择列此刻的宽度（0 = 收着）
  double agentColumnWidth(WidgetTester tester) => tester
      .getSize(find.byKey(const ValueKey<String>('main-agent-column')))
      .width;

  Finder sessionPanel() => find.byType(SessionListPanel);

  /// 活动栏第一颗键（会话）
  Finder sessionsRailItem() => find.byTooltip('会话列表');

  /// 活动栏第二颗键（Agent 列表：挤位列的开关，不是面板）
  Finder agentRailItem() => find.byTooltip('Agent 列表');

  /// 摘掉页面：让 MessagePanel / 插件面板的定时器（运行态重试、工作中轮询、
  /// 执行器 ensureTeam 的 5s 超时兜底、WS 收尾）在收尾前全部落地，
  /// 不然用真 I/O 跑过的用例会报"还有定时器挂着"
  Future<void> disposePage(WidgetTester tester) async {
    // 先把 5s 一类的超时兜底烧掉（真实 I/O 在这台机器上未必能在测试里跑完）
    await tester.pump(const Duration(seconds: 6));
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
    // WS 的 close 会在 fake 时钟里再排一颗定时器：同样给足时间
    await tester.pump(const Duration(seconds: 6));
  }



  testWidgets('初始：左栏是会话列表，Agent 列收着（宽度 0）',
      (WidgetTester tester) async {
    await pumpMainPage(tester);

    expect(tester.takeException(), isNull);
    expect(sessionPanel(), findsOneWidget);
    expect(agentColumnWidth(tester), 0, reason: 'Agent 列表默认不该占位');
    expect(find.byKey(const ValueKey<String>('main-agent-panel')), findsNothing,
        reason: '收着时不挂载（省得和会话列表抢"点击空白处折叠左栏"这类手势）');
    expect(sessionsRailItem(), findsOneWidget);
    expect(agentRailItem(), findsOneWidget);
    // 会话面板仍在活动栏右边第一格
    expect(
      tester.getRect(find.byKey(const ValueKey<String>('main-left-sidebar'))).left,
      rail,
    );

    await disposePage(tester);
  });

  testWidgets('点「Agent 列表」：挤出一列（会话列表被往右挤），再点收回',
      (WidgetTester tester) async {
    await pumpMainPage(tester);
    final double leftBefore =
        tester.getSize(find.byKey(const ValueKey<String>('main-left-sidebar')))
            .width;

    await tester.tap(agentRailItem());
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    expect(agentColumnWidth(tester), agentColumnPreferred,
        reason: '窗口够宽时按期望宽度 240');
    expect(find.byKey(const ValueKey<String>('main-agent-panel')),
        findsOneWidget);
    expect(
      tester.getRect(find.byKey(const ValueKey<String>('main-agent-column'))).left,
      rail,
      reason: '插在活动栏与会话列表之间',
    );
    expect(
      tester.getRect(find.byKey(const ValueKey<String>('main-left-sidebar'))).left,
      rail + agentColumnPreferred,
      reason: '会话列表被往右挤（不是被浮层盖住）',
    );
    expect(
      tester.getSize(find.byKey(const ValueKey<String>('main-left-sidebar'))).width,
      leftBefore,
      reason: '会话列表自己的宽度不变（挤的是右侧的中栏）',
    );
    // Agent 列里的列表也有「点击空白处折叠左栏」，两条都在是正常现象
    //（各自折叠自己那一格）；这里只确认它们没有互相遮蔽
    expect(find.text('点击空白处折叠左栏'), findsNWidgets(2));

    await tester.tap(agentRailItem());
    await tester.pumpAndSettle();
    expect(agentColumnWidth(tester), 0);
    expect(find.byKey(const ValueKey<String>('main-agent-panel')), findsNothing);

    await disposePage(tester);
  });

  testWidgets('标题栏的收起键也能收回 Agent 列（收起这一列 ≠ 收起左栏）',
      (WidgetTester tester) async {
    await pumpMainPage(tester);
    await tester.tap(agentRailItem());
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey<String>('agent-column-close')));
    await tester.pumpAndSettle();

    expect(agentColumnWidth(tester), 0);
    expect(sessionPanel(), findsOneWidget, reason: '左栏本身没被收起');
    expect(
      tester.getSize(find.byKey(const ValueKey<String>('main-left-sidebar'))).width,
      leftInit,
    );

    await disposePage(tester);
  });

  testWidgets('选中 Agent：Agent 列自动收起，会话列表换成它的会话',
      (WidgetTester tester) async {
    await pumpMainPage(tester);
    await tester.tap(agentRailItem());
    await tester.pumpAndSettle();
    await waitFor(
      tester,
      () => find.text('契门').evaluate().isNotEmpty,
      what: 'Agent 列表（假核心的 /api/agents）',
    );

    await tester.tap(find.text('契门'));
    // 选中后中栏会去拉会话 / 历史（真 socket）：用 flyIO 而不是 pumpAndSettle
    // ——后者的"不再有帧"条件永远等不到（中栏有轮询与重试计时器）
    await waitFor(
      tester,
      () => SessionListBridge.instance.agentId == 'agent_a' &&
          find
              .byKey(const ValueKey<String>('session-row-s2'))
              .evaluate()
              .isNotEmpty,
      what: '选中 agent 后的会话列表',
    );

    expect(tester.takeException(), isNull);
    expect(agentColumnWidth(tester), 0, reason: '选择后折叠该页（用户口径 3）');
    // 会话列表来自 /api/agents/agent_a/sessions
    expect(find.byKey(const ValueKey<String>('session-row-session_default')),
        findsOneWidget);
    expect(find.byKey(const ValueKey<String>('session-row-s2')), findsOneWidget);
    expect(SessionListBridge.instance.agentId, 'agent_a');

    await disposePage(tester);
  });

  testWidgets('会话列表「+」直接建会话（用户：更倾向创建会话）',
      (WidgetTester tester) async {
    await pumpMainPage(tester);
    await tester.tap(agentRailItem());
    await tester.pumpAndSettle();
    await waitFor(
      tester,
      () => find.text('契门').evaluate().isNotEmpty,
      what: 'Agent 列表（假核心的 /api/agents）',
    );
    await tester.tap(find.text('契门'));
    await waitFor(
      tester,
      () => find
          .byKey(const ValueKey<String>('session-row-s2'))
          .evaluate()
          .isNotEmpty,
      what: '选中 agent 后的会话列表',
    );
    expect(find.byKey(const ValueKey<String>('session-row-s3')), findsNothing);

    await tester.tap(find.byKey(const ValueKey<String>('session-create')));
    await waitFor(
      tester,
      () => find
          .byKey(const ValueKey<String>('session-row-s3'))
          .evaluate()
          .isNotEmpty,
      what: '新建的会话（POST /api/agents/agent_a/sessions）',
    );

    expect(core.called('POST', '/api/agents/agent_a/sessions'), isTrue);
    expect(find.byKey(const ValueKey<String>('session-row-s3')), findsOneWidget,
        reason: '新建的会话立刻出现在左栏');

    await disposePage(tester);
  });

  testWidgets('最小窗口（1024）打开 Agent 列：自己收窄，不溢出',
      (WidgetTester tester) async {
    await pumpMainPage(tester, size: const Size(1024, 700));

    await tester.tap(agentRailItem());
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull, reason: '不能出现 RenderFlex overflow');
    expect(agentColumnWidth(tester), lessThan(agentColumnPreferred),
        reason: '挤位列自己收窄（不是硬挤出 240 把别人挤破）');
    expect(agentColumnWidth(tester), greaterThanOrEqualTo(agentColumnMin),
        reason: '收窄有下限：再窄列表就没法读了');
    // 中栏仍保住 360 的底线（挤位不能把对话区压破）
    expect(
      tester.getSize(find.byType(MessagePanel)).width,
      greaterThanOrEqualTo(360 - 1),
    );

    await disposePage(tester);
  });
}

/// 假核心：只实现这条链路上用得上的端点（agents / sessions + 其余给空对象）。
///
/// 真起 HttpServer 的理由与 `fake_tree_core.dart` 一致：`ApiService` 是静态的、
/// 直连核心，只有让它真发一次请求，才能验证"左栏会话列表拿到的是**这个 agent** 的
/// 会话"，而不是本地拼的假数据。
class _FakeCore {
  _FakeCore._(this._http);

  final HttpServer _http;

  /// 收到的请求（方法 + 路径）
  final List<({String method, String path})> calls =
      <({String method, String path})>[];

  /// 已建的会话（新会话追加在末尾，接口顺序即最新在后）
  final List<Map<String, dynamic>> sessions = <Map<String, dynamic>>[
    <String, dynamic>{
      'session_id': 'session_default',
      'title': '默认会话',
      'updated_at': DateTime.now().millisecondsSinceEpoch,
    },
    <String, dynamic>{
      'session_id': 's2',
      'title': '迁移方案',
      'updated_at': DateTime.now()
          .subtract(const Duration(hours: 3))
          .millisecondsSinceEpoch,
    },
  ];

  static Future<_FakeCore> start() async {
    final HttpServer http =
        await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final _FakeCore core = _FakeCore._(http);
    http.listen(core._handle);
    return core;
  }

  String get baseUrl => 'http://127.0.0.1:${_http.port}';

  Future<void> close() => _http.close(force: true);

  bool called(String method, String pathSuffix) => calls.any(
      (({String method, String path}) c) =>
          c.method == method && c.path.endsWith(pathSuffix));

  Future<void> _handle(HttpRequest request) async {
    final String path = Uri.decodeComponent(request.uri.path);
    // 中栏会连 WS：接受升级并吞掉帧（这里不验 WS 内容）
    if (WebSocketTransformer.isUpgradeRequest(request)) {
      final WebSocket socket = await WebSocketTransformer.upgrade(request);
      socket.listen((dynamic _) {}, onError: (Object _) {}, cancelOnError: true);
      return;
    }
    final String raw = await utf8.decoder.bind(request).join();
    final Map<String, dynamic> body = raw.trim().isEmpty
        ? <String, dynamic>{}
        : jsonDecode(raw) as Map<String, dynamic>;
    calls.add((method: request.method, path: path));

    Map<String, dynamic> payload = <String, dynamic>{};
    if (request.method == 'GET' && path == '/api/agents') {
      payload = <String, dynamic>{
        'agents': <Map<String, dynamic>>[
          <String, dynamic>{'id': 'agent_a', 'name': '契门', 'type': 'normal'},
          <String, dynamic>{'id': 'agent_b', 'name': '凌川', 'type': 'normal'},
        ],
      };
    } else if (request.method == 'GET' && path.endsWith('/sessions')) {
      payload = <String, dynamic>{'sessions': sessions};
    } else if (request.method == 'POST' && path.endsWith('/sessions')) {
      final Map<String, dynamic> created = <String, dynamic>{
        'session_id': 's3',
        'title': (body['title'] as String?)?.isNotEmpty == true
            ? body['title']
            : '新会话',
        'updated_at': DateTime.now().millisecondsSinceEpoch,
        'message_count': 0,
      };
      sessions.add(created);
      payload = <String, dynamic>{'session': created};
    } else if (path.contains('/conversations/')) {
      // 会话历史：这条链路只关心"有没有会话"，给空页就够（不给会亮红色错误块）
      payload = <String, dynamic>{
        'messages': <Map<String, dynamic>>[],
        'total': 0,
        'offset': 0,
        'has_more': false,
      };
    } else if (path.endsWith('/state')) {
      payload = <String, dynamic>{'agents': <Map<String, dynamic>>[]};
    }

    request.response.statusCode = 200;
    request.response.headers.contentType = ContentType.json;
    request.response.write(jsonEncode(payload));
    await request.response.close();
  }
}
