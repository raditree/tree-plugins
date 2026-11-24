/// 记忆配置（AGENT-MEM D7~D11）：方案里**每一个**阈值 / 权重 / 预算 / TOP N
/// 都是这里的字段，没有硬编码常量——UI「agent 配置 → 记忆管理」页直接编辑它们，
/// 落 `<dataRoot>/memory/<agent_id>/config.json`。
///
/// 为什么集中在一份不可变对象 + JSON round-trip：
/// - 管道（M3）、快照注入（M4）、REST（M2）读的是同一份口径，分叉会导致"UI 显示 0.6、
///   实际用 0.5"这类没法排查的偏差；
/// - [fromJson] 对缺字段逐个补默认、对非法值逐个回退默认（不整份失败），
///   于是旧版本 config.json 加了新键也能平滑升级；[validate] 另给 UI 保存时的严格校验
///   （权重和 = 1.0 等），两者分工：读容忍、写严格。
library;

import 'dart:convert';

/// 记忆层级（L0~L4）。L3 是会话 overview，结构不同（见方案 §2.3），
/// 本枚举仍列出以便配置 / 工具统一引用。
enum MemoryLevel { l0, l1, l2, l3, l4 }

String levelName(MemoryLevel level) => level.name;

/// 记忆条目的结构化类型（强制字段，缺失 = 条目损坏）。
enum MemoryType { fact, preference, decision, procedure, entity, summary }

/// score 基础权重（D12）：只参与「静态分」的相对权重，时间衰减是全局乘数，
/// 不再作为第四维。三项无需和为 1，[MemoryRecord.score] 会按和归一。
class ScoreWeights {
  const ScoreWeights({
    this.importance = 0.35,
    this.confidence = 0.20,
    this.relevance = 0.20,
  });

  final double importance;
  final double confidence;
  final double relevance;

  double get sum => importance + confidence + relevance;

  Map<String, dynamic> toJson() => <String, dynamic>{
        'importance': importance,
        'confidence': confidence,
        'relevance': relevance,
      };

  static ScoreWeights fromJson(Object? value) {
    if (value is! Map) return const ScoreWeights();
    final Map<dynamic, dynamic> map = value;
    double pick(String key, double fallback) {
      final Object? raw = map[key];
      if (raw is num && raw >= 0 && raw <= 1) return raw.toDouble();
      return fallback;
    }

    return ScoreWeights(
      importance: pick('importance', 0.35),
      confidence: pick('confidence', 0.20),
      relevance: pick('relevance', 0.20),
    );
  }
}

/// 跨会话可复用判定（D10）：来源 ≥ [minSources] 会话，且各来源 score 累加
/// > [minScoreSum]（默认 2 / 1.0）。
class ReuseConfig {
  const ReuseConfig({
    this.minSources = 2,
    this.minScoreSum = 1.0,
  });

  final int minSources;
  final double minScoreSum;

  Map<String, dynamic> toJson() => <String, dynamic>{
        'min_sources': minSources,
        'min_score_sum': minScoreSum,
      };

  static ReuseConfig fromJson(Object? value) {
    if (value is! Map) return const ReuseConfig();
    final Map<dynamic, dynamic> map = value;
    final int minSources = (map['min_sources'] is num && (map['min_sources'] as num) >= 1)
        ? (map['min_sources'] as num).toInt()
        : 2;
    final double minScoreSum =
        (map['min_score_sum'] is num && (map['min_score_sum'] as num) >= 0)
            ? (map['min_score_sum'] as num).toDouble()
            : 1.0;
    return ReuseConfig(minSources: minSources, minScoreSum: minScoreSum);
  }
}

/// L1 聚类判据（D8）：tag 交集下限、向量余弦同题阈值、无向量 Jaccard 回退阈值。
class ClusterConfig {
  const ClusterConfig({
    this.tagOverlapMin = 1,
    this.similarity = 0.82,
    this.lexicalJaccard = 0.6,
  });

  final int tagOverlapMin;
  final double similarity;
  final double lexicalJaccard;

