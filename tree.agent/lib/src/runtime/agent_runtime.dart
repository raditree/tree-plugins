import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../agent/agent_engine.dart';
import '../agent/agent_instance.dart';
import '../agent/auto_title.dart';
import '../agent/compaction_service.dart';
import '../agent/conversation_service.dart';
import '../agent/memory_service.dart';
import '../memory/memory_config.dart';
import '../memory/memory_db.dart';
import '../memory/memory_pipeline.dart';
import '../memory/memory_pipeline_types.dart';
import '../memory/memory_pipeline_wiring.dart';
import '../memory/memory_record.dart';
import '../memory/memory_section.dart';
import '../memory/memory_tool.dart';
import '../agent/question_broker.dart';
import '../agent/question_store.dart';
import '../agent/ui_syntax_prompt.dart';
import '../agent/subagent_service.dart';
import '../agent/workspace_prompt.dart';
import '../agent_store.dart';
import '../compat/protocol_types.dart';
import '../llm/embedding_client.dart';
import '../message/inbox_ledger.dart';
import '../llm/chain_unsupported_mark.dart';
import '../llm/llm_agent_engine.dart';
import '../llm/llm_json_caller.dart';
import '../llm/llm_relay.dart';
import '../llm/llm_summarizer.dart';
import '../llm/vision_files.dart';
import '../paths.dart';
// 前缀导入：避免 `declaredEffortsFor` 与 `AgentRuntime` 自身成员同名。
import '../effort_declaration.dart' as effort_decl;
import '../settings/core_settings.dart';
import '../settings/prompt_store.dart';
import '../settings/domain_settings.dart';
import '../settings/file_settings_sink.dart';
import '../settings/ssh_config.dart';
import '../spec/spec_service.dart';
import '../station/agent_executor.dart';
import '../station/agent_loop.dart';
import '../station/agent_tools.dart';
import '../station/tool_contributions.dart';
import '../store/file_store.dart';
import '../store/prompt_snapshot_log.dart';
import '../store/records.dart';
import '../store/subagent_registry.dart';
import '../store/subagent_store.dart';
import '../store/tree_paths.dart';
import '../store/usage_log.dart';
import '../takeover.dart';
import '../team/message_dispatcher.dart';
import '../team/team_service.dart';
import '../team/team_workspace.dart';
import '../tool/message_tool.dart';
import '../tool/question_channel.dart';
import '../tool/spec_tool.dart';
import '../tool/station_tool_runner.dart';
import '../tool/team_tool.dart';
import '../tool/terminal_hook_manager.dart';
import '../tool/todo_store.dart';
import '../tool/subagent_tool.dart';
import '../tool/tool_policy.dart';
import '../tool/tool_run_registry.dart';
import '../tool/tool_runs_scope.dart';
import '../tool/tool_runs_tool.dart';
import '../tool/tool_runner.dart';
import '../util/tokens.dart' as tokens;
import '../worker/worker_spec.dart';
import '../workspace/station_command.dart';
import '../workspace/station_compat_io.dart';
import '../workspace/station_workspace_io.dart';
import '../workspace/workspace_io.dart';
import '../ws/ws_hub.dart';

/// 两个执行器的命令族前缀（契约 §8.1）：本机 `local.*`、SSH `ssh.*`，
/// **后缀逐字相同**，限定词正是 `StationScope.modeKey` 的两个取值。
const String kLocalStationCommandPrefix = 'local.';
const String kSshStationCommandPrefix = 'ssh.';

/// 本机执行站（`local_executor`）的租约登记命令与**租约失效码**（契约 §8.3）：
/// 看到后者才丢弃缓存租约、重新登记并重试一次（其余失败可能是写了一半，绝不重试）。
const String kLocalLeaseRegisterCommand = 'local.lease.register';

/// 租约失效的**唯一**码（本机与 SSH 同码，契约 §4.2 只登记 `lease_unknown`）。
const String kLeaseUnknownCode = 'lease_unknown';

/// 一条本机命令在 SSH 模式下的执行站命令名：前缀 `local.` 换 `ssh.`。
///
/// 过去这里是一张 16 项逐条映射表（`fs.*` / `file.*` / `terminal.exec` /
/// `exec.command` → `ssh.*`），而 `fs.*` 那半边是**假别名**：申报了却没人执行。
/// 现在两侧命令族逐字对称，改名规则只剩换前缀这一条；不带 `local.` 前缀的命令
/// （`todo.*` / `spec.*` / `plugin.*` 等）原样下发。
String? sshStationCommandFor(String command) {
  if (!command.startsWith(kLocalStationCommandPrefix)) return null;
  return kSshStationCommandPrefix +
      command.substring(kLocalStationCommandPrefix.length);
}

/// 一条命令是否走**本机执行站**（需要带插件侧租约句柄）。
bool isLocalStationCommand(String command) =>
    command.startsWith(kLocalStationCommandPrefix);

/// `llm.call` 的模型选择口径（D5/D6）：
/// - 显式 `model_id`（模型池键 / 裸 id）优先，此时**不要求 Agent 存在**——
///   产线准备阶段用它消费 `roles.orchestrator.model_id`；
/// - 否则沿用调用方 Agent 的模型；
/// - 两者都没有 ⇒ null（调用方回可读的「agent 不存在」）。
String? llmCallModelId({
  required String explicitModelId,
  required String agentModelId,
  required bool agentExists,
}) {
  final String explicit = explicitModelId.trim();
  if (explicit.isNotEmpty) return explicit;
  return agentExists ? agentModelId : null;
}

/// 插件进程内**单个数据根**的运行时：存储 + 设置 + 提问回路 + 会话服务 + 临时员工。
///
/// 为什么按数据根缓存：REST 是无状态的，但"在途生成 / 提问等待 / 排队代次"必须在
/// 多次请求之间共享；每次请求新建一套服务会让 stop 找不到在途轮次。
/// 生产只有一个数据根；测试/多实例可并存多个。
///
/// **A3 阶段引擎**：默认 `ScriptedAgent`（占位回显）。`LlmAgentEngine` 平移完成后
/// 在这里切成真实引擎；端点与协议形状不变。
class AgentRuntime {
  AgentRuntime({required this.paths, AgentEngine? engine})
    : store = FileTreeStore(TreePaths(paths.root)) {
    // 存储层诊断必须能进日志：装载告警 / 落盘错误过去只走 `log?.call`，而 store
    // 构造时没接线 ⇒ 真机上一条都看不到（事故排查盲区）。
    store.log = (String message) => stderr.writeln('[tree.agent] $message');
    agentInstances = AgentInstanceRegistry(paths: paths);
    settings = CoreSettings.load(paths);
    settingsSink = FileDomainSettingsSink(paths);
    settings.domain.sink = settingsSink;
    registry = SubagentRegistry(persistence: store);
    // 运行时认人用的 store：临时员工（sub_…）只在名册里，必须经装饰器解析
    // （`agent(sub_…)` / 它自己的历史 / 工作空间与执行站身份都走这里），
    // 其余 id 原样转发给 [store]。
    subagentStore = SubagentStore(inner: store, registry: registry);
    hub = WsHub(
      onBroadcast: (Map<String, dynamic> frame) {
        // 本地留痕（测试 / 排障），并**同时**走 A4 的事件站出口。
        frames.add(frame);
        if (frames.length > 2000) frames.removeAt(0);
        _publishAgentEvent(frame);
      },
    );
    todoStore = FileTodoStore(TreePaths(paths.root));
    questionStore = FileQuestionStore(TreePaths(paths.root));
    questions = QuestionBroker(
      questions: questionStore,
      transcript: store,
      broadcast: hub.broadcast,
    );
    subagentService = SubagentService(
      store: subagentStore,
      registry: registry,
      settings: settings,
    );
    usageLog = UsageLog(TreePaths(paths.root));
    promptSnapshots = PromptSnapshotLog(TreePaths(paths.root));
    Map<String, Object?> overridesFor(String agentId) {
      for (final AgentRecord record in readAgentRecords(paths)) {
        if (record.id == agentId) return overridesOf(record);
      }
      return const <String, Object?>{};
    }

    compaction = CompactionService(
      store: store,
      settings: settings,
      summarizer: LlmSummarizer(
        resolveModel: (String modelId) => settings.model(modelId),
        agentOverrides: overridesFor,
      ),
    )..usageLog = usageLog;
    // 压缩中转点（`system.relay.context.compact`）：压缩整个搬进本插件后，核心手上
    // 不再有"该压了"这个时机，只能由这里把原料投给订阅者（内置 compact 插件）。
    // 未接线 / 无订阅者 / 插件不接管 ⇒ hook 回 null，压缩服务回退内置摘要（fail-open）。
    compaction.relayHook = _triggerCompactionRelay;
    // 宿主能力 `llm.call` 的落点：一次性调用，缺省硬设 JSON（显式 text 时改走
    // 对话同形态以复用前缀缓存）。账落在调用方给的会话上。
    llmCaller = LlmJsonCaller(
      resolveModel: (String modelId) => settings.model(modelId),
      agentOverrides: overridesFor,
    );
    terminalHooks = TerminalHookManager(
      client: _stationCommand,
      scopeFor: _stationScopeFor,
      wake: (String agentId, String sessionId, String notice) => conversation
          .wake(agentId: agentId, sessionId: sessionId, notice: notice),
    );
    // 工具执行器**一份**：生成循环与宿主 `tool.call` 共用同一张工具表
    // （内置子集 + spec + 贡献工具），两条入口不许各建一份（否则表会漂）。
    stationToolRunner = StationToolRunner(
      contributed: () => contributedTools,
      toolRunsRunner: runToolRuns,
      specRunner: _runSpecTool,
      memoryRunner: _runMemoryTool,
      handoverRunner: _runHandoverTool,
      hooks: terminalHooks,
      client: _stationCommand,
      scopeFor: _stationScopeFor,
      policyFor: toolPolicyFor,
      // 运行中工具登记表：右栏「正在执行的 tool」与 `tool_runs` 的数据源。
      toolRuns: toolRuns,
    );
    // 图像与媒体的 file_id 缓存共用一份（同一个端点 / 工作空间 / 路径 / 大小
    // 只可能对应一个文件；分两份会让并发保存互相覆盖）。
    final VisionFileCache visionFileCache = VisionFileCache(
      file: TreePaths(paths.root).visionFilesFile,
    );
    void mediaLog(String message) => stderr.writeln('[tree.agent] $message');
    final AgentEngine resolvedEngine =
        engine ??
        LlmAgentEngine(
          resolveModel: (String modelId) => settings.model(modelId),
          agentOverrides: overridesFor,
          usageLog: usageLog,
          toolRunner: stationToolRunner,
          llmRelay: _triggerLlmRelay,
          // 引擎 / 会话的**诊断日志**（`请求已发出：… 增量=…`、"previous_response_id
          // 已失效，退回全量"、"上下文超出预算，已裁掉…"、"token_scale 已刷新…"）。
          // 这一行 2026-12-12 丢过：当时构造没传 log，于是 `log?.call(...)` 全静默——
          // 现象是"输入 token 在 44 万 / 80 万两档交替"，而唯一能区分"全量重发还是
          // 增量链"的那条日志一条都没落盘，只能靠 usage 反推。接线见下方门禁。
          log: mediaLog,
          // 「该端点不支持增量链」的**落盘标记**（每会话一份）。
          // 用户 2026-12-13 的口径：会话内首次试一次（成本低），但**系统重启后不应
          // 再试**——那时上下文可能已上百万字符（实测 1,422,035），再撞一次 400 的
          // 代价与新建会话差两个数量级。落盘后重启读到标记就直接发全量。
          chainMarkFor: (String agentId, String sessionId) => ChainUnsupportedMark(
            ChainUnsupportedMark.fileFor(
              TreePaths(paths.root).sessionDir(agentId, sessionId),
            ),
          ),
          // **端点声明的思考档位**（2026-12-14）：三个端点实测三种行为——
          // Moonshot 对未声明值直接 400、opencode 的 grok 把 max 静默降成 xhigh、
          // DeepSeek 官方全收原样回显。有了声明就能在发出前对齐，三种都不再发生。
          // 读的是 `/models` 的缓存（provider 池 → 单模型缓存），不打 HTTP：
          // 请求是热路径，且 Moonshot RPM=3，现场探测会把配额打爆。
          declaredEffortsFor: (CoreModelConfig config) =>
              effort_decl.declaredEffortsFor(paths, config),
          // `if_vision` 的像素送达链路（Files API 首选，端点不支持时自动回退内联
          // base64）。不接线时模型只拿到附件路径——迁移到插件后曾漏掉这一行。
          visionResolver: WorkspaceVisionFileResolver(
            ioFor: (String agentId) => workspaceIoFor(agentId, ''),
            cache: visionFileCache,
            log: mediaLog,
          ),
          // `if_audio` / `if_video` 的媒体送达链路：只走 Files API 拿 `file_id`
          // （Responses 的 `input_file`），失败如实说明，不内联大 base64。
          mediaResolver: WorkspaceMediaFileResolver(
            ioFor: (String agentId) => workspaceIoFor(agentId, ''),
            cache: visionFileCache,
            log: mediaLog,
          ),
        );
    // 工具表快照的失效出口在引擎上（C6-b）；注入自定义引擎（测试）时没有快照。
    llmEngine = resolvedEngine is LlmAgentEngine ? resolvedEngine : null;
    conversation = ConversationService(
      store: subagentStore,
      hub: hub,
      settings: settings,
      questions: questions,
      compaction: compaction,
      subagents: registry,
      // AC-2 消息机接线：收件箱台账 + 活动状态 + `agent.state` 广播。
      agentInstances: agentInstances,
      engine: resolvedEngine,
    );
    // 系统提示词快照留档（只读/写盘，不参与请求装配）。
    conversation.promptSnapshots = promptSnapshots;
    // 压缩起止 → 会话状态（`compacting`）：界面顶栏标「压缩中」，且压缩期间
    // 用户发的消息先进等待槽（用户 2026-11-28）。放在 conversation 建好之后接线：
    // 压缩服务在它之前构造，接线物是 late 字段。
    compaction.stateSink = conversation.markCompacting;
    // 运行中工具登记表的**会话副作用**：超阈值 warning 落一条 `llm_hidden` 提示
    // （用户 2026-10-03 定：工具卡住必须"看得见"）。迁仓时这行接线丢过，
    // 于是 warning 只剩日志、面板以外无人知道——2026-11-28 补回。
    toolRuns.notice = conversation.sendHiddenNotice;
    // 两级停止（用户 2026-11-28）：
    // ① 点一次：若还有工具在跑 ⇒ 立刻发 `status=stopping`（红键 + 转圈）；
    // ② 再点一次（`force`）：按 `(agent, 会话)` 关掉在途工具 ⇒ 调用立刻收敛、
    //    本机进程树被杀。判据与关闭都只认**该 agent 自己的**运行 ⇒ 不牵连临时员工。
    conversation.hasRunningTools = _hasRunningTools;
    conversation.closeRunningTools = _closeRunningTools;
    teamService = TeamService(
      store: store,
      settings: settings,
      isWorking: conversation.isRunning,
      toolRuns: toolRuns,
      defaultWorkspaceDir: TreePaths(paths.root).defaultWorkspaceDir,
    );
    messageDispatcher = TeamMessageDispatcher(
      store: store,
      teams: teamService,
      deliver:
          ({
            required String agentId,
            required String sessionId,
            required String content,
            String senderId = '',
            String senderName = '',
          }) => conversation.deliver(
            agentId: agentId,
            sessionId: sessionId,
            content: content,
            senderId: senderId,
            senderName: senderName,
          ),
      workspaceDirOf: _workspaceDirOf,
      ioFor: (String agentId) => workspaceIoFor(agentId, ''),
    );
    specService = SpecService(store: store)
      ..ioFor = (String agentId) => workspaceIoFor(agentId, '');
    // Agent 记忆（`agent.memory.get` / `agent.memory.record`）：与 spec 同一条
    // 工作空间解析路径，sessionId 由调用方给出。
    memory = MemoryService(
      ioFor: (String agentId, String sessionId) =>
          workspaceIoFor(agentId, sessionId),
    );
    // 全局提示词：**用户数据**，落在数据根（用户 2026-12-12 P5：不再放 .tree/）。
    //
    // 所有 agent 共用这一份；agent 自己的 `system_prompt` 追加在后槽里
    // （见 `workspace_prompt.dart` 的七段拼装）。
    promptStore = SystemPromptStore(
      ioFor: (String agentId) async => workspaceIoFor(agentId, ''),
      log: (String message) => stderr.writeln('[tree.agent] $message'),
    )..dataRoot = paths.root;

    subagentService.runner = conversation.runSubagent;
    subagentService.onFinished =
        (String owner, String session, String notice, SubagentTag tag) {
          // 唤醒的是**发起者**（`tag.parentId`：真实 agent 或上级临时员工），不是子自己。
          // 传 `tag.id` 会把报告当成子自己的输入，父永远收不到（迁移接线的笔误）。
          // 空 parentId 只可能出现在损坏记录上，兜底回会话主人。
          final String initiator = tag.parentId.trim().isNotEmpty
              ? tag.parentId.trim()
              : owner;
          unawaited(
            conversation.wake(
              agentId: initiator,
              sessionId: session,
              notice: notice,
              subagent: tag,
            ),
          );
        };
    // ── AGENT-MEM M4：记忆段注入 + 异步管道触发 ──────────────────────────
    // ① 记忆段只在**快照重建**时生效（D1）：钉住前先 await 把段算进缓存，
    //    同步拼装函数再从 provider 读缓存，两处（会话生成 / 压缩估算）自动同字节。
    memorySectionProvider = (CoreAgent agent, String _) =>
        _memorySections[agent.id] ?? '';
    // ── 全局基础段：工作空间系统提示词文件（`.self/system_prompt.md`）──────
    // 语义（用户 2026-11-29）：进**全局基础段**（身份段/架构段之后、agent 个人段之前），
    // 但**不承载 Spec**——Spec 只经下面两段出现；未预热过时返回空串（与接线前逐字一致）。
    systemPromptFileProvider = (CoreAgent agent) => promptStore.cached(agent.id);
    // ── UI 渲染能力段：由 UI 插件申报（用户 2026-12-12）─────────────────────
    // 数据源是 `<数据根>/config/ui_render_syntax.json`（UI 插件启动时写），本仓
    // **不维护语法清单**——渲染器在 UI 里，抄一份过来必然漂。这里只读缓存：
    // 空串 = 还没预热 ⇒ 拼装时用一句"未声明"的兜底（见 ui_syntax_prompt.dart）。
    uiSyntaxProvider = (CoreAgent agent) => _uiSyntaxSection;
    // ── Spec 两段（索引 / 已选全文）：只在这个 agent 真能挂规范时才注入 ──────
    // 判据是工具策略里有没有 `spec`（用户 2026-11-29：「90% 情况我都不给 agent spec」）。
    // 没这个工具时注入索引是有害的：它诱导模型去 `spec select` 一个根本调不了的工具，
    // 而工具表里没有它 ⇒ 白烧一轮，还可能被当成"该做没做"。
    // 只看**工具策略**，不看工作空间里有没有规范文件：有文件但没工具，同样不注入。
    specIndexProvider = (CoreAgent agent) => toolPolicyFor(agent.id).allows('spec')
        ? specService.indexSnapshot(agent.id)
        : '';
    selectedSpecsProvider = (CoreAgent agent, String sessionId) =>
        toolPolicyFor(agent.id).allows('spec')
        ? specService.selectedSpecsSnapshot(agent.id, sessionId)
        : '';
    // ── 快照生成点（D1）：钉住提示词之前，把"异步补热"的三件事 await 完 ──────
    // 记忆段 / 全局基础段 / Spec 快照都是"异步补热 + 同步拼装读缓存"；不在钉住前 await，
    // 冷→热的切换会让 [0] system 的字节在会话中途变化，整条前缀缓存作废（known-issues #8）。
    conversation.promptStatePrewarm = (String agentId, String sessionId) async {
      await refreshMemorySection(agentId);
      // 旧位置（.tree/<agent>/.self/system_prompt.md）里的**非出厂**内容迁到数据根。
      //
      // 每进程只跑一次、且只在新全局文件不存在时生效（见
      // `SystemPromptStore.migrateLegacyIfNeeded`）：已经在用的那份绝不被覆盖。
      // 放在 refresh 之前——迁移的结果就是 refresh 要读的那份文件。
      if (!_promptMigrated) {
        _promptMigrated = true;
        try {
          final List<String> ids = store
              .agents()
              .map((CoreAgent a) => a.id)
              .toList(growable: false);
          await promptStore.migrateLegacyIfNeeded(
            ids,
            (String agentId) async => workspaceIoFor(agentId, ''),
          );
        } catch (error) {
          stderr.writeln('[tree.agent] 系统提示词迁移失败：$error');
        }
      }
      await promptStore.refresh(agentId);
      // UI 渲染能力段同样是"异步补热 + 同步拼装读缓存"（per 数据根，与 agent 无关）
      await refreshUiSyntaxSection();
      if (toolPolicyFor(agentId).allows('spec')) {
        await specService.ensureSnapshots(agentId, sessionId);
      }
    };
    // ② 消息落库后跑一次异步管道（单飞 + 失败只记日志，不阻断回答）。
    conversation.memoryTickRequest = _requestMemoryTick;
    // ③ 会话自动命名（TITLE-AUTO）：首条用户消息规则出标题，本轮收尾 LLM 精修。
    conversation.autoTitleRequest = _requestAutoTitle;
    conversation.autoTitleRefineRequest = _requestAutoTitleRefine;
  }

