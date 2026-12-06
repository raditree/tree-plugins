import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tree_ui_default/io/api_service.dart';
import 'package:tree_ui_default/ui/pages/settings_page.dart';
import 'package:tree_ui_default/ui/rail_style_service.dart';

/// 设置页「时间线连接线」一节的 UI 行为（用户 2026-12-06：「分级线太粗了，
/// 两个改成分开设置」）。
///
/// 断言三件事：
/// 1. 一节里有两个滑杆（连接轨 / 分级线各一个），不是一个；
/// 2. 拖连接轨只改 [RailStyleService.spineWidth]，分级线那档**不动**（反之亦然）；
/// 3. 两行读数各自跟着自己的值走——用户能看出"这是两个设置"。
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
    // 单例复位：prefs 已清空，load 会回落到两个出厂值
    await RailStyleService.instance.load();
  });

  tearDown(() async {
    RailStyleService.instance
      ..setSpineWidth(RailStyleService.defaultSpineWidth)
      ..setIndentWidth(RailStyleService.defaultIndentWidth);
    await fakeCore.close(force: true);
  });

  /// 设置页是长 ListView，「时间线连接线」靠后，默认视口找不到控件
  void useTallViewport(WidgetTester tester) {
    tester.view.physicalSize = const Size(1200, 5000);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
  }

  final Finder spineSlider = find.byKey(const Key('rail-spine-width-slider'));
  final Finder indentSlider = find.byKey(const Key('rail-indent-width-slider'));

  testWidgets('「时间线连接线」一节里有两个滑杆（连接轨 / 分级线各一）',
      (WidgetTester tester) async {
    useTallViewport(tester);
    await tester.pumpWidget(const MaterialApp(home: SettingsPage()));
    await tester.pumpAndSettle();

    expect(find.text('时间线连接线'), findsOneWidget);
    expect(spineSlider, findsOneWidget, reason: '连接轨的滑杆');
    expect(indentSlider, findsOneWidget, reason: '分级线的滑杆（不是与连接轨共用）');
    expect(find.text('连接轨'), findsOneWidget);
    expect(find.text('分级线'), findsOneWidget);
    // 出厂读数：连接轨 1.5px、分级线 1px
    expect(find.text('1.5px'), findsOneWidget);
    expect(find.text('1px'), findsOneWidget);
  });

  testWidgets('拖连接轨只改连接轨，分级线那档不动', (WidgetTester tester) async {
    useTallViewport(tester);
    await tester.pumpWidget(const MaterialApp(home: SettingsPage()));
    await tester.pumpAndSettle();

    final double beforeIndent = RailStyleService.instance.indentWidth;

    await tester.drag(spineSlider, const Offset(500, 0));
    await tester.pumpAndSettle();

    expect(RailStyleService.instance.spineWidth, RailStyleService.maxWidth,
        reason: '拖到最右 = 最粗一档');
    expect(RailStyleService.instance.indentWidth, beforeIndent,
        reason: '分级线不在这一档里，不能被带着变粗');
    expect(find.text('3px'), findsOneWidget, reason: '读数跟着连接轨走');
    expect(find.text('1px'), findsOneWidget, reason: '分级线读数没变');
  });

  testWidgets('拖分级线只改分级线，连接轨那档不动', (WidgetTester tester) async {
    useTallViewport(tester);
    await tester.pumpWidget(const MaterialApp(home: SettingsPage()));
    await tester.pumpAndSettle();

    final double beforeSpine = RailStyleService.instance.spineWidth;

    await tester.drag(indentSlider, const Offset(500, 0));
    await tester.pumpAndSettle();

    expect(RailStyleService.instance.indentWidth, RailStyleService.maxWidth);
    expect(RailStyleService.instance.spineWidth, beforeSpine,
        reason: '连接轨不在这一档里');
    expect(find.text('1.5px'), findsOneWidget, reason: '连接轨读数没变');
  });
}
