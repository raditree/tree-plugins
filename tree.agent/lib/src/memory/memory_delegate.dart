/// 分级记忆的 REST 委派处理器（AGENT-MEM M2）：接 M1 的 [MemoryDb] / [MemoryConfig]。
///
/// 为什么不塞进 `delegate.dart`：那里已 1800 行，记忆 9 条路由 + 检索逻辑再加 300 行
/// 会让分发主函数更难读。本文件暴露一个纯函数 [handleMemoryRoute]，给定已解析的
/// method / path / params / query / body 与 dataDir，命中记忆路由就回 JSON-RPC 风格的
/// 委派信封（`{status, headers, body}`），未命中回 null 让主分发继续走 501。
library;

import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'memory_config.dart';
import '../runtime/agent_runtime.dart';
import '../store/records.dart' show CoreSession;
import 'memory_db.dart';
import 'memory_record.dart';
import 'memory_section.dart';

/// 委派信封形状（与主 delegate 同口径）。
typedef MemoryReply = Map<String, dynamic>;

// 记忆路由的路径字面量（**单一真源**）：主 delegate 与 kDeclaredRoutes 都从这里取，
// 与桌面仓协议包 `ApiPaths` 逐字一致（插件不能 import tree_protocol，故此处定义）。
const String agentMemoryPattern = '/api/agents/{agentId}/memory';
const String agentMemoryItemPattern = '/api/agents/{agentId}/memory/{memoryId}';
const String agentMemorySearchPattern = '/api/agents/{agentId}/memory/search';
const String agentMemoryConfigPattern = '/api/agents/{agentId}/memory-config';
const String agentMemoryPipelinePattern = '/api/agents/{agentId}/memory/pipeline/status';
const String promptSnapshotPattern =
    '/api/agents/{agentId}/sessions/{sessionId}/prompt-snapshot';

/// 路径段匹配：`{name}` 占位符匹配任意非空段（与主 delegate._matches 同语义）。
bool _matches(String pattern, String path) {
  final List<String> want = pattern.split('/');
  final List<String> got = path.split('/');
  if (want.length != got.length) return false;
  for (int i = 0; i < want.length; i++) {
    final String seg = want[i];
    if (seg.startsWith('{') && seg.endsWith('}')) {
      if (got[i].isEmpty) return false;
      continue;
    }
    if (seg != got[i]) return false;
  }
  return true;
}

String _str(Object? value) => (value ?? '').toString().trim();

MemoryReply _json(int status, Map<String, dynamic> body) => <String, dynamic>{
      'status': status,
      'headers': <String, String>{
        'content-type': 'application/json; charset=utf-8',
      },
      'body': jsonEncode(body),
    };

MemoryReply _err(int status, String code, String message) =>
    _json(status, <String, dynamic>{'error': message, 'code': code});

