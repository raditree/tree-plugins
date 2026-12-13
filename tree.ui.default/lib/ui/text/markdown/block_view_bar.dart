/// 块的**右上角工具条**与**全屏查看器**（HTML / 流程图 / 普通代码块共用）。
///
/// 为什么抽一份：三种块都需要"预览 / 源码切换 + 全屏"，各写一套必然出现三种长相
/// 与三种键位（本仓「三套扩展名表」的教训）。这里只有一处实现，谁接谁一致。
///
/// ## 三条设计口径
/// 1. **工具条高度进 [MdStyles]**（`codeLabelRowHeight`）：它是标尺与实测的同源常量。
///    工具条自己写死高度，标尺就会与实测漂——而中栏是"布局前算高度"的模型，
///    漂几像素就表现为滚动条抖动。
/// 2. **切换态是组件内状态，不跨渲染保留**（用户 2026-12-13 明确要求）：`State` 里一个
///    bool 就够，不用 `RowExpandStore`。滚动出去再滚回来会重建，回到「预览」——
///    这正是用户选的语义，不是缺陷。
/// 3. **全屏是一种查看方式，不是另一份实现**：全屏里复用同一个 [BlockViewBody]
///    渲染回调，所以"全屏里看到的"与"行内看到的"永远一致；全屏界面里也带同款切换。
library;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../app_radius.dart';
import 'styles.dart';

/// 块内容的两种呈现方式。
enum BlockViewMode {
  /// 渲染态（HTML 排版 / 流程图 / 代码高亮）。
  preview,

  /// 源码态（原文，可选中复制）。
  source,
}

/// 右上角那一条：`[预览|源码]` + 可选动作。
///
/// 用法（三种块一致）：
/// - 有切换的块（HTML / 流程图）传 [onModeChanged]；
/// - 只有全屏的块（普通代码块）不传 [onModeChanged]，切换控件就不显示。
class BlockViewBar extends StatelessWidget {
  const BlockViewBar({
    super.key,
    required this.styles,
    required this.mode,
    this.showModeSwitch = false,
    this.onModeChanged,
    this.onFullscreen,
    this.trailing,
  });

  final MdStyles styles;
  final BlockViewMode mode;

  /// 是否显示「预览 / 源码」切换（普通代码块为 false）。
  final bool showModeSwitch;

  /// 切换回调；null 表示不支持切换。
  final ValueChanged<BlockViewMode>? onModeChanged;

  /// 全屏回调；null 表示不提供全屏。
  final VoidCallback? onFullscreen;

  /// 右侧附加控件（例如源码态的「复制」键）。
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      // 高度取共用常量：标尺按同一值预排（改这里两边一起变）
      height: styles.codeLabelRowHeight,
      child: Row(
        children: <Widget>[
          const SizedBox(width: 2),
          if (showModeSwitch && onModeChanged != null)
            _ModeSwitch(
              mode: mode,
              styles: styles,
              onChanged: onModeChanged!,
            ),
          const Spacer(),
          if (trailing case final Widget widget) widget,
          if (onFullscreen != null)
            _BarAction(
              icon: Icons.open_in_full,
              label: '全屏',
              styles: styles,
              onTap: onFullscreen!,
            ),
        ],
      ),
    );
  }
}

/// 一段式切换控件：`预览 | 源码`（选中项高亮，未选中弱化）。
class _ModeSwitch extends StatelessWidget {
  const _ModeSwitch({
    required this.mode,
    required this.styles,
    required this.onChanged,
  });

  final BlockViewMode mode;
  final MdStyles styles;
  final ValueChanged<BlockViewMode> onChanged;

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        _ModeChip(
          label: '预览',
          selected: mode == BlockViewMode.preview,
          styles: styles,
          onTap: () => onChanged(BlockViewMode.preview),
        ),
        const SizedBox(width: 2),
        _ModeChip(
          label: '源码',
          selected: mode == BlockViewMode.source,
          styles: styles,
          onTap: () => onChanged(BlockViewMode.source),
        ),
      ],
    );
  }
}