  final AgentDataPaths paths;
  final FileTreeStore store;

  /// **Agent 实例注册表**（AC-1 骨架）：按 agent 懒建，持有活动状态与会话收件箱。
  /// 现有消息路径尚未使用它；AC-2 起由消息机接线。
  late final AgentInstanceRegistry agentInstances;
  late final CoreSettings settings;
  late final FileDomainSettingsSink settingsSink;
  late final SubagentRegistry registry;

  /// 能认出临时员工的 store（[SubagentStore] 装饰器）。
  ///
  /// **唯一**的 "agent 是谁" 解析口径：`agent(sub_…)`、它的历史、工作空间根、
  /// 执行站身份、事件广播的 team 归属都从这里取；对普通 agent 逐项转发给 [store]。
  late final SubagentStore subagentStore;
  late final WsHub hub;
  late final FileTodoStore todoStore;
  late final FileQuestionStore questionStore;
  late final QuestionBroker questions;
  late final TerminalHookManager terminalHooks;
  late final TeamService teamService;
  late final TeamMessageDispatcher messageDispatcher;
  late final SpecService specService;

  /// Agent 记忆服务（`.self/memory.md`）；生产线经执行站命令消费。
  late final MemoryService memory;

  /// 工作空间系统提示词文件（`.self/system_prompt.md`）的读取 / 播种 / 重置。
  ///
  /// 之前**只有写入没有读者**：`prompt reset` 与 `seedIfMissing` 会把它写盘，但
  /// `systemPromptFileProvider` 从未接线，于是那份文件对系统提示词毫无影响
  /// （用户 2026-11-29：「放全局基础段」）。这里接上后，它成为**全局基础段**。
  late final SystemPromptStore promptStore;

  /// 旧位置提示词迁移是否已尝试（每进程一次，见 `promptStatePrewarm`）。
  bool _promptMigrated = false;
  late final SubagentService subagentService;
  late final CompactionService compaction;
  late final ConversationService conversation;

  /// 真实 LLM 引擎（自定义引擎注入时为空）：工具表快照失效走它（C6-b）。
  late final LlmAgentEngine? llmEngine;
  late final UsageLog usageLog;

  /// **系统提示词快照留档**（`data/<agent>/<session>/prompts.jsonl`）。
  ///
  /// 只做回溯与面板展示：不参与请求装配；写失败只记日志。
  late final PromptSnapshotLog promptSnapshots;
  late final LlmJsonCaller llmCaller;

  /// 生成循环与宿主 `tool.call` 共用的工具执行器（构造期创建，只一份）。
  late final StationToolRunner stationToolRunner;

  /// 运行中工具登记表（与核心同一实现；工具编排接线后由工具执行器登记）。
  late final ToolRunRegistry toolRuns = ToolRunRegistry();

  /// 模型池 embedding 客户端（MP-5）：`llm.embed` 宿主命令的唯一出口。
  late final EmbeddingClient _embeddingClient = EmbeddingClient();

  /// 记忆注入段缓存（AGENT-MEM M4 / D1）：`agentId` → 已拼好的 `## 记忆…` 段。
  ///
  /// 进程级共享：`memorySectionProvider` 是全局函数、拿不到数据根，只能按 agentId
  /// 存。生产单数据根无歧义；测试里多个临时数据根靠 [close] 回收本实例写入且未被
  /// 他人覆盖的值（[_writtenSections] 指纹）来隔离。
  static final Map<String, String> _memorySections = <String, String>{};
  final Map<String, String> _writtenSections = <String, String>{};

  /// 记忆管道工厂（测试可注入打桩；生产走 [MemoryPipelineDeps]）。
  Future<MemoryPipeline> Function(String agentId)? memoryPipelineFactory;

  /// **UI 渲染能力段缓存**（用户 2026-12-12：UI 留接口）。
  ///
  /// 与 [_memorySections] 的区别：那份是 **per agent**，这份是 **per 数据根**——
  /// UI 插件申报的是"这台机器上的界面认哪些写法"，与哪个 agent 无关。所以存成
  /// 实例字段（[AgentRuntime] 本身就是每个数据根一个），不需要静态表与跨实例回收。
  ///
  /// 空串 = 还没预热过 / UI 没申报 ⇒ 拼装时走一句兜底（见 `ui_syntax_prompt.dart`）。
  String _uiSyntaxSection = '';

  /// 正在精修标题的 `agentId|sessionId`（同一会话不并发两次模型调用）。
  final Set<String> _refiningTitles = <String>{};

  /// 标题精修**连续失败**计数的 `agentId|sessionId`。
  ///
  /// 精修在**每一轮收尾**都会被触发（成功才把 `title_source` 改成 `auto_final`），
  /// 所以模型持续失败时就是每轮白烧一次调用：连续 3 次后放弃该会话。进程内记忆，
  /// 重启清零（临时性故障不该让会话永久失去精修机会）。
  final Map<String, int> _titleRefineFailures = <String, int>{};

  final Map<String, Future<MemoryPipeline>> _memoryPipelines =
      <String, Future<MemoryPipeline>>{};

  /// 已广播的帧（有上限，测试/排障用；运行期真正出口是 A4 的站内主题）。
  final List<Map<String, dynamic>> frames = <Map<String, dynamic>>[];

  Future<void>? _lastTurn;

  /// 核心执行站命令入口（由插件入口在 hello 后注入；null = 未接线）。
  static StationCommandClient? stationClient;

  /// 本插件自建 `agent_tools` 执行站对外申报的命令。
  ///
  /// 领域原语来自 [kAgentToolCommands]；spec.* 是 S1 新增的规范域命令
  /// （见 [SpecTool.stationCommands]）；宿主能力五条来自 [kAgentHostCommands]
  /// （Q-7 (a)：llm.call / fs.read / tool.call / agent.compact / session.rename）。
  /// 执行站注册（入口）必须用这一份，否则 extra-tools 之类经站调用的插件会被核心
  /// 按“未知命令”拒绝。
  static List<String> get agentToolCommands => <String>[
    ...kAgentToolCommands,
    ...kAgentHostCommands,
    ...SpecTool.stationCommands,
  ];

  /// `agent_tools` 站 readme（在既有领域原语说明后补 spec.* 一句）。
  static String get agentToolsReadme =>
      '$kAgentToolsReadme spec.*：工作空间规范 list / read / select / create / update / reset。';

  /// `agent_loop` 站（AC-5）的命令表与 readme。
  static List<String> get agentLoopCommands => kAgentLoopCommands;

  static String get agentLoopReadme => kAgentLoopReadme;

  /// 本插件 id 与收集站触发入口（入口在 hello 后注入）。
  static String pluginId = 'tree.agent';
  static StationTriggerClient? stationTrigger;

  /// **A4 事件站 id**：入口在 hello 后注册自建广播站时写入；空 = 未接线。
  static String eventsStationId = '';

  /// 把一帧领域事件发布到自建广播站（`station/trigger`）。
  ///
  /// topic 口径与协议包 `StationTopic` 一致：`<plugin_id>.<session_id>.<kind>`。
  /// **payload 原样是旧 WS 帧**——UI 侧只需换收口，不改渲染字段。
  ///
  /// 空 session_id 用 `_` 兜底（topic 三段都不能为空，否则订阅匹配不到）。
  ///
  /// **信封必须自带可证明的归属**：核心的投递闸门（`StationIsolation.checkMessageScope`）
  /// 要求 `team_id` 非空、`mode_key` 合法，缺一个就整条跳过——站点只涨
  /// `skipped_scope`、`board_seq` 不动，订阅者一帧都收不到（现象正是"发消息后界面
  /// 毫无反应"）。帧里的 `agent_id` / `session_id` 有两种摆法（顶层，或 `data` 里，
  /// 如 `agent_status`），这里两种都认，并按 agent 的**有效团队归属**补 `team_id`。
  void _publishAgentEvent(Map<String, dynamic> frame) {
    final StationTriggerClient? trigger = stationTrigger;
    final String stationId = eventsStationId;
    if (trigger == null || stationId.isEmpty) return;
    final Map<String, dynamic> data = frame['data'] is Map
        ? (frame['data'] as Map).map(
            (dynamic k, dynamic v) => MapEntry(k.toString(), v),
          )
        : const <String, dynamic>{};
    String field(String key) =>
        (frame[key] ?? data[key] ?? '').toString().trim();
    final String agentId = field('agent_id');
    final String sessionId = field('session_id');
    final String kind = (frame['type'] ?? 'event').toString().trim();
    if (kind.isEmpty) return;
    final String mode = (frame['mode_key'] ?? frame['mode'] ?? 'local')
        .toString()
        .trim();
    final String teamId = _effectiveTeamOf(agentId);
    final Map<String, dynamic> scope = <String, dynamic>{
      'mode_key': mode == 'ssh' ? 'ssh' : 'local',
      if (teamId.isNotEmpty) 'team_id': teamId,
      if (agentId.isNotEmpty) 'agent_id': agentId,
      if (sessionId.isNotEmpty) 'session_id': sessionId,
    };
    final String topic =
        '$pluginId.${sessionId.isEmpty ? '_' : sessionId}.$kind';
    // 单向：投递结果不回灌业务（与核心 announce 同口径）；失败只留日志。
    unawaited(
      trigger(
            stationId,
            frame,
            <String, dynamic>{'plugin_id': pluginId},
            scope,
            topic: topic,
          )
          .then(_noteDelivery)
          .catchError((Object error) => <String, dynamic>{'ok': false}),
    );
  }

