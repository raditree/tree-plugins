import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:tree_ui_default/ui/scroll_driver.dart';

/// 目标制滚动推进器（Task 5.1）：
/// 完成条件必须是"到达目标"，不是"计划时长用完"。
class _Harness extends StatefulWidget {
  const _Harness({super.key, required this.controller});

  final ScrollController controller;

  @override
  State<_Harness> createState() => _HarnessState();
}

class _HarnessState extends State<_Harness> with TickerProviderStateMixin {
  late final ScrollDriver driver =
      ScrollDriver(vsync: this, controller: widget.controller);

  @override
  void dispose() {
    driver.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return ListView.builder(
      controller: widget.controller,
      itemExtent: 40,
      itemCount: 200,
      itemBuilder: (BuildContext context, int index) =>
          Text('row $index', key: ValueKey<String>('row-$index')),
    );
  }
}

void main() {
  testWidgets('时长到了但没追上：继续跑到目标才收手', (WidgetTester tester) async {
    final ScrollController controller = ScrollController();
    final GlobalKey<_HarnessState> key = GlobalKey<_HarnessState>();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: _Harness(key: key, controller: controller)),
      ),
    );
    final _HarnessState state = key.currentState!;
    final ScrollPosition pos = controller.position;
    final double target = pos.maxScrollExtent - 200;

    // 计划时长只有一帧，但单帧最多 8px：旧实现会在第二拍就"完成"并丢掉欠账。
    state.driver.addTarget(
      target,
      duration: const Duration(milliseconds: 16),
      maxStep: 8,
    );
    for (int i = 0; i < 400 && state.driver.isRunning; i++) {
      await tester.pump(const Duration(milliseconds: 16));
    }

    expect(state.driver.isRunning, isFalse, reason: '到目标后必须收手');
    expect(
      pos.pixels,
      closeTo(target, 0.5),
      reason: '时长用完时的欠账不许丢',
    );

    await tester.pumpWidget(const SizedBox());
  });
}
