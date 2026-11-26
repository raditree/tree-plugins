import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

/// 与核心的 WebSocket 长连接（身份声明 + 心跳 + 采集站订阅）。
///
/// 1. 每次建连（含重连）先发 `ui.hello`——核心按它绑定连接归属；
/// 2. 订阅 agent 广播采集站（[stationId]），拿 `station_delivery` 帧；
/// 3. 每 10 秒发 `{"type":"heartbeat"}`（核心判活窗口是 10s×3）。
///
/// 业务帧全部交给 [onFrame]，由 `RemoteService` 解析。
class CoreWs extends ChangeNotifier {
  CoreWs({
    required this.wsBaseUrl,
    required this.token,
    this.helloFrame,
    this.stationId = 'plugin.tree.agent.broadcast.events',
  });

  /// 核心 WS 基址（`ws://127.0.0.1:<port>`）。
  final String wsBaseUrl;

  /// 核心一次性本地 token。
  final String token;

  /// `ui.hello` 帧；null = 没有清单（开发期），不发身份。
  final Map<String, dynamic>? helloFrame;

  /// 要订阅的采集站（agent 广播）。空串 = 不订阅。
  final String stationId;

  /// 收到业务帧的回调。
  void Function(Map<String, dynamic> frame)? onFrame;

  /// 生命周期帧（`plugin.suspend` / `plugin.resume`）的回调（UI 热重启）。
  void Function(Map<String, dynamic> frame)? onLifecycleFrame;

  /// 发一条帧（生命周期握手用：挂起应答）。
  void send(Map<String, dynamic> frame) => _send(frame);

  /// 在同一连接上重发一次 `ui.hello`（能力里带 `ui.lifecycle`）。
  void declareLifecycle(Map<String, dynamic> frame) => _send(frame);

  /// 最近一次建连失败原因（null = 没失败过）。
  ///
  /// UI 热重启用它收尾「等 `plugin.resume`」：连不上核心就没有快照可等，
  /// 界面必须照常起来（离线提示自己会说），不能靠一个定时器兜底。
  final ValueNotifier<String?> connectError = ValueNotifier<String?>(null);

  WebSocket? _socket;
  StreamSubscription<dynamic>? _subscription;
  Timer? _heartbeatTimer;
  Timer? _reconnectTimer;
  int _attempts = 0;
  bool _wanted = false;
  bool _connected = false;

  /// 当前是否已连上核心。
  bool get connected => _connected;

  /// 开始连接（可重复调用；内部先停掉旧连接）。
  void start() {
    _wanted = true;
    _attempts = 0;
    _open();
  }

  /// 主动断开并停止重连。
  void stop() {
    _wanted = false;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    _teardown();
  }

  Future<void> _open() async {
    _teardown();
    if (!_wanted) return;
    final Uri uri = Uri.parse('$wsBaseUrl/ws?token=$token');
    try {
      final WebSocket socket = await WebSocket.connect(uri.toString());
      if (!_wanted) {
        await socket.close();
        return;
      }
      _socket = socket;
      _subscription = socket.listen(
        _onData,
        onError: (Object _) => _scheduleReconnect(),
        onDone: _scheduleReconnect,
        cancelOnError: true,
      );
      _connected = true;
      _attempts = 0;
      connectError.value = null;
      notifyListeners();
      _sendHello();
      _subscribeStation();
      _startHeartbeat();
    } catch (error) {
      connectError.value = '$error';
      debugPrint('[CoreWs] 连接失败：$error');
      _scheduleReconnect();
    }
  }

  void _sendHello() {
    final Map<String, dynamic>? frame = helloFrame;
    if (frame == null) return;
    _send(frame);
  }

  /// 订阅 agent 广播采集站；重连后必须重发（订阅是连接级的）。
  void _subscribeStation() {
    if (stationId.isEmpty) return;
    _send(<String, dynamic>{
      'type': 'station/subscribe',
      'data': <String, dynamic>{
        'station_id': stationId,
        'scope': <String, dynamic>{},
      },
    });
  }

  void _send(Map<String, dynamic> frame) {
    final WebSocket? socket = _socket;
    if (socket == null) return;
    try {
      socket.add(jsonEncode(frame));
    } catch (error) {
      debugPrint('[CoreWs] 发送失败：$error');
    }
  }

  void _startHeartbeat() {
    _heartbeatTimer?.cancel();
    _heartbeatTimer = Timer.periodic(
      const Duration(seconds: 10),
      (_) => _send(<String, dynamic>{'type': 'heartbeat'}),
    );
  }

  void _onData(dynamic data) {
    if (data is! String) return;
    try {
      final Object? decoded = jsonDecode(data);
      if (decoded is! Map<String, dynamic>) return;
      final String? type = decoded['type'] as String?;
      if (type == 'heartbeat' || type == 'pong') return;
      // 生命周期握手（UI 热重启）：`plugin.suspend` / `plugin.resume` 不属业务帧，
      // 先交给 [onLifecycleFrame]；没挂接收方时按未知帧丢弃（旧构建的既有行为）。
      if (type == 'plugin.suspend' ||
          type == 'plugin.resume' ||
          type == 'plugin.suspendAck') {
        onLifecycleFrame?.call(decoded);
        return;
      }
      onFrame?.call(decoded);
    } catch (error) {
      debugPrint('[CoreWs] 帧解析失败（已忽略）：$error');
    }
  }

  void _scheduleReconnect() {
    _teardown();
    if (!_wanted) return;
    _attempts += 1;
    // 2s、4s、6s … 30s 封顶；后台常驻服务不设上限，核心重启后能自己接回。
    final int seconds = (_attempts * 2).clamp(2, 30);
    _reconnectTimer?.cancel();
    _reconnectTimer = Timer(Duration(seconds: seconds), _open);
  }

  void _teardown() {
    _heartbeatTimer?.cancel();
    _heartbeatTimer = null;
    _subscription?.cancel();
    _subscription = null;
    final WebSocket? socket = _socket;
    _socket = null;
    if (socket != null) {
      unawaited(socket.close().catchError((Object _) {}));
    }
    if (_connected) {
      _connected = false;
      notifyListeners();
    }
  }

  @override
  void dispose() {
    _wanted = false;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    _teardown();
    super.dispose();
  }
}