  /// 投递结果为 0 且带跳过原因时留一条日志（**同一原因只报一次**，帧是高频的）。
  ///
  /// 没有这条，站点闸门拒绝就只剩计数在涨，现象是"界面什么都没发生"。
  Map<String, dynamic> _noteDelivery(Map<String, dynamic> reply) {
    final Object? result = reply['result'];
    if (reply['ok'] != true || result is! Map) return reply;
    final Object? skipped = result['skipped'];
    final Object? delivered = result['delivered'];
    if (skipped is! List || skipped.isEmpty) return reply;
    if (delivered is num && delivered > 0) return reply;
    final String reason = skipped.join('；');
    if (reason == _lastDropReason) return reply;
    _lastDropReason = reason;
    stderr.writeln('[tree.agent] 事件站投递被跳过（$reason）');
    return reply;
  }

  /// 上一次已上报的投递跳过原因（去重，避免每帧一条日志）。
  String _lastDropReason = '';

  /// agent 的**有效团队归属**：成员取 `team_id`，顶层 agent 自成一队。
  ///
  /// 与 `TeamService.teamIdOf` / `_teamOfFor` 同一口径；解析不出（未知 id）时留空
  /// ⇒ 交给核心 fail-closed 拒投，不猜一个 team 蒙混过去。
  String _effectiveTeamOf(String agentId) {
    if (agentId.isEmpty) return '';
    final CoreAgent? agent = subagentStore.agent(agentId);
    if (agent == null) return '';
    final String team = agent.teamId.trim();
    return team.isEmpty ? agent.id : team;
  }

  /// 其它插件贡献的工具（最近一次采集结果）。
  final List<ContributedTool> contributedTools = <ContributedTool>[];

  /// 本机工作空间租约缓存：`根目录` → 执行站返回的 `local_lease_id`。
  ///
  /// **租约表在 `local_executor` 那边**（契约 §8.3）：核心不再持有 `_workspaces`，
  /// 也不再往 arguments 里注入 `root`。同一根只登记一次。
  final Map<String, String> _localLeases = <String, String>{};

  /// SSH 工作空间租约缓存：`agentId + ssh 指纹` → (lease_id, conn_id, 远端根)。
  ///
  /// 与本机侧同构：远端根由 `ssh_executor` 执行站自己登记持有（`ssh.lease.register`），
  /// tree.agent 只缓存它的句柄。
  final Map<String, _SshWorkspaceLease> _sshLeases =
      <String, _SshWorkspaceLease>{};

  static final Map<String, AgentRuntime> _byRoot = <String, AgentRuntime>{};

  /// 本进程是否**正在续跑**（`hello` 带 `resume_dump_id`）。
  ///
  /// 冷启动清扫（[MessageInbox.markOrphansFailed]）必须跳过这种情况：续跑自己会按
  /// 台账 `inflight` 收尾并播一条可见提示，先扫一遍会把「恰好一次的中断提示」吞掉、
  /// 也会让续跑报告变成 0 interrupted（计划 §4.6-② 的顺序要求）。
  static bool resumingFromSnapshot = false;

  /// 取（或创建）某个数据根的运行时。
  ///
  /// **数据接管**（agent_pluginization.md §4.5）在这里做：它是"本进程第一次
  /// 碰这个数据根"的唯一入口。原地接管（文件位置与格式不变），首次只备份一次
  /// `agents/` + `data/`（`config/takeover.json` 为标记）。接管失败**不阻断业务**：
  /// 标记未写 = 未接管，用户数据原样可用，下次启动会再试一遍。
  static AgentRuntime forDataDir(String dataDir) {
    final String root = p.normalize(Directory(dataDir).absolute.path);
    return _byRoot.putIfAbsent(root, () {
      final AgentDataPaths paths = AgentDataPaths(root);
      final TakeoverReport takeover = takeOverData(paths);
      if (!takeover.ok && !takeover.alreadyTakenOver) {
        stderr.writeln('[tree.agent] 数据接管未完成（继续使用现有数据）：${takeover.error}');
      }
      final AgentRuntime runtime = AgentRuntime(paths: paths);
      // 冷启动清扫：此刻台账里的 `inflight` 一定属于**上一世**（本进程还没跑过
      // 任何一轮）。不调 `MessageInbox.recover()`——它把 inflight 改回 pending ⇒
      // 重跑 ⇒ 工具副作用重复。续跑在场时跳过（续跑自己会收），见
      // [resumingFromSnapshot]。
      if (!resumingFromSnapshot) {
        unawaited(runtime._sweepOrphanInflight());
      }
      return runtime;
    });
  }

  /// 把本数据根所有会话台账里遗留的 `inflight` 收成 `failed`（幂等，不重放）。
  Future<void> _sweepOrphanInflight() async {
    int swept = 0;
    try {
      for (final CoreAgent agent in store.agents()) {
        if (registry.isSubagent(agent.id)) continue;
        for (final CoreSession session in store.sessions(agent.id)) {
          final MessageInbox inbox = agentInstances
              .instanceOf(agent.id)
              .inbox(session.sessionId);
          swept += await inbox.markOrphansFailed();
        }
      }
    } catch (error) {
      stderr.writeln('[tree.agent] 冷启动清扫在途台账失败（不影响启动）：$error');
      return;
    }
    if (swept > 0) {
      stderr.writeln('[tree.agent] 冷启动清扫：$swept 条上一世遗留的在途轮次按中断收尾（不重放）');
    }
  }

  /// 当前进程里**活着的**运行时（热重启转储用；`close()` 会把自己从表中摘掉）。
  static List<AgentRuntime> get activeRuntimes =>
      _byRoot.values.toList(growable: false);

  /// 测试用：关掉全部缓存运行时。
  static Future<void> debugCloseAll() async {
    for (final AgentRuntime runtime in _byRoot.values.toList()) {
      await runtime.close();
    }
    _byRoot.clear();
  }

  /// 本数据根的**可续跑状态**（热重启转储；纯 JSON，跨进程边界）。
  ///
  /// 只转储"下一世真的用得上的东西"：数据根 + 会话服务的调度/台账视角。
  ///
  /// 正在跑的 LLM 流与工具调用不可序列化，但**不代表那一轮作废**：历史就是这一轮的
  /// 持久化进度，续跑时按台账 `inflight` + 历史末尾决定"接着跑 / 只补终态 / 收尾"
  /// （见 [ConversationService.resumeFromSnapshot]）。
  Map<String, dynamic> suspendSnapshot() => <String, dynamic>{
    'root': paths.root,
    'conversation': conversation.suspendSnapshot(),
  };

  /// 从上一世快照续跑（台账收尾 + `pending` 重新入队）。
  ///
  /// 不认识 / 缺字段的快照按空对象处理：续跑失败一律降级为冷启动，
  /// **不能**因为快照形状漂移让插件起不来（不变量：续跑不是启动前置）。
  Future<InboxResumeReport> resumeSnapshot(Map<String, dynamic> snapshot) {
    // 续跑路径先收上一世遗留的提问（硬杀后记录仍是 pending、卡片停在等待态），
    // 再按台账收尾轮次。两步都只在新世执行一次。
    questions.cancelRemnants();
    final Object? raw = snapshot['conversation'];
    final Map<String, dynamic> conversationState = raw is Map
        ? <String, dynamic>{
            for (final MapEntry<dynamic, dynamic> entry in raw.entries)
              entry.key.toString(): entry.value,
          }
        : <String, dynamic>{};
    return conversation.resumeFromSnapshot(conversationState);
  }

  /// 解析会话（与 `ConversationService._resolveSession` 同口径）。
  ///
  /// 返回是否本次新建；新建时同样广播 `session_created`（前端据此即时入列）。
  ({CoreSession session, bool created}) resolveSession(
    CoreAgent agent,
    String sessionId,
    String content,
  ) {
    if (sessionId.isEmpty) {
      final CoreSession created = store.createSession(
        agent.id,
        title: _titleFrom(content),
      )!;
      _broadcastSessionCreated(agent.id, created);
      return (session: created, created: true);
    }
    final CoreSession? existing = store.session(agent.id, sessionId);
    if (existing != null) return (session: existing, created: false);
    final CoreSession created = store.createSession(
      agent.id,
      sessionId: sessionId,
    )!;
    _broadcastSessionCreated(agent.id, created);
    return (session: created, created: true);
  }

  void _broadcastSessionCreated(String agentId, CoreSession session) {
    hub.broadcast(<String, dynamic>{
      'type': WsOutboundType.sessionCreated,
      'data': <String, dynamic>{
        'agent_id': agentId,
        'session_id': session.sessionId,
        'title': session.title,
      },
    });
  }

  /// 会话尚无标题时的兜底：与自动命名规则段同一份清洗逻辑。
  static String _titleFrom(String content) {
    final String title = autoTitleFromMessage(content);
    return title.isEmpty ? '新会话' : title;
  }

  /// 发送一条用户消息：落库 + 打断同会话在途轮次 + 入队生成。
  ///
  /// 返回 C-08 的成功体；agent 不存在返回 null（端点回 404）。
  /// **不等待本轮生成**——端点立刻回 200，帧通过 [frames] / 站内主题推送。
  Future<Map<String, dynamic>?> sendMessage({
    required String agentId,
    required String content,
    String sessionId = '',
    List<dynamic>? attachments,
  }) async {
    if (subagentStore.agent(agentId) == null) return null;
    await refreshContributedTools(agentId: agentId);
    final CoreAgent agent = subagentStore.agent(agentId)!;
    final (:CoreSession session, :bool created) = resolveSession(
      agent,
      sessionId,
      content,
    );
    final Future<void> turn = conversation.handleUserMessage(<String, dynamic>{
      'agent_id': agentId,
      'content': content,
      'session_id': session.sessionId,
      'attachments': attachments ?? const <dynamic>[],
    });
    _lastTurn = turn;
    unawaited(
      turn
          .whenComplete(() {
            if (identical(_lastTurn, turn)) _lastTurn = null;
          })
          .catchError((Object _) {}),
    );
    return <String, dynamic>{
      'success': true,
      'agent_id': agentId,
      'session_id': session.sessionId,
      'session_created': created,
    };
  }

  /// 停止该 agent，返回 C-08 摘要。
  ///
  /// 作用域由 [sessionId] 决定：非空 = **会话级**（只停这一条会话，**不**级联团队
  /// 成员）；空 = **agent 级**（TOP 级联团队树，成员只停自己）。
  ///
  /// 收件人是临时员工（`sub_…`）时按会话名册解析归属，只停它（含本会话下级）在
  /// 该会话的轮次——不再因为"真实 agent 名册里查不到"而 404。
  /// agent 不存在返回 null（端点回 404）。
  Map<String, dynamic>? cancel(
    String agentId, {
    String sessionId = '',
    bool force = false,
  }) {
    // 先判临时员工：它们不在 readAgentRecords 的名册里。
    if (registry.isSubagent(agentId)) {
      CoreSubagent? record = registry.handle(agentId);
      if (record == null) {
        // 名册还没装载（冷启动 / 尚未被本进程加载）：遍历真实 agent 的会话做一次
        // 有界兜底装载，再查一次。
        for (final CoreAgent agent in store.agents()) {
          if (registry.isSubagent(agent.id)) continue;
          for (final CoreSession session in store.sessions(agent.id)) {
            registry.ensureSession(agent.id, session.sessionId);
            record = registry.handle(agentId);
            if (record != null) break;
          }
          if (record != null) break;
        }
      }
      if (record == null) return null;
      final String sid = sessionId.isEmpty ? record.sessionId : sessionId;
      final bool running = conversation.cancelSession(
        agentId,
        sid,
        force: force,
      );
      if (!running) {
        hub.broadcast(<String, dynamic>{
          'type': WsOutboundType.agentStatus,
          'data': <String, dynamic>{
            'agent_id': record.ownerAgentId,
            'session_id': sid,
            'status': 'idle',
            'subagent_id': agentId,
            'own_running': false,
            'subagent_running': false,
          },
        });
      }
      return <String, dynamic>{
        'cascade': false,
        'cascade_ids': <String>[agentId],
        'cancelled': running ? <String>[agentId] : <String>[],
        'idle': running ? <String>[] : <String>[agentId],
        'any_running': running,
      };
    }
    final List<AgentRecord> records = readAgentRecords(paths);
    AgentRecord? self;
    for (final AgentRecord record in records) {
      if (record.id == agentId) {
        self = record;
        break;
      }
    }
    if (self == null) return null;
    // 会话级停止不级联团队成员：团队成员是跨会话的独立 agent。
    final bool cascade = sessionId.isEmpty && self.teamId.isEmpty;
    final List<String> ids = cascade
        ? <String>[
            agentId,
            ...rosterOf(records, self).map((AgentRecord m) => m.id),
          ]
        : <String>[agentId];
    final List<String> cancelled = <String>[];
    final List<String> idle = <String>[];
    for (final String id in ids) {
      final bool running = sessionId.isEmpty
          ? conversation.cancelAgent(id, force: force)
          : conversation.cancelSession(id, sessionId, force: force);
      if (running) {
        cancelled.add(id);
      } else {
        idle.add(id);
        hub.broadcast(<String, dynamic>{
          'type': WsOutboundType.agentStatus,
          'data': <String, dynamic>{
            'agent_id': id,
            'status': 'idle',
            if (sessionId.isNotEmpty) 'session_id': sessionId,
            if (sessionId.isNotEmpty) 'session_running': false,
            'own_running': false,
          },
        });
      }
    }
    return <String, dynamic>{
      'cascade': cascade,
      'cascade_ids': ids,
      'cancelled': cancelled,
      'idle': idle,
      'any_running': cancelled.isNotEmpty,
    };
  }

