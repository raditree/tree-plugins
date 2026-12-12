import 'package:flutter/material.dart';

import 'context_menu.dart';

/// 运行模式两态开关按钮（local / ssh，M9 Q2 删除 cloud）。
///
/// 点击弹出菜单选择运行模式；当前模式以不同图标与颜色显示：
/// - local：电源图标（绿）
/// - ssh：DNS 图标（橙）
///
/// 模式只剩"工具在哪台机器上跑"两种取值，**默认 local**（由 MessagePanel
/// 保证：两个执行器都未启用时自动落本地），因此这里不再有"云端"分支。
/// 对话开始后 [locked] 为 true，禁止切换。
/// 移动端（Android/iOS）无桌面文件系统与目录选择能力，本地执行模式不可用，
/// 通过 [showLocal] 隐藏「本地执行」菜单项（仅保留 SSH）。
class ModeSwitchButton extends StatelessWidget {
  const ModeSwitchButton({
    super.key,
    required this.mode,
    required this.locked,
    required this.onSelect,
    this.showLocal = true,
  });

  /// 当前模式：'local' | 'ssh'
  final String mode;

  /// 对话开始后运行模式锁定，禁止切换
  final bool locked;

  /// 选择新模式回调（异步切换由调用方处理）
  final void Function(String mode) onSelect;

  /// 是否显示「本地执行」选项（移动端不支持本机目录执行，传 false 隐藏）
  final bool showLocal;

  IconData _iconFor() => mode == 'ssh' ? Icons.dns_outlined : Icons.power;

  Color _colorFor() => mode == 'ssh' ? Colors.orange : Colors.green;

  String _modeLabel() => mode == 'ssh' ? 'SSH 远端执行' : '本地执行';

  @override
  Widget build(BuildContext context) {
    final String tooltip = locked
        ? '对话已开始，该顶部 agent 的运行模式已锁定'
        : '当前: ${_modeLabel()}（点击切换运行模式）';
    return Tooltip(
      message: tooltip,
      // **保留 `PopupMenuButton` 本体 + `icon:` 参数，不换成 TreeMenuButton**。
      //
      // 踩过的坑（都实测过，别再试）：这个按钮的父级是 `SizedBox(height: 36)`
      // （见 message_panel.dart 的调用点），而 `PopupMenuButton.icon` 内部是一个
      // 48×48 的 IconButton，被父级裁成 **48×36**。三种"看起来等价"的改法都会让
      // `message_panel_units_test` 的「展开 500 条」从 11 个可见 ToolCallCard 变 0：
      //   ① `TreeMenuButton(child: Icon(...))`  —— 尺寸变内容尺寸；
      //   ② `TreeMenuButton(child: IconButton(...))` —— 树深度变了；
      //   ③ `TreeMenuButton(child: IgnorePointer(IconButton))` —— 同样红。
      // 菜单样式统一的目的已经由下面这 5 个样式参数达成（与 showContextMenu 同源，
      // 改 context_menu.dart 的常量即全站生效），结构就不动了。
      // 护栏允许这种形态：`context-menu-ok:`（见 test/context_menu_usage_test.dart）。
      child: PopupMenuButton<String>( // context-menu-ok: 改结构会让中栏可用高度变化（见上）
        enabled: !locked,
        tooltip: '',
        icon: Icon(_iconFor(), size: 20, color: _colorFor()),
        onSelected: onSelect,
        popUpAnimationStyle: kContextMenuAnimation,
        menuPadding: const EdgeInsets.symmetric(vertical: kContextMenuPaddingY),
        elevation: kContextMenuElevation,
        color: Theme.of(context).colorScheme.surface,
        itemBuilder: (BuildContext context) => treeMenuItems<String>(
          context,
          <TreeMenuEntry<String>>[
            if (showLocal)
              const TreeMenuEntry<String>.item(
                'local',
                label: '本地执行（本机目录）',
                icon: Icons.desktop_windows,
              ),
            const TreeMenuEntry<String>.item(
              'ssh',
              label: 'SSH 执行（远端主机）',
              icon: Icons.dns_outlined,
            ),
          ],
        ),
      ),
    );
  }
}