class _ModeChip extends StatelessWidget {
  const _ModeChip({
    required this.label,
    required this.selected,
    required this.styles,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final MdStyles styles;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    // 选中：强调色浅底 + 主色字；未选中：透明底 + 弱化字。两态都占同样宽度，
    // 切换时标签行不会因为字重变化而轻微抖动。
    return InkWell(
      borderRadius: BorderRadius.circular(4),
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
        decoration: BoxDecoration(
          color: selected
              ? cs.primary.withValues(alpha: 0.14)
              : Colors.transparent,
          borderRadius: BorderRadius.circular(4),
        ),
        child: Text(
          label,
          style: styles.codeLabel.copyWith(
            color: selected ? cs.primary : styles.codeLabel.color,
            fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
          ),
        ),
      ),
    );
  }
}

class _BarAction extends StatelessWidget {
  const _BarAction({
    required this.icon,
    required this.label,
    required this.styles,
    required this.onTap,
  });

  final IconData icon;
  final String label;
  final MdStyles styles;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      borderRadius: BorderRadius.circular(4),
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Icon(icon, size: 12, color: styles.codeLabel.color),
            const SizedBox(width: 4),
            Text(label, style: styles.codeLabel),
          ],
        ),
      ),
    );
  }
}

/// 全屏查看器：把同一份块内容铺满窗口，并保留同款切换。
///
/// 为什么用 `showDialog` 而不是 `Overlay`：全屏要挡住侧栏与标题栏，`showDialog`
/// 自带路由栈（`Esc` / 点遮罩可关）与焦点管理，不必自己处理这两件事。
/// [useSafeArea] 与 `barrierColor` 让它看起来是"铺满内容区"，而不是另开一个应用窗口。
class BlockFullscreenViewer extends StatefulWidget {
  const BlockFullscreenViewer({
    super.key,
    required this.title,
    required this.styles,
    required this.builder,
    this.initialMode = BlockViewMode.preview,
    this.showModeSwitch = false,
  });

  /// 标题（工具栏左侧，如 `HTML` / `流程图` / 语言名）。
  final String title;
  final MdStyles styles;

  /// 画内容：给定当前模式返回 widget（**同一个回调**两侧共用，保证一致）。
  final Widget Function(BuildContext context, BlockViewMode mode) builder;

  final BlockViewMode initialMode;
  final bool showModeSwitch;

  /// 打开全屏。
  static Future<void> open(
    BuildContext context, {
    required String title,
    required MdStyles styles,
    required Widget Function(BuildContext context, BlockViewMode mode) builder,
    BlockViewMode initialMode = BlockViewMode.preview,
    bool showModeSwitch = false,
  }) {
    return showDialog<void>(
      context: context,
      barrierColor: Colors.black.withValues(alpha: 0.62),
      builder: (BuildContext ctx) => BlockFullscreenViewer(
        title: title,
        styles: styles,
        builder: builder,
        initialMode: initialMode,
        showModeSwitch: showModeSwitch,
      ),
    );
  }

  @override
  State<BlockFullscreenViewer> createState() => _BlockFullscreenViewerState();
}

class _BlockFullscreenViewerState extends State<BlockFullscreenViewer> {
  late BlockViewMode _mode = widget.initialMode;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return Dialog(
      insetPadding: const EdgeInsets.all(28),
      clipBehavior: Clip.antiAlias,
      backgroundColor: cs.surface,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(AppRadius.md),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          // 顶栏：标题 + 同款切换 + 关闭
          Container(
            height: 40,
            padding: const EdgeInsets.only(left: 12, right: 6),
            decoration: BoxDecoration(
              border: Border(bottom: BorderSide(color: cs.outlineVariant)),
            ),
            child: Row(
              children: <Widget>[
                Expanded(
                  child: Text(
                    widget.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: widget.styles.codeLabel,
                  ),
                ),
                if (widget.showModeSwitch)
                  _ModeSwitch(
                    mode: _mode,
                    styles: widget.styles,
                    onChanged: (BlockViewMode next) =>
                        setState(() => _mode = next),
                  ),
                const SizedBox(width: 4),
                IconButton(
                  icon: const Icon(Icons.close, size: 18),
                  tooltip: '关闭（Esc）',
                  onPressed: () => Navigator.of(context).maybePop(),
                ),
              ],
            ),
          ),
          // 内容：**同一个 builder**，只是宽度变成全屏
          Expanded(
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: widget.builder(context, _mode),
            ),
          ),
        ],
      ),
    );
  }
}

