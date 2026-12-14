import 'dart:async';
import 'dart:collection';
import 'dart:convert';

import '../agent/agent_engine.dart';
import '../settings/core_settings.dart';
import '../tool/tool_runner.dart';
import '../util/ids.dart';
import '../util/tokens.dart';
import 'chain_unsupported_mark.dart';
import 'llm_invoker.dart';
import 'llm_chain_support.dart';
import 'llm_relay.dart';
import 'llm_result_gate.dart';
import 'llm_transport.dart';
import 'llm_types.dart';

// 门控是会话语义的一部分（送模型的那一份在工具循环里就被替换），使用方
// （引擎 / 测试）从本文件即可拿到它，不必额外认识一个内部文件。
export 'llm_result_gate.dart';

/// 联检索引用 → 一条**可读**提示（内置工具 / `url_citation` 的最小呈现）。
///
/// 为什么要有它：官方要求"展示网络结果时必须给出可点引用"，而这些引用目前只能在
/// 会话里以**一条 `llm_hidden` 提示**的形式落地（挂在正文消息上需要改
/// `conversation_service` 的落库形状与 UI 渲染，那是另一处改动）。
/// 这个函数保证**数据不丢**：标题 + URL 原样进会话库，用户看得到、模型看不到。
///
/// 纯函数，测试直接打这里。
String citationNoticeText(List<LlmUrlCitation> citations) {
  if (citations.isEmpty) return '';
  final StringBuffer buffer = StringBuffer('联网检索引用（${citations.length} 条）：');
  for (final LlmUrlCitation citation in citations) {
    buffer.write('\n- ');
    if (citation.title.trim().isNotEmpty) {
      buffer.write('${citation.title.trim()}：');
    }
    buffer.write(citation.url);
  }
  return buffer.toString();
}

/// 内置工具事件的**一行**可读文案（`kind:'tool'` 那行用的就是它）。
///
/// 形状：`内置工具 web_search（web_search_call）· 查询：xxx`——工具名在前（它是
/// 账单上认得的名字），原始 `item.type` 括起来给排查用，细节有才写。
String builtinToolLine(LlmBuiltinToolEvent event) {
  final StringBuffer buffer = StringBuffer('内置工具 ${event.tool}');
  if (event.failed) {
    buffer.write('（失败）');
  } else if (!event.done) {
    buffer.write('（进行中${event.status.isEmpty ? '' : '：${event.status}'}）');
  }
  if (event.detail.isNotEmpty) buffer.write(' · ${event.detail}');
  return buffer.toString();
}

/// 「LLM 处理」**接管钩子**（中转站点位 `system.relay.llm.handle`）。
///
/// 返回非 null = 这一跳交给插件：会话消费这条流而**不调用** [LlmSession.invoker]；
/// 返回 null = 不接管（走系统 LLM）。插件侧的错误/取消用 [LlmFailureEvent] 表达，
/// 与传输层同一个出口——超限重试、取消、报错的路径因此完全一致。
///
/// [isCancelled] 交给钩子实现：插件流可能是"长时间无事件"的，只有它能决定何时
/// 停流（并顺手向插件下发取消通知）；会话本身只会在收到事件后检查取消。
typedef LlmTurnHandler =
    Future<Stream<LlmStreamEvent>?> Function({
      required LlmRequest request,
      required String agentId,
      required String sessionId,
      required int turn,
      required bool Function() isCancelled,
    });

/// **整轮 tool loop 接管钩子**（中转站点位 `system.relay.loop.run`）；null = 未接线。
///
/// 与 [LlmTurnHandler] 同一类形状，但粒度从**一跳**抬到**整轮**：核心把上下文装配完
/// （系统提示词 / 摘要 / 水位线之后的原文都是核心那份，**缓存前缀同源**不变量 15
/// 不围这刀），在进入内置 [LlmSession.run] 之前先问一次；回 null ⇒ 内置 loop **逐字不变**。
///
/// 接管者交回的那条流只负责**说什么**（文本 / 思考 / 提示 / 用量 / 收尾），
/// **写侧与工具执行仍在核心**：工具走执行站 `tool.call`（同一条唯一入口、同一份
/// 权限，因此 pre/post/timeout/审批/台账一个不少），落库与上行帧走会话那条原路。
typedef AgentLoopHandler =
    Future<Stream<AgentEvent>?> Function({
      required List<LlmMessage> messages,
      required List<ToolSpec> tools,
      required String agentId,
      required String sessionId,
      required String model,
      required int maxContextTokens,
      required bool Function() isCancelled,
      bool Function()? isHardCancelled,
    });

/// 「投入 LLM 前」**请求改写钩子**（中转站点位 `system.relay.llm.request`）。
///
/// 返回 null = 不改（走原请求）；返回新请求 = 用它的报文投给模型。
/// **只在未被接管时调用**（不投 LLM 就没有"投入前"可言）。
typedef LlmRequestRewriter =
    Future<LlmRequest?> Function({
      required LlmRequest request,
      required String agentId,
      required String sessionId,
      required int turn,
    });

/// 「这次工具调用的结果其实**已经落库**了吗」的**探针**（会话不认识存储层，只认这个签名——
/// 与 [LlmTurnHandler] / `LlmAgentEngine.toolResultRepair` 同一个注入范式）。
///
/// 用途：工具调用 `await` 长时间不返回时**对账** —— 存储里若已有这次调用（`toolCallId` 命中）
/// 的**真实结果**，就采用它让批收尾；返回 null = 存储里还没有 ⇒ **继续等显式取消**。
/// **绝不注入合成结果**：探针只能交出"已经存在的那一份"。
typedef ToolResultProbe =
    Future<String?> Function({
      required String agentId,
      required String sessionId,
      required String toolCallId,
    });

/// 把工具读到的**图像**解析成端点内容块（引擎注入；null = 本模型没开视觉）。
///
/// 会话只认这个签名：它不认识工作空间在哪、也不认识视觉怎么上传——那是引擎的事。
/// 工具层只交出路径（`ToolOutcome.images`），引擎把它变成 `file` / `image_url`
/// 内容块，会话负责**在这一批工具结果之后**追加（顺序错了端点会 400）。
typedef ToolImageResolver = Future<List<LlmContentPart>> Function(String path);

/// 把工具读到的**音频 / 视频**解析成端点 `file_id`（引擎注入；null = 本模型不支持）。
///
/// 与 [ToolImageResolver] 的分工：媒体**不内联**（动辄几十 MB），解析不出来就
/// 如实说明，绝不用 base64 撑爆请求体。返回值 = 已上传的 file_id（失败 null）。
typedef ToolMediaResolver = Future<String?> Function(ToolMediaPayload media);

/// 媒体没能作为音频 / 视频送达时给模型的**可核对说明**（纯函数，测试直接打这里）。
///
/// 为什么必须说：模型手里只有路径时，最常见的反应是"我看不到这个文件"——既不核对
/// 也不会用 `read` 按块取。这句话把事实与下一步写死（与 [toolImageMessages] 同一个
/// 口径）。
String mediaUndeliveredText(List<ToolMediaPayload> media) {
  if (media.isEmpty) return '';
  final String names = media
      .map(
        (ToolMediaPayload item) =>
            '${item.path}（${item.kind == 'video' ? '视频' : '音频'}）',
      )
      .join('、');
  return '（$names 没能作为媒体送进本模型：该模型未开启音频 / 视频输入，'
      '或端点不支持这种文件引用。要继续处理，可以用 read 带上 offset / length '
      '按字节取，或换一个声明了 if_audio / if_video 的模型。）';
}

/// 工具读到的图像 → 追加给模型的消息（能送进去的送图像，送不进去的**如实说明**）。
///
/// 为什么单独抽成纯函数：这条链路的「诚实」最要紧——工具那句「图像随这一批交给
/// 模型看」必须能兑现；兑现不了（视觉没开 / 端点不支持 / 超内联上限）就得另附一句
/// 说明，绝不能让模型以为自己看见了。单测直接打这里。
Future<List<LlmMessage>> toolImageMessages({
  required List<ToolImagePayload> images,
  required ToolImageResolver? resolver,
  void Function(String message)? log,
}) async {
  if (images.isEmpty) return const <LlmMessage>[];
  final List<String> shown = <String>[];
  final List<LlmContentPart> parts = <LlmContentPart>[];
  final List<String> failed = <String>[];
  for (final ToolImagePayload image in images) {
    // 视觉没接线（`if_vision` 关）：不往请求里塞图，但**字节照样落库**
    // （落库在工具结束事件里做），后面开了视觉还能回放。
    if (resolver == null) {
      failed.add(image.path);
      continue;
    }
    try {
      final List<LlmContentPart> got = await resolver(image.path);
      if (got.isNotEmpty) {
        shown.add(image.path);
        parts.addAll(got);
        continue;
      }
      // 上传 / 压缩这条路走不通：**手里就有字节**，直接内联（同一张图，不依赖路径）
      parts.add(LlmContentPart.imageUrl(image.dataUrl));
      shown.add(image.path);
    } catch (error) {
      log?.call('工具读到的图像没能送进模型（${image.path}）：$error');
      parts.add(LlmContentPart.imageUrl(image.dataUrl));
      shown.add(image.path);
    }
  }
  final List<LlmMessage> out = <LlmMessage>[];
  if (parts.isNotEmpty) {
    out.add(
      LlmMessage(
        role: LlmRole.user,
        content: "（下面是工具读到的图像：${shown.join('、')}）",
        contentParts: parts,
      ),
    );
  }
  if (failed.isNotEmpty) {
    out.add(
      LlmMessage.user(
        "（图像 ${failed.join('、')} 没能作为图像送进本模型：视觉未开启 / "
        '端点不支持 / 超过内联上限。要按字节取内容请用 read 的 offset / length。）',
      ),
    );
  }
  return out;
}

/// 工具调用看门狗的默认检查间隔（探针 + 留痕）：
/// 与登记表的 warning 阈值同量级，但更密一点——**先留痕、再等到阈值才 warning**，
/// 这样"卡住"这件事在会话出事之前就已经在 `core.log` 里。
const Duration defaultToolWatchdogInterval = Duration(seconds: 60);

