// 临时员工的**实时帧**落地口径（2026-11-29，SUB-FEED-OUT / S3）。
//
// 背景：主消息流改成**数据面**过滤（服务端 `view=main`）之后，临时员工的行根本
// 不进 `MessageFeed`——`msg_start` / `msg_chunk` / `msg_end` / `tool_start` /
// `tool_end` 必须按 `subagent_id` / 消息 id 直接落进 `SubagentTranscript`
// （`docs/subagent-out-of-main-feed-plan.md` §3.4）。这几条断言就是那张图的钉子：
//
// ① 帧进过程分栏、**不进**主消息流窗口（否则折叠被切碎的老症状会回来）；
// ② 正文/工具结果原地长在过程里的**同一个对象**上（视角里要实时看到）；
// ③ 重播帧不建第二条；④ 切 agent 再切回来，在途过程不许丢。
//
// 骨架与 `test/message_panel_inflight_resume_test.dart` 同一套路：真 socket +
// 假核心（本机 HttpServer + WS 推送）+ 摘掉 flutter_test 的 HttpOverrides。
//
// 运行（项目根目录；PATH 上的 flutter 太旧）：
//   D:\app\flutter-sdk-3.47.5\flutter\bin\flutter.bat test test/subagent_live_frames_test.dart
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:tree_ui_default/io/api_service.dart';
import 'package:tree_ui_default/io/websocket_service.dart';
import 'package:tree_ui_default/ui/models/agent.dart';
import 'package:tree_ui_default/ui/models/message.dart';
import 'package:tree_ui_default/ui/services/subagent_transcript.dart';
import 'package:tree_ui_default/ui/widgets/message_list.dart';
import 'package:tree_ui_default/ui/widgets/message_panel.dart';

/// 假核心：会话列表 + 历史分页（**只回主 agent 的行**，与 `view=main` 同口径）+ WS。
class _FakeCore {
  _FakeCore._(this._http);

  final HttpServer _http;
  final List<WebSocket> _sockets = <WebSocket>[];

  /// 会话一共多少条（主 agent 的行）
  int total = 60;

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

  /// 向所有已连接的客户端广播一帧（真核心的 hub 口径）。
  void send(Map<String, dynamic> frame) {
    final String encoded = jsonEncode(frame);
    for (final WebSocket socket in _sockets) {
      socket.add(encoded);
    }
  }

  static Map<String, dynamic> _message(int index) => <String, dynamic>{
        'id': 'm$index',
        'role': 'agent',
        'content': '第 $index 条',
        'timestamp': DateTime(2026, 1, 1).millisecondsSinceEpoch,
      };

