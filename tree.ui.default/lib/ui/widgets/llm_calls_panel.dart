import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../app_radius.dart';
import '../models/usage_call.dart';
import '../services/context_reading_store.dart';
import '../services/conversation_view.dart';
import '../services/usage_log_files.dart';
import '../services/usage_stats.dart';

/// 右栏「LLM 调用」窗：把原来挤在对话顶部的**逐调用账本**搬到侧栏，
/// 给出可展开的完整读数、按 20 条分页的列表，以及按
/// `(来源, 模型)` 分组的折线统计图。
///
/// 三条硬口径（用户 2026-11-23）：
/// 1. **完整信息可展开**：列表一行是摘要，点开才铺满时间 / 输入 / 缓存 / 输出 /
///    总 tokens / 耗时 / 是否估算；不再像中栏那块只截最近 20 条。
/// 2. **超过 20 条分页**：每页 20 条、从最近一页开始，而不是无界长列表。
/// 3. **来源与模型不混杂**：折线图的分组键恒为 `(source, model)`，图例逐组列出；
///    列表也可按来源 / 模型筛选（筛选同时作用于图与表）。
///
/// 数据源是会话账本 `<数据根>/data/<agent>/<session>/usage.jsonl`（与核心
/// `UsageLog.record` 同一份契约），所以压缩 / 插件 `llm.call` 这些**没有对话帧**
/// 的调用也在里面；[refreshTrigger] 变化时重读尾部（见右栏的 `WorkspaceArea.usage`）。
class LlmCallsPanel extends StatefulWidget {
  const LlmCallsPanel({
    super.key,
    required this.agentId,
    required this.sessionId,
    this.refreshTrigger = 0,
    this.usageFileOverride,
  });

  /// 当前 agent（窗口按它 + [sessionId] 定位账本）。
  final String agentId;

  /// 当前会话。
  final String sessionId;

  /// 刷新触发计数：值一变就重读账本尾部（工具循环里每次落账都会推进）。
  final int refreshTrigger;

  /// 仅供测试：覆盖 `usage.jsonl` 路径（生产恒为 null）。
  final String? usageFileOverride;

  @override
  State<LlmCallsPanel> createState() => _LlmCallsPanelState();
}

class _LlmCallsPanelState extends State<LlmCallsPanel> {
  /// 账本读数（**文件顺序：旧 → 新**）。
  List<UsageCallView> _calls = const <UsageCallView>[];

  /// 读不到时的可读原因（空串 = 正常）。
  String _reason = '';

  /// 坏行数（崩溃截断 / 手改坏过）。
  int _skipped = 0;

  bool _loading = true;

  /// 筛选值：null = 全部。
  String? _source;
  String? _model;

  UsageMetric _metric = UsageMetric.total;

  /// 当前页（0 基，0 = 最近一页）。
  int _page = 0;

  /// 异步读数只认最后一次请求（切 agent / 切会话 / 连续刷新都可能并发）。
  int _loadToken = 0;

  @override
  void initState() {
    super.initState();
    // 上下文读数由中栏发布（见 [ContextReadingStore]）：它变了要重画这一条。
    ContextReadingStore.instance.addListener(_onContextReadingChanged);
    unawaited(_reload());
  }

  @override
  void dispose() {
    ContextReadingStore.instance.removeListener(_onContextReadingChanged);
    super.dispose();
  }

  /// 中栏发布了新的上下文读数（同一帧里可能来一条）：只重画，不复读账本。
  void _onContextReadingChanged() {
    if (!mounted) return;
    setState(() {});
  }

  @override
  void didUpdateWidget(covariant LlmCallsPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    final bool scopeChanged =
        oldWidget.agentId != widget.agentId ||
        oldWidget.sessionId != widget.sessionId;
    if (scopeChanged) {
      // 换 agent / 会话 = 换一份账：筛选与页码都回到初始态。
      _source = null;
      _model = null;
      _page = 0;
      unawaited(_reload());
      return;
    }
    if (oldWidget.refreshTrigger != widget.refreshTrigger) {
      unawaited(_reload(keepPage: true));
    }
  }

