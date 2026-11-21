/// L2 会话记忆提取（AGENT-MEM）：从 L3 摘要里抽出**一点一条**的结构化候选。
///
/// 口径：
/// - 走 JSON（[MemoryLlm] 的 `json:true`）——要结构化字段，且这里不追求前缀缓存命中。
/// - 输出候选进管道后做去重 / 修正 / 合并（见 memory_pipeline）。
/// - 解析**容错**：模型可能返回裸 JSON / 包 ```json 代码块 / 多余前后缀；
///   解析失败如实记 error，不静默丢弃（红线）。字段非法（type 不认识）回退默认并保留候选。
library;

import 'dart:convert';

import 'memory_pipeline_types.dart';

/// L2 提取器。
class L2Extractor {
  const L2Extractor({required this.llm, this.maxCandidates = 12});

  final MemoryLlm llm;
  final int maxCandidates;

  static const String systemPrompt =
      '你是会话记忆提取器。从摘要里抽出**值得长期记住**的原子事实，每条只讲一件事。'
      '只提取：用户偏好、明确决策、项目约束、可复用的流程/结论、稳定实体。'
      '不要提取：寒暄、一次性闲聊、临时代码细节、摘要本身的结构说明。'
      '输出 JSON 对象：{"items":[{"title","content","tag":["..."],"type","importance","confidence"}]}。'
      'type 取值只能是 fact/preference/decision/procedure/entity/summary；'
      'importance 与 confidence 是 0~1 的数（重要性 / 你对该条正确性的把握）。';

  Future<({List<ExtractedCandidate> items, String error})> extract({
    required String agentId,
    required String sessionId,
    required String outline,
  }) async {
    if (outline.trim().isEmpty) {
      return (items: const <ExtractedCandidate>[], error: '');
    }
    final LlmOutcome outcome = await llm(
      prompt: '会话摘要：\n${outline.trim()}\n\n请按契约输出 JSON。',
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
    const Set<String> allowed = <String>{
      'fact',
      'preference',
      'decision',
      'procedure',
      'entity',
      'summary',
    };
    final String t = raw.trim().toLowerCase();
    return allowed.contains(t) ? t : 'fact';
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
