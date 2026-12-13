/// tree.agent 的领域库（插件仓内包，包名 `tree_agent_loop`）。
///
/// **依赖纪律**（agent_pluginization.md 不变量 1/13）：本包只允许 pub.dev 依赖与
/// 插件仓自带的 `_kit`，**不得 import tree_core / tree_protocol**。复用核心能力
/// 只能走核心的平台内置站（日志 / 存储 / 租约）或其它插件的自建执行站。
///
/// A1 骨架已上线；A2 正在按 `docs/pluginization/agent_api_contract.md`
/// 把 tree_core 的 `agent/`、`llm/`、`team/`、`tool/` 平移进 `lib/src/`
/// （只改 import 与依赖注入）。第一批只读路由见 `src/delegate.dart`。
library;

import 'src/delegate.dart'
    show
        agentCompactPattern,
        agentActivatePattern,
        agentResetPattern,
        sshReconnectPattern,
        agentDetailPattern,
        agentModelsInfoPattern,
        agentsPattern,
        agentsStatePattern,
        autoTitleSettingsPattern,
        systemPromptPattern,
        cancelPattern,
        conversationsPattern,
        conversationRunPattern,
        conversationUnitsPattern,
        messageDetailPattern,
        messagesPattern,
        modelMetaPattern,
        modelPattern,
        modelsPattern,
        providerModelsPattern,
        providerPattern,
        providerRefreshPattern,
        providersPattern,
        questionAnswerPattern,
        questionsPattern,
        sessionDetailPattern,
        sessionSpecsPattern,
        sessionsPattern,
        specDetailPattern,
        specsPattern,
        subagentTranscriptPattern,
        subagentsPattern,
        teammateLogPattern,
        teammateMessagePattern,
        teammatePattern,
        teammatesPattern,
        todosPattern,
        tokenRatePattern,
        toolsRunningClosePattern,
        toolsRunningPattern;

import 'src/memory/memory_delegate.dart'
    show
        agentMemoryPattern,
        agentMemoryItemPattern,
        agentMemorySearchPattern,
        agentMemoryConfigPattern,
        agentMemoryPipelinePattern,
        promptSnapshotPattern;

export 'src/agent_config.dart';
export 'src/agent_store.dart';
export 'src/conversation_store.dart';
export 'src/delegate.dart';
export 'src/model_catalog.dart';
export 'src/model_meta.dart';
export 'src/paths.dart';
export 'src/agent/agent_engine.dart';
export 'src/agent/agent_instance.dart';
export 'src/agent/attachment_prompt.dart';
export 'src/agent/compaction_service.dart';
export 'src/agent/conversation_service.dart';
export 'src/agent/subagent_service.dart';
export 'src/agent/question_broker.dart';
export 'src/agent/question_store.dart';
export 'src/agent/private_paths.dart';
export 'src/agent/scripted_agent.dart';
export 'src/agent/tool_result_repair.dart';
export 'src/agent/workspace_prompt.dart';
export 'src/compat/protocol_types.dart';
export 'src/llm/decision_client.dart';
export 'src/llm/embedding_client.dart';
export 'src/llm/llm_agent_engine.dart';
export 'src/llm/llm_invoker.dart';
export 'src/llm/llm_json_caller.dart';
export 'src/llm/llm_relay.dart';
export 'src/llm/llm_result_gate.dart';
export 'src/llm/llm_session.dart';
export 'src/llm/llm_summarizer.dart';
export 'src/llm/llm_transport.dart';
export 'src/llm/llm_types.dart';
export 'src/llm/model_catalog_client.dart';
export 'src/llm/openai_codec.dart';
export 'src/llm/sse_parser.dart';
export 'src/llm/vision_files.dart';
export 'src/message/inbox_ledger.dart';
export 'src/memory/memory_config.dart';
export 'src/memory/memory_db.dart';
export 'src/memory/memory_migrator.dart';
export 'src/memory/memory_pipeline.dart';
export 'src/memory/memory_pipeline_types.dart';
export 'src/memory/memory_pipeline_wiring.dart';
export 'src/memory/memory_record.dart';
export 'src/session_store.dart';
export 'src/spec/builtin_spec_assets.dart';
export 'src/station/agent_executor.dart';
export 'src/station/agent_loop.dart';
export 'src/station/agent_tools.dart';
export 'src/station/tool_contributions.dart';
export 'src/spec/builtin_specs.dart';
export 'src/spec/spec_service.dart';
export 'src/runtime/agent_runtime.dart';
export 'src/settings/core_settings.dart';
export 'src/settings/domain_settings.dart';
export 'src/store/usage_log.dart';
export 'src/subagent_store.dart';
export 'src/takeover.dart';
export 'src/team/message_dispatcher.dart';
export 'src/team/team_model.dart';
export 'src/team/team_repair.dart';
export 'src/team/team_service.dart';
export 'src/team/team_workspace.dart';
export 'src/teammates.dart';
export 'src/tool/question_channel.dart';
export 'src/tool/subagent_tool.dart';
export 'src/tool/message_tool.dart';
export 'src/tool/team_tool.dart';
export 'src/tool/station_tool_runner.dart';
export 'src/tool/todo_store.dart';
export 'src/tool/tool_runs_scope.dart';
export 'src/tool/tool_runner.dart';
export 'src/util/liveness.dart';
export 'src/util/tokens.dart';
export 'src/workspace/station_command.dart';
export 'src/workspace/station_workspace_io.dart';
export 'src/workspace/workspace_io.dart';
export 'src/ws/ws_hub.dart';
export 'src/yaml_utils.dart';

