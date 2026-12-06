import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tree_ui_default/io/api_service.dart';
import 'package:tree_ui_default/ui/pages/settings_page.dart';
import 'package:tree_ui_default/ui/services/editor_settings.dart';

/// 「设置 → 编辑器」里的两个高亮色（用户 2026-12-06 分两轮定稿）。
///
/// 背景（原话）：「`file_name` 现在设计上是继承全局高亮的颜色设计（默认荧光绿，支持
/// 自定义），改成单独在「设置」「编辑器」加一个配置选项，默认用 #6FB8F1」→「泛化为
/// 「文本高亮颜色」，因为我发现点击工具查看详情后文本变绿不是很好看」→ **再拆一类**：
/// 「「文件名高亮」#6FB8F1 / 「文本高亮」白色」。
///
/// 所以这里钉两组、共 8 条：
/// - 两个分类各有一张卡片，出厂值分别是 **白**（文本高亮）与 **#6FB8F1**（文件名高亮）；
/// - 填合法色号 + 应用 ⇒ 对应那一项真变并落 prefs（另一项**不动**）；
/// - 非法色号 ⇒ 报错且不生效；「恢复默认」各自回到出厂值。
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
    // 单例复位：prefs 已清空，load 回落到两个出厂值
    await EditorSettings.instance.load();
  });

  tearDown(() async {
    await EditorSettings.instance.resetTextHighlightColor();
    await EditorSettings.instance.resetFileNameColor();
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

  final Finder textField = find.byKey(const Key('text-highlight-field'));
  final Finder nameField = find.byKey(const Key('file-name-field'));

  testWidgets('「文本高亮」出厂白、「文件名高亮」出厂 #6FB8F1（两张卡片各一项）',
      (WidgetTester tester) async {
    await openEditorSection(tester);

    expect(find.text('文本高亮'), findsOneWidget);
    expect(find.text('文件名高亮'), findsOneWidget);
    expect(textField, findsOneWidget);
    expect(nameField, findsOneWidget);

    expect(find.text('当前：#FFFFFF'), findsOneWidget);
    expect(find.text('当前：#6FB8F1'), findsOneWidget);
    expect(EditorSettings.instance.textHighlightColor, const Color(0xFFFFFFFF));
    expect(EditorSettings.instance.fileNameColor, const Color(0xFF6FB8F1));
  });

  testWidgets('改「文本高亮」只动文本那一项（文件名高亮不跟着变）',
      (WidgetTester tester) async {
    await openEditorSection(tester);

    await tester.enterText(textField, '#E05252');
    await tester.tap(find.byKey(const Key('text-highlight-apply')));
    await tester.pumpAndSettle();

    expect(EditorSettings.instance.textHighlightColor, const Color(0xFFE05252));
    expect(EditorSettings.instance.fileNameColor, const Color(0xFF6FB8F1));
    expect(find.text('当前：#E05252'), findsOneWidget);
    expect(find.text('当前：#6FB8F1'), findsOneWidget);

    final SharedPreferences prefs = await SharedPreferences.getInstance();
    expect(prefs.getString('editor_text_highlight_color'), 'E05252');
    expect(prefs.getString('editor_file_name_color'), isNull,
        reason: '没动的那一项不该被写盘');
  });

  testWidgets('改「文件名高亮」只动文件名那一项', (WidgetTester tester) async {
    await openEditorSection(tester);

    await tester.enterText(nameField, '#73C991');
    await tester.tap(find.byKey(const Key('file-name-apply')));
    await tester.pumpAndSettle();

    expect(EditorSettings.instance.fileNameColor, const Color(0xFF73C991));
    expect(EditorSettings.instance.textHighlightColor, const Color(0xFFFFFFFF));
    expect(find.text('当前：#73C991'), findsOneWidget);

    final SharedPreferences prefs = await SharedPreferences.getInstance();
    expect(prefs.getString('editor_file_name_color'), '73C991');
  });

  testWidgets('非法色号：报错且两项都不变', (WidgetTester tester) async {
    await openEditorSection(tester);

    await tester.enterText(textField, '#GG');
    await tester.pumpAndSettle();
    expect(find.text('格式非法，应为 #RRGGBB'), findsOneWidget);
    expect(EditorSettings.instance.textHighlightColor, const Color(0xFFFFFFFF),
        reason: '非法输入不许把生效色改掉');

    await tester.enterText(nameField, '#ZZ');
    await tester.pumpAndSettle();
    expect(EditorSettings.instance.fileNameColor, const Color(0xFF6FB8F1));
  });

  testWidgets('「恢复默认」各自回到出厂值（白 / #6FB8F1）',
      (WidgetTester tester) async {
    await EditorSettings.instance.setTextHighlightHex('E05252');
    await EditorSettings.instance.setFileNameHex('E05252');
    await openEditorSection(tester);
    expect(find.text('当前：#E05252'), findsNWidgets(2));

    await tester.tap(find.byKey(const Key('text-highlight-reset')));
    await tester.pumpAndSettle();
    expect(EditorSettings.instance.textHighlightColor, const Color(0xFFFFFFFF));
    expect(EditorSettings.instance.fileNameColor, const Color(0xFFE05252));

    await tester.tap(find.byKey(const Key('file-name-reset')));
    await tester.pumpAndSettle();
    expect(EditorSettings.instance.fileNameColor, const Color(0xFF6FB8F1));
    expect(find.text('当前：#FFFFFF'), findsOneWidget);
    expect(find.text('当前：#6FB8F1'), findsOneWidget);
  });
}
