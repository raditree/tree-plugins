import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:tree_ui_default/io/api_service.dart';
import 'package:tree_ui_default/io/websocket_service.dart';
import 'package:tree_ui_default/ui/models/agent.dart';
import 'package:tree_ui_default/ui/services/message_feed.dart';
import 'package:tree_ui_default/ui/widgets/collapsed_run_row.dart';
import 'package:tree_ui_default/ui/widgets/message_list.dart';
import 'package:tree_ui_default/ui/widgets/message_panel.dart';
import 'package:tree_ui_default/ui/widgets/tool_call_card.dart';

/// unit 端点的端到端形状：末尾一页只有 3 个单元，折叠组只画一根控制条；
/// 点开时按 `run:<from>-<to>` 拉组员。
class _UnitCore {
  _UnitCore._(this._http);

  final HttpServer _http;
  final List<String> queries = <String>[];
  final List<String> runQueries = <String>[];
  bool _unitsListed = false;
  bool _runFetched = false;

  /// true = run 有 500 条组员（只回第一页 200 条 + has_more）。
  bool _bigRun = false;

  String get baseUrl => 'http://127.0.0.1:${_http.port}';

  static Future<_UnitCore> start() async {
    final HttpServer http = await HttpServer.bind(
      InternetAddress.loopbackIPv4,
      0,
    );
    final _UnitCore core = _UnitCore._(http);
    http.listen(core._handle);
    return core;
  }

  Future<void> close() => _http.close(force: true);

  static Map<String, dynamic> message(String id, String content) =>
      <String, dynamic>{
        'id': id,
        'role': 'agent',
        'content': content,
        'timestamp': DateTime(2026, 1, 1).millisecondsSinceEpoch,
        'kind': 'text',
      };

  static Map<String, dynamic> tool(String id, String name) => <String, dynamic>{
        'id': id,
        'role': 'agent',
        'content': '',
        'timestamp': DateTime(2026, 1, 1).millisecondsSinceEpoch,
        'kind': 'tool',
        'tool_name': name,
        'preview': '$name 参数',
      };

  Future<void> _handle(HttpRequest request) async {
    final String path = Uri.decodeComponent(request.uri.path);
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
            'message_count': 3,
          },
        ],
      };
    } else if (path.endsWith('/units')) {
      queries.add(request.uri.query);
      final String before = q['before'] ?? '';
      if (before.isEmpty) {
        _unitsListed = true;
        payload = <String, dynamic>{
          'agent_id': 'a1',
          'session_id': 'session_default',
          'view': 'main',
          'units': <Map<String, dynamic>>[
            <String, dynamic>{
              'unit_id': 'msg:m0',
              'kind': 'message',
              'message': message('m0', '第一条'),
            },
            <String, dynamic>{
              'unit_id': _bigRun ? 'run:1-500' : 'run:1-3',
              'kind': 'run',
              'from_seq': 1,
              'to_seq': _bigRun ? 500 : 3,
              'message_count': _bigRun ? 500 : 3,
              'tool_count': _bigRun ? 500 : 3,
              'thinking_count': 0,
              'tool_counts_by_name': <String, int>{'read': _bigRun ? 500 : 3},
              'anchor_id': 'm1',
            },
            <String, dynamic>{
              'unit_id': 'msg:m4',
              'kind': 'message',
              'message': message('m4', '最后一条'),
            },
          ],
          'total': 3,
          'offset': 0,
          'has_more': false,
        };
      } else {
        payload = <String, dynamic>{
          'agent_id': 'a1',
          'session_id': 'session_default',
          'view': 'main',
          'units': const <Map<String, dynamic>>[],
          'total': 3,
          'offset': 0,
          'has_more': false,
        };
      }
    } else if (path.contains('/runs/')) {
      queries.add(request.uri.query);
      runQueries.add(request.uri.query);
      _runFetched = true;
      if (_bigRun) {
        final int offset = int.tryParse(q['offset'] ?? '') ?? 0;
        final int end = (offset + 200).clamp(0, 500);
        payload = <String, dynamic>{
          'agent_id': 'a1',
          'session_id': 'session_default',
          'run_id': 'run:1-500',
          'members': <Map<String, dynamic>>[
            for (int i = offset; i < end; i++) tool('r$i', 'read'),
          ],
          'offset': offset,
          'total': 500,
          'has_more': end < 500,
        };
      } else {
        payload = <String, dynamic>{
          'agent_id': 'a1',
          'session_id': 'session_default',
          'run_id': 'run:1-3',
          'members': <Map<String, dynamic>>[
            tool('m1', 'read'),
            tool('m2', 'read'),
            tool('m3', 'read'),
          ],
          'offset': 0,
          'total': 3,
          'has_more': false,
        };
      }
    } else if (path.contains('/messages/')) {
      payload = <String, dynamic>{'success': true};
    }
    request.response.statusCode = 200;
    request.response.headers.contentType = ContentType.json;
    request.response.write(jsonEncode(payload));
    await request.response.close();
  }
}

