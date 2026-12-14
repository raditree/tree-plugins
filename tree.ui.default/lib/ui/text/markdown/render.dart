/// 自研 Markdown 渲染的**入口**（RENDER M1，M4 补表格 / 可点链接 / 公式接线）。
///
/// P6a 起这个文件只剩三件事：
/// 1. [MarkdownText] 宿主（样式解析、解析结果取记忆化值、包一层 `SelectionArea`）；
/// 2. `_MdBody`：持有"行内交互"的跨帧状态（链接识别器 / hover）；
/// 3. **选一个布局策略**（[MdLayoutMode]）：铺全部块 / 块级窗口化（`lazy.dart`）。
///
/// 每种块画成什么在注册表里（`registry.dart` → `block_*.dart`），
/// "块 → widget"的入口只有一份（`block_build.dart`）。
///
/// 为什么把渲染分支搬走：改之前这里是一个 8 分支 `switch`，`metrics.dart` 里另有
/// 一份同样分支的 switch，两边必须长得一样；漂了就是"标尺说 90、实测 84"，
/// 界面上表现为滚动条抖动。搬走之后加一种块 = 加一个文件 + 注册一行。
///
/// 两条硬约束（计划 §4.3）不变：
/// 1. **不新增 `SelectableText`**：每个块都是 `Text` / `Text.rich`，跨行框选靠外层
///    一个 `SelectionArea`（[MarkdownText] 默认自己包一层，与旧 `MarkdownView` 同口径）；
/// 2. **解析不在 `build` 里跑全文**：原文 → 文档走 `parseMarkdownMemo`（按原文记忆化）。
library;

import 'package:flutter/material.dart';

import '../../services/editor_settings.dart';
import '../../services/file_open_request.dart';
import '../../widgets/app_toast.dart';
import '../../widgets/context_menu.dart';
import 'ast.dart';
import 'block_parser.dart';
import 'inline_render.dart';
import 'lazy.dart';
import 'styles.dart';

// 块构建的唯一入口在 `block_build.dart`（P6a 搬出）：这里 re-export，
// 既有调用点与测试一行都不用改（"搬走"不该变成"改所有调用方"）。
export 'block_build.dart' show buildMdBlocks, buildMdBlock;
// 代码块控件同理：它是围栏特殊化器降级落点，也是既有测试用的名字。
export 'block_code.dart' show MdCodeBlockView;
export 'inline_render.dart' show MdInlineDeps;

/// Markdown 正文（中栏消息 / 思考详情共用）。
///
/// 文件预览仍走旧 [MarkdownView]（`flutter_markdown_plus`，见 `markdown_view.dart`）。
class MarkdownText extends StatelessWidget {
  const MarkdownText({
    super.key,
    required this.data,
    this.fontSize = 14,
    this.height = 1.55,
    this.weight,
    this.color,
    this.compact = false,
    this.selectable = true,
    this.layout = MdLayoutMode.auto,
  });

  /// Markdown 原文。
  final String data;

  /// 正文字号（消息 14 / 思考详情 13）。
  final double fontSize;

  /// 正文行距（消息 1.55 / 思考详情 1.6）。
  final double height;

  /// 正文字重（null = 跟随主题）。
  final FontWeight? weight;

  /// 正文颜色（null = 主题 onSurface）。
  final Color? color;

  /// 紧凑口径（思考详情：块间距、标题间距收一档）。
  final bool compact;

  /// 是否自建一层 [SelectionArea]（同一条消息是一个连续选区）。
  final bool selectable;

  /// 布局策略（缺省自动：块多且每块都量得准时窗口化，见 `lazy.dart`）。
  ///
  /// 做成参数而不是"永远自动"：窗口化是**选一个实现**，不是在新老代码之间加 if。
  /// 测试与特殊情况可以显式钉住其中一种。
  final MdLayoutMode layout;

  @override
  Widget build(BuildContext context) {
    // 「文件名高亮」色参与样式（链接 / 路径）：设置一改就得重算，否则停在旧色上
    return ListenableBuilder(
      listenable: EditorSettings.instance,
      builder: (BuildContext context, Widget? child) => _buildContent(context),
    );
  }

  Widget _buildContent(BuildContext context) {
    if (data.trim().isEmpty) return const SizedBox.shrink();
    final MdStyles styles = MdStyles.of(
      context,
      fontSize: fontSize,
      height: height,
      weight: weight,
      color: color,
      compact: compact,
    );
    final MdDocument doc = parseMarkdownMemo(data);
    // 块树交给一个 StatefulWidget：链接的点击识别器、hover 状态都要跨帧活着
    // （见 MdInlineDeps）；MarkdownText 本身保持无状态，重建只换数据。
    final Widget body = _MdBody(
      blocks: doc.blocks,
      styles: styles,
      layout: layout,
    );
    // 选区右键统一成 TREE 风格（与右键菜单同一套长相与中文文案）：
    // 默认的 Material 桌面工具栏是 150ms 淡入 + 左右各 20 内边距 + 48×48 按钮，
    // 在文件里是一种、在消息里又是另一种，用户会当成 bug。见 context_menu.dart。
    return selectable
        ? SelectionArea(contextMenuBuilder: buildTreeSelectionToolbar, child: body)
        : body;
  }
}

/// 正文块的宿主：持有"行内交互"的跨帧状态（链接识别器 / hover），并负责把
/// 链接点击落成 [FileOpenRequest]。
class _MdBody extends StatefulWidget {
  const _MdBody({
    required this.blocks,
    required this.styles,
    required this.layout,
  });

  final List<MdBlock> blocks;
  final MdStyles styles;
  final MdLayoutMode layout;

  @override
  State<_MdBody> createState() => _MdBodyState();
}

class _MdBodyState extends State<_MdBody> {
  late final MdInlineDeps _deps = MdInlineDeps(
    onLinkTap: _openLink,
    onHoverChanged: () => setState(() {}),
  );

  @override
  void dispose() {
    _deps.dispose();
    super.dispose();
  }

  /// 打开链接：工作区文件 → 右栏文件窗（与旧 `MarkdownView._openLink` 同口径）。
  ///
  /// 中栏对话没有"当前文件"概念，相对路径按**工作区根**解析（[FileOpenRequest.open]
  /// 的 `baseDir` 传 null 就是这个意思）。
  void _openLink(String href) {
    final String? path = mdLinkPath(href);
    if (path == null) return;
    if (FileOpenRequest.instance.open(path)) return;
    if (!mounted) return;
    AppToast.auto(
      context,
      '无法在当前工作区打开：$path',
      duration: const Duration(seconds: 2),
    );
  }

  @override
  Widget build(BuildContext context) {
    return MdBlockLayoutView(
      blocks: widget.blocks,
      styles: widget.styles,
      mode: widget.layout,
      deps: _deps,
    );
  }
}
