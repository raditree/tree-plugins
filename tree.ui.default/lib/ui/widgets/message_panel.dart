import 'dart:async';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:tree_ui_default/io/protocol_contract.dart';

import '../app_radius.dart';
import '../metrics/empty_state_metrics.dart';
import '../models/agent.dart';
import '../models/message.dart';
import '../models/session.dart';
import '../models/subagent_roster.dart';
import '../models/usage_call.dart';
import '../../io/api_service.dart';
import '../../io/attachment_upload_service.dart';
import '../../io/legacy_frame_bus.dart';
import '../../io/local_executor_service.dart';
import '../../io/platform_support.dart';
import '../../io/question_update_service.dart';
import '../../io/ssh_executor_service.dart';
import '../../io/websocket_service.dart';
import '../../io/ui_state.dart';
import '../../io/workspace_refresh_service.dart';
import '../services/context_reading_store.dart';
import '../services/conversation_view.dart';
import '../services/detail_selection.dart';
import '../services/message_feed.dart';
import '../services/message_replay_guard.dart';
import '../services/onboarding_requests.dart';
import '../services/session_list_bridge.dart';
import '../services/session_rename.dart';
import '../services/subagent_transcript.dart';
import '../services/team_scope_view.dart';
import '../services/terminal_toggle_request.dart';
import '../services/usage_log_files.dart';
import 'app_toast.dart';
import 'message_input.dart';
import 'message_list.dart';
import 'mode_switch.dart';
import 'subagent_process_list.dart';
import 'subagent_view_switcher.dart';
import 'terminal_panel.dart';
import 'spec_panel.dart';
import 'ssh_config_dialog.dart';
import 'teammates_window_page.dart';
import 'window_chrome.dart';

/// 消息交互面板（中栏）
///
/// 由标题栏、消息列表区与输入框区三部分组成：
/// - 标题栏显示当前选中 Agent 名称
/// - 消息列表区展示对话历史，支持流式追加
/// - 输入框区负责发送文本与附件
///
/// 未选择 Agent 时显示"请选择一个 Agent 开始对话"提示。
/// 发送消息时通过 WebSocket 推送至后端，接收消息时更新列表。
class MessagePanel extends StatefulWidget {
  /// 当前选中的 Agent（未选择时为 null）
  final Agent? selectedAgent;

  /// 外部触发刷新（如清空对话后递增），值变化时重新拉取历史
  final int refreshTrigger;

  /// 会话切换回调（选中/新建会话时触发，携带新的 session_id）
  final ValueChanged<String>? onSessionChanged;

  /// 定位目标消息 id（右侧「问题回复」导航触发）
  final String? navigateMessageId;

  /// 定位目标会话 id（与 [navigateMessageId] 配合）
  final String? navigateSessionId;

  /// 定位触发号：外部递增触发导航定位
  final int navigateTrigger;

  /// 成员配置变更后的回调（父页面重新拉取 agent 列表，刷新待处理成员红点）
  final VoidCallback? onAgentsChanged;

  /// 折叠中栏（把宽度让给侧栏）
  ///
  /// 与 [FilePanel.onCollapse] 同一约定：只有宿主（MainPage 的三栏布局）传了
  /// 回调，标题栏才有这颗键——单独 pump 本组件的测试布局一字不变。
  final VoidCallback? onCollapse;

  const MessagePanel({
    super.key,
    this.selectedAgent,
    this.refreshTrigger = 0,
    this.onSessionChanged,
    this.navigateMessageId,
    this.navigateSessionId,
    this.navigateTrigger = 0,
    this.onAgentsChanged,
    this.onCollapse,
  });

  @override
  State<MessagePanel> createState() => _MessagePanelState();
}

class _MessagePanelState extends State<MessagePanel> {
  /// 消息流（反向窗口，路线 2）：**最新在前**的连续一段 + 尾巴缓冲。
  ///
  /// 用户 2026-10-04：「滑到哪加载哪，限制缓存长度，仅缓存窗口附近的消息」——
  /// 新模型用"更旧一页用 `before` 续在末尾"承接，长度由 [kMessageFeedMaxRows] 约束；
  /// 视口附近的首/末**全局下标**由列表帧后回报（见 [_onWindowChanged]）。
  final MessageFeed _feed = MessageFeed();

  /// 更旧的一页正在路上（末尾哨兵的"加载中"与防重入）。
  bool _loadingOlder = false;

  /// 补页连续失败了几次（退避重试的指数；成功即清零）。
  int _olderFailures = 0;

  /// 补页失败的**退避重试**（null = 没有排着的重试）。
  ///
  /// 失败不再整窗重载（S6 / 因素 2-01）：保留窗口、在缺口处画占位，按
  /// 1s→2s→4s→8s→16s→30s 再试一次；成功或整窗作废时取消。
  Timer? _olderRetry;

  /// 最近一次视口的**最旧**可见全局下标（-1 = 还没量出来；旧侧裁剪的基准）。
  int _visibleOldest = -1;

  /// 断线补发帧的「重播去重」闸（M9 §1.1 / Wave 3-H 待办 3）。
  ///
  /// 核心断线期间的广播帧会进补发队列、重连后原样重播（帧无 TTL、无序号）；
  /// 本闸按**消息 id** 挡住重复渲染：已封口（历史终稿 / 已 msg_end）的 id 不再
  /// 追加增量，列表里已有的 id 不再新建气泡。详见 [MessageReplayGuard]。
  final MessageReplayGuard _replayGuard = MessageReplayGuard();

  /// **在途段缓冲**：切走 agent / 会话时，把窗口里"还没封口"的消息（正在流式的
  /// 思考/正文段、正在跑的工具卡）按 `agent::会话` 摘出来暂存。
  ///
  /// 为什么需要：核心是"段关闭即落库"（`endSegment` 里 `msg_end` 广播在前、
  /// `persistSegment` 在后），在途段**不在 store 里**——重切 agent 后历史页自然没有
  /// 它们（用户报告：正在执行的工具调用/思考，重切后消失），而后续 `msg_chunk`
  /// 又因"列表里没有这条"被当孤立增量丢弃。这里在 [_clearWindow] 前把它们摘存
  /// （消息 id 全局唯一，增量帧按 id 仍能写回缓冲对象），末尾页落地时把仍在途的
  /// 那几条接回窗口（见 [_restoreInFlight]）。
  final Map<String, List<ChatMessage>> _inFlightByConversation =
      <String, List<ChatMessage>>{};

  /// 当前窗口内容的归属（`agentId::sessionId`）：随 [_applyTailPage] 更新、
  /// [_clearWindow] 摘走后置空。捕获在途段要用它——切 agent 的 `didUpdateWidget`
  /// 里 `widget.selectedAgent` 已是**新** agent，现场拼 key 会拼错。
  String _windowKey = '';

  /// 单个会话的在途缓冲上限（异常堆积时的保险；正常一轮只有个位数条）。
  static const int _inFlightCap = 100;

  /// 输入区在"空态 ↔ 常规态"之间过渡的时长（用户 2026-12-13：351px 不能一帧瞬移）。
  static const Duration _kComposerTransition = Duration(milliseconds: 200);

  /// WebSocket 服务
  final WebSocketService _webSocket = WebSocketService();

  /// 是否处于终端模式（Ctrl+J）：输入框那块整体换成集成终端
  bool _terminalMode = false;

  /// 终端高度（像素；Ctrl+J 打开时按面板高的 40% 起步，可拖）
  double _terminalHeight = 260;

  /// 是否已尝试连接 WebSocket（避免重复连接）
  bool _wsConnected = false;

  /// 消息版本号：消息列表每次结构性变化时递增，驱动 MessageList 滚动到底部
  int _scrollRevision = 0;

  /// 流式增量的右栏详情快照刷新是否已排到帧后（同帧去重，见 msg_chunk 分支）。
  bool _detailRefreshScheduled = false;

  /// 运行状态快照的退避重试定时器（[dispose] 时取消，见 [_syncRunningState]）。
  Timer? _runningStateRetry;

  /// **工作中兜底的运行态轮询**（[dispose] 时取消，见 [_pollRunningState]）。
  ///
  /// 为什么还要这一条：`plugin_state` 与 `station_resync` 都可能因为核心侧归属
  /// 判定 / 订阅时机而收不到；只要界面自认还有 agent 在跑，就按固定节拍要一次
  /// `/api/agents/state` 的真值，避免任何事件通道都失效时永久卡在「工作中」。
  Timer? _workingPoll;

  /// 兜底轮询间隔：比一次热重启窗口长，又不会让人盯着假「工作中」太久。
  static const Duration _workingPollInterval = Duration(seconds: 12);

  /// 末尾页重对齐是否在途（多个触发点同时到达时只跑一份请求）。
  bool _tailReconciling = false;

  /// 兜底轮询是否在途（请求慢于节拍时不叠加下一拍）。
  bool _pollingRunning = false;

  /// 生命周期广播里 UI 只关心这个插件（`tree.agent` 承载 agent 事件站）。
  static const String _agentPluginId = 'tree.agent';

  /// **首屏/切换期间**末尾页还在路上（窗口里还没有内容）。
  ///
  /// 期间**不许**渲染空态（`你好，欢迎使用 Tree`）——空态只在"确实加载完且真的没有
  /// 消息"时出现（用户 2026-10-03 症状 1：切 agent 先闪一下空窗口再载入历史）。
  /// 它同时是"窗口还没就位"的判据：这期间的视口坐标一律不作数（见 [_onWindowChanged]）。
  bool _historyLoading = false;

  /// 历史页加载失败的可读原因（空串 = 没出问题）。
  ///
  /// 以前这里是静默 catch：旧 agent 的会话大回包被核心 502 拒掉，UI 直接落到
  /// 「你好，欢迎使用 Tree」空态，用户以为会话被清空（2026-11-10 报告）。
  /// 现在失败必须可见、可重试，且与"真的没有消息"分开。
  String _historyError = '';

  /// 会话列表加载失败的可读原因（空串 = 没出问题）：标题栏给一颗可重试的警示键。
  String _sessionsError = '';

  /// 窗口内容**代次**：整表作废（[_clearWindow]）时递增。
  ///
  /// 在途请求（末尾页 / 补页 / 定位页）回来时代次不符就丢弃。为什么不能只比
  /// `session_id`：**各个 agent 的默认会话 id 都是 `session_default`**——实测切 agent
  /// 的瞬间，上一个 agent 的补页响应会被放进新 agent 刚清空的窗口里（新窗口先显示
  /// 一份**别人**的页，再被真正的末尾页顶掉：用户看到的就是"内容乱闪 + 一次位移"）。
  int _windowEpoch = 0;

  /// 正在路上的末尾页（`agent::会话` + 发出时的窗口代次）：同一份不重复拉；
  /// 窗口被清空（代次变了）之后旧的既不作数、也不再算"已经在路上"。
  ({String key, int epoch})? _tailInFlight;

  /// 已经装进窗口的末尾页归属（`agent::会话`）。
  ///
  /// 切 agent 时两跳 HTTP 是**并发**的（症状 3）：末尾页先按"预测的会话"发，会话列表
  /// 回来若选中同一个会话，就不许再拉一遍（否则窗口被同内容重置 → 又贴一次底、
  /// 还多一发请求）。[_clearWindow] 会把它清掉（窗口已作废）。
  String _tailApplied = '';

  /// 定位目标消息 id（历史加载完成后消费，驱动 MessageList 定位滚动）
  String? _pendingScrollId;

  /// 定位目标会话 id（供 _loadSessions 优先选中目标会话）
  String? _pendingSessionId;

  /// MessageList 定位触发号
  int _scrollToRevision = 0;

  /// 定位目标消息 id（透传给 MessageList）
  String? _scrollToMessageId;

  /// 定位目标落在折叠组内部时要展开的组 id（透传给 MessageList）。
  ///
  /// unit 模式下 `at=` 只回 run 摘要，目标组员要按需翻页拉；面板找到那个组后
  /// 在这里告诉列表"先展开再定位"，为空 = 目标本身就在投影里。
  String? _revealRunId;

  /// 处于 working 状态的 agent 集合（用于标题栏显示状态与停止按钮）
  final Set<String> _workingAgents = <String>{};

  /// **按会话**的"正在生成"真值（'agentId::sessionId'）。
  ///
  /// 用户 2026-11-25：「单 agent 多会话并行时，agent 状态以及发送按钮有问题」——
  /// 以前只有 [_workingAgents]（agent 级）：同一 agent 里 A 会话在跑，切到空闲的 B
  /// 会话，右下角照样是停止键；A 结束又把整个 agent 抹成空闲（B 还在跑）。
  /// tree.agent 现在在 `agent_status` / `agent.state` 帧里带 `session_id` 与
  /// `session_running`，这里按会话记；[_workingAgents] 退回**聚合视图**（任一会话
  /// 在跑 ⇒ 在跑），会话列表那类 agent 级展示照旧。
  final Set<String> _workingSessions = <String>{};

  /// 收到过**会话级**真值的 agent（老核心没有 `session_running` ⇒ 不会进这里，
  /// 发送/停止键退回 agent 级口径，与接线前逐字一致）。
  final Set<String> _sessionScopedAgents = <String>{};

  /// 会话真值的键（agent 与 session 都参与：不同 agent 的会话 id 可能撞）。
  static String sessionStateKey(String agentId, String sessionId) =>
      '$agentId::$sessionId';

  /// 该会话是否在生成：会话级真值优先，没有就退回 agent 级（老核心口径）。
  bool _sessionWorking(String agentId, String sessionId) {
    if (agentId.isEmpty) return false;
    if (_sessionScopedAgents.contains(agentId)) {
      return _workingSessions.contains(sessionStateKey(agentId, sessionId));
    }
    return _workingAgents.contains(agentId);
  }

  /// 处于 compacting（上下文压缩中）状态的 agent 集合（标题栏显示「压缩中」）
  final Set<String> _compactingAgents = <String>{};

  /// 处于 compacting 的**会话**（`agentId::sessionId`）。
  ///
  /// 为什么还要会话级：压缩是会话级的（同一 agent 的另一个会话可能在正常跑）。
  /// 它是"这时候发的消息要**先储存**"的唯一判据——压缩会重写上下文前缀，此刻直接
  /// 投进去可能被这次压缩吞掉；压缩一结束就排空（用户 2026-11-28）。
  final Set<String> _compactingSessions = <String>{};

  /// 已请求停止、但还在收尾的收件目标（`agentId::sessionId`，临时员工用它的 id）。
  ///
  /// 用户 2026-11-28：点一次若还有工具在跑 ⇒ 键变红 + 转圈（"停止中"）；再点一次
  /// 走强制停止。集合在收到 idle / 非 stopping 状态时清掉。
  final Set<String> _stoppingTargets = <String>{};

  /// 本地运行模式是否启用
  bool _localEnabled = false;

  /// 本地后端工作目录
  String? _localWorkingDir;

  /// SSH 运行模式是否启用
  bool _sshEnabled = false;

  /// SSH 连接配置（host/port/...，供配置表单预填）
  Map<String, dynamic> _sshConfig = <String, dynamic>{};

  /// 当前运行模式：两态（M9 Q2 删除 cloud），**默认 local**。
  ///
  /// 只有明确配置了 SSH 才算远端执行，其余一律本机执行——"无执行器"不是一种
  /// 可选状态（进入页面/切 team 时会自动落本地，见 [_loadModeSettings]）。
  String get _currentMode => _sshEnabled ? 'ssh' : 'local';

  /// 切换运行模式时的防重入守卫（不再启动任何本地后端，仅防双击）
  bool _togglingMode = false;

  /// 当前顶部 agent 的对话是否已开始（发送首条消息后运行模式锁定，
  /// 防止因后端会话已绑定该模式的工具执行位置而出现模式切换"不生效"的困惑）
  bool _modeLocked = false;

  /// 各 agent 最近一次回复的 token 用量（`agent_id::session_id` -> usage）。
  /// 用于展示"当前上下文长度"（prompt_tokens / max_tokens）。
  ///
  /// **跨会话 / 跨 agent 缓存**：切回来时先用手上这份读数，别让统计条先空一下
  /// （历史显示行不带 usage，见 [_restoreUsageFromDetail]）。
  final Map<String, Map<String, dynamic>> _usageByAgent =
      <String, Map<String, dynamic>>{};

  /// 当前 agent 的会话列表（多会话并行）
  List<ChatSession> _sessions = <ChatSession>[];

  /// 当前选中的会话（未加载时为 null，回退默认会话）
  ChatSession? _currentSession;

  /// 各 agent 上次浏览的会话 id（agent_id -> session_id）。
  /// 切换 agent 回来时恢复上次浏览的会话，而非回退默认会话。
  final Map<String, String> _lastSessionByAgent = <String, String>{};

  /// 当前会话 id（缺省为默认会话）
  String get _currentSessionId =>
      _currentSession?.sessionId ?? 'session_default';

  /// **正在看谁的对话**（用户 2026-10-04：「进 subagent 视角不新开窗口，借父 agent 窗口，
  /// 把对话数据与上下文长度条换成 subagent 的」）：空串 = 主会话；非空 = 那个临时员工
  /// （`sub_…`）的视角。
  ///
  /// 它是**视图状态**，不是会话：底下换的只是"显示谁的消息 + 用谁的上下文读数"，会话本身
  /// 没变——所以切会话 / 换 agent / 整表重拉时它必须清掉（见 [didUpdateWidget] 与
  /// [_handleSelectSession]）。
  String _viewSubagentId = '';

  /// 正在跑的**临时员工** id（帧里带 `subagent_id` 的那些）。
  ///
  /// 与 [_workingAgents] 分开：临时员工有独立的视角、也能被用户单独停止/追问
  /// （用户 2026-10-04），它的"工作中"不该混进任何真 agent 的状态里。
  final Set<String> _workingSubagents = <String>{};

  /// 等待发送槽（用户 2026-11-21）：目标在生成时用户按了发送的消息先躺在这里。
  ///
  /// 条目**不带任何落库副作用**（没上传附件、没发请求），所以可以原样取消或
  /// 「取出修改」；等到 agent_status 报空闲（可插入时机）才由 [_drainPendingSends]
  /// 发出去。跨 agent / 会话 / 临时员工视角通用：每条自带收件目标。
  final List<PendingSend> _pendingSends = <PendingSend>[];

  /// 正在发等待槽里的消息（防重入：发送是异步的，期间新的状态帧不该再取一条）。
  bool _drainingPendingSends = false;

  /// 一次拉多少条历史（**长会话只加载末尾一段**：用户 2026-10-04「会话太长时导入不能
  /// 直接划到底部；懒加载，长会话仅加载末尾一段」）。它就是窗口的页大小（= [kMessageWindowRadius]，见那里的口径）。
  static const int _historyPageSize = kMessageWindowRadius;

  /// 主消息流优先走**单元**端点（`/units`）；端点不存在时一次性回退 raw。
  ///
  /// 只探测一次、不落盘：老核心 / 测试假核心的 `/units` 回 200 但没有 `units` 键，
  /// [ApiService.getConversationUnits] 会返回 null，这里据此把窗口切回显示行模型。
  bool _useUnits = true;

  /// 单元模式首屏一次拉多少单元（与显示行的首屏条数同量级）。
  static const int _unitInitialLimit = kInitialDisplayRows;

  /// 展开中的折叠组的**全局**区间（[MessageList.onExpandedRunsChanged] 报上来的，
  /// 至多两个）。裁剪旧侧时必须整段钉住——否则组边界被切断，展开态丢失、整组塌回
  /// 一行，视口跟着跳（用户 2026-11-15「展开的长工具组滚到一半突然往下跳」）。
  List<MessageRange> _expandedRunsKeep = const <MessageRange>[];

  /// 热重启：待定位的锚点（末尾页落地后消费一次）。
  String _pendingRestoreAnchor = '';

  /// 热重启：取回中间栏这一片（窗口两端 / 锚点 / 是否跟随 / 展开组），并登记本片。
  ///
  /// 锚点**不在这里立刻定位**：首屏末尾页还没落地。这里只记下 id，等
  /// [_applyTailPage] 落地后走既有 `at=` 路径（计划 §4.5 的恢复顺序 2→3）。
  void _restoreViewState() {
    final Map<String, dynamic>? part = UiStateRegistry.instance.take(
      UiStatePartKeys.middle,
    );
    if (part != null) {
      final String anchor = '${part['anchor_id'] ?? ''}'.trim();
      if (anchor.isNotEmpty) _pendingRestoreAnchor = anchor;
    }
    UiStateRegistry.instance.register(_MiddleStatePart(panel: this));
  }

  @override
  void initState() {
    super.initState();
    _restoreViewState();
    // Ctrl+J 的**全局**唤起：焦点不在中栏时由 MainPage 的「事件驿站」广播过来
    // （见 TerminalToggleRequest 的文档）。焦点在本面板里时走下面那层
    // CallbackShortcuts——内层先消费按键，所以两条路不会重复切换。
    TerminalToggleRequest.instance.addListener(_onTerminalToggleRequested);
    // 新手引导第 4 步「选择工作目录」：与左上角那颗目录按钮**同一条路径**（同一条校验、
    // 同一套"成员写团队 TOP"的口径），不另开一个选择器。
    WorkspacePickRequest.instance.addListener(_onWorkspacePickRequested);
    _webSocket.onMessage = _handleIncomingMessage;
    // A4：领域帧改由插件站点推来，经 FrameRouter 汇入这条总线；
    // 与直接下行共用同一个处理函数（渲染字段一个不改）。
    LegacyFrameBus.add(_handleIncomingMessage);
    // 未知会话消息（Task 7 接收方会话保障）：msg_chunk/msg_end 携带不在
    // 已知列表中的 session_id 时自动创建本地会话条目，使被动接收
    // （跨 team 推送等）的消息在会话列表可见
    _webSocket.onUnknownSession = _ensureLocalSessionEntry;
    _syncKnownSessions();
    // 连接建立/重连时清空 working 集合：核心重启会清空它的在途任务，若不清空，
    // 前端会残留旧的 working（无 API 调用却显示工作中）。清空只是「本连接还没
    // 确认过」，真值由紧跟的运行状态快照补回（见 _syncRunningState）。
    _webSocket.onConnectionChange = (bool connected) {
      if (connected && mounted) {
        setState(() {
          _workingAgents.clear();
          _workingSessions.clear();
          _compactingAgents.clear();
          _compactingSessions.clear();
        });
        // 清空只描述「这条连接还没确认过」：立刻用快照补回真值。后端不再在
        // WS 建立时补推 agent_status（领域帧已搬到事件站），少了这一跳，正在
        // 生成的那一轮会一直显示发送键。
        unawaited(_syncRunningState());
        // 重连后刷新当前 agent 的运行模式显示（本地/SSH 写的是 agent 配置，
        // 不存在"重新注册执行器"这回事）。
        final String? curId = widget.selectedAgent?.id;
        if (curId != null && curId.isNotEmpty) {
          _ensureExecutorsReady(curId);
        }
      }
    };
    // 先恢复当前顶部 agent 的运行模式设置（仅供标题栏显示），再建立
    // WebSocket 连接；执行器注册由懒激活（发送前 ensureTeam）与重连
    // 恢复（syncRegisteredTeams）按 per-team 状态完成
    _initAsync();
    // 首屏直接对齐一次运行状态：面板可能是热应用 / 重启后新建的，那时订阅
    // 刚建立、错过了一整段 agent_status（停止键的唯一恢复路径）。
    unawaited(_syncRunningState());
    // 首次进入时若已选中 agent 则加载会话与历史
    if (widget.selectedAgent != null) {
      // 首载也**并发**发两跳（会话列表 + 末尾页，症状 3），并且先进入"加载中"：
      // 空态只在"确实加载完且真的没有消息"时才出现（症状 1）。
      _historyLoading = true;
      _loadSessions();
      _loadHistory();
    }
  }

  /// 初始化：先加载当前顶部 agent 的运行模式设置，再连接 WebSocket
  Future<void> _initAsync() async {
    await _loadModeSettings();
    if (!mounted) return;
    await _connectWebSocket();
  }