/// 「一个**运行中的 LLM 请求**」在登记表里的句柄（见 [LlmRequestRegistrar]）。
///
/// 为什么要它：传输层的重试**有界**（5 次退避），但**插件接管的流没有上限**——而会话
/// "只会在收到事件后检查取消"（见类文档），插件挂了 / 不返回时就是**零事件** ⇒
/// 既无日志、也无从取消。把它登记进**与工具同一张表**，"看得见 + 关得掉"就都有了。
abstract interface class LlmRequestGuard {
  /// 登记表里的句柄（UI / 日志用）。
  String get handle;

  /// 是否**已被显式关闭**（用户右栏 / 插件 / agent `tool_runs action=close`）。
  /// 实现口径：登记项已从表里消失（`close` 会移除它）⇒ 视为已关闭。
  bool get closed;

  /// 收尾（幂等）。
  void finish();
}

/// 把"运行中的 LLM 请求"登记进登记表（**可选注入**；null = 不登记，行为与从前完全一致）。
typedef LlmRequestRegistrar =
    LlmRequestGuard Function({
      required String agentId,
      required String sessionId,
      required String model,
      required int turn,
    });

/// **沉默多久**才把这次请求登记成"可关闭的运行"（默认 300 s，与全仓阈值同值）。
///
/// 口径刻意是"**连续多久没有事件**"而不是"总共跑了多久"：推理模型正常跑十分钟
/// 也不该被登记成异常；只有**零事件**才是"卡住"的证据。
const Duration defaultRequestSilenceTimeout = Duration(seconds: 300);

/// 沉默检查的轮询间隔（便宜：只比时间戳）。
const Duration _requestSilenceTick = Duration(seconds: 5);

/// 关闭检查的轮询间隔（比沉默检查更密：关闭要**尽快**生效）。
const Duration _requestClosePollInterval = Duration(seconds: 2);

/// 一轮**完整的 LLM 会话**：上下文 → 流式生成 → 工具执行 → 回灌 → 继续，
/// 直到模型给出最终文本（或出错/被取消）。
///
/// 职责边界：
/// - 本类只管 **LLM 协议语义**：工具调用增量的拼接、usage 累计、上下文裁剪、
///   超长工具结果门控、工具循环终止条件；
/// - "历史消息怎么来"（存储 → 消息）由 [LlmAgentEngine] 负责；
/// - "事件怎么变成 WS 帧"由 ConversationService 负责。
///
/// 工具循环：模型可以连续多轮请求工具（每轮把工具结果作为 `role: tool` 回灌）。
/// **M9/Q8 起不再有轮次上限**：终止条件只有取消、出错、模型给出最终文本；要限制
/// "模型与工具互相踢皮球"由插件监视轮次后经执行站的 `agent.stop` 发停止信号，
/// 那是编排策略，不该硬编码在会话里。
///
/// 工具循环内还会做两件与上下文有关的事（Q1-③）：
/// - 每轮 API 调用前调用 [compactContext]（长任务里上下文是一轮轮长起来的）；
/// - 端点报上下文超限时，强制压缩一次并重试该轮（仅一次）。
///
/// **站点接入点（2026-10-01 点位化）**：本类不认识插件总线，只暴露两个可设钩子
/// （[llmHandler] / [llmRequestRewriter]），由核心在接线处注入——与 [compactContext]
/// 同一个范式。**红线**：所有钩子的 await 都在 SSE 消费循环**之外**；流内 await
/// 会阻塞读取、把传输层的活性看门狗（默认 30s）假触发成"心跳丢失"。
class LlmSession {
  LlmSession({
    LlmTransport? transport,
    LlmInvoker? invoker,
    required this.model,
    this.tools = const <ToolSpec>[],
    this.toolRunner = const EmptyToolRunner(),
    this.maxSeqlen = CoreSettings.fallbackMaxSeqlen,
    this.maxOutputTokens,
    this.reasoningEffort,
    this.declaredEfforts = const <String>[],
    this.temperature,
    this.tokenScale = defaultTokenScale,
    this.thinkingTurn = false,
    this.inlineToolMedia = false,
    this.builtinTools = const <String>[],
    this.builtinToolChoice = '',
    this.builtinToolsUnsupportedNote = '',
    this.resultGate,
    this.statusText,
    this.compactContext,
    this.replaceContext,
    this.llmHandler,
    this.llmRequestRewriter,
    this.toolResultProbe,
    this.imagesFor,
    this.mediaFor,
    this.chain,
    this.toolWatchdogInterval = defaultToolWatchdogInterval,
    this.llmRequestRegistrar,
    this.requestSilenceTimeout = defaultRequestSilenceTimeout,
    this.pullInputs,
    this.shouldTerminate,
    this.llmRelay,
    this.relayTimeout = const Duration(seconds: 30),
    this.chainMark,
    this.log,
  }) : assert(
         transport != null || invoker != null,
         'LlmSession 需要 transport 或 invoker',
       ),
       invoker = invoker ?? TransportLlmInvoker(transport!);

  /// **LLM 调用边界**（AC-6）：默认包住 [LlmTransport]（字节完全不变）；
  /// 插件可以传入自己的 [LlmInvoker] 接管真实调用，而工具循环保持不变。
  final LlmInvoker invoker;

  /// 发往端点的模型名。
  final String model;

  /// 可用工具声明。
  final List<ToolSpec> tools;

  /// 工具执行器。
  final ToolRunner toolRunner;

  /// 模型上下文长度（用于裁剪与 usage 分母）。
  ///
  /// 默认值只服务"直接构造会话"（测试/自检）；生产路径由引擎传模型配置里的值，
  /// 压缩判断另走 [CoreSettings.fallbackMaxSeqlen] 那条会提示用户补配置的路径。
  final int maxSeqlen;

  /// 单轮最大输出 token。
  final int? maxOutputTokens;

  /// 思考强度（low/high/max；空则不发送）。
  final String? reasoningEffort;

  /// 端点**声明的**可选档位（空 = 未声明，不裁剪）。
  ///
  /// 实测三家行为不同（2026-12-14）：Moonshot 对未声明值返 400、
  /// opencode 的 grok 静默把 `max` 降成 `xhigh`、DeepSeek 官方全收。
  /// 有声明就在发出前对齐，避免硬失败与静默降级。
  final List<String> declaredEfforts;

  /// 采样温度（null 则用端点默认）。
  final double? temperature;

  /// 逐模型 token_scale（见 util/tokens.dart）：裁剪预算、usage 兜底与
  /// token_scale 学习口径都必须用它，否则估算点之间会互相打架。
  final double tokenScale;

  /// **这个模型是思考模型**：在途拼出来的 assistant 消息必须带
  /// `reasoning_content` 键（没有思考正文时给空串）。
  ///
  /// 与 [LlmMessage.thinkingTurn] 同一件事，只是这里管的是"工具循环里现拼的那条"
  /// （历史那批由引擎翻译时打标）。少了它，模型某一跳**没产出思考**时下一跳请求就是
  /// "以 tool 结果收尾、前一条 tool_calls 没有 reasoning"⇒ 端点 400
  /// （真机现场 2026-10-03，见 docs/known-issues.md #4）。
  final bool thinkingTurn;

  /// **工具结果的媒体随结果项回传**（Responses 协议）：为真时把图像写进
  /// `LlmMessage.toolResult.contentParts`，由 `function_call_output.output` 直接
  /// 携带；为假时保持 chat 口径（文本 tool 结果 + 批结束后追加 user 图像消息）。
  ///
  /// 只有 [imagesFor] 非空（模型开了视觉）时才走内联媒体；没开视觉仍然只给一句
  /// 可核对的说明，与 chat 路径一致。
  final bool inlineToolMedia;

  /// **要声明的内置工具**（见 [LlmRequest.builtinTools]）：空 = 一个都不声明。
  ///
  /// 由引擎按模型配置传入（`builtin_tools` 加法键）。只有 responses 的 codec 认它，
  /// chat 的 codec 会忽略——忽略时**必须**有一条可读说明（见
  /// [builtinToolsUnsupportedNote]），否则"勾了没生效"没人解释。
  final List<String> builtinTools;

  /// 内置工具的 `tool_choice`（空串 = 不发这个字段）。
  final String builtinToolChoice;

  /// **chat 协议下内置工具不可用**时给用户的那一句说明（空串 = 不适用）。
  ///
  /// 由引擎拼好传进来（`builtinToolsUnavailableNote`），会话只负责在**本轮开始时**
  /// 把它作为一条 [AgentNotice] 下发一次——不要每跳都发，否则工具循环里会刷屏。
  final String builtinToolsUnsupportedNote;

  /// 超长工具结果门控（Q1-②）；null = 不做门控（无工作空间的测试场景）。
  ///
  /// 门控只替换**送给模型的那一份**：`AgentToolEnd` 照旧带完整结果，前端卡片与
  /// 落库因此都还能看到原文。
  final ToolResultGate? resultGate;

  /// 每次工具结果前要拼上的"会话状态"（todo + 已选 Spec）；null = 不拼。
  ///
  /// 每次调用实时取：模型可能在工具循环中途改 todo 或挂 Spec，状态必须是当下的。
  final String Function()? statusText;

  /// 工具结果的**探针**（见 [ToolResultProbe]）：工具调用久不返回时用它**对账**——
  /// 存储里已有真实结果就采用它让批收尾。null = 不对账（只留痕、继续等显式取消）。
  final ToolResultProbe? toolResultProbe;

  /// 工具读到的图像 → 端点内容块（见 [ToolImageResolver]）；null = 不送图像，
  /// 只给模型一句「没能作为图像送进本模型」。
  final ToolImageResolver? imagesFor;

  /// 工具读到的音频 / 视频 → 端点 `file_id`（见 [ToolMediaResolver]）；null =
  /// 不送媒体，只给模型一句「没能作为媒体送进本模型」。
  final ToolMediaResolver? mediaFor;

  /// **Responses 增量上下文链**（见 [ResponseChain]）；null = 不做增量。
  ///
  /// 由引擎按 `(agent, session)` 持有并跨轮传入——会话本身每轮新建，链状态
  /// 必须活在外面。任何本地改写历史（压缩 / handover / 修复 / 换模型）都会让
  /// 前缀校验失败，会话自动退回全量并清空链。
  final ResponseChain? chain;

  /// 「本会话该 modelKey 已确认不支持增量」的**落盘标记**（可为空）。
  ///
  /// 只在 [ResponseChain.disable] 那一刻写一次，作用是让**下一次进程启动**知道
  /// "别再试了"——重启后上下文可能上百万字符，再撞 400 的代价与新建会话差两个数量级
  /// （实测 1,422,035 字符那次）。写失败只记日志，绝不打断生成。
  final ChainUnsupportedMark? chainMark;

