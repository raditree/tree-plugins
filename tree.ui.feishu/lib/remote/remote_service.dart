import 'dart:async';
import 'dart:math';

import 'package:flutter/foundation.dart';

import '../io/config_store.dart';
import '../io/core_api.dart';
import '../io/core_ws.dart';
import '../io/sidecar_client.dart';
import 'cards.dart';
import 'chat_bindings.dart';
import 'commands.dart';
import 'ports.dart';

/// 单条飞书文本消息的软上限：超过就分片发（飞书硬限 150 KB，这里按字符数
/// 保守切，保证一条消息在手机上也不至于刷屏）。
const int kFeishuChunkRunes = 6000;

/// 绑定码有效期。
const Duration kBindCodeTtl = Duration(minutes: 10);

/// 一轮远程执行（一个飞书会话同时只允许一轮）。
class _Turn {
  _Turn({
    required this.chatId,
    required this.agentId,
    required this.sessionId,
    required this.placeholderId,
    required this.startedAt,
  }) : activityMessageId = placeholderId;

  final String chatId;
  final String agentId;
  String sessionId;

  /// 本轮最早那张占位卡（保留 id 供日志/兼容；真正被更新的是 [activityMessageId]）。
  final String placeholderId;

  /// **当前进度卡**：保活、状态行、最终答复都写这一张。
  ///
  /// 每次推一条中途消息（思考 / 工具调用）之后就**换一张新卡**（见
  /// [_RemoteServiceX.rotateActivity]）：否则中途消息会把那张卡"占住"，后续状态
  /// 与最终答复无处可写——现场表现正是"出现一条中途消息后，后面就再也不推了"。
  String activityMessageId;

  final DateTime startedAt;

  /// `msg_start` 给每个段一个 id；这里按 id 累积内容。
  final Map<String, _Segment> segments = <String, _Segment>{};

  /// 最后一段闭合的正文（飞书最终答复取它）。
  String finalText = '';

  /// 最近一段**已闭合但还没推送**的正文。
  ///
  /// 正文段结束时还不知道它是不是本轮最终答复：先留在这里，等下一段正文 / 工具
  /// 调用 / 提问到来时确认"后面还有活"，才作为中途消息推出去（见 [_flushPendingText]）。
  /// 本轮直接收尾时它就是最终答复，不额外刷屏。
  String pendingText = '';

  /// 已推过的中途消息条数（诊断用）。
  int midwayCards = 0;

  int lastKeepaliveMinute = 0;
  String pendingQuestionId = '';
}

class _Segment {
  _Segment(this.kind);

  final String kind;
  final StringBuffer buffer = StringBuffer();
}

class _PendingQuestion {
  _PendingQuestion({required this.id, required this.options, required this.count});

  final String id;

  /// 单选题的候选值（多问时为空）。
  final List<String> options;
  final int count;
}

/// 飞书 ↔ TREE agent 的控制面。
///
/// 职责（S3/S4）：
/// 1. **鉴权**：未绑定会话只认 `/bind <绑定码>`；绑定后校验 open_id；
/// 2. **命令**：/help /new /agents /sessions /agent /stop /status /unbind；
/// 3. **消息流**：转发给 agent，先发占位消息，本轮结束**原地更新**成最终答复；
/// 4. **保活**：工作中按 `keepaliveSeconds` 原地更新同一条"已工作 xxx min"；
/// 5. **提问**：`ask_user_question` 推到飞书，用户回复即作答。
///
/// 也是 [ChangeNotifier]：悬浮球按 [activeCount] 显示"有几轮在跑"、并据此呼吸——
/// 轮次开始 / 结束时各通知一次（除此之外没人关心它的变化）。
class RemoteService extends ChangeNotifier {
  RemoteService({
    required this.sender,
    required this.gateway,
    required this.bindings,
    required this.configOf,
    required this.onBindingsChanged,
    this.ws,
    DateTime Function()? now,
    int Function()? randomSeed,
  }) : _now = now ?? DateTime.now {
    _random = randomSeed == null ? Random.secure() : Random(randomSeed());
  }

  final FeishuSender sender;
  final AgentGateway gateway;
  final ChatBindingStore bindings;
  final FeishuConfig Function() configOf;
  final void Function()? onBindingsChanged;
  final CoreWs? ws;
  final DateTime Function() _now;
  late final Random _random;

  Timer? _keepaliveTimer;
  bool _disposed = false;

  /// 当前绑定码（悬浮球"安全"页生成，10 分钟有效）。
  String? bindCode;
  DateTime? bindCodeExpiresAt;

  /// 最近一次错误（界面可显示；成功操作会清空）。
  String lastError = '';

  final Map<String, _Turn> _turns = <String, _Turn>{};
  final Map<String, _PendingQuestion> _pendingQuestions =
      <String, _PendingQuestion>{};
  final Map<String, Future<void>> _queues = <String, Future<void>>{};

  /// 从广播帧里跟踪到的"正在跑"的会话（`agentId|sessionId`）。
  ///
  /// 用于会话锁定（运行中不允许 `/new`）：外部（桌面端）发起的执行没有本地轮次，
  /// 只有广播帧能证明它还在跑。
  final Set<String> _runningSessions = <String>{};

  int get activeCount => _turns.length;

  bool get hasBindCode =>
      bindCode != null &&
      bindCodeExpiresAt != null &&
      _now().isBefore(bindCodeExpiresAt!);

  String get bindCodeText => hasBindCode ? bindCode! : '';

  /// 生成新的 6 位绑定码（旧码立即失效）。
  String generateBindCode() {    final String code = List<String>.generate(
      6,
      (_) => '${_random.nextInt(10)}',
    ).join();
    bindCode = code;
    bindCodeExpiresAt = _now().add(kBindCodeTtl);
    return code;
  }

  void clearBindCode() {
    bindCode = null;
    bindCodeExpiresAt = null;
  }

  /// 解除某个飞书会话的绑定（安全页 / 命令页共用）。
  Future<void> unbind(String chatId) async {
    _turns.remove(chatId);
    _pendingQuestions.remove(chatId);
    _notifyTurns();
    await bindings.remove(chatId);
    onBindingsChanged?.call();
  }

  /// 是否从上一世快照续上了（热重启）：为 true 时**不许**再走
  /// [recoverActiveTurns]——那是崩溃语义，会把还在跑的轮次改成"已中断"。
  bool restoredFromSnapshot = false;

  /// 本世要交给下一世的视图状态（计划 §5.3）：窗口/壳 + 在途轮次 + 待答提问。
  ///
  /// **只放视图状态**：轮次的占位 / 进度卡 id、已累积的文本段、保活分钟数。
  /// 真相（消息、工具结果、轮次状态）仍在核心与 tree.agent 那边。
  Map<String, dynamic> suspendSnapshot() => <String, dynamic>{
    'turns': <Map<String, dynamic>>[
      for (final _Turn turn in _turns.values)
        <String, dynamic>{
          'chat_id': turn.chatId,
          'agent_id': turn.agentId,
          'session_id': turn.sessionId,
          'placeholder_id': turn.placeholderId,
          'activity_message_id': turn.activityMessageId,
          'started_at': turn.startedAt.millisecondsSinceEpoch,
          'final_text': turn.finalText,
          'pending_text': turn.pendingText,
          'midway_cards': turn.midwayCards,
          'last_keepalive_minute': turn.lastKeepaliveMinute,
          'pending_question_id': turn.pendingQuestionId,
          'segments': <Map<String, dynamic>>[
            for (final MapEntry<String, _Segment> entry in turn.segments.entries)
              <String, dynamic>{
                'id': entry.key,
                'kind': entry.value.kind,
                'text': entry.value.buffer.toString(),
              },
          ],
        },
    ],
    'pending_questions': <Map<String, dynamic>>[
      for (final MapEntry<String, _PendingQuestion> entry
          in _pendingQuestions.entries)
        <String, dynamic>{
          'chat_id': entry.key,
          'id': entry.value.id,
          'options': entry.value.options,
          'count': entry.value.count,
        },
    ],
  };

