import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:path/path.dart' as p;
import 'package:window_manager/window_manager.dart';

import 'io/app_user_model.dart';
import 'io/config_store.dart';
import 'io/core_api.dart';
import 'io/core_attachment.dart';
import 'io/core_ws.dart';
import 'io/sidecar_client.dart';
import 'io/single_instance.dart';
import 'io/lifecycle.dart';
import 'io/tray_service.dart';
import 'io/ui_identity.dart';
import 'remote/chat_bindings.dart';
import 'remote/remote_service.dart';
import 'ui/app_state.dart';
import 'ui/floating_ball_app.dart';
import 'ui/shell_controller.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  applyAppUserModelId();

  final CoreAttachment attachment = CoreAttachment.instance;
  final bool attached = attachment.attach();
  final UiIdentity identity = UiIdentity.load();

  await windowManager.ensureInitialized();
  final WindowOptions options = WindowOptions(
    size: ShellController.ballSize,
    center: false,
    titleBarStyle: TitleBarStyle.hidden,
    skipTaskbar: true,
    alwaysOnTop: true,
    backgroundColor: Colors.transparent,
    title: 'Tree 飞书远程控制',
  );
  await windowManager.waitUntilReadyToShow(options, () async {
    await windowManager.setAsFrameless();
    await windowManager.setAlwaysOnTop(true);
    await windowManager.setSkipTaskbar(true);
    await windowManager.setResizable(false);
    await windowManager.setBackgroundColor(Colors.transparent);
    await windowManager.show();
  });

  if (!attached) {
    await _showAttachmentError(attachment.lastError);
    return;
  }

  final SingleInstanceLock lock = SingleInstanceLock.instance;
  final SingleInstanceState lockState = await lock.acquire(
    key: attachment.instanceKey,
  );
  if (lockState == SingleInstanceState.alreadyRunning) {
    // 同一个核心已经有一个飞书远程控制实例：让路（对方已被唤起）。
    await windowManager.destroy();
    exit(0);
  }

  final Directory configDir = attachment.pluginDataDir.isNotEmpty
      ? Directory(attachment.pluginDataDir)
      // 开发期手动运行（无 TREE_DATA_ROOT）：临时目录兜底，绝不写程序目录。
      : Directory(p.join(Directory.systemTemp.path, 'tree.ui.feishu'));
  final ConfigStore store = ConfigStore(configDir);
  final FeishuConfig config = await store.load();

  final CoreApi api = CoreApi(
    baseUrl: attachment.httpBaseUrl,
    token: attachment.token,
  );
  // 生命周期能力必须写在**这条连接**的 hello 里（核心据此指名它收
  // `plugin.suspend`）：同一插件重绑身份是允许的，能力集以最后一次为准。
  final Map<String, dynamic>? identityHello = identity.helloFrame(
    windowId: attachment.windowId,
  );
  final Map<String, dynamic>? helloWithLifecycle = identityHello == null
      ? null
      : <String, dynamic>{
          ...identityHello,
          'data': <String, dynamic>{
            ...(identityHello['data'] as Map).map(
              (Object? k, Object? v) => MapEntry(k.toString(), v),
            ),
            'capabilities': <Object?>[
              ...((identityHello['data'] as Map)['capabilities']
                      as List<Object?>? ??
                  const <Object?>[]),
              if (!(((identityHello['data'] as Map)['capabilities']
                          as List<Object?>?) ??
                      const <Object?>[])
                  .contains('ui.lifecycle'))
                'ui.lifecycle',
            ],
          },
        };
  final CoreWs ws = CoreWs(
    wsBaseUrl: attachment.wsBaseUrl,
    token: attachment.token,
    helloFrame: helloWithLifecycle,
  );

  final ShellController shell = ShellController();
  // 屏幕逻辑尺寸：让配置窗能缩到屏幕里、球永远夹在屏幕内（不知道就不夹）。
  final ui.FlutterView? view = WidgetsBinding.instance.platformDispatcher
      .implicitView;
  final ui.Display? display = view?.display;
  if (display != null && display.devicePixelRatio > 0) {
    shell.screen = Size(
      display.size.width / display.devicePixelRatio,
      display.size.height / display.devicePixelRatio,
    );
  }
  // 认下原生启动器放好的位置（工作区右下角）：球的位置从此只由它自己决定。
  await shell.attach();
  final AppState state = AppState(
    store: store,
    api: api,
    ws: ws,
    config: config,
    selfPluginId: identity.pluginId,
  );

  // ── 飞书 sidecar + 控制面 ────────────────────────────────────────
  final ChatBindingStore bindingStore = ChatBindingStore(configDir)..load();
  final SidecarClient sidecar = SidecarClient();
  final RemoteService remote = RemoteService(
    sender: sidecar,
    gateway: api,
    bindings: bindingStore,
    configOf: () => state.config,
    onBindingsChanged: state.reloadBindings,
    ws: ws,
  );
  // UI 热重启：握手挂在同一条 CoreWs 上；起 sidecar / 起保活之前先等一次
  // `plugin.resume`（等的是帧本身或离线横幅，不是定时器）。
  final FeishuLifecycle lifecycle = FeishuLifecycle(
    windowId: attachment.windowId,
    pluginId: identity.pluginId,
    remote: remote,
    shell: shell,
    sidecar: sidecar,
  );
  // ── 状态接线（runApp 之前必须就位，页面/球都从这里取数据） ─────────
  state.bindings = bindingStore;
  state.sidecar = sidecar;
  state.remote = remote;
  sidecar.addListener(state.ping);
  sidecar.onMessage = (SidecarMessage message) {
    unawaited(remote.onMessage(message));
  };
  // 卡片按钮 / 表单提交：同一套鉴权与串行队列（见 RemoteService.onCardAction）。
  // 飞书后台若没把「回调订阅方式」设成长连接、或没加 `card.action.trigger`，
  // 这里就永远收不到回调——表现是点按钮没反应（客户端会提示配置错误）。
  sidecar.onCardAction = (SidecarCardAction action) {
    unawaited(remote.onCardAction(action));
  };
  // sidecar 每次（含自动重启）就绪后，用已保存的凭据重连飞书。
  // 只有**插件进程首次**就绪时才做"上次遗留轮次"的收尾：sidecar 自身重启时
  // 内存里的轮次还活着，不能误报中断。
  bool recoveredActiveTurns = false;
  sidecar.onReady = () {
    if (state.config.appId.isNotEmpty && state.config.appSecret.isNotEmpty) {
      unawaited(state.applyCredentials());
    }
    if (!recoveredActiveTurns) {
      recoveredActiveTurns = true;
      // 热重启续上时不走崩溃语义：恢复路径**不得**调用 recoverActiveTurns
      // （它会把还在跑的轮次改成"插件重启，本轮已中断"，计划 §4.7）。
      if (!lifecycle.restored) {
        unawaited(remote.recoverActiveTurns());
      }
    }
  };

  lock.onActivate = () async {
    await shell.expand();
    await windowManager.show();
  };

  final TrayService tray = TrayService.instance;
  tray.onShowBall = () async {
    await shell.collapse();
    await windowManager.show();
    await windowManager.setAlwaysOnTop(true);
  };
  tray.onOpenConfig = () async {
    await shell.expand();
    await windowManager.show();
  };
  tray.onQuit = () async {
    await tray.destroy();
    await lock.release();
    remote.dispose();
    sidecar.dispose();
    ws.dispose();
    api.close();
    await windowManager.destroy();
    exit(0);
  };

  // ── 界面先上屏（2026-11-28 修"球一开始看不见"） ──────────────────
  //
  // 顺序是本条的根因：窗口在 `waitUntilReadyToShow` 的回调里就 `show()` 了，但那
  // 时还没有任何内容，**全透明的窗口看起来就是"什么都没有"**；而下面要等生命
  // 周期握手（旧核心没有 `plugin.resume`，最坏 2s）、起 sidecar、装托盘，全都
  // 排在 `runApp` 之前 —— 于是这几秒里用户找不到球（现场：在托盘里点一下之后
  // 球才出现，因为那一下正好赶在首帧之后）。
  // 现在反过来：先把球画出来，再去等握手 / 起 sidecar / 装托盘。
  runApp(
    RepaintBoundary(
      key: _rootKey,
      child: FloatingBallApp(state: state, shell: shell),
    ),
  );
  _presentBallSoon(state);

  CoreWsSend.send = ws.send;
  ws.onLifecycleFrame = lifecycle.handleFrame;
  if (helloWithLifecycle == null) {
    lifecycle.completeReady();
  } else {
    // 连不上核心时也要放行（界面照常起，离线提示自己会说）：建连失败是一个
    // **确定事件**，用它收尾"等 resume"，而不是再起一个定时器。
    ws.connectError.addListener(() {
      if (ws.connectError.value != null) lifecycle.completeReady();
    });
    // 旧核心兼容：`plugin.resume` 是后加的能力，装机版核心可能根本不推这条帧
    // （连接正常但永远等不到）。给它一个很短的兜底，避免整条启动流程卡在握手
    // 上——支持该帧的核心会在 hello 处理时当场推回，走不到这里。
    unawaited(
      lifecycle.ready.timeout(const Duration(seconds: 2), onTimeout: () {
        debugPrint('生命周期握手：未收到 plugin.resume，按冷启动继续启动界面');
        lifecycle.completeReady();
      }),
    );
  }
  ws.start();
  await lifecycle.ready;

  remote.start();
  unawaited(sidecar.start());
  await tray.install();
}

