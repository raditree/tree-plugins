import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:tree_ui_default/io/api_service.dart';
import 'package:tree_ui_default/ui/services/editor_settings.dart';
import 'package:tree_ui_default/ui/services/file_open_request.dart';
import 'package:tree_ui_default/ui/services/file_tree_reveal.dart';
import 'package:tree_ui_default/ui/widgets/file_panel.dart';
import 'package:tree_ui_default/ui/widgets/file_tree.dart';

import 'fake_tree_core.dart';

/// 放行挂在控件上的真实 IO/网络（与 test/file_tree_viewer_sync_test.dart 同一套）
Future<void> settleIo(WidgetTester tester, {int rounds = 14}) async {
  for (int i = 0; i < rounds; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 15)),
    );
    await tester.pump();
  }
}

Future<void> pumpUntil(
  WidgetTester tester,
  bool Function() ready, {
  int rounds = 80,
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
  fail('条件在 $rounds 轮内没成立');
}

/// T1-2：树定位的**面板级接线**——`_openFile` 之后、`FileOpenRequest` 认领之后、
/// tab 右键「在树中定位」。
///
/// 与 test/file_tree_reveal_test.dart 的分工：那边测通道与树自身的落地逻辑
/// （逐级展开 / 选中 / 滚进视口），这里只测"**谁在什么时机发了请求**"。
void main() {
  late FakeTreeCore core;

  setUpAll(() {
    HttpOverrides.global = null;
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    await EditorSettings.instance.load();
    core = await FakeTreeCore.start();
    ApiService.baseUrl = core.baseUrl;
    ApiService.setToken('test-token');
    FileTreeReveal.instance.resetForTest();
    core.dirs[''] = <Map<String, dynamic>>[
      FakeTreeCore.dir('a', 'a'),
      FakeTreeCore.file('top.txt', 'top.txt'),
    ];
    core.dirs['a'] = <Map<String, dynamic>>[
      FakeTreeCore.dir('a/b', 'b'),
    ];
    core.dirs['a/b'] = <Map<String, dynamic>>[
      FakeTreeCore.file('a/b/c.txt', 'c.txt'),
    ];
    core.content = 'hello\n';
    core.contentSize = 6;
  });

  tearDown(() async {
    FileTreeReveal.instance.resetForTest();
    await core.close();
  });

  /// 宽面板：树与查看器同屏（`_treeSplitDegradeBelow` = 400px 以上才给树留位置）
  Future<void> pumpPanel(
    WidgetTester tester, {
    double width = 900,
    double height = 620,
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

  group('_openFile 之后发请求', () {
    testWidgets('在树里点开 a/b/c.txt：树里那一行被选中（同屏可见）', (
      WidgetTester tester,
    ) async {
      await pumpPanel(tester);
      // 逐级点开目录进到 a/b，再点文件
      await tester.tap(find.text('a'));
      await settleIo(tester);
      await tester.tap(find.text('b'));
      await settleIo(tester);
      await tester.tap(find.text('c.txt'));
      await settleIo(tester);

      expect(
        find.byKey(FileTree.selectionBarKey('a/b/c.txt')),
        findsOneWidget,
        reason: '打开之后树里那一行必须是选中态',
      );
    });

    testWidgets('FileOpenRequest 认领之后也发请求：树自动展开到那个文件', (
      WidgetTester tester,
    ) async {
      await pumpPanel(tester);
      // 模拟"中栏 Markdown 里点了 a/b/c.txt"：作用域 + 请求
      FileOpenRequest.instance.updateScope(
        workspaceId: 'ws1',
        workspaceRoot: '',
      );
      expect(FileOpenRequest.instance.open('a/b/c.txt'), isTrue);
      await pumpUntil(
        tester,
        () => find.byKey(FileTree.selectionBarKey('a/b/c.txt')).evaluate().isNotEmpty,
      );
      expect(find.text('c.txt'), findsWidgets, reason: '树展开了两层');
    });

    testWidgets('面板太窄（树被收起）：请求落空但不报错，查看器照常打开', (
      WidgetTester tester,
    ) async {
      // 可用宽度 < 400 时树那一格不显示
      await pumpPanel(tester, width: 320, height: 500);
      FileOpenRequest.instance.updateScope(
        workspaceId: 'ws1',
        workspaceRoot: '',
      );
      expect(FileOpenRequest.instance.open('top.txt'), isTrue);
      await settleIo(tester);
      // 没有抛异常、文件确实开了（tab 上有它）
      expect(find.text('top.txt'), findsWidgets);
    });
  });

  group('左键点 tab 也要把树定位回来（用户 2026-12-13）', () {
    /// 打开 a/b/c.txt 并把树收起来（模拟"用户在看别的路径时移开了"）
    Future<void> openThenCollapseTree(WidgetTester tester) async {
      FileOpenRequest.instance.updateScope(
        workspaceId: 'ws1',
        workspaceRoot: '',
      );
      FileOpenRequest.instance.open('a/b/c.txt');
      await pumpUntil(
        tester,
        () =>
            find.byKey(FileTree.selectionBarKey('a/b/c.txt')).evaluate().isNotEmpty,
      );
      await tester.tap(find.text('a'));
      await settleIo(tester);
      expect(
        find.byKey(FileTree.rowKey('a/b/c.txt')),
        findsNothing,
        reason: '已收起：子行不在树里',
      );
    }

    testWidgets('点**当前活动**的那个 tab：树重新展开并选中它', (
      WidgetTester tester,
    ) async {
      await pumpPanel(tester);
      await openThenCollapseTree(tester);

      // 它本来就是活动 tab：这一下不切文件，只把树的视线拉回来
      await tester.tap(
        find.byKey(const ValueKey<String>('file-tab-a/b/c.txt')),
      );
      await settleIo(tester);
      await pumpUntil(
        tester,
        () => find.byKey(FileTree.rowKey('a/b/c.txt')).evaluate().isNotEmpty,
      );
      expect(
        find.byKey(FileTree.selectionBarKey('a/b/c.txt')),
        findsOneWidget,
      );
    });

    testWidgets('点**另一个**tab：切过去并且树定位到那一个', (
      WidgetTester tester,
    ) async {
      await pumpPanel(tester);
      // 先开两个文件：top.txt 与 a/b/c.txt
      FileOpenRequest.instance.updateScope(
        workspaceId: 'ws1',
        workspaceRoot: '',
      );
      FileOpenRequest.instance.open('top.txt');
      await settleIo(tester);
      FileOpenRequest.instance.open('a/b/c.txt');
      await pumpUntil(
        tester,
        () =>
            find.byKey(FileTree.selectionBarKey('a/b/c.txt')).evaluate().isNotEmpty,
      );
      // 收起树，再点 top.txt 的 tab（非活动）
      await tester.tap(find.text('a'));
      await settleIo(tester);

      await tester.tap(
        find.byKey(const ValueKey<String>('file-tab-top.txt')),
      );
      await settleIo(tester);
      await pumpUntil(
        tester,
        () =>
            find.byKey(FileTree.selectionBarKey('top.txt')).evaluate().isNotEmpty,
      );
      expect(
        find.byKey(FileTree.selectionBarKey('a/b/c.txt')),
        findsNothing,
        reason: '选中态跟着切到新文件，不是两个都亮',
      );
    });
  });

  group('tab 右键「在树中定位」', () {
    testWidgets('菜单里有这一条，点它之后树展开到该文件', (
      WidgetTester tester,
    ) async {
      await pumpPanel(tester);
      // 先用中栏请求打开文件（这样树不会因为"点树"而顺带展开）
      FileOpenRequest.instance.updateScope(
        workspaceId: 'ws1',
        workspaceRoot: '',
      );
      FileOpenRequest.instance.open('a/b/c.txt');
      await pumpUntil(
        tester,
        () => find.byKey(FileTree.selectionBarKey('a/b/c.txt')).evaluate().isNotEmpty,
      );

      // 收起树里的展开态：点一下 a（折叠）——这样"定位"才有可观测的效果。
      // 断言用**行 key** 而不是文本：tab 条上也会显示同名（basename），
      // `find.text('c.txt')` 会把它一起命中（第一版就这么假绿过）。
      await tester.tap(find.text('a'));
      await settleIo(tester);
      expect(
        find.byKey(FileTree.rowKey('a/b/c.txt')),
        findsNothing,
        reason: 'a 收起来了，子行不在树里',
      );

      final Finder tab = find.byKey(const ValueKey<String>('file-tab-a/b/c.txt'));
      expect(tab, findsOneWidget);
      await tester.tap(tab, buttons: kSecondaryButton);
      // 菜单是逐项淡入的：先让转场走完再点（否则 opacity=0 命中不到）
      await tester.pump(const Duration(milliseconds: 120));
      await tester.pumpAndSettle();
      expect(find.text('在树中定位'), findsOneWidget);

      await tester.tap(find.text('在树中定位'));
      await settleIo(tester);
      await pumpUntil(
        tester,
        () => find.byKey(FileTree.rowKey('a/b/c.txt')).evaluate().isNotEmpty,
      );
      expect(
        find.byKey(FileTree.selectionBarKey('a/b/c.txt')),
        findsOneWidget,
      );
    });
  });
}
