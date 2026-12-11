// 空态版式的**比例**口径（用户 2026-12-11）：
//   ① 图标往下贴（贴着输入区上沿，只留一条按比例的缝）；
//   ② 去掉「你好，欢迎使用」那行问候；
//   ③ 输入框 + 快捷输入整组往上贴；
//   ④ 输入框横向拉长；
//   ⑤ 以上全部按**比例**表达——窗口高矮、中栏宽窄怎么变，这几样关系都不变形。
//
// 这里钉的就是"关系"：把面板放进已知尺寸的盒子里跑真界面（真 socket + 假核心，
// 套路同 message_panel_agent_switch_test），把实测矩形换算成**占视口的比值**再断言。
// 用比值而不是像素：比例一旦被写回固定值（比如又冒出个 212px 留白 / 900px 限宽），
// 这里会红。
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:tree_ui_default/io/api_service.dart';
import 'package:tree_ui_default/io/websocket_service.dart';
import 'package:tree_ui_default/ui/metrics/empty_state_metrics.dart';
import 'package:tree_ui_default/ui/models/agent.dart';
import 'package:tree_ui_default/ui/widgets/message_input.dart';
import 'package:tree_ui_default/ui/widgets/message_panel.dart';
import 'package:tree_ui_default/ui/widgets/welcome_mark.dart';

/// 假核心：会话列表 + 空历史 + WS 升级（空态要的就是"确实加载完且真的没有消息"）。
class _FakeCore {
  _FakeCore._(this._http);

  final HttpServer _http;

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

