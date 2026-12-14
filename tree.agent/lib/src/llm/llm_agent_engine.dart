import 'dart:convert';

import '../workspace/workspace_io.dart';

import '../agent/agent_engine.dart';
import '../agent/attachment_prompt.dart';
import '../agent/tool_result_repair.dart';
import '../settings/domain_settings.dart';
import '../store/usage_log.dart';
import '../tool/tool_runner.dart';
import 'chain_unsupported_mark.dart';
import 'llm_invoker.dart';
import 'llm_relay.dart';
import 'llm_session.dart';
import 'llm_transport.dart';
import 'llm_transport_factory.dart';
import 'llm_types.dart';
import 'vision_files.dart';

/// 按 model_id 解析模型配置（由调用方提供：设置/模型池）。
typedef ModelResolver = CoreModelConfig? Function(String modelId);

/// 传输层工厂（测试注入假传输；生产走 [HttpSseTransport]）。
typedef TransportFactory = LlmTransport Function(CoreModelConfig config);

/// 工具循环内压缩钩子（Q1-③）。
///
/// 返回**重建后的运行上下文**（摘要 / 水位线 / 历史都已刷新），null = 这次没压。
/// 为什么返回上下文而不是布尔值：压缩改的是存储里的摘要与水位线，只回一个"压过了"
/// 引擎没法重新装配请求，那等于没压。
typedef ToolTurnCompactor = Future<AgentRunContext?> Function(
  String agentId,
  String sessionId, {
  required bool force,
});

/// 「系统提示词构造过程」的中转点钩子（中转站点位 `system.relay.prompt.system`）。
///
/// [defaultPrompt] = 内置拼装结果（`workspace_prompt.systemPromptWithWorkspace`）。
/// 返回 null = 用默认；返回字符串 = **整体替换**（空串 = 明确要求不带系统提示词）；
/// 抛异常 = 用默认（fail-open）。
///
/// 为什么在这里拦而不是改 `systemPromptWithWorkspace`：那是**同步**函数，改成
/// `Future` 会牵连同步的 token 估算（`CompactionService.estimateContextTokens`）；
/// 而 `_buildMessages` 本来就是异步的，且"每轮生成"与"压缩后重建"两条路径都经过它。
typedef SystemPromptRelayHook =
    Future<String?> Function({
      required AgentRunContext context,
      required String defaultPrompt,
    });

/// 真实 LLM 引擎：把"存储里的会话历史 + agent 配置"翻译成 LLM 请求，
/// 交给 [LlmSession] 跑工具循环，产出 [AgentEvent]。
///
/// 职责：
/// 1. **模型解析**：按 `model_id` 找到 base_url / api_key / 上下文长度；
///    未配置时给出**可操作**的中文报错（而不是一句"失败"）；
/// 2. **历史翻译**：`CoreMessageRef` → `LlmMessage`，其中
///    - 推理（thinking）消息**不回灌**（避免把思考内容当成对话上下文）；
///    - 连续的 tool 消息合并成"一条 assistant 的多个 tool_calls + 多条 tool 结果"，
///      保证 tool_calls 与 tool 结果严格配对（否则端点直接 400）；
///    - 结果缺失的工具调用补一句占位结果（例如上一轮生成中途崩了）；
/// 3. **超长工具结果门控**（Q1-②）：历史里的超大结果在翻译时同样过一遍门控，
///    与工具循环共用同一个 [ToolResultGate]；
/// 4. **token_scale 学习**（Q1-①）：端点回真实 usage 时，把该模型的
///    字符/token 比例刷新回 `models/<id>.yaml`（无 usage 的端点只读不写）；
/// 5. **传输缓存**：同一 (base_url, api_key) 复用 HttpClient，避免每次请求建连。
class LlmAgentEngine implements AgentEngine {
  LlmAgentEngine({
    required this.resolveModel,
    this.toolRunner = const EmptyToolRunner(),
    this.transportFactory,
    this.agentOverrides,
    this.sessionStatusText,
    this.resultRedirectWriter,
    this.visionResolver,
    this.mediaResolver,
    this.awaitReady,
    this.usageLog,
    this.llmRelay,
    this.invokerFactory,
    this.chainMarkFor,
    this.declaredEffortsFor,
    this.log,
  });

  /// 模型配置解析器。
  final ModelResolver resolveModel;

  /// 工具执行器（M4 接入真实实现）。
  final ToolRunner toolRunner;

  /// 传输层工厂；为空时用 [HttpSseTransport] 并按 (base_url, api_key) 缓存。
  final TransportFactory? transportFactory;

  /// 图像附件的 `file_id` 解析器（`if_vision` 的**唯一**实现入口）。
  ///
  /// 为空时永不外发图片字节：即便模型配了 `if_vision=true`，请求里也只有附件的
  /// 路径文本（安全默认——没接线就不上传）。生产接线见 `tree_core_cli`。
  final VisionFileResolver? visionResolver;

  /// 音频 / 视频的 `file_id` 解析器（`if_audio` / `if_video` 的**唯一**实现入口）。
  ///
  /// 为空时永不外发媒体字节：即便模型配了 `if_audio` / `if_video`，请求里也只有
  /// 路径文本（安全默认）。生产接线见 `agent_runtime.dart`。
  final MediaFileResolver? mediaResolver;

  /// 成员级模型参数覆盖（M5b）：按 agentId 取覆盖并叠加到解析出的模型配置上。
  ///
  /// 为什么不放在 `resolveModel` 里：解析器只认识 model_id，而覆盖是**成员**属性。
  final Map<String, Object?> Function(String agentId)? agentOverrides;

  /// 每次工具结果前拼上的会话状态（todo + 已选 Spec）；null = 不拼。
  final String Function(String agentId, String sessionId)? sessionStatusText;

  /// 超长工具结果的重定向写入器（Q1-②）。
  ///
  /// 为空时按 [toolRunner] 自动取工作空间 IO（见 [_workspaceWriter]）；显式注入可
  /// 换用别的通道（例如文件服务），签名里的 agentId 由引擎绑定。
  final ResultRedirectWriter? resultRedirectWriter;

  /// 工具循环内压缩钩子（Q1-③）：由会话层（ConversationService）接线。
  ///
  /// 为什么是可写字段而不是构造参数：会话服务由核心进程构造、引擎由调用方（CLI）
  /// 构造，两边在构造期互不可见；留一个显式接线点，谁先建好谁接上。
  ToolTurnCompactor? toolTurnCompactor;

  /// **轮边界整体替换上下文**（handover）的接线点。
  ///
  /// 与 [toolTurnCompactor] 同范式（可写字段，由会话层接线）；区别是它要求
  /// **丢掉本轮在途轨迹**（handover 语义），由 LlmSession 清空 `inFlight`。
  /// 返回 null = 这次没有待生效的 handover。
  Future<List<LlmMessage>?> Function(String agentId, String sessionId)?
  contextReplacer;

  /// **自动修复落点**（用户 2026-10-03 口径：「在引擎的把关处，失败时自动修复」）。
  ///
  /// 与 [toolTurnCompactor] 同范式：可写字段，由会话层（`CoreServer` 构造时）接线——
  /// 引擎不认识存储层，只认识"把这段失败信息写回那张卡"这个签名（[ToolResultRepair]）。
  /// 为空 = 老行为（只在**送模型那份**补一句临时占位，落库那份保持为空）。
  ToolResultRepair? toolResultRepair;

  /// 工具结果的**探针**（见 `ToolResultProbe`）：会话用它在对账时读**已落库的真实结果**，
  /// 让"工具久不返回但结果其实已经在存储里"的批收尾。null = 只留痕、继续等显式取消。
  ToolResultProbe? toolResultProbe;

  /// 「运行中的 LLM 请求」的登记落点（见 `LlmRequestRegistrar`）：
  /// 沉默 N 秒（零事件）后登记成可关闭的运行；被显式关闭 ⇒ 这一跳以取消收尾。
  LlmRequestRegistrar? llmRequestRegistrar;

  /// **「LLM 处理」接管钩子**（中转站点位 `system.relay.llm.handle`）；null = 未接线。
  ///
  /// 与 [toolTurnCompactor] 同范式：可写字段，由接线方（`CoreServer._wirePluginStations`）
  /// 在拿到 PluginBus 之后赋值——引擎与 [LlmSession] 都不认识插件总线。
  LlmTurnHandler? llmTurnHandler;

  /// **整轮 tool loop 接管钩子**（中转站点位 `system.relay.loop.run`，阶段 8）；null = 未接线。
  ///
  /// 与 [llmTurnHandler] 同一个接线范式（可写字段，由 `CoreServer._wirePluginRelayPoints`
  /// 在拿到总线之后赋值；引擎与 [LlmSession] 都不认识插件总线），但分流发生在
  /// **进入会话之前**：接管成立就这一轮不再跑内置的跳循环。
  AgentLoopHandler? loopTurnHandler;

  /// **「投入 LLM 前」请求改写钩子**（中转站点位 `system.relay.llm.request`）。
  LlmRequestRewriter? llmRequestRewriter;

  /// **「系统提示词构造过程」钩子**（中转站点位 `system.relay.prompt.system`）。
  SystemPromptRelayHook? systemPromptRelay;

  /// **LLM 三步中转点**（AC-4，本插件自建）；null = 未接线（三步全走内置）。
  LlmRelayHook? llmRelay;

