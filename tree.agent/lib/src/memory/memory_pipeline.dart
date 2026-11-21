/// 记忆异步管道（AGENT-MEM M3）：L3 摘要 → L2 提取 → 去重/修正/合并 → L1 提升 → 衰减归档。
///
/// 设计要点：
/// - **纯编排**：LLM / embedding 通过 [MemoryLlm] / [MemoryEmbedder] 注入，时间通过
///   [clock] 注入 ⇒ 可用假实现单测（不依赖真实网络 / 睡眠）。
/// - **不阻塞对话**：生产侧在消息落库后异步调用 `tick`，失败只记 `pipeline.log`
///   （红线：不留静默失败）。
/// - **单飞**：同一 `agentId|sessionId` 同时只跑一个 tick。
/// - **降级**：无 embedding 模型 / embedding 失败 ⇒ 去重回退 lexical（Jaccard），
///   结果标 `degraded`，不静默丢失。
/// - **D8 去重**：tag 交集 ≥ 阈值 且 同 type 且 相似度 ≥ 阈值 ⇒ 同题；同题再判
///   内容相同（合并来源）或不同（修正：version+1，旧进 L4）。
/// - **D10 可复用**：L2 来源 ≥ `minSources` 且 `Σ来源score > minScoreSum` ⇒ 提升 L1。
/// - **衰减**：score < 归档阈值 ⇒ 进 L4（不硬删）；L0 frozen 永不归档。
library;

import 'dart:convert';
import 'dart:io';

import 'memory_config.dart';
import 'memory_db.dart';
import 'memory_pipeline_types.dart';
import 'memory_record.dart';
import 'memory_vectors.dart';
import 'l2_extractor.dart';
import 'l3_summarizer.dart';

/// 异步记忆管道（每 agent 一个实例，由 runtime 持有）。
class MemoryPipeline {
  MemoryPipeline({
    required this.db,
    required this.readMessages,
    required this.llm,
    required this.embedder,
    this.clock,
    this.log,
    this.configOverride,
  });

  final MemoryDb db;

  /// 取某会话水位之后的消息（生产侧读 ConversationDb；测试注入假列表）。
  final Future<List<PipelineMessage>> Function(
    String agentId,
    String sessionId,
    int watermark,
  ) readMessages;

  final MemoryLlm llm;
  final MemoryEmbedder embedder;
  final int Function()? clock;
  final void Function(String message)? log;

  /// 配置覆盖（测试注入）；null = 读 `db.readConfig()`。
  final MemoryConfig? configOverride;

  final Set<String> _running = <String>{};
  final Map<String, int> _watermarks = <String, int>{};

  bool isRunning(String agentId, String sessionId) =>
      _running.contains('$agentId|$sessionId');

  int watermarkOf(String agentId, String sessionId) =>
      _watermarks['$agentId|$sessionId'] ?? 0;

  int get _now =>
      clock != null ? clock!() : DateTime.now().millisecondsSinceEpoch;

