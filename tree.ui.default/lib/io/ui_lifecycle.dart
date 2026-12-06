import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart' show Rect;
import 'package:window_manager/window_manager.dart';

import 'core_attachment.dart';
import 'protocol_contract.dart';
import 'station_client.dart';
import 'tray_service.dart';
import 'ui_identity.dart';
import 'ui_state.dart';

/// UI 插件的**生命周期握手**客户端（热重启续跑，2026-11-26）。
///
/// 挂在 [StationClient] 的同一条连接上：它是 app 级单例、身份已绑定、与业务帧
/// 无关，因此「核心要我挂起」与「新世取回视图状态」都走这一条——
/// 不需要为 UI 造第二条传输（计划 §4.5）。
///
/// 三条约束（照抄计划，别改成"看起来更稳"的形状）：
/// 1. **不做定时器等待**：`ready` 等的是 `plugin.resume` 帧（或离线横幅这一确定事件）；
/// 2. 挂起退出**不走** [TrayService.quit]（它会调 `closeAllUiWindows` ⇒ 核心整体收尾）；
/// 3. `snapshot()` 必须同步、只读内存；网络 / 磁盘一律不 await。
class UiLifecycleClient {
  UiLifecycleClient({UiStateRegistry? registry})
    : registry = registry ?? UiStateRegistry.instance;

  static final UiLifecycleClient instance = UiLifecycleClient();

  final UiStateRegistry registry;

  final Completer<void> _ready = Completer<void>();

  /// 「首帧前先等一等」的确定性信号：拿到 `plugin.resume`（有快照 / 没快照都算）
  /// 或确认连不上核心（离线横幅）时完成。**没有定时器**。
  Future<void> get ready => _ready.future;

  /// **旧核心兼容等待**（不是活性判据，别拿它当心跳）。
  ///
  /// 新核心在每次 `ui.hello` 之后都会推一条 `plugin.resume`（冷启动也推），因此
  /// 正常情况下 [ready] 在几毫秒内完成。但「插件比核心新」是安装通道允许的组合
  /// （`requires.api: >=1.0 <2.0`）：旧核心不认识这条帧，永远不会推 → 若无限等，
  /// 界面根本起不来（白屏）。这里给它一个**有界兼容窗口**：到点按冷启动继续，
  /// 并把之后迟到的 resume 丢弃（否则恢复发生在首帧之后，等于「先画默认页再跳」，
  /// 正是本任务要消灭的闪烁）。
  static const Duration resumeCompatibilityWait = Duration(seconds: 3);

  Timer? _compatTimer;
  bool _gaveUp = false;

  bool _resumeSeen = false;
  bool _suspended = false;
  String windowId = '';
  String pluginId = '';

  /// 挂到站点连接上并声明 `ui.lifecycle`。
  ///
  /// 在 [StationClient.start] 之后调用（同一连接后面才建得起来）。
  void attach({
    required StationClient station,
    required UiIdentity identity,
    String windowId = '',
  }) {
    this.windowId = windowId;
    pluginId = identity.pluginId;
    station.onLifecycleFrame = handleFrame;
    final Map<String, dynamic>? hello = identity.helloFrame(
      windowId: windowId,
    );
    if (hello == null) {
      // 开发期（没有 plugin.json）不声明身份 ⇒ 也就没有握手可参与；
      // 直接按冷启动放行，不要在首帧前等一条永远不会来的帧。
      _completeReady();
      return;
    }
    final Map<String, dynamic> data = <String, dynamic>{
      ...(hello['data'] as Map).map(
        (Object? k, Object? v) => MapEntry(k.toString(), v),
      ),
    };
    final List<Object?> capabilities = <Object?>[
      ...(data['capabilities'] as List<Object?>? ?? const <Object?>[]),
    ];
    if (!capabilities.contains(UiCapabilities.lifecycle)) {
      capabilities.add(UiCapabilities.lifecycle);
    }
    data['capabilities'] = capabilities;
    station.declareLifecycle(<String, dynamic>{...hello, 'data': data});
    // 旧核心兼容：到点还没 resume 就按冷启动起界面（原因写清，别让白屏变成谜）。
    _compatTimer = Timer(resumeCompatibilityWait, () {
      if (_resumeSeen) return;
      _gaveUp = true;
      debugPrint(
        '生命周期握手：${resumeCompatibilityWait.inSeconds}s 内没有收到 '
        'plugin.resume ⇒ 按冷启动继续（核心可能是旧版本，不认识这条帧）',
      );
      _completeReady();
    });
    // 连不上核心时也要让界面起来：离线横幅是「确定拿不到快照」的事件，
    // 用它收尾 `ready`，而不是再起一个定时器。
    void onOffline() {
      if (station.offlineReason.value != null && !_resumeSeen) {
        _completeReady();
      }
    }

    station.offlineReason.addListener(onOffline);
  }