  /// **LLM 调用边界工厂**（AC-6）：每次请求用解析好的传输构造 [LlmInvoker]；
  /// null = 默认 [TransportLlmInvoker]（请求字节与接线前完全一致）。
  final LlmInvoker Function(LlmTransport transport)? invokerFactory;

  /// 外设就绪闸门（可选）：**每轮生成前**在这里有界地等一下 MCP/插件预热。
  ///
  /// 为什么要它：为了让界面秒开，核心进程把 `mcp.refresh()` / `plugins.start()`
  /// 搬出了握手路径、改成握手之后并行预热（见 tree_core_cli 与
  /// server/boot_warmup.dart）。但**工具表**是从插件/MCP 现取的
  /// （`toolRunner.specsFor`），若某一轮在预热完成前就开始，那一轮就会**悄悄**
  /// 少掉这些工具。这里等一手即可保住旧行为：正常预热在百毫秒级完成 ⇒ 等待几乎
  /// 为零；外设真慢 ⇒ 闸门自带预算（CLI 传的是预热 future 本身），不会拖住对话。
  final Future<void> Function()? awaitReady;

  /// 可读日志。
  final void Function(String message)? log;

  /// **逐调用用量账本**（`<会话目录>/usage.jsonl`）；null = 不落账。
  ///
  /// 为什么落在这里而不是会话层：引擎是**唯一**同时知道"这是这一轮的第几跳、
  /// 耗时多少、端点给没给 usage"的地方（工具循环在 [LlmSession] 里），而会话层
  /// 只收到剥好内部键的公开 usage（那是"全轮累计"的前端口径，做不了逐调用账）。
  /// 写失败只落在 [UsageLog.lastError]，绝不打断生成。
  ///
  /// 接线一行：`LlmAgentEngine(..., usageLog: UsageLog(paths))`。
  final UsageLog? usageLog;

  final Map<String, LlmTransport> _transports = <String, LlmTransport>{};

  /// 「该 agent×会话 的该 modelKey 已确认不支持增量链」的**落盘标记**解析器。
  ///
  /// 为空时退化为纯内存判定（单测 / 不接线场景）：重启后标记丢失，会再试一次。
  /// 生产接线见 `agent_runtime.dart`（指向 `<data>/<agent>/<session>/chain_unsupported.json`）。
  ///
  /// 为什么要落盘：见 [ChainUnsupportedMark] 的类注释——"会话内首次试"成本极低，
  /// 而"重启后带着百万字符续跑再试"成本极高（实测 1,422,035 字符那次）。
  final ChainUnsupportedMark? Function(String agentId, String sessionId)? chainMarkFor;

  /// **端点声明的思考档位**（空 = 未声明，不做裁剪）。
  ///
  /// 为什么是回调而不是直接读盘：引擎不持有 `AgentDataPaths`（它是纯协议层），
  /// 而缓存在 `config/provider_models/*.json` 与 `config/model_meta.json`。
  /// 接线方（`agent_runtime`）把 `declaredEffortsFor(paths, config)` 传进来即可。
  ///
  /// 为空时 = 永不裁剪：请求体与改造前**逐字节一致**（零变化路径）。
  final List<String> Function(CoreModelConfig config)? declaredEffortsFor;

  /// 每个 **agent×会话** 的工具表快照（C6-b）。
  ///
  /// 工具表是请求前缀的一部分（`tools` 数组变了，端点缓存从第 0 个 token 起失效），
  /// 因此不能每轮重建。失效信号只有四类：工具贡献变化、MCP/工具插件上下线、
  /// agent 工作空间模式变化、显式 `agent.tools.refresh`——前两类在本插件里都表现
  /// 为"贡献表变了"（[invalidateAllToolSnapshots]），后两类走
  /// [invalidateToolSnapshots]。
  final Map<String, List<ToolSpec>> _toolSnapshots = <String, List<ToolSpec>>{};

  /// **Responses 增量上下文链**：`agentId|sessionId` → 链状态。
  ///
  /// 会话对象每轮新建，链必须活在这里才能跨轮续上。存的是计数与指纹
  /// （见 `ResponseChain`），不复制历史；上限 256，超出按最老插入顺序淘汰。
  ///
  /// **键的粒度就是试错粒度**（2026-12-13 用户拍板，勿改成进程级全局状态）：
  /// 端点是否支持 `previous_response_id` 会被判在 `ResponseChain.disable()` 上，
  /// 而 `available` 是**实例**字段 ⇒ 一次失败只停用**这一个会话**。
  /// 这样每个会话都会在开始时花一次 400 往返试一下增量：
  /// 试成了就省 token（只发增量），试不成也只亏那一次（被拒请求不产生 usage）。
  /// 若改成进程级停用，"端点后来变支持了"或"换到原生 Responses 模型"就得重启
  /// 才生效；若每跳都试，则会每跳白撞一次 400 并让那一半的输入翻倍（见已知问题 #75）。
  final Map<String, ResponseChain> _responseChains = <String, ResponseChain>{};

  void _trimResponseChains() {
    while (_responseChains.length > 256) {
      _responseChains.remove(_responseChains.keys.first);
    }
  }

  static String _toolSnapshotKey(String agentId, String sessionId) =>
      '$agentId|$sessionId';

  /// 取（必要时建）该会话的工具表快照。
  List<ToolSpec> _toolSpecsFor(AgentRunContext context) =>
      _toolSnapshots.putIfAbsent(
        _toolSnapshotKey(context.agentId, context.sessionId),
        () => toolRunner.specsFor(
          agentId: context.agentId,
          sessionId: context.sessionId,
        ),
      );

  /// 失效某 agent 的工具表快照（[sessionId] 为空 = 它的全部会话）。
  void invalidateToolSnapshots(String agentId, {String? sessionId}) {
    if (sessionId != null) {
      _toolSnapshots.remove(_toolSnapshotKey(agentId, sessionId));
      return;
    }
    final String prefix = '$agentId|';
    _toolSnapshots.removeWhere((String key, _) => key.startsWith(prefix));
  }

  /// 失效全部工具表快照（工具贡献表 / MCP / 工具插件集合发生变化时调用）。
  void invalidateAllToolSnapshots() => _toolSnapshots.clear();

  /// 自检读数：当前钉住的会话快照数。
  int get toolSnapshotCount => _toolSnapshots.length;

