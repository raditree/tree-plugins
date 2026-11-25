import 'package:flutter/material.dart';

import '../../io/core_api.dart';
import '../app_state.dart';
import '../widgets.dart';

/// Agent 页：只读摘要 + 选择远程控制目标。
///
/// 决策 D3：**不在这里做 agent 配置**（避免与默认界面两份实现行为不一致）；
/// 需要改模型 / 工作区 / SSH 时，提示用户去默认界面。
class AgentPage extends StatefulWidget {
  const AgentPage({super.key, required this.state});

  final AppState state;

  @override
  State<AgentPage> createState() => _AgentPageState();
}

class _AgentPageState extends State<AgentPage> {
  late Future<List<AgentSummary>> _agents;
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    _agents = widget.state.api.agents();
  }

  void _reload() {
    setState(() {
      _agents = widget.state.api.agents();
    });
  }

  Future<void> _select(String? id) async {
    if (id == null || id == widget.state.config.agentId) return;
    setState(() => _saving = true);
    await widget.state.update(widget.state.config.copyWith(agentId: id));
    if (!mounted) return;
    setState(() => _saving = false);
  }

  @override
  Widget build(BuildContext context) {
    final String selected = widget.state.config.agentId;
    return PagePadding(
      child: FutureBuilder<List<AgentSummary>>(
        future: _agents,
        builder:
            (BuildContext context, AsyncSnapshot<List<AgentSummary>> snapshot) {
              if (snapshot.connectionState != ConnectionState.done) {
                return const Center(child: CircularProgressIndicator());
              }
              if (snapshot.hasError) {
                return _ErrorView(
                  message: '${snapshot.error}',
                  onRetry: _reload,
                );
              }
              final List<AgentSummary> agents =
                  snapshot.data ?? const <AgentSummary>[];
              if (agents.isEmpty) {
                return _ErrorView(
                  message: '核心没有返回任何 agent。\n请先在默认界面创建一个 agent。',
                  onRetry: _reload,
                );
              }
              AgentSummary? current;
              for (final AgentSummary agent in agents) {
                if (agent.id == selected) {
                  current = agent;
                  break;
                }
              }
              return ListView(
                children: <Widget>[
                  SectionTitle(
                    '远程控制目标',
                    trailing: IconButton(
                      tooltip: '刷新',
                      onPressed: _saving ? null : _reload,
                      icon: const Icon(Icons.refresh, size: 18),
                    ),
                  ),
                  DropdownButtonFormField<String>(
                    initialValue: current?.id,
                    isExpanded: true,
                    decoration: const InputDecoration(
                      labelText: 'Agent',
                      border: OutlineInputBorder(),
                      isDense: true,
                    ),
                    items: agents
                        .map(
                          (AgentSummary a) => DropdownMenuItem<String>(
                            value: a.id,
                            child: Text(
                              a.name,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                        )
                        .toList(),
                    onChanged: _saving ? null : _select,
                  ),
                  const SizedBox(height: 12),
                  if (current != null)
                    InfoCard(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: <Widget>[
                          Text(
                            current.name,
                            style: Theme.of(context).textTheme.titleSmall,
                          ),
                          const SizedBox(height: 4),
                          HintText(
                            'id：${current.id}\n'
                            '模型：${current.modelId.isEmpty ? '（默认）' : current.modelId}\n'
                            'SSH：${current.hasSsh ? '已配置' : '未配置'}',
                          ),
                        ],
                      ),
                    ),
                  const HintText(
                    '这里只能选择要远程控制的 agent，不能改它的配置。\n'
                    '模型、工作区、SSH 等请到默认界面修改——两边各写一份配置很容易出现行为不一致。',
                  ),
                  if (widget.state.saveError.isNotEmpty) ...<Widget>[
                    const SizedBox(height: 8),
                    Text(
                      widget.state.saveError,
                      style: TextStyle(
                        color: Theme.of(context).colorScheme.error,
                      ),
                    ),
                  ],
                ],
              );
            },
      ),
    );
  }
}

class _ErrorView extends StatelessWidget {
  const _ErrorView({required this.message, required this.onRetry});

  final String message;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Icon(
            Icons.cloud_off,
            size: 32,
            color: Theme.of(context).colorScheme.outline,
          ),
          const SizedBox(height: 12),
          Text(message, textAlign: TextAlign.center),
          const SizedBox(height: 12),
          OutlinedButton(onPressed: onRetry, child: const Text('重试')),
        ],
      ),
    );
  }
}
