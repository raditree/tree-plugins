/// 记忆条目统一 schema（AGENT-MEM 方案 §2.2）+ 静态分 × 全局衰减（§3 / D12）。
///
/// 不变量（M1 存储骨架的核心）：
/// - `tag` / `type` / `version` 三者必备；缺任一个的条目视为**损坏**，读写都拒绝，
///   不静默补齐——静默补默认值会让"数据坏了"永久藏在库里（红线：不留静默失败）。
/// - `version` 只由存储层自增，工具 / UI / 本模型都不许手填；"修正" = 新 version 的条目
///   替换旧条目 + 旧 version 进 L4 归档（见 memory_db.dart）。
/// - score 是**惰性**的：条目只存各维原始分量与 `created_at`/`last_decay_at`，时间衰减
///   在读取时按当前时钟算成**全局乘数**，不写盘、不改字节
///   （D1：分数变化不触发快照重建）。
/// - `source` 是带 score 的多来源列表（D10）：同一会话多次命中取最高分，
///   可复用判定用 `Σ来源score`。
/// - `embeddings` 按 embedding 模型分槽（D13）：切换模型不删旧槽，当前模型缺向量由
///   管道回填；旧版单值 `embedding` 读入 legacy 槽（key 为空串）。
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
    Map<String, List<double>> embeddings = const <String, List<double>>{},
    this.originalLevel,
    this.status = MemoryStatus.active,
    this.needsReview = false,
    this.origins = const <String>[],
  }) : embeddings = Map<String, List<double>>.unmodifiable(embeddings);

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

  /// `model_id → 向量`（D13）。切换 embedding 模型不删旧槽。
  final Map<String, List<double>> embeddings;

  /// 归档前的层级（D15）；仅归档条目有值，`restore` 缺省按它恢复。
  final MemoryLevel? originalLevel;
  final MemoryStatus status;
  final bool needsReview;

  /// 合并过的条目的**父级记忆 id** 列表（D20）；普通条目为空。只记一层，不递归。
  ///
  /// 只存 id：两种表述已写进 [content] 并带日期，旧 version 在 L4 归档里；这里只需
  /// 在回溯 / 审查时按 id 回指父级，不重复存正文（省 token）。
  final List<String> origins;

  /// 取某个模型的向量；没有则 null（由管道回填 / 检索回退 lexical）。
  List<double>? embeddingFor(String modelId) => embeddings[modelId];

  /// 复制一份并写入某个模型的向量（其余字段与旧槽保持不变）。
  MemoryRecord withEmbedding(String modelId, List<double> vector) => MemoryRecord(
        id: id,
        level: level,
        type: type,
        tag: tag,
        version: version,
        title: title,
        content: content,
        importance: importance,
        confidence: confidence,
        relevance: relevance,
        source: source,
        createdAt: createdAt,
        updatedAt: updatedAt,
        lastDecayAt: lastDecayAt,
        keywords: keywords,
        recallConditions: recallConditions,
        embeddings: <String, List<double>>{
          ...embeddings,
          modelId: vector,
        },
        originalLevel: originalLevel,
        status: status,
        needsReview: needsReview,
        origins: origins,
      );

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

  /// score（惰性，D12）：静态分按权重归一后，再乘**全局时间衰减**。
  ///
  /// `base = (w_i·importance + w_c·confidence + w_r·relevance) / (w_i+w_c+w_r)`，
  /// `score = base × 2^(-age/halfLife)`。衰减不再是可独立加权的第四维，
  /// 因此时间足够久时 score 会整体趋近 0，归档阈值才真正生效。
  /// L0 半衰期为 0 = frozen，乘数恒为 1.0。
  ///
  /// [nowMs] 可注入（测试用假时钟）；不传取当前时间。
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
    final double weightSum = config.weights.sum;
    final double base = weightSum > 0
        ? (config.weights.importance * importance +
                config.weights.confidence * confidence +
                config.weights.relevance * relevance) /
            weightSum
        : 0;
    return base * decay;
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
        if (embeddings.isNotEmpty) 'embeddings': embeddings,
        if (originalLevel != null) 'original_level': levelName(originalLevel!),
        'status': status.name,
        if (needsReview) 'needs_review': true,
        if (origins.isNotEmpty) 'origins': origins,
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

    final Map<String, List<double>> embeddings = <String, List<double>>{};
    final Object? embeddingsRaw = json['embeddings'];
    if (embeddingsRaw is Map) {
      for (final MapEntry<dynamic, dynamic> entry in embeddingsRaw.entries) {
        final List<double>? vector = _vector(entry.value);
        if (vector != null && vector.isNotEmpty) {
          embeddings['${entry.key}'] = vector;
        }
      }
    }
    // 旧版单值 embedding 没有模型 id：收进 legacy 槽（空 key），不丢历史向量。
    if (embeddings.isEmpty) {
      final List<double>? legacy = _vector(json['embedding']);
      if (legacy != null && legacy.isNotEmpty) embeddings[''] = legacy;
    }

    MemoryLevel? originalLevel;
    final Object? originalRaw = json['original_level'];
    if (originalRaw is String) {
      for (final MemoryLevel l in MemoryLevel.values) {
        if (l.name == originalRaw) {
          originalLevel = l;
          break;
        }
      }
    }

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
      embeddings: embeddings,
      originalLevel: originalLevel,
      status: status,
      needsReview: json['needs_review'] == true,
      origins: <String>[
        // 兼容早期把 origin 写成对象的形态：只取 id，其余字段丢弃。
        for (final Object? item
            in json['origins'] as List<dynamic>? ?? const <dynamic>[])
          if (item is Map)
            '${item['id'] ?? ''}'.trim()
          else
            '$item'.trim(),
      ]..removeWhere((String id) => id.isEmpty),
    );
  }

  static List<double>? _vector(Object? raw) {
    if (raw is! List) return null;
    return <double>[
      for (final Object? item in raw) (item is num) ? item.toDouble() : 0.0,
    ];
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

/// 记忆时间的统一展示口径（D16）：绝对日期，仅当更新日与创建日不同时带「更新」。
///
/// 注入段 / `recall` / `merge_show` 三处共用，避免各自格式化漂移；
/// UI 是独立包，按同一格式自行渲染（`agent_memory_panel.dart`）。
String memoryTimeLabel(MemoryRecord record) {
  final String created = memoryDateOf(record.createdAt);
  final String updated = memoryDateOf(record.updatedAt);
  if (created.isEmpty) return updated.isEmpty ? '' : '$updated 更新';
  if (updated.isEmpty || updated == created) return created;
  return '$created 记录，$updated 更新';
}

/// 毫秒时间戳 → `YYYY-MM-DD`（本地时区）；0 / 负数 ⇒ 空串（未知时间不编造）。
String memoryDateOf(int millis) {
  if (millis <= 0) return '';
  final DateTime t = DateTime.fromMillisecondsSinceEpoch(millis);
  final String month = t.month.toString().padLeft(2, '0');
  final String day = t.day.toString().padLeft(2, '0');
  return '${t.year.toString().padLeft(4, '0')}-$month-$day';
}


/// `2^exponent`（指数衰减因子，exponent = -age_days / half_life ≤ 0）。
double _pow2(double exponent) => math.pow(2, exponent).toDouble();
