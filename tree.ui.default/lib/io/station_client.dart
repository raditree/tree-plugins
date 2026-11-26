import 'dart:async';

import 'package:flutter/foundation.dart' show ValueNotifier, debugPrint;
import 'package:tree_ui_default/io/protocol_contract.dart';

import 'core_attachment.dart';
import 'websocket_service.dart';

/// UI 插件的 **WS 站点客户端**（U4）。
///
/// 职责只有三件，刻意不做第四件：
/// 1. **订阅广播站**（`station/subscribe`，目前只订插件生命周期）；
/// 2. 把 `station_delivery` 按 state 分发（`data` 增量、`closed` 终止、`lagged`
///    背压、`reset` 水位归零）；
/// 3. **断线重连后自动重放订阅**，并把"服务下线 / 正在重连"显示成可见状态。
///
/// **不发 `station/trigger`**：功能调用一律走 REST 委派端点；这里没有"从 UI 反向
/// 触发别的插件"的通道。
class StationClient {
  StationClient({
    WebSocketService Function()? connectionFactory,
    this.retryDelays = defaultRetryDelays,
  }) : _connectionFactory = connectionFactory ?? WebSocketService.new;

  /// 订阅失败 / 通道终止后的重订退避（协议 1.1 起有 `station_ack` 才生效）。
  ///
  /// 指数退避 + 次数上限：站点真不可用（插件没装 / 被停用）时退化成几秒一次，
  /// 不会形成重试风暴；用尽后保留横幅，等下一次连接或通道事件再试。
  static const List<Duration> defaultRetryDelays = <Duration>[
    Duration(seconds: 1),
    Duration(seconds: 2),
    Duration(seconds: 4),
    Duration(seconds: 8),
    Duration(seconds: 16),
  ];

  /// 可重试的错误码（其余码重试也不会变，直接放弃）。
  static const Set<String> _retryableCodes = <String>{
    StationErrorCodes.stationNotFound,
    StationErrorCodes.identityRequired,
    StationErrorCodes.identityQueueOverflow,
    StationErrorCodes.subscribeRejected,
  };

  /// 应用级单例（一条独立连接，只承载站点订阅）。
  static final StationClient instance = StationClient();

  /// 插件生命周期广播站：载荷 = `{plugin_id, lifecycle, generation, ...}`。
  ///
  /// 与旧 `plugin_status` 帧不是一条通道：这是站点化后的"核心推给你"，
  /// 插件面板继续用既有 `plugin_status` 帧（同一条 WS 连接照常可达）。
  static const String pluginStateStation = 'system.broadcast.plugin.state';

  /// **agent 领域事件站**（A4）：`tree.agent` 自建广播站的固定 id。
  ///
  /// 与插件仓 `kAgentEventsStationId` 同串（插件不能 import 协议包，故两侧各留
  /// 一份常量；改名必须先改 `docs/pluginization/agent_pluginization.md`）。
  static const String agentEventsStation = 'plugin.tree.agent.broadcast.events';

  /// **产线任务状态站**（Task 9）：`{type:'production.task_state', line_id,
  /// seq, snapshot_seq, task, line}`；seq 单调递增，gap = 漏帧。
  static const String productionTaskStateStation =
      'plugin.tree.production.line.broadcast.task_state';

  /// 默认订阅集合。
  static const Set<String> defaultStations = <String>{
    pluginStateStation,
    agentEventsStation,
    productionTaskStateStation,
  };

  final WebSocketService Function() _connectionFactory;

  /// 重订退避表（测试可注入毫秒级，避免等待真实秒数）。
  final List<Duration> retryDelays;

  final Set<String> _stations = <String>{};

  /// 已确认生效的订阅（ack ok 或继续收到该站投递）。
  final Set<String> _subscribed = <String>{};

  /// 每个站点的重试次数 / 在途计时器（连接重放时整体清空）。
  final Map<String, int> _retryAttempts = <String, int>{};
  final Map<String, Timer> _retryTimers = <String, Timer>{};

  /// 当前横幅是由哪个站点引起的（该站恢复后精确清掉，不被别的站投递误清）。
  String? _offlineStationId;
  final StreamController<StationDelivery> _deliveries =
      StreamController<StationDelivery>.broadcast();

  /// 可见的离线状态：null = 正常；非 null = 给用户看的可读原因。
  ///
  /// `closed` 帧与连接断开都会写入；连接确认（宽限期无错误）后清空。
  final ValueNotifier<String?> offlineReason = ValueNotifier<String?>(null);

