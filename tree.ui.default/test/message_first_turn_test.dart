// 空会话发第一条消息之后的**三处缺陷**（用户 2026-12-13 报的"跳转"）。
//
// 复现条件与真机一致：会话窗口一行都没有（新建会话首条 / 清空历史后首条 /
// 切到一个空会话后首条）。有历史的长会话不踩这三条。
//
// 钉三件事（对应方案稿 §1.2 / §1.3 / §1.4）：
//   ① 首条与回复**无需点角标**就上屏（曾经全冻在缓冲里）；
//   ② 发送成功后输入框**清空**、且 `MessageInput` 的 State **不被重建**
//      （曾经因空态/常规态父链不同而重建，老 State 在 `if (!mounted)` 处返回）；
//   ③ 输入组从"居中抬升 + 限宽 + 加高"到"贴底 + 满宽 + 常规高"**不是一帧瞬移**
//      （曾经 940×900 下纵向 ≈351px 无过渡跳变）。
//
// 为什么要有 ② 的 State 恒等断言而不只看"输入框空没空"：清空这件事面板侧已经
// 有兜底（`_clearSentText`），所以只断言文本为空的话，父链再退回旧写法也测不出来。
// 那个重建本身就是缺陷（它还会连带吞掉草稿缓存、附件清空、焦点与光标），必须钉住。
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:tree_ui_default/io/api_service.dart';
import 'package:tree_ui_default/io/websocket_service.dart';
import 'package:tree_ui_default/ui/models/agent.dart';
import 'package:tree_ui_default/ui/widgets/message_input.dart';
import 'package:tree_ui_default/ui/widgets/message_panel.dart';
import 'package:tree_ui_default/ui/widgets/welcome_mark.dart';

/// 假核心：空历史 + 发消息受理 + WS 升级（测试用它推 agent 回复帧）。
class _FakeCore {
  _FakeCore._(this._http);

  final HttpServer _http;
  final List<WebSocket> sockets = <WebSocket>[];
  final List<Map<String, dynamic>> messagePosts = <Map<String, dynamic>>[];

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

  /// 推一条 agent 回复帧。
  ///
  /// 形状照 [MessagePanel._onWsFrame] 的 `type == 'message'` 分支：它拿**整个帧**
  /// 喂 `ChatMessage.fromJson`，所以消息字段在顶层（不是嵌在 `message` 里）。
  Future<void> pushReply(String text) async {
    for (final WebSocket socket in sockets) {
      socket.add(
        jsonEncode(<String, dynamic>{
          'type': 'message',
          'agent_id': 'a1',
          'session_id': 'session_default',
          'id': 'agent-1',
          'role': 'agent',
          'content': text,
          'timestamp': '2026-12-13T09:00:00.000',
        }),
      );
    }
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }

  Future<void> _handle(HttpRequest request) async {
    final String path = Uri.decodeComponent(request.uri.path);
    if (WebSocketTransformer.isUpgradeRequest(request)) {
      final WebSocket socket = await WebSocketTransformer.upgrade(request);
      sockets.add(socket);
      socket.listen((dynamic _) {}, onError: (Object _) {}, cancelOnError: true);
      return;
    }
    Map<String, dynamic> payload = <String, dynamic>{'success': true};
    if (path.endsWith('/sessions')) {
      payload = <String, dynamic>{
        'agent_id': 'a1',
        'sessions': <Map<String, dynamic>>[
          <String, dynamic>{
            'session_id': 'session_default',
            'title': '默认会话',
            'message_count': 0,
          },
        ],
      };
    } else if (path.contains('/conversations/')) {
      // 空历史：这正是缺陷的触发条件
      payload = <String, dynamic>{
        'agent_id': 'a1',
        'session_id': 'session_default',
        'messages': <Map<String, dynamic>>[],
        'total': 0,
        'offset': 0,
        'has_more': false,
      };
    } else if (path == '/api/agents/a1/messages' && request.method == 'POST') {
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
    core.sockets.clear();
    await core.close();
    ApiService.setToken(null);
    ApiService.baseUrl = 'http://127.0.0.1:0';
    WebSocketService.baseUrl = 'ws://127.0.0.1:0';
  });

