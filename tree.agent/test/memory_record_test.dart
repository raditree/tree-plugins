import 'package:test/test.dart';

import 'package:tree_agent_loop/src/memory/memory_config.dart';
import 'package:tree_agent_loop/src/memory/memory_record.dart';

MemoryRecord _record({
  MemoryLevel level = MemoryLevel.l2,
  int version = 1,
  double importance = 0.8,
  double confidence = 0.7,
  double relevance = 0.6,
  int createdAt = 0,
  int lastDecayAt = 0,
  List<MemorySource>? source,
  MemoryStatus status = MemoryStatus.active,
}) =>
    MemoryRecord(
      id: 'm1',
      level: level,
      type: MemoryType.fact,
      tag: const <String>['test'],
      version: version,
      title: '标题',
      content: '内容',
      importance: importance,
      confidence: confidence,
      relevance: relevance,
      source: source ?? <MemorySource>[MemorySource(sessionId: 's1', score: 0.7)],
      createdAt: createdAt,
      updatedAt: createdAt,
      lastDecayAt: lastDecayAt,
      status: status,
    );

void main() {
  group('score 惰性计算（D12：静态分 × 全局衰减）', () {
    test('静态分按权重归一，再乘衰减', () {
      final MemoryRecord r = _record();
      final double s = r.score(
        const MemoryConfig(),
        clock: () => 0,
      );
      // ageDays=0 ⇒ decay=1；
      // base = (0.35*0.8 + 0.20*0.7 + 0.20*0.6) / (0.35+0.20+0.20) = 0.72
      expect(s, closeTo(0.72, 0.0001));
    });

    test('L2 随时间整体衰减，L0 frozen 不衰减', () {
      const int day = 86400000;
      final MemoryRecord l2 = _record(createdAt: 0);
      final MemoryRecord l0 = _record(level: MemoryLevel.l0, createdAt: 0);
      final double l2Now = l2.score(const MemoryConfig(), clock: () => 0);
      final double l2Later = l2.score(const MemoryConfig(), clock: () => 30 * day);
      expect(l2Later, lessThan(l2Now));
      // 半衰期 30 天：30 天后衰减乘数 = 0.5 ⇒ 0.72 * 0.5
      expect(l2Later, closeTo(0.36, 0.001));
      expect(
        l0.score(const MemoryConfig(), clock: () => 0),
        closeTo(l0.score(const MemoryConfig(), clock: () => 365 * day), 0.0001),
      );
    });

    test('lastDecayAt 作为衰减锚点（活跃即续命）', () {
      const int day = 86400000;
      final MemoryRecord r = _record(createdAt: 0, lastDecayAt: 30 * day);
      final double s = r.score(const MemoryConfig(), clock: () => 30 * day);
      expect(s, closeTo(0.72, 0.0001));
    });

    test('衰减最终能把条目压到归档阈值以下', () {
      const int day = 86400000;
      final MemoryRecord r = _record(createdAt: 0);
      // base 0.72，半衰期 30 天；90 天后 0.72 * 0.125 = 0.09 < 0.15
      expect(
        r.score(const MemoryConfig(), clock: () => 90 * day),
        lessThan(const MemoryConfig().archiveThreshold),
      );
    });
  });

  group('schema 不变量（tag/type/version 强制）', () {
    test('缺 tag / 非法 type / version<1 → tryFromJson 返回 null', () {
      final Map<String, dynamic> base = _record().toJson();
      expect(MemoryRecord.tryFromJson(base), isNotNull);

      final Map<String, dynamic> noTag = Map<String, dynamic>.from(base)..remove('tag');
      expect(MemoryRecord.tryFromJson(noTag), isNull);

      final Map<String, dynamic> badType = Map<String, dynamic>.from(base)..['type'] = 'weird';
      expect(MemoryRecord.tryFromJson(badType), isNull);

      final Map<String, dynamic> badVersion = Map<String, dynamic>.from(base)..['version'] = 0;
      expect(MemoryRecord.tryFromJson(badVersion), isNull);
    });

    test('toJson → tryFromJson round-trip 保留字段', () {
      final MemoryRecord r = _record(
        source: <MemorySource>[
          MemorySource(sessionId: 's1', score: 0.8, messageIds: const <String>['msg1']),
          MemorySource(sessionId: 's2', score: 0.6),
        ],
      );
      final MemoryRecord? restored = MemoryRecord.tryFromJson(r.toJson());
      expect(restored, isNotNull);
      expect(restored!.version, 1);
      expect(restored.source.length, 2);
      expect(restored.source.first.messageIds, <String>['msg1']);
    });

    test('embeddings 按模型分槽 round-trip，旧单值 embedding 进 legacy 槽', () {
      final MemoryRecord r = MemoryRecord(
        id: 'm1',
        level: MemoryLevel.l2,
        type: MemoryType.fact,
        tag: const <String>['test'],
        version: 1,
        title: '标题',
        content: '内容',
        importance: 0.8,
        confidence: 0.7,
        source: <MemorySource>[MemorySource(sessionId: 's1', score: 0.7)],
        createdAt: 0,
        updatedAt: 0,
        embeddings: <String, List<double>>{
          'embed-a': <double>[1, 2],
          'embed-b': <double>[3, 4],
        },
        originalLevel: MemoryLevel.l1,
      );
      final MemoryRecord restored = MemoryRecord.tryFromJson(r.toJson())!;
      expect(restored.embeddingFor('embed-a'), <double>[1, 2]);
      expect(restored.embeddingFor('embed-b'), <double>[3, 4]);
      expect(restored.originalLevel, MemoryLevel.l1);

      final Map<String, dynamic> legacy = r.toJson()
        ..remove('embeddings')
        ..remove('original_level')
        ..['embedding'] = <double>[9, 9];
      final MemoryRecord old = MemoryRecord.tryFromJson(legacy)!;
      expect(old.embeddingFor(''), <double>[9, 9]);
      expect(old.originalLevel, isNull);
    });
  });

  group('D10 可复用判定（来源≥2 且 score 累加>阈值）', () {
    test('同会话重复来源只算一次、取最高分', () {
      final MemoryRecord r = _record(
        source: <MemorySource>[
          MemorySource(sessionId: 's1', score: 0.3),
          MemorySource(sessionId: 's1', score: 0.7),
        ],
      );
      expect(r.sourceCount, 1);
      expect(r.scoreSum, closeTo(0.7, 0.001));
    });

    test('来源数够但累加不够 → 不可复用；两者都够 → 可复用', () {
      final MemoryConfig cfg = const MemoryConfig(); // minSources=2, minScoreSum=1.0
      final MemoryRecord weak = _record(
        level: MemoryLevel.l1,
        source: <MemorySource>[
          MemorySource(sessionId: 's1', score: 0.3),
          MemorySource(sessionId: 's2', score: 0.4), // sum=0.7 < 1.0
        ],
      );
      expect(weak.reusableUnder(cfg), isFalse);

      final MemoryRecord strong = _record(
        level: MemoryLevel.l1,
        source: <MemorySource>[
          MemorySource(sessionId: 's1', score: 0.6),
          MemorySource(sessionId: 's2', score: 0.6), // sum=1.2 > 1.0
        ],
      );
      expect(strong.reusableUnder(cfg), isTrue);
    });

    test('L2 即使来源多也不可复用（只判 L1）', () {
      final MemoryRecord r = _record(
        level: MemoryLevel.l2,
        source: <MemorySource>[
          MemorySource(sessionId: 's1', score: 0.9),
          MemorySource(sessionId: 's2', score: 0.9),
        ],
      );
      expect(r.reusableUnder(const MemoryConfig()), isFalse);
    });

    test('阈值可从配置读（D11）', () {
      final MemoryConfig cfg = MemoryConfig(
        reuse: const ReuseConfig(minSources: 3, minScoreSum: 2.0),
      );
      final MemoryRecord r = _record(
        level: MemoryLevel.l1,
        source: <MemorySource>[
          MemorySource(sessionId: 's1', score: 0.9),
          MemorySource(sessionId: 's2', score: 0.9),
        ],
      );
      expect(r.reusableUnder(cfg), isFalse); // 来源数 2 < 3
    });
  });
}
