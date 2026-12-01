/// 分级记忆库（AGENT-MEM M1）：每 agent 一库，Sembast 纯 Dart。
/// `<dataRoot>/memory/<agent_id>/records.semdb` + 同目录 `config.json` + `pipeline.log`。
///
/// 不变量：
/// - key = 记忆 id（string），value = [MemoryRecord.toJson]；**每 agent 一库**（与会话库同形），
///   崩溃模型 = Sembast 追加日志 + 检查点，硬杀最多丢末条。
/// - version 只由本层自增：[put] 遇到同 id 的 active 条目 ⇒ 旧条目先落 archive store
///   （新 key `<id>::v<version>::<millis>`），再写 version+1 的新条目；一次事务完成。
/// - [readAll] 遇到损坏条目（[MemoryRecord.tryFromJson] 返回 null）⇒ 跳过并累积到
///   [lastCorrupt]，由调用方记日志，不静默丢弃（红线）。
/// - config.json 读写走同一句柄：读容忍（[MemoryConfig.decode]）、写原子（AtomicFile）。
library;

import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:sembast/sembast_io.dart';

import '../store/atomic_file.dart';
import '../store/tree_paths.dart';
import 'memory_config.dart';
import 'memory_record.dart';

/// 记忆库（每 agent 一个实例，经 [MemoryDbRegistry.open] 获取）。
class MemoryDb {
  MemoryDb(this.database, this.dir, this.agentId)
      : _records = StoreRef<String, Map<String, Object?>>(storeRecords),
        _archive = StoreRef<String, Map<String, Object?>>(storeArchive);

  static const String storeRecords = 'records';
  static const String storeArchive = 'archive';

  final Database database;
  final String dir;
  final String agentId;
  final StoreRef<String, Map<String, Object?>> _records;
  final StoreRef<String, Map<String, Object?>> _archive;

  /// 本次 [readAll] 跳过的损坏条目原始 JSON（供调用方记日志）。
  List<String> lastCorrupt = <String>[];

  String get configPath => p.join(dir, 'config.json');
  String get pipelineLogPath => p.join(dir, 'pipeline.log');
  String get migratedMarkerPath => p.join(dir, 'migrated.json');

  // ── 配置 ────────────────────────────────────────────────────────────

  Future<MemoryConfig> readConfig() async {
    try {
      final String text = await File(configPath).readAsString();
      return MemoryConfig.decode(text);
    } catch (_) {
      return const MemoryConfig();
    }
  }

  Future<void> writeConfig(MemoryConfig config) =>
      AtomicFile.writeStringAtomic(configPath, jsonEncode(config.toJson()));

  // ── 读 ──────────────────────────────────────────────────────────────

  /// 读全部 active 条目（损坏的跳过并累积到 [lastCorrupt]）。
  Future<List<MemoryRecord>> readAll() async {
    final List<RecordSnapshot<String, Map<String, Object?>>> rows =
        await _records.find(database);
    final List<MemoryRecord> result = <MemoryRecord>[];
    final List<String> corrupt = <String>[];
    for (final RecordSnapshot<String, Map<String, Object?>> row in rows) {
      final Map<String, dynamic> json = Map<String, dynamic>.from(row.value);
      final MemoryRecord? record = MemoryRecord.tryFromJson(json);
      if (record == null) {
        corrupt.add(jsonEncode(json));
        continue;
      }
      result.add(record);
    }
    lastCorrupt = corrupt;
    return result;
  }

  /// 按 id 读单条（含 archived，供 UI 归档浏览 / recall include_archive）。
  ///
  /// archive 的 key 是 `<id>::v<version>::<millis>`，故按 `id::` 前缀取最新一条
  /// （版本修正可能留多条历史）。
  Future<MemoryRecord?> get(String id) async {
    final Map<String, Object?>? active = await _records.record(id).get(database);
    if (active != null) {
      return MemoryRecord.tryFromJson(Map<String, dynamic>.from(active));
    }
    final List<RecordSnapshot<String, Map<String, Object?>>> archived =
        await _archive.find(database);
    final RecordSnapshot<String, Map<String, Object?>>? hit = archived
        .where((RecordSnapshot<String, Map<String, Object?>> r) => r.key.startsWith('$id::'))
        .fold<RecordSnapshot<String, Map<String, Object?>>?>(
            null,
            (RecordSnapshot<String, Map<String, Object?>>? prev,
                    RecordSnapshot<String, Map<String, Object?>> cur) =>
                prev == null || cur.key.compareTo(prev.key) > 0 ? cur : prev);
    if (hit == null) return null;
    return MemoryRecord.tryFromJson(Map<String, dynamic>.from(hit.value));
  }