void main() {
  late _UnitCore core;

  setUp(() async {
    HttpOverrides.global = null;
    core = await _UnitCore.start();
    ApiService.baseUrl = core.baseUrl;
    ApiService.setToken('test-token');
    WebSocketService.baseUrl = core.baseUrl.replaceFirst('http://', 'ws://');
  });

  tearDown(() async {
    await core.close();
    ApiService.setToken(null);
    ApiService.baseUrl = 'http://127.0.0.1:0';
    WebSocketService.baseUrl = 'ws://127.0.0.1:0';
  });

  Agent agent() => Agent(id: 'a1', name: 'A1', type: 'normal', lastMessage: '');

  Future<void> flyIO(WidgetTester tester, {int rounds = 8}) async {
    for (int i = 0; i < rounds; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 25)),
      );
      await tester.pump();
    }
  }

  Future<void> until(
    WidgetTester tester,
    bool Function() done, {
    int maxRounds = 60,
  }) async {
    for (int i = 0; i < maxRounds && !done(); i++) {
      await flyIO(tester, rounds: 1);
    }
  }

  testWidgets('主对话页走单元端点：折叠组 1 行，展开按需拉组员', (
    WidgetTester tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(home: Scaffold(body: MessagePanel(selectedAgent: agent()))),
    );
    await flyIO(tester);

    final MessageFeed feed =
        tester.widget<MessageList>(find.byType(MessageList)).feed;
    await until(tester, () => feed.rows.length == 3);
    expect(feed.unitMode, isTrue, reason: '首屏应当走 /units');
    expect(core._unitsListed, isTrue);
    expect(feed.total, 3, reason: 'total 以单元计');
    expect(find.byType(CollapsedRunRow), findsOneWidget);
    expect(find.text('读取×3'), findsOneWidget);
    expect(find.byType(ToolCallCard), findsNothing);

    await tester.tap(find.byType(CollapsedRunRow));
    await until(
      tester,
      () => find.byType(ToolCallCard).evaluate().length == 3,
    );
    expect(core._runFetched, isTrue);
    expect(find.byType(ToolCallCard), findsNWidgets(3));

    await tester.pump(const Duration(seconds: 6));
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 6));
  });

  testWidgets('定位到 run 内部消息：自动展开该组并定位到组员', (
    WidgetTester tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(home: Scaffold(body: MessagePanel(selectedAgent: agent()))),
    );
    await flyIO(tester);

    final MessageFeed feed =
        tester.widget<MessageList>(find.byType(MessageList)).feed;
    await until(tester, () => feed.rows.length == 3);
    expect(find.byType(ToolCallCard), findsNothing);

    // 外部导航目标落在 run:1-3 的组员 m2 上（`at=` 页面只回摘要）
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: MessagePanel(
            selectedAgent: agent(),
            navigateMessageId: 'm2',
            navigateSessionId: 'session_default',
            navigateTrigger: 1,
          ),
        ),
      ),
    );
    await tester.pump();
    await until(
      tester,
      () => find.byType(ToolCallCard).evaluate().length == 3,
      maxRounds: 120,
    );

    expect(core._runFetched, isTrue, reason: '需要按需拉组员才能找到目标');
    expect(find.byType(ToolCallCard), findsNWidgets(3));
    expect(find.text('V'), findsOneWidget, reason: '目标所在组应当展开');

    await tester.pump(const Duration(seconds: 6));
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 6));
  });

  testWidgets('展开 500 条：只拉第一页组员，窗口里滚到最旧端才要下一页', (
    WidgetTester tester,
  ) async {
    tester.view.physicalSize = const Size(1200, 2600);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    core._bigRun = true;
    await tester.pumpWidget(
      MaterialApp(home: Scaffold(body: MessagePanel(selectedAgent: agent()))),
    );
    await flyIO(tester);

    final MessageFeed feed =
        tester.widget<MessageList>(find.byType(MessageList)).feed;
    await until(tester, () => feed.rows.length == 3);
    final FeedRow runRow =
        feed.rows.firstWhere((FeedRow r) => r.run != null);
    final RunSummary run = runRow.run!;
    expect(run.messageCount, 500);

    await tester.tap(find.byType(CollapsedRunRow));
    await until(
      tester,
      () => run.members.length >= 200 || run.membersError.isNotEmpty,
    );
    expect(run.members.length, 200, reason: '只拉第一页（默认 200）');
    expect(run.membersHasMore, isTrue);
    expect(core.runQueries.length, 1, reason: '展开不许一次拉全 500 条');
    // 窗口只按高度铺满（懒构建），不把 200 条一次塞进树
    final int shown = find.byType(ToolCallCard).evaluate().length;
    expect(shown, greaterThan(0));
    expect(shown, lessThan(200), reason: '窗口内自己滚，不是一次摊完');

    // 窗口里滚到最旧端（reverse 列表往上翻）⇒ 要下一页
    final Finder window = find.byKey(
      ValueKey<String>('run-window-${run.runId}'),
    );
    expect(window, findsOneWidget);
    for (int i = 0; i < 12 && core.runQueries.length < 2; i++) {
      await tester.drag(window, const Offset(0, 800));
      await tester.pump();
    }
    await until(tester, () => core.runQueries.length >= 2, maxRounds: 120);
    expect(core.runQueries.length, 2, reason: '滚到最旧端才要第二页');
    await until(tester, () => run.members.length >= 400, maxRounds: 120);

    await tester.pump(const Duration(seconds: 6));
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 6));
  });
}
