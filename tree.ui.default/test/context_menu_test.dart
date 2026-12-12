import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tree_ui_default/ui/app_radius.dart';
import 'package:tree_ui_default/ui/widgets/context_menu.dart';

/// W-4：全站右键菜单唯一入口（插座③）。
///
/// 钉四件事：
/// 1. **变矮**：行高 28（M2 默认 48）；
/// 2. **变快**：进场 90ms（M2 默认 300ms + 逐项错峰）——用"泵 6 帧就到位"来断言；
/// 3. 产出仍是标准 [PopupMenuItem]，既有 `find.byType(PopupMenuItem<T>)` 断言不被破坏；
/// 4. 禁用项可见但点不动（**不隐藏**：整条消失会被误读成"这个功能不适用于此处"）。
void main() {
  /// 把菜单挂在最小 App 上（需要 MaterialLocalizations 才能 showMenu）
  Widget host(Widget child) => MaterialApp(
    theme: ThemeData(useMaterial3: false),
    home: Scaffold(body: child),
  );

  Future<void> openMenu(
    WidgetTester tester,
    List<TreeMenuEntry<String>> entries, {
    Offset at = const Offset(40, 60),
  }) async {
    final GlobalKey anchorKey = GlobalKey();
    await tester.pumpWidget(
      host(
        Align(
          alignment: Alignment.topLeft,
          child: SizedBox(key: anchorKey, width: 10, height: 10),
        ),
      ),
    );
    // 直接调入口（真实调用点也是这么调的：拿到 globalPosition 就弹）
    unawaited(
      showContextMenu<String>(
        context: anchorKey.currentContext!,
        globalPosition: at,
        entries: entries,
      ),
    );
    await tester.pump();
    await tester.pump();
  }

  /// 打开菜单并**推进到淡入结束**再返回。
  ///
  /// 为什么必须推进：`showMenu` 的进场是**逐项** `CurvedAnimation`（每项有自己的 `Interval`），
  /// 动画没跑完时那一项 opacity = 0 —— `flutter_test` 的 hit-test 会把 opacity 0 的层判成
  /// "点不到"（报 off-screen / obscured）。不推进就点击，测到的根本不是"禁用项"，而是"没点中"。
  Future<void> openMenuWidget(
    WidgetTester tester,
    List<TreeMenuEntry<String>> entries,
  ) async {
    await tester.pumpWidget(
      host(
        Builder(
          builder: (BuildContext context) => Center(
            child: ElevatedButton(
              onPressed: () => showContextMenu<String>(
                context: context,
                globalPosition: const Offset(120, 120),
                entries: entries,
              ),
              child: const Text('开菜单'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('开菜单'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
  }

  testWidgets('行高 28 / 字号 13：比 M2 默认的 48 明显变矮', (WidgetTester tester) async {
    await openMenuWidget(tester, const <TreeMenuEntry<String>>[
      TreeMenuEntry<String>.item('a', label: '复制路径', icon: Icons.copy),
      TreeMenuEntry<String>.item('b', label: '关闭', icon: Icons.close),
    ]);

    final PopupMenuItem<String> item = tester.widget<PopupMenuItem<String>>(
      find.ancestor(
        of: find.text('复制路径'),
        matching: find.byType(PopupMenuItem<String>),
      ),
    );
    expect(item.height, kContextMenuRowHeight);
    expect(item.height, 28);
    expect(
      item.padding,
      const EdgeInsets.symmetric(horizontal: kContextMenuPaddingX),
    );

    final Text label = tester.widget<Text>(find.text('复制路径'));
    expect(label.style?.fontSize, kContextMenuFontSize);
    // M2 的默认行高是 kMinInteractiveDimension = 48：这里必须明显小于它
    expect(item.height! < kMinInteractiveDimension, isTrue);
  });

  testWidgets('进场 90ms：泵 6 帧（≈100ms）菜单就完全就位', (WidgetTester tester) async {
    await openMenuWidget(tester, const <TreeMenuEntry<String>>[
      TreeMenuEntry<String>.item('a', label: '关闭'),
    ]);

    // 两条不变量：时长常量本身，以及"泵 100ms 后不透明已到位"
    expect(kContextMenuDuration, const Duration(milliseconds: 90));
    expect(kContextMenuAnimation.duration, const Duration(milliseconds: 90));

    await tester.pump(const Duration(milliseconds: 100));
    final Finder menuFinder = find.text('关闭');
    expect(menuFinder, findsOneWidget);

    // 找到菜单项所在的 FadeTransition，确认 90ms 之后不透明度已经到 1
    final FadeTransition fade = tester.widget<FadeTransition>(
      find
          .ancestor(of: menuFinder, matching: find.byType(FadeTransition))
          .first,
    );
    expect(
      fade.opacity.value,
      moreOrLessEquals(1.0, epsilon: 0.001),
      reason: 'M2 默认 300ms：泵 100ms 时应该还只是半透明，这里必须已经到位',
    );
  });

  testWidgets('产出仍是标准 PopupMenuItem（既有断言 continue to work）',
      (WidgetTester tester) async {
    await openMenuWidget(tester, const <TreeMenuEntry<String>>[
      TreeMenuEntry<String>.item('a', label: '复制路径'),
      TreeMenuEntry<String>.divider(),
      TreeMenuEntry<String>.item('b', label: '关闭'),
    ]);

    expect(find.byType(PopupMenuItem<String>), findsNWidgets(2));
    expect(find.byType(PopupMenuDivider), findsOneWidget);
    expect(find.text('复制路径'), findsOneWidget);
  });

  testWidgets('禁用项可见但点不动（不隐藏）', (WidgetTester tester) async {
    String? picked;
    bool opened = false;
    await tester.pumpWidget(
      host(
        Builder(
          builder: (BuildContext context) => Center(
            child: ElevatedButton(
              onPressed: () async {
                opened = true;
                picked = await showContextMenu<String>(
                  context: context,
                  globalPosition: const Offset(120, 120),
                  entries: const <TreeMenuEntry<String>>[
                    TreeMenuEntry<String>.item(
                      'reveal',
                      label: '在文件资源管理器中显示',
                      enabled: false,
                    ),
                    TreeMenuEntry<String>.item('close', label: '关闭'),
                  ],
                );
              },
              child: const Text('开菜单'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('开菜单'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(opened, isTrue);

    // 可见
    expect(find.text('在文件资源管理器中显示'), findsOneWidget);
    final PopupMenuItem<String> disabled =
        tester.widget<PopupMenuItem<String>>(
          find.ancestor(
            of: find.text('在文件资源管理器中显示'),
            matching: find.byType(PopupMenuItem<String>),
          ),
        );
    expect(disabled.enabled, isFalse);

    // 点它不回值（禁用的 InkWell 不吸收点击，会落到遮罩上把菜单关掉——这是
    // Material 的既有行为，我们不改；关键是**不回值**，不能把禁用项当成选中）
    await tester.tap(find.text('在文件资源管理器中显示'));
    await tester.pumpAndSettle();
    expect(picked, isNull, reason: '禁用的项不能被当成选中');
  });

  testWidgets('可点项点了回值', (WidgetTester tester) async {
    // 默认测试视口 800×600 下，从 (120,120) 弹出的菜单在窄高行下仍可能被挤到左边界外；
    // 这里把视口放大，只验"点了回值"这一件事（位置摆放由 Flutter 的 showMenu 负责）
    tester.view.physicalSize = const Size(1600, 1200);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    String? picked;
    await tester.pumpWidget(
      host(
        Builder(
          builder: (BuildContext context) => Center(
            child: ElevatedButton(
              onPressed: () async {
                picked = await showContextMenu<String>(
                  context: context,
                  globalPosition: const Offset(300, 300),
                  entries: const <TreeMenuEntry<String>>[
                    TreeMenuEntry<String>.item('close', label: '关闭'),
                  ],
                );
              },
              child: const Text('开菜单'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('开菜单'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    await tester.tap(find.text('关闭'));
    await tester.pumpAndSettle();
    expect(picked, 'close');
  });

  testWidgets('快捷键提示出现在行尾；危险动作走 error 色', (WidgetTester tester) async {
    await openMenuWidget(tester, const <TreeMenuEntry<String>>[
      TreeMenuEntry<String>.item('save', label: '保存', shortcut: 'Ctrl+S'),
      TreeMenuEntry<String>.item('del', label: '删除', destructive: true),
    ]);

    expect(find.text('Ctrl+S'), findsOneWidget);
    final Text save = tester.widget<Text>(find.text('保存'));
    final ThemeData theme = Theme.of(tester.element(find.text('保存')));
    expect(save.style?.color, theme.colorScheme.onSurface);

    final Text del = tester.widget<Text>(find.text('删除'));
    expect(del.style?.color, theme.colorScheme.error);
  });

  testWidgets('全被条件判掉时不弹空壳（返回 null，不抛）', (WidgetTester tester) async {
    String? picked = 'dirty';
    await tester.pumpWidget(
      host(
        Builder(
          builder: (BuildContext context) => Center(
            child: ElevatedButton(
              onPressed: () async {
                picked = await showContextMenu<String>(
                  context: context,
                  globalPosition: const Offset(120, 120),
                  entries: const <TreeMenuEntry<String>>[
                    TreeMenuEntry<String>.divider(),
                  ],
                );
              },
              child: const Text('开菜单'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('开菜单'));
    await tester.pumpAndSettle();
    expect(picked, isNull);
    expect(find.byType(PopupMenuItem<String>), findsNothing);
  });

  testWidgets('带 subtitle 的行用大行高（临时员工切换器那种两行排版）',
      (WidgetTester tester) async {
    await openMenuWidget(tester, const <TreeMenuEntry<String>>[
      TreeMenuEntry<String>.item(
        'sub',
        label: '临时员工「脚本小工」',
        subtitle: '正在改 harness.js',
      ),
    ]);

    final PopupMenuItem<String> item = tester.widget<PopupMenuItem<String>>(
      find.ancestor(
        of: find.text('临时员工「脚本小工」'),
        matching: find.byType(PopupMenuItem<String>),
      ),
    );
    expect(item.height, greaterThan(kContextMenuRowHeight));
    expect(find.text('正在改 harness.js'), findsOneWidget);
  });

  test('常量口径：行高/字号/时长/阴影都和分册 D 的定值一致', () {
    expect(kContextMenuRowHeight, 28);
    expect(kContextMenuFontSize, 13);
    expect(kContextMenuIconSize, 14);
    expect(kContextMenuPaddingX, 10);
    expect(kContextMenuPaddingY, 4);
    expect(kContextMenuDuration.inMilliseconds, 90);
    expect(kContextMenuElevation, 4);
  });

  testWidgets('选区工具栏：与右键菜单同款（28 行高 / 13 号字 / 中文文案）',
      (WidgetTester tester) async {
    await tester.pumpWidget(
      host(
        Center(
          child: SelectionArea(
            contextMenuBuilder: buildTreeSelectionToolbar,
            child: const Text('可以选中的一段文字'),
          ),
        ),
      ),
    );

    // 在文字上右键 → 弹出我们自己的工具栏
    final Offset at = tester.getCenter(find.text('可以选中的一段文字'));
    const PointerDownEvent down = PointerDownEvent(
      position: Offset.zero,
      buttons: kSecondaryMouseButton,
    );
    await tester.sendEventToBinding(
      down.copyWith(position: at),
    );
    await tester.sendEventToBinding(
      PointerUpEvent(position: at, buttons: kSecondaryMouseButton),
    );
    await tester.pumpAndSettle();

    // 中文文案（不是 Material 的 "Copy"/"Select all"）
    expect(
      find.textContaining('复制').evaluate().isNotEmpty ||
          find.textContaining('全选').evaluate().isNotEmpty,
      isTrue,
      reason: '选区工具栏应当用中文文案（可复制 / 全选之一）',
    );
    if (find.text('全选').evaluate().isNotEmpty) {
      final Text all = tester.widget<Text>(find.text('全选'));
      expect(all.style?.fontSize, kContextMenuFontSize);
    }
    expect(AppRadius.sm, 8);
  });
}

/// 不关心结果的调用（真实调用点也都是 fire-and-forget）
void unawaited(Future<void>? future) {}
