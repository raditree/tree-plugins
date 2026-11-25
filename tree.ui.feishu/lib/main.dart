import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;
import 'package:window_manager/window_manager.dart';

import 'io/app_user_model.dart';
import 'io/config_store.dart';
import 'io/core_api.dart';
import 'io/core_attachment.dart';
import 'io/core_ws.dart';
import 'io/sidecar_client.dart';
import 'io/single_instance.dart';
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
    title: '飞书远程控制',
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
  final CoreWs ws = CoreWs(
    wsBaseUrl: attachment.wsBaseUrl,
    token: attachment.token,
    helloFrame: identity.helloFrame(windowId: attachment.windowId),
  );

  final ShellController shell = ShellController();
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
  state.bindings = bindingStore;
  state.sidecar = sidecar;
  state.remote = remote;
  sidecar.addListener(state.ping);
  sidecar.onMessage = (SidecarMessage message) {
    unawaited(remote.onMessage(message));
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
      unawaited(remote.recoverActiveTurns());
    }
  };
  remote.start();
  unawaited(sidecar.start());

  lock.onActivate = () async {
    await shell.expand();
    await windowManager.show();
  };

  final TrayService tray = TrayService.instance;
  tray.onShowBall = () async {
    await shell.collapse();
    await windowManager.show();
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
  await tray.install();

  ws.start();
  runApp(FloatingBallApp(state: state, shell: shell));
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
      title: '飞书远程控制',
      theme: ThemeData(
        colorSchemeSeed: const Color(0xFF3370FF),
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
