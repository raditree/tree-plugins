import 'dart:async';
import 'dart:convert';

import '../compat/protocol_types.dart';
import '../llm/llm_agent_engine.dart';
import '../llm/llm_types.dart';
import '../message/inbox_ledger.dart';
import '../message/message_envelope.dart';
import '../message/notice_envelope.dart';

import '../plugin/agent_events.dart';
import '../settings/core_settings.dart';
import '../settings/domain_settings.dart';
import '../store/tree_store.dart';
import '../store/prompt_snapshot_log.dart';
import '../util/ids.dart';
import '../util/tokens.dart' as tokens;
import '../ws/ws_hub.dart';
import '../store/subagent_registry.dart';
import '../tool/subagent_tool.dart';
import 'agent_engine.dart';
import 'agent_instance.dart';
import 'compaction_service.dart';
import 'handover_service.dart';
import 'question_broker.dart';
import 'scripted_agent.dart';
import 'subagent_service.dart';
import 'workspace_prompt.dart';

/// 一次生成任务的取消令牌。
class _RunToken {
  /// 这一轮归属的 agent / 会话。运行键 = `agentId|sessionId`（见 [_runKey]）：
  /// **同一个 agent 的不同会话是两条独立任务链**，可以并行生成。
  String agentId = '';
  String sessionId = '';

  /// **归属的真实 agent**（只有临时员工轮非空 = 它的会话主人）。
  ///
  /// 用途：`stop` 与"新消息插话"要能连带停掉"父 agent 正在阻塞等待的那批临时员工"，
  /// 否则父那轮会一直卡在等一个没人管的子任务上。
  String ownerAgentId = '';

  bool cancelled = false;

  /// **迭代边界终止**：置真时，引擎在"一次完整响应 + 它的整个工具批"跑完后结束本轮。
  ///
  /// 2026-11-28 起**消息机不再置它**：在途 `direct` 消息（tip 与 task 同一条路）改为
  /// 走插入点（`_pendingInputs`），在一次 API 调用与它产生的工具调用跑完后的空窗期
  /// 注入，本轮继续，不再"结束本轮再开新轮"。字段保留：它仍是引擎的通用边界钩子
  /// （`AgentRunContext.shouldTerminate`），插件/测试仍可用它表达"本批跑完就收"。
  bool terminateAfterBatch = false;

  /// **工具层**认的取消：只认真取消（用户 `stop` / 删除 agent / 关服）。
  ///
  /// 与 [cancelled] 是两个量：[cancelled] 是**软**收敛信号；这一条是**硬**取消，
  /// 正在执行的工具与 `ask_user_question` 的在途等待才认它
  /// （见 [AgentRunContext.isHardCancelled]）。
  /// 用户 2026-10-04 断言：「任何工具调用执行期间不被插话打断，插入消息（包括
  /// terminal/subagent hook 完成消息）在工具调用期间必须排队等待」。
  bool hardCancelled = false;

  /// 这一轮是被**挂起（热重启）**打断的，而不是人叫停的。
  ///
  /// 与 [cancelled] 同时为真时含义是"我要退出进程，请尽快收敛，但这一轮**还要被
  /// 新世接续**"——所以收尾时既不播"已停止本轮生成。"（没人点停止），也不把台账
  /// 写成任何终态（保持 `inflight`，交给 [resumeFromSnapshot] 判续跑）。
  bool suspended = false;

  /// 本轮开始时刻（毫秒）：handover 切点用它区分“本轮新到的用户插话”与
  /// “启动本轮的那条用户消息”（后者在 token 创建之前落库）。
  int startedAt = 0;

  /// 这一轮是不是**人**叫停的（用户按停止 / 用户插话）。
  ///
  /// 与"系统内部收敛"刻意分开（用户 2026-10-04 的硬要求：停止后不用向父 agent 发结束
  /// 提示，用户自己说原因；但**其它原因导致的中止必须报**）。系统内部的收敛有两类，
  /// 都不算人叫停：hook 提示唤醒（wake）、以及别的临时员工完成报告注入时连带收敛
  /// 同一会话里还在跑的那些——那两类被中止的活，发起者**有权知道**它没干完。
  bool userStopped = false;
}

/// 一轮生成的产出：临时员工轮要拿它的"最终报告"回灌给发起者。
class _TurnOutcome {
  const _TurnOutcome({
    this.report = '',
    this.error = '',
    this.cancelled = false,
    this.userStopped = false,
  });

  /// 本轮最后一段正文（最终回复；没有正文时为空串）。
  final String report;

  /// 可读失败原因（空串 = 没失败）。
  final String error;

  /// 这一轮是不是**被人为中止**（任何原因）的，而不是自然结束或出错。
  ///
  /// 区别很重要（用户 2026-10-04）：「停止后不用向父 agent 发结束提示（用户自己说原因），
  /// 用户可能再次向 subagent 发消息使其启动，自然结束后回父 agent 总结。但如果是其他
  /// 错误导致的中止要向父 agent 发消息提示」——所以"人为中止"与"出错"必须分得开。
  final bool cancelled;

  /// 中止这件事是不是**人**做的（用户按停止 / 用户插话）。
  ///
  /// 只有"人叫停"才不向发起者注入结束提示（见 [cancelled] 与 subagent 的完成注入）。
  final bool userStopped;
}

/// 一条待执行的入站 task（消息机的逻辑队列元素）。
///
/// [epoch] 是入队时的 agent 代次：`stop` 之后旧代次的 task 一律作废（C8）；
/// [run] 只负责跑这一轮，不负责落库/台账（那些在入站时已经做完）。
///
/// [run] 收一个参数：**本批一次性投递的消息 id**（`promoteMessageIds`，同一批里
/// 所有 task 的 `envelope.messageId`）。跑这一轮的实现必须把它交给引擎，否则那些
/// 正文会留在历史中段、这一轮就没有末尾输入（known-issues #65）。
class _MessageJob {
  const _MessageJob({
    required this.envelope,
    required this.sessionId,
    required this.sequence,
    required this.epoch,
    required this.run,
  });

  final MessageEnvelope envelope;
  final String sessionId;

  /// 本机入队序号（`created_at` 缺失时的稳定排序依据）。
  final int sequence;

  final int epoch;
  final Future<void> Function(List<String> promoteMessageIds) run;
}

/// 一条**待注入**的入站消息（AC-3 插入点）。
///
/// 它已经在历史里（入站时落库），只是在途 loop 的上下文快照还没包含它；
/// [messageId] 用于在真正注入后把台账标 `done`（零丢失口径）。
class _PendingInput {
  const _PendingInput({required this.messageId, required this.ref});

  final String messageId;
  final CoreMessageRef ref;
}

/// 续跑前补进这一轮的 **direct tip**（只补上下文、不唤醒 loop）。
///
/// 为什么必须有：续跑后的模型是**另一个世代**，它在历史里会看到自己上一世那张
/// 「工具执行失败：通道已关闭」的工具卡。没有这句说明，它很容易当成故障去
/// **重试那次重启**——而重试一次热重启正是最该避免的事（会把刚起来的世代再打下去）。
///
/// 口径与工具结果里那段（`hotRestartChannelClosedText`）一致，这里只是给模型的
/// 一句话版本；用 tip 而不是 notice，是因为它**只补上下文、不唤醒 loop**——这一轮
/// 正是续跑本身，不需要再被唤醒一次。
///
/// 文案里**点名 tree.agent**：被重启的就是本插件（agent 自己就活在里面）。
/// 只说"插件热重启"时，模型分不清是哪个插件被动过，会去四处查证。
const String hotRestartResumeTip =
    '[tree.agent 热重启续跑] 上一世这一轮因 **tree.agent 插件**（你自己所在的插件）'
    '热重启而被打断（进程退出），这是**预期**行为，不是故障。\n'
    '- 你正在**新一世**里继续这一轮：已完成的工作与工具结果都在这条历史里，'
    '接着做，不要重复执行已完成的步骤；\n'
    '- 历史末尾若有工具调用显示「通道已关闭」，那是 tree.agent 重启关闭调用通道造成的，'
    '**不要重试那次重启**；\n'
    '- 需要确认状态时，用对应工具的 action=state 读新一世代的阶段/代际'
    '（tree.agent 的 generation 会增加）。';

/// 热重启续跑的结果（可读数字，进日志与测试断言）。
///
/// 为什么分开计数：四类恢复的语义完全不同——可续的在途轮次接着跑、不可续的只能收尾、
/// pending task 必须重跑、pending tip 只需记账。混成一个"恢复了 N 条"排障时分不清。
class InboxResumeReport {
  const InboxResumeReport({
    this.resumed = 0,
    this.interrupted = 0,
    this.settled = 0,
    this.requeued = 0,
    this.settledTips = 0,
    this.skipped = 0,
  });

  /// 上一世在途、且历史末尾还在等下一跳 ⇒ **接着跑**的条数。
  final int resumed;

  /// 上一世在途、但这一轮已经没有可续的下一跳 ⇒ 按 `failed` 收尾的条数。
  final int interrupted;

  /// 上一世其实已经跑完（末尾是它自己的正文）、只补终态的条数。
  final int settled;

  /// 台账里 `pending` 的 task 重新入队的条数（从未开始，可安全重跑）。
  final int requeued;

  /// 台账里 `pending` 的 tip 直接收尾的条数（只补上下文，不跑生成）。
  final int settledTips;

  /// 解析失败 / 归属不符 / 已在内存队列里而跳过的条数。
  final int skipped;

  bool get changed =>
      resumed + interrupted + settled + requeued + settledTips > 0;

  @override
  String toString() =>
      '续跑 $resumed 条（接着跑）、中断 $interrupted 条（已收尾）、'
      '补终态 $settled 条（上一世已产出）、重新入队 $requeued 条、'
      'tip 收尾 $settledTips 条、跳过 $skipped 条';
}

/// 上一世在途轮次在**这一世**怎么收（[ConversationService._resumeVerdict]）。
enum _ResumeVerdict {
  /// 历史末尾还在等下一跳（用户 / 通知 / 工具卡）⇒ 接着跑。
  continueRun,

  /// 末尾是 agent 自己的正文 ⇒ 这一轮其实已产出，只补台账终态。
  alreadySettled,

  /// 读不出历史 / 空历史 / 目标不符 ⇒ 无从续跑，按中断收尾。
  unknown,
}

/// 本轮正在生成的一条消息（与前端消息一一对应：先立 start，再追加 chunk）。
class _PendingMessage {
  _PendingMessage({required this.id, required this.kind});

  final String id;
  final String kind;
  final StringBuffer content = StringBuffer();
  String? toolName;
  Map<String, dynamic>? toolArguments;

  /// 模型原始参数串（回灌历史时要逐字复现的那一份）。
  String toolArgumentsRaw = '';
  String toolResult = '';

  /// 送模型那一份工具结果（状态前缀 + 门控之后）；空 = 与 [toolResult] 相同。
  String toolResultForModel = '';

  /// 这条工具结果里顺带读到的图像（`{path, mime, base64}`）：跟卡片一起落库，
  /// 后面轮次回放历史时模型仍能看见（用户 2026-11-21：「先把 base64 写进会话库」）。
  List<Map<String, dynamic>>? toolResultImages;

  /// 这条工具结果里顺带读到的音频 / 视频（`{path, mime, kind, size}`，**不含字节**）：
  /// 跟卡片一起落库，重建历史时由引擎按模型能力现读现传。
  List<Map<String, dynamic>>? toolResultMedia;

  /// Responses 推理项（原样 JSON，通常含 `encrypted_content`）：挂在**本轮第一条
  /// 落库消息**上，重建历史时随 assistant 插回请求。
  List<Map<String, dynamic>>? reasoningItems;

  /// 是否已经下发过 `msg_start`（只有它才该配套 `msg_end`）。
  bool started = false;
  String toolCallId = '';

  /// **工具调用轮次**（本任务内从 1 开始；插件生态的 `agent.tool_call` 事件带它）。
  int round = 0;
}

/// 会话服务：把 WS 上行的 `user_message` / `stop` 变成"落库 + 流式下行"。
///
/// 本类只做**协议适配**：把 [AgentEngine] 产出的 [AgentEvent] 翻成既有 WS 帧，
/// 并把本轮产生的消息按事件顺序落库。生成逻辑（真实 LLM / 占位回显）在引擎里，
/// 因此 M5 的成员编排可以复用同一套事件而无需改这里。
///
/// 帧映射（Q3 起按**段**下发，与参考实现 `server/agent/chat.py:1984-2210` 一致）：
/// - [AgentText]：每段一个 `msg_start(kind=text)` + `msg_chunk`…，段遇工具调用
///   即关闭（`msg_end`）并**独立落库**——工具轮之间的中间正文因此单独成消息，
///   不会被并进最终回复；
/// - [AgentThinking]：每段一个 `msg_start(kind=thinking)` + `msg_chunk`…，段遇
///   正文 / 工具调用 / 提问即关闭并落库（`kind=thinking`）；
/// - [AgentToolStart]/[AgentToolEnd]：先关掉在开的思考与正文段，再立卡片、填结果
///   （同 id，落库 `kind=tool`）；
/// - [AgentUsage] → `msg_usage`（挂在最近开始的段上）；
/// - [AgentError] → `error` 帧 **+ 一条可见的 agent 文本消息**
///   （前端对 `error` 帧是静默忽略的，只发 error 用户会看不到任何反馈）；
/// - [AgentDone] → 逐段 `msg_end` + `agent_status(idle)`；结束时仍打开的正文段
///   就是**最终回复**，整段全文与 usage 都挂在它上面（usage 只挂最后一条）。
///
/// 节奏控制（Q13，可整体关闭，见 [pacingEnabled]）：
/// - token 管道：思考 / 正文 / **工具调用参数**共用同一条 [TokenPacer]，口径为
///   `token = ceil(字符数 / token_scale)`（`util/tokens.dart` 的唯一实现），
///   速率取 `settings.token_acquisition_rate`；工具结果**直接推**、不延迟；
/// - 推送刷新帧率：增量攒帧后按帧率合并成一条 `msg_chunk`（[_ChunkPump]），
///   同一 message id 内带**严格递增的单调序号**（`WsStreamSeq`）——断线补发队列
///   原样重播帧时，前端据此把"已经渲染过的同一片段"判掉（M9 重播去重）。
///
/// 插件生态（M9 追加）：每次工具调用开始 / 结束各发一条 `agent.tool_call` 事件
/// （[agentEvents]），插件据此统计轮次与耗时、超限时用执行站的 `agent.stop` 停下
/// 这一轮——核心侧不再有工具轮次静态上限（plan §2 Q8）。**默认未接线 = no-op**。
///
/// 并发策略：**按 agent×会话**——同一会话内串行（同一会话的流式片段若交错下发，
/// 前端的 `msg_chunk` 追加会互相污染），**不同会话并行**（前端按 `session_id` 过滤
/// 下行帧，见 `message_panel._isForCurrentSession`；跨会话的消息既不打断也不排队，
/// 各会话各自发言）。
class ConversationService {
  ConversationService({
    required this.store,
    required this.hub,
    required this.settings,
    this.questions,
    this.compaction,
    this.subagents,
    this.agentInstances,
    AgentEngine? engine,
    this.pacer,
    this.pacingEnabled,
  }) : engine = engine ?? ScriptedAgent() {
    // 工具循环内压缩（Q1-③）：引擎（调用方构造）不认识存储与压缩服务，压缩服务
    // 也拿不到引擎；会话服务两边都有，因此在这里把钩子接上。
    final AgentEngine target = this.engine;
    if (target is LlmAgentEngine) {
      target.toolTurnCompactor = _compactTurnContext;
      // handover 的“整体替换”走单独钩子：压缩要保留在途工具轨迹，handover 不要。
      target.contextReplacer = _replaceContextFor;
      // 压缩插件复用前缀：把"引擎这一轮会发的那份线形请求"供给压缩服务。
      compaction?.wireRequestProvider =
          (CoreAgent agent, CoreSession session) async {
            await _ensureSystemPromptPinned(agent, session.sessionId);
            return target.wireRequestFor(_contextOf(agent, session));
          };
    }
    // 压缩的过程提示（重试进度）也走会话：落一条 llm_hidden 的消息，用户看得见、模型看不到
    if (compaction != null) {
      compaction!.noticeSink = sendHiddenNotice;
    }
  }

  final TreeStore store;
  final WsHub hub;
  final CoreSettings settings;

  /// 提问回路（M5a）；为 null 时 `user_answer` / `cancel_question` 帧被忽略。
  final QuestionBroker? questions;

  /// 上下文压缩（M7d-4）；为 null 时不做自动压缩（最小骨架/部分测试）。
  final CompactionService? compaction;

  /// 会话级**临时员工**名册（subagent）；为 null 时本服务不认识临时员工
  /// （`runSubagent` 仍可用，只是收尾不清理索引——生产由 CLI 注入）。
  final SubagentRegistry? subagents;

  /// **Agent 实例注册表**（AC-1 骨架 / AC-2 消息机接线）。
  ///
  /// 非 null 时：每条入站消息先进 `inbox.jsonl` 台账（回执前落盘），活动状态由
  /// 消息机驱动并广播 `agent.state`；null = 最小骨架（测试直接构造），行为与本
  /// 改动之前一致（不落台账、不发新帧）。
  final AgentInstanceRegistry? agentInstances;

  final AgentEngine engine;

  /// token 管道节拍器（Q13）；非 null 时**每一轮都复用它**（测试注入可控时钟）。
  ///
  /// 为空时按 [settings] 的 token 速率与 [pacingEnabled] 每轮新建一个。
  final TokenPacer? pacer;

  /// 节奏控制总开关；null = 自动（见 [_pacingByDefault]）。
  ///
  /// 关闭后 token 管道直接放行、攒帧也不再看计时器——测试要的是"没有时间轴"的
  /// 确定性，而不是"用真实计时器伪造一条时间轴"。
  final bool? pacingEnabled;

  /// **agent 事件发布器**（插件生态，M9 追加）：工具调用开始 / 结束时各发一条
  /// `agent.tool_call`，插件据此统计轮次与耗时（见 `agent_events.dart`）。
  ///
  /// **默认未接线 = no-op**：不接线时事件根本不构造，行为与本改动之前完全一致。
  /// 接线点（主控在 core_server 里接一行）：
  /// ```dart
  /// conversation.agentEvents.sink = pluginBus.dispatchAgentEvent;
  /// ```
  /// 测试可以注入自己的记录器（或 CLI 接总线）来决定要不要发。
  final AgentEventPublisher agentEvents = AgentEventPublisher();

  /// 每个 **agent×会话** 的任务链尾（同一会话串行；不同会话各自一条链 ⇒ 并行）。
  final Map<String, Future<void>> _chains = <String, Future<void>>{};

  /// 每个 **agent×会话** 当前在途任务的取消令牌。
  final Map<String, _RunToken> _running = <String, _RunToken>{};

  /// 运行键：**会话级**。用它而不是 agent id，是因为同一个 agent 的不同会话要能
  /// **并行**跑（跨会话消息既不打断也不排队）；同一会话内仍然串行。
  static String _runKey(String agentId, String sessionId) =>
      '$agentId|$sessionId';

  /// 每个**运行键**（`agentId|sessionId`）的**任务代次**：stop 时 +1，丢弃此前还在
  /// 排队、尚未开始的任务。**代次是会话级**：停一个会话不会作废兄弟会话的排队 task。
  final Map<String, int> _epoch = <String, int>{};

  /// 每个 **agent×会话** 最近一次**端点真实** `prompt_tokens`（只认 `estimated != true`）。
  ///
  /// 工具循环里每一跳的 [AgentUsage] 都会刷新它；轮内压缩判据把它当 `used`
  /// （与进度条同一个真值、含工具 schema），而不是纯字符估算——后者漏算工具 schema，
  /// 重工具成员会出现"进度条超了却没压"。压缩后下一跳的真值自然回落，故不会反复触发。
  final Map<String, int> _livePromptTokens = <String, int>{};

  /// 因 `stop` 被丢弃的排队任务数（自检/测试用）。
  int droppedQueuedCount = 0;

  // ── 消息机（AC-2）─────────────────────────────────────────────────────
  //
  // 每个 **agent×会话** 两条逻辑队列：`direct` 优先、`queue` 次之（C11）。
  // 它们只是**执行调度**；零丢失的真值是 [AgentInstance] 持有的 `inbox.jsonl` 台账
  // （AC-1）。会话之间仍然并行（键里带 sessionId）。
  final Map<String, List<_MessageJob>> _directJobs =
      <String, List<_MessageJob>>{};
  final Map<String, List<_MessageJob>> _queueJobs =
      <String, List<_MessageJob>>{};

  /// 正在排空的会话（同一个键只允许一个排空循环；空队列时同步清掉）。
  final Map<String, Future<void>> _pumping = <String, Future<void>>{};

  /// 入队序号（本机稳定排序的兜底；发起者没给 `created_at` 时按它排）。
  int _jobSequence = 0;

  /// 每个**在途会话**攒下的待注入消息（AC-3）：入站时已有 loop 在跑，就让 loop
  /// 在下一跳之前取走；loop 结束仍未取走的由 [_settlePendingInputs] 收尾。
  final Map<String, List<_PendingInput>> _pendingInputs =
      <String, List<_PendingInput>>{};

  /// 上一轮收尾时**没来得及投进上下文**的待注入消息 id（runKey → message_id 列表）。
  ///
  /// 语义（2026-11-29 定稿）：这些消息入站时已落库（在历史里），但本轮一次窗口都没
  /// 有开到它们就收尾了。旧实现直接标 `done`——那等于"这条永远不会被当成输入"
  /// （known-issues #65 的同型病）。新口径：**并入下一轮**，作为一次性投递的
  /// `promoteMessageIds` 提到末尾；投进去之后才收台账。
  final Map<String, List<String>> _carryPromote = <String, List<String>>{};

  /// 每个在途会话**当前正在跑**的台账消息 id（runKey → message_id）。
  ///
  /// 只给热重启转储用：LLM 流与工具调用无法跨进程续，续跑时只能按 interrupted
  /// 收尾——没有这个映射就分不清"在跑的是哪条消息"，只剩一个空键。
  final Map<String, String> _runningMessageIds = <String, String>{};

  /// 已被**旧世定性**为中断的消息 id（2026-11-26，热重启语义收口）。
  ///
  /// 定性权归旧世：挂起 / 关停时先把仍在跑的轮次在台账里写成 `failed`，并记在这里；
  /// 之后 `_drainMessages` 无论如何都**不许**把它们写成 `done`——否则"用户看到一条
  /// 完整回答 + 一句被中断"就会同时发生（计划 §4.6-①）。
  final Set<String> _interruptedMessageIds = <String>{};

  /// 被**挂起（热重启）**打断、但这一轮还要被新世接续的消息 id。
  ///
  /// 与 [_interruptedMessageIds] 相反：那一份是"旧世定性为中断、不许再写 done"；
  /// 这一份是"**还没收尾**，台账保持 inflight，让新世按历史判续跑"。命中的 job
  /// 跑完时**不写任何终态**——写 done 会让新世以为已完成，写 cancelled 会让
  /// 续跑永远轮不到（2026-11-29 现场：`hot_restart_interrupted` 就是这么把它
  /// 钉死的）。
  final Set<String> _suspendedMessageIds = <String>{};

  /// 本次进程里**已经由续跑重新入队过**的消息 id（幂等闸）。
  ///
  /// `resumeFromSnapshot` 连跑两次时，第一次入队的消息第二次可能已经被 pump 标成
  /// `inflight`；如果不认这份账，第二次会把它当"上一世在途"再标一次 failed。
  /// 续跑是幂等的：同一进程对同一条消息最多处理一次（计划 §4.6-④）。
  final Set<String> _resumedMessageIds = <String>{};

  /// 已提示过的"压缩失败 / 模型没配 max_seqlen"（同一件事只打扰用户一次）。
  final Set<String> _notified = <String>{};

  /// 当前在途生成数（自检/日志用）。
  int get activeRunCount => _running.length;

  /// 某 agent 是否**有任一会话**正在生成（团队名单的 `working` 状态唯一权威）。
  ///
  /// **含它名下的临时员工**：后台临时员工在跑时，它的发起者也算"working"
  /// （这正是用户看到的语义：我派出去的活还在干）。
  bool isRunning(String agentId) => _running.values.any(
    (_RunToken token) =>
        token.agentId == agentId || token.ownerAgentId == agentId,
  );