  /// 跑一次管道；`agentId|sessionId` 已在跑则跳过（单飞）。
  Future<PipelineTickResult> tick({
    required String agentId,
    required String sessionId,
  }) async {
    final String key = '$agentId|$sessionId';
    if (_running.contains(key)) {
      return PipelineTickResult(errors: <String>['已在运行（单飞）：$key']);
    }
    _running.add(key);
    final List<String> errors = <String>[];
    try {
      final MemoryConfig config = configOverride ?? await db.readConfig();
      final int watermark = _watermarks[key] ?? 0;
      final List<PipelineMessage> messages =
          await readMessages(agentId, sessionId, watermark);

      // ── 1) L3 滚动摘要 ────────────────────────────────────────────
      final L3Summary? previous = await _readL3(agentId, sessionId);
      final L3Summary? next = await L3Summarizer(llm: llm).summarize(
        agentId: agentId,
        sessionId: sessionId,
        previous: previous,
        messages: messages,
      );
      bool l3Updated = false;
      bool degraded = false;
      if (next != null && next.outline.trim().isNotEmpty) {
        l3Updated = previous?.outline != next.outline;
        if (l3Updated) {
          // L3 overview 向量化（D6：向量随条目存）。无模型 / 失败 ⇒ 存 null 并标降级。
          L3Summary toWrite = next;
          try {
            final List<List<double>> vectors =
                await embedder(<String>[next.outline]);
            if (vectors.isNotEmpty && vectors.first.isNotEmpty) {
              toWrite = next.withEmbedding(vectors.first);
            }
          } catch (error) {
            degraded = true;
            log?.call('L3 向量化失败（$key）：$error（降级 lexical）');
          }
          await _writeL3(agentId, sessionId, toWrite);
        }
        _watermarks[key] = next.watermark;
      }
      final String outline = next?.outline.trim() ?? '';

      // ── 2) L2 提取（无摘要则跳过；衰减/归档仍要跑）────────────────
      final _Stats stats = _Stats();
      int extractedCount = 0;
      if (outline.isNotEmpty) {
        final ({List<ExtractedCandidate> items, String error}) extracted =
            await L2Extractor(llm: llm).extract(
          agentId: agentId,
          sessionId: sessionId,
          outline: outline,
        );
        if (extracted.error.isNotEmpty) {
          errors.add(extracted.error);
          log?.call('L2 提取失败（$key）：${extracted.error}');
        }
        extractedCount = extracted.items.length;

        // ── 3) 去重 / 修正 / 合并 ────────────────────────────────────
        for (final ExtractedCandidate candidate in extracted.items) {
          final List<MemoryRecord> existing = await db.readAll();
          await _applyCandidate(
            candidate: candidate,
            agentId: agentId,
            sessionId: sessionId,
            existing: existing,
            config: config,
            stats: stats,
          );
        }
      }

      // ── 4) L1 提升（D10）────────────────────────────────────────
      final List<MemoryRecord> afterExtract = await db.readAll();
      final int promoted = await _promoteReusable(afterExtract, config);

      // ── 5) 衰减归档 ──────────────────────────────────────────────
      final List<MemoryRecord> afterPromote = await db.readAll();
      final int archived = await _archiveFaded(afterPromote, config);

      final PipelineTickResult result = PipelineTickResult(
        digested: messages.length,
        l3Updated: l3Updated,
        extracted: extractedCount,
        created: stats.created,
        merged: stats.merged,
        corrected: stats.corrected,
        promotedToL1: promoted,
        archived: archived,
        degraded: degraded,
        errors: errors,
      );
      await _appendPipelineLog(agentId, key, result);
      return result;
    } catch (error, stack) {
      final String message = '管道异常（$key）：$error';
      log?.call('$message\n$stack');
      errors.add(message);
      return PipelineTickResult(errors: errors);
    } finally {
      _running.remove(key);
    }
  }

  // ── 候选落库（去重 / 修正 / 合并）──────────────────────────────────────

  Future<void> _applyCandidate({
    required ExtractedCandidate candidate,
    required String agentId,
    required String sessionId,
    required List<MemoryRecord> existing,
    required MemoryConfig config,
    required _Stats stats,
  }) async {
    final MemoryRecord? same = _findSimilar(candidate, existing, config);
    final int now = _now;
    final double sourceScore = candidate.importance;

    if (same == null) {
      final MemoryRecord record = MemoryRecord(
        id: _newId(),
        level: MemoryLevel.l2,
        type: _typeOf(candidate.type),
        tag: candidate.tag,
        version: 1,
        title: candidate.title,
        content: candidate.content,
        importance: candidate.importance,
        confidence: candidate.confidence,
        relevance: 0.5,
        source: <MemorySource>[
          MemorySource(sessionId: sessionId, score: sourceScore, at: now),
        ],
        createdAt: now,
        updatedAt: now,
        keywords: candidate.keywords,
        recallConditions: candidate.recallConditions,
      );
      await db.put(record);
      stats.created++;
      return;
    }

    final bool sameContent =
        _normalize(same.content) == _normalize(candidate.content);
    if (sameContent) {
      // 幂等重复：只补来源（同会话取最高分）。
      await db.put(_withExtraSource(same, sessionId, sourceScore, now));
      stats.merged++;
      return;
    }

    // 内容不同 ⇒ 修正（新版本 + 旧进 L4）。
    final MemoryRecord corrected = MemoryRecord(
      id: same.id,
      level: same.level,
      type: _typeOf(candidate.type),
      tag: candidate.tag,
      version: same.version, // put(asCorrection) +1
      title: candidate.title,
      content: candidate.content,
      importance: _max(same.importance, candidate.importance),
      confidence: candidate.confidence,
      relevance: same.relevance,
      source: _mergeSources(same.source, sessionId, sourceScore, now),
      createdAt: same.createdAt,
      updatedAt: now,
      lastDecayAt: now,
      keywords:
          candidate.keywords.isEmpty ? same.keywords : candidate.keywords,
      recallConditions: candidate.recallConditions.isEmpty
          ? same.recallConditions
          : candidate.recallConditions,
      embedding: same.embedding,
      status: MemoryStatus.active,
      needsReview: true, // 修正过的条目 UI 标"需复核"
    );
    await db.put(corrected, asCorrection: true);
    stats.corrected++;
  }