  /// 归档层条目（L4 / 被修正的旧 version）。
  Future<List<MemoryRecord>> readArchive() async {
    final List<RecordSnapshot<String, Map<String, Object?>>> rows =
        await _archive.find(database);
    return <MemoryRecord>[
      for (final RecordSnapshot<String, Map<String, Object?>> row in rows)
        if (MemoryRecord.tryFromJson(Map<String, dynamic>.from(row.value)) !=
            null)
          MemoryRecord.tryFromJson(Map<String, dynamic>.from(row.value))!,
    ];
  }

  // ── 写 ──────────────────────────────────────────────────────────────

  /// 新增 / 修正一条记忆（单事务）。
  ///
  /// - id 不存在 ⇒ 直接写（version 由调用方给，通常 1）；
  /// - id 已存在且 [asCorrection] = true ⇒ 旧条目进 archive，写 version+1 的新条目；
  /// - id 已存在且 [asCorrection] = false ⇒ 覆盖（version 保持）——用于迁移幂等刷新。
  Future<MemoryRecord> put(
    MemoryRecord record, {
    bool asCorrection = false,
  }) async {
    final String id = record.id.trim();
    if (id.isEmpty) {
      throw ArgumentError('memory id 不能为空');
    }
    return database.transaction<MemoryRecord>((Transaction txn) async {
      final Map<String, Object?>? old =
          await _records.record(id).get(txn);
      int nextVersion = record.version;
      if (old != null && asCorrection) {
        final MemoryRecord? oldRecord =
            MemoryRecord.tryFromJson(Map<String, dynamic>.from(old));
        nextVersion = (oldRecord?.version ?? record.version) + 1;
        final String archiveKey = '$id::v${oldRecord?.version ?? 0}::${record.updatedAt}';
        await _archive.record(archiveKey).put(txn, old);
      }
      final MemoryRecord toWrite = _withVersion(record, nextVersion);
      await _records.record(id).put(txn, toWrite.toJson());
      return toWrite;
    });
  }

  /// 把条目移入归档（逻辑删除，不硬删）。
  Future<bool> archive(String id, {String reason = ''}) async {
    return database.transaction<bool>((Transaction txn) async {
      final Map<String, Object?>? old = await _records.record(id).get(txn);
      if (old == null) return false;
      final MemoryRecord? record =
          MemoryRecord.tryFromJson(Map<String, dynamic>.from(old));
      if (record == null) return false;
      final MemoryRecord archived = MemoryRecord(
        id: record.id,
        level: MemoryLevel.l4,
        originalLevel: record.originalLevel ?? record.level,
        type: record.type,
        tag: record.tag,
        version: record.version,
        title: record.title,
        content: record.content,
        importance: record.importance,
        confidence: record.confidence,
        relevance: record.relevance,
        source: record.source,
        createdAt: record.createdAt,
        updatedAt: record.updatedAt,
        lastDecayAt: record.lastDecayAt,
        keywords: record.keywords,
        recallConditions: record.recallConditions,
        embeddings: record.embeddings,
        status: MemoryStatus.archived,
        needsReview: record.needsReview || reason.isNotEmpty,
        origins: record.origins,
      );
      await _archive.record('$id::v${record.version}::${record.updatedAt}').put(
        txn,
        archived.toJson(),
      );
      await _records.record(id).delete(txn);
      return true;
    });
  }

  /// 按 **记忆 id** 恢复最近一条归档（key 是 `<id>::v<version>::<millis>`，
  /// 调用方只拿得到 id）。找不到返回 null。
  Future<MemoryRecord?> restoreById(
    String id, {
    MemoryLevel? originalLevel,
  }) async {
    final List<RecordSnapshot<String, Map<String, Object?>>> rows =
        await _archive.find(database);
    RecordSnapshot<String, Map<String, Object?>>? best;
    for (final RecordSnapshot<String, Map<String, Object?>> row in rows) {
      if (row.key != id && !row.key.startsWith('$id::')) continue;
      if (best == null || row.key.compareTo(best.key) > 0) best = row;
    }
    if (best == null) return null;
    return restore(best.key, originalLevel: originalLevel);
  }

