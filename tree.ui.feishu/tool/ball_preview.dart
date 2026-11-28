// 开发期外壳预览 / 自测（**不随插件包分发**，tool/ 不打进 zip）。
//
// 目的：不接核心也能把「悬浮球 ↔ 配置窗」的窗口几何跑起来，并把每一步的真实
// 窗口矩形与 `ShellController` 自己认的球矩形打出来，用来复查这类现场问题：
//   * 启动位置是否落在工作区里（原生启动器那套 DPI 换算）；
//   * 反复开 / 关之后球有没有漂。
//
// 用法（在插件目录）：
//   flutter build windows --debug -t tool/ball_preview.dart
//   build\windows\x64\runner\Debug\tree_ui_feishu.exe --selftest
// 直接运行且不带 `--selftest` 时就是一个可以手点的手动预览窗。
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:path/path.dart' as p;
import 'package:window_manager/window_manager.dart';

import 'package:tree_ui_feishu/io/config_store.dart';
import 'package:tree_ui_feishu/io/core_api.dart';
import 'package:tree_ui_feishu/io/core_ws.dart';
import 'package:tree_ui_feishu/ui/app_state.dart';
import 'package:tree_ui_feishu/ui/floating_ball_app.dart';
import 'package:tree_ui_feishu/ui/shell_controller.dart';

Future<void> main(List<String> args) async {
  WidgetsFlutterBinding.ensureInitialized();
  await windowManager.ensureInitialized();
  const WindowOptions options = WindowOptions(
    size: ShellController.ballSize,
    center: false,
    titleBarStyle: TitleBarStyle.hidden,
    skipTaskbar: true,
    alwaysOnTop: true,
    backgroundColor: Colors.transparent,
    title: 'Tree 飞书远程控制（预览）',
  );
  await windowManager.waitUntilReadyToShow(options, () async {
    await windowManager.setAsFrameless();
    await windowManager.setAlwaysOnTop(true);
    await windowManager.setSkipTaskbar(true);
    await windowManager.setResizable(false);
    await windowManager.setBackgroundColor(Colors.transparent);
    await windowManager.show();
  });

  final ShellController shell = ShellController();
  final ui.FlutterView? view = WidgetsBinding.instance.platformDispatcher
      .implicitView;
  final ui.Display? display = view?.display;
  if (display != null && display.devicePixelRatio > 0) {
    shell.screen = Size(
      display.size.width / display.devicePixelRatio,
      display.size.height / display.devicePixelRatio,
    );
  }
  await shell.attach();

  final Directory dir = Directory(
    p.join(Directory.systemTemp.path, 'tree.ui.feishu.preview'),
  );
  final AppState state = AppState(
    store: ConfigStore(dir),
    api: CoreApi(baseUrl: 'http://127.0.0.1:1', token: 'preview'),
    ws: CoreWs(wsBaseUrl: 'ws://127.0.0.1:1', token: 'preview'),
    config: FeishuConfig(),
    selfPluginId: 'tree.ui.feishu',
  );

  runApp(
    RepaintBoundary(
      key: _rootKey,
      child: FloatingBallApp(state: state, shell: shell),
    ),
  );

  if (args.contains('--selftest')) {
    unawaited(_selfTest(shell));
  }
  if (args.contains('--probe')) {
    unawaited(_probePaint(shell));
  }
}

final GlobalKey _rootKey = GlobalKey();

/// 让 App 自己回报"球窗到底画了什么"（不依赖系统截屏，分层窗口在远程会话里
/// 常常抓不到）：四角应全透明、球体应是一颗**圆**（非透明像素 ≈ π·24²），
/// 中心是品牌标的深绿底，且**外圈没有扩散光晕**（远边像素 alpha = 0）。
Future<void> _probePaint(ShellController shell) async {
  await Future<void>.delayed(const Duration(milliseconds: 1500));
  final RenderObject? object = _rootKey.currentContext?.findRenderObject();
  if (object is! RenderRepaintBoundary) {
    debugPrint('[probe] 拿不到 RepaintBoundary');
    return;
  }
  final ui.Image image = await object.toImage();
  final ByteData? data = await image.toByteData(
    format: ui.ImageByteFormat.rawRgba,
  );
  if (data == null) {
    debugPrint('[probe] 读不出像素');
    return;
  }
  final int w = image.width;
  final int h = image.height;
  int opaque = 0;
  for (int i = 3; i < data.lengthInBytes; i += 4) {
    if (data.getUint8(i) > 8) opaque++;
  }
  String at(int x, int y) {
    final int i = (y * w + x) * 4;
    return '(${data.getUint8(i)},${data.getUint8(i + 1)},'
        '${data.getUint8(i + 2)},a=${data.getUint8(i + 3)})';
  }

  debugPrint(
    '[probe] 画布 ${w}x$h 非透明像素=$opaque '
    '左上=${at(1, 1)} 右上=${at(w - 2, 1)} 左下=${at(1, h - 2)} '
    '右下=${at(w - 2, h - 2)} 中心=${at(w ~/ 2, h ~/ 2)} '
    '球体上缘=${at(w ~/ 2, 8)} 球体左缘=${at(8, h ~/ 2)}',
  );
  await windowManager.destroy();
  exit(0);
}

Future<void> _selfTest(ShellController shell) async {
  Future<void> report(String tag) async {
    final Rect window = await windowManager.getBounds();
    debugPrint(
      '[selftest] $tag window=${_fmt(window)} ball=${_fmt(shell.ballRect)} '
      'mode=${shell.mode.name} screen=${shell.screen}',
    );
  }

  await Future<void>.delayed(const Duration(milliseconds: 1200));
  await report('启动');
  for (int i = 1; i <= 4; i++) {
    await shell.expand();
    await Future<void>.delayed(const Duration(milliseconds: 600));
    await report('第$i轮 展开后');
    await shell.collapse();
    await Future<void>.delayed(const Duration(milliseconds: 600));
    await report('第$i轮 收起后');
  }
  await Future<void>.delayed(const Duration(milliseconds: 300));
  await windowManager.destroy();
  exit(0);
}

String _fmt(Rect r) =>
    '(${r.left.toStringAsFixed(1)},${r.top.toStringAsFixed(1)},'
    '${r.width.toStringAsFixed(1)}x${r.height.toStringAsFixed(1)})';


