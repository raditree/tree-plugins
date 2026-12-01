import 'package:flutter/material.dart';

import '../../io/memory_api.dart';
import '../app_radius.dart';

/// 「agent 配置 → 记忆管理」页（AGENT-MEM M5，方案 §4.4 / §9.1）。
///
/// 四块内容：
/// 1. 管道状态（上次 tick / 计数 / 损坏跳过 / 降级提示）——只读，来自
///    `GET /memory/pipeline/status`；
/// 2. 检索（向量 / lexical 混合，`POST /memory/search`，可含 L4 归档）；
/// 3. 记忆列表（active / archived 切换）+ 手动创建 / 编辑 / 移入 L4；
/// 4. 记忆配置（**全部阈值 / 权重 / 预算 / TOP N**，D11：没有硬编码常量），
///    保存走 `PATCH /memory-config`，下一次管道 tick / 快照重建生效。
///
/// 模型选择（embedding / 提取 LLM）刻意留在「模型配置」tab：两处都能写同一份
/// `config.json` 会在 IndexedStack 常挂的两页间互相覆盖，模型键只保留一个写入口。
class AgentMemoryPanel extends StatefulWidget {
  const AgentMemoryPanel({super.key, required this.agentId});

  /// 所属顶层 agent ID（空 = 未选 agent，给空态）。
  final String agentId;

  @override
  State<AgentMemoryPanel> createState() => _AgentMemoryPanelState();
}

class _AgentMemoryPanelState extends State<AgentMemoryPanel> {
  bool _loading = true;
  bool _needsAgent = false;
  String? _loadError;

  /// 列表（每条 = `{record, score}`）。
  List<Map<String, dynamic>> _records = <Map<String, dynamic>>[];

  /// 是否浏览 L4 归档（status=archived）。
  bool _showArchive = false;

  /// 管道状态。
  Map<String, dynamic> _pipeline = <String, dynamic>{};

  /// 记忆配置与后端默认值（恢复默认用）。
  Map<String, dynamic> _config = <String, dynamic>{};
  Map<String, dynamic> _defaults = <String, dynamic>{};

  /// 数值控件（按配置路径缓存，加载 / 恢复默认时回填）。
  final Map<String, TextEditingController> _controllers =
      <String, TextEditingController>{};

  /// 检索。
  final TextEditingController _searchController = TextEditingController();
  bool _searching = false;
  String? _searchError;
  List<Map<String, dynamic>> _searchResults = <Map<String, dynamic>>[];
  bool _searchIncludeArchive = false;
  bool _searchTouched = false;

  bool _savingConfig = false;

  @override
  void initState() {
    super.initState();
    if (widget.agentId.trim().isEmpty) {
      _loading = false;
      _needsAgent = true;
      return;
    }
    _loadAll();
  }

  @override
  void dispose() {
    for (final TextEditingController c in _controllers.values) {
      c.dispose();
    }
    _searchController.dispose();
    super.dispose();
  }

  Future<void> _loadAll() async {
    setState(() {
      _loading = true;
      _loadError = null;
    });
    try {
      final Map<String, dynamic> listData = await MemoryApi.list(
        widget.agentId,
        status: _showArchive ? 'archived' : 'active',
      );
      final Map<String, dynamic> pipeline = await MemoryApi.pipelineStatus(
        widget.agentId,
      );
      final Map<String, dynamic> configData = await MemoryApi.getConfig(
        widget.agentId,
      );
      if (!mounted) return;
      _records = <Map<String, dynamic>>[
        for (final dynamic entry
            in (listData['records'] as List<dynamic>?) ?? const <dynamic>[])
          if (entry is Map)
            entry.map((dynamic k, dynamic v) => MapEntry(k.toString(), v)),
      ];
      _pipeline = pipeline;
      _config = (configData['config'] as Map<dynamic, dynamic>?)?.map(
            (dynamic k, dynamic v) => MapEntry(k.toString(), v),
          ) ??
          <String, dynamic>{};
      _defaults = (configData['defaults'] as Map<dynamic, dynamic>?)?.map(
            (dynamic k, dynamic v) => MapEntry(k.toString(), v),
          ) ??
          <String, dynamic>{};
      _fillConfigControllers(_config);
      setState(() {
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _loadError = '$e';
      });
    }
  }

  /// 只重拉列表（增删改 / 切换 active·archived 后用）。
  Future<void> _reloadRecords() async {
    try {
      final Map<String, dynamic> data = await MemoryApi.list(
        widget.agentId,
        status: _showArchive ? 'archived' : 'active',
      );
      if (!mounted) return;
      setState(() {
        _records = <Map<String, dynamic>>[
          for (final dynamic entry
              in (data['records'] as List<dynamic>?) ?? const <dynamic>[])
            if (entry is Map)
              entry.map((dynamic k, dynamic v) => MapEntry(k.toString(), v)),
        ];
      });
    } catch (e) {
      if (!mounted) return;
      _showSnackBar('列表刷新失败：$e');
    }
  }