  /// 让真 socket 上的请求飞完（fake async 不推进真实 I/O），并各推进一帧。
  Future<void> flyIO(WidgetTester tester, {int rounds = 8}) async {
    for (int i = 0; i < rounds; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 25)),
      );
      await tester.pump();
    }
  }

  /// 拉起空会话的中栏（940×900：缺陷 3 的实测尺寸）。
  Future<void> pumpEmptyPanel(WidgetTester tester) async {
    tester.view.physicalSize = const Size(940, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: 940,
            height: 900,
            child: MessagePanel(
              selectedAgent: Agent(
                id: 'a1',
                name: 'A1',
                type: 'normal',
                lastMessage: '',
              ),
            ),
          ),
        ),
      ),
    );
    await flyIO(tester);
    await tester.pump(const Duration(seconds: 6));
    await tester.pump();
    expect(find.byType(WelcomeMark), findsOneWidget,
        reason: '前置：这确实是空态（真没消息）');
  }

  /// 收尾：烧掉兜底定时器再摘掉组件（不留 pending timer）。
  Future<void> closePanel(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 6));
  }

  testWidgets('① 首条与回复都不进缓冲：无需点角标即上屏', (WidgetTester tester) async {
    await pumpEmptyPanel(tester);

    await tester.enterText(find.byType(TextField), '空会话第一条');
    // enterText 只改控制器文本，发送键的可用态要等一帧才重建
    await tester.pump();
    await tester.tap(find.byIcon(Icons.arrow_upward));
    await flyIO(tester);
    await tester.pump(const Duration(milliseconds: 300));

    // 用户那条消息应当已经进列表（此前它和回复一起冻在缓冲里，rows 为 0）
    expect(core.messagePosts, isNotEmpty, reason: '消息确实发出去了');
    expect(find.text('空会话第一条'), findsOneWidget,
        reason: '首条消息必须直接上屏；出现在缓冲里就是"永冻"的老缺陷');

    // agent 回复同理：推帧本身也是真 I/O（WebSocket），必须放进 runAsync，
    // 否则 fake async 里那个 Future 永远不完成 ⇒ 测试挂住。
    await tester.runAsync(() => core.pushReply('收到，我先看看。'));
    await flyIO(tester);
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('收到，我先看看。'), findsOneWidget,
        reason: '回复也要自动上屏，不能等用户点「回到底部」');

    // 角标不该再出现（出现就说明缓冲里还有东西没并回来）
    expect(find.textContaining('条新消息'), findsNothing,
        reason: '跟随状态下不该有积压提示');

    await closePanel(tester);
  });

  testWidgets('② 发送后输入框清空，且 MessageInput 的 State 不被重建',
      (WidgetTester tester) async {
    await pumpEmptyPanel(tester);

    final State<StatefulWidget> before =
        tester.state(find.byType(MessageInput));

    await tester.enterText(find.byType(TextField), '发出就该消失');
    await tester.pump();
    await tester.tap(find.byIcon(Icons.arrow_upward));
    await flyIO(tester);
    // 过渡时长 200ms：推过去，让布局收敛
    await tester.pump(const Duration(milliseconds: 300));

    // ②a 输入框内容清空
    final EditableText editable = tester.widget<EditableText>(
      find.descendant(
        of: find.byType(TextField),
        matching: find.byType(EditableText),
      ),
    );
    expect(editable.controller.text, isEmpty,
        reason: '发出去了字还在 ⇒ 用户会以为没发、再点一次就是重复发送');

    // ②b State 还是同一个（父链没变）
    final State<StatefulWidget> after =
        tester.state(find.byType(MessageInput));
    expect(identical(before, after), isTrue,
        reason: '空态→常规态不许重建 MessageInput 的 State：'
            '重建会连带吞掉草稿缓存 / 附件清空 / 焦点与光标');

    await closePanel(tester);
  });

  testWidgets('③ 输入组从空态到常规态走过渡，不是一帧瞬移', (WidgetTester tester) async {
    await pumpEmptyPanel(tester);

    final Rect before = tester.getRect(find.byType(MessageInput));

    await tester.enterText(find.byType(TextField), '量一下位移');
    await tester.pump();
    await tester.tap(find.byIcon(Icons.arrow_upward));
    await flyIO(tester);

    // 刚发完、过渡还没跑完（推进 60ms，远小于 200ms）：位置应当在两态之间
    await tester.pump(const Duration(milliseconds: 60));
    final Rect mid = tester.getRect(find.byType(MessageInput));

    // 过渡跑完
    await tester.pump(const Duration(milliseconds: 300));
    final Rect after = tester.getRect(find.byType(MessageInput));

    expect(after.top, greaterThan(before.top),
        reason: '常规态应当比空态更贴底（top 更大）');
    expect(mid.top, greaterThan(before.top),
        reason: '过渡已经开始往下走了');
    expect(mid.top, lessThan(after.top),
        reason: '中途必须还没到位——一帧就到位说明没有过渡（这就是"351px 瞬移"）');

    await closePanel(tester);
  });
}
