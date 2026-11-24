import 'dart:convert';

import 'package:test/test.dart';

import 'package:tree_agent_loop/src/memory/memory_config.dart';

void main() {
  group('MemoryConfig 默认值（D7~D11）', () {
    test('默认即方案拍板值', () {
      const MemoryConfig c = MemoryConfig();
      expect(c.weights.sum, closeTo(0.75, 0.001)); // D12：三项相对权重
      expect(c.weights.importance, 0.35);
      expect(c.l0Threshold, 0.6);
      expect(c.archiveThreshold, 0.15);
      expect(c.confidenceDefault, 0.5);
      expect(c.halfLifeL0, 0); // frozen
      expect(c.halfLifeL1, 180);
      expect(c.halfLifeL2, 30);
      expect(c.topNL1, 10);
      expect(c.topNL2, 10);
      expect(c.l0BudgetTokens, 4000);
      expect(c.reuse.minSources, 2);
      expect(c.reuse.minScoreSum, 1.0);
      expect(c.cluster.similarity, 0.82);
      expect(c.cluster.lexicalJaccard, 0.6);
    });

    test('validate 默认配置合法', () {
      expect(const MemoryConfig().validate(), isNull);
    });

    test('权重和为 0 / 归档阈值 >= L0 / 来源数 < 2 都被拒', () {
      expect(
        MemoryConfig(
          weights: const ScoreWeights(
            importance: 0,
            confidence: 0,
            relevance: 0,
          ),
        ).validate(),
        contains('权重之和必须大于 0'),
      );
      expect(
        MemoryConfig(archiveThreshold: 0.7).validate(),
        contains('归档阈值必须小于'),
      );
      expect(
        MemoryConfig(reuse: const ReuseConfig(minSources: 1)).validate(),
        contains('最少来源会话数必须 ≥ 2'),
      );
      expect(
        MemoryConfig(l0BudgetTokens: 0).validate(),
        contains('预算必须 > 0'),
      );
    });
  });

  group('读容忍 / 写严格', () {
    test('缺字段的旧 config.json 补默认，不整份失败', () {
      final MemoryConfig c = MemoryConfig.decode(jsonEncode(<String, dynamic>{
        'l0_threshold': 0.8, // 只改一项
      }));
      expect(c.l0Threshold, 0.8);
      expect(c.topNL2, 10);
      expect(c.reuse.minScoreSum, 1.0);
    });

    test('非法值回退默认（权重和非法时单项仍保留各自值，validate 会拦）', () {
      final MemoryConfig c = MemoryConfig.decode(jsonEncode(<String, dynamic>{
        'l0_threshold': 5.0, // 越界 → 回退 0.6
        'top_n': <String, dynamic>{'L1': -3}, // 非法 → 回退 10
      }));
      expect(c.l0Threshold, 0.6);
      expect(c.topNL1, 10);
    });

    test('损坏文本 / 非 JSON 回默认', () {
      expect(MemoryConfig.decode('{bad').l0Threshold, 0.6);
      expect(MemoryConfig.decode('[]').topNL1, 10);
    });

    test('toJson → fromJson round-trip 保持全部字段', () {
      const MemoryConfig original = MemoryConfig(
        asyncLlmModel: 'extractor',
        embeddingModel: 'embed-1',
        l0BudgetTokens: 8000,
        reuse: ReuseConfig(minSources: 3, minScoreSum: 1.5),
      );
      final MemoryConfig restored = MemoryConfig.decode(jsonEncode(original.toJson()));
      expect(restored.asyncLlmModel, 'extractor');
      expect(restored.embeddingModel, 'embed-1');
      expect(restored.l0BudgetTokens, 8000);
      expect(restored.reuse.minSources, 3);
      expect(restored.reuse.minScoreSum, 1.5);
      expect(restored.validate(), isNull);
    });

    test('旧键 extract_llm_model 读取兼容，写盘只写新键', () {
      final MemoryConfig legacy = MemoryConfig.decode(
        jsonEncode(<String, dynamic>{'extract_llm_model': 'legacy-chat'}),
      );
      expect(legacy.asyncLlmModel, 'legacy-chat');
      expect(legacy.toJson().containsKey('async_llm_model'), isTrue);
      expect(legacy.toJson().containsKey('extract_llm_model'), isFalse);
    });
  });
}
