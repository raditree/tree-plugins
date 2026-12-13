/// 全站右键菜单的**唯一入口**（插座③）。
///
/// 为什么要有这个文件：菜单以前散落在 **13 处**，每处各调 `showMenu` / `PopupMenuButton`，
/// 样式全靠 Material 2 默认值 —— 而 M2 在 `useMaterial3: false` 下的默认值是给触屏定的：
///
/// - 行高 `kMinInteractiveDimension` = **48px**（SDK `popup_menu.dart:279`）；
/// - 进场 `_kMenuDuration` = **300ms**，而且**逐项错峰淡入**（`popup_menu.dart:42` / `:755-757`）；
/// - 每项左右内边距 **16**（`_PopupMenuDefaultsM2.menuItemPadding`）；菜单竖向 8。
///
/// 用户 2026-12-07 的原话是「又大又丑，出来的时候还很怪（平滑出现，太慢了）」，指的正是这三个数字。
/// 主题层救不了：`PopupMenuThemeData` **没有动画字段**（SDK `popup_menu_theme.dart` 的字段表），
/// 所以动画只能每次调用时传 `popUpAnimationStyle` —— 那就必须有唯一入口，否则 13 处迟早各写一份。
///
/// 口径（改这 8 个常量即全站生效）：
/// - 行高 28 / 字号 13 / 图标 14 / 左右内边距 10；
/// - 进场 90ms（`Curves.easeOut`）——感知上"立刻出现"，但仍不是硬切；
/// - elevation 4 + 1px 描边（"又大又丑"里有一半是投影过重）；
/// - 圆角 [AppRadius.sm]（8，不变量 33 的控件档）；
/// - 行尾可带快捷键提示（灰字），与 [EditorCommands] 的键位表同源，省一次"按键没反应"的疑惑。
///
/// **与既有测试的兼容**：产出的仍然是标准 [PopupMenuItem]（`PopupMenuItem<T>`），
/// 所以 `find.byType(PopupMenuItem<String>)`、`find.text('…')` 这类既有断言照旧成立。
library;

import 'package:flutter/material.dart';

import '../app_radius.dart';

// ─────────────────────────────── 定值（改这里，全站生效） ───────────────────────────────

/// 菜单项行高。M2 默认 48（触屏命中尺寸），桌面鼠标场景过肥。
const double kContextMenuRowHeight = 28;

/// 菜单项字号（与文件树的行内字号同档，见 `file_tree.dart` 的 `kFileTreeFontSize`）。
const double kContextMenuFontSize = 13;

/// 菜单项图标尺寸。
const double kContextMenuIconSize = 14;

/// 菜单项左右内边距（M2 默认 16）。
const double kContextMenuPaddingX = 10;

/// 菜单自身竖向内边距（M2 默认 8）。
const double kContextMenuPaddingY = 4;

/// 进场时长。M2 默认 300ms + 逐项错峰；90ms 在感知上就是"立刻出现"。
const Duration kContextMenuDuration = Duration(milliseconds: 90);

/// 进场动画样式：**每次调用都要传**（主题层没有这个字段）。
const AnimationStyle kContextMenuAnimation = AnimationStyle(
  duration: kContextMenuDuration,
  curve: Curves.easeOut,
);

/// 菜单阴影档位（M2 默认 8）。
const double kContextMenuElevation = 4;

/// 菜单形状：控件档圆角 + 1px 描边（描边要 `ThemeData.dividerColor`，不在 `ColorScheme` 上）。
ShapeBorder menuShapeOf(BuildContext context) => RoundedRectangleBorder(
  borderRadius: BorderRadius.circular(AppRadius.sm),
  side: BorderSide(color: Theme.of(context).dividerColor),
);

// ─────────────────────────────── 条目描述 ───────────────────────────────

/// 一个菜单项的描述（**不是** [PopupMenuItem] 本身：还要能表达分隔线与分组）。
///
/// 为什么要有它：13 处的 `items:` 列表都是手写 `PopupMenuItem`，行高/字号/图标各写一遍；
/// 用 [TreeMenuEntry] 描述、由 [showContextMenu] 统一铺成 `PopupMenuItem`，
/// 样式才只有一份。顺带把"快捷键提示"与"禁用原因"也收进同一处。
@immutable
class TreeMenuEntry<T> {
  /// 普通菜单项。
  const TreeMenuEntry.item(
    this.value, {
    required this.label,
    this.icon,
    this.shortcut,
    this.enabled = true,
    this.destructive = false,
    this.subtitle,
    this.height,
    this.selected = false,
    this.trailing,
  }) : divider = false;

