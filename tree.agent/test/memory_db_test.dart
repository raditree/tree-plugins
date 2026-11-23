import 'dart:convert';
import 'dart:io';

import 'package:sembast/sembast_io.dart';
import 'package:test/test.dart';

import 'package:tree_agent_loop/src/memory/memory_config.dart';
import 'package:tree_agent_loop/src/memory/memory_db.dart';
import 'package:tree_agent_loop/src/memory/memory_migrator.dart';
import 'package:tree_agent_loop/src/memory/memory_record.dart';

MemoryRecord _record({
  String id = 'm1',
  int version = 1,
  String title = '标题',
  String content = '内容',
}) =>
    MemoryRecord(
      id: id,
      level: MemoryLevel.l2,
      type: MemoryType.fact,
      tag: const <String>['test'],
      version: version,
      title: title,
      content: content,
      importance: 0.8,
      confidence: 0.7,
      source: <MemorySource>[MemorySource(sessionId: 's1', score: 0.7)],
      createdAt: 1000,
      updatedAt: 1000,
    );

void main() {
  late Directory dir;
  late MemoryDb db;

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('memory_db_test_');
    db = await MemoryDbRegistry.openAt(dir.path, 'agent1');
  });

  tearDown(() async {
    MemoryDbRegistry.forgetForTest(dir.path, 'agent1');
    await db.database.close();
    if (dir.existsSync()) dir.deleteSync(recursive: true);
  });

  group('存储 CRUD + version 不变量', () {
    test('新增条目 version=1，读回一致', () async {
      final MemoryRecord w = await db.put(_record());
      expect(w.version, 1);
      final MemoryRecord? r = await db.get('m1');
      expect(r, isNotNull);
      expect(r!.title, '标题');
      expect(r.version, 1);
    });

    test('asCorrection 修正：旧 version 进 archive，新 version=2', () async {
      await db.put(_record(title: '旧标题'));
      final MemoryRecord corrected = await db.put(
        _record(title: '新标题'),
        asCorrection: true,
      );
      expect(corrected.version, 2);
      final MemoryRecord? active = await db.get('m1');
      expect(active!.title, '新标题');
      expect(active.version, 2);
      final List<MemoryRecord> archive = await db.readArchive();
      expect(archive.length, 1);
      expect(archive.first.title, '旧标题');
      expect(archive.first.version, 1);
    });

    test('归档后 active 消失、archive 可读、恢复回原层级', () async {
      await db.put(_record());
      expect(await db.archive('m1', reason: '测试'), isTrue);
      expect(await db.get('m1'), isNotNull); // get 含 archive
      expect((await db.readAll()).isEmpty, isTrue); // active store 空
      final List<MemoryRecord> archive = await db.readArchive();
      expect(archive.length, 1);
      expect(archive.first.status, MemoryStatus.archived);
      expect(archive.first.level, MemoryLevel.l4);
      expect(archive.first.originalLevel, MemoryLevel.l2); // D15
      final MemoryRecord? restored = await db.restoreById('m1');
      expect(restored, isNotNull);
      expect(restored!.level, MemoryLevel.l2);
      expect(restored.originalLevel, isNull);
    });

    test('L1 归档后恢复仍是 L1（D15）', () async {
      await db.put(MemoryRecord(
        id: 'l1',
        level: MemoryLevel.l1,
        type: MemoryType.fact,
        tag: const <String>['test'],
        version: 1,
        title: '长期',
        content: '内容',
        importance: 0.8,
        confidence: 0.7,
        source: <MemorySource>[MemorySource(sessionId: 's1', score: 0.7)],
        createdAt: 1000,
        updatedAt: 1000,
      ));
      expect(await db.archive('l1'), isTrue);
      final MemoryRecord? restored = await db.restoreById('l1');
      expect(restored, isNotNull);
      expect(restored!.level, MemoryLevel.l1);
    });

    test('空 id 写入抛错（不留静默失败）', () async {
      expect(db.put(_record(id: '  ')), throwsArgumentError);
    });
  });

  group('config.json 读写', () {
    test('默认读回 = 拍板值', () async {
      final MemoryConfig c = await db.readConfig();
      expect(c.l0Threshold, 0.6);
      expect(c.l0BudgetTokens, 4000);
    });

    test('写后读回 round-trip', () async {
      await db.writeConfig(const MemoryConfig(l0Threshold: 0.75, topNL2: 7));
      final MemoryConfig c = await db.readConfig();
      expect(c.l0Threshold, 0.75);
      expect(c.topNL2, 7);
    });

    test('损坏 config.json 回默认不抛', () async {
      await File(db.configPath).writeAsString('{broken');
      final MemoryConfig c = await db.readConfig();
      expect(c.l0Threshold, 0.6);
    });
  });

  group('损坏条目读取跳过 + 记日志', () {
    test('往库里塞一条非法条目，readAll 跳过并累积 lastCorrupt', () async {
      // 直接写一条缺 tag 的损坏记录到 records store。
      final store = StoreRef<String, Map<String, Object?>>(MemoryDb.storeRecords);
      await store.record('bad').put(db.database, <String, Object?>{
        'id': 'bad',
        'level': 'l2',
        'version': 1,
        'title': '坏条目',
      });
      await db.put(_record());
      final List<MemoryRecord> all = await db.readAll();
      expect(all.length, 1);
      expect(all.first.id, 'm1');
      expect(db.lastCorrupt.length, 1);
      expect(db.lastCorrupt.first, contains('坏条目'));
    });
  });

  group('旧记忆迁移（D2：幂等 + 备份 + 保留原文件）', () {
    test('按 ## 章节导入为 L2，写 migrated.json，重复调用跳过', () async {
      final oldText = '''
# 记忆

## 用户偏好
<!-- memory-id: abc -->
- 来源: chat
喜欢深色主题

## 项目约定
用 dart 不用 js
''';
      final MemoryMigrator migrator = MemoryMigrator(
        readFile: (String path) async {
          expect(path, endsWith('/memory.md'));
          return oldText;
        },
        clock: () => 5000,
      );
      final MemoryMigrationResult first = await migrator.migrate(db, 'agent1');
      expect(first.skipped, isFalse);
      expect(first.entries, 2);
      expect((await db.readAll()).length, 2);
      expect(await db.isMigrated(), isTrue);
      final Map<String, dynamic> marker =
          jsonDecode(await File(db.migratedMarkerPath).readAsString()) as Map<String, dynamic>;
      expect(marker['status'], 'ok');
      expect(marker['entries'], 2);

      // 第二次：跳过，条目不重复。
      final MemoryMigrationResult second = await migrator.migrate(db, 'agent1');
      expect(second.skipped, isTrue);
      expect((await db.readAll()).length, 2);
    });

    test('旧文件读不到：跳过并标记，不抛、不阻塞', () async {
      final List<String> logs = <String>[];
      final MemoryMigrator migrator = MemoryMigrator(
        readFile: (String path) async => throw StateError('file missing'),
        log: logs.add,
        clock: () => 5000,
      );
      final MemoryMigrationResult result = await migrator.migrate(db, 'agent1');
      expect(result.skipped, isTrue);
      expect(result.reason, contains('旧文件不可用'));
      expect(logs.join(), contains('读不到旧文件'));
      expect(await db.isMigrated(), isTrue); // 也写标记，避免每次启动重试
    });

    test('system_prompt.md 与 yaml 不同 → 落 legacy 备份，不注入记忆', () async {
      final MemoryMigrator migrator = MemoryMigrator(
        readFile: (String path) async {
          if (path.endsWith('/memory.md')) return '## 一条\n内容';
          if (path.endsWith('/system_prompt.md')) return '文件里的旧提示词';
          return '';
        },
        clock: () => 5000,
      );
      final MemoryMigrationResult result = await migrator.migrate(
        db,
        'agent1',
        systemPromptFromYaml: 'yaml 里的提示词',
      );
      expect(result.legacyBackup, isNotEmpty);
      final String backup = await File(result.legacyBackup).readAsString();
      expect(backup, '文件里的旧提示词');
      // 备份不是记忆条目
      expect((await db.readAll()).length, 1);
    });
  });
}
