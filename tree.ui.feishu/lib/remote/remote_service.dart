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
///
/// 2026-11-29 重构：**所有推送收敛到一张会话卡片**（[sessionCard]），卡里是
/// 「最近 [kCardMessages] 条消息」的列表。不再有占位卡 / 中途消息 / 换卡 / 收口卡
/// 这套多消息编排——那套会因为"中途消息把卡占住"而断流，也会在飞书里刷出一串
/// 零散消息。
class _Turn {
  _Turn({
    required this.chatId,
    required this.agentId,
    required this.sessionId,
    required this.startedAt,
  });

  final String chatId;
  final String agentId;
  String sessionId;

  /// 这张会话卡的消息 id（空 = 还没发出去/发送失败，后续只更新内存不推送）。
  String cardMessageId = '';

  final DateTime startedAt;

  /// 卡片里展示的最近消息（最旧在前，最多 [kCardMessages] 条）。
  final List<CardMessage> messages = <CardMessage>[];

  /// 正在流式累积的那一段（`msg_start` → `msg_chunk` → `msg_end`）。
  final StringBuffer live = StringBuffer();
  String liveKind = '';
  int liveStartedAt = 0;

  /// 上一次 PATCH 卡片的时间（流式节流用）。
  DateTime? lastCardAt;

  /// 卡片底部的状态行（工作中 / 等待确认 / 已结束…）。
  String statusLine = '工作中…';

  int lastKeepaliveMinute = 0;
  String pendingQuestionId = '';

  /// 最近一条 agent 文本**之后**发生的工具调用次数（用户 2026-11-29：进度读数）。
  ///
  /// 与 `messages` 里的工具行数量不是一回事：`pushToolCalls` 关掉时卡里不铺工具行，
  /// 但"回复完之后又调了几次工具"照样要数——那才是"还在干活"的证据。
  int toolsSinceLastText = 0;

  /// 追加一条消息（超过上限丢最旧的）。
  void append(CardMessage message) {
    messages.add(message);
    while (messages.length > kCardMessages) {
      messages.removeAt(0);
    }
  }
}