  Future<void> _reload({bool keepPage = false}) async {
    final int token = ++_loadToken;
    if (!_loading) setState(() => _loading = true);
    final UsageHistoryRead read = await UsageLogFiles.readRecent(
      agentId: widget.agentId,
      sessionId: widget.sessionId,
      lines: UsageLogFiles.statsLines,
      override: widget.usageFileOverride,
    );
    if (!mounted || token != _loadToken) return;
    setState(() {
      _calls = read.calls;
      _reason = read.ok ? '' : read.reason;
      _skipped = read.skippedLines;
      _loading = false;
      _pruneFilters();
      if (!keepPage) _page = 0;
      _page = _page.clamp(0, UsageStats.pageCount(_filtered) - 1);
    });
  }

  /// 筛选值在当前数据里不存在时退回「全部」（换会话 / 新来源后不留死选项）。
  void _pruneFilters() {
    if (_source != null && !_allSources.contains(_source)) _source = null;
    if (_model != null && !_models.contains(_model)) _model = null;
  }

  List<String> get _allSources => UsageStats.sourcesOf(_calls);

  List<String> get _models => UsageStats.modelsOf(_calls, source: _source);

  /// 当前筛选后的调用（旧 → 新；图与表共用这一份）。
  List<UsageCallView> get _filtered =>
      UsageStats.filter(_calls, source: _source, model: _model);

  List<UsageSeries> get _series =>
      UsageStats.series(_calls, metric: _metric, source: _source, model: _model);

  void _selectSource(String? value) {
    setState(() {
      _source = value;
      // 来源变了，原来选的模型可能不属于新来源 ⇒ 交给 _pruneFilters 处理。
      _pruneFilters();
      _page = 0;
    });
  }

