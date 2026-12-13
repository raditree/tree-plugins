/// `memory` 模型工具的声明与执行（AGENT-MEM M4 / M7）。
///
/// 工具语义（方案 §6 / §11.3）：
/// - `in`：写入一条记忆（L0 用户明确要求 / L2 普通）。**直接落库**，写完做一次
///   相似度扫描，把 Top 3 相似条目连同 id 回给模型（自行决定 update / merge）。
/// - `update`：按 id 修正（可改层级），version 自增、旧版进 L4（D18）。
/// - `merge`：把 ≥2 条合并为**新 id**，被合并条目全部归档；**必须给出合并后的
///   content**（统一表述，不允许拼接原文，否则会越合越长）（D17）。
/// - `merge_show`：对全部 active 条目做只读相似扫描，按相似簇输出（主动整理）。
/// - `recall`：检索（有查询向量走 cosine + lexical + score 混合；无模型回退 lexical；
///   `include_archive` 可召回 L4）。
/// - `forget`：移入 L4（不硬删）。
/// - `archive` / `restore`：状态切换。
/// - `overview`：读 L3 摘要正文（给模型自省）。
/// - 所有结果行都带 `id:` 与记录时间（D16），模型据此直接操作。
///
/// 执行落点复用 [MemoryDb]，与 REST 同一存储。声明由 `station_tool_runner._buildSpecs`
/// 通过 `memoryRunner != null` 挂上（见 M4 接线）。
library;

import 'dart:convert';

import 'dart:io';

import '../tool/tool_doc.dart';
import '../tool/tool_runner.dart' show ToolSpec;
import 'memory_config.dart';
import 'memory_db.dart';
import 'memory_record.dart';
import 'memory_vectors.dart';
import 'l3_summarizer.dart';

/// 工具名（与 ToolSpec.name 一致）。
const String kMemoryToolName = 'memory';

/// 文本向量化入口（D13）：返回当前模型 id 与向量；无模型 / 失败返回空向量。
typedef MemoryTextEmbedder = Future<({String modelId, List<double>? vector})>
    Function(String text);