  /// 工具调用看门狗的检查间隔（测试可注入更短的值）。
  final Duration toolWatchdogInterval;

  /// 「运行中的 LLM 请求」的登记落点（见 [LlmRequestRegistrar]）；null = 不登记。
  ///
  /// 登记口径：**连续 [requestSilenceTimeout] 无任何事件**才登记（正常长生成不登记、
  /// 不 warning）；登记后被显式关闭 ⇒ 这一跳立刻以取消收尾，并掐掉底层订阅。
  final LlmRequestRegistrar? llmRequestRegistrar;

  /// 连续多久无事件就把请求登记成可关闭的运行（测试可注入更短的值）。
  final Duration requestSilenceTimeout;

  /// 工具循环内压缩钩子（Q1-③）；由引擎接线到会话层的 CompactionService。
  ///
  /// 返回**重建后的基础上下文**（摘要 + 未压缩历史）：压缩改的是存储里的水位线
  /// 与摘要，在途的基础上下文不重新装配就等于没压。null = 没压缩/不需要重建。
  /// [force] 为真表示端点已经报上下文超限，此时必须压（本地估算可能偏小）。
  final Future<List<LlmMessage>?> Function({required bool force})?
  compactContext;

  /// **轮边界整体替换上下文**的钩子（handover）；null = 未接线。
  ///
  /// 与 [compactContext] 的区别只在**在途轨迹**：压缩重建是“在旧轨迹前面换一段
  /// 摘要”，必须保留本轮已经发生的 tool_calls / 工具结果（测试钉子见
  /// `llm_session_test`）；handover 是“把旧轨迹整体丢掉”，返回非 null 时
  /// base 被替换且 `inFlight` 清空。
  final Future<List<LlmMessage>?> Function()? replaceContext;

  /// 「LLM 处理」接管钩子（中转站点位 `system.relay.llm.handle`）；null = 未接线。
  final LlmTurnHandler? llmHandler;

  /// 「投入 LLM 前」请求改写钩子（中转站点位 `system.relay.llm.request`）；null = 未接线。
  final LlmRequestRewriter? llmRequestRewriter;

  /// **插入点取件**（AC-3）：每次 LLM 请求之前取一次尚未进入上下文的入站消息。
  ///
  /// 返回的端点消息**只追加在末尾**（前缀缓存字节不变）；引擎已把它们从
  /// `CoreMessageRef` 翻译好（附件 / 视觉 / system 通道）。null = 未接线。
  final Future<List<LlmMessage>> Function()? pullInputs;

  /// **迭代边界终止**（C1/I1）：本批工具跑完后是否结束 loop。
  ///
  /// 只在**一次完整响应 + 它的整个工具批**落地之后询问——因此工具批永远原子，
  /// 注入消息绝不会让剩余工具被跳过。null = 不终止（老行为）。
  final bool Function()? shouldTerminate;

  /// **LLM 三步中转点**（AC-4）；null = 未接线（三个点位全部走内置路径）。
  ///
  /// 契约：只有显式 `error:true` 才终止 loop；无订阅者 / null / 非法回包 / 异常 /
  /// 超时一律 fail-open + 可读日志（C9）。
  final LlmRelayHook? llmRelay;

  /// 单个中转点的等待上限（超时 = fail-open）；测试可注入很短的值。
  final Duration relayTimeout;

  /// 可读日志（上下文裁剪、工具异常等）。
  final void Function(String message)? log;

  /// 真实 usage 里夹带"本次请求上下文字符数"的内部键（见 [run]）。
  ///
  /// 用下划线前缀标明它是**内部字段**：引擎读完即剥掉，不会流到前端帧或落库。
  static const String contextCharsKey = '_context_chars';

  /// usage 里夹带"**本次调用**读数"（逐调用口径）的内部键（见 [run]）。
  ///
  /// 为什么不直接在既有 usage map 上加**公开**键：那份 map 是**已入帧、已落库**的
  /// 契约（`messages.jsonl` 的 `usage` 字段），加键就改变了行形状。逐调用账目改由
  /// 本键承载（`{prompt_tokens, cached_tokens?, completion_tokens, estimated,
  /// duration_ms}`）：引擎读完即剥掉（`LlmAgentEngine._publicUsage`）、落进
  /// `<会话目录>/usage.jsonl`（见 `store/usage_log.dart`）⇒ 对外契约逐字不变。
  static const String callUsageKey = '_call';