  /// 显式重建目标 agent 的远端 SSH 链路（UI 的重连按钮走 REST 委派这条）。
  ///
  /// 命令表里**没有** `ssh.reconnect`，也不该有：两侧执行站各 10 条命令逐字对称，
  /// "重连"不是本机侧没有的能力。它落在 `ssh.lease.register` 上——那条命令本来就是
  /// "确保这条隧道在、并把租约登记回来"：链路已 `down` ⇒ 清零退避重来（见
  /// ssh_executor 的约定 4）；链路健康 ⇒ 复用不动（与 `tunnel.reconnect` 对健康
  /// 通道是 no-op 同一口径）。先丢缓存句柄，保证调用方拿到的是这一轮真实可用的连接。
  Future<Map<String, dynamic>> reconnectSsh(String agentId) async {
    final CoreAgent? agent = subagentStore.agent(agentId);
    final SshConfig? ssh = agent == null
        ? null
        : teamSshConfigFor(agent, store.agent);
    if (ssh == null) {
      throw StateError('该 agent 不是 SSH 工作空间：没有可重连的远端链路');
    }
    final _SshWorkspaceLease? dropped = _sshLeases.remove(
      _sshLeaseKey(agentId, ssh),
    );
    final _SshWorkspaceLease lease = await _sshLeaseFor(agentId, ssh);
    return <String, dynamic>{
      'ok': true,
      'lease_id': lease.leaseId,
      'conn_id': lease.connId,
      'root': lease.root,
      // 「这一次是否丢弃过一条旧句柄」——调用方据此区分"重建"与"本来就是好的"。
      'stale': dropped != null,
    };
  }

  /// `tool_runs` 工具：作用域 = 本 agent + 直属下级，关闭落到同一登记表。
  Future<ToolOutcome> runToolRuns(ToolInvocation invocation) async {
    final String action = (invocation.arguments['action'] ?? '')
        .toString()
        .trim()
        .toLowerCase();
    if (action == 'close') {
      final String handle = (invocation.arguments['handle'] ?? '')
          .toString()
          .trim();
      if (handle.isNotEmpty && terminalHooks.find(handle) != null) {
        return terminalHooks.cancel(handle);
      }
    }
    final ToolRunsScope scope = ToolRunsScope(
      registry: toolRuns,
      teamService: teamService,
      subagents: subagentService,
    );
    final ToolOutcome base = await ToolRunsTool.run(invocation, scope);
    if (action != 'list') return base;
    final List<HookRun> hooks = terminalHooks.listVisible(
      invocation.agentId,
      invocation.sessionId,
    );
    if (hooks.isEmpty) return base;
    final String extra = <String>[
      '后台终端任务（terminal hook）：',
      for (final HookRun run in hooks) '- ${run.describe()}',
    ].join('\n');
    return ToolOutcome('${base.content}\n\n$extra', isError: base.isError);
  }

  /// `spec` 工具的执行入口：解析工作空间后交给 [SpecTool]（工具层共用）。
  Future<ToolOutcome> _runSpecTool(ToolInvocation invocation) async {
    final WorkspaceIO? io = await workspaceIoFor(
      invocation.agentId,
      invocation.sessionId,
    );
    return SpecTool.run(invocation, specService, io);
  }

  /// `memory` 工具（AGENT-MEM M4）：写库 / 检索 / 归档，落在数据根记忆库。
  ///
  /// 与 REST（memory_delegate）同一存储（[MemoryDb]），UI 与模型看到同一份。
  Future<ToolOutcome> _runMemoryTool(ToolInvocation invocation) async {
    final MemoryDb db = await MemoryDbRegistry.openAt(
      paths.root,
      invocation.agentId,
      log: (String message) => stderr.writeln('[tree.agent] $message'),
    );
    final String text = await runMemoryTool(
      db: db,
      agentId: invocation.agentId,
      sessionId: invocation.sessionId,
      arguments: invocation.arguments,
      textEmbedder: (String value) =>
          embedMemoryText(invocation.agentId, value),
    );
    return ToolOutcome(text);
  }

  /// `handover` 工具（上下文交接）：只登记待生效记录，不直接改上下文。
  ///
  /// 真正的“写摘要 + 推进水位线 + 重建请求”在下一轮 LLM 调用前由会话层做
  /// （工具批必须原子，不能在批中间切历史）。
  Future<ToolOutcome> _runHandoverTool(ToolInvocation invocation) async {
    if (registry.isSubagent(invocation.agentId)) {
      return const ToolOutcome('临时员工不支持 handover：它没有自己的会话水位线', isError: true);
    }
    final String summary = (invocation.arguments['summary'] ?? '')
        .toString()
        .trim();
    if (summary.isEmpty) {
      return const ToolOutcome('handover 需要非空 summary', isError: true);
    }
    // 交接说明会进系统提示词侧，必须设上限：64 KiB 足够写目标/约束/文件清单。
    const int maxChars = 64 * 1024;
    if (summary.length > maxChars) {
      return ToolOutcome(
        'handover summary 过长（${summary.length} 字，上限 $maxChars）',
        isError: true,
      );
    }
    final String sessionId = invocation.sessionId.trim().isEmpty
        ? CoreSession.defaultSessionId
        : invocation.sessionId.trim();
    if (store.session(invocation.agentId, sessionId) == null) {
      return ToolOutcome('handover 登记的会话不存在：$sessionId', isError: true);
    }
    final bool ok = store.setPendingHandover(
      invocation.agentId,
      sessionId,
      summary: summary,
      toolId: invocation.id,
    );
    if (!ok) {
      return const ToolOutcome('handover 登记失败：会话写入失败', isError: true);
    }
    return ToolOutcome(
      '已登记上下文交接（${summary.length} 字）：本轮工具批结束后生效，'
      '下一轮请求从「系统提示词 + 交接说明」重新开始。',
    );
  }

  /// 用当前 embedding 模型把一段文本向量化（D13）。
  ///
  /// 供 `memory` 工具写入 / 检索与 REST 快照外的手动写入共用；无模型或调用失败
  /// 都返回 `vector = null`（调用方回退 lexical），只记日志不阻断业务。
  Future<({String modelId, List<double>? vector})> embedMemoryText(
    String agentId,
    String text,
  ) async {
    final String trimmed = text.trim();
    if (trimmed.isEmpty) {
      return (modelId: '', vector: null);
    }
    try {
      final MemoryDb db = await MemoryDbRegistry.openAt(paths.root, agentId);
      final MemoryConfig config = await db.readConfig();
      final CoreModelConfig? model = resolveEmbeddingModel(
        config,
        settings.domain,
      );
      if (model == null) return (modelId: '', vector: null);
      final EmbeddingClient client = EmbeddingClient();
      try {
        final EmbeddingResult result = await client.embed(
          model: model,
          inputs: <String>[trimmed],
        );
        return (
          modelId: model.modelId,
          vector: result.vectors.isEmpty || result.vectors.first.isEmpty
              ? null
              : result.vectors.first,
        );
      } finally {
        client.close();
      }
    } catch (error) {
      _memoryLog('记忆文本向量化失败（$agentId）：$error');
      return (modelId: '', vector: null);
    }
  }

  /// 重算并缓存某 agent 的记忆注入段（AGENT-MEM M4 / D1）。
  ///
  /// 只由 [ConversationService.promptStatePrewarm] 在**钉住前**调用：快照一旦钉住，
  /// 后续管道更新不再改当前会话字节。token 口径与模型侧一致
  /// （`settings.model(...).tokenScale`，见 `util/tokens.dart`）。
  Future<String> refreshMemorySection(String agentId) async {
    final CoreAgent? agent = store.agent(agentId);
    if (agent == null) return '';
    final MemoryDb db = await MemoryDbRegistry.openAt(
      paths.root,
      agentId,
      log: _memoryLog,
    );
    final MemoryConfig config = await db.readConfig();
    final List<MemoryRecord> records = await db.readAll();
    final double scale =
        settings.model(agent.modelId)?.tokenScale ?? tokens.defaultTokenScale;
    final String section = buildMemorySection(
      records: records,
      config: config,
      tokenScale: scale,
    );
    _memorySections[agentId] = section;
    _writtenSections[agentId] = section;
    return section;
  }

  /// 重算并缓存 UI 渲染能力段（用户 2026-12-12：UI 留接口）。
  ///
  /// 只由 [ConversationService.promptStatePrewarm] 在**钉住前**调用（与
  /// [refreshMemorySection] 同一时机与同一理由：冷→热的切换会让 `[0] system`
  /// 的字节在会话中途变一次，整条前缀缓存作废，见 known-issues #8）。
  ///
  /// 读的是 UI 插件写的数据根文件；**读不到就缓存空串**（= 拼装时用兜底段），
  /// 绝不在本仓维护第二份语法清单。
  Future<String> refreshUiSyntaxSection() async {
    final UiRenderSyntaxSnapshot? snapshot =
        await readUiRenderSyntax(paths.root);
    _uiSyntaxSection = uiSyntaxSection(snapshot);
    return _uiSyntaxSection;
  }

  /// 会话自动命名——规则段（TITLE-AUTO T1，fire-and-forget）。
  ///
  /// 只处理「从未命名 + 首条消息是用户正文」的会话：规则标题立刻可见，
  /// 之后由 T2 的 LLM 精修覆盖。失败只写日志，绝不打断回答。
  void _requestAutoTitle(String agentId, String sessionId) {
    unawaited(_autoTitle(agentId, sessionId));
  }

  Future<void> _autoTitle(String agentId, String sessionId) async {
    try {
      if (!settings.domain.autoTitle) return;
      final CoreSession? session = store.session(agentId, sessionId);
      if (session == null) return;
      // 只覆盖「从未命名」：manual 是用户改的，auto / auto_final 是自动命名
      // 自己的产物（后者已定稿），都不该被规则段再次改写。
      if (session.titleSource.isNotEmpty) return;
      await store.ensureMessagesLoaded(agentId, sessionId);
      final List<CoreMessage> messages = store.messages(agentId, sessionId);
      // 只看首条：出现第二条时标题应该已经定了，规则段不再介入。
      if (messages.length != 1) return;
      final CoreMessage first = messages.first;
      if (first.role != 'user') return;
      final String title = autoTitleFromMessage(first.content);
      if (title.isEmpty) return;
      _renameSessionTitle(
        agentId,
        sessionId,
        title,
        source: CoreSession.titleSourceAuto,
      );
    } catch (error) {
      _memoryLog('会话自动命名失败（$agentId|$sessionId）：$error');
    }
  }

  /// 会话自动命名——LLM 精修段（TITLE-AUTO T2，fire-and-forget）。
  ///
  /// 只处理规则段刚写过、且尚未精修的会话；模型失败 / 未配置时保留规则标题。
  void _requestAutoTitleRefine(String agentId, String sessionId) {
    unawaited(_refineAutoTitle(agentId, sessionId));
  }

  Future<void> _refineAutoTitle(String agentId, String sessionId) async {
    final String key = '$agentId|$sessionId';
    if (!_refiningTitles.add(key)) return;
    if ((_titleRefineFailures[key] ?? 0) >= 3) return;
    try {
      final DomainSettings domain = settings.domain;
      if (!domain.autoTitle || !domain.autoTitleRefine) return;
      final CoreSession? session = store.session(agentId, sessionId);
      if (session == null) return;
      // 只有规则段刚写、尚未精修的标题才允许覆盖；manual / auto_final 都不动。
      if (session.titleSource != CoreSession.titleSourceAuto) return;
      await store.ensureMessagesLoaded(agentId, sessionId);
      final List<CoreMessage> messages = store.messages(agentId, sessionId);
      String userMessage = '';
      String agentReply = '';
      for (final CoreMessage message in messages) {
        if (message.kind != 'text' || message.content.trim().isEmpty) continue;
        if (message.role == 'user' && userMessage.isEmpty) {
          userMessage = message.content;
        } else if (message.role == 'agent') {
          agentReply = message.content;
        }
      }
      if (userMessage.isEmpty) return;
      // 模型链（局部优先）：该 agent 的后台异步处理模型 > 全局标题专用模型 >
      // agent 主模型。
      final MemoryDb db = await MemoryDbRegistry.openAt(paths.root, agentId);
      final MemoryConfig memoryConfig = await db.readConfig();
      String modelId = memoryConfig.asyncLlmModel.trim();
      if (modelId.isEmpty) modelId = domain.titleLlmModel.trim();
      if (modelId.isEmpty) {
        modelId = (store.agent(agentId)?.modelId ?? '').trim();
      }
      if (modelId.isEmpty) return;
      final Map<String, dynamic> reply = await llmCaller.call(
        agentId: agentId,
        modelId: modelId,
        prompt: buildAutoTitleRefinePrompt(
          userMessage: userMessage,
          agentReply: agentReply,
        ),
        system: autoTitleSystemPrompt,
        responseFormat: 'text',
      );
      // 本次请求是 `responseFormat: 'text'`（**不发** `response_format`，为保住对话
      // 前缀缓存）：端点回的是**纯文本标题**，不是 JSON。而 `LlmJsonCaller` 的成功
      // 口径是"回包能解析成 JSON"，所以这条路上 `error` 必然非空
      // （`error_kind: json_parse`），真正的标题由 `text` 原样带回。
      //
      // 以前这里先判 `error` ⇒ 每次都判失败、退回规则标题：现场 70 个会话
      // 0 个 `auto_final`，日志里每轮收尾一条"模型正文不是合法 JSON"。
      final String title = cleanRefinedTitle('${reply['text'] ?? ''}');
      if (title.isEmpty) {
        final String error = '${reply['error'] ?? ''}';
        _titleRefineFailures[key] = (_titleRefineFailures[key] ?? 0) + 1;
        _memoryLog(
          '会话标题精修失败（$agentId|$sessionId）：'
          '${error.isEmpty ? '模型没有给出可用标题' : error}',
        );
        return;
      }
      _titleRefineFailures.remove(key);
      _renameSessionTitle(
        agentId,
        sessionId,
        title,
        source: CoreSession.titleSourceAutoFinal,
      );
    } catch (error) {
      _titleRefineFailures[key] = (_titleRefineFailures[key] ?? 0) + 1;
      _memoryLog('会话标题精修异常（$agentId|$sessionId）：$error');
    } finally {
      _refiningTitles.remove(key);
    }
  }

  /// 写标题 + 广播 `session_renamed`（手动 `session.rename` 与自动命名共用）。
  bool _renameSessionTitle(
    String agentId,
    String sessionId,
    String title, {
    required String source,
  }) {
    if (!store.renameSession(agentId, sessionId, title, source: source)) {
      return false;
    }
    hub.broadcast(<String, dynamic>{
      'type': WsOutboundType.sessionRenamed,
      'data': <String, dynamic>{
        'agent_id': agentId,
        'session_id': sessionId,
        'title': title,
      },
    });
    return true;
  }

  /// 记忆管道的生产触发（fire-and-forget）：不阻塞对话，失败只写日志。
  void _requestMemoryTick(String agentId, String sessionId) {
    unawaited(_tickMemory(agentId, sessionId));
  }

  Future<void> _tickMemory(String agentId, String sessionId) async {
    try {
      final MemoryPipeline pipeline = await _memoryPipelineOf(agentId);
      final PipelineTickResult result = await pipeline.tick(
        agentId: agentId,
        sessionId: sessionId,
      );
      if (result.errors.isNotEmpty &&
          !result.errors.every((String e) => e.contains('已在运行'))) {
        _memoryLog('记忆管道（$agentId|$sessionId）：${result.errors.join('；')}');
      }
    } catch (error) {
      _memoryLog('记忆管道失败（$agentId|$sessionId）：$error');
    }
  }

