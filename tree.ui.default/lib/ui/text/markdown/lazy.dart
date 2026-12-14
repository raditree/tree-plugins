/// Markdown 的**布局策略**（P6a / W-10）：块级窗口化，把"要不要懒"变成"选一个实现"，
/// 而不是在新老代码之间加 if。
///
/// ## 为什么需要
/// 一段 200KB 的 Markdown 解析出近万块（实测 204848 字符 → 9912 块，见
/// `test/markdown_parse_test.dart` 的基线打印）。全铺进 render 树要建上万棵树、
/// 光栅化整篇——首帧直接卡住（同一条教训已经在文件预览上量过：
/// `test/text_render_perf_test.dart` 实测"一次性布局全文"首屏 549ms，而词法只 25ms）。
///
/// ## 两种实现
/// - [MdLayoutMode.column]：今天的行为，一次铺全部块。消息里绝大多数正文都走它。
/// - [MdLayoutMode.windowed]：**只建可见窗口 + 前后各一个视口**的块，窗口外的块用
///   **预排高度**占位（`measureMdBlock` 与渲染是同一个 renderer 给的，所以占位高度
///   与真实高度同源）。
///
/// 自动选择（[MdLayoutMode.auto]）的三条**全部**满足才窗口化，否则老实铺全部：
/// 1. 顶层块数 ≥ [kLazyBlockThreshold]（60）：几十块的消息窗口化只有代价没有收益；
/// 2. **每一块都量得准**（没有 `measure` 返回 null 的块）。量不准的块（流程图 /
///    HTML / 媒体卡这类"画了才知道多高"的）一旦用占位高度，进入窗口时真实高度与
///    占位不同 ⇒ 内容整体位移，用户看到的就是"滚动时跳一下"。**宁可不懒，不许跳**；
/// 3. 处在一个**有视口的 `Scrollable`** 里（拿不到视口就无从计算窗口）。
///
/// ## 不动的边界（范围克制）
/// 只替换 Markdown **内部**的铺块方式：不改 `MessageFeed` / 补页 / 锚点，也不改
/// 消息列表的行高账（它们的输入仍是 `MdMetrics.measureHeight`，口径不变）。
library;

import 'package:flutter/widgets.dart';

import 'ast.dart';
import 'block_build.dart';
import 'inline_render.dart';
import 'metrics.dart';
import 'styles.dart';

/// 顶层块数达到这个值才考虑窗口化（低于它铺全部的代价可以忽略）。
const int kLazyBlockThreshold = 60;

/// 窗口外**额外**保留的"视口倍数"（上下各一份）。
const double kLazyBufferViewports = 1.0;

/// 布局策略。
enum MdLayoutMode {
  /// 自动（默认）：满足条件就窗口化，否则铺全部。
  auto,

  /// 强制铺全部块（今天的行为）。
  column,

  /// 强制窗口化（拿不到视口 / 量不准时自动退回 [column]）。
  windowed,
}

/// 块级窗口的**纯函数**部分（可单测，不需要真滚动）。
final class MdBlockWindow {
  const MdBlockWindow({
    required this.first,
    required this.last,
    required this.leading,
    required this.trailing,
  });

  /// 要真正建 widget 的块区间 `[first, last]`（闭区间）。空文档时 [isEmpty] 为真。
  final int first;
  final int last;

  /// 窗口之前那些块的总占位高度（**已含**它与窗口首块之间的那一个块间距）。
  final double leading;

  /// 窗口之后那些块的总占位高度（**已含**窗口末块与它之间的那一个块间距）。
  final double trailing;

  /// 窗口里的块数。
  int get count => last < first ? 0 : last - first + 1;

  bool get isEmpty => last < first;

  /// 全铺（窗口 = 全部）。拿不到视口 / 量不准时用它。
  static const MdBlockWindow all = MdBlockWindow(
    first: 0,
    last: 1 << 30,
    leading: 0,
    trailing: 0,
  );