  void _selectModel(String? value) {
    setState(() {
      _model = value;
      _page = 0;
    });
  }

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme cs = theme.colorScheme;
    final List<UsageCallView> filtered = _filtered;
    final int pages = UsageStats.pageCount(filtered);
    final int page = _page.clamp(0, pages - 1);
    final List<UsageCallView> rows = UsageStats.pageOf(filtered, page);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        if (_loading)
          const LinearProgressIndicator(minHeight: 2)
        else
          const SizedBox(height: 2),
        _buildContextBar(cs),
        _buildSummary(cs),
        _buildFilters(cs),
        _buildChart(theme),
        Divider(height: 1, thickness: 1, color: cs.outlineVariant),
        _buildPager(cs, page: page, pages: pages, total: filtered.length),
        Expanded(
          child: _buildList(cs, rows),
        ),
      ],
    );
  }

  /// 上下文读数条：**从对话页搬来的那一条**（用户 2026-12-06：「将对话页的上下文
  /// 数据显示移到右侧的 LLM 调用页」）。
  ///
  /// 口径与对话页原来那条完全一致：`prompt_tokens` = 最近一次请求的输入（即当时上下文
  /// 长度），`max_tokens` = 端点 / 模型给的上限（0 = 没给，只显示绝对值）。
  ///
  /// 数据源有两条，按可信度排序：
  /// 1. [ContextReadingStore]——中栏发布的实时读数（它握着 usage 帧与"详情里补一次"的
  ///    兜底，也才管得住"临时员工的读数不并进主 agent"这条硬口径）；
  /// 2. 账本里最近一次 `turn` 调用的输入长度——只看右栏（中栏还没发布过）时的兜底，
  ///    只有分子、没有分母，降级显示。
  Widget _buildContextBar(ColorScheme cs) {
    final ContextReading? reading =
        ContextReadingStore.instance.readingFor(widget.agentId, widget.sessionId) ??
        _ledgerContextReading();
    final int promptTokens = reading?.promptTokens ?? 0;
    final int maxTokens = reading?.maxTokens ?? 0;
    return Tooltip(
      message: '最近一次请求的输入 token（= 当时上下文长度）',
      waitDuration: const Duration(milliseconds: 600),
      child: Container(
        key: const ValueKey<String>('llm-calls-context'),
        height: 30,
        padding: const EdgeInsets.symmetric(horizontal: 10),
        decoration: BoxDecoration(
          color: cs.surfaceContainerHighest.withValues(alpha: 0.3),
          border: Border(
            bottom: BorderSide(color: cs.outlineVariant, width: 0.5),
          ),
        ),
        child: Row(
          children: <Widget>[
            Icon(Icons.data_usage, size: 14, color: cs.onSurfaceVariant),
            const SizedBox(width: 4),
            Text(
              '上下文',
              style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant),
            ),
            const SizedBox(width: 8),
            if (maxTokens > 0)
              Expanded(
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(AppRadius.pill),
                  child: LinearProgressIndicator(
                    value: (promptTokens / maxTokens).clamp(0.0, 1.0),
                    backgroundColor:
                        cs.surfaceContainerHighest.withValues(alpha: 0.5),
                    valueColor: AlwaysStoppedAnimation<Color>(
                      promptTokens > maxTokens * 0.9 ? cs.error : cs.primary,
                    ),
                    minHeight: 4,
                  ),
                ),
              ),
            const SizedBox(width: 8),
            Text(
              maxTokens > 0
                  ? '${formatCompactTokens(promptTokens)} / '
                        '${formatCompactTokens(maxTokens)}'
                  : (promptTokens > 0
                        ? formatCompactTokens(promptTokens)
                        : '暂无数据'),
              style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant),
            ),
          ],
        ),
      ),
    );
  }

  /// 账本兜底读数：最后一条 `turn` 调用的输入长度。
  ///
  /// 优先 `turn`（一次对话轮 = 当时主会话上下文）；没有 `turn` 记录时退到任意一次
  /// 有输入 token 的调用（压缩 / 插件 `llm.call` 也带输入，总比"暂无数据"有用）。
  ContextReading? _ledgerContextReading() {
    for (final UsageCallView call in _calls.reversed) {
      if (call.source != 'turn' || call.promptTokens <= 0) continue;
      return ContextReading(promptTokens: call.promptTokens, maxTokens: 0);
    }
    for (final UsageCallView call in _calls.reversed) {
      if (call.promptTokens <= 0) continue;
      return ContextReading(promptTokens: call.promptTokens, maxTokens: 0);
    }
    return null;
  }

  /// 汇总条：总数 / 输入合计 / 输出合计 / 内置工具合计 / 估算次数（+ 坏行数）。
  ///
  /// **三口径在这里并排出现**（用户 2026-12-12 拍板 P3）：
  /// - `调用` = ① HTTP 请求次数（账本行数，一行一次请求）；
  /// - `内置工具` = ② 该次请求里端点跑的内置工具次数（账单上的工具费）；
  /// - `输入` / `输出` = ③ 计费 token。
  ///
  /// ①② 共用同一个筛选范围（来源 / 模型），所以两列的差值就是"这个范围内有多少
  /// 工具费没体现在请求数上"。
  Widget _buildSummary(ColorScheme cs) {
    final List<UsageCallView> filtered = _filtered;
    int prompt = 0;
    int completion = 0;
    int estimated = 0;
    int builtin = 0;
    for (final UsageCallView call in filtered) {
      prompt += call.promptTokens;
      completion += call.completionTokens;
      if (call.estimated) estimated++;
      builtin += call.builtinToolCalls;
    }
    return Padding(
      padding: const EdgeInsets.fromLTRB(10, 8, 6, 4),
      child: Row(
        children: <Widget>[
          Expanded(
            child: Wrap(
              spacing: 10,
              runSpacing: 4,
              children: <Widget>[
                _MetricChip(label: '调用', value: '${filtered.length} 次'),
                if (builtin > 0)
                  _MetricChip(
                    key: const ValueKey<String>('llm-calls-builtin-summary'),
                    label: '内置工具',
                    value: '$builtin 次',
                    color: cs.primary,
                  ),
                _MetricChip(
                  label: '输入',
                  value: formatCompactTokens(prompt),
                ),
                _MetricChip(
                  label: '输出',
                  value: formatCompactTokens(completion),
                ),
                if (estimated > 0)
                  _MetricChip(
                    label: '估算',
                    value: '$estimated 次',
                    color: cs.tertiary,
                  ),
                if (_skipped > 0)
                  _MetricChip(
                    label: '坏行',
                    value: '$_skipped',
                    color: cs.error,
                  ),
              ],
            ),
          ),
          IconButton(
            key: const ValueKey<String>('llm-calls-refresh'),
            tooltip: '重新读取账本',
            visualDensity: VisualDensity.compact,
            icon: const Icon(Icons.refresh, size: 18),
            onPressed: () => unawaited(_reload(keepPage: true)),
          ),
        ],
      ),
    );
  }

  /// 筛选行：来源（四类 + 全部）/ 模型（当前来源下出现过的）/ 图表指标。
  Widget _buildFilters(ColorScheme cs) {
    final List<String> sources = _allSources;
    final List<String> models = _models;
    return Padding(
      padding: const EdgeInsets.fromLTRB(10, 0, 10, 6),
      child: Wrap(
        spacing: 6,
        runSpacing: 6,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: <Widget>[
          _Dropdown<String?>(
            key: const ValueKey<String>('llm-calls-source-filter'),
            value: _source,
            width: 132,
            items: <DropdownMenuItem<String?>>[
              const DropdownMenuItem<String?>(value: null, child: Text('全部来源')),
              for (final String source in sources)
                DropdownMenuItem<String?>(
                  value: source,
                  child: Text(usageSourceLabel(source)),
                ),
            ],
            onChanged: _selectSource,
          ),
          _Dropdown<String?>(
            key: const ValueKey<String>('llm-calls-model-filter'),
            value: _model,
            width: 150,
            items: <DropdownMenuItem<String?>>[
              const DropdownMenuItem<String?>(value: null, child: Text('全部模型')),
              for (final String model in models)
                DropdownMenuItem<String?>(
                  value: model,
                  child: Text(model.isEmpty ? '未知模型' : model),
                ),
            ],
            onChanged: _selectModel,
          ),
          for (final UsageMetric metric in UsageMetric.values)
            ChoiceChip(
              key: ValueKey<String>('llm-calls-metric-${metric.name}'),
              label: Text(metric.label, style: const TextStyle(fontSize: 11)),
              selected: _metric == metric,
              visualDensity: VisualDensity.compact,
              labelPadding: const EdgeInsets.symmetric(horizontal: 2),
              onSelected: (_) => setState(() => _metric = metric),
            ),
        ],
      ),
    );
  }

  /// 折线图 + 图例。**一条线 = 一个 (来源, 模型) 组**。
  Widget _buildChart(ThemeData theme) {
    final ColorScheme cs = theme.colorScheme;
    final List<UsageSeries> series = _series;
    if (series.isEmpty) {
      return SizedBox(
        height: 120,
        child: Center(
          child: Text(
            _calls.isEmpty ? '暂无调用数据' : '当前筛选下没有可绘制的调用',
            style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant),
          ),
        ),
      );
    }
    return Padding(
      padding: const EdgeInsets.fromLTRB(10, 0, 10, 4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          SizedBox(
            height: 132,
            child: CustomPaint(
              painter: _UsageSeriesPainter(
                series: series,
                metric: _metric,
                axisColor: cs.outlineVariant,
                labelColor: cs.onSurfaceVariant,
                gridColor: cs.outlineVariant.withValues(alpha: 0.45),
              ),
            ),
          ),
          const SizedBox(height: 2),
          Text(
            '横轴：各组调用次序（旧 → 新）　纵轴：${_metric.label}（各组独立成线，不混算）',
            style: TextStyle(fontSize: 9, color: cs.onSurfaceVariant),
          ),
          const SizedBox(height: 4),
          Wrap(
            spacing: 10,
            runSpacing: 3,
            children: <Widget>[
              for (int i = 0; i < series.length; i++)
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    Container(
                      width: 7,
                      height: 7,
                      decoration: BoxDecoration(
                        color: kUsageSeriesColors[i % kUsageSeriesColors.length],
                        shape: BoxShape.circle,
                      ),
                    ),
                    const SizedBox(width: 4),
                    Text(
                      '${series[i].label}（${series[i].callCount} 次）',
                      style: TextStyle(fontSize: 10, color: cs.onSurface),
                    ),
                  ],
                ),
            ],
          ),
        ],
      ),
    );
  }

  /// 分页条：`第 x / y 页 · 共 n 次`。
  Widget _buildPager(
    ColorScheme cs, {
    required int page,
    required int pages,
    required int total,
  }) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      child: Row(
        children: <Widget>[
          Text(
            '共 $total 次 · 每页 ${UsageStats.pageSize} 条',
            style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant),
          ),
          const Spacer(),
          IconButton(
            key: const ValueKey<String>('llm-calls-page-prev'),
            tooltip: '上一页',
            visualDensity: VisualDensity.compact,
            icon: const Icon(Icons.chevron_left, size: 18),
            onPressed: page > 0 ? () => setState(() => _page = page - 1) : null,
          ),
          Text(
            '${page + 1} / $pages',
            style: TextStyle(fontSize: 11, color: cs.onSurface),
          ),
          IconButton(
            key: const ValueKey<String>('llm-calls-page-next'),
            tooltip: '下一页',
            visualDensity: VisualDensity.compact,
            icon: const Icon(Icons.chevron_right, size: 18),
            onPressed: page < pages - 1
                ? () => setState(() => _page = page + 1)
                : null,
          ),
        ],
      ),
    );
  }

  Widget _buildList(ColorScheme cs, List<UsageCallView> rows) {
    if (rows.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
          child: Text(
            _reason.isNotEmpty
                ? _reason
                : (_calls.isEmpty ? '这个会话还没有 LLM 调用记录' : '当前筛选下没有调用记录'),
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 11, height: 1.4, color: cs.onSurfaceVariant),
          ),
        ),
      );
    }
    return ListView.builder(
      key: const ValueKey<String>('llm-calls-list'),
      padding: const EdgeInsets.fromLTRB(8, 2, 8, 8),
      itemCount: rows.length,
      itemBuilder: (BuildContext context, int index) =>
          _UsageCallTile(call: rows[index]),
    );
  }
}

