import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:tree_ui_default/io/api_service.dart';
import 'package:tree_ui_default/ui/services/file_tree_reveal.dart';
import 'package:tree_ui_default/ui/widgets/file_tree.dart';

import 'fake_tree_core.dart';

/// 放行挂在控件上的真实 IO/网络：假时钟里一次请求要走好几步（建连 → 请求 → 读响应），
/// 一圈只推进一步。与 test/file_tree_explorer_test.dart 同一套写法。
Future<void> settleIo(WidgetTester tester, {int rounds = 12}) async {
  for (int i = 0; i < rounds; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 15)),
    );
    await tester.pump();
  }
}

/// 等到条件成立（真实事件循环 + pump）：比"数固定帧数"稳。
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

/// 插座⑥ `FileTreeReveal`：**树自动展开到已打开的文件**。
///
/// 验收判据（主索引 §4.2 T1-1，可执行）：
/// 1. `a/b/c.txt` 请求后 `_expanded ⊇ {a, a/b}`、选中它、该行在初始视口内；
/// 2. **不产生重复 `_loadDir`**（用假核心的请求计数）；
/// 3. `workspaceId` 不匹配 ⇒ 忽略；
/// 4. 逐级失败就停在那一级并给可读原因（不假装成功）。
///
/// 观测手段只用**公开可见的东西**：行的存在（展开 = 子行出现在树里）、
/// 选中主色条（[FileTree.selectionBarKey]）、假核心收到的列举请求。
void main() {
  late FakeTreeCore core;
  final List<String> scopes = <String>[];

  setUpAll(() {
    HttpOverrides.global = null;
  });

  setUp(() async {
    core = await FakeTreeCore.start();
    ApiService.baseUrl = core.baseUrl;
    ApiService.setToken('test-token');
    scopes.clear();
    FileTreeReveal.instance.resetForTest();
    core.dirs[''] = <Map<String, dynamic>>[
      FakeTreeCore.dir('a', 'a'),
      FakeTreeCore.file('top.txt', 'top.txt'),
    ];
    core.dirs['a'] = <Map<String, dynamic>>[
      FakeTreeCore.dir('a/b', 'b'),
      FakeTreeCore.file('a/x.txt', 'x.txt'),
    ];
    core.dirs['a/b'] = <Map<String, dynamic>>[
      FakeTreeCore.file('a/b/c.txt', 'c.txt'),
      FakeTreeCore.file('a/b/d.txt', 'd.txt'),
    ];
  });

  tearDown(() async {
    FileTreeReveal.instance.resetForTest();
    await core.close();
  });

  Future<void> pumpTree(
    WidgetTester tester, {
    String workspaceId = 'ws1',
  }) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: 420,
            height: 360,
            child: FileTree(
              workspaceId: workspaceId,
              teamId: workspaceId,
              onPathChanged: scopes.add,
            ),
          ),
        ),
      ),
    );
    await settleIo(tester);
  }

  /// 某个目录被列举了几次。
  ///
  /// 根目录的请求**不带** `path` 查询参数（只有 `team_id`）；子目录带 `path=<dir>`，
  /// 且值做了百分号编码（`a/b` → `a%2Fb`）——所以这里按 `Uri.queryParameters` 解码后比较，
  /// 别拿原始查询串去 `contains`（那是测实现细节，且一编码就假绿）。
  int dirListings(String dir) => core.calls
      .where(
        (({String method, String path, String query, Map<String, dynamic> body}) c) =>
            c.method == 'GET' &&
            c.path.endsWith('/api/files/ws1') &&
            (Uri.splitQueryString(c.query)['path'] ?? '') == dir,
      )
      .length;

  group('通道本身（request / claim，与 FileOpenRequest 同口径）', () {
    test('request 自增 revision 并通知；空 workspaceId / 空 path 直接忽略', () {
      final FileTreeReveal channel = FileTreeReveal.instance;
      int notified = 0;
      void listener() => notified++;
      channel.addListener(listener);
      addTearDown(() => channel.removeListener(listener));

      expect(channel.revision, 0);
      expect(channel.path, '');

      channel.request(workspaceId: '', path: 'a.txt');
      expect(channel.revision, 0, reason: '不知道工作空间就不该广播');
      channel.request(workspaceId: 'ws1', path: '   ');
      expect(channel.revision, 0, reason: '空路径没有可定位的东西');
      expect(notified, 0);

      channel.request(workspaceId: 'ws1', path: 'a/b/c.txt');
      expect(channel.revision, 1);
      expect(channel.workspaceId, 'ws1');
      expect(channel.path, 'a/b/c.txt');
      expect(notified, 1);

      // 同一个文件**再请求一次也要生效**：树可能已经滚走了
      channel.request(workspaceId: 'ws1', path: 'a/b/c.txt');
      expect(channel.revision, 2);
      expect(notified, 2);
    });

    test('反斜杠归一成正斜杠（Windows 路径不能让树找不到行）', () {
      FileTreeReveal.instance.request(
        workspaceId: 'ws1',
        path: r'a\b\c.txt',
      );
      expect(FileTreeReveal.instance.path, 'a/b/c.txt');
    });

    test('claim：同一条只认一次，旧序号认领失败', () {
      final FileTreeReveal channel = FileTreeReveal.instance;
      channel.request(workspaceId: 'ws1', path: 'a.txt');
      final int revision = channel.revision;
      expect(channel.claim(revision), isTrue);
      expect(channel.claim(revision), isFalse, reason: '同一条不能落地两次');
      expect(channel.claim(revision - 1), isFalse, reason: '更旧的序号不能再认领');

      channel.request(workspaceId: 'ws1', path: 'b.txt');
      expect(channel.claim(channel.revision), isTrue);
    });
  });

  group('树消费：逐级展开 + 选中 + 滚进视口', () {
    testWidgets('a/b/c.txt：展开 a 与 a/b、选中 c.txt、父目录各只拉一次', (
      WidgetTester tester,
    ) async {
      await pumpTree(tester);
      // 初始只有根的一层
      expect(find.text('a'), findsOneWidget);
      expect(find.text('b'), findsNothing);
      expect(find.text('c.txt'), findsNothing);
      final int rootListings = dirListings('');

      FileTreeReveal.instance.request(workspaceId: 'ws1', path: 'a/b/c.txt');
      await pumpUntil(
        tester,
        () => find.text('c.txt').evaluate().isNotEmpty,
      );

      // 逐级都展开了
      expect(find.text('b'), findsOneWidget, reason: 'a 展开了');
      expect(find.text('x.txt'), findsOneWidget, reason: 'a 那一层真的拉下来了');
      expect(find.text('c.txt'), findsOneWidget, reason: 'a/b 展开了');
      expect(find.text('d.txt'), findsOneWidget);

      // 选中：左侧 2px 主色条只出现在 c.txt 那一行
      expect(
        find.byKey(FileTree.selectionBarKey('a/b/c.txt')),
        findsOneWidget,
      );
      expect(
        find.byKey(FileTree.selectionBarKey('a/b/d.txt')),
        findsNothing,
        reason: '同一时刻只有一行被选中',
      );

      // 作用域跟着走：文件取它所在目录
      expect(scopes.last, 'a/b');

      // 每个目录各只拉一次（根在首载时拉过一次，定位不该再拉一遍）
      expect(dirListings(''), rootListings, reason: '根不该被重复列举');
      expect(dirListings('a'), 1);
      expect(dirListings('a/b'), 1);
    });

    testWidgets('同一路径再请求一次：不重复发请求，仍然是选中态', (
      WidgetTester tester,
    ) async {
      await pumpTree(tester);
      FileTreeReveal.instance.request(workspaceId: 'ws1', path: 'a/b/c.txt');
      await pumpUntil(tester, () => find.text('c.txt').evaluate().isNotEmpty);
      final int listingsA = dirListings('a');
      final int listingsAB = dirListings('a/b');

      FileTreeReveal.instance.request(workspaceId: 'ws1', path: 'a/b/c.txt');
      await settleIo(tester);

      expect(dirListings('a'), listingsA, reason: '已展开已加载，不该再拉');
      expect(dirListings('a/b'), listingsAB);
      expect(find.byKey(FileTree.selectionBarKey('a/b/c.txt')), findsOneWidget);
    });

    testWidgets('workspaceId 不匹配 ⇒ 静默忽略（不改树、不发请求）', (
      WidgetTester tester,
    ) async {
      await pumpTree(tester, workspaceId: 'ws-other');
      final int before = core.calls.length;
      FileTreeReveal.instance.request(workspaceId: 'ws1', path: 'a/b/c.txt');
      await settleIo(tester);
      expect(core.calls.length, before, reason: '不该为一个不属于自己的请求发请求');
      expect(find.text('c.txt'), findsNothing);
    });

    testWidgets('树是后挂载的：请求先到、树后到，首帧后补认一次', (
      WidgetTester tester,
    ) async {
      // 先发请求（右栏从没开过文件窗时就是这个顺序）
      FileTreeReveal.instance.request(workspaceId: 'ws1', path: 'a/b/c.txt');
      await pumpTree(tester);
      await pumpUntil(tester, () => find.text('c.txt').evaluate().isNotEmpty);
      expect(find.byKey(FileTree.selectionBarKey('a/b/c.txt')), findsOneWidget);
    });

    testWidgets('某一级打不开：停在那一级并给可读原因，不往下假装成功', (
      WidgetTester tester,
    ) async {
      core.failingDirs.add('a/b');
      await pumpTree(tester);
      FileTreeReveal.instance.request(workspaceId: 'ws1', path: 'a/b/c.txt');
      await settleIo(tester);
      await settleIo(tester);

      expect(find.text('c.txt'), findsNothing, reason: 'a/b 拉不下来，不该出现子项');
      // 停在 a 那一级：a 的展开照做（它的内容已经下来了）
      expect(find.text('a'), findsOneWidget);
      expect(
        find.byKey(FileTree.selectionBarKey('a/b/c.txt')),
        findsNothing,
        reason: '那一行根本不存在，不该声称选中了它',
      );
    });

    testWidgets('定位到根下的文件（没有父目录要展开）', (
      WidgetTester tester,
    ) async {
      await pumpTree(tester);
      FileTreeReveal.instance.request(workspaceId: 'ws1', path: 'top.txt');
      await settleIo(tester);
      expect(
        find.byKey(FileTree.selectionBarKey('top.txt')),
        findsOneWidget,
      );
      expect(scopes.last, '', reason: '根下文件的所在目录就是根');
    });

    testWidgets('滚进视口：长列表里定位到靠后的行，滚动偏移真的变了', (
      WidgetTester tester,
    ) async {
      // 造一个 60 项的根目录，目标在最后
      core.dirs[''] = <Map<String, dynamic>>[
        for (int i = 0; i < 60; i++)
          FakeTreeCore.file('f$i.txt', 'f$i.txt'),
      ];
      await pumpTree(tester);
      final ScrollableState scrollable = tester.state<ScrollableState>(
        find.descendant(
          of: find.byType(FileTree),
          matching: find.byType(Scrollable),
        ),
      );
      expect(scrollable.position.pixels, 0, reason: '初始在顶部');

      FileTreeReveal.instance.request(workspaceId: 'ws1', path: 'f59.txt');
      await pumpUntil(tester, () => scrollable.position.pixels > 0);
      // 让 postFrame 之后的那一两帧再落定，再看几何
      await settleIo(tester, rounds: 4);

      final Rect rowRect = tester.getRect(
        find.byKey(FileTree.rowKey('f59.txt')),
      );
      final Rect viewRect = tester.getRect(
        find.descendant(
          of: find.byType(FileTree),
          matching: find.byType(Scrollable),
        ),
      );
      expect(
        rowRect.top >= viewRect.top - 0.5 &&
            rowRect.bottom <= viewRect.bottom + 0.5,
        isTrue,
        reason: '目标行必须整行落在视口内（行 $rowRect / 视口 $viewRect）',
      );
    });
  });
}