  @override
  Stream<AgentEvent> run(
    AgentRunContext context, {
    required bool Function() isCancelled,
  }) async* {
    final CoreModelConfig? resolved = resolveModel(context.modelId);
    final CoreModelConfig? config = resolved?.withOverrides(
      agentOverrides?.call(context.agentId) ?? const <String, Object?>{},
    );
    if (config == null) {
      yield AgentError(
        context.modelId.isEmpty
            ? '该 agent 尚未指定模型：请在右栏「模型信息」选择模型，'
                  '或在「设置 → 自定义模型」中新增模型'
            : '模型配置不存在：${context.modelId}（可能已被删除，请重新指定）',
      );
      yield const AgentDone();
      return;
    }
    if (config.effectiveBaseUrl.isEmpty || config.effectiveApiKey.isEmpty) {
      yield AgentError(
        '模型「${config.name.isEmpty ? config.modelId : config.name}」缺少 '
        'base_url 或 api_key：请到「设置 → 自定义模型」补全',
      );
      yield const AgentDone();
      return;
    }

    /// 「这个模型是思考模型吗」：**模型级**配置（agent 覆盖只决定"要不要回传思考
    /// 正文"）。思考模型的端点在带 tools 的请求里要求每条 assistant 带
    /// `reasoning_content` 键——没有正文时给**空串**（实测见
    /// [LlmMessage.thinkingTurn]）。
    final bool thinkingModel = resolved?.thinking ?? config.thinking;
    // Responses 的工具结果可以直接携带图像 / 文件（function_call_output.output），
    // chat 只能收文本——是否需要"批结束后补一条 user 图像消息"由它分流。
    final bool inlineToolMedia =
        config.protocol == kModelProtocolResponses;
    // Responses 增量上下文（`previous_response_id`）：只有模型显式开了
    // `if_response_chain` 才启用；换模型 / 非 responses 协议一律清掉旧链。
    final String chainKey = '${context.agentId}|${context.sessionId}';
    ResponseChain? responseChain;
    if (config.protocol == kModelProtocolResponses && config.ifResponseChain) {
      final String modelKey = '${config.modelId}|${config.effectiveBaseUrl}';
      ResponseChain? existing = _responseChains[chainKey];
      if (existing == null || existing.modelKey != modelKey) {
        existing = ResponseChain(modelKey: modelKey);
        // **重启后不试**（2026-12-13 用户拍板）：若这个会话此前已确认"这个
        // modelKey 不支持增量"，重启后应当**直接发全量**，而不是带着可能上百万
        // 字符的上下文再撞一次 400（实测重启后首跳 1,422,035 字符）。
        // 标记按 modelKey 比对：换到原生 Responses 模型就重新获得试错机会。
        final ChainUnsupportedMark? mark = chainMarkFor?.call(
          context.agentId,
          context.sessionId,
        );
        if (mark != null && mark.matchesModelKey(modelKey)) {
          existing.disable();
          log?.call(
            '增量链此前已被该端点拒绝（落盘标记命中），本会话直接发全量：'
            'agent=${context.agentId} session=${context.sessionId} modelKey=$modelKey',
          );
        }
        _responseChains[chainKey] = existing;
        _trimResponseChains();
      }
      responseChain = existing;
    } else {
      _responseChains.remove(chainKey);
    }
    // 音频 / 视频：只有模型显式声明了对应能力位、且解析器已接线时才尝试上传。
    // 关着的时候连字节都不读（`mediaFor` = null），请求体与改动前逐字一致。
    final ToolMediaResolver? mediaFor =
        (config.ifAudio || config.ifVideo) && mediaResolver != null
        ? (ToolMediaPayload media) async {
            final bool enabled = media.kind == 'audio'
                ? config.ifAudio
                : config.ifVideo;
            if (!enabled) return null;
            return mediaResolver!.resolveFileId(
              config: config,
              agentId: context.agentId,
              path: media.path,
              mime: media.mime,
            );
          }
        : null;

    // 外设就绪闸门：把「本轮工具表是否已包含插件/MCP 工具」的时序问题收在这里
    // （见 [awaitReady] 的文档）。闸门自带预算，且任何异常都不该拦住这一轮。
    final Future<void> Function()? ready = awaitReady;
    if (ready != null) {
      try {
        await ready();
      } catch (error) {
        log?.call('外设就绪闸门异常（已忽略，照常生成）：$error');
      }
    }

    // 门控实例与一次 run 同生命周期：历史翻译与工具循环共用它，重定向序号才连续。
    final ToolResultGate gate = ToolResultGate(
      agentId: context.agentId,
      tokenScale: config.tokenScale,
      writer: resultRedirectWriter ?? _workspaceWriter(),
      log: log,
    );
    final List<LlmMessage> messages = await _buildMessages(
      context,
      gate,
      config: config,
      // 视觉链路只在模型配了 `if_vision` 时启用；关着的时候连"要不要上传"都不
      // 判断，请求体与改动前**逐字一致**（见 llm_types.dart 的 LlmMessage.toWire）
      vision: config.ifVision ? visionResolver : null,
      // 媒体（音频 / 视频）同理：没有对应能力位就完全不碰工作空间字节。
      media: (config.ifAudio || config.ifVideo) ? mediaResolver : null,
      passBackReasoning: config.thinking,
      // 「思考模型」是**模型自己的属性**（不受 agent 级「回传思考」覆盖影响）：
      // 端点要的是"这条 assistant 带 reasoning_content 键"，与"要不要重发思考正文"
      // 是两件事（实测表见 LlmMessage.thinkingTurn）。
      thinkingTurn: thinkingModel,
      inlineToolMedia: inlineToolMedia,
    );
    // 这一轮能用的工具表：**内置与接管者必须拿到同一份**（否则插件看到的工具与世界
    // 不一致，而这份表同时决定缓存前缀）。按 `agentId|sessionId` 钉住快照（C6-b）：
    // 没有失效信号就不重建，否则"快照"退化成每轮缓存、前缀照样每轮失效。
    final List<ToolSpec> toolSpecs = _toolSpecsFor(context);
    // **整轮接管**（中转站点位 `system.relay.loop.run`，阶段 8）：上下文已由核心装配完，
    // 在进入内置 LlmSession 之前先问一次。回 null（未接线 / 未接管 / 非法回包）⇒
    // 下面的内置路径逐字不变。接管者只决定**循环形状**；落库、上行帧、用量账本、
    // 取消与工具执行都仍在核心这一侧（写侧不可剥）。
    final AgentLoopHandler? loopHandler = loopTurnHandler;
    if (loopHandler != null) {
      final Stream<AgentEvent>? taken = await loopHandler(
        messages: messages,
        tools: toolSpecs,
        agentId: context.agentId,
        sessionId: context.sessionId,
        model: config.modelId,
        maxContextTokens: config.effectiveMaxSeqlen,
        isCancelled: isCancelled,
        isHardCancelled: context.isHardCancelled,
      );
      if (taken != null) {
        // 与内置路径共用那一手 usage 处理（账本、剥内部字段），两套写法一定会漂
        yield* _accountedEvents(
          source: taken,
          context: context,
          resolved: resolved,
          config: config,
        );
        return;
      }
    }
    final LlmTransport transport = _transportFor(config);
    final LlmSession session = LlmSession(
      transport: transport,
      // AC-6：只有显式接线时才替换调用边界；默认仍由 transport 包一层，
      // 请求对象原样传入，字节与接线前完全一致。
      invoker: invokerFactory?.call(transport),
      model: config.modelId,
      tools: toolSpecs,
      toolRunner: toolRunner,
      // 内置工具（用户 2026-12-12 拍板 B2：可声明）。
      //
      // 三件东西一起给，少一件就有一种"勾了没生效还没人解释"的形态：
      // - builtinTools / builtinToolChoice: 只在 responses 协议下进请求体（chat 没有
      //   对应形态，硬塞只会 400）。空表 ⇒ 请求体一个字节都不变（零变化路径）。
      // - builtinToolsUnsupportedNote: 协议不是 responses 而用户勾了工具时，给一句
      //   可读说明（`llm_hidden` 提示，看得到但不回灌历史），把"为什么没生效"说破。
      builtinTools: config.protocol == kModelProtocolResponses
          ? config.builtinTools
          : const <String>[],
      builtinToolChoice: config.builtinToolChoice,
      builtinToolsUnsupportedNote: config.protocol == kModelProtocolResponses
          ? ''
          : builtinToolsUnavailableNote(config.builtinTools),
      // 工具久不返回时的**对账探针**（见 ToolResultProbe）：存储里已有真实结果就采用它，
      // 让批能收尾；没有就继续等显式取消（用户 / 插件 / agent 的 tool_runs）。
      toolResultProbe: toolResultProbe,
      // 工具读到的图像（`read` 认出来的图片）走与用户附件**同一条**视觉链路：
      // 上传拿 file_id，拿不到就内联 base64；没开视觉 ⇒ 传 null，会话会替工具
      // 如实说一句「没能作为图像送进本模型」。
      imagesFor: (config.ifVision && visionResolver != null)
          ? (String path) async => (await _visionParts(
              visionResolver,
              config,
              context.agentId,
              <Map<String, dynamic>>[
                <String, dynamic>{
                  'path': path,
                  'name': path.replaceAll('\\', '/').split('/').last,
                },
              ],
            )).parts
          : null,
      // 工具读到的音频 / 视频：按模型能力位在出站时现读现传（拿 file_id 引用，
      // 不内联、不落字节）；未开启对应模态 ⇒ null，会话会如实说明。
      mediaFor: mediaFor,
      // Responses 增量链（跨轮存续；会话只负责校验与推进）。
      chain: responseChain,
      // 「已确认不支持」的落盘标记：只在 disable 那一刻写，供下次进程启动读取。
      chainMark: chainMarkFor?.call(context.agentId, context.sessionId),
      // 「运行中的 LLM 请求」登记（沉默才登记；关闭即取消这一跳）。
      llmRequestRegistrar: llmRequestRegistrar,
      maxSeqlen: config.effectiveMaxSeqlen,
      maxOutputTokens: config.maxOutputTokens > 0
          ? config.maxOutputTokens
          : null,
      reasoningEffort: config.reasoningEffort,
      // 端点声明的档位：有就按声明对齐（Moonshot 那种未声明值 400、
      // grok 那种 max 静默降级，都靠这一步避免）；没有就原样发。
      declaredEfforts: declaredEffortsFor?.call(config) ?? const <String>[],
      tokenScale: config.tokenScale,
      thinkingTurn: thinkingModel,
      inlineToolMedia: inlineToolMedia,
      resultGate: gate,
      statusText: sessionStatusText == null
          ? null
          : () => sessionStatusText!(context.agentId, context.sessionId),
      compactContext: ({required bool force}) => _rebuiltContext(
        context,
        gate,
        config: config,
        vision: config.ifVision ? visionResolver : null,
        media: (config.ifAudio || config.ifVideo) ? mediaResolver : null,
        force: force,
        // 重建上下文必须与首轮同口径：否则压一次之后思考就"消失"了
        passBackReasoning: config.thinking,
        thinkingTurn: thinkingModel,
      ),
      replaceContext: contextReplacer == null
          ? null
          : () => contextReplacer!(context.agentId, context.sessionId),
      llmHandler: llmTurnHandler,
      llmRequestRewriter: llmRequestRewriter,
      // AC-3 插入点：消息机攒下的 tip / system_message 在每次请求前补进上下文。
      pullInputs: context.pullInputs == null
          ? null
          : () => _translateInjectedInputs(
              context,
              config: config,
              vision: config.ifVision ? visionResolver : null,
            ),
      shouldTerminate: context.shouldTerminate,
      llmRelay: llmRelay,
      log: log,
    );
    // usage 事件要**过一手**：真实 usage 里夹带着"本次上下文字符数"，学习完之后
    // 必须剥掉再上行，否则内部字段会流进前端帧与落库。
    yield* _accountedEvents(
      source: session.run(
        messages: messages,
        agentId: context.agentId,
        sessionId: context.sessionId,
        isCancelled: isCancelled,
        isHardCancelled: context.isHardCancelled,
      ),
      context: context,
      resolved: resolved,
      config: config,
    );
  }

