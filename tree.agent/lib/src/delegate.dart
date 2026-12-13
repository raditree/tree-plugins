import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import 'agent/compaction_service.dart';
import 'agent/question_store.dart';
import 'compat/protocol_types.dart';
import 'agent_config.dart';
import 'agent_store.dart';
import 'conversation_store.dart';
import 'llm/llm_types.dart' show normalizeBuiltinTools, validateBuiltinToolChoice;
import 'llm/model_catalog_client.dart';
import 'memory/memory_delegate.dart' show handleMemoryRoute;
import 'model_catalog.dart';
import 'model_meta.dart';
import 'runtime/agent_runtime.dart';
import 'workspace/workspace_io.dart';
import 'settings/global_prompt_file.dart';
import 'settings/prompt_store.dart';
import 'spec/spec_service.dart';
import 'session_store.dart';
import 'settings/domain_settings.dart';
import 'settings/provider_settings.dart';
import 'settings/ssh_config.dart';
import 'store/conversation_db.dart';
import 'store/records.dart';
import 'store/tree_paths.dart';
import 'teammates.dart';
import 'tool/question_channel.dart';
import 'tool/todo_store.dart';
import 'tool/tool_policy.dart';
import 'tool/tool_run_registry.dart';
import 'paths.dart';
import 'subagent_store.dart';
import 'team/team_repair.dart';

/// A2 已搬的只读路由（`G-1 对照表` 的编号见注释）。
const String todosPattern = '/api/agents/{agentId}/todos'; // agent 定义 #7
const String subagentsPattern = '/api/agents/{agentId}/subagents'; // 子 agent #8
const String subagentTranscriptPattern =
    '/api/agents/{agentId}/subagents/{subagentId}/transcript'; // 子 agent #9
const String agentsPattern = '/api/agents'; // agent 列表 #1
const String agentsStatePattern = '/api/agents/state'; // 运行状态快照（晚订阅者）
const String agentDetailPattern = '/api/agents/{agentId}'; // agent 详情 #3
const String sessionsPattern =
    '/api/agents/{agentId}/sessions'; // 会话列表 #3（会话/历史组）
const String sessionDetailPattern =
    '/api/agents/{agentId}/sessions/{sessionId}'; // 会话详情 #5（会话/历史组）
const String sessionSpecsPattern =
    '/api/agents/{agentId}/sessions/{sessionId}/specs'; // 会话已选规范
const String questionsPattern = '/api/questions'; // 提问列表
const String questionAnswerPattern = '/api/questions/{qid}/answer'; // 提问作答
const String modelsPattern = '/api/models'; // 模型池 #14
const String modelMetaPattern =
    '/api/models/{modelId}/meta'; // P8：端点元数据（价格 / 思考档位）
const String conversationsPattern =
    '/api/conversations/{agentId}'; // 会话历史 #1（会话/历史组）
const String conversationUnitsPattern =
    '/api/conversations/{agentId}/units'; // 折叠组摘要单元（分页）
const String conversationRunPattern =
    '/api/conversations/{agentId}/runs/{runId}'; // 展开组员显示行（按需）
const String messageDetailPattern =
    '/api/conversations/{agentId}/messages/{messageId}'; // F1 新增：单条消息详情（点击即查）
const String teammatesPattern =
    '/api/agents/{agentId}/teammates'; // 团队名册 #10（团队组）
const String agentModelsInfoPattern =
    '/api/agents/{agentId}/models-info'; // agent 定义 #6
const String agentToolPolicyPattern =
    '/api/agents/{agentId}/tool-policy'; // agent 工具白名单（P2 新增）
const String messagesPattern = '/api/agents/{agentId}/messages'; // C-08 新增：发消息
const String cancelPattern = '/api/agents/{agentId}/cancel'; // C-08 新增：停止
const String modelPattern = '/api/models/{modelId}'; // 模型池 #16（PATCH/DELETE）
const String providersPattern = '/api/providers'; // Provider 池（D7）
const String providerPattern = '/api/providers/{providerId}';
const String providerRefreshPattern = '/api/providers/{providerId}/refresh';
const String providerModelsPattern = '/api/providers/{providerId}/models';
const String tokenRatePattern = '/api/settings/token-rate'; // token 节奏 #1/#2
const String autoTitleSettingsPattern =
    '/api/settings/auto-title'; // 会话自动命名设置（TITLE-AUTO T3）

/// 全局系统提示词（GET 读 / POST 保存 / DELETE 重置回出厂）。
///
/// 用户 2026-12-12 拍板（P5/P6/Q1）：内置系统提示词是**用户数据**，落在
/// `<数据根>/config/system_prompt.md`，所有 agent 共用一份；每 agent 的追加仍在
/// `agents/<id>.yaml` 的 `system_prompt`（那个入口不动）。
///
/// 归在 `/api/settings/` 下而不是 `/api/agents/{agentId}/…`：它是全局设置，
/// 挂在 agent 下面会让人以为"每个 agent 各存一份"。
const String systemPromptPattern = '/api/settings/system-prompt';
const String teammatePattern =
    '/api/agents/{leaderId}/teammate/{memberId}'; // 团队写 #1
const String teammateMessagePattern =
    '/api/agents/{leaderId}/teammate/{memberId}/message'; // 团队写 #2
const String teammateLogPattern =
    '/api/agents/{leaderId}/teammate/{memberId}/log'; // 团队读 #3
const String agentCompactPattern = '/api/agents/{agentId}/compact'; // 维护 #2
const String agentResetPattern = '/api/agents/{agentId}/reset'; // 维护 #1
const String sshReconnectPattern =
    '/api/agents/{agentId}/ssh/reconnect'; // 维护 #3
const String agentActivatePattern =
    '/api/agents/{agentId}/activate'; // 执行器激活（非 G-1：终端开前真建连）
const String specsPattern = '/api/agents/{agentId}/specs'; // spec 列表
const String specDetailPattern =
    '/api/agents/{agentId}/specs/{specId}'; // spec 详情
const String toolsRunningPattern = '/api/tools/running'; // 运行监督 #1
const String toolsRunningClosePattern =
    '/api/tools/running/{handle}/close'; // 运行监督 #2

/// 从委派信封取 JSON body：内联 `body`，或核心因 chunked/大体积落盘的
/// `body_path`（同机路径，核心已校验）——两者都支持，否则 chunked 写路由
/// 会被当成空 body。
Map<String, dynamic> _bodyOf(Map<String, dynamic> envelope) {
  Object? raw = envelope['body'];
  if ((raw == null || (raw is String && raw.trim().isEmpty))) {
    final String bodyPath = (envelope['body_path'] ?? '').toString().trim();
    if (bodyPath.isNotEmpty) {
      try {
        raw = File(bodyPath).readAsStringSync();
      } catch (error) {
        throw FormatException('读取 body_path 失败：$error');
      }
    }
  }
  if (raw is Map) {
    return raw.map(
      (Object? key, Object? value) => MapEntry(key.toString(), value),
    );
  }
  if (raw is String && raw.trim().isNotEmpty) {
    final Object? decoded = jsonDecode(raw);
    if (decoded is Map) {
      return decoded.map(
        (Object? key, Object? value) => MapEntry(key.toString(), value),
      );
    }
    throw const FormatException('请求体不是 JSON 对象');
  }
  return <String, dynamic>{};
}

/// 处理一次 `api/delegate`（核心 → 插件）。
///
/// 信封字段（固定，缺任何一个都视为契约不完整）：`method / path / params / query /
/// headers / scope / workspace_dir / data_dir / agent_id / team_id / request_id`，
/// 小 JSON 带 `body`、大体积带 `body_path`。
///
/// 回包固定为 `{status, headers?, body? | result_path?}`，**body 是字符串**（核心按
/// Content-Type 原样写回 HTTP）。未实现的路由回 501 + 可读原因——委派语义里
/// 404 表示"核心没有这个接口"，而这里是"插件还没搬"。
Future<Map<String, dynamic>> handleApiDelegate(
  Map<String, dynamic> envelope, {
  AgentRuntime Function(String dataDir)? runtimeFor,
  ModelCatalogClient? modelCatalog,
}) async {
  try {
    final Map<String, dynamic> reply = await _dispatchDelegate(
      envelope,
      runtimeFor,
      modelCatalog,
    );
    return _offloadLargeReply(reply, _str(envelope['data_dir']));
  } catch (error) {
    // 与核心 `_dispatch` 的兜底同形：未捕获异常 ⇒ 500 + 可读原因。
    return _jsonReply(500, <String, dynamic>{'detail': '核心进程内部错误：$error'});
  }
}

/// 委派回包的内联字节预算。
///
/// 核心硬上限是 1 MiB（`CoreServer.delegateInlineBodyLimit`，超了直接 502
/// `bad_gateway`）。这里留 1/4 余量：会话一长，历史页（一页最多 2000 条全文）
/// 很容易越线——越线就落盘走 `result_path`，由核心流式回写并删除临时文件。
const int kDelegateInlineBodyBudget = 768 * 1024;

/// 落盘命名空间（核心只允许 `<data_dir>/plugin-data/<pluginId>` 或它自己的
/// 委派临时根；取前者：插件自有命名空间，跨版本稳定）。
const String kDelegateOutPluginId = 'tree.agent';

/// 落盘文件的保鲜期：核心读到后立即删除；这里只兜底"写成功但回包没走通"的
/// 残留（下一次写入顺手清掉）。
const Duration kDelegateOutTtl = Duration(hours: 1);

/// 超过 [kDelegateInlineBodyBudget] 时把 body 落到插件数据目录并改回
/// `result_path`；其余情况原样返回。
///
/// 落盘失败只能回内联——核心会以 502 明确报出"超限"，总比把这次回包吞掉强。
Map<String, dynamic> _offloadLargeReply(
  Map<String, dynamic> reply,
  String dataDir,
) {
  final Object? raw = reply['body'];
  if (raw is! String || raw.isEmpty) return reply;
  if (utf8.encode(raw).length <= kDelegateInlineBodyBudget) return reply;
  if (dataDir.isEmpty) return reply;
  try {
    final Directory dir = Directory(
      p.join(dataDir, 'plugin-data', kDelegateOutPluginId, 'delegate-out'),
    )..createSync(recursive: true);
    _pruneDelegateOut(dir);
    final File file = File(
      p.join(dir.path, 'reply-${DateTime.now().microsecondsSinceEpoch}.json'),
    );
    file.writeAsStringSync(raw, flush: true);
    return <String, dynamic>{
      'status': reply['status'] ?? 200,
      if (reply['headers'] != null) 'headers': reply['headers'],
      'result_path': file.path,
    };
  } catch (_) {
    return reply;
  }
}

void _pruneDelegateOut(Directory dir) {
  final DateTime deadline = DateTime.now().subtract(kDelegateOutTtl);
  try {
    for (final FileSystemEntity entity in dir.listSync()) {
      if (entity is! File) continue;
      try {
        if (entity.statSync().modified.isBefore(deadline)) entity.deleteSync();
      } catch (_) {
        // 单个文件删不掉不影响这次回包。
      }
    }
  } catch (_) {
    // 目录列不出来也不影响这次回包。
  }
}

