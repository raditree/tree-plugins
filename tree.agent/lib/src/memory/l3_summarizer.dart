/// L3 异步滚动摘要（AGENT-MEM D5）：**新写一条 `llm.call` 路径**，不复用
/// `CompactionService._summarize`（那条与压缩语义/`compactedSummary` 耦合）。
///
/// 口径：
/// - 输入 = 会话增量消息（水位之后）+ 旧 outline；输出 = 新 outline + topics。
/// - 走**纯文本**（[MemoryLlm] 的 `json:false`），避免 `response_format=json_object`
///   改写前缀；摘要不是结构化数据，纯文本足够。
/// - 无消息增量 ⇒ 不调用 LLM（返回 null，省一次调用）。
library;

import 'memory_pipeline_types.dart';

/// L3 摘要结果。
///
/// [embedding] = outline 的向量（D6：向量随条目存 semdb / overview.json）。
/// 无 embedding 模型时为空（检索降级 lexical，见管道的 degraded 标记）。
class L3Summary {
  const L3Summary({
    required this.outline,
    required this.topics,
    required this.watermark,
    this.embedding,
  });

  final String outline;
  final List<String> topics;
  final int watermark;
  final List<double>? embedding;

  Map<String, dynamic> toJson() => <String, dynamic>{
        'outline': outline,
        'topics': topics,
        'msg_watermark': watermark,
        if (embedding != null) 'embedding': embedding,
      };

  static L3Summary? fromJson(Object? value) {
    if (value is! Map) return null;
    final String outline = '${value['outline'] ?? ''}';
    if (outline.trim().isEmpty) return null;
    return L3Summary(
      outline: outline,
      topics: <String>[
        for (final Object? t in value['topics'] as List<dynamic>? ?? const <dynamic>[])
          '$t',
      ],
      watermark: (value['msg_watermark'] is num)
          ? (value['msg_watermark'] as num).toInt()
          : 0,
      embedding: value['embedding'] is List
          ? <double>[
              for (final Object? v in value['embedding'] as List)
                (v is num) ? v.toDouble() : 0.0,
            ]
          : null,
    );
  }

  L3Summary withEmbedding(List<double>? vector) => L3Summary(
        outline: outline,
        topics: topics,
        watermark: watermark,
        embedding: vector,
      );
}

/// 滚动摘要器。
class L3Summarizer {
  const L3Summarizer({required this.llm, this.maxDigestChars = 16000});

  final MemoryLlm llm;

  /// 一次喂给 LLM 的消息文本上限（超出按最旧丢，摘要本身已承载旧信息）。
  final int maxDigestChars;

  static const String systemPrompt =
      '你是会话记忆的滚动摘要器。把「已有摘要」与「新消息」合并成一份更新后的摘要：'
      '保留用户目标、决策、约束、偏好、未完成事项与关键事实；删掉寒暄与重复；'
      '用条目化短句，不编造消息里没有的内容。'
      '只输出摘要正文（不要 JSON、不要前后缀说明）。';

  /// 生成新摘要；无可用增量返回 null。
  Future<L3Summary?> summarize({
    required String agentId,
    required String sessionId,
    required L3Summary? previous,
    required List<PipelineMessage> messages,
  }) async {
    final List<PipelineMessage> fresh = messages
        .where((PipelineMessage m) => m.digestible)
        .toList()
      ..sort((PipelineMessage a, PipelineMessage b) => a.seq.compareTo(b.seq));
    // 没有新消息：有旧摘要就直接复用（不调 LLM），没有就无事可做。
    if (fresh.isEmpty) return previous;

    String digest = fresh
        .map((PipelineMessage m) => '[${m.role}] ${m.content}')
        .join('\n');
    if (digest.length > maxDigestChars) {
      digest = digest.substring(digest.length - maxDigestChars);
    }
    final StringBuffer buffer = StringBuffer()
      ..writeln('【已有摘要】')
      ..writeln((previous?.outline ?? '').trim().isEmpty ? '（无）' : previous!.outline)
      ..writeln()
      ..writeln('【新消息】')
      ..writeln(digest.isEmpty ? '（无）' : digest)
      ..writeln()
      ..writeln('请输出合并后的最新摘要正文。');

    final LlmOutcome outcome =
        await llm(prompt: buffer.toString(), system: systemPrompt, json: false);
    if (!outcome.ok) {
      return previous ?? const L3Summary(outline: '', topics: <String>[], watermark: 0);
    }
    final String outline = outcome.text.trim();
    if (outline.isEmpty) return previous;
    final int watermark = fresh.isEmpty
        ? (previous?.watermark ?? 0)
        : fresh.last.seq;
    return L3Summary(
      outline: outline,
      topics: _topicsOf(outline),
      watermark: watermark,
    );
  }

  /// 从摘要正文里抽 topics（无 LLM 的轻量启发：取条目化短句的前若干词）。
  ///
  /// 之所以不额外调 LLM 抽主题：topic 只用于检索/聚类提示，启发式足够，且省一次调用。
  static List<String> _topicsOf(String outline) {
    final List<String> topics = <String>[];
    for (final String raw in outline.split(RegExp(r'[\n。；;]'))) {
      final String line = raw
          .replaceFirst(RegExp(r'^\s*[-*•\d.、)\]]+\s*'), '')
          .trim();
      if (line.isEmpty) continue;
      final String topic = line.length <= 24
          ? line
          : '${line.substring(0, 24)}…';
      if (!topics.contains(topic)) topics.add(topic);
      if (topics.length >= 12) break;
    }
    return topics;
  }
}