/// 球必须"看得见 + 在最上层"，而且**要有画面**：启动后核对并主动补。
///
/// 现场（2026-11-28，两轮都没治好）：本进程由核心 `Process.start` 拉起，窗口建好、
/// `show()` 也调过，但用户等两分钟都看不到球；托盘点一下（走 `expand()` →
/// `setBounds()` 改窗口尺寸）就出来了。0.2.5 的"可见/置顶"自检**一次都没触发**
/// （用户截图里「连接」页没有自愈那行），说明从程序角度看窗口一直"可见 + 置顶"——
/// 那就是**内容没被系统合成**：窗口的透明背景是靠 `SetWindowCompositionAttribute`
/// 那套未文档化的 accent policy 做的（window_manager 的 `setBackgroundColor`），
/// 它在某些 Windows 版本上会让窗口在**下一次尺寸变化之前**一直不合成内容。
///
/// 因此这里做两件事：
/// 1. **踢一脚**：把窗口尺寸 +1px 再改回来（= 用户手动点托盘时发生的事），并在
///    首帧后重下一次透明背景 —— 强制 DWM 重建合成面；
/// 2. **自检**：把根节点自己画成图数像素（`画面=NNNNpx`）+ 报窗口状态，结论写进
///    [AppState.bootNote]，配置窗「连接」页会显示 —— 一眼能分辨"内容没画"（≈0px）
///    还是"画了但系统没合成"（正常像素却看不见）。
void _presentBallSoon(AppState state) {
  // 首帧那次也摆一下（透明窗口"show 了但没画"不算）。
  WidgetsBinding.instance.addPostFrameCallback((_) {
    unawaited(() async {
      await _presentBall(tag: '首帧', state: state, forceTopmost: true);
      await _kickComposite();
    }());
  });
  const List<Duration> early = <Duration>[
    Duration(milliseconds: 400),
    Duration(milliseconds: 1200),
    Duration(seconds: 3),
    Duration(seconds: 6),
    Duration(seconds: 10),
  ];
  final Stopwatch clock = Stopwatch()..start();
  unawaited(() async {
    int index = 0;
    while (true) {
      final bool earlyStage = index < early.length;
      final Duration target = earlyStage
          ? early[index]
          : clock.elapsed + const Duration(seconds: 15);
      final Duration wait = target - clock.elapsed;
      if (wait > Duration.zero) await Future<void>.delayed(wait);
      await _presentBall(
        tag: earlyStage ? '启动期' : '巡检',
        state: state,
        // 启动这十秒里**无条件**把置顶压回去（万一被别的置顶窗口盖住了，这时也
        // 还没人看得见球）；之后只在真的被隐藏 / 丢了置顶时才动手，不去抢 z 序。
        forceTopmost: earlyStage,
      );
      if (earlyStage) {
        // 前几脚都踢：慢机器上首帧可能晚到，多给几次机会。
        await _kickComposite();
      }
      if (index == 3) {
        // 3s 时做一次画面自检（这时该画的都画完了）。
        await _selfCheckPaint(state);
      }
      index++;
    }
  }());
}