Future<Map<String, dynamic>> _dispatchDelegate(
  Map<String, dynamic> envelope,
  AgentRuntime Function(String dataDir)? runtimeFor,
  ModelCatalogClient? modelCatalog,
) async {
  final String method = _str(envelope['method']).toUpperCase();
  final String path = _str(envelope['path']);
  final String dataDir = _str(envelope['data_dir']);
  final Map<String, dynamic> params = _map(envelope['params']);
  final Map<String, dynamic> query = _map(envelope['query']);
  if (dataDir.isEmpty) {
    return _jsonReply(500, <String, dynamic>{
      'detail': '委派信封缺少 data_dir（核心契约不完整）',
    });
  }
  final AgentDataPaths paths = AgentDataPaths(dataDir);

  // ── 会话写接口（创建 / 改名 / 删除 / 已选规范）────────────────────
  if (method == 'POST' && _matches(sessionsPattern, path)) {
    final String agentId = _str(params['agentId']);
    final AgentRuntime runtime = AgentRuntime.forDataDir(paths.root);
    if (runtime.store.agent(agentId) == null) {
      return _jsonReply(404, <String, dynamic>{'detail': 'agent 不存在'});
    }
    final Map<String, dynamic> body = _bodyOf(envelope);
    final CoreSession? session = runtime.store.createSession(
      agentId,
      title: body['title'] as String? ?? '',
      sessionId: body['session_id'] as String?,
    );
    if (session == null) {
      return _jsonReply(404, <String, dynamic>{'detail': 'agent 不存在'});
    }
    return _jsonReply(200, <String, dynamic>{
      'success': true,
      'session': session.toApiJson(),
    });
  }
  if (method == 'PATCH' && _matches(sessionDetailPattern, path)) {
    final String agentId = _str(params['agentId']);
    final String sessionId = _str(params['sessionId']);
    final AgentRuntime runtime = AgentRuntime.forDataDir(paths.root);
    final bool renamed = runtime.store.renameSession(
      agentId,
      sessionId,
      _bodyOf(envelope)['title'] as String? ?? '',
    );
    if (!renamed) {
      return _jsonReply(404, <String, dynamic>{'detail': '会话不存在'});
    }
    return _jsonReply(200, <String, dynamic>{'success': true});
  }
  if (method == 'DELETE' && _matches(sessionDetailPattern, path)) {
    final String agentId = _str(params['agentId']);
    final String sessionId = _str(params['sessionId']);
    final AgentRuntime runtime = AgentRuntime.forDataDir(paths.root);
    runtime.registry.forgetSession(agentId, sessionId);
    if (!runtime.store.deleteSession(agentId, sessionId)) {
      return _jsonReply(404, <String, dynamic>{'detail': '会话不存在'});
    }
    return _jsonReply(200, <String, dynamic>{'success': true});
  }
  if (method == 'POST' && _matches(sessionSpecsPattern, path)) {
    final String agentId = _str(params['agentId']);
    final String sessionId = _str(params['sessionId']);
    final AgentRuntime runtime = AgentRuntime.forDataDir(paths.root);
    if (runtime.store.session(agentId, sessionId) == null) {
      return _jsonReply(404, <String, dynamic>{'detail': '会话不存在'});
    }
    final List<String> specIds = <String>[
      for (final Object? item
          in (_bodyOf(envelope)['spec_ids'] as List<dynamic>? ??
              const <dynamic>[]))
        '$item',
    ];
    runtime.store.setSelectedSpecs(agentId, sessionId, specIds);
    return _jsonReply(200, <String, dynamic>{
      'success': true,
      'selected_spec_ids': specIds,
    });
  }

  // ── 会话清空（DELETE /api/conversations/{agentId}）────────────────
  if (method == 'DELETE' && _matches(conversationsPattern, path)) {
    final String agentId = _str(params['agentId']);
    final AgentRuntime runtime = AgentRuntime.forDataDir(paths.root);
    final String sid = _queryString(query, 'session_id');
    // 返回条数按缓存计数：先异步装载目标会话，否则会把"未装载"当成"0 条"。
    if (sid.isEmpty || sid == 'all') {
      for (final CoreSession s in runtime.store.sessions(agentId)) {
        await runtime.store.ensureMessagesLoaded(agentId, s.sessionId);
      }
    } else {
      await runtime.store.ensureMessagesLoaded(agentId, sid);
    }
    final int deleted = runtime.store.clearMessages(agentId, sessionId: sid);
    return _jsonReply(200, <String, dynamic>{
      'success': true,
      'deleted': deleted,
    });
  }

  // ── 提问列表 / 作答 ──────────────────────────────────────────────
  if (method == 'GET' && _matches(questionsPattern, path)) {
    final AgentRuntime runtime = AgentRuntime.forDataDir(paths.root);
    final List<QuestionRecord> records = runtime.questionStore.list(
      agentId: _queryString(query, 'agent_id'),
      sessionId: _queryString(query, 'session_id'),
    );
    final String status = _queryString(query, 'status');
    final List<QuestionRecord> filtered = status.isEmpty
        ? records
        : records.where((QuestionRecord r) => r.status == status).toList();
    filtered.sort(
      (QuestionRecord a, QuestionRecord b) =>
          b.createdAt.compareTo(a.createdAt),
    );
    return _jsonReply(200, <String, dynamic>{
      'questions': <Map<String, dynamic>>[
        for (final QuestionRecord record in filtered) record.toApiJson(),
      ],
      'total': filtered.length,
    });
  }
  if (method == 'POST' && _matches(questionAnswerPattern, path)) {
    final String qid = _str(params['qid']);
    final AgentRuntime runtime = AgentRuntime.forDataDir(paths.root);
    final Map<String, dynamic> body = _bodyOf(envelope);
    final Object? rawAnswers = body['answers'];
    final List<String> answers = rawAnswers is List
        ? rawAnswers.map((Object? e) => e?.toString() ?? '').toList()
        : <String>[(body['answer'] ?? '').toString()];
    final QuestionRecord? record = runtime.questionStore.byId(qid);
    if (record == null || !record.isPending) {
      return _jsonReply(404, <String, dynamic>{'detail': '没有等待回答的问题'});
    }
    if (!runtime.questions.answer(qid, answers)) {
      return _jsonReply(400, <String, dynamic>{'detail': '没有等待回答的问题'});
    }
    return _jsonReply(200, <String, dynamic>{
      'success': true,
      'qid': qid,
      'status': record.status,
      'answers': record.answers,
    });
  }

  // ── 团队写接口（成员模型分配 / 直接发消息 / 活动日志）──────────────
  if (method == 'PATCH' && _matches(teammatePattern, path)) {
    final AgentRuntime runtime = AgentRuntime.forDataDir(paths.root);
    final Map<String, dynamic> result = runtime.teamService.assignModel(
      topId: _str(params['leaderId']),
      memberId: _str(params['memberId']),
      body: _bodyOf(envelope),
    );
    final Object? error = result['error'];
    if (error != null) {
      final String message = error.toString();
      return _jsonReply(
        message.startsWith('成员不存在') ? 404 : 400,
        <String, dynamic>{'detail': message},
      );
    }
    return _jsonReply(200, result);
  }
  if (method == 'POST' && _matches(teammateMessagePattern, path)) {
    final String content = (_bodyOf(envelope)['content'] ?? '').toString();
    if (content.trim().isEmpty) {
      return _jsonReply(200, <String, dynamic>{
        'success': false,
        'error': '缺少 content',
      });
    }
    final AgentRuntime runtime = AgentRuntime.forDataDir(paths.root);
    final String sessionId = (_bodyOf(envelope)['session_id'] ?? '')
        .toString()
        .trim();
    final Map<String, dynamic> result = await runtime.messageDispatcher
        .sendFromUser(
          targetId: _str(params['memberId']),
          content: content,
          sessionId: sessionId.isEmpty ? 'session_default' : sessionId,
        );
    return _jsonReply(200, result);
  }
  if (method == 'GET' && _matches(teammateLogPattern, path)) {
    final int lines = int.tryParse(_queryString(query, 'lines')) ?? 60;
    final AgentRuntime runtime = AgentRuntime.forDataDir(paths.root);
    final Map<String, dynamic> read = await runtime.messageDispatcher
        .readActivityLog(_str(params['memberId']), lines: lines);
    return _jsonReply(200, <String, dynamic>{
      'success': read['success'] ?? true,
      'log': read['log'] ?? '',
      'path': read['path'] ?? '',
    });
  }

  // ── 重置工作空间提示词 / Spec（POST /api/agents/{agentId}/reset）──
  if (method == 'POST' && _matches(agentResetPattern, path)) {
    final String agentId = _str(params['agentId']);
    if (AgentRuntime.forDataDir(paths.root).store.agent(agentId) == null) {
      return _jsonReply(404, <String, dynamic>{'detail': 'agent 不存在'});
    }
    final String target = (_bodyOf(envelope)['target'] ?? 'all')
        .toString()
        .toLowerCase();
    if (target != 'system_prompt' && target != 'spec' && target != 'all') {
      return _jsonReply(400, <String, dynamic>{
        'detail': 'target 只能是 system_prompt / spec / all',
      });
    }
    final AgentRuntime runtime = AgentRuntime.forDataDir(paths.root);
    final WorkspaceIO? io = await runtime.workspaceIoFor(agentId, '');
    if (io == null) {
      return _jsonReply(400, <String, dynamic>{
        'detail': '工作空间不可用（未接线 / SSH 配置不完整），无法重置',
      });
    }
    final Map<String, dynamic> result = <String, dynamic>{'success': true};
    if (target == 'system_prompt' || target == 'all') {
      final SystemPromptStore prompts = SystemPromptStore(
        ioFor: (String agent) => runtime.workspaceIoFor(agent, ''),
      );
      final PromptResetResult reset = await prompts.reset(agentId, io);
      await prompts.refresh(agentId);
      result['system_prompt'] = reset.toJson();
    }
    if (target == 'spec' || target == 'all') {
      result['spec'] = await runtime.specService.reset(agentId, io);
      await runtime.specService.refreshIndex(agentId, io);
    }
    return _jsonReply(200, result);
  }

  // ── SSH 链路显式重连（POST /api/agents/{agentId}/ssh/reconnect）────
  if (method == 'POST' && _matches(sshReconnectPattern, path)) {
    final String agentId = _str(params['agentId']);
    final AgentRuntime runtime = AgentRuntime.forDataDir(paths.root);
    final CoreAgent? agent = runtime.store.agent(agentId);
    if (agent == null) {
      return _jsonReply(404, <String, dynamic>{'detail': 'agent 不存在：$agentId'});
    }
    if (agent.sshConfig == null) {
      return _jsonReply(400, <String, dynamic>{
        'detail': '该 agent 未使用 SSH（本地工作空间），没有可重连的远端链路',
      });
    }
    try {
      final Map<String, dynamic> result = await runtime.reconnectSsh(agentId);
      return _jsonReply(200, <String, dynamic>{
        'ok': true,
        'agent_id': agentId,
        'stale': result['stale'] ?? false,
      });
    } catch (error) {
      final String message = error.toString();
      final int status = message.contains('不是 SSH') ? 400 : 500;
      return _jsonReply(status, <String, dynamic>{'detail': message});
    }
  }

  // ── 激活 agent 执行器（POST /api/agents/{agentId}/activate）──────────
  //
  // 与自建执行站 `agent_executor` 的 `executor.activate` 同一实现：
  // local 只检查设备与工作空间；ssh 真建连并登记租约。UI 在开终端前调用它，
  // 免得 SSH 终端因为"还没有租约"而失败。
  if (method == 'POST' && _matches(agentActivatePattern, path)) {
    final String agentId = _str(params['agentId']);
    final AgentRuntime runtime = AgentRuntime.forDataDir(paths.root);
    if (runtime.store.agent(agentId) == null) {
      return _jsonReply(404, <String, dynamic>{'detail': 'agent 不存在：$agentId'});
    }
    final Map<String, dynamic> result = await runtime.activateAgentExecutor(
      agentId,
    );
    if (result['ok'] != true) {
      // 502：失败发生在下游执行器（SSH 连不上 / 工作空间不可写），不是请求本身不合法。
      return _jsonReply(502, <String, dynamic>{
        'detail': result['error'] ?? '执行器激活失败',
        if (result['mode'] != null) 'mode': result['mode'],
      });
    }
    return _jsonReply(200, result);
  }

  // ── 手动压缩（POST /api/agents/{agentId}/compact）──────────────────
  if (method == 'POST' && _matches(agentCompactPattern, path)) {
    final String agentId = _str(params['agentId']);
    final AgentRuntime runtime = AgentRuntime.forDataDir(paths.root);
    final String sessionId = (_bodyOf(envelope)['session_id'] ?? '').toString();
    // 闸门按会话判定：其它会话在跑不阻塞本次压缩。
    // （`CoreSession.defaultSessionId` 与核心 `TreeStore.defaultSessionId` 同值。）
    final String gateSession = sessionId.isEmpty
        ? CoreSession.defaultSessionId
        : sessionId;
    if (runtime.conversation.isSessionRunning(agentId, gateSession)) {
      return _jsonReply(200, <String, dynamic>{
        'success': true,
        'compressed': false,
        'reason': 'agent_working',
        'context_size': 0,
      });
    }
    final CompactionResult result = await runtime.compaction.compact(
      agentId,
      sessionId,
    );
    if (result.error.isNotEmpty) {
      return _jsonReply(result.status, <String, dynamic>{
        'detail': result.error,
      });
    }
    return _jsonReply(200, result.toJson());
  }

  // ── Spec 列表 / 详情（经执行站读工作空间）─────────────────────────
  if (method == 'GET' && _matches(specsPattern, path)) {
    final String agentId = _str(params['agentId']);
    final AgentRuntime runtime = AgentRuntime.forDataDir(paths.root);
    final String sessionId = _queryString(query, 'session_id').isEmpty
        ? 'session_default'
        : _queryString(query, 'session_id');
    final CoreSession? session = runtime.store.session(agentId, sessionId);
    final List<SpecDocument> documents = await runtime.specService.index(
      agentId,
      await runtime.workspaceIoFor(agentId, sessionId),
    );
    return _jsonReply(200, <String, dynamic>{
      'specs': <Map<String, dynamic>>[
        for (final SpecDocument document in documents) document.toMetaJson(),
      ],
      'selected_spec_ids': session?.selectedSpecIds ?? <String>[],
    });
  }
  if (method == 'GET' && _matches(specDetailPattern, path)) {
    final String agentId = _str(params['agentId']);
    final String specId = _str(params['specId']);
    final AgentRuntime runtime = AgentRuntime.forDataDir(paths.root);
    final SpecDocument? document = await runtime.specService.detail(
      agentId,
      await runtime.workspaceIoFor(agentId, ''),
      specId,
    );
    if (document == null) {
      return _jsonReply(404, <String, dynamic>{'detail': 'Spec 不存在: $specId'});
    }
    return _jsonReply(200, <String, dynamic>{
      'meta': document.toMetaJson(),
      'content': document.raw,
    });
  }

  // ── Provider 池（D7）──────────────────────────────────────────────
  if (method == 'GET' && _matches(providersPattern, path)) {
    final AgentRuntime runtime = AgentRuntime.forDataDir(paths.root);
    final List<CoreModelConfig> models = runtime.settings.models();
    return _jsonReply(200, <String, dynamic>{
      'providers': <Map<String, dynamic>>[
        for (final ProviderConfig provider in runtime.settings.providers())
          providerApiJson(
            paths,
            provider,
            boundModelCount: models
                .where((CoreModelConfig model) => model.provider == provider.id)
                .length,
          ),
      ],
    });
  }
  if (method == 'POST' && _matches(providersPattern, path)) {
    final Map<String, dynamic> body = _bodyOf(envelope);
    final String? invalid = ProviderConfig.validateProvider(body);
    if (invalid != null) {
      return _jsonReply(400, <String, dynamic>{'detail': invalid});
    }
    final AgentRuntime runtime = AgentRuntime.forDataDir(paths.root);
    final ProviderConfig? provider = runtime.settings.createProvider(body);
    if (provider == null) {
      return _jsonReply(400, <String, dynamic>{'detail': 'provider 创建失败'});
    }
    await runtime.settingsSink.flush();
    // 新增即拉一次目录：失败只记 error，不阻断保存（§5.1.3）。
    final ProviderModelCache cache = await refreshProviderCatalog(
      paths,
      provider,
      client: modelCatalog,
    );
    return _jsonReply(200, <String, dynamic>{
      'success': true,
      'provider': providerApiJson(paths, provider),
      'cache': providerCacheJson(cache),
    });
  }
  if (method == 'GET' && _matches(providerPattern, path)) {
    final AgentRuntime runtime = AgentRuntime.forDataDir(paths.root);
    final ProviderConfig? provider = runtime.settings.provider(
      _str(params['providerId']),
    );
    if (provider == null) {
      return _jsonReply(404, <String, dynamic>{'detail': 'provider 不存在'});
    }
    final ProviderModelCache? cache = readProviderModelCache(
      paths,
      provider.id,
    );
    return _jsonReply(200, <String, dynamic>{
      'provider': providerApiJson(
        paths,
        provider,
        boundModelCount: runtime.settings.boundModelKeys(provider.id).length,
      ),
      'cache': cache == null ? null : providerCacheJson(cache),
    });
  }
  if (method == 'PATCH' && _matches(providerPattern, path)) {
    final String providerId = _str(params['providerId']);
    final AgentRuntime runtime = AgentRuntime.forDataDir(paths.root);
    final ProviderConfig? existing = runtime.settings.provider(providerId);
    if (existing == null) {
      return _jsonReply(404, <String, dynamic>{'detail': 'provider 不存在'});
    }
    final Map<String, dynamic> body = _bodyOf(envelope);
    final String? invalid = ProviderConfig.validateProvider(
      body,
      base: existing,
    );
    if (invalid != null) {
      return _jsonReply(400, <String, dynamic>{'detail': invalid});
    }
    final ProviderConfig? provider = runtime.settings.updateProvider(
      providerId,
      body,
    );
    if (provider == null) {
      return _jsonReply(404, <String, dynamic>{'detail': 'provider 不存在'});
    }
    await runtime.settingsSink.flush();
    return _jsonReply(200, <String, dynamic>{
      'success': true,
      'provider': providerApiJson(paths, provider),
    });
  }
  if (method == 'DELETE' && _matches(providerPattern, path)) {
    final String providerId = _str(params['providerId']);
    final AgentRuntime runtime = AgentRuntime.forDataDir(paths.root);
    final ProviderConfig? provider = runtime.settings.provider(providerId);
    if (provider == null) {
      return _jsonReply(404, <String, dynamic>{'detail': 'provider 不存在'});
    }
    final List<String> bound = runtime.settings.boundModelKeys(provider.id);
    if (bound.isNotEmpty) {
      return _jsonReply(409, <String, dynamic>{
        'detail': 'provider 下还有 ${bound.length} 个模型，请先删除或转移',
        'bound_models': bound,
      });
    }
    runtime.settings.deleteProvider(provider.id);
    removeProviderModelCache(paths, provider.id);
    await runtime.settingsSink.flush();
    return _jsonReply(200, <String, dynamic>{'success': true});
  }
  if (method == 'POST' && _matches(providerRefreshPattern, path)) {
    final AgentRuntime runtime = AgentRuntime.forDataDir(paths.root);
    final ProviderConfig? provider = runtime.settings.provider(
      _str(params['providerId']),
    );
    if (provider == null) {
      return _jsonReply(404, <String, dynamic>{'detail': 'provider 不存在'});
    }
    final ProviderModelCache cache = await refreshProviderCatalog(
      paths,
      provider,
      client: modelCatalog,
    );
    return _jsonReply(200, <String, dynamic>{
      'success': cache.error.isEmpty,
      if (cache.error.isNotEmpty) 'error': cache.error,
      'cache': providerCacheJson(cache),
    });
  }
  if (method == 'GET' && _matches(providerModelsPattern, path)) {
    final AgentRuntime runtime = AgentRuntime.forDataDir(paths.root);
    final ProviderConfig? provider = runtime.settings.provider(
      _str(params['providerId']),
    );
    if (provider == null) {
      return _jsonReply(404, <String, dynamic>{'detail': 'provider 不存在'});
    }
    final ProviderModelCache cache =
        readProviderModelCache(paths, provider.id) ??
        ProviderModelCache(providerId: provider.id);
    return _jsonReply(200, providerCacheJson(cache));
  }

  // ── 模型池写接口（POST / PATCH / DELETE）──────────────────────────
  if (method == 'POST' && _matches(modelsPattern, path)) {
    final Map<String, dynamic> body = _bodyOf(envelope);
    final String? invalid = DomainSettings.validateNewModel(body);
    if (invalid != null) {
      return _jsonReply(400, <String, dynamic>{'detail': invalid});
    }
    final AgentRuntime runtime = AgentRuntime.forDataDir(paths.root);
    final String providerId = (body['provider'] as String? ?? '').trim();
    if (providerId.isNotEmpty &&
        runtime.settings.provider(providerId) == null) {
      return _jsonReply(400, <String, dynamic>{
        'detail': 'provider 不存在：$providerId',
      });
    }
    final CoreModelConfig? model = runtime.settings.createModel(body);
    if (model == null) {
      return _jsonReply(409, <String, dynamic>{
        'detail':
            '模型已存在：${providerId.isEmpty ? '' : '$providerId/'}'
            '${body['model_id']}',
      });
    }
    await runtime.settingsSink.flush();
    return _jsonReply(200, <String, dynamic>{
      'success': true,
      'model': model.toApiJson(),
    });
  }
  if (method == 'PATCH' && _matches(modelPattern, path)) {
    final String modelId = _str(params['modelId']);
    final AgentRuntime runtime = AgentRuntime.forDataDir(paths.root);
    final ModelResolution resolution = runtime.settings.resolveModel(modelId);
    if (resolution.ambiguous) {
      return _jsonReply(409, _ambiguousModel(resolution));
    }
    final CoreModelConfig? existing = resolution.model;
    if (existing == null) {
      return _jsonReply(404, <String, dynamic>{'detail': '模型不存在'});
    }
    final Map<String, dynamic> body = _bodyOf(envelope);
    // MP-2：kind / protocol 创建后不可改，组合与类型必填项仍须成立。
    final String? invalid = DomainSettings.validateModelChange(existing, body);
    if (invalid != null) {
      return _jsonReply(400, <String, dynamic>{'detail': invalid});
    }
    final CoreModelConfig? model = runtime.settings.updateModel(
      existing.key,
      body,
    );
    if (model == null) {
      return _jsonReply(404, <String, dynamic>{'detail': '模型不存在'});
    }
    // 端点 / 密钥变了：旧的探测结果（价格、档位）不再可信，丢弃等重新探测。
    // 只改 name / thinking 等展示字段不清缓存（否则改个名字就要重新探测）。
    if (body.containsKey('base_url') || body.containsKey('api_key')) {
      _removeModelMetaFor(paths, existing);
    }
    await runtime.settingsSink.flush();
    return _jsonReply(200, <String, dynamic>{
      'success': true,
      'model': model.toApiJson(),
    });
  }
  if (method == 'DELETE' && _matches(modelPattern, path)) {
    final String modelId = _str(params['modelId']);
    final AgentRuntime runtime = AgentRuntime.forDataDir(paths.root);
    final ModelResolution resolution = runtime.settings.resolveModel(modelId);
    if (resolution.ambiguous) {
      return _jsonReply(409, _ambiguousModel(resolution));
    }
    final CoreModelConfig? existing = resolution.model;
    if (existing == null || !runtime.settings.deleteModel(existing.key)) {
      return _jsonReply(404, <String, dynamic>{'detail': '模型不存在'});
    }
    _removeModelMetaFor(paths, existing);
    await runtime.settingsSink.flush();
    final List<String> bound = <String>[
      for (final AgentRecord record in readAgentRecords(paths))
        if (_bindsModel(record.modelId, existing)) record.id,
    ];
    return _jsonReply(200, <String, dynamic>{
      'success': true,
      'bound_agents': bound,
    });
  }

  // ── 模型元数据（P8）：价格 / 思考强度档位探测与缓存 ────────────────
  if (method == 'GET' && _matches(modelMetaPattern, path)) {
    final String modelId = _str(params['modelId']);
    final AgentRuntime runtime = AgentRuntime.forDataDir(paths.root);
    final ModelResolution resolution = runtime.settings.resolveModel(modelId);
    if (resolution.ambiguous) {
      return _jsonReply(409, _ambiguousModel(resolution));
    }
    final CoreModelConfig? model = resolution.model;
    if (model == null) {
      return _jsonReply(404, <String, dynamic>{'detail': '模型不存在'});
    }
    final ModelMeta? meta =
        readModelMeta(paths, _metaKeyOf(model)) ??
        readModelMeta(paths, model.modelId);
    return _jsonReply(200, <String, dynamic>{
      'model_id': model.key,
      'meta': meta?.toJson(),
    });
  }
  if (method == 'POST' && _matches(modelMetaPattern, path)) {
    final String modelId = _str(params['modelId']);
    final AgentRuntime runtime = AgentRuntime.forDataDir(paths.root);
    final ModelResolution resolution = runtime.settings.resolveModel(modelId);
    if (resolution.ambiguous) {
      return _jsonReply(409, _ambiguousModel(resolution));
    }
    final CoreModelConfig? model = resolution.model;
    if (model == null) {
      return _jsonReply(404, <String, dynamic>{'detail': '模型不存在'});
    }
    final ModelCatalogClient catalog = modelCatalog ?? ModelCatalogClient();
    final bool owns = modelCatalog == null;
    try {
      final ModelMeta meta = await catalog.probe(model);
      // 缓存键用模型池身份（`provider/model_id`）：同一端点模型挂在两个 provider
      // 下时价格/档位不能互相串味。
      final ModelMeta keyed = meta.withModelId(_metaKeyOf(model));
      writeModelMeta(paths, keyed);
      return _jsonReply(200, <String, dynamic>{
        'success': true,
        'model_id': model.key,
        'meta': keyed.toJson(),
      });
    } on ModelMetaFailure catch (error) {
      final ModelMeta failed = _failedMeta(
        paths,
        _metaKeyOf(model),
        error.message,
      );
      return _jsonReply(200, <String, dynamic>{
        'success': false,
        'model_id': model.key,
        'error': error.message,
        'meta': failed.toJson(),
      });
    } catch (error) {
      final ModelMeta failed = _failedMeta(
        paths,
        _metaKeyOf(model),
        '探测失败：$error',
      );
      return _jsonReply(200, <String, dynamic>{
        'success': false,
        'model_id': model.key,
        'error': failed.error,
        'meta': failed.toJson(),
      });
    } finally {
      if (owns) catalog.close();
    }
  }

  // ── 全局系统提示词（GET/POST/DELETE /api/settings/system-prompt）────────
  //
  // GET 回「前槽 / 后槽 / 路径 / 是否出厂默认」；POST 保存（自动备份 .bak.<n>）；
  // DELETE 重置回出厂内容。**前后槽分开回**：设置页就是两个编辑区，环境段由代码
  // 插在中间（见 `settings/global_prompt_file.dart` 的前后槽说明）。
  if (method == 'GET' && _matches(systemPromptPattern, path)) {
    final String root = paths.root;
    final String? raw = await readGlobalPrompt(root);
    final ({String front, String rear, bool split}) slots =
        splitGlobalPrompt(raw ?? '');
    final String seedNormalized =
        SystemPromptStore.stripHtmlComments(defaultSystemPromptSeed).trim();
    return _jsonReply(200, <String, dynamic>{
      'path': globalPromptPath(root),
      'exists': raw != null,
      'front': slots.front,
      'rear': slots.rear,
      // 用户删掉标记时 split=false：设置页据此提示"环境段会退到最前"
      'split': slots.split,
      // 有没有被改过（null 文件也当未改：它等价于出厂）
      'is_default': raw == null ||
          SystemPromptStore.stripHtmlComments(raw).trim() == seedNormalized,
      // 出厂内容也给出去：设置页的"重置"需要预览要变成什么
      'factory': defaultSystemPromptSeed,
    });
  }
  if (method == 'POST' && _matches(systemPromptPattern, path)) {
    final Map<String, dynamic> body = _bodyOf(envelope);
    final Object? front = body['front'];
    final Object? rear = body['rear'];
    if (front is! String && rear is! String && body['text'] is! String) {
      return _jsonReply(400, <String, dynamic>{
        'success': false,
        'error': '要么给 front/rear（前后槽分别保存），要么给 text（整份保存）',
      });
    }
    final String text = body['text'] is String
        ? body['text'] as String
        : joinGlobalPrompt(
            front is String ? front : '',
            rear is String ? rear : '',
          );
    final AgentRuntime runtime = AgentRuntime.forDataDir(paths.root);
    runtime.promptStore.dataRoot = paths.root;
    final PromptResetResult saved = await runtime.promptStore.save(text);
    return _jsonReply(200, <String, dynamic>{
      'success': true,
      'path': saved.path,
      'backup': saved.backup,
    });
  }
  if (method == 'DELETE' && _matches(systemPromptPattern, path)) {
    final AgentRuntime runtime = AgentRuntime.forDataDir(paths.root);
    runtime.promptStore.dataRoot = paths.root;
    final PromptResetResult reset =
        await runtime.promptStore.save(defaultSystemPromptSeed);
    return _jsonReply(200, <String, dynamic>{
      'success': true,
      'path': reset.path,
      'backup': reset.backup,
      'restored': reset.restored,
    });
  }
  // ── 会话自动命名设置（GET/POST /api/settings/auto-title）────────────
  if (method == 'GET' && _matches(autoTitleSettingsPattern, path)) {
    final AgentRuntime runtime = AgentRuntime.forDataDir(paths.root);
    return _jsonReply(200, <String, dynamic>{
      'enabled': runtime.settings.domain.autoTitle,
      'refine': runtime.settings.domain.autoTitleRefine,
      'model': runtime.settings.domain.titleLlmModel,
    });
  }
  if (method == 'POST' && _matches(autoTitleSettingsPattern, path)) {
    final Map<String, dynamic> body = _bodyOf(envelope);
    final AgentRuntime runtime = AgentRuntime.forDataDir(paths.root);
    runtime.settings.domain.setAutoTitle(
      enabled: body['enabled'] is bool ? body['enabled'] as bool : null,
      refine: body['refine'] is bool ? body['refine'] as bool : null,
      model: body['model'] is String ? body['model'] as String : null,
    );
    await runtime.settingsSink.flush();
    return _jsonReply(200, <String, dynamic>{
      'enabled': runtime.settings.domain.autoTitle,
      'refine': runtime.settings.domain.autoTitleRefine,
      'model': runtime.settings.domain.titleLlmModel,
    });
  }

  // ── token 节奏（GET/POST /api/settings/token-rate）──────────────────
  if (method == 'GET' && _matches(tokenRatePattern, path)) {
    final AgentRuntime runtime = AgentRuntime.forDataDir(paths.root);
    return _jsonReply(200, <String, dynamic>{
      'token_rate': runtime.settings.tokenAcquisitionRate,
      'min': DomainSettings.tokenRateMin,
      'max': DomainSettings.tokenRateMax,
    });
  }
  if (method == 'POST' && _matches(tokenRatePattern, path)) {
    final Map<String, dynamic> body = _bodyOf(envelope);
    final AgentRuntime runtime = AgentRuntime.forDataDir(paths.root);
    final int requested =
        (body['token_rate'] as num?)?.toInt() ?? DomainSettings.tokenRateMax;
    final int applied = runtime.settings.setTokenAcquisitionRate(requested);
    await runtime.settingsSink.flush();
    return _jsonReply(200, <String, dynamic>{
      'token_rate': applied,
      'min': DomainSettings.tokenRateMin,
      'max': DomainSettings.tokenRateMax,
    });
  }

  // 运行中工具：只读快照（数据源是插件进程内的登记表，重启即清空）。
  if (method == 'GET' && _matches(toolsRunningPattern, path)) {
    return _jsonReply(
      200,
      AgentRuntime.forDataDir(paths.root).toolRuns.snapshot(),
    );
  }

  // 运行中工具：显式关闭（与执行站 tool.close 同一个实现）。
  if (method == 'POST' && _matches(toolsRunningClosePattern, path)) {
    final String handle = _str(params['handle']);
    final ToolCloseOutcome outcome = await AgentRuntime.forDataDir(paths.root)
        .toolRuns
        .close(handle);
    if (!outcome.closed) {
      return _jsonReply(404, <String, dynamic>{'detail': outcome.note});
    }
    return _jsonReply(200, outcome.toJson());
  }

  // C-08：发消息（写；落库 + 入队生成，不等本轮跑完）。
  if (method == 'POST' && _matches(messagesPattern, path)) {
    final String agentId = _str(params['agentId']);
    final Map<String, dynamic> body = _bodyOf(envelope);
    final String content = _str(body['content']);
    final List<dynamic> attachments = body['attachments'] is List<dynamic>
        ? body['attachments'] as List<dynamic>
        : const <dynamic>[];
    // **仅附件、无正文是合法的**（用户 2026-11-28）：现代对话产品都支持"只发文件"，
    // 建模侧也有那条路（附件段拼进 user 消息，压缩估算共用同一份）。只有两者都空
    // 才是真的空消息。
    if (content.trim().isEmpty && attachments.isEmpty) {
      return _jsonReply(400, <String, dynamic>{'detail': 'content 不能为空'});
    }
    final Map<String, dynamic>? result =
        await AgentRuntime.forDataDir(paths.root).sendMessage(
          agentId: agentId,
          content: content,
          sessionId: _str(body['session_id']),
          attachments: attachments.isEmpty ? null : attachments,
        );
    if (result == null) {
      return _jsonReply(404, <String, dynamic>{'detail': '未知 agent：$agentId'});
    }
    return _jsonReply(200, result);
  }

  // C-08：停止（写；TOP 级联团队树，成员只停自己）。
  if (method == 'POST' && _matches(cancelPattern, path)) {
    final String agentId = _str(params['agentId']);
    final Map<String, dynamic> body = _bodyOf(envelope);
    // `force: true` = 用户**再点一次**停止键（两级停止的第 ② 步）：除正常取消外，
    // 还要关掉该 (agent, 会话) 正在跑的工具（收敛 + 本机真杀进程树）。可选键，
    // 老前端不带 ⇒ 行为与改动前逐字一致。
    final bool force = body['force'] == true;
    final Map<String, dynamic>? summary = AgentRuntime.forDataDir(paths.root)
        .cancel(agentId, sessionId: _str(body['session_id']), force: force);
    if (summary == null) {
      return _jsonReply(404, <String, dynamic>{'detail': '未知 agent：$agentId'});
    }
    return _jsonReply(200, <String, dynamic>{
      'success': true,
      'agent_id': agentId,
      ...summary,
    });
  }

  // 全局只读：agent 列表（22 键 + 预览 + 待处理成员数，按 updatedAt 降序）。
  if (method == 'GET' && _matches(agentsPattern, path)) {
    final List<AgentRecord> records = readAgentRecords(paths)
      ..sort((AgentRecord a, AgentRecord b) {
        final int byTime = b.updatedAt.compareTo(a.updatedAt);
        // updatedAt 同刻时按 id 升序：文件扫描顺序在 Windows 上不稳定，
        // 没有 tie-break 会让列表（与自检快照）偶发换序。
        return byTime != 0 ? byTime : a.id.compareTo(b.id);
      });
    final List<Map<String, dynamic>> items = <Map<String, dynamic>>[];
    for (final AgentRecord record in records) {
      // 预览改查会话库显示行（jsonl 已退役；旧"倒读文件尾 32KB"随迁移失效）。
      TextPreview? preview;
      try {
        final ConversationDb db = await ConversationDbRegistry.open(
          TreePaths(paths.root),
          record.id,
        );
        final Map<String, dynamic>? row = await db.lastTextDisplayRow();
        if (row != null) {
          preview = TextPreview(
            '${row['content'] ?? ''}',
            (row['timestamp'] as num?)?.toInt() ?? 0,
          );
        }
      } catch (_) {
        // 库损坏/打不开：列表页宁可少一行预览，也不能整页 500。
      }
      items.add(
        agentApiJson(
          record,
          lastMessage: preview?.content ?? '',
          lastMessageTime: preview?.timestamp,
          pendingMemberCount: pendingMemberCountOf(records, record),
        ),
      );
    }
    return _jsonReply(200, <String, dynamic>{'agents': items});
  }

  // 创建 agent（契约 §1.1 #2）：必填 name / model_id；团队字段不可在此指定。
  if (method == 'POST' && _matches(agentsPattern, path)) {
    final Map<String, dynamic> body = _bodyOf(envelope);
    final String name = (body['name'] as String? ?? '').trim();
    if (name.isEmpty) {
      return _jsonReply(400, <String, dynamic>{'detail': 'name 不能为空'});
    }
    final String modelId = (body['model_id'] as String? ?? '').trim();
    if (modelId.isEmpty) {
      return _jsonReply(400, <String, dynamic>{'detail': 'model_id 不能为空'});
    }
    final AgentRuntime runtime = _runtimeFor(paths, runtimeFor);
    final ModelResolution resolution = runtime.settings.resolveModel(modelId);
    if (resolution.ambiguous) {
      return _jsonReply(409, _ambiguousModel(resolution));
    }
    final CoreModelConfig? model = resolution.model;
    if (model == null) {
      return _jsonReply(400, <String, dynamic>{'detail': '模型不存在：$modelId'});
    }
    final String? kindError = DomainSettings.modelKindError(model);
    if (kindError != null) {
      return _jsonReply(400, <String, dynamic>{'detail': kindError});
    }
    final CoreAgent agent = runtime.store.createAgent(
      name: name,
      systemPrompt: body['system_prompt'] as String? ?? '',
      // 新绑定写模型池身份（`provider/model_id`），旧绑定的裸 id 仍可解析。
      modelId: _bindingIdOf(model),
      teamMemberCount: (body['team_member_count'] as num?)?.toInt() ?? 0,
      maxLevel: TeamLimits.level(body['max_level']),
      maxMembersPerLevel: TeamLimits.members(body['max_members_per_level']),
    );
    // 默认会话由 createAgent 落盘；先排水，保证紧接着的读接口看得见（写路由）。
    await runtime.store.flush();
    return _jsonReply(200, <String, dynamic>{
      'success': true,
      'agent': agent.toApiJson(),
    });
  }

  // 更新 agent（契约 §1.1 #4）：name / team_id / parent_agent_id / level /
  // review_status / role 是禁区；空 body 也会 bump updated_at 并重写 yaml。
  if (method == 'PATCH' && _matches(agentDetailPattern, path)) {
    final String agentId = _str(params['agentId']);
    final Map<String, dynamic> body = _bodyOf(envelope);
    final String modelId = (body['model_id'] as String? ?? '').trim();
    final AgentRuntime runtime = _runtimeFor(paths, runtimeFor);
    CoreModelConfig? boundModel;
    if (modelId.isNotEmpty) {
      final ModelResolution resolution = runtime.settings.resolveModel(modelId);
      if (resolution.ambiguous) {
        return _jsonReply(409, _ambiguousModel(resolution));
      }
      boundModel = resolution.model;
      if (boundModel == null) {
        return _jsonReply(400, <String, dynamic>{'detail': '模型不存在：$modelId'});
      }
      final String? kindError = DomainSettings.modelKindError(boundModel);
      if (kindError != null) {
        return _jsonReply(400, <String, dynamic>{'detail': kindError});
      }
    }
    final CoreAgent? agent = runtime.store.updateAgent(
      agentId,
      systemPrompt: body.containsKey('system_prompt')
          ? (body['system_prompt'] as String? ?? '')
          : null,
      modelId: boundModel == null ? null : _bindingIdOf(boundModel),
    );
    if (agent == null) {
      return _jsonReply(404, <String, dynamic>{'detail': 'agent 不存在'});
    }

    bool touched = false;
    bool workspaceDirChanged = false;
    if (body.containsKey('workspace_dir')) {
      final String dir = (body['workspace_dir'] as String? ?? '').trim();
      if (dir.isNotEmpty && !p.isAbsolute(dir)) {
        return _jsonReply(400, <String, dynamic>{
          'detail': 'workspace_dir 必须是绝对路径或空串（空 = 用默认工作空间）',
        });
      }
      agent.workspaceDir = dir;
      touched = true;
      workspaceDirChanged = true;
    }
    if (body.containsKey('ssh')) {
      final Object? raw = body['ssh'];
      if (raw == null) {
        agent.sshConfig = null;
        touched = true;
      } else if (raw is Map) {
        final Map<String, dynamic> sshBody = raw.map(
          (dynamic k, dynamic v) => MapEntry(k.toString(), v),
        );
        final SshConfig? parsed = SshConfig.parse(sshBody);
        if (parsed == null) {
          return _jsonReply(400, <String, dynamic>{'detail': 'ssh.host 不能为空'});
        }
        // 密码/口令按 PATCH 语义：键缺失 = 保留原值，显式空串 = 清空。
        final SshConfig? existing = agent.sshConfig;
        final String password = sshBody.containsKey('password')
            ? parsed.password
            : (existing?.password ?? '');
        final String passphrase = sshBody.containsKey('key_passphrase')
            ? parsed.keyPassphrase
            : (existing?.keyPassphrase ?? '');
        if (password.isEmpty && parsed.keyPath.isEmpty) {
          return _jsonReply(400, <String, dynamic>{
            'detail': 'SSH 需要 password 或 key_path 之一',
          });
        }
        agent.sshConfig = SshConfig(
          host: parsed.host,
          port: parsed.port,
          username: parsed.username,
          password: password,
          keyPath: parsed.keyPath,
          keyPassphrase: passphrase,
          root: parsed.root,
        );
        touched = true;
      } else {
        return _jsonReply(400, <String, dynamic>{'detail': 'ssh 必须是对象或 null'});
      }
    }
    if (body['clear_model_overrides'] == true) {
      agent.reasoningEffort = '';
      agent.maxSeqlenOverride = 0;
      agent.maxOutputTokens = 0;
      agent.compressThreshold = 0;
      agent.thinkingOverride = null;
      touched = true;
    } else {
      if (body.containsKey('reasoning_effort')) {
        agent.reasoningEffort = (body['reasoning_effort'] as String? ?? '')
            .trim();
        touched = true;
      }
      if (body.containsKey('max_seqlen')) {
        final Object? raw = body['max_seqlen'];
        if (raw == null) {
          agent.maxSeqlenOverride = 0;
        } else {
          final int? parsed = raw is num ? raw.toInt() : int.tryParse('$raw');
          if (parsed == null || parsed <= 0) {
            return _jsonReply(400, <String, dynamic>{
              'detail': 'max_seqlen 必须为正整数，或 null 清除该项覆盖',
            });
          }
          agent.maxSeqlenOverride = parsed;
        }
        touched = true;
      }
      if (body.containsKey('max_output_tokens')) {
        final Object? raw = body['max_output_tokens'];
        if (raw == null) {
          agent.maxOutputTokens = 0;
        } else {
          final int? parsed = raw is num ? raw.toInt() : int.tryParse('$raw');
          if (parsed == null || parsed <= 0) {
            return _jsonReply(400, <String, dynamic>{
              'detail': 'max_output_tokens 必须为正整数，或 null 清除该项覆盖',
            });
          }
          agent.maxOutputTokens = parsed;
        }
        touched = true;
      }
      if (body.containsKey('compress_threshold')) {
        final Object? raw = body['compress_threshold'];
        if (raw == null) {
          agent.compressThreshold = 0;
        } else {
          final double? parsed = raw is num
              ? raw.toDouble()
              : double.tryParse('$raw');
          if (parsed == null || parsed < 0.1 || parsed > 0.95) {
            return _jsonReply(400, <String, dynamic>{
              'detail': 'compress_threshold 必须在 0.1~0.95 之间，或 null 清除该项覆盖',
            });
          }
          agent.compressThreshold = parsed;
        }
        touched = true;
      }
      if (body.containsKey('thinking')) {
        final Object? raw = body['thinking'];
        if (raw == null) {
          agent.thinkingOverride = null;
        } else if (raw is bool) {
          agent.thinkingOverride = raw;
        } else {
          return _jsonReply(400, <String, dynamic>{
            'detail': 'thinking 必须是 true / false，或 null 清除该项覆盖',
          });
        }
        touched = true;
      }
    }
    // 工具白名单（P2 加法键）：null = 恢复全量默认；数组 = 显式清单（空数组 = 全关）。
    bool toolPolicyChanged = false;
    if (body.containsKey('tool_policy')) {
      final Object? raw = body['tool_policy'];
      if (raw == null) {
        agent.toolPolicy = null;
        toolPolicyChanged = true;
        touched = true;
      } else if (raw is List) {
        final List<String> names = <String>[];
        for (final Object? item in raw) {
          final String name = (item ?? '').toString().trim();
          if (name.isNotEmpty && !names.contains(name)) names.add(name);
        }
        // 未知工具名 fail-closed：多半是插件已卸载或拼错。静默吞掉会让用户
        // 以为"已开启"，实际永远不出现；已在该 agent 存量清单里的名字放行，
        // 避免"插件临时离线时连原样保存都做不到"。
        await runtime.refreshContributedTools(agentId: agentId);
        final Set<String> known = <String>{
          for (final ToolCatalogEntry entry
              in runtime.stationToolRunner.catalogFor(agentId: agentId))
            entry.name,
          ...?agent.toolPolicy,
        };
        final List<String> unknown = <String>[
          for (final String name in names)
            if (!known.contains(name)) name,
        ];
        if (unknown.isNotEmpty) {
          return _jsonReply(400, <String, dynamic>{
            'detail': '未知工具：${unknown.join(', ')}',
          });
        }
        agent.toolPolicy = names;
        toolPolicyChanged = true;
        touched = true;
      } else {
        return _jsonReply(400, <String, dynamic>{
          'detail': 'tool_policy 必须是工具名数组，或 null 恢复全量默认',
        });
      }
    }
    // 内置工具（用户 2026-12-13：归 agent 配置 → 工具配置，与 tool_policy 同处）。
    //
    // null = 清除（回退"未配置"，一个都不声明）；数组 = 显式清单（空数组 = 全关）。
    // 白名单校验 fail-closed：写错名字静默吞掉，用户会以为"已开启"实际永不出现。
    bool builtinToolsChanged = false;
    if (body.containsKey('builtin_tools')) {
      final Object? raw = body['builtin_tools'];
      if (raw == null) {
        agent.builtinTools = null;
        builtinToolsChanged = true;
        touched = true;
      } else if (raw is List) {
        final ({List<String> tools, String error}) normalized =
            normalizeBuiltinTools(<String>[
              for (final Object? item in raw)
                if (item != null && item.toString().trim().isNotEmpty)
                  item.toString().trim(),
            ]);
        if (normalized.error.isNotEmpty) {
          return _jsonReply(400, <String, dynamic>{
            'detail': normalized.error,
          });
        }
        agent.builtinTools = normalized.tools;
        builtinToolsChanged = true;
        touched = true;
      } else {
        return _jsonReply(400, <String, dynamic>{
          'detail': 'builtin_tools 必须是内置工具名数组，或 null 清除声明',
        });
      }
    }
    if (body.containsKey('builtin_tool_choice')) {
      final Object? raw = body['builtin_tool_choice'];
      final String choice = raw == null ? '' : raw.toString().trim();
      final String error = validateBuiltinToolChoice(
        choice,
        agent.builtinTools ?? const <String>[],
      );
      if (error.isNotEmpty) {
        return _jsonReply(400, <String, dynamic>{'detail': error});
      }
      agent.builtinToolChoice = choice;
      builtinToolsChanged = true;
      touched = true;
    }
    if (touched) {
      agent.updatedAt = DateTime.now().millisecondsSinceEpoch;
      runtime.store.putAgent(agent);
    }
    // 工具表是请求前缀的一部分：策略变了必须丢弃该 agent 的工具表快照，
    // 否则下一轮还会带着旧工具表（多付一次前缀缓存的钱、且白名单不生效）。
    if (toolPolicyChanged) runtime.llmEngine?.invalidateToolSnapshots(agentId);
    // 内置工具**不进工具表**（它们是服务端执行的，不是我们下发给模型的函数），
    // 所以不丢工具表快照；但它改的是请求体本身，下一轮自然生效（每轮现拼）。
    // 这里只登记一句日志，便于"勾了没生效"时对得上：值确实落到 agent 上了。
    if (builtinToolsChanged) {
      stderr.writeln(
        '[tree.agent] 内置工具已更新（$agentId）：'
        '${agent.builtinTools ?? const <String>[]}'
        '${agent.builtinToolChoice.isEmpty ? '' : '，tool_choice=${agent.builtinToolChoice}'}',
      );
    }
    // 目录改动 = 团队共享目录变了：与核心一样把生效目录镜像给成员。
    if (workspaceDirChanged) {
      await syncWorkspaceMirrors(
        runtime.store,
        defaultDirFor: (String id) =>
            TreePaths(paths.root).defaultWorkspaceDir(id),
      );
    }
    await runtime.store.flush();
    final SshConfig? ssh = agent.sshConfig;
    return _jsonReply(200, <String, dynamic>{
      'success': true,
      'agent': agent.toApiJson(),
      if (ssh != null) 'ssh': _sshApiView(ssh),
    });
  }

  // 删除 agent（契约 §1.1 #5）：两道闸门（有下级未级联 / 正在运行）都不改东西。
  if (method == 'DELETE' && _matches(agentDetailPattern, path)) {
    final String agentId = _str(params['agentId']);
    final AgentRuntime runtime = _runtimeFor(paths, runtimeFor);
    if (runtime.store.agent(agentId) == null) {
      return _jsonReply(404, <String, dynamic>{'detail': 'agent 不存在'});
    }
    // 与核心逐字比较（不 trim）：只有 '1' / 'true' 生效。
    final String cascadeRaw = _firstQueryValue(query, 'cascade');
    final bool cascade = cascadeRaw == '1' || cascadeRaw == 'true';
    final List<CoreAgent> descendants = runtime.teamService.descendants(
      agentId,
    );
    if (descendants.isNotEmpty && !cascade) {
      final String message =
          '该 agent 还有 ${descendants.length} 个下级成员，未指定 cascade';
      return _jsonReply(409, <String, dynamic>{
        'detail': message,
        'error': message,
        'cascade_required': <Map<String, dynamic>>[
          for (final CoreAgent member in descendants)
            <String, dynamic>{
              'member_id': member.id,
              'name': member.name,
              'level': member.level,
              'parent_agent_id': member.parentAgentId,
            },
        ],
        'hint':
            '直接删除会让这些下级变成孤儿（找不到上级，广播与级联停止都够不着）；'
            '确认后带 ?cascade=1 连同下级一并删除，或先用 team 工具逐个移除下级',
      });
    }
    final List<String> ids = <String>[
      agentId,
      if (cascade) ...descendants.map((CoreAgent member) => member.id),
    ];
    // 记下每条的团队归属：删完就取不到了，而计数回填要用。
    final Map<String, String> teamOf = <String, String>{};
    for (final String id in ids) {
      final CoreAgent? agent = runtime.store.agent(id);
      if (agent == null) continue;
      teamOf[id] = _teamOfFor(agent);
    }
    List<String> running() =>
        ids.where(runtime.conversation.isRunning).toList(growable: false);
    if (running().isNotEmpty) {
      return _jsonReply(409, _busyBody(running()));
    }
    // 停：作废排队任务（旧代次出队即丢）+ 收尾在途提问。
    for (final String id in ids) {
      _stopOne(runtime, id);
    }
    // 竞态兜底：恰好在闸门之后接单的排队任务会被这次代次推进作废，但"已过代次
    // 检查、即将登记 token"的窗口仍在；再确认一次（不等待）。
    final List<String> started = running();
    if (started.isNotEmpty) {
      return _jsonReply(409, _busyBody(started));
    }
    await runtime.store.flush();
    int questionsRemoved = 0;
    for (final String id in ids) {
      runtime.questions.cancelForAgent(id);
      questionsRemoved += runtime.questionStore.removeForAgent(id);
      await runtime.questionStore.flush();
    }
    // 叶→根删（父先于子的逆序），避免留下"父没了子还在"的中间态。
    final List<String> removed = <String>[];
    for (final String id in ids.reversed) {
      runtime.registry.forgetAgent(id);
      if (runtime.store.deleteAgent(id)) removed.add(id);
      await runtime.agentInstances.dispose(id);
    }
    await runtime.store.flush();
    // 回填存活 TOP 的成员数（与 team 工具"按实际成员数"同一口径）。
    final Set<String> touchedTopIds = <String>{
      for (final String teamId in teamOf.values)
        if (!ids.contains(teamId)) teamId,
    };
    for (final String topId in touchedTopIds) {
      runtime.teamService.syncMemberCount(topId);
    }
    await runtime.store.flush();
    return _jsonReply(200, <String, dynamic>{
      'success': true,
      'removed': removed,
      'cascade': cascade,
      if (questionsRemoved > 0) 'questions_removed': questionsRemoved,
    });
  }

  // 团队名册（成员视图 + 关系 + 覆盖项；未知 agent 不 404）。
  if (method == 'GET' && _matches(teammatesPattern, path)) {
    final String agentId = _str(params['agentId']);
    return _jsonReply(
      200,
      teammatesPayload(paths, readAgentRecords(paths), agentId),
    );
  }

  // 会话历史（分页 + 提问状态叠加；**只读显示行**，重负载走详情端点）。
  if (method == 'GET' && _matches(conversationsPattern, path)) {
    final String agentId = _str(params['agentId']);
    if (readAgentRecord(paths, agentId) == null) {
      return _jsonReply(404, <String, dynamic>{'detail': 'agent 不存在'});
    }
    final String rawSession = _queryString(query, 'session_id');
    // 视图口径（契约 #1 的 `view`）：`main` = 只回主 agent 自己的行（排掉临时
    // 员工行）。缺省 / `all` / 任何无法识别的值一律等于改造前的行为——不静默
    // 改变语义，响应里回显生效值（`conversationPage` 的 `view` 键）。
    final String view = _queryString(query, 'view').trim().toLowerCase();
    final ConversationDb db = await ConversationDbRegistry.open(
      TreePaths(paths.root),
      agentId,
    );
    return _jsonReply(
      200,
      await conversationPage(
        db,
        paths,
        agentId,
        sessionId: rawSession.isEmpty ? 'session_default' : rawSession,
        limit: int.tryParse(_queryString(query, 'limit')) ?? 0,
        before: _queryString(query, 'before').trim(),
        from: int.tryParse(_queryString(query, 'from')),
        at: _queryString(query, 'at').trim(),
        mainOnly: view == 'main',
      ),
    );
  }

  // 折叠组摘要单元（分页）：连续工具/思考合并成 run，折叠态只回摘要。
  if (method == 'GET' && _matches(conversationUnitsPattern, path)) {
    final String agentId = _str(params['agentId']);
    if (readAgentRecord(paths, agentId) == null) {
      return _jsonReply(404, <String, dynamic>{'detail': 'agent 不存在'});
    }
    final String rawSession = _queryString(query, 'session_id');
    final String view = _queryString(query, 'view').trim().toLowerCase();
    final ConversationDb db = await ConversationDbRegistry.open(
      TreePaths(paths.root),
      agentId,
    );
    return _jsonReply(
      200,
      await conversationUnits(
        db,
        paths,
        agentId,
        sessionId: rawSession.isEmpty ? 'session_default' : rawSession,
        limit: int.tryParse(_queryString(query, 'limit')) ?? 0,
        before: _queryString(query, 'before').trim(),
        from: int.tryParse(_queryString(query, 'from')),
        at: _queryString(query, 'at').trim(),
        mainOnly: view == 'main',
      ),
    );
  }

  // 展开组员显示行：按 run:<fromSeq>-<toSeq> 分页；参数/结果全文仍走详情端点。
  if (method == 'GET' && _matches(conversationRunPattern, path)) {
    final String agentId = _str(params['agentId']);
    if (readAgentRecord(paths, agentId) == null) {
      return _jsonReply(404, <String, dynamic>{'detail': 'agent 不存在'});
    }
    final String runId = _str(params['runId']);
    final ({int fromSeq, int toSeq})? range = parseRunRange(runId);
    if (range == null) {
      return _jsonReply(400, <String, dynamic>{
        'detail': 'runId 非法，应为 run:<fromSeq>-<toSeq>',
      });
    }
    final String rawSession = _queryString(query, 'session_id');
    final String view = _queryString(query, 'view').trim().toLowerCase();
    final ConversationDb db = await ConversationDbRegistry.open(
      TreePaths(paths.root),
      agentId,
    );
    return _jsonReply(
      200,
      await conversationRunMembers(
        db,
        paths,
        agentId,
        sessionId: rawSession.isEmpty ? 'session_default' : rawSession,
        fromSeq: range.fromSeq,
        toSeq: range.toSeq,
        mainOnly: view == 'main',
        offset: int.tryParse(_queryString(query, 'offset')) ?? 0,
        limit: int.tryParse(_queryString(query, 'limit')) ?? 0,
      ),
    );
  }

  // 单条消息详情（F1 新增，点击即查）：在途缓存优先，未命中查会话库详细行。
  if (method == 'GET' && _matches(messageDetailPattern, path)) {
    final String agentId = _str(params['agentId']);
    final String messageId = _str(params['messageId']);
    final String sessionId = _queryString(query, 'session_id');
    if (readAgentRecord(paths, agentId) == null) {
      return _jsonReply(404, <String, dynamic>{'detail': 'agent 不存在'});
    }
    Map<String, dynamic>? json;
    // ① 在途优先：正在流式/跑着的消息还没落库完整结果，只查库会看到空卡片。
    if (sessionId.isNotEmpty) {
      final AgentRuntime runtime = AgentRuntime.forDataDir(paths.root);
      await runtime.store.ensureMessagesLoaded(agentId, sessionId);
      for (final CoreMessage m in runtime.store.sessionMessages(
        agentId,
        sessionId,
      )) {
        if (m.id == messageId) {
          json = detailPayloadToJson(m.toJson());
          break;
        }
      }
    }
    // ② 未命中查库。
    if (json == null) {
      final ConversationDb db = await ConversationDbRegistry.open(
        TreePaths(paths.root),
        agentId,
      );
      final Map<String, dynamic>? row = await db.detailRow(messageId);
      if (row != null) {
        json = detailPayloadToJson(
          Map<String, dynamic>.from(row['payload'] as Map),
        );
      }
    }
    if (json == null) {
      return _jsonReply(404, <String, dynamic>{'detail': '消息不存在：$messageId'});
    }
    // 提问状态叠加（真源在 questions 存储；与列表页同一口径）。
    json = _withQuestionOverlay(FileQuestionStore(TreePaths(paths.root)), json);
    return _jsonReply(200, json);
  }

  // 会话列表（读接口，但会像核心一样兜底默认会话）。
  if (method == 'GET' && _matches(sessionsPattern, path)) {
    final String agentId = _str(params['agentId']);
    if (readAgentRecord(paths, agentId) == null) {
      return _jsonReply(404, <String, dynamic>{'detail': 'agent 不存在'});
    }
    final List<SessionRecord> sessions = readSessions(paths, agentId);
    if (!sessions.any((SessionRecord s) => s.sessionId == 'session_default')) {
      sessions.add(ensureDefaultSession(paths, agentId));
      sessions.sort(
        (SessionRecord a, SessionRecord b) =>
            b.updatedAt.compareTo(a.updatedAt),
      );
    }
    final ConversationDb db = await ConversationDbRegistry.open(
      TreePaths(paths.root),
      agentId,
    );
    final List<Map<String, dynamic>> items = <Map<String, dynamic>>[];
    for (final SessionRecord session in sessions) {
      items.add(
        sessionApiJson(
          session,
          messageCount: await messageCountOf(db, session.sessionId),
        ),
      );
    }
    return _jsonReply(200, <String, dynamic>{
      'agent_id': agentId,
      'sessions': items,
    });
  }

  // 会话详情（消息为规范化的 CoreMessage.toJson 形态；整份历史端点无 UI
  // 调用方，保留全量详细行拼接，列表页的瘦身不影响它）。
  if (method == 'GET' && _matches(sessionDetailPattern, path)) {
    final String agentId = _str(params['agentId']);
    final String sessionId = _str(params['sessionId']);
    final SessionRecord? session = findSession(paths, agentId, sessionId);
    if (session == null) {
      return _jsonReply(404, <String, dynamic>{'detail': '会话不存在'});
    }
    final ConversationDb db = await ConversationDbRegistry.open(
      TreePaths(paths.root),
      agentId,
    );
    final List<Map<String, dynamic>> messages = <Map<String, dynamic>>[
      for (final Map<String, dynamic> row in await db.detailRows(sessionId))
        detailPayloadToJson(Map<String, dynamic>.from(row['payload'] as Map)),
    ];
    return _jsonReply(200, <String, dynamic>{
      'session': sessionApiJson(
        session,
        messageCount: await messageCountOf(db, sessionId),
      ),
      'messages': messages,
    });
  }

  // 运行状态快照（`agent.state.list` 的 REST 读法）：**必须排在
  // `/api/agents/{agentId}` 之前**，否则 `state` 会被当成一个 agentId。
  //
  // 为什么需要它：`agent_status` 是瞬时帧，UI 热应用 / 断线 / 队列溢出丢一帧后
  // 「工作中」就没有任何恢复路径（只剩停止键不亮的表象）。快照是晚订阅者的
  // 权威读法，UI 据此在连接与重对齐时补齐。
  if (method == 'GET' && _matches(agentsStatePattern, path)) {
    final AgentRuntime runtime = _runtimeFor(paths, runtimeFor);
    return _jsonReply(
      200,
      runtime.agentStateSnapshot(
        agentId: _queryString(query, 'agent_id'),
        sessionId: _queryString(query, 'session_id'),
      ),
    );
  }

  // 单个 agent（含 SSH 非机密视图；不回密钥）。
  if (method == 'GET' && _matches(agentDetailPattern, path)) {
    final String agentId = _str(params['agentId']);
    final AgentRecord? record = readAgentRecord(paths, agentId);
    if (record == null) {
      return _jsonReply(404, <String, dynamic>{'detail': 'agent 不存在'});
    }
    return _jsonReply(200, <String, dynamic>{
      'agent': agentApiJson(
        record,
        lastMessage: '',
        lastMessageTime: null,
        pendingMemberCount: 0,
      ),
      if (record.sshView != null) 'ssh': record.sshView!,
    });
  }

  // 全局只读：模型池（不需要 agent）。
  if (method == 'GET' && _matches(modelsPattern, path)) {
    return _jsonReply(200, <String, dynamic>{'models': readModels(paths)});
  }

  // 工具白名单（P2）：已选 + 可选工具目录（内置 + spec/tool_runs + 插件申报 + MCP）。
  if (method == 'GET' && _matches(agentToolPolicyPattern, path)) {
    final String agentId = _str(params['agentId']);
    final AgentRuntime runtime = _runtimeFor(paths, runtimeFor);
    final CoreAgent? agent = runtime.store.agent(agentId);
    if (agent == null) {
      return _jsonReply(404, <String, dynamic>{'detail': 'agent 不存在'});
    }
    // 目录里的插件工具来自收集站：先刷新，保证"刚装的插件"这一轮就能勾选。
    await runtime.refreshContributedTools(agentId: agentId);
    return _jsonReply(200, <String, dynamic>{
      'agent_id': agentId,
      // null = 未配置（全量默认）；[] = 显式全关。UI 靠这个区分"全选"与"全不选"。
      'tool_policy': agent.toolPolicy,
      'tool_catalog': <Map<String, dynamic>>[
        for (final ToolCatalogEntry entry
            in runtime.stationToolRunner.catalogFor(agentId: agentId))
          entry.toApiJson(),
      ],
      'tool_groups': <Map<String, dynamic>>[
        for (final MapEntry<String, String> group in kToolGroupLabels.entries)
          <String, dynamic>{'key': group.key, 'label': group.value},
      ],
    });
  }

  if (method == 'GET' &&
      (_matches(todosPattern, path) ||
          _matches(subagentsPattern, path) ||
          _matches(agentModelsInfoPattern, path))) {
    final String agentId = _str(params['agentId']);
    final String sessionId = _sessionOf(query);
    final AgentConfigView? agent;
    try {
      agent = readAgentConfig(paths, agentId);
    } on ArgumentError {
      // 非法 id（含路径分隔符等）：按"agent 不存在"fail-closed，不回显路径规则。
      return _jsonReply(404, <String, dynamic>{'detail': 'agent 不存在'});
    }
    if (agent == null) {
      return _jsonReply(404, <String, dynamic>{'detail': 'agent 不存在'});
    }
    if (_matches(todosPattern, path)) {
      final List<TodoItem> todos = FileTodoStore(TreePaths(paths.root))
          .read(agentId, sessionId);
      return _jsonReply(200, <String, dynamic>{
        'todos': todos.map((TodoItem todo) => todo.toApiJson()).toList(),
        'session_id': sessionId,
      });
    }
    if (_matches(subagentsPattern, path)) {
      final List<Map<String, dynamic>> roster = readSubagentRoster(
        paths,
        agentId,
        sessionId,
      );
      return _jsonReply(200, <String, dynamic>{
        'agent_id': agentId,
        'session_id': sessionId,
        'total': roster.length,
        'subagents': roster,
      });
    }
    // models-info：agent 三键 + 模型池 + 真正设置过的覆盖项 + 工具白名单（P2）。
    // 工具目录与 `GET /tool-policy` 同源（运行时的 stationToolRunner），保证
    // 两处看到的"可选工具"永远一致。
    final AgentRuntime runtime = _runtimeFor(paths, runtimeFor);
    await runtime.refreshContributedTools(agentId: agentId);
    return _jsonReply(200, <String, dynamic>{
      'agent': <String, dynamic>{
        'id': agent.id,
        'model_id': agent.modelId,
        'system_prompt': agent.systemPrompt,
      },
      'models': readModels(paths),
      'overrides': memberOverridesOf(agent),
      'tool_policy': agent.toolPolicy,
      'tool_catalog': <Map<String, dynamic>>[
        for (final ToolCatalogEntry entry
            in runtime.stationToolRunner.catalogFor(agentId: agentId))
          entry.toApiJson(),
      ],
      'tool_groups': <Map<String, dynamic>>[
        for (final MapEntry<String, String> group in kToolGroupLabels.entries)
          <String, dynamic>{'key': group.key, 'label': group.value},
      ],
    });
  }

  // 临时员工 transcript（契约 §1.1 #9）：只读父会话里带 subagent_id 标记的那一段。
  // 先按请求的会话装载名册，再核对记录自己的 (ownerAgentId, sessionId)——
  // 跨会话不保留是硬不变量，对不上回可读 404。
  if (method == 'GET' && _matches(subagentTranscriptPattern, path)) {
    final String agentId = _str(params['agentId']);
    final String subagentId = _str(params['subagentId']);
    if (readAgentRecord(paths, agentId) == null) {
      return _jsonReply(404, <String, dynamic>{'detail': 'agent 不存在'});
    }
    final AgentRuntime runtime = _runtimeFor(paths, runtimeFor);
    final String sessionId = _sessionOf(query);
    runtime.registry.ensureSession(agentId, sessionId);
    final CoreSubagent? record = runtime.registry.handle(subagentId);
    if (record == null) {
      return _jsonReply(404, <String, dynamic>{
        'detail': '临时员工不存在：$subagentId',
      });
    }
    if (record.ownerAgentId != agentId || record.sessionId != sessionId) {
      return _jsonReply(404, <String, dynamic>{
        'detail':
            '临时员工「${record.name}」属于会话 ${record.sessionId}，'
            '不在这个会话（$sessionId）里——跨会话不保留是硬不变量。',
      });
    }
    // 临时员工过程分栏读**详细行**（含工具结果全文——这是它的完整工作记录，
    // 不是列表页）；seq 序即 append 序，不再按 timestamp 重排。
    final ConversationDb db = await ConversationDbRegistry.open(
      TreePaths(paths.root),
      record.ownerAgentId,
    );
    final List<Map<String, dynamic>> messages = <Map<String, dynamic>>[
      for (final Map<String, dynamic> row in await db.detailRows(sessionId))
        if ('${(row['payload'] as Map)['subagent_id'] ?? ''}' == subagentId &&
            '${(row['payload'] as Map)['kind']}' != 'subagent_report')
          _withQuestionOverlay(
            runtime.questionStore,
            detailPayloadToJson(
              Map<String, dynamic>.from(row['payload'] as Map),
            ),
          ),
    ];
    return _jsonReply(200, <String, dynamic>{
      'agent_id': agentId,
      'subagent_id': subagentId,
      'session_id': sessionId,
      'total': messages.length,
      'messages': messages,
    });
  }

  // ── 分级记忆（AGENT-MEM M2）：9 条 REST，handler 在独立模块 ────────────
  final Map<String, dynamic>? memoryReply = await handleMemoryRoute(
    method: method,
    path: path,
    dataDir: paths.root,
    params: params,
    query: query,
    body: _bodyOf(envelope),
  );
  if (memoryReply != null) return memoryReply;

  return _jsonReply(501, <String, dynamic>{
    'detail': 'tree.agent 尚未实现该路由：$method $path',
  });
}