/// 汇总条上的一格（小标签 + 值）。
class _MetricChip extends StatelessWidget {
  const _MetricChip({
    super.key,
    required this.label,
    required this.value,
    this.color,
  });

  final String label;
  final String value;
  final Color? color;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    final Color valueColor = color ?? cs.onSurface;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        Text(
          label,
          style: TextStyle(fontSize: 10, color: cs.onSurfaceVariant),
        ),
        const SizedBox(width: 3),
        Text(
          value,
          style: TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: valueColor),
        ),
      ],
    );
  }
}

/// 紧凑下拉（筛选行用）：统一宽度与字号，避免窄侧栏里换行跳动。
class _Dropdown<T> extends StatelessWidget {
  const _Dropdown({
    super.key,
    required this.value,
    required this.items,
    required this.onChanged,
    required this.width,
  });

  final T value;
  final List<DropdownMenuItem<T>> items;
  final ValueChanged<T?> onChanged;
  final double width;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return SizedBox(
      width: width,
      height: 30,
      child: DropdownButtonHideUnderline(
        child: DropdownButton<T>(
          value: value,
          isExpanded: true,
          isDense: true,
          style: TextStyle(fontSize: 11, color: cs.onSurface),
          items: items,
          onChanged: onChanged,
        ),
      ),
    );
  }
}

