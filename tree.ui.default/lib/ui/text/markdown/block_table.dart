/// **表格**块渲染器（P6a / W-9：从 `render.dart` 的 switch 搬出）。
///
/// **为什么用 `Table` 而不是自拼 `Row/Column`**：
/// 1. 表头底色要铺满整行——`TableRow.decoration` 就是干这个的（自拼要给每个单元格
///    自己铺底色，还得保证同一行里各列等高）；
/// 2. 1px 网格——`TableBorder.all` 一次画完外框与所有内线，自拼要拼 4 条边 × 每个
///    单元格，并且要处理"相邻单元格的双线"；
/// 3. 同一行里各列**天然等高**（高度取该行最高的单元格），自拼要靠 `IntrinsicHeight`
///    兜，代价更高；
/// 4. 列宽用 `IntrinsicColumnWidth`（由内容决定）⇒ 表格**不折行**、整体横向滚动；
///    单元格自身超过 [MdStyles.tableCellMaxWidth] 就在格子里折行（防一张表被一个长
///    单元格撑到几千像素）。
///
/// 代价：`IntrinsicColumnWidth` 需要额外量一遍每个单元格（Flutter 文档明确说贵），
/// 但表格通常只有几行几列，可接受；换成固定列宽就得先知道每列内容宽度，反而更贵。
library;

import 'package:flutter/material.dart';

import 'ast.dart';
import 'inline_render.dart';
import 'measure_util.dart';
import 'renderer_api.dart';
import 'styles.dart';

/// 表格块渲染器。
class MdTableRenderer extends MdBlockRenderer {
  const MdTableRenderer();

  @override
  Type get blockType => MdTable;

  @override
  Widget build(MdRenderContext context, MdBlock block) {
    return MdTableView(
      table: block as MdTable,
      styles: context.styles,
      deps: context.deps,
    );
  }

  @override
  double? measure(MdMeasureContext context, MdBlock block) {
    final MdTable table = block as MdTable;
    final MdStyles styles = context.styles;
    // 表格高度 = 表头行高 + 数据行数 × 行高 + 边框/内边距。
    // - 行高 = 单元格内边距（[MdStyles.tableCellPadding]，渲染与标尺同源）
    //   + 该行最高单元格的文字高度；
    // - 文字高度按 [MdStyles.tableCellMaxWidth] 预排：列宽由最宽的格子决定，
    //   而任何"超过上限"的格子拿到的可用宽度恰好就是上限（见该常量的注释），
    //   所以预排的折行位置与实测一致；
    // - `Table` 的 `TableBorder` 只画不占尺寸（RenderTable 的 size 不含边框），
    //   所以这里不加边框宽度。
    double height = styles.tableRowHeight(
      mdCellsHeight(table.header, styles.tableHeader),
    );
    for (final List<MdTableCell> cells in table.rows) {
      height += styles.tableRowHeight(
        mdCellsHeight(cells, styles.body),
      );
    }
    return height;
  }
}

/// 表格视图。
class MdTableView extends StatefulWidget {
  const MdTableView({
    super.key,
    required this.table,
    required this.styles,
    this.deps,
  });

  final MdTable table;
  final MdStyles styles;
  final MdInlineDeps? deps;

  @override
  State<MdTableView> createState() => _MdTableViewState();
}

class _MdTableViewState extends State<MdTableView> {
  /// 表格自己的横向滚动（不吃中栏纵向手势；不挂平台原生滚动条）。
  final ScrollController _hScroll = ScrollController();

  @override
  void dispose() {
    _hScroll.dispose();
    super.dispose();
  }

  /// 一个单元格：内边距 → 按列对齐 → 宽度上限内折行。
  ///
  /// `Align` 在这里不是装饰：列宽由最宽的格子决定，同一列里较窄的格子要让文字
  /// 按 `:---:` / `---:` 的规则贴到对侧（`Align` 会撑满单元格宽度再放子节点）。
  Widget _cell(
    List<MdInline> inlines,
    TextStyle style,
    MdTableAlign align,
  ) {
    final MdStyles styles = widget.styles;
    final Alignment alignment = switch (align) {
      MdTableAlign.left => Alignment.centerLeft,
      MdTableAlign.center => Alignment.center,
      MdTableAlign.right => Alignment.centerRight,
    };
    return Padding(
      padding: styles.tableCellPadding,
      child: Align(
        alignment: alignment,
        child: ConstrainedBox(
          constraints: const BoxConstraints(
            maxWidth: MdStyles.tableCellMaxWidth,
          ),
          child: mdRichOrText(inlines, style, styles, widget.deps),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final MdTable table = widget.table;
    final MdStyles styles = widget.styles;

    TableRow row(
      List<MdTableCell> cells,
      TextStyle style, {
      Color? background,
    }) {
      return TableRow(
        // 表头底色用行装饰铺满整行（不是每格各铺一块，边缘不会漏缝）
        decoration: background == null
            ? null
            : BoxDecoration(color: background),
        children: <Widget>[
          for (int c = 0; c < cells.length; c++)
            _cell(cells[c].inlines, style, table.aligns[c]),
        ],
      );
    }

    return Scrollbar(
      controller: _hScroll,
      child: SingleChildScrollView(
        controller: _hScroll,
        scrollDirection: Axis.horizontal,
        child: Table(
          defaultColumnWidth: const IntrinsicColumnWidth(),
          border: TableBorder.all(color: styles.tableBorder, width: 1),
          defaultVerticalAlignment: TableCellVerticalAlignment.middle,
          children: <TableRow>[
            row(table.header, styles.tableHeader,
                background: styles.tableHeaderBackground),
            for (final List<MdTableCell> cells in table.rows)
              row(cells, styles.body),
          ],
        ),
      ),
    );
  }
}