/// 处理记忆路由；返回 null = 不是记忆路由（交给主分发 501）。
Future<MemoryReply?> handleMemoryRoute({
  required String method,
  required String path,
  required String dataDir,
  required Map<String, dynamic> params,
  required Map<String, dynamic> query,
  required Map<String, dynamic> body,
}) async {
  final bool hit = _matches(agentMemoryPattern, path) ||
      _matches(agentMemoryItemPattern, path) ||
      _matches(agentMemorySearchPattern, path) ||
      _matches(agentMemoryConfigPattern, path) ||
      _matches(agentMemoryPipelinePattern, path) ||
      _matches(promptSnapshotPattern, path);
  if (!hit) return null;

  final String agentId = _str(params['agentId']);
  if (agentId.isEmpty) return _err(400, 'invalid_arguments', 'agentId 不能为空');

  final MemoryDb db = await MemoryDbRegistry.openAt(dataDir, agentId);

  // ── 读单个（PATCH/DELETE/GET item 时都要校验存在）─────────────────────
  // 注意：`/memory/search` 与 `/memory/{memoryId}` 段数相同，"search" 会被占位符
  // 吃掉——这里显式排除保留段，让它落到下面的检索分支（回归钉子见 memory_delegate_test）。
  final bool looksLikeReservedSubroute =
      _str(params['memoryId']) == 'search' || path.endsWith('/memory/search');
  if (_matches(agentMemoryItemPattern, path) && !looksLikeReservedSubroute) {
    final String memoryId = _str(params['memoryId']);
    if (memoryId.isEmpty) {
      return _err(400, 'invalid_arguments', 'memoryId 不能为空');
    }
    if (method == 'PATCH') {
      final MemoryRecord? existing = await db.get(memoryId);
      if (existing == null) return _err(404, 'memory_not_found', '记忆不存在：$memoryId');
      final MemoryConfig cfg = await db.readConfig();
      // 只改允许的字段；tag/type/version 强制不变量不能被空值破坏。
      final String? typeRaw = body['type'] as String?;
      MemoryType? type;
      if (typeRaw != null) {
        for (final MemoryType t in MemoryType.values) {
          if (t.name == typeRaw) type = t;
        }
        if (type == null) {
          return _err(400, 'invalid_arguments', 'type 非法：$typeRaw');
        }
      }
      final Object? tagRaw = body['tag'];
      List<String>? tag;
      if (tagRaw is List && tagRaw.isNotEmpty) {
        tag = <String>[for (final Object? t in tagRaw) _str(t)];
      }
      final MemoryRecord corrected = MemoryRecord(
        id: existing.id,
        level: existing.level,
        type: type ?? existing.type,
        tag: tag ?? existing.tag,
        version: existing.version, // put(asCorrection) 会 +1
        title: body.containsKey('title') ? _str(body['title']) : existing.title,
        content: body.containsKey('content') ? _str(body['content']) : existing.content,
        importance: _numOr(body['importance'], existing.importance, 0, 1) ?? existing.importance,
        confidence: _numOr(body['confidence'], existing.confidence, 0, 1) ?? existing.confidence,
        relevance: _numOr(body['relevance'], existing.relevance, 0, 1) ?? existing.relevance,
        source: existing.source,
        createdAt: existing.createdAt,
        updatedAt: DateTime.now().millisecondsSinceEpoch,
        lastDecayAt: existing.lastDecayAt,
        keywords: body['keywords'] is List
            ? <String>[for (final Object? k in body['keywords'] as List) _str(k)]
            : existing.keywords,
        recallConditions: existing.recallConditions,
        embedding: body['embedding'] is List
            ? <double>[
                for (final Object? v in body['embedding'] as List)
                  (v is num) ? v.toDouble() : 0.0,
              ]
            : existing.embedding,
        status: existing.status,
        needsReview: existing.needsReview,
      );
      final MemoryRecord written =
          await db.put(corrected, asCorrection: true);
      return _json(200, <String, dynamic>{
        'ok': true,
        'record': written.toJson(),
        'score': written.score(cfg),
      });
    }
    if (method == 'DELETE') {
      final bool ok = await db.archive(memoryId, reason: _str(body['reason']));
      if (!ok) return _err(404, 'memory_not_found', '记忆不存在：$memoryId');
      return _json(200, <String, dynamic>{'ok': true, 'archived': memoryId});
    }
    if (method == 'GET') {
      final MemoryRecord? record = await db.get(memoryId);
      if (record == null) return _err(404, 'memory_not_found', '记忆不存在：$memoryId');
      return _json(200, <String, dynamic>{
        'ok': true,
        'record': record.toJson(),
        'score': record.score(await db.readConfig()),
      });
    }
    return _err(405, 'method_not_allowed', '$method $path 不支持');
  }

  // ── 记忆配置（独立路径，避开 {memoryId} 占位符冲突）────────────────────
  if (_matches(agentMemoryConfigPattern, path)) {
    if (method == 'GET') {
      final MemoryConfig cfg = await db.readConfig();
      return _json(200, <String, dynamic>{
        'ok': true,
        'config': cfg.toJson(),
        'defaults': const MemoryConfig().toJson(),
      });
    }
    if (method == 'PATCH') {
      // 合并：以现有配置为底，body 里出现的键覆盖（支持部分更新 / 恢复默认）。
      final MemoryConfig current = await db.readConfig();
      final Map<String, dynamic> merged =
          Map<String, dynamic>.from(current.toJson());
      _deepMerge(merged, body);
      final MemoryConfig next = MemoryConfig.fromJson(merged);
      final String? error = next.validate();
      if (error != null) return _err(400, 'invalid_config', error);
      await db.writeConfig(next);
      return _json(200, <String, dynamic>{'ok': true, 'config': next.toJson()});
    }
    return _err(405, 'method_not_allowed', '$method $path 不支持');
  }

  // ── 管道状态（M3：库实况 + 上次 tick 摘要 + 降级 / 失败标记）─────────────
  if (_matches(agentMemoryPipelinePattern, path) && method == 'GET') {
    final List<MemoryRecord> all = await db.readAll();
    final List<MemoryRecord> archive = await db.readArchive();
    final MemoryConfig cfg = await db.readConfig();
    final Map<String, dynamic>? lastTick = await _readLastTick(db);
    return _json(200, <String, dynamic>{
      'ok': true,
      'stage': 'pipeline', // M3 已有异步管道引擎（触发时机见 M4）
      'ready': true,
      'counts': <String, dynamic>{
        'active': all.length,
        'archived': archive.length,
        'by_level': _byLevel(all),
      },
      'config': <String, dynamic>{
        'embedding_model': cfg.embeddingModel,
        'extract_llm_model': cfg.extractLlmModel,
        'top_n': <String, dynamic>{'L1': cfg.topNL1, 'L2': cfg.topNL2},
        'l0_budget_tokens': cfg.l0BudgetTokens,
      },
      'last_tick': ?lastTick,
      'corrupt_skipped': db.lastCorrupt.length,
    });
  }

  // ── 系统提示词快照查看器（M4：钉住字节 + 各段来源 + dirty 提示）──────────
  if (_matches(promptSnapshotPattern, path) && method == 'GET') {
    return _promptSnapshot(agentId, _str(params['sessionId']), dataDir);
  }

  // ── 检索（POST：M2 lexical，M3 接向量后走混合）──────────────────────────
  if (_matches(agentMemorySearchPattern, path) && method == 'POST') {
    final String q = _str(body['query']).toLowerCase();
    if (q.isEmpty) return _err(400, 'invalid_arguments', 'query 不能为空');
    final bool includeArchive = body['include_archive'] == true;
    final List<String> wantedLevels = _levelsFrom(body['levels']);
    final int topK = _intOr(body['top_k'], 20, 1, 200);
    final MemoryConfig cfg = await db.readConfig();

    final List<MemoryRecord> pool = <MemoryRecord>[
      ...await db.readAll(),
      if (includeArchive) ...await db.readArchive(),
    ];
    final List<_Scored> hits = <_Scored>[];
    for (final MemoryRecord r in pool) {
      if (wantedLevels.isNotEmpty && !wantedLevels.contains(r.level.name)) {
        continue;
      }
      final double lexical = _lexical(q, r);
      if (lexical <= 0) continue;
      final double score = r.score(cfg);
      hits.add(_Scored(r, lexical * 0.6 + score * 0.4));
    }
    hits.sort((_Scored a, _Scored b) => b.rank.compareTo(a.rank));
    return _json(200, <String, dynamic>{
      'ok': true,
      'mode': 'lexical', // M3 之后为 'hybrid' / 'vector'
      'query': q,
      'total': hits.length,
      'results': <Map<String, dynamic>>[
        for (final _Scored h in hits.take(topK))
          <String, dynamic>{
            'record': h.record.toJson(),
            'rank': double.parse(h.rank.toStringAsFixed(4)),
            'score': h.record.score(cfg),
          },
      ],
    });
  }

  // ── 列表 / 新建（GET / POST /memory）──────────────────────────────────
  if (_matches(agentMemoryPattern, path)) {
    if (method == 'GET') {
      final List<MemoryRecord> all = await db.readAll();
      final List<String> wantedLevels = _levelsFrom(query['level'] ?? query['levels']);
      final String statusFilter = _str(query['status']);
      final List<MemoryRecord> filtered = <MemoryRecord>[
        for (final MemoryRecord r in all)
          if ((wantedLevels.isEmpty || wantedLevels.contains(r.level.name)) &&
              (statusFilter.isEmpty || r.status.name == statusFilter))
            r,
      ];
      final MemoryConfig cfg = await db.readConfig();
      filtered.sort((MemoryRecord a, MemoryRecord b) =>
          b.score(cfg).compareTo(a.score(cfg)));
      return _json(200, <String, dynamic>{
        'ok': true,
        'agent_id': agentId,
        'total': filtered.length,
        'corrupt_skipped': db.lastCorrupt.length,
        'records': <Map<String, dynamic>>[
          for (final MemoryRecord r in filtered)
            <String, dynamic>{
              'record': r.toJson(),
              'score': double.parse(r.score(cfg).toStringAsFixed(4)),
            },
        ],
      });
    }
    if (method == 'POST') {
      final MemoryConfig cfg = await db.readConfig();
      final String? invalid = _validateNew(body);
      if (invalid != null) return _err(400, 'invalid_arguments', invalid);
      final int now = DateTime.now().millisecondsSinceEpoch;
      final MemoryRecord record = MemoryRecord(
        id: _str(body['id']).isNotEmpty
            ? _str(body['id'])
            : 'mem_${now}_${(math.Random().nextInt(0xFFFFFF)).toRadixString(16)}',
        level: _levelFrom(_str(body['level'])) ?? MemoryLevel.l2,
        type: _typeFrom(body['type'] as String?) ?? MemoryType.fact,
        tag: _stringList(body['tag']) ?? const <String>['manual'],
        version: 1,
        title: _str(body['title']),
        content: _str(body['content']),
        importance: _unit(body['importance'], 0.5),
        confidence: _unit(body['confidence'], cfg.confidenceDefault),
        relevance: _unit(body['relevance'], 0.5),
        source: <MemorySource>[
          MemorySource(sessionId: _str(body['session_id']).isEmpty ? 'manual' : _str(body['session_id']),
              score: _unit(body['importance'], 0.5), at: now),
        ],
        createdAt: now,
        updatedAt: now,
        keywords: _stringList(body['keywords']) ?? const <String>[],
        recallConditions: _stringList(body['recall_conditions']) ?? const <String>[],
        embedding: body['embedding'] is List
            ? <double>[
                for (final Object? v in body['embedding'] as List)
                  (v is num) ? v.toDouble() : 0.0,
              ]
            : null,
      );
      final MemoryRecord written = await db.put(record);
      return _json(200, <String, dynamic>{
        'ok': true,
        'record': written.toJson(),
        'score': written.score(cfg),
      });
    }
    return _err(405, 'method_not_allowed', '$method $path 不支持');
  }

  return null;
}