  /// 某会话是否有在途轮次（`agent.state` / `agent.state.list` 的 `own_running`）。
  bool isSessionRunning(String agentId, String sessionId) =>
      _running.containsKey(_runKey(agentId, sessionId));

  /// 某 agent 是否有名下的临时员工在跑。
  bool hasSubagentRunning(String agentId) =>
      _running.values.any((_RunToken token) => token.ownerAgentId == agentId);

  /// 某会话当前排队的消息数（`direct + queue`；不含正在跑的那一条）。
  int queueDepth(String agentId, String sessionId) {
    final String key = _runKey(agentId, sessionId);
    return (_directJobs[key]?.length ?? 0) + (_queueJobs[key]?.length ?? 0);
  }

  // ── 热重启：转储 / 续跑（2026-11-21）──────────────────────────────────

  /// 本世**真实可续跑**的调度状态（纯 JSON，可跨进程）。
  ///
  /// 只放「跨进程有意义」的东西：agent 清单、在途/排队/待注入的 message_id。
  /// **不放正在跑的 LLM 流与工具调用**——它们随进程一起断。但"断"不等于"这一轮作废"：
  /// 历史就是这一轮的持久化进度，续跑时按它决定还能不能再跳一次
  /// （见 [resumeFromSnapshot] 与 [_shouldResumeTurn]）。
  ///
  /// 真正的零丢失底座仍是磁盘上的 `inbox.jsonl`：这里给的 id 用来与台账互相印证。
  Map<String, dynamic> suspendSnapshot() {
    final List<Map<String, dynamic>> running = <Map<String, dynamic>>[];
    for (final MapEntry<String, _RunToken> entry in _running.entries) {
      final _RunToken token = entry.value;
      running.add(<String, dynamic>{
        'agent_id': token.agentId,
        'session_id': token.sessionId,
        'message_id': _runningMessageIds[entry.key] ?? '',
        if (token.ownerAgentId.isNotEmpty) 'owner_agent_id': token.ownerAgentId,
      });
    }
    final List<Map<String, dynamic>> queued = <Map<String, dynamic>>[];
    void collectQueues(Map<String, List<_MessageJob>> queues) {
      for (final List<_MessageJob> jobs in queues.values) {
        for (final _MessageJob job in jobs) {
          queued.add(<String, dynamic>{
            'agent_id': job.envelope.targetAgentId,
            'session_id': job.sessionId,
            'message_id': job.envelope.messageId,
            'inject_mode': job.envelope.injectMode.wire,
          });
        }
      }
    }

    collectQueues(_directJobs);
    collectQueues(_queueJobs);
    final List<Map<String, dynamic>> pendingInputs = <Map<String, dynamic>>[];
    for (final MapEntry<String, List<_PendingInput>> entry
        in _pendingInputs.entries) {
      final List<String> parts = entry.key.split('|');
      for (final _PendingInput item in entry.value) {
        pendingInputs.add(<String, dynamic>{
          'agent_id': parts.isNotEmpty ? parts.first : '',
          'session_id': parts.length > 1 ? parts[1] : '',
          'message_id': item.messageId,
        });
      }
    }
    return <String, dynamic>{
      'agent_ids': <String>[for (final CoreAgent a in store.agents()) a.id],
      'running': running,
      'queued': queued,
      'pending_inputs': pendingInputs,
      'counts': <String, dynamic>{
        'running': running.length,
        'queued': queued.length,
        'pending_inputs': pendingInputs.length,
      },
    };
  }

  /// 从上一世快照续跑：按台账把未完成的消息**收尾或重新入队**。
  ///
  /// 三类处理的语义（与 [InboxResumeReport] 一一对应）：
  /// - `inflight`：上一世正在跑（LLM 流/工具调用已断）。**先看历史还能不能续**：
  ///   末尾还在等下一跳（用户/通知/工具卡）⇒ 原样重新入队、接着跑——续跑不重跑
  ///   任何工具，已完成的工具结果都在历史里，中途断掉的工具卡由引擎的自动修复收口；
  ///   末尾已是 agent 的收尾文本 ⇒ 这一轮已经产出，只把台账标 `done`，**不再生成**
  ///   （否则同一段回答会出现两次）。判不了 / 目标不符 ⇒ 标 `failed` + 一条可见提示；
  /// - `pending` 的 task：入过队但从未开始 ⇒ 原样重新入队。历史里已有这条消息
  ///   （入站时落库），所以只重跑生成、不再落库；
  /// - `pending` 的 tip：只补上下文 ⇒ 标 `done`，下一轮生成自然从历史读到。
  ///
  /// 只看台账、不看快照里的内存队列：磁盘是唯一真值，快照里的 id 只用于诊断。
  Future<InboxResumeReport> resumeFromSnapshot(
    Map<String, dynamic> snapshot,
  ) async {
    final AgentInstanceRegistry? registry = agentInstances;
    if (registry == null) return const InboxResumeReport();
    final Set<String> wanted = <String>{
      for (final Object? id
          in (snapshot['agent_ids'] as List<dynamic>? ?? const <dynamic>[]))
        if (id is String && id.isNotEmpty) id,
    };
    // 转储那一刻**确实在跑**的消息：只用于日志与诊断，**不再参与定性**。
    //
    // 为什么不再用它覆盖终态（2026-11-26）：转储到退出之间有一个「写快照 → 等
    // stateDump 回包 → ack → stop」的窗口，某一轮可能在这个窗口里正常跑完并写
    // `done`。旧判据 `(wasRunning && 非 failed/cancelled)` 会把这条 done 改写成
    // failed，用户于是看到一条完整回答 + 一句"被中断"。定性权因此归旧世：
    // 旧世在 shutdown 时对仍在跑的轮次先写 failed，新世**只认台账 inflight**。
    final Set<String> runningAtDump = <String>{
      for (final Object? item
          in (snapshot['running'] as List<dynamic>? ?? const <dynamic>[]))
        if (item is Map && '${item['message_id'] ?? ''}'.isNotEmpty)
          '${item['message_id']}',
    };
    final Set<String> notifiedInterrupted = <String>{};
    int interrupted = 0;
    int resumed = 0;
    int settled = 0;
    int requeued = 0;
    int settledTips = 0;
    int skipped = 0;
    for (final CoreAgent agent in store.agents()) {
      if (wanted.isNotEmpty && !wanted.contains(agent.id)) continue;
      if (subagents?.isSubagent(agent.id) ?? false) continue;
      final List<CoreSession> sessions;
      try {
        sessions = store.sessions(agent.id);
      } catch (error) {
        log?.call('续跑跳过 agent ${agent.id}（会话列表读不出）：$error');
        skipped += 1;
        continue;
      }
      for (final CoreSession session in sessions) {
        final MessageInbox inbox = registry
            .instanceOf(agent.id)
            .inbox(session.sessionId);
        List<InboxEntry> entries;
        try {
          entries = await inbox.readAll();
        } catch (error) {
          log?.call('续跑读取台账失败（${agent.id}/${session.sessionId}）：$error');
          skipped += 1;
          continue;
        }
        for (final InboxEntry entry in entries) {
          if (_resumedMessageIds.contains(entry.messageId)) {
            // 本进程已经处理过这一条（续跑幂等）：不重复收尾、不重复入队。
            skipped += 1;
            continue;
          }
          // **唯一判据**：台账写的是 inflight。快照说在跑、台账已 done ⇒ 那一轮
          // 是旧世自己写下的终态，保持 done（不播中断提示）。
          final bool interruptedEntry = entry.status == InboxStatus.inflight;
          if (!interruptedEntry && runningAtDump.contains(entry.messageId)) {
            log?.call(
              '续跑诊断：${entry.messageId} 转储时在跑，但台账已是 '
              '${entry.status.wire} ⇒ 以台账为准，保持原终态',
            );
          }
          if (interruptedEntry) {
            if (!notifiedInterrupted.add(entry.messageId)) continue;
            MessageEnvelope? interruptedEnvelope;
            try {
              interruptedEnvelope = MessageEnvelope.parse(entry.envelope);
            } catch (error) {
              log?.call(
                '续跑：${entry.messageId} 信封无法解析（按中断收尾）：$error',
              );
            }
            // **能续就续**：续跑 ≠ 重跑。已完成的工具结果都在历史里，不会被执行
            // 第二次（中途断掉的工具卡由引擎的自动修复在组装请求时收口成"失败"）；
            // 这里只是把"这一轮还没发出去的下一跳请求"重新发一次。判据见
            // [_resumeVerdict]。
            final _ResumeVerdict verdict =
                interruptedEnvelope != null &&
                    interruptedEnvelope.targetAgentId == agent.id &&
                    !_isMessageKnown(entry.messageId)
                ? await _resumeVerdict(agent.id, session.sessionId)
                : _ResumeVerdict.unknown;
            if (verdict == _ResumeVerdict.continueRun &&
                interruptedEnvelope != null) {
              // 补一条 **direct tip** 再续跑：读历史的是另一个世代，它看到上一世那
              // 张「通道已关闭」会以为出故障、去重试那次重启。tip 只补上下文、
              // 不唤醒 loop（这一轮正是续跑本身），引擎按 system 消息带给模型。
              // 同一会话里相同内容的 tip 只插一次：连续热重启会把同样的说明堆成
              // 一串，白占上下文（只回看最近 50 条，够覆盖"上一轮"）。
              // 读之前必须装载：同步读未装载的缓存只会拿到"新追加的那几条"，
              // 判重会失效、提示会重复堆积。
              await store.ensureMessagesLoaded(agent.id, session.sessionId);
              final List<CoreMessage> recent = store.messages(
                agent.id,
                session.sessionId,
              );
              final bool alreadyTipped = recent
                  .skip(recent.length > 50 ? recent.length - 50 : 0)
                  .any(
                    (CoreMessage m) =>
                        m.messageSubtype == 'tip' &&
                        // 认新旧两种开头：老版本插的 `[热重启续跑]` 也算，
                        // 否则改一次文案就会无视去重、再插一条。
                        (m.content.startsWith('[tree.agent 热重启续跑]') ||
                            m.content.startsWith('[热重启续跑]')),
                  );
              if (!alreadyTipped) {
                final CoreMessage tip = CoreMessage(
                  id: CoreIds.message(),
                  agentId: agent.id,
                  sessionId: session.sessionId,
                  role: 'system',
                  content: hotRestartResumeTip,
                  timestamp: DateTime.now().millisecondsSinceEpoch,
                  messageType: 'system_message',
                  messageSubtype: 'tip',
                  injectMode: 'direct',
                );
                store.appendMessage(tip);
                // 帧形状与 [_broadcastInbound] 的 `system_message/tip` 逐字对齐：
                // 少了 message_type/subtype/inject_mode/source，界面只能按默认渲染，
                // 这条系统提示就会被画成一条普通消息（2026-11-29 现场）。
                hub.broadcast(<String, dynamic>{
                  'type': WsOutboundType.message,
                  'id': tip.id,
                  'role': 'system',
                  'content': tip.content,
                  'agent_id': agent.id,
                  'session_id': session.sessionId,
                  'message_id': tip.id,
                  'message_type': 'system_message',
                  'message_subtype': 'tip',
                  'inject_mode': 'direct',
                  'source': <String, dynamic>{
                    'team_id': MessageSources.innerTeam,
                    'agent_id': MessageSources.system,
                    'session_id': MessageSources.mainSession,
                  },
                });
              }
              _enqueueResumed(agent, session, interruptedEnvelope);
              _resumedMessageIds.add(entry.messageId);
              resumed += 1;
              continue;
            }
            if (verdict == _ResumeVerdict.alreadySettled) {
              // 上一世其实已经跑完这一轮（末尾是它自己的正文），只是没来得及标终态。
              // 只补账、不生成、也不播"被中断"——否则用户会看到一条完整回答
              // 配一句"被中断"，还会收到重复的一段。
              await _markInboxDone(inbox, entry.messageId);
              settled += 1;
              continue;
            }
            await _markInboxFailed(
              inbox,
              entry.messageId,
              '热重启中断：这一轮没有可续的下一跳（历史为空或不可读）',
            );
            _sendNotice(
              agent,
              session,
              '上一轮生成因插件热重启被中断（未再续跑）。',
              llmHidden: true,
            );
            _broadcastIdleNow(agent.id, session.sessionId);
            interrupted += 1;
            continue;
          }
          if (entry.status != InboxStatus.pending) continue;
          final MessageEnvelope envelope;
          try {
            envelope = MessageEnvelope.parse(entry.envelope);
          } catch (error) {
            await _markInboxFailed(inbox, entry.messageId, '台账信封无法解析：$error');
            skipped += 1;
            continue;
          }
          if (envelope.isTip) {
            await _markInboxDone(inbox, entry.messageId);
            settledTips += 1;
            continue;
          }
          if (envelope.targetAgentId != agent.id) {
            await _markInboxFailed(
              inbox,
              entry.messageId,
              '续跑跳过：归属不符（${envelope.targetAgentId} ≠ ${agent.id}）',
            );
            skipped += 1;
            continue;
          }
          if (_isMessageKnown(entry.messageId)) {
            // **幂等**：已经在内存队列 / 在途里 ⇒ 不重复入队，也不改台账状态
            // （由那条既有路径自己收尾）。连跑两次续跑时第二次必须走到这里。
            skipped += 1;
            continue;
          }
          _enqueueResumed(agent, session, envelope);
          _resumedMessageIds.add(entry.messageId);
          requeued += 1;
        }
      }
    }
    final InboxResumeReport report = InboxResumeReport(
      resumed: resumed,
      interrupted: interrupted,
      settled: settled,
      requeued: requeued,
      settledTips: settledTips,
      skipped: skipped,
    );
    log?.call('热重启续跑：$report');
    return report;
  }

  /// 上一世在途的那一轮，**从历史末尾怎么收**（见 [resumeFromSnapshot]）。
  Future<_ResumeVerdict> _resumeVerdict(String agentId, String sessionId) async {
    final List<CoreMessage> messages;
    try {
      await store.ensureMessagesLoaded(agentId, sessionId);
      messages = store.messages(agentId, sessionId);
    } catch (error) {
      log?.call('续跑判定读历史失败（$agentId|$sessionId）：$error');
      return _ResumeVerdict.unknown;
    }
    for (int i = messages.length - 1; i >= 0; i--) {
      final CoreMessage message = messages[i];
      // 不进模型上下文的东西不参与判据（思考段、`llm_hidden` 过程提示）。
      if (message.llmHidden || message.isThinking) continue;
      if (message.isTool) return _ResumeVerdict.continueRun;
      if (message.role == 'user' || message.isNotice) {
        return _ResumeVerdict.continueRun;
      }
      if (message.role == 'agent') return _ResumeVerdict.alreadySettled;
      // system_message（tip 等）：模型看得到，算"还在等它说话"。
      return _ResumeVerdict.continueRun;
    }
    return _ResumeVerdict.unknown;
  }

  /// 该消息是否已经在内存里的任一条队列 / 在途映射中（防重复续跑）。
  bool _isMessageKnown(String messageId) {
    if (messageId.isEmpty) return true;
    if (_runningMessageIds.containsValue(messageId)) return true;
    for (final Map<String, List<_MessageJob>> queues
        in <Map<String, List<_MessageJob>>>[_directJobs, _queueJobs]) {
      for (final List<_MessageJob> jobs in queues.values) {
        for (final _MessageJob job in jobs) {
          if (job.envelope.messageId == messageId) return true;
        }
      }
    }
    return false;
  }

  /// 把台账里 `pending` 的 task 原样重新入队（历史已落库，不再走 [acceptMessage]）。
  void _enqueueResumed(
    CoreAgent agent,
    CoreSession session,
    MessageEnvelope envelope,
  ) {
    final String key = _runKey(agent.id, session.sessionId);
    final _MessageJob job = _MessageJob(
      envelope: envelope,
      sessionId: session.sessionId,
      sequence: ++_jobSequence,
      epoch: _epoch[key] ?? 0,
      run: (List<String> promote) => _runReply(
        agent,
        session,
        envelope.content,
        promoteMessageIds: promote,
      ),
    );
    (envelope.injectMode == InjectMode.direct ? _directJobs : _queueJobs)
        .putIfAbsent(key, () => <_MessageJob>[])
        .add(job);
    unawaited(_ensurePump(agent.id, session.sessionId));
  }

  /// 续跑收尾时**强制**播一条 idle：上一世的 working 是别人的内存态，
  /// 这一世没有状态跃迁可依赖（新实例默认 idle，`_markAgentState` 不会广播）。
  void _broadcastIdleNow(String agentId, String sessionId) {
    hub.broadcast(<String, dynamic>{
      'type': WsOutboundType.agentStatus,
      'data': <String, dynamic>{
        'agent_id': agentId,
        'session_id': sessionId,
        'status': 'idle',
        'own_running': false,
        'subagent_running': false,
      },
    });
  }

  /// 处理 `user_message`。
  ///
  /// 帧字段（与现状 server 一致）：
  /// `{type, agent_id, content, attachments, session_id}`。
  ///
  /// AC-2 起这里只是**用户来源**的信封包装：真正入站走 [acceptMessage]（校验 →
  /// 台账 → 分派）。用户消息缺省是 `common_message / task / direct`；到达时**不再
  /// 打断**同会话在途轮次（`direct` 的插入点与迭代边界终止由 AC-3 接管）。
  Future<void> handleUserMessage(Map<String, dynamic> frame) async {
    final String agentId = frame['agent_id'] as String? ?? '';
    final String content = frame['content'] as String? ?? '';
    final String sessionId = frame['session_id'] as String? ?? '';
    // 收件人是**临时员工**（`sub_…`）：这是"用户直接对它说话"（用户 2026-10-04：
    // 「允许用户停止 subagent 的工作、向其发消息」）——复用同一条 `user_message` 帧，
    // 因为语义上它就是一条用户消息，只是收件人不是真 agent（见 [sendToSubagent]）。
    if (subagents?.isSubagent(agentId) ?? false) {
      return sendToSubagent(frame);
    }
    await acceptMessage(<String, dynamic>{
      'message_id': frame['message_id'],
      'type': MessageType.commonMessage.wire,
      'subtype': MessageSubtype.task.wire,
      'inject_mode': frame['inject_mode'] ?? InjectMode.direct.wire,
      'source': <String, dynamic>{
        'team_id': MessageSources.innerTeam,
        'agent_id': MessageSources.user,
        'session_id': MessageSources.mainSession,
      },
      'target': <String, dynamic>{'agent_id': agentId, 'session_id': sessionId},
      'content': content,
      'attachments': frame['attachments'],
    });
  }

  /// **统一入站入口**（AC-2 消息机）。
  ///
  /// 依次做四件事，顺序不可换：
  /// 1. **校验信封**（`type / subtype / inject_mode / source / target`，见
  ///    [MessageEnvelope.parse]）；
  /// 2. **落库**到目标会话历史（`system_message` 存 `role=system`，其余 `user`），
  ///    带上 C12 的加法键（`source_message_id` 等）；
  /// 3. **收件箱台账**追加 `pending` 并等待落盘（零丢失口径，recon §3.5）；
  /// 4. **分派**：`tip` 只补上下文、**不唤醒 loop**；`task` 进 direct/queue 队列，
  ///    由排空循环按 `direct` 优先逐条执行。
  ///
  /// 返回 `{ok, message_id, agent_id, session_id, duplicate?}`；校验失败返回
  /// `{ok:false, error}` 并已发一条可读 `error` 帧。返回的 Future 在**这一批队列
  /// 排空**后完成（`tip` 立即完成）——`waitIdle` 因此仍然等得到生成收尾。
  Future<Map<String, dynamic>> acceptMessage(
    Map<String, dynamic> frame, {

    /// 为 false 时**不等待这一批队列排空**（站点命令要在入队后立刻回执）。
    /// 默认 true：REST/UI 路径与 `waitIdle` 依赖"返回时本轮已收尾"。
    bool waitForTurn = true,
  }) async {
    final MessageEnvelope envelope;
    try {
      envelope = MessageEnvelope.parse(frame);
    } on MessageEnvelopeException catch (error) {
      _sendError('消息被拒绝：${error.message}');
      return <String, dynamic>{'ok': false, 'error': error.message};
    }
    final CoreAgent? agent = store.agent(envelope.targetAgentId);
    if (agent == null) {
      _sendError('未知 agent：${envelope.targetAgentId}');
      return <String, dynamic>{
        'ok': false,
        'error': '未知 agent：${envelope.targetAgentId}',
      };
    }
    if (subagents?.isSubagent(agent.id) ?? false) {
      _sendError('临时员工「${agent.name}」不是消息机目标：请直接对它发 user_message。');
      return <String, dynamic>{'ok': false, 'error': '目标是临时员工'};
    }
    // 会话解析必须先于排队：前端可能在会话创建前就发消息（session_id 为空）
    final CoreSession session = _resolveSession(
      agent,
      envelope.targetSessionId,
      envelope.content,
    );
    await store.ensureMessagesLoaded(agent.id, session.sessionId);

    // 幂等：发起者给了稳定 id 时，历史里已有同一条就不再落库/再跑一轮
    // （崩溃重放与补发都靠它去重；本机补生成的 id 跳过去重）。
    if (!envelope.generatedId &&
        _hasSourceMessage(agent.id, session.sessionId, envelope.messageId)) {
      return <String, dynamic>{
        'ok': true,
        'duplicate': true,
        'message_id': envelope.messageId,
        'agent_id': agent.id,
        'session_id': session.sessionId,
      };
    }

    final CoreMessage appended = _appendInbound(agent, session, envelope);
    _broadcastInbound(agent, session, envelope, appended);
    memoryTickRequest?.call(agent.id, session.sessionId);
    autoTitleRequest?.call(agent.id, session.sessionId);

    // 站点命令要"入队即回执"：返回 `queued` 让调用方知道它是排在在途轮次之后。
    final bool queued =
        envelope.isTask &&
        _running.containsKey(_runKey(agent.id, session.sessionId));
    final Completer<void> enqueued = Completer<void>();
    final Future<void> settled = _submitInbound(
      envelope,
      session,
      (List<String> promote) => _runReply(
        agent,
        session,
        envelope.content,
        promoteMessageIds: promote,
      ),
      message: appended,
      onEnqueued: () {
        if (!enqueued.isCompleted) enqueued.complete();
      },
    );
    if (waitForTurn) {
      await settled;
    } else {
      // 站点命令：等"已入台账 + 已进逻辑队列"就回执；生成在后台继续。
      // `settled` 同时参与竞速：入队前异常时也不能让调用方一直等。
      final Future<void> guarded = settled.catchError((Object _) {});
      await Future.any<void>(<Future<void>>[enqueued.future, guarded]);
      unawaited(guarded);
    }
    return <String, dynamic>{
      'ok': true,
      'message_id': envelope.messageId,
      'agent_id': agent.id,
      'session_id': session.sessionId,
      'subtype': envelope.subtype.wire,
      'inject_mode': envelope.injectMode.wire,
      'woke': envelope.wakesLoop,
      'queued': queued,
      'state':
          agentInstances?.instanceOf(agent.id).state.wire ??
          (isRunning(agent.id) ? 'working' : 'idle'),
    };
  }

  /// 处理 `stop`（单个 agent；`agent_id` 为 TOP 时的**级联**由核心层展开，
  /// 见 `CoreServer._handleStop`）。
  ///
  /// 帧字段：`{type, data:{agent_id, session_id}}`。带 `session_id` 时是**会话级**
  /// 停止（只停这一条）；不带时退化为 agent 级（全部会话）。
  void handleStop(Map<String, dynamic> frame) {
    final Map<String, dynamic> data = _dataOf(frame);
    final String agentId =
        (data['agent_id'] as String?) ?? (frame['agent_id'] as String?) ?? '';
    if (agentId.isEmpty) return;
    final String sessionId =
        (data['session_id'] as String?) ??
        (frame['session_id'] as String?) ??
        '';
    cancelSession(agentId, sessionId);
  }

