/// L2 会话记忆提取（AGENT-MEM）：从**本轮新消息**里抽出**一点一条**的结构化候选。
///
/// 口径（D19 修订）：
/// - **只吃增量**：输入是本 tick 水位之后的新消息，不再整份 outline 重抽——旧实现
///   每轮重抽整份摘要，同一件事被反复提取，是重复条目暴涨的主因。
/// - **带已有标题**：提示词附「已有记忆标题」清单，让模型别重复输出等价事实；
///   同题但有更新 / 矛盾仍要输出，由管道保留两种表述（D20）。
/// - **固定 tag 词表**：tag 是聚类信号，让模型从词表里选可避免"同题不同 tag"漂移。
/// - 走 JSON（[MemoryLlm] 的 `json:true`）——要结构化字段，且这里不追求前缀缓存命中。
/// - 解析**容错**：模型可能返回裸 JSON / 包 ```json 代码块 / 多余前后缀；
///   解析失败如实记 error，不静默丢弃（红线）。字段非法（type 不认识）回退默认并保留候选。
library;

import 'dart:convert';

import 'memory_pipeline_types.dart';

/// L2 提取器。
class L2Extractor {
  const L2Extractor({
    required this.llm,
    this.maxCandidates = 12,
    this.maxInputChars = 12000,
  });

  final MemoryLlm llm;
  final int maxCandidates;

  /// 一次喂给 LLM 的新消息文本上限（超出按最旧丢，摘要仍承载旧信息）。
  final int maxInputChars;

  /// 固定 tag 词表（D19）：提示词要求优先从这里选，避免每轮自造新 tag。
  static const List<String> tagVocabulary = <String>[
    'preference',
    'decision',
    'constraint',
    'convention',
    'workflow',
    'environment',
    'tooling',
    'project',
    'entity',
    'person',
    'todo',
    'bug',
    'extracted',
  ];

  /// 允许的 type（D19：移除 `summary`——摘要本身不是一条可复用记忆）。
  static const List<String> allowedTypes = <String>[
    'fact',
    'preference',
    'decision',
    'procedure',
    'entity',
  ];

  static const String systemPrompt =
      '你是会话记忆提取器。从「本轮新消息」里抽出**值得长期记住**的原子事实，每条只讲一件事。'
      '只提取：用户偏好、明确决策、项目约束、可复用的流程/结论、稳定实体。'
      '不要提取：寒暄、一次性闲聊、临时代码细节、摘要本身的结构说明；'
      '「已有记忆标题」里已经等价的事实也不要重复输出。'
      '若新消息与已有记忆是同一件事但有更新或矛盾，仍然输出这一条（由下游保留两种表述并标注时间）。'
      '输出 JSON 对象：{"items":[{"title","content","tag":["..."],"type","importance","confidence"}]}。'
      'type 取值只能是 fact/preference/decision/procedure/entity；'
      'tag 优先从给定词表里选；'
      'importance 与 confidence 是 0~1 的数（重要性 / 你对该条正确性的把握）。';

  /// 从本轮新消息提取候选。无可用新消息 ⇒ 不调 LLM，返回空。
  Future<({List<ExtractedCandidate> items, String error})> extract({
    required String agentId,
    required String sessionId,
    required List<PipelineMessage> messages,
    List<String> existingTitles = const <String>[],
  }) async {
    final List<PipelineMessage> fresh = messages
        .where((PipelineMessage m) => m.digestible)
        .toList()
      ..sort((PipelineMessage a, PipelineMessage b) => a.seq.compareTo(b.seq));
    if (fresh.isEmpty) {
      return (items: const <ExtractedCandidate>[], error: '');
    }
    String digest = fresh
        .map((PipelineMessage m) => '[${m.role}] ${m.content}')
        .join('\n');
    if (digest.length > maxInputChars) {
      digest = digest.substring(digest.length - maxInputChars);
    }

    final StringBuffer buffer = StringBuffer()
      ..writeln('【本轮新消息】')
      ..writeln(digest)
      ..writeln()
      ..writeln('【已有记忆标题】（已记过，不要重复；同题但有更新/矛盾仍要输出）');
    if (existingTitles.isEmpty) {
      buffer.writeln('（无）');
    } else {
      for (final String title in existingTitles) {
        buffer.writeln('- $title');
      }
    }
    buffer
      ..writeln()
      ..writeln('【tag 词表】${tagVocabulary.join(' / ')}')
      ..writeln()
      ..writeln('请按契约输出 JSON。');

    final LlmOutcome outcome = await llm(
      prompt: buffer.toString(),
      system: systemPrompt,
      json: true,
    );
    if (!outcome.ok) {
      return (items: const <ExtractedCandidate>[], error: outcome.error);
    }
    return parse(outcome.text);
  }

