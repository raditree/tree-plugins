/// `memory` 模型工具的声明与执行（AGENT-MEM M4）。
///
/// 工具语义（方案 §6）：
/// - `in`：写入一条记忆（L0 用户明确要求 / L2 普通）。要求先 `recall` 去重（草案口径）；
///   这里**不强拦**（模型可能已在同轮 recall），但命中高相似时回提示让模型决定覆盖还是放弃。
/// - `recall`：检索（有查询向量走 cosine + lexical + score 混合；无模型回退 lexical；
///   `include_archive` 可召回 L4）。
/// - `forget`：移入 L4（不硬删）。
/// - `archive` / `restore`：状态切换。
/// - `overview`：读 L3 摘要正文（给模型自省）。
///
/// 执行落点复用 [MemoryDb]，与 REST 同一存储。声明由 `station_tool_runner._buildSpecs`
/// 通过 `memoryRunner != null` 挂上（见 M4 接线）。
library;

import 'dart:convert';

import 'dart:io';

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
      description:
          '跨会话长期记忆：`in` 写入（一点一条）/ `recall` 检索（缺省 lexical，可含归档）/ '
          '`forget` 移入归档 / `archive` `restore` 切换状态 / `overview` 读会话摘要。'
          '写入前先 recall 查是否已有相关记忆，避免重复。'
          '`recall` 每条结果以 `id:<记忆id>` 开头——`forget` / `archive` / `restore` '
          '要的 id 就取这一串，不要自己编。',
      parameters: <String, dynamic>{
        'type': 'object',
        'properties': <String, dynamic>{
          'action': <String, dynamic>{
            'type': 'string',
            'enum': <String>['in', 'recall', 'forget', 'archive', 'restore', 'overview'],
          },
          'level': <String, dynamic>{
            'type': 'string',
            'enum': <String>['L0', 'L1', 'L2'],
            'description': 'in 的层级（L0=用户明确要求长期记住）；recall 时作为层级过滤',
          },
          'title': <String, dynamic>{'type': 'string'},
          'content': <String, dynamic>{'type': 'string'},
          'tag': <String, dynamic>{
            'type': 'array',
            'items': <String, dynamic>{'type': 'string'},
          },
          'type': <String, dynamic>{
            'type': 'string',
            'enum': <String>['fact', 'preference', 'decision', 'procedure', 'entity', 'summary'],
          },
          'importance': <String, dynamic>{'type': 'number', 'description': '0~1'},
          'confidence': <String, dynamic>{'type': 'number', 'description': '0~1'},
          'keywords': <String, dynamic>{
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
            'description': 'forget/archive/restore 的目标（取自 recall 结果行首的 `id:`）',
          },
          'reason': <String, dynamic>{
            'type': 'string',
            'description': 'forget 的原因（写入归档留痕，便于回溯）',
          },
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
      return 'memory 需要 action（in/recall/forget/archive/restore/overview），收到：$action';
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

  // 先查重（草案口径：in 前先 recall）：高相似就提示模型，不静默覆盖。
  final List<MemoryRecord> all = await db.readAll();
  for (final MemoryRecord r in all) {
    if (r.status != MemoryStatus.active) continue;
    if (tagOverlap(r.tag, tag) < config.cluster.tagOverlapMin) continue;
    if (jaccard(r.content, content.isEmpty ? title : content) >=
        config.cluster.lexicalJaccard) {
      return '已有相关记忆（${r.id}：${r.title}）。'
          '若是同一件事，用 REST 编辑它；确实不同再换 title/tag 重试。';
    }
  }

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
  return '已记住（${written.level.name} · ${written.id}）：${written.title}';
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
    out.writeln('- id:${h.r.id} [${h.r.level.name}] ${h.r.title}：'
        '${_clip(h.r.content)}（rank ${h.rank.toStringAsFixed(2)}）$archived');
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

// ── 小工具 ───────────────────────────────────────────────────────────────

String _str(Object? v) => (v ?? '').toString().trim();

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

MemoryType _type(Object? raw) {
  final String s = _str(raw);
  for (final MemoryType t in MemoryType.values) {
    if (t.name == s) return t;
  }
  return MemoryType.fact;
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