  // ── 配置控件 ──────────────────────────────────────────────────────────

  /// 取路径上的数值（`a.b.c` 逐层下钻），缺失回 [fallback]。
  num _valueOf(Map<String, dynamic> source, String path, num fallback) {
    Object? cursor = source;
    for (final String part in path.split('.')) {
      if (cursor is! Map) return fallback;
      cursor = cursor[part];
    }
    return cursor is num ? cursor : fallback;
  }

  /// 把配置值回填到控件（已有 controller 直接改文本，保留光标外状态）。
  void _fillConfigControllers(Map<String, dynamic> config) {
    const Map<String, num> fields = <String, num>{
      'weights.importance': 0.35,
      'weights.confidence': 0.20,
      'weights.relevance': 0.20,
      'l0_threshold': 0.6,
      'archive_threshold': 0.15,
      'confidence_default': 0.5,
      'half_life_days.L0': 0,
      'half_life_days.L1': 180,
      'half_life_days.L2': 30,
      'top_n.L1': 10,
      'top_n.L2': 10,
      'l0_budget_tokens': 4000,
      'reuse.min_sources': 2,
      'reuse.min_score_sum': 1.0,
      'cluster.similarity': 0.82,
      'cluster.lexical_jaccard': 0.6,
      'cluster.tag_overlap_min': 1,
    };
    fields.forEach((String path, num fallback) {
      final String text = _formatNum(_valueOf(config, path, fallback));
      final TextEditingController? existing = _controllers[path];
      if (existing != null) {
        existing.text = text;
      } else {
        _controllers[path] = TextEditingController(text: text);
      }
    });
  }

  static String _formatNum(num value) {
    if (value is int || value == value.roundToDouble()) {
      return value is int ? '$value' : '${value.toInt()}';
    }
    return '$value';
  }

  static num _parse(String text, {required bool asInt}) {
    final String trimmed = text.trim();
    return asInt
        ? (int.tryParse(trimmed) ?? double.parse(trimmed))
        : (double.tryParse(trimmed) ?? num.parse(trimmed));
  }

  /// 组装整份配置补丁（只含阈值键，模型键归「模型配置」tab 写）。
  Map<String, dynamic> _configPatch() {
    final Map<String, num> parsed = <String, num>{};
    for (final MapEntry<String, TextEditingController> entry
        in _controllers.entries) {
      final String path = entry.key;
      final bool asInt = path == 'half_life_days.L0' ||
          path == 'half_life_days.L1' ||
          path == 'half_life_days.L2' ||
          path == 'top_n.L1' ||
          path == 'top_n.L2' ||
          path == 'l0_budget_tokens' ||
          path == 'reuse.min_sources' ||
          path == 'cluster.tag_overlap_min';
      final num value;
      try {
        value = _parse(entry.value.text, asInt: asInt);
      } on FormatException {
        throw FormatException('「$path」不是有效数字：${entry.value.text}');
      }
      parsed[path] = value;
    }
    return <String, dynamic>{
      'weights': <String, dynamic>{
        'importance': parsed['weights.importance'],
        'confidence': parsed['weights.confidence'],
        'relevance': parsed['weights.relevance'],
      },
      'l0_threshold': parsed['l0_threshold'],
      'archive_threshold': parsed['archive_threshold'],
      'confidence_default': parsed['confidence_default'],
      'half_life_days': <String, dynamic>{
        'L0': parsed['half_life_days.L0'],
        'L1': parsed['half_life_days.L1'],
        'L2': parsed['half_life_days.L2'],
      },
      'top_n': <String, dynamic>{
        'L1': parsed['top_n.L1'],
        'L2': parsed['top_n.L2'],
      },
      'l0_budget_tokens': parsed['l0_budget_tokens'],
      'reuse': <String, dynamic>{
        'min_sources': parsed['reuse.min_sources'],
        'min_score_sum': parsed['reuse.min_score_sum'],
      },
      'cluster': <String, dynamic>{
        'similarity': parsed['cluster.similarity'],
        'lexical_jaccard': parsed['cluster.lexical_jaccard'],
        'tag_overlap_min': parsed['cluster.tag_overlap_min'],
      },
    };
  }