  void handleFrame(Map<String, dynamic> frame) {
    switch (frame['type']) {
      case PluginLifecycleFrames.suspend:
        unawaited(suspendAndExit());
      case PluginLifecycleFrames.resume:
        if (_gaveUp) {
          // 已经按冷启动把界面画出来了：这时再恢复会变成「先画默认页再跳」，
          // 比不恢复更糟（计划 §4.5 的恢复顺序要求发生在首帧之前）。
          debugPrint('生命周期握手：忽略迟到的 plugin.resume（已按冷启动继续）');
          return;
        }
        final Object? raw = frame['data'];
        final Map<String, dynamic> data = raw is Map
            ? raw.map((Object? k, Object? v) => MapEntry(k.toString(), v))
            : <String, dynamic>{};
        final String resolvedWindow = (data['window_id'] ?? '').toString();
        final bool adopted = registry.adopt(
          data['payload'],
          windowId: resolvedWindow.isEmpty ? windowId : resolvedWindow,
        );
        if (!adopted) registry.reset();
        _resumeSeen = true;
        debugPrint(
          '生命周期握手：plugin.resume has_snapshot=${data['has_snapshot']} '
          '（${data['reason'] ?? ''}）',
        );
        _completeReady();
    }
  }

  /// 挂起并退出：采快照 → 回 ack → 本进程收尾 → `exit(0)`。
  ///
  /// 顺序有讲究：**先应答再收尾**（核心等的是一份切片，收尾失败不该让它等到超时），
  /// 但收尾必须在 `exit` 之前完成（托盘归属 / 单实例锁 / 窗口）。
  Future<void> suspendAndExit() async {
    if (_suspended) return;
    _suspended = true;
    bool dumped = false;
    String error = '';
    Map<String, dynamic> payload = const <String, dynamic>{};
    try {
      List<double>? bounds;
      bool maximized = false;
      try {
        final Rect rect = await windowManager.getBounds();
        // 最小化时 win32 会把窗口挪到屏幕外（经典坐标 -32000），getBounds()
        // 读到的就是这个假几何。存下去下次启动 setBounds 会把窗口放到屏幕外，
        // 用户看到的是"最小化后点任务栏恢复不了 / 重启后窗口不见了"。
        // 只存屏幕上的合理几何：位置不为 -32000、尺寸也不是最小化那条。
        final bool offScreen = rect.left <= -30000 || rect.top <= -30000;
        final bool tiny = rect.width < 100 || rect.height < 100;
        if (!offScreen && !tiny) {
          bounds = <double>[rect.left, rect.top, rect.width, rect.height];
        }
        maximized = await windowManager.isMaximized();
      } catch (ignored) {
        // 窗口 API 不可用（测试 / 无窗口宿主）：几何就不写，别拖住握手。
      }
      payload = registry.snapshot(
        windowBounds: bounds,
        maximized: maximized,
        log: debugPrint,
      );
      dumped = true;
    } catch (snapshotError) {
      error = '$snapshotError';
    }
    StationClient.instance.sendLifecycleFrame(<String, dynamic>{
      'type': PluginLifecycleFrames.suspendAck,
      'data': <String, dynamic>{
        'ok': true,
        'dumped': dumped,
        if (dumped) 'payload': payload,
        if (!dumped) 'error': error,
        'window_id': windowId,
        'plugin_id': pluginId,
        'bytes': dumped ? payload.toString().length : 0,
      },
    });
    // 收尾：**不**调 closeAllUiWindows / TrayService.quit（那是"用户退出应用"）。
    try {
      await TrayService.instance.releaseForSuspend();
    } catch (teardownError) {
      debugPrint('挂起收尾失败（继续退出）：$teardownError');
    }
    try {
      await windowManager.destroy();
    } catch (ignored) {
      // 窗口已经不在了 / 平台不支持：直接走进程退出。
    }
    exit(0);
  }

  void _completeReady() {
    _compatTimer?.cancel();
    _compatTimer = null;
    if (!_ready.isCompleted) _ready.complete();
  }

  /// 当前窗口号（测试 / 诊断）。
  String get currentWindowId =>
      windowId.isNotEmpty ? windowId : CoreAttachment.instance.windowId;
}