  /// 取消某 agent **全部会话**的当前生成，并作废它们的排队任务；返回是否真有在途任务。
  ///
  /// 语义 = **agent 级**（所有会话一起停，且包含名下临时员工的令牌）：删除 agent /
  /// 团队成员窗口等没有会话上下文的入口用它。UI 的停止键走会话级 [cancelSession]。
  ///
  /// 为什么要作废排队任务：`stop` 之后那些还没开始的消息会接着把 agent 拉起来，
  /// 用户看到的"停止"就是假的。参考实现在 stop 时清空 broker 队列，这里用
  /// **epoch** 表达同一语义：入队时记下代次，stop 时代次 +1，旧代次的任务直接
  /// 丢弃（`droppedQueuedCount` 计数便于测试与排障）。
  bool cancelAgent(String agentId, {bool force = false}) =>
      _cancelScoped(agentId, sessionId: '', force: force);

  /// 只停止某 agent 在**指定会话**里的工作；返回是否真有在途任务。
  ///
  /// [sessionId] 为空时退化为 agent 级 [cancelAgent]（兼容没有会话上下文的调用）。
  /// [force] = 用户**再点一次**停止键：除了正常的取消，还按 `(agent, 会话)` 关掉
  /// 正在跑的工具（走同一个 `ToolRunRegistry.close` ⇒ 立刻收敛 + 本机真杀进程树；
  /// **只认该 agent 自己的运行**，因此不会牵连临时员工）。
  bool cancelSession(String agentId, String sessionId, {bool force = false}) {
    if (sessionId.isEmpty) return cancelAgent(agentId, force: force);
    return _cancelScoped(agentId, sessionId: sessionId, force: force);
  }

  /// "该 (agent, 会话) 现在有在途工具吗"（登记表在运行时手里，注入进来）。
  ///
  /// 只用来决定要不要发 `status=stopping`：工具批是原子的（不打断在途调用），
  /// 用户点一次停止时如果还有工具在跑，界面要能立刻看到"停止中"。
  bool Function(String agentId, String sessionId)? hasRunningTools;

  /// 强制停止时**关掉在途工具**（同一个 closer ⇒ 收敛 + 本机杀进程树）。
  Future<int> Function(String agentId, String sessionId)? closeRunningTools;

  /// 停止的统一实现：[sessionId] 为空 = agent 级（全部会话），非空 = 只作用于该会话。
  ///
  /// 会话级时，受影响的是「本 agent + 该会话内召的临时员工（含下级）」在**该会话**
  /// 的运行键；提问、排队 task、代次都按同一组 id / 会话收窄。
  bool _cancelScoped(
    String agentId, {
    required String sessionId,
    bool force = false,
  }) {
    final Set<String> subIds = _subagentIdsOf(agentId, sessionId);
    // 先取消在途提问：等待中的工具会立刻拿到 cancelled 结果，工具循环才能收敛。
    // 会话级只取消该会话（含其内临时员工）的提问，空串 = 全部会话。
    questions?.cancelForAgents(<String>{
      agentId,
      ...subIds,
    }, sessionId: sessionId);
    _bumpEpochs(agentId, sessionId: sessionId, subagentIds: subIds);
    // 尚未开始的入站 task 一律作废（C8）：从逻辑队列摘掉，并在台账里标
    // `cancelled`——tip 不进队列，因此不受影响（它们只是上下文补充）。
    _cancelQueuedMessages(agentId, sessionId: sessionId, subagentIds: subIds);
    // 在途令牌：agent 级 = 该 agent 的**每个在途会话** + 名下临时员工（父那轮正卡在
    // 等它们）；会话级再加 `session_id` 收窄（子级令牌也各带自己的会话）。
    final List<_RunToken> tokens = _running.values
        .where(
          (_RunToken token) =>
              (_tokenMatches(token, agentId, subIds)) &&
              (sessionId.isEmpty || token.sessionId == sessionId),
        )
        .toList(growable: false);
    if (tokens.isEmpty) return false;
    // 界面反馈（用户 2026-11-28）：先判"还有工具在跑吗"，再置取消标志——
    // 有的话立刻发 `status=stopping`（停止键变红 + 转圈），不必等工具跑完。
    final bool toolsRunning = _anyToolsRunning(tokens);
    for (final _RunToken token in tokens) {
      token.cancelled = true;
      // **硬**取消：在途提问 / 正在跑的工具立刻收尾（工具层只认这一条）
      token.hardCancelled = true;
      // 人按的停止：被中止的临时员工**不**向发起者注入结束提示（用户自己会说原因）
      token.userStopped = true;
    }
    if (toolsRunning) {
      for (final _RunToken token in tokens) {
        markStopping(token.agentId, token.sessionId);
      }
    }
    // **强制停止**（再点一次）：关掉在途工具 ⇒ 调用立刻收敛、本机进程树被杀；
    // 只按 `(agent, 会话)` 精确命中，临时员工的运行不在此列。
    if (force) {
      final Future<int> Function(String, String)? closer = closeRunningTools;
      final Set<String> targets = <String>{
        for (final _RunToken token in tokens)
          '${token.agentId}\u0000${token.sessionId}',
      };
      if (closer != null) {
        for (final String target in targets) {
          final List<String> parts = target.split('\u0000');
          unawaited(
            closer(
              parts.first,
              parts.length > 1 ? parts[1] : '',
            ),
          );
        }
      }
    }
    return true;
  }

  /// 这批令牌里有没有"还在跑工具"的（按 `(agent, 会话)` 问注入的判据）。
  bool _anyToolsRunning(List<_RunToken> tokens) {
    final bool Function(String, String)? probe = hasRunningTools;
    if (probe == null) return false;
    for (final _RunToken token in tokens) {
      try {
        if (probe(token.agentId, token.sessionId)) return true;
      } catch (error) {
        log?.call('工具运行判据异常（已忽略）：$error');
      }
    }
    return false;
  }

  /// 令牌是否属于这次停止的目标：本 agent 自己、它当会话主人的临时员工、或
  /// [subIds] 里点名的临时员工（停临时员工时才会用到后者）。
  static bool _tokenMatches(
    _RunToken token,
    String agentId,
    Set<String> subIds,
  ) =>
      token.agentId == agentId ||
      token.ownerAgentId == agentId ||
      subIds.contains(token.agentId);

  /// 「本 agent 名下」的临时员工 id 集合（含整棵树的下级）。
  ///
  /// 名册按「会话主人 = 树根」分栏，因此 [agentId] 本身是临时员工（`sub_…`）时，
  /// 先沿归属找到树根再取名册；[sessionId] 为空表示全部会话。
  Set<String> _subagentIdsOf(String agentId, String sessionId) {
    final SubagentRegistry? registry = subagents;
    if (registry == null) return <String>{};
    final String owner = registry.isSubagent(agentId)
        ? (registry.ownerOf(agentId) ?? agentId)
        : agentId;
    final Set<String> ids = <String>{};
    if (sessionId.isNotEmpty) {
      ids.addAll(subagentTreeIds(registry.records(owner, sessionId), agentId));
      return ids;
    }
    for (final CoreSession session in store.sessions(owner)) {
      ids.addAll(
        subagentTreeIds(registry.records(owner, session.sessionId), agentId),
      );
    }
    return ids;
  }

  /// 把「受影响运行键」的代次 +1（键不存在时从 0 起算）。
  ///
  /// 非空会话 = 本 agent + 本会话内临时员工那组固定键；空会话 = 所有以
  /// `'$agentId|'` 开头的键（覆盖 `_epoch` / `_chains` / `_directJobs` /
  /// `_queueJobs` 里出现过的），与旧的「全会话一起作废」等价。
  void _bumpEpochs(
    String agentId, {
    required String sessionId,
    required Set<String> subagentIds,
  }) {
    void bump(String key) => _epoch[key] = (_epoch[key] ?? 0) + 1;
    if (sessionId.isNotEmpty) {
      for (final String id in <String>{agentId, ...subagentIds}) {
        bump(_runKey(id, sessionId));
      }
      return;
    }
    final Set<String> keys = <String>{
      ..._epoch.keys,
      ..._chains.keys,
      ..._directJobs.keys,
      ..._queueJobs.keys,
    };
    final String prefix = '$agentId|';
    for (final String key in keys) {
      if (!key.startsWith(prefix)) continue;
      bump(key);
    }
  }

  /// 团队消息投递（M5c）：把 **agent** 发来的消息落库并触发一轮生成。
  ///
  /// 与 `user_message` 的区别只在**来源坐标**与正文前缀：
  /// - 消息带 `[来自 <发送者>]` 前缀——本项目的消息模型没有 sender 字段，而**界面**
  ///   必须知道是谁发的（参考实现用 session.sender_id 表达同一件事）。送模型那份
  ///   不靠它：NOTICE 信封的 `<teammate-name>` 已经写了名字，所以那边会把前缀剥掉
  ///   （见 `_stripSenderPrefix`）；
  /// - 来源是真实 agent（`team_id` 取它的有效团队归属），因此它是
  ///   `common_message / task / direct`——与用户消息走同一条消息机通道。
  ///
  /// AC-2 起**不再打断**目标会话的在途轮次：task 进 direct 队列，当前这一轮跑完后
  /// 立即接上（迭代边界终止由 AC-3 接管）。
  Future<void> deliver({
    required String agentId,
    required String sessionId,
    required String content,
    String senderId = '',
    String senderName = '',
  }) async {
    final CoreAgent? agent = store.agent(agentId);
    if (agent == null) return;
    final String sender = senderName.trim().isEmpty ? senderId : senderName;
    final String text = sender.trim().isEmpty
        ? content
        : '[来自 $sender] $content';
    final CoreAgent? senderAgent = senderId.trim().isEmpty
        ? null
        : store.agent(senderId);
    // 顶层 agent 自成一队（与 `_effectiveTeamOf` / turn 事件同一口径）。
    final String senderTeam = senderAgent == null
        ? MessageSources.innerTeam
        : (senderAgent.teamId.trim().isEmpty
              ? senderAgent.id
              : senderAgent.teamId.trim());
    final MessageEnvelope envelope = MessageEnvelope.parse(<String, dynamic>{
      'type': MessageType.commonMessage.wire,
      'subtype': MessageSubtype.task.wire,
      'inject_mode': InjectMode.direct.wire,
      'source': <String, dynamic>{
        'team_id': senderTeam,
        'agent_id': senderAgent == null
            ? MessageSources.system
            : senderAgent.id,
        'session_id': senderAgent == null ? MessageSources.mainSession : '',
      },
      'target': <String, dynamic>{
        'agent_id': agent.id,
        'session_id': sessionId,
      },
      'content': text,
    });
    final CoreSession session = _resolveSession(agent, sessionId, content);
    await store.ensureMessagesLoaded(agent.id, session.sessionId);
    // 成员消息走 user 通道进来：送模型那一份必须套 NOTICE 信封——对模型而言它
    // 与用户亲口说的话长得一样，不标出来就会被当成新命令执行（用户 2026-11-29）。
    _appendInbound(agent, session, envelope, teammateName: sender);
    memoryTickRequest?.call(agent.id, session.sessionId);
    autoTitleRequest?.call(agent.id, session.sessionId);
    await _submitInbound(
      envelope,
      session,
      (List<String> promote) => _runReply(
        agent,
        session,
        text,
        promoteMessageIds: promote,
      ),
    );
  }

  /// 处理 `user_answer`（`ask_user_question` 的应答）。
  ///
  /// 帧口径（前端 `message_panel._handleAskAnswer`）：
  /// `{type: 'user_answer', data: {question_id, answers: [..]}}`。
  /// **多问题**：`answers` 是逐题答案（与提问的 `questions` 等长）；
  /// 老前端只给 `answer`（单值）= 第一问的答案，其余按"未作答"落库。
  /// 返回是否真的改变了状态（重复作答返回 false，幂等）。
  bool handleUserAnswer(Map<String, dynamic> frame) {
    final Map<String, dynamic> data = _dataOf(frame);
    final String qid =
        (data['question_id'] ?? data['qid'] ?? frame['question_id'] ?? '')
            .toString();
    if (qid.isEmpty) return false;
    return questions?.answer(qid, _answersOf(data, frame)) ?? false;
  }

  /// 逐题答案：`answers`（数组，新前端）优先，退回 `answer`（单值，老前端）。
  static List<String> _answersOf(
    Map<String, dynamic> data,
    Map<String, dynamic> frame,
  ) {
    final Object? raw = data['answers'] ?? frame['answers'];
    if (raw is List) {
      return raw.map((dynamic e) => e?.toString() ?? '').toList();
    }
    final Object? single = data['answer'] ?? frame['answer'];
    return single == null ? const <String>[] : <String>[single.toString()];
  }

  /// 处理 `cancel_question`（用户放弃作答）。
  bool handleCancelQuestion(Map<String, dynamic> frame) {
    final Map<String, dynamic> data = _dataOf(frame);
    final String qid = (data['question_id'] ?? data['qid'] ?? data['id'] ?? '')
        .toString();
    if (qid.isEmpty) return false;
    return questions?.cancel(qid, reason: '用户取消') ?? false;
  }

  /// 兼容两种帧形状：`{data: {...}}` 与把字段直接放在顶层。
  static Map<String, dynamic> _dataOf(Map<String, dynamic> frame) {
    final Object? raw = frame['data'];
    if (raw is Map) {
      return raw.map((dynamic k, dynamic v) => MapEntry(k.toString(), v));
    }
    return frame;
  }

  /// 后台任务完成后唤醒 agent（terminal hook 模式）。
  ///
  /// 提示以 **agent 角色**消息进入会话（前端直接渲染，历史重载也还在），随后
  /// 发起新一轮生成——新一轮读到的历史最后一条就是它，模型因此能接着任务继续。
  Future<void> wake({
    required String agentId,
    required String sessionId,
    required String notice,
    SubagentTag? subagent,
  }) async {
    final CoreAgent? agent = store.agent(agentId);
    // **临时员工被唤醒**（terminal hook 完成 / 后台任务完成）：临时员工没有自己的会话
    // （会话只属于真实 agent；`SubagentStore.session` 是纯转发），所以会话、历史与
    // 落库归属都要走它名册里的**会话主人**；那一轮仍以**它自己**的身份跑（运行键
    // `(sub_…, session)`，绝不与"正阻塞等它的父"撞键，多个后台临时员工各占各的槽）。
    //
    // 旧实现直接用 `sub_…` 取会话 ⇒ 拿到 null 就 return：完成提示不落库、子也永远
    // 不被唤醒、父在 `wait_for` / 阻塞 `subagent` 上白等（用户 2026-10-03 现场）。
    final CoreSubagent? record = subagents?.handle(agentId);
    final String ownerId = record?.ownerAgentId ?? agentId;
    final CoreSession? session = store.session(ownerId, sessionId);
    if (agent == null || session == null) return;
    await store.ensureMessagesLoaded(ownerId, session.sessionId);
    if (record != null) {
      // 被唤醒者自己的标记（这一轮的运行身份）与**报告来源**的标记要分开：
      // - 下级完成 → 上级（`subagent != null`）：报告按 `subagent_report` 落库，
      //   带**下级**标记（UI 归到下级名下），上级历史由 `SubagentStore.messages`
      //   放行直接下级的报告，于是它这一轮读得到"活干完了"；
      // - terminal hook 唤醒子自己（`subagent == null`）：提示是**它自己的输入**，
      //   用 `notice`（`subagent_report` 会被它自己的历史排掉）。
      final SubagentTag selfTag = SubagentTag(
        id: record.id,
        name: record.name,
        parentId: record.parentId,
        level: record.level,
      );
      final SubagentTag reportTag = subagent ?? selfTag;
      final CoreMessage noticeMessage = _sendNotice(
        agent,
        session,
        notice,
        kind: subagent == null
            ? MessageKinds.notice
            : MessageKinds.subagentReport,
        subagent: reportTag,
        transcriptAgentId: ownerId,
      );
      // 临时员工不走消息机的 Agent 实例（它没有自己的会话/状态机），所以它的
      // "在途插入"也不经过 `_submitInbound`：直接按**它自己的运行键**
      // （`(sub_…, session)`，见 `_runTurn` 的 runKey）挂一条待注入项，由
      // `_runTurn` 的 pullInputs 在工具批跑完的空窗期取走。台账 id 留空
      // （它没有收件箱，`_markInboxDone` 会跳过）。
      final String subKey = _runKey(agentId, session.sessionId);
      if (_running[subKey] != null) {
        _pendingInputs
            .putIfAbsent(subKey, () => <_PendingInput>[])
            .add(_PendingInput(messageId: '', ref: _toRef(noticeMessage)));
        return;
      }
      // 没有在途轮次：照旧入会话串行链。这份快照**在落库之后**取，末尾就是这条
      // 通知，所以"轮到它跑时输入已被淹没"的坑在这条路上不存在。
      // 但快照之前必须先把会话消息装载好：未装载时同步读只拿得到"刚追加的这条通知"，
      // 被唤醒的临时员工会以为上下文只有这一句（与主链路同一个坑）。
      await store.ensureMessagesLoaded(agentId, session.sessionId);
      final List<CoreMessageRef> history = store
          .messages(agentId, session.sessionId)
          .map(_toRef)
          .toList(growable: false);
      return _enqueue(
        agentId,
        session.sessionId,
        () => _runTurn(
          agent,
          session,
          notice,
          // 本轮身份 = 被唤醒者自己（不是报告来源的下级）：输出、帧与运行键都归它。
          subagent: selfTag,
          transcriptAgentId: ownerId,
          history: history,
          freshContext: true,
        ),
      );
    }
    // 按 `kind='notice'` 落库（UI 仍渲染成 agent 消息），但**引擎翻译时按 user 处理**：
    // 实测（见 `.self/plan/20261001-thinking-400-and-interrupt/recon.md`）表明，
    // 带 tools 的思考模式端点（DeepSeek）不允许请求以"没有 reasoning_content 的
    // assistant 消息"收尾，而 hook 提示恰恰是追加到历史末尾的那条 —— 之前正是它
    // 让唤醒轮次连续 400。按 user 翻译同时也纠正了"模型以为那句是自己说的"。
    //
    // [subagent] 非空 = 这条完成通知来自一个**后台临时员工**：消息与帧都要带上它的
    // 标记（前端据此把它显示在这名临时员工名下）。多个后台临时员工并发完成时，
    // 每次 wake 都是**独立的一条消息 + 独立的一轮**，不会互相覆盖。
    // 后台完成报告用**独立 kind**（`subagent_report`）：它带 subagent 标记（前端按
    // 它分组到那名临时员工名下），但又是**唯一**会进发起者模型上下文的带标记消息
    // （发起者必须知道活干完了）；临时员工自己的历史则把它排掉（见 store/records.dart）。
    final CoreMessage noticeMessage = _sendNotice(
      agent,
      session,
      notice,
      kind: subagent == null
          ? MessageKinds.notice
          : MessageKinds.subagentReport,
      subagent: subagent,
    );
    // hook 完成提示是**系统来源的 task**：走消息机。在途时它按 direct 语义插进
    // "最近一次 API 调用 + 它的工具调用全部跑完"的空窗期（AC-3 插入点）。
    //
    // **必须把落库的 `noticeMessage` 传进去**：`_submitInbound` 的在途注入分支
    // 要求 `message != null`，漏传就退化成"排进 direct 队列、等整轮结束再起一轮"。
    // 而一轮可能跑十几分钟：等轮到这条通知时，它的位置早已被本轮后续的
    // thinking/工具/正文淹到历史中间，`history` 末尾又成了 agent 自己的输出，于是
    // 这一轮**没有以 user 收尾的输入**——模型读到空 user turn（现场表现为
    // "The user turn is empty again"，见 2026-11-29 的 hook 通知排队 37 分钟）。
    final MessageEnvelope envelope = MessageEnvelope.parse(<String, dynamic>{
      'type': MessageType.commonMessage.wire,
      'subtype': MessageSubtype.task.wire,
      'inject_mode': InjectMode.direct.wire,
      'source': <String, dynamic>{
        'team_id': MessageSources.innerTeam,
        'agent_id': MessageSources.system,
        'session_id': MessageSources.mainSession,
      },
      'target': <String, dynamic>{
        'agent_id': agentId,
        'session_id': session.sessionId,
      },
      'content': notice,
    });
    await _submitInbound(
      envelope,
      session,
      (_) => _runReply(agent, session, notice),
      message: noticeMessage,
    );
  }

  /// **对账探针**（见 `ToolResultProbe`）：这次工具调用的结果**已经落库**了吗？
  ///
  /// 只读、幂等、便宜（走存储里已加载的会话消息）。已有结果 ⇒ 返回**那一份原文**
  /// （`tool_result`，给人看的完整口径）⇒ 会话据此让批收尾；
  /// 找不到卡 / 结果为空 / 还没落库 ⇒ `null`（**绝不编造**）。
  ///
  /// 为什么需要它：工具**没有静态上限**，一条不返回的调用会让批永不结束，而批中途进来的
  /// 消息一律推迟到批结果之后（保留语义）⇒ 会话"消息只能进不能出"。有了它，**结果其实已经在
  /// 存储里**的那种情况就能自动收敛（用真值，不注入合成结果）；确实没有结果的，继续等
  /// 用户 / 插件 / agent 的显式关闭。
  Future<String?> probeToolResult({
    required String agentId,
    required String sessionId,
    required String toolCallId,
  }) async {
    final String id = toolCallId.trim();
    if (id.isEmpty) return null;
    await store.ensureMessagesLoaded(agentId, sessionId);
    for (final CoreMessage message in store.sessionMessages(
      agentId,
      sessionId,
    )) {
      if (!message.isTool || message.toolCallId != id) continue;
      final String result = message.toolResult.trim();
      return result.isEmpty ? null : result;
    }
    return null;
  }

  /// **自动修复落点**（引擎在把关处发现"结果永远拿不到"的工具卡时调用；
  /// 见 [ToolResultRepair] 与 `LlmAgentEngine._repairMissingToolResult`）。
  ///
  /// 做两件事：① 把失败信息写回**同一张**卡（存储层幂等：已有结果 / 找不到卡 ⇒ 不写）；
  /// ② 播一条 `tool_end` 帧——正在看这个会话的界面会把那张一直显示"运行中"的卡
  /// 填成失败（不播就得等下次重载历史才看得到）。返回是否真的改了。
  Future<bool> repairToolResult({
    required String agentId,
    required String sessionId,
    required String toolCallId,
    required String toolName,
    required String result,
  }) async {
    await store.ensureMessagesLoaded(agentId, sessionId);
    final bool wrote = store.repairToolResult(
      agentId,
      sessionId,
      toolCallId,
      toolResult: result,
      toolResultForModel: result,
    );
    if (!wrote) return false;
    CoreMessage? card;
    for (final CoreMessage message in store.sessionMessages(
      agentId,
      sessionId,
    )) {
      if (message.isTool && message.toolCallId == toolCallId) {
        card = message;
        break;
      }
    }
    if (card != null) {
      hub.broadcast(<String, dynamic>{
        'type': WsOutboundType.toolEnd,
        'id': card.id,
        'name': card.toolName ?? toolName,
        'result': result,
        'agent_id': agentId,
        'session_id': sessionId,
        // 临时员工的卡：标记照旧带上（前端据此归组，别让它冒充主 agent）
        if (card.subagentId.isNotEmpty) 'subagent_id': card.subagentId,
        if (card.subagentName.isNotEmpty) 'subagent_name': card.subagentName,
        if (card.subagentParentId.isNotEmpty)
          'subagent_parent_id': card.subagentParentId,
        if (card.subagentLevel > 0) 'subagent_level': card.subagentLevel,
      });
    }
    return true;
  }

  /// 中止全部在途生成（服务器关闭时）。
  void dispose() {
    unawaited(shutdown(interrupted: false));
  }

