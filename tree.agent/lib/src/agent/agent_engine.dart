/// 回复引擎产出的**会话级事件**（与 WS 帧一一对应，但仍是与传输无关的抽象）。
///
/// 会话服务（ConversationService）只认这些事件并把它们翻成 WS 帧：
/// - [AgentText] / [AgentThinking] → msg_start + msg_chunk…（kind = text / thinking）；
/// - [AgentToolStart] / [AgentToolEnd] → tool_start / tool_end 卡片；
/// - [AgentUsage] → msg_usage（工具循环中每轮都会推进）；
/// - [AgentDone] / [AgentError] → msg_end / error。
///
/// 把"引擎事件"与"WS 帧"分成两层，是为了让 LLM 会话可以脱离 WS 单测
/// （假传输喂事件即可），也让 M5 的成员编排复用同一套事件。
sealed class AgentEvent {
  const AgentEvent();
}

/// 正文增量。
final class AgentText extends AgentEvent {
  const AgentText(this.delta);

  final String delta;
}

/// 推理增量。
final class AgentThinking extends AgentEvent {
  const AgentThinking(this.delta);

  final String delta;
}

/// **可回传的推理项**（Responses）：不是可读正文，而是下一轮要原样带回端点的
/// reasoning item（通常含 `encrypted_content`）。
///
/// 与 [AgentThinking] 分开：它不拼正文、不参与 token 估算，只由存储层随本轮
/// 消息落库，重建历史时再插回请求。chat/completions 不会产生它。
final class AgentReasoningItem extends AgentEvent {
  const AgentReasoningItem(this.item);

  final Map<String, dynamic> item;
}

/// 工具调用开始（UI 先立卡片，再等结果）。
final class AgentToolStart extends AgentEvent {
  const AgentToolStart({
    required this.id,
    required this.name,
    required this.arguments,
    this.callId = '',
    this.rawArguments = '',
  });

  /// UI/落库用的消息 id（本地生成）。
  final String id;

  /// **端点给的** tool_call id：回灌 `role: tool` 消息时必须原样带回，
  /// 因此需要随消息一起持久化（`tool_call_id`）。
  final String callId;

  final String name;
  final Map<String, dynamic> arguments;

  /// **模型原始的参数串**（流式拼出来的那一份）。落库后历史回灌要逐字复用它，
  /// 否则 `jsonEncode(arguments)` 的规范化形态会与实发的不一致（见
  /// [CoreMessage.toolArgumentsRaw]）。空串 = 生产者没给（老路径/测试）。
  final String rawArguments;
}

/// 工具调用结束。
final class AgentToolEnd extends AgentEvent {
  const AgentToolEnd({
    required this.id,
    required this.name,
    required this.result,
    this.modelContent = '',
    this.images = const <Map<String, dynamic>>[],
    this.media = const <Map<String, dynamic>>[],
  });

  final String id;
  final String name;

  /// 完整结果（前端卡片与落库口径，永远是全文）。
  final String result;

  /// **送模型那一份**（会话状态前缀 + 超长门控之后）。落库后重建历史时原样取用，
  /// 空串 = 与 [result] 相同（生产者没给）。
  final String modelContent;

  /// 这次调用顺带读到的图像（**含字节**，形态 `{path, mime, base64}`）：
  /// 落库后重建历史时仍能把图送进请求，不用让模型再 read 一次
  /// （见 `CoreMessage.toolResultImages`）。
  ///
  /// 这里刻意用纯 `Map` 而不是工具层的 `ToolImagePayload`：这个文件是**零依赖**
  /// 的事件契约（引擎事件 ↔ WS 帧的唯一交点），不该把工具类型拖进来。
  final List<Map<String, dynamic>> images;

  /// 这次调用顺带读到的音频 / 视频（形态 `{path, mime, kind, size}`，**不含字节**）。
  ///
  /// 与 [images] 同一个零依赖口径：落库后重建历史时按模型能力现读现传，
  /// 不把几十 MB 的媒体塞进会话库。
  final List<Map<String, dynamic>> media;
}

/// 用量推进（工具循环中每轮都会发一次）。
final class AgentUsage extends AgentEvent {
  const AgentUsage(this.usage);

  final Map<String, dynamic> usage;
}