/// 核对一次"球看得见且置顶"，不满足就补。幂等、可反复调。
///
/// 只有**真的没显示**（`isVisible() == false`）才 `show()` —— 那条路径会
/// `SetForegroundWindow`，不能在用户打字时反复抢焦点；"只是被盖住"就只压置顶。
Future<void> _presentBall({
  required String tag,
  required AppState state,
  bool forceTopmost = false,
}) async {
  try {
    final bool visible = await windowManager.isVisible();
    final bool topmost = await windowManager.isAlwaysOnTop();
    final bool needTopmost = forceTopmost || !topmost;
    if (visible && !needTopmost) return;
    debugPrint(
      '[上屏] $tag：visible=$visible topmost=$topmost → '
      '${visible ? '压置顶' : '重新 show'}',
    );
    if (needTopmost) await windowManager.setAlwaysOnTop(true);
    if (!visible) {
      await windowManager.show();
      // 重下一次透明背景：accent policy 在"先设后 show"的某些版本上会让窗口
      // 一直不合成内容，重下一遍能把它刷新过来。
      await windowManager.setBackgroundColor(Colors.transparent);
    }
  } catch (error) {
    debugPrint('[上屏] $tag：核对/重摆失败（忽略）：$error');
  }
}

/// 强制 DWM 重建这个窗口的合成面。
///
/// 用户手动点托盘时发生的就是"改窗口尺寸"，那一下之后球才出现 —— 这条"踢一脚"
/// 复刻它，但不需要人动手。做法：**先向左上长大 64px 再改回原样**（球画在窗口
/// 右下角，长大只往左上走，所以球在屏幕上一步都不动），并把透明背景重下一次
/// （accent policy 重设一次会刷新合成状态）。合计 ~100ms，肉眼几乎看不出来。
Future<void> _kickComposite() async {
  try {
    final Rect bounds = await windowManager.getBounds();
    await windowManager.setBounds(
      Rect.fromLTWH(
        bounds.left,
        bounds.top,
        bounds.width + 64,
        bounds.height + 64,
      ),
    );
    await windowManager.setBackgroundColor(Colors.transparent);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    await windowManager.setBounds(bounds);
    _kickCount++;
  } catch (error) {
    debugPrint('[上屏] 强制重合成失败（忽略）：$error');
  }
}