/// 插件版本（与 `plugin.json` 的 version 同源；发布时两处一起改）。
const String kTreeAgentVersion = '0.32.3';

/// 收集站 id：插件经它申报自己承担的 `{method, pattern}` 委派路由。
const String kApiRoutesStation = 'system.collect.api.routes';

/// **A4 事件广播站**：自建站名（核心拼成 `plugin.tree.agent.broadcast.events`）。
///
/// 领域帧（`msg_chunk` / `tool_start` / `agent_status` / …）不再由核心发出，
/// 而是由本插件以 `station/trigger` 发布到这个站点；UI 订阅同名站点收包。
/// id 拼接规则在核心侧固定（`plugin.<plugin_id>.broadcast.<name>`），两侧
/// 都不得自选 id。
const String kAgentEventsStationName = 'events';

/// A4 事件广播站的完整 id（UI 侧同串常量；改名前先改协议文档）。
const String kAgentEventsStationId = 'plugin.tree.agent.broadcast.events';

/// 事件站 readme（`station/register` 必填：说清"发什么、什么时候发、谁该订"）。
const String kAgentEventsReadme =
    'agent 领域事件广播站：每轮生成期间按原帧名发布 msg_chunk / msg_end / '
    'tool_start / tool_end / agent_status / agent_done / agent_error / question。'
    'topic = tree.agent.<session_id>.<帧类型>，payload 就是原来的 WS 帧；'
    'UI 订阅本站在 data 态按 topic 分发，closed 表示插件下线、reset 表示 seq 归零。';