/// **系统发言**（给用户看的一句话：重试进度、失败提示等）。
///
/// 它不参与本轮生成内容（不拼正文、不算 usage），落库时带 `llm_hidden` ⇒
/// 下一轮重建请求时整条跳过——模型看到的始终只有真实对话。
final class AgentNotice extends AgentEvent {
  const AgentNotice(this.text);

  final String text;
}

/// 本轮失败（已在文案里给出可读原因）。
final class AgentError extends AgentEvent {
  const AgentError(this.message);

  final String message;
}

/// 本轮结束。
final class AgentDone extends AgentEvent {
  const AgentDone({this.cancelled = false, this.finishReason = ''});

  /// 是否被用户取消（UI 不应当成错误）。
  final bool cancelled;

  /// 端点给出的 finish_reason（stop / length / tool_calls …）。
  final String finishReason;
}

/// 引擎看到的**历史消息视图**（只保留 LLM 关心的字段）。
///
/// 刻意不让引擎直接依赖存储层的 `CoreMessage`：这样引擎可脱离存储单测，
/// 也避免"引擎误改历史"这类耦合。
class CoreMessageRef {
  const CoreMessageRef({
    required this.role,
    required this.content,
    this.contentForModel = '',
    this.kind = 'text',
    this.toolName,
    this.toolArguments,
    this.toolResult = '',
    this.toolCallId,
    this.toolArgumentsRaw = '',
    this.toolResultForModel = '',
    this.toolResultImages,
    this.toolResultMedia,
    this.reasoningItems,
    this.timestamp = 0,
    this.attachments,
    this.llmHidden = false,
    this.sourceMessageId = '',
    this.messageType = '',
    this.messageSubtype = '',
    this.injectMode = '',
    this.sourceTeamId = '',
    this.sourceAgentId = '',
    this.sourceSessionId = '',
  });

  /// `user` / `agent`（存储层口径）。
  final String role;

  /// 正文。
  final String content;

  /// **送模型那一份正文**（空串 = 与 [content] 相同）。
  ///
  /// 存储层的 `content_for_model`：非用户来源的入站内容在这里已经套好 NOTICE 信封
  /// （团队成员消息 / 临时员工完成报告 / hook 完成提示），界面那份 [content] 保持
  /// 干净。翻译历史的每一处都取 [modelText]，不要在引擎里另拼一份。
  final String contentForModel;

  /// 真正发出去的正文：有 [contentForModel] 就用它，否则用 [content]。
  String get modelText => contentForModel.isEmpty ? content : contentForModel;

  /// `text` / `thinking` / `tool`。
  final String kind;

  /// 工具名（kind == tool）。
  final String? toolName;

  /// 工具参数（kind == tool）。
  final Map<String, dynamic>? toolArguments;

  /// 工具结果文本（kind == tool）。
  final String toolResult;

  /// 这条工具结果里带的图像（落库形态：`{path, mime, base64}`）。
  final List<Map<String, dynamic>>? toolResultImages;

  /// 这条工具结果里带的音频 / 视频（落库形态：`{path, mime, kind, size}`）。
  final List<Map<String, dynamic>>? toolResultMedia;

  /// **Responses 推理项**（原样 JSON，通常含 `encrypted_content`）。
  final List<Map<String, dynamic>>? reasoningItems;

  /// 工具调用 id（回灌 `role: tool` 消息时需要与 assistant 的 tool_calls 对应）。
  final String? toolCallId;

  /// 模型原始参数串（空串 = 老数据，回退 `jsonEncode(toolArguments)`）。
  final String toolArgumentsRaw;

  /// 送模型那一份工具结果（空串 = 老数据，回退当场过门控）。
  final String toolResultForModel;

  /// 消息时间戳（毫秒；引擎排序/日志用）。
  final int timestamp;

  /// 用户随该消息上传的附件（工作空间相对路径等元数据）。
  ///
  /// 为什么放在引擎视图里：附件不是"存储层才知道的事"——引擎必须把它们的路径
  /// 写进发给模型的提示词（用户上传的图/文件在哪、叫什么），否则模型看不到任何
  /// 附件信息（只有 UI 上一张空壳卡片）。估算与摘要同样按这一份算，口径一致。
  final List<Map<String, dynamic>>? attachments;

  bool get isTool => kind == 'tool';

  bool get isThinking => kind == 'thinking';