  /// 从上一世快照恢复（热重启路径；**不**调用 [recoverActiveTurns]）。
  ///
  /// 恢复后仍有 [start] 的保活定时器与 agent 广播：轮次是否真的还在跑，由
  /// 核心广播（`agent_status` / `msg_*`）说话；只有"核心也说不跑了"才把占位卡
  /// 收口成中断。这就是热重启与崩溃的区别（计划 §4.7）。
  void restoreFromSnapshot(Object? payload) {
    if (payload is! Map) return;
    final Object? turns = payload['turns'];
    if (turns is List) {
      for (final Object? raw in turns) {
        if (raw is! Map) continue;
        final Map<String, dynamic> item = raw.map(
          (Object? k, Object? v) => MapEntry(k.toString(), v),
        );
        final String chatId = '${item['chat_id'] ?? ''}';
        if (chatId.isEmpty) continue;
        final _Turn turn = _Turn(
          chatId: chatId,
          agentId: '${item['agent_id'] ?? ''}',
          sessionId: '${item['session_id'] ?? ''}',
          placeholderId: '${item['placeholder_id'] ?? ''}',
          startedAt: DateTime.fromMillisecondsSinceEpoch(
            (item['started_at'] as num?)?.toInt() ?? 0,
          ),
        );
        turn.activityMessageId = '${item['activity_message_id'] ?? ''}';
        turn.finalText = '${item['final_text'] ?? ''}';
        turn.pendingText = '${item['pending_text'] ?? ''}';
        turn.midwayCards = (item['midway_cards'] as num?)?.toInt() ?? 0;
        turn.lastKeepaliveMinute =
            (item['last_keepalive_minute'] as num?)?.toInt() ?? 0;
        turn.pendingQuestionId = '${item['pending_question_id'] ?? ''}';
        final Object? segments = item['segments'];
        if (segments is List) {
          for (final Object? seg in segments) {
            if (seg is! Map) continue;
            final String id = '${seg['id'] ?? ''}';
            if (id.isEmpty) continue;
            final _Segment segment = _Segment('${seg['kind'] ?? 'text'}');
            segment.buffer.write('${seg['text'] ?? ''}');
            turn.segments[id] = segment;
          }
        }
        _turns[chatId] = turn;
      }
    }
    final Object? pending = payload['pending_questions'];
    if (pending is List) {
      for (final Object? raw in pending) {
        if (raw is! Map) continue;
        final String chatId = '${raw['chat_id'] ?? ''}';
        if (chatId.isEmpty) continue;
        _pendingQuestions[chatId] = _PendingQuestion(
          id: '${raw['id'] ?? ''}',
          options: <String>[
            for (final Object? option
                in (raw['options'] as List<Object?>? ?? const <Object?>[]))
              if (option is String) option,
          ],
          count: (raw['count'] as num?)?.toInt() ?? 1,
        );
      }
    }
    restoredFromSnapshot = _turns.isNotEmpty || _pendingQuestions.isNotEmpty;
    _notifyTurns();
  }

  /// 插件重启后收尾：内存里的轮次已经丢了，把上次遗留的占位消息改成"已中断"，
  /// 否则用户会一直看到「已工作 12 min」却等不到结果。
  Future<void> recoverActiveTurns() async {
    bool changed = false;
    for (final ChatBinding binding in bindings.all) {
      if (!binding.hasActive) continue;
      if (binding.activeMessageId.isNotEmpty) {
        await _update(
          binding.activeMessageId,
          '（TREE 插件重启，本轮已中断；结果请在桌面端查看）',
        );
      }
      binding.clearActive();
      await bindings.put(binding);
      changed = true;
    }
    if (changed) onBindingsChanged?.call();
  }

  /// 接线：订 agent 广播、起保活定时器。
  void start() {
    ws?.onFrame = handleFrame;
    _keepaliveTimer?.cancel();
    _keepaliveTimer = Timer.periodic(
      const Duration(seconds: 5),
      (_) => unawaited(_tickKeepalive()),
    );
  }

  @override
  void dispose() {
    _disposed = true;
    _keepaliveTimer?.cancel();
    _keepaliveTimer = null;
    if (ws?.onFrame == handleFrame) ws?.onFrame = null;
    super.dispose();
  }

  /// 轮次集合变化时通知界面（悬浮球的活跃计数 / 呼吸光环）。
  void _notifyTurns() {
    if (_disposed) return;
    notifyListeners();
  }

  // ── 入站：飞书消息 ────────────────────────────────────────────────

  /// 由 `SidecarClient.onMessage` 调用；按会话串行处理（同一会话的消息不乱序）。
  Future<void> onMessage(SidecarMessage message) {
    return _enqueue(message.chatId, () => _handleMessage(message));
  }

  Future<void> _handleMessage(SidecarMessage message) async {
    if (_disposed) return;
    final String text = message.text.trim();
    if (text.isEmpty) return;
    final ChatBinding? binding = bindings.get(message.chatId);
    if (binding == null || !binding.isBound) {
      final FeishuCommand? command = parseCommand(text);
      if (command?.name == 'bind') {
        await _handleBind(message, command!.args);
        return;
      }
      await _send(
        message.chatId,
        '这个会话还没有绑定 TREE。\n'
        '请打开悬浮球 → 安全页生成 6 位绑定码，然后发送 /bind <6位码>。',
      );
      return;
    }
    if (binding.openId.isNotEmpty &&
        message.openId.isNotEmpty &&
        binding.openId != message.openId) {
      await _send(message.chatId, '该会话已绑定其他飞书账号，已拒绝。');
      return;
    }
    if (message.isGroup) {
      if (!configOf().groupsEnabled) {
        await _send(message.chatId, '群聊远程控制未开启（悬浮球 → 消息页可开启）。');
        return;
      }
      if (!message.mentioned) return; // 群里不 @ 不响应
    }
    final FeishuCommand? command = parseCommand(text);
    if (command != null) {
      await _handleCommand(message, binding, command);
      return;
    }
    final _PendingQuestion? pending = _pendingQuestions[message.chatId];
    if (pending != null) {
      await _answerPending(message, pending);
      return;
    }
    await _forward(message, binding);
  }

  Future<void> _handleBind(SidecarMessage message, String code) async {
    if (!hasBindCode) {
      await _send(message.chatId, '绑定码不存在或已过期，请在悬浮球里重新生成。');
      return;
    }
    if (code.trim() != bindCode) {
      await _send(message.chatId, '绑定码不正确。');
      return;
    }
    if (message.isGroup && !configOf().groupsEnabled) {
      await _send(message.chatId, '群聊远程控制未开启，请先在悬浮球 → 消息页开启。');
      return;
    }
    final FeishuConfig config = configOf();
    final ChatBinding binding = ChatBinding(
      chatId: message.chatId,
      chatType: message.chatType,
      openId: message.openId,
      agentId: config.agentId,
      boundAt: _now().millisecondsSinceEpoch,
    );
    await bindings.put(binding);
    clearBindCode();
    onBindingsChanged?.call();
    // 文案里只出现 agent 名字（不暴露 id；查不到就只提示去 /agents 看）。
    String agentLine = '还没有选择 agent，发送 /agents 选择。';
    if (config.agentId.isNotEmpty) {
      String name = '';
      try {
        name = _agentNameOf(await gateway.agents(), config.agentId);
      } catch (_) {
        // 读不到列表不影响绑定结果，退回中性文案。
      }
      agentLine = name.isEmpty
          ? '已选择 agent（发送 /agents 查看或切换）。'
          : '当前 agent：$name';
    }
    await _send(
      message.chatId,
      '绑定成功。\n$agentLine\n发送 /help 查看命令。',
    );
  }