  /// 按"组件顶边相对视口的偏移 + 视口高度"算出可见窗口。
  ///
  /// [heights] 是每块的预排高度（长度必须等于块数；`null` 视作 0）。
  /// [spacing] 是块间距（与渲染同源，`MdStyles.blockSpacing`）。
  /// [scrollOffset] 是本组件**顶边**相对视口顶边的偏移（组件顶边滚出视口上方后为负）。
  /// [viewportHeight] 是视口高度。
  ///
  /// 口径：
  /// - 上下各留 [bufferViewports] 个视口作为缓冲：块在**进入可见区之前**就已建好，
  ///   所以"占位高度 → 真实高度"的那点差（≤2px/块）发生在看不见的地方；
  /// - 视口比内容还高（或偏移为 0 的短文档）⇒ 自然退化成"全部在窗口里"。
  static MdBlockWindow compute({
    required List<double?> heights,
    required double spacing,
    required double scrollOffset,
    required double viewportHeight,
    double bufferViewports = kLazyBufferViewports,
  }) {
    final int n = heights.length;
    if (n == 0) {
      return const MdBlockWindow(first: 0, last: -1, leading: 0, trailing: 0);
    }
    if (viewportHeight <= 0) return all;

    final double buffer = viewportHeight * bufferViewports;
    // 组件坐标：可见区 = [-scrollOffset - buffer, -scrollOffset + viewport + buffer]
    final double top = -scrollOffset - buffer;
    final double bottom = -scrollOffset + viewportHeight + buffer;

    // 逐块累加（含块间距），记下每块顶 / 底
    double y = 0;
    int first = -1;
    int last = -1;
    for (int i = 0; i < n; i++) {
      if (i > 0) y += spacing;
      final double blockTop = y;
      final double blockBottom = y + (heights[i] ?? 0);
      if (first < 0 && blockBottom >= top) {
        first = i;
      }
      if (first >= 0) {
        if (blockTop <= bottom) {
          last = i;
        } else {
          break; // 已经越过缓冲下沿
        }
      }
      y = blockBottom;
    }
    if (first < 0) return all; // 视口滚到内容之外（不该发生）：安全退回全部

    // leading = first 之前那些块 + 它们之间的间距 + 与 first 之间的那一个间距
    double leading = 0;
    for (int i = 0; i < first; i++) {
      if (i > 0) leading += spacing;
      leading += heights[i] ?? 0;
    }
    if (first > 0) leading += spacing;

    // trailing = last 之后那些块 + 间距（含 last 与它之间的那一个）
    double trailing = 0;
    for (int i = last + 1; i < n; i++) {
      if (i > last + 1) trailing += spacing;
      trailing += heights[i] ?? 0;
    }
    if (last < n - 1) trailing += spacing;

    return MdBlockWindow(
      first: first,
      last: last,
      leading: leading,
      trailing: trailing,
    );
  }
}

/// 一段块序列 → widget 序列，**可选择窗口化**。
class MdBlockLayoutView extends StatefulWidget {
  const MdBlockLayoutView({
    super.key,
    required this.blocks,
    required this.styles,
    required this.mode,
    this.deps,
  });

  final List<MdBlock> blocks;
  final MdStyles styles;
  final MdLayoutMode mode;
  final MdInlineDeps? deps;

  @override
  State<MdBlockLayoutView> createState() => _MdBlockLayoutViewState();
}

class _MdBlockLayoutViewState extends State<MdBlockLayoutView> {
  ScrollPosition? _position;
  MdBlockWindow _window = MdBlockWindow.all;