  /// 按 agent 懒建管道并复用（单飞在 [MemoryPipeline.tick] 内）。
  Future<MemoryPipeline> _memoryPipelineOf(String agentId) =>
      _memoryPipelines.putIfAbsent(agentId, () {
        final Future<MemoryPipeline> Function(String agentId)? factory =
            memoryPipelineFactory;
        if (factory != null) return factory(agentId);
        final CoreAgent? agent = store.agent(agentId);
        return MemoryPipelineDeps(
          llmCaller: llmCaller,
          domain: settings.domain,
          dataRoot: paths.root,
        ).build(agentId, agentModelId: agent?.modelId ?? '', log: _memoryLog);
      });

  void _memoryLog(String message) => stderr.writeln('[tree.agent] $message');

  /// 领域工具原语（extra-tools 插件经自建执行站调用）。
  Future<Map<String, dynamic>> handleAgentToolCommand(
    String command,
    Map<String, dynamic> arguments,
    Map<String, dynamic> scope,
  ) async {
    final String agentId = (scope['agent_id'] ?? '').toString();
    if (agentId.isEmpty || subagentStore.agent(agentId) == null) {
      return <String, dynamic>{'text': 'agent 不存在：$agentId', 'is_error': true};
    }
    final String rawSession = (scope['session_id'] ?? '').toString();
    final String sessionId = rawSession.isEmpty
        ? 'session_default'
        : rawSession;
    final ToolInvocation invocation = ToolInvocation(
      id: 'extra-tools-$command',
      name: command.split('.').first,
      arguments: arguments,
      agentId: agentId,
      sessionId: sessionId,
    );
    switch (command) {
      case 'todo.get':
        return _todoReply(todoStore.read(agentId, sessionId));
      case 'todo.set':
      case 'todo.update':
        final List<TodoItem> current = todoStore.read(agentId, sessionId);
        final List<Map<String, dynamic>> raw = <Map<String, dynamic>>[
          for (final Object? item
              in (arguments['todos'] as List<dynamic>? ?? const <dynamic>[]))
            if (item is Map)
              item.map((dynamic k, dynamic v) => MapEntry(k.toString(), v)),
        ];
        if (raw.isEmpty) {
          return const <String, dynamic>{
            'text': 'todos 不能为空',
            'is_error': true,
          };
        }
        final Map<String, TodoItem> byId = <String, TodoItem>{
          for (final TodoItem item in current) item.id: item,
        };
        for (int i = 0; i < raw.length; i++) {
          final Map<String, dynamic> item = raw[i];
          final String content = (item['content'] ?? '').toString().trim();
          if (content.isEmpty) {
            return <String, dynamic>{
              'text': '第 ${i + 1} 项缺少 content',
              'is_error': true,
            };
          }
          final String id = (item['id'] ?? 't${i + 1}').toString();
          byId[id] = TodoItem(
            id: id,
            content: content,
            status: (item['status'] ?? 'pending').toString(),
            progress: (item['progress'] as num?)?.toInt() ?? 0,
            updatedAt: DateTime.now().millisecondsSinceEpoch,
          );
        }
        final List<TodoItem> next = command == 'todo.update'
            ? <TodoItem>[
                for (final TodoItem item in current) byId[item.id] ?? item,
              ]
            : byId.values.toList();
        todoStore.write(agentId, sessionId, next);
        return _todoReply(next);
      case 'todo.clear':
        todoStore.write(agentId, sessionId, <TodoItem>[]);
        return const <String, dynamic>{
          'text': '已清空待办。',
          'todos': <Map<String, dynamic>>[],
          'is_error': false,
        };
      case 'question.ask':
        final List<AskedQuestion> asked = <AskedQuestion>[];
        final Object? rawQuestions = arguments['questions'];
        if (rawQuestions is List) {
          for (final Object? raw in rawQuestions) {
            if (raw is Map) {
              asked.add(
                AskedQuestion.fromJson(
                  raw.map((dynamic k, dynamic v) => MapEntry(k.toString(), v)),
                ),
              );
            }
          }
        }
        if (asked.isEmpty) {
          final String question = (arguments['question'] ?? '')
              .toString()
              .trim();
          if (question.isEmpty) {
            return const <String, dynamic>{
              'text': 'question.ask 需要 question',
              'is_error': true,
            };
          }
          // 单问简写**必须带上候选**：schema 里 question / options 是一对，
          // 只取 question 会让前端拿不到按钮（用户会以为"候选没渲染"）。
          final Object? rawOptions = arguments['options'];
          final List<String> options = rawOptions is List
              ? <String>[
                  for (final Object? option in rawOptions)
                    if (option != null) option.toString(),
                ]
              : const <String>[];
          asked.add(AskedQuestion.single(question, options));
        }
        // **归属改写**（question_broker 的文档口径）：临时员工没有自己的会话，
        // 提问卡片与提问记录都要归集到**会话主人**（agent_id=主人、session_id=
        // 主人会话），否则前端按 agent 过滤时会被当成"别的 agent 的帧"丢掉，
        // 卡片也会落到 `sub_…` 名下查不到。它自己的身份用 subagent_* 标记带上。
        final CoreSubagent? askSub = registry.isSubagent(agentId)
            ? registry.handle(agentId)
            : null;
        final QuestionOutcome outcome = await questions.ask(
          AskQuestionRequest(
            agentId: askSub?.ownerAgentId ?? agentId,
            sessionId: sessionId,
            questions: asked,
            isCancelled: () => false,
            subagentId: askSub?.id ?? '',
            subagentName: askSub?.name ?? '',
            subagentParentId: askSub?.parentId ?? '',
            subagentLevel: askSub?.level ?? 0,
          ),
        );
        // fail-closed：唤醒不等于拿到了答案。非取消却一条答案都没收到时，绝不能
        // 回一个"成功但空白"的结果（模型会以为答案丢了）；给可读错误让它重问。
        if (!outcome.cancelled && outcome.answers.isEmpty) {
          return <String, dynamic>{
            'text':
                '提问已被唤醒，但未取到任何作答内容（answers 为空）：'
                '请重新提问，或请用户直接在消息里说明。',
            'answers': outcome.answers,
            'cancelled': false,
            'is_error': true,
          };
        }
        return <String, dynamic>{
          'text': outcome.cancelled
              ? '提问已取消（未作答）'
              : formatAnswerLines(asked, outcome.answers),
          'answers': outcome.answers,
          'cancelled': outcome.cancelled,
          'is_error': false,
        };
      case 'subagent.run':
        final ToolOutcome r = await SubagentTool.run(
          invocation,
          subagentService,
        );
        return <String, dynamic>{'text': r.content, 'is_error': r.isError};
      case 'agent.worker.run':
        return _runWorker(arguments, agentId, sessionId);
      case 'team.run':
        final ToolOutcome r = await TeamTool.run(invocation, teamService);
        return <String, dynamic>{'text': r.content, 'is_error': r.isError};
      case 'message.run':
        final ToolOutcome r = await MessageTool.run(
          invocation,
          messageDispatcher,
        );
        return <String, dynamic>{'text': r.content, 'is_error': r.isError};
      case 'llm.call':
      case 'llm.embed':
      case 'fs.read':
      case 'tool.call':
      case 'agent.compact':
      case 'session.rename':
      case 'agent.memory.get':
      case 'agent.memory.record':
        return _handleHostCommand(command, arguments, invocation, scope);
      case 'spec.list':
      case 'spec.read':
      case 'spec.select':
      case 'spec.create':
      case 'spec.update':
      case 'spec.reset':
        final WorkspaceIO? io = await workspaceIoFor(agentId, sessionId);
        if (io == null) {
          return const <String, dynamic>{
            'text': '工作空间不可用（未接线 / SSH 配置不完整），无法执行 spec 工具',
            'is_error': true,
          };
        }
        final Map<String, dynamic> result = await SpecTool.runAction(
          service: specService,
          io: io,
          invocation: invocation,
          action: command.split('.').last,
        );
        return <String, dynamic>{
          'text': const JsonEncoder.withIndent('  ').convert(result),
          'is_error': result.containsKey('error'),
        };
      default:
        return <String, dynamic>{'text': '未知领域工具命令：$command', 'is_error': true};
    }
  }

  /// **Agent loop 站点命令**（AC-5）：`agent.message.send` / `agent.state.list` /
  /// `agent.state.get`。
  Future<Map<String, dynamic>> handleAgentLoopCommand(
    String command,
    Map<String, dynamic> arguments,
    Map<String, dynamic> scope,
    Map<String, dynamic> meta,
  ) async {
    final String mode = _text(scope['mode_key']);
    if (mode != 'local' && mode != 'ssh') {
      return <String, dynamic>{
        'error': 'scope 缺少确定的 mode_key（local | ssh）：站点命令 fail-closed',
        'code': 'scope_denied',
      };
    }
    switch (command) {
      case 'agent.message.send':
        return _agentMessageSend(arguments, meta);
      case 'agent.state.list':
        return agentStateSnapshot();
      case 'agent.state.get':
        return agentStateSnapshot(
          agentId: _text(arguments['agent_id']),
          sessionId: _text(arguments['session_id']),
        );
      default:
        return <String, dynamic>{
          'error': '未知 Agent loop 命令：$command',
          'code': 'invalid_arguments',
        };
    }
  }

  /// `agent.message.send`：来源身份**只认核心 meta**，调用方自报的 `source` 无效。
  Future<Map<String, dynamic>> _agentMessageSend(
    Map<String, dynamic> arguments,
    Map<String, dynamic> meta,
  ) async {
    final String sourcePlugin = _text(
      meta['triggered_by'] ?? meta['source_plugin_id'],
    );
    if (sourcePlugin.isEmpty) {
      return <String, dynamic>{
        'error': '缺少来源插件身份（meta.triggered_by）：来源不可伪造',
        'code': 'scope_denied',
      };
    }
    final Object? rawMessage = arguments['message'];
    final Map<String, dynamic> envelope = rawMessage is Map
        ? Map<String, dynamic>.from(rawMessage)
        : Map<String, dynamic>.from(arguments);
    final Object? rawTarget = envelope['target'];
    final Map<String, dynamic> target = rawTarget is Map
        ? Map<String, dynamic>.from(rawTarget)
        : <String, dynamic>{};
    final String targetAgent = _text(
      target['agent_id'] ?? envelope['agent_id'],
    );
    if (targetAgent.isEmpty) {
      return <String, dynamic>{
        'error': 'agent.message.send 需要 target.agent_id',
        'code': 'invalid_arguments',
      };
    }
    final String targetSession = _text(
      target['session_id'] ?? envelope['session_id'],
    );
    return conversation.acceptMessage(
      <String, dynamic>{
        ...envelope,
        // **强制覆盖**：伪造 `source`（user / system / 别的 plugin_*）一律无效。
        'source': <String, dynamic>{
          'team_id': 'inner',
          'agent_id': 'plugin_$sourcePlugin',
          'session_id': 'main',
        },
        'target': <String, dynamic>{
          'agent_id': targetAgent,
          // 站点不传会话 ⇒ 落到该 agent 的默认会话（不是每次新建一个）。
          'session_id': targetSession.isEmpty
              ? CoreSession.defaultSessionId
              : targetSession,
        },
      },
      // 站点命令入队即回执；真正的生成在后台按消息机队列推进。
      waitForTurn: false,
    );
  }

  /// 状态快照（`agent.state.list` / `agent.state.get` / REST `/api/agents/state`）：
  /// 晚订阅者的权威读法。
  Map<String, dynamic> agentStateSnapshot({
    String agentId = '',
    String sessionId = '',
  }) {
    final List<Map<String, dynamic>> agents = <Map<String, dynamic>>[];
    for (final CoreAgent agent in store.agents()) {
      if (agentId.isNotEmpty && agent.id != agentId) continue;
      final AgentInstance? instance = agentInstances.existing(agent.id);
      final List<Map<String, dynamic>> sessions = <Map<String, dynamic>>[
        for (final CoreSession session in store.sessions(agent.id))
          if (sessionId.isEmpty || session.sessionId == sessionId)
            <String, dynamic>{
              'session_id': session.sessionId,
              // **per-session**（2026-11-25）：会话状态取它自己那一份；aggregate 在
              // 下面 agent 级 `state`。以前这里读的是实例的聚合状态 ⇒ 多会话并行时
              // 每条会话都显示 working（A 结束也抹不掉），发送/停止键因此per-agent。
              'state':
                  instance?.stateOfSession(session.sessionId).wire ??
                  (conversation.isSessionRunning(agent.id, session.sessionId)
                      ? 'working'
                      : 'idle'),
              'queue_depth': conversation.queueDepth(
                agent.id,
                session.sessionId,
              ),
              'own_running': conversation.isSessionRunning(
                agent.id,
                session.sessionId,
              ),
              'session_running': conversation.isSessionRunning(
                agent.id,
                session.sessionId,
              ),
              'subagent_running': conversation.hasSubagentRunning(agent.id),
            },
      ];
      if (sessionId.isNotEmpty && sessions.isEmpty) continue;
      final String team = agent.teamId.trim().isEmpty
          ? agent.id
          : agent.teamId.trim();
      agents.add(<String, dynamic>{
        'team_id': team,
        'agent_id': agent.id,
        'state':
            instance?.state.wire ??
            (conversation.isRunning(agent.id) ? 'working' : 'idle'),
        'updated_at': instance?.updatedAt ?? agent.updatedAt,
        'sessions': sessions,
      });
    }
    return <String, dynamic>{
      'ok': true,
      'agents': agents,
      'count': agents.length,
    };
  }

  /// `agent.worker.run`：产线调员工（P4）。
  ///
  /// 参数 `{role, task, tools, model_id, reuse}`；回包 `{worker_id, role, status,
  /// report, ...}`。参数校验失败按站级失败回 `{error, code}`，不静默降级。
  Future<Map<String, dynamic>> _runWorker(
    Map<String, dynamic> arguments,
    String agentId,
    String sessionId,
  ) async {
    // 产线的角色工具里可能包含收集站贡献的工具（`plugin__…`）：先刷新，
    // 保证员工建工具表时这些声明已经在 `_buildSpecs()` 里。
    await refreshContributedTools(agentId: agentId);
    final WorkerSpec spec;
    try {
      spec = parseWorkerArguments(arguments);
    } on WorkerSpecError catch (error) {
      return <String, dynamic>{'error': error.message, 'code': error.code};
    }
    return await subagentService.runWorker(
      spec,
      callerId: agentId,
      sessionId: sessionId,
    );
  }

