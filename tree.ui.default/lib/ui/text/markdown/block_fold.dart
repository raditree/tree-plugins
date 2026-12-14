/// **折叠块**渲染器（P6a / T4-2）：`<|TreeFoldStart|> 标题` … `<|/TreeFoldEnd|>`。
///
/// 用户 2026-12-07 拍板（B10）：标记**后可跟同行标题**。
///
/// ## 口径（每条都有判据）
/// 1. **标题**取标记后的同行文本；空 ⇒ 显示「展开详情」（不留空行：箭头 + 块数
///    直接跟上）——见 [titleOrDefault]。
/// 2. **块数**在标题右侧给一句「N 块」：收起时用户唯一能判断"值不值得点"的信息。
/// 3. **展开态进 [RowExpandStore]**（与中栏折叠组**同一份**状态）：标尺要读它才能
///    在布局之前算准高度（收起态的子块高度不进标尺）。
///    key = `md-fold:<标题>:<块数>:<层>` —— **不带源码正文**：正文一变就是另一份
///    文档，用正文当键会让同一处折叠在流式追加时反复换键、展开态乱跳。
/// 4. **默认收起**（用户 2026-12-14 拍板，推翻分册 E 的 D12）：折叠块的意义就是
///    "先别摊开"，一屏就摊开等于没折叠。点过之后以 store 为准。
/// 5. **只缩进 3 层**：更深的层共用同一缩进步长，靠左侧竖线的层数区分（与文件树同档）。
/// 6. 箭头是**可点区域**（不只是箭头本身）：一行的点击热区太小，用户点不中就会
///    以为"折叠块坏了"（分册 E 的降级纪律：绝不画"看着能点却没反应"的东西）。
library;

import 'package:flutter/material.dart';

import '../../metrics/expand_store.dart';
import 'ast.dart';
import 'inline_render.dart';
import 'renderer_api.dart';
import 'styles.dart';

/// 折叠标题的默认文案（空标题时）。
const String kFoldDefaultTitle = '展开详情';

/// 折叠块最多缩进几层（更深的层不继续缩进）。
const int kFoldMaxIndentDepth = 3;

/// 标题：给了就用，空白就用默认文案。
String foldTitleOrDefault(String title) {
  final String trimmed = title.trim();
  return trimmed.isEmpty ? kFoldDefaultTitle : trimmed;
}

/// 展开态在 [RowExpandStore] 里的键。
///
/// **为什么不带源码**：见文件头口径 3。块数进键是因为它进指纹（见
/// `metrics.dart` 的 `_Tally`）——键与指针对不上时，高度缓存会拿错高度。
String foldExpandKey({
  required String title,
  required int blockCount,
  required int depth,
}) =>
    'md-fold:${foldTitleOrDefault(title)}:$blockCount:$depth';

/// 这个折叠块的**默认**展开态。
///
/// **默认收起**（用户 2026-12-14 拍板，推翻分册 E 的 D12「默认展开、>20 块收起」）。
/// 理由（用户原话大意）：折叠块的意义就是"先别摊开"，一屏就摊开等于没折叠。
/// 用户点过之后以 [RowExpandStore] 里的显式值为准。
///
/// 参数 [blockCount] 保留但不再参与判断：接口不变，将来若要恢复"按块数分档"
/// 只需改这一行的算式，所有调用点（renderer / 标尺 / 缓存键）都不用动。
bool foldDefaultExpanded(int blockCount) => false;

/// 折叠块的 renderer（注册表用）。
class MdFoldRenderer extends MdBlockRenderer {
  const MdFoldRenderer();

  @override
  Type get blockType => MdFold;

  @override
  Widget build(MdRenderContext context, MdBlock block) {
    final MdFold fold = block as MdFold;
    return MdFoldView(
      fold: fold,
      styles: context.styles,
      deps: context.deps,
      buildBlocks: context.buildBlocks,
    );
  }

  @override
  double? measure(MdMeasureContext context, MdBlock block) {
    final MdFold fold = block as MdFold;
    final MdStyles styles = context.styles;
    final String key = foldExpandKey(
      title: fold.title,
      blockCount: fold.blocks.length,
      depth: fold.depth,
    );
    final bool expanded = RowExpandStore.instance.isExpanded(
      key,
      fallback: foldDefaultExpanded(fold.blocks.length),
    );
    return foldHeight(
      headerRowHeight: styles.foldHeaderRowHeight,
      headerPadding: styles.foldHeaderPadding,
      bodyTop: styles.foldBodyTop,
      expanded: expanded,
      childHeight: expanded
          ? context.measureBlocks(
              fold.blocks,
              styles,
              // 子块的可用宽度必须与渲染同源：外层缩进 [foldIndentOf] +
              // 正文左侧缩进 [MdStyles.foldBodyIndent] 都要减掉。少减一个，
              // 折行位置就不同 ⇒ 标尺与实测漂（宽度是折行的唯一输入）。
              context.width -
                  foldIndentOf(fold.depth, styles) -
                  styles.foldBodyIndent,
              depth: context.depth + 1,
            )
          : 0,
    );
  }
}

/// 某层的缩进宽度（只缩进前三层，见文件头口径 5）。
double foldIndentOf(int depth, MdStyles styles) =>
    styles.foldIndent * (depth.clamp(0, kFoldMaxIndentDepth)).toDouble();

