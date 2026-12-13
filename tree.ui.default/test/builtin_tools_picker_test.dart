import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:tree_ui_default/ui/widgets/builtin_tools_picker.dart';

/// **内置工具多选**（B2 的界面侧）：白名单、勾选顺序、chat 协议下的降级提示。
///
/// 这个 widget 刻意独立于设置页（设置页正由别人改）：接线只需要一行
/// `BuiltinToolsPicker(value: model.builtinTools, protocol: model.protocol,
/// onChanged: (tools) => patch(builtin_tools: tools))`。
void main() {
  /// 受控组件的宿主：持有 value 并在 onChanged 时重建（与设置页的用法一致）。
  Future<_Host> pumpPicker(
    WidgetTester tester, {
    List<String> value = const <String>[],
    String protocol = 'responses',
    bool enabled = true,
    bool dense = false,
  }) async {
    final _Host host = _Host(value);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: StatefulBuilder(
              builder: (BuildContext context, StateSetter setState) {
                return BuiltinToolsPicker(
                  value: host.value,
                  protocol: protocol,
                  enabled: enabled,
                  dense: dense,
                  onChanged: (List<String> next) {
                    setState(() => host.value = next);
                    host.changes.add(next);
                  },
                );
              },
            ),
          ),
        ),
      ),
    );
    return host;
  }

  FilterChip chipOf(WidgetTester tester, String type) =>
      tester.widget<FilterChip>(
        find.byKey(ValueKey<String>('builtin-tool-$type')),
      );

  testWidgets('只列白名单五项，不含 computer（B3 不做）', (WidgetTester tester) async {
    await pumpPicker(tester);
    expect(kBuiltinToolChoices.map((BuiltinToolChoice c) => c.type), <String>[
      'web_search',
      'file_search',
      'code_interpreter',
      'image_generation',
      'mcp',
    ]);
    for (final BuiltinToolChoice choice in kBuiltinToolChoices) {
      expect(
        find.byKey(ValueKey<String>('builtin-tool-${choice.type}')),
        findsOneWidget,
      );
    }
    expect(
      find.byKey(const ValueKey<String>('builtin-tool-computer')),
      findsNothing,
      reason: 'computer 需要动作回放（B3 明确不做），不能出现在界面上',
    );
  });

  testWidgets('勾选：onChanged 收到保持顺序的白名单值', (WidgetTester tester) async {
    final _Host host = await pumpPicker(tester);

    await tester.tap(
      find.byKey(const ValueKey<String>('builtin-tool-web_search')),
    );
    await tester.pump();
    expect(host.changes.last, <String>['web_search']);
    expect(host.value, <String>['web_search']);

    // 再勾一个 ⇒ 追加在后面（勾选顺序 = 发给端点的顺序）
    await tester.tap(
      find.byKey(const ValueKey<String>('builtin-tool-file_search')),
    );
    await tester.pump();
    expect(host.changes.last, <String>['web_search', 'file_search']);
    expect(chipOf(tester, 'web_search').selected, isTrue);
    expect(chipOf(tester, 'file_search').selected, isTrue);
  });

  testWidgets('受控：value 变了界面跟着变，取消勾选把它从列表里去掉',
      (WidgetTester tester) async {
    final _Host host = await pumpPicker(
      tester,
      value: <String>['web_search', 'file_search'],
    );
    expect(chipOf(tester, 'web_search').selected, isTrue);
    expect(chipOf(tester, 'file_search').selected, isTrue);
    expect(chipOf(tester, 'mcp').selected, isFalse);

    // 取消 file_search
    await tester.tap(
      find.byKey(const ValueKey<String>('builtin-tool-file_search')),
    );
    await tester.pump();
    expect(host.changes.last, <String>['web_search']);
    expect(chipOf(tester, 'file_search').selected, isFalse);

    // 重新喂一个 value（模拟保存后回读）：界面必须跟着变
    await pumpPicker(tester, value: <String>['mcp']);
    expect(chipOf(tester, 'web_search').selected, isFalse);
    expect(chipOf(tester, 'mcp').selected, isTrue);
  });

  testWidgets('chat 协议：禁用勾选 + 一句可读说明（不是藏起来）',
      (WidgetTester tester) async {
    await pumpPicker(tester, protocol: 'openai');

    expect(
      chipOf(tester, 'web_search').onSelected,
      isNull,
      reason: 'chat 协议下勾了不会生效 ⇒ 禁用，而不是允许一个假操作',
    );
    final Finder hint =
        find.byKey(const ValueKey<String>('builtin-tools-protocol-hint'));
    expect(hint, findsOneWidget);
    final String text = tester.widget<Text>(hint).data!;
    expect(text, contains('只在 responses 协议下生效'));
    expect(text, contains('改成 responses'), reason: '要告诉用户怎么办，而不只是"不行"');
  });

  testWidgets('responses 协议：没有降级提示，可以勾', (WidgetTester tester) async {
    await pumpPicker(tester, protocol: 'responses');
    expect(
      find.byKey(const ValueKey<String>('builtin-tools-protocol-hint')),
      findsNothing,
    );
    expect(chipOf(tester, 'web_search').onSelected, isNotNull);
  });

  testWidgets('整体禁用（保存中 / 只读）：全部不可点', (WidgetTester tester) async {
    await pumpPicker(tester, enabled: false);
    for (final BuiltinToolChoice choice in kBuiltinToolChoices) {
      expect(chipOf(tester, choice.type).onSelected, isNull);
    }
  });

  testWidgets('紧凑形态也能渲染（塞进模型卡片的行内）', (WidgetTester tester) async {
    await pumpPicker(tester, dense: true, value: <String>['web_search']);
    expect(tester.takeException(), isNull);
    expect(
      find.byKey(const ValueKey<String>('builtin-tool-web_search')),
      findsOneWidget,
    );
  });

  testWidgets('value 里混进未知值：忽略它，不显示也点不掉', (WidgetTester tester) async {
    final _Host host = await pumpPicker(
      tester,
      value: <String>['web_search', 'not_a_tool'],
    );
    expect(
      find.byKey(const ValueKey<String>('builtin-tool-not_a_tool')),
      findsNothing,
    );
    // 取消已知的那个，未知值不该被"顺手"带出去
    await tester.tap(
      find.byKey(const ValueKey<String>('builtin-tool-web_search')),
    );
    await tester.pump();
    expect(host.changes.last, isEmpty);
  });
}

/// 受控组件的宿主状态：value + 历史变更记录。
class _Host {
  _Host(this.value);

  List<String> value;
  final List<List<String>> changes = <List<String>>[];
}
