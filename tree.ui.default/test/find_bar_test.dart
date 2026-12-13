import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:tree_ui_default/ui/widgets/find_bar.dart';

/// 插座⑦的 UI 半身：查找 / 替换条（**纯受控控件**）。
///
/// 这里只钉"条子自己"的口径：计数文案、上下跳、替换键的可用性、Esc 关闭、
/// 区分大小写开关的呈现。真正的"在文本里找 / 替换"在查看器里（它持有文档），
/// 见 test/file_editor_test.dart 的查找接线用例。
void main() {
  Future<void> pumpBar(
    WidgetTester tester, {
    int current = 1,
    int total = 3,
    bool hasQuery = true,
    bool replaceMode = false,
    bool canReplace = false,
    String replaceDisabledReason = '',
    bool caseSensitive = false,
    ValueChanged<String>? onQueryChanged,
    VoidCallback? onNext,
    VoidCallback? onPrevious,
    VoidCallback? onClose,
    ValueChanged<String>? onReplaceOne,
    ValueChanged<String>? onReplaceAll,
    VoidCallback? onToggleReplaceMode,
    VoidCallback? onToggleCaseSensitive,
  }) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Column(
            children: <Widget>[
              FindBar(
                currentCount: current,
                totalCount: total,
                hasQuery: hasQuery,
                onQueryChanged: onQueryChanged ?? (String _) {},
                onNext: onNext ?? () {},
                onPrevious: onPrevious ?? () {},
                onClose: onClose ?? () {},
                replaceMode: replaceMode,
                canReplace: canReplace,
                replaceDisabledReason: replaceDisabledReason,
                onReplaceOne: onReplaceOne,
                onReplaceAll: onReplaceAll,
                onToggleReplaceMode: onToggleReplaceMode,
                caseSensitive: caseSensitive,
                onToggleCaseSensitive: onToggleCaseSensitive,
              ),
            ],
          ),
        ),
      ),
    );
    await tester.pump();
  }

  String countText(WidgetTester tester) => tester
      .widget<Text>(find.byKey(const ValueKey<String>('find-bar-count')))
      .data!;

  group('命中计数', () {
    testWidgets('还没输入时计数位是空的；有命中显示 当前/总数', (WidgetTester tester) async {
      await pumpBar(tester, current: 0, total: 0, hasQuery: false);
      expect(countText(tester), '', reason: '还没输入查询词，计数位留空');
      await pumpBar(tester, current: 2, total: 7);
      expect(countText(tester), '2/7');
    });

    testWidgets('总共 0 条 ⇒ 写「无匹配」而不是 0/0', (WidgetTester tester) async {
      await pumpBar(tester, current: 0, total: 0);
      expect(countText(tester), '无匹配');
    });

    testWidgets('输入之后没有匹配 ⇒ 也写「无匹配」，且计数用 error 色', (
      WidgetTester tester,
    ) async {
      await pumpBar(tester, current: 0, total: 0);
      expect(countText(tester), '无匹配');
      final Text count = tester.widget<Text>(
        find.byKey(const ValueKey<String>('find-bar-count')),
      );
      final ColorScheme cs = Theme.of(
        tester.element(find.byType(FindBar)),
      ).colorScheme;
      expect(count.style?.color, cs.error);
    });
  });

  group('上下跳', () {
    testWidgets('有命中时两颗键都点得动，并按次回调', (WidgetTester tester) async {
      int next = 0;
      int prev = 0;
      await pumpBar(
        tester,
        onNext: () => next++,
        onPrevious: () => prev++,
      );
      await tester.tap(find.byTooltip('下一个匹配（Enter）'));
      await tester.tap(find.byTooltip('上一个匹配（Shift+Enter）'));
      await tester.pump();
      expect(next, 1);
      expect(prev, 1);
    });

    testWidgets('没有命中时两颗键置灰（点不动，也不回调）', (WidgetTester tester) async {
      int next = 0;
      await pumpBar(tester, current: 0, total: 0, onNext: () => next++);
      await tester.tap(find.byTooltip('下一个匹配（Enter）'));
      await tester.pump();
      expect(next, 0, reason: '没有命中时"下一个"没有意义，不该回调');
    });
  });

  group('替换行', () {
    testWidgets('替换模式下才出现替换框与两颗键', (WidgetTester tester) async {
      await pumpBar(tester);
      expect(find.byKey(const ValueKey<String>('find-bar-replace')), findsNothing);
      await pumpBar(tester, replaceMode: true);
      expect(
        find.byKey(const ValueKey<String>('find-bar-replace')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('find-bar-replace-one')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('find-bar-replace-all')),
        findsOneWidget,
      );
    });

    testWidgets('canReplace=false ⇒ 两颗键置灰，tooltip 写原因', (WidgetTester tester) async {
      int one = 0;
      int all = 0;
      await pumpBar(
        tester,
        replaceMode: true,
        canReplace: false,
        replaceDisabledReason: '文件较大，只预览了前一段：替换会把文件截短',
        onReplaceOne: (String _) => one++,
        onReplaceAll: (String _) => all++,
      );
      await tester.tap(find.byKey(const ValueKey<String>('find-bar-replace-one')));
      await tester.tap(find.byKey(const ValueKey<String>('find-bar-replace-all')));
      await tester.pump();
      expect(one, 0);
      expect(all, 0);
      expect(
        find.byTooltip('文件较大，只预览了前一段：替换会把文件截短'),
        findsNWidgets(2),
        reason: '两颗键都要说原因，不是只给一颗',
      );
    });

    testWidgets('canReplace=true ⇒ 替换掉当前一处，回传替换词', (WidgetTester tester) async {
      String? replacedWith;
      await pumpBar(
        tester,
        replaceMode: true,
        canReplace: true,
        onReplaceOne: (String value) => replacedWith = value,
      );
      await tester.enterText(
        find.byKey(const ValueKey<String>('find-bar-replace')),
        '新词',
      );
      await tester.tap(find.byKey(const ValueKey<String>('find-bar-replace-one')));
      await tester.pump();
      expect(replacedWith, '新词');
    });

    testWidgets('全部替换把替换词回传一次', (WidgetTester tester) async {
      String? all;
      await pumpBar(
        tester,
        replaceMode: true,
        canReplace: true,
        onReplaceAll: (String value) => all = value,
      );
      await tester.enterText(
        find.byKey(const ValueKey<String>('find-bar-replace')),
        'X',
      );
      await tester.tap(find.byKey(const ValueKey<String>('find-bar-replace-all')));
      await tester.pump();
      expect(all, 'X');
    });
  });

  group('别的入口', () {
    testWidgets('关闭键回调一次', (WidgetTester tester) async {
      int closed = 0;
      await pumpBar(tester, onClose: () => closed++);
      await tester.tap(find.byTooltip('关闭（Esc）'));
      await tester.pump();
      expect(closed, 1);
    });

    testWidgets('查找框里按 Esc ⇒ 走关闭（不用外面再挂一层快捷键）', (
      WidgetTester tester,
    ) async {
      int closed = 0;
      await pumpBar(tester, onClose: () => closed++);
      await tester.tap(find.byKey(const ValueKey<String>('find-bar-query')));
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      expect(closed, 1);
    });

    testWidgets('区分大小写是开关态：active 时图标用主色，点它回调', (
      WidgetTester tester,
    ) async {
      int toggled = 0;
      await pumpBar(
        tester,
        caseSensitive: true,
        onToggleCaseSensitive: () => toggled++,
      );
      final Icon icon = tester.widget<Icon>(
        find.descendant(
          of: find.byTooltip('区分大小写：开'),
          matching: find.byType(Icon),
        ),
      );
      final ColorScheme cs = Theme.of(
        tester.element(find.byType(FindBar)),
      ).colorScheme;
      expect(icon.color, cs.primary);
      await tester.tap(find.byTooltip('区分大小写：开'));
      await tester.pump();
      expect(toggled, 1);
    });

    testWidgets('替换开关那颗键回调（Ctrl+H 与它同一件事）', (WidgetTester tester) async {
      int toggled = 0;
      await pumpBar(tester, onToggleReplaceMode: () => toggled++);
      await tester.tap(find.byTooltip('替换（Ctrl+H）'));
      await tester.pump();
      expect(toggled, 1);
    });

    testWidgets('Enter 在查找框里 = 下一条', (WidgetTester tester) async {
      int next = 0;
      await pumpBar(tester, onNext: () => next++);
      await tester.tap(find.byKey(const ValueKey<String>('find-bar-query')));
      await tester.pump();
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pump();
      expect(next, 1);
    });
  });
}