  /// 把消息机在**插入点**交出的条目翻译成端点消息（AC-3）。
  ///
  /// 只朝向模型的入站角色：`system_message` 走 `LlmRole.system`（C4，与钉住的
  /// 系统提示词分开），其余按 `user` 发；`llm_hidden` / 思考 / 工具卡不进上下文
  /// （与历史翻译同一口径）。附件说明段与视觉块也沿用同一条路径，两处口径一致。
  Future<List<LlmMessage>> _translateInjectedInputs(
    AgentRunContext context, {
    required CoreModelConfig config,
    VisionFileResolver? vision,
  }) async {
    final AgentInputBatch batch =
        context.pullInputs?.call() ?? const AgentInputBatch();
    if (batch.history.isEmpty) return const <LlmMessage>[];
    final List<LlmMessage> out = <LlmMessage>[];
    for (final CoreMessageRef ref in batch.history) {
      if (ref.llmHidden || ref.isTool || ref.isThinking) continue;
      if (ref.isSystemMessage) {
        if (ref.content.trim().isNotEmpty) {
          out.add(LlmMessage.system(ref.content));
        }
        continue;
      }
      final String baseContent = ref.isUser
          ? '${ref.modelText}${attachmentsPromptSuffix(ref.attachments)}'
          : ref.modelText;
      if (baseContent.trim().isEmpty) continue;
      final VisionPartsOutcome visionParts = ref.isUser
          ? await _visionParts(vision, config, context.agentId, ref.attachments)
          : const VisionPartsOutcome();
      out.add(
        LlmMessage(
          role: LlmRole.user,
          content: '$baseContent${visionFailureNote(visionParts.failed)}',
          contentParts: visionParts.parts,
        ),
      );
    }
    return out;
  }

  /// 一条事件流的 usage 那一手（**内置 loop 与插件接管的整轮共用同一个出口**）。
  ///
  /// 为什么只能有一处：学习 token scale、落逐调用账本、剥掉内部字段这三件事都是
  /// 对账本与上行形状负责；两处写就会漂（漂了看不出来，代价是下一轮的预算估算与
  /// 面板上的用量都错）。接管者不报 usage 时这里拿不到东西，估算与 `source=plugin`
  /// 归账仍在会话那一侧按既有口径走。
  Stream<AgentEvent> _accountedEvents({
    required Stream<AgentEvent> source,
    required AgentRunContext context,
    required CoreModelConfig? resolved,
    required CoreModelConfig config,
  }) async* {
    await for (final AgentEvent event in source) {
      if (event is AgentUsage) {
        _learnTokenScale(resolved, event.usage);
        _recordCallUsage(context, config, event.usage);
        yield AgentUsage(_publicUsage(event.usage));
        continue;
      }
      yield event;
    }
  }

  @override
  Future<void> close() async {
    for (final LlmTransport transport in _transports.values) {
      await transport.close();
    }
    _transports.clear();
    // 视觉上传器持有自己的连接池，同样要关（幂等）
    await visionResolver?.close();
  }

  LlmTransport _transportFor(CoreModelConfig config) {
    // 协议也是缓存键的一部分：同一 base_url 下 openai / responses 不能复用同一传输。
    final String key =
        '${config.protocol}|${config.effectiveBaseUrl}|${config.effectiveApiKey}';
    final LlmTransport? existing = _transports[key];
    if (existing != null) return existing;
    // 工厂创建的传输同样入缓存：close() 必须能把它关掉（否则连接池泄漏）
    final TransportFactory? factory = transportFactory;
    final LlmTransport created = factory != null
        ? factory(config)
        : createLlmTransportFor(config, log: log);
    _transports[key] = created;
    return created;
  }

  /// **把运行上下文翻译成线形消息**（供 handover 的整体替换使用）。
  ///
  /// 与 `_rebuiltContext` 的区别：不走压缩钩子，只按当前存储（含刚写的摘要与
  /// 水位线）重新装配。取不到模型配置时返回 null（调用方保持旧上下文）。
  Future<List<LlmMessage>?> buildMessagesFor(AgentRunContext context) async {
    final CoreModelConfig? resolved = resolveModel(context.modelId);
    final CoreModelConfig? config = resolved?.withOverrides(
      agentOverrides?.call(context.agentId) ?? const <String, Object?>{},
    );
    if (config == null) return null;
    if (config.effectiveBaseUrl.isEmpty || config.effectiveApiKey.isEmpty) {
      return null;
    }
    final ToolResultGate gate = ToolResultGate(
      agentId: context.agentId,
      tokenScale: config.tokenScale,
      writer: resultRedirectWriter ?? _workspaceWriter(),
      log: log,
    );
    final bool thinkingModel = resolved?.thinking ?? config.thinking;
    return _buildMessages(
      context,
      gate,
      config: config,
      vision: config.ifVision ? visionResolver : null,
      media: (config.ifAudio || config.ifVideo) ? mediaResolver : null,
      passBackReasoning: config.thinking,
      thinkingTurn: thinkingModel,
      inlineToolMedia: config.protocol == kModelProtocolResponses,
    );
  }

  /// 工具循环内压缩（Q1-③）：压完把**重建后的上下文**交回会话。
  ///
  /// 没接线（[toolTurnCompactor] 为空）或这次没压动时返回 null，会话保持原上下文。
  Future<List<LlmMessage>?> _rebuiltContext(
    AgentRunContext context,
    ToolResultGate gate, {
    required bool force,
    required CoreModelConfig config,
    VisionFileResolver? vision,
    MediaFileResolver? media,
    bool passBackReasoning = false,
    bool thinkingTurn = false,
  }) async {
    final ToolTurnCompactor? compact = toolTurnCompactor;
    if (compact == null) return null;
    final AgentRunContext? refreshed = await compact(
      context.agentId,
      context.sessionId,
      force: force,
    );
    if (refreshed == null) return null;
    return _buildMessages(
      refreshed,
      gate,
      config: config,
      vision: vision,
      media: media,
      passBackReasoning: passBackReasoning,
      thinkingTurn: thinkingTurn,
      inlineToolMedia: config.protocol == kModelProtocolResponses,
    );
  }

  /// 把这一跳的**逐调用读数**落进 `usage.jsonl`（未接线时什么都不做）。
  ///
  /// 读数取自 [LlmSession.callUsageKey]（内部键，见那里的说明）；落完这一笔它就会被
  /// [_publicUsage] 剥掉，所以前端帧与 `messages.jsonl` 的 `usage` **逐字不变**。
  ///
  /// 来源（`source`）在这一层定：会话在读数里标了"这一跳被插件整体接管"
  /// （`llm.handle`）⇒ `plugin`，否则是对话本身的一跳 ⇒ `turn`。压缩 / `llm.call`
  /// 那两类各有自己的落账口（`LlmSummarizer` / `LlmJsonCaller` 的用量回调）。
  void _recordCallUsage(
    AgentRunContext context,
    CoreModelConfig config,
    Map<String, dynamic> usage,
  ) {
    final UsageLog? sink = usageLog;
    if (sink == null) return;
    final Object? raw = usage[LlmSession.callUsageKey];
    final bool pluginHandled = raw is Map && raw['plugin'] == true;
    final UsageCall? call = UsageCall.tryFromCallUsage(
      raw,
      source: pluginHandled ? UsageSource.plugin : UsageSource.turn,
      // 落的是**实际请求**的模型 id（成员级覆盖之后解析出来的那一个）
      model: config.modelId,
    );
    if (call == null) return;
    sink.record(context.agentId, context.sessionId, call);
  }

  /// 学习令牌比例 + 记录水位线（Q1-①）；失败只记日志，绝不影响本轮生成。
  ///
  /// 学在**解析出来的原对象**上（不是成员覆盖后的副本）：token_scale 是模型的
  /// 持久属性，写回也走模型自己的落盘回调。
  void _learnTokenScale(CoreModelConfig? model, Map<String, dynamic> usage) {
    if (model == null) return;
    final Object? chars = usage[LlmSession.contextCharsKey];
    final Object? prompt = usage['prompt_tokens'];
    if (chars is! int || prompt is! int) return;
    try {
      if (model.learnTokenScale(contextChars: chars, promptTokens: prompt)) {
        log?.call(
          'token_scale 已刷新：${model.modelId} → ${model.tokenScale}'
          '（真实 prompt $prompt token / 上下文 $chars 字符）',
        );
      }
    } catch (error) {
      log?.call('token_scale 学习失败（已忽略）：$error');
    }
  }

  /// **内部键**集合：夹带"学习用的上下文字符数"与"逐调用读数"，两类都不许上行。
  static const Set<String> _internalUsageKeys = <String>{
    LlmSession.contextCharsKey,
    LlmSession.callUsageKey,
  };

  /// 剥掉内部字段，保证上行 usage 与既有前端契约**逐字**一致。
  ///
  /// 吃这一份的是：`msg_usage` / `msg_end` 帧与 `messages.jsonl` 的 `usage` 字段
  /// （`endSegment(usage: …)` 落的就是它）——所以"逐调用用量"绝不能走公开键。
  static Map<String, dynamic> _publicUsage(Map<String, dynamic> usage) {
    if (!_internalUsageKeys.any((String key) => usage.containsKey(key))) {
      return usage;
    }
    return Map<String, dynamic>.of(usage)
      ..removeWhere(
        (String key, Object? value) => _internalUsageKeys.contains(key),
      );
  }

  /// 没显式注入写入器时，从工具执行器取**同一份**工作空间 IO。
  ///
  /// 为什么用工具层的 WorkspaceIO 而不是别的写通道：它就是工具自己读写的那个 IO
  /// （自带父目录创建、路径边界，本地与 SSH 统一），重定向文件的落点因此与工具
  /// 看到的 `.self` 完全一致；换通道用 [resultRedirectWriter] 注入即可。
  /// 工具执行器不是工作空间实现（假执行器 / 空执行器）时返回 null，门控退化为截断。
  ResultRedirectWriter? _workspaceWriter() {
    final ToolRunner runner = toolRunner;
    if (runner is! WorkspaceIoProvider) return null;
    final WorkspaceIoProvider provider = runner as WorkspaceIoProvider;
    return (String agentId, String relativePath, String content) async {
      final WorkspaceIO? io = await provider.ioFor(agentId);
      if (io == null) {
        throw StateError('agent $agentId 的工作空间不可用');
      }
      await io.writeFile(relativePath, content);
    };
  }