  /// **宿主能力命令**（`kAgentHostCommands`）：Q-5 A 让名后由 tree.agent 认领。
  ///
  /// 回包与核心信封同形：`error` 非空 ⇒ 核心按失败处理，但 `payload` 会一起带回
  /// 调用方（`StationReply.failedWith`）——`llm.call` 的"已付费正文"靠它抢救。
  Future<Map<String, dynamic>> _handleHostCommand(
    String command,
    Map<String, dynamic> arguments,
    ToolInvocation invocation,
    Map<String, dynamic> scope,
  ) async {
    switch (command) {
      case 'llm.call':
        return _llmCall(arguments, invocation.agentId, invocation.sessionId);
      case 'llm.embed':
        return _llmEmbed(arguments);
      case 'fs.read':
        return _fsRead(arguments, invocation.agentId, invocation.sessionId);
      case 'tool.call':
        return _toolCall(arguments, invocation.agentId, invocation.sessionId);
      case 'agent.compact':
        return _agentCompact(arguments, invocation.agentId);
      case 'session.rename':
        return _sessionRename(
          arguments,
          invocation.agentId,
          invocation.sessionId,
        );
      case 'agent.memory.get':
        return memory.get(
          agentId: _memoryAgentId(arguments, invocation),
          sessionId: invocation.sessionId,
          purpose: _text(arguments['purpose']),
          budgetChars: _number(arguments['budget_chars'])?.toInt() ?? 4000,
        );
      case 'agent.memory.record':
        return memory.record(
          agentId: _memoryAgentId(arguments, invocation),
          sessionId: invocation.sessionId,
          summary: _text(arguments['summary']),
          purpose: _text(arguments['purpose']),
          sources: <String>[
            for (final Object? item
                in (arguments['sources'] as List<dynamic>? ??
                    const <dynamic>[]))
              if (item != null) item.toString(),
          ],
          lineId: _text(arguments['line_id']),
          taskId: _text(arguments['task_id']),
        );
      default:
        return <String, dynamic>{'error': '未知宿主命令：$command'};
    }
  }

  /// `agent.memory.*` 的目标 agent：显式 `agent_id` 优先，缺省回退调用方。
  static String _memoryAgentId(
    Map<String, dynamic> arguments,
    ToolInvocation invocation,
  ) {
    final String explicit = _text(arguments['agent_id']);
    return explicit.isEmpty ? invocation.agentId : explicit;
  }

  /// 一次性 LLM 调用（复用目标 agent 的模型与成员级覆盖）。
  ///
  /// 返回形状与旧核心的 `llm.call` 逐字一致：成功 `{ok, json, text, model, usage}`；
  /// 失败 `{error, error_kind?, text, text_length, truncated_suspect?, model}`。
  /// `response_format: "text"` 时**不发**该字段（为复用对话前缀缓存，见节点 #27）。
  ///
  /// `model_id` = 显式指定模型池条目（`provider/model_id` 或裸 id）。产线准备阶段
  /// 用它消费 `roles.orchestrator.model_id`，因此**没有 Agent 也能调用**；
  /// `model` 仍是"同一端点下换 wire 模型名"的覆盖，两者不是一回事。
  Future<Map<String, dynamic>> _llmCall(
    Map<String, dynamic> arguments,
    String agentId,
    String sessionId,
  ) async {
    final String explicitModelId = _text(arguments['model_id']);
    final CoreAgent? agent = subagentStore.agent(agentId);
    final String? selectedModelId = llmCallModelId(
      explicitModelId: explicitModelId,
      agentModelId: agent?.modelId ?? '',
      agentExists: agent != null,
    );
    if (selectedModelId == null) {
      return <String, dynamic>{'error': 'agent 不存在：$agentId'};
    }
    final Object? rawMessages = arguments['messages'];
    final Object? rawTools = arguments['tools'];
    return llmCaller.call(
      agentId: agentId,
      modelId: selectedModelId,
      messages: rawMessages is List ? rawMessages : null,
      prompt: _text(arguments['prompt']),
      system: _text(arguments['system']),
      model: _text(arguments['model']),
      temperature: _number(arguments['temperature'])?.toDouble(),
      maxTokens: _number(arguments['max_tokens'])?.toInt(),
      tools: rawTools is List ? rawTools : null,
      responseFormat: _responseFormatOf(arguments['response_format']),
      usageSink: sessionId.isEmpty ? null : usageLog.sinkFor(sessionId),
    );
  }

  static String? _responseFormatOf(Object? raw) {
    final String value = raw is Map ? _text(raw['type']) : _text(raw);
    return value.toLowerCase() == 'text' ? 'text' : null;
  }

  /// 模型池 embedding（MP-5 / DN-9）：`inputs` + 可选 `model`。
  ///
  /// 不绑定 agent：显式 `model` 只认 `kind=embedding`；未显式指定时按 model_id
  /// 排序取第一个 embedding 模型。`inputs` 为空**不发 HTTP**，只回模型与维度，
  /// 供调用方在建索引前判断"有没有 embedding 可用"（无则降级 lexical）。
  Future<Map<String, dynamic>> _llmEmbed(Map<String, dynamic> arguments) async {
    final List<String> inputs = <String>[
      for (final Object? item
          in (arguments['inputs'] as List<dynamic>? ?? const <dynamic>[]))
        if (item != null && item.toString().isNotEmpty) item.toString(),
    ];
    final String requested = _text(arguments['model']);
    CoreModelConfig? model = requested.isEmpty
        ? null
        : settings.domain.model(requested);
    if (model == null && requested.isEmpty) {
      final List<CoreModelConfig> models = settings.domain.models();
      for (final CoreModelConfig item in models) {
        if (item.kind == kModelKindEmbedding) {
          model = item;
          break;
        }
      }
    }
    if (model == null) {
      return <String, dynamic>{
        'error': requested.isEmpty
            ? '没有可用的 embedding 模型（请在模型池创建 kind=embedding 的模型）'
            : '模型不存在：$requested',
        'code': 'no_embedding_model',
      };
    }
    if (model.kind != kModelKindEmbedding) {
      return <String, dynamic>{
        'error': '模型 ${model.modelId} 是 ${model.kind}，不是 embedding 模型',
        'code': 'not_embedding_model',
        'model': model.modelId,
      };
    }
    try {
      final EmbeddingResult result = await _embeddingClient.embed(
        model: model,
        inputs: inputs,
      );
      return <String, dynamic>{
        'ok': true,
        'model': result.modelId,
        'dimensions': result.dimensions > 0
            ? result.dimensions
            : model.dimensions,
        'count': result.vectors.length,
        'vectors': result.vectors,
        'usage': <String, Object?>{'prompt_tokens': result.promptTokens},
      };
    } on EmbeddingFailure catch (error) {
      return <String, dynamic>{
        'error': error.message,
        'code': error.code,
        'model': model.modelId,
        'dimensions': model.dimensions,
      };
    } catch (error) {
      return <String, dynamic>{
        'error': 'embedding 调用异常：$error',
        'code': 'embedding_error',
        'model': model.modelId,
        'dimensions': model.dimensions,
      };
    }
  }

  /// 读目标 agent 工作空间里的文件（目录解析只在 tree.agent 里做一份）。
  ///
  /// 回包键与执行站的 `file.read` 对齐：`{path, content, total_lines, start_line,
  /// truncated}`（二进制内容额外带 `base64`）。
  Future<Map<String, dynamic>> _fsRead(
    Map<String, dynamic> arguments,
    String agentId,
    String sessionId,
  ) async {
    final String path = _text(arguments['path']).isEmpty
        ? _text(arguments['file_path'])
        : _text(arguments['path']);
    if (path.isEmpty) {
      return <String, dynamic>{'error': 'fs.read 需要 path'};
    }
    final WorkspaceIO? io = await workspaceIoFor(agentId, sessionId);
    if (io == null) {
      return <String, dynamic>{'error': '工作空间不可用（执行站未接线或该 agent 没有工作空间）'};
    }
    try {
      final FileContent content = await io.readFile(
        path,
        startLine: _number(arguments['start_line'])?.toInt(),
        lineCount: _number(arguments['line_count'])?.toInt(),
      );
      return <String, dynamic>{
        'path': path,
        'content': content.text,
        'total_lines': content.totalLines,
        'start_line': content.startLine,
        'truncated': content.truncated,
        if (content.base64 != null) 'base64': content.base64,
      };
    } catch (error) {
      return <String, dynamic>{'error': '$error'};
    }
  }

  /// 执行任意工具：贡献工具经 `plugin.toolCall` 转给贡献插件，其余走本插件的工具表。
  ///
  /// 口径与旧核心一致：**命令本身成功 = `ok:true`**；工具自己的失败只体现在
  /// `is_error:true` + `result` 文本里（模型与插件读同一段可读原因）。
  Future<Map<String, dynamic>> _toolCall(
    Map<String, dynamic> arguments,
    String agentId,
    String sessionId,
  ) async {
    final String tool = _text(arguments['tool']);
    if (tool.isEmpty) return <String, dynamic>{'error': 'tool.call 需要 tool'};
    final Object? rawArguments = arguments['arguments'];
    final Map<String, dynamic> callArguments = rawArguments is Map
        ? rawArguments.map(
            (dynamic key, dynamic value) => MapEntry(key.toString(), value),
          )
        : <String, dynamic>{};
    ContributedTool? contributed;
    if (contributedTools.isEmpty) {
      await refreshContributedTools(agentId: agentId);
    }
    for (final ContributedTool item in contributedTools) {
      if (item.name == tool || item.coreName == tool) {
        contributed = item;
        break;
      }
    }
    if (contributed != null) {
      final Map<String, dynamic> forwarded = await _stationCommand(
        'plugin.toolCall',
        <String, dynamic>{
          'plugin_id': contributed.pluginId,
          'tool': contributed.coreName,
          'arguments': callArguments,
          'scope': _stationScopeFor(agentId, sessionId),
        },
        const <String, dynamic>{},
      );
      return <String, dynamic>{
        'tool': tool,
        // 与 _contributedTool 同口径：plugin.toolCall 的结论在 payload 的下一层。
        'result':
            ((forwarded['payload'] is Map
                        ? (forwarded['payload'] as Map)['result']
                        : forwarded['result']) ??
                    '')
                .toString(),
        'is_error':
            (forwarded['payload'] is Map
                ? (forwarded['payload'] as Map)['is_error']
                : forwarded['is_error']) ==
            true,
        // 转给贡献插件不算工具中转；本插件没有 relay 挂钩。
        'relayed': false,
      };
    }
    final ToolOutcome outcome = await stationToolRunner.run(
      ToolInvocation(
        id: 'tool.call-${DateTime.now().microsecondsSinceEpoch}',
        name: tool,
        arguments: callArguments,
        agentId: agentId,
        sessionId: sessionId,
      ),
    );
    return <String, dynamic>{
      'tool': tool,
      'result': outcome.content,
      'is_error': outcome.isError,
      'relayed': false,
    };
  }

  /// 手动压缩一次：与 REST `/compact` 同一个实现（**同会话**生成中才拒绝）。
  Future<Map<String, dynamic>> _agentCompact(
    Map<String, dynamic> arguments,
    String agentId,
  ) async {
    final String sessionId = _text(arguments['session_id']);
    // 闸门按会话判定：其它会话在跑不阻塞本次压缩。
    final String gateSession = sessionId.isEmpty
        ? CoreSession.defaultSessionId
        : sessionId;
    if (conversation.isSessionRunning(agentId, gateSession)) {
      return <String, dynamic>{
        'success': true,
        'compressed': false,
        'reason': 'agent_working',
        'context_size': 0,
      };
    }
    final CompactionResult result = await compaction.compact(
      agentId,
      sessionId,
    );
    return result.toJson();
  }

  /// 改会话标题；空标题**显式拒绝**（store 层"空标题=不改名"不能在命令层静默成功）。
  ///
  /// 改名后广播 `session_renamed` 帧：前端没有"插件发起"的本地路径，不推就看不到。
  Future<Map<String, dynamic>> _sessionRename(
    Map<String, dynamic> arguments,
    String agentId,
    String sessionId,
  ) async {
    final String title = _text(arguments['title']);
    if (title.isEmpty) {
      return <String, dynamic>{'error': 'session.rename 需要非空 title'};
    }
    final String target = sessionId.isEmpty ? 'session_default' : sessionId;
    if (store.session(agentId, target) == null) {
      return <String, dynamic>{'error': '会话不存在：$target'};
    }
    _renameSessionTitle(
      agentId,
      target,
      title,
      source: CoreSession.titleSourceManual,
    );
    return <String, dynamic>{
      'renamed': true,
      'title': title,
      'session_id': target,
    };
  }

  static String _text(Object? value) => value == null ? '' : '$value'.trim();

  static num? _number(Object? value) =>
      value is num ? value : num.tryParse('${value ?? ''}'.trim());

  Map<String, dynamic> _todoReply(List<TodoItem> todos) => <String, dynamic>{
    'text': todos.isEmpty
        ? '（暂无待办）'
        : <String>[
            for (final TodoItem item in todos)
              '${item.id} [${item.status}] ${item.progress}% ${item.content}',
          ].join('\n'),
    'todos': <Map<String, dynamic>>[
      for (final TodoItem item in todos) item.toApiJson(),
    ],
    'is_error': false,
  };

  /// 「激活指定 agent 执行器」执行站入口（命令见 `station/agent_executor.dart`）。
  ///
  /// 回包**不抛异常**：成败都在 `ok` 上，调用方（其它插件 / UI 的 REST 层）
  /// 只看一种形状，不必按平台分叉。
  Future<Map<String, dynamic>> handleAgentExecutorCommand(
    String command,
    Map<String, dynamic> arguments,
    Map<String, dynamic> scope,
  ) {
    final String agentId = (arguments['agent_id'] ?? scope['agent_id'] ?? '')
        .toString();
    if (command != kActivateExecutorCommand) {
      return Future<Map<String, dynamic>>.value(
        _activationFailure(agentId, '执行站不支持命令：$command'),
      );
    }
    return activateAgentExecutor(agentId);
  }

  /// 激活某个 agent 的执行器（local 检查 / ssh 真建连）。
  ///
  /// - **local**：确保工作空间存在且可写，回报设备基本信息。这是"检查"，不建连接；
  /// - **ssh**：经 `ssh.lease.register` 建到目标机的连接并登记远端租约，回报
  ///   `ssh_lease_id` / `conn_id` / `root`；同一 agent + 同一份 SSH 配置走缓存
  ///   （重复激活不会重复建连）。
  Future<Map<String, dynamic>> activateAgentExecutor(String agentId) async {
    final String id = agentId.trim();
    if (id.isEmpty) return _activationFailure('', '缺少 agent_id');
    final CoreAgent? agent = subagentStore.agent(id);
    if (agent == null) return _activationFailure(id, 'agent 不存在：$id');
    final Map<String, dynamic> device = _deviceInfo();
    final SshConfig? ssh = teamSshConfigFor(agent, store.agent);
    if (ssh == null) {
      final String root = _workspaceDirOf(id);
      if (root.isEmpty) {
        return _activationFailure(id, '本机工作空间未解析出目录（agent=$id）');
      }
      try {
        final Directory dir = Directory(root);
        if (!dir.existsSync()) dir.createSync(recursive: true);
        // 写一个探针文件再删掉：只看 exists 会把"只读目录"误判成可用。
        final File probe = File(
          p.join(
            dir.path,
            '.tree_probe_${pid}_${DateTime.now().microsecondsSinceEpoch}',
          ),
        );
        probe.writeAsStringSync('ok', flush: true);
        probe.deleteSync();
      } catch (error) {
        return _activationFailure(id, '本机工作空间不可写：$root（$error）');
      }
      return <String, dynamic>{
        'ok': true,
        'mode': 'local',
        'executor': 'local_executor',
        'agent_id': id,
        'workspace': root,
        'device': device,
        'text': '本机执行器就绪：${device['os']} / ${device['hostname']} / $root',
      };
    }
    try {
      final _SshWorkspaceLease lease = await _sshLeaseFor(id, ssh);
      return <String, dynamic>{
        'ok': true,
        'mode': 'ssh',
        'executor': 'ssh_executor',
        'agent_id': id,
        'root': lease.root,
        'ssh_lease_id': lease.leaseId,
        'conn_id': lease.connId,
        'host': ssh.host,
        'device': device,
        'text': 'SSH 执行器已激活：${ssh.username}@${ssh.host} → ${lease.root}',
      };
    } catch (error) {
      return _activationFailure(id, 'SSH 执行器激活失败：$error');
    }
  }

