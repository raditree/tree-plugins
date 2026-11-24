/// 把 [MemoryPipeline] 接到真实 LLM / embedding / 会话库（AGENT-MEM M3 接线层）。
///
/// 为什么单独一层而不是直接在 `AgentRuntime` 里 new：管道引擎是**纯编排**
/// （注入 [MemoryLlm] / [MemoryEmbedder] / readMessages），接线是"脏活"
/// （解析模型、读 ConversationDb、降级判定）。分开后引擎可单测，接线只有一处。
///
/// 本文件**不触发**管道（何时跑由调用方决定：M4 在消息落库后 `unawaited(tick)`；
/// 现在也可由 REST 手动触发）。这样避免把"何时跑"和"怎么连"耦在一起。
library;

import '../llm/embedding_client.dart';
import '../llm/llm_json_caller.dart';
import '../settings/domain_settings.dart';
import '../store/conversation_db.dart';
import '../store/tree_paths.dart';
import 'memory_config.dart';
import 'memory_db.dart';
import 'memory_pipeline.dart';
import 'memory_pipeline_types.dart';

/// 解析当前应使用的 embedding 模型（D13）：显式配置优先，否则取模型池第一个
/// `kind=embedding`。REST / 工具 / 管道共用这一处，避免三处口径漂移。
CoreModelConfig? resolveEmbeddingModel(MemoryConfig cfg, DomainSettings domain) {
  final String explicit = cfg.embeddingModel.trim();
  if (explicit.isNotEmpty) {
    final CoreModelConfig? model = domain.model(explicit);
    if (model != null && model.kind == kModelKindEmbedding) return model;
    return null;
  }
  for (final CoreModelConfig model in domain.models()) {
    if (model.kind == kModelKindEmbedding) return model;
  }
  return null;
}

/// 构造管道的依赖（从 runtime 的公开成员取，不依赖私有字段）。
class MemoryPipelineDeps {
  const MemoryPipelineDeps({
    required this.llmCaller,
    required this.domain,
    required this.dataRoot,
  });

  final LlmJsonCaller llmCaller;
  final DomainSettings domain;
  final String dataRoot;

  /// 为某 agent 构造管道。`config` 为空时读该 agent 的 config.json；
  /// [agentModelId] = 该 agent 的主模型（提取模型缺省回退它）。
  Future<MemoryPipeline> build(
    String agentId, {
    MemoryConfig? config,
    String agentModelId = '',
    int Function()? clock,
    void Function(String message)? log,
  }) async {
    final MemoryDb db = await MemoryDbRegistry.openAt(dataRoot, agentId, log: log);
    final ConversationDb conversations =
        await ConversationDbRegistry.open(TreePaths(dataRoot), agentId, log: log);
    // 配置按调用时机读取（D13）：UI 切换模型后，下一次 tick / 检索立刻生效，
    // 不把 build 时的 config 固化进闭包。
    Future<MemoryConfig> readConfig() async => config ?? await db.readConfig();

    return MemoryPipeline(
      db: db,
      readMessages: (String a, String sessionId, int watermark) async {
        // 只取"用户 / agent 的正文消息"，工具结果与思考不进摘要。
        final List<Map<String, dynamic>> rows =
            await conversations.displayRows(sessionId: sessionId);
        return <PipelineMessage>[
          for (final Map<String, dynamic> row in rows)
            if (((row['seq'] as num?) ?? 0).toInt() > watermark &&
                '${row['kind'] ?? ''}' != 'tool' &&
                '${row['kind'] ?? ''}' != 'thinking' &&
                '${row['content'] ?? ''}'.trim().isNotEmpty)
              PipelineMessage(
                id: '${row['msg_id'] ?? ''}',
                seq: ((row['seq'] as num?) ?? 0).toInt(),
                role: '${row['role'] ?? 'agent'}',
                kind: '${row['kind'] ?? 'text'}',
                content: '${row['content'] ?? ''}',
              ),
        ];
      },
      llm: _llmOf(agentId, agentModelId, readConfig),
      embedder: _embedderOf(readConfig),
      embeddingModelIdOf: (MemoryConfig cfg) =>
          resolveEmbeddingModel(cfg, domain)?.modelId ?? '',
      clock: clock,
      log: log,
      configOverride: config,
    );
  }

  /// 真实 LLM：优先后台异步处理模型（`async_llm_model`），缺省用该 agent 主模型。
  ///
  /// 该模型是**所有后台异步任务共用**的（记忆提取/摘要、会话标题精修），
  /// 不影响前台对话模型。
  ///
  /// 失败（模型不存在 / 缺 base_url）⇒ 返回 [LlmOutcome.fail]（管道据此记 error）。
  MemoryLlm _llmOf(
    String agentId,
    String agentModelId,
    Future<MemoryConfig> Function() readConfig,
  ) {
    return ({
      required String prompt,
      String? system,
      bool json = false,
      int? maxTokens,
    }) async {
      final MemoryConfig cfg = await readConfig();
      final String modelId = cfg.asyncLlmModel.trim().isEmpty
          ? agentModelId.trim()
          : cfg.asyncLlmModel.trim();
      if (modelId.isEmpty) {
        return const LlmOutcome.fail('未配置后台异步处理模型', code: 'no_model');
      }
      final Map<String, dynamic> reply = await llmCaller.call(
        agentId: agentId,
        modelId: modelId,
        prompt: prompt,
        system: system,
        responseFormat: json ? null : 'text',
      );
      final String error = '${reply['error'] ?? ''}';
      if (error.isNotEmpty) {
        return LlmOutcome.fail(error, code: '${reply['code'] ?? 'llm_error'}');
      }
      return LlmOutcome.ok('${reply['text'] ?? ''}');
    };
  }

  /// 真实 embedding：按调用时的 config 解析模型（D13）；无模型 / 调用失败 ⇒ 抛异常
  /// （管道捕获后降级 lexical 并标 degraded）。
  MemoryEmbedder _embedderOf(Future<MemoryConfig> Function() readConfig) {
    return (List<String> inputs) async {
      final MemoryConfig cfg = await readConfig();
      final CoreModelConfig? model = resolveEmbeddingModel(cfg, domain);
      if (model == null) {
        throw EmbeddingFailure(
          '没有可用的 embedding 模型（记忆配置或模型池 kind=embedding）',
          code: 'no_embedding_model',
        );
      }
      final EmbeddingClient client = EmbeddingClient();
      try {
        final EmbeddingResult result =
            await client.embed(model: model, inputs: inputs);
        return EmbeddingBatch(
          modelId: model.modelId,
          vectors: result.vectors,
        );
      } finally {
        client.close();
      }
    };
  }
}
