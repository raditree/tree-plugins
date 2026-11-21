import 'package:flutter/material.dart';

import '../app_radius.dart';
import 'agent_memory_panel.dart';
import 'agent_prompt_panel.dart';
import 'model_info_panel.dart';

/// agent 配置页（AGENT-MEM M5）：右栏 `modelInfo` 窗的新身体。
///
/// 左侧 tab 导航 + 右侧内容，四个 tab 与方案 §9.1 一一对应：
/// 模型配置 / 工具配置 / 记忆管理 / 系统提示词。
///
/// 为什么用 [IndexedStack] 常挂四个子面板：切 tab 不重建，模型下拉的半成品、
/// 记忆检索结果、快照查看器都不丢；每个子面板各自加载 / 各自保存自己的字段
/// （模型 tab 只 PATCH 模型相关键，工具 tab 只 PATCH `tool_policy`），
/// 避免"在 A tab 保存把 B tab 的旧值覆盖回去"。
class AgentConfigPanel extends StatefulWidget {
  const AgentConfigPanel({
    super.key,
    required this.agentId,
    required this.sessionId,
    this.initialSystemPrompt,
  });

  /// 所属顶层 agent ID（空 = 未选 agent，子面板各自给空态）。
  final String agentId;

  /// 当前会话 ID（系统提示词 tab 的快照查看器按会话取）。
  final String sessionId;

  /// 初始系统提示词（来自 Agent 对象，服务端返回后覆盖）。
  final String? initialSystemPrompt;

  @override
  State<AgentConfigPanel> createState() => _AgentConfigPanelState();
}

/// 配置页的四个 tab（顺序即用户视角的从左到右）。
enum AgentConfigTab { model, tools, memory, prompt }

class _AgentConfigPanelState extends State<AgentConfigPanel> {
  AgentConfigTab _tab = AgentConfigTab.model;

  static const double _railWidth = 104;

  static const List<({AgentConfigTab tab, IconData icon, String label})> _tabs =
      <({AgentConfigTab tab, IconData icon, String label})>[
        (
          tab: AgentConfigTab.model,
          icon: Icons.tune_outlined,
          label: '模型配置',
        ),
        (
          tab: AgentConfigTab.tools,
          icon: Icons.handyman_outlined,
          label: '工具配置',
        ),
        (
          tab: AgentConfigTab.memory,
          icon: Icons.psychology_outlined,
          label: '记忆管理',
        ),
        (
          tab: AgentConfigTab.prompt,
          icon: Icons.article_outlined,
          label: '系统提示词',
        ),
      ];

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Container(
          width: _railWidth,
          color: cs.surfaceContainerHighest.withValues(alpha: 0.22),
          child: Column(
            children: <Widget>[
              const SizedBox(height: 6),
              for (final ({AgentConfigTab tab, IconData icon, String label}) t
                  in _tabs)
                _buildTabItem(cs, t.tab, t.icon, t.label),
            ],
          ),
        ),
        VerticalDivider(width: 1, thickness: 1, color: cs.outlineVariant),
        Expanded(
          child: IndexedStack(
            index: _tab.index,
            children: <Widget>[
              ModelInfoPanel(
                key: const ValueKey<String>('agent-config-model'),
                agentId: widget.agentId,
                section: ModelInfoSection.model,
              ),
              ModelInfoPanel(
                key: const ValueKey<String>('agent-config-tools'),
                agentId: widget.agentId,
                section: ModelInfoSection.tools,
              ),
              AgentMemoryPanel(
                key: const ValueKey<String>('agent-config-memory'),
                agentId: widget.agentId,
              ),
              AgentPromptPanel(
                key: const ValueKey<String>('agent-config-prompt'),
                agentId: widget.agentId,
                sessionId: widget.sessionId,
                initialSystemPrompt: widget.initialSystemPrompt,
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildTabItem(
    ColorScheme cs,
    AgentConfigTab tab,
    IconData icon,
    String label,
  ) {
    final bool active = _tab == tab;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      child: Material(
        color: active ? cs.primary.withValues(alpha: 0.14) : Colors.transparent,
        borderRadius: BorderRadius.circular(AppRadius.sm),
        child: InkWell(
          key: ValueKey<String>('agent-config-tab-${tab.name}'),
          borderRadius: BorderRadius.circular(AppRadius.sm),
          onTap: () => setState(() => _tab = tab),
          child: SizedBox(
            height: 38,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 8),
              child: Row(
                children: <Widget>[
                  Icon(
                    icon,
                    size: 16,
                    color: active ? cs.primary : cs.onSurfaceVariant,
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: active ? FontWeight.w600 : FontWeight.w400,
                        color: active ? cs.primary : cs.onSurface,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
