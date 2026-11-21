/// 旧记忆文件一次性迁移（AGENT-MEM D2）：把工作空间 `.self/memory.md` 的 `##` 章节
/// 导入数据根的分级库（作为 L2 条目），写 `migrated.json` 标记，幂等。
///
/// 口径（方案 §4.3）：
/// - 通过注入的 [readMemoryFile] 读取（与 WorkspaceIO 同形，本机 / SSH 都能覆盖）；
///   **读不到就跳过并记日志**，不阻塞启动（SSH agent 的旧文件可能在远端够不着）。
/// - 每条 `## 标题` 一节 → 一个 L2 条目：`tag=['migrated']`、`type=fact`、`version=1`、
///   importance/confidence 取默认 0.5、source 记一条 `session_id='migrated'` 的来源。
/// - 原文件**保留不删**（可回溯）；重复调用因 migrated.json 标记而幂等。
/// - 系统提示词文件：agent yaml 的 `system_prompt` 仍是"自己的提示词源"，不动；
///   若 `.self/system_prompt.md` 内容与它不同，落一份 `legacy_system_prompt.md.bak`，不注入。
library;

import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import '../agent/private_paths.dart';
import '../store/atomic_file.dart';
import 'memory_config.dart';
import 'memory_db.dart';
import 'memory_record.dart';

/// 迁移结果（供日志 / REST 回包）。
class MemoryMigrationResult {
 const MemoryMigrationResult({
    this.skipped = false,
    this.entries = 0,
    this.reason = '',
    this.legacyBackup = '',
  });

  final bool skipped;
  final int entries;
  final String reason;
  final String legacyBackup;

  Map<String, dynamic> toJson() => <String, dynamic>{
        'skipped': skipped,
        'entries': entries,
        'reason': reason,
        if (legacyBackup.isNotEmpty) 'legacy_backup': legacyBackup,
      };
}

/// 读工作空间里某个相对路径的文本;不存在 / 读不到抛异常。
typedef MemoryFileReader = Future<String> Function(String relativePath);

/// 旧 `.self/memory.md` → 分级库的一次性迁移器。
class MemoryMigrator {
  const MemoryMigrator({
    required this.readFile,
    this.log,
    this.clock,
  });

  final MemoryFileReader readFile;
  final void Function(String message)? log;
  final int Function()? clock;

  int get _now => clock != null ? clock!() : DateTime.now().millisecondsSinceEpoch;

  /// 对某 agent 执行迁移；幂等（已有标记则跳过）。
  Future<MemoryMigrationResult> migrate(
    MemoryDb db,
    String agentId, {
    String systemPromptFromYaml = '',
  }) async {
    if (await db.isMigrated()) {
      return const MemoryMigrationResult(skipped: true, reason: '已迁移（migrated.json 存在）');
    }

    final String memoryPath = '${privateSelfDir(agentId)}/memory.md';
    final String text;
    try {
      text = await readFile(memoryPath);
    } catch (error) {
      // 工作空间不可用 / 旧文件不存在：跳过，不阻塞。
      await _mark(db, agentId, 0, 'old_file_unavailable', '');
      log?.call('记忆迁移：读不到旧文件（$memoryPath）：$error，跳过');
      return MemoryMigrationResult(skipped: true, reason: '旧文件不可用：$error');
    }

    final List<_Section> sections = _splitSections(text);
    int written = 0;
    for (final _Section section in sections) {
      final MemoryRecord record = MemoryRecord(
        id: 'mig_${_sha256('$agentId|${section.title}|${section.body}').substring(0, 16)}',
        level: MemoryLevel.l2,
        type: MemoryType.fact,
        tag: const <String>['migrated'],
        version: 1,
        title: section.title.isEmpty ? '旧记忆' : section.title,
        content: section.body,
        importance: 0.5,
        confidence: 0.5,
        source: <MemorySource>[
          MemorySource(sessionId: 'migrated', score: 0.5, at: _now),
        ],
        createdAt: _now,
        updatedAt: _now,
      );
      try {
        await db.put(record);
        written++;
      } catch (error) {
        log?.call('记忆迁移：写入第 ${written + 1} 条失败：${section.title}：$error');
      }
    }

    // 系统提示词文件：与 yaml 不同则备份为 legacy，不注入。
    String legacyBackup = '';
    try {
      final String fileText = await readFile('${privateSelfDir(agentId)}/system_prompt.md');
      if (fileText.trim().isNotEmpty && fileText.trim() != systemPromptFromYaml.trim()) {
        final String backupPath = p.join(db.dir, 'legacy_system_prompt.md.bak');
        await AtomicFile.writeStringAtomic(backupPath, fileText);
        legacyBackup = backupPath;
      }
    } catch (_) {
      // 没有旧系统提示词文件：正常，不记错。
    }

    await _mark(db, agentId, written, 'ok', legacyBackup);
    log?.call('记忆迁移完成（$agentId）：导入 $written 条，旧文件保留');
    return MemoryMigrationResult(
      entries: written,
      reason: sections.isEmpty ? '旧文件无 ## 章节' : '',
      legacyBackup: legacyBackup,
    );
  }

  Future<void> _mark(
    MemoryDb db,
    String agentId,
    int entries,
    String status,
    String legacyBackup,
  ) async {
    await db.markMigrated(<String, dynamic>{
      'agent_id': agentId,
      'entries': entries,
      'status': status,
      'at': _now,
      if (legacyBackup.isNotEmpty) 'legacy_backup': legacyBackup,
    });
  }

  /// 按 `## 标题` 切章节；无标题时整段作为一节。丢弃 `<!-- memory-id: ... -->` 注释行。
  static List<_Section> _splitSections(String text) {
    final List<_Section> sections = <_Section>[];
    final RegExp header = RegExp(r'^##\s+(.+)$', multiLine: true);
    final List<Match> matches = header.allMatches(text).toList();
    if (matches.isEmpty) {
      final String body = _clean(text);
      if (body.isNotEmpty) sections.add(_Section('', body));
      return sections;
    }
    // 第一个 title 之前的序言单独成节（若有内容）。
    final String leading = _clean(text.substring(0, matches.first.start));
    if (leading.isNotEmpty) sections.add(_Section('', leading));
    for (int i = 0; i < matches.length; i++) {
      final String title = matches[i].group(1)!.trim();
      final int start = matches[i].end;
      final int end = i + 1 < matches.length ? matches[i + 1].start : text.length;
      final String body = _clean(text.substring(start, end));
      if (body.isNotEmpty) sections.add(_Section(title, body));
    }
    return sections;
  }

  /// 去掉 markdown 标题行、memory-id 注释与"- 来源:"行，压缩空白。
  ///
  /// 标题行要一并去掉：`# 记忆` 这类文件头不是一条记忆（曾因此多导一条空记忆）。
  static String _clean(String text) => text
      .replaceAll(RegExp(r'<!--\s*memory-id:[^>]*-->'), '')
      .replaceAll(RegExp(r'^\s*#{1,6}\s+.*$', multiLine: true), '')
      .replaceAll(RegExp(r'^\s*-\s*来源:.*$', multiLine: true), '')
      .trim();

  static String _sha256(String text) =>
      sha256.convert(utf8.encode(text)).toString();
}

class _Section {
  const _Section(this.title, this.body);
  final String title;
  final String body;
}