  /// 跑完一轮会话。
  ///
  /// [messages] 必须**已包含 system 与本次用户消息**（顺序即发送顺序）。
  ///
  /// [isCancelled] 是**软**信号（插话也要立刻停流式、工具之间收敛）；
  /// [isHardCancelled] 是**硬**取消，只给工具执行体看（缺省 = 与软信号同源，老行为）——
  /// 插话不该打断正在跑的工具，更不该掐掉在途提问（见 [AgentRunContext.isHardCancelled]）。
  Stream<AgentEvent> run({
    required List<LlmMessage> messages,
    required String agentId,
    required String sessionId,
    required bool Function() isCancelled,
    bool Function()? isHardCancelled,
  }) async* {
    int trimmed = 0;
    // 基础上下文（system + 摘要 + 未压缩历史）与本轮工具轨迹**分开持有**：
    // 工具循环内压缩会重建前者，而在途的工具轨迹还没落库、重建时读不到，必须
    // 原样接回去，否则模型会以为自己上一轮什么都没干。
    List<LlmMessage> base = _fitContext(
      messages,
      onTrimmed: (int dropped) {
        trimmed += dropped;
        log?.call('上下文超出预算，已裁掉最早的 $dropped 条历史消息');
      },
    );
    final List<LlmMessage> inFlight = <LlmMessage>[];
    List<LlmMessage> current() => <LlmMessage>[...base, ...inFlight];
    // 端点超限的重试**整轮只给一次**（Q1-③）：压缩每次都"成功"但端点每次都说超限
    // 时，按轮重置会变成死循环；"仅一次，再失败如实报错"必须能保证收敛。
    bool overflowRetried = false;
    // `previous_response_id` 失效（过期 / 端点不支持）只退回全量重试一次。
    bool chainRetried = false;
    // **chat 协议下的显式降级**：内置工具在 chat/completions 里没有对应形态，
    // 所以这里一个都不往请求里放（放了会 400），改为**开场说一句可读说明**。
    //
    // 为什么在会话这一层说而不是在 codec 里：codec 只产请求体，没有"说话"的通道；
    // 而这句话必须落成用户看得到的会话消息（上层把 AgentNotice 落成 llm_hidden），
    // 否则"勾了 web_search 却什么都没发生"就是一个无法解释的空操作。
    final String builtinNote = builtinToolsUnsupportedNote.trim();
    if (builtinNote.isNotEmpty) {
      yield AgentNotice(builtinNote);
    }
    final List<LlmToolSpec> toolSpecs = tools
        .map(
          (ToolSpec t) => LlmToolSpec(
            name: t.name,
            description: t.description,
            parameters: t.parameters,
          ),
        )
        .toList();

    // 累计用量：prompt 取**最后一轮**（= 当前上下文长度），completion 为全轮累加
    int lastPromptTokens = 0;
    int completionTokens = 0;
    int cachedTokens = 0;

    // **无轮次上限**（Q8）：只有取消 / 出错 / 模型给出最终文本才会结束。
    for (int turn = 0; ; turn++) {
      if (isCancelled()) {
        yield const AgentDone(cancelled: true);
        return;
      }
      // 本轮的思考正文：必须原样挂回"带 tool_calls 的那条 assistant 消息"上。
      // 实测（recon.md）：带 tools 的请求**以 `tool` 结果收尾**时（= 工具循环的
      // 下一跳），前一条带 `tool_calls` 的 assistant 缺 `reasoning_content` 会 400
      // `The reasoning_content in the thinking mode must be passed back to the API.`
      // ——这不是用户开关能关掉的东西：端点刚把这段推理发回来，它属于那条消息。
      final StringBuffer turnReasoning = StringBuffer();
      // Responses 的推理项（带回 encrypted_content）：本跳原样收下，随 assistant
      // 消息交存储层；加载历史时再插回请求（chat 协议不会产生）。
      final List<Map<String, dynamic>> turnReasoningItems =
          <Map<String, dynamic>>[];
      // **内置工具调用次数**（② 口径：账单上的工具费）：这一跳里端点替我跑了几次。
      // 与本跳的 HTTP 请求数（恒为 1）**不是一回事**，所以分开计数、分开落账。
      int builtinToolCalls = 0;
      // 各内置工具最后一次报的状态（`web_search: completed` …），只用于日志与落账。
      final Map<String, String> builtinToolStatus = <String, String>{};
      // 这一跳的 `url_citation`（官方要求"展示网络结果必须给可点引用"）。
      final List<LlmUrlCitation> citations = <LlmUrlCitation>[];
      // 工具循环内压缩（Q1-③，照旧后端 llm.py:976-982 在每轮 API 调用前调
      // _compress_context）：长任务里上下文是一轮轮长起来的，只在生成前检查一次
      // 的话，任务跑到一半就已经超过 max_seqlen 了。
      // handover 优先：它要求**整体替换**（连本轮在途轨迹一起丢），与压缩的
      // “保留在途轨迹、只换前缀”是两种语义，所以走单独钩子。
      final Future<List<LlmMessage>?> Function()? replace = replaceContext;
      if (replace != null) {
        final List<LlmMessage>? replaced = await replace();
        if (replaced != null) {
          base = replaced;
          inFlight.clear();
          // 历史被整体替换：服务端那份对不上了，链作废。
          chain?.clear();
        }
      }
      final List<LlmMessage>? compacted = await _compactBeforeTurn(
        force: false,
      );
      if (compacted != null) {
        base = compacted;
        // 压缩换了前缀：链必须重开（否则服务端还记着压缩前的原文）。
        chain?.clear();
      }
      // 插入点（AC-3）：上一跳的工具结果已全部落地，发起下一跳之前把消息机
      // 攒着的入站消息补进上下文。只追加在末尾——前面那串字节原样不动，端点
      // 前缀缓存因此仍命中（这也是 `system_message` 不改钉住提示词的原因）。
      final Future<List<LlmMessage>> Function()? pull = pullInputs;
      if (pull != null) {
        final List<LlmMessage> incoming = await pull();
        if (incoming.isNotEmpty) inFlight.addAll(incoming);
      }
      final List<LlmMessage> currentMessages = current();
      final ResponseChain? responseChain = chain;
      // 只有"链仍可信、且确实有新增消息"才走增量；否则全量。
      bool chaining =
          responseChain != null &&
          responseChain.active &&
          currentMessages.length > responseChain.coveredCount &&
          responseChain.matches(currentMessages);
      LlmRequest request = LlmRequest(
        model: model,
        // 始终保留全量（chat 回退 / 插件改写 / 压缩估算都用它）；
        // Responses codec 只按 inputStart 取增量。
        messages: List<LlmMessage>.unmodifiable(currentMessages),
        tools: toolSpecs,
        maxOutputTokens: maxOutputTokens,
        reasoningEffort: reasoningEffort,
        declaredEfforts: declaredEfforts,
        temperature: temperature,
        includeReasoning: thinkingTurn,
        previousResponseId: chaining ? responseChain.responseId : '',
        inputStart: chaining ? responseChain.coveredCount : 0,
        // 内置工具声明：只有 responses 的 codec 认它（chat 忽略，见
        // [builtinToolsUnsupportedNote]）。空表 ⇒ 请求体一个字节都不变。
        builtinTools: builtinTools,
        builtinToolChoice: builtinToolChoice,
      );
      // 只有内置路径（没被插件接管 / 没被改写）才能安全地推进链。
      bool chainEligible = true;
      // 中转站点位「LLM 处理」：插件可以**整体接管**这一跳（无订阅者 / 未回填 ⇒
      // 走系统 LLM）。请求已经是最终形态（含本轮工具轨迹），插件回什么就消费什么。
      Stream<LlmStreamEvent>? pluginStream;
      final LlmTurnHandler? handler = llmHandler;
      if (handler != null) {
        try {
          pluginStream = await handler(
            request: request,
            agentId: agentId,
            sessionId: sessionId,
            turn: turn,
            isCancelled: isCancelled,
          );
        } catch (error) {
          // 接管点自身异常绝不打断生成：如实记日志，走系统 LLM（fail-open）
          log?.call('LLM 处理接管点异常（已回退系统 LLM）：$error');
          pluginStream = null;
        }
      }
      if (pluginStream != null) {
        // 插件整体接管了这一跳：它发什么我们不知道，链不能由我们推进。
        chaining = false;
        chainEligible = false;
      }
      if (pluginStream == null) {
        // 中转站点位「投入 LLM 前」：**只在未被接管时**才谈得上"投入前"。
        final LlmRequestRewriter? rewriter = llmRequestRewriter;
        if (rewriter != null) {
          try {
            final LlmRequest? rewritten = await rewriter(
              request: request,
              agentId: agentId,
              sessionId: sessionId,
              turn: turn,
            );
            if (rewritten != null) {
              // 改写后的请求不再与本地历史逐字同源：本跳发全量、链作废。
              request = rewritten.withResponseChain('');
              chaining = false;
              chainEligible = false;
            }
          } catch (error) {
            log?.call('投入 LLM 前改写点异常（已放行原请求）：$error');
          }
        }
      }
      if (pluginStream == null) {
        // AC-4 前置处理 / 请求体自动修复：都是**本插件自建**的中转点。
        // 只有显式 `error:true` 才终止本轮；其余失败一律走内置路径（C9）。
        for (final String point in <String>[
          LlmRelayPoints.pre,
          LlmRelayPoints.repair,
        ]) {
          final (LlmRequest?, String?) relayed = await _relayRequestPoint(
            point,
            request,
            agentId: agentId,
            sessionId: sessionId,
            turn: turn,
          );
          if (relayed.$2 != null) {
            log?.call('中转站 $point 显式报错，终止本轮：${relayed.$2}');
            yield AgentError(relayed.$2!);
            yield const AgentDone();
            return;
          }
          if (relayed.$1 != null) {
            request = relayed.$1!.withResponseChain('');
            chaining = false;
            chainEligible = false;
          }
        }
      }
      if (!chaining) request = request.withResponseChain('');
      // 会话标识必须在**所有改写点之后**再挂：中转站 / 插件回包会重建
      // [LlmRequest]，而它不参与线协议往返（见 [LlmRequest.sessionId]）。
      // 值用 sessionId（每个会话稳定）——OpenCode Go 据此做路由与前缀缓存；
      // 具体写成哪个请求头由传输层的端点规则表决定。
      request = request.withSessionId(
        sessionId,
        includeReasoning: thinkingTurn,
      );
      final SplayTreeMap<int, _ToolCallDraft> drafts =
          SplayTreeMap<int, _ToolCallDraft>();
      final StringBuffer text = StringBuffer();
      LlmUsage? turnUsage;
      String finishReason = '';
      // 本跳成功收尾时端点给的响应 id（用来推进 previous_response_id 链）。
      String hopResponseId = '';
      bool failed = false;
      bool cancelled = false;
      bool overflow = false;
      String failure = '';

      // 这一跳的耗时（逐调用账目用它）：从发出请求到收流结束。
      final Stopwatch hopClock = Stopwatch()..start();
      // 生命周期留痕（C′）：请求**已发出**这件事必须有日志——今天查一次"会话失声"
      // 花了两轮，就是因为"请求发出去了、然后什么都没有"在日志里完全不可见。
      //
      // 2026-12-12 补：一条 `usage.jsonl` 里的 `prompt_tokens` 只能看出"这次花了多少"，
      // 看不出"为什么这么多"。实测现场（会话 ses_1797068966743_7ac043_c）同一轮里相邻
      // 两跳的输入在 44 万 / 80 万间严格交替，而当时**没有任何日志**能区分这两种跳，
      // 只能从 usage 反推。因此这里补三样足以定性的量：
      // - `agent`/`session`：多会话并发时日志必须能归到会话（否则锯齿对不上号）；
      // - `字符`：`contextChars()` 是 token_scale 学习的分子口径，除以 token_scale
      //   ≈ 本跳 prompt 的预期值——与端点回的真实值一比就知道差在哪；
      // - `链`：增量链这一跳究竟发了全量还是增量（`full` / `+N条`），这是"两档交替"
      //   的直接判据（`inputStart == 0` ⇒ 这一跳是**全量重发**）。
      // - `协议`：响应链是否可用（可用 = responses 直接发；不可用 = 每次都要先撞一次
      //   400 再回退 chat）。2026-12-13 补：该端点对**非原生 Responses 模型**一律拒绝
      //   `previous_response_id`，于是"增量跳"实际由回退层改成 chat 重放，而 chat 会
      //   带明文 `reasoning_content`（responses 不带）⇒ 同样本地上下文，输入差近一倍。
      if (log != null) {
        final int chars = request.contextChars();
        final String chainLabel = request.previousResponseId.trim().isEmpty
            ? 'full'
            : '增量 ${request.chainInput.length}/${request.messages.length} 条'
                  '（previous_response_id=${request.previousResponseId}）';
        log?.call(
          '请求已发出：agent=$agentId session=$sessionId turn=$turn model=$model'
          ' 上下文消息=${request.messages.length} 字符=$chars 工具=${toolSpecs.length}'
          ' 链=$chainLabel'
          '${responseChain != null && !responseChain.available ? ' 响应链=已停用' : ''}'
          '${pluginStream != null ? '（插件接管）' : ''}',
        );
      }
      final Stream<LlmStreamEvent> events = _watchRequest(
        pluginStream ?? invoker.invoke(request, isCancelled: isCancelled),
        turn: turn,
        agentId: agentId,
        sessionId: sessionId,
      );
      bool firstEventLogged = false;
      await for (final LlmStreamEvent event in events) {
        if (!firstEventLogged) {
          firstEventLogged = true;
          log?.call('首个事件（等待 ${hopClock.elapsedMilliseconds}ms）：${event.runtimeType}');
        }
        if (event is LlmTextDelta) {
          text.write(event.text);
          yield AgentText(event.text);
        } else if (event is LlmThinkingDelta) {
          turnReasoning.write(event.text);
          yield AgentThinking(event.text);
        } else if (event is LlmReasoningItem) {
          // 只有模型开了"回传思考"才留：关着时即使端点发了 item，也不进历史，
          // 避免把隐私内容写盘 / 下一轮无谓放大请求。
          if (thinkingTurn) {
            turnReasoningItems.add(event.item);
            yield AgentReasoningItem(event.item);
          }
        } else if (event is LlmToolCallDelta) {
          drafts.putIfAbsent(event.index, _ToolCallDraft.new).accept(event);
        } else if (event is LlmBuiltinToolEvent) {
          // **内置工具**（端点服务端执行）：它不是我们的工具调用——没有
          // `function_call_output` 那一半要回灌，也**不占我们的工具循环**（这一跳
          // 的 HTTP 请求数仍是 1）。所以要做的只有两件：记一次工具费 + 让它可见。
          builtinToolCalls += 1;
          if (event.status.isNotEmpty) {
            builtinToolStatus[event.tool] = event.status;
          }
          // 只在本跳真正收尾后落账（见下面 `_callUsage`）——这里先攒着。
          log?.call(
            '内置工具被执行：${event.tool}（${event.kind}）'
            '状态=${event.status.isEmpty ? '未报' : event.status}'
            '${event.detail.isEmpty ? '' : ' ${event.detail}'}',
          );
          yield AgentNotice(builtinToolLine(event));
        } else if (event is LlmBuiltinToolApprovalRequired) {
          // 本期不做审批流（B3）：**如实**告诉用户"端点要求批准、但这次不会执行"，
          // 静默丢弃的表现是"模型停住了、界面什么都没有"。
          log?.call('端点要求 MCP 审批（本期不支持审批流）：${event.message}');
          yield AgentNotice(event.message);
        } else if (event is LlmAnnotationEvent) {
          // `url_citation`：数据不丢（标题 + URL 进会话库），但模型看不到
          // （上层把它落成 `llm_hidden` 提示）。
          citations.addAll(event.citations);
          yield AgentNotice(citationNoticeText(event.citations));
        } else if (event is LlmRetryNotice) {
          // 重试进度是**说给用户听的**（不是对话内容，也不属于模型输出）：
          // 日志留痕 + 交给上层落一条 llm_hidden 的消息；不打断这一轮的继续重试。
          log?.call(event.message);
          yield AgentNotice(event.message);
        } else if (event is LlmUsageEvent) {
          turnUsage = event.usage;
        } else if (event is LlmFinishEvent) {
          finishReason = event.reason;
          if (event.responseId.isNotEmpty) hopResponseId = event.responseId;
        } else if (event is LlmFailureEvent) {
          if (event.cancelled) {
            cancelled = true;
          } else {
            failed = true;
            failure = event.message;
            // 先不当成错误抛出去：万一只是上下文超限，下面压缩后会重试同一轮
            overflow = looksLikeContextOverflow(event.message);
          }
          break;
        }
        if (isCancelled()) {
          cancelled = true;
          break;
        }
      }
      hopClock.stop();

      final LlmUsage? endpointUsage = turnUsage != null && !turnUsage.isEmpty
          ? turnUsage
          : null;
      if (endpointUsage != null) {
        lastPromptTokens = endpointUsage.promptTokens;
        completionTokens += endpointUsage.completionTokens;
        cachedTokens = endpointUsage.cachedTokens;
        final Map<String, dynamic> usage = _usage(
          promptTokens: lastPromptTokens,
          completionTokens: completionTokens,
          cachedTokens: cachedTokens,
          trimmed: trimmed,
        );
        // token_scale 的学习口径（Q1-①）：把本次请求的**上下文字符数**夹带在真实
        // usage 里上行，引擎据此决定要不要刷新该模型的 token_scale 记录。端点没给
        // usage 的分支不会带这个键——"无 usage 的端点只读不写"。
        usage[contextCharsKey] = request.contextChars();
        // 逐调用账目（**内部键**，引擎读完剥掉；见 [callUsageKey]）：这一跳用
        // **本次调用的真值**，而不是上面那份"全轮累计"的前端口径。
        usage[callUsageKey] = _callUsage(
          promptTokens: endpointUsage.promptTokens,
          cachedTokens: endpointUsage.cachedTokens,
          completionTokens: endpointUsage.completionTokens,
          estimated: false,
          durationMs: hopClock.elapsedMilliseconds,
          pluginHandled: pluginStream != null,
          // ② 口径：**端点自己报的**内置工具次数优先（那是账单口径）；
          // 端点没报就退回"这一跳实际收到的内置工具 item 数"——两者口径一致
          // （都是"这次请求里端点跑了几次工具"），后者只是没有官方数字时的下限。
          builtinToolCalls: endpointUsage.builtinToolCalls > 0
              ? endpointUsage.builtinToolCalls
              : builtinToolCalls,
        );
        yield AgentUsage(usage);
      }

      if (failed) {
        // `previous_response_id` 已失效（过期 / 端点不认识该参数）：退回全量
        // 重发一次。**不能原样重试**——同一条失效的 id 只会再失败一次。
        if (chaining &&
            looksLikePreviousResponseNotFound(failure) &&
            !chainRetried) {
          chainRetried = true;
          final ResponseChain? rc = chain;
          if (looksLikeUnsupportedResponseChain(failure)) {
            rc?.disable();
            // 落盘：让下一次进程启动直接发全量（重启后上下文可能极长，再试太贵）。
            final ChainUnsupportedMark? mark = chainMark;
            if (mark != null && mark.write(rc?.modelKey ?? '')) {
              log?.call('已落盘"该端点不支持增量"标记：${mark.path}');
            }
            log?.call('端点不认识 previous_response_id，已停用增量上下文：$failure');
          } else {
            rc?.clear();
            log?.call('previous_response_id 已失效，退回全量上下文重试本轮：$failure');
          }
          continue;
        }
        // 其它失败：链的可信度没了（端点可能已清掉服务端上下文），下次从全量起。
        chain?.clear();
        // 端点报上下文超限（Q1-③）：本地估算可能偏小（token_scale 还在学习），
        // 强制压缩一次再重试**同一轮**；没有可压的历史就如实报错。
        if (overflow && !overflowRetried) {
          overflowRetried = true;
          log?.call('端点报告上下文超限，压缩后重试本轮：$failure');
          final List<LlmMessage>? rebuilt = await _compactBeforeTurn(
            force: true,
          );
          if (rebuilt != null) {
            base = rebuilt;
            continue;
          }
          yield AgentError(
            '$failure（本地没有可压缩的历史，无法自动收缩上下文；'
            '可在会话里手动压缩，或到设置页确认该模型的 max_seqlen）',
          );
          yield const AgentDone();
          return;
        }
        yield AgentError(failure);
        yield const AgentDone();
        return;
      }
      if (cancelled) {
        // 这一跳没有可信的收尾（可能已被端点记过一半），链作废。
        chain?.clear();
        yield const AgentDone(cancelled: true);
        return;
      }

      final List<LlmToolCall> calls = <LlmToolCall>[
        for (final _ToolCallDraft draft in drafts.values)
          if (draft.name.isNotEmpty)
            LlmToolCall(
              id: draft.id.isEmpty ? CoreIds.next('call') : draft.id,
              name: draft.name,
              arguments: draft.arguments.toString(),
            ),
      ];
      // ------ 截断自动修复（用户 2026-10-15：「补全工具调用字段用特殊标记，发回续写」）------
      // 当 finishReason == 'length' 且参数非法 JSON 时，尝试修复并替换进 calls。
      // 修复后的 calls 会被执行（前半段落盘，marker 当"洞"）；下一跳模型看到
      // rawArguments 已是合法 JSON，不会再触发 llama.cpp 历史中毒 500。
      final Set<String> truncatedIds = <String>{};
      if (finishReason == 'length') {
        for (int i = 0; i < calls.length; i++) {
          final LlmToolCall c = calls[i];
          if (!isValidToolArguments(c.arguments)) {
            final String? repaired = repairTruncatedToolArguments(c.arguments);
            if (repaired != null) {
              calls[i] = LlmToolCall(id: c.id, name: c.name, arguments: repaired);
              truncatedIds.add(c.id);
              log?.call('工具 ${c.name} 的参数被 max_tokens 截断，已自动修复：marker 已嵌入');
            } else {
              // 修不出来：包壳成合法 JSON 避免历史中毒
              final String shell = jsonEncode(<String, String>{
                'truncated_arguments': c.arguments,
              });
              calls[i] = LlmToolCall(id: c.id, name: c.name, arguments: shell);
              truncatedIds.add(c.id);
              log?.call('工具 ${c.name} 的参数截断且无法自动修复，已包壳存盘');
            }
          }
        }
      }
      // AC-4 后置处理：对"这一跳的思考 / 正文 / 工具调用"整体后处理。
      //
      // 正文增量**已经流式下发**，这里的改写只影响**下一跳的上下文**（assistant
      // 消息与工具执行），不回滚用户已经看到的帧——重写已下发内容会让 UI、历史与
      // 端点上下文三者互相打架。显式 `error:true` 则终止本轮（C9）。
      final LlmRelayReply postReply = await _relay(
        LlmRelayPoints.post,
        <String, dynamic>{
          'thinking': turnReasoning.toString(),
          'content': text.toString(),
          'tool_calls': <Map<String, dynamic>>[
            for (final LlmToolCall call in calls) call.toWire(),
          ],
        },
        agentId: agentId,
        sessionId: sessionId,
        turn: turn,
      );
      if (postReply.hasData) {
        final Map<String, dynamic> data = postReply.data!;
        final String postError = _relayErrorReason(data);
        if (postError.isNotEmpty) {
          log?.call('后置处理中转站显式报错，终止本轮：$postError');
          yield AgentError(postError);
          yield const AgentDone();
          return;
        }
        final Object? content = data['content'];
        if (content is String) {
          text
            ..clear()
            ..write(content);
        }
        final Object? thinking = data['thinking'];
        if (thinking is String) {
          turnReasoning
            ..clear()
            ..write(thinking);
        }
        final Object? rewrittenCalls = data['tool_calls'];
        if (rewrittenCalls is List) {
          final List<LlmToolCall> parsed = <LlmToolCall>[
            for (final Object? item in rewrittenCalls)
              if (LlmToolCall.tryFromWire(item) case final LlmToolCall call)
                call,
          ];
          if (parsed.length == rewrittenCalls.length) {
            calls
              ..clear()
              ..addAll(parsed);
          } else {
            log?.call('后置处理回包的 tool_calls 有非法条目（已忽略整份改写）');
          }
        }
      }
      if (endpointUsage == null) {
        // 端点这一跳没给 usage：本地估算兜底，并显式标注 estimated。
        //
        // **每一跳都发**（不再像旧实现那样嵌在 `calls.isEmpty` 里、还要看"整轮有没有
        // 见过端点 usage"）：工具循环里"带工具调用 + 端点不回 usage"的跳以前一条账
        // 都没有，而它恰恰是最常见的形态——"每次 LLM 调用都有账"必须每跳一条。
        final int estimatedPrompt = request.estimatedPromptTokens(
          scale: tokenScale,
        );
        // completion 要把**这一跳生成的工具调用参数**算进去：工具跳通常一个字正文
        // 都没有（scenario：模型直接给 tool_calls），只看正文会得出 0——那不是"没有
        // 用量"，而是"用量都在 tool_calls 里"。
        final int estimatedCompletion =
            estimateTokens(text.toString(), scale: tokenScale) +
            calls.fold<int>(
              0,
              (int sum, LlmToolCall call) =>
                  sum +
                  estimateTokens('${call.name}${call.arguments}', scale: tokenScale),
            );
        yield AgentUsage(
          _usage(
            promptTokens: estimatedPrompt,
            // 与"全轮累计"的前端契约一致（端点分支也是累计口径）：这一跳没真值，
            // 就把本跳的估算**加到累计上**，而不是把累计清零成"本跳"。
            // 注意 `completionTokens` 这个累加器只吃**端点真值**（既有语义不动）：
            // 估算不进累计，否则一条估算会把后面每一跳的公开读数都带偏。
            completionTokens: completionTokens + estimatedCompletion,
            estimated: true,
            trimmed: trimmed,
          )..[callUsageKey] = _callUsage(
            promptTokens: estimatedPrompt,
            completionTokens: estimatedCompletion,
            estimated: true,
            durationMs: hopClock.elapsedMilliseconds,
            pluginHandled: pluginStream != null,
            // 没有端点 usage 时，② 口径就是"这一跳收到的内置工具 item 数"。
            builtinToolCalls: builtinToolCalls,
          ),
        );
      }
      if (calls.isEmpty) {
        // 最终正文也是一条"服务端已经生成的 assistant 消息"：把它算进链的
        // 覆盖范围，下一轮用户提问才能只发新增消息。
        if (chainEligible && hopResponseId.isNotEmpty) {
          final LlmMessage finalAssistant = LlmMessage(
            role: LlmRole.assistant,
            content: text.toString(),
            reasoningContent: turnReasoning.toString(),
            reasoningItems: turnReasoningItems,
            thinkingTurn: thinkingTurn,
          );
          final List<LlmMessage> covered = <LlmMessage>[
            ...current(),
            finalAssistant,
          ];
          chain?.checkpoint(
            covered,
            covered.length,
            responseId: hopResponseId,
          );
        } else {
          chain?.clear();
        }
        yield AgentDone(finishReason: finishReason);
        return;
      }

      // 把"模型的工具调用意图"追加进上下文，再逐个执行并回灌结果。
      // 思考正文一并带上（见 turnReasoning 的注释）：漏了它，下一跳请求就会以
      // "tool 结果收尾 + 前一条 tool_calls 消息没有 reasoning"的形态被端点 400。
      inFlight.add(
        LlmMessage(
          role: LlmRole.assistant,
          content: text.toString(),
          toolCalls: calls,
          reasoningContent: turnReasoning.toString(),
          reasoningItems: turnReasoningItems,
          // 这一跳**没有**思考正文时也必须给键（空串）——端点只查键在不在，
          // 而"模型这一跳没思考"真会发生（真机现场）。
          thinkingTurn: thinkingTurn,
        ),
      );
      // 工具调用轮的 assistant 消息也已进服务端上下文；此时记账，下一跳的
      // 增量正好从"工具结果"开始（结果还没进 inFlight 以外的位置）。
      if (chainEligible && hopResponseId.isNotEmpty) {
        final List<LlmMessage> covered = current();
        chain?.checkpoint(covered, covered.length, responseId: hopResponseId);
      } else {
        chain?.clear();
      }
      // 这一批工具读到的图像（**批结束后**统一追加：同一批并行的 tool 消息
      // 必须紧跟那条 assistant，中间插一条 user 会被端点 400）。
      // Responses 且模型开了视觉时改为**内联到各自的 tool 结果项**（见
      // [inlineToolMedia]），这一列表就不会被用到。
      final List<ToolImagePayload> pendingImages = <ToolImagePayload>[];
      // 媒体（音频 / 视频）：只有 Responses 的结果项能直接带 `input_file`；chat
      // 没有稳定的媒体内容块 ⇒ 一律留到批后给一句可核对说明（不盲目发文件块）。
      final List<ToolMediaPayload> pendingMedia = <ToolMediaPayload>[];
      final bool inlineImages = inlineToolMedia && imagesFor != null;
      final bool inlineMedia = inlineToolMedia && mediaFor != null;
      for (final LlmToolCall call in calls) {
        // **工具批是原子的**（C1/I1）：入站消息 / 注入信号绝不跳过剩余工具。
        // 只有硬取消（用户 `stop` / 删除 agent / 关服）才允许在这里收尾。
        if ((isHardCancelled ?? isCancelled)()) {
          yield const AgentDone(cancelled: true);
          return;
        }
        final Map<String, dynamic> arguments = _parseArguments(call.arguments);
        if (arguments.isEmpty && call.arguments.trim().isNotEmpty) {
          log?.call('工具 ${call.name} 的参数不是合法 JSON：${call.arguments}');
        }
        final String toolId = CoreIds.next('tool');
        yield AgentToolStart(
          id: toolId,
          callId: call.id,
          name: call.name,
          arguments: arguments,
          // 模型原始参数串随事件带出：落库后历史回灌要逐字复用它（缓存前缀）
          rawArguments: call.arguments,
        );
        ToolOutcome outcome;
        try {
          outcome = await _runToolWithWatchdog(
            call: call,
            toolId: toolId,
            arguments: arguments,
            agentId: agentId,
            sessionId: sessionId,
            // 工具层只认**硬**取消：插话（新消息 / hook 完成提示）不打断在途工具
            isCancelled: isHardCancelled ?? isCancelled,
          );
        } catch (error) {
          outcome = ToolOutcome('工具执行异常：$error', isError: true);
        }
        // 状态前缀与门控都属于"送模型那一份"：先算出来，再随事件一起交出去
        // （落库要存的就是这一份——它同时是**下一轮重建历史时的唯一权威**，
        // 逐字复现才有可能命中端点前缀缓存）。
        final String status = statusText?.call() ?? '';
        final String forModel = await _gateResult(call.name, outcome.content);
        String modelContent = status.isEmpty ? forModel : '$status$forModel';
        // 被截断修复过的调用：给模型一份"从标记处续写"的指引——已生成的前半段
        // 就在历史里（arguments 原文），thinking 也全部在场，模型不必也不应该
        // 重新生成；只需从 marker 处把内容接完（省 token 的关键）。
        if (truncatedIds.contains(call.id)) {
          modelContent =
              '$modelContent\n\n【系统】上次工具调用的参数在 $kToolArgsTruncatedMarker '
              '处被 max_tokens 截断，系统已补全并执行了前半段。请从标记处继续写完剩余部分：'
              '保持已生成内容不变（尤其不要重复思考或重写前半段），'
              '只针对标记处的缺口发起新的工具调用做替换/追加，尽量把单次写入拆小以避免再次截断。';
        }
        // UI 与落库的"完整结果"口径不变（AgentToolEnd.result）；送模型的那一份过门控
        yield AgentToolEnd(
          id: toolId,
          name: call.name,
          result: outcome.content,
          modelContent: modelContent,
          // 图像随事件交给存储层：**base64 写进会话库**，后面轮次还能回放
          images: <Map<String, dynamic>>[
            for (final ToolImagePayload image in outcome.images) image.toJson(),
          ],
          // 媒体只落「路径 + MIME + kind」：几十 MB 的字节不进会话库，
          // 重建历史时由引擎按模型能力现读现传。
          media: <Map<String, dynamic>>[
            for (final ToolMediaPayload media in outcome.media) media.toJson(),
          ],
        );
        // Responses：图像 / 媒体直接挂到这次调用的结果项
        // （function_call_output.output）。chat 没有媒体内容块，media 列表为空。
        final List<LlmContentPart> toolParts = (inlineImages || inlineMedia)
            ? await _toolMediaParts(
                images: inlineImages ? outcome.images : const <ToolImagePayload>[],
                media: inlineMedia ? outcome.media : const <ToolMediaPayload>[],
                undelivered: pendingMedia,
              )
            : const <LlmContentPart>[];
        inFlight.add(
          LlmMessage.toolResult(
            // 状态只进模型上下文；UI 的工具卡片仍显示原始结果（AgentToolEnd）
            content: modelContent,
            toolCallId: call.id,
            contentParts: toolParts,
          ),
        );
        if (!inlineImages) {
          for (final ToolImagePayload image in outcome.images) {
            if (!pendingImages.any(
              (ToolImagePayload seen) => seen.path == image.path,
            )) {
              pendingImages.add(image);
            }
          }
        }
        if (!inlineMedia) {
          for (final ToolMediaPayload media in outcome.media) {
            if (!pendingMedia.any(
              (ToolMediaPayload seen) => seen.path == media.path,
            )) {
              pendingMedia.add(media);
            }
          }
        }
      }
      if (pendingImages.isNotEmpty) {
        inFlight.addAll(
          await toolImageMessages(
            images: pendingImages,
            resolver: imagesFor,
            log: log,
          ),
        );
      }
      if (pendingMedia.isNotEmpty) {
        inFlight.add(LlmMessage.user(mediaUndeliveredText(pendingMedia)));
      }
      // C1/I1：direct task 到达 ⇒ 本次响应 + 它的**整个**工具批已经跑完，
      // 结束本 loop；消息机随后按 direct 优先开新 loop（不进入下一跳）。
      if (shouldTerminate?.call() ?? false) {
        yield AgentDone(finishReason: finishReason);
        return;
      }
    }
  }

