/// 记忆条目统一 schema（AGENT-MEM 方案 §2.2）+ 四维 score 惰性计算（§3）。
///
/// 不变量（M1 存储骨架的核心）：
/// - `tag` / `type` / `version` 三者必备；缺任一个的条目视为**损坏**，读写都拒绝，
///   不静默补齐——静默补默认值会让"数据坏了"永久藏在库里（红线：不留静默失败）。
/// - `version` 只由存储层自增，工具 / UI / 本模型都不许手填；"修正" = 新 version 的条目
///   替换旧条目 + 旧 version 进 L4 归档（见 memory_db.dart）。
/// - score 是**惰性**的：条目只存四维原始分量（importance/confidence/relevance 与
///   created_at/last_decay_at），时间衰减在读取时按当前时钟算，不写盘、不改字节
///   （D1：分数变化不触发快照重建）。
/// - `source` 是带 score 的多来源列表（D10）：同一会话多次命中取最高分，
///   可复用判定用 `Σ来源score`。
library;

import 'dart:math' as math;

import 'memory_config.dart';

/// 一条来源记录（D10）：某会话里这条记忆的分值与出处。
class MemorySource {
  const MemorySource({
    required this.sessionId,
    required this.score,
    this.messageIds = const <String>[],
    this.at = 0,
  });

  final String sessionId;
  final double score;
  final List<String> messageIds;
  final int at;

  Map<String, dynamic> toJson() => <String, dynamic>{
        'session_id': sessionId,
        'score': score,
        'message_ids': messageIds,
        'at': at,
      };

  static MemorySource fromJson(Map<dynamic, dynamic> map) => MemorySource(
        sessionId: '${map['session_id'] ?? ''}',
        score: (map['score'] is num) ? (map['score'] as num).toDouble() : 0.5,
        messageIds: <String>[
          for (final Object? item in map['message_ids'] as List<dynamic>? ?? const <dynamic>[])
            '$item',
        ],
        at: (map['at'] is num) ? (map['at'] as num).toInt() : 0,
      );
}

/// 记忆条目。
class MemoryRecord {
  MemoryRecord({
    required this.id,
    required this.level,
    required this.type,
    required this.tag,
    required this.version,
    required this.title,
    required this.content,
    required this.importance,
    required this.confidence,
    required this.source,
    required this.createdAt,
    required this.updatedAt,
    this.keywords = const <String>[],
    this.recallConditions = const <String>[],
    this.relevance = 0.5,
    this.lastDecayAt = 0,
    this.embedding,
    this.status = MemoryStatus.active,
    this.needsReview = false,
  });

  final String id;
  final MemoryLevel level;
  final MemoryType type;
  final List<String> tag;
  final int version;
  final String title;
  final String content;
  final double importance;
  final double confidence;
  final double relevance;
  final List<MemorySource> source;
  final int createdAt;
  final int updatedAt;
  final int lastDecayAt;
  final List<String> keywords;
  final List<String> recallConditions;
  final List<double>? embedding;
  final MemoryStatus status;
  final bool needsReview;

  /// 去重后的来源会话数（D10 第一条件）。
  int get sourceCount => source.map((MemorySource s) => s.sessionId).toSet().length;

  /// 各来源 score 累加（D10 第二条件）；同一会话若有重复条目，取最高分后累加。
  double get scoreSum {
    final Map<String, double> best = <String, double>{};
    for (final MemorySource s in source) {
      final double prev = best[s.sessionId] ?? 0;
      if (s.score > prev) best[s.sessionId] = s.score;
    }
    double sum = 0;
    for (final double value in best.values) {
      sum += value;
    }
    return sum;
  }

  /// **来源与分数是否达到 D10 的复用门槛**（与层级无关）。
  ///
  /// 层级语义由调用方决定：
  /// - L2 满足它 ⇒ 具备**提升为 L1** 的资格（见 [promotableUnder]）；
  /// - L1 满足它 ⇒ 是**可复用的长期记忆**（见 [reusableUnder]）。
  ///
  /// 早先把"层级 = L1"写进同一个判定，导致管道永远无法把 L2 提上来——两个语义
  /// （够不够格 / 现在是不是）必须分开。
  bool _meets(MemoryConfig config) =>
      sourceCount >= config.reuse.minSources &&
      scoreSum > config.reuse.minScoreSum;

  /// L2 是否够格提升为 L1（管道用）。
  bool promotableUnder(MemoryConfig config) =>
      level == MemoryLevel.l2 && status == MemoryStatus.active && _meets(config);

  /// 是否是可复用的 L1（注入 / 展示用）。
  bool reusableUnder(MemoryConfig config) =>
      level == MemoryLevel.l1 && status == MemoryStatus.active && _meets(config);