/// `memory` 工具的 ToolSpec 声明（供 station_tool_runner 挂到 `_buildSpecs`）。
///
/// 之所以抽成一个工厂：工具描述要与本文件的行为同口径，且 M1~M3 的 schema/阈值
/// 词表集中在这里，避免 runner 与执行逻辑两处漂移。
ToolSpec memoryToolSpec() => ToolSpec(
      name: kMemoryToolName,
      // 描述只写"每个动作做什么 + 两条最容易用错的规矩（merge 必须给统一表述、
      // id 取自结果行首）"。字段级说明只留会填错的那些，其余靠字段名。
      description: toolDoc(
        domain: '[记忆]',
        summary: '跨会话长期记忆：写入、检索、修正、合并、归档。',
        routes: const <ToolRoute>[
          ToolRoute('记一点（一点一条，直接落库并回附相似条目）', <String>['action', 'content']),
          ToolRoute('写入并标层级（`level` L0 = 用户明确要求长期记住）',
              <String>['action', 'content', 'level']),
          ToolRoute('检索', <String>['action', 'query']),
          ToolRoute('按层级过滤检索', <String>['action', 'query', 'level']),
          ToolRoute('修正一条已有记忆', <String>['action', 'id']),
          ToolRoute('合并多条（必须给出合并后的统一表述）', <String>['action', 'ids', 'content']),
          ToolRoute('两条叙述矛盾、要保留双方原始表述',
              <String>['action', 'ids', 'content', 'conflict']),
          ToolRoute('全量相似扫描（只读）', <String>['action']),
          ToolRoute('归档 / 恢复 / 移入归档', <String>['action', 'id']),
          ToolRoute('读会话摘要', <String>['action']),
        ],
        tips: const <String>[
          '`merge` **必须给出合并后的 title/content**（生成新条目、源条目归档）；'
              '两条叙述矛盾时加 `conflict:true` 保留双方原始表述。',
          '结果行以 `id:<记忆id>` 开头——update / merge / forget / archive / restore '
              '要的 id 就取这一串，不要自己编。',
          '写入前先 recall 去重（相似条目会附在 in 的回包里）。',
        ],
      ).render(),
      parameters: <String, dynamic>{
        'type': 'object',
        'properties': <String, dynamic>{
          'action': <String, dynamic>{
            'type': 'string',
            'enum': <String>[
              'in',
              'recall',
              'update',
              'merge',
              'merge_show',
              'forget',
              'archive',
              'restore',
              'overview',
            ],
          },
          'level': <String, dynamic>{
            'type': 'string',
            'enum': <String>['L0', 'L1', 'L2'],
            'description': 'L0=用户明确要求长期记住；recall 时作为层级过滤',
          },
          'title': <String, dynamic>{'type': 'string'},
          'content': <String, dynamic>{
            'type': 'string',
            'description': 'merge 时必填：合并后的统一表述（不许拼接原文）',
          },
          'tag': <String, dynamic>{
            'type': 'array',
            'items': <String, dynamic>{'type': 'string'},
          },
          'type': <String, dynamic>{
            'type': 'string',
            'enum': <String>['fact', 'preference', 'decision', 'procedure', 'entity', 'summary'],
          },
          // 以下调参类字段（importance / confidence / keywords / recall_conditions /
          // top_k / include_archive / min_similarity / reason）保留在 schema 里
          // （执行器会读），但不再逐条写描述：字段名 + 动作描述已够填对，
          // 9 条描述合计 ~330 字符，每轮重发却不改变任何一次调用。
          'importance': <String, dynamic>{'type': 'number'},
          'confidence': <String, dynamic>{'type': 'number'},
          'keywords': <String, dynamic>{
            'type': 'array',
            'items': <String, dynamic>{'type': 'string'},
          },
          'recall_conditions': <String, dynamic>{
            'type': 'array',
            'items': <String, dynamic>{'type': 'string'},
          },
          'query': <String, dynamic>{'type': 'string', 'description': 'recall 的检索词'},
          'top_k': <String, dynamic>{'type': 'integer'},
          'include_archive': <String, dynamic>{'type': 'boolean'},
          'tags': <String, dynamic>{
            'type': 'array',
            'items': <String, dynamic>{'type': 'string'},
            'description': 'recall 时按 tag 过滤（命中任一即可）',
          },
          'id': <String, dynamic>{
            'type': 'string',
            'description': 'update/forget/archive/restore 的目标（取自结果行首的 `id:`）',
          },
          'ids': <String, dynamic>{
            'type': 'array',
            'items': <String, dynamic>{'type': 'string'},
            'description': 'merge 的目标（≥2 条，取自结果行首的 `id:`）',
          },
          'min_similarity': <String, dynamic>{'type': 'number'},
          'conflict': <String, dynamic>{
            'type': 'boolean',
            'description': 'merge 时置 true：各来源原文按日期一并保留（矛盾叙述用）',
          },
          'reason': <String, dynamic>{'type': 'string'},
        },
        'required': <String>['action'],
      },
    );

/// 执行 `memory` 工具。返回给模型的文本（失败带可读原因）。
Future<String> runMemoryTool({
  required MemoryDb db,
  required String agentId,
  required String sessionId,
  required Map<String, dynamic> arguments,
  MemoryTextEmbedder? textEmbedder,
  int Function()? clock,
}) async {
  final String action = _str(arguments['action']).toLowerCase();
  final MemoryConfig config = await db.readConfig();
  final int now = clock != null ? clock() : DateTime.now().millisecondsSinceEpoch;

  switch (action) {
    case 'in':
      return _in(db, config, agentId, sessionId, arguments, now, textEmbedder);
    case 'update':
      return _update(db, arguments, now, textEmbedder);
    case 'merge':
      return _merge(db, arguments, sessionId, now, textEmbedder);
    case 'merge_show':
      return _mergeShow(db, config, arguments);
    case 'recall':
      return _recall(db, config, arguments, now, textEmbedder);
    case 'forget':
      return _forget(db, arguments);
    case 'archive':
      return _archive(db, arguments);
    case 'restore':
      return _restore(db, arguments);
    case 'overview':
      return _overview(db, agentId, sessionId);
    default:
      return 'memory 需要 action（in/update/merge/merge_show/recall/forget/archive/restore/overview），'
          '收到：$action';
  }
}