/// 根节点（自检时把它画成图数像素）。
final GlobalKey _rootKey = GlobalKey();

/// 强制重合成踢了几脚（自检里报出来）。
int _kickCount = 0;

/// 画面自检：把根节点画成图数"非透明像素"，连同窗口状态写进「连接」页。
///
/// 56×56 的球正常有 ~2000~3000 个非透明像素；≈0 说明**内容根本没画**，
/// 正常却不是 56×56 说明窗口尺寸不对，正常却看不见则是**系统没合成**。
Future<void> _selfCheckPaint(AppState state) async {
  try {
    final bool visible = await windowManager.isVisible();
    final bool topmost = await windowManager.isAlwaysOnTop();
    final Rect bounds = await windowManager.getBounds();
    int painted = -1;
    int imageWidth = 0;
    int imageHeight = 0;
    final RenderObject? object = _rootKey.currentContext?.findRenderObject();
    if (object is RenderRepaintBoundary) {
      final ui.Image image = await object.toImage();
      imageWidth = image.width;
      imageHeight = image.height;
      final ByteData? bytes = await image.toByteData(
        format: ui.ImageByteFormat.rawRgba,
      );
      image.dispose();
      if (bytes != null) {
        painted = 0;
        for (int i = 3; i < bytes.lengthInBytes; i += 4) {
          if (bytes.getUint8(i) > 8) painted++;
        }
      }
    }
    final String paintText = painted < 0
        ? '读不到'
        : '$painted px / $imageWidth x $imageHeight';
    final String note =
        '可见=${visible ? 'Y' : 'N'} 置顶=${topmost ? 'Y' : 'N'} '
        '画面=$paintText '
        '窗口=(${bounds.left.round()},${bounds.top.round()}) '
        '${bounds.width.round()}x${bounds.height.round()} '
        '踢脚=$_kickCount次';
    debugPrint('[上屏自检] $note');
    state.noteBoot(note);
  } catch (error) {
    debugPrint('[上屏自检] 失败：$error');
    state.noteBoot('自检失败：$error');
  }
}

/// 没有附着信息时的错误窗（开发期 `flutter run` 的常见形态）。
Future<void> _showAttachmentError(String message) async {
  const Size size = Size(420, 300);
  final Rect current = await windowManager.getBounds();
  await windowManager.setBounds(
    Rect.fromLTWH(current.right - size.width, current.bottom - size.height,
        size.width, size.height),
  );
  runApp(_AttachmentErrorApp(message: message));
}

class _AttachmentErrorApp extends StatelessWidget {
  const _AttachmentErrorApp({required this.message});

  final String message;

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      title: 'Tree 飞书远程控制',
      theme: ThemeData(
        colorSchemeSeed: const Color(0xFF00D06C),
        useMaterial3: true,
      ),
      home: Scaffold(
        body: Padding(
          padding: const EdgeInsets.all(20),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Row(
                children: <Widget>[
                  Icon(
                    Icons.link_off,
                    color: Theme.of(context).colorScheme.error,
                  ),
                  const SizedBox(width: 8),
                  Text(
                    '没有附着到 TREE 核心',
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                ],
              ),
              const SizedBox(height: 12),
              Expanded(
                child: SingleChildScrollView(
                  child: SelectableText(message),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

