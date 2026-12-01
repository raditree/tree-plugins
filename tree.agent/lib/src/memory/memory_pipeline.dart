/// 记忆异步管道（AGENT-MEM M3 / D13 / D19 / D20）：L3 摘要 → L2 提取 → 去重/合并
/// → 当前模型向量回填 → L1 提升 → 衰减归档。
///
/// 设计要点：
/// - **纯编排**：LLM / embedding 通过 [MemoryLlm] / [MemoryEmbedder] 注入，时间通过
///   [clock] 注入 ⇒ 可用假实现单测（不依赖真实网络 / 睡眠）。
/// - **不阻塞对话**：生产侧在消息落库后异步调用 `tick`，失败只记 `pipeline.log`
///   （红线：不留静默失败）。
/// - **单飞**：同一 `agentId|sessionId` 同时只跑一个 tick。
/// - **水位落盘**（D19）：水位先读内存，其次读 `overview.json` 的 `msg_watermark`，
///   重启后不会从 0 重扫整段会话。
/// - **增量提取**（D19）：L2 只吃本轮新消息，并把已有记忆标题给模型做避重。
/// - **降级**：无 embedding 模型 / embedding 失败 ⇒ 去重回退 lexical
///   （`max(Jaccard, 2-gram Dice)`），结果标 `degraded`，不静默丢失。
/// - **D20 去重**：向量回填**先于**去重；tag / type 只作并列加权（漂移不该阻止合并）；
///   归一化完全相同必合并；同题但内容不同 ⇒ 保留两种表述（新在前、旧的带日期在后），
///   旧 version 进 L4，`needsReview=true`，`origins` 记父级 id。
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
    this.embeddingModelIdOf,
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

  /// 当前 embedding 模型 id（D13）。按 tick 读到的 config 解析，不在构造时缓存，
  /// 这样 UI 切换模型后下一次 tick 就能为新模型补向量。
  final String Function(MemoryConfig config)? embeddingModelIdOf;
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
      final String currentModelId =
          embeddingModelIdOf?.call(config).trim() ?? '';

      // ── 0) 先读 previous L3（D19）：水位优先取内存，其次取 overview.json。
      // 旧实现只用内存水位，重启后恒为 0 ⇒ 每次重启都把整段会话重扫重抽一遍，
      // 是重复条目暴涨的主因之一。
      final L3Summary? previous = await _readL3(agentId, sessionId);
      final int watermark = _watermarks[key] ?? previous?.watermark ?? 0;
      final List<PipelineMessage> messages =
          await readMessages(agentId, sessionId, watermark);

      // ── 0.5) 当前模型缺失向量回填（D20：先于去重）────────────────
      // 不先回填，同一条记忆在"有向量 / 没向量"两轮里会走不同判据（cosine vs 词法），
      // 阈值一换就可能判不同题，重复就此产生。
      final ({int embedded, bool degraded}) backfill =
          await _backfillEmbeddings(await db.readAll(), currentModelId);
      bool degraded = backfill.degraded;

      // ── 1) L3 滚动摘要 ────────────────────────────────────────────
      final L3Summary? next = await L3Summarizer(llm: llm).summarize(
        agentId: agentId,
        sessionId: sessionId,
        previous: previous,
        messages: messages,
      );
      bool l3Updated = false;
      if (next != null && next.outline.trim().isNotEmpty) {
        l3Updated = previous?.outline != next.outline;
        if (l3Updated) {
          // L3 overview 向量化（D6：向量随条目存）。无模型 / 失败 ⇒ 存 null 并标降级。
          L3Summary toWrite = next;
          try {
            final EmbeddingBatch batch =
                await embedder(<String>[next.outline]);
            if (batch.vectors.isNotEmpty && batch.vectors.first.isNotEmpty) {
              toWrite = next.withEmbedding(batch.vectors.first);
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

      // ── 2) L2 提取（只吃本轮新消息；无摘要则跳过；衰减/归档仍要跑）──
      final _Stats stats = _Stats();
      int extractedCount = 0;
      if (outline.isNotEmpty) {
        final List<String> existingTitles =
            _existingTitles(await db.readAll());
        final ({List<ExtractedCandidate> items, String error}) extracted =
            await L2Extractor(llm: llm).extract(
          agentId: agentId,
          sessionId: sessionId,
          messages: messages,
          existingTitles: existingTitles,
        );
        if (extracted.error.isNotEmpty) {
          errors.add(extracted.error);
          log?.call('L2 提取失败（$key）：${extracted.error}');
        }
        extractedCount = extracted.items.length;

        // 候选批量向量化（D13）：一次调用覆盖本轮全部候选；失败降级 Jaccard。
        List<List<double>?> candidateVectors =
            List<List<double>?>.filled(extracted.items.length, null);
        String candidateModelId = currentModelId;
        if (extracted.items.isNotEmpty && currentModelId.isNotEmpty) {
          try {
            final EmbeddingBatch batch = await embedder(
              <String>[
                for (final ExtractedCandidate c in extracted.items)
                  _embeddingTextOf(c.title, c.content),
              ],
            );
            candidateModelId = batch.modelId.trim();
            if (batch.vectors.length == extracted.items.length) {
              candidateVectors = <List<double>?>[
                for (final List<double> v in batch.vectors)
                  v.isEmpty ? null : v,
              ];
            } else {
              log?.call('候选向量数量不匹配（$key）：'
                  '${batch.vectors.length} != ${extracted.items.length}');
            }
          } catch (error) {
            degraded = true;
            log?.call('候选向量化失败（$key）：$error（降级 lexical）');
          }
        }

        // ── 3) 去重 / 修正 / 合并 ────────────────────────────────────
        for (int i = 0; i < extracted.items.length; i++) {
          final List<MemoryRecord> existing = await db.readAll();
          await _applyCandidate(
            candidate: extracted.items[i],
            candidateEmbedding: candidateVectors[i],
            embeddingModelId: candidateModelId,
            agentId: agentId,
            sessionId: sessionId,
            existing: existing,
            config: config,
            stats: stats,
          );
        }
      }

      // ── 3) L1 提升（D10）────────────────────────────────────────
      final List<MemoryRecord> afterExtract = await db.readAll();
      final int promoted = await _promoteReusable(afterExtract, config);

      // ── 4) 衰减归档 ──────────────────────────────────────────────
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
        embedded: backfill.embedded,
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
    required List<double>? candidateEmbedding,
    required String embeddingModelId,
    required String agentId,
    required String sessionId,
    required List<MemoryRecord> existing,
    required MemoryConfig config,
    required _Stats stats,
  }) async {
    final MemoryRecord? same = _findSimilar(
      candidate,
      candidateEmbedding,
      embeddingModelId,
      existing,
      config,
    );
    final int now = _now;
    final double sourceScore = candidate.importance;
    final Map<String, List<double>> embeddings =
        candidateEmbedding != null && embeddingModelId.isNotEmpty
            ? <String, List<double>>{embeddingModelId: candidateEmbedding}
            : const <String, List<double>>{};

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
        embeddings: embeddings,
      );
      await db.put(record);
      stats.created++;
      return;
    }

    final bool sameContent =
        _normalize(same.content) == _normalize(candidate.content);
    if (sameContent) {
      // 幂等重复：只补来源（同会话取最高分），并刷新活跃时间（D14）。
      await db.put(_withExtraSource(
        same,
        sessionId,
        sourceScore,
        now,
        embeddingModelId: embeddingModelId,
        embedding: candidateEmbedding,
      ));
      stats.merged++;
      return;
    }

    // 内容不同 ⇒ **不覆盖**：新表述在前、旧表述带日期在后（D20 用户底线）。
    // 即使相似度极高，两条叙述都可能是有意为之的改主意，必须两种都留；
    // 旧 version 进 L4 归档，`origins` 记父级 id 供回溯 / 审查。
    final MemoryRecord corrected = MemoryRecord(
      id: same.id,
      level: same.level,
      type: _typeOf(candidate.type),
      tag: _unionTags(same.tag, candidate.tag),
      version: same.version, // put(asCorrection) +1
      title: candidate.title,
      content: '${candidate.content}\n\n${_previousStatement(same)}',
      importance: _max(same.importance, candidate.importance),
      confidence: candidate.confidence,
      relevance: same.relevance,
      source: _mergeSources(same.source, sessionId, sourceScore, now),
      createdAt: same.createdAt,
      updatedAt: now,
      lastDecayAt: now,
      keywords: _unionTexts(same.keywords, candidate.keywords),
      recallConditions:
          _unionTexts(same.recallConditions, candidate.recallConditions),
      // 正文变了 ⇒ 所有模型的旧向量都失效；只保留当前模型的新向量（D13）。
      embeddings: candidateEmbedding != null && embeddingModelId.isNotEmpty
          ? <String, List<double>>{embeddingModelId: candidateEmbedding}
          : const <String, List<double>>{},
      status: MemoryStatus.active,
      needsReview: true, // 两种表述并存 ⇒ 标"需复核"由人 / 模型裁决
      origins: _originIdsOf(<String>[same.id], previous: same.origins),
    );
    await db.put(corrected, asCorrection: true);
    stats.corrected++;
  }

  MemoryRecord? _findSimilar(
    ExtractedCandidate candidate,
    List<double>? candidateEmbedding,
    String embeddingModelId,
    List<MemoryRecord> existing,
    MemoryConfig config,
  ) {
    final MemoryType candidateType = _typeOf(candidate.type);
    final String candidateTitle = _normalize(candidate.title);
    final String candidateContent = _normalize(candidate.content);
    MemoryRecord? best;
    double bestScore = 0;
    for (final MemoryRecord r in existing) {
      if (r.status != MemoryStatus.active) continue;

      // 归一化后标题 + 正文**完全相等** ⇒ 必合并，不看阈值（D20）。
      // 重复写入最常见的形态就是"逐字重复"，这类绝不该因 tag/type 漂移漏判。
      if (_normalize(r.title) == candidateTitle &&
          _normalize(r.content) == candidateContent) {
        return r;
      }

      final ({double value, bool vector}) sim = _similarity(
        r,
        candidate,
        candidateEmbedding,
        embeddingModelId,
      );
      // 阈值分两档：有同模型向量用 cosine 阈值（0.82），否则用词法（0.6）。
      final double threshold =
          sim.vector ? config.cluster.similarity : config.cluster.lexicalJaccard;
      if (sim.value < threshold) continue;
      // tag / type 只是**并列加权**（D20）：原来当硬门，tag 一变就整条漏判，
      // 结果同一件事被反复新建。现在只影响"多个候选都过阈值时选谁"。
      final double score = sim.value +
          (r.type == candidateType ? 0.02 : 0) +
          (tagOverlap(r.tag, candidate.tag) >= config.cluster.tagOverlapMin &&
                  config.cluster.tagOverlapMin > 0
              ? 0.01
              : 0);
      if (score > bestScore) {
        best = r;
        bestScore = score;
      }
    }
    return best;
  }

  /// 相似度：`vector=true` 表示走余弦（调用方据此选阈值），否则词法。
  ///
  /// 只有候选与旧条目都持有**当前模型**的向量时才走余弦；任一缺失即回退词法
  /// （`max(Jaccard, 2-gram Dice)`，D20），不把缺失向量当 0 参与比较。
  ({double value, bool vector}) _similarity(
    MemoryRecord existing,
    ExtractedCandidate candidate,
    List<double>? candidateEmbedding,
    String embeddingModelId,
  ) {
    if (candidateEmbedding != null && embeddingModelId.isNotEmpty) {
      final List<double>? existingVector =
          existing.embeddingFor(embeddingModelId);
      if (existingVector != null &&
          existingVector.length == candidateEmbedding.length) {
        return (value: cosine(existingVector, candidateEmbedding), vector: true);
      }
    }
    final double score = lexicalSimilarity(
      _embeddingTextOf(existing.title, existing.content),
      _embeddingTextOf(candidate.title, candidate.content),
    );
    return (value: score, vector: false);
  }

  // ── 当前模型缺失向量回填（D13）──────────────────────────────────────

  /// 每个 tick 最多补写这么多条，避免切换模型后一次 tick 打爆接口。
  static const int _maxBackfillPerTick = 64;

  Future<({int embedded, bool degraded})> _backfillEmbeddings(
    List<MemoryRecord> all,
    String modelId,
  ) async {
    if (modelId.isEmpty) return (embedded: 0, degraded: false);
    final List<MemoryRecord> missing = <MemoryRecord>[
      for (final MemoryRecord r in all)
        if (r.status == MemoryStatus.active &&
            r.embeddingFor(modelId) == null &&
            _embeddingTextOf(r.title, r.content).isNotEmpty)
          r,
    ];
    if (missing.isEmpty) return (embedded: 0, degraded: false);
    final List<MemoryRecord> todo = missing.length > _maxBackfillPerTick
        ? missing.sublist(0, _maxBackfillPerTick)
        : missing;
    int embedded = 0;
    bool degraded = false;
    const int chunkSize = 16;
    for (int start = 0; start < todo.length; start += chunkSize) {
      final int end =
          start + chunkSize > todo.length ? todo.length : start + chunkSize;
      final List<MemoryRecord> chunk = todo.sublist(start, end);
      try {
        final EmbeddingBatch batch = await embedder(
          <String>[
            for (final MemoryRecord r in chunk)
              _embeddingTextOf(r.title, r.content),
          ],
        );
        if (batch.vectors.length != chunk.length) {
          log?.call('向量回填数量不匹配：${batch.vectors.length} != ${chunk.length}');
          degraded = true;
          break;
        }
        for (int i = 0; i < chunk.length; i++) {
          if (batch.vectors[i].isEmpty) continue;
          await db.put(chunk[i].withEmbedding(modelId, batch.vectors[i]));
          embedded++;
        }
      } catch (error) {
        degraded = true;
        log?.call('向量回填失败（$modelId）：$error（降级 lexical）');
        break;
      }
    }
    return (embedded: embedded, degraded: degraded);
  }

  static String _embeddingTextOf(String title, String content) {
    final String t = title.trim();
    final String c = content.trim();
    if (t.isEmpty) return c;
    if (c.isEmpty || c == t) return t;
    return '$t\n$c';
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
        lastDecayAt: _now, // D14：提升也算活跃，刷新衰减锚点
        keywords: r.keywords,
        recallConditions: r.recallConditions,
        embeddings: r.embeddings,
        originalLevel: r.originalLevel,
        status: MemoryStatus.active,
        needsReview: r.needsReview,
        origins: r.origins,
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

  /// 交给 L2 的「已有记忆标题」清单（D19）：按最近更新取前 [maxTitles] 条。
  ///
  /// 只给标题不给正文：目的是避重而不是喂全库，控制在几十行以内省 token。
  static const int maxTitles = 80;

  static List<String> _existingTitles(List<MemoryRecord> all) {
    final List<MemoryRecord> active = <MemoryRecord>[
      for (final MemoryRecord r in all)
        if (r.status == MemoryStatus.active && r.title.trim().isNotEmpty) r,
    ]..sort((MemoryRecord a, MemoryRecord b) =>
        b.updatedAt.compareTo(a.updatedAt));
    return <String>[
      for (final MemoryRecord r in active.take(maxTitles)) r.title.trim(),
    ];
  }

  /// 旧表述段（D20）：带日期，供与新表述并存。
  static const int _maxPriorChars = 800;

  static String _previousStatement(MemoryRecord r) {
    final String body = r.content.trim();
    final String clipped = body.length <= _maxPriorChars
        ? body
        : '${body.substring(0, _maxPriorChars)}…（完整表述见归档 v${r.version}）';
    final int at = r.updatedAt > 0 ? r.updatedAt : r.createdAt;
    final String date = memoryDateOf(at);
    return '此前表述（${date.isEmpty ? '时间未知' : date}）：\n$clipped';
  }

  /// 合并 origins：只记**父级 id**（不展开父级自己的 origins），去重保序。
  static List<String> _originIdsOf(
    List<String> parents, {
    List<String> previous = const <String>[],
  }) {
    final List<String> out = <String>[...previous];
    for (final String id in parents) {
      final String value = id.trim();
      if (value.isNotEmpty && !out.contains(value)) out.add(value);
    }
    return out;
  }

  static List<String> _unionTags(List<String> a, List<String> b) =>
      _unionTexts(a, b);

  /// 两个字符串列表取并集（去空、大小写不敏感去重、保序）。
  static List<String> _unionTexts(List<String> a, List<String> b) {
    final List<String> out = <String>[];
    final Set<String> seen = <String>{};
    for (final String item in <String>[...a, ...b]) {
      final String text = item.trim();
      if (text.isEmpty || !seen.add(text.toLowerCase())) continue;
      out.add(text);
    }
    return out;
  }

  static MemoryRecord _withExtraSource(
    MemoryRecord r,
    String sessionId,
    double score,
    int now, {
    String embeddingModelId = '',
    List<double>? embedding,
  }) =>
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
        lastDecayAt: now, // D14：同内容合并说明仍被命中，刷新衰减锚点
        keywords: r.keywords,
        recallConditions: r.recallConditions,
        embeddings: embedding != null && embeddingModelId.isNotEmpty
            ? <String, List<double>>{...r.embeddings, embeddingModelId: embedding}
            : r.embeddings,
        originalLevel: r.originalLevel,
        status: r.status,
        needsReview: r.needsReview,
        origins: r.origins,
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