  /// 分隔线。
  const TreeMenuEntry.divider()
    : value = null,
      label = '',
      icon = null,
      shortcut = null,
      enabled = true,
      destructive = false,
      subtitle = null,
      height = null,
      selected = false,
      trailing = null,
      divider = true;

  /// 选中时回传的值（[divider] 项为 null）。
  final T? value;

  /// 文案。
  final String label;

  /// 行首图标（null = 不留图标位；同一菜单内建议统一给或统一不给）。
  final IconData? icon;

  /// 行尾快捷键提示（如 `Ctrl+S`）。只是提示，真正的绑定在 [EditorCommands]。
  final String? shortcut;

  /// 是否可点。禁用时灰显且不响应（**不隐藏**：整条消失会让人以为"这个功能不适用于此文件"）。
  final bool enabled;

  /// 危险动作（删除 / 放弃改动）：文案用 `colorScheme.error`。
  final bool destructive;

  /// 第二行小字（仅少数菜单用，如临时员工切换器）。给了它就撑高该行。
  final String? subtitle;

  /// 单独指定行高（默认 [kContextMenuRowHeight]；带 [subtitle] 时调用方自行给大值）。
  final double? height;

  /// 是否为"当前选中项"（临时员工切换器那种"正在看谁"的菜单用）：
  /// 图标换成对勾、文字与图标走主色。
  final bool selected;

  /// 行尾额外内容（如"工作中"的小圆点与文字）；给了它就排在 label 之后、
  /// 快捷键提示之前。只给需要表达的少数菜单用，不当作通用插槽。
  final Widget? trailing;

  final bool divider;

  /// 铺成真正的 [PopupMenuItem]（保持既有测试的 `find.byType(PopupMenuItem<T>)` 可用）。
  PopupMenuEntry<T> build(BuildContext context) {
    if (divider) return const PopupMenuDivider();
    final ColorScheme cs = Theme.of(context).colorScheme;
    final Color textColor = !enabled
        ? cs.onSurfaceVariant.withValues(alpha: 0.5)
        : (destructive
              ? cs.error
              : (selected ? cs.primary : cs.onSurface));
    final Color iconColor = !enabled
        ? cs.onSurfaceVariant.withValues(alpha: 0.4)
        : (destructive
              ? cs.error
              : (selected ? cs.primary : cs.onSurfaceVariant));
    // 选中项用对勾替换图标（"我在看谁"一眼可见，且不额外占宽）
    final IconData? effectiveIcon = selected ? Icons.check : icon;

    final Widget row = Row(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        if (effectiveIcon != null) ...<Widget>[
          Icon(effectiveIcon, size: kContextMenuIconSize, color: iconColor),
          const SizedBox(width: 8),
        ],
        Flexible(
          child: subtitle == null
              ? Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: kContextMenuFontSize, color: textColor),
                )
              : Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    Text(
                      label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: kContextMenuFontSize,
                        color: textColor,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      subtitle!,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: kContextMenuFontSize - 2,
                        color: cs.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
        ),
        if (trailing != null) ...<Widget>[
          const SizedBox(width: 8),
          trailing!,
        ],
        if (shortcut != null && shortcut!.isNotEmpty) ...<Widget>[
          const SizedBox(width: 20),
          Text(
            shortcut!,
            style: TextStyle(
              fontSize: kContextMenuFontSize - 2,
              color: cs.onSurfaceVariant.withValues(alpha: 0.7),
            ),
          ),
        ],
      ],
    );

    return PopupMenuItem<T>(
      value: value,
      enabled: enabled,
      height: height ?? (subtitle == null ? kContextMenuRowHeight : 52),
      padding: const EdgeInsets.symmetric(horizontal: kContextMenuPaddingX),
      child: row,
    );
  }
}

// ─────────────────────────────── 弹出 ───────────────────────────────

