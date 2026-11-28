import 'package:flutter/painting.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tree_ui_feishu/ui/shell_controller.dart';

void main() {
  // 典型的"工作区右下角"球位（与原生启动器算出来的同一个量级）。
  const Rect ball = Rect.fromLTWH(1800, 1000, 56, 56);

  test('展开：以球的右下角为原点向左上生长，球一动不动', () {
    final Rect config = ShellController.configRectFor(ball, null);

    expect(config.right, ball.right);
    expect(config.bottom, ball.bottom);
    expect(config.size, ShellController.configSize);
  });

  test('屏幕放不下时把窗口缩小，右下角仍贴着球', () {
    const Rect small = Rect.fromLTWH(700, 500, 56, 56);
    final Rect config = ShellController.configRectFor(
      small,
      const Size(800, 600),
    );

    expect(config.right, small.right);
    expect(config.bottom, small.bottom);
    expect(config.height, lessThan(ShellController.configSize.height));
    expect(config.top, greaterThanOrEqualTo(ShellController.edgeGap));
  });

  test('来回切换后球的矩形不变（不再出现"关掉页面球就跑"）', () async {
    final ShellController shell = ShellController(applyWindow: false);
    // 启动时窗口本身就是球。
    shell.syncBallFromWindow(ball);
    expect(shell.ballRect, ball);

    await shell.expand();
    expect(shell.mode, ShellMode.config);
    expect(shell.ballRect, ball); // 展开不挪球

    await shell.collapse();
    expect(shell.mode, ShellMode.ball);
    expect(shell.ballRect, ball); // 收起回原位

    // 连点 / 反复开关若干轮也不许漂。
    for (int i = 0; i < 3; i++) {
      await shell.toggle();
      await shell.toggle();
    }
    expect(shell.ballRect, ball);
  });

  test('窗口被系统改过时按右下角自校准（球=窗口右下角那颗方块）', () {
    final ShellController shell = ShellController(applyWindow: false);
    shell.syncBallFromWindow(const Rect.fromLTWH(0, 0, 1920, 1080));

    expect(shell.ballRect, const Rect.fromLTWH(1864, 1024, 56, 56));
  });

  test('球被夹在屏幕内', () {
    final ShellController shell = ShellController(applyWindow: false)
      ..screen = const Size(1000, 700);

    expect(
      shell.clampBall(const Rect.fromLTWH(990, 690, 56, 56)),
      const Rect.fromLTWH(944, 644, 56, 56),
    );
    expect(
      shell.clampBall(const Rect.fromLTWH(-20, -10, 56, 56)),
      const Rect.fromLTWH(0, 0, 56, 56),
    );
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

    // 同一形态重复调用是空操作（不会多一次通知 / 多一次窗口设置）。
    await shell.collapse();
    expect(notifications, 2);
  });
}