  Future<void> _handle(HttpRequest request) async {
    final String path = Uri.decodeComponent(request.uri.path);
    if (WebSocketTransformer.isUpgradeRequest(request)) {
      final WebSocket socket = await WebSocketTransformer.upgrade(request);
      socket.listen((dynamic _) {}, onError: (Object _) {}, cancelOnError: true);
      return;
    }
    Map<String, dynamic> payload = <String, dynamic>{'success': true};
    if (path.endsWith('/sessions')) {
      payload = <String, dynamic>{
        'agent_id': path.split('/')[3],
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
        'session_id': 'session_default',
        'messages': <Map<String, dynamic>>[],
        'total': 0,
        'offset': 0,
        'has_more': false,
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
    // flutter_test 默认装了 HttpOverrides（请求被拦成 400）：这里要真打本机假核心
    HttpOverrides.global = null;
    core = await _FakeCore.start();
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

  /// 在给定尺寸的盒子里跑起中栏空态（真 socket 上的两跳请求用 runAsync 放行）。
  Future<void> pumpEmpty(WidgetTester tester, Size size) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: size.width,
            height: size.height,
            child: MessagePanel(
              selectedAgent: Agent(
                id: 'a1',
                name: 'a1',
                type: 'normal',
                lastMessage: '',
              ),
            ),
          ),
        ),
      ),
    );
    for (int i = 0; i < 8; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 25)),
      );
      await tester.pump();
    }
    await tester.pump(const Duration(seconds: 6));
    await tester.pump();
    expect(find.byType(WelcomeMark), findsOneWidget,
        reason: '空态（真没消息）就该显示欢迎标识');
  }

  /// 收尾：把面板里 5s 超时兜底之类的定时器烧掉，再摘掉组件（不留 pending timer）
  Future<void> closePanel(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 6));
  }

  /// 空态各块的实测矩形（一次量齐，供各条断言复用）。
  ({Rect panel, Rect mark, Rect input, Rect chip}) measure(
      WidgetTester tester) {
    return (
      panel: tester.getRect(find.byType(MessagePanel)),
      mark: tester.getRect(find.byType(WelcomeMark)),
      input: tester.getRect(find.byType(MessageInput)),
      chip: tester.getRect(find.text('项目理解')),
    );
  }

  /// 四种窗口：宽大 / 常态 / 矮 / 极小（后者验证"不变形"到极限也不重叠）。
  const List<Size> viewports = <Size>[
    Size(1600, 1200),
    Size(940, 1000),
    Size(760, 640),
    Size(560, 420),
  ];

  testWidgets('① 图标往下贴：与输入区上沿的缝 = 视口的固定比例（各尺寸一致）',
      (WidgetTester tester) async {
    for (final Size size in viewports) {
      await pumpEmpty(tester, size);
      final ({Rect panel, Rect mark, Rect input, Rect chip}) rect =
          measure(tester);
      final double gap = (rect.input.top - rect.mark.bottom) / rect.panel.height;

      expect(gap, closeTo(EmptyStateMetrics.markGapFraction, 0.002),
          reason: '$size：图标与输入框之间那条缝要按视口比例，实测 $gap');
      expect(rect.mark.bottom, lessThan(rect.input.top),
          reason: '$size：图标不许压到输入框上');
      await closePanel(tester);
    }
  });

  testWidgets('② 不再有「你好，欢迎使用」', (WidgetTester tester) async {
    await pumpEmpty(tester, const Size(940, 1000));

    expect(find.text('你好，欢迎使用'), findsNothing);
    expect(find.textContaining('欢迎使用'), findsNothing);
    expect(find.text(WelcomeMark.wordmark), findsOneWidget);
    await closePanel(tester);
  });

  testWidgets('③ 输入组往上贴：底部留白 = 视口的固定比例（各尺寸一致）',
      (WidgetTester tester) async {
    // 实测留白 = 面板给的抬升（视口比例）+ 输入区自身那点内边距（固定 ≈10px，
    // 见 message_input.dart 的 `EdgeInsets.fromLTRB(12, 8, 12, 12)`）。断言盯
    // **主体是比例**：阈值里那 14px 只容得下这点固定内边距，若有人把抬升写回
    // 212px 这类固定值，任意尺寸下都会超出去。
    for (final Size size in viewports) {
      await pumpEmpty(tester, size);
      final ({Rect panel, Rect mark, Rect input, Rect chip}) rect =
          measure(tester);
      final double below =
          (rect.panel.bottom - rect.chip.bottom) / rect.panel.height;
      final double excessPx = below * rect.panel.height -
          EmptyStateMetrics.composerRiseFraction * rect.panel.height;

      expect(excessPx, greaterThanOrEqualTo(-0.5), reason: '$size：抬升不够');
      expect(excessPx, lessThanOrEqualTo(14),
          reason: '$size：留白超出「比例 + 输入区内边距」的范围（实测多出 $excessPx px）');
      await closePanel(tester);
    }
  });

  testWidgets('④ 输入框横向拉长：宽度 = 中栏宽度的固定比例（不再有像素上限）',
      (WidgetTester tester) async {
    for (final Size size in viewports) {
      await pumpEmpty(tester, size);
      final ({Rect panel, Rect mark, Rect input, Rect chip}) rect =
          measure(tester);
      final double ratio = rect.input.width / rect.panel.width;

      expect(ratio, closeTo(EmptyStateMetrics.composerWidthFraction, 0.005),
          reason: '$size：输入框宽度占比该是 ${EmptyStateMetrics.composerWidthFraction}，'
              '实测 $ratio（若有像素上限，宽屏上这个比值会掉下来）');
      await closePanel(tester);
    }
  });

  testWidgets('⑤ 极矮窗口不溢出：图标等比缩小，不压输入框、不报 overflow',
      (WidgetTester tester) async {
    await pumpEmpty(tester, const Size(560, 420));

    final ({Rect panel, Rect mark, Rect input, Rect chip}) rect = measure(tester);
    expect(tester.takeException(), isNull);
    expect(rect.mark.bottom, lessThan(rect.input.top));
    expect(rect.mark.top, greaterThanOrEqualTo(rect.panel.top),
        reason: '缩下来的图标仍要完整落在面板里');
    await closePanel(tester);
  });

  testWidgets('⑥ 图标随缩放一起等比：放大倍数进尺寸，不是只改绘制',
      (WidgetTester tester) async {
    await pumpEmpty(tester, const Size(940, 1000));
    final double scaled =
        tester.getSize(find.byType(WelcomeMark)).height / EmptyStateMetrics.markScale;
    await closePanel(tester);

    // 用原尺寸（scale = 1）单独量一次作为基准：等高说明放大真的进了布局
    await tester.pumpWidget(const MaterialApp(
      home: Scaffold(body: Center(child: WelcomeMark())),
    ));
    await tester.pump();
    expect(scaled, closeTo(tester.getSize(find.byType(WelcomeMark)).height, 1.0),
        reason: 'Transform.scale 只改绘制，会量不出这个高度差');
  });
}