/// 在 [globalPosition] 弹出一个统一风格的菜单，返回选中项的值（点外部 / Esc = null）。
///
/// 这是**全站右键菜单的唯一入口**。`showMenu` 的两个必要参数（shape / animation）
/// 都在这里统一给，调用方不再传。
///
/// [position] 也可直接给 `RelativeRect`（有的调用方已经算好了相对 overlay 的矩形，
/// 如会话列表 / Agent 列表：它们从 overlay 尺寸算位置，避免菜单被挤到屏幕外）。
Future<T?> showContextMenu<T>({
  required BuildContext context,
  required List<TreeMenuEntry<T>> entries,
  Offset? globalPosition,
  RelativeRect? position,
}) {
  assert(
    (globalPosition == null) != (position == null),
    'globalPosition 与 position 必须给其中一个（且只能给一个）',
  );
  final List<PopupMenuEntry<T>> items = <PopupMenuEntry<T>>[
    for (final TreeMenuEntry<T> entry in entries) entry.build(context),
  ];
  // 全被条件判掉的菜单不该弹一个空壳：直接返回 null（调用方无需判空列表）。
  if (items.every((PopupMenuEntry<T> e) => e is PopupMenuDivider)) return Future<T?>.value();

  final ColorScheme cs = Theme.of(context).colorScheme;
  final Offset at = globalPosition ?? Offset.zero;
  return showMenu<T>(
    context: context,
    position:
        position ??
        RelativeRect.fromLTRB(at.dx, at.dy, at.dx + 1, at.dy + 1),
    items: items,
    // 这三条是"变矮变快"的全部来源，缺一条就退回 M2 观感
    popUpAnimationStyle: kContextMenuAnimation,
    shape: menuShapeOf(context),
    menuPadding: const EdgeInsets.symmetric(vertical: kContextMenuPaddingY),
    elevation: kContextMenuElevation,
    color: cs.surface,
  );
}

/// [PopupMenuButton] 的统一配置：8 处用按钮自带弹出（它有 anchor 定位与键盘导航），
/// 但样式必须与 [showContextMenu] 一致，否则同一个应用里会有两种菜单长相。
///
/// 用法：
/// ```dart
/// PopupMenuButton<String>(
///   ...treeMenuButtonTheme(context),
///   itemBuilder: (BuildContext c) => treeMenuItems(c, entries),
///   onSelected: ...,
/// )
/// ```
Map<String, Object?> treeMenuButtonTheme(BuildContext context) {
  final ColorScheme cs = Theme.of(context).colorScheme;
  return <String, Object?>{
    'popUpAnimationStyle': kContextMenuAnimation,
    'shape': menuShapeOf(context),
    'menuPadding': const EdgeInsets.symmetric(vertical: kContextMenuPaddingY),
    'elevation': kContextMenuElevation,
    'color': cs.surface,
    'position': PopupMenuPosition.under,
  };
}

/// 把 [TreeMenuEntry] 列表铺成 `PopupMenuButton.itemBuilder` 要的形态。
List<PopupMenuEntry<T>> treeMenuItems<T>(
  BuildContext context,
  List<TreeMenuEntry<T>> entries,
) => <PopupMenuEntry<T>>[
  for (final TreeMenuEntry<T> entry in entries) entry.build(context),
];

/// 与 [showContextMenu] 同款长相的**下拉按钮**（左键点开的那类菜单）。
///
/// 为什么还要一个包装而不是让调用方各自传参数：`PopupMenuButton` 的样式参数有
/// 8 个（shape / color / elevation / menuPadding / constraints / popUpAnimationStyle /
/// position / shadowColor），8 处各传一遍就等于没有统一；包装之后调用方只说
/// "有哪些条目、选了干什么"。
///
/// 它保留 `PopupMenuButton` 的两个必要能力：**贴着按钮锚点弹**与**键盘导航**。
/// 右键那种"弹在鼠标位置"的场景请用 [showContextMenu]。
class TreeMenuButton<T> extends StatelessWidget {
  const TreeMenuButton({
    super.key,
    required this.entries,
    required this.onSelected,
    required this.child,
    this.tooltip = '',
    this.enabled = true,
    this.constraints,
  });

  /// 条目（每次 build 时求值，调用方可以直接用条件表达式生成）。
  final List<TreeMenuEntry<T>> Function(BuildContext context) entries;

  final ValueChanged<T> onSelected;

  /// 按钮外观（图标 / 文字 / 胶囊）。
  final Widget child;

  final String tooltip;
  final bool enabled;