  /// 四维 score（惰性）：`w_i*importance + w_c*confidence + w_t*decay + w_r*relevance`。
  ///
  /// [nowMs] 可注入（测试用假时钟）；不传取当前时间。L0 半衰期为 0 = frozen，
  /// 衰减分量恒为 1.0。L3/L4 不进注入、score 无意义，但仍可算（衰减因子按 0 处理 = 1.0）。
  double score(MemoryConfig config, {DateTime? now, int Function()? clock}) {
    final int nowMs = clock != null
        ? clock()
        : (now ?? DateTime.now()).millisecondsSinceEpoch;
    final int halfLife = config.halfLifeOf(level);
    double decay = 1.0;
    if (halfLife > 0) {
      final int anchor = lastDecayAt > 0 ? lastDecayAt : createdAt;
      final double ageDays =
          (nowMs - anchor) / 86400000.0;
      if (ageDays > 0) {
        decay = _pow2(-ageDays / halfLife);
      }
    }
    return config.weights.importance * importance +
        config.weights.confidence * confidence +
        config.weights.time * decay +
        config.weights.relevance * relevance;
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
        'id': id,
        'level': levelName(level),
        'type': type.name,
        'tag': tag,
        'version': version,
        'title': title,
        'content': content,
        'importance': importance,
        'confidence': confidence,
        'relevance': relevance,
        'source': <Map<String, dynamic>>[
          for (final MemorySource s in source) s.toJson(),
        ],
        'created_at': createdAt,
        'updated_at': updatedAt,
        'last_decay_at': lastDecayAt,
        'keywords': keywords,
        'recall_conditions': recallConditions,
        if (embedding != null) 'embedding': embedding,
        'status': status.name,
        if (needsReview) 'needs_review': true,
      };

  /// 从 JSON 还原；tag/type/version 缺失或非法 ⇒ 返回 null（损坏条目，调用方记日志跳过）。
  static MemoryRecord? tryFromJson(Map<String, dynamic> json) {
    final Object? tagRaw = json['tag'];
    final Object? typeRaw = json['type'];
    final Object? versionRaw = json['version'];
    if (tagRaw is! List || tagRaw.isEmpty) return null;
    if (typeRaw is! String || _typeOrNull(typeRaw) == null) return null;
    if (versionRaw is! num || versionRaw < 1) return null;

    final Object? levelRaw = json['level'];
    final MemoryLevel level = levelRaw is String
        ? MemoryLevel.values.firstWhere(
            (MemoryLevel e) => e.name == levelRaw,
            orElse: () => MemoryLevel.l2,
          )
        : MemoryLevel.l2;
    final Object? statusRaw = json['status'];
    final MemoryStatus status = statusRaw is String && statusRaw == 'archived'
        ? MemoryStatus.archived
        : MemoryStatus.active;

    final List<MemorySource> source = <MemorySource>[
      for (final Object? item in json['source'] as List<dynamic>? ?? const <dynamic>[])
        if (item is Map) MemorySource.fromJson(item),
    ];
    if (source.isEmpty) return null;

    return MemoryRecord(
      id: '${json['id'] ?? ''}',
      level: level,
      type: _typeOrNull(typeRaw)!,
      tag: <String>[for (final Object? item in tagRaw) '$item'],
      version: versionRaw.toInt(),
      title: '${json['title'] ?? ''}',
      content: '${json['content'] ?? ''}',
      importance: _unit(json['importance'], 0.5),
      confidence: _unit(json['confidence'], 0.5),
      relevance: _unit(json['relevance'], 0.5),
      source: source,
      createdAt: _int(json['created_at']),
      updatedAt: _int(json['updated_at']),
      lastDecayAt: _int(json['last_decay_at']),
      keywords: <String>[
        for (final Object? item in json['keywords'] as List<dynamic>? ?? const <dynamic>[])
          '$item',
      ],
      recallConditions: <String>[
        for (final Object? item in json['recall_conditions'] as List<dynamic>? ?? const <dynamic>[])
          '$item',
      ],
      embedding: json['embedding'] is List
          ? <double>[
              for (final Object? item in json['embedding'] as List<dynamic>)
                (item is num) ? item.toDouble() : 0.0,
            ]
          : null,
      status: status,
      needsReview: json['needs_review'] == true,
    );
  }

  static double _unit(Object? raw, double fallback) =>
      (raw is num && raw >= 0 && raw <= 1) ? raw.toDouble() : fallback;

  static int _int(Object? raw) =>
      (raw is num) ? raw.toInt() : 0;

  static MemoryType? _typeOrNull(String s) {
    for (final MemoryType t in MemoryType.values) {
      if (t.name == s) return t;
    }
    return null;
  }
}

/// 条目状态：active / archived（L4 是归档层，但 active 条目被修正时也进 archived）。
enum MemoryStatus { active, archived }

/// `2^exponent`（指数衰减因子，exponent = -age_days / half_life ≤ 0）。
double _pow2(double exponent) => math.pow(2, exponent).toDouble();