  MemoryRecord? _findSimilar(
    ExtractedCandidate candidate,
    List<MemoryRecord> existing,
    MemoryConfig config,
  ) {
    MemoryRecord? best;
    double bestScore = 0;
    for (final MemoryRecord r in existing) {
      if (r.status != MemoryStatus.active) continue;
      // D8 前置筛选：tag 交集 + 同 type。
      if (tagOverlap(r.tag, candidate.tag) < config.cluster.tagOverlapMin) {
        continue;
      }
      if (r.type != _typeOf(candidate.type)) continue;
      final ({double value, bool vector}) sim = _similarity(r, candidate);
      // 阈值分两档：有向量用 cosine 阈值（0.82），否则用 Jaccard 阈值（0.6）。
      // 早先统一用 0.82 当 Jaccard 阈值 —— 中文短句几乎到不了，去重形同虚设。
      final double threshold =
          sim.vector ? config.cluster.similarity : config.cluster.lexicalJaccard;
      if (sim.value >= threshold && sim.value > bestScore) {
        best = r;
        bestScore = sim.value;
      }
    }
    return best;
  }

  /// 相似度：`vector=true` 表示走余弦（调用方据此选阈值），否则 Jaccard。
  ///
  /// **只对已有条目有向量这一侧判**：候选在落库前没有 embedding（M3 不对候选发
  /// 向量调用，省一次网络往返），因此实际几乎总是 Jaccard —— 这是刻意的口径，
  /// 由 [MemoryConfig.cluster.lexicalJaccard]（0.6）判定，不是用 0.82。
  /// M4 起候选若带向量（例如经由 UI 手动建），会走 cosine 阈值。
  ({double value, bool vector}) _similarity(
    MemoryRecord existing,
    ExtractedCandidate candidate,
  ) {
    // 候选没有向量入参（ExtractedCandidate 无 embedding 字段），故永远 lexical。
    final double score = jaccard(existing.content, candidate.content);
    return (value: score, vector: false);
  }

  // ── L1 提升（D10）────────────────────────────────────────────────────

  Future<int> _promoteReusable(
    List<MemoryRecord> all,
    MemoryConfig config,
  ) async {
    int promoted = 0;
    for (final MemoryRecord r in all) {
      if (!r.promotableUnder(config)) continue;
      final MemoryRecord l1 = MemoryRecord(
        id: r.id,
        level: MemoryLevel.l1,
        type: r.type,
        tag: r.tag,
        version: r.version,
        title: r.title,
        content: r.content,
        importance: r.importance,
        confidence: r.confidence,
        relevance: r.relevance,
        source: r.source,
        createdAt: r.createdAt,
        updatedAt: _now,
        lastDecayAt: r.lastDecayAt,
        keywords: r.keywords,
        recallConditions: r.recallConditions,
        embedding: r.embedding,
        status: MemoryStatus.active,
        needsReview: r.needsReview,
      );
      // 提升不是"修正"：**不写 archive**（否则每次提升都在 L4 留一份旧 L2 垃圾）。
      // asCorrection=false 直接覆盖同 id 的 active 条目，version 不变。
      await db.put(l1);
      promoted++;
    }
    return promoted;
  }

  // ── 衰减归档 ────────────────────────────────────────────────────────

