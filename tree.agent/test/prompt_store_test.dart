import 'dart:io';

import 'package:test/test.dart';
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
}