  /// 关停 / 挂起前的收尾：**先给在途轮次定性**，再取消。
  ///
  /// 为什么定性必须发生在取消之前：`dispose()` 之后 `_drainMessages` 仍可能把
  /// 那一轮正常跑完并写 `done`。若那样，新世只看台账就分不清"跑完了"还是
  /// "被进程退出打断"——旧世的判据（快照说在跑）会把 done 覆盖成 failed，
  /// 用户于是同时看到完整回答和"被中断"（计划 §3.3-①）。
  ///
  /// 因此口径是：**进程要走 ⇒ 在途轮次不再写 `failed`，台账保持 `inflight`**，
  /// 由新世的 [resumeFromSnapshot] 按历史末尾决定"接着跑 / 只补终态 / 收尾"。
  ///
  /// 为什么不再写 `failed`（2026-11-29 现场）：`agent` 调 `plugin_hot_restart` 重启
  /// 自己，旧世在退出时把那一轮钉成 `failed`；新世只认 `inflight`/`pending`，于是
  /// 日志里是"续跑 0 条"——刚写好的续跑能力永远轮不到它，self_update 的自我迭代
  /// 就此断在"谁能接着跑"这一步。写死终态 = 主动放弃续跑。
  ///
  /// 旧注释担心的那个 bug（`dispose()` 后 `_drainMessages` 把轮次跑完写 `done`，
  /// 旧世判据再把 `done` 覆盖成 `failed`）在新口径下不存在：新世**不改写终态**，
  /// 看到 `done` 就跳过，看到 `inflight` 才判续跑。
  ///
  /// [interrupted] 为 false 只用于进程内的软关停（测试收尾 / 确实不可续）：
  /// 仍然写 `failed` 定性。
  Future<void> shutdown({
    bool interrupted = true,
    String reason = 'process_exit_interrupted',
  }) async {
    final Map<String, _RunToken> tokens = Map<String, _RunToken>.of(_running);
    for (final MapEntry<String, _RunToken> entry in tokens.entries) {
      final _RunToken token = entry.value;
      final String messageId = _runningMessageIds[entry.key] ?? '';
      if (messageId.isNotEmpty) {
        _interruptedMessageIds.add(messageId);
        if (interrupted) {
          // **可续**的热重启：台账保持 `inflight`，交给新世按历史判续跑；
          // 同时记进 `_suspendedMessageIds`，让这一轮跑完时**不写任何终态**。
          _suspendedMessageIds.add(messageId);
        } else {
          // 不可续（软关停）：照旧定性成 failed。
          _interruptedMessageIds.add(messageId);
          final MessageInbox? inbox = agentInstances
              ?.existing(token.agentId)
              ?.inbox(token.sessionId);
          if (inbox != null) {
            try {
              await _markInboxFailed(
                inbox,
                messageId,
                '进程退出中断：该轮未收尾',
              );
            } catch (error) {
              log?.call('中断收尾写台账失败（$messageId）：$error');
            }
          }
        }
      }
      token.cancelled = true;
      token.hardCancelled = true; // 关服 = 真取消：在途提问不能挂着
      token.suspended = interrupted; // 收尾时不播"已停止"、不写终态
    }
    _running.clear();
    _runningMessageIds.clear();
    _chains.clear();
    _notified.clear();
    _resumedMessageIds.clear();
    // 临时员工只活在会话里：内存索引随进程收起（落盘名册仍在会话数据里，
    // 下次打开同一会话原样回来）。
    subagents?.clear();
    log?.call(
      '关停收尾：${tokens.length} 条在途轮次按中断定性'
      '（reason=$reason）',
    );
  }

  // ── 内部实现 ─────────────────────────────────────────────────────────

  CoreSession _resolveSession(
    CoreAgent agent,
    String sessionId,
    String content,
  ) {
    if (sessionId.isEmpty) {
      // 前端未指定会话：新建并把 `session_created` 推回（前端据此即时入列）
      final CoreSession created = store.createSession(
        agent.id,
        title: _titleFrom(content),
      )!;
      hub.broadcast(<String, dynamic>{
        'type': WsOutboundType.sessionCreated,
        'data': <String, dynamic>{
          'agent_id': agent.id,
          'session_id': created.sessionId,
          'title': created.title,
        },
      });
      return created;
    }
    final CoreSession? existing = store.session(agent.id, sessionId);
    if (existing != null) return existing;
    // 前端指定了核心不认识的会话 id（例如其本地兜底条目）：按给定 id 建之
    return store.createSession(agent.id, sessionId: sessionId)!;
  }

  static String _titleFrom(String content) {
    final String text = content.trim();
    if (text.isEmpty) return '新会话';
    return text.length > 30 ? '${text.substring(0, 30)}…' : text;
  }

  Future<void> _runReply(
    CoreAgent agent,
    CoreSession session,
    String userContent, {
    List<String> promoteMessageIds = const <String>[],
  }) => _runTurn(
    agent,
    session,
    userContent,
    promoteMessageIds: promoteMessageIds,
  );

  /// 跑一轮生成的**唯一实现**（普通轮与临时员工轮共用同一条路径）。
  ///
  /// 两条身份只差三处，全部由参数表达：
  /// - [transcriptAgentId]：消息**归集到谁**（临时员工归集到它的会话主人，用户因此
  ///   能在会话历史里看到它干了什么）；
  /// - [subagent]：给每条消息/帧打上 subagent 标记（前端据此分组）；
  /// - [history] / [freshContext]：临时员工只带**它自己**的历史（复用 = 历史延续），
  ///   且不做上下文压缩（它的历史由复用累积，压缩水位线属于父会话）。
  ///
  /// **运行标识永远是 [agent] 自己的**（`(agent.id, sessionId)`）：临时员工因此
  /// 绝不会和"正阻塞等它的父 agent"那一轮撞键（撞了就是死锁），多个后台临时员工
  /// 也能真正并行（各占各的 `_running` 槽）。
  Future<_TurnOutcome> _runTurn(
    CoreAgent agent,
    CoreSession session,
    String userContent, {
    SubagentTag? subagent,
    String? transcriptAgentId,
    List<CoreMessageRef>? history,
    bool freshContext = false,
    List<String> promoteMessageIds = const <String>[],
  }) async {
    final String ownerId = transcriptAgentId ?? agent.id;
    final String runKey = _runKey(agent.id, session.sessionId);
    // 上一轮收尾时没投进上下文的待注入消息（见 [_settlePendingInputs]）：并入本轮，
    // 与本批一起**一次性**提到末尾。它们不能各自再占一轮（那正是 known-issues #65）。
    final List<String> carried =
        _carryPromote.remove(runKey) ?? const <String>[];
    final List<String> promoteAll = <String>[
      ...carried,
      for (final String id in promoteMessageIds)
        if (!carried.contains(id)) id,
    ];
    final _RunToken token = _RunToken()
      ..agentId = agent.id
      ..sessionId = session.sessionId
      ..startedAt = DateTime.now().millisecondsSinceEpoch
      // 只有临时员工轮记归属：父 agent 的 stop / 插话要能连带停掉它
      ..ownerAgentId = subagent == null ? '' : ownerId;
    // **轮边界统一装载闸门**（所有入口在这里汇合：用户消息 / 热重启续跑 / hook
    // 通知 / REST 委派）。同步侧读到未装载的会话缓存只会看到"本轮新追加的那几条"，
    // 之后按水位线 `skip` 就会把历史连本轮输入一起丢掉（真机事故：模型只看到一份
    // 旧 handover 就接着干活）。装载幂等，已装载的会话这里是一次空转。
    // 临时员工轮的历史是它自己那一段（由 `history` 传入），不碰父会话缓存。
    if (subagent == null) {
      try {
        await store.ensureMessagesLoaded(agent.id, session.sessionId);
      } catch (error) {
        log?.call('轮前装载会话消息失败（${agent.id}|${session.sessionId}）：$error');
      }
    }
    _running[runKey] = token;
    // 一条消息/一帧的**归属与标记**：普通轮 = 自己，临时员工轮 = 会话主人 + 标记
    final Map<String, dynamic> envelope = <String, dynamic>{
      'agent_id': ownerId,
      'session_id': session.sessionId,
      if (subagent != null) ...subagent.frameFields,
    };
    // Q13：token 管道（思考 / 正文 / 工具参数**共用一条**）。本轮内复用同一个
    // 节拍器，三者的时间轴因此连续，速率口径也完全一致。
    //
    // 速率**现读**（rateProvider）而不是在开始时快照：设置页点「应用」后，正在
    // 生成中的这一轮下一批 token 就按新速率走，不必等下一次发消息。设置本身仍然
    // 由 core 持久化（POST /api/settings/token-rate），这里只解决"何时生效"。
    final TokenPacer roundPacer =
        pacer ??
        TokenPacer(
          tokensPerSecond: settings.tokenAcquisitionRate.toDouble(),
          rateProvider: () => settings.tokenAcquisitionRate.toDouble(),
          enabled: pacingEnabled ?? _pacingByDefault,
        );
    // 逐模型的字符 → token 比例（Q1-①）：工具参数与思考/正文必须同口径。
    final double tokenScale =
        settings.model(agent.modelId)?.tokenScale ?? tokens.defaultTokenScale;
    // 推送刷新帧率：本轮所有流式增量先攒帧，按帧率合并成一条 `msg_chunk` 下发。
    // 内容总量不变（落库用完整文本），只把「逐 token 下发」降为「按帧率下发」，
    // 避免以 token 速率刷屏。帧窗口由设置页调节；节奏控制被整体关闭时（测试旋钮）
    // 不挂定时器——攒下的增量只在显式 flush 点落地，"同一帧窗口内合并成一帧"
    // 因此与 OS 计时器粒度无关。
    final _ChunkPump pump = _ChunkPump(
      frameWindow: roundPacer.enabled
          ? frameWindowFor(settings.frameRate)
          : Duration.zero,
      envelope: envelope,
      hub: hub,
    );
    hub.broadcast(<String, dynamic>{
      'type': WsOutboundType.agentStatus,
      'data': <String, dynamic>{
        'agent_id': ownerId,
        'session_id': session.sessionId,
        'status': 'working',
        if (subagent != null) ...subagent.frameFields,
        // `own_running` 只出现在**主 agent 自己**的帧上（子级帧靠 `subagent_id`
        // 区分）：true = 这个 agent 自己在跑。界面据此决定主视角的发送/停止键——
        // 临时员工在跑不该把主视角变成停止键（用户 2026-10-03）。**加法**新键，
        // 既有键的语义一个字没改。
        if (subagent == null) 'own_running': true,
        // per-session（2026-11-25）：这条会话正在跑；`agent_running` 是聚合。
        'session_running': true,
        'agent_running': true,
      },
    });

    // ── Q3 消息分段 ──────────────────────────────────────────────────────
    // 每个 thinking 段 / 正文段 / 工具卡片各自是一条消息。用 `??=` 复用单条消息
    // 会让所有思考挤进同一张卡片、把工具轮之间的中间正文并进最终回复，最终输出的
    // 位置也会随第一次 text 事件漂移到最前面。
    _PendingMessage? thinkingSegment;
    _PendingMessage? textSegment;
    final Map<String, _PendingMessage> toolSegments =
        <String, _PendingMessage>{};
    // 最近开始的段 id：`msg_usage` 要挂在一张已存在的卡片上（工具循环里就挂在
    // 工具卡片上，与参考实现一致）。
    String lastSegmentId = '';
    // 工具调用轮次（插件生态）：**本任务内**从 1 开始计数，随 `agent.tool_call`
    // 事件下发给插件——插件据此实现"超过 N 次就停"（Q8：限制交给插件做）。
    int toolRound = 0;
    // 本轮耗时（广播 turn.* 用）：从**进入生成**算到收尾，不含前面的压缩与提示词钉住
    // ——那两个已经有自己的读数面，混进来会让插件算出的“模型耗时”偏高。
    final Stopwatch turnWatch = Stopwatch()..start();
    // 端点给的 finish_reason（广播用；端点没给就带空串，不猜）。
    String finishReason = '';
    // 整轮正文：端点没给 usage 时，completion 的兜底口径是**整轮**生成量。
    final StringBuffer roundText = StringBuffer();
    Map<String, dynamic>? usage;
    bool cancelled = false;
    String? errorMessage;
    // 本轮**最后一段正文**：临时员工的"最终报告"取它（结束时仍开着的那段优先）
    String lastTextBody = '';

    /// Responses 推理项先攒着：挂到本轮**下一条真正落库的消息**上（thinking /
    /// text / tool 任一），不单独产生可见消息。
    final List<Map<String, dynamic>> pendingReasoningItems =
        <Map<String, dynamic>>[];

    void startSegment(_PendingMessage message) {
      message.started = true;
      pump.flush(); // 先把上一批增量落地，保证界面顺序与事件顺序一致
      hub.broadcast(<String, dynamic>{
        'type': WsOutboundType.msgStart,
        'id': message.id,
        'kind': message.kind,
        ...envelope,
      });
      lastSegmentId = message.id;
    }

    void appendChunk(_PendingMessage message, String delta) {
      // 正文完整写入（落库口径不变），下发则交给 pump 按帧率攒帧合并
      message.content.write(delta);
      pump.add(message.id, delta);
    }

    // 落库一段：思考段 / 正文段各自独立成消息（中间输出不再并进最终回复），
    // 工具调用一条一张卡片；空文本不落库。
    void persistSegment(
      _PendingMessage message, {
      Map<String, dynamic>? usage,
    }) {
      // 推理项挂到本轮第一条真正落库的消息上；顺序仍在 assistant / tool 之前。
      if (pendingReasoningItems.isNotEmpty) {
        message.reasoningItems = <Map<String, dynamic>>[
          ...?message.reasoningItems,
          ...pendingReasoningItems,
        ];
        pendingReasoningItems.clear();
      }
      if (message.kind == 'tool') {
        if (message.toolName == null) return;
        store.appendMessage(
          CoreMessage(
            id: message.id,
            agentId: ownerId,
            sessionId: session.sessionId,
            role: 'agent',
            content: '',
            timestamp: DateTime.now().millisecondsSinceEpoch,
            kind: 'tool',
            toolName: message.toolName,
            toolArguments: message.toolArguments,
            toolResult: message.toolResult,
            toolCallId: message.toolCallId.isEmpty ? null : message.toolCallId,
            // 「送模型那一份」按原样落库：下一轮重建历史时直接取用（缓存前缀）
            toolArgumentsRaw: message.toolArgumentsRaw,
            toolResultForModel: message.toolResultForModel,
            toolResultImages: message.toolResultImages,
            toolResultMedia: message.toolResultMedia,
            reasoningItems: message.reasoningItems,
            subagentId: subagent?.id ?? '',
            subagentName: subagent?.name ?? '',
            subagentParentId: subagent?.parentId ?? '',
            subagentLevel: subagent?.level ?? 0,
          ),
        );
        return;
      }
      final String body = message.content.toString();
      // 推理项单独存在时也要落库（可能没有可见摘要）；否则下一轮无法回放。
      final bool hasReasoningItems =
          message.reasoningItems != null && message.reasoningItems!.isNotEmpty;
      if (body.isEmpty && !hasReasoningItems) return;
      if (message.kind == 'text') lastTextBody = body;
      store.appendMessage(
        CoreMessage(
          id: message.id,
          agentId: ownerId,
          sessionId: session.sessionId,
          role: 'agent',
          content: body,
          timestamp: DateTime.now().millisecondsSinceEpoch,
          kind: message.kind,
          usage: usage,
          reasoningItems: message.reasoningItems,
          subagentId: subagent?.id ?? '',
          subagentName: subagent?.name ?? '',
          subagentParentId: subagent?.parentId ?? '',
          subagentLevel: subagent?.level ?? 0,
        ),
      );
    }

    /// 结束一段：`msg_end` + 落库（对应参考实现的 `_close_thinking` / `_close_text`）。
    void endSegment(
      _PendingMessage message, {
      Map<String, dynamic>? usage,
      bool cancelled = false,
    }) {
      // msg_end 之前必须先落地全部增量：这样封口水位才是"本段最后一条增量帧的
      // 序号"，前端收到的正文也才完整（帧序与事件序一致，见 [_ChunkPump]）。
      pump.flush();
      // 封口水位（可选字段）：值 = 本段最后一条 `msg_chunk` 的序号，本段没下发过
      // 增量时**省略**（不是写 0——0 是合法序号，会把第一条增量判成重播）。
      // 前端封口时把已消费水位一并推进到段末，即使封口集合被历史整批重建清掉，
      // 更老的重播帧仍会被序号判据挡住（协议见 `WsStreamSeq`）。
      final int? sealSeq = pump.sealSeq(message.id);
      // 没有下发过 msg_start 的段（只有推理项、没有可见摘要）不发 msg_end：
      // 否则前端会收到"凭空结束"的帧。落库仍然发生。
      if (message.started) {
        hub.broadcast(<String, dynamic>{
          'type': WsOutboundType.msgEnd,
          'id': message.id,
          'usage': usage,
          'cancelled': cancelled,
          // 空值 = 本段没下发过增量：整条字段省略（空值标记由 Dart 的空感知元素负责）
          WsStreamSeq.field: ?sealSeq,
          ...envelope,
        });
      }
      persistSegment(message, usage: usage);
    }

    // thinking 段：遇正文 / 工具调用 / 提问即关闭（独立 id，落库 kind=thinking）。
    void closeThinking({bool cancelled = false}) {
      final _PendingMessage? message = thinkingSegment;
      if (message == null) return;
      thinkingSegment = null;
      endSegment(message, cancelled: cancelled); // 思考段不带 usage
    }

    // text 段：遇工具调用即关闭，且**独立落库**（中间输出不带 usage）。
    void closeText() {
      final _PendingMessage? message = textSegment;
      if (message == null) return;
      textSegment = null;
      endSegment(message);
    }

    // 自动压缩（M7d-4）：长会话先把早期历史总结掉，再按「摘要 + 近期消息」生成。
    // 这只是"本轮生成前那一次"；工具循环里**每一轮 API 调用前**还会再检查
    // （Q1-③），那次由引擎经 [LlmAgentEngine.toolTurnCompactor] 回调回这里，
    // 用的是同一套阈值与水位线。
    // 临时员工轮**不做压缩**：压缩水位线（`compactedMessageCount`）是父会话的口径，
    // 而它的历史是"自己那一段"；它的上下文上限交给端点的超限报错显式表达。
    // 先把系统提示词钉好（内部会把所有冷热来源热完），**再**压缩：压缩用的线形前缀
    // 必须与这一轮实发的逐字一致——否则那一次压缩从第 0 个 token 起就吃不到端点缓存
    // （真机事故：重启后第一个请求正好是压缩，24 万 token 全价，见 known-issues #28）。
    // handover 优先于压缩：它不需要总结模型，且消费后水位线已经推进。
    // 临时员工轮不消费父会话的交接（历史口径不同，见上面的水位线说明）。
    if (subagent == null && !freshContext) {
      await _consumeHandover(agent, session);
    }
    await _ensureSystemPromptPinned(agent, session.sessionId);
    final bool compacted = freshContext
        ? false
        : await _autoCompact(agent, session);
    if (compacted) {
      // compact 之后是允许重建系统提示词的时机之一（前缀本来就要重写）
      invalidateSystemPrompt(agent.id, session.sessionId);
      await _ensureSystemPromptPinned(
        agent,
        session.sessionId,
        reason: PromptSnapshotReason.compact,
      );
    }
    final AgentRunContext context = _contextOf(
      agent,
      session,
      userContent: userContent,
      transcriptAgentId: ownerId,
      historyOverride: history,
      fresh: freshContext,
      promoteMessageIds: promoteAll,
      // 工具层看到的取消 = **硬**取消（插话不算）："任何工具调用执行期间不被插话打断"
      isHardCancelled: () => token.hardCancelled,
      // AC-3 插入点与迭代边界终止：真实 agent 轮与**临时员工轮都接插入点**。
      //
      // 临时员工没有消息机的 Agent 实例（台账收尾会因 `inbox == null` 自动跳过），
      // 但它同样需要"工具批跑完的空窗期"插入：否则它在跑长任务时，后台任务完成的
      // 通知只能排到整轮之后（与主 agent 那次「排 37 分钟」是同一个坑）。
      // 空窗期信号仍只对真实 agent 广播（界面按 agent 分组，临时员工没有自己的
      // 状态机）；每次取件前先广播一次，界面据此把等待槽里的消息投递出来。
      pullInputs: () {
        if (subagent == null) {
          _broadcastInsertPoint(agent.id, session.sessionId);
        }
        return _drainPendingInputs(runKey, agent.id, session.sessionId);
      },
      shouldTerminate: subagent == null
          ? () => token.terminateAfterBatch
          : null,
    );

    // **一次性投递进上下文**：这一批消息（含上一轮遗留的）在本次请求里被提到末尾
    // ⇒ 播一条投递成功回执，界面据此把等待槽里的"已受理"收掉。
    if (promoteAll.isNotEmpty) {
      _broadcastInserted(agent.id, session.sessionId, promoteAll);
    }
    try {
      await for (final AgentEvent event in engine.run(
        context,
        isCancelled: () => token.cancelled,
      )) {
        if (event is AgentText) {
          closeThinking(); // thinking 段遇正文即关闭
          final _PendingMessage message = textSegment ??= _PendingMessage(
            id: CoreIds.message(),
            kind: 'text',
          );
          if (message.content.isEmpty) startSegment(message);
          appendChunk(message, event.delta);
          roundText.write(event.delta);
          await roundPacer.consume(
            estimateTokens(event.delta, scale: tokenScale),
          );
        } else if (event is AgentThinking) {
          final _PendingMessage message = thinkingSegment ??= _PendingMessage(
            id: CoreIds.message(),
            kind: 'thinking',
          );
          if (message.content.isEmpty) startSegment(message);
          appendChunk(message, event.delta);
          await roundPacer.consume(
            estimateTokens(event.delta, scale: tokenScale),
          );
        } else if (event is AgentReasoningItem) {
          // Responses 推理项：不产生可见段，攒到本轮第一条落库消息上。
          pendingReasoningItems.add(event.item);
        } else if (event is AgentToolStart) {
          // 工具调用：先关掉在开的思考与正文段（各自 msg_end + 落库），再立卡片
          closeThinking();
          closeText();
          final _PendingMessage message =
              _PendingMessage(id: event.id, kind: 'tool')
                ..toolName = event.name
                ..toolArguments = event.arguments
                ..toolArgumentsRaw = event.rawArguments
                ..toolCallId = event.callId
                // 轮次 = 本任务内第几次工具调用（插件按它判"超限"）
                ..round = ++toolRound;
          toolSegments[event.id] = message;
          // 插件生态：**工具调用开始**事件。先发事件再等工具执行——插件因此有机会在
          // 工具真正跑起来之前（乃至下次调用之前）用 `agent.stop` 掐掉超限的轮次。
          _publishToolCall(
            agent,
            session,
            message,
            AgentEvents.phaseStart,
            teamAgentId: ownerId,
          );
          // Q13：工具参数按 `字符数 / token_scale` 折算 token，走**同一条** token
          // 管道排队推送 —— write 这类大参数调用自然产生等待，read 几乎不等待。
          await roundPacer.consume(
            estimateTokens(jsonEncode(event.arguments), scale: tokenScale),
          );
          pump.flush(); // 工具卡片前先落地正文，避免界面顺序错位
          hub.broadcast(<String, dynamic>{
            'type': WsOutboundType.toolStart,
            'id': message.id,
            'name': event.name,
            'arguments': event.arguments,
            ...envelope,
          });
          lastSegmentId = message.id;
        } else if (event is AgentToolEnd) {
          final _PendingMessage? message = toolSegments.remove(event.id);
          if (message == null) continue;
          message.toolResult = event.result;
          message.toolResultForModel = event.modelContent;
          if (event.images.isNotEmpty) message.toolResultImages = event.images;
          if (event.media.isNotEmpty) message.toolResultMedia = event.media;
          // 插件生态：**工具调用结束**事件（与开始事件同 `call_id` / `round`，插件
          // 据此统计每次耗时；工具名以结束事件为准，兜底用卡片里的名字）。
          _publishToolCall(
            agent,
            session,
            message,
            AgentEvents.phaseEnd,
            tool: event.name,
            teamAgentId: ownerId,
          );
          // 工具结果**直接推**、不延迟（Q13）：等待只花在参数上；推完即进入下一轮
          pump.flush();
          hub.broadcast(<String, dynamic>{
            'type': WsOutboundType.toolEnd,
            'id': event.id,
            'name': event.name,
            'result': event.result,
            ...envelope,
          });
          persistSegment(message); // 工具卡片与结果一起落库（与帧同 id）
        } else if (event is AgentUsage) {
          usage = event.usage;
          // 记下本跳端点**真实** prompt_tokens：工具循环里的轮内压缩判据要用它与进度条同源
          _recordLivePromptTokens(runKey, event.usage);
          pump.flush();
          hub.broadcast(<String, dynamic>{
            'type': WsOutboundType.msgUsage,
            'id': lastSegmentId,
            'usage': event.usage,
            ...envelope,
          });
        } else if (event is AgentNotice) {
          // 系统发言（重试进度等）：立刻落库 + 下发，但**不进模型上下文**（llm_hidden）。
          // 不下发的话，用户面对的就是"最长两分多钟的空白"。
          _sendNotice(
            agent,
            session,
            event.text,
            llmHidden: true,
            subagent: subagent,
            transcriptAgentId: ownerId,
          );
        } else if (event is AgentError) {
          errorMessage = event.message;
        } else if (event is AgentDone) {
          if (event.cancelled) cancelled = true;
          if (event.finishReason.isNotEmpty) finishReason = event.finishReason;
        }
      }
    } catch (error) {
      errorMessage ??= '生成失败：$error';
    }
    if (token.cancelled) cancelled = true;
    // 结束/中断本轮：停表并落地残余增量，保证 msg_end 之前正文已全部下发
    pump.dispose();

    // 端点没给 usage 时用本地估算兜底（前端上下文进度条依赖该字段）；
    // completion 的兜底口径是**整轮正文**（工具循环里模型生成了多轮内容）。
    final Map<String, dynamic> finalUsage =
        usage ?? usageOf(agent, userContent, roundText.toString());

    // 仍在开的思考段：收尾（不带 usage，对应参考实现 finally 里的 _close_thinking）
    closeThinking(cancelled: cancelled);

    // 结束时仍打开的正文段 = **最终回复**：整段全文 + usage（usage 只挂最后一条）
    final _PendingMessage? finalText = textSegment;
    if (finalText != null) {
      textSegment = null;
      endSegment(finalText, usage: finalUsage, cancelled: cancelled);
    }

    // 没等到结果的工具卡片（中途取消 / 异常）：照旧落库，历史里不丢这张卡
    for (final _PendingMessage message in toolSegments.values) {
      persistSegment(message);
    }
    toolSegments.clear();

    // 只有推理项、没有任何正文 / 工具段的极端回合：补一条"仅推理项"的 thinking
    // 消息落库（不下发可见帧），否则下一轮无法回放这些 reasoning item。
    if (pendingReasoningItems.isNotEmpty) {
      thinkingSegment = _PendingMessage(
        id: CoreIds.message(),
        kind: 'thinking',
      );
      closeThinking(cancelled: cancelled);
    }

    // 临时员工的"最终报告"：结束时仍开着的那段正文优先，否则用本轮最后一段正文
    // （它可能以工具调用收尾——那时最后一段中间正文就是它唯一说出来的话）。
    final String finalBody = finalText?.content.toString() ?? '';
    final String report = finalBody.trim().isNotEmpty
        ? finalBody
        : lastTextBody;

    final String? failure = errorMessage;
    if (failure != null) {
      // 1) error 帧（日志/遥测）；2) 一条**可见**的 agent 消息（前端只忽略 error 帧）。
      // 落库带 llm_hidden：**给人看，不喂模型**——否则模型下一轮读到这句错误，会把它
      // 当成"新的排查任务"接着干活（用户实测反馈）。
      _sendError(failure);
      _sendNotice(
        agent,
        session,
        failure,
        llmHidden: true,
        subagent: subagent,
        transcriptAgentId: ownerId,
      );
    }
    // 挂起（热重启）不是"人叫停"：播"已停止本轮生成"会让人以为是自己停的，
    // 而且这一轮马上会被新世接着跑。只有真人叫停才播、才上报 cancelled。
    final bool userStoppedHere = cancelled && !token.suspended;
    if (userStoppedHere) {
      // 取消只可能来自**显式停止**（用户 `stop` / 删除 agent / 关服）：AC-2 起
      // 新消息不再打断在途轮次，因此这里总是给一条可见提示。
      _sendNotice(
        agent,
        session,
        '已停止本轮生成。',
        llmHidden: true,
        subagent: subagent,
        transcriptAgentId: ownerId,
      );
    }
    _publishTurnOutcome(
      agent: agent,
      session: session,
      teamAgentId: ownerId,
      errorMessage: failure,
      cancelled: userStoppedHere,
      contentChars: roundText.length,
      elapsedMs: turnWatch.elapsedMilliseconds,
      toolRounds: toolRound,
      finishReason: finishReason,
      subagentId: subagent?.id ?? '',
    );
    _running.remove(runKey);
    // 记忆管道（AGENT-MEM M4）：本轮消息已全部落库，触发一次异步消化。
    // 临时员工跳过——它的消息落在父会话历史里，父会话下一跳会一起带上。
    if (subagent == null) {
      memoryTickRequest?.call(agent.id, session.sessionId);
      autoTitleRefineRequest?.call(agent.id, session.sessionId);
    }
    // 本轮结束仍未取走的待注入消息：**不在这里收台账**（旧实现标 done，等于"这条
    // 永远不会被当成输入"，见 known-issues #65）。改记进 `_carryPromote`，下一轮
    // 一次性提到末尾；真正投进去之后才收。
    _settlePendingInputs(runKey, agent.id, session.sessionId);
    // 本轮已经把它们**投进上下文**了（`promoteAll` 至少进入了历史末尾），
    // 现在才收台账：投递成功 = `done`。
    if (carried.isNotEmpty && failure == null && !cancelled) {
      final MessageInbox? carryInbox = agentInstances
          ?.existing(agent.id)
          ?.inbox(session.sessionId);
      for (final String messageId in carried) {
        unawaited(_markInboxDone(carryInbox, messageId));
      }
    } else if (carried.isNotEmpty) {
      // 这一轮失败/被取消：把清单放回去，下一轮再投（台账保持原样）。
      _carryPromote.putIfAbsent(runKey, () => <String>[]).addAll(carried);
    }
    // 本轮结束：清掉它的实时真值（下一轮会在**自己**首跳的 AgentUsage 里重新写入；
    // 预压缩不依赖它，故留着也不会误读，但及时回收避免跨轮脏值堆积）。
    _livePromptTokens.remove(runKey);
    // 别的会话 / 别的后台临时员工可能还在跑：**per-session 口径**下，"这一轮结束"
    // 只对**这条会话**成立，所以这里总是发一条会话级 idle（带 session_id 与
    // `session_running`），聚合口径另用 `own_running` / `agent_running` 表达——
    // 以前"agent 还有别的会话在跑就整条不发"，于是多会话并行时：会话 A 结束了，
    // 界面与飞书都拿不到 A 的收尾信号（发送键不换回来、飞书那轮永远不 finalize）。
    //
    // **临时员工例外**：它有自己的标记、自己的视角（用户 2026-10-04 起还能被用户直接
    // 停止/追问），所以它这一轮结束就**总是**报自己的 idle——否则父那轮还卡着等它时
    // （blocking 模式）它那边的"工作中"永远亮着，面板也就不会把停止键换回发送键。
    final bool agentStillRunning = isRunning(ownerId);
    final bool sessionStillRunning = isSessionRunning(
      ownerId,
      session.sessionId,
    );
    if (subagent != null) {
      hub.broadcast(<String, dynamic>{
        'type': WsOutboundType.agentStatus,
        'data': <String, dynamic>{
          'agent_id': ownerId,
          'session_id': session.sessionId,
          'status': 'idle',
          ...subagent.frameFields,
          'session_running': sessionStillRunning,
          'agent_running': agentStillRunning,
        },
      });
    } else if (!agentStillRunning) {
      hub.broadcast(<String, dynamic>{
        'type': WsOutboundType.agentStatus,
        'data': <String, dynamic>{
          'agent_id': ownerId,
          'session_id': session.sessionId,
          'status': 'idle',
          // 「这个 agent 自己不再跑了」——与 working 帧同口径的加法键。
          'own_running': false,
          'session_running': false,
          'agent_running': false,
          'subagent_running': false,
        },
      });
    } else {
      // **主 agent 自己的这一轮结束了，但它名下的会话 / 临时员工还在跑**：这条会话
      // 报 idle（`session_running: false`），但 agent 整体仍在跑（`own_running: true`）
      // ——主视角的停止键与团队名单这类聚合消费者因此不会被误导（用户 2026-10-03：
      // 「主 agent 的消息按钮不应变为停止按钮」）。
      hub.broadcast(<String, dynamic>{
        'type': WsOutboundType.agentStatus,
        'data': <String, dynamic>{
          'agent_id': ownerId,
          'session_id': session.sessionId,
          'status': 'idle',
          'own_running': true,
          'session_running': sessionStillRunning,
          'agent_running': true,
          'subagent_running': hasSubagentRunning(ownerId),
        },
      });
    }
    return _TurnOutcome(
      report: report,
      error: failure ?? '',
      cancelled: cancelled,
      userStopped: token.userStopped,
    );
  }