  /// 加载当前顶部 agent 的本地/SSH 执行模式持久化设置（仅供 UI 显示）。
  ///
  /// per-team 模型下不再在此处做全量注册：注册由消息发送前的懒激活
  /// （[LocalExecutorService.ensureTeam] / [SshExecutorService.ensureTeam]）
  /// 与 WS 重连后的 syncRegisteredTeams 恢复负责；这里只把该 team 的持久化
  /// 设置读入服务内存并刷新标题栏的模式显示。加载完成后对当前 agent 补一次
  /// ensureTeam：进入会话（首次进入/切换 agent）时若启用了本地/SSH 执行器
  /// 而前端因进程重启丢了注册记忆，则自动补注册自愈（连接未就绪时静默跳过，
  /// 由 WS 连接建立后的同款 ensureTeam 兜底）。
  Future<void> _loadModeSettings() async {
    final String teamId = widget.selectedAgent?.id ?? '';
    // 运行模式与工作目录都是**团队级**的（2026-10-03 用户断言）：成员跟随团队 TOP
    // （核心口径见 team_workspace.dart；目录还会被核心镜像进成员自己的配置）。
    // 因此这里两份都读——自己那份 + 团队 TOP 那份——再合成显示：
    // - 模式：自己**显式**配了 SSH 就以自己为准（核心也是这个优先级），否则跟随 TOP；
    // - 工作目录：**只有 TOP 那份算数**（成员那份是核心写的镜像），所以优先显示 TOP 的
    //   目录；TOP 未配置时退回自己那份镜像——核心会把 TOP 的默认目录也镜像进来，
    //   成员页因此永远显示一个真实目录，而不是让用户去"重新选择工作目录"。
    final String ownerId =
        widget.selectedAgent?.teamScopeId ?? (teamId.isEmpty ? '' : teamId);
    final bool isMember = ownerId.isNotEmpty && ownerId != teamId;
    await Future.wait(<Future<void>>[
      LocalExecutorService.instance.loadTeamSettings(teamId),
      SshExecutorService.instance.loadTeamSettings(teamId),
      if (isMember) LocalExecutorService.instance.loadTeamSettings(ownerId),
      if (isMember) SshExecutorService.instance.loadTeamSettings(ownerId),
    ]);
    if (!mounted) return;
    // 竞态防护：等待期间已切换顶部 agent 时放弃本次恢复
    // （新切换会重新进入本函数，避免旧 agent 的显示状态误刷新）
    if (teamId != (widget.selectedAgent?.id ?? '')) return;
    final bool ownSsh = SshExecutorService.instance.isTeamEnabled(teamId);
    final bool ownerSsh =
        isMember && SshExecutorService.instance.isTeamEnabled(ownerId);
    final Map<String, dynamic> ownConfig = SshExecutorService.instance
        .teamConfig(teamId);
    final Map<String, dynamic> ownerConfig = isMember
        ? SshExecutorService.instance.teamConfig(ownerId)
        : ownConfig;
    final String ownDir = LocalExecutorService.instance.teamWorkingDirectory(
      teamId,
    );
    final String ownerDir = isMember
        ? LocalExecutorService.instance.teamWorkingDirectory(ownerId)
        : ownDir;
    // 合成口径集中在 TeamScopeView（纯函数，可单测）：模式"自己优先、否则跟随 TOP"、
    // 目录"只认 TOP 那份、TOP 未配置时退回成员镜像"。
    final TeamScopeView view = TeamScopeView.combine(
      isMember: isMember,
      memberHasSsh: ownSsh,
      teamHasSsh: ownerSsh,
      memberDir: ownDir,
      teamDir: ownerDir,
      memberSshConfig: ownConfig,
      teamSshConfig: ownerConfig,
    );
    setState(() {
      _sshEnabled = view.ssh;
      _localEnabled = view.local;
      _sshConfig = view.sshConfig;
      _localWorkingDir = view.workingDir;
    });
    if (teamId.isNotEmpty) {
      // 两态模型下不允许停在"无执行器"（M9 Q2）：进入页面/切换 team 后若两个
      // 执行器都未启用，自动落回本地执行器
      if (!_localEnabled && !_sshEnabled) {
        await _enableLocalFallback(teamId);
      }
      _ensureExecutorsReady(teamId);
    }
  }

  /// 自动落本地执行器（M9 Q2 删除 cloud 后的兜底）。
  ///
  /// 桌面上"本地执行器"等价于"该 agent 未配置 SSH"（见 LocalExecutorService），
  /// 因此写入本地模式**不弹目录选择**：工作目录留空即用核心默认工作空间，免得
  /// 每次进入会话都弹一次选目录。写入失败（核心不可达）不报错打断进入——界面
  /// 仍按默认 local 显示，下次进入或发送前会重试。
  Future<void> _enableLocalFallback(String teamId) async {
    try {
      await LocalExecutorService.instance.setTeamEnabled(teamId, true);
    } catch (_) {
      // 核心不可达：保持默认 local 的显示，不做失败弹窗（用户没主动做任何操作）
    }
    if (!mounted) return;
    // 竞态防护：等待期间已切换顶部 agent 时放弃本次回写
    if (teamId != (widget.selectedAgent?.id ?? '')) return;
    setState(() {
      _localEnabled = LocalExecutorService.instance.isTeamEnabled(teamId);
      _localWorkingDir = LocalExecutorService.instance.teamWorkingDirectory(
        teamId,
      );
      _sshEnabled = SshExecutorService.instance.isTeamEnabled(teamId);
    });
  }

  @override
  void didUpdateWidget(covariant MessagePanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 外部导航请求（`navigateTrigger` 变化才算**新**请求）：
    // - **定位到某条消息**（「问题回复」页点一条提问，滚动到那张卡片）；
    // - **只切会话、不定位消息**（右栏「正在执行的 tool」点一行运行）。
    final bool navRequested =
        oldWidget.navigateTrigger != widget.navigateTrigger;
    final bool locateMessage =
        navRequested &&
        widget.navigateMessageId != null &&
        widget.navigateMessageId!.isNotEmpty;
    if (locateMessage) {
      _pendingScrollId = widget.navigateMessageId;
      _pendingSessionId = widget.navigateSessionId;
    }
    final bool switchSessionOnly = navRequested && !locateMessage;

    // 切换 Agent 或外部触发刷新时清空消息列表并加载历史
    if (oldWidget.selectedAgent?.id != widget.selectedAgent?.id) {
      // 详情是「某个 agent 的某条消息」：换 agent 就作废，右栏不留上一个的残留
      DetailSelection.instance.clear();
      // 在途摘存**必须早于** `SubagentTranscript.clear()`：临时员工的过程不在主消息
      // 流窗口里了（数据面过滤），清完再摘就是整段丢——切回来那一段正文/工具卡没了。
      _captureInFlight();
      // 临时员工只活在会话里：换 agent 时它们的"过程分栏"也一起清掉
      SubagentTranscript.instance.clear();
      // 终端绑在「当前 agent 的工作区」上：换 agent 就退出终端模式（面板 dispose
      // 时会发 terminal_close，核心收掉那个 shell）
      _terminalMode = false;
      setState(() {
        _clearWindow();
        _sessions = <ChatSession>[];
        _currentSession = null;
        // 用量读数按 `agent::session` 分键缓存：换 agent **不清**（切回来时
        // 上下文长度条立即可用；清掉会表现为"统计消失"）。
        // 临时员工只活在会话里：换 agent 连"正在看谁"一起回到主会话
        _viewSubagentId = '';
        // 切换顶部 agent 后解除锁定，由新 agent 的历史/首条消息重新决定
        _modeLocked = false;
        // 导航定位目标属于旧 agent，切换后作废，避免残留误用
        _pendingScrollId = null;
        _pendingSessionId = null;
      });
      // 已知会话基线属于旧 agent：先清空，待新 agent 会话列表加载后重建
      _webSocket.clearKnownSessions();
      // **两跳 HTTP 并发发出**（症状 3：切 agent 变快）：会话列表 + 末尾页一起上路。
      // 末尾页先按"预测的会话 id"发（该 agent 上次浏览的会话，没有就默认会话）；会话
      // 列表回来若选中了别的会话，会整表作废（[_clearWindow] 递增代次）再按真实会话
      // 拉一遍——猜对时（绝大多数）只等最短的那一跳。
      _loadSessions();
      _loadHistory(sessionId: _predictedSessionId(widget.selectedAgent));
      // 切换顶部 agent：加载其独立的运行模式设置（仅供显示，不注册）
      _loadModeSettings();
      // 切回来时目标可能早就空闲了（等待期间不会有新的状态帧）：补一次机会。
      // 用事件而非同步调用：didUpdateWidget 处在构建期，这里不许直接 setState。
      unawaited(Future<void>(_drainPendingSends));
    } else if (oldWidget.refreshTrigger != widget.refreshTrigger) {
      // 历史被整表重拉：旧消息对象随即作废，详情跟着清
      DetailSelection.instance.clear();
      // 同前：先摘在途（含临时员工过程），再清分栏
      _captureInFlight();
      SubagentTranscript.instance.clear();
      setState(() {
        _clearWindow();
        // 整表重拉 = 过程分栏重建：正在看的那个临时员工可能已经不在这一屏里了
        _viewSubagentId = '';
      });
      _loadHistory();
    } else if (locateMessage) {
      // 同 agent 定位：按目标会话切换（若不同）后加载历史并定位
      final String? targetSession = widget.navigateSessionId;
      if (targetSession != null &&
          targetSession.isNotEmpty &&
          targetSession != _currentSessionId) {
        _switchToRequestedSession();
      } else if (_feed.isEmpty) {
        _loadHistory();
      } else {
        _consumePendingScroll();
      }
    } else if (switchSessionOnly) {
      // 只切会话（右栏「正在执行的 tool」点一行运行）：目标会话与当前不同才动，
      // 相同就什么都不做（不要白重拉一次历史）。
      if (widget.navigateSessionId != _currentSessionId) {
        _switchToRequestedSession();
      }
    }
  }

  /// 切到外部请求的目标会话（`widget.navigateSessionId`）并加载历史。
  ///
  /// 两个入口共用：定位到消息（先切会话再滚动）与**只切会话**。
  /// 目标会话还不在本地列表里时**不猜**：记成"该 agent 上次浏览的会话"并重拉列表，
  /// 由服务端列表（[_loadSessions]）决定选中谁——否则 `_currentSession` 会留 null，
  /// 后续 `_loadHistory` 跑到默认会话上，表现为"点了没切过去 / 内容串了"。
  void _switchToRequestedSession() {
    final Agent? agent = widget.selectedAgent;
    final String? targetSession = widget.navigateSessionId;
    if (agent == null || targetSession == null || targetSession.isEmpty) return;
    final ChatSession? ts = _sessions
        .where((ChatSession s) => s.sessionId == targetSession)
        .cast<ChatSession?>()
        .firstWhere((ChatSession? s) => s != null, orElse: () => null);
    _lastSessionByAgent[agent.id] = targetSession;
    if (ts == null) {
      _loadSessions();
      return;
    }
    setState(() {
      _currentSession = ts;
      _clearWindow();
    });
    widget.onSessionChanged?.call(targetSession);
    _loadHistory();
  }

  /// 消费定位目标：先在窗口里把目标那一段补回来（见 [_locateMessage]），
  /// 再递增 MessageList 的定位触发号驱动滚动。
  void _consumePendingScroll() {
    final String? id = _pendingScrollId;
    if (id == null || id.isEmpty) return;
    _pendingScrollId = null;
    unawaited(_locateMessage(id));
  }

  /// 同步当前 agent 的已知会话 id 到 WebSocketService（未知会话判定基线）。
  void _syncKnownSessions() {
    _webSocket.clearKnownSessions();
    _webSocket.registerKnownSessions(
      _sessions.map((ChatSession s) => s.sessionId),
    );
    _webSocket.registerKnownSessions(<String>[_currentSessionId]);
  }

  /// 未知会话自动建条（Task 7.2 前端兜底）。
  ///
  /// 由 WebSocketService.onUnknownSession 触发（msg_chunk/msg_end 携带未知
  /// session_id）：若消息属于当前选中 agent 且该会话不在列表中，则插入
  /// 本地会话条目（标题取首条消息摘要或"新会话"），使该会话可见、切换
  /// 后可加载历史。后端同时会落库并推送 session_created，权威列表重载时
  /// 以服务端为准。
  void _ensureLocalSessionEntry(Map<String, dynamic> data) {
    if (!mounted) return;
    final String agentId = (data['agent_id'] as String?) ?? '';
    final String sessionId = (data['session_id'] as String?) ?? '';
    if (sessionId.isEmpty) return;
    final Agent? agent = widget.selectedAgent;
    if (agent == null || agentId != agent.id) return;
    if (_sessions.any((ChatSession s) => s.sessionId == sessionId)) return;
    final String chunk = ((data['chunk'] as String?) ?? '').trim();
    final String title = chunk.isNotEmpty
        ? (chunk.length > 30 ? '${chunk.substring(0, 30)}…' : chunk)
        : '新会话';
    // 活跃时间取"现在"：这条正是**正在来消息**的会话，补 0 会让它按
    // 最近活跃排序沉到列表底部（2026-11-26 报告：新建会话排在最下）。
    final int now = DateTime.now().millisecondsSinceEpoch;
    setState(() {
      _sessions.insert(
        0,
        ChatSession(
          sessionId: sessionId,
          title: title,
          createdAt: now,
          updatedAt: now,
        ),
      );
    });
    _webSocket.registerKnownSessions(<String>[sessionId]);
  }

  /// 处理后端 session_created 推送（Task 7.2 接收方会话保障）：
  /// 后端为接收 agent 创建会话元数据后即时纳入当前列表。
  void _handleSessionCreated(Map<String, dynamic> data) {
    if (!mounted) return;
    final Map<String, dynamic> d =
        (data['data'] as Map<String, dynamic>?) ?? data;
    final String agentId = (d['agent_id'] as String?) ?? '';
    final String sessionId = (d['session_id'] as String?) ?? '';
    if (sessionId.isEmpty) return;
    final Agent? agent = widget.selectedAgent;
    if (agent == null || agentId != agent.id) return;
    if (_sessions.any((ChatSession s) => s.sessionId == sessionId)) return;
    final int now = DateTime.now().millisecondsSinceEpoch;
    setState(() {
      _sessions.insert(
        0,
        ChatSession(
          sessionId: sessionId,
          title: (d['title'] as String?) ?? '新会话',
          createdAt: now,
          updatedAt: now,
        ),
      );
    });
    _webSocket.registerKnownSessions(<String>[sessionId]);
  }

  /// 处理后端 `session_renamed` 推送（点位化新增）：
  /// 执行站命令 `session.rename` 由**插件**发起，前端没有"自己 setState"这条路径，
  /// 只能靠这条帧把会话列表里的标题改过来（否则要切走再切回才看得到新标题）。
  ///
  /// 变换逻辑在 [SessionRename]（纯函数，可直接单测）；这里只做 widget 侧的
  /// 取参、判空与 `setState`。
  void _handleSessionRenamed(Map<String, dynamic> data) {
    if (!mounted) return;
    final ({String agentId, String sessionId, String title}) payload =
        SessionRename.parse(data);
    final Agent? agent = widget.selectedAgent;
    if (agent == null) return;
    final List<ChatSession>? next = SessionRename.apply(
      _sessions,
      currentAgentId: agent.id,
      agentId: payload.agentId,
      sessionId: payload.sessionId,
      title: payload.title,
    );
    if (next == null) return;
    setState(() {
      _sessions = next;
    });
  }

  /// 拉取当前 agent 的会话列表；切换会话时清空消息并重新加载历史
  Future<void> _loadSessions() async {
    final Agent? agent = widget.selectedAgent;
    if (agent == null) return;
    final String agentId = agent.id;
    try {
      final List<ChatSession> sessions = await ApiService.getSessions(agent.id);
      if (!mounted) return;
      // 竞态防护：等待期间可能已切换 agent，丢弃过期响应
      // （否则旧 agent 的会话列表会覆盖新 agent，表现为"不稳定"）
      if (widget.selectedAgent?.id != agentId) return;
      setState(() {
        _sessions = sessions;
        _sessionsError = '';
        // 运行模式按顶部 agent 级锁定：该 agent 任一历史会话有消息
        // 即视为「已开始过对话」，切换会话不解除锁定
        _modeLocked = sessions.any((s) => s.messageCount > 0);
        // 会话选择优先级：导航定位目标（一次性消费）> 该 agent 上次浏览
        // 的会话（_lastSessionByAgent）> 最近有消息的会话 > 列表首个。
        // 切换 agent 后 _currentSession 已清空，靠 _lastSessionByAgent
        // 恢复上次浏览的会话，而非回退默认会话。
        // 前端重启后 _lastSessionByAgent 丢失导致 prev 为空：此时若按原
        // 逻辑回退到 _currentSessionId（session_default），而默认会话
        // 无消息时（list_sessions 的兜底条目必然匹配），用户实际对话所在
        // 的非默认会话会被丢弃，compact/历史加载错位，误报
        // "该 agent 无活跃的会话上下文"。
        final String prev =
            _pendingSessionId ?? _lastSessionByAgent[agentId] ?? '';
        _pendingSessionId = null;
        ChatSession? target;
        if (prev.isNotEmpty) {
          final List<ChatSession> matched = sessions
              .where((ChatSession s) => s.sessionId == prev)
              .toList();
          if (matched.isNotEmpty) target = matched.first;
        }
        // 无明确目标（重启/首次进入/目标会话已删除）时：优先恢复最近
        // 有消息的会话，避免回退到空的默认会话导致会话错位
        target ??= _firstActiveSession(sessions);
        _currentSession =
            target ?? (sessions.isNotEmpty ? sessions.first : null);
        // 窗口里还是**别的会话**的内容（或者上一个 agent 的残留）才整表作废；
        // 并发预取（见 [_loadHistory]）已经把同一份末尾页装好了就别再清一次
        // ——清了还要重拉 + 又贴一次底。
        final String chosenId = _currentSession?.sessionId ?? 'session_default';
        final String chosenKey = '$agentId::$chosenId';
        // 同一份末尾页正在路上时**不清窗**：清了会把代次推走，那一发回来就被丢弃，
        // 界面停在空窗（`/units` 探测多一跳时尤其容易命中）。会话换了才作废。
        final bool tailInFlightSame =
            _tailInFlight != null &&
            _tailInFlight!.key == chosenKey &&
            _tailInFlight!.epoch == _windowEpoch;
        if (_tailApplied != chosenKey && !tailInFlightSame) _clearWindow();
      });
      // 记录该 agent 本次实际生效的会话，供下次切换回来恢复
      _lastSessionByAgent[agentId] = _currentSessionId;
      // 会话列表已更新：同步未知会话判定基线
      _syncKnownSessions();
      _loadHistory();
      // 无论显式选会话还是自动选中，都把实际生效的会话 id 广播给
      // main_page -> FilePanel -> TodoPanel，保证"进入会话无 tool 调用"时
      // todo 也按当前会话隔离（否则 TodoPanel 会停留在旧的 session_default）
      if (mounted) {
        widget.onSessionChanged?.call(_currentSessionId);
      }
    } catch (e) {
      // 拉取失败时保持默认会话，但必须让用户看见：标题栏给可重试的警示键。
      if (!mounted) return;
      setState(() {
        _sessionsError = _readableError(e);
      });
    }
  }

  /// 会话列表（按最近更新倒序）中第一个有消息的会话。
  ///
  /// 用于前端重启/首次进入时恢复"上次实际对话所在会话"：list_sessions
  /// 始终兜底提供一个空的 session_default，若优先选中它会丢失用户真实
  /// 对话所在的非默认会话（compact/历史错位）。
  ChatSession? _firstActiveSession(List<ChatSession> sessions) {
    for (final ChatSession s in sessions) {
      if (s.messageCount > 0) return s;
    }
    return null;
  }

  /// 整表作废（换 agent / 换会话 / 清空历史）：窗口 + 封口闸 + 补页记账一起清。
  ///
  /// 清空前先把**还没封口**的在途消息摘进 [_inFlightByConversation]：它们在核心
  /// 那边还没落库，重切回来时历史页里没有，不摘就整段消失（用户 2026-10-11 报告）。
  void _clearWindow() {
    _captureInFlight();
    _feed.clear();
    // 窗口作废 ⇒ 代次递增：在途响应（末尾页 / 补页 / 定位页）回来一律作废。
    // 只比 session_id 挡不住（各 agent 的默认会话 id 都是 session_default）。
    _windowEpoch++;
    // 这份内容已经不在窗口里了：末尾页归属记账跟着作废
    _tailApplied = '';
    // 清空之后马上会有一发加载：这期间不许渲染空态（见 [_historyLoading]）
    _historyLoading = true;
    // 上一份内容的失败原因不跟到新会话里（新一代重新判定）
    _historyError = '';
    _replayGuard.clear();
    _loadingOlder = false;
    _olderFailures = 0;
    _olderRetry?.cancel();
    _olderRetry = null;
    _visibleOldest = -1;
    // 临时员工的**落盘复查记账**同样是会话粒度：整表作废后重新进视角要能再拉一次
    // （跨会话不保留是硬不变量，别的会话的复查结果不该接着用）。
    _replayedSubagentIds.clear();
    // 展开组区间是**上一份窗口**的下标，换会话/agent 后不能用于淘汰钉住
    _expandedRunsKeep = const <MessageRange>[];
    // 定位用的展开目标同样是上一份窗口的产物
    _revealRunId = null;
    _windowKey = '';
  }

  /// 摘存窗口里**还没封口**的消息（流式中 / 工具在跑），按归属会话暂存。
  ///
  /// 消息对象是共享引用：摘出来后增量帧仍按 id 找得到它（见 [_detachedById]），
  /// 正文继续累积；重切回来由 [_restoreInFlight] 接回窗口。
  ///
  /// **两个来源**：主消息流窗口 + 临时员工过程（[SubagentTranscript]）。后者不再进
  /// 主消息流（数据面过滤），不从这里摘就会在切 agent / 整表重拉时整段丢。
  void _captureInFlight() {
    final String key = _windowKey.isNotEmpty
        ? _windowKey
        : '${widget.selectedAgent?.id ?? ''}::$_currentSessionId';
    final List<ChatMessage> live = <ChatMessage>[
      ..._feed.loadedList,
      ...SubagentTranscript.instance.messages,
    ]
        .where(
          (ChatMessage m) =>
              m.id.isNotEmpty && (m.isStreaming || m.toolRunning),
        )
        .toList(growable: false);
    if (live.isEmpty) return;
    final List<ChatMessage> merged =
        _inFlightByConversation.putIfAbsent(key, () => <ChatMessage>[]);
    for (final ChatMessage m in live) {
      if (merged.any((ChatMessage e) => e.id == m.id)) continue;
      merged.add(m);
    }
    while (merged.length > _inFlightCap) {
      merged.removeAt(0);
    }
  }

  /// 按 id 找**不在窗口里**的在途消息（id 全局唯一，跨会话查找安全）。
  ChatMessage? _detachedById(String id) {
    if (id.isEmpty || _inFlightByConversation.isEmpty) return null;
    for (final List<ChatMessage> list in _inFlightByConversation.values) {
      for (final ChatMessage m in list) {
        if (m.id == id) return m;
      }
    }
    return null;
  }

  /// 帧要更新的**活对象**：主消息流窗口 → 临时员工过程 → 在途缓冲。
  ///
  /// 三段的顺序就是它们的"新鲜度"：窗口里的行是当前会话的、过程里的是临时员工的、
  /// 缓冲里的是切走期间还没落库的。
  ChatMessage? _findLive(String id) =>
      _feed.byId(id) ??
      SubagentTranscript.instance.byId(id) ??
      _detachedById(id);

  /// 本端**已知的全部消息**（主消息流窗口 + 临时员工过程 + 在途缓冲）。
  ///
  /// 右栏详情按 id 同步快照时两个来源都要看：临时员工的行不在主消息流里，
  /// 只查窗口会让"点开它在跑的工具 ⇒ 详情页不跟着长"（计划 §3.4）。
  Iterable<ChatMessage> _knownMessages() sync* {
    yield* _feed.loadedList;
    yield* SubagentTranscript.instance.messages;
    for (final List<ChatMessage> list in _inFlightByConversation.values) {
      yield* list;
    }
  }

  /// 末尾页落地后：把仍然在途的缓冲消息接回窗口末尾（整键作废，不重复接）。
  ///
  /// 只接"还在写"的（isStreaming / toolRunning）；切换期间已收尾的那些核心已落库，
  /// 会随历史页一起回来（同 id 由 [MessageFeed.appendTail] 的去重口径兜底）。
  /// 若历史页里已经有同 id（封口落库赶在末尾页快照之前），同样以历史页为准。
  ///
  /// 临时员工的那几条接回**它自己的过程**（[SubagentTranscript.ingest]）——主消息流
  /// 里没有它们的行。
  void _restoreInFlight(String key) {
    final List<ChatMessage>? pending = _inFlightByConversation.remove(key);
    if (pending == null || pending.isEmpty) return;
    for (final ChatMessage m in pending) {
      if (!m.isStreaming && !m.toolRunning) continue;
      if (m.isSubagentMessage) {
        if (!SubagentTranscript.instance.has(m.id)) {
          SubagentTranscript.instance.ingest(m);
        }
        continue;
      }
      if (_feed.containsId(m.id)) continue;
      _feed.appendTail(m);
    }
  }

