import 'dart:async';

import 'package:flutter/material.dart';
import 'package:window_manager/window_manager.dart';

import '../io/core_ws.dart';
import 'app_state.dart';
import 'pages/agent_page.dart';
import 'pages/commands_page.dart';
import 'pages/connection_page.dart';
import 'pages/messages_page.dart';
import 'pages/plugins_page.dart';
import 'pages/security_page.dart';
import 'shell_controller.dart';
import 'tree_mark.dart';

/// 配置窗外壳：圆角面板 + 标题栏（可拖动）+ 左侧胶囊页签 + 内容。
///
/// 视觉口径（2026-11-25 现代化重做）：与默认 UI 一致的中性底 + 单一强调色，
/// 圆角 16、分隔线 1px、无重投影；页签从"图标+小字贴边"改成**胶囊导航**
/// （选中：主色浅底 + 左侧指示条 + 主色图标），内容区留白统一 16/12。
///
/// 2026-11-28：面板**不再吃掉整个窗口**——窗口右下角留一颗悬浮球（由
/// `FloatingBallApp` 叠在最上层，点它收起），所以内容区底部让出 34px；
/// 标题栏的拖动也换成只拖不"双击最大化"的 [_DragArea]。
class ConfigWindow extends StatefulWidget {
  const ConfigWindow({
    super.key,
    required this.state,
    required this.shell,
  });

  final AppState state;
  final ShellController shell;

  @override
  State<ConfigWindow> createState() => _ConfigWindowState();
}

class _ConfigWindowState extends State<ConfigWindow> {
  int _index = 0;

  static const List<(IconData, String)> _tabs = <(IconData, String)>[
    (Icons.link_rounded, '连接'),
    (Icons.smart_toy_outlined, 'Agent'),
    (Icons.forum_outlined, '消息'),
    (Icons.terminal_rounded, '命令'),
    (Icons.shield_outlined, '安全'),
    (Icons.extension_outlined, '插件'),
  ];

  List<Widget> _pages() => <Widget>[
    ConnectionPage(state: widget.state),
    AgentPage(state: widget.state),
    MessagesPage(state: widget.state),
    const CommandsPage(),
    SecurityPage(state: widget.state),
    PluginsPage(state: widget.state),
  ];