// ── 小工具 ───────────────────────────────────────────────────────────────

/// 系统提示词快照查看器（D3：只读）。
///
/// 返回：
/// - `system_prompt`：会话**钉住的那串字节**（真正发给模型的那份），空 = 还没钉过；
/// - `sections`：按已知章节标题反推的各段来源与字符数（供用户看清"黑箱"里有什么）；
/// - `dirty_sources`：来源已变但快照未重建的段（改了记忆 / 提示词），提示开新会话或压缩；
/// - `next_rebuild_hint`：一句话告诉用户怎么让改动生效。
///
/// **只读**：不支持 PATCH（编辑走"自己的提示词源"与记忆管理页）。
Future<MemoryReply> _promptSnapshot(
  String agentId,
  String sessionId,
  String dataDir,
) async {
  // 读会话钉住的系统提示词（经 store；session 不存在时为空），并用**同一个
  // runtime、同一套 token 口径**算"如果现在重建会是什么样"——否则查看器与真实
  // 注入各算一套，dirty 会恒报或漏报。
  String pinned = '';
  int pinnedAt = 0;
  String currentMemorySection = '';
  try {
    final AgentRuntime runtime = AgentRuntime.forDataDir(dataDir);
    final CoreSession? session = runtime.store.session(agentId, sessionId);
    pinned = session?.systemPromptPinned ?? '';
    pinnedAt = session?.systemPromptPinnedAt ?? 0;
    currentMemorySection = await runtime.refreshMemorySection(agentId);
  } catch (_) {
    // store 不可用：仍回空快照，不阻断查看器。
  }

  final List<Map<String, dynamic>> sections =
      splitPromptSections(pinned);

  final List<String> dirty = <String>[];
  if (pinned.isNotEmpty) {
    // 记忆段是否已变：从钉住值里**同口径提取**该段再比对（不是 contains——
    // 段变短或为空时会误判）。
    final String pinnedMemory = memorySectionOfPrompt(pinned);
    if (pinnedMemory != currentMemorySection.trim()) {
      dirty.add(currentMemorySection.trim().isEmpty
          ? '记忆（快照里已有记忆段，但当前记忆为空）'
          : '记忆（当前记忆段与快照不一致，可能已更新）');
    }
  }

  return _json(200, <String, dynamic>{
    'ok': true,
    'ready': true,
    'agent_id': agentId,
    'session_id': sessionId.isEmpty ? 'session_default' : sessionId,
    'system_prompt': pinned,
    'chars': pinned.length,
    'pinned_at': pinnedAt > 0
        ? DateTime.fromMillisecondsSinceEpoch(pinnedAt).toIso8601String()
        : '',
    'sections': sections,
    'dirty_sources': dirty,
    'next_rebuild_hint': pinned.isEmpty
        ? '本会话还没钉过快照：发出第一条消息时生成。'
        : '改了提示词 / 记忆后不会自动生效——开新会话或压缩一次才会重建。',
  });
}

