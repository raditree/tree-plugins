import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:tree_ui_default/ui/models/message.dart';
import 'package:tree_ui_default/ui/theme_service.dart';
import 'package:tree_ui_default/ui/widgets/message_list.dart';
import 'package:tree_ui_default/ui/widgets/welcome_mark.dart';

import 'support/message_feed_test_utils.dart';

/// 中栏空态标识（**用户 2026-10-04 定稿「C7」**）的回归测试。
///
/// 口径：主题色的**纯样式**字标——TREE 大写宽字距 w800 + 主色渐变 + HUD 三段线；
/// 不引资源、不动 pubspec，颜色全部随 [ColorScheme]。
/// 用户 2026-12-11：「去掉『你好，欢迎使用』字样」——字标下那行问候已撤，这里钉住
/// "它不会再出现"。
/// "什么时候显示它"（只在确实加载完且真的没有消息时）由
/// test/message_panel_agent_switch_test.dart 钉住；空态整体版式的比例口径见
/// test/empty_state_layout_test.dart；这里只钉**长什么样**，以及与 MessageList 的
/// 接线（空表 + 加载完 ⇒ 就是它；加载中 ⇒ 不许出现）。
void main() {
  Future<void> pumpMark(WidgetTester tester, ThemeData theme) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: theme,
        home: const Scaffold(body: Center(child: WelcomeMark())),
      ),
    );
    await tester.pump();
  }

  testWidgets('① 字标 = 大写 TREE + w800 + 宽字距（几何取自公开常量）',
      (WidgetTester tester) async {
    await pumpMark(tester, ThemeData.dark());

    final Text t = tester.widget<Text>(find.byKey(WelcomeMark.wordmarkKey));
    expect(t.data, WelcomeMark.wordmark);
    expect(t.data, 'TREE', reason: '大写是版式的一部分');
    expect(t.style!.fontWeight, FontWeight.w800, reason: '单薄感靠字重 + 字距压掉');
    expect(t.style!.fontSize, WelcomeMark.wordmarkFontSize);
    expect(t.style!.letterSpacing, WelcomeMark.wordmarkLetterSpacing);
    expect(find.text('你好，欢迎使用'), findsNothing,
        reason: '用户 2026-12-11：那行问候撤掉了');
    expect(tester.takeException(), isNull);
  });

  testWidgets('② 字是渐变的：ShaderMask + srcIn（不是纯色字）',
      (WidgetTester tester) async {
    await pumpMark(tester, ThemeData.dark());

    final Finder mask = find.byType(ShaderMask);
    expect(mask, findsOneWidget);
    expect(tester.widget<ShaderMask>(mask).blendMode, BlendMode.srcIn);
    final Text t = tester.widget<Text>(find.byKey(WelcomeMark.wordmarkKey));
    expect(t.style!.color, Colors.white,
        reason: 'ShaderMask 只吃 alpha，底字给白色，颜色由渐变决定');
  });

  testWidgets('③ HUD 三段线：整体宽度 = 2×侧段 + 中段 + 2×缺口，中段比两侧亮',
      (WidgetTester tester) async {
    await pumpMark(tester, ThemeData.dark());

    expect(tester.getSize(find.byKey(WelcomeMark.ruleKey)).width,
        WelcomeMark.ruleWidth);

    final List<BoxDecoration> decos = tester
        .widgetList<Container>(find.descendant(
          of: find.byKey(WelcomeMark.ruleKey),
          matching: find.byType(Container),
        ))
        .map((Container c) => c.decoration! as BoxDecoration)
        .toList();
    expect(decos.length, 3, reason: '三段（两处缺口是空白，不是第四段）');
    expect(decos[1].color, isNot(decos[0].color), reason: '中段比两侧亮');
    expect(decos[0].color, decos[2].color, reason: '两侧同色');
    expect(decos[1].borderRadius, isNotNull);
  });

  test('④ 渐变随主题：起点是主色，终点由主色派生（主题色可换后不再写死像素）', () {
    const ColorScheme dark = ColorScheme.dark(primary: Color(0xFF00FF8C));
    const ColorScheme light = ColorScheme.light(primary: Color(0xFF00904A));

    expect(WelcomeMark.gradientOf(dark).first, dark.primary);
    expect(WelcomeMark.gradientOf(light).first, light.primary);
    // 终点从主色派生（选豆沙绿/薄荷绿/自定义时渐变跟着走），不再是写死的品牌字面量；
    // 默认荧光绿下算出的尾色与原手写色板基本一致（由 theme_accent_test 单独钉）。
    expect(WelcomeMark.gradientOf(dark).last, ThemeService.deriveDeep(dark.primary));
    expect(
        WelcomeMark.gradientOf(light).last, ThemeService.deriveMidGreen(light.primary));
  });

  testWidgets('⑤ 不许回到底层 emoji（平台彩色，染不上主题色）',
      (WidgetTester tester) async {
    await pumpMark(tester, ThemeData.dark());

    expect(find.text('👋'), findsNothing);
    expect(find.textContaining('欢迎使用'), findsNothing,
        reason: '用户 2026-12-11：问候行整条撤掉，任何形态都不该回来');
  });

  testWidgets('⑥ 接进真实中栏空态：空表 + 加载完 ⇒ 显示的就是它',
      (WidgetTester tester) async {
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(body: MessageList(feed: feedOf(const <ChatMessage?>[]))),
    ));
    await tester.pump();

    expect(find.byType(WelcomeMark), findsOneWidget);
    expect(find.text('你好，欢迎使用'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('⑦ 加载中不显示它（渲染骨架，不闪空态）', (WidgetTester tester) async {
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: MessageList(feed: feedOf(const <ChatMessage?>[]), loading: true),
      ),
    ));
    await tester.pump();

    expect(find.byType(WelcomeMark), findsNothing);
  });
}