  /// **系统提示词构造过程的中转点**（`system.relay.prompt.system`）。
  ///
  /// 无订阅者 / 未回填 / 异常 ⇒ 返回内置构造结果（fail-open，逐字与接线前一致）。
  /// 注意副作用：压缩阈值估算读的是**未改写**的提示词（`CompactionService` 直接调
  /// `systemPromptWithWorkspace`），插件改写后压缩口径会有偏差——这是刻意的取舍
  /// （要一致就得在 (agent, session) 上缓存改写结果，多一层状态）。
  Future<String> _relayedSystemPrompt(AgentRunContext context) async {
    final String builtin = context.systemPrompt;
    if (builtin.trim().isEmpty) return builtin;
    final SystemPromptRelayHook? relay = systemPromptRelay;
    if (relay == null) return builtin;
    try {
      final String? replaced = await relay(
        context: context,
        defaultPrompt: builtin,
      );
      // null = 不改动；空串 = 插件明确要求"不带系统提示词"（不是"没改"）
      return replaced ?? builtin;
    } catch (error) {
      log?.call('系统提示词中转点异常（已用内置构造结果）：$error');
      return builtin;
    }
  }

  /// 复制一条消息、只换正文（[LlmMessage] 是不可变的；刷新提示词槽位时用）。
  static LlmMessage _replacingContent(LlmMessage message, String content) =>
      LlmMessage(
        role: message.role,
        content: content,
        toolCalls: message.toolCalls,
        toolCallId: message.toolCallId,
        name: message.name,
        reasoningContent: message.reasoningContent,
        reasoningItems: message.reasoningItems,
        thinkingTurn: message.thinkingTurn,
        contentParts: message.contentParts,
      );

  /// **当前上下文的线形请求**（预先压缩态）——给压缩插件复用前缀。
  ///
  /// 为什么需要它：压缩插件要在自己的 `llm.call` 里吃**端点前缀缓存**，就必须交出
  /// **与对话同一条前缀**（逐字一致才有缓存单元可命中）。而这条前缀只有引擎拼得出来
  /// ——历史怎么翻译、工具卡怎么配对、思考要不要回灌、超长结果怎么门控，全是引擎口径。
  ///
  /// 口径与 [run] 即将发出的那一份一致，只有两处刻意不同：
  /// - **不做视觉上传**（`if_vision` 开着时图片块会缺，这部分前缀因此不命中缓存；
  ///   上传是有副作用的远端动作，不能因为"只是想拿前缀"就触发）；
  /// - `stream` 恒为 `false`（它是报文参数，与 messages 前缀无关）。
  ///
  /// 取不到（模型没配 / 没密钥 / 拼接异常）时返回 null：插件据此退回"自己渲染历史"
  /// 的模式（功能一样，只是没有缓存收益）。
  Future<Map<String, dynamic>?> wireRequestFor(AgentRunContext context) async {
    final CoreModelConfig? resolved = resolveModel(context.modelId);
    final CoreModelConfig? config = resolved?.withOverrides(
      agentOverrides?.call(context.agentId) ?? const <String, Object?>{},
    );
    if (config == null) return null;
    if (config.effectiveBaseUrl.isEmpty || config.effectiveApiKey.isEmpty) {
      return null;
    }
    try {
      final ToolResultGate gate = ToolResultGate(
        agentId: context.agentId,
        tokenScale: config.tokenScale,
        writer: resultRedirectWriter ?? _workspaceWriter(),
        log: log,
      );
      final List<LlmMessage> built = await _buildMessages(
        context,
        gate,
        config: config,
        vision: null,
        // 压缩前缀与实发同口径：媒体能力位开着就要能带上一样的 file 引用。
        media: (config.ifAudio || config.ifVideo) ? mediaResolver : null,
        passBackReasoning: config.thinking,
        // 与实发同一份前缀：少一个"必须带的键"就是整段不命中缓存
        thinkingTurn: resolved?.thinking ?? config.thinking,
        inlineToolMedia: config.protocol == kModelProtocolResponses,
      );
      // **预算硬裁也要过一遍**（与 `LlmSession.run` 同一份 `fitContextToBudget`）：
      // 只有"引擎会给的那份" = "真会发出去的那份"，压缩插件的前缀才与端点缓存单元
      // 逐字一致，也才不会把已经被裁掉的内容再喂给总结模型。
      final List<LlmMessage> messages = fitContextToBudget(
        built,
        maxSeqlen: config.effectiveMaxSeqlen,
        maxOutputTokens: config.maxOutputTokens > 0
            ? config.maxOutputTokens
            : null,
        tokenScale: config.tokenScale,
        onTrimmed: (int dropped) => log?.call(
          '压缩前缀按预算硬裁了 $dropped 条（与实发请求同口径）',
        ),
      );
      final LlmRequest request = LlmRequest(
        model: config.modelId,
        messages: messages,
        // 与 `LlmSession` 同一条转换（工具层 ToolSpec → 线形态 LlmToolSpec）：
        // 前缀要逐字对齐，声明少一个字段都会整段不命中缓存。
        tools: <LlmToolSpec>[
          for (final ToolSpec spec in toolRunner.specsFor(
            agentId: context.agentId,
            sessionId: context.sessionId,
          ))
            LlmToolSpec(
              name: spec.name,
              description: spec.description,
              parameters: spec.parameters,
            ),
        ],
        maxOutputTokens: config.maxOutputTokens > 0
            ? config.maxOutputTokens
            : null,
        reasoningEffort: config.reasoningEffort.trim().isEmpty
            ? null
            : config.reasoningEffort,
      );
      return request.toWire();
    } catch (error) {
      log?.call('拼"压缩可复用的前缀"失败（插件退回自渲染模式）：$error');
      return null;
    }
  }