/// 已申报的委派路由（**如实申报**：核心据此知道哪些键归本插件）。
///
/// A2 起按 `agent_api_contract.md` §1 逐组追加；双跑期核心仍实现同键时，
/// 核心会把它标注为 shadowed 并继续由核心承接（查表顺序），交接删除后自动生效。
const List<Map<String, String>> kDeclaredRoutes = <Map<String, String>>[
  <String, String>{'method': 'GET', 'pattern': agentsPattern},
  <String, String>{'method': 'GET', 'pattern': agentsStatePattern},
  <String, String>{'method': 'GET', 'pattern': conversationsPattern},
  // 折叠组单元分页 + 展开组员按需（unit 模式；核心按申报表委派）。
  <String, String>{'method': 'GET', 'pattern': conversationUnitsPattern},
  <String, String>{'method': 'GET', 'pattern': conversationRunPattern},
  <String, String>{'method': 'GET', 'pattern': messageDetailPattern},
  <String, String>{'method': 'GET', 'pattern': agentDetailPattern},
  <String, String>{'method': 'GET', 'pattern': sessionsPattern},
  <String, String>{'method': 'GET', 'pattern': sessionDetailPattern},
  <String, String>{'method': 'GET', 'pattern': teammatesPattern},
  <String, String>{'method': 'GET', 'pattern': todosPattern},
  <String, String>{'method': 'GET', 'pattern': subagentsPattern},
  <String, String>{'method': 'GET', 'pattern': modelsPattern},
  <String, String>{'method': 'GET', 'pattern': modelMetaPattern},
  <String, String>{'method': 'POST', 'pattern': modelMetaPattern},
  <String, String>{'method': 'GET', 'pattern': agentModelsInfoPattern},
  // agent 写接口 / 临时员工 transcript（契约 §1.1 #2/#4/#5/#9）。
  <String, String>{'method': 'POST', 'pattern': agentsPattern},
  <String, String>{'method': 'PATCH', 'pattern': agentDetailPattern},
  <String, String>{'method': 'DELETE', 'pattern': agentDetailPattern},
  <String, String>{'method': 'GET', 'pattern': subagentTranscriptPattern},
  // C-08 新增（核心未实现，无 HTTP 对照；行为由插件自检覆盖）。
  <String, String>{'method': 'POST', 'pattern': messagesPattern},
  <String, String>{'method': 'POST', 'pattern': cancelPattern},
  // 运行监督（A2 最后两条）。
  <String, String>{'method': 'GET', 'pattern': toolsRunningPattern},
  <String, String>{'method': 'POST', 'pattern': toolsRunningClosePattern},
  // 模型池写接口 + token 节奏（A3 写路径）。
  <String, String>{'method': 'POST', 'pattern': modelsPattern},
  <String, String>{'method': 'PATCH', 'pattern': modelPattern},
  <String, String>{'method': 'DELETE', 'pattern': modelPattern},
  <String, String>{'method': 'GET', 'pattern': tokenRatePattern},
  <String, String>{'method': 'POST', 'pattern': tokenRatePattern},
  // 会话自动命名设置（TITLE-AUTO T3）。
  <String, String>{'method': 'GET', 'pattern': autoTitleSettingsPattern},
  <String, String>{'method': 'POST', 'pattern': autoTitleSettingsPattern},
  // 全局系统提示词（用户数据 · 数据根 config/system_prompt.md，2026-12-12 P5）
  <String, String>{'method': 'GET', 'pattern': systemPromptPattern},
  <String, String>{'method': 'POST', 'pattern': systemPromptPattern},
  <String, String>{'method': 'DELETE', 'pattern': systemPromptPattern},
  // Provider 池（D7）：配置 CRUD + 目录刷新 + 缓存读取。
  <String, String>{'method': 'GET', 'pattern': providersPattern},
  <String, String>{'method': 'POST', 'pattern': providersPattern},
  <String, String>{'method': 'GET', 'pattern': providerPattern},
  <String, String>{'method': 'PATCH', 'pattern': providerPattern},
  <String, String>{'method': 'DELETE', 'pattern': providerPattern},
  <String, String>{'method': 'POST', 'pattern': providerRefreshPattern},
  <String, String>{'method': 'GET', 'pattern': providerModelsPattern},
  // 会话 / 历史 / 提问写接口（A3 写路径）。
  <String, String>{'method': 'POST', 'pattern': sessionsPattern},
  <String, String>{'method': 'PATCH', 'pattern': sessionDetailPattern},
  <String, String>{'method': 'DELETE', 'pattern': sessionDetailPattern},
  <String, String>{'method': 'POST', 'pattern': sessionSpecsPattern},
  <String, String>{'method': 'DELETE', 'pattern': conversationsPattern},
  <String, String>{'method': 'GET', 'pattern': questionsPattern},
  <String, String>{'method': 'POST', 'pattern': questionAnswerPattern},
  // 团队写 / 维护 / spec（A3 写路径）。
  <String, String>{'method': 'PATCH', 'pattern': teammatePattern},
  <String, String>{'method': 'POST', 'pattern': teammateMessagePattern},
  <String, String>{'method': 'GET', 'pattern': teammateLogPattern},
  <String, String>{'method': 'POST', 'pattern': agentCompactPattern},
  <String, String>{'method': 'POST', 'pattern': agentResetPattern},
  <String, String>{'method': 'POST', 'pattern': sshReconnectPattern},
  // 执行器激活（非 G-1：UI 开终端前真建连；与自建站 `agent_executor` 同一实现）。
  <String, String>{'method': 'POST', 'pattern': agentActivatePattern},
  // 分级记忆（AGENT-MEM M2）：条目 5 + 配置 2 + 管道 1 + 快照 1。
  <String, String>{'method': 'GET', 'pattern': agentMemoryPattern},
  <String, String>{'method': 'POST', 'pattern': agentMemoryPattern},
  <String, String>{'method': 'PATCH', 'pattern': agentMemoryItemPattern},
  <String, String>{'method': 'DELETE', 'pattern': agentMemoryItemPattern},
  <String, String>{'method': 'POST', 'pattern': agentMemorySearchPattern},
  <String, String>{'method': 'GET', 'pattern': agentMemoryConfigPattern},
  <String, String>{'method': 'PATCH', 'pattern': agentMemoryConfigPattern},
  <String, String>{'method': 'GET', 'pattern': agentMemoryPipelinePattern},
  <String, String>{'method': 'GET', 'pattern': promptSnapshotPattern},
  <String, String>{'method': 'GET', 'pattern': specsPattern},
  <String, String>{'method': 'GET', 'pattern': specDetailPattern},
];

/// 一条委派路由声明的形状（`{method, pattern}`）。
Map<String, String> routeDeclaration(String method, String pattern) =>
    <String, String>{'method': method, 'pattern': pattern};