  /// 跑一轮**临时员工**生成（`subagent` 工具的落点，见 [SubagentTurnRunner]）。
  ///
  /// 与普通轮的差别只有身份与历史：
  /// - 运行键 = `(subagentId, sessionId)` —— 父 agent 此刻正阻塞等它，两者**绝不撞键**
  ///   （撞了会死锁）；同时这也让 N 个后台临时员工各自独立并行（不互相顶掉轮次）；
  /// - 消息归集到**会话主人**的会话，并带上 subagent 标记（用户看得到它干了什么，
  ///   父 agent 的模型上下文则被 `messages()` 挡在外面）；
  /// - 上下文 = **它自己**的历史（`store.messages(subId, sid)`）：不含父会话、
  ///   不做压缩；复用同一个 id 时这份历史天然延续（"历史延续、配置不变"）；
  /// - 本轮先把 task 记成一条带标记的 `notice`（引擎按 user 翻译）：它既是这次任务的
  ///   输入，也是复用时历史延续的锚点。
  Future<SubagentTurnResult> runSubagent(SubagentTurnRequest request) async {
    final SubagentTag tag = request.tag;
    final CoreAgent? sub = store.agent(tag.id);
    if (sub == null) {
      return const SubagentTurnResult(error: '临时员工未注册或已被清理（请重新召一个）');
    }
    final CoreAgent? owner = store.agent(request.ownerAgentId);
    if (owner == null) {
      return SubagentTurnResult(error: '发起者不存在：${request.ownerAgentId}');
    }
    CoreSession? session = store.session(owner.id, request.sessionId);
    session ??= store.createSession(owner.id, sessionId: request.sessionId);
    if (session == null) {
      return SubagentTurnResult(error: '会话不可用：${request.sessionId}');
    }
    await store.ensureMessagesLoaded(owner.id, session.sessionId);
    final String runKey = _runKey(tag.id, request.sessionId);
    if (_running.containsKey(runKey)) {
      return SubagentTurnResult(
        error:
            '临时员工「${tag.name}」正在跑上一轮（${tag.id}）：'
            '等它这一轮结束后再复用，或新召一个（不填 subagent_id）。',
      );
    }
    // 用户直接说的那句话，调用方（[sendToSubagent]）**已经落库**了：
    // 它得是 `role='user'` 的普通消息，屏幕上就是"我对它说了一句"，
    // 不能再补一条 `subagent_task`（那会变成两句）。
    if (!request.fromUser) {
      store.appendMessage(
        CoreMessage(
          id: CoreIds.message(),
          agentId: owner.id,
          sessionId: session.sessionId,
          role: 'agent',
          content: request.task,
          // 它自己那一轮的输入：与 hook 提示同类（引擎按 user 翻译），但发起者的上下文
          // 里没有它（任务已经写在发起者的 subagent 工具调用参数里了）
          kind: MessageKinds.subagentTask,
          timestamp: DateTime.now().millisecondsSinceEpoch,
          subagentId: tag.id,
          subagentName: tag.name,
          subagentParentId: tag.parentId,
          subagentLevel: tag.level,
        ),
      );
    }
    final List<CoreMessageRef> history = store
        .messages(tag.id, session.sessionId)
        .map(_toRef)
        .toList(growable: false);
    final _TurnOutcome outcome = await _runTurn(
      sub,
      session,
      request.task,
      subagent: tag,
      transcriptAgentId: owner.id,
      history: history,
      freshContext: true,
    );
    return SubagentTurnResult(
      report: outcome.report,
      error: outcome.error,
      cancelled: outcome.cancelled,
      userStopped: outcome.userStopped,
    );
  }

  /// **用户（界面）直接给某个临时员工发消息**（用户 2026-10-04 要求）。
  ///
  /// 与工具那条路的区别：
  /// - 不新建、不校验层级：只认"这个会话里真有它"；
  /// - 落库是 `role='user'` 的普通消息 + **它的标记**（它自己的历史按标记取，见
  ///   store 不变量；发起者的模型上下文照旧看不到它）；
  /// - **插话语义与主 agent 一致**：它正在跑就先把那一轮打断，这条消息接着跑；
  /// - 跑完照旧把报告注入**发起者会话**（与后台临时员工同一段话术）——发起者对
  ///   "我的员工又干了一轮"因此是知情的。
  Future<void> sendToSubagent(Map<String, dynamic> frame) async {
    final String subagentId = (frame['agent_id'] as String? ?? '').trim();
    final String content = (frame['content'] as String? ?? '').trim();
    final String sessionId = (frame['session_id'] as String? ?? '').trim();
    final CoreSubagent? record = subagents?.handle(subagentId);
    if (record == null) {
      _sendError('临时员工不存在或已被清理：$subagentId（请重新召一个）');
      return;
    }
    // 它只活在它被召来的那个会话里（跨会话复用是硬错误，见 store 不变量）
    final String targetSession = sessionId.isEmpty
        ? record.sessionId
        : sessionId;
    if (targetSession != record.sessionId) {
      _sendError(
        '临时员工「${record.name}」只活在它被召来的那个会话里'
        '（${record.sessionId}）：请回到那个会话里跟它说话。',
      );
      return;
    }
    if (content.isEmpty) {
      _sendError('消息内容为空：请写一句要它做什么的话。');
      return;
    }
    final SubagentTag tag = SubagentTag(
      id: record.id,
      name: record.name,
      parentId: record.parentId,
      level: record.level,
    );
    await store.ensureMessagesLoaded(record.ownerAgentId, record.sessionId);
    store.appendMessage(
      CoreMessage(
        id: CoreIds.message(),
        agentId: record.ownerAgentId,
        sessionId: record.sessionId,
        role: 'user',
        content: content,
        timestamp: DateTime.now().millisecondsSinceEpoch,
        attachments: _attachments(frame['attachments']),
        subagentId: tag.id,
        subagentName: tag.name,
        subagentParentId: tag.parentId,
        subagentLevel: tag.level,
      ),
    );
    // AC-2 起不再打断它当前那一轮：这条消息排在会话串行链上，等当前轮收尾后执行。
    await _enqueue(
      record.id,
      record.sessionId,
      () => _runUserSubagentTurn(record, tag, content),
    );
  }