/// 探测失败时保留上次成功信息，只追加错误与时间（并落缓存）。
ModelMeta _failedMeta(AgentDataPaths paths, String modelId, String error) {
  final ModelMeta previous =
      readModelMeta(paths, modelId) ?? ModelMeta(modelId: modelId);
  final ModelMeta failed = previous.withError(
    error,
    at: DateTime.now().toIso8601String(),
  );
  writeModelMeta(paths, failed);
  return failed;
}

/// 裸 `model_id` 命中多个 provider 时的可读回包（D7 绑定歧义）。
Map<String, dynamic> _ambiguousModel(ModelResolution resolution) =>
    <String, dynamic>{
      'detail': '模型绑定有歧义，请重新选择（候选：${resolution.candidates.join(' / ')}）',
      'candidates': resolution.candidates,
    };

/// 清理模型的元数据缓存：新键是 `provider/model_id`，旧缓存键是裸 `model_id`。
void _removeModelMetaFor(AgentDataPaths paths, CoreModelConfig model) {
  removeModelMeta(paths, _metaKeyOf(model));
  if (model.provider == kLegacyProviderId) {
    removeModelMeta(paths, model.modelId);
  }
}

/// 元数据缓存键：旧模型（`legacy` / 无 provider）沿用裸 `model_id`，保持旧缓存可用；
/// 真正的 provider 模型用 `provider/model_id`（同一端点模型挂两个 provider 时不串味）。
String _metaKeyOf(CoreModelConfig model) =>
    model.provider.isEmpty || model.provider == kLegacyProviderId
    ? model.modelId
    : model.key;