  /// 是否是"新的输入"：翻译时按 **user** 消息发出。
  ///
  /// 三类（与 `store/records.dart` 的 `MessageKinds` 必须同口径；本层刻意不依赖
  /// 存储层，因此只认字面量）：
  /// - `notice`：hook 提示 / 系统发言；
  /// - `subagent_task`：交给临时员工的任务（它自己的输入）；
  /// - `subagent_report`：临时员工后台完成报告（发起者的输入）。
  bool get isNotice =>
      kind == 'notice' ||
      kind == 'subagent_task' ||
      kind == 'subagent_report';

  /// 是否**不插进提示词**（存储层的 `llm_hidden`）：系统发言与过程提示都是这种。
  /// 与 [isNotice] 相反——那个要按 user 进上下文。见 LlmAgentEngine 的历史翻译。
  final bool llmHidden;

  /// 消息机信封元数据（AC-1 加法键）：引擎按它们决定通道与注入语义。
  /// 空串 = 老消息 / 未标注，行为与从前一致。
  final String sourceMessageId;
  final String messageType;
  final String messageSubtype;
  final String injectMode;
  final String sourceTeamId;
  final String sourceAgentId;
  final String sourceSessionId;

  bool get isSystemMessage => messageType == 'system_message';
  bool get isTip => messageSubtype == 'tip';
  bool get isTask => messageSubtype == 'task';
  bool get isQueueInject => injectMode == 'queue';

  bool get isUser => role == 'user';
}

/// 一次**插入点取件**的结果（AC-3）。
///
/// 消息机在入站时已把消息落库，这里只交出"本轮上下文还没看见的那几条"。
class AgentInputBatch {
  const AgentInputBatch({
    this.history = const <CoreMessageRef>[],
    this.terminate = false,
  });

  /// 尚未进入本轮上下文的消息（按到达顺序；只会有 `tip` / `system_message`）。
  final List<CoreMessageRef> history;

  /// 是否有 `direct task` 到达：本批工具跑完后结束 loop（C1/I1）。
  final bool terminate;

  bool get isEmpty => history.isEmpty && !terminate;
}

/// 一次生成的输入。
class AgentRunContext {
  const AgentRunContext({
    required this.agentId,
    required this.sessionId,
    required this.systemPrompt,
    required this.userContent,
    required this.history,
    this.modelId = '',
    this.contextSummary = '',
    this.compactedMessageCount = 0,
    this.compactedContext = const <Map<String, dynamic>>[],
    this.isHardCancelled,
    this.pullInputs,
    this.shouldTerminate,
    this.promoteMessageIds = const <String>[],
  });

  final String agentId;
  final String sessionId;

  /// 该 agent 绑定的模型 id（空 = 未配置，真实引擎会给出可读报错）。
  final String modelId;

  /// agent 的系统提示词。
  final String systemPrompt;

  /// 本次触发的用户输入（**已包含在 [history] 的最后一条**）。
  final String userContent;

  /// 完整会话历史（按时间顺序，已含本次用户消息）。
  final List<CoreMessageRef> history;

  /// 上下文压缩摘要（M7d-4）：非空时引擎会把它作为一条 system 消息插在系统
  /// 提示词之后，替代 [compactedMessageCount] 条已总结的历史。
  final String contextSummary;

  /// 历史开头多少条已被 [contextSummary] 覆盖（引擎翻译时跳过它们）。
  final int compactedMessageCount;

  /// **中转站产出的整份上下文**（点位化 `system.relay.context.compact`），OpenAI 线
  /// 形态的消息数组。
  ///
  /// 非空时它是引擎的**基底**：引擎原样使用这份列表（**不再自己拼 system / 摘要**），
  /// 再从 [history] 第 [compactedMessageCount] 条之后继续翻译追加。为空时走内置路径
  /// （[systemPrompt] + [contextSummary] + 跳过后缀的历史）。
  ///
  /// 用线形态的 Map 而不是 `LlmMessage`：这一层（agent）不认识具体 LLM 类型，
  /// 解析由真实引擎负责（见 `LlmAgentEngine._buildMessages`）。
  final List<Map<String, dynamic>> compactedContext;