Future<String> _in(
  MemoryDb db,
  MemoryConfig config,
  String agentId,
  String sessionId,
  Map<String, dynamic> arguments,
  int now,
  MemoryTextEmbedder? textEmbedder,
) async {
  final String title = _str(arguments['title']);
  final String content = _str(arguments['content']);
  if (title.isEmpty && content.isEmpty) {
    return 'memory in 需要 title 或 content';
  }
  final MemoryLevel level = _level(arguments['level']);
  final List<String> tag = _stringList(arguments['tag'], fallback: <String>['agent']);
  final MemoryType type = _type(arguments['type']);
  final double importance = level == MemoryLevel.l0
      ? 1.0 // L0 显式记忆初始最高
      : _unit(arguments['importance'], 0.7);
  final double confidence = _unit(arguments['confidence'], config.confidenceDefault);

  // D17：不再阻塞式查重——先直接落库，写完把相似条目回给模型（自行 update / merge）。
  final List<MemoryRecord> existing = await db.readAll();

  // id 冲突加位重试（方案 §2.2）：同一毫秒内连写两条时时间戳相同，
  // 不加位会静默覆盖上一条（固定时钟的单测最先暴露这一点）。
  final String baseId = 'mem_${now}_${(now % 0xFFFF).toRadixString(16)}';
  String id = baseId;
  for (int suffix = 1; await db.get(id) != null; suffix++) {
    id = '${baseId}_$suffix';
  }

  // 写入前生成当前模型的向量（D13）；无模型 / 失败不阻断写入，由管道回填。
  String embeddingModelId = '';
  List<double>? embedding;
  if (textEmbedder != null) {
    final ({String modelId, List<double>? vector}) result =
        await textEmbedder(_embeddingText(title, content));
    embeddingModelId = result.modelId.trim();
    embedding = result.vector;
  }

  final MemoryRecord record = MemoryRecord(
    id: id,
    level: level,
    type: type,
    tag: tag,
    version: 1,
    title: title,
    content: content.isEmpty ? title : content,
    importance: importance,
    confidence: confidence,
    relevance: 0.5,
    source: <MemorySource>[
      MemorySource(
        sessionId: sessionId.isEmpty ? 'manual' : sessionId,
        score: importance,
        at: now,
      ),
    ],
    createdAt: now,
    updatedAt: now,
    keywords: _stringList(arguments['keywords']),
    recallConditions: _stringList(arguments['recall_conditions']),
    embeddings: embedding != null && embeddingModelId.isNotEmpty
        ? <String, List<double>>{embeddingModelId: embedding}
        : const <String, List<double>>{},
  );
  final MemoryRecord written = await db.put(record);

  final List<MemorySimilarHit> similar = similarMemories(
    reference: written,
    records: existing,
    embeddingModelId: embeddingModelId,
    vectorThreshold: config.cluster.similarity,
    lexicalThreshold: config.cluster.lexicalJaccard,
  );

  final StringBuffer out = StringBuffer(
    '已记住（${written.level.name} · ${written.id} · ${memoryTimeLabel(written)}）：${written.title}',
  );
  if (similar.isNotEmpty) {
    out.writeln();
    out.writeln();
    out.writeln('可能重复的已有记忆（同一条用 update 修正，多条用 merge 合并；确实不同则忽略）：');
    for (final MemorySimilarHit hit in similar) {
      out.writeln(_similarLine(hit));
    }
  }
  return out.toString().trimRight();
}