  Future<void> _handleCommand(
    SidecarMessage message,
    ChatBinding binding,
    FeishuCommand command,
  ) async {
    switch (command.name) {
      case 'help':
        await _send(message.chatId, kHelpText);
        return;
      case 'bind':
        await _send(message.chatId, '当前会话已经绑定，无需重复绑定。');
        return;
      case 'unbind':
        _turns.remove(message.chatId);
        _pendingQuestions.remove(message.chatId);
        await bindings.remove(message.chatId);
        onBindingsChanged?.call();
        await _send(message.chatId, '已解除绑定。重新绑定请发送 /bind <6位码>。');
        return;
      case 'agents':
        await _handleAgents(message.chatId, binding);
        return;
      case 'sessions':
        await _sendSessionPicker(message.chatId, binding);
        return;
      case 'agent':
        await _handleAgentSwitch(message.chatId, binding, command.args);
        return;
      case 'new':
        await _handleNewSession(message.chatId, binding, command.args);
        return;
      case 'stop':
        await _handleStop(message.chatId, binding);
        return;
      case 'status':
        await _handleStatus(message.chatId, binding);
        return;
      default:
        await _send(
          message.chatId,
          '未知命令：/${command.name}。发送 /help 查看可用命令。',
        );
    }
  }

  Future<void> _handleAgents(String chatId, ChatBinding binding) async {
    await _sendAgentPicker(chatId, binding);
  }

  /// 发 agent 选择卡：下拉里**只有名字**，`value` 才是 id（用户看不到 id）。
  Future<void> _sendAgentPicker(String chatId, ChatBinding binding) async {
    try {
      final List<AgentSummary> agents = await gateway.agents();
      if (agents.isEmpty) {
        await _send(chatId, '当前没有可用的 agent。');
        return;
      }
      final String agentId = _agentFor(binding);
      await _sendCard(
        chatId,
        agentPickerCard(
          agents: agents,
          currentAgentId: agentId,
          currentAgentName: _agentNameOf(agents, agentId),
        ),
        what: 'agent 选择卡',
      );
    } catch (error) {
      await _send(chatId, '读取 agent 列表失败：$error');
    }
  }

  /// 发会话选择卡：默认只列最近 [kSessionPageSize] 个，「加载更早会话」每次 +10。
  Future<void> _sendSessionPicker(
    String chatId,
    ChatBinding binding, {
    int limit = kSessionPageSize,
  }) async {
    final String agentId = _agentFor(binding);
    if (agentId.isEmpty) {
      await _send(chatId, '还没有选择 agent，先发送 /agents 选择。');
      return;
    }
    try {
      final List<AgentSummary> agents = await gateway.agents();
      final List<AgentSessionSummary> all = await gateway.sessions(agentId);
      final int pageSize = limit < kSessionPageSize ? kSessionPageSize : limit;
      await _sendCard(
        chatId,
        sessionPickerCard(
          agentName: _agentNameOf(agents, agentId),
          sessions: all.take(pageSize).toList(growable: false),
          total: all.length,
          limit: pageSize,
          currentSessionId: binding.sessionId,
          currentSessionTitle: binding.title,
          now: _now(),
        ),
        what: '会话选择卡',
      );
    } catch (error) {
      await _send(chatId, '读取会话列表失败：$error');
    }
  }

  static String _agentNameOf(List<AgentSummary> agents, String agentId) {
    for (final AgentSummary agent in agents) {
      if (agent.id == agentId) return agent.name;
    }
    return '';
  }

  /// 新建会话的自动标题（用户没填标题时用）。
  String _autoSessionTitle() {
    final DateTime now = _now();
    String two(int value) => value.toString().padLeft(2, '0');
    return '远程会话 ${now.year}-${two(now.month)}-${two(now.day)} '
        '${two(now.hour)}:${two(now.minute)}';
  }


  Future<void> _handleAgentSwitch(
    String chatId,
    ChatBinding binding,
    String query,
  ) async {
    if (query.isEmpty) {
      await _send(chatId, '用法：/agent <名字>（先发送 /agents 打开选择卡）');
      return;
    }
    try {
      final List<AgentSummary> agents = await gateway.agents();
      final String needle = query.toLowerCase();
      AgentSummary? match;
      for (final AgentSummary agent in agents) {
        if (agent.id.toLowerCase() == needle) {
          match = agent;
          break;
        }
      }
      if (match == null) {
        for (final AgentSummary agent in agents) {
          if (agent.name.toLowerCase() == needle) {
            match = agent;
            break;
          }
        }
      }
      if (match == null) {
        final List<AgentSummary> partial = agents
            .where(
              (AgentSummary a) =>
                  a.id.toLowerCase().contains(needle) ||
                  a.name.toLowerCase().contains(needle),
            )
            .toList(growable: false);
        if (partial.length == 1) match = partial.first;
      }
      if (match == null) {
        await _send(chatId, '没有找到 agent「$query」。发送 /agents 查看列表。');
        return;
      }
      binding.agentId = match.id;
      binding.sessionId = '';
      binding.title = '';
      await _detachTurn(chatId, '已切换 agent，本会话后续进度不再推送到这条卡。');
      await bindings.put(binding);
      onBindingsChanged?.call();
      await _send(chatId, '已切换到 ${match.name}，下一次消息会新开会话。');
    } catch (error) {
      await _send(chatId, '切换 agent 失败：$error');
    }
  }

  Future<void> _handleNewSession(
    String chatId,
    ChatBinding binding,
    String title,
  ) async {
    final String agentId = _agentFor(binding);
    if (agentId.isEmpty) {
      await _send(chatId, '还没有选择 agent，发送 /agents 选择。');
      return;
    }
    // **不设会话锁**（用户 2026-11-29）：「运行中不允许换会话」会让远程彻底卡住
    // ——旧会话还在跑，用户却既换不了也发不了新消息。现在随时可换：在途轮次从
    // 推送表里摘掉并收口它那张卡（旧会话本身照常在 TREE 里跑完），新会话成为
    // 之后唯一盯的目标。
    try {
      final String effective = title.trim().isEmpty
          ? _autoSessionTitle()
          : title.trim();
      final String sessionId = await gateway.createSession(
        agentId,
        title: effective,
      );
      await _detachTurn(chatId, '已新建会话，本会话后续进度不再推送到这条卡。');
      binding.agentId = agentId;
      binding.sessionId = sessionId;
      binding.title = effective;
      await bindings.put(binding);
      onBindingsChanged?.call();
      await _send(chatId, '已新建会话「$effective」，后续执行进度会推送到这里。');
    } catch (error) {
      await _send(chatId, '新建会话失败：$error');
    }
  }

  // ── 卡片交互（按钮 / 表单提交） ───────────────────────────────────

  /// 卡片回调入口（sidecar 的 `card_action` 帧）。
  ///
  /// 与消息走同一条会话串行队列：同一会话里「点按钮切换」与「发文本」不会互相
  /// 抢绑定关系（后到者看到的是前者写完的值）。
  Future<void> onCardAction(SidecarCardAction action) {
    return _enqueue(action.chatId, () => _handleCardAction(action));
  }

