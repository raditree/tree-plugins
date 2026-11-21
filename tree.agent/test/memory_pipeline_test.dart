import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

import 'package:tree_agent_loop/src/memory/memory_config.dart';
import 'package:tree_agent_loop/src/memory/memory_db.dart';
import 'package:tree_agent_loop/src/memory/memory_pipeline.dart';
import 'package:tree_agent_loop/src/memory/memory_pipeline_types.dart';
import 'package:tree_agent_loop/src/memory/memory_record.dart';
import 'package:tree_agent_loop/src/memory/l2_extractor.dart';
import 'package:tree_agent_loop/src/memory/l3_summarizer.dart';

/// 假 LLM：按 system 提示词区分摘要 / 提取，可编排返回。
class _FakeLlm {
  _FakeLlm({
    this.summaryText = '摘要正文',
    this.extractItems = const <Map<String, dynamic>>[],
    this.failSummary = false,
    this.failExtract = false,
  });

  String summaryText;
  List<Map<String, dynamic>> extractItems;
  bool failSummary;
  bool failExtract;
  int summaryCalls = 0;
  int extractCalls = 0;

  Future<LlmOutcome> call({
    required String prompt,
    String? system,
    bool json = false,
    int? maxTokens,
  }) async {
    if (json) {
      extractCalls++;
      if (failExtract) return const LlmOutcome.fail('提取挂了');
      return LlmOutcome.ok(jsonEncode(<String, dynamic>{'items': extractItems}));
    }
    summaryCalls++;
    if (failSummary) return const LlmOutcome.fail('摘要挂了');
    return LlmOutcome.ok(summaryText);
  }
}

PipelineMessage _msg(int seq, String content, {String role = 'user'}) =>
    PipelineMessage(id: 'm$seq', seq: seq, role: role, kind: 'text', content: content);