/// 卡片更新的最小间隔（流式 chunk 很密，飞书更新接口也有频控）。
const Duration kCardUpdateInterval = Duration(milliseconds: 1200);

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

  /// 每个飞书会话当前那张「会话卡」的消息 id（切会话发的卡 / 上一轮的卡）。
  ///
  /// 作用：让「切会话」「新一轮」「收尾」共用同一张卡，而不是每步都新发一条消息。
  final Map<String, String> _sessionCards = <String, String>{};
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
  /// **只放视图状态**：会话卡 id、卡里那 10 条消息、状态行、保活分钟数。
  /// 真相（消息、工具结果、轮次状态）仍在核心与 tree.agent 那边。
  Map<String, dynamic> suspendSnapshot() => <String, dynamic>{
    'turns': <Map<String, dynamic>>[
      for (final _Turn turn in _turns.values)
        <String, dynamic>{
          'chat_id': turn.chatId,
          'agent_id': turn.agentId,
          'session_id': turn.sessionId,
          'card_message_id': turn.cardMessageId,
          'started_at': turn.startedAt.millisecondsSinceEpoch,
          'status_line': turn.statusLine,
          'last_keepalive_minute': turn.lastKeepaliveMinute,
          'pending_question_id': turn.pendingQuestionId,
          'messages': <Map<String, dynamic>>[
            for (final CardMessage message in turn.messages)
              <String, dynamic>{
                'role': message.role,
                'text': message.text,
                'timestamp': message.timestamp,
                'tool_name': message.toolName,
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
  /// 核心广播（`agent_status` / `msg_*`）说话；只有"核心也说不跑了"才把卡收口
  /// 成中断。这就是热重启与崩溃的区别（计划 §4.7）。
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
          startedAt: DateTime.fromMillisecondsSinceEpoch(
            (item['started_at'] as num?)?.toInt() ?? 0,
          ),
        );
        turn.cardMessageId = '${item['card_message_id'] ?? ''}';
        turn.statusLine = '${item['status_line'] ?? '工作中…'}';
        turn.lastKeepaliveMinute =
            (item['last_keepalive_minute'] as num?)?.toInt() ?? 0;
        turn.pendingQuestionId = '${item['pending_question_id'] ?? ''}';
        final Object? messages = item['messages'];
        if (messages is List) {
          for (final Object? row in messages) {
            if (row is! Map) continue;
            turn.append(
              CardMessage(
                role: '${row['role'] ?? 'agent'}',
                text: '${row['text'] ?? ''}',
                timestamp: (row['timestamp'] as num?)?.toInt() ?? 0,
                toolName: '${row['tool_name'] ?? ''}',
              ),
            );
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

  /// 插件重启后收尾：内存里的轮次已经丢了，把上次遗留的会话卡状态行改成"已中断"，
  /// 否则用户会一直看到「已工作 12 min」却等不到结果。
  Future<void> recoverActiveTurns() async {
    bool changed = false;
    for (final ChatBinding binding in bindings.all) {
      if (!binding.hasActive) continue;
      if (binding.activeMessageId.isNotEmpty) {
        await _updateCardLine(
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
      case CardAction.chatSend:
        await _onCardSend(action, binding);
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
      // 目标会话正好是「正在跑的那一轮」盯的会话：不要 detach，否则同一个会话会
      // 出现两张卡（detach 收口一张、切会话再发一张）。
      final bool sameSessionRunning =
          _turns[action.chatId]?.sessionId == match.id;
      if (!sameSessionRunning) {
        await _detachTurn(
          action.chatId,
          '已切换会话，本会话后续进度不再推送到这条卡。',
        );
      }
      binding.sessionId = match.id;
      binding.title = match.title;
      await bindings.put(binding);
      onBindingsChanged?.call();
      // 先把「上次干到哪」推过去：切过去就有内容可看，不用等下一轮跑起来。
      await _pushSessionHistory(action.chatId, binding);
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

  /// 会话卡底部输入框提交：**不解析 `/` 命令**，原样当普通消息发给 agent。
  ///
  /// 为什么要区分两条入口（用户 2026-11-29）：飞书里的 `/xx` 是控制面命令，
  /// 而卡片内是"接着聊"的输入框——用户在这里敲 `/help`、`/new` 更可能是想**让
  /// agent 处理这段文字**（比如让它解释一个以 `/` 开头的路径或正则）。所以这条
  /// 路径绕过 `parseCommand`，直接进转发流程；命令仍然可以像以前那样在会话里
  /// 直接发文本消息使用。
  Future<void> _onCardSend(
    SidecarCardAction action,
    ChatBinding binding,
  ) async {
    final String text = action.form('chat_input');
    if (text.trim().isEmpty) {
      await _send(action.chatId, '卡片里的输入是空的，没有发送。');
      return;
    }
    if (_agentFor(binding).isEmpty) {
      await _send(action.chatId, '还没有选择 agent，发送 /agents 选择。');
      return;
    }
    await _forward(
      SidecarMessage(
        chatId: action.chatId,
        chatType: binding.chatType,
        messageId: 'card:${action.messageId}',
        text: text,
        openId: action.openId,
        mentioned: true,
        createAt: _now().millisecondsSinceEpoch,
      ),
      binding,
    );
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

  /// 切到某个会话后立刻发一张**会话卡**：卡里是最近 [kCardMessages] 条消息，
  /// 状态行带「当前状态 + 最近一条回复后调用工具几次」（用户 2026-11-29）。
  ///
  /// 这张卡会被后续这一轮的推送「接着用」（[`_sessionCards`] 记住它），所以切会话
  /// 不会再多出一张卡；没有历史时也照发（卡里写"这个会话还没有消息"），至少让用户
  /// 看到"切过去了、当前状态是什么"。
  Future<void> _pushSessionHistory(String chatId, ChatBinding binding) async {
    final String agentId = _agentFor(binding);
    final String sessionId = binding.sessionId;
    if (agentId.isEmpty || sessionId.isEmpty) return;
    // 已经有一轮盯的就是这个会话（例如桌面端刚发起、帧先到了）：不另发一张卡，
    // 就地把它更新出来即可——否则同一个会话会出现两张并行的卡。
    final _Turn? inFlight = _turns[chatId];
    if (inFlight != null && inFlight.sessionId == sessionId) {
      inFlight.statusLine = _workingLine(inFlight);
      await _updateSessionCard(inFlight, force: true);
      return;
    }
    final bool running = _runningSessions.contains('$agentId|$sessionId');
    List<SessionHistoryEntry> rows;
    try {
      rows = await gateway.recentHistory(
        agentId,
        sessionId,
        limit: kCardMessages,
      );
    } catch (error) {
      lastError = '读取会话历史失败：$error';
      await _send(chatId, '已切到该会话，但读取最近消息失败：$error');
      return;
    }
    final List<CardMessage> messages = <CardMessage>[];
    for (final SessionHistoryEntry entry in rows) {
      if (entry.hidden) continue;
      if (entry.kind != 'tool' && !entry.hasVisibleText) continue;
      messages.add(CardMessage.fromHistory(entry));
    }
    final int tools = _toolsAfterLastText(messages);
    final String toolPart = tools <= 0
        ? '最近一条回复后还没有工具调用'
        : '最近一条回复后已调用工具 $tools 次';
    final String title = binding.title.trim().isEmpty
        ? '会话'
        : '会话：${_clip(binding.title.trim(), 30)}';
    final Map<String, dynamic> card = sessionCard(
      title: title,
      agentName: await _agentNameOfId(agentId),
      messages: messages,
      statusLine:
          '已切换到该会话 · 当前状态：${running ? '执行中' : '空闲'} · $toolPart',
      template: running ? 'blue' : 'green',
      working: running,
    );
    try {
      final String id = await sender.sendCard(chatId, card);
      if (id.isNotEmpty) _sessionCards[chatId] = id;
    } catch (error) {
      lastError = '发送会话卡片失败：$error';
      debugPrint('[Remote] 发送会话卡片失败：$error');
      await _send(chatId, '已切到该会话，但发送卡片失败：$error');
    }
  }

  /// 按字符截断（不切坏 emoji）。
  static String _clip(String text, int limit) {
    final List<int> runes = text.runes.toList(growable: false);
    if (runes.length <= limit) return text;
    return '${String.fromCharCodes(runes.take(limit))}…\n（已截断，完整内容在桌面端查看）';
  }

  /// 把某一轮**从推送表里摘掉**并收口它那张卡（会话/agent 切换、新消息接续时用）。
  ///
  /// 与 [_finalize] 的区别：这里**不**认为那一轮结束了——它可能还在 TREE 里跑。
  /// 只是「这张卡不再更新」，所以状态行要说明去向，而不是写"工作结束"。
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
    _sealLive(turn);
    turn.append(
      CardMessage(
        role: 'system',
        text: reason,
        timestamp: _now().millisecondsSinceEpoch,
      ),
    );
    turn.statusLine = '本卡不再更新（$reason）';
    await _updateSessionCard(turn, force: true);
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
        _sealLive(turn);
        turn.append(
          CardMessage(
            role: 'system',
            text: '已停止（用户 /stop）。',
            timestamp: _now().millisecondsSinceEpoch,
          ),
        );
        turn.statusLine = '已停止（用户 /stop）· 本会话现在 idle';
        await _updateSessionCard(turn, force: true);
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
    // 「落库 + 入队」，同一会话的新消息会排在在途轮次之后。旧的一轮不再更新卡片
    // （状态行收口），新一轮接着用同一张会话卡推。
    if (_turns.containsKey(message.chatId)) {
      await _detachTurn(message.chatId, '收到你的新消息，这条卡不再更新。');
    }
    final _Turn turn = _Turn(
      chatId: message.chatId,
      agentId: agentId,
      sessionId: binding.sessionId,
      startedAt: _now(),
    );
    _turns[message.chatId] = turn;
    _notifyTurns();
    // 卡片先用会话历史打底（最近 10 条），再把这条用户消息追加进去。
    await _seedHistory(turn);
    turn.append(
      CardMessage(
        role: 'user',
        text: message.text,
        timestamp: _now().millisecondsSinceEpoch,
      ),
    );
    turn.statusLine = '工作中…';
    if (binding.agentId.isEmpty) binding.agentId = agentId;
    binding.activeStartedAt = _now().millisecondsSinceEpoch;
    binding.activeStatus = 'working';
    await bindings.put(binding);
    await _sendSessionCard(turn);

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
      turn.append(
        CardMessage(
          role: 'system',
          text: '转发失败：$error',
          timestamp: _now().millisecondsSinceEpoch,
        ),
      );
      turn.statusLine = '转发失败';
      await _updateSessionCard(turn, force: true);
    }
  }

  /// 核心 WS 帧入口（`station_delivery` 里的 payload 是 agent 原帧）。
  ///
  /// **所有推送都写进同一张会话卡**（[sessionCard]）：正文段、工具调用、提问、
  /// 状态行都变成卡里那条列表的新增项/状态行更新，不再发零散消息。
  /// 会话级推送不依赖"飞书端先发一条消息"——桌面端发起的执行也会在这里开卡。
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
        final String kind = '${event['kind'] ?? 'text'}';
        // 上一段还没收尾（少见：缺 msg_end）就先把它落成一条，再开新段。
        _sealLive(turn);
        turn.liveKind = kind;
        turn.liveStartedAt = _now().millisecondsSinceEpoch;
        return;
      case 'msg_chunk':
        turn.live.write('${event['chunk'] ?? ''}');
        unawaited(_updateSessionCard(turn));
        return;
      case 'msg_end':
        _sealLive(turn);
        unawaited(_updateSessionCard(turn, force: true));
        return;
      case 'tool_start':
        // 工具计数与「工具行是否展示」分开：用户要的是进度（调用了几次），
        // 展示开关只决定要不要在卡里铺开每一行。
        turn.toolsSinceLastText++;
        turn.statusLine = _workingLine(turn);
        final String name = _field(event, 'name');
        if (configOf().pushToolCalls && name.isNotEmpty) {
          turn.append(
            CardMessage(
              role: 'tool',
              toolName: name,
              text: '调用工具：$name',
              timestamp: _now().millisecondsSinceEpoch,
            ),
          );
        }
        unawaited(_updateSessionCard(turn, force: true));
        return;
      // `agent_status` 是旧帧名、`agent.state` 是消息机的新帧名：两个都认，且都按
      // **会话**判收尾（多会话并行时，别的会话结束不该终结这一轮）。
      case 'agent_status':
      case 'agent.state':
        if (!_isTurnSessionIdle(event)) {
          turn.statusLine = _workingLine(turn);
          unawaited(_updateSessionCard(turn));
          return;
        }
        unawaited(_enqueue(chatId, () => _finalize(chatId, turn)));
        return;
      case 'ask_user_question':
        _sealLive(turn);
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

  /// 为绑定会话开一轮自动推送：建卡（历史打底）→ 之后所有帧都写这张卡。
  _Turn _startAutoTurn(String chatId, String agentId, String sessionId) {
    final _Turn turn = _Turn(
      chatId: chatId,
      agentId: agentId,
      sessionId: sessionId,
      startedAt: _now(),
    );
    _turns[chatId] = turn;
    _notifyTurns();
    final ChatBinding? binding = bindings.get(chatId);
    if (binding != null) {
      if (binding.agentId.isEmpty) binding.agentId = agentId;
      if (binding.sessionId.isEmpty) binding.sessionId = sessionId;
      binding.activeStartedAt = _now().millisecondsSinceEpoch;
      binding.activeStatus = 'working';
      unawaited(bindings.put(binding));
    }
    unawaited(_enqueue(chatId, () => _openSessionCard(turn)));
    return turn;
  }

  /// 自动轮次开卡：历史打底 + 发一张新卡（让飞书侧看到"这个会话又开始干活了"）。
  Future<void> _openSessionCard(_Turn turn) async {
    if (_turns[turn.chatId] != turn) return;
    await _seedHistory(turn);
    turn.statusLine = _workingLine(turn);
    await _sendSessionCard(turn);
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

  // ── 会话卡片（所有推送的唯一去处） ───────────────────────────────

  /// 用会话历史给卡片打底：最近 [kCardMessages] 条（工具行归一化成「工具」条目）。
  ///
  /// 同时算出「最近一条 agent 文本之后的工具调用次数」的初值——用户要的进度读数
  /// 是从**上一条回复**算起，而不是本轮算起（切过去就能看到"回复完之后还在干"）。
  Future<void> _seedHistory(_Turn turn) async {
    if (turn.sessionId.isEmpty) return;
    List<SessionHistoryEntry> rows;
    try {
      rows = await gateway.recentHistory(
        turn.agentId,
        turn.sessionId,
        limit: kCardMessages,
      );
    } catch (error) {
      lastError = '读取会话历史失败：$error';
      debugPrint('[Remote] 读取会话历史失败：$error');
      return;
    }
    for (final SessionHistoryEntry entry in rows) {
      if (entry.hidden) continue;
      if (entry.kind != 'tool' && !entry.hasVisibleText) continue;
      turn.append(CardMessage.fromHistory(entry));
    }
    turn.toolsSinceLastText = _toolsAfterLastText(turn.messages);
  }

  static int _toolsAfterLastText(List<CardMessage> messages) {
    int count = 0;
    for (final CardMessage message in messages.reversed) {
      if (message.role == 'agent') break; // 上一条回复之后才算
      if (message.role == 'tool') count++;
    }
    return count;
  }

  /// 状态行：工作中 + 已跑多久 + **最近一条回复后的工具调用次数**。
  String _workingLine(_Turn turn) {
    final int minutes = _now().difference(turn.startedAt).inMinutes;
    final String span = minutes < 1 ? '不到 1 min' : '$minutes min';
    final int tools = turn.toolsSinceLastText;
    final String toolLine = tools <= 0 ? '还没有工具调用' : '已调用工具 $tools 次';
    // 思考段的正文不进卡片，但要让用户知道"它在想"，而不是卡住了。
    final String thinking =
        turn.liveKind == 'thinking' && turn.live.isNotEmpty ? ' · 思考中' : '';
    return '工作中 · 已 $span$thinking · 最近一条回复后$toolLine';
  }

  /// 发这张会话卡（新的一轮 / 切会话后打底）。
  ///
  /// 如果这个飞书会话已经有一张卡（切会话时发的那张，或上一轮的卡），**接着用它**
  /// ——「不再发零散消息」也包括「不要每轮再开一张新卡」。
  Future<void> _sendSessionCard(_Turn turn) async {
    if (_turns[turn.chatId] != turn) return;
    final String? existing = _sessionCards[turn.chatId];
    if (existing != null && existing.isNotEmpty) {
      turn.cardMessageId = existing;
      await _updateSessionCard(turn, force: true);
      return;
    }
    final String agentName = await _agentNameOfId(turn.agentId);
    final String title = await _cardTitleOf(turn);
    final Map<String, dynamic> card = sessionCard(
      title: title,
      agentName: agentName,
      messages: _cardMessages(turn),
      statusLine: turn.statusLine,
      working: true,
    );
    String id;
    try {
      id = await sender.sendCard(turn.chatId, card);
    } catch (error) {
      lastError = '发送会话卡片失败：$error';
      debugPrint('[Remote] 发送会话卡片失败：$error');
      return;
    }
    if (id.isEmpty) return;
    turn.cardMessageId = id;
    turn.lastCardAt = _now();
    _sessionCards[turn.chatId] = id;
    final ChatBinding? binding = bindings.get(turn.chatId);
    if (binding != null && !binding.hasActive) {
      binding.activeMessageId = id;
      binding.activeStartedAt = turn.startedAt.millisecondsSinceEpoch;
      binding.activeStatus = 'working';
      await bindings.put(binding);
    }
  }

  /// 更新卡片（流式节流；[force] 时立刻 PATCH）。
  ///
  /// 节流的意义：`msg_chunk` 一秒几十次，飞书更新接口有频控，而且每次都重建卡片
  /// 既费流量也容易抖动；[kCardUpdateInterval] 已经让人眼觉得是"实时"。
  Future<void> _updateSessionCard(_Turn turn, {bool force = false}) async {
    if (_disposed) return;
    if (turn.cardMessageId.isEmpty) return;
    final DateTime now = _now();
    final DateTime? last = turn.lastCardAt;
    if (!force && last != null && now.difference(last) < kCardUpdateInterval) {
      return;
    }
    turn.lastCardAt = now;
    // 在跑的这一轮，状态行统一由 [_workingLine] 生成（时长 + 最近一条回复后的
    // 工具调用次数）；收尾/停止/切会话这些场景会先把 turn 从 `_turns` 里摘掉，
    // 所以它们设的定制文案不会被这里覆盖。
    if (_turns[turn.chatId] == turn && turn.pendingQuestionId.isEmpty) {
      turn.statusLine = _workingLine(turn);
    }
    final String agentName = await _agentNameOfId(turn.agentId);
    final String title = await _cardTitleOf(turn);
    final Map<String, dynamic> card = sessionCard(
      title: title,
      agentName: agentName,
      messages: _cardMessages(turn),
      statusLine: turn.statusLine,
      working: _turns[turn.chatId] == turn,
    );
    try {
      await sender.updateCard(turn.cardMessageId, card);
    } catch (error) {
      lastError = '更新会话卡片失败：$error';
      debugPrint('[Remote] 更新会话卡片失败：$error');
    }
  }

  /// 卡片里要展示的消息：已落定的 + 正在流式的那一段（带光标）。
  ///
  /// **思考段默认不画进卡片**（`pushThinking = false`）：它只是模型的内部过程，
  /// 若把流式思考内容渲进去，`msg_end` 时又因为不推送被丢掉，现场就是「思考内容
  /// 突然插进来、过一会儿又消失」（用户 2026-11-29 反馈）。现在思考期间只让状态行
  /// 显示「思考中」，正文一个字都不进卡片。
  List<CardMessage> _cardMessages(_Turn turn) {
    final List<CardMessage> out = <CardMessage>[...turn.messages];
    final String live = turn.live.toString().trim();
    final bool hideThinking =
        turn.liveKind == 'thinking' && !configOf().pushThinking;
    if (live.isNotEmpty && !hideThinking) {
      final String role = turn.liveKind == 'user' ? 'user' : 'agent';
      out.add(
        CardMessage(
          role: role,
          text: live,
          timestamp: turn.liveStartedAt,
          live: true,
        ),
      );
    }
    if (out.length > kCardMessages) {
      return out.sublist(out.length - kCardMessages);
    }
    return out;
  }

  /// 一段流式文本收尾：落成一条卡片消息（思考段受 `pushThinking` 开关控制）。
  void _sealLive(_Turn turn) {
    final String body = turn.live.toString().trim();
    final String kind = turn.liveKind;
    turn.live.clear();
    turn.liveKind = '';
    if (body.isEmpty) return;
    if (kind == 'thinking') {
      if (!configOf().pushThinking) return;
      turn.append(
        CardMessage(
          role: 'agent',
          text: '💭 $body',
          timestamp: turn.liveStartedAt,
        ),
      );
      return;
    }
    if (kind == 'text') {
      // 一条新的回复落地 ⇒ 工具计数归零（进度读数从这条回复之后重新算）。
      turn.append(
        CardMessage(role: 'agent', text: body, timestamp: turn.liveStartedAt),
      );
      turn.toolsSinceLastText = 0;
      return;
    }
    turn.append(
      CardMessage(role: 'agent', text: body, timestamp: turn.liveStartedAt),
    );
  }

  /// 只知道 message_id 时更新卡片状态行（重启收尾等场景）。
  Future<void> _updateCardLine(String messageId, String line) async {
    if (messageId.isEmpty) return;
    try {
      await sender.updateCard(
        messageId,
        resultCard(title: '本轮已中断', content: line, template: 'orange'),
      );
    } catch (error) {
      debugPrint('[Remote] 更新中断卡片失败：$error');
    }
  }

  Future<String> _cardTitleOf(_Turn turn) async {
    final ChatBinding? binding = bindings.get(turn.chatId);
    final String title = (binding?.title ?? '').trim();
    return title.isEmpty ? '会话' : '会话：${_clip(title, 30)}';
  }

  /// agent 名字缓存（卡片正文里只出现名字，不出现 id）。
  final Map<String, String> _agentNames = <String, String>{};

  Future<String> _agentNameOfId(String agentId) async {
    if (agentId.isEmpty) return '';
    if (_agentNames.containsKey(agentId)) return _agentNames[agentId]!;
    try {
      for (final AgentSummary agent in await gateway.agents()) {
        _agentNames[agent.id] = agent.name;
      }
    } catch (error) {
      debugPrint('[Remote] 读取 agent 名字失败：$error');
    }
    return _agentNames[agentId] ?? '';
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
    // 提问也进卡片（不再额外发一条长消息）：条目 + 状态行，用户直接回序号/内容。
    turn.statusLine = '等待你的确认（回复序号或直接输入答案）';
    turn.append(
      CardMessage(
        role: 'system',
        text: out.toString().trim(),
        timestamp: _now().millisecondsSinceEpoch,
      ),
    );
    await _updateSessionCard(turn, force: true);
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
      if (turn != null && turn.cardMessageId.isNotEmpty) {
        turn.statusLine = _workingLine(turn);
        turn.append(
          CardMessage(
            role: 'system',
            text: '已回答：${answers.join(' / ')}',
            timestamp: _now().millisecondsSinceEpoch,
          ),
        );
        await _updateSessionCard(turn, force: true);
      }
    } catch (error) {
      await _send(message.chatId, '提交回答失败：$error');
    }
  }

  Future<void> _finalize(String chatId, _Turn turn, {String? error}) async {
    if (_turns[chatId] != turn) return; // 已被 /stop 或新一轮替换
    _sealLive(turn);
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
    // 收尾只改**状态行**（用户 2026-11-25：「最后一个卡片是『工作结束，共 xxx min，
    // 本会话现在 idle』」；2026-11-29：进度读数带上最近一条回复后的工具调用次数）。
    final int minutes = _now().difference(turn.startedAt).inMinutes;
    final String duration = minutes < 1 ? '不到 1 min' : '$minutes min';
    final int tools = turn.toolsSinceLastText;
    final String toolPart = tools <= 0 ? '最近一条回复后还没有工具调用' : '最近一条回复后已调用工具 $tools 次';
    // 最终答复超过卡片额度（kCardLimitNewest）时，把**完整内容**按飞书消息分片
    // 补发（卡片里只放阶梯额度内的摘要，硬截断会让用户看不到结论）。
    final String finalBody = _lastAgentText(turn);
    int extraChunks = 0;
    if (finalBody.runes.length > kCardLimitNewest) {
      final List<String> chunks = splitForFeishu(finalBody, kFeishuChunkRunes);
      for (final String chunk in chunks) {
        await _send(turn.chatId, chunk);
      }
      extraChunks = chunks.length;
    }
    final String tail = extraChunks > 0 ? ' · 完整回复见上方 $extraChunks 条消息' : '';
    if (error != null && error.trim().isNotEmpty) {
      lastError = 'agent 执行失败：$error';
      turn.append(
        CardMessage(
          role: 'system',
          text: '执行失败：${error.trim()}',
          timestamp: _now().millisecondsSinceEpoch,
        ),
      );
      turn.statusLine =
          '执行失败 · 共 $duration · $toolPart · 本会话现在 idle';
    } else {
      turn.statusLine =
          '工作结束，共 $duration · $toolPart · 本会话现在 idle$tail';
    }
    await _updateSessionCard(turn, force: true);
  }

  /// 最后一条 agent 文本（= 本轮最终答复；没有就返回空串）。
  static String _lastAgentText(_Turn turn) {
    for (final CardMessage message in turn.messages.reversed) {
      if (message.role == 'agent') return message.text;
    }
    return '';
  }

  // ── 保活 ─────────────────────────────────────────────────────────

  Future<void> _tickKeepalive() async {
    if (_disposed || _turns.isEmpty) return;
    final FeishuConfig config = configOf();
    if (!config.keepaliveEnabled) return;
    final int interval = config.keepaliveSeconds.clamp(15, 3600);
    for (final _Turn turn in _turns.values.toList(growable: false)) {
      if (turn.pendingQuestionId.isNotEmpty) continue;
      if (turn.cardMessageId.isEmpty) continue;
      final int elapsed = _now().difference(turn.startedAt).inSeconds;
      if (elapsed < interval) continue;
      final int minutes = elapsed ~/ 60;
      if (minutes <= turn.lastKeepaliveMinute) continue;
      turn.lastKeepaliveMinute = minutes;
      turn.statusLine = _workingLine(turn);
      await _updateSessionCard(turn, force: true);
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