  /// 重放订阅的次数（诊断 / 测试用：重连后必须 +1）。
  int subscribePasses = 0;

  WebSocketService? _ws;
  bool _started = false;

  /// 已订阅的站点（只读视图）。
  Set<String> get stations => Set<String>.unmodifiable(_stations);

  /// 站点投递流（data / closed / lagged / reset 都会到达，调用方按 state 处理）。
  Stream<StationDelivery> get deliveries => _deliveries.stream;

  bool get isOffline => offlineReason.value != null;

  /// 开始站点连接并订阅；重复调用无副作用。
  ///
  /// [stations] 为空时用 [defaultStations]；[connectionFactory] 仅测试注入。
  void start({
    Iterable<String>? stations,
    WebSocketService Function()? connectionFactory,
  }) {
    if (_started) return;
    _started = true;
    _stations.addAll(stations ?? defaultStations);

    final WebSocketService ws = (connectionFactory ?? _connectionFactory)();
    _ws = ws;
    ws.onMessage = handleFrame;
    ws.onConnectionChange = (bool connected) {
      if (connected) {
        // WebSocketChannel.connect 是惰性的：此刻只是"发起建连"，但写入会缓冲，
        // 因此订阅可以立即发出；真正的"确认在线"由 onSessionReady 给出。
        _subscribeAll(ws);
        // 重连后身份要重发（协议 1.1：身份可以晚到，但重连必须重报）；
        // 顺带把 `ui.lifecycle` 能力带上，核心才会在热重启时指名这条连接。
        final Map<String, dynamic>? hello = _lifecycleHello;
        if (hello != null) ws.send(hello);
      } else {
        _cancelAllRetries();
        _offlineStationId = null;
        offlineReason.value = '与核心的连接已断开，正在重连…';
      }
    };
    ws.onSessionReady = () {
      // 宽限期无错误 = 本次连接可用：清掉离线提示（closed 若仍在会再次写入）。
      _offlineStationId = null;
      offlineReason.value = null;
    };
    ws.connect(CoreAttachment.instance.token);
  }

  /// 停止（主要给测试与登出场景用）。
  void stop() {
    _cancelAllRetries();
    _retryAttempts.clear();
    _subscribed.clear();
    _offlineStationId = null;
    _ws?.disconnect();
    _ws = null;
    _started = false;
    offlineReason.value = null;
  }

  /// 订阅所有已登记站点。重连时由 [WebSocketService.onConnectionChange] 再次调用。
  ///
  /// 新一轮连接 = 重试预算归零：上一轮失败留下的退避不再沿用。
  void _subscribeAll(WebSocketService ws) {
    if (_stations.isEmpty) return;
    _cancelAllRetries();
    _retryAttempts.clear();
    _subscribed.clear();
    _lastSeq.clear();
    dataFrames = 0;
    framesSeen = 0;
    subscribePasses += 1;
    for (final String stationId in _stations) {
      _sendSubscription(ws, WsInboundType.stationSubscribe, stationId);
    }
  }

  void _sendSubscription(WebSocketService ws, String type, String stationId) {
    ws.send(<String, dynamic>{
      'type': type,
      'data': <String, dynamic>{
        'station_id': stationId,
        // 通配：UI 不按团队 / 员工隔离收件，由核心按发布方归属过滤。
        'scope': <String, dynamic>{},
      },
    });
  }

  /// **按需订阅**一个广播站（例如打开终端时订执行器的输出站）。
  ///
  /// 登记进 [_stations]（重连重放的唯一依据），因此断线重连后**不需要**调用方
  /// 自己重订；未连接时只登记，连上后 [_subscribeAll] 会带上它。
  void subscribeStation(String stationId) {
    final String id = stationId.trim();
    if (id.isEmpty || !_stations.add(id)) return;
    final WebSocketService? ws = _ws;
    if (ws != null) _sendSubscription(ws, WsInboundType.stationSubscribe, id);
  }

  /// 撤销按需订阅（会话结束后调用；核心收到即停投该站）。
  void unsubscribeStation(String stationId) {
    final String id = stationId.trim();
    if (id.isEmpty || !_stations.remove(id)) return;
    // 该站的 topic 水位不再有意义：留着只会在下次订阅时误丢首帧。
    _lastSeq.removeWhere(
      (String topic, int _) => topic.startsWith('terminal.'),
    );
    _cancelRetry(id);
    _retryAttempts.remove(id);
    _subscribed.remove(id);
    if (_offlineStationId == id) {
      _offlineStationId = null;
      offlineReason.value = null;
    }
    final WebSocketService? ws = _ws;
    if (ws != null) {
      _sendSubscription(ws, WsInboundType.stationUnsubscribe, id);
    }
  }