  Map<String, dynamic> toJson() => <String, dynamic>{
        'tag_overlap_min': tagOverlapMin,
        'similarity': similarity,
        'lexical_jaccard': lexicalJaccard,
      };

  static ClusterConfig fromJson(Object? value) {
    if (value is! Map) return const ClusterConfig();
    final Map<dynamic, dynamic> map = value;
    int asInt(Object? raw, int fallback) =>
        (raw is num && raw >= 0) ? raw.toInt() : fallback;
    double asDouble(Object? raw, double fallback) =>
        (raw is num && raw >= 0 && raw <= 1) ? raw.toDouble() : fallback;
    return ClusterConfig(
      tagOverlapMin: asInt(map['tag_overlap_min'], 1),
      similarity: asDouble(map['similarity'], 0.82),
      lexicalJaccard: asDouble(map['lexical_jaccard'], 0.6),
    );
  }
}

/// 某 agent 的完整记忆配置（D7~D11 全部字段）。
///
/// 默认值即方案拍板值；UI「恢复默认」= 写回一份 `MemoryConfig()` 的 JSON。
class MemoryConfig {
  const MemoryConfig({
    this.embeddingModel = '',
    this.asyncLlmModel = '',
    this.weights = const ScoreWeights(),
    this.l0Threshold = 0.6,
    this.archiveThreshold = 0.15,
    this.confidenceDefault = 0.5,
    this.halfLifeL0 = 0, // 0 = frozen（不衰减）
    this.halfLifeL1 = 180,
    this.halfLifeL2 = 30,
    this.topNL1 = 10,
    this.topNL2 = 10,
    this.l0BudgetTokens = 4000,
    this.reuse = const ReuseConfig(),
    this.cluster = const ClusterConfig(),
  });

  final String embeddingModel;
  /// 后台异步处理模型：记忆提取/摘要与会话标题精修共用。
  ///
  /// 空串 = 跟随该 agent 的主模型。键名 `async_llm_model`；旧版键
  /// `extract_llm_model` 在读取时兼容（见 [fromJson]）。
  final String asyncLlmModel;
  final ScoreWeights weights;
  final double l0Threshold;
  final double archiveThreshold;
  final double confidenceDefault;
  final int halfLifeL0;
  final int halfLifeL1;
  final int halfLifeL2;
  final int topNL1;
  final int topNL2;
  final int l0BudgetTokens;
  final ReuseConfig reuse;
  final ClusterConfig cluster;

  /// 半衰期查询（L3/L4 无衰减语义，返回 0）。
  int halfLifeOf(MemoryLevel level) => switch (level) {
        MemoryLevel.l0 => halfLifeL0,
        MemoryLevel.l1 => halfLifeL1,
        MemoryLevel.l2 => halfLifeL2,
        MemoryLevel.l3 || MemoryLevel.l4 => 0,
      };

  int topNOf(MemoryLevel level) => switch (level) {
        MemoryLevel.l1 => topNL1,
        MemoryLevel.l2 => topNL2,
        _ => 0,
      };

  Map<String, dynamic> toJson() => <String, dynamic>{
        'embedding_model': embeddingModel,
        'async_llm_model': asyncLlmModel,
        'weights': weights.toJson(),
        'l0_threshold': l0Threshold,
        'archive_threshold': archiveThreshold,
        'confidence_default': confidenceDefault,
        'half_life_days': <String, dynamic>{
          'L0': halfLifeL0,
          'L1': halfLifeL1,
          'L2': halfLifeL2,
        },
        'top_n': <String, dynamic>{'L1': topNL1, 'L2': topNL2},
        'l0_budget_tokens': l0BudgetTokens,
        'reuse': reuse.toJson(),
        'cluster': cluster.toJson(),
      };