Future<String> _update(
  MemoryDb db,
  Map<String, dynamic> arguments,
  int now,
  MemoryTextEmbedder? textEmbedder,
) async {
  final String id = _str(arguments['id']);
  if (id.isEmpty) return 'memory update 需要 id';
  final MemoryRecord? existing = await db.get(id);
  if (existing == null) return '记忆不存在：$id';
  if (existing.status != MemoryStatus.active) {
    return '记忆已归档（$id），先 restore 再修改';
  }

  const List<String> fields = <String>[
    'title',
    'content',
    'tag',
    'type',
    'level',
    'importance',
    'confidence',
    'keywords',
    'recall_conditions',
  ];
  if (!fields.any(arguments.containsKey)) {
    return 'memory update 需要至少一个可改字段（${fields.join('/')}）';
  }

  final String title =
      arguments.containsKey('title') ? _str(arguments['title']) : existing.title;
  final String content = arguments.containsKey('content')
      ? _str(arguments['content'])
      : existing.content;
  if (title.isEmpty && content.isEmpty) return 'title / content 不能同时为空';

  MemoryType? type;
  if (arguments.containsKey('type')) {
    type = _typeOrNull(arguments['type']);
    if (type == null) return 'type 非法：${arguments['type']}';
  }

  MemoryLevel level = existing.level;
  if (arguments.containsKey('level')) {
    final MemoryLevel? parsed = _levelOrNull(arguments['level']);
    if (parsed == null) return 'level 非法（只支持 L0/L1/L2）：${arguments['level']}';
    level = parsed;
  }

  List<String>? tag;
  if (arguments.containsKey('tag')) {
    tag = _stringList(arguments['tag']);
    if (tag.isEmpty) return 'tag 不能为空（schema 要求至少一个）';
  }

  // 正文变了 ⇒ 旧向量（所有模型槽）都失效：只保留当前模型重算的一份（D13）。
  Map<String, List<double>> embeddings = existing.embeddings;
  if (arguments.containsKey('title') || arguments.containsKey('content')) {
    embeddings = const <String, List<double>>{};
    if (textEmbedder != null) {
      final ({String modelId, List<double>? vector}) embedded =
          await textEmbedder(_embeddingText(title, content));
      if (embedded.vector != null && embedded.modelId.isNotEmpty) {
        embeddings = <String, List<double>>{
          embedded.modelId: embedded.vector!,
        };
      }
    }
  }

  final MemoryRecord corrected = MemoryRecord(
    id: existing.id,
    level: level,
    type: type ?? existing.type,
    tag: tag ?? existing.tag,
    version: existing.version, // put(asCorrection) 会 +1
    title: title,
    content: content,
    importance: _numOr(arguments['importance'], existing.importance),
    confidence: _numOr(arguments['confidence'], existing.confidence),
    relevance: existing.relevance,
    source: existing.source,
    createdAt: existing.createdAt,
    updatedAt: now,
    lastDecayAt: now, // D14：修正即续命
    keywords: arguments.containsKey('keywords')
        ? _stringList(arguments['keywords'])
        : existing.keywords,
    recallConditions: arguments.containsKey('recall_conditions')
        ? _stringList(arguments['recall_conditions'])
        : existing.recallConditions,
    embeddings: embeddings,
    originalLevel: existing.originalLevel,
    status: existing.status,
    needsReview: existing.needsReview,
    origins: existing.origins,
  );
  final MemoryRecord written = await db.put(corrected, asCorrection: true);
  return '已更新（${written.level.name} v${written.version} · ${written.id} · '
      '${memoryTimeLabel(written)}）：${written.title}';
}

