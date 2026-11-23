/// 管道（M3）的注入契约与数据载体。
///
/// 为什么用函数类型而不是直接依赖 `LlmJsonCaller` / `EmbeddingClient`：
/// 管道的价值在**编排逻辑**（何时摘要、如何提取、去重修正、衰减归档），
/// 这些必须能用假 LLM / 假 embedding / 假时钟单测（CONTRIBUTING §2 禁止真实网络）。
/// 生产接线时由 AgentRuntime 传入真实实现（见 `memory_pipeline_wiring.dart`）。
library;

/// 一条会话消息的轻量视图（管道只看 role / kind / content）。
class PipelineMessage {
  const PipelineMessage({
    required this.id,
    required this.seq,
    required this.role,
    required this.kind,
    required this.content,
  });

  final String id;
  final int seq;
  final String role;
  final String kind;
  final String content;

  /// 是否值得进摘要（排工具结果、排空内容——它们对"讲过什么"没有信息量）。
  bool get digestible =>
      content.trim().isNotEmpty && kind != 'tool' && kind != 'thinking';
}

/// LLM 调用结果（与 `llm.call` 的成功/失败形状对齐）。
class LlmOutcome {
  const LlmOutcome.ok(this.text)
      : error = '',
        code = '';
  const LlmOutcome.fail(this.error, {this.code = 'llm_error'})
      : text = '';

  final String text;
  final String error;
  final String code;

  bool get ok => error.isEmpty;
}

/// 摘要 / 提取用的 LLM 调用（一次调用，不回落到对话）。
///
/// [json] = true 时要求 JSON 对象（`response_format=json_object`）；
/// false 时走纯文本（L3 滚动摘要，D5：避免 JSON 形式改写前缀，见 known-issues #27）。
typedef MemoryLlm = Future<LlmOutcome> Function({
  required String prompt,
  String? system,
  bool json,
  int? maxTokens,
});

/// 向量化：输入若干文本，返回等长向量列表与**当前模型 id**（D13 分槽用）。
/// 失败抛异常（由管道降级 lexical）。
typedef MemoryEmbedder = Future<EmbeddingBatch> Function(List<String> inputs);

/// 一次 embedding 调用的结果：模型 id + 等长向量。
class EmbeddingBatch {
  const EmbeddingBatch({required this.modelId, required this.vectors});

  final String modelId;
  final List<List<double>> vectors;
}

/// 管道一次 tick 的结果（供日志 / REST pipeline/status / 测试断言）。
class PipelineTickResult {
  PipelineTickResult({
    this.digested = 0,
    this.l3Updated = false,
    this.extracted = 0,
    this.created = 0,
    this.merged = 0,
    this.corrected = 0,
    this.archived = 0,
    this.promotedToL1 = 0,
    this.embedded = 0,
    this.degraded = false,
    this.errors = const <String>[],
  });

  final int digested;
  final bool l3Updated;
  final int extracted;
  final int created;
  final int merged;
  final int corrected;
  final int archived;
  final int promotedToL1;

  /// 本次补写了多少条当前模型的缺失向量（D13）。
  final int embedded;

  /// 本次是否走了 lexical 降级（无 embedding 模型 / 调用失败）。
  final bool degraded;
  final List<String> errors;

  Map<String, dynamic> toJson() => <String, dynamic>{
        'digested': digested,
        'l3_updated': l3Updated,
        'extracted': extracted,
        'created': created,
        'merged': merged,
        'corrected': corrected,
        'archived': archived,
        'promoted_to_l1': promotedToL1,
        'embedded': embedded,
        'degraded': degraded,
        if (errors.isNotEmpty) 'errors': errors,
      };
}

/// 从 L3 摘要里提取出的一条候选（一点一条）。
class ExtractedCandidate {
  const ExtractedCandidate({
    required this.title,
    required this.content,
    required this.tag,
    required this.type,
    required this.importance,
    required this.confidence,
    this.keywords = const <String>[],
    this.recallConditions = const <String>[],
  });

  final String title;
  final String content;
  final List<String> tag;
  final String type;
  final double importance;
  final double confidence;
  final List<String> keywords;
  final List<String> recallConditions;
}