  Future<void> _saveConfig() async {
    if (_savingConfig) return;
    final Map<String, dynamic> patch;
    try {
      patch = _configPatch();
    } on FormatException catch (e) {
      _showSnackBar('${e.message}（请填写数字）');
      return;
    }
    setState(() => _savingConfig = true);
    try {
      final Map<String, dynamic> data = await MemoryApi.updateConfig(
        widget.agentId,
        patch,
      );
      if (!mounted) return;
      setState(() {
        _config = (data['config'] as Map<dynamic, dynamic>?)?.map(
              (dynamic k, dynamic v) => MapEntry(k.toString(), v),
            ) ??
            _config;
      });
      _fillConfigControllers(_config);
      _showSnackBar('记忆配置已保存（下一次 tick / 快照重建生效）');
    } catch (e) {
      if (!mounted) return;
      _showSnackBar('保存失败：$e');
    } finally {
      if (mounted) setState(() => _savingConfig = false);
    }
  }

  Future<void> _restoreDefaults() async {
    if (_defaults.isEmpty) return;
    setState(() => _savingConfig = true);
    try {
      await MemoryApi.updateConfig(widget.agentId, _defaults);
      await _loadAll();
      if (!mounted) return;
      _showSnackBar('已恢复默认记忆配置');
    } catch (e) {
      if (!mounted) return;
      _showSnackBar('恢复默认失败：$e');
    } finally {
      if (mounted) setState(() => _savingConfig = false);
    }
  }

  // ── 记忆读写 ──────────────────────────────────────────────────────────

  Future<void> _search() async {
    final String query = _searchController.text.trim();
    if (query.isEmpty) {
      _showSnackBar('请输入检索内容');
      return;
    }
    setState(() {
      _searching = true;
      _searchError = null;
      _searchTouched = true;
    });
    try {
      final Map<String, dynamic> data = await MemoryApi.search(
        widget.agentId,
        query,
        includeArchive: _searchIncludeArchive,
      );
      if (!mounted) return;
      setState(() {
        _searching = false;
        _searchResults = <Map<String, dynamic>>[
          for (final dynamic entry
              in (data['results'] as List<dynamic>?) ?? const <dynamic>[])
            if (entry is Map)
              entry.map((dynamic k, dynamic v) => MapEntry(k.toString(), v)),
        ];
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _searching = false;
        _searchError = '$e';
      });
    }
  }

  Future<void> _createMemory() async {
    final Map<String, dynamic>? draft = await showDialog<Map<String, dynamic>>(
      context: context,
      builder: (BuildContext context) => const _MemoryEditDialog(),
    );
    if (draft == null) return;
    try {
      await MemoryApi.create(widget.agentId, draft);
      if (!mounted) return;
      _showSnackBar('已新建记忆');
      await _reloadRecords();
    } catch (e) {
      if (!mounted) return;
      _showSnackBar('新建失败：$e');
    }
  }

  Future<void> _editMemory(Map<String, dynamic> record) async {
    final Map<String, dynamic>? draft = await showDialog<Map<String, dynamic>>(
      context: context,
      builder: (BuildContext context) => _MemoryEditDialog(record: record),
    );
    if (draft == null) return;
    final String id = '${record['id'] ?? ''}';
    if (id.isEmpty) return;
    try {
      await MemoryApi.update(widget.agentId, id, draft);
      if (!mounted) return;
      _showSnackBar('已保存（version 自增，旧版进 L4）');
      await _reloadRecords();
    } catch (e) {
      if (!mounted) return;
      _showSnackBar('保存失败：$e');
    }
  }