Future<String> _merge(
  MemoryDb db,
  Map<String, dynamic> arguments,
  String sessionId,
  int now,
  MemoryTextEmbedder? textEmbedder,
) async {
  final List<String> ids = _stringList(arguments['ids']);
  final List<String> unique = <String>[];
  for (final String id in ids) {
    if (!unique.contains(id)) unique.add(id);
  }
  if (unique.length < 2) {
    return 'memory merge 需要 ids（至少 2 条记忆 id）';
  }

  // 先全量校验再动库：缺一条就整批拒绝，避免"合并了一半"。
  final List<MemoryRecord> sources = <MemoryRecord>[];
  for (final String id in unique) {
    final MemoryRecord? record = await db.get(id);
    if (record == null) return '记忆不存在：$id（未做任何修改）';
    if (record.status != MemoryStatus.active) {
      return '记忆已归档：$id（未做任何修改，先 restore）';
    }
    sources.add(record);
  }
  sources.sort((MemoryRecord a, MemoryRecord b) =>
      b.updatedAt.compareTo(a.updatedAt));

  MemoryLevel level = sources.first.level;
  for (final MemoryRecord r in sources) {
    if (_levelRank(r.level) < _levelRank(level)) level = r.level;
  }
  if (arguments.containsKey('level')) {
    final MemoryLevel? parsed = _levelOrNull(arguments['level']);
    if (parsed == null) return 'level 非法（只支持 L0/L1/L2）：${arguments['level']}';
    level = parsed;
  }

  MemoryType type = _majorityType(sources);
  if (arguments.containsKey('type')) {
    final MemoryType? parsed = _typeOrNull(arguments['type']);
    if (parsed == null) return 'type 非法：${arguments['type']}';
    type = parsed;
  }

  final List<String> tag = arguments.containsKey('tag')
      ? _stringList(arguments['tag'])
      : _unionTags(sources);
  if (tag.isEmpty) return 'tag 不能为空（schema 要求至少一个）';

  // 合并后的表述必须由调用方给出：默认拼接会让内容随合并次数线性变长（D17 修订）。
  String content = _str(arguments['content']);
  if (content.isEmpty) {
    return 'memory merge 需要 content：请给出这些条目的统一表述（不允许拼接原文）';
  }
  // conflict=true（D20）：各来源的原始表述必须保留，按日期追加在统一表述之后。
  final bool conflict = arguments['conflict'] == true;
  if (conflict) {
    content = _withDatedStatements(content, sources);
  }
  String title = _str(arguments['title']);
  if (title.isEmpty) {
    // title 缺省沿用信息量最高的来源标题（单条，不拼接）。
    MemoryRecord anchor = sources.first;
    for (final MemoryRecord r in sources) {
      if (r.importance > anchor.importance) anchor = r;
    }
    title = anchor.title;
  }

  final String baseId = 'mem_${now}_${(now % 0xFFFF).toRadixString(16)}';
  String newId = baseId;
  for (int suffix = 1; await db.get(newId) != null; suffix++) {
    newId = '${baseId}_m$suffix';
  }

  Map<String, List<double>> embeddings = const <String, List<double>>{};
  if (textEmbedder != null) {
    final ({String modelId, List<double>? vector}) embedded =
        await textEmbedder(_embeddingText(title, content));
    if (embedded.vector != null && embedded.modelId.isNotEmpty) {
      embeddings = <String, List<double>>{embedded.modelId: embedded.vector!};
    }
  }

  final List<MemorySource> mergedSources = _mergeSources(sources);
  final MemoryRecord merged = MemoryRecord(
    id: newId,
    level: level,
    type: type,
    tag: tag,
    version: 1,
    title: title,
    content: content,
    importance: sources
        .map((MemoryRecord r) => r.importance)
        .reduce((double a, double b) => a > b ? a : b),
    confidence: sources
        .map((MemoryRecord r) => r.confidence)
        .reduce((double a, double b) => a > b ? a : b),
    relevance: sources
        .map((MemoryRecord r) => r.relevance)
        .reduce((double a, double b) => a > b ? a : b),
    source: mergedSources,
    createdAt: sources
        .map((MemoryRecord r) => r.createdAt)
        .where((int at) => at > 0)
        .fold<int>(0, (int a, int b) => a == 0 || b < a ? b : a),
    updatedAt: now,
    lastDecayAt: now,
    keywords: _unionStrings(sources.map((MemoryRecord r) => r.keywords)),
    recallConditions:
        _unionStrings(sources.map((MemoryRecord r) => r.recallConditions)),
    embeddings: embeddings,
    origins: <String>[
      for (final MemoryRecord r in sources)
        if (r.id.trim().isNotEmpty) r.id.trim(),
    ],
    // 合并保留冲突表述 ⇒ 标需复核；只是按统一表述合并则不必。
    needsReview: conflict,
  );
  final MemoryRecord written = await db.put(merged);

  final List<String> failures = <String>[];
  for (final MemoryRecord source in sources) {
    final bool ok = await db.archive(source.id, reason: 'merged:${written.id}');
    if (!ok) failures.add(source.id);
  }

  final StringBuffer out = StringBuffer(
    '已合并 ${sources.length} 条 → ${written.id}（${written.level.name} · '
    '${memoryTimeLabel(written)}）：${written.title}',
  );
  out.writeln();
  out.writeln('已归档：${sources.map((MemoryRecord r) => r.id).join('、')}'
      '（reason=merged:${written.id}，可 restore 回溯；此次 session=$sessionId）');
  if (failures.isNotEmpty) {
    out.writeln('归档失败（新条目已写入，需人工处理）：${failures.join('、')}');
  }
  return out.toString().trimRight();
}

Future<String> _mergeShow(
  MemoryDb db,
  MemoryConfig config,
  Map<String, dynamic> arguments,
) async {
  final double? minSimilarity = arguments['min_similarity'] is num
      ? (arguments['min_similarity'] as num).toDouble().clamp(0.0, 1.0)
      : null;
  final int topK = _int(arguments['top_k'], 20, 1, 100);
  final List<MemoryRecord> all = await db.readAll();
  // 库内已有向量以哪个模型为准：取出现最多的槽（不额外调 embedding）。
  final String modelId = _dominantEmbeddingModel(all);
  final List<MemorySimilarGroup> groups = groupSimilarMemories(
    records: all,
    embeddingModelId: modelId,
    vectorThreshold: config.cluster.similarity,
    lexicalThreshold: config.cluster.lexicalJaccard,
    minSimilarity: minSimilarity,
  );
  final int activeCount =
      all.where((MemoryRecord r) => r.status == MemoryStatus.active).length;
  final String thresholdText = minSimilarity != null
      ? '统一阈值 ${minSimilarity.toStringAsFixed(2)}'
      : '向量 ${config.cluster.similarity.toStringAsFixed(2)} / '
          '词法 ${config.cluster.lexicalJaccard.toStringAsFixed(2)}';
  if (groups.isEmpty) {
    return '没有相似簇（扫描 $activeCount 条 active；$thresholdText）。';
  }

  final StringBuffer out = StringBuffer(
    '相似簇（扫描 $activeCount 条 active；$thresholdText；'
    '共 ${groups.length} 组，列出前 ${groups.length > topK ? topK : groups.length} 组）：',
  );
  int index = 0;
  for (final MemorySimilarGroup group in groups.take(topK)) {
    index++;
    out.writeln();
    out.writeln('$index. ${group.records.length} 条（最高相似 '
        '${group.topSimilarity.toStringAsFixed(2)}，'
        '${group.vector ? '向量' : '词法'}）');
    for (final MemoryRecord r in group.records) {
      out.writeln('- id:${r.id} ${memoryTimeLabel(r)} [${r.level.name}] '
          '${r.title}：${_clip(r.content)}');
    }
  }
  out.writeln();
  out.writeln('确认重复后用 `merge`（ids=[…] + content=合并后的统一表述）合并；'
      '只想改一条用 `update`。');
  return out.toString().trimRight();
}