/// 读 pipeline.log 最后一行（上次 tick 的计数）；无文件 / 坏行返回 null。
Future<Map<String, dynamic>?> _readLastTick(MemoryDb db) async {
  try {
    final String text = await File(db.pipelineLogPath).readAsString();
    final List<String> lines =
        text.split('\n').where((String l) => l.trim().isNotEmpty).toList();
    if (lines.isEmpty) return null;
    final String last = lines.last;
    // 行格式：`<ISO8601> <json> <key>`；取第一个空格后到最后一个空格前的 JSON。
    final int firstSpace = last.indexOf(' ');
    final int lastSpace = last.lastIndexOf(' ');
    if (firstSpace < 0 || lastSpace <= firstSpace) return null;
    final String jsonPart = last.substring(firstSpace + 1, lastSpace).trim();
    final Object? decoded = jsonDecode(jsonPart);
    if (decoded is! Map) return null;
    return <String, dynamic>{
      'at': last.substring(0, firstSpace),
      'counts': Map<String, dynamic>.from(decoded),
    };
  } catch (_) {
    return null;
  }
}

String? _validateNew(Map<String, dynamic> body) {
  if (_str(body['title']).isEmpty && _str(body['content']).isEmpty) {
    return 'title / content 至少要有一个非空';
  }
  if (body.containsKey('type') && _typeFrom(body['type'] as String?) == null) {
    return 'type 非法：${body['type']}';
  }
  if (body.containsKey('level') && _levelFrom(_str(body['level'])) == null) {
    return 'level 非法：${body['level']}';
  }
  return null;
}

