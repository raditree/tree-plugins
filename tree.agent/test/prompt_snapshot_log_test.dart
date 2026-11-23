import 'dart:io';

import 'package:test/test.dart';

import 'ported_core.dart';

void main() {
  late Directory temp;
  late TreePaths paths;

  setUp(() {
    temp = Directory.systemTemp.createTempSync('tree_prompt_snapshot_');
    paths = TreePaths(temp.path);
  });

  tearDown(() {
    try {
      if (temp.existsSync()) temp.deleteSync(recursive: true);
    } catch (_) {}
  });

  test('记录一条快照：字段齐全，effective_system = 提示词 + 摘要', () async {
    final PromptSnapshotLog log = PromptSnapshotLog(paths);
    final int version = await log.record(
      agentId: 'agt',
      sessionId: 's1',
      reason: PromptSnapshotReason.initial,
      modelId: 'm1',
      systemPrompt: '你是助手',
      summary: '此前对话的总结',
      watermark: 2,
    );
    expect(version, 1);
    await log.flush();

    final PromptSnapshotHistory history = await PromptSnapshotLog.read(
      paths,
      'agt',
      's1',
    );
    expect(history.length, 1);
    final PromptSnapshot s = history.latest!;
    expect(s.reason, PromptSnapshotReason.initial);
    expect(s.modelId, 'm1');
    expect(s.systemPrompt, '你是助手');
    expect(s.compactionSummary, '此前对话的总结');
    expect(s.effectiveSystem, '你是助手\n\n此前对话的总结');
    expect(s.watermark, 2);
    expect(s.sha256, snapshotSha256(s.effectiveSystem));
  });

  test('相同 effective_system 不重复追加（sha256 去重）', () async {
    final PromptSnapshotLog log = PromptSnapshotLog(paths);
    expect(
      await log.record(
        agentId: 'agt',
        sessionId: 's1',
        reason: PromptSnapshotReason.initial,
        modelId: 'm1',
        systemPrompt: '你是助手',
        summary: '',
        watermark: 0,
      ),
      1,
    );
    expect(
      await log.record(
        agentId: 'agt',
        sessionId: 's1',
        reason: PromptSnapshotReason.compact,
        modelId: 'm1',
        systemPrompt: '你是助手',
        summary: '',
        watermark: 0,
      ),
      0,
      reason: '内容没变就不该再写一行',
    );
    await log.flush();
    final PromptSnapshotHistory history = await PromptSnapshotLog.read(
      paths,
      'agt',
      's1',
    );
    expect(history.length, 1);
  });

  test('坏行跳过并计数，不影响好行', () async {
    final PromptSnapshotLog log = PromptSnapshotLog(paths);
    await log.record(
      agentId: 'agt',
      sessionId: 's1',
      reason: PromptSnapshotReason.initial,
      modelId: 'm1',
      systemPrompt: 'p',
      summary: 's',
      watermark: 1,
    );
    await log.flush();
    final File file = File(paths.promptSnapshotsFile('agt', 's1'));
    file.writeAsStringSync('{broken json\n', mode: FileMode.append);

    final PromptSnapshotHistory history = await PromptSnapshotLog.read(
      paths,
      'agt',
      's1',
    );
    expect(history.length, 1);
    expect(history.skipped, 1);
  });

  test('PendingHandover JSON 往返 + CoreSession 落盘形状', () {
    final PendingHandover pending = PendingHandover(
      summary: '新任务目标',
      toolId: 'tool_1',
      createdAt: 123,
    );
    final PendingHandover? restored = PendingHandover.tryFromJson(
      pending.toJson(),
    );
    expect(restored, isNotNull);
    expect(restored!.summary, '新任务目标');
    expect(restored.toolId, 'tool_1');
    expect(restored.createdAt, 123);

    final CoreSession session = CoreSession(
      sessionId: 's1',
      agentId: 'agt',
      title: 't',
      createdAt: 1,
      updatedAt: 1,
      pendingHandover: pending,
    );
    final CoreSession reloaded = CoreSession.fromJson(session.toJson());
    expect(reloaded.pendingHandover?.summary, '新任务目标');
    expect(reloaded.pendingHandover?.toolId, 'tool_1');
  });
}