  /// 把会话历史翻译成端点消息序列。
  ///
  /// **不变量（前缀缓存）**：这里拼出来的每一条历史消息，必须与"当初真正发给模型的
  /// 那一份"**逐字一致**。端点的前缀缓存只在字节完全相同的公共前缀上命中——少一个
  /// 空格（参数串被重新编码）、多一句状态前缀、换一个重定向文件名，缓存就从那条消息
  /// 起全部落空（真机表现：373k 上下文只命中 ~12k，正好是 system + 摘要）。
  /// 因此凡是"实发时才算得出来"的东西（模型原始参数串、状态前缀、门控后的结果），
  /// 都由落库那份记录原样带回来，而不是在这里重新推导。
  ///
  /// [gate] 只替换工具结果**送给模型的那一份**：历史里的超长结果同样要过门控
  /// （Q1-②：每次构造上下文都要过一遍，历史重载同样生效）；但**有落库的
  /// "送模型那一份"时优先用它**，门控只是老数据的回退路径。
  ///
  /// **不变量（工具批是原子的）**：一条 assistant 的 `tool_calls` 与它的**全部**
  /// tool 结果必须相邻成一块——中间不得插进任何 user / notice 消息。落在批中途的
  /// "有人说话"（hook 完成提示、用户插话）一律**推迟到这一批的结果之后**再发：就地发
  /// 会把批切成两半，后半批没有可挂的 `reasoning_content`，请求随即变成"以 tool 结果
  /// 收尾、前面那条 tool_calls 没有 reasoning"⇒ 思考模式端点 400（真机现场见
  /// `.self/plan/20261001-thinking-400-and-interrupt/recon-addendum.md`）。
  ///
  /// [passBackReasoning] = 模型配置里的 `thinking` 开关：开启时把历史思考挂回
  /// 对应的 assistant 消息（DeepSeek 的 `reasoning_content`，带 tools 时必须回传，
  /// 否则同会话后续请求持续 400）；关闭时维持原行为（思考不回灌）。
  Future<List<LlmMessage>> _buildMessages(
    AgentRunContext context,
    ToolResultGate gate, {
    required CoreModelConfig config,
    VisionFileResolver? vision,
    MediaFileResolver? media,
    bool passBackReasoning = false,
    bool thinkingTurn = false,
    bool inlineToolMedia = false,
  }) async {
    final List<LlmMessage> out = <LlmMessage>[];
    final List<LlmMessage> seeded = <LlmMessage>[
      for (final Map<String, dynamic> raw in context.compactedContext)
        if (LlmMessage.tryFromWire(raw) case final LlmMessage message) message,
    ];
    if (seeded.isNotEmpty) {
      // ① 中转站产出的整份上下文（点位化）：它是**基底**（摘要 / 必读文件 / todo
      //    段原样保留），但**系统提示词槽位由核心每轮刷新**——不然列表里那条永远
      //    是"压缩那一刻的快照"，`spec select` 挂上的规范全文、工作空间提示词、
      //    Spec 索引这些会话级内容在两次压缩之间就再也进不了上下文了。
      //
      //    规则（与 `docs/plugin-development.md` §5.3 的契约一致）：
      //    - 首条是 system ⇒ 覆盖它的正文（插件放的是槽位，不是最终值）；
      //    - 首条不是 system ⇒ 在最前插一条；
      //    - 最新提示词为空串（`prompt.system` 明确要求"不带系统提示词"）⇒ 删掉槽位，
      //      而不是把过期的那份留下。
      final String fresh = await _relayedSystemPrompt(context);
      final bool slotAtHead = seeded.first.role == LlmRole.system;
      if (fresh.trim().isNotEmpty) {
        if (slotAtHead) {
          if (seeded.first.content != fresh) {
            log?.call(
              '中转站上下文的系统提示词已刷新'
              '（${seeded.first.content.length} 字 → ${fresh.length} 字）',
            );
          }
          seeded[0] = _replacingContent(seeded.first, fresh);
        } else {
          seeded.insert(0, LlmMessage.system(fresh));
        }
      } else if (slotAtHead) {
        seeded.removeAt(0);
      }
      out.addAll(seeded);
    } else {
      // ② 内置路径：系统提示词 + 压缩摘要 + 跳过后缀的历史
      //    （也兜"中转站列表整份解析不出来"的极端情况：退化成纯提示词 + 历史）
      final String systemPrompt = await _relayedSystemPrompt(context);
      if (systemPrompt.trim().isNotEmpty) {
        out.add(LlmMessage.system(systemPrompt));
      }
      // 上下文压缩摘要（M7d-4）：紧跟系统提示词，替代已被总结的历史前缀
      if (context.contextSummary.trim().isNotEmpty) {
        out.add(LlmMessage.system(context.contextSummary));
      }
    }
    final List<CoreMessageRef> toolBatch = <CoreMessageRef>[];
    // 本轮的正文段（0~多条）：**延后到"轮末"再落地**——"推理挂哪条消息"取决于本轮
    // 有没有工具调用（见 flushRound），所以不能遇到正文就立刻发出去。
    final List<CoreMessageRef> pendingText = <CoreMessageRef>[];
    // 本轮的思考正文：挂到本轮的**那一条** assistant 消息上（有工具调用 → 带
    // tool_calls 的那条；没有 → 正文那条）。DeepSeek 思考模式的硬要求见 flushRound。
    final List<String> pendingReasoning = <String>[];
    // Responses 的推理项（原样 JSON）：本轮的 item 先攒着，flushRound 时挂到
    // assistant 上；chat 协议不会读它。
    final List<Map<String, dynamic>> pendingReasoningItems =
        <Map<String, dynamic>>[];
    // 落在工具批**中间**的"有人说话"（hook 提示 / 用户插话）：先攒着，等这一批的工具
    // 结果**全部**落地之后再按顺序发出去。
    //
    // 为什么必须推迟（真机 400 现场，2026-10-02 18:14，member 跑在远端 SSH 上）：
    // 一条 assistant 消息可以带多个工具调用，但它们的**结果是逐条落库**的——第 3 个
    // write 走同一条 SSH、比前两个晚 ~20s 才回来，期间 hook 的完成提示（notice）
    // 正好卡在第 2、3 条之间。旧实现就地把它发成 user 消息，这一批被切成两半：前半批
    // 带着本轮的 reasoning，**后半批没有**——而 reasoning_content 只能挂在"带
    // tool_calls 的那条"上，于是请求变成"以 tool 结果收尾、前面那条 tool_calls 没有
    // reasoning_content"，端点直接 400
    // `The reasoning_content in the thinking mode must be passed back to the API.`
    // （recon-addendum.md 记着这条现场）。结构上也如此：user 消息不能插在
    // assistant(tool_calls) 与它自己的 tool 结果之间。
    final List<CoreMessageRef> deferredInputs = <CoreMessageRef>[];

    /// 把一条"有人对模型说话"的记录发成 `user` 消息（用户消息 / hook 提示同一条路）。
    ///
    /// 批中途落进来的那些由 [flushRound] 在批**之后**调用它——同一条函数才能保证
    /// "就地发"与"推迟发"出去的字面完全一致（附件说明段与像素块两段口径都在这里）。
    Future<void> emitUser(CoreMessageRef ref) async {
      // `system_message`（C4）：走独立的 system 通道，与钉住的系统提示词分开。
      // 位置按到达顺序（调用方只在批之间/批之后调用它）。
      if (ref.isSystemMessage) {
        if (ref.content.trim().isNotEmpty) {
          out.add(LlmMessage.system(ref.content));
        }
        return;
      }
      // 用户上传的附件：路径必须写进提示词（附件已由前端上传到工作空间），否则
      // 模型对"用户发了图/文件"这件事一无所知 —— 只有 UI 气泡上的一张卡片。
      // 附件说明段与压缩估算共用同一个纯函数，两处口径逐字一致。
      final String baseContent = ref.isUser
          ? '${ref.modelText}${attachmentsPromptSuffix(ref.attachments)}'
          : ref.modelText;
      // 空内容跳过：**只有附件、没有正文**的消息不能算空——它带着附件路径，
      // 整条丢掉等于用户什么都没发（修复前的行为）。
      if (baseContent.trim().isEmpty) return;
      // 图像附件的**像素**：`if_vision` 打开时先在端点上传拿到 file_id，再把
      // 引用作为内容块挂在同一条 user 消息上（模型才真的"看得见"图）。解析失败
      // 只是少一个块——正文里补一句可核对的说明（否则模型只会说"我看不到图"）。
      final VisionPartsOutcome visionParts = ref.isUser
          ? await _visionParts(vision, config, context.agentId, ref.attachments)
          : const VisionPartsOutcome();
      out.add(
        LlmMessage(
          role: LlmRole.user,
          content: '$baseContent${visionFailureNote(visionParts.failed)}',
          contentParts: visionParts.parts,
        ),
      );
    }

    /// 一轮 = (思考*) (正文?) (工具卡*)，把这一轮落地成端点消息。
    ///
    /// **推理挂哪一条：实测依据**（`.self/plan/20261001-thinking-400-and-interrupt/recon.md`）：
    /// - 带 tools 的请求**以 `tool` 结果收尾**时（= 工具循环的下一跳），前一条带
    ///   `tool_calls` 的 assistant **必须带 `reasoning_content`**，否则 400
    ///   （G1/G3 复现；G2/G4 带上就 200）；
    /// - 请求**以没有 reasoning 的 assistant 收尾**同样 400（D6）。
    /// 结论：有工具调用 → 推理挂"带 tool_calls 的那条"；没有 → 挂正文那条。
    /// 两条都挂是重复，两条都不挂就 400。
    Future<void> flushRound() async {
      final bool roundHasTools = toolBatch.isNotEmpty;
      // Responses 推理项：可能挂在 thinking / 正文 / 工具卡任一消息上（落库时挂在
      // 本轮第一条落库消息），这里统一收齐后挂到 assistant 消息上。
      final List<Map<String, dynamic>> roundReasoningItems =
          <Map<String, dynamic>>[];
      if (passBackReasoning) {
        final Set<String> seen = <String>{};
        void addItems(List<Map<String, dynamic>>? items) {
          for (final Map<String, dynamic> item
              in items ?? const <Map<String, dynamic>>[]) {
            final String id = (item['id'] ?? '').toString();
            if (id.isNotEmpty && !seen.add(id)) continue;
            roundReasoningItems.add(item);
          }
        }

        addItems(pendingReasoningItems);
        for (final CoreMessageRef ref in pendingText) {
          addItems(ref.reasoningItems);
        }
        for (final CoreMessageRef ref in toolBatch) {
          addItems(ref.reasoningItems);
        }
      }
      // 本轮的图像（按路径去重、最多 [_kMaxHistoryImages] 张）
      final List<ToolImagePayload> roundImages = <ToolImagePayload>[];
      // 本轮没能作为音频 / 视频送进模型的媒体（批后给一句可核对说明）
      final List<ToolMediaPayload> roundMedia = <ToolMediaPayload>[];
      // 思考**逐字保留、逐字相接**：工具循环那一跳发出去的就是"本跳 thinking 增量
      // 直接拼起来"的那一串。这里若 trim / 插分隔符，重建出来的 assistant 就与实发
      // 的不是同一串字节——端点前缀缓存从这条起整段落空（见 _buildMessages 顶部说明）。
      final String reasoning = pendingReasoning.join();
      // 本轮正文：实发时它是**与 tool_calls 同一条** assistant 的 content；
      // 重建时必须还原成同一条（拆成"正文一条 + tool_calls 一条"会让前缀错位）。
      final StringBuffer roundBody = StringBuffer();
      for (final CoreMessageRef ref in pendingText) {
        roundBody.write(ref.content);
      }
      pendingText.clear();
      if (roundHasTools) {
        final List<LlmToolCall> calls = <LlmToolCall>[];
        final List<LlmMessage> results = <LlmMessage>[];
        for (int i = 0; i < toolBatch.length; i++) {
          final CoreMessageRef ref = toolBatch[i];
          final String name = ref.toolName ?? 'unknown_tool';
          // 这张工具卡当年顺带读到的图像（**字节在库里**）：
          // - chat：本轮回灌完 tool 结果后再单独发一条带图像块的 user 消息；
          // - Responses：图像挂在**该次调用自己的** `function_call_output.output`
          //   上（见 inlineToolMedia），不再额外插 user 消息。
          final List<LlmContentPart> toolParts = <LlmContentPart>[];
          for (final Object? rawImage
              in ref.toolResultImages ?? const <Map<String, dynamic>>[]) {
            if (roundImages.length >= _kMaxHistoryImages) break;
            final ToolImagePayload? image = ToolImagePayload.fromJson(rawImage);
            if (image == null) continue;
            if (roundImages.any((ToolImagePayload seen) => seen.path == image.path)) {
              continue;
            }
            roundImages.add(image);
            if (inlineToolMedia && vision != null) {
              toolParts.add(LlmContentPart.imageUrl(image.dataUrl));
            }
          }
          // 这张工具卡当年顺带读到的音频 / 视频：只有 Responses 的结果项能带
          // `input_file`，且要模型声明了对应能力位；拿不到 file_id 就批后说明。
          for (final Object? rawMedia
              in ref.toolResultMedia ?? const <Map<String, dynamic>>[]) {
            final ToolMediaPayload? item = ToolMediaPayload.fromJson(rawMedia);
            if (item == null) continue;
            if (roundMedia.any(
              (ToolMediaPayload seen) => seen.path == item.path,
            )) {
              continue;
            }
            final bool enabled = item.kind == 'audio'
                ? config.ifAudio
                : config.ifVideo;
            String? fileId;
            if (inlineToolMedia && media != null && enabled) {
              try {
                fileId = await media.resolveFileId(
                  config: config,
                  agentId: context.agentId,
                  path: item.path,
                  mime: item.mime,
                );
              } catch (error) {
                log?.call('历史里的媒体没能上传（${item.path}）：$error');
              }
            }
            if (fileId != null && fileId.trim().isNotEmpty) {
              toolParts.add(LlmContentPart.file(fileId.trim()));
            } else {
              roundMedia.add(item);
            }
          }
          final String callId =
              (ref.toolCallId != null && ref.toolCallId!.isNotEmpty)
              ? ref.toolCallId!
              : 'tool_result_${context.sessionId}_${i}_${ref.timestamp}';
          // 参数串优先用**模型原文**（落库时存下来的那一份）：jsonEncode 的规范
          // 形态与原文常常不同（空格 / 转义），差一个字节就等于换了前缀。
          // **把关处截断修复**（用户 2026-10-15：「失败时自动修复」的同一口径）：
          // max_tokens 截断的半截 arguments 已经在历史里（rawArguments 逐字回灌），
          // llama.cpp 渲染模板解析它会 500 —— **整个会话中毒**。这里先修：合法串
          // 零代价放行；半截串补全（嵌截断标记）；修不出来包壳存字符串——无论哪档
          // 都**不换字节**除非必须（前缀缓存只对真正中毒的历史生效）。
          String rawArgs = ref.toolArgumentsRaw;
          if (rawArgs.isEmpty) {
            rawArgs = jsonEncode(ref.toolArguments ?? const <String, dynamic>{});
          } else if (!isValidToolArguments(rawArgs)) {
            final String? repaired = repairTruncatedToolArguments(rawArgs);
            rawArgs = repaired ??
                jsonEncode(<String, String>{'truncated_arguments': rawArgs});
            log?.call(
              '历史工具调用（${ref.toolName ?? '?'}）的参数是半截 JSON（max_tokens 截断），'
              '已在回灌前自动修复——否则端点解析历史会 500（会话中毒）',
            );
          }
          calls.add(
            LlmToolCall(
              id: callId,
              name: name,
              arguments: rawArgs,
            ),
          );
          // **把关处（用户 2026-10-03：「在引擎的把关处，失败时自动修复」）**：
          // 这张工具卡的 `tool_result` 是空的 ⇒ 那次调用的结果**永远拿不到**了
          // （停止 / 异常 / 核心重启收尾时的落库形态；正在跑的调用根本不在历史里，
          // 因此不会误伤）。先自动修复（写回一段失败信息，幂等），本次请求就用它——
          // 以前只给模型一句**临时占位**，落库那份始终为空：界面看着像"还在跑"，
          // 模型看到的与用户看到的不是同一件事。
          final String content;
          if (ref.toolResult.isEmpty) {
            content = await gate.apply(
              name,
              await _repairMissingToolResult(context, ref, name),
            );
          } else {
            // 「送模型那一份」以落库的为准（会话状态前缀 + 超长门控都已定稿）；
            // 空串 = 老数据，当场补一次门控
            content = ref.toolResultForModel.isNotEmpty
                ? ref.toolResultForModel
                : await gate.apply(name, ref.toolResult);
          }
          results.add(
            LlmMessage.toolResult(
              content: content,
              toolCallId: callId,
              contentParts: toolParts,
            ),
          );
        }
        out.add(
          LlmMessage(
            role: LlmRole.assistant,
            content: roundBody.toString(),
            toolCalls: calls,
            reasoningContent: reasoning,
            reasoningItems: roundReasoningItems,
            thinkingTurn: thinkingTurn,
          ),
        );
        out.addAll(results);
        // **工具结果之后**再放图像（同一批并行的 tool 消息必须紧跟那条 assistant，
        // 中间插一条 user 会被端点 400）。没开视觉就不塞图（那会让端点 400），
        // 正文里那句「图像随这一批交给模型看」在那一档本来就带说明。
        // Responses 已把图像挂进各自的 tool 结果项，这里不再追加。
        if (!inlineToolMedia && roundImages.isNotEmpty && vision != null) {
          out.add(
            LlmMessage(
              role: LlmRole.user,
              content:
                  '（上面这条工具结果里带的图像：'
                  '${roundImages.map((ToolImagePayload i) => i.path).join('、')}）',
              contentParts: <LlmContentPart>[
                for (final ToolImagePayload image in roundImages)
                  LlmContentPart.imageUrl(image.dataUrl),
              ],
            ),
          );
        }
        if (roundMedia.isNotEmpty) {
          out.add(LlmMessage.user(mediaUndeliveredText(roundMedia)));
        }
      } else {
        final String body = roundBody.toString();
        // 空正文跳过（只有附件、没有正文的消息在 asUser 分支里已带上了路径段）
        if (body.trim().isNotEmpty) {
          out.add(
            LlmMessage(
              role: LlmRole.assistant,
              content: body,
              reasoningContent: reasoning,
              reasoningItems: roundReasoningItems,
              thinkingTurn: thinkingTurn,
            ),
          );
        }
      }
      toolBatch.clear();
      // 推理只属于它所在的那一轮（已经挂出去了）
      pendingReasoning.clear();
      pendingReasoningItems.clear();
      // 批（assistant + 它的**全部** tool 结果，相邻）已经落地，现在才轮到批中途
      // 插进来的那些话——顺序与它们落库的先后一致。
      while (deferredInputs.isNotEmpty) {
        await emitUser(deferredInputs.removeAt(0));
      }
    }

    // 已压缩的前缀不再翻译：它的内容已经由摘要代表，再发一遍等于没压缩
    //
    // **水位线越过已装载历史 = 存储状态不一致**（消息缓存没装载全，进程里只有
    // 新追加的那几条）。此时照旧 `skip(水位线)` 会把历史与本轮输入一起丢掉，
    // 模型只看到系统提示词 + 摘要 ⇒ 现场表现就是"上下文被清空、接着旧 handover
    // 干活"。这里 fail-loud 收口到 0：宁可这一跳多发几条，也不能让模型看不到
    // 用户刚说的话。
    final int watermark = context.compactedMessageCount;
    final List<CoreMessageRef> visible;
    if (watermark > context.history.length) {
      log?.call(
        '上下文水位线越过已装载历史（watermark=$watermark，'
        'history=${context.history.length}）：消息缓存疑似未装载全，'
        '本次不裁剪历史（本轮输入必须送到模型）。',
      );
      visible = context.history;
    } else if (watermark > 0) {
      visible = context.history.skip(watermark).toList(growable: false);
    } else {
      visible = context.history;
    }
    // **一次性投递**：这些消息的正文在历史里已经有了（位置多半在中段），但它们
    // 还没被当作本轮输入回应过。做法是**从原位置摘出来、末尾统一发**——内容只发
    // 一次（不重复正文），位置在末尾（模型因此当成"现在要处理的话"）。
    // 见 `AgentRunContext.promoteMessageIds` 与 known-issues #65。
    final Set<String> promote = context.promoteMessageIds.isEmpty
        ? const <String>{}
        : context.promoteMessageIds.toSet();
    final List<CoreMessageRef> promoted = <CoreMessageRef>[];
    for (final CoreMessageRef ref in visible) {
      if (promote.isNotEmpty &&
          ref.sourceMessageId.isNotEmpty &&
          promote.contains(ref.sourceMessageId)) {
        if (!ref.llmHidden) promoted.add(ref);
        continue;
      }
      if (ref.isTool) {
        toolBatch.add(ref);
        continue;
      }
      // `llm_hidden`（系统发言 / 重试进度）**不进请求**：它们是系统说给用户听的，
      // 喂给模型只会被当成"新的排查任务"（用户实测反馈）。落库与 UI 显示不受影响。
      if (ref.llmHidden) continue;
      // 推理内容：默认不回灌（思考过程不是对话上下文）；"回传思考"开启时攒起来，
      // 由 flushRound 挂到本轮的 assistant 消息上（DeepSeek 思考模式的硬要求）。
      if (ref.isThinking) {
        // 新的一拍思考 = 上一轮已经结束（本轮已有正文或工具卡时先落地）
        if (pendingText.isNotEmpty || toolBatch.isNotEmpty) await flushRound();
        if (passBackReasoning && ref.content.trim().isNotEmpty) {
          // 逐字保留（**不 trim**）：实发那一跳用的是端点原样回传的 thinking，
          // 这里动一个空白字符，重建前缀就与实发的对不上。
          pendingReasoning.add(ref.content);
        }
        if (passBackReasoning && ref.reasoningItems != null) {
          pendingReasoningItems.addAll(ref.reasoningItems!);
        }
        continue;
      }
      // `system_message`（C4）：独立 system 通道。工具批中途到达时同样推迟——
      // 就地发会把批切成两半（后半批没有可挂的 reasoning）。
      if (ref.isSystemMessage) {
        if (ref.content.trim().isEmpty) continue;
        if (toolBatch.isNotEmpty || pendingReasoning.isNotEmpty) {
          deferredInputs.add(ref);
          continue;
        }
        await flushRound();
        await emitUser(ref);
        continue;
      }
      // hook/系统提示（`kind == 'notice'`）按 **user** 发出，而不是 assistant：
      // 它既不是模型说的话，也不该装成模型说的话；而且实测（recon.md）表明带 tools
      // 的思考模式端点不允许请求**以"没有 reasoning_content 的 assistant 消息"收尾**，
      // 而这类提示恰恰总是被追加到历史末尾（`wake`）——之前正是它导致连续 400。
      // 第二批现场（recon-addendum.md）：它也可能落在**工具批中间**（批的结果是逐条
      // 落库的），那就推迟到批之后——就地发会把批切出一个没有 reasoning 的后半批。
      final bool asUser = ref.isUser || ref.isNotice;
      // 用户消息 / hook 提示之前先把上一轮的 assistant 段落落地（顺序不能变）；
      // 但**工具批还没走完时不能落地**：就地发出去会把这一批切成两半，后半批没有
      // 可挂的 reasoning（见 deferredInputs 的现场）。推迟到批的结果之后再说。
      if (asUser) {
        // 这一轮**还在飞**时的插话必须排在它之后。两种"在飞"都要拦：
        // - 已有工具结果：批不能被切开（否则后半批没有可挂的 reasoning）；
        // - **只有思考**（这一跳的 assistant 还没落地：工具卡 / 正文还在后面）：
        //   就地 `flushRound()` 会**什么也不发**却把 `pendingReasoning` 清空 ——
        //   那段 CoT 就此丢失，紧接着的工具卡批会以"没有 reasoning"的形态收尾
        //   ⇒ 端点 400。真机可达：插话落在**工具执行期间**（思考已落库、工具卡还没回来，
        //   远端 SSH 上的慢工具窗口尤其大）。
        if (toolBatch.isNotEmpty || pendingReasoning.isNotEmpty) {
          deferredInputs.add(ref);
          log?.call(
            '工具批中途落进一条${ref.isNotice ? 'hook 提示' : '用户消息'}'
            '（该批已有 ${toolBatch.length} 条工具结果'
            '${pendingReasoning.isNotEmpty ? '、本跳思考已落库' : ''}）：推迟到这一批的'
            '结果之后——批不能被切开，否则带 tool_calls 的 assistant 会缺 '
            'reasoning_content（思考模式端点会 400）',
          );
          continue;
        }
        await flushRound();
        await emitUser(ref);
        continue;
      }
      // 普通 assistant 正文段：并入本轮（工具卡之后又来正文 = 新的一轮）
      if (ref.content.trim().isEmpty) continue;
      if (toolBatch.isNotEmpty) await flushRound();
      pendingText.add(ref);
    }
    await flushRound();
    // 末尾一次性投递（顺序 = 调用方给的顺序 = 到达顺序）：它们必须是**最后几条**
    // user 消息，模型才会把它们当成本轮输入而不是旧历史。
    for (final CoreMessageRef ref in promoted) {
      await emitUser(ref);
    }
    _noteTrailingAssistantWithoutReasoning(out);
    return out;
  }

