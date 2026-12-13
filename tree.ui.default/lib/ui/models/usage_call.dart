/// 一次 LLM 调用的用量读数（**纯数据**：把两种来源形态归一到同一个模型上）。
///
/// 为什么要有它：核心每次调用 LLM 都会产出一条用量，但这块数据有**两种形态**，
/// 而看的人只关心"这一轮到底花了多少"：
/// 1. **实时帧**：WS `msg_usage` / `msg_end` 里的 `usage` map——键为 `prompt_tokens` /
///    `completion_tokens` / `total_tokens` / `max_tokens`，外加可选的 `cached_tokens`
///    （>0 才带）、`estimated`（true = 数值是本地估算）、`trimmed_messages`。
///    这种帧**没有** `source` / `model` / `at` / `duration_ms`，所以它们缺省为
///    `turn` / `''` / null / null。
/// 2. **落库历史**：`<会话目录>/usage.jsonl` 的一行——`at`(ISO-8601) / `source` /
///    `model` / `prompt_tokens` / `cached_tokens` / `completion_tokens` / `estimated` /
///    `duration_ms`。
///
/// **null ≠ 0**：`cached_tokens == null` 表示"端点根本没报这个字段"，与"命中了 0 个
/// token"是两件事，所以字段本身可空、UI 显示 `—` 而不是 `0`。`duration_ms` 同理。
///
/// 这个类是**自包含**的：不 import 任何 io / service，数据一律由接线方传入
/// （实时帧与 usage.jsonl 谁先到都能直接 `fromUsage` 吃下来）。
class UsageCallView {
  const UsageCallView({
    this.source = 'turn',
    this.model = '',
    this.promptTokens = 0,
    this.cachedTokens,
    this.completionTokens = 0,
    this.estimated = false,
    this.durationMs,
    this.at,
    this.builtinToolCalls = 0,
  });

  /// 调用来源：`turn`（对话）/ `compact`（内置压缩）/ `llm.call`（插件发起）/
  /// `plugin`（插件接管）；实时帧没有这个字段 ⇒ 默认 `turn`。
  final String source;

  /// 模型名（实时帧 / 老落库行可能没有 ⇒ 空串）。
  final String model;

  /// 输入（prompt）token 数。
  final int promptTokens;

  /// 缓存命中 token 数；**null = 端点没报这个字段**（≠ 0）。
  final int? cachedTokens;

  /// 输出（completion）token 数。
  final int completionTokens;

  /// 数值是否为本地估算（端点没给真实用量时由核心估算）。
  final bool estimated;

  /// 本次调用耗时（毫秒）；读数没带 ⇒ null。
  final int? durationMs;

  /// 这条读数的时间（实时帧没有 ⇒ null）。
  final DateTime? at;

  /// **内置工具调用次数**（三口径里的 ②：账单上的"工具费"）。
  ///
  /// 与 [promptTokens] / [completionTokens]（③ token）以及"账本行数"（① HTTP 请求
  /// 次数）**分开**：一次请求里端点可以跑 0~N 次内置工具，所以 ① 与 ② 不成比例；
  /// 反过来我们自己的函数工具每批都要再发一次请求 ⇒ ① 增而 ② 不增。
  ///
  /// 老账本行没有 `builtin_tool_calls` 这个键 ⇒ 0（加法键，不迁移、不改格式）。
  final int builtinToolCalls;

  /// 这次调用的总 token（输入 + 输出；不采信 `total_tokens` 字段，口径自洽）。
  int get totalTokens => promptTokens + completionTokens;

  /// 从**任意一种**形态的 map 解析（实时帧的 `usage` map 或 `usage.jsonl` 的一行）。
  ///
  /// 全程**不抛异常**：类型不对 / 解析不出 / 键缺失，一律退回默认值；只有真正
  /// "没有这个信息"（`cached_tokens` / `duration_ms` / `at` 缺失或 null）才留 null。
  factory UsageCallView.fromUsage(Map<String, dynamic> json) {
    return UsageCallView(
      source: _asString(json['source']) ?? 'turn',
      model: _asString(json['model']) ?? '',
      promptTokens: _asInt(json['prompt_tokens']) ?? 0,
      cachedTokens: _asInt(json['cached_tokens']),
      completionTokens: _asInt(json['completion_tokens']) ?? 0,
      estimated: _asBool(json['estimated']) ?? false,
      durationMs: _asInt(json['duration_ms']),
      at: _asTime(json['at']),
      builtinToolCalls: _asInt(json['builtin_tool_calls']) ?? 0,
    );
  }