  Future<void> _handleCardAction(SidecarCardAction action) async {
    if (_disposed) return;
    final String chatId = action.chatId;
    final ChatBinding? binding = bindings.get(chatId);
    if (binding == null || !binding.isBound) {
      await _finishCard(
        action,
        title: '还没有绑定 TREE',
        content: '请打开悬浮球 → 安全页生成 6 位绑定码，然后发送 /bind <6位码>。',
        template: 'red',
      );
      return;
    }
    // 与文本消息同一套鉴权：按钮只能由绑定的那个人点。
    if (binding.openId.isNotEmpty &&
        action.openId.isNotEmpty &&
        binding.openId != action.openId) {
      await _finishCard(
        action,
        title: '已拒绝',
        content: '这张卡片属于其他飞书账号。',
        template: 'red',
      );
      return;
    }
    if (binding.chatType == 'group' && !configOf().groupsEnabled) {
      await _finishCard(
        action,
        title: '群聊远程控制未开启',
        content: '悬浮球 → 消息页可开启。',
        template: 'red',
      );
      return;
    }
    switch (action.action) {
      case CardAction.agentPick:
        await _onAgentPicked(action, binding);
        return;
      case CardAction.sessionPick:
        await _onSessionPicked(action, binding);
        return;
      case CardAction.sessionMore:
        await _onSessionMore(action, binding);
        return;
      case CardAction.sessionNew:
        await _onSessionNew(action, binding);
        return;
      case CardAction.sessionCreate:
        await _onSessionCreate(action, binding);
        return;
      case CardAction.agentsOpen:
        await _onOpenAgentPicker(action, binding);
        return;
      case CardAction.sessionsOpen:
        await _onOpenSessionPicker(action, binding);
        return;
      default:
        await _finishCard(
          action,
          title: '未识别的操作',
          content: '这张卡片可能来自旧版本，发送 /agents 或 /sessions 重新打开。',
          template: 'red',
        );
    }
  }

  Future<void> _onAgentPicked(
    SidecarCardAction action,
    ChatBinding binding,
  ) async {
    final String agentId = action.form('agent_pick');
    if (agentId.isEmpty) {
      await _finishCard(
        action,
        title: '没有选择 agent',
        content: '请在下拉里选一个再提交。',
        template: 'orange',
      );
      return;
    }
    try {
      final List<AgentSummary> agents = await gateway.agents();
      final String name = _agentNameOf(agents, agentId);
      if (name.isEmpty && !agents.any((AgentSummary a) => a.id == agentId)) {
        await _finishCard(
          action,
          title: 'agent 不存在',
          content: '它可能已经被删除，发送 /agents 重新打开选择卡。',
          template: 'red',
        );
        return;
      }
      await _detachTurn(
        action.chatId,
        '已切换 agent，本会话后续进度不再推送到这条卡。',
      );
      binding.agentId = agentId;
      binding.sessionId = '';
      binding.title = '';
      await bindings.put(binding);
      onBindingsChanged?.call();
      await _finishCard(
        action,
        title: '已切换 Agent',
        content:
            '当前 agent：**${name.isEmpty ? '（未知）' : name}**\n'
            '下一条消息会新开一个会话；想直接挑旧会话就点下面的按钮。',
        actions: <Map<String, dynamic>>[
          reopenButton(text: '切换会话', action: CardAction.sessionsOpen),
        ],
      );
    } catch (error) {
      await _finishCard(
        action,
        title: '切换失败',
        content: '读取 agent 列表失败：$error',
        template: 'red',
      );
    }
  }

  Future<void> _onSessionPicked(
    SidecarCardAction action,
    ChatBinding binding,
  ) async {
    final String sessionId = action.form('session_pick');
    final String agentId = _agentFor(binding);
    if (sessionId.isEmpty) {
      await _finishCard(
        action,
        title: '没有选择会话',
        content: '请在下拉里选一个再提交。',
        template: 'orange',
      );
      return;
    }
    if (agentId.isEmpty) {
      await _finishCard(
        action,
        title: '还没有选择 agent',
        content: '先发送 /agents 选 agent，再选会话。',
        template: 'orange',
      );
      return;
    }
    try {
      final List<AgentSummary> agents = await gateway.agents();
      final List<AgentSessionSummary> all = await gateway.sessions(agentId);
      AgentSessionSummary? match;
      for (final AgentSessionSummary session in all) {
        if (session.id == sessionId) {
          match = session;
          break;
        }
      }
      if (match == null) {
        await _finishCard(
          action,
          title: '会话不存在',
          content: '它可能已经被删除，发送 /sessions 重新打开选择卡。',
          template: 'red',
        );
        return;
      }
      await _detachTurn(
        action.chatId,
        '已切换会话，本会话后续进度不再推送到这条卡。',
      );
      binding.sessionId = match.id;
      binding.title = match.title;
      await bindings.put(binding);
      onBindingsChanged?.call();
      await _finishCard(
        action,
        title: '已切换会话',
        content:
            '当前 agent：**${_agentNameOf(agents, agentId)}**\n'
            '当前会话：**${sessionLabel(match)}**\n'
            '之后这个会话的执行进度都会推送到这里。',
        actions: <Map<String, dynamic>>[
          reopenButton(text: '再换一个', action: CardAction.sessionsOpen),
        ],
      );
    } catch (error) {
      await _finishCard(
        action,
        title: '切换失败',
        content: '读取会话列表失败：$error',
        template: 'red',
      );
    }
  }

  Future<void> _onSessionMore(
    SidecarCardAction action,
    ChatBinding binding,
  ) async {
    final Object? raw = action.value['limit'];
    final int limit = (raw is num ? raw.toInt() : 0) > 0
        ? (raw! as num).toInt()
        : kSessionPageSize + kSessionPageSize;
    await _refreshSessionPicker(action, binding, limit: limit);
    debugPrint('[Remote] ${action.chatId}: 已多加载 $kSessionPageSize 个会话');
  }

  Future<void> _onSessionNew(
    SidecarCardAction action,
    ChatBinding binding,
  ) async {
    try {
      final String agentId = _agentFor(binding);
      final List<AgentSummary> agents = await gateway.agents();
      await _updateCard(
        action.messageId,
        newSessionCard(agentName: _agentNameOf(agents, agentId)),
        what: '新建会话表单',
      );
    } catch (error) {
      await _finishCard(
        action,
        title: '打开表单失败',
        content: '读取 agent 列表失败：$error',
        template: 'red',
      );
    }
  }