  /// 每个 topic 的**本地水位**（A4/U4）：只接受单调递增的 `seq`。
  final Map<String, int> _lastSeq = <String, int>{};

  /// 检测到的**跳号次数**（诊断用；跳号意味着丢过帧，应按 `lagged` 处理）。
  int seqGaps = 0;

  /// 本次订阅后收到的**数据帧数**（诊断：证明"这条路到底通不通"）。
  ///
  /// 只靠 `delivered` 这类核心侧计数分不清"发了没入队"和"入队了没人读"：
  /// 这里在**消费端**记首帧，日志里一行就能定性。
  int dataFrames = 0;

  /// 已进入 [handleFrame] 的帧数（诊断：区分"没到"与"到了被过滤"）。
  int framesSeen = 0;

  /// 生命周期帧（`plugin.suspend` / `plugin.resume`）的接收方。
  ///
  /// 由 `UiLifecycleClient` 挂上；为 null 时这两条帧按未知帧丢弃（旧构建的既有行为）。
  void Function(Map<String, dynamic> frame)? onLifecycleFrame;

  /// 补发一次 `ui.hello`（同一连接重绑身份），能力里带 [UiCapabilities.lifecycle]。
  ///
  /// 为什么复用 `ui.hello` 而不是新造一条帧：核心的连接身份本来就是 hello 建的，
  /// 同一插件重新声明只是把能力集更新一次（`_handleHello` 允许同插件重入）。
  void declareLifecycle(Map<String, dynamic> helloFrame) {
    _lifecycleHello = helloFrame;
    _ws?.send(helloFrame);
  }

  /// 发一条生命周期上行帧（挂起应答）。连接不在时返回 false（调用方仍会退出）。
  bool sendLifecycleFrame(Map<String, dynamic> frame) {
    final WebSocketService? ws = _ws;
    if (ws == null) return false;
    ws.send(frame);
    return true;
  }

  Map<String, dynamic>? _lifecycleHello;

  /// 某个 topic 的当前水位（测试与排障用）。
  int? lastSeqFor(String topic) => _lastSeq[topic];

  /// 处理一帧下行消息（非 `station_delivery` 一律忽略）。
  ///
  /// 公开可见是为了让测试在不起真实 socket 的情况下验证四态语义。
  void handleFrame(Map<String, dynamic> frame) {
    framesSeen += 1;
    // 生命周期握手（UI 热重启）：走同一条连接，但不属于站点事务
    // （没有 station_id / 没有回执码），先交给 [onLifecycleFrame]。
    if (PluginLifecycleFrames.all.contains(frame['type'])) {
      onLifecycleFrame?.call(frame);
      return;
    }
    if (framesSeen <= 40) {
      debugPrint(
        '[Station] 收帧 #$framesSeen type=${frame['type']} '
        'state=${frame['state']}',
      );
    }
    // 协议 1.1：每条站点请求都有一条 station_ack（成功也回）。
    final StationAck? ack = StationAck.fromFrame(frame);
    if (ack != null) {
      _handleAck(ack);
      return;
    }
    final StationDelivery? delivery = StationDelivery.fromFrame(frame);
    if (delivery == null) {
      // 核心拒绝站点请求走普通 error 帧（例如 ui.hello 之前就订阅）。过去一律
      // 静默吞掉，"订不上站"就表现成"界面完全没有实时帧"，且没有可查日志。
      if (frame['type'] == WsOutboundType.error) {
        debugPrint('[Station] 核心拒绝：${frame['data']}');
      }
      return;
    }
    switch (delivery.state) {
      case StationDeliveryState.data:
        if (!_acceptSeq(delivery)) return;
        _noteHealthy(delivery.stationId);
        dataFrames += 1;
        if (dataFrames == 1) {
          // 每次（重）订阅只打一行：既证明链路通，也不刷屏。
          debugPrint('[Station] 首帧到达：${delivery.topic}（${delivery.stationId}）');
        }
        _deliveries.add(delivery);
      case StationDeliveryState.closed:
        // 终止订阅：必须先让用户看见，不能静默失效。
        _subscribed.remove(delivery.stationId);
        _offlineStationId = delivery.stationId;
        offlineReason.value = '服务下线：${delivery.reason ?? delivery.stationId}';
        _deliveries.add(delivery);
        // 站点还在“想要的集合”里 ⇒ 插件可能只是重启，按退避重订。
        if (_stations.contains(delivery.stationId)) {
          _retryAttempts.remove(delivery.stationId);
          _scheduleRetry(delivery.stationId);
        }
      case StationDeliveryState.lagged:
        // 背压：帧丢了，调用方需要重新拉快照（这里只透传，不猜快照端点）。
        debugPrint('[Station] 队列溢出，需重新拉快照：${delivery.stationId}');
        _deliveries.add(delivery);
      case StationDeliveryState.reset:
        // 插件重启后 seq 归零：清空该站水位（全清，避免拿到旧 topic 的残留）。
        _lastSeq.clear();
        _noteHealthy(delivery.stationId);
        _deliveries.add(delivery);
    }
  }

