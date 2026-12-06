import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tree_ui_default/io/api_service.dart';
import 'package:tree_ui_default/ui/pages/settings_page.dart';
import 'package:tree_ui_default/ui/run_window_service.dart';

/// 设置页「外观 → 工具组展开窗口」一节（用户 2026-12-06：「固定高度，高度可在设置页
/// 外观中配置」）。
///
/// 断言三件事：
/// 1. 外观分组里有一根 `run-window-height-slider`，读数是 `Npx`；
/// 2. 拖它只改 [RunWindowService.height]，并落进 `ui_run_window_height`（重启后还在）；
/// 3. 出厂 400px、区间 200~800，区间外的存量值读回来一律夹回（绝不抛）。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late HttpServer fakeCore;

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    // 假核心：全部 404，让设置页的 API 调用走兜底分支
    fakeCore = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    fakeCore.listen((HttpRequest req) async {
      req.response.statusCode = 404;
      req.response.headers.contentType = ContentType.json;
      req.response.write('{"detail":"未知接口"}');
      await req.response.close();
    });
    ApiService.baseUrl = 'http://127.0.0.1:${fakeCore.port}';
    await RunWindowService.instance.load();
  });

  tearDown(() async {
    RunWindowService.instance.setHeight(RunWindowService.defaultHeight);
    await fakeCore.close(force: true);
  });

  void useTallViewport(WidgetTester tester) {
    tester.view.physicalSize = const Size(1200, 5000);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
  }

  final Finder slider = find.byKey(const Key('run-window-height-slider'));

  testWidgets('外观里有「工具组展开窗口」一节，出厂 400px', (WidgetTester tester) async {
    useTallViewport(tester);
    await tester.pumpWidget(const MaterialApp(home: SettingsPage()));
    await tester.pumpAndSettle();

    expect(find.text('工具组展开窗口'), findsOneWidget);
    expect(slider, findsOneWidget);
    expect(find.text('400px'), findsOneWidget);
  });

  testWidgets('拖滑杆：改窗口高度并落盘', (WidgetTester tester) async {
    useTallViewport(tester);
    await tester.pumpWidget(const MaterialApp(home: SettingsPage()));
    await tester.pumpAndSettle();

    await tester.drag(slider, const Offset(-500, 0));
    await tester.pumpAndSettle();

    expect(RunWindowService.instance.height, RunWindowService.minHeight,
        reason: '拖到最左 = 最矮一档 200px');
    expect(find.text('200px'), findsOneWidget);
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    expect(prefs.getDouble(RunWindowService.key), RunWindowService.minHeight,
        reason: '设置要落盘（重启后还在）');
  });

  test('区间外的存量值读回来夹到区间内（不抛）', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{
      RunWindowService.key: 9999.0,
    });
    await RunWindowService.instance.load();
    expect(RunWindowService.instance.height, RunWindowService.maxHeight);

    SharedPreferences.setMockInitialValues(<String, Object>{
      RunWindowService.key: 10.0,
    });
    await RunWindowService.instance.load();
    expect(RunWindowService.instance.height, RunWindowService.minHeight);
  });
}
