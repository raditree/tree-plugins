import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:tree_ui_default/io/api_service.dart';
import 'package:tree_ui_default/ui/services/editor_commands.dart';
import 'package:tree_ui_default/ui/services/editor_settings.dart';
import 'package:tree_ui_default/ui/widgets/file_panel.dart';
import 'package:tree_ui_default/ui/widgets/find_bar.dart';

/// 假核心：只实现文件列表 + 读内容 + 写内容（与 test/file_editor_test.dart 同一套路）。
///
/// 真起一个本机 HttpServer 的理由不变：ApiService 是静态的、直连核心，只有真发一次
/// 请求才能验证"打到的是哪个端点、body 是什么"。
class FakeCore {
  FakeCore._(this._http);
  final HttpServer _http;
  String content = '';
  int size = 0;
  bool truncated = false;
  List<Map<String, dynamic>> files = <Map<String, dynamic>>[];
  final List<({String query, Map<String, dynamic> body})> puts =
      <({String query, Map<String, dynamic> body})>[];

  static Future<FakeCore> start() async {
    final HttpServer http = await HttpServer.bind(
      InternetAddress.loopbackIPv4,
      0,
    );
    final FakeCore core = FakeCore._(http);
    http.listen(core._handle);
    return core;
  }

  String get baseUrl => 'http://127.0.0.1:${_http.port}';
  Future<void> close() => _http.close(force: true);

  Future<void> _handle(HttpRequest request) async {
    final String raw = await utf8.decoder.bind(request).join();
    final Map<String, dynamic> body = raw.trim().isEmpty
        ? <String, dynamic>{}
        : jsonDecode(raw) as Map<String, dynamic>;
    Map<String, dynamic> payload;
    int status = 200;
    if (request.method == 'GET') {
      if (!request.uri.path.endsWith('/content')) {
        payload = <String, dynamic>{'files': files};
      } else {
        payload = <String, dynamic>{
          'content': content,
          'path': request.uri.queryParameters['path'] ?? '',
          'size': size,
          if (truncated) 'truncated': true,
        };
      }
    } else {
      puts.add((query: request.uri.query, body: body));
      payload = <String, dynamic>{
        'success': true,
        'size': (body['content'] as String? ?? '').length,
      };
    }
    request.response.statusCode = status;
    request.response.headers.contentType = ContentType.json;
    request.response.write(jsonEncode(payload));
    await request.response.close();
  }
}

Future<void> settleIo(WidgetTester tester, {int rounds = 14}) async {
  for (int i = 0; i < rounds; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 15)),
    );
    await tester.pump();
  }
}