  /// 逐项解析（实时帧列表 / usage.jsonl 每行 JSON 解码后的列表都能直接喂）；
  /// 非 Map 项（null、字符串、数字……）**跳过**，不抛异常。
  static List<UsageCallView> fromUsages(Iterable<Object?> raw) {
    final List<UsageCallView> out = <UsageCallView>[];
    for (final Object? item in raw) {
      if (item is! Map) continue;
      final Map<String, dynamic> map = <String, dynamic>{};
      item.forEach((Object? key, Object? value) {
        if (key != null) map[key.toString()] = value;
      });
      out.add(UsageCallView.fromUsage(map));
    }
    return out;
  }
}

/// 来源文案映射（`turn` 是实时帧的默认值，所以它也必须是"对话"）。
String usageSourceLabel(String source) {
  switch (source) {
    case 'turn':
      return '对话';
    case 'compact':
      return '内置压缩';
    case 'llm.call':
      return '插件 llm.call';
    case 'plugin':
      return '插件接管';
    default:
      return source;
  }
}

/// 千分位（`1234` → `1,234`；负数保留符号）：不引第三方，手写即可。
String formatTokenCount(int value) {
  final bool negative = value < 0;
  final String digits = value.abs().toString();
  final StringBuffer buffer = StringBuffer();
  for (int i = 0; i < digits.length; i++) {
    if (i > 0 && (digits.length - i) % 3 == 0) buffer.write(',');
    buffer.write(digits[i]);
  }
  return negative ? '-$buffer' : buffer.toString();
}

/// 耗时文案：`>= 1000ms` 折成秒（一位小数，`1800` → `1.8s`），否则毫秒（`832ms`）。
String formatDurationMs(int ms) {
  if (ms >= 1000) return '${(ms / 1000).toStringAsFixed(1)}s';
  return '${ms}ms';
}

/// 紧凑 token 文案（`12345` → `12.3k`）：图表轴与汇总条用，表格里仍用千分位。
String formatCompactTokens(int value) {
  if (value >= 1000000) return '${(value / 1000000).toStringAsFixed(1)}M';
  if (value >= 1000) return '${(value / 1000).toStringAsFixed(1)}k';
  return '$value';
}

// ---- 解析容错：类型不对 / 解析不出返回 null（由调用方决定默认值），永不抛异常 ----

String? _asString(Object? value) {
  if (value is! String) return null;
  final String trimmed = value.trim();
  return trimmed.isEmpty ? null : trimmed;
}

int? _asInt(Object? value) {
  if (value is int) return value;
  if (value is double) {
    if (value.isNaN || value.isInfinite) return null;
    return value.toInt();
  }
  if (value is String) {
    final String trimmed = value.trim();
    if (trimmed.isEmpty) return null;
    final int? asInt = int.tryParse(trimmed);
    if (asInt != null) return asInt;
    final double? asDouble = double.tryParse(trimmed);
    if (asDouble == null || asDouble.isNaN || asDouble.isInfinite) return null;
    return asDouble.toInt();
  }
  return null;
}

bool? _asBool(Object? value) {
  if (value is bool) return value;
  if (value is num) return value != 0;
  if (value is String) {
    switch (value.trim().toLowerCase()) {
      case 'true':
      case '1':
      case 'yes':
        return true;
      case 'false':
      case '0':
      case 'no':
      case '':
        return false;
    }
  }
  return null;
}

DateTime? _asTime(Object? value) {
  if (value is DateTime) return value;
  if (value is String) {
    final String trimmed = value.trim();
    return trimmed.isEmpty ? null : DateTime.tryParse(trimmed);
  }
  // 容错：少数调用方直接给 epoch 毫秒。
  if (value is num) return DateTime.fromMillisecondsSinceEpoch(value.toInt());
  return null;
}