Future<String> _recall(
  MemoryDb db,
  MemoryConfig config,
  Map<String, dynamic> arguments,
  int now,
  MemoryTextEmbedder? textEmbedder,
) async {
  final String query = _str(arguments['query']);
  if (query.isEmpty) return 'memory recall 需要 query';
  final int topK = _int(arguments['top_k'], 10, 1, 100);
  final bool includeArchive = arguments['include_archive'] == true;
  final MemoryLevel? wantedLevel = _levelOrNull(arguments['level']);
  final List<String> wantedTags = _stringList(arguments['tags']);

  String embeddingModelId = '';
  List<double>? queryVector;
  if (textEmbedder != null) {
    final ({String modelId, List<double>? vector}) result =
        await textEmbedder(query);
    embeddingModelId = result.modelId.trim();
    queryVector = result.vector;
  }

  final List<MemoryRecord> pool = <MemoryRecord>[
    ...await db.readAll(),
    if (includeArchive) ...await db.readArchive(),
  ];
  final List<({MemoryRecord r, double rank})> hits = <({MemoryRecord r, double rank})>[];
  bool hybrid = false;
  for (final MemoryRecord r in pool) {
    if (wantedLevel != null && r.level != wantedLevel) continue;
    if (wantedTags.isNotEmpty && !r.tag.any(wantedTags.contains)) continue;
    final double lexical = _lexical(query, r);
    double? semantic;
    final List<double>? recordVector =
        embeddingModelId.isEmpty ? null : r.embeddingFor(embeddingModelId);
    if (queryVector != null &&
        recordVector != null &&
        recordVector.length == queryVector.length) {
      semantic = cosine(queryVector, recordVector);
      if (semantic > 0) hybrid = true;
    }
    if (lexical <= 0 && (semantic == null || semantic < 0.15)) continue;
    final double rank = semantic != null
        ? memoryHybridRank(
            cosineSimilarity: semantic,
            lexical: lexical,
            score: r.score(config, clock: () => now),
          )
        : memoryLexicalRank(
            lexical: lexical,
            score: r.score(config, clock: () => now),
          );
    hits.add((r: r, rank: rank));
  }
  hits.sort((({MemoryRecord r, double rank}) a, ({MemoryRecord r, double rank}) b) =>
      b.rank.compareTo(a.rank));
  if (hits.isEmpty) return '没有匹配「$query」的记忆';
  final String mode = hybrid ? '混合' : '词法';
  final StringBuffer out =
      StringBuffer('匹配「$query」的记忆（${hits.length} 条，$mode）：\n');
  for (final ({MemoryRecord r, double rank}) h in hits.take(topK)) {
    // **必须带 id**：`forget` / `archive` / `restore` 只认 id，而这是模型唯一能
    // 看到既有记忆 id 的地方（`in` 只回当轮新写入的那条）。缺 id ⇒ 链路断在这里。
    final String archived =
        h.r.status == MemoryStatus.archived ? '（已归档）' : '';
    out.writeln('- id:${h.r.id} ${memoryTimeLabel(h.r)} [${h.r.level.name}] '
        '${h.r.title}：${_clip(h.r.content)}'
        '（rank ${h.rank.toStringAsFixed(2)}）$archived');
    // 合并过的条目带**父级 id**（D20）：只在合并 / 修正时写、不递归，够回溯即可。
    // 跳过与自身相同的 id——in-place 修正的父级就是自己，列出来没有信息量。
    final List<String> parents = <String>[
      for (final String id in h.r.origins)
        if (id != h.r.id) id,
    ];
    if (parents.isNotEmpty) {
      out.writeln('  来源：${parents.join('、')}');
    }
  }
  return out.toString().trimRight();
}