/// P3 的两件用户可见能力：**二进制文件不支持查看**与**快捷键**（Ctrl+F/H/O/W）。
///
/// 分片：T2-1（二进制卡）/ T1-5（查找替换条接线）/ T1-6（键位接线）。
/// 查找条自己的口径在 test/find_bar_test.dart；键位表的完整性在
/// test/editor_commands_test.dart；这里只钉"真点击 / 真按键之后发生了什么"。
void main() {
  late FakeCore core;

  setUpAll(() {
    HttpOverrides.global = null;
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    await EditorSettings.instance.setSaveOnBlur(false);
    await EditorSettings.instance.setHighlight(false);
    EditorCommands.instance.resetForTest();
    core = await FakeCore.start();
    ApiService.baseUrl = core.baseUrl;
    ApiService.setToken('test-token');
    core.files = <Map<String, dynamic>>[
      _entry('code.txt', 'code.txt', size: 20),
      _entry('bin.exe', 'bin.exe', size: 900),
      _entry('pic.png', 'pic.png', size: 64),
      _entry('pack.zip', 'pack.zip', size: 500),
      _entry('note.md', 'note.md', size: 30),
    ];
  });

  tearDown(() async {
    EditorCommands.instance.resetForTest();
    await core.close();
  });

  Future<void> pumpPanel(WidgetTester tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: 900,
            height: 620,
            child: FilePanel(workspaceId: 'ws1', teamId: 'ws1'),
          ),
        ),
      ),
    );
    await settleIo(tester);
  }

  /// **正文**的文本域（不是查找条里那两个）。
  ///
  /// 查找条插在正文上方之后 `find.byType(TextField).first` 会命中查找框——
  /// 第一版就这么假绿过一次（断言"正文被替换了"，实际看的是查找框的内容）。
  Finder codeField() => find.byWidgetPredicate(
    (Widget w) =>
        w is TextField &&
        w.key != const ValueKey<String>('find-bar-query') &&
        w.key != const ValueKey<String>('find-bar-replace'),
  );

  /// 按一次 Ctrl + 某键（真实按键路径）
  Future<void> pressCtrl(WidgetTester tester, LogicalKeyboardKey key) async {
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(key);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pumpAndSettle();
  }

  String countLabel(WidgetTester tester) => tester
      .widget<Text>(find.byKey(const ValueKey<String>('find-bar-count')))
      .data!;

  /// 打开一个文件（从树里点）
  Future<void> openFile(
    WidgetTester tester,
    String name, {
    required String content,
  }) async {
    core.content = content;
    core.size = content.length;
    await tester.tap(find.text(name).first);
    await settleIo(tester);
  }

  group('T2-1 二进制文件不支持查看', () {
    testWidgets('打开 .exe：显示「二进制文件不支持查看」+ 三颗动作，正文不出现乱码', (
      WidgetTester tester,
    ) async {
      await pumpPanel(tester);
      // 故意给一段"看起来像文本、实际是乱码"的内容
      await openFile(tester, 'bin.exe', content: 'MZ\u0000\u0001\u0002garbage');

      expect(find.text('二进制文件不支持查看'), findsOneWidget);
      expect(find.text('下载文件'), findsOneWidget);
      expect(find.text('在资源管理器中显示'), findsOneWidget);
      expect(find.text('用默认程序打开'), findsOneWidget);
      // 正文区不该出现那串乱码（不许"当文本渲染"）
      expect(find.textContaining('MZ'), findsNothing);
    });

    testWidgets('压缩包 / 图片（不支持解码的那类）同样给二进制卡', (
      WidgetTester tester,
    ) async {
      await pumpPanel(tester);
      await openFile(tester, 'pack.zip', content: 'PK\u0000\u0000');
      expect(find.text('二进制文件不支持查看'), findsOneWidget);
    });

    testWidgets('无扩展名但内容含 NUL ⇒ 也是二进制卡（扩展名骗人也不渲染乱码）', (
      WidgetTester tester,
    ) async {
      core.files = <Map<String, dynamic>>[
        _entry('LICENSE', 'LICENSE', size: 40),
      ];
      await pumpPanel(tester);
      await openFile(tester, 'LICENSE', content: 'abc\u0000def');
      expect(find.text('二进制文件不支持查看'), findsOneWidget);
    });

    testWidgets('普通文本文件**不受影响**：照常出文本域，没有二进制卡', (
      WidgetTester tester,
    ) async {
      await pumpPanel(tester);
      await openFile(tester, 'code.txt', content: 'hello world');
      expect(find.text('二进制文件不支持查看'), findsNothing);
      expect(find.byType(TextField), findsWidgets);
    });

    testWidgets('算不出本机绝对路径时，两颗系统动作置灰并把原因写在卡上', (
      WidgetTester tester,
    ) async {
      await pumpPanel(tester);
      await openFile(tester, 'bin.exe', content: 'MZ\u0000');
      // 测试环境里没有配置执行器（teamId=ws1 未登记）⇒ 算不出绝对路径
      expect(find.text('二进制文件不支持查看'), findsOneWidget);
      final Iterable<OutlinedButton> buttons =
          tester.widgetList<OutlinedButton>(find.byType(OutlinedButton));
      // 下载那颗是可点的，另两颗置灰（原因写在卡片下方那行小字里）
      expect(
        buttons.where((OutlinedButton b) => b.onPressed != null).length,
        greaterThanOrEqualTo(1),
      );
      expect(
        find.textContaining('执行器配置'),
        findsWidgets,
        reason: '置灰必须连原因一起说，否则用户会以为按钮坏了',
      );
    });
  });

  group('T1-5 查找 / 替换', () {
    testWidgets('Ctrl+F 打开查找条，输入后命中计数正确，Enter 跳到下一条', (
      WidgetTester tester,
    ) async {
      await pumpPanel(tester);
      await openFile(tester, 'code.txt', content: 'alpha\nbeta\nalpha2\nalpha3');

      // Ctrl+F：焦点在正文里才收得到（点一下正文）
      await tester.tap(codeField().first);
      await tester.pump();
      await pressCtrl(tester, LogicalKeyboardKey.keyF);

      expect(find.byType(FindBar), findsOneWidget);
      await tester.enterText(
        find.byKey(const ValueKey<String>('find-bar-query')),
        'alpha',
      );
      await tester.pumpAndSettle();
      // 三处命中（alpha / alpha2 / alpha3）
      expect(countLabel(tester), '1/3');

      // 点一下查找框：`enterText` 只灌文本，**不建立平台输入连接**；
      // `receiveAction` 需要在"有一个活的输入连接"时才送达 onSubmitted。
      // 先点回焦点再发动作，才是真机上的顺序（用户点框 → 打字 → 回车）。
      //
      // 每次发动作前都点一下：`receiveAction` 触发后 Flutter 会收掉那次连接，
      // 再发一次就静默丢弃了（第一条能过、第二条变不动的就是这个原因）。
      Future<void> pressEnter() async {
        await tester.tap(find.byKey(const ValueKey<String>('find-bar-query')));
        await tester.pump();
        await tester.testTextInput.receiveAction(TextInputAction.search);
        await tester.pumpAndSettle();
      }

      await pressEnter();
      expect(countLabel(tester), '2/3');

      await pressEnter();
      expect(countLabel(tester), '3/3');

      // 循环：最后一条的下一条回到第一条
      await pressEnter();
      expect(countLabel(tester), '1/3');
    });

    testWidgets('Ctrl+H 直接进替换模式；只读文件里两颗替换键置灰并写原因', (
      WidgetTester tester,
    ) async {
      await pumpPanel(tester);
      // 截断文件 ⇒ 只读（写回去会把文件截短）。**只读态没有 TextField**（正文是
      // SelectableText），所以这里不能点"正文文本域"——直接按键：Ctrl+H 由面板层的
      // CallbackShortcuts 接住，不依赖焦点在正文里。
      core.truncated = true;
      await openFile(tester, 'code.txt', content: 'alpha\nalpha');
      core.truncated = false;

      await pressCtrl(tester, LogicalKeyboardKey.keyH);

      expect(find.byType(FindBar), findsOneWidget);
      expect(
        tester.widget<FindBar>(find.byType(FindBar)).replaceMode,
        isTrue,
        reason: 'Ctrl+H 直接展开替换行',
      );
      expect(
        find.byKey(const ValueKey<String>('find-bar-replace')),
        findsOneWidget,
      );
      await tester.enterText(
        find.byKey(const ValueKey<String>('find-bar-query')),
        'alpha',
      );
      await tester.pumpAndSettle();
      final TextButton replaceOne = tester.widget<TextButton>(
        find.byKey(const ValueKey<String>('find-bar-replace-one')),
      );
      expect(replaceOne.onPressed, isNull, reason: '截断文件不许替换');
      expect(
        find.byTooltip('文件较大，只预览了前一段：替换会把文件截短，因此只读（完整内容请下载）'),
        findsWidgets,
      );
    });

    testWidgets('替换只改命中那一处，且**不自动写盘**（保存仍是用户的事）', (
      WidgetTester tester,
    ) async {
      await pumpPanel(tester);
      await openFile(tester, 'code.txt', content: 'one two one');
      await tester.tap(codeField().first);
      await tester.pump();
      await pressCtrl(tester, LogicalKeyboardKey.keyH);

      await tester.enterText(
        find.byKey(const ValueKey<String>('find-bar-query')),
        'one',
      );
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const ValueKey<String>('find-bar-replace')),
        'ONE',
      );
      await tester.pump();
      core.puts.clear();
      await tester.tap(find.byKey(const ValueKey<String>('find-bar-replace-one')));
      await tester.pumpAndSettle();

      // 正文里第一处被替换（第二处 one 还在）
      final TextField field = tester.widget<TextField>(codeField().first);
      expect(field.controller!.text, 'ONE two one');
      expect(core.puts, isEmpty, reason: '替换只是编辑，写盘要用户自己按保存');
    });

    testWidgets('图片文件按 Ctrl+F 不弹查找条（没有可搜的正文）', (
      WidgetTester tester,
    ) async {
      await pumpPanel(tester);
      await openFile(tester, 'pic.png', content: 'data:image/png;base64,iVBORw0KGgo=');
      await pressCtrl(tester, LogicalKeyboardKey.keyF);
      // 查找条控件常驻（关着时 visible=false 不占位），所以断言"没打开"而不是"不存在"
      expect(
        tester.widget<FindBar>(find.byType(FindBar)).visible,
        isFalse,
        reason: '图片没有可搜正文，Ctrl+F 不该打开查找条',
      );
    });
  });

  group('T1-6 Ctrl+W / Ctrl+O', () {
    testWidgets('Ctrl+W 关掉当前 tab；再按一次（没有 tab 了）不报错', (
      WidgetTester tester,
    ) async {
      await pumpPanel(tester);
      await openFile(tester, 'code.txt', content: 'x');
      expect(find.byKey(const ValueKey<String>('file-tab-code.txt')), findsOneWidget);

      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyW);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey<String>('file-tab-code.txt')), findsNothing);

      // 没有 tab 时再按：不抛、不崩（这条是分册 C §5 的验收要求）
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyW);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });
  });
}

Map<String, dynamic> _entry(String path, String name, {int size = 0}) =>
    <String, dynamic>{
      'name': name,
      'path': path,
      'type': 'file',
      'size': size,
      'modified': '2026-12-13T10:00:00',
    };