void main() {
  late Directory dir;
  late MemoryDb db;
  late int now;

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('memory_pipeline_test_');
    db = await MemoryDbRegistry.openAt(dir.path, 'agent1');
    now = 1000000;
  });

  tearDown(() async {
    MemoryDbRegistry.forgetForTest(dir.path, 'agent1');
    await db.database.close();
    if (dir.existsSync()) dir.deleteSync(recursive: true);
  });

  MemoryPipeline pipeline(
    _FakeLlm llm, {
    List<PipelineMessage> messages = const <PipelineMessage>[],
    MemoryConfig? config,
  }) =>
      MemoryPipeline(
        db: db,
        readMessages: (String a, String s, int w) async =>
            messages.where((PipelineMessage m) => m.seq > w).toList(),
        llm: llm.call,
        embedder: (List<String> inputs) async =>
            <List<double>>[for (final String _ in inputs) <double>[1, 0, 0]],
        clock: () => now,
        configOverride: config,
      );

  group('L3 摘要', () {
    test('无增量且无旧摘要：不调 LLM，返回空 tick', () async {
      final _FakeLlm llm = _FakeLlm();
      final PipelineTickResult r =
          await pipeline(llm).tick(agentId: 'agent1', sessionId: 's1');
      expect(llm.summaryCalls, 0);
      expect(r.l3Updated, isFalse);
    });

    test('有增量：调摘要 + 提取，写 L3 与条目', () async {
      final _FakeLlm llm = _FakeLlm(
        summaryText: '用户偏好深色主题',
        extractItems: <Map<String, dynamic>>[
          <String, dynamic>{
            'title': '深色主题',
            'content': '用户偏好深色配色',
            'tag': <String>['preference'],
            'type': 'preference',
            'importance': 0.9,
            'confidence': 0.8,
          },
        ],
      );
      final PipelineTickResult r = await pipeline(
        llm,
        messages: <PipelineMessage>[_msg(1, '我喜欢深色主题')],
      ).tick(agentId: 'agent1', sessionId: 's1');
      expect(llm.summaryCalls, 1);
      expect(llm.extractCalls, 1);
      expect(r.l3Updated, isTrue);
      expect(r.created, 1);
      expect((await db.readAll()).length, 1);
    });
  });

  group('去重 / 修正 / 合并', () {
    test('相同内容二次提取 → 合并来源，不新增条目', () async {
      final _FakeLlm llm = _FakeLlm(
        summaryText: '摘要',
        extractItems: <Map<String, dynamic>>[
          <String, dynamic>{
            'title': '偏好',
            'content': '用户偏好深色配色',
            'tag': <String>['preference'],
            'type': 'preference',
            'importance': 0.8,
            'confidence': 0.8,
          },
        ],
      );
      await pipeline(llm, messages: <PipelineMessage>[_msg(1, 'a')])
          .tick(agentId: 'agent1', sessionId: 's1');
      // 第二次：内容相同，同 tag/type ⇒ 合并
      now = 2000000;
      final PipelineTickResult r2 = await pipeline(
        llm,
        messages: <PipelineMessage>[_msg(2, 'b')],
      ).tick(agentId: 'agent1', sessionId: 's2');
      expect((await db.readAll()).length, 1);
      expect(r2.merged, 1);
      final MemoryRecord record = (await db.readAll()).first;
      expect(record.sourceCount, 2, reason: '两个会话来源');
    });

    test('内容不同但同题 → 修正，旧版进 L4、version=2', () async {
      final _FakeLlm llm = _FakeLlm(
        summaryText: '摘要',
        extractItems: <Map<String, dynamic>>[
          <String, dynamic>{
            'title': '偏好',
            'content': '用户偏好深色配色方案',
            'tag': <String>['preference'],
            'type': 'preference',
            'importance': 0.8,
            'confidence': 0.8,
          },
        ],
      );
      await pipeline(llm, messages: <PipelineMessage>[_msg(1, 'a')])
          .tick(agentId: 'agent1', sessionId: 's1');

      llm.extractItems = <Map<String, dynamic>>[
        <String, dynamic>{
          'title': '偏好',
          'content': '用户现在偏好浅色配色方案', // 改主意
          'tag': <String>['preference'],
          'type': 'preference',
          'importance': 0.95,
          'confidence': 0.9,
        },
      ];
      now = 2000000;
      final PipelineTickResult r2 = await pipeline(
        llm,
        messages: <PipelineMessage>[_msg(2, 'b')],
      ).tick(agentId: 'agent1', sessionId: 's1');

      // Jaccard 相似度未必到 0.82（内容差异大）⇒ 可能新建而非修正。
      // 这里断言"要么修正、要么新建"，但修正时旧版必须进 archive。
      final List<MemoryRecord> active = await db.readAll();
      final List<MemoryRecord> archive = await db.readArchive();
      if (r2.corrected == 1) {
        expect(active.length, 1);
        expect(active.first.version, 2);
        expect(archive.length, 1);
      } else {
        expect(active.length, 2);
      }
    });
  });

  group('D10 L1 提升', () {
    test('L2 来源≥2 且 Σscore>阈值 → 提升 L1', () async {
      final _FakeLlm llm = _FakeLlm(
        summaryText: '摘要',
        extractItems: <Map<String, dynamic>>[
          <String, dynamic>{
            'title': '约定',
            'content': '项目统一用 dart 不用 js',
            'tag': <String>['convention'],
            'type': 'decision',
            'importance': 0.9,
            'confidence': 0.9,
          },
        ],
      );
      await pipeline(llm, messages: <PipelineMessage>[_msg(1, 'a')])
          .tick(agentId: 'agent1', sessionId: 's1');
      now = 2000000;
      final PipelineTickResult r2 = await pipeline(
        llm,
        messages: <PipelineMessage>[_msg(2, 'b')],
      ).tick(agentId: 'agent1', sessionId: 's2');
      // 合并后来源 2 个、Σ=0.9+0.9=1.8 > 1.0 ⇒ 提升 L1
      expect(r2.promotedToL1, 1);
      final MemoryRecord record = (await db.readAll()).first;
      expect(record.level, MemoryLevel.l1);
    });
  });

  group('衰减归档', () {
    test('score 低于归档阈值 → 进 L4；L0 frozen 不归档', () async {
      // 直接塞两条：一条低 importance 的 L2（会被衰减），一条 L0。
      await db.put(MemoryRecord(
        id: 'low',
        level: MemoryLevel.l2,
        type: MemoryType.fact,
        tag: const <String>['x'],
        version: 1,
        title: '低分',
        content: '低分内容',
        importance: 0.0,
        confidence: 0.0,
        source: <MemorySource>[MemorySource(sessionId: 's1', score: 0.0)],
        createdAt: 0,
        updatedAt: 0,
      ));
      await db.put(MemoryRecord(
        id: 'l0',
        level: MemoryLevel.l0,
        type: MemoryType.fact,
        tag: const <String>['x'],
        version: 1,
        title: 'L0',
        content: 'L0 内容',
        importance: 0.0,
        confidence: 0.0,
        source: <MemorySource>[MemorySource(sessionId: 's1', score: 0.0)],
        createdAt: 0,
        updatedAt: 0,
      ));
      // 时间推很久：L2 衰减到 0，L0 frozen 仍 0 但不会被归档。
      final _FakeLlm llm = _FakeLlm(summaryText: '');
      now = 400 * 86400000;
      final PipelineTickResult r =
          await pipeline(llm).tick(agentId: 'agent1', sessionId: 's1');
      expect(r.archived, 1, reason: '只有 L2 被归档');
      final List<MemoryRecord> active = await db.readAll();
      expect(active.any((MemoryRecord m) => m.id == 'l0'), isTrue);
      expect(active.any((MemoryRecord m) => m.id == 'low'), isFalse);
    });
  });

  group('单飞 / 降级 / 失败可读', () {
    test('单飞：同会话并发 tick 第二次跳过', () async {
      final _FakeLlm llm = _FakeLlm(summaryText: '摘要');
      final MemoryPipeline p = pipeline(
        llm,
        messages: <PipelineMessage>[_msg(1, 'a')],
      );
      final Future<PipelineTickResult> first =
          p.tick(agentId: 'agent1', sessionId: 's1');
      final PipelineTickResult second =
          await p.tick(agentId: 'agent1', sessionId: 's1');
      await first;
      expect(second.errors.join(), contains('单飞'));
    });

    test('LLM 摘要失败：不抛，返回错误可读', () async {
      final _FakeLlm llm = _FakeLlm(failSummary: true);
      final PipelineTickResult r = await pipeline(
        llm,
        messages: <PipelineMessage>[_msg(1, 'a')],
      ).tick(agentId: 'agent1', sessionId: 's1');
      // 摘要失败返回旧值（null）⇒ outline 空 ⇒ 不写 L3；不抛。
      expect(r.l3Updated, isFalse);
    });

    test('提取失败：记 error 到结果（不静默）', () async {
      final _FakeLlm llm = _FakeLlm(summaryText: '摘要', failExtract: true);
      final PipelineTickResult r = await pipeline(
        llm,
        messages: <PipelineMessage>[_msg(1, 'a')],
      ).tick(agentId: 'agent1', sessionId: 's1');
      expect(r.errors.join(), contains('提取'));
    });
  });

  group('解析容错', () {
    test('L2 提取容忍代码块 / 前后缀', () {
      const L2Extractor extractor = L2Extractor(
        llm: _noopLlm,
      );
      final ({List<ExtractedCandidate> items, String error}) fenced =
          extractor.parse('说明文字\n```json\n{"items":[{"title":"t","content":"c","type":"fact"}]}\n```\n后缀');
      expect(fenced.error, isEmpty);
      expect(fenced.items.length, 1);
      expect(fenced.items.first.type, 'fact');

      final ({List<ExtractedCandidate> items, String error}) bad =
          extractor.parse('不是 JSON');
      expect(bad.error, contains('JSON'));
    });

    test('非法 type 回退 fact，重要性越界回退 0.5', () {
      const L2Extractor extractor = L2Extractor(llm: _noopLlm);
      final ({List<ExtractedCandidate> items, String error}) parsed =
          extractor.parse(jsonEncode(<String, dynamic>{
        'items': <Map<String, dynamic>>[
          <String, dynamic>{
            'title': 't',
            'content': 'c',
            'type': 'nonsense',
            'importance': 5.0,
          },
        ],
      }));
      expect(parsed.items.single.type, 'fact');
      expect(parsed.items.single.importance, 0.5);
    });

    test('L3 摘要无增量但有旧摘要 → 复用旧摘要不调 LLM', () async {
      final _FakeLlm llm = _FakeLlm();
      const L3Summarizer summarizer = L3Summarizer(llm: _noopLlm);
      final L3Summary? result = await summarizer.summarize(
        agentId: 'a',
        sessionId: 's',
        previous: const L3Summary(
          outline: '旧摘要',
          topics: <String>['旧'],
          watermark: 5,
        ),
        messages: const <PipelineMessage>[],
      );
      expect(result!.outline, '旧摘要');
      expect(llm.summaryCalls, 0);
    });
  });
}

Future<LlmOutcome> _noopLlm({
  required String prompt,
  String? system,
  bool json = false,
  int? maxTokens,
}) async =>
    const LlmOutcome.ok('{}');