  Future<int> _archiveFaded(List<MemoryRecord> all, MemoryConfig config) async {
    int archived = 0;
    for (final MemoryRecord r in all) {
      if (r.status != MemoryStatus.active) continue;
      if (r.level == MemoryLevel.l0) continue; // L0 frozen，永不归档
      final double score = r.score(config, clock: clock);
      if (score < config.archiveThreshold) {
        final bool ok = await db.archive(
          r.id,
          reason: 'score=${score.toStringAsFixed(3)} < ${config.archiveThreshold}',
        );
        if (ok) archived++;
      }
    }
    return archived;
  }

  // ── L3 存取 ─────────────────────────────────────────────────────────

  /// overview.json 落 `data/<agent>/<session>/overview.json`（会话级，随会话走）。
  File _overviewFile(String agentId, String sessionId) => File(
        '$dataRoot/data/$agentId/$sessionId/overview.json',
      );

  Future<L3Summary?> _readL3(String agentId, String sessionId) async {
    try {
      final String text =
          await _overviewFile(agentId, sessionId).readAsString();
      return L3Summary.fromJson(jsonDecode(text));
    } catch (_) {
      return null;
    }
  }

  Future<void> _writeL3(
    String agentId,
    String sessionId,
    L3Summary summary,
  ) async {
    final File file = _overviewFile(agentId, sessionId);
    await file.parent.create(recursive: true);
    await file.writeAsString(jsonEncode(summary.toJson()), flush: true);
  }

  /// 数据根：`db.dir = <dataRoot>/memory/<agentId>` ⇒ 取上两级。
  String get dataRoot {
    final List<String> parts = db.dir.replaceAll('\\', '/').split('/');
    if (parts.length >= 2) {
      return parts.sublist(0, parts.length - 2).join('/');
    }
    return '.';
  }

  File get _pipelineLogFile => File('${db.dir}/pipeline.log');

  Future<void> _appendPipelineLog(
    String agentId,
    String key,
    PipelineTickResult r,
  ) async {
    try {
      await _pipelineLogFile.writeAsString(
        '${DateTime.fromMillisecondsSinceEpoch(_now).toIso8601String()} '
        '${jsonEncode(r.toJson())} $key\n',
        mode: FileMode.append,
        flush: true,
      );
    } catch (error) {
      log?.call('写 pipeline.log 失败（$agentId）：$error');
    }
  }

  // ── 工具 ────────────────────────────────────────────────────────────

  static String _normalize(String text) =>
      text.toLowerCase().replaceAll(RegExp(r'\s+'), '').trim();

  static double _max(double a, double b) => a > b ? a : b;

  static MemoryRecord _withExtraSource(
    MemoryRecord r,
    String sessionId,
    double score,
    int now,
  ) =>
      MemoryRecord(
        id: r.id,
        level: r.level,
        type: r.type,
        tag: r.tag,
        version: r.version,
        title: r.title,
        content: r.content,
        importance: r.importance,
        confidence: r.confidence,
        relevance: r.relevance,
        source: _mergeSources(r.source, sessionId, score, now),
        createdAt: r.createdAt,
        updatedAt: now,
        lastDecayAt: r.lastDecayAt,
        keywords: r.keywords,
        recallConditions: r.recallConditions,
        embedding: r.embedding,
        status: r.status,
        needsReview: r.needsReview,
      );

  static List<MemorySource> _mergeSources(
    List<MemorySource> existing,
    String sessionId,
    double score,
    int now,
  ) {
    final Map<String, MemorySource> bySession = <String, MemorySource>{
      for (final MemorySource s in existing) s.sessionId: s,
    };
    final MemorySource? prev = bySession[sessionId];
    bySession[sessionId] = MemorySource(
      sessionId: sessionId,
      score: prev == null ? score : _max(prev.score, score), // 同会话取最高分
      messageIds: prev?.messageIds ?? const <String>[],
      at: now,
    );
    return bySession.values.toList(growable: false);
  }

  static MemoryType _typeOf(String name) {
    for (final MemoryType t in MemoryType.values) {
      if (t.name == name) return t;
    }
    return MemoryType.fact;
  }

  static int _idSeq = 0;

  /// 新 id 用**注入时钟**（测试可控），不用 `DateTime.now()`。
  String _newId() {
    _idSeq = (_idSeq + 1) & 0xFFFFFF;
    return 'mem_${_now}_${_idSeq.toRadixString(16)}';
  }
}

/// 一次 tick 的计数累加器。
class _Stats {
  int created = 0;
  int merged = 0;
  int corrected = 0;
}