/// Agent / 产线绑定的模型身份：旧模型继续写裸 `model_id`（零迁移），
/// provider 模型写 `provider/model_id`。
String _bindingIdOf(CoreModelConfig model) => _metaKeyOf(model);

/// Agent 的绑定是否指向这个模型（新绑定写 `provider/model_id`，旧绑定写裸 id）。
bool _bindsModel(String bound, CoreModelConfig model) {
  if (bound == model.key || bound == _bindingIdOf(model)) return true;
  return model.provider == kLegacyProviderId && bound == model.modelId;
}

/// 路径模板匹配（`{name}` 段匹配任意非空段；其余段逐字相等）。
bool _matches(String pattern, String path) {
  final List<String> want = pattern.split('/');
  final List<String> got = path.split('/');
  if (want.length != got.length) return false;
  for (int i = 0; i < want.length; i++) {
    final String segment = want[i];
    if (segment.length >= 2 &&
        segment.startsWith('{') &&
        segment.endsWith('}')) {
      if (got[i].isEmpty) return false;
      continue;
    }
    if (segment != got[i]) return false;
  }
  return true;
}

Map<String, dynamic> _jsonReply(int status, Map<String, dynamic> body) =>
    <String, dynamic>{
      'status': status,
      'headers': <String, String>{
        'content-type': 'application/json; charset=utf-8',
      },
      'body': jsonEncode(body),
    };