  /// 少数菜单需要定宽（如临时员工切换器的两行排版），其余交给内容自适应。
  final BoxConstraints? constraints;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return PopupMenuButton<T>(
      enabled: enabled,
      tooltip: tooltip,
      constraints: constraints,
      onSelected: onSelected,
      itemBuilder: (BuildContext c) => treeMenuItems<T>(c, entries(c)),
      // 下面这些与 showContextMenu 逐条同源（改 context_menu.dart 的常量即全站生效）
      popUpAnimationStyle: kContextMenuAnimation,
      shape: menuShapeOf(context),
      menuPadding: const EdgeInsets.symmetric(vertical: kContextMenuPaddingY),
      elevation: kContextMenuElevation,
      color: cs.surface,
      child: child,
    );
  }
}

// ─────────────────────────────── 文本选区工具栏（W-6） ───────────────────────────────

/// 选中文本右键时那排按钮的**统一实现**（`SelectionArea.contextMenuBuilder`）。
///
/// 为什么也放这里：选区右键走的是**另一套 API**（`SelectableRegionContextMenuBuilder`），
/// 默认渲染成 Material 桌面工具栏。不统一的话会出现"文件里右键是一种菜单、消息里右键
/// 是另一种"，用户会当成 bug。
///
/// **必须套 [TextSelectionToolbar]**（用户 2026-12-13：「右键后弹出的工具覆盖全屏」）：
/// `SelectableRegion` 把 builder 的返回值放进一个**铺满全屏**的 Overlay 条目
/// （`_SelectionToolbarWrapper` 只做偏移、不给内容定尺寸）。只有
/// [TextSelectionToolbar] 会按 `contextMenuAnchors` 把内容挤到鼠标那一角并夹进
/// 安全区——裸 `Material` 直接摊在那个全屏盒子里，表现就是"一个盖住整个窗口的浮层"。
///
/// **children 必须是自带固有宽度的横向按钮**：SDK 的 `_TextSelectionToolbarItemsLayout`
/// 是**横向**排布、按 `child.size.width` 累加着分空间的。塞进一个纵向的
/// `Padding > Container > Text`（我们最早的写法）会量出 0 宽 ⇒ 工具条塌成一条竖线
/// （实测 Material 尺寸 `Size(0, 36)`）。所以这里用 SDK 的
/// [TextSelectionToolbarTextButton]：外观仍由我们的常量决定（行高 / 字号 / 内边距），
/// 但**宽度由文字自己撑开**。
Widget buildTreeSelectionToolbar(
  BuildContext context,
  SelectableRegionState selectableRegionState,
) {
  final List<ContextMenuButtonItem> buttons =
      selectableRegionState.contextMenuButtonItems;
  if (buttons.isEmpty) return const SizedBox.shrink();
  final ColorScheme cs = Theme.of(context).colorScheme;

  return TextSelectionToolbar(
    anchorAbove: selectableRegionState.contextMenuAnchors.primaryAnchor,
    anchorBelow:
        selectableRegionState.contextMenuAnchors.secondaryAnchor ??
        selectableRegionState.contextMenuAnchors.primaryAnchor,
    // 容器交给我们自己画（与 [showContextMenu] 同一套常量）
    toolbarBuilder: (BuildContext context, Widget child) => Padding(
      padding: const EdgeInsets.all(8),
      child: Material(
        color: cs.surface,
        elevation: kContextMenuElevation,
        shape: menuShapeOf(context),
        child: child,
      ),
    ),
    children: <Widget>[
      for (final ContextMenuButtonItem button in buttons)
        TextSelectionToolbarTextButton(
          padding: const EdgeInsets.symmetric(
            horizontal: kContextMenuPaddingX,
            vertical: kContextMenuPaddingY,
          ),
          onPressed: () {
            button.onPressed?.call();
            selectableRegionState.hideToolbar();
          },
          alignment: Alignment.center,
          child: Text(
            _toolbarLabel(button.type),
            style: TextStyle(fontSize: kContextMenuFontSize, color: cs.onSurface),
          ),
        ),
    ],
  );
}

/// 选区工具栏的按钮文案（与右键菜单的中文口径保持一致）。
String _toolbarLabel(ContextMenuButtonType type) => switch (type) {
  ContextMenuButtonType.cut => '剪切',
  ContextMenuButtonType.copy => '复制',
  ContextMenuButtonType.paste => '粘贴',
  ContextMenuButtonType.selectAll => '全选',
  ContextMenuButtonType.delete => '删除',
  ContextMenuButtonType.lookUp => '查询',
  ContextMenuButtonType.searchWeb => '网上搜索',
  ContextMenuButtonType.share => '分享',
  ContextMenuButtonType.liveTextInput => '实时文本',
  ContextMenuButtonType.custom => '自定义',
};
