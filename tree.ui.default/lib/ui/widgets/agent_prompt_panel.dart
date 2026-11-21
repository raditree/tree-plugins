import 'package:flutter/material.dart';

import '../../io/api_service.dart';
import '../../io/memory_api.dart';
import '../app_radius.dart';

/// 「agent 配置 → 系统提示词」页（AGENT-MEM M5）。
///
/// 上半 = **自己的提示词源**（`agent.system_prompt`，可编辑，PATCH agent）；
/// 下半 = **当前会话钉住的快照**（只读，D3：不让用户直接改最终字节）。
///
/// 快照查看器与后端 `/prompt-snapshot` 同口径：段来源、字符数、dirty 提示都由
/// 服务端算好，这里只负责显示——UI 自己再切一遍段会和服务端漂移。
class AgentPromptPanel extends StatefulWidget {
  const AgentPromptPanel({
    super.key,
    required this.agentId,
    required this.sessionId,
    this.initialSystemPrompt,
  });

  /// 所属顶层 agent ID（空 = 未选 agent，给空态）。
  final String agentId;

  /// 当前会话 ID（快照按会话取，空时按 `session_default`）。
  final String sessionId;

  /// 初始系统提示词（来自 Agent 对象，服务端返回后覆盖）。
  final String? initialSystemPrompt;

  @override
  State<AgentPromptPanel> createState() => _AgentPromptPanelState();
}

class _AgentPromptPanelState extends State<AgentPromptPanel> {
  final TextEditingController _promptController = TextEditingController();

  bool _loading = true;
  bool _saving = false;
  bool _needsAgent = false;
  String? _loadError;

  /// 快照查看器状态。
  bool _snapshotLoading = false;
  String? _snapshotError;
  Map<String, dynamic> _snapshot = <String, dynamic>{};

  String get _sessionId =>
      widget.sessionId.trim().isEmpty ? 'session_default' : widget.sessionId;

  @override
  void initState() {
    super.initState();
    _promptController.text = widget.initialSystemPrompt ?? '';
    if (widget.agentId.trim().isEmpty) {
      _loading = false;
      _needsAgent = true;
      return;
    }
    _load();
    _loadSnapshot();
  }

  @override
  void dispose() {
    _promptController.dispose();
    super.dispose();
  }

  /// 读自身提示词源（`models-info` 的 `agent.system_prompt`，与旧模型页同源）。
  Future<void> _load() async {
    try {
      final Map<String, dynamic> data = await ApiService.getAgentModelsInfo(
        widget.agentId,
      );
      final Map<String, dynamic>? agent =
          (data['agent'] as Map<dynamic, dynamic>?)?.map(
            (dynamic k, dynamic v) => MapEntry(k.toString(), v),
          );
      if (!mounted) return;
      setState(() {
        _promptController.text = '${agent?['system_prompt'] ?? ''}';
        _loading = false;
        _loadError = null;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _loadError = '$e';
      });
    }
  }

  /// 读当前会话钉住的系统提示词快照（只读）。
  Future<void> _loadSnapshot() async {
    if (widget.agentId.trim().isEmpty) return;
    setState(() {
      _snapshotLoading = true;
      _snapshotError = null;
    });
    try {
      final Map<String, dynamic> data = await MemoryApi.promptSnapshot(
        widget.agentId,
        _sessionId,
      );
      if (!mounted) return;
      setState(() {
        _snapshot = data;
        _snapshotLoading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _snapshotLoading = false;
        _snapshotError = '$e';
      });
    }
  }