  /// 切 agent 时**预测**要显示的会话 id（并发发末尾页用）。
  ///
  /// 口径与会话列表选中口径一致：该 agent 上次浏览的会话 > 默认会话。预测错了也不要紧
  /// ——会话列表回来会整表作废（代次递增）并按真实会话重拉一次。
  String _predictedSessionId(Agent? agent) {
    final String agentId = agent?.id ?? '';
    if (agentId.isEmpty) return 'session_default';
    final String last = _lastSessionByAgent[agentId] ?? '';
    return last.isEmpty ? 'session_default' : last;
  }

  /// 从异常里取可读原因（`Exception:` / `ApiException:` 前缀剥掉，只留正文）。
  static String _readableError(Object error) {
    String text = error.toString().trim();
    for (final String prefix in <String>['Exception: ', 'ApiException: ']) {
      if (text.startsWith(prefix)) {
        text = text.substring(prefix.length).trim();
        break;
      }
    }
    return text.isEmpty ? '未知错误' : text;
  }

  /// 历史页失败态：原因 + 重试（替代欢迎空态，避免被读成"会话没了"）。
  Widget _buildHistoryError() {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Icon(Icons.cloud_off, size: 40, color: cs.error),
            const SizedBox(height: 12),
            Text(
              _historyError,
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 13, color: cs.onSurfaceVariant),
            ),
            const SizedBox(height: 12),
            FilledButton.tonalIcon(
              onPressed: () {
                setState(() {
                  _historyError = '';
                  _historyLoading = true;
                });
                unawaited(_loadHistory());
              },
              icon: const Icon(Icons.refresh, size: 18),
              label: const Text('重试'),
            ),
          ],
        ),
      ),
    );
  }

  /// 主消息流的**唯一**取页口（分页四种寻址都走它）。
  ///
  /// 为什么必须收口：主消息流固定 `view=main`（服务端排掉临时员工行），`total` /
  /// `offset` / `has_more` 与页面内容因此同源。任何一处漏带 `view` 就变成两套行集，
  /// 滑块分母与页面下标会互相矛盾（`docs/subagent-out-of-main-feed-plan.md` §8 R1）。
  static Future<HistoryPage> _fetchPage({
    required String agentId,
    required String sessionId,
    int limit = 0,
    String beforeId = '',
    int? from,
    String atId = '',
  }) =>
      ApiService.getConversationHistoryPage(
        agentId,
        sessionId: sessionId,
        limit: limit,
        beforeId: beforeId,
        from: from,
        atId: atId,
        mainOnly: true,
      );

  /// 末尾一段（首屏 / 重对齐）：同口径 `view=main`，见 [_fetchPage]。
  static Future<HistoryPage> _fetchTail(String agentId, String sessionId) =>
      ApiService.getConversationDisplayRows(
        agentId,
        sessionId: sessionId,
        mainOnly: true,
      );

  /// 末尾页：优先单元端点，端点不存在时回退显示行端点（只回退一次）。
  Future<({ConversationUnitPage? units, HistoryPage? raw})> _fetchTailAny(
    String agentId,
    String sessionId,
  ) async {
    if (_useUnits) {
      final ConversationUnitPage? units =
          await ApiService.getConversationUnits(
        agentId,
        sessionId: sessionId,
        limit: _unitInitialLimit,
        mainOnly: true,
      );
      if (units != null) return (units: units, raw: null);
      _useUnits = false;
    }
    final HistoryPage page = await _fetchTail(agentId, sessionId);
    return (units: null, raw: page);
  }
  static List<ChatMessage> _messageUnitsOf(ConversationUnitPage page) {
    final List<ChatMessage> out = <ChatMessage>[];
    for (final Map<String, dynamic> unit in page.units) {
      if ('${unit['kind'] ?? 'message'}' == 'run') continue;
      final Object? raw = unit['message'];
      if (raw is Map<dynamic, dynamic>) {
        out.add(ChatMessage.fromJson(Map<String, dynamic>.from(raw)));
      }
    }
    return out;
  }

  /// 单元 JSON → feed 行（最旧在前，`globalIndex = offset + 页内下标`）。
  static List<FeedRow> _unitRowsOf(ConversationUnitPage page) {
    final List<FeedRow> out = <FeedRow>[];
    for (int i = 0; i < page.units.length; i++) {
      final Map<String, dynamic> unit = page.units[i];
      final String kind = '${unit['kind'] ?? 'message'}';
      final int global = page.offset + i;
      if (kind == 'run') {
        final RunSummary run = RunSummary.fromJson(unit);
        out.add(FeedRow(
          message: null,
          globalIndex: global,
          run: run,
          unitId: run.runId,
          span: run.messageCount,
        ));
        continue;
      }
      final Object? raw = unit['message'];
      if (raw is! Map<dynamic, dynamic>) continue;
      final ChatMessage message =
          ChatMessage.fromJson(Map<String, dynamic>.from(raw));
      final String unitId = '${unit['unit_id'] ?? ''}';
      out.add(FeedRow(
        message: message,
        globalIndex: global,
        unitId: unitId.isEmpty ? 'msg:${message.id}' : unitId,
      ));
    }
    return out;
  }

  /// 按 run 单元**按需**拉组员（展开时调用；缓存挂在 [RunSummary] 上）。
  Future<void> _loadRunMembers(RunSummary run) async {
    if (run.membersLoading) return;
    final Agent? agent = widget.selectedAgent;
    if (agent == null) return;
    final String sessionId = _currentSessionId;
    final int epoch = _windowEpoch;
    run.membersLoading = true;
    run.membersError = '';
    if (mounted) {
      setState(() {
        _scrollRevision++;
      });
    }
    try {
      final ConversationRunPage? page = await ApiService.getRunMembers(
        agent.id,
        run.runId,
        sessionId: sessionId,
        offset: run.members.length,
        limit: 200,
        mainOnly: true,
      );
      if (!mounted || epoch != _windowEpoch) return;
      if (page == null) {
        run.membersError = '端点不支持';
        return;
      }
      final List<ChatMessage> next =
          page.members.map(ChatMessage.fromJson).toList(growable: false);
      run.members.addAll(next);
      run.membersTotal = page.total;
      run.membersHasMore = page.hasMore;
      run.membersLoaded = !page.hasMore;
      _replayGuard.sealAll(next.map((ChatMessage m) => m.id));
      setState(() {
        _scrollRevision++;
      });
    } catch (e) {
      if (mounted && epoch == _windowEpoch) {
        run.membersError = _readableError(e);
        setState(() {
          _scrollRevision++;
        });
      }
    } finally {
      run.membersLoading = false;
      if (mounted && epoch == _windowEpoch) {
        setState(() {
          _scrollRevision++;
        });
      }
    }
  }

  /// 目标消息落在某个 run 单元内部时，找出那个组并把组员拉进它的摘要（Task 4.4）。
  ///
  /// `at=` 返回的页面以目标单元为中心，但 run 摘要只带 seq 区间、不带组员 id：
  /// 按"离页中心最近"的顺序逐组翻组员页，命中即止。组员直接挂在 [RunSummary]
  /// 上（与展开时同一个缓存），列表随后展开即可看到目标行。
  ///
  /// 都没命中时退回页中心那个 run 的控制条（至少定位到组，不空跳）。
  Future<String?> _resolveRunForMessage(
    String agentId,
    String sessionId,
    int epoch,
    String id,
  ) async {
    final List<FeedRow> rows = List<FeedRow>.of(_feed.rows);
    if (rows.isEmpty) return null;
    final double center = (rows.length - 1) / 2;
    final List<({int index, RunSummary run})> runs =
        <({int index, RunSummary run})>[
      for (int i = 0; i < rows.length; i++)
        if (rows[i].run != null) (index: i, run: rows[i].run!),
    ]..sort(
        (a, b) =>
            (a.index - center).abs().compareTo((b.index - center).abs()),
      );
    final RunSummary? centerRun = rows[(rows.length - 1) ~/ 2].run;
    for (final ({int index, RunSummary run}) candidate in runs) {
      final RunSummary run = candidate.run;
      if (run.members.any((ChatMessage m) => m.id == id)) return run.runId;
      if (run.membersLoaded) continue;
      int offset = run.members.length;
      while (true) {
        final ConversationRunPage? page = await ApiService.getRunMembers(
          agentId,
          run.runId,
          sessionId: sessionId,
          offset: offset,
          limit: 200,
          mainOnly: true,
        );
        if (!mounted || epoch != _windowEpoch) return null;
        if (sessionId != _currentSessionId) return null;
        if (page == null) break;
        final List<ChatMessage> next =
            page.members.map(ChatMessage.fromJson).toList(growable: false);
        run.members.addAll(next);
        run.membersTotal = page.total;
        run.membersHasMore = page.hasMore;
        run.membersLoaded = !page.hasMore;
        _replayGuard.sealAll(next.map((ChatMessage m) => m.id));
        if (next.any((ChatMessage m) => m.id == id)) return run.runId;
        if (!page.hasMore || next.isEmpty) break;
        offset = run.members.length;
      }
    }
    return centerRun?.runId;
  }

  /// 从后端拉取当前 agent/会话的**显示行末尾段**，作为窗口的起点。
  ///
  /// 显示/详细两分（规格 §3.1.4）：列表端点回的是轻量显示行（preview + 小字段），
  /// 首屏只拉末尾 [kInitialDisplayRows] 条（整份会话一次拉满会让"贴底"从下标 0
  /// 顺序布局几千条真消息，主线程被占死）；更早段由窗口机制按**全局下标**补拉
  /// （见 [_onWindowChanged]），离得远的再淘汰回占位槽（[_evictFarSlots]）。
  /// 详细数据**不随列表回**，点卡片时按 id 即查详情端点（见 [DetailSelection.toggle]）。
  ///
  /// **取页只有一个出口**（[`_fetchPage`] / [`_fetchTail`]）：主消息流固定带
  /// `view=main`，服务端因此只回主 agent 自己的行（临时员工行进不了窗口，折叠组
  /// 不会被"看不见的行"切碎）。各处自己拼 query 就会漏带一处 ⇒ `total` 与页面
  /// 内容不同源，滑块/定位整段偏（`docs/subagent-out-of-main-feed-plan.md` R1）。
  Future<void> _loadHistory({String? sessionId}) async {
    final Agent? agent = widget.selectedAgent;
    if (agent == null) return;
    final String sid = sessionId ?? _currentSessionId;
    final int epoch = _windowEpoch;
    final String key = '${agent.id}::$sid';
    // 同一份末尾页不重复拉：在途的那一发会落到同一个窗口（代次相同）；
    // 已经装好的（并发预取先到 + 会话列表随后选中同一个会话）也不用再拉一遍。
    if (_tailInFlight != null &&
        _tailInFlight!.key == key &&
        _tailInFlight!.epoch == epoch) {
      return;
    }
    if (_tailApplied == key && _feed.isNotEmpty) return;
    _tailInFlight = (key: key, epoch: epoch);
    try {
      final ({ConversationUnitPage? units, HistoryPage? raw}) fetched =
          await _fetchTailAny(agent.id, sid);
      if (!mounted) return;
      // 窗口可能在等待期间被整表作废（切 agent / 切会话）：只认同一代 + 同一个 agent
      if (epoch != _windowEpoch) return;
      if (agent.id != (widget.selectedAgent?.id ?? '')) return;
      final ConversationUnitPage? units = fetched.units;
      final HistoryPage? page = fetched.raw;
      final List<ChatMessage> tail = units != null
          ? _messageUnitsOf(units)
          : page!.messages.map(ChatMessage.fromJson).toList(growable: false);
      final String? pendingScroll = _pendingScrollId;
      // 成功即摘掉上一轮的失败态（同一次 setState 由 _applyTailPage 承担）
      _historyError = '';
      _applyTailPage(
        page,
        tail,
        units: units,
        sessionId: sid,
        agent: agent,
      );
      // 临时员工的**入口列表**取自**落盘名册**（用户 2026-10-03）：它是权威来源，
      // 不随消息窗口的加载 / 淘汰抖动（见 [SubagentTranscript.setRoster]）。
      unawaited(_loadSubagentRoster(agent.id, sid, epoch: epoch));
      // 定位目标：历史加载完成后直接消费（面板会先把目标那一段拉回来）
      if (pendingScroll != null && pendingScroll.isNotEmpty) {
        _pendingScrollId = null;
        unawaited(_locateMessage(pendingScroll));
      }
    } catch (e) {
      // 失败必须可见：留原因给 MessageList 位置上的错误态（带重试），
      // 绝不退回"欢迎页"——那会被读成"会话没了"。
      if (mounted && epoch == _windowEpoch) {
        setState(() {
          _historyError = _readableError(e);
        });
      }
    } finally {
      if (_tailInFlight != null && _tailInFlight!.key == key) {
        _tailInFlight = null;
      }
      // 首屏加载态收尾：确实加载完（成功或失败）且窗口还是这一份时才摘掉——
      // 否则"加载中"会挂死，或者把新一代的加载提前摘掉（于是闪出空态）。
      if (mounted && epoch == _windowEpoch && _historyLoading) {
        setState(() => _historyLoading = false);
      }
    }
  }

  /// 拉一次该会话的**临时员工名册**（落盘那份）喂给 [SubagentTranscript]。
  ///
  /// 为什么单独拉：入口列表以前只能从"当前已加载的消息窗口"里猜，消息被淘汰
  /// （`lib/README.md` 不变量 19）就凭空消失（用户 2026-10-03：「选项经常会无端
  /// 变化」）。失败**不崩也不清空**：留一行可读日志，保留上一次名册（消息流那条路
  /// 仍然兜着观察到的 id），下次 `_loadHistory`（换会话 / 整表重拉 / 重连）会再试。
  Future<void> _loadSubagentRoster(
    String agentId,
    String sessionId, {
    required int epoch,
  }) async {
    try {
      final List<SubagentRosterEntry> roster = await ApiService.getSubagents(
        agentId,
        sessionId: sessionId,
      );
      if (!mounted) return;
      // 同一代 + 同一个 agent 才认（与末尾页同一套作废口径）
      if (epoch != _windowEpoch) return;
      if (agentId != (widget.selectedAgent?.id ?? '')) return;
      SubagentTranscript.instance.setRoster(roster);
    } catch (e) {
      // 降级：入口退回"消息流里观察到的"那一份，不静默到看不见
      debugPrint('临时员工名册拉取失败（$agentId/$sessionId）：$e');
    }
  }

  /// 把一份**末尾页**装进窗口（首屏 / 重载末尾一段共用）。
  ///
  /// 窗口里只留这一页（[MessageFeed.resetTail]）：于是"回到最新"是确定性的——
  /// 反向列表的 `pixels = 0` 就是最新端，不靠任何高度估算。
  void _applyTailPage(
    HistoryPage? page,
    List<ChatMessage> tail, {
    ConversationUnitPage? units,
    required String sessionId,
    required Agent agent,
  }) {
    setState(() {
      if (units != null) {
        _feed.resetTailUnits(
          offset: units.offset,
          total: units.total,
          units: _unitRowsOf(units),
          hasMore: units.hasMore,
        );
      } else {
        _feed.resetTail(
          offset: page!.offset,
          total: page.total,
          messages: tail,
          hasMore: page.hasMore,
        );
      }
      _olderFailures = 0;
      _olderRetry?.cancel();
      _olderRetry = null;
      // 这份末尾页现在就在窗口里：记账，供"并发预取 + 会话列表随后选中同一会话"时
      // 免掉第二次拉取（见 [_loadHistory]）；窗口归属一并记下（_captureInFlight 用）
      _tailApplied = '${agent.id}::$sessionId';
      _windowKey = '${agent.id}::$sessionId';
      _loadingOlder = false;
      _visibleOldest = -1;
      // 这批是**已关闭的段**（核心"段关闭即落库"）：全部封口——重播的
      // msg_start / msg_chunk 不许再长出第二条气泡。**累加**封口而不是替换：
      // 窗口只热视口附近，被淘汰的那些 id 也要认得出来（见 _hasMessage）。
      _replayGuard.sealAll(tail.map((ChatMessage m) => m.id));
      // 在途段接回窗口（切走时摘下的流式思考/正文/工具卡，见 _captureInFlight）
      _restoreInFlight('${agent.id}::$sessionId');
      // 历史整批重建 = 跳到最新端（`resetTail` 已经递增了一次跳底 token，
      // 这里只负责让列表重建）。
      _scrollRevision++;
      // 临时员工的"过程分栏"再不从窗口抄了：它们的行不在主消息流里，
      // 由实时帧直接落进 [SubagentTranscript]（见 WS 各分支）。
    });
    // 热重启恢复（计划 §4.5-3）：末尾页落地后按锚点走一次既有 `at=` 定位。
    // 不带高亮动画、不贴底（目标已在视口里时**不移动视口**，见 MessageList）。
    final String anchor = _pendingRestoreAnchor;
    _pendingRestoreAnchor = '';
    if (anchor.isNotEmpty) {
      if (_feed.containsId(anchor)) {
        setState(() {
          _revealRunId = null;
          _scrollToMessageId = anchor;
          _scrollToRevision++;
        });
      } else {
        unawaited(_locateMessage(anchor));
      }
    }
    // 上下文长度读数：显示行**不带 usage**（核心 `displayRowToJson` 恒为 null），
    // 所以这里扫窗口文本行是扫不到的——按最后一条主 agent 文本消息的**详情**补齐
    // （一次即查；已有缓存 / 实时帧读数的会话直接跳过）。用户 2026-11-23：
    // 「切会话 / agent 时用量统计数据就消失了」。
    unawaited(
      _restoreUsageFromDetail(
        agent: agent,
        sessionId: sessionId,
        tail: tail,
      ),
    );
  }

  /// 补齐「上下文长度」读数（切会话 / agent 后历史里没有 usage 的兜底）。
  ///
  /// 为什么不能扫显示行：[displayRowToJson] 明确把 `usage` 置 null（详细数据按 id
  /// 即查），历史页里永远读不到 token 数；以前这里扫窗口等于白扫，切一次会话统计条
  /// 就变「暂无数据」，直到下一次实时帧才恢复。
  ///
  /// 取**最后一条主 agent 的文本段**（最终回复挂 usage；临时员工与工具卡片跳过），
  /// 发一次 `getMessageDetail`。详情也没有 usage（老数据）时退到账本里最近一次
  /// `turn` 调用的输入长度（只有输入、没有分母，统计条降级显示，仍比"消失"有用）。
  Future<void> _restoreUsageFromDetail({
    required Agent agent,
    required String sessionId,
    required List<ChatMessage> tail,
  }) async {
    final String key = '${agent.id}::$sessionId';
    if (_usageByAgent.containsKey(key)) return;
    String? messageId;
    for (final ChatMessage m in tail.reversed) {
      if (m.isSubagentMessage) continue;
      if (m.role != 'agent' || m.kind != 'text' || m.id.isEmpty) continue;
      messageId = m.id;
      break;
    }
    final int epoch = _windowEpoch;
    if (messageId != null) {
      try {
        final Map<String, dynamic> detail = await ApiService.getMessageDetail(
          agent.id,
          messageId,
          sessionId: sessionId,
        );
        if (!_isStillShowing(epoch, agent.id, sessionId)) return;
        final Map<String, dynamic>? usage =
            (detail['usage'] as Map<dynamic, dynamic>?)?.map(
          (dynamic k, dynamic v) => MapEntry(k.toString(), v),
        );
        if (usage != null && usage.isNotEmpty) {
          setState(() => _usageByAgent[key] = usage);
          return;
        }
      } catch (_) {
        // 详情拉不到就继续走账本兜底；读数补齐失败不该打扰用户。
      }
    }
    final UsageHistoryRead read = await UsageLogFiles.readRecent(
      agentId: agent.id,
      sessionId: sessionId,
      lines: UsageLogFiles.defaultLines,
    );
    if (!_isStillShowing(epoch, agent.id, sessionId)) return;
    if (!read.ok || _usageByAgent.containsKey(key)) return;
    for (final UsageCallView call in read.calls.reversed) {
      if (call.source != 'turn' || call.estimated) continue;
      if (call.promptTokens <= 0) continue;
      setState(() {
        _usageByAgent[key] = <String, dynamic>{
          'prompt_tokens': call.promptTokens,
          'completion_tokens': call.completionTokens,
          'total_tokens': call.totalTokens,
        };
      });
      return;
    }
  }

  /// 读数回包是否还属于当前这一屏（代次 + agent + 会话三重校验）。
  bool _isStillShowing(int epoch, String agentId, String sessionId) {
    if (!mounted) return false;
    if (epoch != _windowEpoch) return false;
    if (agentId != (widget.selectedAgent?.id ?? '')) return false;
    return sessionId == _currentSessionId;
  }

  /// 「回到底部」= **重载末尾一段**（用户 2026-10-04：「回到底部按钮直接重载入历史」）。
  ///
  /// 为什么不滚到"估算的底部"：窗口里没加载的那一段每格都是占位高度，底在哪本来就
  /// 只是估算；重载末尾一页 = 把窗口换成一份**确定**的内容，落点必然是最新消息。
  Future<void> _reloadTail() async {
    final Agent? agent = widget.selectedAgent;
    if (agent == null) return;
    final String sessionId = _currentSessionId;
    final int epoch = _windowEpoch;
    try {
      final ({ConversationUnitPage? units, HistoryPage? raw}) fetched =
          await _fetchTailAny(agent.id, sessionId);
      if (!mounted || epoch != _windowEpoch) return;
      if (sessionId != _currentSessionId) return;
      final ConversationUnitPage? units = fetched.units;
      final HistoryPage? page = fetched.raw;
      _applyTailPage(
        page,
        units != null
            ? _messageUnitsOf(units)
            : page!.messages
                .map(ChatMessage.fromJson)
                .toList(growable: false),
        units: units,
        sessionId: sessionId,
        agent: agent,
      );
    } catch (e) {
      // 拉不到也让列表退回"贴底"：总比把用户按在一个不动的地方强
      if (!mounted) return;
      setState(() {
        _feed.requestJumpToNewest();
        _scrollRevision++;
      });
    }
  }

  /// 列表把**视口坐标**报过来（每帧都可能报；全局下标）。
  ///
  /// 新模型里这里**不补缺口**：更旧的页由末尾哨兵触发（[_loadOlder]），坐标只用于
  /// 旧侧裁剪（[_scheduleTrim]）与排障。滚动中反复触发是廉价的（只记字段）。
  void _onWindowChanged(int first, int last, int rendered) {
    if (first < 0 || last < first) return;
    // 首屏/切换期间窗口还没就位：这份坐标是上一份内容的残留，一律不作数
    if (_historyLoading) return;
    _visibleOldest = first;
    _scheduleTrim();
    // 「该补页了」的判据**不在这里**（S6 / D3-A）：只有列表知道视口里还剩多少像素，
    // 它按"更旧侧可滚余量 <1.5 屏"请求补页（`MessageList._considerPrefetchOlder`）。
    // 这里只做坐标记账与旧侧裁剪——同一件事不留两套判据。
  }

  /// 更旧的一页（`before=` 单链，用户 2026-11-22 路线 2）。
  ///
  /// 触发点两个：列表的**像素预取**（可滚余量 <1.5 屏，主）与末尾哨兵（兜底）。
  ///
  /// 失败**不整窗重载、不跳底**（S6 / 因素 2-01）：保留当前窗口，在最旧端记一笔
  /// 缺口 ⇒ 列表画一行"缺页占位"，这里按退避重试。旧实现接不上时先 `at=` 自愈、
  /// 再失败就 `_reloadTail()` —— 那会把正读到历史深处的用户一把甩回底部。
  Future<void> _loadOlder() async {
    final Agent? agent = widget.selectedAgent;
    if (agent == null || _historyLoading || _loadingOlder) return;
    if (!_feed.hasOlder) return;
    final String sessionId = _currentSessionId;
    final int epoch = _windowEpoch;
    if (_feed.unitMode) {
      await _loadOlderUnits(agent, sessionId, epoch);
      return;
    }
    final String beforeId = _feed.rows.last.message?.id ?? '';
    if (beforeId.isEmpty) return;
    _loadingOlder = true;
    if (mounted) setState(() {});
    try {
      final HistoryPage page = await _fetchPage(
        agentId: agent.id,
        sessionId: sessionId,
        beforeId: beforeId,
        limit: _historyPageSize,
      );
      if (!mounted || epoch != _windowEpoch) return;
      if (agent.id != (widget.selectedAgent?.id ?? '')) return;
      if (sessionId != _currentSessionId) return;
      final List<ChatMessage> messages =
          page.messages.map(ChatMessage.fromJson).toList(growable: false);
      final bool ok = _feed.appendOlder(
        offset: page.offset,
        total: page.total,
        messages: messages,
        hasMore: page.hasMore,
      );
      if (!ok) {
        _noteOlderGap();
        return;
      }
      _olderFailures = 0;
      _olderRetry?.cancel();
      _olderRetry = null;
      _replayGuard.sealAll(messages.map((ChatMessage m) => m.id));
      setState(() {
        _scrollRevision++;
      });
    } catch (_) {
      if (mounted && epoch == _windowEpoch) _noteOlderGap();
    } finally {
      _loadingOlder = false;
      if (mounted) setState(() {});
    }
  }

  /// unit 模式的向上补页：`before=` 用最旧**单元** id（不再用消息 id）。
  Future<void> _loadOlderUnits(
    Agent agent,
    String sessionId,
    int epoch,
  ) async {
    final String before = _feed.oldestUnitId;
    if (before.isEmpty) return;
    _loadingOlder = true;
    if (mounted) setState(() {});
    try {
      final ConversationUnitPage? page = await ApiService.getConversationUnits(
        agent.id,
        sessionId: sessionId,
        before: before,
        limit: _historyPageSize,
        mainOnly: true,
      );
      if (!mounted || epoch != _windowEpoch) return;
      if (agent.id != (widget.selectedAgent?.id ?? '')) return;
      if (sessionId != _currentSessionId) return;
      if (page == null) {
        _useUnits = false;
        _noteOlderGap();
        return;
      }
      final List<FeedRow> units = _unitRowsOf(page);
      final bool ok = _feed.appendOlderUnits(
        offset: page.offset,
        total: page.total,
        units: units,
        hasMore: page.hasMore,
      );
      if (!ok) {
        _noteOlderGap();
        return;
      }
      _olderFailures = 0;
      _olderRetry?.cancel();
      _olderRetry = null;
      _replayGuard.sealAll(
        units
            .map((FeedRow row) => row.message?.id ?? '')
            .where((String id) => id.isNotEmpty),
      );
      setState(() {
        _scrollRevision++;
      });
    } catch (_) {
      if (mounted && epoch == _windowEpoch) _noteOlderGap();
    } finally {
      _loadingOlder = false;
      if (mounted) setState(() {});
    }
  }

  /// 补页失败：**保留窗口**，只记缺口 + 排一次退避重试（不重载、不跳底）。
  void _noteOlderGap() {
    _feed.markGap();
    _olderFailures++;
    _olderRetry?.cancel();
    int delay = 1000;
    for (int i = 1; i < _olderFailures && delay < 30000; i++) {
      delay *= 2;
    }
    if (delay > 30000) delay = 30000;
    _olderRetry = Timer(Duration(milliseconds: delay), () {
      if (!mounted || !_feed.hasGap) return;
      unawaited(_loadOlder());
    });
    if (mounted) setState(() {});
  }

  /// 滑块拖到**窗口外**的全局下标：用 `from=` 取目标那一页，重锚后再按 id 定位。
  ///
  /// 定位是"一次性跳转"：窗口换成目标页（目标是最旧端 ⇒ 落在视口顶部），
  /// 不贴底；回到最新由「回到底部」重载末尾一段。
  Future<void> _seekOutside(int global) async {
    final Agent? agent = widget.selectedAgent;
    if (agent == null) return;
    final String sessionId = _currentSessionId;
    final int epoch = _windowEpoch;
    try {
      if (_useUnits) {
        final ConversationUnitPage? units =
            await ApiService.getConversationUnits(
          agent.id,
          sessionId: sessionId,
          from: global,
          limit: _historyPageSize,
          mainOnly: true,
        );
        if (!mounted || epoch != _windowEpoch) return;
        if (sessionId != _currentSessionId) return;
        if (units == null) {
          _useUnits = false;
        } else {
          final List<FeedRow> rows = _unitRowsOf(units);
          if (rows.isEmpty) return;
          setState(() {
            _feed.resetAroundUnits(
              offset: units.offset,
              total: units.total,
              units: rows,
              hasMore: units.hasMore,
            );
            _replayGuard.sealAll(
              rows
                  .map((FeedRow row) => row.message?.id ?? '')
                  .where((String mid) => mid.isNotEmpty),
            );
            _scrollRevision++;
          });
          return;
        }
      }
      final HistoryPage page = await _fetchPage(
        agentId: agent.id,
        sessionId: sessionId,
        from: global,
        limit: _historyPageSize,
      );
      if (!mounted || epoch != _windowEpoch) return;
      if (sessionId != _currentSessionId) return;
      final List<ChatMessage> messages =
          page.messages.map(ChatMessage.fromJson).toList(growable: false);
      if (messages.isEmpty) return;
      final int local = global - page.offset;
      final String targetId =
          local >= 0 && local < messages.length ? messages[local].id : '';
      setState(() {
        _feed.resetAround(
          offset: page.offset,
          total: page.total,
          messages: messages,
          hasMore: page.hasMore,
        );
        _replayGuard.sealAll(messages.map((ChatMessage m) => m.id));
          _scrollRevision++;
        if (targetId.isNotEmpty) {
          _revealRunId = null;
          _scrollToMessageId = targetId;
          _scrollToRevision++;
        }
      });
    } catch (_) {
      // 拉不到就停在原地（下一次拖动再试）
    }
  }

  /// "裁剪"是否已排到帧后（同帧去重）。
  bool _trimScheduled = false;

  /// 把旧侧裁剪排到帧后：它只删**视口上方**的行，不改变任何可见行的位置。
  void _scheduleTrim() {
    if (_trimScheduled) return;
    _trimScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _trimScheduled = false;
      if (!mounted) return;
      _trimFeed();
    });
  }

  /// 限制缓存长度（"仅缓存窗口附近的消息"）。
  ///
  /// 只裁**更旧**的一端（视口上方 → 零位移）；视口外多留 [kMessageWindowRadius] 行。
  /// 展开中的折叠组整段钉住：裁进组内会切掉组边界，展开态丢失、整组塌回一行。
  void _trimFeed() {
    if (_visibleOldest < 0) return;
    final int newest = _feed.newestIndex;
    if (newest < 0) return;
    // 视口最旧一条之外再多留一页；展开中的组整段钉住（取组的**最旧**端，不能被裁）
    int keepGlobal = _visibleOldest - kMessageWindowRadius;
    for (final MessageRange run in _expandedRunsKeep) {
      if (run.from < keepGlobal) keepGlobal = run.from;
    }
    if (keepGlobal < 0) keepGlobal = 0;
    if (keepGlobal > newest) keepGlobal = newest;
    int keepRows = newest - keepGlobal + 1;
    // unit 模式：真正执行窗口的**硬上限**（单元数）；视口附近的都保留。
    if (_feed.unitMode && keepRows > kMessageFeedMaxUnits) {
      keepRows = kMessageFeedMaxUnits;
    }
    final int removed = _feed.trimOlder(keepRows);
    if (removed == 0) return;
    setState(() {
      _scrollRevision++;
    });
    SubagentTranscript.instance.sync(_feed.loadedList);
  }

  /// 定位到某条消息：它不在窗口里（早被淘汰 / 还没加载过）就先把它那一页拉回来
  /// （核心的 `at=` 寻址），再驱动列表滚动定位。
  Future<void> _locateMessage(String id) async {
    final Agent? agent = widget.selectedAgent;
    if (agent == null) return;
    final String sessionId = _currentSessionId;
    final int epoch = _windowEpoch;
    if (!_feed.containsId(id)) {
      try {
        if (_useUnits) {
          final ConversationUnitPage? units =
              await ApiService.getConversationUnits(
            agent.id,
            sessionId: sessionId,
            atId: id,
            limit: _historyPageSize,
            mainOnly: true,
          );
          if (!mounted || epoch != _windowEpoch) return;
          if (sessionId != _currentSessionId) return;
          if (units == null) {
            _useUnits = false;
          } else {
            final List<FeedRow> rows = _unitRowsOf(units);
            setState(() {
              _feed.resetAroundUnits(
                offset: units.offset,
                total: units.total,
                units: rows,
                hasMore: units.hasMore,
              );
              _replayGuard.sealAll(
                rows
                    .map((FeedRow row) => row.message?.id ?? '')
                    .where((String mid) => mid.isNotEmpty),
              );
              _scrollRevision++;
            });
            if (!mounted) return;
            // 目标若是普通消息单元，直接定位；否则它落在某个 run 内部——先把
            // 那个组的组员拉到摘要上（`at=` 只回摘要），再让列表展开 + 定位。
            String? reveal;
            if (!_feed.containsId(id)) {
              reveal = await _resolveRunForMessage(
                agent.id,
                sessionId,
                epoch,
                id,
              );
              if (!mounted || epoch != _windowEpoch) return;
              if (sessionId != _currentSessionId) return;
            }
            setState(() {
              _revealRunId = reveal;
              _scrollToMessageId = id;
              _scrollToRevision++;
            });
            return;
          }
        }
        final HistoryPage page = await _fetchPage(
          agentId: agent.id,
          sessionId: sessionId,
          atId: id,
          limit: _historyPageSize,
        );
        if (!mounted || epoch != _windowEpoch) return;
        if (sessionId != _currentSessionId) return;
        final List<ChatMessage> messages = page.messages
            .map(ChatMessage.fromJson)
            .toList(growable: false);
        setState(() {
          // 定位是"一次性跳转"：窗口直接换成含目标的那一段（`at=` 以目标居中），
          // 不贴底——列表随后按 id 定位到那一行。
          _feed.resetAround(
            offset: page.offset,
            total: page.total,
            messages: messages,
            hasMore: page.hasMore,
          );
          _replayGuard.sealAll(messages.map((ChatMessage m) => m.id));
              _scrollRevision++;
        });
      } catch (e) {
        return;
      }
    }
    if (!mounted) return;
    setState(() {
      _revealRunId = null;
      _scrollToMessageId = id;
      _scrollToRevision++;
    });
  }

  /// 按工具名判定其影响的工作空间区域，决定右栏哪些 tab 需要增量刷新。
  ///
  /// 只读/会话管理/子代理分发等不变更文件与规范状态的工具返回空集，
  /// 避免每次工具结束右栏都会闪一下；其余未知工具保守归为文件区。
  Set<WorkspaceArea> _areasForToolName(String name) {
    switch (name) {
      case 'write':
      case 'edit':
        return {WorkspaceArea.files};
      case 'set_todo_list':
        return {WorkspaceArea.todo};
      case 'terminal':
        // 终端可能写文件，也可能执行 git 命令
        return {WorkspaceArea.files, WorkspaceArea.git};
      case 'read':
      case 'view':
      case 'cat':
      case 'show':
      case 'list':
      case 'search':
      case 'grep':
      case 'ask_user_question':
      case 'team':
        return {};
      default:
        if (name.startsWith('session_') ||
            name.startsWith('tool_') ||
            name.startsWith('member_') ||
            name.startsWith('help_') ||
            name.startsWith('web_') ||
            name.startsWith('mcp_')) {
          return {};
        }
        // 未知工具保守视为可能改文件
        return {WorkspaceArea.files};
    }
  }

  /// 建立 WebSocket 连接
  Future<void> _connectWebSocket() async {
    if (_wsConnected) return;
    final String? token = ApiService.token;
    if (token == null || token.isEmpty) return;
    _wsConnected = true;
    _webSocket.connect(token);
    // 连接建立后会同步触发 onConnectionChange(true)（见 initState）：
    // 在其中对"已注册且启用"的 team 恢复执行器注册，未激活的 team 不注册
  }

  /// 处理后端推送的消息
  ///
  /// 文本消息按段渲染：`msg_start` 创建、`msg_chunk` 追加、`msg_end` 结束。
  /// 工具调用按卡片渲染：`tool_start` 创建、`tool_end` 更新结果。
  /// 另处理 `agent_status`（working/idle）、`ask_user_question`（提问卡片）、
  /// `msg_usage`（token 用量）。
  void _handleIncomingMessage(Map<String, dynamic> data) {
    if (!mounted) return;
    final String? type = data['type'] as String?;

    // L-09 / E2E-04：领域事件站发来 `reset`（重连后新通道 seq 归零）或 `lagged`
    // （队列溢出丢过帧）⇒ **先拉快照再对齐**。快照复用会话详情 REST（tree.agent 承接），
    // 整表重载；否则断线期间/溢出期间的增量永远补不回来（表现为缺字或重复段落）。
    if (type == 'station_resync') {
      if (widget.selectedAgent == null) return;
      // 增量断过 ⇒ 运行态与工具卡片都可能断过：两者一起按真值重对齐。
      unawaited(_realign('事件站 ${data['state']}'));
      return;
    }

    // 插件生命周期广播（`plugin.state` → `plugin_state`）：tree.agent 重启时，
    // 重启窗口里发出的 `tool_end` / `agent_status` 可能一条都没到 UI（旧一世已经
    // 没了、新一世的事件站订阅还没接上）⇒ 用「进入了某阶段」这个信号自愈一次。
    if (type == 'plugin_state') {
      final String pluginId = (data['plugin_id'] ?? '').toString();
      final String lifecycle = (data['lifecycle'] ?? '').toString();
      if (pluginId == _agentPluginId &&
          (lifecycle == 'restarting' || lifecycle == 'ready')) {
        unawaited(_realign('tree.agent $lifecycle'));
      }
      return;
    }

    // 核心对非法 / 已移除的上行帧会回 `error` 帧（如 A5 后的 `user_message`）。
    // 以前这里没有分支 ⇒ 拒绝被静默吞掉，用户只看到「发出去了、没反应」。
    if (type == 'error') {
      final Object? payload = data['data'];
      final String text = payload is Map
          ? (payload['message'] ?? payload['error'] ?? '').toString()
          : '';
      _toast(text.isEmpty ? '核心拒绝了本次请求' : text);
      return;
    }

    // 账本会在**没有对话帧**的时刻增长：压缩那两路（内置 `compact` / 插件中转经执行站
    // `llm.call`）都是核心内部或**插件进程**发起的调用，只写 `usage.jsonl`、不发对话帧。
    // `llm_hidden` 系统提示帧（"上下文已压缩（来源：…）"这类，自动与手动压缩都会来）
    // 就是"发生了帧之外的事"的权威信号 ⇒ 让右栏「LLM 调用」窗重读一次账本尾部。
    if (_isLlmHiddenFrame(data)) _notifyUsageChanged();

    if (type == 'msg_start') {
      if (!_isForCurrentAgent(data) || !_isForCurrentSession(data)) return;
      final ChatMessage message = ChatMessage(
        id: data['id'] as String? ?? '',
        role: 'agent',
        content: '',
        timestamp: DateTime.now(),
        isStreaming: true,
        kind: data['kind'] as String? ?? 'text',
        // 寻址坐标：点开即查详情端点要按 (agent, 会话, id) 定位（F3 显示/详细两分）
        agentId: (data['agent_id'] as String?) ?? widget.selectedAgent?.id ?? '',
        sessionId: (data['session_id'] as String?) ?? _currentSessionId,
        // 临时员工的话：打标显示在它名下（agent_id 仍是会话主人，过滤口径不变）
        subagentId: data['subagent_id'] as String? ?? '',
        subagentName: data['subagent_name'] as String? ?? '',
        subagentParentId: data['subagent_parent_id'] as String? ?? '',
        subagentLevel: (data['subagent_level'] as num?)?.toInt() ?? 0,
      );
      if (message.id.isEmpty) return;
      // 重播去重：同 id 已经在列表里（历史终稿 / 本端已在流式）⇒ 不再建第二条。
      // 否则同一个 id 会出现两个气泡，后续增量只打进第一条，第二条永久空转。
      if (!_replayGuard.shouldCreateMessage(
        id: message.id,
        exists: _hasMessage(message.id),
      )) {
        debugPrint('[消息] 忽略重播的 msg_start（同 id 已存在）: ${message.id}');
        return;
      }
      // 临时员工的行不进主消息流（数据面已经过滤掉，窗口里没有它们的位置）：
      // 直接落进它自己的过程分栏，那边按 id 找得到同一对象。
      if (message.isSubagentMessage) {
        SubagentTranscript.instance.ingest(message);
        return;
      }
      setState(() {
        _feed.appendTail(message);
        _scrollRevision++;
        // 流式新增：平滑滚动跟随（历史整批重载才走直达底部）
        });
    } else if (type == 'msg_chunk') {
      final String id = (data['id'] as String?) ?? '';
      // 在途段被摘在缓冲里（用户切去了别的 agent/会话）：id 全局唯一，按 id 直达，
      // **不受会话过滤影响**——否则这段正文就永远缺这一截（重切回来只剩半截话）。
      // 临时员工的段同理：它的对象在过程分栏里（[_findLive] 的第二站）。
      final ChatMessage? detached = _detachedById(id);
      final ChatMessage? inTranscript = SubagentTranscript.instance.byId(id);
      if (detached == null && inTranscript == null && !_isForCurrentSession(data)) {
        return;
      }
      final String chunk = (data['chunk'] as String?) ?? '';
      final bool inFeed = _feed.containsId(id);
      // 单调序号（M9 去重判据）：新核心给每条 msg_chunk 带同一 id 内严格递增的
      // seq（缺字段 = 老核心 ⇒ null = 未知，退回 id 级判据），见 WsStreamSeq。
      final int? seq = WsStreamSeq.of(data);
      final bool exists = inFeed || inTranscript != null || detached != null;
      // 重播去重：已封口的 id（历史终稿 / 已 msg_end）不再追加；序号不大于已消费
      // 水位的增量 = 已经渲染过的同一片段被重播（断线补发重播的主要形态）；
      // 既不在列表也不在缓冲的孤立增量同样丢弃（既有行为）。
      if (!_replayGuard.shouldAppendChunk(
        id: id,
        exists: exists,
        seq: seq,
      )) {
        debugPrint(
          '[消息] 丢弃增量（'
          '${_replayGuard.describe(id: id, exists: exists, seq: seq)}）: $id',
        );
        return;
      }
      // R7（流式局部重建）：**不再整面板 setState**——正文原地写进消息对象
      // （[ChatMessage.appendContent] 递增 contentVersion），气泡 / 思考行各自
      // 监听它只重画自己这一张卡。一条增量顶起整棵列表重建 = 真机"卡顿"的主因。
      // 窗口里的行交给 [MessageFeed.appendChunk]：阅读模式且这一行在视口下方时
      // 它会先把增量记进缓冲（冻结尾巴），避免把用户正在读的那一段顶走。
      if (!_feed.appendChunk(id, chunk)) {
        if (inTranscript != null) {
          // 临时员工的段：正文原地长在过程分栏里的那个对象上，长完通知一次
          inTranscript.appendContent(chunk);
          SubagentTranscript.instance.touch();
        } else {
          detached?.appendContent(chunk);
        }
      }
      // 右栏详情快照原先靠这次 setState 的 build 帧后刷新（见 build 里的
      // DetailSelection.refresh）；现在没有 build 了，增量帧自己排一次（同帧去重）。
      if (!_detailRefreshScheduled) {
        _detailRefreshScheduled = true;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          _detailRefreshScheduled = false;
          if (mounted) DetailSelection.instance.refresh(_knownMessages());
        });
      }
      // 判据与记账成对：**放行的这一帧**就是"已消费到的高水位"。放在真正写入
      // 之后，保证水位只描述"正文里确实有的内容"。
      _replayGuard.markConsumed(id: id, seq: seq);
    } else if (type == 'msg_end') {
      final String id = (data['id'] as String?) ?? '';
      // 在途段在用户切走期间收尾：写回缓冲对象（收尾后不再被 [_restoreInFlight]
      // 接回，正文以核心落库的历史页为准）。
      final ChatMessage? detached = _detachedById(id);
      if (detached == null && !_isForCurrentSession(data)) return;
      // 段关闭即封口：核心保证 msg_end 之前已 flush 全部增量（帧序有保证），
      // 此后该 id 的正文即终稿 ⇒ 再来 msg_chunk 一律是重播。
      _replayGuard.seal(id);
      // msg_end 的 seq 是**封口水位**（本段最后一条增量帧的序号，老核心不带）。
      // ① 把水位一并推进：即使封口集合被历史整批重建清掉，更老的重播帧仍被挡住；
      // ② 位次对不上 = 断线期间确实丢了增量帧（补发队列溢出 / 连接异常），
      //    显式记一笔——正文补不回来，但绝不静默。
      final int? sealSeq = WsStreamSeq.of(data);
      if (sealSeq != null) {
        final int consumed = _replayGuard.lastConsumedSeq(id) ?? -1;
        if (consumed != sealSeq) {
          debugPrint(
            '[消息] 段封口水位 $sealSeq，本端已消费 $consumed（差 '
            '${sealSeq - consumed} 帧，断线期间丢失的增量）: $id',
          );
        }
        _replayGuard.markConsumed(id: id, seq: sealSeq);
      }
      final ChatMessage? inTranscript = SubagentTranscript.instance.byId(id);
      final ChatMessage? target = _findLive(id);
      if (target != null) {
        final Map<String, dynamic>? usage =
            (data['usage'] as Map<String, dynamic>?)?.cast<String, dynamic>();
        setState(() {
          target.isStreaming = false;
          target.usage = usage;
          _scrollRevision++;
              if (usage != null) {
            _recordUsage(data, usage);
          }
        });
        // 临时员工的段收尾：过程分栏里的对象已原地改完，通知一次
        if (identical(target, inTranscript)) {
          SubagentTranscript.instance.touch();
        }
      }
    } else if (type == 'msg_usage') {
      if (!_isForCurrentSession(data)) return;
      final String id = (data['id'] as String?) ?? '';
      final Map<String, dynamic>? usage =
          (data['usage'] as Map<String, dynamic>?)?.cast<String, dynamic>();
      final ChatMessage? row = _findLive(id);
      if (row != null) {
        setState(() {
          row.usage = usage;
          if (usage != null) {
            _recordUsage(data, usage);
          }
        });
      } else if (usage != null) {
        // 会话粒度推进：工具循环中推送的 usage 没有对应文本消息（id 是工具卡片），
        // 仍要记录，使上下文统计持续更新
        _recordUsage(data, usage);
        if (mounted) setState(() {});
      }
    } else if (type == 'tool_start') {
      if (!_isForCurrentAgent(data) || !_isForCurrentSession(data)) return;
      final String id = (data['id'] as String?) ?? '';
      if (id.isEmpty) return;
      // 重播去重：同一工具卡片 id 已有卡片时不再新建（重播帧的 tool_end 会照旧
      // 填到既有卡片上，是幂等的）。
      if (!_replayGuard.shouldCreateMessage(
        id: id,
        exists: _indexOfMessage(id) >= 0 ||
            SubagentTranscript.instance.has(id) ||
            _detachedById(id) != null,
      )) {
        debugPrint('[消息] 忽略重播的 tool_start（同 id 已存在）: $id');
        return;
      }
      final Map<String, dynamic>? args =
          (data['arguments'] as Map<String, dynamic>?)?.cast<String, dynamic>();
      final ChatMessage toolMsg = ChatMessage(
        id: id,
        role: 'agent',
        content: '',
        timestamp: DateTime.now(),
        kind: 'tool',
        toolName: (data['name'] as String?) ?? '',
        toolArguments: args,
        toolRunning: true,
        // 寻址坐标：点开即查详情端点要按 (agent, 会话, id) 定位（F3 显示/详细两分）
        agentId: (data['agent_id'] as String?) ?? widget.selectedAgent?.id ?? '',
        sessionId: (data['session_id'] as String?) ?? _currentSessionId,
        // 临时员工调的工具也打标：一行式消息流里能看出这一步是谁干的
        subagentId: data['subagent_id'] as String? ?? '',
        subagentName: data['subagent_name'] as String? ?? '',
        subagentParentId: data['subagent_parent_id'] as String? ?? '',
        subagentLevel: (data['subagent_level'] as num?)?.toInt() ?? 0,
      );
      // 临时员工调的工具：不进主消息流（窗口里没有它的行），直接进它自己的过程分栏
      if (toolMsg.isSubagentMessage) {
        SubagentTranscript.instance.ingest(toolMsg);
      } else {
        setState(() {
          _feed.appendTail(toolMsg);
          _scrollRevision++;
          });
      }
      // 工具开始执行 ⇒ 核心登记表多了一条：右栏「正在执行的 tool」页要重拉。
      // 不能只在 tool_end 通知：卡住的工具**永远等不到** tool_end（那正是要看的场景）。
      WorkspaceRefreshService.instance.notifyWorkspaceChanged(
        const <WorkspaceArea>[WorkspaceArea.toolRuns],
      );
    } else if (type == 'tool_end') {
      final String id = (data['id'] as String?) ?? '';
      // 在跑的工具卡在用户切走期间结束：结果写回缓冲对象（重切回来时已落库，
      // 随历史页回来，这里只是保证对象状态正确、不再挂着"运行中"）。
      final ChatMessage? detached = _detachedById(id);
      final ChatMessage? inTranscript = SubagentTranscript.instance.byId(id);
      if (detached == null && inTranscript == null && !_isForCurrentSession(data)) {
        return;
      }
      final ChatMessage? target = _findLive(id);
      if (target != null) {
        setState(() {
          target.toolRunning = false;
          target.toolResult = (data['result'] as String?) ?? '';
          // 完成态是可折叠的判据（`toolRunning`）：unit 模式的本地折叠组要重算
          _scrollRevision++;
        });
        if (identical(target, inTranscript)) {
          SubagentTranscript.instance.touch();
        }
      }
      // 工具执行结束：按工具类型增量通知右栏刷新对应区域（文件/Git/Todo）。
      // 只读类工具不触发文件区（避免每次工具结束右栏都闪一下），但**登记表一定变了**，
      // 所以 toolRuns 这份始终带上——右栏「正在执行的 tool」页据此收掉已结束的那一行。
      final Set<WorkspaceArea> areas = _areasForToolName(
        (data['name'] as String?) ?? '',
      );
      WorkspaceRefreshService.instance.notifyWorkspaceChanged(<WorkspaceArea>{
        ...areas,
        WorkspaceArea.toolRuns,
      });
    } else if (type == 'agent_status') {
      final Map<String, dynamic> d =
          (data['data'] as Map<String, dynamic>?)?.cast<String, dynamic>() ??
          {};
      final String? agentId = d['agent_id'] as String?;
      final String? status = d['status'] as String?;
      if (agentId == null) return;
      // 临时员工的帧带它自己的标记（agent_id 仍是会话主人）：单独记一份，中栏的
      // 「临时员工视角」据此决定右下角是停止键还是发送键（用户 2026-10-04）。
      final String subagentId = (d['subagent_id'] as String?) ?? '';
      // **空窗期信号**（`insert_point: true`，用户 2026-11-28）：agent 报告"这一次
      // LLM 调用及它产生的工具调用已全部跑完、下一跳请求还没发出"。这一帧**只是
      // 信号**、不改任何状态：收到就把该目标等待槽里最早的一条投递出去（它会在下一跳
      // 被插进上下文）。漏掉的只会滑到下一个空窗期，不会等到整轮结束。
      if (subagentId.isEmpty && d['insert_point'] == true) {
        final String sid = (d['session_id'] as String?) ?? '';
        if (sid.isNotEmpty) {
          unawaited(
            _drainPendingSends(windowAgentId: agentId, windowSessionId: sid),
          );
        }
        return;
      }
      // **空窗期投递成功回执**（`inserted_message_ids`，2026-11-29 定稿）：agent
      // 已经把这批消息放进"这一次请求的上下文"了 ⇒ 等待槽里对应的条目收掉。
      // 与 `insert_point`（"我要取件了，快投递"）相反：这一帧是"已经投进去了"。
      final Object? insertedRaw = d['inserted_message_ids'];
      if (insertedRaw is List && insertedRaw.isNotEmpty) {
        final Set<String> inserted = <String>{
          for (final Object? id in insertedRaw)
            if (id != null) '$id',
        };
        if (inserted.isNotEmpty) {
          setState(() {
            _pendingSends.removeWhere(
              (PendingSend p) =>
                  (p.messageId ?? '').isNotEmpty &&
                  inserted.contains(p.messageId),
            );
          });
        }
        return;
      }
      final bool wasCompacting = _compactingAgents.contains(agentId);
      if (subagentId.isNotEmpty) {
        // **子级帧只动子级那一份**（用户 2026-10-03：「临时成员的运行情况不应影响
        // 主 agent 运行情况」）：以前它会把会话主人也标成 working ⇒ 主视角无端变成
        // 停止键；子级 idle 又会把主人正在跑的那一轮抹掉。
        final String sid = (d['session_id'] as String?) ?? '';
        setState(() {
          if (status == 'working' || status == 'compacting') {
            _workingSubagents.add(subagentId);
          } else if (status == 'idle' || status == 'stopping') {
            _workingSubagents.remove(subagentId);
          }
          if (sid.isNotEmpty) {
            final String subKey = sessionStateKey(subagentId, sid);
            if (status == 'stopping') {
              _stoppingTargets.add(subKey);
            } else {
              _stoppingTargets.remove(subKey);
            }
          }
        });
        // 它空闲了 ⇒ 等待槽里发给它的消息到了可插入时机
        unawaited(_drainPendingSends());
        return;
      }
      // 主 agent **自己**的帧：`own_running`（新核心给）是权威；旧核心没有这个键，
      // 退回按 status 判（与接线前逐字一致）。
      final Object? rawOwn = d['own_running'];
      final bool ownRunning = rawOwn is bool
          ? rawOwn
          : (status == 'working' || status == 'compacting');
      // **per-session**（2026-11-25）：帧里有 `session_id` + `session_running` 就按
      // 会话记真值；老核心两者都没有 ⇒ `_sessionScopedAgents` 不进这个 agent，
      // 发送/停止键继续按 agent 级判（行为与接线前逐字一致）。
      final String frameSessionId = (d['session_id'] as String?) ?? '';
      final Object? rawSessionRunning = d['session_running'];
      final bool sessionRunning = rawSessionRunning is bool
          ? rawSessionRunning
          : ownRunning;
      final bool sessionScoped =
          frameSessionId.isNotEmpty && rawSessionRunning is bool;
      final String sessionKey = sessionScoped
          ? sessionStateKey(agentId, frameSessionId)
          : '';
      setState(() {
        if (sessionScoped) {
          // 压缩是**会话级**的：这一条既驱动顶栏「压缩中」，也决定"这时候发的
          // 消息先储存"（用户 2026-11-28）。
          final bool compactingNow = status == 'compacting';
          if (compactingNow) {
            _compactingSessions.add(sessionKey);
          } else {
            _compactingSessions.remove(sessionKey);
          }
          // 两级停止的"停止中"：后端在"已请求停止、但工具还在跑"时发这个值；
          // 一旦回到 idle / working 就清掉（红键 + 转圈因此不会卡住）。
          if (status == 'stopping') {
            _stoppingTargets.add(sessionKey);
          } else {
            _stoppingTargets.remove(sessionKey);
          }
        }
        if (status == 'compacting') {
          _compactingAgents.add(agentId);
        } else {
          _compactingAgents.remove(agentId);
        }
        if (sessionScoped) {
          _sessionScopedAgents.add(agentId);
          if (sessionRunning) {
            _workingSessions.add(sessionKey);
          } else {
            _workingSessions.remove(sessionKey);
          }
        } else {
          // 老口径帧（没有 `session_running`）：它的结论是**agent 级**的，说明这条
          // 通道给不出会话真值 ⇒ 撤掉该 agent 的会话级标记，键退回 agent 级判断
          // （否则快照里留下的会话记录会变成永远清不掉的"生成中"）。
          _sessionScopedAgents.remove(agentId);
          if (!ownRunning) {
            _workingSessions.removeWhere(
              (String key) => key.startsWith('$agentId::'),
            );
          }
        }
        // 主视角的发送 / 停止键只看**它自己**的轮次（名下的临时员工在跑不算）
        if (ownRunning) {
          _workingAgents.add(agentId);
        } else {
          _workingAgents.remove(agentId);
        }
      });
      if (wasCompacting && status != 'compacting') _notifyUsageChanged();
      // 有 agent 在跑 ⇒ 起兜底轮询；空闲时这一句会把轮询收掉。
      _ensureWorkingPoll();
      // 主 agent 自己空闲了 ⇒ 等待槽里发给它的消息到了可插入时机
      unawaited(_drainPendingSends());
    } else if (type == 'ask_user_question') {
      _handleAskUserQuestion(data);
    } else if (type == 'ask_user_question_resolved') {
      // 右栏作答后，中栏对应内联卡片即时置灰（多问题：逐题答案一并回填展示）
      final Map<dynamic, dynamic>? payload = data['data'] as Map?;
      final String qid = (payload?['id'] as String?) ?? '';
      if (qid.isNotEmpty) {
        // 临时员工发起的提问只活在它自己的视角里（不进主消息流）⇒ 也要认它
        final ChatMessage? message = _findLive(qid);
        if (message != null) {
          setState(() {
            message.answered = true;
            if (!(payload?['cancelled'] == true)) {
              final List<String>? answers = (payload?['answers'] as List?)
                  ?.map((dynamic e) => e.toString())
                  .toList();
              if (answers != null && answers.isNotEmpty) {
                message.answers = answers;
              }
            }
          });
          if (message.isSubagentMessage) SubagentTranscript.instance.touch();
        }
      }
    } else if (type == 'message') {
      if (!_isForCurrentAgent(data) || !_isForCurrentSession(data)) return;
      // 完整 agent 消息（如后端 _send_text_as_agent 发送的错误提示）
      final ChatMessage message = ChatMessage.fromJson(data);
      // 重播去重：诊断类 message 帧（_sendAdvisory）**不落库**，历史里没有，
      // 若重播帧再走一遍就会多出一条一模一样的系统提示；空 id 保持既有行为。
      if (message.id.isNotEmpty &&
          !_replayGuard.shouldCreateMessage(
            id: message.id,
            exists: _hasMessage(message.id),
          )) {
        debugPrint('[消息] 忽略重播的 message 帧（同 id 已存在）: ${message.id}');
        return;
      }
      // 临时员工的完整消息同样不进主消息流：直接进它自己的过程分栏
      if (message.isSubagentMessage) {
        SubagentTranscript.instance.ingest(message);
      } else {
        setState(() {
          _feed.appendTail(message);
          _scrollRevision++;
          });
      }
    } else if (type == 'session_created') {
      // 接收方会话保障（Task 7.2）：后端为接收 agent 新建会话后即时入列
      _handleSessionCreated(data);
    } else if (type == 'session_renamed') {
      // 点位化：插件经执行站 `session.rename` 改名后，标题要即时更新
      _handleSessionRenamed(data);
    }
    // 其余控制消息（file_sync_progress / heartbeat / error 等）忽略。
    //
    // 临时员工的过程不再从主消息流"抄一份"（数据面已把它们的行挡在窗口外）：
    // 各帧自己按 `subagent_id` / id 落进 [SubagentTranscript]（见上面的分支）。
  }

  /// 消息在列表中的下标（-1 = 不存在；空 id 一律视为不存在）。
  int _indexOfMessage(String id) => id.isEmpty ? -1 : _feed.indexOfId(id);

  /// 本端是不是**已经有**这条消息，或者**认得**它（历史里出现过、但槽位早被淘汰，
  /// 或被摘在在途缓冲里，或已经在临时员工的过程中）。
  ///
  /// 为什么要认得：窗口只热视口附近（"限制缓存长度"），被淘汰的 id 上重播
  /// `msg_start` / `tool_start` 会凭空多出一条气泡——正文却在历史里。封口集合是
  /// **累加**的（见 _applyTailPage / _fillWindow 的 sealAll），正好能认出它们；
  /// 在途缓冲里的那些同理（重播的 start 帧不许建第二条，正文正写在缓冲对象上）。
  /// 临时员工的行不在主消息流窗口里（数据面过滤），只可能在 [SubagentTranscript]
  /// 或封口集合里——漏了这一支，重播帧就会在过程分栏里长出第二条。
  bool _hasMessage(String id) =>
      _indexOfMessage(id) >= 0 ||
      SubagentTranscript.instance.has(id) ||
      _replayGuard.isSealed(id) ||
      _detachedById(id) != null;

  /// 判断消息是否属于当前选中的 agent（避免工作中的成员消息污染主面板）
  bool _isForCurrentAgent(Map<String, dynamic> data) {
    final String? agentId = data['agent_id'] as String?;
    if (agentId == null) return true;
    final Agent? agent = widget.selectedAgent;
    return agent != null && agent.id == agentId;
  }

  /// 判断消息是否属于当前选中的会话（避免其他会话的流式输出污染当前面板）
  bool _isForCurrentSession(Map<String, dynamic> data) {
    final String? sessionId = data['session_id'] as String?;
    if (sessionId == null) return true; // 兼容后端未携带 session_id 的旧消息
    return sessionId == _currentSessionId;
  }

  /// 记录 token 用量：按 (agent, 会话) 粒度存储，切换会话后互不影响。
  ///
  /// **临时员工（subagent）的帧不记账**：它的 `agent_id` 是会话主人（帧归属口径如此），
  /// 但那份 `prompt_tokens` 描述的是**它自己**的上下文——记到主人头上会让
  /// 「上下文长度」这条读数被临时员工来回污染（用户 2026-10-04）。
  void _recordUsage(Map<String, dynamic> data, Map<String, dynamic> usage) {
    final String subagentId = (data['subagent_id'] as String?) ?? '';
    if (subagentId.isNotEmpty) return;
    final String agentId =
        (data['agent_id'] as String?) ?? (widget.selectedAgent?.id ?? '');
    final String sessionId =
        (data['session_id'] as String?) ?? _currentSessionId;
    _usageByAgent['$agentId::$sessionId'] = usage;
    // 右栏「LLM 调用」窗的数据源是 usage.jsonl：这次调用已经/即将落账，
    // 通知它重读尾部（节流由服务自己合并，工具循环里高频推送不会打爆 IO）。
    _notifyUsageChanged();
  }

  /// 用量账本变了（有新调用落账 / 压缩完成）：让右栏对应窗口增量刷新。
  void _notifyUsageChanged() {
    WorkspaceRefreshService.instance.notifyWorkspaceChanged(
      const <WorkspaceArea>[WorkspaceArea.usage],
    );
  }

  /// 这一帧是不是"给人看、不喂模型"的系统提示（`llm_hidden`）。
  ///
  /// 两种承载形态都认：提示消息的字段直接铺在帧上（`msg_end` / `msg_chunk` 这类），
  /// 或包在 `data` 里（事件帧的统一外壳）。
  static bool _isLlmHiddenFrame(Map<String, dynamic> data) {
    if (data['llm_hidden'] == true) return true;
    final Object? inner = data['data'];
    return inner is Map && inner['llm_hidden'] == true;
  }

  /// 处理 agent 的提问（AskUserQuestion 工具）：以非阻塞内联卡片插入消息流。
  ///
  /// 不再弹全屏遮罩对话框，避免挡住模型最近输出与右侧信息；用户可先浏览
  /// 上下文再点选选项作答，由 [_handleAskAnswer] 发送 answer 并置位已作答状态。
  void _handleAskUserQuestion(Map<String, dynamic> data) {
    // 只看当前 agent + 当前会话的提问：并行会话各问各的，串到别的面板就是串台。
    // 同一会话本就串行提问，故不需要全局闸（旧的 `_asking` 会丢弃并行会话的提问）。
    //
    // 临时员工提问的帧 `agent_id` 是 `sub_…` 自己（不是会话主人），所以不能只比
    // agent id：只要它在**本会话名册**里，就属于当前会话，仍然要显示。
    final String frameAgentId = (data['agent_id'] as String?) ?? '';
    final bool ownSubagent = frameAgentId.startsWith('sub_') &&
        SubagentTranscript.instance.ids.contains(frameAgentId);
    if (!_isForCurrentAgent(data) && !ownSubagent) return;
    if (!_isForCurrentSession(data)) return;
    final String qid = (data['id'] as String?) ?? '';
    if (qid.isEmpty) return;
    // 重播去重：卡片本身落库（历史里会有），断线期间重播的提问帧不得再插一张
    // （否则已作答的旧问题会重新冒出来抢答）。
    if (!_replayGuard.shouldCreateMessage(id: qid, exists: _hasMessage(qid))) {
      debugPrint('[消息] 忽略重播的提问卡片（同 id 已存在）: $qid');
      return;
    }
    final String question = (data['question'] as String?) ?? '提问';
    final List<String> options =
        (data['options'] as List?)?.map((e) => e.toString()).toList() ??
        <String>[];
    // 多问题：`questions` 是完整的问题表；老核心只有第一问（question/options）
    // ⇒ 构造器按 content + options 合成一项。
    final List<AskQuestionItem> questions =
        (data['questions'] as List?)
            ?.whereType<Map<dynamic, dynamic>>()
            .map(
              (Map<dynamic, dynamic> item) => AskQuestionItem.fromJson(
                item.map((dynamic k, dynamic v) => MapEntry(k.toString(), v)),
              ),
            )
            .toList() ??
        const <AskQuestionItem>[];
    setState(() {
      _feed.appendTail(
        ChatMessage(
          id: qid,
          role: 'agent',
          content: question,
          timestamp: DateTime.now(),
          kind: 'ask_user_question',
          options: options,
          questions: questions,
          // 临时员工提问：问题正文里已有它的名字，这里再带上标记供界面打标
          subagentId: data['subagent_id'] as String? ?? '',
          subagentName: data['subagent_name'] as String? ?? '',
          subagentParentId: data['subagent_parent_id'] as String? ?? '',
          subagentLevel: (data['subagent_level'] as num?)?.toInt() ?? 0,
        ),
      );
      _scrollRevision++;
    });
    // 通知右栏「问题回复」页即时出现新问题
    QuestionUpdateService.instance.notifyChanged();
  }

  /// 处理内联提问卡片的作答：发送 `user_answer`（**逐题答案**）并标记已作答。
  ///
  /// 单问就是长度 1 的表；多问是一次交齐（未作答项为空串，核心算「未作答」）。
  ///
  /// **作答成功才置"已作答"**：回传失败（核心不可达 / 问题已不在待答）时卡片保持
  /// 可重答并提示原因，绝不先置位再补发——否则答案没回传，界面却显示已答。
  Future<void> _handleAskAnswer(String messageId, List<String> answers) async {
    if (_feed.indexOfId(messageId) < 0) return;
    // 作答会驱动 agent 继续（resume 后可能立刻发起工具调用）：若前端曾重启/
    // 断连导致执行器注册丢失，先补注册（幂等）再发送答案，避免续轮工具调用
    // 撞上"前端执行器未启用"。本地/SSH 一并处理，fire-and-forget 不阻塞作答。
    final Agent? agent = widget.selectedAgent;
    if (agent != null) {
      _ensureExecutorsReady(agent.id);
    }
    // A5 起 WS `user_answer` 已被核心移除（会回 error 帧）：作答走委派端点
    // `POST /api/questions/{qid}/answer`（tree.agent 承接）。
    try {
      final Map<String, dynamic> reply = await ApiService.answerQuestion(
        messageId,
        answers,
      );
      // 以后端落库值回填（老核心没带 answers 时退回本地提交值）
      final List<String> stored =
          (reply['answers'] as List?)?.map((dynamic e) => e.toString()).toList() ??
          answers;
      if (!mounted) return;
      final ChatMessage? message = _feed.byId(messageId);
      if (message != null) {
        setState(() {
          message.answered = true;
          message.answers = List<String>.of(stored);
        });
      }
      // 通知右栏「问题回复」页标记该问题已回复
      QuestionUpdateService.instance.notifyChanged();
    } catch (error) {
      if (!mounted) return;
      _toast('作答失败：${_errorText(error)}（可重试作答）');
    }
  }

  /// 请求停止当前 agent/会话的进行中任务（**两级**，用户 2026-11-28）
  ///
  /// 1. 第一次点：正常取消（本批工具跑完就收）。若此刻还有工具在跑，后端立刻回
  ///    `status=stopping`，界面把停止键换成"停止中"（红键 + 转圈）——这样点下去
  ///    不会"看起来没反应"。
  /// 2. 再点一次：带 `force: true` —— 后端按 `(agent, 会话)` 关掉在途工具
  ///    （调用立刻收敛、本机进程树被杀），然后照常收尾。**不牵涉临时员工**。
  ///
  /// 看临时员工视角时**只停它**（用户 2026-10-04）：收件人用它的 id，`force` 也
  /// 只命中它自己的运行。
  void _handleStop() {
    final Agent? agent = widget.selectedAgent;
    if (agent == null) return;
    final String viewId = _effectiveViewId;
    final String targetId = viewId.isEmpty ? agent.id : viewId;
    final String key = sessionStateKey(targetId, _currentSessionId);
    // 已经在"停止中" ⇒ 这一次是强制停止
    final bool force = _stoppingTargets.contains(key);
    if (force) {
      setState(() => _stoppingTargets.remove(key));
    }
    unawaited(() async {
      try {
        await ApiService.cancelAgent(
          targetId,
          sessionId: _currentSessionId,
          force: force,
        );
      } catch (error) {
        _toast('停止失败：${_errorText(error)}');
      }
    }());
    if (force) {
      if (viewId.isNotEmpty) {
        setState(() => _workingSubagents.remove(viewId));
      }
      return;
    }
    // 第一次：先本地记成"停止中"（帧回来之前别让那颗键卡在原地）。
    // **不**把临时员工标成空闲：那样会把停止键换回发送键，用户就点不到第二次了；
    // 它真收尾时后端会发 idle，届时这个集合与 working 集合一起清掉。
    setState(() => _stoppingTargets.add(key));
  }

  /// 处理发送
  ///
  /// **2026-11-29 定稿（第三次改口径，用户拍板）**：按发送就**立即投递**——agent
  /// 的 direct 语义本来就是"不打断在途调用、到空窗期才注入上下文"，所以界面没必要
  /// 替它压着。目标在跑时：槽里**保留一条"已受理"记录**（看得见），同时立刻把消息
  /// 发出去；等 agent 在插入点广播 `agent_status.inserted_message_ids`（= 空窗期
  /// 投递成功）再把槽里那条收掉。
  ///
  /// 旧口径（2026-11-28）：生成中先储存、等 `insert_point` 信号才发。实测问题：
  /// 一轮里有长工具（分钟级）时窗口迟迟不开，用户看到的是"我发了，但它没发出去"。
  ///
  /// 目标空闲（或从来没有在跑）⇒ 直接发，不必绕一趟槽。
  ///
  /// 返回 `true` = 已受理（直接发出，或已进等待槽）⇒ 输入框清空。
  Future<bool> _handleSend(String text, List<String> filePaths) async {
    final Agent? agent = widget.selectedAgent;
    if (agent == null) return false;
    final String sessionId = _currentSessionId;
    final String viewId = _effectiveViewId;
    // 在跑（含压缩中）⇒ 槽里留痕 + 立刻投递；投递成功的同步由 inserted 帧完成。
    // 主会话看 `(agent, 会话)` 那一份（压缩也算在跑）；临时员工视角看它自己。
    final bool targetBusy = viewId.isEmpty
        ? _viewTargetWorkingFor(agent.id, sessionId)
        : _workingSubagents.contains(viewId);
    if (!targetBusy) {
      final String? accepted = await _sendNow(
        agentId: agent.id,
        workspaceId: agent.workspaceId,
        sessionId: sessionId,
        viewId: viewId,
        text: text,
        filePaths: filePaths,
      );
      return accepted != null;
    }
    final PendingSend pending = _enqueuePendingSend(
      agent: agent,
      sessionId: sessionId,
      viewId: viewId,
      text: text,
      filePaths: filePaths,
    );
    final String? accepted = await _sendNow(
      agentId: agent.id,
      workspaceId: agent.workspaceId,
      sessionId: sessionId,
      viewId: viewId,
      text: text,
      filePaths: filePaths,
    );
    if (!mounted) return accepted != null;
    if (accepted == null || accepted.isEmpty) {
      // 发失败：槽里那条撤掉（错误提示已由 [_sendNow] 弹过）；
      // 老核心没回 message_id ⇒ 无法做"投递成功"同步，同样不留痕（老行为）。
      setState(() => _pendingSends.removeWhere((PendingSend p) => p.id == pending.id));
      return accepted != null;
    }
    // 已受理：留在槽里等插入点回执（`inserted_message_ids`）再移除。
    setState(() {
      final int at = _pendingSends.indexWhere(
        (PendingSend p) => p.id == pending.id,
      );
      if (at >= 0) _pendingSends[at] = pending.withMessageId(accepted);
    });
    return true;
  }

  /// 把一条消息收进等待发送槽（**不**落库、**不**上传附件）。
  PendingSend _enqueuePendingSend({
    required Agent agent,
    required String sessionId,
    required String viewId,
    required String text,
    required List<String> filePaths,
  }) {
    final PendingSend pending = PendingSend(
      id: 'pending_${DateTime.now().microsecondsSinceEpoch}_'
          '${_pendingSends.length}',
      text: text,
      filePaths: List<String>.from(filePaths),
      agentId: agent.id,
      sessionId: sessionId,
      viewSubagentId: viewId,
      workspaceId: agent.workspaceId,
    );
    if (mounted) {
      setState(() {
        _pendingSends.add(pending);
      });
    }
    return pending;
  }

  /// 真正把一条消息发出去（原 [_handleSend] 的实现）。
  ///
  /// 参数是**收件目标**而非"当前 agent"：等待槽里的消息可能在用户切走之后才
  /// 到期（例如它跑完了），发出去的口径必须与排队时一致，不能取当前面板状态。
  ///
  /// 附件先上传到该 agent 的**工作空间**（`.input/{yyyymmdd}/`），拿到工作空间
  /// 相对路径后再把消息发出去：核心据此在提示词里告诉模型"用户上传了什么、在哪"，
  /// 模型才能用文件工具读到它（只传本机路径等于什么都没发——本机路径既不是模型的
  /// 工作空间口径，SSH 模式下也根本读不到）。
  ///
  /// 返回值 = 是否已发出：`false` 时输入框保留文本与附件（上传失败不该让用户重写），
  /// 由 [MessageInput] 决定不清空草稿；等待槽则由调用方把条目放回去。
  /// 返回**受理凭据**：
  /// `null` = 没发出去；空串 = 发出去了但回包没给 `message_id`
  /// （老核心，无法做插入点回执同步）；非空 = 该条消息的 message_id。
  Future<String?> _sendNow({
    required String agentId,
    required String workspaceId,
    required String sessionId,
    required String viewId,
    required String text,
    required List<String> filePaths,
  }) async {
    // 发送前懒激活目标 team 的执行器配置（幂等）：未加载的从核心重新读取，
    // 已启用的走注册/写入流程。fire-and-forget + 超时兜底，绝不阻塞消息发送。
    _ensureExecutorsReady(agentId);
    final bool isCurrent = _isCurrentSendTarget(agentId, sessionId, viewId);
    // 回包里拿到的受理凭据（message_id）：成功返回它，失败返回 null。
    String acceptedMessageId = '';

    List<Map<String, dynamic>> attachments = const <Map<String, dynamic>>[];
    if (filePaths.isNotEmpty) {
      try {
        attachments = await AttachmentUploadService.uploadAll(
          // workspace_id 为空时退回 agent id：核心的 agentFor 两者都认
          workspaceId.isEmpty ? agentId : workspaceId,
          filePaths,
          teamId: agentId,
          onFile: (int index, int total, String name) {
            if (total > 1) _toast('正在上传附件 $index/$total：$name');
          },
        );
      } catch (error) {
        _toast('附件上传失败，消息未发送：${_errorText(error)}');
        return null;
      }
      if (!mounted) return null;
    }

    // 看临时员工视角时，这条消息发给**它**（用户 2026-10-04：向其发消息）：
    // - 收件人用它的 id（核心侧走 `sendToSubagent`：落 `role=user` + 它的标记）；
    // - 本地那条乐观气泡**也要打它的标记**，否则会出现在主消息流里而不是它的过程里。
    final bool toSubagent = viewId.isNotEmpty;
    if (isCurrent) {
      final List<ChatMessage> transcript = toSubagent
          ? _viewTranscript()
          : const <ChatMessage>[];
      final ChatMessage userMessage = ChatMessage(
        id: 'user_${DateTime.now().millisecondsSinceEpoch}',
        role: 'user',
        content: text,
        timestamp: DateTime.now(),
        attachments: attachments.isEmpty
            ? null
            : attachments.map(_attachmentOf).toList(),
        subagentId: toSubagent ? viewId : '',
        subagentName: toSubagent ? subagentName(transcript) : '',
        subagentParentId: toSubagent && transcript.isNotEmpty
            ? transcript.first.subagentParentId
            : '',
        subagentLevel: toSubagent ? subagentLevel(transcript) : 0,
      );
      setState(() {
        _feed.appendTail(userMessage);
        _scrollRevision++;
          // 发送首条消息后锁定运行模式（后端会话自此绑定该模式的工具执行位置）
        _modeLocked = true;
      });
    }

    // A5 起核心只认委派端点（tree.agent 的 POST /api/agents/{id}/messages）；
    // 仍走 WS `user_message` 会被核心回一条 error 帧
    // （「该上行帧已随核心领域面移除」），表现就是「气泡发出去了、什么都没发生」。
    try {
      final Map<String, dynamic> ack = await ApiService.sendAgentMessage(
        toSubagent ? viewId : agentId,
        text,
        sessionId: sessionId,
        attachments: attachments,
      );
      // 受理凭据（2026-11-29）：插入点回执靠它把等待槽里那条对上。
      acceptedMessageId = (ack['message_id'] as String? ?? '').trim();
      // 新建会话：回包会带真正的 session_id（与本地默认的 session_default 不同）。
      // 不切过去的话，历史与后续帧都还按旧会话过滤，看起来像"消息没落库"。
      // 只在**仍停在这个目标**时切：等待槽里的消息可能在用户切走之后才发出去。
      final String ackSession = (ack['session_id'] as String? ?? '').trim();
      if (isCurrent &&
          ackSession.isNotEmpty &&
          ackSession != _currentSessionId) {
        _pendingSessionId = ackSession;
        unawaited(_loadSessions());
      }
    } catch (error) {
      _toast('消息发送失败：${_errorText(error)}');
      // 乐观气泡没有落库：整表作废后重拉，回到落盘的真实历史
      if (isCurrent && mounted) {
        setState(_clearWindow);
        unawaited(_loadHistory());
      }
      return null;
    }
    return acceptedMessageId;
  }

  /// 这条消息的收件目标是否就是当前面板正在看的目标。
  ///
  /// 只有当前目标才上屏乐观气泡、锁运行模式、切换新建会话——等待槽里的消息
  /// 可能在用户切走之后才发。
  bool _isCurrentSendTarget(String agentId, String sessionId, String viewId) =>
      agentId == (widget.selectedAgent?.id ?? '') &&
      sessionId == _currentSessionId &&
      viewId == _effectiveViewId;

  /// 当前视角下要画进等待槽的条目（同一个消息输入框只展示当前目标的）。
  List<PendingSend> _pendingSendsForCurrentTarget(String agentId) {
    return <PendingSend>[
      for (final PendingSend pending in _pendingSends)
        if (pending.agentId == agentId &&
            pending.sessionId == _currentSessionId &&
            pending.viewSubagentId == _effectiveViewId)
          pending,
    ];
  }

  /// 等待槽里的这条消息**现在还不能发**的判据。
  ///
  /// 主会话：目标还在跑（含压缩中）⇒ 等**空窗期信号**；临时员工视角：它还在跑就等
  /// （临时员工没有"空窗期注入"这条通道，仍按老口径等它闲）。
  ///
  /// 唯一的例外由 [_drainPendingSends] 的 `windowOpenFor` 表达：agent 报了空窗期，
  /// 这一次就**只**放行那个目标。
  bool _pendingTargetBlocked(PendingSend pending) =>
      pending.viewSubagentId.isNotEmpty
      ? _workingSubagents.contains(pending.viewSubagentId)
      : _viewTargetWorkingFor(pending.agentId, pending.sessionId);

  /// `(agent, 会话)` 这一侧是否还在跑（压缩中算在跑：压缩会重写上下文前缀，
  /// 此刻投进去可能被吞掉，见 [markCompacting] 的注释）。
  bool _viewTargetWorkingFor(String agentId, String sessionId) =>
      _sessionWorking(agentId, sessionId) ||
      _compactingSessions.contains(sessionStateKey(agentId, sessionId));

  /// 下一条可以发的等待消息：跳过仍被阻塞的目标，但**同一目标只按到达顺序发**
  /// （前一条没发出去之前不许越过它发后一条）。
  ///
  /// [windowAgentId] / [windowSessionId] 非空 = agent 刚报过**这个主会话**的空窗期
  /// ⇒ 这一次放行它（别的目标照旧按自己的空窗期）。注意与 `PendingSend.targetKey`
  /// 的拼法分开：那个键是"视图粒度"（含临时员工），空窗期只对主会话成立。
  PendingSend? _nextSendablePending({
    String? windowAgentId,
    String? windowSessionId,
  }) {
    bool inWindow(PendingSend pending) =>
        windowAgentId != null &&
        windowSessionId != null &&
        pending.viewSubagentId.isEmpty &&
        pending.agentId == windowAgentId &&
        pending.sessionId == windowSessionId;
    final Set<String> blocked = <String>{};
    for (final PendingSend pending in _pendingSends) {
      // 已受理（2026-11-29 起默认如此）：它**已经发出去了**，只在等插入点回执
      // （`inserted_message_ids`）把它从槽里收掉——**不能**再发一次。
      if (pending.accepted) continue;
      if (blocked.contains(pending.targetKey)) continue;
      if (!inWindow(pending) && _pendingTargetBlocked(pending)) {
        blocked.add(pending.targetKey);
        continue;
      }
      return pending;
    }
    return null;
  }

  /// 时机到了：把等待槽里最早的一条真正发出去（每次只发一条，保持到达顺序）。
  /// 失败则放回等待槽开头，等下一次时机重试。
  Future<void> _drainPendingSends({
    String? windowAgentId,
    String? windowSessionId,
  }) async {
    if (_drainingPendingSends || !mounted) return;
    final PendingSend? next = _nextSendablePending(
      windowAgentId: windowAgentId,
      windowSessionId: windowSessionId,
    );
    if (next == null) return;
    _drainingPendingSends = true;
    setState(() {
      _pendingSends.remove(next);
    });
    String? accepted;
    try {
      accepted = await _sendNow(
        agentId: next.agentId,
        workspaceId: next.workspaceId,
        sessionId: next.sessionId,
        viewId: next.viewSubagentId,
        text: next.text,
        filePaths: next.filePaths,
      );
    } catch (_) {
      // 意外异常按"没发出去"处理：条目放回等待槽，等下一个时机重试
      accepted = null;
    } finally {
      _drainingPendingSends = false;
    }
    if (!mounted) return;
    if (accepted == null) {
      setState(() {
        _pendingSends.insert(0, next);
      });
      return;
    }
    if (accepted.isNotEmpty) {
      // 已受理：槽里留痕，等插入点回执（`inserted_message_ids`）再收——
      // 绝不能再发一次（同一条消息在 agent 台账里只该有一个 message_id）。
      setState(() {
        _pendingSends.insert(0, next.withMessageId(accepted!));
      });
    }
  }

  /// 附件元数据（核心/上传服务口径）→ 前端展示模型。
  static Attachment _attachmentOf(Map<String, dynamic> meta) => Attachment(
    name: (meta['name'] ?? '').toString(),
    size: (meta['size'] as num?)?.toInt() ?? 0,
    type: (meta['type'] ?? '').toString(),
    path: (meta['path'] ?? '').toString(),
  );

  /// 异常 → 一句可读提示（去掉 `Exception: ` 前缀）。
  static String _errorText(Object error) =>
      error.toString().replaceFirst('Exception: ', '');

  /// 发送前确保目标 team 的执行器状态就绪（幂等懒激活）。
  ///
  /// 桌面端"注册"已等价于读/写该 agent 的配置（见 LocalExecutorService /
  /// SshExecutorService），这里仍保留超时兜底并 fire-and-forget：配置读取失败
  /// 不阻塞消息发送，重连与下次进入会重新自愈。
  void _ensureExecutorsReady(String teamId) {
    unawaited(() async {
      try {
        await LocalExecutorService.instance
            .ensureTeam(teamId)
            .timeout(const Duration(seconds: 5), onTimeout: () {});
        await SshExecutorService.instance
            .ensureTeam(teamId)
            .timeout(const Duration(seconds: 5), onTimeout: () {});
      } catch (_) {
        // 激活失败不阻塞发送
      }
    }());
  }

  /// 从路径中提取文件名（兼容 / 与 \）
  String _basename(String path) {
    final String replaced = path.replaceAll('\\', '/');
    final int idx = replaced.lastIndexOf('/');
    return idx >= 0 ? replaced.substring(idx + 1) : replaced;
  }

  /// 切换当前顶部 agent 的运行模式（local / ssh 两态互斥，M9 Q2 删除 cloud）。
  ///
  /// 开关均面向当前选中 agent 的 teamId 调用（per-team API）：
  /// - 切到 local：若 ssh 已启用先注销 ssh；未选目录则先选目录，再启用本地执行器。
  /// - 切到 ssh：若 local 已启用先注销 local；弹出 SSH 配置表单，确认后注册并等待
  ///   后端 ack（连接测试失败会回显错误）。
  Future<void> _switchMode(String targetMode) async {
    if (_togglingMode) return;
    // 发送首条消息后会话已绑定该模式的工具执行位置，禁止再切换运行模式
    if (_modeLocked) {
      _toast('对话已开始，该顶部 agent 的运行模式已锁定，无法切换');
      return;
    }
    final String? teamId = widget.selectedAgent?.id;
    if (teamId == null || teamId.isEmpty) return; // 未选择 agent 不切换
    final String current = _currentMode;
    if (targetMode == current) return;

    _togglingMode = true;
    try {
      if (targetMode == 'local') {
        // 移动端（Android/iOS）无桌面文件系统与目录选择能力，本地执行不可用
        if (isMobile) {
          _toast('移动端不支持本地执行模式，请使用 SSH 模式');
          return;
        }
        // 团队 TOP 配了 SSH 时，成员**无法**单独切回本地：核心的判据是
        // "自己配了 SSH 就用自己那份，否则跟随团队 TOP"（team_workspace.dart），
        // 没有"成员覆盖成 local"这个概念。这里如实拒绝，而不是假装切成功。
        final String ownerId = widget.selectedAgent?.teamScopeId ?? '';
        final bool isMember = ownerId.isNotEmpty && ownerId != teamId;
        if (!TeamScopeView.allowsLocalSwitch(
          isMember: isMember,
          teamHasSsh: SshExecutorService.instance.isTeamEnabled(ownerId),
        )) {
          _toast('该成员跟随团队 TOP 的 SSH 模式，无法单独切回本地：请先在团队 TOP 上关闭 SSH');
          return;
        }
        // 与 SSH 互斥：先注销 ssh
        if (current == 'ssh') {
          await SshExecutorService.instance.disableTeam(teamId);
        }
        // 开启前先选目录（工具执行结果写入此目录）
        // 注意：新 agent 的 _localWorkingDir 可能是空字符串而非 null，
        // 因此同时检查 null 和空字符串，确保目录必选
        if (_localWorkingDir == null || _localWorkingDir!.isEmpty) {
          await _pickWorkingDirectory();
          // 用户取消选择或路径仍为空，不启用本地模式
          if (_localWorkingDir == null || _localWorkingDir!.isEmpty) return;
        }
        await LocalExecutorService.instance.setTeamEnabled(teamId, true);
        if (!mounted) return;
        setState(() {
          _localEnabled = true;
          _sshEnabled = false;
        });
        _toast('本地执行模式已启用（工具直接在本机目录运行）');
      } else if (targetMode == 'ssh') {
        // 与 local 互斥：先注销 local
        if (current == 'local') {
          await LocalExecutorService.instance.setTeamEnabled(teamId, false);
        }
        if (!mounted) return;
        // 弹出 SSH 配置表单（预填已有配置）
        final Map<String, dynamic>? config =
            await showDialog<Map<String, dynamic>>(
              context: context,
              builder: (BuildContext dialogContext) =>
                  SshConfigDialog(initialConfig: _sshConfig),
            );
        if (config == null || !mounted) return;
        // 注册并等待后端 ack（后端会先测试连接）
        final Map<String, dynamic> ack = await SshExecutorService.instance
            .enableTeam(teamId, config);
        if (!mounted) return;
        if (ack['success'] == true) {
          setState(() {
            _sshEnabled = true;
            _localEnabled = false;
            _sshConfig = config;
          });
          _toast('SSH 执行模式已启用（工具在远端主机执行）');
        } else {
          _toast('SSH 启用失败：${ack['message'] ?? '未知错误'}');
        }
      }
    } finally {
      _togglingMode = false;
    }
  }

  /// 选择工作目录（用户项目根目录，工具读写/命令执行都在此目录下）
  Future<void> _pickWorkingDirectory() async {
    final String? path = await FilePicker.getDirectoryPath(
      dialogTitle: '选择项目根目录（工具执行结果写入此目录）',
    );
    if (path == null || path.isEmpty) return;
    final Agent? agent = widget.selectedAgent;
    final String agentId = agent?.id ?? '';
    // 写入目标是**团队 TOP**：工作目录是团队共享的那一份，成员自己的
    // `workspace_dir` 只是核心写下的镜像（team_workspace.dart 的断言：成员那份不生效）。
    // 若照着成员 id 写，用户等于改了一个没人读的字段。
    final String ownerId = agent?.teamScopeId ?? agentId;
    if (ownerId.isNotEmpty) {
      await LocalExecutorService.instance.setTeamWorkingDirectory(
        ownerId,
        path,
      );
    }
    if (!mounted) return;
    if (ownerId.isNotEmpty && ownerId != agentId) {
      _toast('已设为团队共享工作目录（团队成员共用这一个目录）');
    }
    setState(() {
      _localWorkingDir = path;
    });
  }

  /// 统一的轻量提示（右下角 Toast，见 [AppToast]）。
  void _toast(String message) {
    if (!mounted) return;
    AppToast.auto(context, message, duration: const Duration(seconds: 2));
  }

  /// 帧后发布会话快照的排期标记（见 [_scheduleSessionPublish]）。
  bool _sessionPublishScheduled = false;
  /// 帧后发布上下文读数的排期标记（见 [_scheduleContextPublish]）。
  bool _contextPublishScheduled = false;
  /// 把**当前会话状态**发布到 [SessionListBridge]（左栏会话列表的唯一数据源）。
  ///
  /// 为什么在 build 里排一次帧后回调，而不是在每个改 `_sessions` 的地方手写一遍：
  /// 会话列表会被七八条路径改（切 agent、`_loadSessions`、新建、删除、WS 推来的
  /// `session_created` / `session_renamed`、未知会话补条目…），漏一处左栏就停在旧
  /// 列表上；而"build 之后就发布"天然覆盖全部路径。放帧后是因为发布会让左栏重建，
  /// 在 build 期间通知 = "build 期间 setState"。内容没变时 bridge 自己不发通知，
  /// 所以这里每帧排一次也没有额外开销。
  void _scheduleSessionPublish() {
    if (_sessionPublishScheduled) return;
    _sessionPublishScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _sessionPublishScheduled = false;
      if (!mounted) return;
      final Agent? agent = widget.selectedAgent;
      // 正在生成的会话集合（左栏「工作中」标记）：会话级真值优先；
      // 老核心没有 `session_running` 时退回 agent 级——它的工作就发生在
      // 当前会话上，标当前会话不误伤别的。
      final Set<String> workingSessionIds;
      if (agent == null) {
        workingSessionIds = const <String>{};
      } else if (_sessionScopedAgents.contains(agent.id)) {
        final String prefix = '${agent.id}::';
        workingSessionIds = _workingSessions
            .where((String k) => k.startsWith(prefix))
            .map((String k) => k.substring(prefix.length))
            .toSet();
      } else if (_workingAgents.contains(agent.id)) {
        workingSessionIds = <String>{_currentSessionId};
      } else {
        workingSessionIds = const <String>{};
      }
      SessionListBridge.instance.publish(
        owner: this,
        agentId: agent?.id ?? '',
        agentName: agent?.name ?? '',
        sessions: _sessions,
        currentSessionId: _currentSessionId,
        workingSessionIds: workingSessionIds,
        // 左栏把这份锁当「正在看临时员工的过程、不许切会话」用（与标题栏那颗
        // 「+」新建键同一口径，见 `_buildTitleBar` 里传的 inSubagentView）。
        // **不能**传 `_modeLocked`——那是"运行模式锁定"（agent 有过消息就为真），
        // 语义完全不同：误传会让左栏点任何会话都弹"先切回主会话"且切不动（2026-11-25 报告）。
        locked: _viewSubagentId.isNotEmpty,
        error: _sessionsError,
        select: _handleSelectSession,
        create: _handleCreateSession,
        rename: _handleRenameSession,
        remove: _handleDeleteSession,
      );
    });
  }

  /// 把**当前会话的上下文读数**发布到 [ContextReadingStore]（右栏「LLM 调用」窗读它）。
  ///
  /// 用户 2026-12-06：「将对话页的上下文数据显示移到右侧的 LLM 调用页」——那块读数
  /// 原来贴着标题栏占一条 32px 的横条，现在只在「LLM 调用」窗里出现。搬家只搬**显示**：
  /// 读数本身仍由中栏算（它才有实时 usage 帧 / 详情的 usage 兜底，也才管得住
  /// "临时员工的读数不并进主 agent"这条硬口径）。
  ///
  /// 只发布**主会话**那一条：临时员工视角的读数本来就跟着它的过程页显示
  /// （见 [subagentUsageLine]），不该混进这条按 `(agent, 会话)` 定位的读数里。
  ///
  /// 与 [_scheduleSessionPublish] 同一套理由：build 后发一次天然覆盖所有改动路径，
  /// 帧后发避免"build 期间 setState"，内容没变时 store 自己不发通知。
  void _scheduleContextPublish() {
    if (_contextPublishScheduled) return;
    _contextPublishScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _contextPublishScheduled = false;
      if (!mounted) return;
      final Agent? agent = widget.selectedAgent;
      ContextReadingStore.instance.publish(
        owner: this,
        agentId: agent?.id ?? '',
        sessionId: agent == null ? '' : _currentSessionId,
        reading: agent == null ? null : _mainContextReading(agent),
      );
    });
  }

  /// 当前会话（主 agent）的上下文读数；没有可显示的读数时返回 null。
  ///
  /// 口径与 [viewContext] 的主会话分支完全一致：`prompt_tokens` = 最近一次请求的
  /// 输入（即当时上下文长度），`max_tokens` = 端点 / 模型给的上限（0 = 没给）。
  ContextReading? _mainContextReading(Agent agent) {
    final Map<String, dynamic>? usage =
        _usageByAgent['${agent.id}::$_currentSessionId'];
    if (usage == null) return null;
    final ContextReading reading = ContextReading(
      promptTokens: (usage['prompt_tokens'] as num?)?.toInt() ?? 0,
      maxTokens: (usage['max_tokens'] as num?)?.toInt() ?? 0,
    );
    return reading.isEmpty ? null : reading;
  }

  @override
  void dispose() {
    // 中栏是会话状态的持有者：它没了，左栏的会话列表也就没有真源了
    // （只交还自己那一份发布权，见 [SessionListBridge.release]）。
    SessionListBridge.instance.release(this);
    // 上下文读数同样只交还发布权：读数本身留着（切回来时右栏不该先空一下）。
    ContextReadingStore.instance.release(this);
    TerminalToggleRequest.instance.removeListener(_onTerminalToggleRequested);
    WorkspacePickRequest.instance.removeListener(_onWorkspacePickRequested);
    LegacyFrameBus.remove(_handleIncomingMessage);
    _runningStateRetry?.cancel();
    _runningStateRetry = null;
    _workingPoll?.cancel();
    _workingPoll = null;
    _olderRetry?.cancel();
    _olderRetry = null;
    _webSocket.disconnect();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // 左栏会话列表的数据源（见 [_scheduleSessionPublish]）
    _scheduleSessionPublish();
    // 右栏「LLM 调用」窗的上下文读数（用户 2026-12-06：从对话页搬过去，
    // 见 [ContextReadingStore]）。发布权仍在中栏：它是这份读数的真源。
    _scheduleContextPublish();
    // 跑着的工具 / 思考还在长：帧后把右栏详情的同一 id 快照刷新一次。
    // 为什么放帧后：改这个 notifier 会让右栏与工具/思考行重建，在 build 期间
    // 通知就成了「build 期间 setState」。它只读窗口里已加载的消息，不改中栏状态。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) DetailSelection.instance.refresh(_knownMessages());
    });
    final Agent? agent = widget.selectedAgent;
    // Ctrl+J：输入框那块整体换成集成终端（再按一次回来）。
    // 两条入口，互补而不是重复（内层先消费按键，不会双重切换）：
    // 1) 本面板这层 CallbackShortcuts + autofocus 的 Focus：焦点在中栏里时的最近一跳；
    // 2) MainPage 的全局「事件驿站」→ TerminalToggleRequest：焦点在文件面板 / 右栏 /
    //    消息列表这些**中栏之外**的地方时用（用户 2026-10-03 要求）；
    // 终端自己拿着焦点时由 TerminalPanel 自己处理（它要拦截几乎所有按键）。
    return CallbackShortcuts(
      bindings: <ShortcutActivator, VoidCallback>{
        const SingleActivator(LogicalKeyboardKey.keyJ, control: true):
            _toggleTerminal,
      },
      child: Focus(
        autofocus: true,
        child: LayoutBuilder(
          // 面板视口：空态版式的比例全从这里算（见 [EmptyStateMetrics]）。
          // 必须在这里量：输入区拿到的约束只有"剩余高度"，量不出视口。
          builder: (BuildContext context, BoxConstraints viewport) => Container(
            color: Theme.of(context).scaffoldBackgroundColor,
            child: Column(
              children: <Widget>[
                _buildTitleBar(agent),
                if (agent == null)
                  Expanded(
                    child: Center(
                      child: Text(
                        '请选择一个 Agent 开始对话',
                        style: TextStyle(
                          color: Theme.of(context).colorScheme.onSurfaceVariant,
                          fontSize: 14,
                        ),
                      ),
                    ),
                  )
                else
                  Expanded(
                    // 片 E：旧 UI 面板协议删除后，消息流不再追加插件卡片区。
                    child: Builder(
                      builder: (BuildContext context) {
                        // 临时员工视角：**同一个窗口**换成它自己的过程（不新开页面）
                        final String viewId = _effectiveViewId;
                        if (viewId.isNotEmpty) {
                          return _buildSubagentView(viewId);
                        }
                        // 临时员工的消息**不进主消息流**（用户 2026-10-04：「subagent 的输出跟主 agent
                        // 的输出混杂，根本没法分辨，subagent 的工具调用就在 subagent 的调用工具详情里看」）：
                        // 它们按 subagent_id 收进 [SubagentTranscript]，在"那次 subagent 工具调用的详情页"里看。
                        // 历史页失败：显示原因 + 重试（不许退回欢迎空态——那是"真的没消息"的语义）。
                        if (_historyError.isNotEmpty) return _buildHistoryError();
                        return MessageList(
                          // **反向窗口**（最新在前、连续一段）：列表按全局下标画滑块、
                          // 向上补页由末尾哨兵触发（`before=` 单链）。
                          feed: _feed,
                          // 现代卡片顶部身份条：当前 agent 的显示名（空则退回 TREE）
                          assistantName: agent.name,
                          // **加载中**（切 agent / 首载 / 切会话）：窗口本来就是空的，
                          // 但这不是"没有消息"——列表据此渲染静态骨架而不是欢迎空态
                          // （用户 2026-10-03 症状 1）。
                          loading: _historyLoading,
                          // 临时员工的消息**不进主消息流**（用户 2026-10-04）：这一条
                          // 现在由**数据面**保证——本面板所有取页都带 `view=main`
                          // （见 [_fetchPage]），窗口里根本没有带 `subagent_id` 的行，
                          // 它们按 subagent_id 收在 [SubagentTranscript] 里，在那次
                          // subagent 工具调用的详情页/它的视角里看。
                          // 于是列表不再需要 `visible` 谓词（2026-11-29 起退役）：
                          // 零高度行既看不见、又会把折叠组切碎（见
                          // docs/subagent-out-of-main-feed-plan.md）。
                          revision: _scrollRevision,
                          // 滑到哪加载哪（哨兵进视口 ⇒ 下一发 before= 页）
                          onNeedOlder: _loadOlder,
                          loadingOlder: _loadingOlder,
                          // 滑块拖到窗口外 ⇒ `from=` 重锚一页再按 id 定位
                          onSeekOutsideWindow: _seekOutside,
                          // 视口坐标（全局下标）→ 旧侧裁剪；不补缺口
                          onWindowChanged: _onWindowChanged,
                          // 展开中的折叠组整段钉住（见 [_expandedRunsKeep]）：
                          // 只记字段、不 setState（回调在列表的布局之前发出）
                          onExpandedRunsChanged: (List<MessageRange> ranges) =>
                              _expandedRunsKeep = ranges,
                          // unit 模式：展开 run 单元时按需拉组员（缓存挂在摘要上）
                          onLoadRun: _loadRunMembers,
                          // agent 工作中：底部 5 张工具/思考卡片豁免折叠（按**当前会话**判）
                          working: _sessionWorking(agent.id, _currentSessionId),
                          // 「回到底部」= 重载末尾一段（用户 2026-10-04）
                          onReloadTail: _reloadTail,
                          onAskAnswer: _handleAskAnswer,
                          scrollToMessageId: _scrollToMessageId,
                          scrollToRevision: _scrollToRevision,
                          // 目标落在折叠组内部时先展开该组再定位（组员已在摘要里）
                          revealRunId: _revealRunId,
                        );
                      },
                    ),
                  ),
                if (agent != null && _terminalMode) ...<Widget>[
                  _buildTerminalDivider(),
                  SizedBox(
                    height: _terminalHeight,
                    child: TerminalPanel(
                      agentId: agent.id,
                      // 团队归属（成员回指团队 TOP）随建会话一起交给执行器插件：
                      // 终端输出经核心广播站投递，核心要求消息信封能自证归属，
                      // 缺了它终端能开但一个字都收不到（2026-12-03 现场）。
                      teamId: agent.teamScopeId,
                      ssh: _sshEnabled,
                      onToggle: _toggleTerminal,
                      onClose: _toggleTerminal,
                      // 终端里的 `#TSend` 与手打一条消息走**同一个发送口**（上传附件、
                      // 上屏、WS 帧全一样），不另立一条容易跑偏的旁路
                      onSend: _handleSend,
                    ),
                  ),
                ] else if (agent != null)
                  // 空会话时输入框抬高 + 下方显示快捷 chip；发出首条后归位（见底部列）。
                  _buildComposerWithQuickPrompts(agent, viewport),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// 底部输入区：空会话时输入组（输入框 + 快捷指令）整体上抬、限宽居中；
  /// 会话有消息后 chip 消失、输入框回到贴底位置（用户 2026-12-06）。
  ///
  /// 用户 2026-12-11：**几何一律按视口比例算**（[EmptyStateMetrics]）——不再写死
  /// 212px 底部留白 / 900px 限宽 / 64px 最小高：那几处固定值让窗口一矮图标就压到
  /// 输入框上、宽屏上又把输入框卡成窄条（"调节时均通过比例调整确保伸缩不变形"）。
  ///
  /// [viewport] 由面板根部量好后传进来：这里拿到的约束只有"剩余高度"。
  Widget _buildComposerWithQuickPrompts(Agent agent, BoxConstraints viewport) {
    final bool empty = _feed.isEmpty &&
        !_historyLoading &&
        _effectiveViewId.isEmpty &&
        _historyError.isEmpty;
    // **父链在空态与常规态之间必须逐层一致**（2026-12-13）。
    //
    // 曾经是 `if (!empty) return composer;` 否则套 `Padding > Center > SizedBox`：
    // 首条消息发出时 `empty` 在同一帧变 false ⇒ 元素树从 4 层变 1 层 ⇒ Flutter
    // 重建 `MessageInput` 的 State。而 `_handleSend` 是在
    // `sent = await widget.onSend(...)` 之后才 `_controller.clear()`，中间隔着
    // 若干帧：老 State 在 `if (!mounted) return` 处直接返回 ⇒ **输入框不清空**、
    // 草稿缓存也不清。同时输入组从"抬升 28% 视口 + 96% 宽 + 高 96"一帧跳到
    // "贴底 + 满宽 + 高 34"（940×900 下纵向 ≈ 351px），就是用户说的"跳转"。
    //
    // 修法：父链固定为 `AnimatedPadding > Center > AnimatedContainer`，
    // 两种态只在**参数**上不同（抬升 / 限宽 / 输入框最小高），由 200ms 过渡。
    // 参数变化不换 widget 类型 ⇒ State 不重建 ⇒ 清空逻辑照常走完。
    final double rise =
        empty ? EmptyStateMetrics.composerRise(viewport.maxHeight) : 0;
    final double width = empty
        ? EmptyStateMetrics.composerWidth(viewport.maxWidth)
        : viewport.maxWidth;
    final Widget composer = Column(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        MessageInput(
          // 空会话输入框加高（按视口比例），有消息后回落到常规 34。
          // 这一项也是**动画参数**：跟着同一段过渡一起收，不再硬切。
          fieldMinHeight:
              empty ? EmptyStateMetrics.fieldHeight(viewport.maxHeight) : 34,
                  // 草稿按 team + session 隔离（M9 Q6）：切 agent/会话各自恢复
                  // 自己没发完的文本与附件，互不串味（终端模式期间它被移出树，
                  // 草稿靠缓存活着，切回来原样还在）
                  cacheKey: '${agent.id}::$_currentSessionId',
                  // 新手引导最后一步把 demo 那句话预填进来（只填不发）
                  prefill: ComposerPrefillRequest.instance,
                  onSend: _handleSend,
                  // 视角切换器：发送键左侧（用户 2026-10-04 要求的落点）
                  bottomTrailing: SubagentViewSwitcher(
                    ownerAgentId: agent.id,
                    ownerName: agent.name,
                    currentSubagentId: _effectiveViewId,
                    onSelect: _switchView,
                    // 下拉条目要看得见"它此刻在不在跑"（用户 2026-10-03）：**只读**传入
                    // 面板已有的那份子级运行态（不带它回 SubagentTranscript，也不影响
                    // 主视角的发送键/停止键——那条只看 own_running）。
                    workingIds: _workingSubagents,
                  ),
                  // 生成中且没输入内容时，右下角那个位置变成**停止键**（用户 2026-10-04；
                  // 开始打字就换回发送键）。看临时员工视角时看的是**它自己**的状态：
                  // 停止/发消息都只作用在它身上。
                  busy: _viewTargetIsWorking(agent.id),
                  // 两级停止（用户 2026-11-28）：已请求停止但还没收尾 ⇒ 键变红 + 转圈，
                  // 再点一次走强制停止（关掉在途工具）。
                  stopping: _stoppingTargets.contains(
                    sessionStateKey(
                      _effectiveViewId.isEmpty
                          ? agent.id
                          : _effectiveViewId,
                      _currentSessionId,
                    ),
                  ),
                  onStop: _handleStop,
                  // 等待发送槽（用户 2026-11-21）：生成中按发送先躺在这里，
                  // 等这一轮跑完再插入；可随时取出修改或取消。
                  pendingSends: _pendingSendsForCurrentTarget(agent.id),
                  onCancelPending: (PendingSend pending) {
                    setState(() {
                      _pendingSends.removeWhere(
                        (PendingSend p) => p.id == pending.id,
                      );
                    });
                  },
                  onEditPending: (PendingSend pending) {
                    setState(() {
                      _pendingSends.removeWhere(
                        (PendingSend p) => p.id == pending.id,
                      );
                    });
                  },
                ),
        // 快捷指令 chip：点击即作为用户消息发出。
        //
        // 容器常驻、内容随空态淡入淡出（2026-12-13）：这里是空态与常规态
        // **唯一**曾经整块增删的子树，若它仍然 `if (empty)` 增删，composer 这一列
        // 的子节点数会变，`MessageInput` 仍可能被重建（元素复用按槽位）。
        AnimatedSize(
          duration: _kComposerTransition,
          curve: Curves.easeOutCubic,
          alignment: Alignment.topCenter,
          child: empty
              ? Padding(
                  // 与输入框的间距同样按视口比例（旧值是写死的 48px）
                  padding: EdgeInsets.only(
                    top: EmptyStateMetrics.chipGap(viewport.maxHeight),
                  ),
                  child: Wrap(
                    alignment: WrapAlignment.center,
                    spacing: 14,
                    children: <Widget>[
                      _quickPrompt('项目理解',
                          '请阅读并分析当前工作区的代码，向我解释这个项目的整体架构、核心功能以及主要使用的技术栈。'),
                      _quickPrompt('代码审查',
                          '请审查当前工作区的代码，找出潜在的 bug、性能问题与代码风格问题，并给出具体的改进建议。'),
                      _quickPrompt('文档生成',
                          '请为当前工作区的代码生成一份清晰的文档，包括项目概述、模块划分、关键类与函数说明以及使用方式。'),
                      _quickPrompt('工具脚本',
                          '请根据当前项目的需要，帮我编写一个实用的工具脚本，并说明它的用途、参数和运行方式。'),
                    ],
                  ),
                )
              : const SizedBox.shrink(),
        ),
      ],
    );
    // 同一个父链跑两种态：只换参数（抬升 / 限宽），由过渡吃掉那约 351px 的位移。
    return AnimatedPadding(
      duration: _kComposerTransition,
      curve: Curves.easeOutCubic,
      padding: EdgeInsets.only(bottom: rise),
      child: Center(
        child: AnimatedContainer(
          duration: _kComposerTransition,
          curve: Curves.easeOutCubic,
          width: width,
          child: composer,
        ),
      ),
    );
  }

  /// 一颗「点击即发出」的快捷指令 chip（hover 有反馈，见 [_QuickPromptChip]）。
  Widget _quickPrompt(String label, String prompt) => _QuickPromptChip(
        label: label,
        onTap: () => unawaited(_handleSend(prompt, const <String>[])),
      );

  /// 全局驿站转来的切换请求（焦点不在中栏时；见 [TerminalToggleRequest]）。
  ///
  /// 这里再判一次 mounted / 有没有 agent：请求是**广播**，面板可能已经卸载，
  /// 或者当前根本没有选中的 agent（那时没有「对应工作区」可开终端）。
  /// 引导请求「选择工作目录」：转交给既有的目录选择流程（含团队 TOP / SSH 那套规则）。
  void _onWorkspacePickRequested() {
    if (widget.selectedAgent == null) return;
    unawaited(_pickWorkingDirectory());
  }

  void _onTerminalToggleRequested() {
    if (!mounted || widget.selectedAgent == null) return;
    _toggleTerminal();
  }

  /// Ctrl+J：在「对话输入框」与「集成终端」之间切换。
  ///
  /// **主动展开**的含义：打开时按面板高的 40%（夹 160–420）给一个起步高度，
  /// 并把焦点交给终端——用户按完 Ctrl+J 就能直接打字，不用再点一下。
  void _toggleTerminal() {
    if (widget.selectedAgent == null) return; // 没选 agent 就没有「对应工作区」
    setState(() {
      _terminalMode = !_terminalMode;
      if (_terminalMode) {
        _terminalHeight = (MediaQuery.sizeOf(context).height * 0.4).clamp(
          160.0,
          420.0,
        );
      }
    });
  }

  /// 终端与消息区之间的拖拽分隔条
  Widget _buildTerminalDivider() {
    return MouseRegion(
      cursor: SystemMouseCursors.resizeRow,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onVerticalDragUpdate: (DragUpdateDetails d) {
          setState(() {
            _terminalHeight = (_terminalHeight - d.delta.dy).clamp(
              140.0,
              640.0,
            );
          });
        },
        child: SizedBox(
          height: 7,
          child: Center(
            child: Container(height: 1, color: Theme.of(context).dividerColor),
          ),
        ),
      ),
    );
  }

  /// 构建标题栏（Agent 名称 + 本地运行开关 + 状态 + 停止/teammates/压缩按钮）
  Widget _buildTitleBar(Agent? agent) {
    final cs = Theme.of(context).colorScheme;
    // 看临时员工的过程时，标题就是它（**同一个窗口**，不新开页面）
    final String viewId = _effectiveViewId;
    final List<ChatMessage> viewTranscript = _viewTranscript();
    final bool inSubagentView = viewId.isNotEmpty;
    final String? title = agent == null
        ? null
        : viewTitle(
            subagentId: viewId,
            agentName: agent.name,
            transcript: viewTranscript,
          );
    // 当前**会话**是否在工作（per-session：别的会话在跑不该把这里点亮）
    final bool working =
        agent != null && _sessionWorking(agent.id, _currentSessionId);
    // 当前 agent 是否在压缩上下文（compacting 状态，与 working 可并存：
    // working 是 agent 级、compacting 是会话级，跨会话可同时发生）
    final bool compacting =
        agent != null && _compactingAgents.contains(agent.id);
    return Container(
      // 用户 2026-12-05：与左栏标题行同一口径——不铺自己的底色、不画底线，
      // 顶部与内容共用一块底（"上下不切开"），按钮浮在上面；标题文字区兼作
      // 窗口拖动区（系统标题栏已摘掉，见 windows/runner/win32_window.cpp）。
      height: 44,
      padding: const EdgeInsets.symmetric(horizontal: 4),
      child: Row(
        children: <Widget>[
          // 运行模式两态开关（消息窗口左上：local / ssh，M9 Q2 删除 cloud）
          _buildModeSwitch(cs),
          // 工作目录选择（仅本地模式启用时显示）
          if (_localEnabled) _buildWorkingDirSelector(cs),
          // SSH 远端主机标签（仅 SSH 模式启用时显示）
          if (_sshEnabled) _buildSshHostLabel(cs),
          // Agent 名称
          Expanded(
            child: WindowDragArea(
              child: Padding(
              padding: const EdgeInsets.only(left: 8),
              child: Row(
                children: <Widget>[
                  Flexible(
                    child: Text(
                      title ?? '未选择',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  // 临时员工视角：紧跟一句"谁召来的 · 第几层"（措辞与团队的层级分开）
                  if (inSubagentView) ...<Widget>[
                    const SizedBox(width: 8),
                    Flexible(
                      child: Text(
                        viewSubtitle(
                          callerName: SubagentTranscript.instance.callerNameOf(
                            viewId,
                            ownerAgentId: agent?.id ?? '',
                            ownerName: agent?.name ?? '',
                          ),
                          transcript: viewTranscript,
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 11,
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                    ),
                  ],
                  if (working) ...<Widget>[
                    const SizedBox(width: 8),
                    SizedBox(
                      width: 12,
                      height: 12,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: cs.primary,
                      ),
                    ),
                    const SizedBox(width: 4),
                    const Text(
                      '工作中',
                      style: TextStyle(fontSize: 11, color: Colors.orange),
                    ),
                  ],
                  if (compacting) ...<Widget>[
                    const SizedBox(width: 8),
                    SizedBox(
                      width: 12,
                      height: 12,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: cs.tertiary,
                      ),
                    ),
                    const SizedBox(width: 4),
                    Text(
                      '压缩中',
                      style: TextStyle(fontSize: 11, color: cs.tertiary),
                    ),
                  ],
                ],
              ),
            ),
            ),
          ),
          if (agent != null && _sessionsError.isNotEmpty)
            IconButton(
              tooltip: '会话列表加载失败：$_sessionsError\n点击重试',
              icon: Icon(
                Icons.error_outline,
                size: 18,
                color: Theme.of(context).colorScheme.error,
              ),
              onPressed: () => unawaited(_loadSessions()),
            ),
          // 新建会话（用户 2026-12-06：对话页顶部不再放「会话选择」——切会话在左栏的
          // 会话列表里，这里只保留"建一个新的"这一件事，所以只留一颗「+」）。
          if (agent != null)
            Padding(
              padding: const EdgeInsets.only(left: 8),
              child: IconButton(
                key: const ValueKey<String>('message-session-create'),
                tooltip: inSubagentView
                    ? '正在看临时员工的过程：先切回主会话再新建会话'
                    : '新建会话',
                icon: const Icon(Icons.add_circle_outline, size: 20),
                color: cs.primary,
                // 看临时员工的过程时锁住（新建 = 切走这一屏，与左栏同一口径）
                onPressed: inSubagentView
                    ? null
                    : () => unawaited(_handleCreateSession()),
              ),
            ),
          if (agent != null)
            IconButton(
              tooltip: '任务规范 Spec',
              icon: const Icon(Icons.auto_awesome, size: 20),
              onPressed: () => _openSpecPanel(agent),
            ),
          if (agent != null)
            IconButton(
              tooltip: (agent.pendingMemberCount > 0)
                  ? '查看 teammates 工作进度（有 ${agent.pendingMemberCount} 名成员'
                        '等待分配模型 / 审核）'
                  : '查看 teammates 工作进度',
              icon: _buildTeammatesIcon(agent),
              onPressed: () => _openTeammatesWindow(agent),
            ),
          // 停止键**搬到了输入框右下**（占发送键的位置：生成中且没输入内容时出现，
          // 一开始打字就换回发送键）——用户 2026-10-04。标题栏不再重复放一个。
          if (agent != null)
            IconButton(
              tooltip: compacting ? '正在压缩中' : '压缩上下文',
              icon: Icon(
                Icons.compress,
                size: 20,
                color: compacting ? cs.outline : null,
              ),
              // 压缩期间禁用：后端按会话粒度互斥（防双击并发压缩），
              // 工作中由后端返回 agent_working 提示，不在此拦截
              onPressed: compacting ? null : () => _compactContext(agent.id),
            ),
          // 折叠中栏（用户 2026-10-04：「中间页支持折叠」）：放在标题栏最右端
          // ——它紧挨着中栏与右栏的分隔条，折叠方向（chevron 指向左边）与
          // 右栏那颗「折叠右侧栏」的 chevron_right 是同一套方向语言。
          // 未选 Agent 时也在：那时中栏只剩一句提示，更该让得出去。
          if (widget.onCollapse != null)
            IconButton(
              tooltip: '折叠中栏',
              icon: const Icon(Icons.chevron_left, size: 20),
              onPressed: widget.onCollapse,
            ),
        ],
      ),
    );
  }

  /// 构建运行模式两态开关（消息窗口左上，local / ssh）
  Widget _buildModeSwitch(ColorScheme cs) {
    return SizedBox(
      width: 36,
      height: 36,
      child: ModeSwitchButton(
        mode: _currentMode,
        locked: _modeLocked,
        onSelect: _switchMode,
        // 移动端不支持本机目录执行，隐藏「本地执行」菜单项
        showLocal: !isMobile,
      ),
    );
  }

  /// 构建 SSH 远端主机标签（仅 SSH 模式启用时显示）
  Widget _buildSshHostLabel(ColorScheme cs) {
    final String host = (_sshConfig['host'] as String?) ?? '';
    final String username = (_sshConfig['username'] as String?) ?? '';
    final String label = username.isNotEmpty && host.isNotEmpty
        ? '$username@$host'
        : host;
    return ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 140),
      child: Padding(
        padding: const EdgeInsets.only(right: 4),
        child: Text(
          label.isEmpty ? 'SSH' : label,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(fontSize: 11, color: Colors.orange),
        ),
      ),
    );
  }

  /// 构建工作目录选择器（仅本地模式启用时显示）
  Widget _buildWorkingDirSelector(ColorScheme cs) {
    final String displayPath = _basename(_localWorkingDir ?? '');
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 100),
          child: GestureDetector(
            onTap: _pickWorkingDirectory,
            child: Text(
              displayPath.isEmpty ? '选择目录' : displayPath,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant),
            ),
          ),
        ),
        SizedBox(
          width: 28,
          height: 28,
          child: IconButton(
            padding: EdgeInsets.zero,
            icon: Icon(Icons.folder_open, size: 16, color: cs.primary),
            onPressed: _pickWorkingDirectory,
            tooltip: '选择工作目录',
          ),
        ),
      ],
    );
  }

  /// 打开 teammates 工作进度窗口
  ///
  /// 窗口内成员配置（赋模型 / 审核）变更时经 [MessagePanel.onAgentsChanged]
  /// 让父页面重拉 agent 列表，使待处理成员红点在配置完成后立即消失；
  /// 关闭窗口后再兜底刷新一次。
  Future<void> _openTeammatesWindow(Agent agent) async {
    // 会话未就绪（首次加载 / 刚切换 agent，_loadSessions 尚未返回）时不得
    // 回退默认会话：否则窗口按 session_default 过滤，显示的是默认会话的
    // 成员进度而非当前会话。此时拒绝打开并提示，待会话确定后再进入。
    final String? sessionId = _currentSession?.sessionId;
    if (sessionId == null || sessionId.isEmpty) {
      AppToast.auto(context, '会话加载中，请稍候再打开工作进度');
      return;
    }
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => TeammatesWindowPage(
          agent: agent,
          // 透传当前会话：进度页历史/实时 WS 按该成员+该会话过滤，
          // 避免把该成员其他会话的工作进度混进当前窗口（跨会话）。
          sessionId: sessionId,
          // 成员配置变更 → 重拉 agent 列表，刷新待处理成员红点
          onMembersChanged: widget.onAgentsChanged,
        ),
      ),
    );
    if (!mounted) return;
    // 关闭窗口兜底刷新（成员可能被其它入口改动过）
    widget.onAgentsChanged?.call();
  }

  /// 当前真正生效的视角 id（防御）：要看的临时员工必须还在这一屏的过程分栏里。
  ///
  /// 为什么要有它：过程分栏每帧按整份消息流重建（[SubagentTranscript.sync]），换会话 /
  /// 整表重拉之后那个 id 可能已经不存在了——那时**回到主会话**，而不是显示一个空屏。
  String get _effectiveViewId =>
      _viewSubagentId.isNotEmpty &&
          SubagentTranscript.instance.ids.contains(_viewSubagentId)
      ? _viewSubagentId
      : '';

  List<ChatMessage> _viewTranscript() =>
      SubagentTranscript.instance.of(_effectiveViewId);

  /// 切换视角（空串 = 回主会话）：**就地换**——用户 2026-10-04 明确要求不新开窗口，
  /// 借父 agent 的窗口把对话数据与上下文长度条换成它的。
  ///
  /// 进入某个临时员工的视角时，顺带拉一次它的**落盘复查**（[ApiService.getSubagentTranscript]）：
  /// 过程本来就随会话落盘，但分栏以前只能从**窗口化**的消息流里攒（不变量 19 只热视口附近），
  /// 老过程被淘汰 / 重启后只热末尾一段时，详情页就"入口还在、点进去是空的"（用户 2026-10-11：
  /// 「subagent 的工作数据不落盘，导致非常不稳定」）。这条通路一次取全，合并进分栏
  /// （[SubagentTranscript.mergeTranscript]），不依赖窗口恰好加载了什么。
  ///
  /// **跨会话不保留**照旧是硬不变量：核心只认本会话名册，查别的会话回 404；面板因此按
  /// `(agent, 会话, id)` 记账，换会话 / 切 agent 后重新拉。失败**不清空**已有分栏（与名册
  /// 拉取同一降级口径：窗口里活着的实时尾巴照旧能看）。
  void _switchView(String subagentId) {
    if (subagentId == _viewSubagentId) return;
    setState(() {
      _viewSubagentId = subagentId;
      // 换视角 = 换一份消息：滚动位置与"跳到最新"按新视角重来（一次性跳底 token）
      _feed.requestJumpToNewest();
      _scrollRevision++;
    });
    if (subagentId.isNotEmpty) {
      unawaited(_replaySubagentTranscript(subagentId));
    }
    // 换到的视角可能早就空闲了（它跑完时你正在看别处）：补一次可插入时机
    unawaited(_drainPendingSends());
  }

  /// 本次会话里已经复查过的临时员工 id（按到达顺序，幂等判据）。
  ///
  /// 换会话 / 切 agent 时清掉（见 [didUpdateWidget] 与 [_handleSelectSession] 里
  /// `SubagentTranscript.clear` 的同几处）。
  final Set<String> _replayedSubagentIds = <String>{};

  /// 拉一次某临时员工的**全部落盘工作数据**并合并进分栏（[ApiService.getSubagentTranscript]）。
  Future<void> _replaySubagentTranscript(String subagentId) async {
    final Agent? agent = widget.selectedAgent;
    if (agent == null) return;
    if (!_replayedSubagentIds.add(subagentId)) return; // 同一会话里只拉一次
    final String sid = _currentSessionId;
    try {
      final List<ChatMessage> transcript =
          await ApiService.getSubagentTranscript(agent.id, subagentId, sessionId: sid);
      if (!mounted) return;
      // 拉取期间换 agent / 换会话（窗口整表作废过）⇒ 这一份已属于别的会话，丢掉
      if (sid != _currentSessionId) return;
      if (agent.id != (widget.selectedAgent?.id ?? '')) return;
      SubagentTranscript.instance.mergeTranscript(subagentId, transcript);
    } catch (e) {
      _replayedSubagentIds.remove(subagentId); // 下次进这个视角还能再试
      debugPrint('临时员工工作数据复查失败（${agent.id}/$sid/$subagentId）：$e');
    }
  }

  /// 右下角那个键该看谁的"工作中"：主会话看**当前会话**，临时员工视角看**它自己**。
  bool _viewTargetIsWorking(String agentId) {
    final String viewId = _effectiveViewId;
    if (viewId.isNotEmpty) return _workingSubagents.contains(viewId);
    return _sessionWorking(agentId, _currentSessionId);
  }

  /// 拉一次运行状态快照，补齐「工作中」真值（停止键的唯一恢复路径）。
  ///
  /// 为什么必须有这条：`agent_status` 是**瞬时帧**，界面只靠它记 `_workingAgents`。
  /// UI 热应用重启、断线重连、站点队列溢出丢帧之后，这一帧就再也补不回来——
  /// 表现正是「在生成，但右下角还是发送键」。`GET /api/agents/state` 与
  /// tree.agent 的 `agent.state.list` 是同一份实现（晚订阅者的权威读法），
  /// 面板在初始化 / 连接建立 / 站点重对齐 / 插件生命周期广播 / 兜底轮询
  /// 各对齐一次即可自愈。
  ///
  /// 失败**保持现状**（不能让一次网络抖动把已确认的 working 抹掉）。
  ///
  /// 为什么是"退避重试"而不是"失败就放弃"：核心先起 UI、后起 `tree.agent`
  /// （实测差 ~20s），UI 启动时这一次请求会拿到「agent 不存在」。只发一次的话，
  /// 重启后第一轮的停止键就永远没有真值来源。
  Future<void> _syncRunningState({int attempts = 3, int attempt = 0}) async {
    const List<Duration> retryDelays = <Duration>[
      Duration(seconds: 2),
      Duration(seconds: 5),
      Duration(seconds: 10),
    ];
    Map<String, dynamic> data;
    try {
      data = await ApiService.getAgentStates();
    } catch (error) {
      final bool last = attempt >= attempts - 1;
      debugPrint(
        '[消息] 运行状态快照拉取失败（第 ${attempt + 1}/$attempts 次'
        '${last ? '，保持现状' : '，稍后重试'}）：$error',
      );
      if (last || !mounted) return;
      // **定时器要能被 dispose 取消**：`Future.delayed` 在组件销毁之后仍是一个
      // pending timer（离屏的 MessagePanel 不该还在等重试），测试里会直接判
      // "A Timer is still pending even after the widget tree was disposed"。
      _runningStateRetry?.cancel();
      _runningStateRetry = Timer(
        retryDelays[attempt % retryDelays.length],
        () {
          if (mounted) {
            unawaited(_syncRunningState(attempts: attempts, attempt: attempt + 1));
          }
        },
      );
      return;
    }
    if (!mounted) return;
    final List<dynamic> agents = data['agents'] as List<dynamic>? ?? const [];
    final Set<String> working = <String>{};
    final Set<String> compacting = <String>{};
    // 压缩也是**会话级**真值：这份集合决定"这时候发的消息先储存"。
    final Set<String> compactingSessions = <String>{};
    // per-session（2026-11-25）：快照的 `sessions[].own_running` 是每个会话的真值。
    final Set<String> workingSessions = <String>{};
    final Set<String> sessionScopedAgents = <String>{};
    for (final dynamic raw in agents) {
      if (raw is! Map) continue;
      final String id = (raw['agent_id'] ?? '').toString();
      if (id.isEmpty) continue;
      if ((raw['state'] ?? '').toString() == 'compacting') compacting.add(id);
      // `own_running` 是「这个 agent 自己这一轮在跑」，与主视角停止键的口径
      // 逐字一致（名下临时员工在跑不算）。
      final List<dynamic> sessions =
          raw['sessions'] as List<dynamic>? ?? const <dynamic>[];
      bool ownRunning = false;
      for (final dynamic s in sessions) {
        if (s is! Map) continue;
        final String sid = (s['session_id'] ?? '').toString();
        final String sessionState = (s['state'] ?? '').toString();
        if (sid.isNotEmpty && sessionState == 'compacting') {
          compactingSessions.add(sessionStateKey(id, sid));
        }
        final bool sessionRunning = s['session_running'] == true ||
            s['own_running'] == true ||
            sessionState == 'working' ||
            sessionState == 'compacting';
        if (sid.isEmpty) continue;
        sessionScopedAgents.add(id);
        if (sessionRunning) {
          workingSessions.add(sessionStateKey(id, sid));
          ownRunning = true;
        }
      }
      if (ownRunning) working.add(id);
    }
    setState(() {
      _workingAgents
        ..clear()
        ..addAll(working);
      _workingSessions
        ..clear()
        ..addAll(workingSessions);
      _sessionScopedAgents
        ..clear()
        ..addAll(sessionScopedAgents);
      _compactingAgents
        ..clear()
        ..addAll(compacting);
      _compactingSessions
        ..clear()
        ..addAll(compactingSessions);
    });
    // 快照说有东西在跑 ⇒ 起兜底轮询（都空闲则收掉，不留空转定时器）。
    _ensureWorkingPoll();
    // 快照是"晚订阅者的权威读法"：对齐后同样可能刚好是可插入时机
    unawaited(_drainPendingSends());
  }

  /// 按 [_workingAgents] / [_workingSessions] 起停兜底轮询：空闲时不跑任何定时器。
  ///
  /// 为什么按「有工作中」才跑：空转请求没有意义；而只要界面还认为有人在跑，
  /// 就必须有一个不依赖任何事件通道的真值来源（见 [_pollRunningState]）。
  void _ensureWorkingPoll() {
    if (!mounted) return;
    if (_workingAgents.isEmpty && _workingSessions.isEmpty) {
      _workingPoll?.cancel();
      _workingPoll = null;
      return;
    }
    if (_workingPoll != null) return;
    _workingPoll = Timer.periodic(_workingPollInterval, (_) {
      unawaited(_pollRunningState());
    });
  }

  /// 兜底一拍：拉运行态真值；工作集合变化时顺手把末尾页对齐一次。
  ///
  /// 为什么「变了」才拉末尾页：热重启丢了 `tool_end` 的典型形状就是本地一直
  /// working、快照却报全部 idle；两者不一致 = 缺口真的发生过，此时才需要从
  /// 落库历史把工具卡恢复成结束态（正常生成中每次轮询都重拉一整页太浪费）。
  Future<void> _pollRunningState() async {
    if (!mounted || _pollingRunning) return;
    _pollingRunning = true;
    try {
      final Set<String> before = Set<String>.of(_workingAgents);
      final Set<String> beforeSessions = Set<String>.of(_workingSessions);
      await _syncRunningState(attempts: 1);
      if (!mounted) return;
      _ensureWorkingPoll();
      final bool changed =
          before.length != _workingAgents.length ||
          !before.containsAll(_workingAgents) ||
          beforeSessions.length != _workingSessions.length ||
          !beforeSessions.containsAll(_workingSessions);
      if (changed) await _reconcileTail();
    } finally {
      _pollingRunning = false;
    }
  }

  /// 运行态 + 末尾页的**一次重对齐**（热重启 / 事件站缺口后的自愈入口）。
  ///
  /// 为什么要连末尾页一起拉：`tool_end` 丢在重启窗口里时，本地那张工具卡永远
  /// 停在「执行中」；落库历史里它早已是结束态，只有把末尾页重新落进窗口才能
  /// 把它收掉。两步都只读真值，不改用户的编辑态 / 滚动位置。
  Future<void> _realign(String reason) async {
    if (!mounted || widget.selectedAgent == null) return;
    debugPrint('[消息] $reason ⇒ 重对齐运行状态与末尾页');
    await _syncRunningState();
    if (!mounted) return;
    await _reconcileTail();
  }

  /// 重新拉一次**当前会话的末尾页**，原地合并进窗口（不整表作废、不贴底）。
  ///
  /// 与 [_loadHistory] 的区别只在落地方式：那份是首屏 / 换会话，走
  /// [_applyTailPage]（`resetTail` + 直达底部）——用在这里会打断用户滚动。
  /// 这里用 [MessageFeed.replacePersisted]：只把**同一批 id 的对象换成落库版本**，
  /// 所以「没有 tool_end 的工具卡」会恢复成结束态，而视口不动、也不闪空态。
  ///
  /// 去重仍由 [_replayGuard] 负责：落库页的 id 一律封口，迟到重播的
  /// `msg_start` / `tool_start` 不会再长出第二张卡。
  Future<void> _reconcileTail() async {
    final Agent? agent = widget.selectedAgent;
    if (agent == null || _historyLoading) return;
    if (_tailReconciling) return; // 多个触发点同时到达时只跑一份请求
    final String sid = _currentSessionId;
    final int epoch = _windowEpoch;
    _tailReconciling = true;
    try {
      final HistoryPage page = await _fetchTail(agent.id, sid);
      if (!mounted) return;
      // 拉取期间换了 agent / 会话 / 窗口被作废 ⇒ 这一份已经属于别人，丢掉
      if (epoch != _windowEpoch) return;
      if (agent.id != (widget.selectedAgent?.id ?? '')) return;
      if (sid != _currentSessionId) return;
      final List<ChatMessage> tail = page.messages
          .map(ChatMessage.fromJson)
          .toList(growable: false);
      if (tail.isEmpty) return;
      setState(() {
        // 只把**同 id 的对象换成落库版本**（工具卡恢复结束态），不重排窗口、
        // 不贴底——反向列表里已渲染行的位置也因此不变。
        _feed.replacePersisted(total: page.total, messages: tail);
        // 落库历史是终稿：封口，避免重播的 start/chunk 再长出重复卡片。
        _replayGuard.sealAll(tail.map((ChatMessage m) => m.id));
          _scrollRevision++;
      });
    } catch (e) {
      // 读不到就保持现状（下一次触发或兜底轮询会再试，不清空、不报错态）
      debugPrint('[消息] 末尾页重对齐失败（保持现状）：$e');
    } finally {
      _tailReconciling = false;
    }
  }

  /// 临时员工视角的正文区：一行身份条 + 它的完整过程（**同一个窗口**里换掉消息列表）。
  Widget _buildSubagentView(String subagentId) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    final Agent? agent = widget.selectedAgent;
    return ListenableBuilder(
      listenable: SubagentTranscript.instance,
      builder: (BuildContext context, Widget? child) {
        final List<ChatMessage> transcript = SubagentTranscript.instance.of(
          subagentId,
        );
        final String caller = SubagentTranscript.instance.callerNameOf(
          subagentId,
          ownerAgentId: agent?.id ?? '',
          ownerName: agent?.name ?? '',
        );
        final ContextReading? reading = subagentContext(transcript);
        return ListView(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 20),
          children: <Widget>[
            Container(
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: cs.surfaceContainerHighest.withValues(alpha: 0.35),
                borderRadius: BorderRadius.circular(AppRadius.md),
                border: Border.all(color: cs.primary.withValues(alpha: 0.35)),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Row(
                    children: <Widget>[
                      Icon(Icons.badge_outlined, size: 15, color: cs.primary),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          '${viewSubtitle(callerName: caller, transcript: transcript)}'
                          ' · $subagentId',
                          style: TextStyle(
                            fontSize: 12,
                            color: cs.onSurfaceVariant,
                          ),
                        ),
                      ),
                      // 它自己的实时状态（用户可以直接停止/追问它，所以必须看得见）
                      Text(
                        _workingSubagents.contains(subagentId) ? '工作中' : '空闲',
                        style: TextStyle(
                          fontSize: 11,
                          color: _workingSubagents.contains(subagentId)
                              ? Colors.orange
                              : cs.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                  if (reading != null) ...<Widget>[
                    const SizedBox(height: 4),
                    Text(
                      subagentUsageLine(transcript) ?? '',
                      style: TextStyle(
                        fontSize: 11,
                        color: cs.onSurfaceVariant,
                      ),
                    ),
                  ],
                ],
              ),
            ),
            const SizedBox(height: 8),
            Text(
              '你可以直接在这里给它发消息（它在跑时右下角那颗键是**停止**）；'
              '它自然跑完会把报告注入发起者会话；**你停的那一轮不会**——原因由你自己说。',
              style: TextStyle(
                fontSize: 11,
                color: cs.onSurfaceVariant,
                height: 1.4,
              ),
            ),
            const SizedBox(height: 12),
            SubagentProcessList(
              messages: transcript,
              emptyHint:
                  '还没有收到它的过程消息：它可能刚被召来（正在准备），'
                  '也可能这一轮只有报告。',
            ),
          ],
        );
      },
    );
  }

  /// teammates 入口图标：有待处理成员时叠一个红色小圆点。
  ///
  /// 与 Agent 列表的红点同一口径（成员未分配模型 / 待审核）。用角标而非替换
  /// 图标，保证入口位置与形状不变，只增加一个"有事要做"的信号。
  Widget _buildTeammatesIcon(Agent agent) {
    const Widget icon = Icon(Icons.hub, size: 20);
    if (agent.pendingMemberCount <= 0) return icon;
    return Stack(
      clipBehavior: Clip.none,
      children: <Widget>[
        icon,
        Positioned(
          right: -2,
          top: -2,
          child: Container(
            width: 9,
            height: 9,
            decoration: BoxDecoration(
              color: const Color(0xFFEF4444),
              shape: BoxShape.circle,
              border: Border.all(
                color: Theme.of(context).colorScheme.surface,
                width: 1,
              ),
            ),
          ),
        ),
      ],
    );
  }

  /// 打开任务规范（Spec）面板
  void _openSpecPanel(Agent agent) {
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => SpecPanel(agent: agent, sessionId: _currentSessionId),
      ),
    );
  }

  // ==================== 多会话管理 ====================

  /// 切换会话：清空当前消息列表并加载目标会话历史
  void _handleSelectSession(ChatSession session) {
    final Agent? agent = widget.selectedAgent;
    if (agent == null) return;
    if (session.sessionId == _currentSessionId) return;
    setState(() {
      _currentSession = session;
      _clearWindow();
      _scrollRevision++;
      // 临时员工属于**当前会话**：换会话就回主会话视角（否则会看着上一个会话的过程）
      _viewSubagentId = '';
    });
    _lastSessionByAgent[agent.id] = session.sessionId;
    _syncKnownSessions();
    widget.onSessionChanged?.call(_currentSessionId);
    _loadHistory();
    // 切到的会话可能早就空闲了：补一次可插入时机（等待槽按会话各自排队）
    unawaited(_drainPendingSends());
  }

  /// 新建会话：创建后自动选中并切换
  Future<void> _handleCreateSession() async {
    final Agent? agent = widget.selectedAgent;
    if (agent == null) return;
    try {
      final ChatSession session = await ApiService.createSession(agent.id);
      if (!mounted) return;
      setState(() {
        // 插到最前：列表按最近活跃倒序（后端 `sessions()` 即此口径），刚建的会话
        // 活跃时间就是现在，追加到尾部会让它排在最下（2026-11-26 报告）。
        _sessions.insert(0, session);
        _currentSession = session;
        _clearWindow();
        _scrollRevision++;
        _viewSubagentId = '';
      });
      _lastSessionByAgent[agent.id] = session.sessionId;
      _syncKnownSessions();
      widget.onSessionChanged?.call(_currentSessionId);
      _loadHistory();
    } catch (e) {
      if (!mounted) return;
      AppToast.auto(context, '新建会话失败：$e');
    }
  }

  /// 重命名会话（弹窗输入新标题）
  Future<void> _handleRenameSession(ChatSession session) async {
    final Agent? agent = widget.selectedAgent;
    if (agent == null) return;
    final TextEditingController controller = TextEditingController(
      text: session.title,
    );
    final String? newTitle = await showDialog<String>(
      context: context,
      builder: (BuildContext dialogContext) => AlertDialog(
        title: const Text('重命名会话'),
        content: TextField(
          controller: controller,
          autofocus: true,
          maxLength: 50,
          decoration: const InputDecoration(labelText: '会话标题'),
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () =>
                Navigator.of(dialogContext).pop(controller.text.trim()),
            child: const Text('确定'),
          ),
        ],
      ),
    );
    controller.dispose();
    if (newTitle == null || newTitle.isEmpty) return;
    try {
      await ApiService.renameSession(agent.id, session.sessionId, newTitle);
      if (!mounted) return;
      setState(() {
        _sessions = _sessions
            .map(
              (ChatSession s) => s.sessionId == session.sessionId
                  ? ChatSession(
                      sessionId: s.sessionId,
                      title: newTitle,
                      status: s.status,
                      createdAt: s.createdAt,
                      updatedAt: s.updatedAt,
                      selectedSpecIds: s.selectedSpecIds,
                    )
                  : s,
            )
            .toList();
      });
    } catch (e) {
      if (!mounted) return;
      AppToast.auto(context, '重命名失败：$e');
    }
  }

  /// 删除会话（默认会话不可删除）：确认后删除并切换到剩余会话
  Future<void> _handleDeleteSession(ChatSession session) async {
    final Agent? agent = widget.selectedAgent;
    if (agent == null || session.isDefault) return;
    final bool? confirmed = await showDialog<bool>(
      context: context,
      builder: (BuildContext dialogContext) => AlertDialog(
        title: const Text('删除会话'),
        content: Text('确定删除会话「${session.title}」吗？该会话的对话与上下文将被清除。'),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    try {
      await ApiService.deleteSession(agent.id, session.sessionId);
      if (!mounted) return;
      setState(() {
        _sessions = _sessions
            .where((ChatSession s) => s.sessionId != session.sessionId)
            .toList();
        // 若删除的是当前会话，切到剩余首个会话
        if (_currentSessionId == session.sessionId) {
          _currentSession = _sessions.isNotEmpty ? _sessions.first : null;
          _clearWindow();
          _scrollRevision++;
          if (mounted) {
            widget.onSessionChanged?.call(_currentSessionId);
          }
        }
      });
      // 同步更新该 agent 的上次浏览会话（删除当前会话时已切到剩余首个；
      // 删除非当前会话时值不变，赋值无副作用）
      _lastSessionByAgent[agent.id] = _currentSessionId;
      _syncKnownSessions();
      _loadHistory();
    } catch (e) {
      if (!mounted) return;
      AppToast.auto(context, '删除会话失败：$e');
    }
  }

  /// 触发后端上下文压缩（compact 按钮）
  Future<void> _compactContext(String agentId) async {
    try {
      // 前端重启后会话列表可能仍在异步加载中（_currentSession 为 null）：
      // 此时立即压缩会回退到空的默认会话，误报"无活跃的会话上下文"。
      // 先确保取到实际生效的会话（内部会恢复最近活跃会话）再压缩。
      if (_currentSession == null && _sessions.isEmpty) {
        await _loadSessions();
      }
      final Map<String, dynamic> result = await ApiService.compactAgent(
        agentId,
        sessionId: _currentSessionId,
      );
      if (!mounted) return;
      final bool compressed = result['compressed'] == true;
      final String reason = (result['reason'] ?? '') as String;
      final String message;
      if (compressed) {
        // 压缩**走了哪条路**（内置 / 插件中转站）+ 插件**为什么没接管**：两个键都是
        // 核心新加的可选键（旧核心不返回），缺键时文案与以前逐字一致。
        final String source = (result['source'] ?? '') as String;
        final String via = source == 'relay'
            ? '插件中转站压缩'
            : source == 'builtin'
            ? '内置压缩'
            : '';
        final String skip = ((result['relay_skip_reason'] ?? '') as String)
            .trim();
        final StringBuffer text = StringBuffer(
          '已压缩上下文（当前 ${result['context_size']} 条',
        );
        if (via.isNotEmpty) text.write('，来源：$via');
        if (skip.isNotEmpty) text.write('；插件未接管：$skip');
        text.write('）');
        message = text.toString();
      } else if (reason == 'no_active_session') {
        message = '该 agent 当前没有活跃的会话上下文';
      } else if (reason == 'too_few_messages') {
        message = '对话消息太少，暂无需压缩';
      } else if (reason == 'nothing_to_summarize') {
        message = '最近对话较短，暂无需压缩';
      } else if (reason == 'agent_working') {
        message = '该会话正在处理消息，请稍后再压缩';
      } else if (reason == 'already_compacting') {
        message = '该会话正在压缩中';
      } else {
        message = '上下文无需压缩';
      }
      AppToast.auto(context, message, duration: const Duration(seconds: 2));
    } catch (e) {
      if (!mounted) return;
      AppToast.auto(context, '压缩失败：$e');
    }
  }
}

/// 中间栏这一片视图状态（热重启）。
///
/// 只放"用户此刻看到哪一段"：窗口两端全局下标、锚点消息 id、是否跟随最新端、
/// 展开组 id。**不放消息内容**——那是领域事实，恢复时按核心历史重拉
/// （计划 §5.2 的 `middle`）。
class _MiddleStatePart extends UiStatePart {
  _MiddleStatePart({required this.panel});

  final _MessagePanelState panel;

  @override
  String get key => UiStatePartKeys.middle;

  @override
  Map<String, dynamic> snapshot() {
    final MessageFeed feed = panel._feed;
    final List<ChatMessage> rows = feed.loadedList;
    return <String, dynamic>{
      'window': <int>[feed.oldestIndex, feed.newestIndex],
      'total': feed.total,
      if (rows.isNotEmpty) 'anchor_id': rows.first.id,
      'following': feed.following,
      'expanded_runs': ExpandedRunsViewState.take?.call() ?? const <String>[],
    };
  }

  @override
  void restore(Map<String, dynamic> data) {
    ExpandedRunsViewState.adopt(data['expanded_runs']);
    final String anchor = '${data['anchor_id'] ?? ''}'.trim();
    if (anchor.isNotEmpty) panel._pendingRestoreAnchor = anchor;
  }
}

/// 空态里的快捷指令 chip：鼠标悬浮时底色抬升、边框转主色、光标变手型，
/// 点击即触发 [onTap]（作为用户消息发出）。用户 2026-12-06。
class _QuickPromptChip extends StatefulWidget {
  const _QuickPromptChip({required this.label, required this.onTap});
  final String label;
  final VoidCallback onTap;

  @override
  State<_QuickPromptChip> createState() => _QuickPromptChipState();
}

class _QuickPromptChipState extends State<_QuickPromptChip> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        onTap: widget.onTap,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 120),
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 9),
          decoration: BoxDecoration(
            color: _hovered ? cs.primary.withValues(alpha: 0.12) : null,
            borderRadius: BorderRadius.circular(999),
            border: Border.all(color: _hovered ? cs.primary : cs.outlineVariant),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Icon(Icons.bolt, size: 14, color: cs.primary),
              const SizedBox(width: 7),
              Text(widget.label,
                  style: TextStyle(
                    fontSize: 13,
                    color: _hovered ? cs.onSurface : cs.onSurfaceVariant,
                  )),
            ],
          ),
        ),
      ),
    );
  }
}