Future<String> _forget(MemoryDb db, Map<String, dynamic> arguments) async {
  final String id = _str(arguments['id']);
  if (id.isEmpty) return 'memory forget 需要 id';
  final String reason = _str(arguments['reason']);
  if (reason.isEmpty) {
    return 'memory forget 需要 reason（写清为什么要忘掉，归档后可回溯）';
  }
  final bool ok = await db.archive(id, reason: reason);
  return ok ? '已移入归档：$id（$reason）' : '记忆不存在：$id';
}

Future<String> _archive(MemoryDb db, Map<String, dynamic> arguments) async {
  final String id = _str(arguments['id']);
  if (id.isEmpty) return 'memory archive 需要 id';
  final bool ok = await db.archive(id, reason: 'archive');
  return ok ? '已归档：$id' : '记忆不存在：$id';
}

Future<String> _restore(MemoryDb db, Map<String, dynamic> arguments) async {
  final String id = _str(arguments['id']);
  if (id.isEmpty) return 'memory restore 需要 id';
  final MemoryRecord? restored = await db.restoreById(id);
  return restored == null ? '归档里没有：$id' : '已恢复：${restored.id}';
}

Future<String> _overview(MemoryDb db, String agentId, String sessionId) async {
  // overview.json 在 data/<agent>/<session>/；db.dir 是 <dataRoot>/memory/<agentId>。
  final List<String> parts = db.dir.replaceAll('\\', '/').split('/');
  if (parts.length < 2) return '（无法定位数据根）';
  final String dataRoot = parts.sublist(0, parts.length - 2).join('/');
  final File file = File('$dataRoot/data/$agentId/$sessionId/overview.json');
  try {
    final L3Summary? summary =
        L3Summary.fromJson(jsonDecode(await file.readAsString()));
    if (summary == null) return '（该会话暂无摘要）';
    return '会话摘要（watermark ${summary.watermark}）：\n${summary.outline}';
  } catch (_) {
    return '（该会话暂无摘要）';
  }
}

/// 把各来源的原始表述按日期追加到统一表述之后（D20 `conflict:true`）。
///
/// 只写**这一层**来源（不展开它们自己的 origins / 此前表述段），所以不会随合并次数
/// 线性变长；日期取各自的 `updatedAt`（没有则 `createdAt`）。
String _withDatedStatements(String content, List<MemoryRecord> sources) {
  final List<MemoryRecord> ordered = <MemoryRecord>[...sources]
    ..sort((MemoryRecord a, MemoryRecord b) =>
        a.createdAt.compareTo(b.createdAt));
  final StringBuffer out = StringBuffer(content.trim());
  for (final MemoryRecord r in ordered) {
    final int at = r.updatedAt > 0 ? r.updatedAt : r.createdAt;
    final String date = memoryDateOf(at);
    out.write('\n\n原始表述（${date.isEmpty ? '时间未知' : date} · ${r.id}）：\n');
    out.write(r.content.trim());
  }
  return out.toString();
}

// ── 小工具 ───────────────────────────────────────────────────────────────

/// 一条相似命中压成单行：`- id:… 时间 [层级] 标题（相似 0.87，向量）`。
String _similarLine(MemorySimilarHit hit) {
  final MemoryRecord r = hit.record;
  final String mode = hit.vector ? '向量' : '词法';
  return '- id:${r.id} ${memoryTimeLabel(r)} [${r.level.name}] ${r.title}'
      '（相似 ${hit.similarity.toStringAsFixed(2)}，$mode）';
}

/// 合并时的层级排序：数字越小层级越高（L0 最高）。
int _levelRank(MemoryLevel level) => switch (level) {
      MemoryLevel.l0 => 0,
      MemoryLevel.l1 => 1,
      MemoryLevel.l2 => 2,
      MemoryLevel.l3 => 3,
      MemoryLevel.l4 => 4,
    };

/// 众数 type（并列取先出现者；调用方已按 updatedAt 倒序）。
MemoryType _majorityType(List<MemoryRecord> sources) {
  final Map<MemoryType, int> counts = <MemoryType, int>{};
  for (final MemoryRecord r in sources) {
    counts[r.type] = (counts[r.type] ?? 0) + 1;
  }
  MemoryType best = sources.first.type;
  int bestCount = 0;
  counts.forEach((MemoryType type, int count) {
    if (count > bestCount) {
      best = type;
      bestCount = count;
    }
  });
  return best;
}