  /// **自动修复**：把"结果永远拿不到"的工具卡补上一段失败信息。
  ///
  /// 写回通道是注入的 [toolResultRepair]（引擎不认识存储层）；未接线 / 写回失败 /
  /// 卡片没有 call_id ⇒ 只在**送模型那份**用失败信息（老行为：临时占位）。
  /// 修复是尽力而为：任何异常都不许打断这一轮请求（请求本身仍然是合法的）。
  Future<String> _repairMissingToolResult(
    AgentRunContext context,
    CoreMessageRef ref,
    String toolName,
  ) async {
    final String callId = (ref.toolCallId ?? '').trim();
    final ToolResultRepair? repair = toolResultRepair;
    // 未接线 / 卡片没有 call_id ⇒ **老行为**：只在送模型那份补一句占位（落库那份不动）
    if (repair == null || callId.isEmpty) {
      return '(该工具调用未完成，没有结果)';
    }
    final String text = autoRepairToolResultText(
      toolName: toolName,
      toolCallId: callId,
    );
    try {
      final bool wrote = await repair(
        agentId: context.agentId,
        sessionId: context.sessionId,
        toolCallId: callId,
        toolName: toolName,
        result: text,
      );
      if (wrote) {
        log?.call('自动修复：工具卡 $callId（$toolName）的结果永远拿不到，已写回失败信息');
      }
    } catch (error) {
      log?.call('自动修复写回失败（已忽略，本次请求仍用失败信息）：$error');
    }
    return text;
  }

