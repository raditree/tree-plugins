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

  /// 每次调用收到的 prompt（D19：断言"只吃新增量 + 带已有标题"）。
  final List<String> prompts = <String>[];

  Future<LlmOutcome> call({
    required String prompt,
    String? system,
    bool json = false,
    int? maxTokens,
  }) async {
    prompts.add(prompt);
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
    MemoryEmbedder? embedder,
    String? embeddingModelId,
  }) =>
      MemoryPipeline(
        db: db,
        readMessages: (String a, String s, int w) async =>
            messages.where((PipelineMessage m) => m.seq > w).toList(),
        llm: llm.call,
        embedder: embedder ??
            (List<String> inputs) async => EmbeddingBatch(
                  modelId: embeddingModelId ?? 'embed-test',
                  vectors: <List<double>>[
                    for (final String _ in inputs) <double>[1, 0, 0],
                  ],
                ),
        embeddingModelIdOf:
            embeddingModelId == null ? null : (_) => embeddingModelId,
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

    test('L3 overview 真的被向量化（D6：embedder 被调用、向量落盘）', () async {
      final _FakeLlm llm = _FakeLlm(summaryText: '用户偏好深色');
      int embedCalls = 0;
      final PipelineTickResult r = await pipeline(
        llm,
        messages: <PipelineMessage>[_msg(1, 'x')],
        embedder: (List<String> inputs) async {
          embedCalls++;
          return EmbeddingBatch(
            modelId: 'embed-test',
            vectors: <List<double>>[
              for (final String _ in inputs) <double>[0.1, 0.2, 0.3],
            ],
          );
        },
      ).tick(agentId: 'agent1', sessionId: 's1');
      expect(embedCalls, 1, reason: 'L3 outline 要向量化');
      expect(r.degraded, isFalse);

      final File overview =
          File('${dir.path}/data/agent1/s1/overview.json');
      final Map<String, dynamic> json =
          jsonDecode(await overview.readAsString()) as Map<String, dynamic>;
      expect((json['embedding'] as List).length, 3);
    });

    test('无 embedding 模型：L3 向量化失败 ⇒ degraded=true、不抛', () async {
      final _FakeLlm llm = _FakeLlm(summaryText: '摘要');
      final PipelineTickResult r = await pipeline(
        llm,
        messages: <PipelineMessage>[_msg(1, 'x')],
        embedder: (List<String> inputs) async =>
            throw Exception('没有 embedding 模型'),
      ).tick(agentId: 'agent1', sessionId: 's1');
      expect(r.degraded, isTrue);
      expect(r.l3Updated, isTrue, reason: '向量失败不影响摘要落盘');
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
      expect(record.lastDecayAt, 2000000, reason: 'D14：合并刷新衰减锚点');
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

      // lexical 阈值 0.6 下，"同 tag/type + 内容有一定重叠"应稳定判为同题 ⇒ 修正。
      // 早先这条用 if/else 兼容"可能新建"，恰好掩盖了阈值误用（0.82 当 Jaccard 阈值）。
      expect(r2.corrected, 1, reason: '应判为同题并修正');
      final List<MemoryRecord> active = await db.readAll();
      final List<MemoryRecord> archive = await db.readArchive();
      expect(active.length, 1);
      expect(active.first.version, 2);
      expect(active.first.needsReview, isTrue, reason: '修正过的标需复核');
      expect(archive.length, 1, reason: '旧版进 L4 可回溯');
      expect(archive.first.content, contains('深色'));
    });
  });

  group('embedding 分槽 / 回填（D13）', () {
    test('候选落库前批量向量化，写入当前模型槽', () async {
      final _FakeLlm llm = _FakeLlm(
        summaryText: '摘要',
        extractItems: <Map<String, dynamic>>[
          <String, dynamic>{
            'title': '偏好',
            'content': '用户偏好深色',
            'tag': <String>['preference'],
            'type': 'preference',
            'importance': 0.8,
            'confidence': 0.8,
          },
        ],
      );
      final PipelineTickResult r = await pipeline(
        llm,
        messages: <PipelineMessage>[_msg(1, 'x')],
        embeddingModelId: 'embed-a',
      ).tick(agentId: 'agent1', sessionId: 's1');
      expect(r.created, 1);
      final MemoryRecord record = (await db.readAll()).first;
      expect(record.embeddingFor('embed-a'), <double>[1, 0, 0]);
      expect(record.embeddings.length, 1);
    });

    test('切换模型保留旧槽，并为新模型回填', () async {
      await db.put(MemoryRecord(
        id: 'm1',
        level: MemoryLevel.l2,
        type: MemoryType.fact,
        tag: const <String>['x'],
        version: 1,
        title: '标题',
        content: '内容',
        importance: 0.5,
        confidence: 0.5,
        source: <MemorySource>[MemorySource(sessionId: 's1', score: 0.5)],
        createdAt: 0,
        updatedAt: 0,
        embeddings: const <String, List<double>>{
          'embed-a': <double>[1, 0, 0],
        },
      ));
      String model = 'embed-b';
      int calls = 0;
      final MemoryPipeline p = MemoryPipeline(
        db: db,
        readMessages: (String a, String s, int w) async => const <PipelineMessage>[],
        llm: _FakeLlm().call,
        embedder: (List<String> inputs) async {
          calls++;
          return EmbeddingBatch(
            modelId: model,
            vectors: <List<double>>[
              for (final String _ in inputs) <double>[0, 1, 0],
            ],
          );
        },
        embeddingModelIdOf: (_) => model,
        clock: () => now,
      );
      final PipelineTickResult r1 =
          await p.tick(agentId: 'agent1', sessionId: 's1');
      expect(r1.embedded, 1);
      expect(calls, 1);
      MemoryRecord record = (await db.readAll()).first;
      expect(record.embeddingFor('embed-a'), <double>[1, 0, 0]);
      expect(record.embeddingFor('embed-b'), <double>[0, 1, 0]);

      // 切回 embed-a：已有槽，不再重复生成。
      model = 'embed-a';
      final PipelineTickResult r2 =
          await p.tick(agentId: 'agent1', sessionId: 's1');
      expect(r2.embedded, 0);
      expect(calls, 1, reason: '旧模型槽命中，不应重复调用 embedding');
      record = (await db.readAll()).first;
      expect(record.embeddings.length, 2);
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
      expect(record.lastDecayAt, 2000000, reason: 'D14：提升刷新衰减锚点');
      // 提升不是"修正"：不应在 L4 archive 留旧 L2 垃圾（回归钉子）。
      expect(await db.readArchive(), isEmpty, reason: 'L2→L1 提升不写 archive');
    });

    test('L1 提升在后续 tick 幂等：已是 L1 不再提升、不重复写', () async {
      final _FakeLlm llm = _FakeLlm(
        summaryText: '摘要',
        extractItems: <Map<String, dynamic>>[
          <String, dynamic>{
            'title': '约定',
            'content': '项目统一用 dart',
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
      await pipeline(llm, messages: <PipelineMessage>[_msg(2, 'b')])
          .tick(agentId: 'agent1', sessionId: 's2');
      // 第三次 tick：条目已是 L1，promotableUnder 不再命中。
      now = 3000000;
      final PipelineTickResult r3 = await pipeline(
        llm,
        messages: <PipelineMessage>[_msg(3, 'c')],
      ).tick(agentId: 'agent1', sessionId: 's3');
      expect(r3.promotedToL1, 0);
      expect((await db.readAll()).first.level, MemoryLevel.l1);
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

  // ── M8 防回归（D19 水位/增量、D20 去重/矛盾合并）────────────────────
  group('D19 水位与增量', () {
    test('重启（新实例）后水位从 overview.json 恢复，不重扫旧消息', () async {
      final _FakeLlm llm = _FakeLlm(
        summaryText: '摘要',
        extractItems: <Map<String, dynamic>>[
          <String, dynamic>{
            'title': '深色主题',
            'content': '用户偏好深色配色',
            'tag': <String>['preference'],
            'type': 'preference',
            'importance': 0.8,
            'confidence': 0.8,
          },
        ],
      );
      final List<PipelineMessage> messages = <PipelineMessage>[_msg(1, 'a')];
      await pipeline(llm, messages: messages)
          .tick(agentId: 'agent1', sessionId: 's1');
      expect(llm.extractCalls, 1);

      // 换一个新实例 = 进程重启：内存水位清零，只能从 overview.json 读。
      final PipelineTickResult r2 = await pipeline(llm, messages: messages)
          .tick(agentId: 'agent1', sessionId: 's1');
      expect(r2.digested, 0, reason: '水位已落盘，旧消息不该再进管道');
      expect(llm.extractCalls, 1, reason: '没有新增量 ⇒ 不该再提取一次');
      expect((await db.readAll()).length, 1);
    });

    test('同一批消息两轮 tick 不新增条目', () async {
      final _FakeLlm llm = _FakeLlm(
        summaryText: '摘要',
        extractItems: <Map<String, dynamic>>[
          <String, dynamic>{
            'title': '约定',
            'content': '项目统一用 dart',
            'tag': <String>['convention'],
            'type': 'decision',
            'importance': 0.8,
            'confidence': 0.8,
          },
        ],
      );
      final MemoryPipeline p =
          pipeline(llm, messages: <PipelineMessage>[_msg(1, 'a')]);
      await p.tick(agentId: 'agent1', sessionId: 's1');
      now = 2000000;
      final PipelineTickResult r2 =
          await p.tick(agentId: 'agent1', sessionId: 's1');
      expect(r2.extracted, 0);
      expect(r2.created, 0);
      expect((await db.readAll()).length, 1);
    });

    test('L2 只吃增量，并把已有记忆标题给模型避重', () async {
      final _FakeLlm llm = _FakeLlm(
        summaryText: '摘要',
        extractItems: <Map<String, dynamic>>[
          <String, dynamic>{
            'title': '深色主题',
            'content': '用户偏好深色配色',
            'tag': <String>['preference'],
            'type': 'preference',
            'importance': 0.8,
            'confidence': 0.8,
          },
        ],
      );
      final MemoryPipeline p =
          pipeline(llm, messages: <PipelineMessage>[_msg(1, '我喜欢深色主题')]);
      await p.tick(agentId: 'agent1', sessionId: 's1');

      // 第二轮：只有 seq=2 是新消息。
      final MemoryPipeline p2 = pipeline(
        llm,
        messages: <PipelineMessage>[
          _msg(1, '我喜欢深色主题'),
          _msg(2, '我改用浅色'),
        ],
      );
      await p2.tick(agentId: 'agent1', sessionId: 's1');
      final String prompt = llm.prompts.last;
      expect(prompt, contains('我改用浅色'));
      expect(prompt, isNot(contains('我喜欢深色主题')),
          reason: '旧消息已消化，不该再喂给提取器');
      expect(prompt, contains('已有记忆标题'));
      expect(prompt, contains('深色主题'), reason: '已有标题要交给模型避重');
      expect(prompt, contains('tag 词表'));
    });
  });

  group('D20 去重加固与矛盾合并', () {
    test('tag / type 漂移不影响精确去重（旧实现会新建重复）', () async {
      final _FakeLlm llm = _FakeLlm(summaryText: '摘要');
      llm.extractItems = <Map<String, dynamic>>[
        <String, dynamic>{
          'title': '深色主题',
          'content': '用户偏好深色配色',
          'tag': <String>['preference'],
          'type': 'preference',
          'importance': 0.8,
          'confidence': 0.8,
        },
      ];
      await pipeline(llm, messages: <PipelineMessage>[_msg(1, 'a')])
          .tick(agentId: 'agent1', sessionId: 's1');

      // 同一个事实：tag 与 type 都漂了。
      llm.extractItems = <Map<String, dynamic>>[
        <String, dynamic>{
          'title': '深色主题',
          'content': '用户偏好深色配色',
          'tag': <String>['ui'],
          'type': 'fact',
          'importance': 0.6,
          'confidence': 0.6,
        },
      ];
      now = 2000000;
      final PipelineTickResult r2 =
          await pipeline(llm, messages: <PipelineMessage>[_msg(2, 'b')])
              .tick(agentId: 'agent1', sessionId: 's2');
      expect(r2.merged, 1);
      expect(r2.created, 0);
      expect((await db.readAll()).length, 1);
    });

    test('无 embedding 时措辞微调仍判同题（2-gram Dice 兜底 Jaccard）', () async {
      final _FakeLlm llm = _FakeLlm(summaryText: '摘要');
      llm.extractItems = <Map<String, dynamic>>[
        <String, dynamic>{
          'title': '深色主题',
          'content': '用户偏好深色主题，界面要暗色',
          'tag': <String>['preference'],
          'type': 'preference',
          'importance': 0.8,
          'confidence': 0.8,
        },
      ];
      // 无 embedding 模型 ⇒ 走词法。
      MemoryPipeline noEmbed(_FakeLlm l, List<PipelineMessage> messages) =>
          MemoryPipeline(
            db: db,
            readMessages: (String a, String s, int w) async =>
                messages.where((PipelineMessage m) => m.seq > w).toList(),
            llm: l.call,
            embedder: (List<String> inputs) async =>
                throw Exception('没有 embedding 模型'),
            clock: () => now,
          );
      await noEmbed(llm, <PipelineMessage>[_msg(1, 'a')])
          .tick(agentId: 'agent1', sessionId: 's1');

      // 短句：Jaccard 只有 ~0.57（低于 0.6），Dice 0.73 才兜得住。
      llm.extractItems = <Map<String, dynamic>>[
        <String, dynamic>{
          'title': '深色主题',
          'content': '用户偏好深色主题',
          'tag': <String>['preference'],
          'type': 'preference',
          'importance': 0.8,
          'confidence': 0.8,
        },
      ];
      now = 2000000;
      final PipelineTickResult r2 =
          await noEmbed(llm, <PipelineMessage>[_msg(2, 'b')])
              .tick(agentId: 'agent1', sessionId: 's2');
      expect(r2.corrected, 1, reason: '应判同题并做矛盾合并，而不是新建');
      expect((await db.readAll()).length, 1);
    });

    test('矛盾合并保留两种表述 + 日期，旧版进 L4，origins 记父级 id', () async {
      final _FakeLlm llm = _FakeLlm(summaryText: '摘要');
      llm.extractItems = <Map<String, dynamic>>[
        <String, dynamic>{
          'title': '配色偏好',
          'content': '用户偏好深色配色方案',
          'tag': <String>['preference'],
          'type': 'preference',
          'importance': 0.8,
          'confidence': 0.8,
        },
      ];
      // 旧表述记录于 11-20，改主意发生在 12-01 ⇒ 两种表述各自的日期必须都在。
      now = DateTime(2026, 11, 20, 9).millisecondsSinceEpoch;
      await pipeline(llm, messages: <PipelineMessage>[_msg(1, 'a')])
          .tick(agentId: 'agent1', sessionId: 's1');
      final String id = (await db.readAll()).single.id;

      llm.extractItems = <Map<String, dynamic>>[
        <String, dynamic>{
          'title': '配色偏好',
          'content': '用户现在偏好浅色配色方案',
          'tag': <String>['preference'],
          'type': 'preference',
          'importance': 0.95,
          'confidence': 0.9,
        },
      ];
      now = DateTime(2026, 12, 1, 10).millisecondsSinceEpoch;
      final PipelineTickResult r2 =
          await pipeline(llm, messages: <PipelineMessage>[_msg(2, 'b')])
              .tick(agentId: 'agent1', sessionId: 's1');
      expect(r2.corrected, 1);

      final MemoryRecord record = (await db.readAll()).single;
      expect(record.id, id);
      expect(record.version, 2);
      expect(record.content, contains('用户现在偏好浅色配色方案'),
          reason: '新表述在前');
      expect(record.content, contains('此前表述（2026-11-20）'));
      expect(record.content, contains('用户偏好深色配色方案'),
          reason: '旧表述必须保留，不许被覆盖');
      expect(record.needsReview, isTrue);
      expect(record.origins, <String>[id], reason: 'origins 只记父级 id');

      final List<MemoryRecord> archive = await db.readArchive();
      expect(archive.length, 1);
      expect(archive.first.content, '用户偏好深色配色方案');
    });

    test('精确重复（空白 / 大小写差异）必合并', () async {
      final _FakeLlm llm = _FakeLlm(summaryText: '摘要');
      llm.extractItems = <Map<String, dynamic>>[
        <String, dynamic>{
          'title': 'Dart 约定',
          'content': '项目统一用 Dart',
          'tag': <String>['convention'],
          'type': 'decision',
          'importance': 0.8,
          'confidence': 0.8,
        },
      ];
      await pipeline(llm, messages: <PipelineMessage>[_msg(1, 'a')])
          .tick(agentId: 'agent1', sessionId: 's1');
      llm.extractItems = <Map<String, dynamic>>[
        <String, dynamic>{
          'title': 'dart   约定',
          'content': '项目统一用  dart ',
          'tag': <String>['x'],
          'type': 'fact',
          'importance': 0.8,
          'confidence': 0.8,
        },
      ];
      now = 2000000;
      final PipelineTickResult r2 =
          await pipeline(llm, messages: <PipelineMessage>[_msg(2, 'b')])
              .tick(agentId: 'agent1', sessionId: 's2');
      expect(r2.merged, 1);
      expect((await db.readAll()).length, 1);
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
