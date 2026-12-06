import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:tree_ui_default/io/api_service.dart';
import 'package:tree_ui_default/ui/services/editor_settings.dart';
import 'package:tree_ui_default/ui/services/file_open_request.dart';
import 'package:tree_ui_default/ui/widgets/file_panel.dart';
import 'package:tree_ui_default/ui/widgets/file_tree.dart';
import 'package:tree_ui_default/ui/widgets/file_viewer.dart';
import 'package:tree_ui_default/ui/widgets/split_panes.dart';

import 'fake_tree_core.dart';

/// 放行挂在控件上的真实 IO（与 test/file_editor_test.dart 同一套）
Future<void> settleIo(WidgetTester tester, {int rounds = 14}) async {
  for (int i = 0; i < rounds; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 15)),
    );
    await tester.pump();
  }
}

/// 等到条件成立（真实事件循环 + pump）：比"数固定帧数"稳，重负载下也不飘。
Future<void> pumpUntil(
  WidgetTester tester,
  bool Function() ready, {
  int rounds = 60,
}) async {
  for (int i = 0; i < rounds; i++) {
    if (ready()) {
      await tester.pump();
      return;
    }
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 15)),
    );
    await tester.pump();
  }
}

/// 端到端接线：**树与查看器同屏**（文件面板 2026-10-03 从覆盖层改成上下分栏）。
///
/// 这里全部是**真点击**：打开文件 → 树还在（上半格）→ 在树里右键改名 / 删除它 →
/// 查看器跟着走。覆盖层时代这三条只能靠直接调回调，同屏之后必须能点得到。
void main() {
  late FakeTreeCore core;

  setUpAll(() {
    HttpOverrides.global = null;
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    await EditorSettings.instance.setSaveOnBlur(true);
    await EditorSettings.instance.setHighlight(true);
    core = await FakeTreeCore.start();
    ApiService.baseUrl = core.baseUrl;
    ApiService.setToken('test-token');
    core.dirs[''] = <Map<String, dynamic>>[
      FakeTreeCore.dir('src', 'src'),
      FakeTreeCore.file('a.txt', 'a.txt', size: 5),
      FakeTreeCore.file('b.md', 'b.md', size: 5),
    ];
    core.dirs['src'] = <Map<String, dynamic>>[
      FakeTreeCore.file('src/inner.txt', 'inner.txt', size: 5),
    ];
    core.content = 'hello';
    core.contentSize = 5;
  });

  tearDown(() async {
    await core.close();
  });

  Future<void> pumpPanel(
    WidgetTester tester, {
    double width = 760,
    double height = 600,
  }) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: width,
            height: height,
            child: FilePanel(workspaceId: 'ws1', teamId: 'ws1'),
          ),
        ),
      ),
    );
    await settleIo(tester);
  }

  List<String> panePaths(WidgetTester tester) => tester
      .widgetList<FileViewer>(find.byType(FileViewer))
      .map((FileViewer viewer) => viewer.filePath)
      .toList();

  Future<void> openFile(WidgetTester tester, String path) async {
    await tester.tap(find.byKey(FileTree.rowKey(path)));
    await settleIo(tester);
  }

  Future<void> openTreeMenu(WidgetTester tester, String path) async {
    await tester.tap(
      find.byKey(FileTree.rowKey(path)),
      buttons: kSecondaryButton,
    );
    await tester.pumpAndSettle();
  }

  testWidgets('没打开文件时树独占；打开文件出现同屏分栏；关掉查看器回到树独占', (
    WidgetTester tester,
  ) async {
    await pumpPanel(tester);
    expect(find.byType(SplitPanes), findsNothing, reason: '没打开文件：树独占，不留空分栏');

    await openFile(tester, 'a.txt');
    expect(
      find.byType(SplitPanes),
      findsOneWidget,
      reason: '打开文件 ⇒ 目录在左、查看器在右',
    );
    expect(find.byType(FileTree), findsOneWidget, reason: '查看器打开着，目录也必须还在');
    expect(find.byType(FileViewer), findsOneWidget);
    expect(find.text('hello'), findsWidgets, reason: '内容真加载');

    // 分栏方向是左右（目录在左、查看器在右）——用户 2026-10-04：上下分栏把查看器压扁了
    final Rect treeRect = tester.getRect(find.byType(FileTree));
    final Rect viewerRect = tester.getRect(find.byType(FileViewer));
    expect(treeRect.right, lessThanOrEqualTo(viewerRect.left));
    expect(
      treeRect.width,
      lessThan(viewerRect.width),
      reason: '默认比例 0.3：目录那一栏比查看器窄',
    );

    // 查看器工具条上的「关闭查看器」⇒ 回到树独占
    await tester.tap(find.byTooltip('关闭查看器'));
    await settleIo(tester);
    expect(find.byType(FileViewer), findsNothing);
    expect(find.byType(SplitPanes), findsNothing);
    expect(find.byType(FileTree), findsOneWidget);
  });

  testWidgets('打开多个文件各自成 tab；点目录里的文件只切当前文件，不顶掉别的', (
    WidgetTester tester,
  ) async {
    await pumpPanel(tester);
    await openFile(tester, 'a.txt');
    expect(panePaths(tester), <String>['a.txt']);

    // 再开 b.md：两个 tab **并存**，当前是 b.md（用户 2026-10-19：支持多文件同时存在）
    await openFile(tester, 'b.md');
    expect(panePaths(tester), <String>['b.md']);
    expect(
      find.byKey(const ValueKey<String>('file-tab-a.txt')),
      findsOneWidget,
      reason: '开第二个文件不顶掉第一个',
    );
    expect(find.byKey(const ValueKey<String>('file-tab-b.md')), findsOneWidget);

    // 点 a.txt 的 tab：切回 a.txt，b.md 的 tab 还在
    await tester.tap(find.byKey(const ValueKey<String>('file-tab-a.txt')));
    await settleIo(tester);
    expect(panePaths(tester), <String>['a.txt']);
    expect(find.byKey(const ValueKey<String>('file-tab-b.md')), findsOneWidget);

    // 分屏是**当前文件**的第二个视图：两格都看 a.txt（同一个缓冲）
    await tester.tap(
      find.byTooltip('分屏：同一个文件再开一个窗格（两侧共享同一份缓冲）'),
    );
    await settleIo(tester);
    expect(panePaths(tester), <String>['a.txt', 'a.txt']);
  });

  testWidgets('打开文件后在树里**重命名**它：窗格路径跟着改并按新路径重拉', (
    WidgetTester tester,
  ) async {
    await pumpPanel(tester);
    await openFile(tester, 'a.txt');
    expect(panePaths(tester), <String>['a.txt']);

    await openTreeMenu(tester, 'a.txt');
    await tester.tap(find.text('重命名'));
    await tester.pumpAndSettle();
    expect(find.byKey(FileTree.renameFieldKey), findsOneWidget);

    await tester.enterText(find.byKey(FileTree.renameFieldKey), 'renamed.txt');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await pumpUntil(tester, () => panePaths(tester).first == 'renamed.txt');
    await pumpUntil(
      tester,
      () => core.called(
        'GET',
        '/api/files/ws1/content',
        queryContains: 'path=renamed.txt',
      ),
    );

    expect(panePaths(tester), <String>['renamed.txt']);
    expect(find.byType(FileViewer), findsOneWidget);
    expect(
      find.byKey(FileTree.rowKey('renamed.txt')),
      findsOneWidget,
      reason: '树里也换成新名字了',
    );
  });

  testWidgets('打开文件后在树里**删除**它：窗格自动关掉、给提示、回到树独占', (
    WidgetTester tester,
  ) async {
    await pumpPanel(tester);
    await openFile(tester, 'a.txt');
    expect(find.byType(FileViewer), findsOneWidget);

    await openTreeMenu(tester, 'a.txt');
    await tester.tap(find.text('删除'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, '删除'));
    await pumpUntil(tester, () => find.byType(FileViewer).evaluate().isEmpty);
    await pumpUntil(tester, () => find.byType(SplitPanes).evaluate().isEmpty);

    expect(find.byType(FileViewer), findsNothing);
    expect(find.byType(SplitPanes), findsNothing, reason: '查看器关了 ⇒ 回到树独占');
    expect(find.textContaining('查看器已关闭'), findsOneWidget);
    expect(find.byKey(FileTree.rowKey('a.txt')), findsNothing);
  });

  testWidgets('打开 / 关闭查看器不丢树的展开状态（子树被搬而不是重建）', (
    WidgetTester tester,
  ) async {
    await pumpPanel(tester);
    await tester.tap(find.byKey(FileTree.rowKey('src')));
    await settleIo(tester);
    expect(find.text('inner.txt'), findsOneWidget);

    await openFile(tester, 'src/inner.txt');
    expect(find.byType(SplitPanes), findsOneWidget);
    expect(
      find.text('inner.txt'),
      findsWidgets,
      reason: '开着文件时目录还展开着（左栏）',
    );

    await tester.tap(find.byTooltip('关闭查看器'));
    await settleIo(tester);
    expect(find.text('inner.txt'), findsOneWidget, reason: '关掉查看器后展开状态不塌');
  });

  testWidgets('分栏可拖：拖分隔条改变比例，且记在面板状态里', (WidgetTester tester) async {
    await pumpPanel(tester);
    await openFile(tester, 'a.txt');

    final double before = tester.getSize(find.byType(FileTree)).width;
    final double dividerX = tester.getRect(find.byType(FileTree)).right + 3;
    await tester.dragFrom(
      Offset(dividerX, tester.getRect(find.byType(FileTree)).center.dy),
      const Offset(80, 0),
    );
    await tester.pumpAndSettle();

    final double after = tester.getSize(find.byType(FileTree)).width;
    expect(after, greaterThan(before), reason: '往右拖 ⇒ 目录那一栏变宽');
    // 比例记在面板状态：关掉查看器再打开，仍是刚才的比例（不是回到 0.3）
    await tester.tap(find.byTooltip('关闭查看器'));
    await settleIo(tester);
    await openFile(tester, 'a.txt');
    expect(
      tester.getSize(find.byType(FileTree)).width,
      closeTo(after, 1),
      reason: '比例存在面板状态里',
    );
  });

  testWidgets('面板太窄（可用宽度 < 400）降级成只显示查看器，并如实说明原因', (
    WidgetTester tester,
  ) async {
    await pumpPanel(tester, width: 300);
    expect(find.byType(FileTree), findsOneWidget, reason: '没开文件：目录独占');

    await openFile(tester, 'a.txt');
    expect(
      find.byType(FileTree),
      findsNothing,
      reason: '太窄 ⇒ 不挤两栏，只显示查看器',
    );
    expect(find.byType(FileViewer), findsOneWidget);
    expect(
      find.byKey(const ValueKey<String>('tree-too-narrow-hint')),
      findsOneWidget,
      reason: '如实写出原因，别让用户对着按钮猜',
    );

    await tester.tap(find.byTooltip('关闭查看器'));
    await settleIo(tester);
    expect(find.byType(FileTree), findsOneWidget);
    expect(find.byType(FileViewer), findsNothing);
  });

  testWidgets('工具条上的收起 / 显示目录：收起后查看器占满，再点回来', (
    WidgetTester tester,
  ) async {
    await pumpPanel(tester);
    await openFile(tester, 'a.txt');
    expect(find.byType(FileTree), findsOneWidget);
    expect(find.byType(SplitPanes), findsOneWidget);

    await tester.tap(find.byTooltip('收起文件树（查看器占满）'));
    await settleIo(tester);
    expect(find.byType(FileTree), findsNothing, reason: '收起 = 目录不参与构建');
    expect(find.byType(SplitPanes), findsNothing, reason: '只剩查看器，不留空分栏');
    expect(find.byType(FileViewer), findsOneWidget);

    await tester.tap(find.byTooltip('显示文件树（目录在左）'));
    await settleIo(tester);
    expect(find.byType(FileTree), findsOneWidget, reason: '一键叫回来');
    expect(find.byType(SplitPanes), findsOneWidget);
    expect(
      find.text('hello'),
      findsWidgets,
      reason: '收起再显示不该把查看器内容弄丢',
    );
  });

  testWidgets('全局打开请求：本窗作用域命中 → 直接打开该文件', (
    WidgetTester tester,
  ) async {
    FileOpenRequest.instance.updateScope(
      workspaceId: 'ws1',
      workspaceRoot: '',
    );
    await pumpPanel(tester);
    expect(panePaths(tester), isEmpty);

    FileOpenRequest.instance.open('src/inner.txt');
    await tester.pump();
    await pumpUntil(tester, () => panePaths(tester).contains('src/inner.txt'));

    expect(panePaths(tester), <String>['src/inner.txt']);
  });

  testWidgets('全局打开请求：作用域不匹配时忽略（不把路径开到别的工作区）', (
    WidgetTester tester,
  ) async {
    FileOpenRequest.instance.updateScope(
      workspaceId: 'ws-other',
      workspaceRoot: '',
    );
    await pumpPanel(tester);

    FileOpenRequest.instance.open('src/inner.txt');
    await settleIo(tester);

    expect(panePaths(tester), isEmpty);
  });

  group('打开请求带行号 → 定位到那一行（工具行 / 详情页「打开 <文件名>」）', () {
    /// 200 行的文件：定位到第 [line] 行时，行首的字符偏移
    int lineStartOffset(String text, int line) =>
        text.split('\n').take(line - 1).join('\n').length + 1;

    testWidgets('可编辑正文：光标落到目标行行首', (WidgetTester tester) async {
      final String text = List<String>.generate(
        200,
        (int i) => 'line ${i + 1}',
      ).join('\n');
      core.content = text;
      core.contentSize = text.length;
      FileOpenRequest.instance.updateScope(workspaceId: 'ws1', workspaceRoot: '');
      await pumpPanel(tester);

      FileOpenRequest.instance.open('src/inner.txt', line: 120);

      bool caretAtLine120() {
        final Finder field = find.descendant(
          of: find.byType(FileViewer),
          matching: find.byType(EditableText),
        );
        if (field.evaluate().isEmpty) return false;
        return tester.widget<EditableText>(field).controller.selection.baseOffset ==
            lineStartOffset(text, 120);
      }

      await pumpUntil(tester, caretAtLine120);
      expect(caretAtLine120(), isTrue,
          reason: '打开就该停在这一行，而不是把用户丢在文件开头');
    });

    testWidgets('只读正文（截断的大文件）：按同一套度量算出位置并滚过去', (
      WidgetTester tester,
    ) async {
      final String text = List<String>.generate(
        400,
        (int i) => 'line ${i + 1}',
      ).join('\n');
      core.content = text;
      core.contentSize = text.length;
      // 截断 ⇒ 只读正文（走的是 CodeGutterMeasurer 那条跳行路径，不是光标）
      core.contentTruncated = true;
      FileOpenRequest.instance.updateScope(workspaceId: 'ws1', workspaceRoot: '');
      await pumpPanel(tester);

      FileOpenRequest.instance.open('src/inner.txt', line: 300);

      ScrollPosition? codeScroll() {
        final Finder box = find.descendant(
          of: find.byType(FileViewer),
          matching: find.byType(SingleChildScrollView),
        );
        if (box.evaluate().isEmpty) return null;
        final Finder scrollable = find.descendant(
          of: box.first,
          matching: find.byType(Scrollable),
        );
        if (scrollable.evaluate().isEmpty) return null;
        // 取最外层那一个：它就是只读正文自己的滚动容器（里面还可能挂着别的可滚动件）
        return tester.state<ScrollableState>(scrollable.first).position;
      }

      await pumpUntil(tester, () => (codeScroll()?.pixels ?? 0) > 0);
      expect(codeScroll()?.pixels ?? 0, greaterThan(0),
          reason: '定位到第 300 行必须真的滚下去');
    });

    testWidgets('路径文本自带 :N 时也当行号（Markdown 里点 foo.md:12 的口径）', (
      WidgetTester tester,
    ) async {
      FileOpenRequest.instance.updateScope(workspaceId: 'ws1', workspaceRoot: '');
      await pumpPanel(tester);

      FileOpenRequest.instance.open('src/inner.txt:7');

      expect(FileOpenRequest.instance.path, 'src/inner.txt');
      expect(FileOpenRequest.instance.line, 7);
    });

    testWidgets('要求框选时：整行被选中（不是只落一个光标）', (
      WidgetTester tester,
    ) async {
      final String text = List<String>.generate(
        60,
        (int i) => 'line ${i + 1}',
      ).join('\n');
      core.content = text;
      core.contentSize = text.length;
      FileOpenRequest.instance.updateScope(workspaceId: 'ws1', workspaceRoot: '');
      await pumpPanel(tester);

      // read / edit 的口径：定位 + 框选整行（用户 2026-12-06）
      FileOpenRequest.instance.open('src/inner.txt', line: 30, selectLine: true);

      TextSelection? selection() {
        final Finder field = find.descendant(
          of: find.byType(FileViewer),
          matching: find.byType(EditableText),
        );
        if (field.evaluate().isEmpty) return null;
        return tester.widget<EditableText>(field).controller.selection;
      }

      final int start = text.split('\n').take(29).join('\n').length + 1;
      final int end = start + 'line 30'.length;
      await pumpUntil(
        tester,
        () => selection()?.baseOffset == start && selection()?.extentOffset == end,
      );
      expect(selection()?.baseOffset, start);
      expect(selection()?.extentOffset, end,
          reason: '框住第 30 行整行（不含换行符）');
    });

    testWidgets('只给锚点文本（edit 的行内点击）：自己在文件里找到那一行', (
      WidgetTester tester,
    ) async {
      final String text = List<String>.generate(
        80,
        (int i) => 'line ${i + 1}',
      ).join('\n');
      core.content = text;
      core.contentSize = text.length;
      FileOpenRequest.instance.updateScope(workspaceId: 'ws1', workspaceRoot: '');
      await pumpPanel(tester);

      FileOpenRequest.instance.open(
        'src/inner.txt',
        needle: 'line 57',
        selectLine: true,
      );

      TextSelection? selection() {
        final Finder field = find.descendant(
          of: find.byType(FileViewer),
          matching: find.byType(EditableText),
        );
        if (field.evaluate().isEmpty) return null;
        return tester.widget<EditableText>(field).controller.selection;
      }

      final int start = text.split('\n').take(56).join('\n').length + 1;
      await pumpUntil(tester, () => selection()?.baseOffset == start);
      expect(selection()?.baseOffset, start,
          reason: '锚点落在第 57 行 ⇒ 就定位到第 57 行');
      expect(selection()?.extentOffset, start + 'line 57'.length);
    });
  });
}
