// 等待发送槽（用户 2026-11-21）：
// 「用户发送的消息不立即发，做等待发送槽（等待可插入时机再插入，还给了用于撤销修改
// 的余地）」。
//
// 这里钉住面板侧的两条行为：
// ① 目标在生成时按发送 ⇒ **一个请求都不发**，消息进等待槽（输入框照常清空）；
// ② agent_status 报空闲（可插入时机）⇒ 等待槽里的那条真正发出去（POST 只来一次）。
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

  /// 运行状态快照 / agent_status 的"是否在生成"真值。
  bool busy = true;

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

  /// 推一帧 agent_status（主 agent 自己这一轮的状态）。
  void pushAgentStatus({required bool busy}) {
    final Map<String, dynamic> frame = <String, dynamic>{
      'type': 'agent_status',
      'data': <String, dynamic>{
        'agent_id': 'a1',
        'session_id': 'session_default',
        'status': busy ? 'working' : 'idle',
        'own_running': busy,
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
            'state': busy ? 'working' : 'idle',
            'sessions': <Map<String, dynamic>>[
              <String, dynamic>{
                'session_id': 'session_default',
                'own_running': busy,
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

  testWidgets('生成中按发送：进等待槽、不发请求；空闲后才真正发出',
      (WidgetTester tester) async {
    await tester.pumpWidget(
      MaterialApp(home: Scaffold(body: MessagePanel(selectedAgent: agent()))),
    );
    // 会话列表 + 空历史 + WS 连接 + 运行状态快照
    await flyIO(tester, rounds: 20);

    // 前提：面板确实认为它在生成（输入为空时右下角是停止键）
    expect(find.byType(StopButton), findsOneWidget);
    expect(core.sockets, isNotEmpty, reason: '面板没连上 WS，后面的状态帧推不过去');

    await tester.enterText(find.byType(TextField), '生成中要说的话');
    await tester.pump();
    await tester.tap(find.byIcon(Icons.arrow_upward));
    await flyIO(tester, rounds: 4);

    expect(core.messagePosts, isEmpty, reason: '生成中不许立刻发出去');
    expect(
      find.textContaining('等待发送 · 生成中要说的话'),
      findsOneWidget,
      reason: '消息要出现在等待发送槽里',
    );

    // 可插入时机：这一轮跑完了
    core.busy = false;
    core.pushAgentStatus(busy: false);
    await flyIO(tester, rounds: 12);

    expect(core.messagePosts.length, 1, reason: '空闲后等待槽里的那条要发出去');
    expect(core.messagePosts.single['content'], '生成中要说的话');
    expect(core.messagePosts.single['session_id'], 'session_default');
    expect(
      find.textContaining('等待发送 · 生成中要说的话'),
      findsNothing,
      reason: '发出去之后等待槽要清空',
    );

    await closePanel(tester);
  });

  testWidgets('取消键：把消息从等待槽移走，之后空闲也不发',
      (WidgetTester tester) async {
    await tester.pumpWidget(
      MaterialApp(home: Scaffold(body: MessagePanel(selectedAgent: agent()))),
    );
    await flyIO(tester, rounds: 20);

    await tester.enterText(find.byType(TextField), '这条不要了');
    await tester.pump();
    await tester.tap(find.byIcon(Icons.arrow_upward));
    await flyIO(tester, rounds: 4);
    expect(core.messagePosts, isEmpty);

    await tester.tap(find.byTooltip('取消发送'));
    await tester.pump();
    expect(find.textContaining('等待发送 ·'), findsNothing);

    core.busy = false;
    core.pushAgentStatus(busy: false);
    await flyIO(tester, rounds: 10);
    expect(core.messagePosts, isEmpty, reason: '取消掉的消息不该再发出去');

    await closePanel(tester);
  });
}