  /// 调一次中转点；未接线 / 异常 / 超时一律收敛成 `handled:false`（fail-open）。
  Future<LlmRelayReply> _relay(
    String point,
    Map<String, dynamic> data, {
    required String agentId,
    required String sessionId,
    required int turn,
  }) async {
    final LlmRelayHook? hook = llmRelay;
    if (hook == null) return const LlmRelayReply();
    try {
      return await hook(
        point: point,
        data: data,
        agentId: agentId,
        sessionId: sessionId,
        turn: turn,
      ).timeout(relayTimeout);
    } on TimeoutException {
      log?.call('中转站 $point 超时（已忽略，走内置路径）');
      return const LlmRelayReply();
    } catch (error) {
      log?.call('中转站 $point 异常（已忽略，走内置路径）：$error');
      return const LlmRelayReply();
    }
  }

  /// 请求类点位（`llm.pre` / `llm.repair`）：返回 `(改写后的请求?, 显式错误原因?)`。
  Future<(LlmRequest?, String?)> _relayRequestPoint(
    String point,
    LlmRequest request, {
    required String agentId,
    required String sessionId,
    required int turn,
  }) async {
    final LlmRelayReply reply = await _relay(
      point,
      request.toWire(stream: true),
      agentId: agentId,
      sessionId: sessionId,
      turn: turn,
    );
    if (!reply.hasData) return (null, null);
    final Map<String, dynamic> data = reply.data!;
    final String reason = _relayErrorReason(data);
    if (reason.isNotEmpty) return (null, reason);
    // 契约：`{request?: 完整请求体}`；也接受"回包本身就是请求体"的写法。
    final Object? raw = data['request'] ?? data;
    final LlmRequest? rewritten = LlmRequest.tryFromWire(raw);
    if (rewritten == null) {
      log?.call('中转站 $point 回包不是合法请求（已放行原请求）');
      return (null, null);
    }
    return (rewritten, null);
  }