  Future<void> _save() async {
    if (_saving) return;
    setState(() => _saving = true);
    try {
      await ApiService.updateAgent(
        widget.agentId,
        systemPrompt: _promptController.text.trim(),
      );
      if (!mounted) return;
      _showSnackBar('系统提示词已保存（下一次快照重建生效）');
      // 提示词变了但快照还钉着旧字节：刷新一次让 dirty 提示如实出现。
      await _loadSnapshot();
    } catch (e) {
      if (!mounted) return;
      _showSnackBar('保存失败：$e');
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  void _showSnackBar(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message), duration: const Duration(seconds: 2)),
    );
  }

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
              '系统提示词',
              style: TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w600,
                color: cs.onSurface,
              ),
            ),
          ),
          if (!_loading && _loadError == null)
            FilledButton.icon(
              key: const ValueKey<String>('prompt-save'),
              onPressed: _saving ? null : _save,
              icon: _saving
                  ? const SizedBox(
                      width: 14,
                      height: 14,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.save_outlined, size: 16),
              label: Text(_saving ? '保存中' : '保存'),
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
            '请先在左侧选择或创建一个 Agent，再编辑系统提示词',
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
                '系统提示词加载失败',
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
                onPressed: () {
                  setState(() {
                    _loading = true;
                    _loadError = null;
                  });
                  _load();
                  _loadSnapshot();
                },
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
        const Text(
          '自己的提示词源（agent.system_prompt）',
          style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
        ),
        const SizedBox(height: 6),
        TextField(
          key: const ValueKey<String>('prompt-source-input'),
          controller: _promptController,
          maxLines: 8,
          minLines: 4,
          decoration: const InputDecoration(
            hintText: '描述该 Agent 的角色与职责',
            isDense: true,
            border: OutlineInputBorder(),
          ),
        ),
        const SizedBox(height: 4),
        Text(
          '这是 agent 自己的提示词源；基础段 / 记忆段 / Spec 段由运行时拼装。'
          '保存不会改写已钉住的快照——开新会话或压缩一次才生效。',
          style: TextStyle(fontSize: 11, color: cs.outline),
        ),
        const SizedBox(height: 16),
        _buildSnapshotSection(cs),
      ],
    );
  }

  /// 只读快照查看器（段来源 + dirty 提示 + 钉住字节）。
  Widget _buildSnapshotSection(ColorScheme cs) {
    final String pinned = '${_snapshot['system_prompt'] ?? ''}';
    final List<dynamic> sections =
        (_snapshot['sections'] as List<dynamic>?) ?? const <dynamic>[];
    final List<dynamic> dirty =
        (_snapshot['dirty_sources'] as List<dynamic>?) ?? const <dynamic>[];
    final String pinnedAt = '${_snapshot['pinned_at'] ?? ''}';
    final String hint = '${_snapshot['next_rebuild_hint'] ?? ''}';

    Widget row(String label, String value) => Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          SizedBox(
            width: 72,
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

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Row(
          children: <Widget>[
            const Expanded(
              child: Text(
                '快照（只读 · 真正发给模型的那份字节）',
                style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
              ),
            ),
            IconButton(
              key: const ValueKey<String>('prompt-snapshot-refresh'),
              tooltip: '刷新快照',
              visualDensity: VisualDensity.compact,
              padding: EdgeInsets.zero,
              constraints: const BoxConstraints(minWidth: 26, minHeight: 26),
              icon: _snapshotLoading
                  ? const SizedBox(
                      width: 14,
                      height: 14,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.refresh, size: 16),
              onPressed: _snapshotLoading ? null : _loadSnapshot,
            ),
          ],
        ),
        const SizedBox(height: 4),
        if (_snapshotError != null)
          Text(
            '快照读取失败：$_snapshotError',
            style: TextStyle(fontSize: 11, color: cs.error),
          )
        else if (!_snapshotLoading) ...<Widget>[
          row('钉住时间', pinnedAt.isEmpty ? '—' : pinnedAt),
          row('字符数', '${_snapshot['chars'] ?? pinned.length}'),
          row('会话', _sessionId),
          if (dirty.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Wrap(
                spacing: 6,
                runSpacing: 4,
                children: <Widget>[
                  for (final dynamic d in dirty)
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 6,
                        vertical: 2,
                      ),
                      decoration: BoxDecoration(
                        color: cs.tertiaryContainer,
                        borderRadius: BorderRadius.circular(AppRadius.xs),
                      ),
                      child: Text(
                        '未生效：$d',
                        style: TextStyle(
                          fontSize: 10.5,
                          color: cs.onTertiaryContainer,
                        ),
                      ),
                    ),
                ],
              ),
            ),
          if (sections.isNotEmpty) ...<Widget>[
            const SizedBox(height: 8),
            Text(
              '段来源',
              style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
            ),
            const SizedBox(height: 2),
            for (final dynamic raw in sections)
              if (raw is Map)
                row(
                  '${raw['name'] ?? ''}',
                  '${raw['chars'] ?? '?'} 字符 · 来源：${raw['source'] ?? '—'}',
                ),
          ],
          const SizedBox(height: 6),
          Container(
            width: double.infinity,
            constraints: const BoxConstraints(maxHeight: 260),
            padding: const EdgeInsets.all(8),
            decoration: BoxDecoration(
              color: cs.surfaceContainerHighest.withValues(alpha: 0.3),
              borderRadius: BorderRadius.circular(AppRadius.sm),
              border: Border.all(color: cs.outlineVariant, width: 0.5),
            ),
            child: pinned.trim().isEmpty
                ? Text(
                    hint.isEmpty ? '还没有快照。' : hint,
                    style: TextStyle(fontSize: 11, color: cs.outline),
                  )
                : SingleChildScrollView(
                    child: SelectableText(
                      pinned,
                      style: const TextStyle(
                        fontSize: 11.5,
                        fontFamily: 'monospace',
                        height: 1.4,
                      ),
                    ),
                  ),
          ),
          if (pinned.trim().isNotEmpty && hint.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text(
                hint,
                style: TextStyle(fontSize: 11, color: cs.outline),
              ),
            ),
        ] else
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 8),
            child: Center(
              child: SizedBox(
                width: 18,
                height: 18,
                child: CircularProgressIndicator(strokeWidth: 2),
              ),
            ),
          ),
      ],
    );
  }
}
