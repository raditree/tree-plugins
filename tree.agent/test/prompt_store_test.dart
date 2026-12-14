import 'dart:io';

import 'package:test/test.dart';
import 'package:tree_agent_loop/src/settings/global_prompt_file.dart';
import 'package:tree_agent_loop/src/settings/prompt_store.dart';

import 'test_workspace_io.dart';

void main() {
  late Directory temp;
  late TestWorkspaceIO io;

  setUp(() {
    temp = Directory.systemTemp.createTempSync('tree_prompt_');
    io = TestWorkspaceIO(temp.path);
  });
  tearDown(() {
    try {
      if (temp.existsSync()) temp.deleteSync(recursive: true);
    } catch (_) {}
  });

  test('reset：备份自定义提示词并写回默认种子，备份序号递增', () async {
    await io.writeFile(SystemPromptStore.promptPathFor('agt'), 'my custom prompt');
    final SystemPromptStore store = SystemPromptStore();
    final PromptResetResult first = await store.reset('agt', io);
    expect(first.restored, isTrue);
    expect(first.backup, '${SystemPromptStore.promptPathFor('agt')}.bak.1');
    expect((await io.readFile(first.backup)).text, contains('my custom prompt'));
    final String seeded = (await io.readFile(SystemPromptStore.promptPathFor('agt'))).text;
    expect(seeded, contains('专业执行者'));

    final PromptResetResult second = await store.reset('agt', io);
    expect(second.backup, '${SystemPromptStore.promptPathFor('agt')}.bak.2');
  });

  test('seedIfMissing：只补缺失，不覆盖用户文件', () async {
    final SystemPromptStore store = SystemPromptStore();
    expect(await store.seedIfMissing('agt', io), isTrue);
    await io.writeFile(SystemPromptStore.promptPathFor('agt'), 'user version');
    expect(await store.seedIfMissing('agt', io), isFalse);
    expect((await io.readFile(SystemPromptStore.promptPathFor('agt'))).text, 'user version');
  });

  test('refresh/cached：刷新前空串（不注入），刷新后按缓存同步可读', () async {
    final SystemPromptStore store = SystemPromptStore(
      ioFor: (String agentId) async => io,
    );
    expect(store.cached('agt'), '', reason: '没预热过就不注入基础段（与接线前一致）');
    // 文件不存在 ⇒ refresh 会播种后再读回
    final String seeded = await store.refresh('agt');
    expect(seeded, contains('专业执行者'));
    expect(store.cached('agt'), seeded, reason: 'provider 读的是同一份缓存');
    // 用户改写后再次刷新要跟着变
    await io.writeFile(SystemPromptStore.promptPathFor('agt'), '我的全局约定');
    expect(await store.refresh('agt'), '我的全局约定');
    expect(store.cached('agt'), '我的全局约定');
  });

  test('refresh：出厂旧模板（含 Spec 强制口径）换成新模板，旧内容留备份', () async {
    const String legacy = '''
你是当前任务的专业执行者。

## 任务执行范式（按复杂度分型）

**开工第一步是判型并挂规范**：只要会改文件就必须先 `spec select`。

## Spec 维护

- 任务开始前先看 Spec 索引并 spec select。
''';
    await io.writeFile(SystemPromptStore.promptPathFor('agt'), legacy);
    final SystemPromptStore store = SystemPromptStore(
      ioFor: (String agentId) async => io,
    );
    final String after = await store.refresh('agt');
    expect(after, isNot(contains('spec select')), reason: '旧模板必须换掉');
    expect(after, contains('专业执行者'));
    expect((await io.readFile('${SystemPromptStore.promptPathFor('agt')}.bak.1')).text,
        legacy,
        reason: '旧内容要留备份，不静默销毁');
  });

  test('refresh：用户自己写的文件不迁移（只认出厂旧模板）', () async {
    await io.writeFile(SystemPromptStore.promptPathFor('agt'), '我的全局约定：先读需求再动手');
    final SystemPromptStore store = SystemPromptStore(
      ioFor: (String agentId) async => io,
    );
    expect(await store.refresh('agt'), '我的全局约定：先读需求再动手');
  });

  test('默认种子不承载 Spec：spec 只经 Spec 索引 / 已选全文两段出现', () {
    // 用户 2026-11-29：全局基础段里不许出现 spec 口径——90% 的场景根本不给 agent
    // 挂规范，基础段强制"必须先 spec select"会把没挂规范的会话带沟里。
    final String seed = defaultSystemPromptSeed.toLowerCase();
    expect(seed.contains('spec'), isFalse, reason: '默认种子里不应出现任何 spec 字样');
    expect(seed.contains('规范'), isTrue, reason: '但要保留"有索引时才照规范走"的指引');
  });

  test('出厂指纹白名单必须包含**当前**种子（改了种子忘登记 = 下次重演 #60）', () {
    final String normalized =
        SystemPromptStore.stripHtmlComments(defaultSystemPromptSeed).trim();
    expect(
      SystemPromptStore.isFactorySeedVersion(normalized),
      isTrue,
      reason: '改 defaultSystemPromptSeed 后必须把新指纹加进 kFactorySeedSha256，'
          '否则旧机器上的旧版文件会被认成用户内容、再摞进全局提示词',
    );
  });

  test('默认种子自带环境段标记（否则环境段永远排不进两槽之间，#61）', () {
    expect(defaultSystemPromptSeed.contains(kEnvMarker), isTrue);
    final String normalized =
        SystemPromptStore.stripHtmlComments(defaultSystemPromptSeed).trim();
    expect(normalized.contains(kEnvMarker), isTrue,
        reason: '标记不能被 stripHtmlComments 剥掉');
  });

  // ── 数据根模式（用户 2026-12-12 拍板 P5/P6/Q2）────────────────────────────
  //
  // 全局提示词不再放 `.tree/<agent>/.self/`，而是 `<数据根>/config/system_prompt.md`，
  // **所有 agent 共用一份**；旧位置只作为迁移源。
  group('数据根模式（全局提示词）', () {
    late Directory dataRoot;
    late SystemPromptStore store;

    setUp(() {
      dataRoot = Directory.systemTemp.createTempSync('tree_prompt_root_');
      store = SystemPromptStore()..dataRoot = dataRoot.path;
    });
    tearDown(() {
      try {
        if (dataRoot.existsSync()) dataRoot.deleteSync(recursive: true);
      } catch (_) {}
    });

    test('路径落在 <数据根>/config/system_prompt.md，且所有 agent 共用同一份', () {
      expect(
        SystemPromptStore.promptPathFor('agt_a', dataRoot: dataRoot.path),
        globalPromptPath(dataRoot.path),
      );
      expect(
        SystemPromptStore.promptPathFor('agt_b', dataRoot: dataRoot.path),
        SystemPromptStore.promptPathFor('agt_c', dataRoot: dataRoot.path),
        reason: '全局一份：不同 agent 必须指向同一个文件',
      );
      expect(globalPromptPath(dataRoot.path), endsWith('system_prompt.md'));
      expect(
        globalPromptPath(dataRoot.path),
        contains('config'),
        reason: '与 UI 渲染语法那份同目录（config/），便于用户在数据根里一起找',
      );
    });

    test('dataRoot 为空 ⇒ 退回旧的按 agent 布局（单测/早期启动不炸）', () {
      expect(
        SystemPromptStore.promptPathFor('agt'),
        contains('.tree/agt'),
        reason: '没接线数据根时仍走老路径，行为与接线前逐字一致',
      );
      expect(SystemPromptStore().cached('agt'), '');
    });

    test('seedIfMissing：数据根下写出厂内容；已有内容不覆盖', () async {
      expect(await store.seedIfMissing('agt', io), isTrue);
      final String seeded = (await readGlobalPrompt(dataRoot.path))!;
      expect(seeded, contains('专业执行者'));

      await writeGlobalPrompt(dataRoot.path, '我的手写内容');
      expect(await store.seedIfMissing('agt', io), isFalse);
      expect(await readGlobalPrompt(dataRoot.path), '我的手写内容');
    });

    test('save：先备份成 .bak.<n> 再原子写，缓存同步更新', () async {
      await writeGlobalPrompt(dataRoot.path, '第一版');
      final PromptResetResult r = await store.save('第二版');
      expect(r.restored, isTrue);
      expect(r.backup, endsWith('.bak.1'));
      expect(File(r.backup).existsSync(), isTrue);
      expect(File(r.backup).readAsStringSync(), '第一版',
          reason: '备份的必须是**旧**内容（用户手滑时要能找回来）');
      expect(await readGlobalPrompt(dataRoot.path), '第二版');
      expect(store.cached('任意 agent'), '第二版', reason: '保存后缓存要立刻跟上');

      final PromptResetResult r2 = await store.save('第三版');
      expect(r2.backup, endsWith('.bak.2'), reason: '备份序号递增，不覆盖上一份备份');
      expect(File(r2.backup).readAsStringSync(), '第二版');
    });

    test('reset：数据根模式下写出厂内容并备份用户版本', () async {
      await writeGlobalPrompt(dataRoot.path, '我改过的');
      final PromptResetResult r = await store.reset('agt', io);
      expect(r.restored, isTrue);
      expect(File(r.backup).readAsStringSync(), '我改过的');
      expect(await readGlobalPrompt(dataRoot.path), contains('专业执行者'));
    });

    test('refresh：出厂旧模板（含 Spec 强制口径）换成新模板并备份', () async {
      const String legacy = '## Spec 维护\n\n开工前先 spec select。\n';
      await writeGlobalPrompt(dataRoot.path, legacy);
      final String refreshed = await store.refresh('agt');
      expect(refreshed, contains('专业执行者'));
      expect(refreshed, isNot(contains('Spec 维护')),
          reason: '出厂旧模板要被换掉（它承载已废弃的 Spec 强制口径）');
      expect(await readGlobalPrompt(dataRoot.path), contains('专业执行者'));
      // 备份里留着旧模板，便于对照
      final List<String> backups = Directory('${dataRoot.path}/config')
          .listSync()
          .map((FileSystemEntity e) => e.path)
          .where((String p) => p.contains('.bak.'))
          .toList();
      expect(backups, isNotEmpty);
    });

    test('迁移：只迁非出厂内容，出厂模板不迁，旧文件留 .bak 不删', () async {
      // 造两个旧文件：一个出厂模板、一个用户手写
      final String factory = SystemPromptStore.legacyPromptPathFor('agt_factory');
      final String custom = SystemPromptStore.legacyPromptPathFor('agt_custom');
      await io.writeFile(factory, defaultSystemPromptSeed);
      await io.writeFile(custom, '这是我的个人约定：先看文档再改代码。');

      final List<PromptMigration> done = await store.migrateLegacyIfNeeded(
        <String>['agt_factory', 'agt_custom'],
        (String agentId) async => io,
      );

      expect(done.length, 2);
      final PromptMigration kept = done.firstWhere(
        (PromptMigration m) => m.agentId == 'agt_factory',
      );
      expect(kept.migrated, isFalse, reason: '出厂模板不许迁（迁了就成了"用户内容"，从此跟不上代码）');
      expect(kept.reason, isNotEmpty);

      final PromptMigration moved = done.firstWhere(
        (PromptMigration m) => m.agentId == 'agt_custom',
      );
      expect(moved.migrated, isTrue);
      expect(moved.backup, isNotEmpty);

      // 全局文件里只有用户那份
      final String global = (await readGlobalPrompt(dataRoot.path))!;
      expect(global, contains('这是我的个人约定'));
      expect(global, isNot(contains('专业执行者')),
          reason: '出厂模板不许混进来');

      // 旧文件仍然在（不删），且各自有 .bak
      expect(File('${io.root}/$factory').existsSync(), isTrue,
          reason: '旧文件不删——用户可能还想自己看一眼');
      expect(File('${io.root}/$custom').existsSync(), isTrue);
      expect(File('${io.root}/${moved.backup}').existsSync(), isTrue);
    });

    test('迁移：全局文件已存在时绝不覆盖（已经在用的那份最要紧）', () async {
      await writeGlobalPrompt(dataRoot.path, '现有内容');
      await io.writeFile(
        SystemPromptStore.legacyPromptPathFor('agt'),
        '旧文件里的内容',
      );
      final List<PromptMigration> done = await store.migrateLegacyIfNeeded(
        <String>['agt'],
        (String agentId) async => io,
      );
      expect(done, isEmpty);
      expect(await readGlobalPrompt(dataRoot.path), '现有内容');
    });

    test('迁移：多个旧文件都是非出厂 ⇒ 全部追加，一段都不丢', () async {
      await io.writeFile(
        SystemPromptStore.legacyPromptPathFor('a1'),
        '约定 A：先读文档。',
      );
      await io.writeFile(
        SystemPromptStore.legacyPromptPathFor('a2'),
        '约定 B：改完就跑测试。',
      );
      await store.migrateLegacyIfNeeded(
        <String>['a1', 'a2'],
        (String agentId) async => io,
      );
      final String global = (await readGlobalPrompt(dataRoot.path))!;
      expect(global, contains('约定 A'));
      expect(global, contains('约定 B'), reason: '两份都是用户内容：合并，不许后一份盖掉前一份');
    });

    test('迁移只跑一次（每进程）', () async {
      await io.writeFile(
        SystemPromptStore.legacyPromptPathFor('agt'),
        '一次性内容',
      );
      final List<PromptMigration> first = await store.migrateLegacyIfNeeded(
        <String>['agt'],
        (String agentId) async => io,
      );
      expect(first, isNotEmpty);
      final List<PromptMigration> second = await store.migrateLegacyIfNeeded(
        <String>['agt'],
        (String agentId) async => io,
      );
      expect(second, isEmpty, reason: '每进程只迁一次，避免重复追加');
    });

    // ── known-issues #60：旧版出厂种子被判成"用户内容"，5 份摞成 5 遍 ──────
    test('迁移：旧版出厂种子（≠当前种子）不许迁，5 份也就不会摞成 5 遍', () async {
      // 线上那份旧出厂种子（2026-11-29 版，4214 字符）的逐字副本：
      // 它与当前种子**不逐字相等**、也不含 `## Spec 维护`——这正是把 5 个 agent
      // 的同一份出厂副本摞进全局提示词的那个形态。
      final String oldSeed =
          File('test/fixtures/legacy_factory_seed_2026_11_29.md')
              .readAsStringSync()
              .trim();
      expect(oldSeed.length, greaterThan(4000));
      expect(oldSeed, isNot(defaultSystemPromptSeed),
          reason: '这份必须与当前种子不同，否则用例测不到"旧版"这条路径');
      expect(
        SystemPromptStore.isFactorySeedVersion(oldSeed),
        isTrue,
        reason: '旧版出厂种子必须被认出来（它靠 sha256 白名单）',
      );

      const List<String> ids = <String>['a1', 'a2', 'a3', 'a4', 'a5'];
      for (final String id in ids) {
        await io.writeFile(SystemPromptStore.legacyPromptPathFor(id), oldSeed);
      }
      final List<PromptMigration> done = await store.migrateLegacyIfNeeded(
        ids,
        (String agentId) async => io,
      );
      expect(done.length, ids.length);
      expect(done.every((PromptMigration m) => !m.migrated), isTrue,
          reason: '5 份都是出厂副本，一份都不许迁');
      expect(await readGlobalPrompt(dataRoot.path), isNull,
          reason: '全被判为出厂 ⇒ 全局文件压根不该被写出来（也就无从重复）');
    });

    test('迁移：旧版种子（白名单未登记的形态）+ 同内容 ⇒ 靠结构兜底 + 去重也不摞', () async {
      // 现实里还有一种：白名单没登记、但骨架齐全的旧版（从核心仓平移来的那几版）。
      // 宽松判据（isFactorySeed）认得它；即便认不出，同内容去重也兜住不重复追加。
      final String legacy = File('test/fixtures/legacy_factory_seed_2026_11_29.md')
          .readAsStringSync()
          .trim();
      // 把指纹弄"认不出"：在末尾追加一段，骨架仍在、指纹变了
      final String unknown = '$legacy\n\n（这一行让指纹不在白名单里）';
      expect(SystemPromptStore.isFactorySeedVersion(unknown), isFalse,
          reason: '加了内容就不该被严格判据认成出厂（否则会覆盖掉用户的话）');
      expect(SystemPromptStore.isFactorySeed(unknown), isTrue,
          reason: '骨架齐全且长度在区间内 ⇒ 宽松判据仍按出厂处理，不迁');
    });

    test('迁移：内容逐字相同的多份只追加一次（同内容去重）', () async {
      const String same = '同一条用户约定：先读文档再改代码。';
      await io.writeFile(SystemPromptStore.legacyPromptPathFor('d1'), same);
      await io.writeFile(SystemPromptStore.legacyPromptPathFor('d2'), same);
      await io.writeFile(SystemPromptStore.legacyPromptPathFor('d3'), same);

      final List<PromptMigration> done = await store.migrateLegacyIfNeeded(
        <String>['d1', 'd2', 'd3'],
        (String agentId) async => io,
      );
      final String global = (await readGlobalPrompt(dataRoot.path))!;
      final int hits =
          RegExp(RegExp.escape(same)).allMatches(global).length;
      expect(hits, 1, reason: '同一段文字只许出现一次（用户真实遭遇：5 份→5 遍）');
      expect(done.where((PromptMigration m) => m.migrated).length, 3,
          reason: '三份都算"已处理"，只是后两份因内容重复没再写盘');
      expect(
        done.any((PromptMigration m) => m.reason.contains('逐字相同')),
        isTrue,
        reason: '去重原因要可追溯',
      );
    });

    test('迁移：一版旧出厂种子 + 一份真用户内容 ⇒ 只迁用户那份', () async {
      await io.writeFile(
        SystemPromptStore.legacyPromptPathFor('fact'),
        defaultSystemPromptSeed,
      );
      await io.writeFile(
        SystemPromptStore.legacyPromptPathFor('mine'),
        '我的约定：结论先给证据。',
      );
      final List<PromptMigration> done = await store.migrateLegacyIfNeeded(
        <String>['fact', 'mine'],
        (String agentId) async => io,
      );
      final String global = (await readGlobalPrompt(dataRoot.path))!;
      expect(global, contains('我的约定'));
      expect(global, isNot(contains('角色权威与行为准则')),
          reason: '出厂种子那份不许混进全局文件');
      expect(
        done.firstWhere((PromptMigration m) => m.agentId == 'fact').migrated,
        isFalse,
      );
    });
  });

  // ── 前后槽切分（`<!-- tree:env -->`）────────────────────────────────────
  group('前后槽切分', () {
    test('有标记：切成前后两半，标记本身不进任何一半', () {
      final ({String front, String rear, bool split}) s =
          splitGlobalPrompt('前槽内容\n\n$kEnvMarker\n\n后槽内容');
      expect(s.split, isTrue);
      expect(s.front, '前槽内容');
      expect(s.rear, '后槽内容');
      expect(s.front, isNot(contains('tree:env')));
      expect(s.rear, isNot(contains('tree:env')));
    });

    test('没有标记：整份当前槽（环境段退到最前，可读降级）', () {
      final ({String front, String rear, bool split}) s =
          splitGlobalPrompt('只有一段内容');
      expect(s.split, isFalse);
      expect(s.front, '只有一段内容');
      expect(s.rear, '');
    });

    // ── known-issues #61：标记被 stripHtmlComments 剥掉 ⇒ 切分永不生效 ──────
    test('stripHtmlComments 剥普通注释，但**保留** tree:env 标记', () {
      const String raw = '前槽\n<!-- 随手写的备注 -->\n$kEnvMarker\n后槽';
      final String out = SystemPromptStore.stripHtmlComments(raw);
      expect(out, isNot(contains('随手写的备注')), reason: '普通注释照剥');
      expect(out, contains(kEnvMarker),
          reason: '环境段标记必须活到拼装那一层，否则前后槽永远切不开');
    });

    test('出厂种子自带标记 ⇒ 拼装时环境段真的夹在两槽之间', () {
      final String seeded =
          SystemPromptStore.stripHtmlComments(defaultSystemPromptSeed).trim();
      final ({String front, String rear, bool split}) s =
          splitGlobalPrompt(seeded);
      expect(s.split, isTrue, reason: '出厂种子必须自带 $kEnvMarker');
      expect(s.front, contains('## 安全与边界护栏'),
          reason: '安全规则属前槽');
      expect(s.front, isNot(contains('## 需求 → 工具路由')));
      expect(s.rear, contains('## 需求 → 工具路由'),
          reason: '指南 / 回复格式 / 术语约定属后槽');
      expect(s.rear, contains('## 工具反馈 [Warning] 负责规则'));
      expect(s.front, isNot(contains(kEnvMarker)));
      expect(s.rear, isNot(contains(kEnvMarker)));
    });

    test('join 与 split 互逆（空的一侧也能往返）', () {
      for (final (String, String) pair in <(String, String)>[
        ('前', '后'),
        ('前', ''),
        ('', '后'),
        ('', ''),
      ]) {
        final String joined = joinGlobalPrompt(pair.$1, pair.$2);
        final ({String front, String rear, bool split}) back =
            splitGlobalPrompt(joined);
        expect(back.front, pair.$1, reason: '前槽内容必须原样回来');
        expect(back.rear, pair.$2, reason: '后槽内容必须原样回来（空则空）');
      }
    });
  });
}