/// 会话 id：缺省/空 ⇒ `session_default`（与核心 `TreeStore.defaultSessionId` 同值）。
String _sessionOf(Map<String, dynamic> query) {
  final String raw = _str(query['session_id']);
  return raw.isEmpty ? 'session_default' : raw;
}

/// 查询参数原样取第一个值（不 trim；重复键在信封里是数组）。
String _firstQueryValue(Map<String, dynamic> query, String key) {
  final Object? raw = query[key];
  if (raw is List) return raw.isEmpty ? '' : '${raw.first ?? ''}';
  return '${raw ?? ''}';
}

/// 枚举查询参数取**第一个值**（重复键在信封里是数组；核心取 queryParameters 的首值）。
String _queryString(Map<String, dynamic> query, String key) {
  final Object? raw = query[key];
  if (raw is List) return raw.isEmpty ? '' : _str(raw.first);
  return _str(raw);
}

String _str(Object? value) => (value ?? '').toString().trim();

Map<String, dynamic> _map(Object? value) => value is Map
    ? value.map((Object? key, Object? item) => MapEntry(key.toString(), item))
    : <String, dynamic>{};

/// 运行时解析：默认走进程内按数据根缓存；[runtimeFor] 只给测试注入替身。
AgentRuntime _runtimeFor(
  AgentDataPaths paths,
  AgentRuntime Function(String dataDir)? runtimeFor,
) => (runtimeFor ?? AgentRuntime.forDataDir)(paths.root);