/// 折叠块的总高（渲染与标尺**同一算式**）。
///
/// 头行高度取 [MdStyles.foldHeaderRowHeight]（**定值**，与渲染里那行的
/// `SizedBox` 同源），不是"字号 × 行距"推算：
/// 推出来的值是 16.9，而 `Text` 实际占 19.5（行高倍数 × 字体度量的取整差异），
/// 两块叠加就能把"标尺 vs 实测"顶到 2.3px——`markdown_fold_test` 抓到的就是这个。
double foldHeight({
  required double headerRowHeight,
  required EdgeInsets headerPadding,
  required double bodyTop,
  required bool expanded,
  required double childHeight,
}) {
  final double header = headerPadding.vertical + headerRowHeight;
  // 展开时正文上方还有一段 [bodyTop]（渲染里是 `Padding(top:)`）：
  // 漏掉它就是"标尺比实测矮 2px"（`markdown_fold_test` 抓到的正是这个）。
  return expanded ? header + bodyTop + childHeight : header;
}

/// 折叠块的 widget。
///
/// 为什么 `StatefulWidget` 而不是每次从 `RowExpandStore` 现读：它要监听 store
/// （别处改了同一 key 的状态时要跟着重画），并且要在自己的一帧里 `setState`。
class MdFoldView extends StatefulWidget {
  const MdFoldView({
    super.key,
    required this.fold,
    required this.styles,
    required this.buildBlocks,
    this.deps,
  });

  final MdFold fold;
  final MdStyles styles;
  final MdInlineDeps? deps;
  final List<Widget> Function(
    List<MdBlock> blocks,
    MdStyles styles, {
    int depth,
    MdInlineDeps? deps,
  }) buildBlocks;

  @override
  State<MdFoldView> createState() => _MdFoldViewState();
}

class _MdFoldViewState extends State<MdFoldView> {
  late String _key;
  late bool _expanded;

  @override
  void initState() {
    super.initState();
    _syncKey();
  }

  @override
  void didUpdateWidget(covariant MdFoldView oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncKey();
  }

  /// 键（标题 / 块数 / 层）变了 ⇒ 展开态重新按默认口径取。
  void _syncKey() {
    final MdFold fold = widget.fold;
    final String key = foldExpandKey(
      title: fold.title,
      blockCount: fold.blocks.length,
      depth: fold.depth,
    );
    _key = key;
    _expanded = RowExpandStore.instance.isExpanded(
      key,
      fallback: foldDefaultExpanded(fold.blocks.length),
    );
  }

  void _toggle() {
    final bool next = !_expanded;
    setState(() => _expanded = next);
    // 写进共享 store：标尺要靠它算高度（否则收起之后还按展开算，补白偏大）
    RowExpandStore.instance.set(_key, next);
  }

  @override
  Widget build(BuildContext context) {
    final MdFold fold = widget.fold;
    final MdStyles styles = widget.styles;
    final String title = foldTitleOrDefault(fold.title);
    final int count = fold.blocks.length;

    final Widget header = InkWell(
      onTap: _toggle,
      borderRadius: MdStyles.foldRadius,
      child: Padding(
        padding: styles.foldHeaderPadding,
        child: SizedBox(
          // 头行高度是**定值**（标尺按同一个值算），见 `MdStyles.foldHeaderRowHeight`
          height: styles.foldHeaderRowHeight,
          child: Row(
            children: <Widget>[
              // 箭头：展开朝下 / 收起朝右（与中栏折叠组同一个语义方向）
              SizedBox(
                width: styles.foldMarkerWidth,
                child: Icon(
                  _expanded ? Icons.expand_more : Icons.chevron_right,
                  size: styles.foldMarkerSize,
                  color: styles.foldMarkerColor,
                ),
              ),
              Expanded(
                child: Text(
                  title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: styles.foldHeader,
                ),
              ),
              const SizedBox(width: 8),
              // 块数：收起时用户唯一能判断"值不值得点"的信息
              Text('$count 块', style: styles.foldMeta),
            ],
          ),
        ),
      ),
    );

    final Widget body = _expanded
        ? Padding(
            padding: EdgeInsets.only(
              left: styles.foldBodyIndent,
              top: styles.foldBodyTop,
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: widget.buildBlocks(
                fold.blocks,
                styles,
                depth: 0,
                deps: widget.deps,
              ),
            ),
          )
        : const SizedBox.shrink();

    return Padding(
      padding: EdgeInsets.only(left: foldIndentOf(fold.depth, styles)),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[header, body],
      ),
    );
  }
}

/// 「折标记未配对」的一行灰字提示（只读，不阻断）。
class MdFoldNoteRenderer extends MdBlockRenderer {
  const MdFoldNoteRenderer();

  @override
  Type get blockType => MdFoldNote;

  @override
  Widget build(MdRenderContext context, MdBlock block) {
    return Text(
      (block as MdFoldNote).text,
      style: context.styles.foldNote,
    );
  }

  @override
  double? measure(MdMeasureContext context, MdBlock block) =>
      // 一行灰字：按样式自己的行高算（不折行——提示文案是固定的短句）
      (context.styles.foldNote.fontSize ?? 11) *
      (context.styles.foldNote.height ?? 1.3);
}