  Map<String, dynamic> _activationFailure(String agentId, String message) =>
      <String, dynamic>{
        'ok': false,
        'agent_id': agentId,
        'error': message,
        'text': message,
      };

  /// 设备基本信息（本机激活一并回报，方便调用方统一展示）。
  ///
  /// 刻意只放**事实**：不给远端设备做任何推断（ssh 激活时这里仍是本机信息，
  /// 远端的真实情况由 `agent.hello` 负责）。
  Map<String, dynamic> _deviceInfo() => <String, dynamic>{
    'os': Platform.operatingSystem,
    'os_version': Platform.operatingSystemVersion,
    'hostname': Platform.localHostname,
    'processors': Platform.numberOfProcessors,
    'dart': Platform.version.split(' ').first,
  };

  /// 执行站命令的统一出口：**`local.*` 命令自动带本机租约；SSH 模式的同一命令换前缀下发**。
  ///
  /// 两条路必须分清（2026-10-25，任务 C；租约口径 2026-10-31 契约 §8.3）：
  /// - **本机**：向 `local_executor` 的站发一次 `local.lease.register {dir}` →
  ///   后续命令带 `local_lease_id`。**核心不再持有租约**，`root` 只存在于执行器那张表里；
  /// - **SSH**：远端根在本机不存在 ⇒ 命令名换成 `ssh.*`（同后缀、只换前缀），租约由
  ///   `ssh_executor` 执行站登记（`ssh.lease.register`），后续命令带 `ssh_lease_id`。
  ///   **绝不降级回本机命令**：执行站不可用时显式失败（否则会静默读写本机工作空间）。
  ///
  /// 两侧的"租约失效 ⇒ 重登记并只重试一次"是同一条判据：只有 `*_lease_unknown`
  /// 才是**确定未执行**、可安全重发的失败；其它失败可能已经写了一半，绝不重放。
  /// 该 `(agent, 会话)` 是否有在途工具运行（只认**它自己**的运行）。
  ///
  /// 临时员工的运行登记的是它自己的 agent id（`sub_…`），因此不会被算进主人的
  /// 这一问里——两级停止的第 ① 步也因此不会因为"临时员工在跑"而误亮"停止中"。
  bool _hasRunningTools(String agentId, String sessionId) =>
      toolRunsOwnedBy(toolRuns, agentId, sessionId).isNotEmpty;

  /// 强制停止的一步：按 `(agent, 会话)` **关掉**在途工具运行。
  ///
  /// 走同一个 `ToolRunRegistry.close` ⇒ 与右栏关闭按钮 / `tool.close` 完全一致：
  /// 先尽力终止进程树（本机），再让在途调用立刻收敛。返回关掉的条数。
  Future<int> _closeRunningTools(String agentId, String sessionId) async {
    int closed = 0;
    for (final ToolRun run in toolRunsOwnedBy(toolRuns, agentId, sessionId)) {
      try {
        final ToolCloseOutcome outcome = await toolRuns.close(run.handle);
        if (outcome.closed) closed++;
      } catch (error) {
        stderr.writeln('[tree.agent] 强制停止时关闭工具运行失败（${run.handle}）：$error');
      }
    }
    return closed;
  }

  Future<Map<String, dynamic>> _stationCommand(
    String command,
    Map<String, dynamic> arguments,
    Map<String, dynamic> scope,
  ) async {
    final StationCommandClient? client = stationClient;
    if (client == null) {
      throw StateError('执行站未接线：station/command 不可用');
    }
    final String agentId = (scope['agent_id'] ?? '').toString();
    if (isLocalStationCommand(command) && agentId.isNotEmpty) {
      final CoreAgent? agent = subagentStore.agent(agentId);
      final SshConfig? ssh = agent == null
          ? null
          : teamSshConfigFor(agent, store.agent);
      if (ssh != null) {
        final String sshCommand = sshStationCommandFor(command)!;
        final _SshWorkspaceLease lease = await _sshLeaseFor(agentId, ssh);
        try {
          return await client(
            sshCommand,
            _sshArguments(arguments, lease),
            scope,
          );
        } catch (error) {
          if (!_isLeaseUnknown(error)) rethrow;
          _sshLeases.remove(_sshLeaseKey(agentId, ssh));
          final _SshWorkspaceLease renewed = await _sshLeaseFor(agentId, ssh);
          return client(sshCommand, _sshArguments(arguments, renewed), scope);
        }
      }
      // 本机：租约由执行器插件持有（同一根只登记一次）。
      final String root = _workspaceDirOf(agentId);
      if (root.isNotEmpty) {
        final String leaseId = await _localLeaseFor(root, scope);
        try {
          return await client(command, <String, dynamic>{
            ...arguments,
            'local_lease_id': leaseId,
          }, scope);
        } catch (error) {
          if (!_isLeaseUnknown(error)) rethrow;
          _localLeases.remove(root);
          final String renewed = await _localLeaseFor(root, scope);
          return client(command, <String, dynamic>{
            ...arguments,
            'local_lease_id': renewed,
          }, scope);
        }
      }
    }
    return client(command, arguments, scope);
  }

  /// 失败是否**确定未执行**（只有 `lease_unknown` 这一个码可以安全重发）。
  ///
  /// 判据必须是结构化错误码，不是消息文本：过去两侧各扫 `*_lease_unknown`
  /// 前缀，插件换文案就会静默失去重登记能力（契约 §4.1）。
  static bool _isLeaseUnknown(Object error) =>
      error is StationCommandFailure && error.code == kLeaseUnknownCode;

  /// 取（或登记）本机工作空间租约（`local_executor` 侧那张表）。
  ///
  /// 确定性 id：同一个根永远算出同一个 `local_lease_id`，插件重启后重登记也不会
  /// 换键；目录必须已存在（执行器拒登记不存在的目录），所以这里补建。
  Future<String> _localLeaseFor(String root, Map<String, dynamic> scope) async {
    final String? cached = _localLeases[root];
    if (cached != null) return cached;
    final StationCommandClient? client = stationClient;
    if (client == null) {
      throw StateError('执行站未接线：本机工作空间租约不可用');
    }
    final Directory dir = Directory(root);
    if (!dir.existsSync()) dir.createSync(recursive: true);
    final String leaseId = _localLeaseId(dir.absolute.path);
    final Map<String, dynamic> result = await client(
      kLocalLeaseRegisterCommand,
      <String, dynamic>{
        'dir': p.normalize(dir.absolute.path),
        'local_lease_id': leaseId,
      },
      scope,
    );
    final String id = (result['lease_id'] ?? leaseId).toString();
    _localLeases[root] = id;
    return id;
  }

  /// 本机租约句柄（同一根 ⇒ 同一 id，与执行器的兜底算法同一形状）。
  static String _localLeaseId(String root) =>
      'local_ws_${base64Url.encode(utf8.encode(p.normalize(root))).replaceAll('=', '')}';

  /// 以某 agent 的身份下发一条执行站命令（工具 / 工作空间 / 测试共用同一条路由）。
  Future<Map<String, dynamic>> dispatchStationCommand(
    String agentId,
    String command,
    Map<String, dynamic> arguments, {
    String sessionId = '',
  }) =>
      _stationCommand(command, arguments, _stationScopeFor(agentId, sessionId));

  /// SSH 执行站命令参数：只带插件侧的远端租约句柄。
  ///
  /// **不带 `root`**（契约 §8.3 第 2 条）：远端根由 `ssh_executor` 按租约自己查，
  /// arguments 里出现的 `root` 即使发出去也会被核心的 `sanitizeStationArguments`
  /// 剥掉，留在这里只会让两侧形状不一致。同理剥掉本机侧的句柄键。
  static Map<String, dynamic> _sshArguments(
    Map<String, dynamic> arguments,
    _SshWorkspaceLease lease,
  ) {
    final Map<String, dynamic> outgoing = <String, dynamic>{...arguments}
      ..remove('local_lease_id')
      ..remove('root');
    return <String, dynamic>{...outgoing, 'ssh_lease_id': lease.leaseId};
  }

  /// 取（或登记）SSH 工作空间租约。
  ///
  /// 凭据**只在登记时过线一次**（`ssh.toJson()`）；后续命令只带 `ssh_lease_id`。
  /// 插件重启后租约失效 ⇒ 执行站回 `ssh_lease_unknown` ⇒ 这里重登记一次。
  Future<_SshWorkspaceLease> _sshLeaseFor(String agentId, SshConfig ssh) async {
    final String key = _sshLeaseKey(agentId, ssh);
    final _SshWorkspaceLease? cached = _sshLeases[key];
    if (cached != null) return cached;
    final StationCommandClient? client = stationClient;
    if (client == null) {
      throw StateError('执行站未接线：SSH 工作空间租约不可用');
    }
    final String leaseId = _sshLeaseId(ssh);
    final Map<String, dynamic> result;
    try {
      result = await client('ssh.lease.register', <String, dynamic>{
        'ssh': ssh.toJson(),
        'ssh_lease_id': leaseId,
      }, _stationScopeFor(agentId, ''));
    } catch (error) {
      throw WorkspaceIoException('SSH 工作空间租约登记失败（ssh_executor 执行站不可用？）：$error');
    }
    final _SshWorkspaceLease lease = _SshWorkspaceLease(
      leaseId: (result['lease_id'] ?? leaseId).toString(),
      connId: (result['conn_id'] ?? '').toString(),
      root: (result['root'] ?? '').toString().trim(),
    );
    if (lease.root.isEmpty || !lease.root.startsWith('/')) {
      throw WorkspaceIoException('SSH 工作空间租约登记未返回远端绝对根（agent=$agentId）');
    }
    _sshLeases[key] = lease;
    return lease;
  }

  /// 租约缓存键：同一个 agent 的 SSH 配置变了（host/root/login_shell）就重新登记。
  static String _sshLeaseKey(String agentId, SshConfig ssh) =>
      '$agentId|${_sshLeaseId(ssh)}';

  /// 确定性租约 id（与 ssh_executor 侧同形；仅作标识，不参与路径解析）。
  static String _sshLeaseId(SshConfig ssh) {
    final String loginShell = ssh.loginShell == null
        ? '~'
        : (ssh.loginShell!.isEmpty ? '!' : ssh.loginShell!);
    final String identity = <String>[
      ssh.host,
      ssh.port.toString(),
      ssh.username,
      ssh.root,
      loginShell,
    ].join('|');
    return 'ssh_ws_${base64Url.encode(utf8.encode(identity)).replaceAll('=', '')}';
  }

  /// 解析 agent 当前生效的工具白名单（P2 / P4）。
  ///
  /// - 真实 agent：读 `agents/<id>.yaml` 的 `tool_policy`（null = 全量默认）；
  /// - 产线员工（`role` 为 packer / executor / expert）：用 `agent.worker.run`
  ///   显式下发的工具表，只保留 [kWorkerBlockedTools] 这条硬边界；
  /// - 临时员工：继承会话主人的策略，再剔除 [kSubagentBlockedTools]
  ///   （员工不能再召员工 / 建团队 / 发消息，§9.5）。
  ///
  /// 名册未加载时 `handle` 回 null ⇒ 按真实 agent 读 YAML；临时员工没有自己的
  /// `agents/<id>.yaml`，因此再按 id 前缀（`sub_`）叠加 block 集——找不到主人时
  /// 只会收紧、不会放大权限（fail-closed 方向）。
  ToolPolicy toolPolicyFor(String agentId) {
    final CoreSubagent? record = registry.handle(agentId);
    if (record != null && record.ownerAgentId != agentId) {
      // 产线员工（P4）：工具白名单由 `agent.worker.run` 显式给出——**不再继承
      // 父级全量**；但仍不能建团队 / 再召员工（角色硬边界，Q3）。
      if (kWorkerRoles.contains(record.agent.role.trim())) {
        return ToolPolicy(
          allowed: record.agent.toolPolicy?.toSet(),
          blocked: kWorkerBlockedTools,
        );
      }
      return toolPolicyFor(record.ownerAgentId)
          .inherit(block: kSubagentBlockedTools);
    }
    final ToolPolicy own = ToolPolicy(
      allowed: subagentStore.agent(agentId)?.toolPolicy?.toSet(),
    );
    // 名册未装载（临时员工只在本会话可见）时仍按 id 前缀兜底：宁可少给工具，
    // 也不能因为"查不到主人"就放开员工不能用的协作类工具。
    return agentId.startsWith('sub_')
        ? own.inherit(block: kSubagentBlockedTools)
        : own;
  }

  /// 工作空间根目录（本机绝对路径；SSH 团队返回空串）。
  ///
  /// SSH 返回空串是**刻意的**：本机租约登记要求目录在本机真实存在，远端根不可能
  /// 满足；SSH 的租约路径见 [_sshLeaseFor]（同样是插件侧租约，只是登记在
  /// `ssh_executor` 那张表里）。
  String _workspaceDirOf(String agentId) {
    final CoreAgent? agent = subagentStore.agent(agentId);
    if (agent == null) {
      return TreePaths(paths.root).defaultWorkspaceDir(agentId);
    }
    if (teamSshConfigFor(agent, store.agent) != null) return '';
    final TeamWorkspace shared = teamWorkspaceFor(agent, store.agent);
    return shared.configuredDir.isNotEmpty
        ? shared.configuredDir
        : TreePaths(paths.root).defaultWorkspaceDir(shared.owner.id);
  }