  Future<void> _onSessionCreate(
    SidecarCardAction action,
    ChatBinding binding,
  ) async {
    final String agentId = _agentFor(binding);
    if (agentId.isEmpty) {
      await _finishCard(
        action,
        title: '还没有选择 agent',
        content: '先发送 /agents 选 agent，再新建会话。',
        template: 'orange',
      );
      return;
    }
    final String typed = action.form('session_title');
    final String title = typed.isEmpty ? _autoSessionTitle() : typed;
    try {
      final String sessionId = await gateway.createSession(
        agentId,
        title: title,
      );
      await _detachTurn(
        action.chatId,
        '已新建会话，本会话后续进度不再推送到这条卡。',
      );
      binding.sessionId = sessionId;
      binding.title = title;
      await bindings.put(binding);
      onBindingsChanged?.call();
      await _finishCard(
        action,
        title: '已新建并切换会话',
        content: '会话：**${sessionLabel(
          AgentSessionSummary(
            id: sessionId,
            title: title,
            updatedAt: _now().millisecondsSinceEpoch,
            messageCount: 0,
          ),
        )}**\n之后这个会话的执行进度都会推送到这里。',
        actions: <Map<String, dynamic>>[
          reopenButton(text: '切换会话', action: CardAction.sessionsOpen),
        ],
      );
    } catch (error) {
      await _finishCard(
        action,
        title: '新建会话失败',
        content: '$error',
        template: 'red',
      );
    }
  }

  Future<void> _onOpenAgentPicker(
    SidecarCardAction action,
    ChatBinding binding,
  ) async {
    try {
      final List<AgentSummary> agents = await gateway.agents();
      final String agentId = _agentFor(binding);
      await _updateCard(
        action.messageId,
        agentPickerCard(
          agents: agents,
          currentAgentId: agentId,
          currentAgentName: _agentNameOf(agents, agentId),
        ),
        what: 'agent 选择卡',
      );
    } catch (error) {
      await _finishCard(
        action,
        title: '打开选择卡失败',
        content: '读取 agent 列表失败：$error',
        template: 'red',
      );
    }
  }

  Future<void> _onOpenSessionPicker(
    SidecarCardAction action,
    ChatBinding binding,
  ) async {
    await _refreshSessionPicker(action, binding, limit: kSessionPageSize);
  }

  /// 把用户点的这张卡换回（或扩展成）会话选择卡。
  Future<void> _refreshSessionPicker(
    SidecarCardAction action,
    ChatBinding binding, {
    required int limit,
  }) async {
    final String agentId = _agentFor(binding);
    if (agentId.isEmpty) {
      await _finishCard(
        action,
        title: '还没有选择 agent',
        content: '先发送 /agents 选 agent，再选会话。',
        template: 'orange',
      );
      return;
    }
    try {
      final List<AgentSummary> agents = await gateway.agents();
      final List<AgentSessionSummary> all = await gateway.sessions(agentId);
      await _updateCard(
        action.messageId,
        sessionPickerCard(
          agentName: _agentNameOf(agents, agentId),
          sessions: all.take(limit).toList(growable: false),
          total: all.length,
          limit: limit,
          currentSessionId: binding.sessionId,
          currentSessionTitle: binding.title,
          now: _now(),
        ),
        what: '会话选择卡',
      );
    } catch (error) {
      await _finishCard(
        action,
        title: '读取会话失败',
        content: '$error',
        template: 'red',
      );
    }
  }

  /// 把卡片换成结果卡；PATCH 失败时退回发一条文本（结果不能丢）。
  Future<void> _finishCard(
    SidecarCardAction action, {
    required String title,
    required String content,
    String template = 'green',
    List<Map<String, dynamic>> actions = const <Map<String, dynamic>>[],
  }) async {
    final Map<String, dynamic> card = resultCard(
      title: title,
      content: content,
      template: template,
      actions: actions,
    );
    if (action.messageId.isEmpty) {
      await _send(action.chatId, '$title\n$content');
      return;
    }
    try {
      await sender.updateCard(action.messageId, card);
    } catch (error) {
      lastError = '更新卡片失败（已改发文本）：$error';
      debugPrint('[Remote] 更新卡片失败（已改发文本）：$error');
      await _send(action.chatId, '$title\n$content');
    }
  }

  Future<String> _sendCard(
    String chatId,
    Map<String, dynamic> card, {
    required String what,
  }) async {
    try {
      return await sender.sendCard(chatId, card);
    } catch (error) {
      lastError = '发送$what失败：$error';
      debugPrint('[Remote] 发送$what失败：$error');
      await _send(chatId, '发送$what失败：$error\n可以先发送 /help 用文本命令。');
      return '';
    }
  }

  Future<void> _updateCard(
    String messageId,
    Map<String, dynamic> card, {
    required String what,
  }) async {
    if (messageId.isEmpty) return;
    try {
      await sender.updateCard(messageId, card);
    } catch (error) {
      lastError = '更新$what失败：$error';
      debugPrint('[Remote] 更新$what失败：$error');
    }
  }

  /// 把某一轮**从推送表里摘掉**并收口它那张卡（会话/agent 切换、新消息接续时用）。
  ///
  /// 与 [_finalize] 的区别：这里**不**认为那一轮结束了——它可能还在 TREE 里跑。
  /// 只是「不再推送到这个飞书会话」，所以卡片文案要说明去处，而不是写"工作结束"。
  Future<void> _detachTurn(String chatId, String reason) async {
    final _Turn? turn = _turns.remove(chatId);
    if (turn == null) return;
    _pendingQuestions.remove(chatId);
    _notifyTurns();
    final ChatBinding? binding = bindings.get(chatId);
    if (binding != null && binding.hasActive) {
      binding.clearActive();
      await bindings.put(binding);
      onBindingsChanged?.call();
    }
    if (turn.activityMessageId.isNotEmpty) {
      await _update(turn.activityMessageId, reason);
    }
  }


  Future<void> _handleStop(String chatId, ChatBinding binding) async {
    final String agentId = _agentFor(binding);
    if (agentId.isEmpty) {
      await _send(chatId, '还没有选择 agent。');
      return;
    }
    try {
      await gateway.cancel(agentId, binding.sessionId);
      if (binding.sessionId.isNotEmpty) {
        _runningSessions.remove('$agentId|${binding.sessionId}');
      }
      final _Turn? turn = _turns.remove(chatId);
      _notifyTurns();
      if (turn != null) {
        await _update(turn.activityMessageId, '已停止（用户 /stop）。');
      } else {
        await _send(chatId, '已发送停止指令。');
      }
      if (binding.hasActive) {
        binding.clearActive();
        await bindings.put(binding);
        onBindingsChanged?.call();
      }
    } catch (error) {
      await _send(chatId, '停止失败：$error');
    }
  }

  Future<void> _handleStatus(String chatId, ChatBinding binding) async {
    final _Turn? turn = _turns[chatId];
    final StringBuffer out = StringBuffer()
      ..writeln('agent：${_agentFor(binding).isEmpty ? '(未选择)' : _agentFor(binding)}')
      ..writeln('会话：${binding.sessionId.isEmpty ? '(下条消息自动创建)' : binding.sessionId}')
      ..writeln('绑定：${binding.chatType.isEmpty ? '单聊' : binding.chatType}');
    if (turn == null) {
      // 没有本地轮次也可能是外部（桌面端）正在跑这条会话。
      if (_isChatRunning(chatId, binding)) {
        final String agent = _agentFor(binding);
        final String key = '$agent|${binding.sessionId}';
        if (binding.sessionId.isNotEmpty && _runningSessions.contains(key)) {
          out.writeln('执行：进行中（TREE 端发起，进度会自动推送到本会话）');
        } else {
          out.writeln('执行：进行中');
        }
      } else {
        out.writeln('执行：空闲');
      }
    } else {
      final int minutes = _now().difference(turn.startedAt).inMinutes;
      out.writeln('执行：进行中（已 ${minutes < 1 ? '不到 1' : minutes} min）');
    }
    if (lastError.isNotEmpty) out.writeln('最近错误：$lastError');
    await _send(chatId, out.toString());
  }

  // ── 转发与回复流 ─────────────────────────────────────────────────

  Future<void> _forward(SidecarMessage message, ChatBinding binding) async {
    final String agentId = _agentFor(binding);
    if (agentId.isEmpty) {
      await _send(message.chatId, '还没有选择 agent，发送 /agents 选择。');
      return;
    }
    // **不因为上一轮还在跑就拒绝**（用户 2026-11-29「取消会话锁」）：核心收消息是
    // 「落库 + 入队」，同一会话的新消息会排在在途轮次之后。旧的一轮不再往这条飞书
    // 会话推送（它那张进度卡收口），新一轮换成新的卡——所以这里只摘不拦。
    if (_turns.containsKey(message.chatId)) {
      await _detachTurn(
        message.chatId,
        '收到你的新消息，这条卡的进度不再更新；后续进度请看下面新的一张。',
      );
    }
    String placeholderId;
    try {
      // 占位必须是卡片：飞书只允许 PATCH 卡片消息，文本消息更新会报 230001。
      placeholderId = await sender.sendEditable(
        message.chatId,
        '已收到，正在处理…',
      );
    } catch (error) {
      lastError = '发送占位消息失败：$error';
      await _send(message.chatId, lastError);
      return;
    }
    if (placeholderId.isEmpty) {
      await _send(message.chatId, '飞书没有返回消息 id，本轮结果将直接以新消息发出。');
    }
    final _Turn turn = _Turn(
      chatId: message.chatId,
      agentId: agentId,
      sessionId: binding.sessionId,
      placeholderId: placeholderId,
      startedAt: _now(),
    );
    _turns[message.chatId] = turn;
    _notifyTurns();
    binding.activeMessageId = placeholderId;
    binding.activeStartedAt = _now().millisecondsSinceEpoch;
    binding.activeStatus = 'working';
    if (binding.agentId.isEmpty) binding.agentId = agentId;
    await bindings.put(binding);

    try {
      final String actualSession = await gateway.sendMessage(
        agentId,
        message.text,
        sessionId: binding.sessionId,
      );
      if (actualSession.isNotEmpty && actualSession != binding.sessionId) {
        binding.sessionId = actualSession;
        turn.sessionId = actualSession;
        await bindings.put(binding);
      }
      lastError = '';
    } catch (error) {
      lastError = '转发给 agent 失败：$error';
      _turns.remove(message.chatId);
      _notifyTurns();
      binding.clearActive();
      await bindings.put(binding);
      await _update(turn.activityMessageId, '转发失败：$error');
    }
  }

  /// 核心 WS 帧入口（`station_delivery` 里的 payload 是 agent 原帧）。
  ///
  /// **会话级推送**：绑定会话的活动不再依赖"飞书端先发一条消息"——桌面端发起、
  /// 或被唤醒后继续跑，只要广播帧属于绑定会话，就自动开一轮推送（含中途正文与
  /// 收尾状态），见 [_startAutoTurn]。
  void handleFrame(Map<String, dynamic> frame) {
    if (_disposed) return;
    final Object? payload = frame['type'] == 'station_delivery'
        ? frame['payload']
        : null;
    if (payload is! Map) return;
    final Map<String, dynamic> event = payload.map(
      (Object? k, Object? v) => MapEntry(k.toString(), v),
    );
    final String type = '${event['type'] ?? ''}';
    final String agentId = _field(event, 'agent_id');
    final String sessionId = _field(event, 'session_id');
    _trackSessionState(type, event, agentId, sessionId);
    final String? chatId = _chatFor(agentId, sessionId);
    if (chatId == null) return;
    _Turn? resolved = _turns[chatId];
    if (resolved == null) {
      if (!_startsAutoTurn(type, event)) return;
      resolved = _startAutoTurn(chatId, agentId, sessionId);
    }
    final _Turn turn = resolved;
    switch (type) {
      case 'msg_start':
        final String id = '${event['id'] ?? ''}';
        if (id.isEmpty) return;
        // 新段开始 ⇒ 上一段正文确认是"中途消息"，先推出去再收集这一段。
        _flushPendingText(turn);
        turn.segments[id] = _Segment('${event['kind'] ?? 'text'}');
        return;
      case 'msg_chunk':
        final String id = '${event['id'] ?? ''}';
        final _Segment? segment = turn.segments[id];
        if (segment == null) return;
        segment.buffer.write('${event['chunk'] ?? ''}');
        return;
      case 'msg_end':
        final String id = '${event['id'] ?? ''}';
        final _Segment? segment = turn.segments.remove(id);
        if (segment == null) return;
        final String body = segment.buffer.toString().trim();
        if (segment.kind == 'text') {
          if (body.isNotEmpty) {
            // 先缓住：本轮可能还有后续（工具/下一段正文）。下一段开始时再作为
            // 中途消息补推；若本轮就此收尾，它就是最终答复（不重复发）。
            turn.pendingText = body;
            turn.finalText = body;
          }
        } else if (segment.kind == 'thinking' &&
            body.isNotEmpty &&
            configOf().pushThinking) {
          unawaited(_enqueue(turn.chatId, () => _pushMidway(turn, '💭 $body')));
        }
        return;
      case 'tool_start':
        // 有工具调用 ⇒ 后面的活还没完，上一段正文按中途消息推出去。
        _flushPendingText(turn);
        if (!configOf().pushToolCalls) return;
        final String name = _field(event, 'name');
        if (name.isNotEmpty) {
          unawaited(
            _enqueue(turn.chatId, () => _pushMidway(turn, '🔧 调用工具：$name')),
          );
        }
        return;
      // `agent_status` 是旧帧名、`agent.state` 是消息机的新帧名：两个都认，且都按
      // **会话**判收尾（多会话并行时，别的会话结束不该终结这一轮）。
      case 'agent_status':
      case 'agent.state':
        if (!_isTurnSessionIdle(event)) return;
        unawaited(_enqueue(chatId, () => _finalize(chatId, turn)));
        return;
      case 'ask_user_question':
        _flushPendingText(turn);
        unawaited(_enqueue(chatId, () => _onQuestion(chatId, turn, event)));
        return;
      case 'error':
        unawaited(
          _enqueue(
            chatId,
            () => _finalize(chatId, turn, error: _field(event, 'message')),
          ),
        );
        return;
    }
  }

  /// 这一帧是否会开启一轮"自动推送"（外部 / 唤醒触发的执行）。
  bool _startsAutoTurn(String type, Map<String, dynamic> event) {
    switch (type) {
      case 'msg_start':
      case 'tool_start':
      case 'ask_user_question':
        return true;
      case 'agent_status':
      case 'agent.state':
        final String state = _stateOf(event);
        return state == 'working' || state == 'asking';
    }
    return false;
  }

  /// 为绑定会话开一轮自动推送：先发一张开始卡，后续中途消息 / 收尾都围绕它。
  _Turn _startAutoTurn(String chatId, String agentId, String sessionId) {
    final _Turn turn = _Turn(
      chatId: chatId,
      agentId: agentId,
      sessionId: sessionId,
      placeholderId: '',
      startedAt: _now(),
    );
    _turns[chatId] = turn;
    _notifyTurns();
    final ChatBinding? binding = bindings.get(chatId);
    if (binding != null) {
      if (binding.agentId.isEmpty) binding.agentId = agentId;
      if (binding.sessionId.isEmpty) binding.sessionId = sessionId;
      unawaited(bindings.put(binding));
    }
    unawaited(_enqueue(chatId, () => _startAutoCard(turn)));
    return turn;
  }

  /// 自动轮次的开始卡（让飞书侧看到"这个会话又开始干活了"）。
  Future<void> _startAutoCard(_Turn turn) async {
    if (_turns[turn.chatId] != turn) return;
    String id;
    try {
      id = await sender.sendEditable(
        turn.chatId,
        '会话开始执行，进度会继续推送到这里…',
      );
    } catch (error) {
      lastError = '发送进度卡片失败：$error';
      debugPrint('[Remote] 发送进度卡片失败：$error');
      return;
    }
    if (id.isEmpty || _turns[turn.chatId] != turn) return;
    turn.activityMessageId = id;
  }

  /// 把上一段正文作为中途消息推出去（只在确认本轮还有后续时调用）。
  void _flushPendingText(_Turn turn) {
    final String body = turn.pendingText.trim();
    turn.pendingText = '';
    if (body.isEmpty) return;
    unawaited(_enqueue(turn.chatId, () => _pushMidway(turn, body)));
  }

  /// 从广播帧跟踪会话运行态（供会话锁定与 `/status` 使用）。
  void _trackSessionState(
    String type,
    Map<String, dynamic> event,
    String agentId,
    String sessionId,
  ) {
    if (type != 'agent_status' && type != 'agent.state') return;
    if (sessionId.isEmpty) return;
    final String key = '$agentId|$sessionId';
    if (_stateOf(event) == 'idle') {
      // `session_running` 仍是 true：agent 里别的轮次还在跑，这条会话不算结束。
      final Object? raw = _rawField(event, 'session_running');
      if (raw is bool && raw) return;
      _runningSessions.remove(key);
      return;
    }
    _runningSessions.add(key);
  }

  String _stateOf(Map<String, dynamic> event) {
    final String status = _field(event, 'status');
    return status.isNotEmpty ? status : _field(event, 'state');
  }


  /// 这一帧说的"空闲"是否属于**这一轮所在会话**。
  ///
  /// 三种形状，从强到弱：
  /// 1. `session_running`（新核心）：直接是这条会话的真值——agent 里别的会话还在跑
  ///    时它仍是 false，所以必须用它来收尾，而不是看 `own_running`（那是聚合）；
  /// 2. `own_running`（旧核心）：只有 agent 级口径，退回按它判；
  /// 3. 两个都没有：纯 `status: idle`，按"适用于当前轮次"处理（老行为）。
  bool _isTurnSessionIdle(Map<String, dynamic> event) {
    final Object? rawSession = _rawField(event, 'session_running');
    final String frameSession = _field(event, 'session_id');
    final _Turn? turn = frameSession.isEmpty ? null : _turns[_turnKeyOf(frameSession)];
    if (frameSession.isNotEmpty &&
        turn != null &&
        turn.sessionId.isNotEmpty &&
        frameSession != turn.sessionId) {
      return false; // 别的会话的收尾，与这一轮无关
    }
    final String status = _field(event, 'status').isNotEmpty
        ? _field(event, 'status')
        : _field(event, 'state');
    if (status != 'idle') return false;
    if (rawSession is bool) return rawSession == false;
    final Object? rawOwn = _rawField(event, 'own_running');
    if (rawOwn is bool) return rawOwn == false;
    return true;
  }

  String _turnKeyOf(String sessionId) {
    for (final MapEntry<String, _Turn> entry in _turns.entries) {
      if (entry.value.sessionId == sessionId) return entry.key;
    }
    return '';
  }

  /// 原值取字段（不转字符串：`false` 与 `'false'` 要区分）。
  static Object? _rawField(Map<String, dynamic> event, String key) {
    final Object? direct = event[key];
    if (direct != null) return direct;
    final Object? data = event['data'];
    if (data is Map) return data[key];
    return null;
  }

  /// 推一条**中途消息**（思考 / 工具），然后换一张新的进度卡。
  ///
  /// 为什么"换卡"：飞书只能 PATCH 卡片，一张卡被中途消息写过后，后续状态与最终答复
  /// 就没有文案位的观念可用（旧实现甚至只发文本，PATCH 直接 230001 失败）；用户
  /// 2026-11-25 的口径是「发了中途消息后再推送一个新消息卡片，继续推送状态及后续
  /// 消息，最后一张卡片是『工作结束，共 xxx min，本会话现在 idle』」。
  Future<void> _pushMidway(_Turn turn, String text) async {
    if (_disposed) return;
    if (_turns[turn.chatId] != turn) return; // 已被 /stop 或新一轮替换
    try {
      await sender.sendText(turn.chatId, text);
      turn.midwayCards++;
    } catch (error) {
      lastError = '发送中途消息失败：$error';
      debugPrint('[Remote] 发送中途消息失败：$error');
      return;
    }
    await _rotateActivity(turn);
  }

  /// 换一张进度卡（中途消息之后 / 提问之后），后续状态与最终答复都写这张。
  Future<void> _rotateActivity(_Turn turn, {String text = '继续处理中…'}) async {
    if (_disposed) return;
    if (_turns[turn.chatId] != turn) return;
    String id;
    try {
      id = await sender.sendEditable(turn.chatId, text);
    } catch (error) {
      lastError = '发送进度卡片失败：$error';
      debugPrint('[Remote] 发送进度卡片失败：$error');
      return;
    }
    if (id.isEmpty) return;
    turn.activityMessageId = id;
    final ChatBinding? binding = bindings.get(turn.chatId);
    if (binding != null && binding.hasActive) {
      binding.activeMessageId = id;
      await bindings.put(binding);
    }
  }

  Future<void> _onQuestion(
    String chatId,
    _Turn turn,
    Map<String, dynamic> event,
  ) async {
    final String questionId = '${event['id'] ?? ''}';
    if (questionId.isEmpty) return;
    final List<Map<String, dynamic>> questions = <Map<String, dynamic>>[];
    final Object? rawQuestions = event['questions'];
    if (rawQuestions is List) {
      for (final Object? item in rawQuestions) {
        if (item is! Map) continue;
        questions.add(
          item.map((Object? k, Object? v) => MapEntry(k.toString(), v)),
        );
      }
    }
    if (questions.isEmpty && '${event['question'] ?? ''}'.isNotEmpty) {
      final Object? rawOptions = event['options'];
      questions.add(<String, dynamic>{
        'question': event['question'],
        'options': rawOptions is List ? rawOptions : <Object?>[],
      });
    }
    if (questions.isEmpty) return;

    final List<String> firstOptions = <String>[];
    final Object? rawFirstOptions = questions.first['options'];
    if (rawFirstOptions is List) {
      for (final Object? option in rawFirstOptions) {
        firstOptions.add('$option');
      }
    }
    _pendingQuestions[chatId] = _PendingQuestion(
      id: questionId,
      options: firstOptions,
      count: questions.length,
    );
    turn.pendingQuestionId = questionId;

    final StringBuffer out = StringBuffer('需要你确认：\n');
    for (int i = 0; i < questions.length; i++) {
      final String question = '${questions[i]['question'] ?? ''}'.trim();
      out.writeln('${i + 1}. $question');
      final Object? rawOptions = questions[i]['options'];
      if (rawOptions is List) {
        for (int j = 0; j < rawOptions.length; j++) {
          out.writeln('   ${j + 1}) ${rawOptions[j]}');
        }
      }
    }
    out.write(
      questions.length == 1
          ? '回复序号或直接输入答案。'
          : '按顺序每行回答一个问题。',
    );
    final ChatBinding? binding = bindings.get(chatId);
    if (binding != null) {
      binding.activeStatus = 'waiting';
      await bindings.put(binding);
    }
    if (turn.activityMessageId.isNotEmpty) {
      await _update(turn.activityMessageId, '等待你的确认（见下一条消息）。');
    }
    await _send(chatId, out.toString());
  }

  Future<void> _answerPending(
    SidecarMessage message,
    _PendingQuestion pending,
  ) async {
    final List<String> lines = message.text
        .split(RegExp(r'\r?\n'))
        .map((String line) => line.trim())
        .where((String line) => line.isNotEmpty)
        .toList(growable: false);
    List<String> answers;
    if (pending.count == 1 && pending.options.isNotEmpty) {
      final int? index = int.tryParse(message.text.trim());
      answers = <String>[
        if (index != null && index >= 1 && index <= pending.options.length)
          pending.options[index - 1]
        else
          message.text.trim(),
      ];
    } else if (lines.length == pending.count) {
      answers = lines;
    } else {
      answers = <String>[message.text.trim()];
    }
    try {
      await gateway.answerQuestion(pending.id, answers);
      _pendingQuestions.remove(message.chatId);
      final _Turn? turn = _turns[message.chatId];
      turn?.pendingQuestionId = '';
      final ChatBinding? binding = bindings.get(message.chatId);
      if (binding != null && binding.hasActive) {
        binding.activeStatus = 'working';
        binding.activeStartedAt = _now().millisecondsSinceEpoch;
        await bindings.put(binding);
      }
      if (turn != null && turn.activityMessageId.isNotEmpty) {
        await _update(turn.activityMessageId, '已确认，继续执行…');
      }
    } catch (error) {
      await _send(message.chatId, '提交回答失败：$error');
    }
  }

  Future<void> _finalize(String chatId, _Turn turn, {String? error}) async {
    if (_turns[chatId] != turn) return; // 已被 /stop 或新一轮替换
    _turns.remove(chatId);
    _pendingQuestions.remove(chatId);
    if (turn.sessionId.isNotEmpty) {
      _runningSessions.remove('${turn.agentId}|${turn.sessionId}');
    }
    _notifyTurns();
    final ChatBinding? binding = bindings.get(chatId);
    if (binding != null) {
      binding.clearActive();
      await bindings.put(binding);
      onBindingsChanged?.call();
    }
    // 收尾那一张卡固定带**状态行**（用户 2026-11-25：「最后一个卡片是『工作结束，
    // 共 xxx min，本会话现在 idle』」）：有正文时正文在上、状态行在下。
    final int minutes = _now().difference(turn.startedAt).inMinutes;
    final String duration = minutes < 1 ? '不到 1 min' : '$minutes min';
    final String statusLine = '工作结束，共 $duration，本会话现在 idle';
    final String text;
    if (error != null && error.trim().isNotEmpty) {
      lastError = 'agent 执行失败：$error';
      text = '执行失败：$error\n\n— $statusLine';
    } else {
      // 末段正文缓存在 pendingText（中途从未被下一段确认过）；兼容旧快照的 finalText。
      final String body = turn.pendingText.trim().isNotEmpty
          ? turn.pendingText.trim()
          : turn.finalText.trim();
      turn.finalText = body;
      turn.pendingText = '';
      text = body.isEmpty ? statusLine : '$body\n\n— $statusLine';
    }
    await _deliver(chatId, turn.activityMessageId, text);
  }

  /// 把长文本投递到飞书：第一段原地更新占位消息，其余追加新消息。
  ///
  /// 原地更新失败（消息被撤回 / 卡片失效 / 权限不足）不能让答复直接丢掉：
  /// 退化成一条新消息，至少把内容送到用户面前。
  Future<void> _deliver(String chatId, String messageId, String text) async {
    final List<String> chunks = splitForFeishu(text, kFeishuChunkRunes);
    for (int i = 0; i < chunks.length; i++) {
      final String chunk = chunks[i];
      final bool first = i == 0;
      if (first && messageId.isNotEmpty) {
        try {
          await sender.updateText(messageId, chunk);
          continue;
        } catch (error) {
          lastError = '原地更新失败，已改发新消息：$error';
          debugPrint('[Remote] 原地更新失败，已改发新消息：$error');
        }
      }
      try {
        await sender.sendText(chatId, chunk);
      } catch (error) {
        lastError = '发送回复失败：$error';
        debugPrint('[Remote] 发送回复失败：$error');
        return;
      }
    }
  }

  // ── 保活 ─────────────────────────────────────────────────────────

  Future<void> _tickKeepalive() async {
    if (_disposed || _turns.isEmpty) return;
    final FeishuConfig config = configOf();
    if (!config.keepaliveEnabled) return;
    final int interval = config.keepaliveSeconds.clamp(15, 3600);
    for (final _Turn turn in _turns.values.toList(growable: false)) {
      if (turn.pendingQuestionId.isNotEmpty) continue;
      if (turn.activityMessageId.isEmpty) continue;
      final int elapsed = _now().difference(turn.startedAt).inSeconds;
      if (elapsed < interval) continue;
      final int minutes = elapsed ~/ 60;
      if (minutes <= turn.lastKeepaliveMinute) continue;
      turn.lastKeepaliveMinute = minutes;
      try {
        await sender.updateText(
          turn.activityMessageId,
          '已工作 ${minutes < 1 ? '不到 1' : minutes} min…',
        );
      } catch (error) {
        debugPrint('[Remote] 保活更新失败：$error');
      }
    }
  }

  // ── 工具方法 ─────────────────────────────────────────────────────

  String _agentFor(ChatBinding binding) =>
      binding.agentId.isNotEmpty ? binding.agentId : configOf().agentId;

  /// 帧 → 飞书会话。
  ///
  /// 先看在途轮次（本地已有推送目标），再退回**绑定关系**：绑定会话在桌面端
  /// 发起 / 被唤醒继续跑时没有本地轮次，只有绑定表能把它对回飞书会话。
  String? _chatFor(String agentId, String sessionId) {
    for (final MapEntry<String, _Turn> entry in _turns.entries) {
      final _Turn turn = entry.value;
      if (agentId.isNotEmpty && turn.agentId.isNotEmpty && turn.agentId != agentId) {
        continue;
      }
      if (sessionId.isNotEmpty &&
          turn.sessionId.isNotEmpty &&
          turn.sessionId != sessionId) {
        continue;
      }
      // 首轮消息发出后核心才回 session_id：帧先到时用它补齐，避免丢第一段。
      if (turn.sessionId.isEmpty && sessionId.isNotEmpty) {
        turn.sessionId = sessionId;
      }
      return entry.key;
    }
    if (sessionId.isEmpty) return null;
    for (final ChatBinding binding in bindings.bound) {
      if (binding.sessionId != sessionId) continue;
      final String boundAgent =
          binding.agentId.isNotEmpty ? binding.agentId : configOf().agentId;
      if (agentId.isNotEmpty &&
          boundAgent.isNotEmpty &&
          boundAgent != agentId) {
        continue;
      }
      return binding.chatId;
    }
    return null;
  }

  /// 这条飞书会话当前是否还在执行（本地轮次或广播里的运行态）。
  bool _isChatRunning(String chatId, ChatBinding binding) {
    if (_turns.containsKey(chatId)) return true;
    final String agentId = _agentFor(binding);
    if (agentId.isEmpty || binding.sessionId.isEmpty) return false;
    return _runningSessions.contains('$agentId|${binding.sessionId}');
  }

  /// 读帧字段：兼容"平铺"与 `{data:{...}}` 两种历史形状。
  static String _field(Map<String, dynamic> event, String key) {
    final Object? direct = event[key];
    if (direct != null) return '$direct';
    final Object? data = event['data'];
    if (data is Map) return '${data[key] ?? ''}';
    return '';
  }

  Future<void> _send(String chatId, String text) async {
    try {
      await sender.sendText(chatId, text);
    } catch (error) {
      lastError = '发送消息失败：$error';
      debugPrint('[Remote] 发送消息失败：$error');
    }
  }

  Future<void> _update(String messageId, String text) async {
    if (messageId.isEmpty) return;
    try {
      await sender.updateText(messageId, text);
    } catch (error) {
      lastError = '更新消息失败：$error';
      debugPrint('[Remote] 更新消息失败：$error');
    }
  }

  Future<void> _enqueue(String chatId, Future<void> Function() job) {
    final Future<void> next = (_queues[chatId] ?? Future<void>.value())
        .then((_) => job())
        .catchError((Object error, StackTrace stack) {
          debugPrint('[Remote] 处理消息失败：$error\n$stack');
        });
    _queues[chatId] = next;
    return next;
  }
}

/// 按**字符（rune）**切分长文本，不切断 emoji / 代理对。
List<String> splitForFeishu(String text, int limit) {
  if (limit <= 0 || text.runes.length <= limit) return <String>[text];
  final List<String> out = <String>[];
  final StringBuffer buffer = StringBuffer();
  int count = 0;
  for (final int rune in text.runes) {
    buffer.writeCharCode(rune);
    count++;
    if (count >= limit) {
      out.add(buffer.toString());
      buffer.clear();
      count = 0;
    }
  }
  if (buffer.length > 0) out.add(buffer.toString());
  return out;
}