  Future<void> _archiveMemory(Map<String, dynamic> record) async {
    final String id = '${record['id'] ?? ''}';
    if (id.isEmpty) return;
    final bool? ok = await showDialog<bool>(
      context: context,
      builder: (BuildContext context) => AlertDialog(
        title: const Text('移入 L4 归档？'),
        content: Text(
          '「${record['title'] ?? id}」将移入归档层，不再注入快照；'
          '检索时打开「包含归档」仍可召回。',
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('移入 L4'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    try {
      await MemoryApi.archive(widget.agentId, id);
      if (!mounted) return;
      _showSnackBar('已移入 L4 归档');
      await _reloadRecords();
    } catch (e) {
      if (!mounted) return;
      _showSnackBar('归档失败：$e');
    }
  }

  void _showSnackBar(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message), duration: const Duration(seconds: 2)),
    );
  }

  // ── 视图 ──────────────────────────────────────────────────────────────

  @override
  Widget build(BuildContext context) {
    return Column(
      children: <Widget>[
        _buildHeader(),
        Divider(height: 1, thickness: 1, color: Theme.of(context).dividerColor),
        Expanded(child: _buildBody()),
      ],
    );
  }

  Widget _buildHeader() {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return Container(
      height: 40,
      padding: const EdgeInsets.only(left: 12, right: 4),
      child: Row(
        children: <Widget>[
          Expanded(
            child: Text(
              '记忆管理',
              style: TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w600,
                color: cs.onSurface,
              ),
            ),
          ),
          IconButton(
            key: const ValueKey<String>('memory-refresh'),
            tooltip: '刷新记忆与管道状态',
            visualDensity: VisualDensity.compact,
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints(minWidth: 26, minHeight: 26),
            icon: const Icon(Icons.refresh, size: 16),
            onPressed: _loading ? null : _loadAll,
          ),
          const SizedBox(width: 4),
          FilledButton.icon(
            key: const ValueKey<String>('memory-config-save'),
            onPressed: _loading || _loadError != null || _savingConfig
                ? null
                : _saveConfig,
            icon: _savingConfig
                ? const SizedBox(
                    width: 14,
                    height: 14,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.save_outlined, size: 16),
            label: Text(_savingConfig ? '保存中' : '保存配置'),
            style: FilledButton.styleFrom(
              visualDensity: VisualDensity.compact,
              padding: const EdgeInsets.symmetric(horizontal: 10),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildBody() {
    if (_needsAgent) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Text(
            '请先在左侧选择或创建一个 Agent，再管理它的记忆',
            textAlign: TextAlign.center,
            style: TextStyle(
              fontSize: 12,
              color: Theme.of(context).colorScheme.onSurfaceVariant,
            ),
          ),
        ),
      );
    }
    if (_loading) {
      return const Center(child: CircularProgressIndicator(strokeWidth: 2));
    }
    if (_loadError != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Text(
                '记忆加载失败',
                style: TextStyle(
                  fontSize: 13,
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 4),
              Text(
                '$_loadError',
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 11,
                  color: Theme.of(context).colorScheme.outline,
                ),
              ),
              const SizedBox(height: 8),
              TextButton.icon(
                onPressed: _loadAll,
                icon: const Icon(Icons.refresh, size: 16),
                label: const Text('重试', style: TextStyle(fontSize: 12)),
              ),
            ],
          ),
        ),
      );
    }
    final ColorScheme cs = Theme.of(context).colorScheme;
    return ListView(
      padding: const EdgeInsets.all(10),
      children: <Widget>[
        _buildPipelineCard(cs),
        const SizedBox(height: 14),
        _buildSearchSection(cs),
        const SizedBox(height: 14),
        _buildRecordsSection(cs),
        const SizedBox(height: 14),
        _buildConfigSection(cs),
      ],
    );
  }

  Widget _sectionTitle(String text) => Text(
    text,
    style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
  );

  Widget _buildPipelineCard(ColorScheme cs) {
    final Map<String, dynamic> counts =
        (_pipeline['counts'] as Map<dynamic, dynamic>?)?.map(
              (dynamic k, dynamic v) => MapEntry(k.toString(), v),
            ) ??
            <String, dynamic>{};
    final Map<String, dynamic> byLevel =
        (counts['by_level'] as Map<dynamic, dynamic>?)?.map(
              (dynamic k, dynamic v) => MapEntry(k.toString(), v),
            ) ??
            <String, dynamic>{};
    final Map<String, dynamic> cfg =
        (_pipeline['config'] as Map<dynamic, dynamic>?)?.map(
              (dynamic k, dynamic v) => MapEntry(k.toString(), v),
            ) ??
            <String, dynamic>{};
    final Map<String, dynamic>? lastTick =
        (_pipeline['last_tick'] as Map<dynamic, dynamic>?)?.map(
          (dynamic k, dynamic v) => MapEntry(k.toString(), v),
        );
    final String embedding = '${cfg['embedding_model'] ?? ''}'.trim();
    final int corrupt = (_pipeline['corrupt_skipped'] as num?)?.toInt() ?? 0;

    Widget row(String label, String value) => Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          SizedBox(
            width: 84,
            child: Text(
              label,
              style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
            ),
          ),
          Expanded(
            child: Text(value, style: const TextStyle(fontSize: 12)),
          ),
        ],
      ),
    );

    final List<String> levelParts = <String>[
      for (final String level in <String>['L0', 'L1', 'L2', 'L3'])
        if ((byLevel[level] as num?)?.toInt() != null)
          '$level ${(byLevel[level] as num).toInt()}',
    ];

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: cs.surfaceContainerHighest.withValues(alpha: 0.3),
        borderRadius: BorderRadius.circular(AppRadius.md),
        border: Border.all(color: cs.outlineVariant, width: 0.5),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          const Text(
            '管道状态',
            style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
          ),
          const SizedBox(height: 4),
          row(
            '条目',
            'active ${(counts['active'] as num?)?.toInt() ?? 0} · '
                'archived ${(counts['archived'] as num?)?.toInt() ?? 0}',
          ),
          if (levelParts.isNotEmpty) row('分层', levelParts.join(' · ')),
          row(
            '上次 tick',
            lastTick == null
                ? '还没有消化记录'
                : '${lastTick['at'] ?? ''} · ${lastTick['counts'] ?? ''}',
          ),
          row('向量模型', embedding.isEmpty ? '未配置（lexical 降级）' : embedding),
          if (corrupt > 0) row('损坏跳过', '$corrupt 条（见 pipeline.log）'),
        ],
      ),
    );
  }

  Widget _buildSearchSection(ColorScheme cs) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        _sectionTitle('检索'),
        const SizedBox(height: 6),
        Row(
          children: <Widget>[
            Expanded(
              child: TextField(
                key: const ValueKey<String>('memory-search-input'),
                controller: _searchController,
                decoration: const InputDecoration(
                  hintText: '关键词 / 语义检索',
                  isDense: true,
                  border: OutlineInputBorder(),
                ),
                onSubmitted: (_) => _search(),
              ),
            ),
            const SizedBox(width: 6),
            FilledButton.tonal(
              key: const ValueKey<String>('memory-search-button'),
              onPressed: _searching ? null : _search,
              style: FilledButton.styleFrom(
                visualDensity: VisualDensity.compact,
                padding: const EdgeInsets.symmetric(horizontal: 12),
              ),
              child: _searching
                  ? const SizedBox(
                      width: 14,
                      height: 14,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Text('检索', style: TextStyle(fontSize: 12)),
            ),
          ],
        ),
        Row(
          children: <Widget>[
            Checkbox(
              value: _searchIncludeArchive,
              visualDensity: VisualDensity.compact,
              onChanged: (bool? value) {
                setState(() => _searchIncludeArchive = value == true);
              },
            ),
            Text(
              '包含 L4 归档',
              style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
            ),
            const Spacer(),
            if (_searchTouched)
              TextButton(
                onPressed: () {
                  setState(() {
                    _searchTouched = false;
                    _searchResults = <Map<String, dynamic>>[];
                    _searchError = null;
                  });
                },
                style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                ),
                child: const Text('清空结果', style: TextStyle(fontSize: 12)),
              ),
          ],
        ),
        if (_searchError != null)
          Text(
            '检索失败：$_searchError',
            style: TextStyle(fontSize: 11, color: cs.error),
          ),
        if (_searchTouched && _searchError == null && !_searching)
          if (_searchResults.isEmpty)
            Text(
              '没有命中（向量 × 词法 × score 混合；无向量模型时回退词法）',
              style: TextStyle(fontSize: 11, color: cs.outline),
            )
          else
            for (final Map<String, dynamic> hit in _searchResults)
              _buildRecordCard(
                cs,
                ((hit['record'] as Map<dynamic, dynamic>?) ?? <dynamic, dynamic>{})
                    .map((dynamic k, dynamic v) => MapEntry(k.toString(), v)),
                score: (hit['score'] as num?)?.toDouble(),
                readonly: true,
              ),
      ],
    );
  }

  Widget _buildRecordsSection(ColorScheme cs) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Row(
          children: <Widget>[
            Expanded(child: _sectionTitle('记忆（${_showArchive ? 'L4 归档' : '生效中'}）')),
            TextButton.icon(
              key: const ValueKey<String>('memory-create'),
              onPressed: _createMemory,
              icon: const Icon(Icons.add, size: 16),
              label: const Text('新建', style: TextStyle(fontSize: 12)),
              style: TextButton.styleFrom(
                visualDensity: VisualDensity.compact,
                padding: const EdgeInsets.symmetric(horizontal: 8),
              ),
            ),
            Row(
              children: <Widget>[
                Text(
                  '归档',
                  style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                ),
                Switch(
                  key: const ValueKey<String>('memory-archive-switch'),
                  value: _showArchive,
                  onChanged: _loading
                      ? null
                      : (bool value) {
                          setState(() => _showArchive = value);
                          _reloadRecords();
                        },
                ),
              ],
            ),
          ],
        ),
        if (_records.isEmpty)
          Text(
            _showArchive
                ? '归档里还没有条目。'
                : '还没有记忆：消息落库后异步管道会自动归纳，也可以手动新建。',
            style: TextStyle(fontSize: 11, color: cs.outline),
          )
        else
          for (final Map<String, dynamic> entry in _records)
            _buildRecordCard(
              cs,
              ((entry['record'] as Map<dynamic, dynamic>?) ?? <dynamic, dynamic>{})
                  .map((dynamic k, dynamic v) => MapEntry(k.toString(), v)),
              score: (entry['score'] as num?)?.toDouble(),
              readonly: _showArchive,
            ),
      ],
    );
  }

  /// 记录时间（D16）：与插件侧 `memoryTimeLabel` 同格式；更新时间不同日才显示。
  String _memoryTimeText(Map<String, dynamic> record) {
    String dateOf(Object? raw) {
      final int millis = raw is num ? raw.toInt() : 0;
      if (millis <= 0) return '';
      final DateTime t = DateTime.fromMillisecondsSinceEpoch(millis);
      final String month = t.month.toString().padLeft(2, '0');
      final String day = t.day.toString().padLeft(2, '0');
      return '${t.year.toString().padLeft(4, '0')}-$month-$day';
    }

    final String created = dateOf(record['created_at']);
    final String updated = dateOf(record['updated_at']);
    if (created.isEmpty) return updated.isEmpty ? '' : '更新 $updated';
    if (updated.isEmpty || updated == created) return '记录 $created';
    return '记录 $created · 更新 $updated';
  }

  Widget _buildRecordCard(
    ColorScheme cs,
    Map<String, dynamic> record, {
    double? score,
    bool readonly = false,
  }) {
    final String id = '${record['id'] ?? ''}';
    final String title = '${record['title'] ?? ''}'.trim();
    final String content = '${record['content'] ?? ''}'.trim();
    final List<dynamic> tag =
        (record['tag'] as List<dynamic>?) ?? const <dynamic>[];
    final bool needsReview = record['needs_review'] == true;
    final String level = '${record['level'] ?? ''}';
    final String type = '${record['type'] ?? ''}';
    final String timeText = _memoryTimeText(record);
    return Container(
      margin: const EdgeInsets.only(top: 6),
      padding: const EdgeInsets.all(8),
      decoration: BoxDecoration(
        color: cs.surfaceContainerHighest.withValues(alpha: 0.22),
        borderRadius: BorderRadius.circular(AppRadius.sm),
        border: Border.all(color: cs.outlineVariant, width: 0.5),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              _badge(cs, level.isEmpty ? '?' : level),
              const SizedBox(width: 4),
              _badge(cs, type),
              if (needsReview) ...<Widget>[
                const SizedBox(width: 4),
                _badge(cs, '待复核', error: true),
              ],
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  title.isEmpty ? content : title,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ),
              if (score != null)
                Text(
                  score.toStringAsFixed(3),
                  style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant),
                ),
              if (!readonly) ...<Widget>[
                IconButton(
                  key: ValueKey<String>('memory-edit-$id'),
                  tooltip: '编辑 / 修正（version 自增）',
                  visualDensity: VisualDensity.compact,
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints(
                    minWidth: 26,
                    minHeight: 26,
                  ),
                  icon: const Icon(Icons.edit_outlined, size: 14),
                  onPressed: () => _editMemory(record),
                ),
                IconButton(
                  key: ValueKey<String>('memory-archive-$id'),
                  tooltip: '移入 L4 归档',
                  visualDensity: VisualDensity.compact,
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints(
                    minWidth: 26,
                    minHeight: 26,
                  ),
                  icon: const Icon(Icons.inventory_2_outlined, size: 14),
                  onPressed: () => _archiveMemory(record),
                ),
              ],
            ],
          ),
          if (timeText.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 2),
              child: Text(
                timeText,
                style: TextStyle(fontSize: 10, color: cs.outline),
              ),
            ),
          if (title.isNotEmpty && content.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 2),
              child: Text(
                content,
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant),
              ),
            ),
          if (tag.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 3),
              child: Wrap(
                spacing: 4,
                runSpacing: 3,
                children: <Widget>[
                  for (final dynamic t in tag) _badge(cs, '$t'),
                ],
              ),
            ),
        ],
      ),
    );
  }

  Widget _badge(ColorScheme cs, String text, {bool error = false}) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
      decoration: BoxDecoration(
        color: error
            ? cs.errorContainer
            : cs.secondaryContainer.withValues(alpha: 0.6),
        borderRadius: BorderRadius.circular(AppRadius.xs),
      ),
      child: Text(
        text,
        style: TextStyle(
          fontSize: 10,
          color: error ? cs.onErrorContainer : cs.onSecondaryContainer,
        ),
      ),
    );
  }

  Widget _buildConfigSection(ColorScheme cs) {
    final int budget = (_valueOf(_config, 'l0_budget_tokens', 4000)).toInt();
    final String embedding =
        '${_config['embedding_model'] ?? ''}'.trim();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Row(
          children: <Widget>[
            Expanded(child: _sectionTitle('记忆配置（全部阈值）')),
            TextButton(
              key: const ValueKey<String>('memory-config-defaults'),
              onPressed: _savingConfig ? null : _restoreDefaults,
              style: TextButton.styleFrom(
                visualDensity: VisualDensity.compact,
                padding: const EdgeInsets.symmetric(horizontal: 8),
              ),
              child: const Text('恢复默认', style: TextStyle(fontSize: 12)),
            ),
          ],
        ),
        Text(
          '模型选择（embedding / 提取 LLM）在「模型配置」tab；'
          '这里调的是 score 权重、注入预算、衰减、归档、聚类与可复用判据。'
          'L0 预算当前 $budget token${embedding.isEmpty ? '，向量未启用' : ''}。',
          style: TextStyle(fontSize: 11, color: cs.outline),
        ),
        const SizedBox(height: 6),
        _buildConfigGroup(
          title: '注入与归档',
          fields: <_ConfigField>[
            _ConfigField('weights.importance', '静态分权重 · importance'),
            _ConfigField('weights.confidence', '静态分权重 · confidence'),
            _ConfigField('weights.relevance', '静态分权重 · relevance'),
            _ConfigField('l0_threshold', 'L0 全量注入阈值'),
            _ConfigField('archive_threshold', '归档阈值（低于进 L4）'),
            _ConfigField('confidence_default', '置信度缺省值'),
          ],
        ),
        _buildConfigGroup(
          title: '预算与 TOP N',
          fields: <_ConfigField>[
            _ConfigField('l0_budget_tokens', 'L0 注入预算（tokens）', asInt: true),
            _ConfigField('top_n.L1', 'L1 注入条数', asInt: true),
            _ConfigField('top_n.L2', 'L2 注入条数', asInt: true),
          ],
        ),
        _buildConfigGroup(
          title: '衰减（天）',
          fields: <_ConfigField>[
            _ConfigField('half_life_days.L0', 'L0 半衰期（0 = 冻结）', asInt: true),
            _ConfigField('half_life_days.L1', 'L1 半衰期', asInt: true),
            _ConfigField('half_life_days.L2', 'L2 半衰期', asInt: true),
          ],
        ),
        _buildConfigGroup(
          title: '聚类与可复用（高级）',
          fields: <_ConfigField>[
            _ConfigField('cluster.similarity', '同题余弦阈值'),
            _ConfigField('cluster.lexical_jaccard', '无向量 Jaccard 阈值'),
            _ConfigField('cluster.tag_overlap_min', 'tag 交集下限', asInt: true),
            _ConfigField('reuse.min_sources', '可复用最少来源会话数', asInt: true),
            _ConfigField('reuse.min_score_sum', '可复用来源 score 累加阈值'),
          ],
        ),
      ],
    );
  }

  Widget _buildConfigGroup({
    required String title,
    required List<_ConfigField> fields,
  }) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.only(top: 4),
      child: ExpansionTile(
        tilePadding: EdgeInsets.zero,
        // 顶部留 8：输入框浮动 label 有半个字高画在框顶之上，ExpansionTile
        // 会在 body 顶边裁掉它（只露出下半截字），留白后 label 完整可见。
        childrenPadding: const EdgeInsets.only(top: 8, bottom: 6),
        shape: const Border(),
        collapsedShape: const Border(),
        title: Text(
          title,
          style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
        ),
        children: <Widget>[
          for (final _ConfigField field in fields)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: TextField(
                key: ValueKey<String>('memory-config-${field.path}'),
                controller: _controllers[field.path],
                keyboardType: TextInputType.numberWithOptions(
                  decimal: !field.asInt,
                ),
                decoration: InputDecoration(
                  labelText: field.label,
                  isDense: true,
                  // 显式圆角：OutlineInputBorder() 默认 4，比 APP 控件档 8 小一档
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(AppRadius.sm),
                  ),
                  helperText: field.asInt ? '整数' : '0~1 的小数',
                  helperStyle: TextStyle(fontSize: 10, color: cs.outline),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// 一个配置数值控件（路径 + 显示名 + 是否整数）。
class _ConfigField {
  const _ConfigField(this.path, this.label, {this.asInt = false});

  final String path;
  final String label;
  final bool asInt;
}

/// 手动新建 / 编辑记忆的对话框（return = POST / PATCH 的请求体）。
class _MemoryEditDialog extends StatefulWidget {
  const _MemoryEditDialog({this.record});

  /// 非空 = 编辑（PATCH）；空 = 新建（POST）。
  final Map<String, dynamic>? record;

  @override
  State<_MemoryEditDialog> createState() => _MemoryEditDialogState();
}

class _MemoryEditDialogState extends State<_MemoryEditDialog> {
  late final TextEditingController _title;
  late final TextEditingController _content;
  late final TextEditingController _tag;
  late String _type;
  late String _level;
  late double _importance;

  @override
  void initState() {
    super.initState();
    final Map<String, dynamic> record =
        widget.record ?? const <String, dynamic>{};
    _title = TextEditingController(text: '${record['title'] ?? ''}');
    _content = TextEditingController(text: '${record['content'] ?? ''}');
    final List<dynamic> tag =
        (record['tag'] as List<dynamic>?) ?? const <dynamic>[];
    _tag = TextEditingController(
      text: <String>[for (final dynamic t in tag) '$t'].join(', '),
    );
    _type = '${record['type'] ?? 'fact'}';
    _level = '${record['level'] ?? 'L2'}';
    _importance = (record['importance'] as num?)?.toDouble() ?? 0.6;
  }

  @override
  void dispose() {
    _title.dispose();
    _content.dispose();
    _tag.dispose();
    super.dispose();
  }

  static const List<String> _types = <String>[
    'fact',
    'preference',
    'decision',
    'procedure',
    'entity',
    'summary',
  ];

  @override
  Widget build(BuildContext context) {
    final bool editing = widget.record != null;
    return AlertDialog(
      title: Text(editing ? '编辑记忆（version 自增）' : '新建记忆'),
      content: SizedBox(
        width: 420,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              TextField(
                key: const ValueKey<String>('memory-edit-title'),
                controller: _title,
                decoration: const InputDecoration(
                  labelText: '标题（一句话）',
                  isDense: true,
                  border: OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 8),
              TextField(
                key: const ValueKey<String>('memory-edit-content'),
                controller: _content,
                maxLines: 4,
                minLines: 2,
                decoration: const InputDecoration(
                  labelText: '正文（一点一条）',
                  isDense: true,
                  border: OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 8),
              TextField(
                key: const ValueKey<String>('memory-edit-tag'),
                controller: _tag,
                decoration: const InputDecoration(
                  labelText: '标签（逗号分隔；type 必备）',
                  isDense: true,
                  border: OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 8),
              Row(
                children: <Widget>[
                  Expanded(
                    child: DropdownButtonFormField<String>(
                      key: const ValueKey<String>('memory-edit-type'),
                      initialValue: _types.contains(_type) ? _type : 'fact',
                      isExpanded: true,
                      decoration: const InputDecoration(
                        labelText: 'type',
                        isDense: true,
                        border: OutlineInputBorder(),
                      ),
                      items: <DropdownMenuItem<String>>[
                        for (final String t in _types)
                          DropdownMenuItem<String>(value: t, child: Text(t)),
                      ],
                      onChanged: (String? value) =>
                          setState(() => _type = value ?? 'fact'),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: DropdownButtonFormField<String>(
                      key: const ValueKey<String>('memory-edit-level'),
                      initialValue: _level == 'L0' || _level == 'L1'
                          ? _level
                          : 'L2',
                      isExpanded: true,
                      decoration: const InputDecoration(
                        labelText: 'level',
                        isDense: true,
                        border: OutlineInputBorder(),
                      ),
                      items: const <DropdownMenuItem<String>>[
                        DropdownMenuItem<String>(
                          value: 'L0',
                          child: Text('L0 显式长期'),
                        ),
                        DropdownMenuItem<String>(
                          value: 'L1',
                          child: Text('L1 长期共享'),
                        ),
                        DropdownMenuItem<String>(
                          value: 'L2',
                          child: Text('L2 会话记忆'),
                        ),
                      ],
                      onChanged: (String? value) =>
                          setState(() => _level = value ?? 'L2'),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Row(
                children: <Widget>[
                  const Text('importance', style: TextStyle(fontSize: 12)),
                  Expanded(
                    child: Slider(
                      key: const ValueKey<String>('memory-edit-importance'),
                      value: _importance.clamp(0, 1),
                      divisions: 20,
                      label: _importance.toStringAsFixed(2),
                      onChanged: (double value) =>
                          setState(() => _importance = value),
                    ),
                  ),
                  Text(
                    _importance.toStringAsFixed(2),
                    style: const TextStyle(fontSize: 12),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
      actions: <Widget>[
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(
          key: const ValueKey<String>('memory-edit-submit'),
          onPressed: () {
            final List<String> tags = <String>[
              for (final String part in _tag.text.split(','))
                if (part.trim().isNotEmpty) part.trim(),
            ];
            final Map<String, dynamic> body = <String, dynamic>{
              'title': _title.text.trim(),
              'content': _content.text.trim(),
              'tag': tags.isEmpty ? <String>['manual'] : tags,
              'type': _type,
              'importance': _importance,
              // D18：编辑也允许改层级（与工具 update / REST PATCH 同语义）。
              'level': _level,
            };
            Navigator.of(context).pop(body);
          },
          child: Text(editing ? '保存' : '新建'),
        ),
      ],
    );
  }
}