  /// 用户那条消息触发的那一轮：等上一轮收尾 → 跑 → 把报告注入发起者会话。
  Future<void> _runUserSubagentTurn(
    CoreSubagent record,
    SubagentTag tag,
    String content,
  ) async {
    // 上一轮可能正在收尾（它被取消了，但工具跑完才收敛；M9 不杀工具）。
    // 给一个有界的等待，而不是当场报"正在跑上一轮"——用户刚说过话，不该被丢掉。
    final String runKey = _runKey(tag.id, record.sessionId);
    final DateTime deadline = DateTime.now().add(const Duration(seconds: 10));
    while (_running.containsKey(runKey) && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    final CoreAgent? owner = store.agent(record.ownerAgentId);
    final CoreSession? session = store.session(
      record.ownerAgentId,
      record.sessionId,
    );
    if (owner == null || session == null) return;
    if (_running.containsKey(runKey)) {
      _sendNotice(
        owner,
        session,
        '没能把你的消息交给临时员工「${record.name}」：它还在收尾上一轮'
        '（正在跑的工具不杀进程，跑完才收敛）。可以稍后再发，或先停止它。',
        subagent: tag,
        transcriptAgentId: record.ownerAgentId,
      );
      return;
    }
    final SubagentTurnResult result = await runSubagent(
      SubagentTurnRequest(
        tag: tag,
        ownerAgentId: record.ownerAgentId,
        sessionId: record.sessionId,
        task: content,
        fromUser: true,
      ),
    );
    // 完成报告注入发起者会话（与后台临时员工同一段话术、同一条 wake 链路）。
    //
    // **人为中止不注入**（用户 2026-10-04）：用户按了停止，或他自己插话把这一轮打断了
    // ——原因由用户自己向发起者说，发起者不该收到一条"我的员工结束了一轮"的噪声；
    // 用户很可能马上又发一条让它接着干，那时**自然结束**的报告才该回去。
    // 反过来，**出错导致的中止必须说**（发起者否则以为活还在干）。
    if (result.userStopped && result.error.isEmpty) {
      // 不注入 = 不 wake。这里**只留一条日志**（不是消息）：发起者的上下文因此
      // 干干净净，用户想说什么由他自己说。
      hub.broadcast(<String, dynamic>{
        'type': WsOutboundType.agentStatus,
        'data': <String, dynamic>{
          'agent_id': record.ownerAgentId,
          'status': 'idle',
          ...tag.frameFields,
        },
      });
      return;
    }
    // 唤醒**发起者**（`parentId`；直属时等于会话主人），不是会话主人本身：
    // 嵌套派发时报告必须回到召它的那只员工，否则上级永远不知道下级干完了。
    final String initiator = record.parentId.trim().isNotEmpty
        ? record.parentId.trim()
        : record.ownerAgentId;
    await wake(
      agentId: initiator,
      sessionId: record.sessionId,
      notice: SubagentService.noticeText(record, result),
      subagent: tag,
    );
  }

  /// 发布一条工具调用事件（`agent.tool_call`；字段口径见 [AgentEvents.toolCall]）。
  ///
  /// - `team_id` 取 agent 的**有效团队归属**（与 `TeamService.teamIdOf` / 站点 keying /
  ///   `StationScopeContext` 同口径）：顶层 agent（`team_id` 为空）**自成一队**，
  ///   取它自己的 id。只读 `agent.teamId` 会让顶层 agent 的事件永远带空 team，而
  ///   插件**要订阅站点就必须声明 `scope.team_id`**（站点隔离要求四元组）——两条
  ///   要求会互相打架：声明了 team 的插件反而收不到自己 agent 的事件（计数静默归零）。
  ///   执行站早已踩过同一个坑并改成同口径（见 `execute_mounts.dart` 的 agentTeamOf）。
  /// - `round` 取卡片里记的本任务轮次（start / end 同值），插件因此能把一对事件配上；
  /// - 未接线（[AgentEventPublisher.sink] 为空）时是**纯 no-op**，不影响既有行为。
  void _publishToolCall(
    CoreAgent agent,
    CoreSession session,
    _PendingMessage message,
    String phase, {
    String tool = '',
    String? teamAgentId,
  }) {
    // 团队归属取**会话主人**（临时员工与发起者同一个队）：临时员工不是独立团队，
    // 否则订阅了该 team 的插件收不到它（以及它的临时员工）发出来的工具事件。
    final CoreAgent teamAgent = store.agent(teamAgentId ?? agent.id) ?? agent;
    final String teamId = teamAgent.teamId.trim();
    agentEvents.toolCall(
      agentId: agent.id,
      sessionId: session.sessionId,
      teamId: teamId.isEmpty ? teamAgent.id : teamId,
      tool: tool.isEmpty ? (message.toolName ?? '') : tool,
      callId: message.toolCallId,
      round: message.round,
      phase: phase,
    );
  }

  /// 本轮**最终结论**的对外广播（阶段 6 的三个广播点位：turn.done / turn.cancelled /
  /// turn.error）。
  ///
  /// 三条**互斥**，按 error > cancelled > done 取第一条：取消与错误同时发生时先报
  /// 错误——取消是用户意图，错误才是这一轮的实际结论（把 cancelled 报成最终结论会
  /// 让插件把一次真故障计成一次“用户主动停了”）。
  ///
  /// 只报**度量与结论**，不报正文与工具结果：正文的正经读处是会话存储与 REST。
  /// `team_id` 与 [_publishToolCall] 同一个口径（顶层 agent 自成一队），否则订了 team
  /// 的插件收不到自己 agent 的轮次事件（同一个坑已经踩过一次）。
  /// 未接线（[agentEvents].sink 为空）时是**纯 no-op**，行为与本改动之前一致。
  void _publishTurnOutcome({
    required CoreAgent agent,
    required CoreSession session,
    required String teamAgentId,
    required String? errorMessage,
    required bool cancelled,
    required int contentChars,
    required int elapsedMs,
    required int toolRounds,
    required String finishReason,
    String subagentId = '',
  }) {
    final CoreAgent teamAgent = store.agent(teamAgentId) ?? agent;
    final String teamId = teamAgent.teamId.trim();
    final String effectiveTeam = teamId.isEmpty ? teamAgent.id : teamId;
    final String agentId = subagentId.isEmpty ? agent.id : subagentId;
    final String sessionId = session.sessionId;
    final String? failure = errorMessage;
    if (failure != null) {
      agentEvents.turnError(
        agentId: agentId,
        sessionId: sessionId,
        teamId: effectiveTeam,
        message: failure,
        failedAfterTools: toolRounds > 0,
        contentChars: contentChars,
        elapsedMs: elapsedMs,
        toolRounds: toolRounds,
      );
      return;
    }
    if (cancelled) {
      agentEvents.turnCancelled(
        agentId: agentId,
        sessionId: sessionId,
        teamId: effectiveTeam,
        // AC-2 起只有显式停止会取消本轮（新消息不再打断在途轮次）。
        source: AgentEvents.sourceUserStop,
        contentChars: contentChars,
        elapsedMs: elapsedMs,
        toolRounds: toolRounds,
        subagentId: subagentId,
      );
      return;
    }
    agentEvents.turnDone(
      agentId: agentId,
      sessionId: sessionId,
      teamId: effectiveTeam,
      contentChars: contentChars,
      elapsedMs: elapsedMs,
      toolRounds: toolRounds,
      finishReason: finishReason,
    );
  }

  /// 默认是否做节奏控制。
  ///
  /// [ScriptedAgent.chunkDelay] 是 `CoreServer.start(streamChunkDelay:)` 这个
  /// 测试旋钮的落点：为 [Duration.zero] 表示"不模拟时间"，一轮事件会在同一批
  /// 微任务里全部产出。此时再按 token/帧率节流，等于用真实计时器伪造一条时间轴
  /// ——Windows 的计时器粒度约 15.6ms（6 次 1ms 的延迟实测要 88~96ms，配置
  /// 1000 token/s 实际只有 ~64 token/s），攒帧断言必然随负载抖动。
  /// 因此**零延迟 = 关掉节奏控制**；真实引擎（[LlmAgentEngine]）永远按速率节流。
  bool get _pacingByDefault {
    final AgentEngine current = engine;
    return current is! ScriptedAgent || current.chunkDelay > Duration.zero;
  }

  /// 推一条完整的 agent 文本消息（`message` 帧）并落库。
  ///
  /// 现状 server 的 `_send_text_as_agent` 走的就是这条路径：错误提示、停止提示
  /// 等"系统发言"必须出现在会话里，用户才看得到。
  ///
  /// [kind] 两选一（都是"落库 + 前端可见"）：`text`（默认：模型自己说的话，引擎按
  /// assistant 发回去）、`notice`（**hook 唤醒提示**：引擎按 **user** 发，它是"新输入"，
  /// 原因见 [wake] 的注释与 recon 实测）。
  ///
  /// [llmHidden] = **不插进模型提示词**（系统发言 / 过程提示用）：消息照常落库、照常
  /// 下发，但引擎重建请求时整条跳过。
  /// 返回落库的那条消息：走消息机的调用方（[wake]）必须把它交给
  /// [ConversationService._submitInbound] 的 `message:`，否则 direct 的"在途
  /// 插入点"不成立（条件里有 `message != null`），通知会退化成排队起新一轮。
  CoreMessage _sendNotice(
    CoreAgent agent,
    CoreSession session,
    String content, {
    String kind = 'text',
    bool llmHidden = false,
    SubagentTag? subagent,
    String? transcriptAgentId,
  }) {
    final String id = CoreIds.message();
    final String ownerId = transcriptAgentId ?? agent.id;
    hub.broadcast(<String, dynamic>{
      'type': WsOutboundType.message,
      'id': id,
      'role': 'agent',
      'content': content,
      'kind': kind,
      if (llmHidden) 'llm_hidden': true,
      'agent_id': ownerId,
      'session_id': session.sessionId,
      if (subagent != null) ...subagent.frameFields,
    });
    final CoreMessage message = CoreMessage(
      id: id,
      agentId: ownerId,
      sessionId: session.sessionId,
      role: 'agent',
      content: content,
      contentForModel: _noticeModelContent(
        kind,
        content,
        llmHidden: llmHidden,
        subagent: subagent,
      ),
      kind: kind,
      timestamp: DateTime.now().millisecondsSinceEpoch,
      llmHidden: llmHidden,
      subagentId: subagent?.id ?? '',
      subagentName: subagent?.name ?? '',
      subagentParentId: subagent?.parentId ?? '',
      subagentLevel: subagent?.level ?? 0,
    );
    store.appendMessage(message);
    return message;
  }

  /// 系统 / 子级发言**送模型那一份**正文：非用户来源套 NOTICE 信封（空串 = 不套）。
  ///
  /// 三类"经 user 通道转达但不是用户说的"内容，措辞各有对应标签：
  /// - [MessageKinds.subagentReport]：临时员工的后台完成报告 ⇒ `<SubagentReport>`；
  /// - [MessageKinds.notice]：`terminal` hook 的后台任务结果、热重启/失败提示 ⇒
  ///   `<SystemNotice>`（这是 hook 结果进上下文的**唯一**入口，见
  ///   `tool/terminal_hook_manager.dart` → `wake()`）；
  /// - 其余（`subagent_task` / `text`）**不套**：`subagent_task` 是发起者交给它的
  ///   任务（或用户直接对它说的话），那就是它该照着做的指令——套上信封会让它把
  ///   自己的活当成"仅供参考"；`text` 是模型自己说的，本来不走 user 通道。
  ///
  /// [llmHidden] 的一律返回空串：它们压根不进请求（错误提示、重试进度、停止提示）。
  String _noticeModelContent(
    String kind,
    String content, {
    required bool llmHidden,
    SubagentTag? subagent,
  }) {
    if (llmHidden) return '';
    switch (kind) {
      case MessageKinds.subagentReport:
        return NoticeEnvelope.subagentReport(
          name: subagent?.name ?? '',
          content: content,
        );
      case MessageKinds.notice:
        return NoticeEnvelope.systemNotice(content: content);
    }
    return '';
  }

  /// 存储消息 → 引擎视图。
  static CoreMessageRef _toRef(CoreMessage message) => CoreMessageRef(
    role: message.role,
    content: message.content,
    contentForModel: message.contentForModel,
    kind: message.kind,
    llmHidden: message.llmHidden,
    toolName: message.toolName,
    toolArguments: message.toolArguments,
    toolResult: message.toolResult,
    toolCallId: message.toolCallId,
    toolArgumentsRaw: message.toolArgumentsRaw,
    toolResultForModel: message.toolResultForModel,
    toolResultImages: message.toolResultImages,
    toolResultMedia: message.toolResultMedia,
    reasoningItems: message.reasoningItems,
    timestamp: message.timestamp,
    attachments: message.attachments,
    sourceMessageId: message.sourceMessageId,
    messageType: message.messageType,
    messageSubtype: message.messageSubtype,
    injectMode: message.injectMode,
    sourceTeamId: message.sourceTeamId,
    sourceAgentId: message.sourceAgentId,
    sourceSessionId: message.sourceSessionId,
  );

  /// 落库一条入站消息（C12 加法键：来源 / 类型 / 子类型 / 注入模式 / 幂等键）。
  ///
  /// [teammateName] = 发送者的显示名（`deliver` 知道它；`acceptMessage` 不知道，
  /// 那就按来源 id 去存储里查）。它只影响**送模型那一份**的信封措辞。
  CoreMessage _appendInbound(
    CoreAgent agent,
    CoreSession session,
    MessageEnvelope envelope, {
    String teammateName = '',
  }) {
    final CoreMessage message = CoreMessage(
      id: CoreIds.message(),
      agentId: agent.id,
      sessionId: session.sessionId,
      // C4：`system_message` 存 system 角色（与钉住的系统提示词分开）；
      // 其余入站消息是 user（引擎按"有人对它说话"翻译）。
      role: envelope.llmRole,
      content: envelope.content,
      contentForModel: _modelContentOf(envelope, teammateName),
      timestamp: DateTime.now().millisecondsSinceEpoch,
      attachments: _attachments(envelope.attachments),
      sourceMessageId: envelope.messageId,
      messageType: envelope.type.wire,
      messageSubtype: envelope.subtype.wire,
      injectMode: envelope.injectMode.wire,
      sourceTeamId: envelope.source.teamId,
      sourceAgentId: envelope.source.agentId,
      sourceSessionId: envelope.source.sessionId,
    );
    store.appendMessage(message);
    return message;
  }

  /// 入站消息**送模型那一份**正文：非用户来源套 NOTICE 信封（空串 = 与落库正文相同）。
  ///
  /// 判据是**来源**，不是内容：
  /// - `role != user`（`system_message`）：System 通道本身就是"这不是用户在说话"的
  ///   结构信号，再套一层 XML 只是噪音（用户 2026-11-29 复审：续跑说明 tip 这类
  ///   系统提示**不该**再包一层，见 round 2 回退）；
  /// - 来源是用户本人：**绝不加**（用户的命令不能被降级成"仅供参考"）；
  /// - 真实 agent / 已知显示名：`<TeammateMessage>`（团队成员转达）；
  /// - 其余（system / plugin_* / 未知 id）：`<SystemNotice>`。
  String _modelContentOf(MessageEnvelope envelope, String teammateName) {
    if (envelope.llmRole != 'user') return '';
    final MessageSource source = envelope.source;
    if (source.isUser) return '';
    final String name = teammateName.trim().isNotEmpty
        ? teammateName.trim()
        : _agentNameOf(source.agentId);
    if (name.isEmpty) {
      return NoticeEnvelope.systemNotice(content: envelope.content);
    }
    return NoticeEnvelope.teammate(
      name: name,
      content: _stripSenderPrefix(envelope.content, name),
    );
  }

  /// 剥掉正文开头**与信封名字重复**的旧前缀 `[来自 X] `（只剥这一个，别处不动）。
  ///
  /// 前缀是给**界面**看的归属（[deliver] 拼上去的，消息模型没有 sender 字段）；
  /// 送模型那份改用 `<teammate-name>X</teammate-name>` 说明是谁说的 ⇒ 正文里再带
  /// 一遍只是噪音（用户 2026-11-29：看到 `<content>[来自 RadiPPT] …` 就是这个重复）。
  /// 落库正文**不剥**：界面与历史接口照旧能看到是谁发的。
  static String _stripSenderPrefix(String content, String name) {
    final String prefix = '[来自 $name]';
    if (!content.startsWith(prefix)) return content;
    final String rest = content.substring(prefix.length);
    return rest.startsWith(' ') ? rest.substring(1) : rest;
  }

  /// 真实 agent 的显示名；特殊来源（`user` / `system` / `plugin_*`）与已删除成员 → 空串。
  String _agentNameOf(String agentId) {
    final String id = agentId.trim();
    if (id.isEmpty || MessageSources.isSpecialAgentId(id)) return '';
    return (store.agent(id)?.name ?? '').trim();
  }

  /// 把非用户来源的入站消息推给界面（用户消息由前端自己回显，旧行为不变）。
  void _broadcastInbound(
    CoreAgent agent,
    CoreSession session,
    MessageEnvelope envelope,
    CoreMessage message,
  ) {
    if (envelope.source.isUser) return;
    hub.broadcast(<String, dynamic>{
      'type': WsOutboundType.message,
      'id': message.id,
      'role': envelope.llmRole,
      'content': envelope.content,
      'agent_id': agent.id,
      'session_id': session.sessionId,
      'message_id': envelope.messageId,
      'message_type': envelope.type.wire,
      'message_subtype': envelope.subtype.wire,
      'inject_mode': envelope.injectMode.wire,
      'source': envelope.source.toJson(),
    });
  }

  /// 历史里是否已经有这条入站消息（C12 的 `source_message_id` 去重）。
  bool _hasSourceMessage(
    String agentId,
    String sessionId,
    String sourceMessageId,
  ) {
    for (final CoreMessage message in store.sessionMessages(
      agentId,
      sessionId,
    )) {
      if (message.sourceMessageId == sourceMessageId) return true;
    }
    return false;
  }

  /// 消息机的分派：台账 → 在途 direct 注入 / tip 直接完成 / task 进队列并触发排空。
  ///
  /// **在途 `direct`（tip 与 task 同一条路）**：进 [_pendingInputs]，由在途 loop 在
  /// 下一跳请求前取走并注入（取走时再标 done）。语义边界（用户 2026-11-28 定稿）：
  /// 消息**不打断**任何在途的 LLM 调用与工具调用——它只在"一次 LLM API 调用及其
  /// 产生的工具调用全部跑完"的那个空窗期插进去（引擎的 `pullInputs` 就长在那）。
  ///
  /// 因此这里**不再**给 direct task 置 `terminateAfterBatch`：以前那样会结束本轮、
  /// 再开一轮，用户看到的就是"消息要等整轮结束才被读"。
  ///
  /// 其余口径不变：
  /// - 没有在途 loop 时的 `tip` 只补上下文（立即收尾台账，不唤醒生成）；
  /// - `queue tip` 仍等本轮 loop 结束，但排空时**不产生 LLM 调用**（只收尾台账）；
  /// - 没有在途 loop 的 task 照旧入队并开新 loop。
  Future<void> _submitInbound(
    MessageEnvelope envelope,
    CoreSession session,
    Future<void> Function(List<String> promoteMessageIds) run, {
    CoreMessage? message,
    void Function()? onEnqueued,
  }) async {
    final String agentId = envelope.targetAgentId;
    final String sessionId = session.sessionId;
    final String key = _runKey(agentId, sessionId);
    final MessageInbox? inbox = agentInstances
        ?.instanceOf(agentId)
        .inbox(sessionId);
    if (inbox != null) {
      try {
        // 回执前落盘（recon §3.5）：appendPending 返回时该行已经 flush。
        await inbox.appendPending(envelope.toJson());
      } catch (error) {
        // 台账写失败不阻断业务（fail-open）：消息已在历史里，重放靠它兜底。
        log?.call('收件箱台账写入失败（消息照常处理）：$error');
      }
    }
    final _RunToken? active = _running[key];
    if (active != null &&
        envelope.injectMode == InjectMode.direct &&
        message != null) {
      // 在途 loop 的下一跳之前注入；此刻**不**标 done（真正注入后再标）。
      _pendingInputs
          .putIfAbsent(key, () => <_PendingInput>[])
          .add(
            _PendingInput(
              messageId: envelope.messageId,
              ref: _toRef(message),
            ),
          );
      onEnqueued?.call();
      return;
    }
    if (envelope.isTip) {
      // 走到这里只剩两种：没有在途 loop（只补上下文 ⇒ 立即收尾台账），
      // 或 `queue tip`（等本轮结束再收尾）。
      if (active == null) {
        await _markInboxDone(inbox, envelope.messageId);
        onEnqueued?.call();
        return;
      }
    }
    final _MessageJob job = _MessageJob(
      envelope: envelope,
      sessionId: sessionId,
      sequence: ++_jobSequence,
      epoch: _epoch[key] ?? 0,
      // tip 不需要生成：排空时只是一次台账收尾（不产生 LLM 调用）。
      run: envelope.isTip ? (List<String> _) async {} : run,
    );
    (envelope.injectMode == InjectMode.direct ? _directJobs : _queueJobs)
        .putIfAbsent(key, () => <_MessageJob>[])
        .add(job);
    // 入队已完成（台账 + 逻辑队列）；站点命令据此立刻回执，不必等生成。
    onEnqueued?.call();
    await _ensurePump(agentId, sessionId);
  }

  /// 插入点取件（AC-3）：把该会话攒着的待注入消息一次性交给引擎。
  ///
  /// 同步取出（引擎的 `pullInputs` 是同步回调）、异步收尾台账；顺序即到达顺序。
  AgentInputBatch _drainPendingInputs(
    String key,
    String agentId,
    String sessionId,
  ) {
    final List<_PendingInput>? pending = _pendingInputs.remove(key);
    if (pending == null || pending.isEmpty) return const AgentInputBatch();
    final MessageInbox? inbox = agentInstances
        ?.existing(agentId)
        ?.inbox(sessionId);
    for (final _PendingInput item in pending) {
      // 临时员工轮没有收件箱（`messageId` 为空）：没有台账要收尾。
      if (item.messageId.isEmpty) continue;
      unawaited(_markInboxDone(inbox, item.messageId));
    }
    // **投递成功回执**（2026-11-29 定稿）：这些消息真正被放进"这一次请求的上下文"
    // 了，界面据此把等待槽里那条从"已受理"改成"已投进上下文"（或直接清掉）。
    // 只在真有 message_id 时播（临时员工的通知没有台账 id）。
    final List<String> inserted = <String>[
      for (final _PendingInput item in pending)
        if (item.messageId.isNotEmpty) item.messageId,
    ];
    _broadcastInserted(agentId, sessionId, inserted);
    return AgentInputBatch(
      history: <CoreMessageRef>[
        for (final _PendingInput item in pending) item.ref,
      ],
    );
  }

  /// loop 收尾时把**没被取走**的待注入消息并进下一轮。
  ///
  /// 旧实现直接标 `done`，注释写的是"它们已在历史里，下一次生成会读到"——这句话
  /// 只对"位置"成立，对"是不是本轮输入"不成立：那些正文早在本轮之前就落在历史中段，
  /// 下一轮读到的末尾仍是 agent 自己的输出，于是又是一次无输入生成
  /// （known-issues #65 的同型病，2026-11-29 定稿改口径）。
  ///
  /// 新口径：**不标终态**，把它们记进 [_carryPromote]，下一轮构建上下文时作为
  /// `promoteMessageIds` 提到末尾——真正投进去之后才收台账（见 [_runTurn] 尾部）。
  void _settlePendingInputs(String key, String agentId, String sessionId) {
    final List<_PendingInput>? pending = _pendingInputs.remove(key);
    if (pending == null || pending.isEmpty) return;
    final List<String> carried = _carryPromote.putIfAbsent(
      key,
      () => <String>[],
    );
    for (final _PendingInput item in pending) {
      // 临时员工轮没有收件箱（`messageId` 为空）：没有台账要收尾。
      if (item.messageId.isEmpty) continue;
      if (!carried.contains(item.messageId)) carried.add(item.messageId);
    }
    if (carried.isEmpty) {
      _carryPromote.remove(key);
      return;
    }
    log?.call(
      '本轮收尾时仍有 ${carried.length} 条待注入消息：并入下一轮一次性投递'
      '（$agentId|$sessionId）',
    );
  }

  /// 保证该会话有一个排空循环在跑；已有时复用（返回同一个 Future）。
  Future<void> _ensurePump(String agentId, String sessionId) {
    final String key = _runKey(agentId, sessionId);
    final Future<void>? existing = _pumping[key];
    if (existing != null) return existing;
    late final Future<void> pump;
    pump = _enqueue(agentId, sessionId, () async {
      try {
        await _drainMessages(agentId, sessionId);
      } finally {
        // 队列空判定与清标记之间没有 await：不会漏掉刚入队的消息。
        if (identical(_pumping[key], pump)) _pumping.remove(key);
      }
    }, respectEpoch: false);
    _pumping[key] = pump;
    return pump;
  }

  /// 排空一个会话的消息队列：`direct` 优先、同类按到达顺序，**同批一次性执行**。
  ///
  /// **一次性投递**（2026-11-29 用户定稿）：取到第一条 task 后，把该会话 `direct`
  /// 队列里**此刻全部**可执行 task 并进这一轮，并把它们的消息 id 作为
  /// `promoteMessageIds` 交给引擎——引擎会把这些正文从历史**原位置摘出来、末尾统一发**。
  ///
  /// 为什么必须合并成一轮：一条 task 一轮的话，第 2 条起的历史末尾已经是 agent 自己
  /// 的输出（多半就是上一轮的「待命中」），那一轮**没有任何末尾输入**，模型只能再吐
  /// 一句填充 —— 2026-11-29 RadiPPT 8 连发即此（known-issues #65）。
  Future<void> _drainMessages(String agentId, String sessionId) async {
    final String key = _runKey(agentId, sessionId);
    final MessageInbox? inbox = agentInstances
        ?.existing(agentId)
        ?.inbox(sessionId);
    while (true) {
      final _MessageJob? head = _takeNext(key);
      if (head == null) break;
      // 同一批：本条 + direct 队列里剩下的全部（tip 不参与，它们不产生生成）
      final List<_MessageJob> batch = <_MessageJob>[
        head,
        ..._takeRestOfDirect(key),
      ];
      // `stop` 作废的代次逐条勾销，其余的合成一轮跑
      final List<_MessageJob> runnable = <_MessageJob>[];
      for (final _MessageJob item in batch) {
        if (!item.envelope.isTip && (_epoch[key] ?? 0) != item.epoch) {
          droppedQueuedCount++;
          await _markInboxCancelled(inbox, item.envelope.messageId, 'stop');
          continue;
        }
        runnable.add(item);
      }
      if (runnable.isEmpty) continue;
      final _MessageJob job = runnable.first;
      final bool isTip = job.envelope.isTip;
      // 本批要"提到末尾"的消息（顺序 = 到达顺序 = runnable 顺序）
      final List<String> promote = <String>[
        for (final _MessageJob item in runnable)
          if (!item.envelope.isTip) item.envelope.messageId,
      ];
      // idle → working（状态机；同一 agent 已在跑时是幂等 no-op）。
      // tip 不产生生成，**不动状态**（C2：tip 任意状态都不改变状态）。
      if (!isTip) {
        _markAgentState(agentId, sessionId, AgentActivityState.working);
      }
      if (inbox != null) {
        for (final _MessageJob item in runnable) {
          try {
            await inbox.markInflight(item.envelope.messageId);
          } catch (error) {
            log?.call('收件箱台账（inflight）写入失败：$error');
          }
        }
      }
      // 热重启转储要能说出"在跑的是哪条台账消息"（见 suspendSnapshot）。
      _runningMessageIds[key] = job.envelope.messageId;
      bool failed = false;
      try {
        await job.run(promote);
      } catch (error) {
        failed = true;
        for (final _MessageJob item in runnable) {
          await _markInboxFailed(inbox, item.envelope.messageId, '$error');
        }
        _sendError('会话任务异常：$error');
      } finally {
        _runningMessageIds.remove(key);
      }
      if (!failed) {
        for (final _MessageJob item in runnable) {
          await _settleJobInbox(key, inbox, item);
        }
      }
    }
    // 排空后**本会话**无在途轮次 → idle（兄弟会话/临时员工还在跑不影响本会话收尾）。
    if (!isSessionRunning(agentId, sessionId)) {
      _markAgentState(agentId, sessionId, AgentActivityState.idle);
    }
  }

  /// 一轮结束后给本批里的一条 task 收台账终态。
  ///
  /// 顺序不能换：挂起（续跑会接）> 旧世定性中断 > 代次作废 > 正常完成。
  Future<void> _settleJobInbox(
    String key,
    MessageInbox? inbox,
    _MessageJob job,
  ) async {
    final String messageId = job.envelope.messageId;
    if (_suspendedMessageIds.contains(messageId)) {
      // **挂起（热重启）**：这一轮还会被新世接续 ⇒ 台账保持 `inflight`，
      // 不写任何终态。写 `done` 会让新世以为已完成；写 `cancelled` 会让
      // 续跑永远轮不到（2026-11-29 现场：`hot_restart_interrupted`）。
      return;
    }
    if (_interruptedMessageIds.contains(messageId)) {
      // 旧世已经把它定性成中断了（shutdown 先写 failed）：这一轮即便正常
      // 返回也不能写 done——否则"完整回答 + 被中断"会同时出现。
      await _markInboxCancelled(inbox, messageId, 'hot_restart_interrupted');
      return;
    }
    if ((_epoch[key] ?? 0) != job.epoch) {
      await _markInboxCancelled(inbox, messageId, 'stop');
      return;
    }
    await _markInboxDone(inbox, messageId);
  }

  /// 取下**同一批**剩下的 direct task（tip 留在队列里：它不产生生成）。
  List<_MessageJob> _takeRestOfDirect(String key) {
    final List<_MessageJob>? queue = _directJobs[key];
    if (queue == null || queue.isEmpty) return const <_MessageJob>[];
    queue.sort(_compareJobs);
    final List<_MessageJob> taken = <_MessageJob>[];
    final List<_MessageJob> tips = <_MessageJob>[];
    for (final _MessageJob job in queue) {
      if (job.envelope.isTip) {
        tips.add(job);
        continue;
      }
      taken.add(job);
    }
    if (taken.isEmpty) return const <_MessageJob>[];
    if (tips.isEmpty) {
      _directJobs.remove(key);
    } else {
      _directJobs[key] = tips;
    }
    return taken;
  }

  /// 取下一条可执行 task：`direct` 队列优先，同类按 `created_at`（缺省按入队序）。
  _MessageJob? _takeNext(String key) {
    for (final List<_MessageJob>? queue in <List<_MessageJob>?>[
      _directJobs[key],
      _queueJobs[key],
    ]) {
      if (queue == null || queue.isEmpty) continue;
      queue.sort(_compareJobs);
      final _MessageJob job = queue.removeAt(0);
      if (queue.isEmpty) {
        if (identical(_directJobs[key], queue)) _directJobs.remove(key);
        if (identical(_queueJobs[key], queue)) _queueJobs.remove(key);
      }
      return job;
    }
    return null;
  }

  /// 稳定排序：双方都有 `created_at` 时按它（再按 message_id 打破平局），
  /// 否则按本机入队序——本机补生成的 id 没有可比的时间。
  static int _compareJobs(_MessageJob a, _MessageJob b) {
    final int at = a.envelope.createdAt;
    final int bt = b.envelope.createdAt;
    if (at > 0 && bt > 0) {
      final int byTime = at.compareTo(bt);
      if (byTime != 0) return byTime;
      return a.envelope.messageId.compareTo(b.envelope.messageId);
    }
    return a.sequence.compareTo(b.sequence);
  }

  /// `stop` 作废尚未开始的 task（C8）：从两条队列摘掉并在台账标 `cancelled`。
  ///
  /// [sessionId] 为空 = agent 级（该 agent 的所有会话，按运行键前缀匹配）；
  /// 非空 = 会话级（只处理本会话键 + 本会话内临时员工的键）。
  void _cancelQueuedMessages(
    String agentId, {
    String sessionId = '',
    Set<String> subagentIds = const <String>{},
  }) {
    final String prefix = '$agentId|';
    final Set<String>? sessionKeys = sessionId.isEmpty
        ? null
        : <String>{
            _runKey(agentId, sessionId),
            for (final String id in subagentIds) _runKey(id, sessionId),
          };
    for (final Map<String, List<_MessageJob>> queues
        in <Map<String, List<_MessageJob>>>[_directJobs, _queueJobs]) {
      for (final String key in queues.keys.toList(growable: false)) {
        if (sessionKeys == null) {
          if (!key.startsWith(prefix)) continue;
        } else if (!sessionKeys.contains(key)) {
          continue;
        }
        // 台账归属按运行键里的 agent id 取（临时员工的队列归它自己）。
        final String runAgentId = key.substring(0, key.indexOf('|'));
        final List<_MessageJob> jobs = queues.remove(key) ?? <_MessageJob>[];
        final List<_MessageJob> tips = <_MessageJob>[];
        for (final _MessageJob job in jobs) {
          // C8：stop 作废"可运行 task"；tip 只是上下文补充，必须保留。
          if (job.envelope.isTip) {
            tips.add(job);
            continue;
          }
          droppedQueuedCount++;
          final MessageInbox? inbox = agentInstances
              ?.existing(runAgentId)
              ?.inbox(job.sessionId);
          unawaited(
            inbox?.markCancelled(job.envelope.messageId, reason: 'stop') ??
                Future<void>.value(),
          );
        }
        if (tips.isNotEmpty) queues[key] = tips;
      }
    }
  }

  Future<void> _markInboxDone(MessageInbox? inbox, String messageId) async {
    if (inbox == null) return;
    try {
      await inbox.markDone(messageId);
    } catch (error) {
      log?.call('收件箱台账（done）写入失败：$error');
    }
  }

  Future<void> _markInboxFailed(
    MessageInbox? inbox,
    String messageId,
    String error,
  ) async {
    if (inbox == null) return;
    try {
      await inbox.markFailed(messageId, error);
    } catch (error) {
      log?.call('收件箱台账（failed）写入失败：$error');
    }
  }

  Future<void> _markInboxCancelled(
    MessageInbox? inbox,
    String messageId,
    String reason,
  ) async {
    if (inbox == null) return;
    try {
      await inbox.markCancelled(messageId, reason: reason);
    } catch (error) {
      log?.call('收件箱台账（cancelled）写入失败：$error');
    }
  }

  /// 广播一次**空窗期信号**：本批工具已全部跑完、下一跳请求还没发出。
  ///
  /// 为什么需要它：用户要求"生成中发的消息**先储存**，等这一次 API 调用及它产生的
  /// 工具调用跑完再发"（2026-11-28）。界面是客户端，不可能自己算准这个时刻；由引擎
  /// 每次取插入点之前通知一次，界面收到才把等待槽里那条投递出去。
  ///
  /// 形态是 `agent_status` 的**加法键**（`insert_point: true`），不是新帧类型：
  /// 老界面把它当普通状态帧忽略，不需要版本门禁；本帧**不改**任何状态（`status`
  /// 只回显该会话当前真值），因此也不会把"停止中"之类的展示项带跑。
  void _broadcastInsertPoint(String agentId, String sessionId) {
    final AgentInstance? instance = agentInstances?.existing(agentId);
    final AgentActivityState state =
        instance?.stateOfSession(sessionId) ??
        (isSessionRunning(agentId, sessionId)
            ? AgentActivityState.working
            : AgentActivityState.idle);
    hub.broadcast(<String, dynamic>{
      'type': WsOutboundType.agentStatus,
      'data': <String, dynamic>{
        'agent_id': agentId,
        'session_id': sessionId,
        'status': state.wire,
        'insert_point': true,
        'own_running': isSessionRunning(agentId, sessionId),
        'session_running': isSessionRunning(agentId, sessionId),
        'agent_running': isRunning(agentId),
        'subagent_running': hasSubagentRunning(agentId),
        'queue_depth': queueDepth(agentId, sessionId),
      },
    });
  }

  /// **投递成功回执**（2026-11-29 定稿）：这几条消息已经被放进"这一次请求的上下文"。
  ///
  /// 为什么要有它：界面从 2026-11-29 起**立即投递**（不再等空窗期才发），但等待槽
  /// 仍然留着那条消息——用户看到的是"已受理、还没进上下文"。这一帧就是那次状态同步：
  /// 收到之后界面才把等待槽里对应的条目去掉（= 空窗期投递成功）。
  ///
  /// 形态是 `agent_status` 的**加法键**（`inserted_message_ids`），不是新帧类型：
  /// 老界面把它当普通状态帧忽略，不需要版本门禁；本帧**不改**任何状态。
  ///
  /// 两个播点：
  /// - 在途轮次的插入点取件（[_drainPendingInputs]，= 用户的"空窗期投递成功"）；
  /// - 队列侧一次性投递（[_runTurn] 里 `promoteMessageIds` 进入本次请求时）。
  void _broadcastInserted(
    String agentId,
    String sessionId,
    List<String> messageIds,
  ) {
    if (messageIds.isEmpty) return;
    final AgentInstance? instance = agentInstances?.existing(agentId);
    final AgentActivityState state =
        instance?.stateOfSession(sessionId) ??
        (isSessionRunning(agentId, sessionId)
            ? AgentActivityState.working
            : AgentActivityState.idle);
    hub.broadcast(<String, dynamic>{
      'type': WsOutboundType.agentStatus,
      'data': <String, dynamic>{
        'agent_id': agentId,
        'session_id': sessionId,
        'status': state.wire,
        'inserted_message_ids': messageIds,
        'own_running': isSessionRunning(agentId, sessionId),
        'session_running': isSessionRunning(agentId, sessionId),
        'agent_running': isRunning(agentId),
        'subagent_running': hasSubagentRunning(agentId),
        'queue_depth': queueDepth(agentId, sessionId),
      },
    });
  }

  /// 压缩起止（`CompactionService.stateSink` 的落点）。
  ///
  /// 为什么同时做两件事：
  /// 1. 改**实例状态** ⇒ `agent.state.list` / 快照里这条会话是 `compacting`
  ///    （晚订阅者与右栏状态的权威读法）；
  /// 2. 广播一条 **`agent_status`**（不是只有 `agent.state`）——界面的中栏只认
  ///    `agent_status`：顶栏「压缩中」、压缩键禁用、以及"压缩期间发的消息先进
  ///    等待槽"的判据都挂在它上面（用户 2026-11-28）。
  ///
  /// 结束时回到**真实**状态：这一轮还在跑就回 `working`，否则 `idle`。
  void markCompacting(String agentId, String sessionId, bool compacting) {
    if (sessionId.isEmpty) return;
    final AgentActivityState next = compacting
        ? AgentActivityState.compacting
        : (isSessionRunning(agentId, sessionId)
              ? AgentActivityState.working
              : AgentActivityState.idle);
    _markAgentState(agentId, sessionId, next);
    _broadcastSessionStatus(agentId, sessionId, next.wire);
  }

  /// 已请求停止、但还有工具在跑（用户 2026-11-28：「点一次后如还有工具调用则变红
  /// 并改为转圈」）。
  ///
  /// 工具批是**原子**的——停止不打断在途工具调用，所以"停止中"是一个真实存在的
  /// 中间态，必须让界面看得见。本轮收尾/工具结束后的 idle 由 `_drainMessages`
  /// 的收尾路径照常发（实例状态因此不会卡在 `stopping`）。
  void markStopping(String agentId, String sessionId) {
    if (sessionId.isEmpty) return;
    _markAgentState(agentId, sessionId, AgentActivityState.stopping);
    _broadcastSessionStatus(
      agentId,
      sessionId,
      AgentActivityState.stopping.wire,
    );
  }

  /// 广播一条**会话级** `agent_status`（`status` = 该会话自己的状态）。
  ///
  /// 字段与既有 working/idle 帧同口径（`session_running` / `own_running` /
  /// `agent_running` / `subagent_running` / `queue_depth`），老消费者不用改。
  void _broadcastSessionStatus(
    String agentId,
    String sessionId,
    String status,
  ) {
    final bool running = isSessionRunning(agentId, sessionId);
    hub.broadcast(<String, dynamic>{
      'type': WsOutboundType.agentStatus,
      'data': <String, dynamic>{
        'agent_id': agentId,
        'session_id': sessionId,
        'status': status,
        'own_running': running,
        'session_running': running,
        'agent_running': isRunning(agentId),
        'subagent_running': hasSubagentRunning(agentId),
        'queue_depth': queueDepth(agentId, sessionId),
      },
    });
  }

  /// 状态机迁移 + `agent.state` 广播（状态没变则不广播；未接线 = no-op）。
  ///
  /// 两态口径见 C10：`asking` 是 working 的附加标记/事件，不引入第三种状态。
  ///
  /// **per-session**（2026-11-25）：真值迁到 [AgentInstance.markSession] 的会话表，
  /// 广播里的 `state` 是**这条 session_id 对应会话**的状态，另加 `agent_state`
  /// （聚合：任一会话 working ⇒ working）与 `session_running`。既有消费者只读
  /// `data.state` 时行为与改动前一致（单会话时两者恒等）。
  void _markAgentState(
    String agentId,
    String sessionId,
    AgentActivityState state,
  ) {
    final AgentInstance? instance = agentInstances?.instanceOf(agentId);
    if (instance == null) return;
    final AgentActivityState previous = instance.stateOfSession(sessionId);
    final AgentActivityState previousAgent = instance.state;
    instance.markSession(sessionId, state);
    final AgentActivityState sessionState = instance.stateOfSession(sessionId);
    if (sessionState == previous && instance.state == previousAgent) return;
    hub.broadcast(<String, dynamic>{
      'type': WsOutboundType.agentState,
      'data': <String, dynamic>{
        'agent_id': agentId,
        'session_id': sessionId,
        // 这条会话自己的状态（per-session）。
        'state': sessionState.wire,
        // 这个 agent 的聚合状态（任一会话在跑 ⇒ working）。
        'agent_state': instance.state.wire,
        // `status` 是既有帧的字段名：两个都给，老消费者不用改。
        'status': sessionState.wire,
        // 快照字段（与 `agent.state.list` 同口径）：晚到/断线的消费者能对上号。
        'queue_depth': queueDepth(agentId, sessionId),
        'own_running': isSessionRunning(agentId, sessionId),
        'session_running': isSessionRunning(agentId, sessionId),
        'agent_running': isRunning(agentId),
        'subagent_running': hasSubagentRunning(agentId),
        'updated_at': instance.updatedAt,
      },
    });
  }

  /// 按 **agent×会话** 串行执行：同一会话的前一个任务（含失败）结束后才启动下一个，
  /// **不同会话各自一条链、并行启动**。
  Future<void> _enqueue(
    String agentId,
    String sessionId,
    Future<void> Function() task, {
    bool respectEpoch = true,
  }) {
    final String key = _runKey(agentId, sessionId);
    final Future<void> previous = _chains[key] ?? Future<void>.value();
    final Completer<void> gate = Completer<void>();
    _chains[key] = gate.future;
    final int epoch = _epoch[key] ?? 0;
    unawaited(() async {
      try {
        await previous;
      } catch (_) {
        // 前序任务的错误已在内部上报，不阻断队列
      }
      // stop 之后旧代次的排队任务一律丢弃（参考实现清空 broker 队列的等价语义）
      if (respectEpoch && (_epoch[key] ?? 0) != epoch) {
        droppedQueuedCount++;
        if (!gate.isCompleted) gate.complete();
        if (identical(_chains[key], gate.future)) _chains.remove(key);
        return;
      }
      try {
        await task();
      } catch (e) {
        _sendError('会话任务异常：$e');
      }
      if (!gate.isCompleted) gate.complete();
      if (identical(_chains[key], gate.future)) {
        _chains.remove(key);
      }
    }());
    return gate.future;
  }

  /// 本地估算的 token 用量（端点未返回 usage 时的兜底，带 `estimated: true`）。
  ///
  /// 比例取该模型的 token_scale（Q1-①）：进度条、压缩阈值、工具结果门控必须
  /// 同口径，否则会出现"进度条说没超、端点却报超限"。
  Map<String, dynamic> usageOf(
    CoreAgent agent,
    String prompt,
    String completion,
  ) {
    final CoreModelConfig? model = settings.model(agent.modelId);
    final double scale = model?.tokenScale ?? tokens.defaultTokenScale;
    return agentUsageMap(
      promptTokens: estimateTokens(prompt, scale: scale),
      completionTokens: estimateTokens(completion, scale: scale),
      maxTokens: model?.effectiveMaxSeqlen ?? CoreSettings.fallbackMaxSeqlen,
      estimated: true,
    );
  }

  /// 粗略 token 估算（唯一实现在 util/tokens.dart，压缩阈值与进度条共用）。
  static int estimateTokens(
    String text, {
    double scale = tokens.defaultTokenScale,
  }) => tokens.estimateTokens(text, scale: scale);

  /// **拼上下文之前**把提示词依赖的异步快照热起来的钩子（Q9 Spec 的 ⑦ 索引 / ⑧ 已选全文）。
  ///
  /// 为什么放在这里而不是引擎里：`AgentRunContext.systemPrompt` 在进入引擎**之前**就拼好
  /// 了（见 [_contextOf]），引擎再预热已经来不及改这一轮要发的字节。
  ///
  /// 不接线的语义 = 不预热（测试、无 Spec 服务的场景，行为与接线前逐字一致）。
  Future<void> Function(String agentId, String sessionId)? promptStatePrewarm;

  /// 消息落库后的记忆管道触发钩子（AGENT-MEM M4）。
  ///
  /// 语义只有一句："这个会话又有了新消息"。触发方（`AgentRuntime`）负责
  /// fire-and-forget 与失败日志——**绝不能**在这里 await，否则管道会拖慢回答。
  void Function(String agentId, String sessionId)? memoryTickRequest;

  /// 首条用户消息落库后的自动命名触发钩子（TITLE-AUTO T1）。
  ///
  /// 与 [memoryTickRequest] 同范式：只报"某会话刚写入一条消息"，是否命名、
  /// 是否已是首条、标题来源能否覆盖，全部由接线方判断——这里不 await。
  void Function(String agentId, String sessionId)? autoTitleRequest;

  /// 本轮收尾时的自动命名精修钩子（TITLE-AUTO T2）。
  ///
  /// 同样 fire-and-forget：接线方自己判断 `title_source=auto` 才真正调模型。
  void Function(String agentId, String sessionId)? autoTitleRefineRequest;

  /// 构造引擎看到的运行上下文（生成前与工具循环内压缩后共用同一份装配逻辑）。
  AgentRunContext _contextOf(
    CoreAgent agent,
    CoreSession session, {
    String userContent = '',
    String? transcriptAgentId,
    List<CoreMessageRef>? historyOverride,
    bool fresh = false,
    bool Function()? isHardCancelled,
    AgentInputBatch Function()? pullInputs,
    bool Function()? shouldTerminate,
    List<String> promoteMessageIds = const <String>[],
  }) {
    // 压缩会把摘要与水位线写回会话对象；重新取一次避免拿到过期快照。
    // 历史与压缩状态按**归集归属**（`transcriptAgentId`）取：临时员工的消息写进
    // 会话主人的会话里，但它的上下文用的是"它自己那一段"（[historyOverride]）。
    final String ownerId = transcriptAgentId ?? agent.id;
    final CoreSession currentSession =
        store.session(ownerId, session.sessionId) ?? session;
    return AgentRunContext(
      agentId: agent.id,
      sessionId: currentSession.sessionId,
      modelId: agent.modelId,
      // ⑧ 已选 Spec 全文是会话级的，所以键里带 sessionId；取的是**钉住值**
      // （没有时同步建一份并钉住——正常路径已由 _ensureSystemPromptPinned 建好）
      systemPrompt: _systemPromptPinned(agent, currentSession.sessionId),
      userContent: userContent,
      // 临时员工轮不带父会话的压缩摘要/水位（它的历史是自己那一段，见 freshContext）
      contextSummary: fresh ? '' : currentSession.compactedSummary,
      compactedMessageCount: fresh ? 0 : currentSession.compactedMessageCount,
      // 中转站产出的整份上下文（非空时引擎原样使用它，不再拼 system/摘要）
      compactedContext: fresh
          ? const <Map<String, dynamic>>[]
          : currentSession.compactedContext,
      isHardCancelled: isHardCancelled,
      pullInputs: pullInputs,
      shouldTerminate: shouldTerminate,
      // 一次性投递：本批要"提到末尾"的消息（引擎按 sourceMessageId 摘出、末尾统一发）
      promoteMessageIds: promoteMessageIds,
      // 用户消息已在 handleUserMessage 里落库，因此这里取到的历史已含本次输入。
      // `messages()` 刻意排掉临时员工的消息：父 agent 的工具批必须保持原子。
      history:
          historyOverride ??
          store
              .messages(agent.id, currentSession.sessionId)
              .map(_toRef)
              .toList(growable: false),
    );
  }

  /// **按会话钉住的系统提示词**（`agentId|sessionId` → 文本）。
  ///
  /// 为什么钉住：`system` 是消息序列的**第 0 条**，它一变，后面的整条前缀（含全部历史）
  /// 在端点前缀缓存上都对不上 ⇒ 0 命中。而提示词的内容来自多变的外部状态（Spec 索引、
  /// 已选 Spec 全文、工作空间文件、agent 配置），「发一条消息」不该改变它。
  ///
  /// **只有两个重建时机**（用户 2026-10-04 断言）：① 会话**初次对话**（会话里还没钉过，
  /// 即 `session.json` 没有 `system_prompt_pinned`）；② **compact 之后**。
  ///
  /// 反过来说：**来源变了不等于重建**——工作空间提示词文件 / agent 提示词 / 工作空间段 /
  /// Spec 索引 / 已选 Spec 全文在两次重建之间怎么变，都**必须继续复用**
  /// [CoreSession.systemPromptPinned] 里那串旧字节，否则一次重建就把端点整条前缀缓存
  /// （长会话动辄 20 万+ token）作废。要启用新来源：**开新会话，或让它压缩一次**。
  ///
  /// 落库的第二个理由：重启。这份值以前只活在进程内存里，重启必重建 ⇒ 重启后第一个
  /// 请求（往往正是最贵的压缩）付全价，真机现场见 `docs/known-issues.md` #28。
  final Map<String, String> _systemPrompts = <String, String>{};

  /// 诊断日志（可选、可写字段，由核心接线到 `[core:agent]`）：钉住 / 复用 / 兜底各留
  /// 一行，"这次有没有复用旧字节"因此一眼可见。
  void Function(String message)? log;

  /// **系统提示词快照留档器**（可写字段，由 `AgentRuntime` 在构造后接线）。
  ///
  /// null = 不留档（测试 / 最小骨架），行为与接线前完全一致。留档只写
  /// `prompts.jsonl`，不参与请求装配，写失败只记日志。
  PromptSnapshotLog? promptSnapshots;

  /// 本进程内已经补过 `legacy` 快照的会话键（只补一次，避免每次取用都读盘）。
  final Set<String> _snapshotSeeded = <String>{};

  /// 上下文交接的领域实现（只改存储：摘要 + 水位线）。
  late final HandoverService _handover = HandoverService(store: store);

  /// 记一条系统提示词快照（失败只记日志，绝不影响生成）。
  Future<void> _recordPromptSnapshot(
    CoreAgent agent,
    CoreSession session, {
    required String reason,
  }) async {
    final PromptSnapshotLog? logSink = promptSnapshots;
    if (logSink == null) return;
    // 重新取一次：压缩 / handover 刚改过摘要与水位线，传进来的对象可能过期。
    final CoreSession current =
        store.session(agent.id, session.sessionId) ?? session;
    final String prompt = _systemPromptPinned(agent, current.sessionId);
    if (prompt.trim().isEmpty) return;
    try {
      await logSink.record(
        agentId: agent.id,
        sessionId: current.sessionId,
        reason: reason,
        modelId: agent.modelId,
        systemPrompt: prompt,
        summary: current.compactedSummary,
        watermark: current.compactedMessageCount,
        relayContext: current.compactedContext.isNotEmpty,
      );
    } catch (error) {
      log?.call('提示词快照留档失败（$reason，${agent.id}/${current.sessionId}）：$error');
    }
  }

  static String _promptKey(String agentId, String sessionId) =>
      '$agentId|$sessionId';

  /// 自检/测试读数点：本会话当前钉住的系统提示词（null = 还没建过）。
  String? pinnedSystemPrompt(String agentId, String sessionId) =>
      _systemPrompts[_promptKey(agentId, sessionId)];

  /// 丢掉钉住的系统提示词（**内存 + 落库**），下一次拼装重建。
  ///
  /// [sessionId] 为空 = 该 agent 的**所有会话**。
  ///
  /// **调用点只剩两类**（2026-10-04 断言）：① compact 之后（前缀本来就要重写，重建不
  /// 额外亏）；② 测试与排障。用户改 agent 提示词 / 重置工作空间**不再走它**——按断言，
  /// 那两种情况下旧快照要继续复用；要生效请**开新会话**或**压缩一次**。
  void invalidateSystemPrompt(String agentId, [String? sessionId]) {
    final String? id = sessionId;
    if (id == null || id.trim().isEmpty) {
      _systemPrompts.removeWhere(
        (String key, String _) => key.startsWith('$agentId|'),
      );
      for (final CoreSession session in store.sessions(agentId)) {
        store.setPinnedSystemPrompt(agentId, session.sessionId, '');
      }
      return;
    }
    _systemPrompts.remove(_promptKey(agentId, id));
    store.setPinnedSystemPrompt(agentId, id, '');
  }

  /// 取回（必要时**建好并钉住**）本会话的系统提示词。
  ///
  /// 顺序（断言「重建只在初次对话或 compact 后」）：
  /// 1. 内存里有 ⇒ 直接返回；
  /// 2. 先把**所有冷热来源**热完（⑦/⑧ 快照 + 工作空间提示词文件，见 [promptStatePrewarm]）
  ///    —— 少了这一步，首次拼装会拿到"缺段"的提示词并把它永久钉住（真机事故就出在这）；
  /// 3. 会话里钉过 ⇒ **逐字复用**（重启不改字节的那一半）；
  /// 4. 都没钉过（新会话 / 老会话首次）⇒ 现拼一份、落库、记一行日志。
  Future<void> _ensureSystemPromptPinned(
    CoreAgent agent,
    String sessionId, {
    String reason = PromptSnapshotReason.initial,
  }) async {
    final String key = _promptKey(agent.id, sessionId);
    final CoreSession? session = store.session(agent.id, sessionId);
    if (_systemPrompts.containsKey(key)) {
      // 内存里已有：正常路径是“复用”；若调用方明确要求重建原因（compact /
      // handover），仍补一条留档（内容未变时日志层会按 sha256 去重）。
      if (reason != PromptSnapshotReason.initial && session != null) {
        await _recordPromptSnapshot(agent, session, reason: reason);
      } else {
        await _seedLegacySnapshot(agent, session);
      }
      return;
    }
    await promptStatePrewarm?.call(agent.id, sessionId);
    final String stored = _pinnedOf(agent.id, sessionId);
    if (stored.isNotEmpty) {
      _systemPrompts[key] = stored;
      log?.call('系统提示词复用会话里钉住的版本（${stored.length} 字，跨重启不改字节）');
      if (reason != PromptSnapshotReason.initial && session != null) {
        await _recordPromptSnapshot(agent, session, reason: reason);
      } else {
        await _seedLegacySnapshot(agent, session);
      }
      return;
    }
    final String built = systemPromptWithWorkspace(agent, sessionId: sessionId);
    _systemPrompts[key] = built;
    if (built.trim().isEmpty) return;
    store.setPinnedSystemPrompt(agent.id, sessionId, built);
    _snapshotSeeded.add(key);
    log?.call('系统提示词已钉住并落库（${built.length} 字，初次拼装）');
    if (session != null) {
      await _recordPromptSnapshot(agent, session, reason: reason);
    }
  }

  /// 老会话首次被本进程打开时的补档：已有钉住值、但 `prompts.jsonl` 还是空的，
  /// 补一条 `legacy`（只补一次）。这样回溯列表不会从“下一次重建”才开始有记录。
  Future<void> _seedLegacySnapshot(
    CoreAgent agent,
    CoreSession? session,
  ) async {
    final PromptSnapshotLog? sink = promptSnapshots;
    if (sink == null || session == null) return;
    final String key = _promptKey(agent.id, session.sessionId);
    if (!_snapshotSeeded.add(key)) return;
    try {
      final PromptSnapshotHistory history = await PromptSnapshotLog.read(
        sink.paths,
        agent.id,
        session.sessionId,
      );
      if (history.isNotEmpty) return;
      if (_pinnedOf(agent.id, session.sessionId).isEmpty) return;
      await _recordPromptSnapshot(
        agent,
        session,
        reason: PromptSnapshotReason.legacy,
      );
    } catch (error) {
      log?.call('提示词快照补档失败（${agent.id}/${session.sessionId}）：$error');
    }
  }

  /// 同步取（`_contextOf` 是同步的，走这里）。
  ///
  /// 顺序：内存 → **会话里钉住的旧字节**（逐字复用，跨重启不变）→ 兜底现拼。
  ///
  /// 兜底那条**既不写内存也不落库**：它可能在"来源还没热"时被调到（同步路径抢在
  /// [_ensureSystemPromptPinned] 之前），一旦钉住就会把缺段的提示词永久固化。正常路径
  /// 由 [_ensureSystemPromptPinned] 先建好，这里几乎不会走到；真走到了就留一行日志。
  String _systemPromptPinned(CoreAgent agent, String sessionId) {
    final String key = _promptKey(agent.id, sessionId);
    final String? cached = _systemPrompts[key];
    if (cached != null) return cached;
    final String stored = _pinnedOf(agent.id, sessionId);
    if (stored.isNotEmpty) {
      _systemPrompts[key] = stored;
      return stored;
    }
    final String built = systemPromptWithWorkspace(agent, sessionId: sessionId);
    log?.call(
      '系统提示词在预热之前被同步拼装（${built.length} 字，未钉住）：'
      '可能与上一版不同字节 ⇒ 这一跳吃不到端点前缀缓存',
    );
    return built;
  }

  /// 会话里落库的钉住值（'' = 没钉过 / 会话不存在）。
  String _pinnedOf(String agentId, String sessionId) =>
      store.session(agentId, sessionId)?.systemPromptPinned ?? '';

  /// 消费待生效的 handover（轮边界调用）。
  ///
  /// 返回 true = 已重置，调用方必须用新的 `_contextOf` 重建请求。
  /// 不依赖压缩服务 / 总结模型：只用 agent 自己写的交接说明。
  Future<bool> _consumeHandover(CoreAgent agent, CoreSession session) async {
    final CoreSession? current = store.session(agent.id, session.sessionId);
    if (current == null || current.pendingHandover == null) return false;
    final _RunToken? token = _running[_runKey(agent.id, current.sessionId)];
    final HandoverApply result = await _handover.apply(
      agent: agent,
      session: current,
      runStartedAt: token?.startedAt ?? 0,
    );
    if (!result.applied) {
      final String notice;
      if (result.reason == 'tool_not_found') {
        notice = 'handover 已忽略：找不到对应的工具卡。';
      } else if (result.reason == 'nothing_to_do') {
        notice = 'handover 已忽略：没有可裁剪的新历史。';
      } else if (result.reason == 'store_failed') {
        notice = 'handover 生效失败：会话写入失败，将在下一轮重试。';
      } else {
        return false;
      }
      _sendNotice(agent, current, notice, llmHidden: true);
      return false;
    }
    final int total = store.messages(agent.id, current.sessionId).length;
    final int kept = total > result.cut ? total - result.cut : 0;
    _sendNotice(
      agent,
      current,
      '上下文已按 handover 重置：摘要 1 条，保留 $kept 条。',
      llmHidden: true,
    );
    // handover 是“允许重建系统提示词”的第三个时机（前两个：初次对话 / compact）。
    invalidateSystemPrompt(agent.id, current.sessionId);
    await _ensureSystemPromptPinned(
      agent,
      current.sessionId,
      reason: PromptSnapshotReason.handover,
    );
    return true;
  }

  /// 轮边界“整体替换上下文”的接线点（handover）。
  ///
  /// 返回非 null = 已重置，LlmSession 会替换 base 并清空在途轨迹。
  Future<List<LlmMessage>?> _replaceContextFor(
    String agentId,
    String sessionId,
  ) async {
    if (subagents?.isSubagent(agentId) ?? false) return null;
    final CoreAgent? agent = store.agent(agentId);
    if (agent == null) return null;
    final CoreSession? session = store.session(agentId, sessionId);
    if (session == null) return null;
    if (!await _consumeHandover(agent, session)) return null;
    final AgentEngine target = engine;
    if (target is! LlmAgentEngine) return null;
    // 用重建后的存储（新摘要 + 新水位线）翻译线形消息；取不到模型配置时返回
    // null，引擎保持旧上下文（下一次生成会自然读到新水位线）。
    return target.buildMessagesFor(_contextOf(agent, session));
  }

  /// 工具循环内压缩（Q1-③）：压动了就把**新的上下文快照**交给引擎重新装配。
  ///
  /// 返回 null = 没压（没配压缩器 / 没到阈值 / 已经没有可压的历史），引擎保持
  /// 原上下文继续——压不动的情况由端点超限重试那条路兜底报错。
  // ignore: unused_element
  Future<AgentRunContext?> _compactTurnContext(
    String agentId,
    String sessionId, {
    required bool force,
  }) async {
    // 临时员工轮不做压缩 / 交接：水位线是父会话的口径（与 _runTurn 同一断言）。
    if (subagents?.isSubagent(agentId) ?? false) return null;
    final CoreAgent? agent = store.agent(agentId);
    if (agent == null) return null;
    final CoreSession? session = store.session(agentId, sessionId);
    if (session == null) return null;
    // 注意：handover 不走这里——它由 `contextReplacer` 单独处理（要清在途轨迹），
    // 这里只做“保留在途轨迹”的压缩。
    if (compaction == null) return null;
    final bool compacted = await _autoCompact(
      agent,
      session,
      force: force,
      // 工具循环里：用上一跳端点**真实** prompt_tokens 作判据（与进度条同源）；
      // 没有真值（端点不回 usage）时自动退回估算。
      livePromptTokens: _livePromptTokens[_runKey(agentId, sessionId)],
    );
    if (!compacted) return null;
    // 轮内 compact 同样是"允许重建"的时机（前缀本来就要重写）
    invalidateSystemPrompt(agent.id, session.sessionId);
    await _ensureSystemPromptPinned(
      agent,
      session.sessionId,
      reason: PromptSnapshotReason.compact,
    );
    return _contextOf(agent, session);
  }

  /// 记下本 (agent, 会话) 最近一次端点**真实** prompt_tokens（供轮内压缩判据用）。
  ///
  /// 只认 `estimated != true` 的那份——估算（`estimated: true`）不含工具 schema、不是真值，
  /// 拿它当判据等于没统一。同一会话同一取 [max] 意义不大（每跳都是最新读数），直接覆盖。
  void _recordLivePromptTokens(String runKey, Map<String, dynamic> usage) {
    if (usage['estimated'] == true) return;
    final Object? p = usage['prompt_tokens'];
    if (p is! num || p <= 0) return;
    _livePromptTokens[runKey] = p.toInt();
  }

  /// 自动压缩：返回**是否真的压动了**（工具循环要靠它决定是否重新装配上下文）。
  ///
  /// 失败必须**可见**（Q1-③）：以前只写日志，用户看到的是"上下文怎么还是超"，
  /// 却完全不知道压缩压根没跑起来。同一个错误只提示一次，避免每轮刷屏。
  Future<bool> _autoCompact(
    CoreAgent agent,
    CoreSession session, {
    bool force = false,
    int? livePromptTokens,
  }) async {
    final CompactionService? service = compaction;
    if (service == null) return false;
    _warnIfBudgetFallback(agent, session, service);
    try {
      final CompactionResult? result = await service.autoCompact(
        agent,
        session,
        force: force,
        livePromptTokens: livePromptTokens,
      );
      if (result != null && result.compressed) {
        // 压缩已发生 / 降级 / 插件为什么没接管：统一走**落库**通路，刷新后仍在
        _notifyCompacted(agent, session, result);
      }
      return result?.compressed ?? false;
    } catch (error) {
      // CompactionService 内部已对"总结失败"做了回退；这里兜的是存储层等
      // 非预期异常。宁可这轮上下文大一点，也不能因此拒绝回复——但要让用户看见，
      // 且刷新后仍在（落库，见 [_notifyCompacted] 的说明）。
      _warnOnce(
        'compact-failed|${agent.id}|$error',
        () => _sendNotice(
          agent,
          session,
          '上下文压缩失败：$error\n'
          '本轮会按未压缩的上下文继续（更可能撞上模型上限）；'
          '可在会话里手动压缩重试。',
          llmHidden: true,
        ),
      );
      return false;
    }
  }

  /// 「压缩已发生 / 降级 / 插件没接管」的可见提示——**落库**（`llm_hidden` 消息）。
  ///
  /// 为什么必须落库：这几条以前走 [_sendAdvisory]（只 broadcast、不落库），刷新或
  /// 重连后历史里就没有了，用户事后想核对"这次压缩走的是哪条路、插件为什么没接管"
  /// 只剩服务端账单可猜——而"压缩到底跑了几次、走的哪条路"正是本次要查的东西。
  /// 落成 `llm_hidden` 消息后：用户看得到、模型看不到（不插进下一轮提示词）、
  /// 刷新后仍在。
  ///
  /// **每次压缩记一条**（不做进程内去重）：压缩是真实发生过的上下文事件，去重会
  /// 把"跑了几次"这件事重新藏起来。降级信息并进同一条，避免两次压缩之间刷两条。
  ///
  /// **自动压缩与手动压缩（REST / 执行站 `agent.compact`）共用这一条文案口径**：
  /// 手动那条由 [notifyCompactionResult] 进来，别在别处复制第二套文案。
  void _notifyCompacted(
    CoreAgent agent,
    CoreSession session,
    CompactionResult result,
  ) {
    final String via = switch (result.source) {
      compactionSourceRelay => '插件中转站压缩',
      compactionSourceBuiltin => '内置压缩',
      _ => '',
    };
    final StringBuffer text = StringBuffer('上下文已压缩')
      ..write(via.isEmpty ? '' : '（来源：$via）')
      ..write('，当前 ${result.contextSize} 条');
    // 只有"没走中转站"时才谈"插件为什么没接管"（接管成功了就没有这回事）；
    // 而且**只写"有订阅者却没接管"**那类：早退（没装插件 / 总开关关 / 作用域不匹配 /
    // 无点位）写进历史只会让没装压缩插件的用户每条通知都多一句废话。
    // REST 响应不受此过滤影响（那里要全量，见 CompactionResult.relaySkipReason）。
    final String skip = result.relaySkipReason.trim();
    if (result.source != compactionSourceRelay &&
        result.relaySkipHasSubscriber &&
        skip.isNotEmpty) {
      text.write('\n这次插件没有接管：$skip');
    }
    if (result.degraded) {
      final String reason = result.degradedReason.trim();
      text.write(
        '\n但总结模型调用失败，本次用的是截断摘要（要点可能不全）；'
        '下一次压缩会重新尝试完整总结。',
      );
      if (reason.isNotEmpty) text.write('\n失败原因：$reason');
    }
    _sendNotice(agent, session, text.toString(), llmHidden: true);
  }

  /// **手动压缩**（REST `POST /api/agents/{id}/compact`、执行站 `agent.compact`）
  /// 的结论通知：压动了就落一条 `llm_hidden` 会话消息。
  ///
  /// 为什么要有这个公开入口：手动压缩发生在 [CoreServer] 里，它手上没有 agent/session
  /// 对象、也不该复制一套文案——文案口径只有一处（[_notifyCompacted]），自动压缩与
  /// 手动压缩因此**形状完全一致**（同一个 `llm_hidden` 机制、同一条文案）。
  /// 用户在界面上点「压缩」后刷新页面，历史里仍能看到"压缩已发生（来源：…）"。
  ///
  /// 没压动（`reason` 那几种）不落库：那是"无事发生"，前端 SnackBar 已经说清了。
  void notifyCompactionResult(
    String agentId,
    String sessionId,
    CompactionResult result,
  ) {
    if (!result.compressed) return;
    final CoreAgent? agent = store.agent(agentId);
    if (agent == null) return;
    final CoreSession? session = store.session(agentId, sessionId);
    if (session == null) return;
    _notifyCompacted(agent, session, result);
  }

  /// 模型没配 max_seqlen 时的可见提示（Q1-③：不再默默兜 128000）。
  ///
  /// 去重键只含模型：一个模型提示一次，否则每一轮都会往会话里塞同一条消息。
  void _warnIfBudgetFallback(
    CoreAgent agent,
    CoreSession session,
    CompactionService service,
  ) {
    final MaxSeqlenBudget budget = service.maxSeqlenFor(agent);
    if (!budget.fallback) return;
    _warnOnce(
      'max-seqlen-fallback|${agent.modelId}',
      () => _sendAdvisory(
        agent,
        session,
        '模型「${agent.modelId}」没有配置 max_seqlen，压缩与上下文进度按兜底值 '
        '${budget.value} token 判断，可能明显偏离端点的真实上限；'
        '请到「设置 → 自定义模型」补上该模型的上下文长度。',
      ),
    );
  }

  /// 同一条提示在本次进程内只发一次（键由调用方给）。
  void _warnOnce(String key, void Function() notify) {
    if (!_notified.add(key)) return;
    notify();
  }

  /// 按 id 发一条 `llm_hidden` 的**过程提示**（压缩重试进度、工具运行超阈值这类）。
  ///
  /// 与 [_sendNotice] 的关系：那个要持有对象（生成路径手上就有）；这条是给"手里只有
  /// id"的接线方用的（例如 [CompactionService.noticeSink]、工具运行登记表的 warning
  /// 落点——`ToolRunRegistry.notice`）。对象找不到就静默丢弃：提示丢了不影响它本身。
  void sendHiddenNotice(String agentId, String sessionId, String text) {
    final CoreAgent? agent = store.agent(agentId);
    if (agent == null) return;
    final CoreSession? session = store.session(agentId, sessionId);
    if (session == null) return;
    _sendNotice(agent, session, text, llmHidden: true);
  }

  /// 推一条**不落库**的 agent 提示（只 broadcast），前端收到 message 帧就会渲染。
  ///
  /// **什么时候才该用它**：提示只在"当下"有意义、且每一轮都可能重复时（目前只剩
  /// "模型没配 max_seqlen"这一条：它每次都成立，落库会把历史刷满）。凡是"事后还要
  /// 能查"的（压缩已发生 / 降级 / 插件没接管 / 压缩失败），一律走 [_sendNotice]
  /// 的 `llmHidden: true` 落库通路——刷新后仍在，见 [_notifyCompacted]。
  ///
  /// 注：协议里没有独立的"状态栏"帧，message 帧是当前唯一前端可见的通道。
  void _sendAdvisory(CoreAgent agent, CoreSession session, String content) {
    hub.broadcast(<String, dynamic>{
      'type': WsOutboundType.message,
      'id': CoreIds.message(),
      'role': 'agent',
      'content': content,
      'kind': 'text',
      'agent_id': agent.id,
      'session_id': session.sessionId,
    });
  }

  void _sendError(String message) {
    hub.broadcast(<String, dynamic>{
      'type': WsOutboundType.error,
      'data': <String, dynamic>{'message': message},
    });
  }

  /// 规范化 `user_message` 帧里的附件列表。
  ///
  /// 两种形态都收（前端是唯一生产者，桌面端当前发的是 Map）：
  /// - **Map**：`{name, path, size, type}`，其中 `path` 是**工作空间相对路径**
  ///   （前端已把文件上传到工作空间，如 `.input/20261001/a.png`）——模型据此用
  ///   文件工具读取；
  /// - **String**：直接当作路径（兼容旧形态与手工调用）。
  ///
  /// 只保留 `path` 非空的条目：没有路径的附件对模型毫无意义，留着只会让提示词里
  /// 多出一行空项。整条列表没有可用项时返回 null（与"没有附件"同义），避免落库
  /// 出一堆空壳。
  static List<Map<String, dynamic>>? _attachments(Object? raw) {
    if (raw is! List<dynamic> || raw.isEmpty) return null;
    final List<Map<String, dynamic>> out = <Map<String, dynamic>>[];
    for (final Object? entry in raw) {
      final Map<String, dynamic>? item = _attachmentOf(entry);
      if (item != null) out.add(item);
    }
    return out.isEmpty ? null : out;
  }

  /// 单条附件的规范化（非法/无路径返回 null）。
  ///
  /// 只认两种形态：`{'path': '...'}` 的 Map，或直接给路径的字符串。数字、嵌套
  /// 结构之类一律丢弃——把 `42` 当成路径只会让模型拿到一个不存在的文件。
  static Map<String, dynamic>? _attachmentOf(Object? entry) {
    if (entry is Map) {
      final Object? rawPath = entry['path'];
      if (rawPath is! String) return null;
      final String path = rawPath.trim();
      if (path.isEmpty) return null;
      final Object? rawName = entry['name'];
      final String name = rawName is String ? rawName.trim() : '';
      final Object? rawType = entry['type'];
      return <String, dynamic>{
        'name': name.isEmpty ? _baseNameOf(path) : name,
        'path': path,
        'size': (entry['size'] as num?)?.toInt() ?? 0,
        'type': rawType is String ? rawType.trim() : '',
      };
    }
    if (entry is! String) return null;
    final String path = entry.trim();
    if (path.isEmpty) return null;
    return <String, dynamic>{
      'name': _baseNameOf(path),
      'path': path,
      'size': 0,
      'type': '',
    };
  }

  /// 从路径取文件名（兼容 `/` 与 `\`）。
  static String _baseNameOf(String path) {
    final String replaced = path.replaceAll('\\', '/');
    final int idx = replaced.lastIndexOf('/');
    return idx >= 0 ? replaced.substring(idx + 1) : replaced;
  }
}

/// 推送刷新帧率（帧/秒）→ 帧窗口时长。
Duration frameWindowFor(int frameRate) {
  final int fps = frameRate < 1 ? 1 : frameRate;
  return Duration(microseconds: (1000000 / fps).ceil());
}

/// 流式「推送刷新帧率」：把同一消息的增量攒帧后按帧率合并成一条 `msg_chunk`。
///
/// 定时器每 `1/帧率` 秒把攒下的增量合并广播一次（同一消息一次一帧）；内容总量
/// 不变，只是把下发/渲染频率从「token 速率」降到「帧率」。任何非增量帧下发前都
/// 要先 [flush]，[dispose] 时停表并落地残余，保证界面顺序与事件顺序一致。
///
/// **单调序号**（M9 断线补发重播去重，协议契约见 `WsStreamSeq`）：本类是同一条
/// `msg_chunk` 的**唯一产出点**，序号因此在这里记账——
/// - **作用域**：按 message id 各自维护，**跨 id 独立**计数、互不干扰，各自从
///   [WsStreamSeq.firstSeq] 起；
/// - **一帧一个序号**：同一帧窗口里被合并的多个增量（多次 [add]）只占**一个**序号
///   ——序号是"第几帧"（帧计数），不是字节偏移 / token 下标；
/// - **严格递增**：同一 id 内每下发一条非空 `msg_chunk` 消耗一个序号；空增量不
///   落帧、也就不占号（否则前端水位会凭空多走一格）；
/// - **允许缺口**：本类只保证递增，不保证下游一定送达（补发队列溢出会丢最老的帧），
///   缺口由前端当作"那几帧没送到"处理，不是协议错误。
///
/// [frameWindow] 为 [Duration.zero] 时**不挂定时器**（节奏控制被关闭的测试形态）：
/// 攒下的增量只在显式 flush 点落地，整轮因此落在"同一帧窗口"里——这是确定性的
/// 关键，否则窗口边界落在哪一毫秒取决于 OS 计时器粒度与机器负载。
class _ChunkPump {
  _ChunkPump({
    required Duration frameWindow,
    required this.envelope,
    required this.hub,
  }) {
    if (frameWindow > Duration.zero) {
      _timer = Timer.periodic(frameWindow, (_) => flush());
    }
  }