  /// 回包里的**显式**错误（C9：只有 `error:true` 才 fail-closed）。
  static String _relayErrorReason(Map<String, dynamic> data) {
    final Object? error = data['error'];
    final bool isError = error == true || error == 'true';
    if (!isError) return '';
    final String reason = (data['error_reason'] ?? data['reason'] ?? '')
        .toString()
        .trim();
    return reason.isEmpty ? '中转站返回错误（未给原因）' : reason;
  }

  /// 把"这一跳 LLM 请求"包一层**可关闭的活性看护**（用户 2026-10-03：「沉默就登记、关闭即取消」）。
  ///
  /// 为什么必须**主动轮询**：传输层的重试有界（5 次退避 + 30s 心跳判死），但**插件接管的流
  /// 没有上限**，而会话"只会在收到事件后检查取消"（见类文档）⇒ 插件挂了 / 不返回时是**零事件**，
  /// 于是既没有日志、也无从取消（凌川那份现场）。这里补两件事，都不改既有语义：
  ///
  /// 1. **沉默登记**：连续 [requestSilenceTimeout] **无任何事件** ⇒ 把这次请求登记进登记表
  ///    （`tool: 'llm.request'`）⇒ 右栏「正在执行的 tool」/ `query_status.stuck_tools` /
  ///    广播站都能看见它。**正常的长生成不会被登记**（事件一直在流 ⇒ 永不登记、永不 warning）；
  /// 2. **关闭穿透**：登记后被**显式关闭**（用户右栏 / 插件 `tool.close` / agent
  ///    `tool_runs action=close`，同一实现）⇒ 立刻以 [LlmFailureEvent]（`cancelled: true`）
  ///    结束这一跳，并 `cancel()` 底层订阅（HTTP/SSH 连接随之释放、插件侧据此收到取消通知）。
  ///
  /// 未接线（[llmRequestRegistrar] 为 null）⇒ **原样返回**，行为与从前完全一致。
  Stream<LlmStreamEvent> _watchRequest(
    Stream<LlmStreamEvent> source, {
    required int turn,
    required String agentId,
    required String sessionId,
  }) {
    final LlmRequestRegistrar? registrar = llmRequestRegistrar;
    if (registrar == null) return source;
    // 轮询间隔**由沉默阈值派生**（带上限）：生产仍是 5s / 2s；测试注入很短的阈值时
    // 自动跟着变短，不必再暴露第二个"测试专用"开关。
    final int quarter = requestSilenceTimeout.inMilliseconds ~/ 4;
    final Duration tickEvery = Duration(
      milliseconds: quarter.clamp(10, _requestSilenceTick.inMilliseconds),
    );
    final Duration pollEvery = Duration(
      milliseconds: quarter.clamp(10, _requestClosePollInterval.inMilliseconds),
    );
    final StreamController<LlmStreamEvent> out =
        StreamController<LlmStreamEvent>();
    StreamSubscription<LlmStreamEvent>? sub;
    Timer? silenceTick;
    Timer? closeTick;
    LlmRequestGuard? guard;
    bool done = false;
    int lastEventMs = DateTime.now().millisecondsSinceEpoch;
    void settle() {
      silenceTick?.cancel();
      closeTick?.cancel();
      guard?.finish();
    }

    void register() {
      guard ??= registrar(
        agentId: agentId,
        sessionId: sessionId,
        model: model,
        turn: turn,
      );
      log?.call(
        'LLM 请求已沉默 ${requestSilenceTimeout.inSeconds} 秒（零事件）'
        '⇒ 登记为可关闭运行 ${guard!.handle}（右栏 / tool_runs 可见，关闭即取消这一跳）',
      );
      closeTick ??= Timer.periodic(pollEvery, (Timer _) {
        if (done) return;
        final LlmRequestGuard? current = guard;
        if (current == null || !current.closed) return;
        done = true;
        log?.call('LLM 请求 ${current.handle} 已被显式关闭 ⇒ 结束这一跳（取消）');
        if (!out.isClosed) {
          out.add(
            const LlmFailureEvent(
              '这一轮 LLM 请求已被显式关闭（用户 / 插件 / agent）',
              cancelled: true,
            ),
          );
        }
        unawaited(sub?.cancel());
        settle();
        if (!out.isClosed) unawaited(out.close());
      });
    }

    out.onListen = () {
      silenceTick = Timer.periodic(tickEvery, (Timer _) {
        if (done || guard != null) return;
        final int now = DateTime.now().millisecondsSinceEpoch;
        if (now - lastEventMs >= requestSilenceTimeout.inMilliseconds) {
          register();
        }
      });
      sub = source.listen(
        (LlmStreamEvent event) {
          if (done) return;
          lastEventMs = DateTime.now().millisecondsSinceEpoch;
          if (!out.isClosed) out.add(event);
        },
        onError: (Object error, StackTrace stack) {
          if (done || out.isClosed) return;
          out.addError(error, stack);
        },
        onDone: () {
          if (done) return;
          done = true;
          settle();
          if (!out.isClosed) unawaited(out.close());
        },
        cancelOnError: false,
      );
    };
    out.onCancel = () async {
      done = true;
      settle();
      await sub?.cancel();
    };
    return out.stream;
  }