/// 「全屏」小按钮：只负责打开全屏，自己无状态。
///
/// 为什么单独抽一个按钮而不是让各处自己调 `BlockFullscreenViewer.open`：
/// 三种块的按钮长相（图标 + 文字 + 内边距）必须一致，写三遍就会漂。
class BlockFullscreenButton extends StatelessWidget {
  const BlockFullscreenButton({
    super.key,
    required this.title,
    required this.styles,
    required this.builder,
    this.showModeSwitch = false,
    this.mode = BlockViewMode.preview,
  });

  /// 全屏窗口的标题（`HTML` / `流程图` / 语言名）。
  final String title;
  final MdStyles styles;

  /// 画内容；全屏里带切换时它会按 [BlockViewMode] 被各调一次。
  final Widget Function(BuildContext context, BlockViewMode mode) builder;

  /// 全屏里是否也带「预览 / 源码」（HTML / 流程图 true，代码块 false）。
  final bool showModeSwitch;

  /// 打开全屏时先落在哪个模式（与行内当前模式一致）。
  final BlockViewMode mode;

  @override
  Widget build(BuildContext context) {
    return _BarAction(
      icon: Icons.open_in_full,
      label: '全屏',
      styles: styles,
      onTap: () => BlockFullscreenViewer.open(
        context,
        title: title,
        styles: styles,
        builder: builder,
        initialMode: mode,
        showModeSwitch: showModeSwitch,
      ),
    );
  }
}

/// 源码态的统一外观：等宽 + 浅底 + 可选中 + 横向滚动（三种块的源码态都用它，
/// 以免"HTML 的源码"和"代码块的源码"长得不一样）。
class BlockSourceView extends StatefulWidget {
  const BlockSourceView({
    super.key,
    required this.code,
    required this.styles,
    this.background,
    this.maxHeight,
  });

  final String code;
  final MdStyles styles;
  final Color? background;

  /// 限定高度（全屏里不设；行内可设，避免长源码把消息撑爆）。
  final double? maxHeight;

  @override
  State<BlockSourceView> createState() => _BlockSourceViewState();
}

class _BlockSourceViewState extends State<BlockSourceView> {
  final ScrollController _h = ScrollController();

  @override
  void dispose() {
    _h.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final Widget body = Scrollbar(
      controller: _h,
      child: SingleChildScrollView(
        controller: _h,
        scrollDirection: Axis.horizontal,
        padding: widget.styles.codePadding,
        child: Text(widget.code, style: widget.styles.mono),
      ),
    );
    final Widget framed = widget.background == null
        ? body
        : Container(color: widget.background, child: body);
    if (widget.maxHeight == null) return framed;
    return ConstrainedBox(
      constraints: BoxConstraints(maxHeight: widget.maxHeight!),
      child: SingleChildScrollView(child: framed),
    );
  }
}

/// 源码态里"文件名 / 语言"这类前缀标题（与工具条同一档字号）。
TextStyle blockBarLabelStyle(BuildContext context, MdStyles styles) {
  // 设置里的「文件名高亮」色在这里不用：它属于路径强调，不是块标题。
  return styles.codeLabel;
}

/// 复制按钮（代码块与源码态共用；点完就地翻「已复制」，不弹 toast）。
class BlockCopyAction extends StatefulWidget {
  const BlockCopyAction({
    super.key,
    required this.text,
    required this.styles,
  });

  final String text;
  final MdStyles styles;

  @override
  State<BlockCopyAction> createState() => _BlockCopyActionState();
}

class _BlockCopyActionState extends State<BlockCopyAction> {
  bool _copied = false;
  bool _scheduled = false;

  Future<void> _copy() async {
    await Clipboard.setData(ClipboardData(text: widget.text));
    if (!mounted) return;
    setState(() => _copied = true);
    if (_scheduled) return;
    _scheduled = true;
    // 用一次性 Future 复位；不用 Timer 是为了不给 widget 测试留悬挂定时器。
    await Future<void>.delayed(const Duration(milliseconds: 1200));
    _scheduled = false;
    if (!mounted) return;
    setState(() => _copied = false);
  }

  @override
  Widget build(BuildContext context) {
    return InkWell(
      borderRadius: BorderRadius.circular(4),
      onTap: _copy,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Icon(
              _copied ? Icons.check : Icons.copy,
              size: 12,
              color: widget.styles.codeLabel.color,
            ),
            const SizedBox(width: 4),
            Text(
              _copied ? '已复制' : '复制',
              style: widget.styles.codeLabel,
            ),
          ],
        ),
      ),
    );
  }
}