/// 多个字符串列表取并集（去空、大小写不敏感去重、保序）。
List<String> _unionStrings(Iterable<List<String>> lists) {
  final List<String> out = <String>[];
  final Set<String> seen = <String>{};
  for (final List<String> list in lists) {
    for (final String item in list) {
      final String text = item.trim();
      if (text.isEmpty || !seen.add(text.toLowerCase())) continue;
      out.add(text);
    }
  }
  return out;
}

/// tag 取并集（合并时缺省）。
List<String> _unionTags(List<MemoryRecord> sources) =>
    _unionStrings(sources.map((MemoryRecord r) => r.tag));

/// 来源取并集：同一会话保留最高分那条（与管道 D10 口径一致）。
List<MemorySource> _mergeSources(List<MemoryRecord> sources) {
  final Map<String, MemorySource> best = <String, MemorySource>{};
  for (final MemoryRecord r in sources) {
    for (final MemorySource s in r.source) {
      final MemorySource? prev = best[s.sessionId];
      if (prev == null || s.score > prev.score) best[s.sessionId] = s;
    }
  }
  return best.values.toList(growable: false);
}

/// `merge_show` 用哪个 embedding 槽：库内出现最多的模型 id（不额外调用模型）。
String _dominantEmbeddingModel(List<MemoryRecord> records) {
  final Map<String, int> counts = <String, int>{};
  for (final MemoryRecord r in records) {
    for (final String key in r.embeddings.keys) {
      if (key.isEmpty) continue;
      counts[key] = (counts[key] ?? 0) + 1;
    }
  }
  String best = '';
  int bestCount = 0;
  counts.forEach((String key, int count) {
    if (count > bestCount) {
      best = key;
      bestCount = count;
    }
  });
  return best;
}

String _str(Object? v) => (v ?? '').toString().trim();

double _numOr(Object? raw, double fallback) =>
    (raw is num && raw >= 0 && raw <= 1) ? raw.toDouble() : fallback;

List<String> _stringList(Object? raw, {List<String> fallback = const <String>[]}) {
  if (raw is! List || raw.isEmpty) return fallback;
  return <String>[
    for (final Object? v in raw)
      if ('$v'.trim().isNotEmpty) '$v'.trim(),
  ];
}

MemoryLevel _level(Object? raw) {
  return _levelOrNull(raw) ?? MemoryLevel.l2;
}

/// 解析层级；空串（未给参数）返回 null，供 recall 区分"要过滤"与"不过滤"。
MemoryLevel? _levelOrNull(Object? raw) {
  final String s = _str(raw).toLowerCase();
  if (s == 'l0') return MemoryLevel.l0;
  if (s == 'l1') return MemoryLevel.l1;
  if (s == 'l2') return MemoryLevel.l2;
  return null;
}

MemoryType _type(Object? raw) => _typeOrNull(raw) ?? MemoryType.fact;

MemoryType? _typeOrNull(Object? raw) {
  final String s = _str(raw);
  for (final MemoryType t in MemoryType.values) {
    if (t.name == s) return t;
  }
  return null;
}

double _unit(Object? raw, double fallback) {
  if (raw is num && raw >= 0 && raw <= 1) return raw.toDouble();
  return fallback;
}

int _int(Object? raw, int fallback, int min, int max) {
  if (raw is num && raw >= min) {
    final int v = raw.toInt();
    return v > max ? max : v;
  }
  return fallback;
}

double _lexical(String q, MemoryRecord r) {
  final String query = q.toLowerCase();
  final String hay = <String>[
    r.title,
    r.content,
    r.keywords.join(' '),
    r.recallConditions.join(' '),
    ...r.tag,
  ].join(' ').toLowerCase();
  if (hay.contains(query)) return 1.0;
  final List<String> terms =
      query.split(RegExp(r'\s+')).where((String s) => s.isNotEmpty).toList();
  if (terms.isEmpty) return 0;
  int matched = 0;
  for (final String t in terms) {
    if (hay.contains(t)) matched++;
  }
  return matched / terms.length;
}

String _clip(String text) {
  final String t = text.replaceAll(RegExp(r'\s+'), ' ').trim();
  return t.length <= 120 ? t : '${t.substring(0, 120)}…';
}

/// 写入 / 检索共用的向量化文本：标题 + 正文（D13）。
String _embeddingText(String title, String content) {
  final String t = title.trim();
  final String c = content.trim();
  if (t.isEmpty) return c;
  if (c.isEmpty || c == t) return t;
  return '$t\n$c';
}