  /// 归档里恢复一条（回到 active store）。
  ///
  /// 层级顺序（D15）：调用方显式指定 > 归档里保存的 `original_level` > L2。
  Future<MemoryRecord?> restore(
    String archiveKey, {
    MemoryLevel? originalLevel,
  }) async {
    return database.transaction<MemoryRecord?>((Transaction txn) async {
      final Map<String, Object?>? value = await _archive.record(archiveKey).get(txn);
      if (value == null) return null;
      final MemoryRecord? record =
          MemoryRecord.tryFromJson(Map<String, dynamic>.from(value));
      if (record == null) return null;
      final MemoryLevel restoredLevel =
          originalLevel ?? record.originalLevel ?? MemoryLevel.l2;
      final MemoryRecord restored = MemoryRecord(
        id: record.id,
        level: restoredLevel,
        type: record.type,
        tag: record.tag,
        version: record.version,
        title: record.title,
        content: record.content,
        importance: record.importance,
        confidence: record.confidence,
        relevance: record.relevance,
        source: record.source,
        createdAt: record.createdAt,
        updatedAt: record.updatedAt,
        lastDecayAt: record.lastDecayAt,
        keywords: record.keywords,
        recallConditions: record.recallConditions,
        embeddings: record.embeddings,
        status: MemoryStatus.active,
        needsReview: record.needsReview,
        origins: record.origins,
      );
      await _records.record(restored.id).put(txn, restored.toJson());
      await _archive.record(archiveKey).delete(txn);
      return restored;
    });
  }

  // ── 迁移标记 ────────────────────────────────────────────────────────

  Future<bool> isMigrated() async {
    try {
      await File(migratedMarkerPath).readAsString();
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<void> markMigrated(Map<String, dynamic> info) =>
      AtomicFile.writeStringAtomic(migratedMarkerPath, jsonEncode(info));

  // ── 内部 ────────────────────────────────────────────────────────────

  static MemoryRecord _withVersion(MemoryRecord record, int version) =>
      MemoryRecord(
        id: record.id,
        level: record.level,
        type: record.type,
        tag: record.tag,
        version: version,
        title: record.title,
        content: record.content,
        importance: record.importance,
        confidence: record.confidence,
        relevance: record.relevance,
        source: record.source,
        createdAt: record.createdAt,
        updatedAt: record.updatedAt,
        lastDecayAt: record.lastDecayAt,
        keywords: record.keywords,
        recallConditions: record.recallConditions,
        embeddings: record.embeddings,
        originalLevel: record.originalLevel,
        status: record.status,
        needsReview: record.needsReview,
        origins: record.origins,
      );
}

/// 库句柄注册表：按 (dataRoot, agentId) 缓存，避免重复打开同一 semdb（Sembast 不允许
/// 同路径多写者）。测试可用 [openAt] 指定临时目录。
abstract final class MemoryDbRegistry {
  static final Map<String, Future<MemoryDb>> _open = <String, Future<MemoryDb>>{};

  static String dirFor(String dataRoot, String agentId) =>
      p.join(dataRoot, 'memory', agentId);

  static Future<MemoryDb> open(
    TreePaths paths,
    String agentId, {
    void Function(String message)? log,
  }) =>
      openAt(paths.root, agentId, log: log);

  static Future<MemoryDb> openAt(
    String dataRoot,
    String agentId, {
    void Function(String message)? log,
  }) {
    final String dir = dirFor(dataRoot, agentId);
    final Future<MemoryDb>? existing = _open[dir];
    if (existing != null) return existing;
    final Future<MemoryDb> future = _openDb(dir, agentId).then((MemoryDb db) async {
      await db.readAll();
      for (final String raw in db.lastCorrupt) {
        log?.call('跳过损坏的记忆条目（$agentId）：${raw.substring(0, raw.length.clamp(0, 120))}');
      }
      return db;
    });
    _open[dir] = future;
    return future;
  }

  static Future<MemoryDb> _openDb(String dir, String agentId) async {
    // ignore: discarded_futures
    await Directory(dir).create(recursive: true);
    final Database db = await databaseFactoryIo.openDatabase(p.join(dir, 'records.semdb'));
    return MemoryDb(db, dir, agentId);
  }

  /// 仅供测试清理缓存句柄（关闭数据库由测试自行 dispose）。
  static void forgetForTest(String dataRoot, String agentId) =>
      _open.remove(dirFor(dataRoot, agentId));
}
