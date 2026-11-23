import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../util/json_time.dart';
import 'atomic_file.dart';
import 'tree_paths.dart';
import 'write_queue.dart';

/// 快照重建原因（`prompts.jsonl` 的 `reason` 字段）。
///
/// 只作回溯分类用：`initial` 初次钉住、`compact` 压缩后重建、
/// `handover` 交接重置后重建、`manual_rebuild` 显式重建、`relay` 中转点改写后的
/// 实发字节（可选，默认不记）、`legacy` 老会话首次补档。
abstract final class PromptSnapshotReason {
  static const String initial = 'initial';
  static const String compact = 'compact';
  static const String handover = 'handover';
  static const String manualRebuild = 'manual_rebuild';
  static const String relay = 'relay';
  static const String legacy = 'legacy';

  static const List<String> all = <String>[
    initial,
    compact,
    handover,
    manualRebuild,
    relay,
    legacy,
  ];
}

/// 一条系统提示词快照（`prompts.jsonl` 的一行）。
///
/// `system_prompt` 是**钉住值**；`compaction_summary` 是当时的压缩摘要；
/// [effectiveSystem] 是“提示词 + 摘要”按展示口径拼起来的完整内容，供回溯与
/// 右侧面板显示——它**不改变实发结构**（实发仍是提示词与摘要两条 system 消息）。
class PromptSnapshot {
  const PromptSnapshot({
    required this.version,
    required this.at,
    required this.reason,
    required this.modelId,
    required this.systemPrompt,
    required this.compactionSummary,
    required this.effectiveSystem,
    required this.watermark,
    required this.relayContext,
    required this.sha256,
  });

  /// 从 1 起的稳定版本号（同一会话内单调递增）。
  final int version;

  /// 写入时刻（本机时区）。
  final DateTime at;

  /// 重建原因，取值见 [PromptSnapshotReason]。
  final String reason;

  /// 当时的模型 id（成员级覆盖之前，与 `CoreAgent.modelId` 同口径）。
  final String modelId;

  /// 钉住的系统提示词原文。
  final String systemPrompt;

  /// 当时的压缩摘要（内置路径；中转站路径通常为空）。
  final String compactionSummary;

  /// 展示投影：提示词 + 摘要（空段不产生多余空行）。
  final String effectiveSystem;

  /// 当时的水位线（`compactedMessageCount`）。
  final int watermark;

  /// 该会话权威是否在中转站列表上（`compacted_context` 非空）。
  final bool relayContext;

  /// [effectiveSystem] 的 sha256（相邻去重用）。
  final String sha256;

  int get chars => effectiveSystem.length;

  /// 落盘形态（字段表即契约）。
  Map<String, dynamic> toJson() => <String, dynamic>{
    'version': version,
    'at': JsonTime.encode(at.millisecondsSinceEpoch),
    'reason': reason,
    'model_id': modelId,
    'system_prompt': systemPrompt,
    'compaction_summary': compactionSummary,
    'effective_system': effectiveSystem,
    'watermark': watermark,
    'relay_context': relayContext,
    'chars': chars,
    'sha256': sha256,
  };

  /// 列表形态（不带正文，供 `history` 元数据）。
  Map<String, dynamic> toMetaJson() => <String, dynamic>{
    'version': version,
    'at': JsonTime.encode(at.millisecondsSinceEpoch),
    'reason': reason,
    'model_id': modelId,
    'watermark': watermark,
    'relay_context': relayContext,
    'chars': chars,
    'sha256': sha256,
  };

  /// 从一行还原；结构不对返回 null（调用方跳过并计数，绝不整份读崩）。
  static PromptSnapshot? tryFromJson(Object? raw) {
    if (raw is! Map) return null;
    final int? version = _asInt(raw['version']);
    final int? at = JsonTime.decode(raw['at']);
    final String reason = '${raw['reason'] ?? ''}'.trim();
    final String effective = '${raw['effective_system'] ?? ''}';
    if (version == null || version <= 0 || at == null || reason.isEmpty) {
      return null;
    }
    final String sha = '${raw['sha256'] ?? ''}'.trim();
    return PromptSnapshot(
      version: version,
      at: DateTime.fromMillisecondsSinceEpoch(at),
      reason: reason,
      modelId: '${raw['model_id'] ?? ''}',
      systemPrompt: '${raw['system_prompt'] ?? ''}',
      compactionSummary: '${raw['compaction_summary'] ?? ''}',
      effectiveSystem: effective,
      watermark: _asInt(raw['watermark']) ?? 0,
      relayContext: raw['relay_context'] == true,
      // 老数据 / 手改缺 sha 时按正文现算（去重与校验都还能工作）
      sha256: sha.isNotEmpty ? sha : snapshotSha256(effective),
    );
  }

  static int? _asInt(Object? value) {
    if (value is int) return value;
    if (value is num) return value.toInt();
    if (value is String) return int.tryParse(value.trim());
    return null;
  }
}

/// 展示投影的固定拼法：提示词在前、摘要在后。
///
/// 与引擎发请求时的“两条 system 消息”等价，只是合成一段文本便于人读。
String snapshotEffectiveSystem(String systemPrompt, String summary) {
  final String prompt = systemPrompt.trimRight();
  final String body = summary.trim();
  if (prompt.isEmpty) return body;
  if (body.isEmpty) return prompt;
  return '$prompt\n\n$body';
}

/// [effectiveSystem] 的 sha256（小写十六进制）。
String snapshotSha256(String effectiveSystem) =>
    sha256.convert(utf8.encode(effectiveSystem)).toString();

/// 某会话的快照读取结果。
class PromptSnapshotHistory {
  const PromptSnapshotHistory(this.snapshots, this.skipped);