  /// 请求以"**没有思考正文的 assistant**"收尾时留一条日志。
  ///
  /// 这不再是错误：端点只查 `reasoning_content` **键在不在**，空串照样 200
  /// （真端点实测见 [LlmMessage.thinkingTurn]）——引擎给思考模型的每条 assistant
  /// 都打了这个键。留日志是因为"模型这一跳没产出思考"是排查 400 与前缀缓存时
  /// 最值得知道的一件事。
  void _noteTrailingAssistantWithoutReasoning(List<LlmMessage> messages) {
    if (messages.length < 2) return;
    final LlmMessage last = messages.last;
    if (last.role != LlmRole.assistant) return;
    if (last.reasoningContent.isNotEmpty || !last.thinkingTurn) return;
    log?.call(
      '请求以没有思考正文的 assistant 收尾：已按实测带上 reasoning_content 空串'
      '（端点只查键在不在；省略整个键才会 400）。',
    );
  }

  /// 一轮里最多回放几张历史图像（再多就只留前几张）。
  ///
  /// 图像块会随每次请求重新发一遍（内联 base64），张数不设上限的话，一个长会话
  /// 迟早把上下文撑爆——真要看更多就让模型再 `read` 一次（路径仍在正文里）。
  static const int _kMaxHistoryImages = 4;

  /// 把该条用户消息里的**图像附件**逐个解析成端点的内容块。
  ///
  /// [vision] 为空（`if_vision` 关闭或未接线）时**直接返回空**：这条链路对
  /// "没开视觉的模型"完全无感，连字节都不读。非图片附件（pdf/txt…）同样跳过：
  /// DeepSeek 的 file / image 内容块口径就是图像。
  ///
  /// 两种块（见 `vision_files.dart` 的 [VisionImageRef]）：
  /// - 上传成功 ⇒ `{"type":"file","file_id":…}`（首选，可跨轮复用）；
  /// - 上传走不通 ⇒ `{"type":"image_url","image_url":{"url":"data:…;base64,…"}}`
  ///   （回退，形状依据见 [LlmContentPart.imageUrl]）。
  /// 解析不出来（读不到字节 / 超限 / 非图片）就少一个块——正文里的路径说明段还在，
  /// 模型仍知道去哪读，**本轮绝不因此失败**；解析失败的**文件名**另外交回
  /// （[VisionPartsOutcome.failed]），由调用方给模型一句可核对的说明（见
  /// [visionFailureNote]）——否则模型只会含糊地说"我这边看不到图"。
  Future<VisionPartsOutcome> _visionParts(
    VisionFileResolver? vision,
    CoreModelConfig config,
    String agentId,
    List<Map<String, dynamic>>? attachments,
  ) async {
    if (vision == null || attachments == null || attachments.isEmpty) {
      return const VisionPartsOutcome();
    }
    final List<LlmContentPart> parts = <LlmContentPart>[];
    final List<String> failed = <String>[];
    for (final Map<String, dynamic> attachment in attachments) {
      if (!isVisionImageAttachment(attachment)) continue;
      final VisionImageRef? image = await vision.resolve(
        config: config,
        agentId: agentId,
        attachment: attachment,
      );
      if (image == null || image.isEmpty) {
        final String path = (attachment['path'] ?? '').toString().trim();
        if (path.isNotEmpty) failed.add(path);
        continue;
      }
      parts.add(
        image.isFile
            ? LlmContentPart.file(image.fileId)
            : LlmContentPart.imageUrl(image.dataUrl),
      );
    }
    return VisionPartsOutcome(parts: parts, failed: failed);
  }

  /// 图像没能作为像素送达时给模型的**可核对说明**（空串 = 没有失败，拼接时跳过）。
  ///
  /// 为什么必须说：模型手里只有路径清单时，最常见的反应是"我这边无法查看图片"——
  /// 既不核对、也不尝试 read（用户 2026-11-28 现场）。这句话把事实与下一步写死。
  static String visionFailureNote(List<String> failed) {
    if (failed.isEmpty) return '';
    return '\n\n（提示：图像 ${failed.join('、')} 没能作为像素送进本模型'
        '——视觉未开启 / 端点不支持 / 超过内联上限。可以用 read 带上 '
        'offset / length 按字节取，但**不要**因此对用户断言"所有附件都看不到"；'
        '如实说明哪张看不到、为什么。）';
  }
}

/// `_visionParts` 的产物：内容块 + 没能送达的图像路径（给模型一句可核对说明）。
class VisionPartsOutcome {
  const VisionPartsOutcome({
    this.parts = const <LlmContentPart>[],
    this.failed = const <String>[],
  });

  final List<LlmContentPart> parts;
  final List<String> failed;
}