/// agent 的团队归属：成员取 `team_id`，顶层 agent 就是它自己。
String _teamOfFor(CoreAgent agent) =>
    agent.teamId.isEmpty ? agent.id : agent.teamId;

/// 停**单个** agent（不展开团队树）：与核心 `_stopAgentTree(cascade: false)` 同口径。
void _stopOne(AgentRuntime runtime, String id) {
  final bool running = runtime.conversation.cancelAgent(id);
  if (running) return;
  // 没有在途任务也补一条 idle：否则前端/成员窗口的「工作中」标识会一直亮着。
  runtime.hub.broadcast(<String, dynamic>{
    'type': WsOutboundType.agentStatus,
    'data': <String, dynamic>{
      'agent_id': id,
      'status': 'idle',
      'own_running': false,
    },
  });
}

/// "正在运行，不能删"的 409 响应体（与核心 `_busyBody` 逐字一致）。
Map<String, dynamic> _busyBody(List<String> running) => <String, dynamic>{
  'detail': 'agent 正在运行，不能删除',
  'error': 'agent 正在运行，不能删除',
  'running': running,
  'hint':
      '请先停止该 agent（成员可在标题栏按「停止」）并等它变为空闲后再删除；'
      '正在执行的工具无法被抢占（本地执行活着就永不超时），所以这里不会替你等待。',
};

/// SSH 的前端形态：在 `redacted()` 基础上补 `key_path`（绝不含密码/口令）。
Map<String, dynamic> _sshApiView(SshConfig config) => <String, dynamic>{
  ...config.redacted(),
  if (config.keyPath.isNotEmpty) 'key_path': config.keyPath,
};

/// 提问卡片的历史形态：用提问记录（真源）覆盖只追加消息里的旧状态。
Map<String, dynamic> _withQuestionOverlay(
  QuestionStore questions,
  Map<String, dynamic> message,
) {
  final Map<String, dynamic> json = Map<String, dynamic>.of(message);
  if ('${json['kind']}' != 'ask_user_question') return json;
  final QuestionRecord? record = questions.byId('${json['id']}');
  if (record == null) return json;
  json['answered'] = !record.isPending;
  json['answer'] = record.answer;
  json['questions'] = <Map<String, dynamic>>[
    for (final AskedQuestion question in record.questions) question.toJson(),
  ];
  json['answers'] = record.answers;
  if (record.options.isNotEmpty) json['options'] = record.options;
  return json;
}