/// 一次调用：默认一行摘要，点开铺满全部字段（右栏宽度有限，展开才有意义）。
class _UsageCallTile extends StatefulWidget {
  const _UsageCallTile({required this.call});

  final UsageCallView call;

  @override
  State<_UsageCallTile> createState() => _UsageCallTileState();
}

class _UsageCallTileState extends State<_UsageCallTile> {
  bool _expanded = false;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    final UsageCallView call = widget.call;
    return Padding(
      padding: const EdgeInsets.only(bottom: 2),
      child: Material(
        color: cs.surfaceContainerHighest.withValues(alpha: 0.28),
        borderRadius: BorderRadius.circular(AppRadius.sm),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            InkWell(
              borderRadius: BorderRadius.circular(AppRadius.sm),
              onTap: () => setState(() => _expanded = !_expanded),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
                child: Row(
                  children: <Widget>[
                    Icon(
                      _expanded ? Icons.expand_less : Icons.expand_more,
                      size: 15,
                      color: cs.onSurfaceVariant,
                    ),
                    const SizedBox(width: 2),
                    SizedBox(
                      width: 56,
                      child: Text(
                        _clock(call.at),
                        style: TextStyle(fontSize: 10, color: cs.onSurfaceVariant),
                      ),
                    ),
                    Expanded(
                      child: Text(
                        '${usageSourceLabel(call.source)}'
                        '${call.model.isEmpty ? '' : ' · ${call.model}'}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 11, color: cs.onSurface),
                      ),
                    ),
                    if (call.estimated)
                      Padding(
                        padding: const EdgeInsets.only(right: 4),
                        child: Text(
                          '估算',
                          style: TextStyle(fontSize: 9, color: cs.tertiary),
                        ),
                      ),
                    Text(
                      '${formatTokenCount(call.totalTokens)} tok',
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w600,
                        color: cs.onSurface,
                      ),
                    ),
                    // ② 内置工具次数：**独立一列**，不和上面的 token 混算。
                    // 0 次显示 `—`（绝大多数请求）：placeholder 比 `0` 更能说明
                    // "这次没有工具费"，也不会让列表里全是 0 干扰视线。
                    SizedBox(
                      width: 44,
                      child: Text(
                        call.builtinToolCalls > 0
                            ? '工具 ${call.builtinToolCalls}'
                            : '—',
                        textAlign: TextAlign.right,
                        style: TextStyle(
                          fontSize: 10,
                          color: call.builtinToolCalls > 0
                              ? cs.primary
                              : cs.onSurfaceVariant,
                        ),
                      ),
                    ),
                    const SizedBox(width: 6),
                    SizedBox(
                      width: 46,
                      child: Text(
                        call.durationMs == null
                            ? '—'
                            : formatDurationMs(call.durationMs!),
                        textAlign: TextAlign.right,
                        style: TextStyle(fontSize: 10, color: cs.onSurfaceVariant),
                      ),
                    ),
                  ],
                ),
              ),
            ),
            if (_expanded) ...<Widget>[
              Divider(height: 1, thickness: 0.6, color: cs.outlineVariant),
              Padding(
                padding: const EdgeInsets.fromLTRB(8, 6, 8, 8),
                child: Wrap(
                  spacing: 14,
                  runSpacing: 6,
                  children: <Widget>[
                    _DetailCell(label: '时间', value: _fullTime(call.at)),
                    _DetailCell(label: '来源', value: usageSourceLabel(call.source)),
                    _DetailCell(
                      label: '模型',
                      value: call.model.isEmpty ? '未知模型' : call.model,
                    ),
                    _DetailCell(label: '输入', value: formatTokenCount(call.promptTokens)),
                    _DetailCell(
                      label: '缓存命中',
                      value: call.cachedTokens == null
                          ? '—'
                          : formatTokenCount(call.cachedTokens!),
                    ),
                    _DetailCell(
                      label: '输出',
                      value: formatTokenCount(call.completionTokens),
                    ),
                    _DetailCell(
                      label: '总计',
                      value: formatTokenCount(call.totalTokens),
                    ),
                    _DetailCell(
                      // ② 内置工具次数：与上面的 token（③）严格分开列
                      label: '内置工具',
                      value: call.builtinToolCalls > 0
                          ? '${call.builtinToolCalls} 次'
                          : '—',
                    ),
                    _DetailCell(
                      label: '耗时',
                      value: call.durationMs == null
                          ? '—'
                          : formatDurationMs(call.durationMs!),
                    ),
                    _DetailCell(
                      label: '数值来源',
                      value: call.estimated ? '本地估算' : '端点返回',
                    ),
                  ],
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  static String _clock(DateTime? at) {
    if (at == null) return '—';
    String two(int v) => v.toString().padLeft(2, '0');
    return '${two(at.hour)}:${two(at.minute)}:${two(at.second)}';
  }

  static String _fullTime(DateTime? at) {
    if (at == null) return '—';
    String two(int v) => v.toString().padLeft(2, '0');
    return '${at.year}-${two(at.month)}-${two(at.day)} '
        '${two(at.hour)}:${two(at.minute)}:${two(at.second)}';
  }
}

class _DetailCell extends StatelessWidget {
  const _DetailCell({required this.label, required this.value});

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        Text(
          label,
          style: TextStyle(fontSize: 9, height: 1.2, color: cs.onSurfaceVariant),
        ),
        Text(
          value,
          style: TextStyle(fontSize: 11, height: 1.25, color: cs.onSurface),
        ),
      ],
    );
  }
}

