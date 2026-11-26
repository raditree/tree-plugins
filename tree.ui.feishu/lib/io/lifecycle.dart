import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart' show Rect;
import 'package:window_manager/window_manager.dart';

import '../remote/remote_service.dart';
import '../ui/shell_controller.dart';
import 'sidecar_client.dart';
import 'single_instance.dart';
import 'tray_service.dart';

/// 飞书插件的**生命周期握手**（热重启，2026-11-26）。
///
/// 与默认 UI 同构（计划 §4.7：代码可复制，但行为不许漂）：挂在 [CoreWs] 的同一条
/// 连接上，收 `plugin.suspend` / `plugin.resume`；挂起退出**不走**托盘 `quit`。
///
/// 与默认 UI 的差别只有"这一世要留什么"：飞书的视图状态是在途轮次（占位卡 /
/// 进度卡 / 已累积文本）与待答提问（见 [RemoteService.suspendSnapshot]）。
class FeishuLifecycle {
  FeishuLifecycle({
    required this.windowId,
    required this.pluginId,
    required this.remote,
    required this.shell,
    required this.sidecar,
  });

  final String windowId;
  final String pluginId;
  final RemoteService remote;
  final ShellController shell;
  final SidecarClient sidecar;

  final Completer<void> _ready = Completer<void>();
  bool _suspended = false;

  /// 「首帧 / 起 sidecar 之前先等一等」的信号：拿到 `plugin.resume` 或确认连不上。
  Future<void> get ready => _ready.future;

  /// 是否是带着快照续上的（决定要不要跳过 `recoverActiveTurns`）。
  bool get restored => remote.restoredFromSnapshot;

  void handleFrame(Map<String, dynamic> frame) {
    switch (frame['type']) {
      case 'plugin.suspend':
        unawaited(suspendAndExit());
      case 'plugin.resume':
        final Object? raw = frame['data'];
        final Map<String, dynamic> data = raw is Map
            ? raw.map((Object? k, Object? v) => MapEntry(k.toString(), v))
            : <String, dynamic>{};
        if (data['has_snapshot'] == true) {
          remote.restoreFromSnapshot(data['payload']);
          final Object? shellState = data['payload'] is Map
              ? (data['payload'] as Map)['shell']
              : null;
          if (shellState is Map && shellState['expanded'] == true) {
            unawaited(shell.expand());
          }
        }
        debugPrint(
          '生命周期握手：plugin.resume has_snapshot=${data['has_snapshot']} '
          '（${data['reason'] ?? ''}）',
        );
        _completeReady();
    }
  }

  /// 连不上核心时也要放行（离线横幅 / 错误页自己会说），但不能再起定时器。
  void completeReady() => _completeReady();

  Future<void> suspendAndExit() async {
    if (_suspended) return;
    _suspended = true;
    final Map<String, dynamic> payload = <String, dynamic>{
      'schema': 1,
      ...remote.suspendSnapshot(),
      'shell': <String, dynamic>{'expanded': shell.mode == ShellMode.config},
      'window': <String, dynamic>{
        if (Platform.isWindows || Platform.isLinux || Platform.isMacOS)
          'bounds': await _boundsOrNull(),
      },
    };
    CoreWsSend.send?.call(<String, dynamic>{
      'type': 'plugin.suspendAck',
      'data': <String, dynamic>{
        'ok': true,
        'dumped': true,
        'payload': payload,
        'window_id': windowId,
        'plugin_id': pluginId,
      },
    });
    // 顺序（计划 §4.7）：sidecar 先**等它退出** → 释放单实例锁 → 托盘 → 窗口 → exit。
    // 绝不调 closeAllUiWindows / 托盘 quit（那是"用户退出应用"）。
    try {
      await sidecar.stop();
    } catch (error) {
      debugPrint('挂起退出：停 sidecar 失败（继续）：$error');
    }
    try {
      await SingleInstanceLock.instance.release();
    } catch (error) {
      debugPrint('挂起退出：释放单实例锁失败（继续）：$error');
    }
    try {
      await TrayService.instance.destroy();
    } catch (error) {
      debugPrint('挂起退出：销毁托盘失败（继续）：$error');
    }
    try {
      await windowManager.destroy();
    } catch (_) {
      // 窗口已经不在：直接退进程。
    }
    exit(0);
  }

  Future<List<double>?> _boundsOrNull() async {
    try {
      final Rect rect = await windowManager.getBounds();
      return <double>[rect.left, rect.top, rect.width, rect.height];
    } catch (_) {
      return null;
    }
  }

  void _completeReady() {
    if (!_ready.isCompleted) _ready.complete();
  }
}

/// 发送出口（由 `main` 接上 [CoreWs.send]；生命周期对象不直接持有连接）。
abstract final class CoreWsSend {
  static void Function(Map<String, dynamic> frame)? send;
}
