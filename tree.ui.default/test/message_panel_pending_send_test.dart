// 生成中发消息的投递时机（用户 2026-11-28 两次纠正后的定稿口径）：
//
// 「储存的消息算 direct 消息，应在最近一次 tool 执行结束时插入」——
// ① 生成中按发送 ⇒ **先储存**（等发送槽，不投递、不上传附件）；
// ② agent 广播**空窗期信号**（`agent_status.insert_point`，= 这一次 LLM 调用及它产生
//    的工具调用已全部跑完、下一跳请求还没发出）⇒ 才把槽里那条真正发出去；
// ③ 压缩中（`status=compacting`）同样先储存，压缩结束再按上面那条走；
// ④ 等待槽里的条目可随时取消（取消后即使来了空窗期也不发）。
//
// 骨架与 `test/message_panel_window_work_test.dart` 同一套路：真 socket + 假核心
// （本机 HttpServer，含 WS 升级）+ 摘掉 flutter_test 的 HttpOverrides +
// `tester.runAsync` 让真 I/O 跑起来，再 `pump` 看帧。
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:tree_ui_default/io/api_service.dart';
import 'package:tree_ui_default/io/websocket_service.dart';
import 'package:tree_ui_default/ui/models/agent.dart';
import 'package:tree_ui_default/ui/widgets/message_panel.dart';
import 'package:tree_ui_default/ui/widgets/stop_button.dart';

/// 假核心：会话列表 + 空历史 + 发消息（计数）+ 运行状态 + WS 升级（可推帧）。
class _FakeCore {
  _FakeCore._(this._http);

  final HttpServer _http;

  /// 运行状态快照里这条会话的状态真值（`idle` / `working` / `compacting`）。
  String state = 'working';

  /// 收到的发消息请求 body（按到达顺序）。
  final List<Map<String, dynamic>> messagePosts = <Map<String, dynamic>>[];

  /// 建连后的 WS（测试用它推 agent_status）。
  final List<WebSocket> sockets = <WebSocket>[];

  static Future<_FakeCore> start() async {
    final HttpServer http = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final _FakeCore core = _FakeCore._(http);
    http.listen(core._handle);
    return core;
  }

  String get baseUrl => 'http://127.0.0.1:${_http.port}';

  Future<void> close() => _http.close(force: true);

  /// 推一帧 agent_status（主 agent 自己这一轮的状态，带会话级真值）。
  void pushAgentStatus({
    required String status,
    bool insertPoint = false,
    List<String> insertedIds = const <String>[],
  }) {
    final bool running = status != 'idle';
    final Map<String, dynamic> frame = <String, dynamic>{
      'type': 'agent_status',
      'data': <String, dynamic>{
        'agent_id': 'a1',
        'session_id': 'session_default',
        'status': status,
        'own_running': running,
        'session_running': running,
        if (insertPoint) 'insert_point': true,
        // 空窗期投递成功回执（2026-11-29）：agent 已把这批消息放进本次请求的上下文
        if (insertedIds.isNotEmpty) 'inserted_message_ids': insertedIds,
      },
    };
    for (final WebSocket socket in sockets) {
      socket.add(jsonEncode(frame));
    }
  }

  Future<void> _handle(HttpRequest request) async {
    final String path = Uri.decodeComponent(request.uri.path);
    if (WebSocketTransformer.isUpgradeRequest(request)) {
      final WebSocket socket = await WebSocketTransformer.upgrade(request);
      sockets.add(socket);
      socket.listen(
        (dynamic _) {},
        onError: (Object _) {},
        cancelOnError: true,
      );
      return;
    }
    Map<String, dynamic> payload = <String, dynamic>{'success': true};
    if (path.endsWith('/sessions')) {
      payload = <String, dynamic>{
        'sessions': <Map<String, dynamic>>[
          <String, dynamic>{
            'session_id': 'session_default',
            'title': '默认会话',
            'message_count': 0,
          },
        ],
      };
    } else if (path.contains('/conversations/')) {
      payload = <String, dynamic>{
        'agent_id': 'a1',
        'session_id': request.uri.queryParameters['session_id'] ??
            'session_default',
        'messages': const <Map<String, dynamic>>[],
        'total': 0,
        'offset': 0,
        'has_more': false,
      };
    } else if (path == '/api/agents/state') {
      payload = <String, dynamic>{
        'agents': <Map<String, dynamic>>[
          <String, dynamic>{
            'agent_id': 'a1',
            'state': state == 'idle' ? 'idle' : 'working',
            'sessions': <Map<String, dynamic>>[
              <String, dynamic>{
                'session_id': 'session_default',
                'state': state,
                'own_running': state != 'idle',
                'session_running': state != 'idle',
              },
            ],
          },
        ],
      };
    } else if (path == '/api/agents/a1/messages' &&
        request.method == 'POST') {
      final String raw = await utf8.decoder.bind(request).join();
      messagePosts.add(
        raw.isEmpty
            ? <String, dynamic>{}
            : (jsonDecode(raw) as Map).map(
                (dynamic k, dynamic v) => MapEntry(k.toString(), v),
              ),
      );
      payload = <String, dynamic>{
        'success': true,
        'agent_id': 'a1',
        'session_id': 'session_default',
        'session_created': false,
        // 受理凭据（2026-11-29）：界面靠它把等待槽里那条和"投递成功回执"对上
        'message_id': 'msg_${messagePosts.length}',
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
    HttpOverrides.global = null;
    core = await _FakeCore.start();
    ApiService.baseUrl = core.baseUrl;
    ApiService.setToken('test-token');
    WebSocketService.baseUrl = core.baseUrl.replaceFirst('http://', 'ws://');
  });

  tearDown(() async {
    // 升级后的 WS 不再归 HttpServer 管：不逐个 await close（对端已随面板卸载，
    // 关闭握手可能永远等不到），直接 force 关服务即可。
    core.sockets.clear();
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

  /// 收尾：把面板里的定时器烧掉，再摘掉组件（不留 pending timer）。
  Future<void> closePanel(WidgetTester tester) async {
    await tester.pump(const Duration(seconds: 6));
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 6));
  }

  testWidgets('生成中按发送：立即投递 + 槽里留「已受理」，收到投递回执才收掉', (
    WidgetTester tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(home: Scaffold(body: MessagePanel(selectedAgent: agent()))),
    );
    await flyIO(tester, rounds: 20);

    expect(find.byType(StopButton), findsOneWidget);
    expect(core.sockets, isNotEmpty, reason: '面板没连上 WS，后面的状态帧推不过去');

    await tester.enterText(find.byType(TextField), '生成中要说的话');
    await tester.pump();
    await tester.tap(find.byIcon(Icons.arrow_upward));
    await flyIO(tester, rounds: 8);

    expect(
      core.messagePosts.length,
      1,
      reason: '2026-11-29：按发送就立即投递，界面不再替 agent 压着',
    );
    expect(core.messagePosts.single['content'], '生成中要说的话');
    expect(core.messagePosts.single['session_id'], 'session_default');
    expect(
      find.textContaining('已受理 · 等空窗期注入 · 生成中要说的话'),
      findsOneWidget,
      reason: '等待槽留痕：已受理，等空窗期注入',
    );

    // 空窗期投递成功回执：agent 已经把这条放进本次请求的上下文
    core.pushAgentStatus(status: 'working', insertedIds: <String>['msg_1']);
    await flyIO(tester, rounds: 12);

    expect(
      find.textContaining('已受理 ·'),
      findsNothing,
      reason: '投递回执到达后等待槽收掉',
    );
    expect(core.messagePosts.length, 1, reason: '不许重复投递');

    await closePanel(tester);
  });

