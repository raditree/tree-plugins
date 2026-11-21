import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tree_ui_default/ui/widgets/dev_inspector_window.dart';

/// 开发控制台（Widget 树检查器）：用户 2026-11-15 要的"除了录像之外的记录方式"。
///
/// 钉住四件事：
///  1. 首帧后能抓到整棵树（能过滤到本窗口自己，节点数 > 0）；
///  2. 过滤只留命中的行（不命中的上层不跟着显示）；
///  3. 选中一行能在详情里看到 renderObject / 尺寸 / 全局坐标；
///  4. 刷新后仍能重新抓到同一批节点（快照可重复）。
void main() {
  Future<void> pumpInspector(WidgetTester tester) async {
    // 右栏窗口实际宽度约 620，这里给同量级
    await tester.binding.setSurfaceSize(const Size(620, 900));
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: Padding(
            padding: EdgeInsets.all(12),
            child: DevInspectorWindow(),
          ),
        ),
      ),
    );
    // initState 里是帧后扫的：再推两帧才拿到快照并重建成行
    await tester.pump();
    await tester.pump();
  }

  testWidgets('首帧后抓得到整棵树', (WidgetTester tester) async {
    await pumpInspector(tester);

    // 头部节点数（`1234 个节点`）说明快照非空
    expect(find.textContaining('个节点'), findsOneWidget);

    // 过滤能命中本窗口自己 = 这棵树确实覆盖到深层节点
    await tester.enterText(find.byType(TextField), 'DevInspectorWindow');
    await tester.pump();
    expect(find.text('DevInspectorWindow'), findsWidgets);
  });

  testWidgets('按类型过滤：只留命中的行', (WidgetTester tester) async {
    await pumpInspector(tester);

    await tester.enterText(find.byType(TextField), 'Scaffold');
    await tester.pump();

    expect(find.text('Scaffold'), findsWidgets);
    // 过滤时不再显示不命中的上层节点
    expect(find.text('DevInspectorWindow'), findsNothing);
  });

  testWidgets('选中一行看得到尺寸与全局坐标', (WidgetTester tester) async {
    await pumpInspector(tester);

    await tester.enterText(find.byType(TextField), 'Scaffold');
    await tester.pump();
    // 只找树行里的 Text：过滤框自己的内容也是 'Scaffold'，
    // `find.text` 会先命中输入框的 EditableText，点它只是聚焦输入框。
    await tester.tap(
      find.byWidgetPredicate((Widget w) => w is Text && w.data == 'Scaffold'),
    );
    await tester.pump();

    expect(find.textContaining('这一格'), findsOneWidget);
    expect(find.text('size'), findsOneWidget);
    expect(find.text('全局坐标'), findsOneWidget);
    expect(find.textContaining('renderObject'), findsOneWidget);
  });

  testWidgets('刷新后仍抓得到同一批节点', (WidgetTester tester) async {
    await pumpInspector(tester);

    await tester.enterText(find.byType(TextField), 'Scaffold');
    await tester.pump();
    expect(find.text('Scaffold'), findsWidgets);

    await tester.tap(find.byTooltip('重新抓取当前帧的 Widget 树'));
    await tester.pump();

    expect(find.text('Scaffold'), findsWidgets);
    expect(find.textContaining('个节点'), findsOneWidget);
  });
}