  /// 处理 `station_ack`：成功确认、失败按码退避重订。
  void _handleAck(StationAck ack) {
    // UI 只发订阅（退订也发，但重试入口只有订阅）。
    if (ack.request != StationRequestName.subscribe) return;
    final String id = ack.stationId;
    if (id.isEmpty || !_stations.contains(id)) return;
    if (ack.ok) {
      _noteHealthy(id);
      return;
    }
    _subscribed.remove(id);
    _offlineStationId = id;
    offlineReason.value =
        '实时通道未建立：'
        '${ack.message.trim().isEmpty ? ack.code : ack.message.trim()}';
    debugPrint('[Station] 订阅 $id 被拒（${ack.code}）：${ack.message}');
    if (_retryableCodes.contains(ack.code)) {
      _scheduleRetry(id);
    }
  }

  /// 通道健康（收到投递或成功回执）：清掉该站的重试与横幅。
  void _noteHealthy(String stationId) {
    _subscribed.add(stationId);
    _retryAttempts.remove(stationId);
    _cancelRetry(stationId);
    if (_offlineStationId == stationId) {
      _offlineStationId = null;
      offlineReason.value = null;
    }
  }

  /// 安排一次退避重订；次数用尽即放弃（横幅保留，等下一次连接事件）。
  void _scheduleRetry(String stationId) {
    if (!_stations.contains(stationId)) return;
    final int attempt = _retryAttempts[stationId] ?? 0;
    if (attempt >= retryDelays.length) return;
    _retryTimers.remove(stationId)?.cancel();
    _retryAttempts[stationId] = attempt + 1;
    _retryTimers[stationId] = Timer(retryDelays[attempt], () {
      _retryTimers.remove(stationId);
      final WebSocketService? ws = _ws;
      if (ws == null || !_stations.contains(stationId)) return;
      _sendSubscription(ws, WsInboundType.stationSubscribe, stationId);
    });
  }

  void _cancelRetry(String stationId) {
    _retryTimers.remove(stationId)?.cancel();
  }

  void _cancelAllRetries() {
    for (final Timer timer in _retryTimers.values) {
      timer.cancel();
    }
    _retryTimers.clear();
  }

  /// 水位判定：重复直接丢弃；**序号倒退按「新订阅」重对齐**（不能静默丢）；
  /// 跳号记一次 gap 但仍然投递（不静默丢）。
  ///
  /// 没有 `topic` 或没有 `seq` 的投递（如生命周期站）不参与水位。
  bool _acceptSeq(StationDelivery delivery) {
    final String? topic = delivery.topic;
    final int? seq = delivery.seq;
    if (topic == null || topic.isEmpty || seq == null) return true;
    final int? last = _lastSeq[topic];
    if (last != null && seq <= last) {
      if (seq == last) return false; // 同一帧重播：正常丢弃
      // 倒退 = 对端已从 1 重新计数（新订阅 / 核心重启），而 `reset` 没到。
      // 过去这里按重复静默丢弃 ⇒ 之后每一帧都更小 ⇒ 全部丢光，界面只剩快照
      // 同步、停止键永远不亮。现在按新订阅处理：清空水位（全部 topic，因为
      // reset 本就清全部）、记一次重对齐，并**请求上层重拉一次快照**。
      _lastSeq.clear();
      seqGaps += 1;
      debugPrint('[Station] $topic 序号倒退：$last → $seq（按新订阅重对齐，已请求重拉快照）');
      _deliveries.add(
        StationDelivery(
          stationId: delivery.stationId,
          point: delivery.point,
          state: StationDeliveryState.lagged,
          reason: '序号倒退（$last → $seq），按新订阅重新对齐',
        ),
      );
    } else if (last != null && seq > last + 1) {
      seqGaps += 1;
      debugPrint('[Station] $topic 跳号：$last → $seq（已记 gap，不静默）');
    }
    _lastSeq[topic] = seq;
    return true;
  }
}