  Future<void> _handle(HttpRequest request) async {
    final String path = Uri.decodeComponent(request.uri.path);
    if (WebSocketTransformer.isUpgradeRequest(request)) {
      final WebSocket socket = await WebSocketTransformer.upgrade(request);
      _sockets.add(socket);
      socket.listen(
        (dynamic _) {},
        onError: (Object _) {},
        onDone: () => _sockets.remove(socket),
        cancelOnError: true,
      );
      return;
    }
    final Map<String, String> q = request.uri.queryParameters;
    Map<String, dynamic> payload = <String, dynamic>{'success': true};
    if (path.endsWith('/sessions')) {
      final String agentId = path.split('/')[3];
      payload = <String, dynamic>{
        'agent_id': agentId,
        'sessions': <Map<String, dynamic>>[
          <String, dynamic>{
            'session_id': 'session_default',
            'title': '默认会话',
            'message_count': total,
          },
        ],
      };
    } else if (path.contains('/conversations/')) {
      final String agentId = path.split('/').last;
      final int limit = int.tryParse(q['limit'] ?? '') ?? total;
      final int start = (total - limit).clamp(0, total);
      final int count = limit.clamp(0, total - start);
      payload = <String, dynamic>{
        'agent_id': agentId,
        'session_id': q['session_id'] ?? 'session_default',
        'view': q['view'] ?? 'all',
        'messages': <Map<String, dynamic>>[
          for (int i = 0; i < count; i++) _message(start + i),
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
    HttpOverrides.global = null;
    SubagentTranscript.instance.clear();
    core = await _FakeCore.start();
    ApiService.baseUrl = core.baseUrl;
    ApiService.setToken('test-token');
    WebSocketService.baseUrl = core.baseUrl.replaceFirst('http://', 'ws://');
  });

  tearDown(() async {
    await core.close();
    SubagentTranscript.instance.clear();
    ApiService.setToken(null);
    ApiService.baseUrl = 'http://127.0.0.1:0';
    WebSocketService.baseUrl = 'ws://127.0.0.1:0';
  });

  Agent agent(String id) =>
      Agent(id: id, name: id, type: 'normal', lastMessage: '');

  Widget panel(String agentId) => MaterialApp(
        home: Scaffold(body: MessagePanel(selectedAgent: agent(agentId))),
      );

  Future<void> flyIO(WidgetTester tester, {int rounds = 8}) async {
    for (int i = 0; i < rounds; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 25)),
      );
      await tester.pump();
    }
  }

  Future<void> closePanel(WidgetTester tester) async {
    await tester.pump(const Duration(seconds: 6));
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 6));
  }

  bool inFeed(WidgetTester tester, String id) =>
      tester.widget<MessageList>(find.byType(MessageList)).feed.containsId(id);

  Map<String, dynamic> envelope(
    String type,
    Map<String, dynamic> rest, {
    String subagentId = 'sub_1',
  }) =>
      <String, dynamic>{
        'type': type,
        'agent_id': 'a1',
        'session_id': 'session_default',
        // 与真核心一致：带标记的那些帧都带这四个 subagent 字段
        if (subagentId.isNotEmpty) ...<String, dynamic>{
          'subagent_id': subagentId,
          'subagent_name': '甲',
          'subagent_parent_id': 'a1',
          'subagent_level': 1,
        },
        ...rest,
      };

  testWidgets('TC-SUB-05 临时员工的帧进过程分栏、不进主消息流窗口',
      (WidgetTester tester) async {
    await tester.pumpWidget(panel('a1'));
    await flyIO(tester, rounds: 10);
    expect(inFeed(tester, 'm59'), isTrue, reason: '末尾页要真的到位了');

    core.send(envelope('msg_start', <String, dynamic>{
      'id': 's_text',
      'kind': 'thinking',
    }));
    core.send(envelope('msg_chunk', <String, dynamic>{
      'id': 's_text',
      'chunk': '子代理想了一下',
    }));
    core.send(envelope('tool_start', <String, dynamic>{
      'id': 's_tool',
      'name': 'terminal',
      'arguments': <String, dynamic>{'command': 'ls'},
    }));
    await flyIO(tester);

    // ① 主消息流窗口里**没有**它们（这是折叠不再被切碎的前提）
    expect(inFeed(tester, 's_text'), isFalse, reason: '临时员工的行不许进主消息流');
    expect(inFeed(tester, 's_tool'), isFalse);

    // ② 过程分栏里有它们，且正文/运行态都对
    final List<ChatMessage> transcript =
        SubagentTranscript.instance.of('sub_1');
    expect(transcript.map((ChatMessage m) => m.id), <String>['s_text', 's_tool']);
    expect(transcript.first.content, '子代理想了一下');
    expect(transcript.last.toolRunning, isTrue);
    expect(SubagentTranscript.instance.byId('s_tool')?.toolName, 'terminal');

    // ③ 收尾帧打在**同一个对象**上（视角里实时跟着变）
    core.send(envelope('msg_end', <String, dynamic>{'id': 's_text'}));
    core.send(envelope('tool_end', <String, dynamic>{
      'id': 's_tool',
      'name': 'terminal',
      'result': 'a.txt',
    }));
    await flyIO(tester);
    expect(SubagentTranscript.instance.byId('s_text')?.isStreaming, isFalse);
    final ChatMessage? tool = SubagentTranscript.instance.byId('s_tool');
    expect(tool?.toolRunning, isFalse);
    expect(tool?.toolResult, 'a.txt');

    await closePanel(tester);
  });

  testWidgets('TC-SUB-06 重播帧不建第二条（过程分栏按 id 去重）',
      (WidgetTester tester) async {
    await tester.pumpWidget(panel('a1'));
    await flyIO(tester, rounds: 10);

    core.send(envelope('msg_start', <String, dynamic>{
      'id': 's_replay',
      'kind': 'text',
    }));
    await flyIO(tester);
    final ChatMessage? first = SubagentTranscript.instance.byId('s_replay');
    expect(first, isNotNull);

    // 断线补发 / 历史整批重建后重播同一帧：不许长出第二条，也不许顶掉活对象
    core.send(envelope('msg_start', <String, dynamic>{
      'id': 's_replay',
      'kind': 'text',
    }));
    await flyIO(tester);
    expect(SubagentTranscript.instance.of('sub_1'), hasLength(1),
        reason: '重播的 msg_start 在过程分栏里长出第二条');
    expect(identical(SubagentTranscript.instance.byId('s_replay'), first), isTrue,
        reason: '活对象被替换了：后续增量会打进另一条，界面上那条永久空转');

    await closePanel(tester);
  });

  testWidgets('TC-SUB-08 切 agent 再切回：在途的临时员工过程不丢、正文连续',
      (WidgetTester tester) async {
    await tester.pumpWidget(panel('a1'));
    await flyIO(tester, rounds: 10);

    core.send(envelope('msg_start', <String, dynamic>{
      'id': 's_live',
      'kind': 'text',
    }));
    core.send(envelope('msg_chunk', <String, dynamic>{
      'id': 's_live',
      'chunk': 'A',
    }));
    await flyIO(tester);
    expect(SubagentTranscript.instance.byId('s_live')?.content, 'A');

    // 切去 a2：过程分栏被清空（跨会话不保留），但在途段要先被摘存
    await tester.pumpWidget(panel('a2'));
    await flyIO(tester, rounds: 10);
    expect(SubagentTranscript.instance.byId('s_live'), isNull,
        reason: '换 agent 时过程分栏要清（跨会话不保留）');

    // 切走期间增量照写（按 id 直达在途缓冲对象）
    core.send(envelope('msg_chunk', <String, dynamic>{
      'id': 's_live',
      'chunk': 'B',
    }));
    await flyIO(tester);

    // 切回 a1：末尾页落地后把在途的接回过程分栏，正文连续
    await tester.pumpWidget(panel('a1'));
    await flyIO(tester, rounds: 12);
    final ChatMessage? back = SubagentTranscript.instance.byId('s_live');
    expect(back, isNotNull,
        reason: '切回来这段过程整段消失了（clear 早于摘存的老坑，计划 §8 R2）');
    expect(back!.content, 'AB', reason: '切换期间的增量被丢了');
    expect(inFeed(tester, 's_live'), isFalse, reason: '接回的是过程分栏，不是主消息流');

    await closePanel(tester);
  });
}