double _lexical(String q, MemoryRecord r) {
  final String hay = <String>[
    r.title,
    r.content,
    r.keywords.join(' '),
    r.recallConditions.join(' '),
    ...r.tag,
  ].join(' ').toLowerCase();
  if (hay.contains(q)) return 1.0;
  final List<String> terms = q.split(RegExp(r'\s+')).where((String s) => s.isNotEmpty).toList();
  if (terms.isEmpty) return 0;
  int matched = 0;
  for (final String t in terms) {
    if (hay.contains(t)) matched++;
  }
  return matched / terms.length;
}

List<String> _levelsFrom(Object? raw) {
  if (raw is String) {
    final MemoryLevel? l = _levelFrom(raw);
    return l == null ? <String>[] : <String>[l.name];
  }
  if (raw is List) {
    return <String>[
      for (final Object? v in raw)
        if (_levelFrom(_str(v)) != null) _levelFrom(_str(v))!.name,
    ];
  }
  return <String>[];
}

MemoryLevel? _levelFrom(String raw) {
  for (final MemoryLevel l in MemoryLevel.values) {
    if (l.name == raw.toLowerCase()) return l;
  }
  return null;
}

MemoryType? _typeFrom(String? raw) {
  if (raw == null) return null;
  for (final MemoryType t in MemoryType.values) {
    if (t.name == raw) return t;
  }
  return null;
}

List<String>? _stringList(Object? raw) {
  if (raw is! List || raw.isEmpty) return null;
  return <String>[for (final Object? v in raw) _str(v)];
}

double _unit(Object? raw, double fallback) =>
    (raw is num && raw >= 0 && raw <= 1) ? raw.toDouble() : fallback;

int _intOr(Object? raw, int fallback, int min, int max) {
  if (raw is num && raw >= min) return math.min(raw.toInt(), max);
  return fallback;
}

double? _numOr(Object? raw, double fallback, num min, num max) =>
    (raw is num && raw >= min && raw <= max) ? raw.toDouble() : null;

Map<String, dynamic> _byLevel(List<MemoryRecord> records) {
  final Map<String, int> counts = <String, int>{
    for (final MemoryLevel l in MemoryLevel.values) l.name: 0,
  };
  for (final MemoryRecord r in records) {
    counts[r.level.name] = (counts[r.level.name] ?? 0) + 1;
  }
  return counts;
}

void _deepMerge(Map<String, dynamic> base, Map<String, dynamic> patch) {
  patch.forEach((String key, dynamic value) {
    if (value is Map && base[key] is Map) {
      _deepMerge((base[key] as Map).cast<String, dynamic>(), value.cast<String, dynamic>());
    } else {
      base[key] = value;
    }
  });
}

class _Scored {
  const _Scored(this.record, this.rank);
  final MemoryRecord record;
  final double rank;
}