/// 折线配色：固定调色板（同一组在图表与图例里颜色恒定），超过 8 组循环复用。
const List<Color> kUsageSeriesColors = <Color>[
  Color(0xFF4F8EF7),
  Color(0xFFE8833A),
  Color(0xFF3BAF7E),
  Color(0xFFB45FD6),
  Color(0xFFD64550),
  Color(0xFF5BA7B8),
  Color(0xFF9A7B4F),
  Color(0xFF7B7F9E),
];

/// 折线图 painter：每条线一个 `(来源, 模型)` 组，横轴为组内调用次序。
class _UsageSeriesPainter extends CustomPainter {
  _UsageSeriesPainter({
    required this.series,
    required this.metric,
    required this.axisColor,
    required this.labelColor,
    required this.gridColor,
  });

  final List<UsageSeries> series;
  final UsageMetric metric;
  final Color axisColor;
  final Color labelColor;
  final Color gridColor;

  @override
  void paint(Canvas canvas, Size size) {
    const double leftPad = 38;
    const double rightPad = 6;
    const double topPad = 6;
    const double bottomPad = 6;
    final double chartWidth = math.max(1, size.width - leftPad - rightPad);
    final double chartHeight = math.max(1, size.height - topPad - bottomPad);

    double maxValue = 0;
    int maxPoints = 1;
    for (final UsageSeries s in series) {
      maxPoints = math.max(maxPoints, s.points.length);
      for (final UsagePoint p in s.points) {
        maxValue = math.max(maxValue, p.value);
      }
    }
    if (maxValue <= 0) maxValue = 1;

    // 横向网格 + 纵轴刻度（4 段）。
    final Paint gridPaint = Paint()
      ..color = gridColor
      ..strokeWidth = 0.6;
    final Paint axisPaint = Paint()
      ..color = axisColor
      ..strokeWidth = 0.8;
    const int steps = 4;
    for (int i = 0; i <= steps; i++) {
      final double t = i / steps;
      final double y = topPad + chartHeight * (1 - t);
      canvas.drawLine(
        Offset(leftPad, y),
        Offset(leftPad + chartWidth, y),
        i == 0 ? axisPaint : gridPaint,
      );
      _drawLabel(
        canvas,
        _yLabel(maxValue * t),
        Offset(leftPad - 4, y),
        alignRight: true,
      );
    }
    canvas.drawLine(
      Offset(leftPad, topPad),
      Offset(leftPad, topPad + chartHeight),
      axisPaint,
    );

    final double xMax = math.max(1, maxPoints - 1);
    for (int i = 0; i < series.length; i++) {
      final Color color = kUsageSeriesColors[i % kUsageSeriesColors.length];
      final Paint linePaint = Paint()
        ..color = color
        ..strokeWidth = 1.6
        ..style = PaintingStyle.stroke
        ..strokeJoin = StrokeJoin.round;
      final Path path = Path();
      bool started = false;
      for (final UsagePoint point in series[i].points) {
        final double x = leftPad + chartWidth * (point.index / xMax);
        final double y =
            topPad + chartHeight * (1 - (point.value / maxValue).clamp(0.0, 1.0));
        if (!started) {
          path.moveTo(x, y);
          started = true;
        } else {
          path.lineTo(x, y);
        }
        // 点：值越大越显眼，但保持小巧（右栏宽度有限）。
        canvas.drawCircle(Offset(x, y), 2.4, Paint()..color = color);
      }
      if (series[i].points.length > 1) canvas.drawPath(path, linePaint);
    }
  }

  /// 纵轴刻度文案（紧凑：`12.3k` / `1.8M`；耗时按毫秒 → 秒显示）。
  String _yLabel(double value) {
    if (metric == UsageMetric.duration) {
      if (value >= 1000) return '${(value / 1000).toStringAsFixed(1)}s';
      return '${value.round()}ms';
    }
    return formatCompactTokens(value.round());
  }

  void _drawLabel(
    Canvas canvas,
    String text,
    Offset anchor, {
    bool alignRight = false,
  }) {
    final TextPainter painter = TextPainter(
      text: TextSpan(
        text: text,
        style: TextStyle(fontSize: 8.5, color: labelColor),
      ),
      textDirection: TextDirection.ltr,
    )..layout();
    final double dx = alignRight
        ? anchor.dx - painter.width
        : anchor.dx;
    final double dy = anchor.dy - painter.height / 2;
    painter.paint(canvas, Offset(dx, dy));
  }

  @override
  bool shouldRepaint(covariant _UsageSeriesPainter oldDelegate) {
    return oldDelegate.series != series ||
        oldDelegate.metric != metric ||
        oldDelegate.axisColor != axisColor ||
        oldDelegate.labelColor != labelColor ||
        oldDelegate.gridColor != gridColor;
  }
}
