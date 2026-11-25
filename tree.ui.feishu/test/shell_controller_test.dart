import 'package:flutter/painting.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tree_ui_feishu/ui/shell_controller.dart';

void main() {
  test('展开保持右下角，向左上生长', () {
    const Rect ball = Rect.fromLTWH(1800, 1000, 56, 56);
    final Rect expanded = ShellController.expandedBounds(ball);

    expect(expanded.right, ball.right);
    expect(expanded.bottom, ball.bottom);
    expect(expanded.width, ShellController.configSize.width);
    expect(expanded.height, ShellController.configSize.height);
  });

  test('收起保持右下角，缩回悬浮球', () {
    const Rect config = Rect.fromLTWH(1436, 496, 420, 560);
    final Rect ball = ShellController.collapsedBounds(config);

    expect(ball.right, config.right);
    expect(ball.bottom, config.bottom);
    expect(ball.width, ShellController.ballSize.width);
    expect(ball.height, ShellController.ballSize.height);
  });

  test('expand / collapse 切换形态并通知监听者', () async {
    final ShellController shell = ShellController(applyWindow: false);
    int notifications = 0;
    shell.addListener(() => notifications++);

    expect(shell.mode, ShellMode.ball);
    await shell.expand();
    expect(shell.mode, ShellMode.config);

    await shell.collapse();
    expect(shell.mode, ShellMode.ball);
    expect(notifications, 2);
  });
}
