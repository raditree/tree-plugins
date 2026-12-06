import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tree_ui_default/ui/models/session.dart';
import 'package:tree_ui_default/ui/services/session_list_bridge.dart';
import 'package:tree_ui_default/ui/services/session_pin_store.dart';
import 'package:tree_ui_default/ui/widgets/session_list_panel.dart';

/// 左栏「会话列表」面板的回归测试（用户 2026-11-22：「现在 agent 列表的位置放会话，
/// 支持创建等操作各类」）。
///
/// 口径：
/// - 面板**不持有会话状态**：数据与操作全部经 [SessionListBridge] 与中栏往返，
///   所以这里直接对 bridge 发布快照 / 断言回调；
/// - 列表项**只有标题 + 最后活跃时间**（用户选的是"简洁"这一档）；
/// - 空态（没选 agent / 没有会话 / 加载失败）都要说清原因，且**点空白处仍能折叠左栏**；
/// - 发布方身份校验：旧实例的 release 不许清掉新实例的快照。
ChatSession session(
  String id, {
  String title = '',
  int updatedAt = 0,
  bool isDefaultTitle = false,
}) => ChatSession(
  sessionId: id,
  title: title.isEmpty ? (isDefaultTitle ? '默认会话' : id) : title,
  updatedAt: updatedAt,
);