  /// 读时容忍：缺字段补默认、非法值回退默认（不整份失败）。
  static MemoryConfig fromJson(Object? value) {
    if (value is! Map) return const MemoryConfig();
    final Map<dynamic, dynamic> map = value;
    final Object? halfLives = map['half_life_days'];
    final Object? topNs = map['top_n'];
    int halfLife(Object? raw, int fallback) =>
        (raw is num && raw >= 0) ? raw.toInt() : fallback;

    return MemoryConfig(
      embeddingModel: (map['embedding_model'] as String?) ?? '',
      // 旧键 `extract_llm_model` 仅用于读兼容：定位已从"记忆提取模型"改为
      // "后台异步处理模型"（记忆 + 标题精修共用），写盘只写新键。
      asyncLlmModel:
          ((map['async_llm_model'] ?? map['extract_llm_model']) as String?) ??
              '',
      weights: ScoreWeights.fromJson(map['weights']),
      l0Threshold: _unit(map['l0_threshold'], 0.6),
      archiveThreshold: _unit(map['archive_threshold'], 0.15),
      confidenceDefault: _unit(map['confidence_default'], 0.5),
      halfLifeL0: halfLives is Map ? halfLife(halfLives['L0'], 0) : 0,
      halfLifeL1: halfLives is Map ? halfLife(halfLives['L1'], 180) : 180,
      halfLifeL2: halfLives is Map ? halfLife(halfLives['L2'], 30) : 30,
      topNL1: topNs is Map ? halfLife(topNs['L1'], 10) : 10,
      topNL2: topNs is Map ? halfLife(topNs['L2'], 10) : 10,
      l0BudgetTokens: (map['l0_budget_tokens'] is num &&
              (map['l0_budget_tokens'] as num) > 0)
          ? (map['l0_budget_tokens'] as num).toInt()
          : 4000,
      reuse: ReuseConfig.fromJson(map['reuse']),
      cluster: ClusterConfig.fromJson(map['cluster']),
    );
  }

  static double _unit(Object? raw, double fallback) =>
      (raw is num && raw >= 0 && raw <= 1) ? raw.toDouble() : fallback;

  /// 解析 JSON 文本；损坏文件回默认（记忆是"有则更好"，不阻塞启动）。
  static MemoryConfig decode(String text) {
    try {
      return fromJson(jsonDecode(text));
    } catch (_) {
      return const MemoryConfig();
    }
  }

  /// **写时严格校验**：返回 null = 合法，否则是可读的中文错误（UI 400 用）。
  String? validate() {
    if (weights.sum <= 0) {
      return 'score 基础权重之和必须大于 0（当前 ${weights.sum.toStringAsFixed(3)}）';
    }
    if (weights.importance < 0 ||
        weights.confidence < 0 ||
        weights.relevance < 0) {
      return 'score 基础权重不能为负';
    }
    if (l0Threshold < 0 || l0Threshold > 1) return 'L0 注入阈值必须在 [0,1]';
    if (archiveThreshold < 0 || archiveThreshold > 1) {
      return '归档阈值必须在 [0,1]';
    }
    if (archiveThreshold >= l0Threshold) {
      return '归档阈值必须小于 L0 注入阈值（当前 $archiveThreshold >= $l0Threshold）';
    }
    if (confidenceDefault < 0 || confidenceDefault > 1) {
      return '置信度缺省值必须在 [0,1]';
    }
    if (halfLifeL1 <= 0 || halfLifeL2 <= 0) return 'L1/L2 半衰期必须 > 0 天';
    if (topNL1 <= 0 || topNL2 <= 0) return 'L1/L2 注入条数必须 > 0';
    if (l0BudgetTokens <= 0) return 'L0 注入预算必须 > 0 token';
    if (reuse.minSources < 2) return '可复用最少来源会话数必须 ≥ 2';
    if (reuse.minScoreSum <= 0) return '可复用 score 累加阈值必须 > 0';
    if (cluster.similarity < 0 || cluster.similarity > 1) {
      return '聚类相似度阈值必须在 [0,1]';
    }
    if (cluster.lexicalJaccard < 0 || cluster.lexicalJaccard > 1) {
      return 'lexical Jaccard 阈值必须在 [0,1]';
    }
    if (cluster.tagOverlapMin < 0) return 'tag 交集下限不能为负';
    return null;
  }
}