  @override
  Widget build(BuildContext context) {
    final ColorScheme scheme = Theme.of(context).colorScheme;
    return Container(
      // 外层留 1px 给边框，圆角在 ClipRRect 里，透明窗口的直角不会露出来。
      padding: const EdgeInsets.all(1),
      decoration: BoxDecoration(
        color: Colors.transparent,
        borderRadius: BorderRadius.circular(17),
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(16),
        child: Material(
          color: scheme.surface,
          child: Column(
            children: <Widget>[
              _Header(shell: widget.shell, state: widget.state),
              Divider(height: 1, color: scheme.outlineVariant),
              Expanded(
                // 右下角那一小块留给悬浮球（球叠在面板上，点它收起）：
                // 内容区让出球的占地，滚到底也不会被球压住。
                child: Padding(
                  padding: const EdgeInsets.only(bottom: 34),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: <Widget>[
                      _Nav(
                        tabs: _tabs,
                        index: _index,
                        onSelect: (int value) => setState(() => _index = value),
                      ),
                      VerticalDivider(width: 1, color: scheme.outlineVariant),
                      Expanded(
                        child: AnimatedBuilder(
                          animation: widget.state,
                          builder: (BuildContext context, _) => IndexedStack(
                            index: _index,
                            children: _pages(),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _Header extends StatelessWidget {
  const _Header({required this.shell, required this.state});

  final ShellController shell;
  final AppState state;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: 52,
      child: Row(
        children: <Widget>[
          Expanded(
            child: _DragArea(
              child: Padding(
                padding: const EdgeInsets.only(left: 12),
                child: Row(
                  children: <Widget>[
                    Container(
                      width: 28,
                      height: 28,
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(9),
                        gradient: const RadialGradient(
                          center: Alignment(-0.3, -0.5),
                          radius: 1.1,
                          colors: <Color>[Color(0xFF0C1D12), Color(0xFF010302)],
                        ),
                        border: Border.all(
                          color: const Color(0xFF00E67C).withValues(alpha: 0.45),
                        ),
                      ),
                      child: const Center(
                        child: TreeMark(size: 20),
                      ),
                    ),
                    const SizedBox(width: 10),
                    Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        Text(
                          'Tree · 飞书远程控制',
                          style: Theme.of(context).textTheme.titleSmall,
                        ),
                        const SizedBox(height: 3),
                        _StatusChip(ws: state.ws, feishu: state.feishuState),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ),
          IconButton(
            tooltip: '收起为悬浮球',
            iconSize: 18,
            visualDensity: VisualDensity.compact,
            onPressed: shell.collapse,
            icon: const Icon(Icons.keyboard_arrow_down_rounded),
          ),
          const SizedBox(width: 6),
        ],
      ),
    );
  }
}

/// 状态胶囊：核心连接（Tree 绿）+ 飞书连接（飞书蓝）各一点，读起来是一句话
/// 而不是两个孤立圆点。
class _StatusChip extends StatelessWidget {
  const _StatusChip({required this.ws, required this.feishu});

  final CoreWs ws;
  final String feishu;

  @override
  Widget build(BuildContext context) {
    final ColorScheme scheme = Theme.of(context).colorScheme;
    return ListenableBuilder(
      listenable: ws,
      builder: (BuildContext context, _) {
        final bool core = ws.connected;
        final bool linked = feishu == 'online' || feishu == 'connected';
        final Color coreColor = core
            ? const Color(0xFF00D06C)
            : scheme.outline;
        final Color feishuColor = linked
            ? const Color(0xFF3370FF)
            : scheme.onSurfaceVariant;
        return Row(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Container(
              width: 6,
              height: 6,
              decoration: BoxDecoration(color: coreColor, shape: BoxShape.circle),
            ),
            const SizedBox(width: 5),
            Text(
              core ? '核心已连接' : '核心未连接',
              style: TextStyle(fontSize: 11, color: scheme.onSurfaceVariant),
            ),
            if (feishu.isNotEmpty) ...<Widget>[
              const SizedBox(width: 4),
              Text(
                '·',
                style: TextStyle(fontSize: 11, color: scheme.onSurfaceVariant),
              ),
              const SizedBox(width: 4),
              Container(
                width: 6,
                height: 6,
                decoration: BoxDecoration(
                  color: feishuColor,
                  shape: BoxShape.circle,
                ),
              ),
              const SizedBox(width: 5),
              Text(
                linked ? '飞书在线' : '飞书$feishu',
                style: TextStyle(fontSize: 11, color: feishuColor),
              ),
            ],
          ],
        );
      },
    );
  }
}

/// 左侧胶囊页签：选中态 = 主色浅底 + 左侧 3px 指示条；hover 有浅底。
class _Nav extends StatelessWidget {
  const _Nav({
    required this.tabs,
    required this.index,
    required this.onSelect,
  });

  final List<(IconData, String)> tabs;
  final int index;
  final ValueChanged<int> onSelect;

  @override
  Widget build(BuildContext context) {
    final ColorScheme scheme = Theme.of(context).colorScheme;
    return SizedBox(
      width: 92,
      child: ListView.builder(
        padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 8),
        itemCount: tabs.length,
        itemBuilder: (BuildContext context, int i) {
          final bool selected = i == index;
          return Padding(
            padding: const EdgeInsets.only(bottom: 2),
            child: _NavItem(
              icon: tabs[i].$1,
              label: tabs[i].$2,
              selected: selected,
              scheme: scheme,
              onTap: () => onSelect(i),
            ),
          );
        },
      ),
    );
  }
}

class _NavItem extends StatefulWidget {
  const _NavItem({
    required this.icon,
    required this.label,
    required this.selected,
    required this.scheme,
    required this.onTap,
  });

  final IconData icon;
  final String label;
  final bool selected;
  final ColorScheme scheme;
  final VoidCallback onTap;

  @override
  State<_NavItem> createState() => _NavItemState();
}

class _NavItemState extends State<_NavItem> {
  bool _hovering = false;

  @override
  Widget build(BuildContext context) {
    final ColorScheme scheme = widget.scheme;
    final Color fg = widget.selected ? scheme.primary : scheme.onSurfaceVariant;
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovering = true),
      onExit: (_) => setState(() => _hovering = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: widget.onTap,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 140),
          padding: const EdgeInsets.symmetric(vertical: 9, horizontal: 8),
          decoration: BoxDecoration(
            color: widget.selected
                ? scheme.primary.withValues(alpha: 0.10)
                : (_hovering
                      ? scheme.surfaceContainerHighest.withValues(alpha: 0.55)
                      : Colors.transparent),
            borderRadius: BorderRadius.circular(11),
          ),
          child: Row(
            children: <Widget>[
              // 选中指示条：靠左、圆头，宽度不随文字变化。
              AnimatedContainer(
                duration: const Duration(milliseconds: 140),
                width: 3,
                height: widget.selected ? 16 : 0,
                decoration: BoxDecoration(
                  color: scheme.primary,
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
              const SizedBox(width: 7),
              Icon(widget.icon, size: 17, color: fg),
              const SizedBox(width: 7),
              Expanded(
                child: Text(
                  widget.label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12,
                    height: 1.2,
                    fontWeight: widget.selected
                        ? FontWeight.w600
                        : FontWeight.w400,
                    color: fg,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 标题栏拖动：只做"拖窗口"。
///
/// 故意不用 `window_manager` 的 `DragToMoveArea`：它顺手给双击挂了
/// `maximize()`，面板标题栏被双击两下就整屏，窗口右下角（= 悬浮球的位置）
/// 跟着跑到屏幕角上，收起时球就"换了地方"。这里双击什么也不做。
class _DragArea extends StatelessWidget {
  const _DragArea({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      behavior: HitTestBehavior.translucent,
      onPanStart: (_) => unawaited(windowManager.startDragging()),
      child: child,
    );
  }
}
