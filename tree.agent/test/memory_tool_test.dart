import 'dart:io';

import 'package:test/test.dart';

import 'package:tree_agent_loop/src/memory/memory_config.dart';
import 'package:tree_agent_loop/src/memory/memory_db.dart';
import 'package:tree_agent_loop/src/memory/memory_record.dart';
import 'package:tree_agent_loop/src/memory/memory_section.dart';
import 'package:tree_agent_loop/src/memory/memory_tool.dart';

void main() {
  late Directory dir;
  late MemoryDb db;
  late int now;

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('memory_tool_test_');
    db = await MemoryDbRegistry.openAt(dir.path, 'a1');
    now = 1000000;
  });

  tearDown(() async {
    MemoryDbRegistry.forgetForTest(dir.path, 'a1');
    await db.database.close();
    if (dir.existsSync()) dir.deleteSync(recursive: true);
  });

  Future<String> run(
    Map<String, dynamic> args, {
    MemoryTextEmbedder? embedder,
  }) =>
      runMemoryTool(
        db: db,
        agentId: 'a1',
        sessionId: 's1',
        arguments: args,
        textEmbedder: embedder,
        clock: () => now,
      );

  group('memory 工具 in / recall', () {
    test('in 写入一条，recall 能查回', () async {
      final String saved = await run(<String, dynamic>{
        'action': 'in',
        'title': '深色主题',
        'content': '用户偏好深色配色',
        'tag': <String>['preference'],
        'type': 'preference',
        'level': 'L2',
      });
      expect(saved, contains('已记住'));
      expect((await db.readAll()).length, 1);

      final String recalled = await run(<String, dynamic>{
        'action': 'recall',
        'query': '深色',
      });
      expect(recalled, contains('深色主题'));
      // 回归钉子：recall 必须给出 id，否则 forget/archive/restore 无从下手。
      final String id = (await db.readAll()).first.id;
      expect(recalled, contains('id:$id'));
    });

    test('in 写入当前模型向量；recall 有查询向量时走混合检索', () async {
      Future<({String modelId, List<double>? vector})> embed(String text) async =>
          (modelId: 'embed-a', vector: <double>[1, 0]);
      await run(
        <String, dynamic>{
          'action': 'in',
          'title': '深色主题',
          'content': '用户偏好深色配色',
          'tag': <String>['preference'],
          'type': 'preference',
        },
        embedder: embed,
      );
      final MemoryRecord record = (await db.readAll()).first;
      expect(record.embeddingFor('embed-a'), <double>[1, 0]);

      // 查询与正文没有任何词法重叠，但向量一致 ⇒ 仍应命中并标“混合”。
      final String recalled = await run(
        <String, dynamic>{'action': 'recall', 'query': 'zzz'},
        embedder: embed,
      );
      expect(recalled, contains('混合'));
      expect(recalled, contains('深色主题'));
    });

    test('in 前查重：高相似内容提示已有记忆，不重复写', () async {
      await run(<String, dynamic>{
        'action': 'in',
        'title': '深色主题',
        'content': '用户偏好深色配色方案',
        'tag': <String>['preference'],
        'type': 'preference',
      });
      final String dup = await run(<String, dynamic>{
        'action': 'in',
        'title': '深色主题',
        'content': '用户偏好深色配色方案',
        'tag': <String>['preference'],
        'type': 'preference',
      });
      expect(dup, contains('已有相关记忆'));
      expect((await db.readAll()).length, 1);
    });

    test('L0 写入 importance 置 1.0（显式长期记忆）', () async {
      await run(<String, dynamic>{
        'action': 'in',
        'title': '必须记住',
        'content': '项目必须用 dart',
        'level': 'L0',
        'tag': <String>['convention'],
      });
      final MemoryRecord record = (await db.readAll()).first;
      expect(record.level, MemoryLevel.l0);
      expect(record.importance, 1.0);
    });

    test('recall 无匹配回可读空态', () async {
      final String r = await run(<String, dynamic>{
        'action': 'recall',
        'query': '完全不相干',
      });
      expect(r, contains('没有匹配'));
    });

    test('forget 移入归档，recall include_archive 可召回', () async {
      await run(<String, dynamic>{
        'action': 'in',
        'title': '临时',
        'content': '临时内容 xyz',
        'tag': <String>['temp'],
      });
      final String id = (await db.readAll()).first.id;
      final String forgot = await run(<String, dynamic>{
        'action': 'forget',
        'id': id,
        'reason': '临时内容已过期',
      });
      expect(forgot, contains('已移入归档'));
      expect((await db.readAll()).isEmpty, isTrue);
      final String archived = await run(<String, dynamic>{
        'action': 'recall',
        'query': '临时',
        'include_archive': true,
      });
      expect(archived, contains('临时'));
    });

    test('recall 输出的 id 能直接用于 archive / restore（链路闭环）', () async {
      await run(<String, dynamic>{
        'action': 'in',
        'title': '闭环',
        'content': '闭环内容 abc',
        'tag': <String>['x'],
      });
      // 模型视角：手里只有 recall 的文本，id 只能从这里解析出来。
      final String recalled = await run(<String, dynamic>{
        'action': 'recall',
        'query': '闭环',
      });
      final RegExpMatch? match = RegExp(r'id:(\S+)').firstMatch(recalled);
      expect(match, isNotNull, reason: 'recall 必须回 id，否则后续操作无法定位');
      final String id = match!.group(1)!;

      expect(
        await run(<String, dynamic>{'action': 'archive', 'id': id}),
        contains('已归档'),
      );
      expect((await db.readAll()).isEmpty, isTrue);
      expect(
        await run(<String, dynamic>{'action': 'restore', 'id': id}),
        contains('已恢复'),
      );
      expect((await db.readAll()).length, 1);
    });

    test('restore 按 id 恢复归档', () async {
      await run(<String, dynamic>{
        'action': 'in',
        'title': '恢复我',
        'content': '内容 restore',
        'tag': <String>['x'],
      });
      final String id = (await db.readAll()).first.id;
      await run(<String, dynamic>{'action': 'forget', 'id': id, 'reason': '测试恢复'});
      final String restored = await run(<String, dynamic>{'action': 'restore', 'id': id});
      expect(restored, contains('已恢复'));
      expect((await db.readAll()).length, 1);
    });

    test('recall 按 level / tags 过滤', () async {
      await run(<String, dynamic>{
        'action': 'in',
        'title': '偏好深色',
        'content': '偏好深色主题',
        'tag': <String>['preference'],
        'type': 'preference',
        'level': 'L2',
      });
      await run(<String, dynamic>{
        'action': 'in',
        'title': '项目约定',
        'content': '项目必须用 dart 语言',
        'tag': <String>['convention'],
        'type': 'decision',
        'level': 'L0',
      });

      expect((await db.readAll()).length, 2, reason: '同一时钟下两条不能互相覆盖');

      final String l0 = await run(<String, dynamic>{
        'action': 'recall',
        'query': '项目 语言',
        'level': 'L0',
      });
      expect(l0, contains('项目约定'));
      expect(l0, isNot(contains('偏好深色')));

      final String pref = await run(<String, dynamic>{
        'action': 'recall',
        'query': '深色',
        'tags': <String>['preference'],
      });
      expect(pref, contains('偏好深色'));

      final String none = await run(<String, dynamic>{
        'action': 'recall',
        'query': '深色',
        'tags': <String>['convention'],
      });
      expect(none, contains('没有匹配'));
    });

    test('forget 缺 reason 报错且不归档', () async {
      await run(<String, dynamic>{
        'action': 'in',
        'title': '要忘的',
        'content': '内容 forget_no_reason',
        'tag': <String>['temp'],
      });
      final String id = (await db.readAll()).first.id;
      final String r =
          await run(<String, dynamic>{'action': 'forget', 'id': id});
      expect(r, contains('reason'));
      expect((await db.readAll()).length, 1);
    });

    test('未知 action 回可读错误', () async {
      final String r = await run(<String, dynamic>{'action': 'bogus'});
      expect(r, contains('需要 action'));
    });
  });

  group('记忆注入段（D1 / D9）', () {
    MemoryRecord rec({
      required String id,
      required MemoryLevel level,
      double importance = 0.8,
      double confidence = 0.8,
      int createdAt = 0,
      String content = '内容',
      List<String> tag = const <String>['t'],
    }) =>
        MemoryRecord(
          id: id,
          level: level,
          type: MemoryType.fact,
          tag: tag,
          version: 1,
          title: id,
          content: content,
          importance: importance,
          confidence: confidence,
          source: <MemorySource>[MemorySource(sessionId: 's1', score: 0.5)],
          createdAt: createdAt,
          updatedAt: createdAt,
        );

    test('空条目不注入', () {
      final String section = buildMemorySection(
        records: const <MemoryRecord>[],
        config: const MemoryConfig(),
        tokenScale: 2.0,
      );
      expect(section, isEmpty);
    });

    test('按层分档：L0 全量（超阈值）/ L1 TOP N / L2 TOP N', () {
      final List<MemoryRecord> records = <MemoryRecord>[
        rec(id: 'L0a', level: MemoryLevel.l0, importance: 1.0, confidence: 1.0),
        for (int i = 0; i < 15; i++)
          rec(id: 'L1_$i', level: MemoryLevel.l1, importance: 0.5 + i * 0.01),
        for (int i = 0; i < 15; i++)
          rec(id: 'L2_$i', level: MemoryLevel.l2, importance: 0.5 + i * 0.01),
      ];
      final String section = buildMemorySection(
        records: records,
        config: const MemoryConfig(topNL1: 10, topNL2: 10),
        tokenScale: 2.0,
        clock: () => 0,
      );
      expect(section, contains('长期记忆（L0'));
      expect(section, contains('共享记忆（L1'));
      expect(section, contains('会话记忆（L2'));
      // 行首是记忆 id（_oneLine 的契约），按行计数避免 id/title 重复计入。
      List<String> linesWith(String needle) => section
          .split('\n')
          .where((String l) => l.startsWith('- ') && l.contains(needle))
          .toList();
      // L1/L2 各最多 10 条
      expect(linesWith('L1_').length, 10);
      expect(linesWith('L2_').length, 10);
      expect(linesWith('L0a').single, startsWith('- L0a '), reason: '注入行首带 id');
    });

    test('L0 预算裁剪：超 4k token 从低分丢，高分保留', () {
      // `_oneLine` 把单条截到 200 字符 ≈ 100 token（scale 2）⇒ 100 条 ≈ 10000 token
      // 远超 4000，触发裁剪。用足够多的条目来验证预算生效。
      final List<MemoryRecord> records = <MemoryRecord>[
        for (int i = 0; i < 100; i++)
          rec(
            id: 'L0_$i',
            level: MemoryLevel.l0,
            importance: 0.6 + i * 0.004, // 越高分 id 越大
            confidence: 1.0,
            content: 'x' * 500,
          ),
      ];
      final String section = buildMemorySection(
        records: records,
        config: const MemoryConfig(l0BudgetTokens: 4000),
        tokenScale: 2.0,
        clock: () => 0,
      );
      expect(section, contains('L0_99'), reason: '最高分必须保留');
      expect(section, isNot(contains('L0_0')), reason: '最低分被裁');
      // 保留条数应显著少于 100（预算生效）。按行计数：每行 id 与 title 都是 `L0_x`。
      final int kept = section
          .split('\n')
          .where((String l) => l.startsWith('- ') && l.contains('L0_'))
          .length;
      expect(kept, lessThan(100));
      expect(kept, greaterThan(0));
    });

    test('低于 L0 阈值的不注入（score>0.6 才全量）', () {
      final List<MemoryRecord> records = <MemoryRecord>[
        rec(id: 'lowL0', level: MemoryLevel.l0, importance: 0.0, confidence: 0.0),
      ];
      final String section = buildMemorySection(
        records: records,
        config: const MemoryConfig(),
        tokenScale: 2.0,
        clock: () => 0,
      );
      expect(section, isEmpty);
    });
  });
}
