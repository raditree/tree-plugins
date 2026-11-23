import '../models/usage_call.dart';

/// 「LLM 调用」窗的**纯统计**口径（分组 / 筛选 / 分页 / 折线序列）。
///
/// 为什么不把这些逻辑写在 widget 里：三条口径（不同来源不混、不同模型不混、
/// 超过 20 条分页）都是"数据怎么被解释"的问题，放在这里就能脱离 Flutter 直接测。
///
/// **来源与模型是两个独立维度**：分组键恒为 `(source, model)`，所以
/// 「对话 · qwen3」与「内置压缩 · qwen3」是两条线，不会因为模型相同被并成一条；
/// 同理「对话 · qwen3」与「对话 · gpt」也各是各的线。
enum UsageMetric {
  /// 输入 + 输出（默认；"这次花了多少"）。
  total,

  /// 输入 token（上下文长度随调用推进）。
  prompt,

  /// 输出 token。
  completion,

  /// 耗时（毫秒；没有 duration_ms 的调用不参与这条线）。
  duration;

  String get label {
    switch (this) {
      case UsageMetric.total:
        return '总 tokens';
      case UsageMetric.prompt:
        return '输入';
      case UsageMetric.completion:
        return '输出';
      case UsageMetric.duration:
        return '耗时';
    }
  }

  /// 一次调用在这个指标下的值；null = 这条调用没有该指标（不画点）。
  double? valueOf(UsageCallView call) {
    switch (this) {
      case UsageMetric.total:
        return call.totalTokens.toDouble();
      case UsageMetric.prompt:
        return call.promptTokens.toDouble();
      case UsageMetric.completion:
        return call.completionTokens.toDouble();
      case UsageMetric.duration:
        return call.durationMs?.toDouble();
    }
  }
}

/// 折线上的一个点：[index] 是**该组内**的调用次序（0 基，按时间旧→新）。
class UsagePoint {
  const UsagePoint({required this.index, required this.value, this.call});

  final int index;

  /// 指标值（[UsageMetric] 决定口径）。
  final double value;

  /// 原始读数（悬浮/详情用；序列是纯数据，不依赖 UI）。
  final UsageCallView? call;
}

/// 一条折线 = 一个 `(source, model)` 组。
class UsageSeries {
  const UsageSeries({
    required this.source,
    required this.model,
    required this.points,
    required this.totalPrompt,
    required this.totalCompletion,
  });

  final String source;

  /// 空串 = 落库行没带模型名（老数据 / 实时帧）⇒ 图例显示「未知模型」。
  final String model;

  /// 该组的点（组内次序 = 时间旧→新）。
  final List<UsagePoint> points;

  final int totalPrompt;
  final int totalCompletion;

  /// 组标签：来源 + 模型（两者一起才是"不混杂"的完整身份）。
  String get label {
    final String sourceText = usageSourceLabel(source);
    return model.isEmpty ? '$sourceText · 未知模型' : '$sourceText · $model';
  }

  int get callCount => points.length;
}

/// 一次筛选后的快照（列表与图表共用同一份基数，避免"图上是全部、列表是筛选后"）。
class UsageStats {
  const UsageStats._();

  /// 列表每页条数（用户口径：超 20 分页）。
  static const int pageSize = 20;

  /// 全部来源（按出现顺序，`all` 由 UI 自己加）。
  static List<String> sourcesOf(List<UsageCallView> calls) {
    final Set<String> seen = <String>{};
    for (final UsageCallView call in calls) {
      seen.add(call.source);
    }
    return seen.toList(growable: false);
  }

  /// 全部模型（按出现顺序；空模型名保留为空串，由 UI 显示「未知模型」）。
  ///
  /// [source] 非空时只列该来源下出现过的模型（来源切换后模型下拉不该留着
  /// 与当前来源无交集的选项）。
  static List<String> modelsOf(List<UsageCallView> calls, {String? source}) {
    final Set<String> seen = <String>{};
    for (final UsageCallView call in calls) {
      if (source != null && call.source != source) continue;
      seen.add(call.model);
    }
    return seen.toList(growable: false);
  }

  /// 按来源 / 模型筛选；null = 不筛。返回值保持文件顺序（旧→新）。
  static List<UsageCallView> filter(
    List<UsageCallView> calls, {
    String? source,
    String? model,
  }) {
    if (source == null && model == null) return calls;
    return <UsageCallView>[
      for (final UsageCallView call in calls)
        if ((source == null || call.source == source) &&
            (model == null || call.model == model))
          call,
    ];
  }

  /// 分页（**新→旧**）：page 0 = 最近的一页。
  ///
  /// 调用方传的是文件顺序（旧→新），这里翻转后切片——列表默认就该先看最近的，
  /// 而页码从 0 开始最自然。
  static List<UsageCallView> pageOf(
    List<UsageCallView> calls,
    int page, {
    int size = pageSize,
  }) {
    if (calls.isEmpty || size <= 0) return const <UsageCallView>[];
    final List<UsageCallView> newestFirst = calls.reversed.toList(growable: false);
    final int start = page * size;
    if (start >= newestFirst.length) return const <UsageCallView>[];
    final int end =
        (start + size) > newestFirst.length ? newestFirst.length : start + size;
    return newestFirst.sublist(start, end);
  }

  /// 总页数（至少 1，便于 UI 显示 `第 1 / 1 页`）。
  static int pageCount(List<UsageCallView> calls, {int size = pageSize}) {
    if (calls.isEmpty || size <= 0) return 1;
    return (calls.length + size - 1) ~/ size;
  }

  /// 折线序列：按 `(source, model)` 分组，组内按时间旧→新编号。
  ///
  /// [source] / [model] 非空时先筛（图表跟随列表的筛选口径）。
  /// 没有该指标值的调用（如耗时缺失）不产点；整组没有点的组不返回。
  static List<UsageSeries> series(
    List<UsageCallView> calls, {
    required UsageMetric metric,
    String? source,
    String? model,
  }) {
    final List<UsageCallView> picked = filter(
      calls,
      source: source,
      model: model,
    );
    // LinkedHashMap 语义（Dart Map 默认保持插入顺序）：组的先后 = 首次出现的先后。
    final Map<String, List<UsageCallView>> grouped =
        <String, List<UsageCallView>>{};
    for (final UsageCallView call in picked) {
      grouped.putIfAbsent('${call.source}\u0000${call.model}', () => <UsageCallView>[])
          .add(call);
    }
    final List<UsageSeries> out = <UsageSeries>[];
    grouped.forEach((String _, List<UsageCallView> rows) {
      final List<UsagePoint> points = <UsagePoint>[];
      int totalPrompt = 0;
      int totalCompletion = 0;
      for (final UsageCallView call in rows) {
        totalPrompt += call.promptTokens;
        totalCompletion += call.completionTokens;
        final double? value = metric.valueOf(call);
        if (value == null) continue;
        points.add(
          UsagePoint(
            index: points.length,
            value: value,
            call: call,
          ),
        );
      }
      if (points.isEmpty) return;
      out.add(
        UsageSeries(
          source: rows.first.source,
          model: rows.first.model,
          points: points,
          totalPrompt: totalPrompt,
          totalCompletion: totalCompletion,
        ),
      );
    });
    return out;
  }
}