  final Map<String, dynamic> envelope;
  final WsHub hub;
  Timer? _timer;

  /// 待下发增量：按消息首次出现的顺序保留（Dart Map 保序）。
  final Map<String, StringBuffer> _pending = <String, StringBuffer>{};

  /// 每条消息**下一个要用的序号**（缺项 = 该 id 还没下发过任何增量帧）。
  ///
  /// 只在下发一条非空 `msg_chunk` 时前进，因此"同一帧窗口合并掉的多个增量"
  /// 天然只占一个序号。计数器跨 [flush] 存活（攒帧窗口不止一个），随本轮
  /// pump 一起作废——message id 逐段唯一，不存在跨轮复用的旧水位。
  final Map<String, int> _nextSeq = <String, int>{};

  /// 追加一段增量（同消息的连续增量会在同一帧内合并）。
  void add(String id, String delta) {
    (_pending[id] ??= StringBuffer()).write(delta);
  }

  /// 该 id 的**封口水位** = 本段最后一条增量帧的序号；本段没下发过增量时返回 null
  /// （调用方据此**省略** `msg_end` 的序号字段，而不是写 [WsStreamSeq.firstSeq]：
  /// 0 是合法序号，写成 0 会让前端把第一条增量判成重播）。
  ///
  /// 调用方必须先 [flush]：还攒在 [_pending] 里的增量尚未下发，水位不该把它们算作
  /// "已下发"；而 `msg_end` 的语义是"≤ 该序号的增量都已下发完毕"，所以顺序必须是
  /// 先 flush 再取封口水位。
  int? sealSeq(String id) {
    final int? next = _nextSeq[id];
    return next == null ? null : next - 1;
  }

