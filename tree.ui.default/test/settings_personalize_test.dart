import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tree_ui_default/io/api_service.dart';
import 'package:tree_ui_default/io/autostart_service.dart';
import 'package:tree_ui_default/io/ui_state.dart';
import 'package:tree_ui_default/ui/pages/settings_page.dart';
import 'package:tree_ui_default/ui/personalization_service.dart';

/// 设置页「个性化」分类（用户 2026-12-13：「设置页增加「个性化」tab，
/// 首批包含五个开关」）。
///
/// 断言：
/// 1. 目录里多出一个「个性化」分类（排在最后，不动既有分类的位置）；
/// 2. 它里面五个开关都在，且默认全开；
/// 3. 比值输入框键入 0.72 回车后落盘、非法值回填不落盘；
/// 4. 切走再切回不丢（分类内容 IndexedStack 常挂）。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late HttpServer fakeCore;

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    fakeCore = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    fakeCore.listen((HttpRequest req) async {
      req.response.statusCode = 404;
      req.response.headers.contentType = ContentType.json;
      req.response.write('{"detail":"未知接口"}');
      await req.response.close();
    });
    ApiService.baseUrl = 'http://127.0.0.1:${fakeCore.port}';
    // 出厂值（单例跨用例存活）
    final PersonalizationSettings prefs = PersonalizationSettings.instance;
    await prefs.setFileWiden(true);
    await prefs.setCenterWiden(true);
    await prefs.setCollapseLeftWhenIdle(true);
    await prefs.setCollapseRightOnStart(true);
    await prefs.setFileWidenRatio(
      PersonalizationSettings.defaultFileWidenRatio,
    );
    await prefs.setCenterWidenRatio(
      PersonalizationSettings.defaultCenterWidenRatio,
    );
  });

  tearDown(() async {
    await fakeCore.close(force: true);
  });

  void useTallViewport(WidgetTester tester) {
    tester.view.physicalSize = const Size(1200, 5000);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
  }

  int contentIndex(WidgetTester tester) {
    final IndexedStack stack = tester.widget<IndexedStack>(
      find.byKey(const Key('settings-category-content')),
    );
    return stack.index ?? 0;
  }

  /// 进「个性化」分类（分类表末尾，id = personalize ⇒ 索引 7）
  Future<void> openPersonalize(WidgetTester tester) async {
    await tester.tap(find.byKey(const Key('settings-nav-personalize')));
    await tester.pumpAndSettle();
  }

  testWidgets('目录里有「个性化」分类且在最后（既有分类位置不动）', (
    WidgetTester tester,
  ) async {
    useTallViewport(tester);
    await tester.pumpWidget(const MaterialApp(home: SettingsPage()));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('settings-nav-personalize')), findsOneWidget);
    expect(find.text('个性化'), findsOneWidget);
    // 既有分类仍按原序：外观 0 / 编辑器 1 / 模型 2 / 运行与链路 3 / 插件 4 /
    // 窗口与托盘 5 / 关于 6 / Agent 7 → 个性化插在末尾（8）
    await tester.tap(find.byKey(const Key('settings-nav-appearance')));
    await tester.pumpAndSettle();
    expect(contentIndex(tester), 0);

    await openPersonalize(tester);
    expect(contentIndex(tester), 8, reason: '新分类一律往后加（不挤动既有索引）');
  });

  testWidgets('五个开关都在，且默认全开', (WidgetTester tester) async {
    useTallViewport(tester);
    await tester.pumpWidget(const MaterialApp(home: SettingsPage()));
    await tester.pumpAndSettle();
    await openPersonalize(tester);

    expect(find.text('布局自动化'), findsOneWidget);
    expect(find.text('启动'), findsOneWidget);

    for (final Key key in <Key>[
      Key('personalize-file-widen-switch'),
      Key('personalize-center-widen-switch'),
      Key('personalize-collapse-left-switch'),
      Key('personalize-collapse-right-start-switch'),
    ]) {
      expect(find.byKey(key), findsOneWidget, reason: '$key 应在「个性化」里');
      expect(
        tester.widget<SwitchListTile>(find.byKey(key)).value,
        isTrue,
        reason: '$key 出厂即开（用户 2026-12-13 拍板）',
      );
    }
    // 开机自启动那颗开关的真源是注册表：结构在，值不在这里断言（见下一条用例）
    expect(
      find.byKey(const Key('personalize-autostart-switch')),
      findsOneWidget,
    );
  });

  testWidgets('开机自启动：非发行版布局下如实说不可用（不假装已开启）', (
    WidgetTester tester,
  ) async {
    // 注入缝：引导壳找不到 + 注册表里没有这一条（**不碰真注册表**）
    final AutostartService autostart = AutostartService.instance;
    final String? Function() savedLauncher = autostart.launcherResolver;
    final Future<ProcessResult> Function(List<String>) savedRunner =
        autostart.regRunner;
    addTearDown(() {
      autostart.launcherResolver = savedLauncher;
      autostart.regRunner = savedRunner;
    });
    autostart.launcherResolver = () => null;
    autostart.regRunner = (List<String> args) async =>
        ProcessResult(0, 1, '', '错误: 系统找不到指定的注册表项或值。');

    useTallViewport(tester);
    await tester.pumpWidget(const MaterialApp(home: SettingsPage()));
    await tester.pumpAndSettle();
    await openPersonalize(tester);

    expect(
      find.textContaining('未找到同目录的引导壳'),
      findsOneWidget,
      reason: '缺引导壳时必须如实说明，不能显示"已开启"',
    );
  });

  testWidgets('开机自启动：发行版布局下开关反映注册表真实状态并落到 reg add', (
    WidgetTester tester,
  ) async {
    // 假注册表：记下收到的每条命令，按 add / delete / query 回不同结果
    final AutostartService autostart = AutostartService.instance;
    bool registered = false;
    final List<List<String>> log = <List<String>>[];
    final String? Function() savedLauncher = autostart.launcherResolver;
    final Future<ProcessResult> Function(List<String>) savedRunner =
        autostart.regRunner;
    addTearDown(() {
      autostart.launcherResolver = savedLauncher;
      autostart.regRunner = savedRunner;
    });
    autostart.launcherResolver = () => r'C:\Apps\Tree\Tree.exe';
    autostart.regRunner = (List<String> args) async {
      log.add(args);
      if (args.first == 'query') {
        return registered
            ? ProcessResult(0, 0, '    Tree    REG_SZ    "C:\\Apps\\Tree\\Tree.exe"', '')
            : ProcessResult(0, 1, '', '错误: 系统找不到指定的注册表项或值。');
      }
      if (args.first == 'add') {
        registered = true;
        return ProcessResult(0, 0, '操作成功完成。', '');
      }
      if (args.first == 'delete') {
        registered = false;
        return ProcessResult(0, 0, '操作成功完成。', '');
      }
      return ProcessResult(0, 1, '', '未知参数');
    };

    useTallViewport(tester);
    await tester.pumpWidget(const MaterialApp(home: SettingsPage()));
    await tester.pumpAndSettle();
    await openPersonalize(tester);

    // 初始：注册表里没有 ⇒ 开关为关（**不信偏好里的出厂 true**）
    final Finder toggle = find.byKey(const Key('personalize-autostart-switch'));
    expect(tester.widget<SwitchListTile>(toggle).value, isFalse);
    expect(find.textContaining('开机不会自动启动'), findsOneWidget);

    await tester.tap(toggle);
    await tester.pumpAndSettle();

    final List<String> add = log.firstWhere(
      (List<String> a) => a.first == 'add',
      orElse: () => <String>[],
    );
    expect(add, isNotEmpty, reason: '点开关必须真的写注册表');
    expect(add, contains(AutostartService.runKey));
    expect(add, contains(AutostartService.valueName));
    expect(
      add.any((String a) => a.contains(r'"C:\Apps\Tree\Tree.exe"')),
      isTrue,
      reason: '值要带引号（安装目录可能含空格）',
    );
    expect(tester.widget<SwitchListTile>(toggle).value, isTrue);
    expect(PersonalizationSettings.instance.autostart, isTrue);
  });

  testWidgets('切换开关立即落盘', (WidgetTester tester) async {
    useTallViewport(tester);
    await tester.pumpWidget(const MaterialApp(home: SettingsPage()));
    await tester.pumpAndSettle();
    await openPersonalize(tester);

    await tester.tap(find.byKey(const Key('personalize-file-widen-switch')));
    await tester.pumpAndSettle();
    expect(PersonalizationSettings.instance.fileWiden, isFalse);
    final SharedPreferences raw = await SharedPreferences.getInstance();
    expect(raw.getBool(PersonalizationSettings.keyFileWiden), isFalse);

    await tester.tap(find.byKey(const Key('personalize-center-widen-switch')));
    await tester.pumpAndSettle();
    expect(PersonalizationSettings.instance.centerWiden, isFalse);

    await tester.tap(
      find.byKey(const Key('personalize-collapse-right-start-switch')),
    );
    await tester.pumpAndSettle();
    expect(PersonalizationSettings.instance.collapseRightOnStart, isFalse);
  });

  testWidgets('比值输入框：键入 0.72 回车后落盘并回填两位小数', (
    WidgetTester tester,
  ) async {
    useTallViewport(tester);
    await tester.pumpWidget(const MaterialApp(home: SettingsPage()));
    await tester.pumpAndSettle();
    await openPersonalize(tester);

    final Finder field = find.byKey(
      const Key('personalize-file-widen-ratio-input'),
    );
    expect(field, findsOneWidget);
    await tester.enterText(field, '0.72');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();

    expect(PersonalizationSettings.instance.fileWidenRatio, 0.72);
    final SharedPreferences raw = await SharedPreferences.getInstance();
    expect(raw.getDouble(PersonalizationSettings.keyFileWidenRatio), 0.72);
    expect(find.text('0.72'), findsOneWidget, reason: '提交后回填归一值');
    expect(find.text('= 窗口宽度的 72%'), findsOneWidget);
  });

  testWidgets('比值输入框：越界键入夹回（0.99 → 0.90），非法输入不落盘', (
    WidgetTester tester,
  ) async {
    useTallViewport(tester);
    await tester.pumpWidget(const MaterialApp(home: SettingsPage()));
    await tester.pumpAndSettle();
    await openPersonalize(tester);

    final Finder field = find.byKey(
      const Key('personalize-center-widen-ratio-input'),
    );
    await tester.enterText(field, '0.99');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(PersonalizationSettings.instance.centerWidenRatio, 0.90);
    expect(find.text('0.90'), findsOneWidget);

    // 非法输入：回填当前生效值，值不变、盘上也不变
    await tester.enterText(field, 'abc');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(PersonalizationSettings.instance.centerWidenRatio, 0.90);
    final SharedPreferences raw = await SharedPreferences.getInstance();
    expect(raw.getDouble(PersonalizationSettings.keyCenterWidenRatio), 0.90);
    expect(find.text('0.90'), findsOneWidget, reason: '非法输入回填合法值');
  });

  testWidgets('切走再切回：个性化分类的开关状态还在（内容不重建）', (
    WidgetTester tester,
  ) async {
    useTallViewport(tester);
    await tester.pumpWidget(const MaterialApp(home: SettingsPage()));
    await tester.pumpAndSettle();
    await openPersonalize(tester);

    await tester.tap(find.byKey(const Key('settings-nav-appearance')));
    await tester.pumpAndSettle();
    await openPersonalize(tester);

    expect(contentIndex(tester), 8);
    expect(
      tester
          .widget<SwitchListTile>(
            find.byKey(const Key('personalize-file-widen-switch')),
          )
          .value,
      isTrue,
    );
  });

  test('「启动默认折叠右栏」的判据：热重启有快照时不覆盖用户折叠态', () {
    // UiStateRegistry.adopt 成功后 hasPending 为真 —— 主页面据此跳过默认折叠
    // （见 MainPage._applyStartupPersonalization）。这里只钉注册表这半边的语义。
    final UiStateRegistry registry = UiStateRegistry.instance;
    registry.reset();
    expect(registry.hasPending, isFalse);
    expect(
      registry.adopt(<String, dynamic>{
        'schema': UiStateRegistry.schema,
        'right_panel': <String, dynamic>{'collapsed': false},
      }),
      isTrue,
    );
    expect(registry.hasPending, isTrue);
    registry.reset();
  });
}