void main() {
  const Object kOwner = 'message-panel-a';

  /// 发布一份快照（[kOwner] 身份）
  void publish({
    Object owner = kOwner,
    String agentId = 'agent_a',
    String agentName = '契门',
    List<ChatSession> sessions = const <ChatSession>[],
    String currentSessionId = 'session_default',
    Set<String> workingSessionIds = const <String>{},
    bool locked = false,
    String error = '',
    ValueChanged<ChatSession>? select,
    Future<void> Function()? create,
    Future<void> Function(ChatSession)? rename,
    Future<void> Function(ChatSession)? remove,
  }) {
    SessionListBridge.instance.publish(
      owner: owner,
      agentId: agentId,
      agentName: agentName,
      sessions: sessions,
      currentSessionId: currentSessionId,
      workingSessionIds: workingSessionIds,
      locked: locked,
      error: error,
      select: select ?? (ChatSession _) {},
      create: create ?? () async {},
      rename: rename ?? (ChatSession _) async {},
      remove: remove ?? (ChatSession _) async {},
    );
  }

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    SessionPinStore.instance.resetForTest();
    final Object? owner = SessionListBridge.instance.owner;
    if (owner != null) SessionListBridge.instance.release(owner);
  });

  Future<void> pumpPanel(
    WidgetTester tester, {
    VoidCallback? onCollapse,
    VoidCallback? onOpenAgentList,
  }) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: 260,
            height: 600,
            child: SessionListPanel(
              onCollapse: onCollapse,
              onOpenAgentList: onOpenAgentList,
            ),
          ),
        ),
      ),
    );
    await tester.pump();
  }

  testWidgets('标题是「会话」，有 agent 时列出它的会话（标题 + 相对时间）',
      (WidgetTester tester) async {
    final DateTime now = DateTime.now();
    publish(
      sessions: <ChatSession>[
        session(
          'session_default',
          title: '默认会话',
          updatedAt: now.millisecondsSinceEpoch,
          isDefaultTitle: true,
        ),
        session(
          's2',
          title: '迁移方案',
          updatedAt: now
              .subtract(const Duration(minutes: 3))
              .millisecondsSinceEpoch,
        ),
      ],
      currentSessionId: 's2',
    );
    await pumpPanel(tester);

    // 用户 2026-12-05：顶部标题行不再写「会话」，直接是当前 Agent 名
    expect(find.text('会话'), findsNothing);
    expect(find.text('契门'), findsOneWidget, reason: '会话是按 agent 分的，标题行写清是谁的');
    expect(find.byKey(const ValueKey<String>('session-row-session_default')),
        findsOneWidget);
    expect(find.byKey(const ValueKey<String>('session-row-s2')), findsOneWidget);
    expect(find.text('迁移方案'), findsOneWidget);
    expect(find.text('3 分钟前'), findsOneWidget, reason: '第二行只给最后活跃时间');
    expect(tester.takeException(), isNull);
  });

  testWidgets('点某个会话 → 交给中栏去切（面板自己不存状态）',
      (WidgetTester tester) async {
    final List<String> selected = <String>[];
    publish(
      sessions: <ChatSession>[session('s1'), session('s2', title: '第二轮')],
      currentSessionId: 's1',
      select: (ChatSession s) => selected.add(s.sessionId),
    );
    await pumpPanel(tester);

    await tester.tap(find.byKey(const ValueKey<String>('session-row-s2')));
    await tester.pump();

    expect(selected, <String>['s2']);
  });

  testWidgets('「创建会话」是列表里的一行（不是标题栏的「+」），转交新建；没 agent 时置灰',
      (WidgetTester tester) async {
    int created = 0;
    publish(
      sessions: <ChatSession>[session('s1')],
      create: () async => created++,
    );
    await pumpPanel(tester);

    // 用户 2026-12-06：「让「创建会话」占一行」——它在列表最上面，是行不是图标键
    final Finder createRow = find.byKey(const ValueKey<String>('session-create'));
    expect(createRow, findsOneWidget);
    expect(find.text('创建会话'), findsOneWidget);
    expect(
      tester.getTopLeft(createRow).dy,
      lessThan(
        tester.getTopLeft(find.byKey(const ValueKey<String>('session-row-s1'))).dy,
      ),
      reason: '创建这一行排在会话之上',
    );

    await tester.tap(createRow);
    await tester.pump();
    expect(created, 1);

    // 没选 agent：这一行点了也没有回调（新建会话必须知道建给谁）
    publish(agentId: '', agentName: '');
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey<String>('session-create')));
    await tester.pump();
    expect(created, 1, reason: '没有 agent 时创建会话置灰');
  });

  testWidgets('树状两级：置顶组在最前且不分时间桶，未置顶按今天/一周内/一月内/更早分桶',
      (WidgetTester tester) async {
    final DateTime now = DateTime.now();
    publish(
      sessions: <ChatSession>[
        session(
          'today_a',
          title: '今天的',
          updatedAt: now.millisecondsSinceEpoch,
        ),
        session(
          'pinned_a',
          title: '置顶的',
          updatedAt: now
              .subtract(const Duration(days: 300))
              .millisecondsSinceEpoch,
        ),
        session(
          'week_a',
          title: '本周的',
          updatedAt: now
              .subtract(const Duration(days: 3))
              .millisecondsSinceEpoch,
        ),
        session(
          'month_a',
          title: '月内的',
          updatedAt: now
              .subtract(const Duration(days: 20))
              .millisecondsSinceEpoch,
        ),
        session('older_a', title: '更早的'),
      ],
      currentSessionId: 'today_a',
    );
    await pumpPanel(tester);
    // 置顶走存储（右键菜单那条老路的同一处状态）
    await SessionPinStore.instance.toggle('agent_a', 'pinned_a');
    await tester.pumpAndSettle();

    Finder head(String kind, String name) =>
        find.byKey(ValueKey<String>('session-$kind-$name'));
    double top(Finder finder) => tester.getTopLeft(finder).dy;

    expect(head('group', 'pinned'), findsOneWidget);
    expect(head('group', 'unpinned'), findsOneWidget);
    expect(top(head('group', 'pinned')), lessThan(top(head('group', 'unpinned'))),
        reason: '一级按类型：置顶在前');

    // 置顶的会话挂在「置顶」这一级下面，且没有二级时间桶
    expect(
      top(find.byKey(const ValueKey<String>('session-row-pinned_a'))),
      greaterThan(top(head('group', 'pinned'))),
    );
    expect(
      top(find.byKey(const ValueKey<String>('session-row-pinned_a'))),
      lessThan(top(head('group', 'unpinned'))),
    );

    // 二级按时间：四个桶的先后固定
    final List<String> bucketNames = <String>['today', 'week', 'month', 'older'];
    for (int i = 0; i < bucketNames.length; i++) {
      expect(head('bucket', bucketNames[i]), findsOneWidget,
          reason: '${bucketNames[i]} 这一桶有会话就该出现');
      if (i > 0) {
        expect(
          top(head('bucket', bucketNames[i - 1])),
          lessThan(top(head('bucket', bucketNames[i]))),
          reason: '桶顺序：今天 → 一周内 → 一月内 → 更早',
        );
      }
    }
    // 每个会话落在自己那一桶里（同一桶内按活跃倒序）
    expect(
      top(find.byKey(const ValueKey<String>('session-row-today_a'))),
      greaterThan(top(head('bucket', 'today'))),
    );
    expect(
      top(find.byKey(const ValueKey<String>('session-row-today_a'))),
      lessThan(top(head('bucket', 'week'))),
    );
    expect(
      top(find.byKey(const ValueKey<String>('session-row-older_a'))),
      greaterThan(top(head('bucket', 'older'))),
    );
  });

  testWidgets('组标题可折叠：点一级收起它下面的全部，点二级只收那一桶',
      (WidgetTester tester) async {
    final DateTime now = DateTime.now();
    publish(
      sessions: <ChatSession>[
        session('today_a', updatedAt: now.millisecondsSinceEpoch),
        session(
          'week_a',
          updatedAt:
              now.subtract(const Duration(days: 3)).millisecondsSinceEpoch,
        ),
      ],
    );
    await pumpPanel(tester);

    Finder bucket(String name) =>
        find.byKey(ValueKey<String>('session-bucket-$name'));
    expect(bucket('today'), findsOneWidget);
    expect(bucket('week'), findsOneWidget);

    // 二级：只收「今天」这一桶
    await tester.tap(bucket('today'));
    await tester.pump();
    expect(bucket('today'), findsOneWidget, reason: '桶标题还在（否则没法再展开）');
    expect(
      find.byKey(const ValueKey<String>('session-row-today_a')),
      findsNothing,
    );
    expect(find.byKey(const ValueKey<String>('session-row-week_a')),
        findsOneWidget, reason: '别的桶不受影响');

    await tester.tap(bucket('today'));
    await tester.pump();
    expect(find.byKey(const ValueKey<String>('session-row-today_a')),
        findsOneWidget, reason: '再点一次展开回来');

    // 一级：收起「未置顶」这一组，下面所有桶与行都跟着走
    await tester.tap(
      find.byKey(const ValueKey<String>('session-group-unpinned')),
    );
    await tester.pump();
    expect(bucket('today'), findsNothing);
    expect(bucket('week'), findsNothing);
    expect(find.byKey(const ValueKey<String>('session-row-week_a')),
        findsNothing);
  });

  testWidgets('没有会话 → 说「暂无会话」，空白处仍可折叠左栏',
      (WidgetTester tester) async {
    int collapsed = 0;
    publish(sessions: const <ChatSession>[]);
    await pumpPanel(tester, onCollapse: () => collapsed++);

    expect(find.text('暂无会话'), findsOneWidget);
    await tester.tap(find.text('点击空白处折叠左栏'));
    await tester.pump();
    expect(collapsed, 1);
  });

  testWidgets('没选 agent → 提示 + 直达键；点空白处同样能折叠左栏',
      (WidgetTester tester) async {
    int opened = 0;
    int collapsed = 0;
    publish(agentId: '', agentName: '', sessions: const <ChatSession>[]);
    await pumpPanel(
      tester,
      onCollapse: () => collapsed++,
      onOpenAgentList: () => opened++,
    );

    expect(find.text('请先选择一个 Agent'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey<String>('session-pick-agent')));
    await tester.pump();
    expect(opened, 1);

    await tester.tap(find.text('点击空白处折叠左栏'));
    await tester.pump();
    expect(collapsed, 1);
  });

  testWidgets('加载失败要如实说，而不是显示「暂无会话」',
      (WidgetTester tester) async {
    publish(sessions: const <ChatSession>[], error: '核心进程不可达');
    await pumpPanel(tester);

    expect(find.textContaining('会话列表加载失败：核心进程不可达'), findsOneWidget);
    expect(find.text('暂无会话'), findsNothing);
  });

  testWidgets('「切换」把用户送去 Agent 列表', (WidgetTester tester) async {
    int opened = 0;
    publish(sessions: <ChatSession>[session('s1')]);
    await pumpPanel(tester, onOpenAgentList: () => opened++);

    await tester
        .tap(find.byKey(const ValueKey<String>('session-switch-agent')));
    // 单击与双击共用同一个手势识别器（拖动区）：要等双击超时才定案单击
    await tester.pump(const Duration(milliseconds: 400));
    expect(opened, 1);
  });

  testWidgets('锁定态（正在看临时员工的过程）：点会话 / 新建都只提示原因，不真的切',
      (WidgetTester tester) async {
    int created = 0;
    final List<String> selected = <String>[];
    publish(
      sessions: <ChatSession>[session('s1'), session('s2', title: '第二轮')],
      currentSessionId: 's1',
      locked: true,
      select: (ChatSession s) => selected.add(s.sessionId),
      create: () async => created++,
    );
    await pumpPanel(tester);

    await tester.tap(find.byKey(const ValueKey<String>('session-row-s2')));
    await tester.pump();
    expect(selected, isEmpty, reason: '锁定态不许切会话');
    expect(find.text('正在看临时员工的过程：先切回主会话再换会话'), findsOneWidget,
        reason: '只说不做：把原因讲清楚');

    await tester.tap(find.byKey(const ValueKey<String>('session-create')));
    await tester.pump();
    expect(created, 0, reason: '锁定态也不该新建（新会话等于切走了）');
  });

  testWidgets('默认会话可重命名（自动命名会改它），但菜单里没有删除',
      (WidgetTester tester) async {
    publish(
      sessions: <ChatSession>[
        session(
          'session_default',
          title: '默认会话',
          isDefaultTitle: true,
        ),
      ],
      currentSessionId: 'session_default',
    );
    await pumpPanel(tester);

    await tester.longPress(
      find.byKey(const ValueKey<String>('session-row-session_default')),
    );
    await tester.pumpAndSettle();

    expect(find.text('重命名会话'), findsOneWidget,
        reason: '默认会话必须能改回来');
    expect(find.text('删除会话'), findsNothing, reason: '默认会话仍不可删除');
  });

  testWidgets('正在工作的会话行尾有转圈标记，空闲的没有', (WidgetTester tester) async {
    publish(
      sessions: <ChatSession>[session('s1'), session('s2', title: '第二轮')],
      currentSessionId: 's1',
      workingSessionIds: <String>{'s2'},
    );
    await pumpPanel(tester);

    expect(
      find.descendant(
        of: find.byKey(const ValueKey<String>('session-row-s2')),
        matching: find.byType(CircularProgressIndicator),
      ),
      findsOneWidget,
      reason: 's2 在生成：行尾给转圈标记',
    );
    expect(
      find.descendant(
        of: find.byKey(const ValueKey<String>('session-row-s1')),
        matching: find.byType(CircularProgressIndicator),
      ),
      findsNothing,
      reason: 's1 空闲：不该有标记',
    );
  });

  testWidgets('右键菜单可置顶：置顶会话排到最前并给图钉，再点取消置顶还原',
      (WidgetTester tester) async {
    publish(
      sessions: <ChatSession>[session('s1'), session('s2', title: '第二轮')],
      currentSessionId: 's1',
    );
    await pumpPanel(tester);

    // 初始顺序：s1 在上（列表按活跃倒序发布）
    expect(
      tester.getTopLeft(find.byKey(const ValueKey<String>('session-row-s2'))).dy,
      greaterThan(
        tester.getTopLeft(find.byKey(const ValueKey<String>('session-row-s1'))).dy,
      ),
    );

    await tester.longPress(
      find.byKey(const ValueKey<String>('session-row-s2')),
    );
    await tester.pumpAndSettle();
    expect(find.text('置顶会话'), findsOneWidget);
    await tester.tap(find.text('置顶会话'));
    // showMenu 的 future 续体（真正执行 toggle）跑在弹层动画收尾之后，
    // 多泵一轮再断言，避免"续体还没落地"的假失败。
    await tester.pump();
    await tester.pumpAndSettle();

    expect(
      tester.getTopLeft(find.byKey(const ValueKey<String>('session-row-s2'))).dy,
      lessThan(
        tester.getTopLeft(find.byKey(const ValueKey<String>('session-row-s1'))).dy,
      ),
      reason: '置顶的 s2 排到最前',
    );
    expect(find.byIcon(Icons.push_pin), findsOneWidget);

    // 再置顶一次 = 取消置顶，顺序还原
    await tester.longPress(
      find.byKey(const ValueKey<String>('session-row-s2')),
    );
    await tester.pumpAndSettle();
    expect(find.text('取消置顶'), findsOneWidget);
    await tester.tap(find.text('取消置顶'));
    await tester.pump();
    await tester.pumpAndSettle();

    expect(
      tester.getTopLeft(find.byKey(const ValueKey<String>('session-row-s2'))).dy,
      greaterThan(
        tester.getTopLeft(find.byKey(const ValueKey<String>('session-row-s1'))).dy,
      ),
    );
    expect(find.byIcon(Icons.push_pin), findsNothing);
  });

  testWidgets('置顶按 agent 分键：A 的置顶不影响 B 的列表',
      (WidgetTester tester) async {
    publish(
      sessions: <ChatSession>[session('s1'), session('s2')],
      currentSessionId: 's1',
    );
    await pumpPanel(tester);
    await tester.longPress(
      find.byKey(const ValueKey<String>('session-row-s2')),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('置顶会话'));
    await tester.pump();
    await tester.pumpAndSettle();
    expect(
      tester.getTopLeft(find.byKey(const ValueKey<String>('session-row-s2'))).dy,
      lessThan(
        tester.getTopLeft(find.byKey(const ValueKey<String>('session-row-s1'))).dy,
      ),
      reason: 'A 的 s2 已置顶在最前',
    );

    // 切到另一个 agent（会话 id 相同形态，默认会话 id 甚至就叫 session_default）
    publish(
      agentId: 'agent_b',
      agentName: '另一个',
      sessions: <ChatSession>[session('s1'), session('s2')],
    );
    await tester.pumpAndSettle();
    expect(find.byIcon(Icons.push_pin), findsNothing,
        reason: 'B 的 s2 没被置顶过，不该带着 A 的置顶状态');
    expect(
      tester.getTopLeft(find.byKey(const ValueKey<String>('session-row-s2'))).dy,
      greaterThan(
        tester.getTopLeft(find.byKey(const ValueKey<String>('session-row-s1'))).dy,
      ),
    );
  });

  testWidgets('会话项之间没有分割线，悬停铺淡底色并在左侧露出 pin 键',
      (WidgetTester tester) async {
    final int justNow =
        DateTime.now().subtract(const Duration(seconds: 10)).millisecondsSinceEpoch;
    publish(
      sessions: <ChatSession>[
        session('s1', title: '第一条'),
        session('s2', title: '第二条', updatedAt: justNow),
        session('s3', title: '第三条'),
      ],
      currentSessionId: 'session_default', // 三条都不是当前会话
    );
    await pumpPanel(tester);

    expect(
      find.descendant(
        of: find.byType(SessionListPanel),
        matching: find.byType(Divider),
      ),
      findsNothing,
      reason: '用户 2026-12-06：条目之间的横线去掉',
    );

    final Finder s2 = find.byKey(const ValueKey<String>('session-row-s2'));
    final Finder s2Pin =
        find.byKey(const ValueKey<String>('session-pin-s2'));
    final ColorScheme cs = Theme.of(tester.element(s2)).colorScheme;

    // 行底色取自行内 Container 的 decoration（InkWell 自己不再铺 hover 层）
    Color? rowFill() {
      final Iterable<Container> boxes = tester.widgetList<Container>(
        find.descendant(of: s2, matching: find.byType(Container)),
      );
      for (final Container c in boxes) {
        final Decoration? d = c.decoration;
        if (d is BoxDecoration && d.color != null) return d.color;
      }
      return null;
    }

    expect(rowFill(), isNull, reason: '没悬停：不铺底色');
    expect(s2Pin, findsNothing, reason: '没悬停且没置顶：左侧不显示 pin 键');
    final double idleTitleLeft = tester.getTopLeft(find.text('第二条')).dx;
    expect(
      find.descendant(of: s2, matching: find.byIcon(Icons.chat_bubble_outline)),
      findsNothing,
      reason: '会话标识图标已被 pin 键取代',
    );

    final TestGesture mouse =
        await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: Offset.zero);
    addTearDown(mouse.removePointer);
    await mouse.moveTo(tester.getCenter(s2));
    await tester.pump();

    expect(
      rowFill(),
      cs.primaryContainer.withValues(alpha: 0.18),
      reason: '悬停：铺一档淡底色接应',
    );
    expect(s2Pin, findsOneWidget, reason: '悬停：左侧露出 pin 键');
    expect(
      tester.widget<IconButton>(s2Pin).tooltip,
      '置顶会话',
    );
    expect(
      find.descendant(of: s2Pin, matching: find.byIcon(Icons.push_pin_outlined)),
      findsOneWidget,
      reason: '未置顶：空心图钉',
    );
    // pin 键是"插进来"的，不是常驻占位：标题随之后移（用户 2026-12-06 的口径）
    expect(
      tester.getTopLeft(find.text('第二条')).dx,
      greaterThan(idleTitleLeft),
      reason: '悬停后标题右移让位给 pin 键',
    );

    await mouse.moveTo(Offset.zero);
    await tester.pump();
    expect(rowFill(), isNull, reason: '移开：底色收回');
    expect(s2Pin, findsNothing, reason: '移开：pin 键收回');
    expect(
      tester.getTopLeft(find.text('第二条')).dx,
      idleTitleLeft,
      reason: '移开：标题回到原位',
    );
  });

  testWidgets('已置顶的行常驻实心 pin 键，点一下取消置顶',
      (WidgetTester tester) async {
    publish(
      sessions: <ChatSession>[
        session('s1', title: '第一条'),
        session('s2', title: '第二条'),
      ],
      currentSessionId: 's1',
    );
    // 先把 s2 置顶（右键菜单这条老路仍在）
    await pumpPanel(tester);
    await tester.longPress(find.byKey(const ValueKey<String>('session-row-s2')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('置顶会话'));
    await tester.pump();
    await tester.pumpAndSettle();

    final Finder s2 = find.byKey(const ValueKey<String>('session-row-s2'));
    final Finder s2Pin =
        find.byKey(const ValueKey<String>('session-pin-s2'));
    expect(s2Pin, findsOneWidget, reason: '已置顶：pin 键常驻（不用悬停）');
    expect(
      find.descendant(of: s2Pin, matching: find.byIcon(Icons.push_pin)),
      findsOneWidget,
      reason: '已置顶：实心图钉',
    );
    expect(
      tester.getTopLeft(s2).dy,
      lessThan(
        tester.getTopLeft(find.byKey(const ValueKey<String>('session-row-s1'))).dy,
      ),
      reason: '置顶后排到最前',
    );

    // 点左侧 pin 键 → 取消置顶（同一个动作的第二个入口）
    await tester.tap(s2Pin);
    await tester.pump();
    await tester.pumpAndSettle();
    expect(
      find.byIcon(Icons.push_pin),
      findsNothing,
      reason: '取消置顶后不再有实心图钉',
    );
    expect(
      tester.getTopLeft(find.byKey(const ValueKey<String>('session-row-s2'))).dy,
      greaterThan(
        tester.getTopLeft(find.byKey(const ValueKey<String>('session-row-s1'))).dy,
      ),
      reason: '取消置顶后顺序还原',
    );
  });

  testWidgets('当前会话只靠更亮一档底色标出来，文字不变色不加粗',
      (WidgetTester tester) async {
    publish(
      sessions: <ChatSession>[
        session('s1', title: '当前'),
        session('s2', title: '别的'),
      ],
      currentSessionId: 's1',
    );
    await pumpPanel(tester);

    final ColorScheme cs =
        Theme.of(tester.element(find.byType(SessionListPanel))).colorScheme;
    final Finder current =
        find.byKey(const ValueKey<String>('session-row-s1'));
    final Finder other = find.byKey(const ValueKey<String>('session-row-s2'));
    final Text currentTitle = tester.widget<Text>(
      find.descendant(of: current, matching: find.text('当前')),
    );
    final Text otherTitle = tester.widget<Text>(
      find.descendant(of: other, matching: find.text('别的')),
    );
    // 用户 2026-12-06：「不做文本高亮了吧（有背景即可）」
    expect(currentTitle.style!.color, cs.onSurface, reason: '文字不变主色');
    expect(currentTitle.style!.fontWeight, FontWeight.normal,
        reason: '文字不加粗');
    expect(currentTitle.style!.color, otherTitle.style!.color,
        reason: '当前会话与别的行文字同一档');
    expect(currentTitle.style!.fontWeight, otherTitle.style!.fontWeight,
        reason: '当前会话与别的行字重同一档');

    final Iterable<Color?> fills = tester
        .widgetList<Container>(
          find.descendant(of: current, matching: find.byType(Container)),
        )
        .map((Container c) => c.decoration is BoxDecoration
            ? (c.decoration! as BoxDecoration).color
            : c.color);
    expect(
      fills,
      contains(cs.primaryContainer.withValues(alpha: 0.40)),
      reason: '当前会话靠那一档更亮的底色标出来',
    );
  });

  group('SessionListBridge', () {
    test('内容没变不通知（中栏每帧都会发布一次）', () {
      int notified = 0;
      void onChange() => notified++;
      SessionListBridge.instance.addListener(onChange);
      addTearDown(() => SessionListBridge.instance.removeListener(onChange));

      publish(sessions: <ChatSession>[session('s1', title: 'A')]);
      publish(sessions: <ChatSession>[session('s1', title: 'A')]);
      expect(notified, 1, reason: '同样的快照只通知一次');

      publish(sessions: <ChatSession>[session('s1', title: 'B')]);
      expect(notified, 2, reason: '标题变了要通知');
    });

    test('工作中集合变了要通知（左栏的"工作中"标记靠它刷新）', () {
      int notified = 0;
      void onChange() => notified++;
      SessionListBridge.instance.addListener(onChange);
      addTearDown(() => SessionListBridge.instance.removeListener(onChange));

      publish(sessions: <ChatSession>[session('s1')]);
      publish(
        sessions: <ChatSession>[session('s1')],
        workingSessionIds: <String>{'s1'},
      );
      expect(notified, 2, reason: '会话开始工作要通知');
      publish(
        sessions: <ChatSession>[session('s1')],
        workingSessionIds: <String>{'s1'},
      );
      expect(notified, 2, reason: '同样的快照只通知一次');
    });

    test('旧实例的 release 清不掉新实例的发布（owner 身份校验）', () {
      publish(owner: 'old', sessions: <ChatSession>[session('s1')]);
      publish(owner: 'new', sessions: <ChatSession>[session('s1')]);

      SessionListBridge.instance.release('old');
      expect(SessionListBridge.instance.owner, 'new');
      expect(SessionListBridge.instance.sessions.length, 1);

      SessionListBridge.instance.release('new');
      expect(SessionListBridge.instance.owner, isNull);
      expect(SessionListBridge.instance.hasAgent, isFalse);
      expect(SessionListBridge.instance.sessions, isEmpty);
    });

    test('操作转交中栏：新发布方接管回调', () async {
      final List<String> log = <String>[];
      publish(
        owner: 'old',
        select: (ChatSession s) => log.add('old:${s.sessionId}'),
      );
      publish(
        owner: 'new',
        select: (ChatSession s) => log.add('new:${s.sessionId}'),
        create: () async => log.add('new:create'),
      );

      SessionListBridge.instance.selectSession(session('s9'));
      SessionListBridge.instance.createSession();
      await Future<void>.delayed(Duration.zero);

      expect(log, <String>['new:s9', 'new:create']);
    });
  });
}