  /// 把攒下的增量合并成 `msg_chunk` 广播出去。
  void flush() {
    if (_pending.isEmpty) return;
    final List<MapEntry<String, StringBuffer>> batch = _pending.entries.toList(
      growable: false,
    );
    _pending.clear();
    for (final MapEntry<String, StringBuffer> entry in batch) {
      final String chunk = entry.value.toString();
      // 空增量不落帧：不占用序号（序号是"第几帧"，不是"第几次 add"）
      if (chunk.isEmpty) continue;
      // 取号即消费：一条帧一个序号，本 id 的下一条帧顺延。序号写在**帧上**，
      // 补发队列原样重播时随之回来 —— 前端按 (id, seq) 判重才成立。
      final int seq = _nextSeq[entry.key] ?? WsStreamSeq.firstSeq;
      _nextSeq[entry.key] = seq + 1;
      hub.broadcast(<String, dynamic>{
        'type': WsOutboundType.msgChunk,
        'id': entry.key,
        'chunk': chunk,
        WsStreamSeq.field: seq,
        ...envelope,
      });
    }
  }

  /// 结束本轮：停表并落地残余增量。
  void dispose() {
    _timer?.cancel();
    _timer = null;
    flush();
  }
}

/// token rate 管道（Q13）：**思考 / 正文 / 工具参数共用**的一条速率节流器。
///
/// 口径：`token = ceil(字符数 / token_scale)`（见 `util/tokens.dart`，全局唯一
/// 换算），速率取设置里的 token 速率（token/秒）。
///
/// 为什么是「目标时间轴 + 累计欠账」而不是「每个增量延迟 1/速率」：
/// - 后者会被 OS 计时器粒度放大成"实际速率随负载抖动"——Windows 上 6 次 1ms 的
///   `Future.delayed` 实测要 88~96ms，配置 1000 token/s 实际只有 ~64 token/s；
/// - 这里按 `已消费 token 数 / 速率` 算出**应到达的时刻**（时间轴原点在首次
///   消费时锚定）：落后于目标就直接放行（欠账一次性补掉，允许突发），超前才等到
///   目标时刻。平均速率因此恒等于配置值，与计时器粒度无关——与参考实现
///   `_FramePacer` 的"固定时间步"同一个道理。
///
/// 测试可注入 [clock] / [wait]（可控时钟 + 可控睡眠），断言不再依赖真实计时器。
class TokenPacer {
  TokenPacer({
    required this.tokensPerSecond,
    this.rateProvider,
    this.enabled = true,
    DateTime Function()? clock,
    Future<void> Function(Duration delay)? wait,
  }) : _clock = clock ?? DateTime.now,
       _wait = wait ?? Future<void>.delayed;

  /// 起始速率（token/秒）；<= 0 视为不限速。[rateProvider] 非空时它只作兜底。
  final double tokensPerSecond;

  /// 速率**现读**入口（可空）：设置页改速率后，正在进行的这一轮下一批 token 就
  /// 生效，而不必等下一次发消息。为空 = 用构造时的 [tokensPerSecond] 固定不变
  /// （测试与不关心热更新的调用方）。
  final double Function()? rateProvider;

  /// 当前速率（token/秒）：优先现读，否则取构造时的固定值。
  double get currentTokensPerSecond => rateProvider?.call() ?? tokensPerSecond;

  /// 总开关：false 时 [consume] 直接放行（关闭节奏控制，见 [pacingEnabled]）。
  final bool enabled;

  final DateTime Function() _clock;
  final Future<void> Function(Duration delay) _wait;

  /// 已消费的 token 数（累计欠账的分子）。
  double _consumed = 0;

  /// 时间轴原点；首次消费时才锚定，避免把"本轮开始前的等待"算进来。
  DateTime? _origin;

  /// 已消费的 token 总数（自检 / 测试用）。
  double get consumedTokens => _consumed;

  /// 消费 [tokens] 个 token 的额度。
  ///
  /// 返回时保证"应到达时刻"已到（或本来就已经落后于它）。
  Future<void> consume(int tokens) async {
    final double rate = currentTokensPerSecond;
    if (!enabled || rate <= 0 || tokens <= 0) return;
    final DateTime origin = _origin ??= _clock();
    _consumed += tokens;
    final Duration target = Duration(
      microseconds: (_consumed / rate * Duration.microsecondsPerSecond).round(),
    );
    final Duration lag = target - _clock().difference(origin);
    if (lag <= Duration.zero) return; // 落后：欠账直接补掉（可突发）
    await _wait(lag);
  }
}