  /// 执行一次工具调用，带**看门狗**（用户 2026-10-03：「批收敛兜底」那一条）。
  ///
  /// 为什么需要：工具**没有静态上限**（本地活性 = 进程存活，SSH 侧 = 心跳），一条不返回的
  /// 调用会让整个批永不结束；而批中途进来的消息一律**推迟到批结果之后**（这是**保留**的
  /// 语义，不切开批、不让消息插队）⇒ 会话就此"消息只能进不能出"，且此前**一行日志都没有**。
  ///
  /// 看门狗只做两件事，**都不改语义**：
  /// 1. **留痕**：每 [toolWatchdogInterval] 记一行"已等待 N 秒"（连着叫它可见、可诊断）；
  /// 2. **对账**：问一次 [toolResultProbe] —— 存储里若已有这次调用（`toolCallId` 命中）的
  ///    **真实结果**，就采用它让批收尾（**绝不注入合成结果**）；探针为 null / 返回 null
  ///    ⇒ **继续等**，直到工具自己返回、或被**显式取消**（用户右栏 / 插件 `tool.close` /
  ///    agent `tool_runs action=close` —— 关闭会让在途调用收敛，本 await 随之正常返回）。
  Future<ToolOutcome> _runToolWithWatchdog({
    required LlmToolCall call,
    required String toolId,
    required Map<String, dynamic> arguments,
    required String agentId,
    required String sessionId,
    required bool Function() isCancelled,
  }) async {
    final Future<ToolOutcome> pending = toolRunner.run(
      ToolInvocation(
        id: toolId,
        name: call.name,
        arguments: arguments,
        rawArguments: call.arguments,
        agentId: agentId,
        sessionId: sessionId,
      ),
      isCancelled: isCancelled,
    );
    // 对账命中的那一份（真实结果）；非 null 即让竞速收尾。
    String? reconciled;
    final Completer<void> reconciledDone = Completer<void>();
    int waitedSeconds = 0;
    final Duration interval = toolWatchdogInterval;
    final Timer timer = Timer.periodic(interval, (Timer _) {
      waitedSeconds += interval.inSeconds;
      final String waited = waitedSeconds <= 0
          ? interval.inMilliseconds.toString()
          : waitedSeconds.toString();
      final ToolResultProbe? probe = toolResultProbe;
      if (probe == null) {
        log?.call(
          '工具 ${call.name} 已等待 $waited 秒仍未返回'
          '（没有对账探针；可由 tool_runs / 右栏查看并显式关闭）',
        );
        return;
      }
      unawaited(() async {
        try {
          final String? stored = await probe(
            agentId: agentId,
            sessionId: sessionId,
            toolCallId: call.id,
          );
          if (stored == null) {
            log?.call(
              '工具 ${call.name} 已等待 $waited 秒仍未返回'
              '（存储里还没有它的结果 ⇒ 继续等显式取消）',
            );
            return;
          }
          log?.call(
            '工具 ${call.name} 已等待 $waited 秒仍未返回，'
            '但存储里已有它的结果 ⇒ 对账采用（真实结果，批收尾）',
          );
          reconciled = stored;
          if (!reconciledDone.isCompleted) reconciledDone.complete();
        } catch (error) {
          log?.call('工具结果对账失败（忽略，继续等）：$error');
        }
      }());
    });
    try {
      return await Future.any(<Future<ToolOutcome>>[
        pending,
        reconciledDone.future.then(
          (_) => ToolOutcome(reconciled ?? '', isError: false),
        ),
      ]);
    } finally {
      timer.cancel();
      if (!reconciledDone.isCompleted) reconciledDone.complete();
      // 工具最终返回时（多半是被显式关闭之后）结果照旧走正常路径；
      // 这里兜住它的异常，避免变成无人处理的错误。
      unawaited(pending.then<void>((ToolOutcome _) {}, onError: (Object _) {}));
    }
  }

  Map<String, dynamic> _usage({
    required int promptTokens,
    required int completionTokens,
    int cachedTokens = 0,
    bool estimated = false,
    int trimmed = 0,
  }) => agentUsageMap(
    promptTokens: promptTokens,
    completionTokens: completionTokens,
    maxTokens: maxSeqlen > 0 ? maxSeqlen : CoreSettings.fallbackMaxSeqlen,
    cachedTokens: cachedTokens,
    estimated: estimated,
    trimmedMessages: trimmed,
  );

  /// **逐调用**读数的内部载体（见 [callUsageKey]）：只用来落 `usage.jsonl`。
  ///
  /// 口径与 [_usage]（前端进度条口径）刻意不同：这里是"这一次调用花了多少"，
  /// 不累计、不带 `max_tokens`（那是模型属性不是本次用量）。
  /// [cachedTokens] 为 0 或缺省 ⇒ **不写键**（端点没给这个字段，绝不编造 0）。
  /// [pluginHandled] = 这一跳是被插件**整体接管**的（`llm.handle`）：引擎据此把
  /// 账目归到 `source=plugin`，而不是 `turn`。**只有会话知道这件事**（接管是它这
  /// 一层发生的），所以标记必须由这里随读数一起交出去。
  Map<String, dynamic> _callUsage({
    required int promptTokens,
    required int completionTokens,
    required bool estimated,
    required int durationMs,
    int? cachedTokens,
    bool pluginHandled = false,
    int builtinToolCalls = 0,
  }) => <String, dynamic>{
    'prompt_tokens': promptTokens,
    if (cachedTokens != null && cachedTokens > 0) 'cached_tokens': cachedTokens,
    'completion_tokens': completionTokens,
    'estimated': estimated,
    'duration_ms': durationMs,
    if (pluginHandled) 'plugin': true,
    // 加法键：0 次（绝大多数请求）**不写这个键**，读数形状与改动前逐字一致。
    if (builtinToolCalls > 0) 'builtin_tool_calls': builtinToolCalls,
  };