  /// 每块预排高度（`null` = 这个块量不准）。块身份或宽度变了才重算。
  List<double?>? _heights;
  List<MdBlock>? _heightsForBlocks;
  double _heightsWidth = 0;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final ScrollPosition? next = Scrollable.maybeOf(context)?.position;
    if (!identical(next, _position)) {
      _position?.removeListener(_onScroll);
      _position = next;
      _position?.addListener(_onScroll);
    }
    _scheduleViewportCheck();
  }

  @override
  void dispose() {
    _position?.removeListener(_onScroll);
    super.dispose();
  }

  /// 视口尺寸是**布局产物**：首帧 `build` 时 `hasViewportDimension` 还是 false，
  /// 那时只能铺全部；布局完成后不会再有任何东西触发重建 ⇒ 必须自己补一帧。
  ///
  /// 这是"窗口化到底有没有生效"的关键一脚（第一版漏了它：首帧铺全部，
  /// 然后永远停在全铺——`markdown_lazy_test` 的 built=200 抓到的就是这个）。
  void _scheduleViewportCheck() {
    if (_viewportChecked) return;
    final ScrollPosition? position = _position;
    if (position != null && position.hasViewportDimension) {
      _viewportChecked = true;
      // 首帧已布局完才拿得到视口尺寸：等这一帧结束再改判（build 里不能 setState）
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        if (_canWindow) return; // 已经在窗口化，不用再补
        setState(() {});
      });
      return;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (_viewportChecked) return;
      _scheduleViewportCheck();
    });
  }

  bool _viewportChecked = false;

  void _onScroll() {
    if (!_canWindow) return;
    _recomputeAndSet();
  }

  /// 每块预排高度（纯算术，但上千块逐块建 `TextPainter` 不便宜，所以缓存）。
  List<double?> _heightsFor(List<MdBlock> blocks, double width) {
    final List<double?>? cached = _heights;
    if (cached != null &&
        identical(_heightsForBlocks, blocks) &&
        _heightsWidth == width) {
      return cached;
    }
    final List<double?> out = <double?>[];
    for (final MdBlock block in blocks) {
      out.add(measureMdBlock(block, widget.styles, width));
    }
    _heights = out;
    _heightsForBlocks = blocks;
    _heightsWidth = width;
    return out;
  }

  /// 本组件顶边相对视口顶边的偏移（拿不到就 0 = 认为与视口顶对齐）。
  double _offsetInViewport() {
    final RenderObject? self = context.findRenderObject();
    final RenderObject? viewport = _position?.context.notificationContext
        ?.findRenderObject();
    if (self is RenderBox && viewport is RenderBox && self.attached) {
      return self.localToGlobal(Offset.zero, ancestor: viewport).dy;
    }
    return 0;
  }

  void _recomputeAndSet() {
    final List<double?>? heights = _heights;
    final ScrollPosition? position = _position;
    if (heights == null || position == null) return;
    final MdBlockWindow next = MdBlockWindow.compute(
      heights: heights,
      spacing: widget.styles.blockSpacing,
      scrollOffset: _offsetInViewport(),
      viewportHeight: position.viewportDimension,
    );
    if (next.first == _window.first && next.last == _window.last) return;
    if (!mounted) return;
    setState(() => _window = next);
  }

  bool _canWindow = false;

  @override
  Widget build(BuildContext context) {
    final List<MdBlock> blocks = widget.blocks;
    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints constraints) {
        final double width = constraints.maxWidth;
        final List<double?>? heights = _windowable(width) ? _heightsFor(blocks, width) : null;
        if (heights == null) {
          _canWindow = false;
          _window = MdBlockWindow.all;
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: buildMdBlocks(
              blocks,
              widget.styles,
              deps: widget.deps,
            ),
          );
        }

        _canWindow = true;
        // 首帧 / 宽度变化要先把窗口算出来（滚动监听只在滚动时触发）；
        // 这里在 build 里直接算，不 setState（正在 build）。
        final MdBlockWindow current = MdBlockWindow.compute(
          heights: heights,
          spacing: widget.styles.blockSpacing,
          scrollOffset: _offsetInViewport(),
          viewportHeight: (_position?.hasViewportDimension ?? false)
              ? _position!.viewportDimension
              : 0,
        );
        _window = current;

        final List<Widget> children = <Widget>[];
        if (current.leading > 0) children.add(SizedBox(height: current.leading));
        for (int i = current.first; i <= current.last && i < blocks.length; i++) {
          if (i > current.first) {
            children.add(SizedBox(height: widget.styles.blockSpacing));
          }
          children.add(buildMdBlock(blocks[i], widget.styles, deps: widget.deps));
        }
        if (current.trailing > 0) children.add(SizedBox(height: current.trailing));
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: children,
        );
      },
    );
  }

  /// 窗口化是否成立（见文件头三条）。
  bool _windowable(double width) {
    if (width <= 0) return false;
    if (widget.mode == MdLayoutMode.column) return false;
    if (widget.mode == MdLayoutMode.auto &&
        widget.blocks.length < kLazyBlockThreshold) {
      return false;
    }
    // 没有视口就无从计算窗口（单测里直接 pump 一个 MarkdownText 就是这种情形）
    final ScrollPosition? position = _position;
    if (position == null || !position.hasViewportDimension) return false;
    if (position.viewportDimension <= 0) return false;
    // **每一块都必须量得准**（文件头第 2 条）
    for (final MdBlock block in widget.blocks) {
      if (!mdBlockMeasureIsExact(block, widget.styles, width)) return false;
    }
    return true;
  }
}