  /// 解析模型回包为候选；容错代码块 / 前后缀。返回 (候选, 错误)。
  ({List<ExtractedCandidate> items, String error}) parse(String raw) {
    final String text = _stripFence(raw).trim();
    if (text.isEmpty) {
      return (items: const <ExtractedCandidate>[], error: '提取回包为空');
    }
    Object? decoded;
    try {
      decoded = jsonDecode(text);
    } catch (error) {
      return (items: const <ExtractedCandidate>[], error: '提取回包不是合法 JSON：$error');
    }
    if (decoded is! Map) {
      return (items: const <ExtractedCandidate>[], error: '提取回包不是 JSON 对象');
    }
    final Object? rawItems = decoded['items'];
    if (rawItems is! List) {
      return (items: const <ExtractedCandidate>[], error: '提取回包缺少 items 数组');
    }
    final List<ExtractedCandidate> items = <ExtractedCandidate>[];
    for (final Object? item in rawItems) {
      if (item is! Map) continue;
      final String title = '${item['title'] ?? ''}'.trim();
      final String content = '${item['content'] ?? ''}'.trim();
      if (title.isEmpty && content.isEmpty) continue;
      items.add(
        ExtractedCandidate(
          title: title.isEmpty ? _firstSentence(content) : title,
          content: content.isEmpty ? title : content,
          tag: _stringList(item['tag'], fallback: const <String>['extracted']),
          type: _typeOf('${item['type'] ?? ''}'),
          importance: _unit(item['importance'], 0.5),
          confidence: _unit(item['confidence'], 0.5),
          keywords: _stringList(item['keywords']),
          recallConditions: _stringList(item['recall_conditions']),
        ),
      );
      if (items.length >= maxCandidates) break;
    }
    return (items: items, error: '');
  }

  static String _stripFence(String raw) {
    final RegExpMatch? fence =
        RegExp(r'```(?:json)?\s*([\s\S]*?)```').firstMatch(raw);
    if (fence != null) return fence.group(1) ?? raw;
    // 无栅栏但前后有说明文字：截第一个 { 到最后一个 }。
    final int start = raw.indexOf('{');
    final int end = raw.lastIndexOf('}');
    if (start >= 0 && end > start) return raw.substring(start, end + 1);
    return raw;
  }

  static String _firstSentence(String text) {
    final String t = text.trim();
    if (t.isEmpty) return '';
    final int idx = t.indexOf(RegExp(r'[。.!?\n]'));
    final String head = idx > 0 ? t.substring(0, idx) : t;
    return head.length <= 40 ? head : '${head.substring(0, 40)}…';
  }

  static List<String> _stringList(Object? raw, {List<String> fallback = const <String>[]}) {
    if (raw is! List) return fallback;
    final List<String> out = <String>[
      for (final Object? v in raw)
        if ('$v'.trim().isNotEmpty) '$v'.trim(),
    ];
    return out.isEmpty ? fallback : out;
  }

  static String _typeOf(String raw) {
    final String t = raw.trim().toLowerCase();
    return allowedTypes.contains(t) ? t : 'fact';
  }

  static double _unit(Object? raw, double fallback) {
    if (raw is num && raw >= 0 && raw <= 1) return raw.toDouble();
    if (raw is String) {
      final double? parsed = double.tryParse(raw);
      if (parsed != null && parsed >= 0 && parsed <= 1) return parsed;
    }
    return fallback;
  }
}
