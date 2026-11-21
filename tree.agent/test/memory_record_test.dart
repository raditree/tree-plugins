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
  group('score 惰性计算（D7）', () {
    test('四维加权正确、可注入时钟', () {
      final MemoryRecord r = _record();
      final double s = r.score(
        const MemoryConfig(),
        clock: () => 0,
      );
      // ageDays=0 ⇒ decay=1；0.35*0.8 + 0.20*0.7 + 0.25*1 + 0.20*0.6
      expect(s, closeTo(0.28 + 0.14 + 0.25 + 0.12, 0.0001));
    });

    test('L2 随时间衰减，L0 frozen 不衰减', () {
      const int day = 86400000;
      final MemoryRecord l2 = _record(createdAt: 0);
      final MemoryRecord l0 = _record(level: MemoryLevel.l0, createdAt: 0);
      final double l2Now = l2.score(const MemoryConfig(), clock: () => 0);
      final double l2Later = l2.score(const MemoryConfig(), clock: () => 30 * day);
      expect(l2Later, lessThan(l2Now));
      // 半衰期 30 天：30 天后衰减项 ≈ 0.5 ⇒ 时间维贡献从 0.25 降到 0.125
      expect(l2Later, closeTo(0.28 + 0.14 + 0.125 + 0.12, 0.001));
      expect(
        l0.score(const MemoryConfig(), clock: () => 0),
        closeTo(l0.score(const MemoryConfig(), clock: () => 365 * day), 0.0001),
      );
    });

    test('lastDecayAt 作为衰减锚点（压缩/重置后重置时钟）', () {
      const int day = 86400000;
      final MemoryRecord r = _record(createdAt: 0, lastDecayAt: 30 * day);
      final double s = r.score(const MemoryConfig(), clock: () => 30 * day);
      expect(s, closeTo(0.28 + 0.14 + 0.25 + 0.12, 0.0001));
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
