import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tree_ui_default/io/api_service.dart';
import 'package:tree_ui_default/ui/pages/settings_page.dart';
import 'package:tree_ui_default/ui/services/editor_settings.dart';

/// 「设置 → 编辑器 → 文本高亮颜色」一节（用户 2026-12-06）。
///
/// 背景（用户原话）：「`file_name` 现在设计上是继承全局高亮的颜色设计（默认荧光绿，
/// 支持自定义），改成单独在「设置」「编辑器」加一个配置选项，默认用 #6FB8F1」，
/// 随后泛化：「因为点击工具查看详情后文本变绿不是很好看」——所以这一项管的是
/// **点开工具 / 思考行后那些字的高亮色**（外加工具行里的文件名与「打开 <文件名>」按钮）。
///
/// 这里钉四件事：
/// 1. 编辑器分类里真有这一节，且能看出出厂值是 #6FB8F1；
/// 2. 填一个合法色号 + 应用 ⇒ [EditorSettings.textHighlightColor] 真的变（并落 prefs）；
/// 3. 非法色号 ⇒ 报错且**不生效**；
/// 4. 「恢复默认」回 #6FB8F1。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late HttpServer fakeCore;

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    // 假核心：全部 404，让设置页的 API 调用走兜底分支（与 settings_rail_width_test 同法）
    fakeCore = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    fakeCore.listen((HttpRequest req) async {
      req.response.statusCode = 404;
      req.response.headers.contentType = ContentType.json;
      req.response.write('{"detail":"未知接口"}');
      await req.response.close();
    });
    ApiService.baseUrl = 'http://127.0.0.1:${fakeCore.port}';
    // 单例复位：prefs 已清空，load 回落到出厂值（#6FB8F1）
    await EditorSettings.instance.load();
  });

  tearDown(() async {
    await EditorSettings.instance.resetTextHighlightColor();
    await fakeCore.close(force: true);
  });

  /// 设置页是长列表，且默认停在「外观」：切到编辑器分类并放大视口
  Future<void> openEditorSection(WidgetTester tester) async {
    tester.view.physicalSize = const Size(1200, 5000);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(const MaterialApp(home: SettingsPage()));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('settings-nav-editor')));
    await tester.pumpAndSettle();
  }

  final Finder field = find.byKey(const Key('text-highlight-color-field'));

  testWidgets('编辑器分类里有「文本高亮颜色」一节，出厂 #6FB8F1',
      (WidgetTester tester) async {
    await openEditorSection(tester);

    expect(find.text('文本高亮颜色'), findsOneWidget);
    expect(field, findsOneWidget);
    expect(find.text('当前：#6FB8F1'), findsOneWidget);
    expect(EditorSettings.instance.textHighlightColor, const Color(0xFF6FB8F1));
  });

  testWidgets('填合法色号 + 应用 ⇒ 生效并落盘', (WidgetTester tester) async {
    await openEditorSection(tester);

    await tester.enterText(field, '#E05252');
    await tester.tap(find.byKey(const Key('text-highlight-color-apply')));
    await tester.pumpAndSettle();

    expect(EditorSettings.instance.textHighlightColor, const Color(0xFFE05252));
    expect(find.text('当前：#E05252'), findsOneWidget);

    final SharedPreferences prefs = await SharedPreferences.getInstance();
    expect(prefs.getString('editor_text_highlight_color'), 'E05252');
  });

  testWidgets('非法色号：报错且不生效', (WidgetTester tester) async {
    await openEditorSection(tester);

    await tester.enterText(field, '#GG');
    await tester.pumpAndSettle();

    expect(find.text('格式非法，应为 #RRGGBB'), findsOneWidget);
    expect(EditorSettings.instance.textHighlightColor, const Color(0xFF6FB8F1),
        reason: '非法输入不许把生效色改掉');
  });

  testWidgets('「恢复默认」回到 #6FB8F1', (WidgetTester tester) async {
    await EditorSettings.instance.setTextHighlightHex('E05252');
    await openEditorSection(tester);
    expect(find.text('当前：#E05252'), findsOneWidget);

    await tester.tap(find.byKey(const Key('text-highlight-color-reset')));
    await tester.pumpAndSettle();

    expect(EditorSettings.instance.textHighlightColor, const Color(0xFF6FB8F1));
    expect(find.text('当前：#6FB8F1'), findsOneWidget);
  });
}