  /// 解析成功的快照（保持文件顺序：早 → 晚）。
  final List<PromptSnapshot> snapshots;

  /// 无法解析而被跳过的行数（坏行 / 手改坏 / 旧版本未知字段）。
  final int skipped;

  bool get isEmpty => snapshots.isEmpty;
  bool get isNotEmpty => snapshots.isNotEmpty;
  int get length => snapshots.length;

  /// 最新一条（没有则 null）。
  PromptSnapshot? get latest => snapshots.isEmpty ? null : snapshots.last;

  /// 按版本号取（不存在返回 null）。
  PromptSnapshot? byVersion(int version) {
    for (final PromptSnapshot snapshot in snapshots) {
      if (snapshot.version == version) return snapshot;
    }
    return null;
  }
}

/// **系统提示词快照留档器**：追加写到
/// `<数据根>/data/<agent>/<session>/prompts.jsonl`。
///
/// 设计口径：
/// - 与 `UsageLog` 同一写语义（`WriteQueue` 每路径串行 + `AtomicFile.appendLine`）；
/// - **相邻去重**：`effective_system` 的 sha256 与上一条相同 ⇒ 不追加；
/// - 读路径容错：坏行跳过并计数，文件不存在 = 空历史；
/// - 不参与任何模型请求装配，写失败只记日志。
class PromptSnapshotLog {
  PromptSnapshotLog(this.paths, {WriteQueue? queue, this.log})
    : _queue = queue ?? WriteQueue();

  /// 路径布局（数据根）。
  final TreePaths paths;

  /// 可读日志（路径非法 / 写失败等）；核心进程接到 stderr。
  final void Function(String message)? log;

  final WriteQueue _queue;

  /// 每会话的“最后一条”（sha + version），用于相邻去重与版本号递增。
  final Map<String, ({String sha256, int version})> _last =
      <String, ({String sha256, int version})>{};

  /// 正在从盘上补读“最后一条”的任务（防并发重复读）。
  final Map<String, Future<void>> _hydrating = <String, Future<void>>{};

  /// 记一条快照；返回写入的版本号（0 = 内容未变 / 路径非法 / 写失败）。
  ///
  /// 调用方不需要等待落盘（write-behind）；关停时必须 [flush]。
  Future<int> record({
    required String agentId,
    required String sessionId,
    required String reason,
    required String modelId,
    required String systemPrompt,
    required String summary,
    required int watermark,
    bool relayContext = false,
    DateTime? at,
  }) async {
    final String effective = snapshotEffectiveSystem(systemPrompt, summary);
    final String sha = snapshotSha256(effective);
    final String path;
    try {
      path = paths.promptSnapshotsFile(agentId, sessionId);
    } catch (error) {
      log?.call('提示词快照落盘跳过（路径非法，$agentId/$sessionId）：$error');
      return 0;
    }
    final String key = '$agentId::$sessionId';
    await _ensureLoaded(key, path, agentId, sessionId);
    final ({String sha256, int version})? last = _last[key];
    if (last != null && last.sha256 == sha) return 0;
    final int version = (last?.version ?? 0) + 1;
    final PromptSnapshot snapshot = PromptSnapshot(
      version: version,
      at: at ?? DateTime.now(),
      reason: reason,
      modelId: modelId,
      systemPrompt: systemPrompt,
      compactionSummary: summary,
      effectiveSystem: effective,
      watermark: watermark,
      relayContext: relayContext,
      sha256: sha,
    );
    _last[key] = (sha256: sha, version: version);
    final String line = jsonEncode(snapshot.toJson());
    _queue.enqueue(path, () => AtomicFile.appendLine(path, line));
    return version;
  }

  /// 等待全部在途写入（关停与测试必须调用）。
  Future<void> flush() => _queue.flush();

  /// 最近一次落盘错误（不抛出；由调用方决定要不要报）。
  Object? get lastError => _queue.lastError;

  Future<void> _ensureLoaded(
    String key,
    String path,
    String agentId,
    String sessionId,
  ) async {
    if (_last.containsKey(key)) return;
    final Future<void>? existing = _hydrating[key];
    if (existing != null) {
      await existing;
      return;
    }
    final Future<void> loading = () async {
      final PromptSnapshotHistory history = await read(
        paths,
        agentId,
        sessionId,
      );
      final PromptSnapshot? latest = history.latest;
      _last[key] = latest == null
          ? (sha256: '', version: 0)
          : (sha256: latest.sha256, version: latest.version);
    }();
    _hydrating[key] = loading;
    try {
      await loading;
    } finally {
      _hydrating.remove(key);
    }
  }

  /// 读某会话的全部快照（容错跳过坏行；文件不存在 = 空历史）。
  static Future<PromptSnapshotHistory> read(
    TreePaths paths,
    String agentId,
    String sessionId,
  ) async {
    final String path;
    try {
      path = paths.promptSnapshotsFile(agentId, sessionId);
    } catch (_) {
      return const PromptSnapshotHistory(<PromptSnapshot>[], 0);
    }
    final String? text = await AtomicFile.readStringOrNull(path);
    if (text == null || text.trim().isEmpty) {
      return const PromptSnapshotHistory(<PromptSnapshot>[], 0);
    }
    final JsonlReadResult json = AtomicFile.decodeJsonl(text);
    final List<PromptSnapshot> snapshots = <PromptSnapshot>[];
    int skipped = json.skipped;
    for (final Map<String, dynamic> record in json.records) {
      final PromptSnapshot? snapshot = PromptSnapshot.tryFromJson(record);
      if (snapshot == null) {
        skipped++;
        continue;
      }
      snapshots.add(snapshot);
    }
    return PromptSnapshotHistory(snapshots, skipped);
  }
}