  /// **工具层**认的取消：只认"真取消"（用户按 `stop` / 删除 agent / 关服）。
  ///
  /// 用户 2026-10-04 断言：「任何工具调用执行期间不被插话打断，插入消息（包括
  /// terminal/subagent hook 完成消息）在工具调用期间必须排队等待」——
  /// 与 [AgentEngine.run] 的 `isCancelled` 是**两个量**：
  /// - `isCancelled`（软）：显式停止（用户 `stop`）时置真，流式立刻收尾；
  /// - `isHardCancelled`（硬）：正在跑的工具、以及 `ask_user_question` 的在途等待才认它。
  ///
  /// 为 null 时工具层退化为看软信号（老行为；未接线的引擎与测试不受影响）。
  final bool Function()? isHardCancelled;

  /// **插入点取件**（AC-3）：每次 LLM 请求之前取一次尚未进入上下文的入站消息。
  ///
  /// 由消息机提供（同步取出并标记台账），引擎负责把它们翻译成端点消息追加到
  /// 在途上下文末尾（**前缀字节不变**）。null = 未接线（最小骨架/测试）。
  final AgentInputBatch Function()? pullInputs;

  /// **一次性投递**（2026-11-29 用户定稿）：
  /// 这些入站消息（按 [CoreMessageRef.sourceMessageId] 匹配）在历史里**可能已经存在**
  /// （入站时就落库了），但它们还没有被当作"本轮要处理的新输入"回应过。
  ///
  /// 引擎翻译历史时把它们从**原位置摘出来**、按给定顺序追加到请求末尾：
  /// 内容只发一次（不是再补一条"补投"说明），位置却在末尾——模型因此把它们当成
  /// 现在要处理的话，而不是"早就处理过的旧消息"。
  ///
  /// 为什么需要：热重启后按台账重放的消息正文早在历史中段（后面已经有 agent 自己的
  /// 输出），若只是"再开一轮"，那一轮的历史末尾就是模型自己的话、没有任何新输入，
  /// 只能吐一句「待命中」——2026-11-29 RadiPPT 8 连发即此（known-issues #65）。
  final List<String> promoteMessageIds;

  /// **迭代边界终止**（C1/I1）：本批工具跑完后是否结束 loop。
  ///
  /// 由消息机在 `direct task` 到达时置真。引擎只在**一次完整响应 + 它触发的
  /// 整个工具批**跑完后询问它，因此工具批永远是原子的。
  final bool Function()? shouldTerminate;
}

/// 回复引擎：给定一次 [AgentRunContext]，流式产出 [AgentEvent]。
///
/// 实现：
/// - `ScriptedAgent`：固定回显，用于打通 WS/存储链路与快速测试；
/// - `LlmAgentEngine`（M3 起）：真实 LLM（见 llm/llm_agent_engine.dart）。
abstract interface class AgentEngine {
  /// 生成一轮回复。
  ///
  /// 调用方已把本次用户消息**落库后再调用**，因此 [AgentRunContext.history]
  /// 的最后一条就是本次用户消息——生成失败也不会丢用户输入。
  Stream<AgentEvent> run(
    AgentRunContext context, {
    required bool Function() isCancelled,
  });

  /// 释放资源（幂等）。
  Future<void> close();
}

/// 组装一份**前端用量口径**的 usage 映射。
///
/// 字段与既有后端一致（前端 `_recordUsage`/`ChatMessage.usage` 直接消费）：
/// `prompt_tokens`（当前上下文长度）/ `completion_tokens`（本轮累计生成）/
/// `total_tokens` / `max_tokens`（进度条分母 = 模型 max_seqlen）。
/// 额外字段：
/// - `cached_tokens`：命中前缀缓存的输入 token（> 0 时才带）；
/// - `estimated: true`：端点没给 usage，数值是本地估算（**不要当计费依据**）；
/// - `trimmed_messages`：为塞进上下文而裁掉的历史消息数（> 0 时才带）。
Map<String, dynamic> agentUsageMap({
  required int promptTokens,
  required int completionTokens,
  required int maxTokens,
  int cachedTokens = 0,
  bool estimated = false,
  int trimmedMessages = 0,
}) => <String, dynamic>{
  'prompt_tokens': promptTokens,
  'completion_tokens': completionTokens,
  'total_tokens': promptTokens + completionTokens,
  'max_tokens': maxTokens,
  if (cachedTokens > 0) 'cached_tokens': cachedTokens,
  if (estimated) 'estimated': true,
  if (trimmedMessages > 0) 'trimmed_messages': trimmedMessages,
};
