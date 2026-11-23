import 'package:flutter_test/flutter_test.dart';

import 'package:tree_ui_default/ui/models/usage_call.dart';
import 'package:tree_ui_default/ui/services/usage_stats.dart';

/// 「LLM 调用」窗的纯统计口径：分组（来源 × 模型不混杂）、筛选、分页（超 20 分页）。
void main() {
  UsageCallView call({
    required String source,
    required String model,
    int prompt = 1000,
    int completion = 100,
    int? durationMs = 500,
    DateTime? at,
  }) =>
      UsageCallView(
        source: source,
        model: model,
        promptTokens: prompt,
        completionTokens: completion,
        durationMs: durationMs,
        at: at,
      );

  List<UsageCallView> sample() => <UsageCallView>[
        call(source: 'turn', model: 'qwen', prompt: 1000, completion: 100),
        call(source: 'compact', model: 'qwen', prompt: 9000, completion: 900),
        call(source: 'turn', model: 'gpt', prompt: 2000, completion: 200),
        call(source: 'turn', model: 'qwen', prompt: 3000, completion: 300),
        call(source: 'llm.call', model: 'gpt', prompt: 500, completion: 50),
      ];

  group('series：不同来源 / 不同模型不混杂', () {
    test('同模型不同来源 → 两条线', () {
      final List<UsageSeries> series = UsageStats.series(
        sample(),
        metric: UsageMetric.total,
      );
      final List<String> labels = series.map((UsageSeries s) => s.label).toList();
      expect(labels, contains('对话 · qwen'));
      expect(labels, contains('内置压缩 · qwen'));
      expect(labels.length, 4, reason: 'turn/qwen、compact/qwen、turn/gpt、llm.call/gpt');
    });

    test('同来源不同模型 → 两条线', () {
      final List<UsageSeries> series = UsageStats.series(
        sample(),
        metric: UsageMetric.total,
      );
      final Iterable<UsageSeries> turn =
          series.where((UsageSeries s) => s.source == 'turn');
      expect(turn.length, 2);
      expect(turn.map((UsageSeries s) => s.model).toSet(), <String>{'qwen', 'gpt'});
    });

    test('组内点数 = 该组调用数；合计口径按组累加', () {
      final List<UsageSeries> series = UsageStats.series(
        sample(),
        metric: UsageMetric.total,
      );
      final UsageSeries qwenTurn =
          series.firstWhere((UsageSeries s) => s.label == '对话 · qwen');
      expect(qwenTurn.points.length, 2);
      expect(qwenTurn.totalPrompt, 4000);
      expect(qwenTurn.totalCompletion, 400);
      expect(qwenTurn.points.map((UsagePoint p) => p.value), <double>[1100, 3300]);
    });

    test('空模型名 → 图例显示「未知模型」', () {
      final List<UsageSeries> series = UsageStats.series(
        <UsageCallView>[call(source: 'turn', model: '')],
        metric: UsageMetric.total,
      );
      expect(series.single.label, '对话 · 未知模型');
    });

    test('耗时指标：没有 duration_ms 的调用不产点', () {
      final List<UsageSeries> series = UsageStats.series(
        <UsageCallView>[
          call(source: 'turn', model: 'qwen', durationMs: 800),
          call(source: 'turn', model: 'qwen', durationMs: null),
        ],
        metric: UsageMetric.duration,
      );
      expect(series.single.points.length, 1);
      expect(series.single.points.single.value, 800);
    });

    test('整组没有该指标的点 ⇒ 不返回这条线', () {
      final List<UsageSeries> series = UsageStats.series(
        <UsageCallView>[call(source: 'turn', model: 'qwen', durationMs: null)],
        metric: UsageMetric.duration,
      );
      expect(series, isEmpty);
    });

    test('图表跟随筛选：只画当前来源的线', () {
      final List<UsageSeries> series = UsageStats.series(
        sample(),
        metric: UsageMetric.total,
        source: 'turn',
      );
      expect(
        series.every((UsageSeries s) => s.source == 'turn'),
        isTrue,
      );
    });
  });

  group('filter / 分页', () {
    test('按来源筛', () {
      final List<UsageCallView> rows =
          UsageStats.filter(sample(), source: 'turn');
      expect(rows.length, 3);
      expect(rows.every((UsageCallView c) => c.source == 'turn'), isTrue);
    });

    test('按来源 + 模型筛', () {
      final List<UsageCallView> rows =
          UsageStats.filter(sample(), source: 'turn', model: 'qwen');
      expect(rows.length, 2);
    });

    test('modelsOf 跟随来源（来源切换后不留死选项）', () {
      expect(
        UsageStats.modelsOf(sample(), source: 'compact').toSet(),
        <String>{'qwen'},
      );
    });

    test('超过 20 条分页：第 1 页是最近 20 条，且新→旧', () {
      final List<UsageCallView> rows = <UsageCallView>[
        for (int i = 1; i <= 25; i++)
          call(source: 'turn', model: 'qwen', prompt: i * 100, completion: 0),
      ];
      expect(UsageStats.pageCount(rows), 2);
      final List<UsageCallView> first = UsageStats.pageOf(rows, 0);
      expect(first.length, 20);
      expect(first.first.promptTokens, 2500, reason: '最新一条在最前');
      expect(first.last.promptTokens, 600);
      final List<UsageCallView> second = UsageStats.pageOf(rows, 1);
      expect(second.length, 5);
      expect(second.first.promptTokens, 500);
      expect(second.last.promptTokens, 100);
    });

    test('空列表 / 越界页', () {
      expect(UsageStats.pageCount(const <UsageCallView>[]), 1);
      expect(UsageStats.pageOf(const <UsageCallView>[], 0), isEmpty);
      expect(
        UsageStats.pageOf(
          <UsageCallView>[call(source: 'turn', model: 'qwen')],
          3,
        ),
        isEmpty,
      );
    });
  });
}