  /// 触发工具贡献收集站并刷新缓存（无订阅者 / 未接线 ⇒ 空表，不阻断发消息）。
  ///
  /// **信封必须带 team_id**：核心的投递闸门要求消息可证明归属，缺 team_id 时
  /// 整条触发会被 `skipped_scope` 静默丢弃——目录里就只剩内置工具、插件与 MCP
  /// 的工具一个都不出现。收集结果本身是全局的，这里的 team 只用于过闸门。
  ///
  /// **工具表快照失效**（C6-b 信号 1/2）：只有贡献表**真的变了**才失效——每次发消息
  /// 都会调这里，若无条件失效，快照就退化成"每轮重建"，前缀缓存照样每轮作废。
  Future<void> refreshContributedTools({required String agentId}) async {
    final StationTriggerClient? trigger = stationTrigger;
    if (trigger == null) return;
    // agent 不存在时拿不到可证明的归属，收集必被核心拒绝；保持空表即可。
    if (subagentStore.agent(agentId) == null) return;
    final String before = _contributedToolsSignature();
    final Map<String, dynamic> scope = _stationScopeFor(agentId, '');
    List<ContributedTool>? collected;
    try {
      final Map<String, dynamic> response = await trigger(
        toolCollectStationId(pluginId),
        <String, dynamic>{'action': 'list'},
        <String, dynamic>{'purpose': 'agent.tools'},
        scope,
      );
      collected = parseContributedTools(response);
    } catch (_) {
      // 收集失败不阻断发送：工具表退回内置五项。
    }
    if (collected != null) {
      // scope 留空的插件（self_updater 等）不订本插件的收集站，工具只登记在核心的
      // 插件工具表里（`tools/list` 旧路径）。采集期按**本次调用点的 team** 把它们
      // 并进同一张表，否则「插件 / MCP」目录里永远看不到它们。
      List<ContributedTool> merged = collected;
      try {
        merged = mergePluginListTools(
          merged,
          await _stationCommand('plugin.list', const <String, dynamic>{
            'include_tools': true,
          }, scope),
        );
      } catch (_) {
        // 执行站不可用 / 老核心不认 include_tools：保持收集站那一份。
      }
      contributedTools
        ..clear()
        ..addAll(merged);
    }
    if (_contributedToolsSignature() != before) {
      llmEngine?.invalidateAllToolSnapshots();
    }
  }

  /// 贡献表的稳定签名（名称 / 说明 / schema；插件上下线都会改变它）。
  String _contributedToolsSignature() => contributedTools
      .map(
        (ContributedTool t) =>
            '${t.pluginId}|${t.coreName}|${t.description}|'
            '${jsonEncode(t.parameters)}',
      )
      .join('\u0000');

  /// **上下文压缩中转点**（`system.relay.context.compact`）：把压缩服务手上的整份
  /// 原料投给订阅者（内置 compact 插件），把回包翻译成 [CompactionRelayReply]。
  ///
  /// 返回 null = 这一轮由内置摘要接管（未接线 / 无订阅者 / 插件不接管 / 回包非法）。
  /// 每一处"不接管"都会经 [CompactionService.noteRelaySkip] 记一句人话原因——用户
  /// 最常问的正是"我装了压缩插件，为什么这次还是内置压的"。
  ///
  /// 为什么走 `station/trigger`：这个点位是**内置中转站**，核心在
  /// `StationHubIds.pluginTriggerablePoints` 里显式放行了它（压缩的接入点已经搬进
  /// 本插件，核心手上不再有"该压了"这个时机）。
  Future<CompactionRelayReply?> _triggerCompactionRelay({
    required CoreAgent agent,
    required CoreSession session,
    required String systemPrompt,
    required int totalMessageCount,
    required int compactedMessageCount,
    required String existingSummary,
    required Map<String, dynamic>? wireRequest,
  }) async {
    // 归属随载荷交给插件：核心 A5 后不持有 agent/team 数据，压缩插件再下
    // `llm.call` / `fs.read` / `tool.call` 时只能靠这里的自报证明 team。
    final Map<String, dynamic> scope = _stationScopeFor(
      agent.id,
      session.sessionId,
    );
    final Map<String, dynamic> payload = <String, dynamic>{
      'agent_id': agent.id,
      'session_id': session.sessionId,
      'team_id': scope['team_id'],
      'mode_key': scope['mode_key'],
      'system_prompt': systemPrompt,
      'total_message_count': totalMessageCount,
      'compacted_message_count': compactedMessageCount,
      'existing_summary': existingSummary,
      // 引擎口径的线形请求（预先压缩态）：插件的唯一原料 + 前缀缓存来源。
      'request': ?wireRequest,
    };
    // 用量是遥测：读不到 / 读崩都不该影响这次压缩（插件面板少一批行而已）。
    try {
      final UsageHistory history = await UsageLog.read(
        TreePaths(paths.root),
        agent.id,
        session.sessionId,
      );
      const int limit = 20;
      final List<UsageCall> calls = history.calls.length > limit
          ? history.calls.sublist(history.calls.length - limit)
          : history.calls;
      payload['recent_usage'] = <Map<String, dynamic>>[
        for (final UsageCall call in calls) call.toJson(),
      ];
      payload['usage_file'] = TreePaths(paths.root)
          .usageFile(agent.id, session.sessionId);
    } catch (_) {
      // 不带这个键 = 插件不展示用量，压缩照走。
    }
    final StationTriggerClient? trigger = stationTrigger;
    if (trigger == null) {
      _noteCompactionSkip(
        agent,
        session,
        '执行站未接线：压缩中转点不可用',
        hasSubscriber: false,
      );
      return null;
    }
    try {
      final Map<String, dynamic> reply = await trigger(
        'system.relay.context.compact',
        payload,
        <String, dynamic>{
          'purpose': 'context.compact',
          'agent_id': agent.id,
          'session_id': session.sessionId,
        },
        scope,
      );
      final Object? rawResult = reply['result'];
      if (reply['ok'] != true || rawResult is! Map) {
        _noteCompactionSkip(
          agent,
          session,
          '压缩中转点调用失败：'
          '${(reply['error'] ?? '').toString().trim().isEmpty ? '未给出原因' : reply['error']}',
          hasSubscriber: false,
        );
        return null;
      }
      final Map<String, dynamic> result = rawResult.map(
        (dynamic key, dynamic value) => MapEntry(key.toString(), value),
      );
      // 有订阅者但没接管时，分级位要说真话：会话通知只写这一类（见 relaySkipSink）。
      final bool hasSubscriber = (result['plugin_id'] ?? '')
          .toString()
          .trim()
          .isNotEmpty;
      // **`handled:true` 不等于接管**：订阅者回 `payload:null` 时总线的结论是
      // "已响应、放行原数据"——`data` 还是我们发出去的那份载荷（原样放行），
      // 只有 `replaced:true` 才代表它真的换了整份上下文。判据必须用它，否则
      // 插件那句"没有可压的内容"会被误报成"回包形状不对"。
      final Object? rawData = result['data'];
      if (result['replaced'] != true) {
        final String reason = (result['reason'] ?? '').toString().trim();
        _noteCompactionSkip(
          agent,
          session,
          reason.isEmpty ? '插件没有回包（未接管这次压缩）' : reason,
          hasSubscriber: hasSubscriber,
        );
        return null;
      }
      if (rawData is! Map) {
        _noteCompactionSkip(
          agent,
          session,
          '插件回包不是对象（回 ${rawData.runtimeType}）',
          hasSubscriber: hasSubscriber,
        );
        return null;
      }
      final Map<String, dynamic> data = rawData.map(
        (dynamic key, dynamic value) => MapEntry(key.toString(), value),
      );
      final Object? rawMessages = data['messages'];
      if (rawMessages is! List || rawMessages.isEmpty) {
        _noteCompactionSkip(
          agent,
          session,
          '插件回包的 messages 不是非空数组',
          hasSubscriber: hasSubscriber,
        );
        return null;
      }
      final List<Map<String, dynamic>> messages = <Map<String, dynamic>>[];
      for (int i = 0; i < rawMessages.length; i++) {
        final Object? item = rawMessages[i];
        final String role = item is Map
            ? (item['role'] ?? '').toString().trim()
            : '';
        if (item is! Map || role.isEmpty) {
          _noteCompactionSkip(
            agent,
            session,
            '插件回包第 $i 条消息不是合法对象（缺 role）',
            hasSubscriber: true,
          );
          return null;
        }
        messages.add(
          item.map(
            (dynamic key, dynamic value) => MapEntry(key.toString(), value),
          ),
        );
      }
      final Object? rawCovered = data['covered_message_count'];
      final int? covered = rawCovered is num ? rawCovered.toInt() : null;
      if (covered == null) {
        _noteCompactionSkip(
          agent,
          session,
          '插件回包缺少 covered_message_count',
          hasSubscriber: true,
        );
        return null;
      }
      return CompactionRelayReply(
        messages: messages,
        coveredMessageCount: covered,
      );
    } catch (error) {
      _noteCompactionSkip(
        agent,
        session,
        '压缩中转点异常：$error',
        hasSubscriber: true,
      );
      return null;
    }
  }

  /// 记一条"压缩为什么没走插件"（同时进 stderr 与压缩服务的原因账）。
  void _noteCompactionSkip(
    CoreAgent agent,
    CoreSession session,
    String reason, {
    required bool hasSubscriber,
  }) {
    stderr.writeln(
      '[tree.agent] 压缩未接管：$reason'
      '（agent=${agent.id} session=${session.sessionId}）',
    );
    compaction.noteRelaySkip(
      agent.id,
      session.sessionId,
      reason,
      hasSubscriber: hasSubscriber,
    );
  }

  /// **LLM 三步中转**（AC-4）：调本插件自建的中转站，把订阅者回包翻译成
  /// [LlmRelayReply]。
  ///
  /// 失败 / 无订阅者 / 回包非法一律回 `handled:false`——会话层据此走内置路径
  /// （fail-open，C9）；超时也在会话层统一截断。这里**不做任何业务判断**，
  /// `error` / `error_reason` 的解释权在会话层（便于单测直接注入）。
  Future<LlmRelayReply> _triggerLlmRelay({
    required String point,
    required Map<String, dynamic> data,
    required String agentId,
    required String sessionId,
    required int turn,
  }) async {
    final StationTriggerClient? trigger = stationTrigger;
    if (trigger == null) return const LlmRelayReply();
    final String stationId =
        'plugin.$pluginId.relay.${point.replaceAll('.', '_')}';
    try {
      final Map<String, dynamic> reply = await trigger(
        stationId,
        data,
        <String, dynamic>{
          'purpose': 'llm.relay',
          'agent_id': agentId,
          'session_id': sessionId,
          'turn': turn,
        },
        _stationScopeFor(agentId, sessionId),
      );
      final Object? result = reply['result'];
      if (reply['ok'] != true || result is! Map) {
        return const LlmRelayReply();
      }
      if (result['handled'] != true) return const LlmRelayReply();
      final Object? payload = result['data'];
      return LlmRelayReply(
        handled: true,
        data: payload is Map
            ? payload.map((dynamic k, dynamic v) => MapEntry(k.toString(), v))
            : null,
      );
    } catch (error) {
      // 中转点自身失败绝不打断生成：交给会话层 fail-open，并留一行可读日志。
      stderr.writeln('[tree.agent] LLM 中转站 $point 调用失败（fail-open）：$error');
      return const LlmRelayReply();
    }
  }

  /// 某个 agent 的工作空间 IO（经核心执行站；未接线时返回 null）。
  Future<WorkspaceIO?> workspaceIoFor(String agentId, String sessionId) async {
    final CoreAgent? agent = subagentStore.agent(agentId);
    if (agent == null) return null;
    if (stationClient == null) return null;
    final Map<String, dynamic> scope = _stationScopeFor(agentId, sessionId);
    String root = _workspaceDirOf(agentId);
    if (root.isEmpty) {
      // SSH：这里给的是**工作空间身份**而不是本机路径——只有登记租约后才知道远端
      // 绝对根；而 WorkspaceIO.root 还被 vision file_id 缓存当键（换主机/账号/根
      // 必须换键），所以带上 host/port/user。真正路径解析在 ssh_executor 站内完成。
      final SshConfig? ssh = teamSshConfigFor(agent, store.agent);
      if (ssh != null) {
        final String configured = ssh.root.isEmpty ? '~' : ssh.root;
        final String user = ssh.username.isEmpty ? '-' : ssh.username;
        root = 'ssh://$user@${ssh.host}:${ssh.port}/$configured';
      }
    }
    return StationCompatIo(
      StationWorkspaceIo(
        client: _stationCommand,
        agentId: agentId,
        teamId: (scope['team_id'] ?? '').toString(),
        modeKey: (scope['mode_key'] ?? '').toString(),
        sessionId: sessionId,
        root: root,
      ),
    );
  }

  /// 执行站命令的身份：agent 的真实归属（TOP 自己 / 团队）与工作空间模式。
  Map<String, dynamic> _stationScopeFor(String agentId, String sessionId) {
    final CoreAgent? agent = subagentStore.agent(agentId);
    if (agent == null) {
      throw StateError('agent 不存在：$agentId');
    }
    final String team = agent.teamId.trim().isEmpty
        ? agent.id
        : agent.teamId.trim();
    final bool remote = teamSshConfigFor(agent, store.agent) != null;
    return <String, dynamic>{
      'agent_id': agentId,
      'team_id': team,
      'mode_key': remote ? 'ssh' : 'local',
      if (sessionId.isNotEmpty) 'session_id': sessionId,
    };
  }

  /// 等当前这一轮生成收尾（测试用；生产端点不等待）。
  Future<void> waitIdle() async {
    while (_lastTurn != null) {
      try {
        await _lastTurn;
      } catch (_) {
        // 生成失败由会话服务落成可见错误消息；这里只等它收尾。
      }
    }
  }

  /// 关停：中止在途生成并释放存储（幂等）。
  ///
  /// 顺序有意义：**先给在途轮次定性**（台账写 failed + 关闸，防 `_drainMessages`
  /// 把它写成 done），再收提问（让 UI 那张卡变成「已取消」），最后才落盘释放存储。
  Future<void> close() async {
    await conversation.shutdown(interrupted: true);
    questions.dispose(reason: '插件进程退出 / 热重启');
    // 收件箱台账先落盘，再释放存储（AC-1 的零丢失保证）。
    await agentInstances.flush();
    await agentInstances.disposeAll();
    // 引擎持有传输连接池与图像上传器；关停时一并释放（幂等）。
    await llmEngine?.close();
    // 提示词快照是 write-behind：先落盘，再释放存储。
    await promptSnapshots.flush();
    await store.close();
    // 记忆段缓存是进程级共享的：只回收本实例写入、且未被其它数据根覆盖的值。
    for (final MapEntry<String, String> entry in _writtenSections.entries) {
      if (_memorySections[entry.key] == entry.value) {
        _memorySections.remove(entry.key);
      }
    }
    _writtenSections.clear();
    _memoryPipelines.clear();
    _byRoot.removeWhere(
      (String _, AgentRuntime runtime) => identical(runtime, this),
    );
  }
}

/// tree.agent 视角的 SSH 工作空间租约（句柄；真实状态在 `ssh_executor` 执行站里）。
class _SshWorkspaceLease {
  const _SshWorkspaceLease({
    required this.leaseId,
    required this.connId,
    required this.root,
  });

  final String leaseId;

  /// ssh_executor 的隧道会话 id（诊断 / 测试用；不参与命令参数）。
  final String connId;

  /// 目标机上的绝对工作空间根（执行站登记时由 `agent.hello.root` 回填）。
  final String root;
}