  /// 工具循环内压缩（Q1-③）：把重建后的基础上下文取回来。
  ///
  /// 压缩改的是存储里的水位线与摘要，在途的 working 列表不重新装配就等于没压，
  /// 所以这里必须拿到**引擎重新装配过**的上下文，而不是一个布尔值。
  Future<List<LlmMessage>?> _compactBeforeTurn({required bool force}) async {
    final Future<List<LlmMessage>?> Function({required bool force})? hook =
        compactContext;
    if (hook == null) return null;
    return hook(force: force);
  }

  /// 工具读到的图像 → 内联内容块（Responses 的 `function_call_output.output`）。
  ///
  /// 与 [toolImageMessages] 的区别：这里返回的是**内容块**，由调用方挂到对应
  /// tool 结果项上；解析失败（上传走不通 / 网络错）时退回内联 data URL，手里
  /// 既然有字节就不让模型少看一张图。
  Future<List<LlmContentPart>> _toolMediaParts({
    required List<ToolImagePayload> images,
    required List<ToolMediaPayload> media,
    List<ToolMediaPayload>? undelivered,
  }) async {
    if (images.isEmpty && media.isEmpty) return const <LlmContentPart>[];
    final List<LlmContentPart> parts = <LlmContentPart>[];
    final ToolImageResolver? imageResolver = imagesFor;
    for (final ToolImagePayload image in images) {
      if (imageResolver != null) {
        try {
          final List<LlmContentPart> got = await imageResolver(image.path);
          if (got.isNotEmpty) {
            parts.addAll(got);
            continue;
          }
        } catch (error) {
          log?.call('工具读到的图像没能上传（${image.path}），改内联：$error');
        }
      }
      parts.add(LlmContentPart.imageUrl(image.dataUrl));
    }
    final ToolMediaResolver? mediaResolver = mediaFor;
    for (final ToolMediaPayload item in media) {
      if (mediaResolver != null) {
        try {
          final String? fileId = await mediaResolver(item);
          if (fileId != null && fileId.trim().isNotEmpty) {
            parts.add(LlmContentPart.file(fileId.trim()));
            continue;
          }
        } catch (error) {
          log?.call('工具读到的媒体没能上传（${item.path}）：$error');
        }
      }
      // 媒体没有内联回退：拿不到 file_id 就交给调用方**如实说明**。
      undelivered?.add(item);
    }
    return parts;
  }

  /// 超长工具结果门控（Q1-②）：返回**送给模型的那一份**。
  Future<String> _gateResult(String toolName, String text) async {
    final ToolResultGate? gate = resultGate;
    if (gate == null) return text;
    return gate.apply(toolName, text);
  }

  static Map<String, dynamic> _parseArguments(String raw) {
    final String text = raw.trim();
    if (text.isEmpty) return <String, dynamic>{};
    try {
      final Object? decoded = jsonDecode(text);
      if (decoded is Map<String, dynamic>) return decoded;
      if (decoded is Map) {
        return decoded.map((dynamic k, dynamic v) => MapEntry('$k', v));
      }
      return <String, dynamic>{'value': decoded};
    } catch (_) {
      return <String, dynamic>{};
    }
  }

  /// 把上下文裁到预算内（**预算硬裁**；实现在 [fitContextToBudget]）。
  List<LlmMessage> _fitContext(
    List<LlmMessage> messages, {
    required void Function(int dropped) onTrimmed,
  }) => fitContextToBudget(
    messages,
    maxSeqlen: maxSeqlen,
    maxOutputTokens: maxOutputTokens,
    tokenScale: tokenScale,
    onTrimmed: onTrimmed,
  );
}

/// **Responses 的 `previous_response_id` 链**（跨轮存续，由引擎持有）。
///
/// 不变量：`responseId` 非空时，服务端上下文 == 本地前 [coveredCount] 条消息。
/// 每次发请求前用 [matches] 校验这段前缀是否还与上次逐字同源；压缩 / handover /
/// 历史修复 / 换模型 / 回退 chat 都会让它失配，会话随即发全量并清空链。
///
/// 只存计数与指纹，**不存消息副本**：长会话（几十万 token）不该为了增量传输
/// 再复制一份历史。
class ResponseChain {
  ResponseChain({required this.modelKey});

  /// 模型 + 端点身份（`modelId|baseUrl`）：换一个就重开链。
  final String modelKey;

  /// 上一次成功响应的 id（空 = 当前没有可用链）。
  String responseId = '';

  /// 服务端已经看到的本地消息条数（`messages[0..coveredCount)`）。
  int coveredCount = 0;

  /// 上述前缀的指纹（[chainFingerprint]）。
  int prefixHash = 0;

  /// 端点是否支持这种增量（遇到"不支持该参数"会置 false，本轮进程内不再试）。
  bool available = true;

  bool get active => available && responseId.isNotEmpty;

  /// 本地前 [coveredCount] 条是否仍与上次发出的逐字同源。
  bool matches(List<LlmMessage> messages) {
    if (!active || coveredCount <= 0) return false;
    if (messages.length < coveredCount) return false;
    return chainFingerprint(messages, coveredCount) == prefixHash;
  }

  /// 记下"服务端已经看到前 [count] 条本地消息"。
  void checkpoint(
    List<LlmMessage> messages,
    int count, {
    required String responseId,
  }) {
    final String id = responseId.trim();
    if (!available || id.isEmpty || count <= 0) {
      clear();
      return;
    }
    final int covered = count > messages.length ? messages.length : count;
    this.responseId = id;
    coveredCount = covered;
    prefixHash = chainFingerprint(messages, covered);
  }

  /// 清掉链（下次发全量），但保留 [available]（可能只是过期，值得再试）。
  void clear() {
    responseId = '';
    coveredCount = 0;
    prefixHash = 0;
  }

  /// 端点明确不支持该参数：**本会话**内不再尝试增量。
  ///
  /// 粒度＝一个 [ResponseChain] 实例。引擎按 `agentId|sessionId` 存实例
  /// （见 `LlmAgentEngine._responseChains`），所以停用**只影响本会话**：
  /// 别的会话（含之后新建的）拿到的是一条全新的链，`available` 重新从 true 开始，
  /// 于是每个会话都会**在开始时试一次**增量。
  ///
  /// 这个粒度是刻意的（2026-12-13 用户拍板）：一次被拒只花一次 400 往返
  /// （被拒请求不产生 usage），却让"端点将来支持了 / 换了原生 Responses 模型"
  /// 能立刻被新会话用上——不做进程级永久停用，也不每跳都试。
  void disable() {
    available = false;
    clear();
  }
}

/// 对前 [count] 条消息做**内容指纹**（逐字序列化后取哈希）。
///
/// 只用 `toWire()`（chat 形态）：它已经覆盖正文、工具调用参数、图像块与
/// `reasoning_content`；`reasoningItems` 不进线协议、也不参与这里——
/// 漏掉它最多让一次链失效后走全量，不会造成"服务端多记一段"的错误。
int chainFingerprint(List<LlmMessage> messages, int count) {
  final StringBuffer buffer = StringBuffer();
  final int end = count > messages.length ? messages.length : count;
  for (int i = 0; i < end; i++) {
    buffer.write(jsonEncode(messages[i].toWire()));
    buffer.write('\u0000');
  }
  final String serialized = buffer.toString();
  return Object.hash(serialized, serialized.length);
}


/// 把上下文裁到预算内（**预算硬裁**）。
///
/// 预算 = `maxSeqlen − 期望输出 − 512` 余量。裁剪**只在 user 消息边界**进行，
/// 因此绝不会把 assistant 的 tool_calls 与其 tool 结果拆散（那会让端点直接报 400）。
/// system 与最后一轮永不裁剪；找不到下一个 user 边界就停手，宁可让端点去报超长。
///
/// **为什么是顶层函数而不是 `LlmSession` 的私有方法**：引擎拼"压缩可复用前缀"
/// （`LlmAgentEngine.wireRequestFor`）时必须过**同一份**修剪——只有"引擎会给的那份"
/// 与"真会发出去的那份"逐字一致，压缩插件的 `llm.call` 才可能命中端点前缀缓存、
/// 也才不会把已经被裁掉的内容再喂给总结模型。
List<LlmMessage> fitContextToBudget(
  List<LlmMessage> messages, {
  required int maxSeqlen,
  required int? maxOutputTokens,
  required double tokenScale,
  void Function(int dropped)? onTrimmed,
}) {
  final int budget = maxSeqlen - (maxOutputTokens ?? 4096) - 512;
  if (budget <= 0 || messages.isEmpty) return messages;
  int total = messages.fold<int>(
    0,
    (int sum, LlmMessage m) => sum + m.estimatedTokens(scale: tokenScale),
  );
  if (total <= budget) return messages;

  final List<LlmMessage> result = List<LlmMessage>.of(messages);
  final int head = result.first.role == LlmRole.system && result.length > 1
      ? 1
      : 0;
  int dropped = 0;
  while (total > budget) {
    int boundary = -1;
    for (int i = head + 1; i < result.length; i++) {
      if (result[i].role == LlmRole.user) {
        boundary = i;
        break;
      }
    }
    if (boundary < 0) break;
    for (int i = head; i < boundary; i++) {
      total -= result[i].estimatedTokens(scale: tokenScale);
    }
    dropped += boundary - head;
    result.removeRange(head, boundary);
  }
  if (dropped > 0) onTrimmed?.call(dropped);
  return result;
}

/// 工具调用增量拼接缓冲：同一 index 的 id/name 只取首次出现的非空值，
/// arguments 按到达顺序拼接（端点会把 JSON 字符串切成任意片段）。
class _ToolCallDraft {
  String id = '';
  String name = '';
  final StringBuffer arguments = StringBuffer();

  void accept(LlmToolCallDelta delta) {
    if (delta.id != null && delta.id!.isNotEmpty && id.isEmpty) {
      id = delta.id!;
    }
    if (delta.name != null && delta.name!.isNotEmpty && name.isEmpty) {
      name = delta.name!;
    }
    if (delta.argumentsDelta.isNotEmpty) {
      arguments.write(delta.argumentsDelta);
    }
  }
}