  testWidgets('压缩中按发送：立即投递，压缩结束与空窗期信号都不重发', (
    WidgetTester tester,
  ) async {
    core.state = 'compacting';
    await tester.pumpWidget(
      MaterialApp(home: Scaffold(body: MessagePanel(selectedAgent: agent()))),
    );
    await flyIO(tester, rounds: 20);
    core.pushAgentStatus(status: 'compacting');
    await flyIO(tester, rounds: 6);
    expect(find.text('压缩中'), findsWidgets, reason: '顶栏要标「压缩中」');

    await tester.enterText(find.byType(TextField), '压缩期间的话');
    await tester.pump();
    await tester.tap(find.byIcon(Icons.arrow_upward));
    await flyIO(tester, rounds: 8);

    expect(core.messagePosts.length, 1, reason: '压缩中也立即投递（agent 侧排队到窗口）');
    expect(
      find.textContaining('已受理 · 等空窗期注入 · 压缩期间的话'),
      findsOneWidget,
    );

    // 压缩结束：已受理的那条**不能**再发一遍
    core.state = 'working';
    core.pushAgentStatus(status: 'working');
    await flyIO(tester, rounds: 8);
    expect(core.messagePosts.length, 1, reason: '压缩结束不会重发');

    // 空窗期信号只负责"取件"，已受理的不走这条路
    core.pushAgentStatus(status: 'working', insertPoint: true);
    await flyIO(tester, rounds: 10);
    expect(core.messagePosts.length, 1, reason: 'insert_point 不能让同一条再发一次');

    core.pushAgentStatus(status: 'working', insertedIds: <String>['msg_1']);
    await flyIO(tester, rounds: 12);
    expect(find.textContaining('已受理 ·'), findsNothing, reason: '回执到达后收掉');

    await closePanel(tester);
  });

  testWidgets('已受理之后：不再出「取出修改」/「取消发送」（消息已在 agent 历史里）', (
    WidgetTester tester,
  ) async {
    core.state = 'compacting';
    await tester.pumpWidget(
      MaterialApp(home: Scaffold(body: MessagePanel(selectedAgent: agent()))),
    );
    await flyIO(tester, rounds: 20);
    core.pushAgentStatus(status: 'compacting');
    await flyIO(tester, rounds: 6);

    await tester.enterText(find.byType(TextField), '这条不要了');
    await tester.pump();
    await tester.tap(find.byIcon(Icons.arrow_upward));
    await flyIO(tester, rounds: 8);

    expect(core.messagePosts.length, 1, reason: '立即投递');
    expect(
      find.textContaining('已受理 · 等空窗期注入 · 这条不要了'),
      findsOneWidget,
    );
    expect(
      find.byTooltip('取消发送'),
      findsNothing,
      reason: '已受理 ⇒ 不能从界面撤（那条已经在 agent 的会话历史里）',
    );
    expect(find.byTooltip('取出修改'), findsNothing, reason: '同理不能取出修改');

    // 回执到达后整条从槽里消失
    core.pushAgentStatus(status: 'working', insertedIds: <String>['msg_1']);
    await flyIO(tester, rounds: 12);
    expect(find.textContaining('已受理 ·'), findsNothing);

    await closePanel(tester);
  });
}
