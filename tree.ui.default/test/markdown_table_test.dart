import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:tree_ui_default/ui/app_theme.dart';
import 'package:tree_ui_default/ui/text/markdown/ast.dart';
import 'package:tree_ui_default/ui/text/markdown/block_parser.dart';
import 'package:tree_ui_default/ui/text/markdown/metrics.dart';
import 'package:tree_ui_default/ui/text/markdown/render.dart';
import 'package:tree_ui_default/ui/text/markdown/styles.dart';

/// RENDER M4：Markdown 表格（GFM 管道表）。
///
/// 锁五件事：
/// 1. 解析：列数取表头、`:---` / `:---:` / `---:` 三档对齐、表头与单元格内容；
/// 2. 渲染形态：表头浅底（行装饰铺满整行）、1px `outlineVariant` 网格、单元格 10/6 内边距；
/// 3. 整表横向可滚（自带的 `Scrollbar` + 横向 `SingleChildScrollView`，真的能拖）；
/// 4. 单元格内容走行内解析（`**粗**` / `` `code` `` 在格子里生效）；
/// 5. **标尺与实测同源**：`MdMetrics.measureHeight` 预排的表高 vs 真实渲染高度 ≤2px。
void main() {
  /// 三列：左 / 中 / 右，第一行带行内样式。
  const String sample = '| 名称 | 说明 | 值 |\n'
      '|:---|:---:|---:|\n'
      '| `a.dart` | **粗**体单元格 | 12 |\n'
      '| b | 第二个 | 34 |\n';

  /// 只含一张表（标尺断言用：整段高度 = 表高）。
  const String tableOnly = '| 列一 | 列二 |\n'
      '|:---|---:|\n'
      '| 甲 | 一段文字 |\n'
      '| 乙 | 另一段 |\n';

  Widget host(String data, {double width = 520, bool selectable = true}) {
    return MaterialApp(
      theme: AppTheme.light(const Color(0xFF00FF8C)),
      home: Scaffold(
        body: Padding(
          padding: const EdgeInsets.all(16),
          child: SizedBox(
            width: width,
            child: MarkdownText(
              data: data,
              fontSize: 14,
              height: 1.55,
              selectable: selectable,
            ),
          ),
        ),
      ),
    );
  }

  MdStyles stylesOf(WidgetTester tester) => MdStyles.of(
        tester.element(find.byType(MarkdownText)),
        fontSize: 14,
        height: 1.55,
      );

  group('解析', () {
    test('列数取表头；三档对齐；表头与单元格内容', () {
      final MdDocument doc = parseMarkdown(sample);
      expect(doc.blocks.length, 1, reason: '`|` 行必须被表格吃干净，不许漏回段落');

      final MdTable table = doc.blocks.single as MdTable;
      expect(table.header.length, 3, reason: '列数取表头');
      expect(table.aligns, <MdTableAlign>[
        MdTableAlign.left,
        MdTableAlign.center,
        MdTableAlign.right,
      ]);
      expect(table.rows.length, 2);

      expect((table.header[0].inlines.single as MdText).text, '名称');
      expect(table.rows[0][0].inlines.single, isA<MdCodeSpan>(),
          reason: '单元格走行内解析：`` `a.dart` `` 是代码段');
      expect(table.rows[0][1].inlines.whereType<MdStrong>(), hasLength(1),
          reason: '单元格里的 `**粗**` 是 strong');
      expect((table.rows[1][2].inlines.single as MdText).text, '34');
    });

    test('短行补空单元格、长行截断；`\\|` 是单元格里的字面竖线', () {
      final MdTable table = parseMarkdown(<String>[
        '| a | b |',
        '|---|---|',
        '| 1 |', // 短行：第二个格子补空
        '| 1 | 2 | 3 |', // 长行：第三个格子丢弃
        r'| x \| y | z |', // 转义竖线留在单元格里
      ].join('\n')).blocks.single as MdTable;

      expect(table.rows.length, 3);
      expect(table.rows[0].length, 2);
      expect(table.rows[0][1].inlines, isEmpty,
          reason: '短行补出来的空单元格没有行内节点');
      expect(table.rows[1].length, 2, reason: '列数取表头，多出来的格子丢弃');
      expect((table.rows[2][0].inlines.single as MdText).text, 'x | y');
    });

    test('不是表格的形态保持原样：分隔行没有 `|`、列数对不上、首尾竖线可省', () {
      // `| a |` + `---`：分隔行不带竖线 ⇒ 不是单列表格（`---` 仍是分隔线）
      final MdDocument divider = parseMarkdown('| a |\n---');
      expect(divider.blocks.whereType<MdTable>(), isEmpty);
      expect(divider.blocks.whereType<MdDivider>(), hasLength(1));

      // 列数对不上 ⇒ 不是表格（两个块都留作段落）
      final MdDocument mismatch = parseMarkdown('| a | b |\n|---|\n| 1 | 2 |');
      expect(mismatch.blocks.whereType<MdTable>(), isEmpty);

      // 首尾竖线可省
      final MdTable loose =
          parseMarkdown('a | b\n--- | ---\n1 | 2').blocks.single as MdTable;
      expect(loose.header.length, 2);
      expect(loose.rows.length, 1);
    });
  });

  group('渲染', () {
    testWidgets('表头浅底 + 1px outlineVariant 网格 + 表头 w600 + 列对齐',
        (WidgetTester tester) async {
      await tester.pumpWidget(host(sample));
      await tester.pumpAndSettle();

      final MdStyles styles = stylesOf(tester);
      final Table table = tester.widget<Table>(find.byType(Table));

      // 表头底色：用 TableRow.decoration 铺满整行（不是每格各铺一块）
      final Decoration? header = table.children.first.decoration;
      expect(header, isA<BoxDecoration>());
      expect((header! as BoxDecoration).color, styles.tableHeaderBackground,
          reason: '表头底色必须取 MdStyles 的同一个常量（渲染与标尺同源）');
      expect(table.children[1].decoration, isNull, reason: '数据行不铺底色');

      // 1px outlineVariant 网格
      final TableBorder border = table.border!;
      expect(border.top.width, 1);
      expect(border.top.color, styles.tableBorder);
      expect(border.verticalInside.width, 1, reason: '内线也要画（1px 网格）');

      // 表头文字 w600
      final Text headerCell = tester.widget<Text>(find.text('名称'));
      expect(headerCell.style?.fontWeight, FontWeight.w600);

      // 对齐：每格一个 Align，按分隔行的 `:` 规则（左 / 中 / 右）
      final List<Alignment?> aligns = tester
          .widgetList<Align>(find.byType(Align))
          .map((Align a) => a.alignment as Alignment?)
          .toList();
      expect(aligns.take(3).toList(), <Alignment>[
        Alignment.centerLeft,
        Alignment.center,
        Alignment.centerRight,
      ], reason: '表头这一行的三档对齐');
    });

    testWidgets('单元格内容走行内解析：粗体与行内代码在格子里生效',
        (WidgetTester tester) async {
      await tester.pumpWidget(host(sample));
      await tester.pumpAndSettle();

      // `**粗**体单元格` → Text.rich，里面有一个 w700 的 span
      final Text bold = tester.widget<Text>(find.text('粗体单元格'));
      final List<TextSpan> boldLeaves = <TextSpan>[];
      bold.textSpan!.visitChildren((InlineSpan span) {
        if (span is TextSpan && span.text != null) boldLeaves.add(span);
        return true;
      });
      expect(
        boldLeaves.any((TextSpan s) => s.style?.fontWeight == FontWeight.w700),
        isTrue,
        reason: '单元格里的 `**粗**` 必须真的变粗',
      );

      // `` `a.dart` `` → 行内代码（等宽）
      final Text code = tester.widget<Text>(find.text('a.dart'));
      final List<TextSpan> codeLeaves = <TextSpan>[];
      code.textSpan!.visitChildren((InlineSpan span) {
        if (span is TextSpan && span.text != null) codeLeaves.add(span);
        return true;
      });
      expect(codeLeaves.single.style?.fontFamily, 'Consolas');
    });

    testWidgets('整表横向可滚：自带 Scrollbar + 横向 SingleChildScrollView，拖动真的滚',
        (WidgetTester tester) async {
      // 宽表：第一列顶到单元格宽度上限（360）+ 内边距 ⇒ 总宽超过 320 的视口
      const String wide = '| A | B |\n'
          '|---|---|\n'
          '| 0123456789012345678901234567890123456789'
              '0123456789012345678901234567890123456789'
              '0123456789012345678901234567890123456789 | b |\n';
      // selectable: false —— 这里只验表格自己的横向滚动；外层的 SelectionArea
      // 会跟拖动手势抢（框选），那是别的用例的事。
      await tester.pumpWidget(host(wide, width: 320, selectable: false));
      await tester.pumpAndSettle();

      final SingleChildScrollView scv = tester.widget<SingleChildScrollView>(
        find.byType(SingleChildScrollView),
      );
      expect(scv.scrollDirection, Axis.horizontal, reason: '整表横向滚动');
      expect(scv.controller, isNotNull, reason: '用表格自带的 controller');

      final Scrollbar bar = tester.widget<Scrollbar>(find.byType(Scrollbar));
      expect(bar.controller, same(scv.controller),
          reason: '滚动条与滚动视图共用同一个 controller（不挂平台原生滚动条）');

      final double before = tester.getTopLeft(find.byType(Table)).dx;
      await tester.drag(find.byType(Table), const Offset(-120, 0));
      await tester.pumpAndSettle();
      expect(tester.getTopLeft(find.byType(Table)).dx, lessThan(before),
          reason: '表格比视口宽 ⇒ 必须能横向滚出去');
    });

    testWidgets('表格块：标尺预排高度 vs 实际渲染高度 ≤2px',
        (WidgetTester tester) async {
      await tester.pumpWidget(host(tableOnly));
      await tester.pumpAndSettle();

      final MdStyles styles = stylesOf(tester);
      final double measured = tester.getSize(find.byType(MarkdownText)).height;
      final double predicted =
          MdMetrics.of(tableOnly).measureHeight(520, styles);

      expect(
        (predicted - measured).abs(),
        lessThan(2),
        reason: '标尺与实测漂了：predicted=$predicted measured=$measured'
            '（内边距 / 行高必须都取自 MdStyles，渲染与标尺同源）',
      );

      // 指纹要覆盖表格：表头 1 行 + 数据 2 行 = 3 个硬行
      final MdMetrics metrics = MdMetrics.of(tableOnly);
      expect(metrics.hardLineCount, 3);
      expect(metrics.structureKey, contains('t2x2'),
          reason: '指纹带上"列数×行数"，表格一变行高缓存就换键');
      expect(MdMetrics.of('$tableOnly\n| 丙 | 第三段 |').structureKey,
          isNot(metrics.structureKey),
          reason: '多一行数据指纹必须变');
    });

    testWidgets('长单元格折行时标尺照样准（列宽上限 = 标尺的预排宽度 ≤2px）',
        (WidgetTester tester) async {
      // 一个远超上限的格子：列宽 = min(内容固有宽度, tableCellMaxWidth)，
      // 所以标尺按上限预排出来的折行位置就是实测的折行位置。
      final String long = '很长的单元格内容' * 30;
      final String data = '| 列一 | 列二 |\n|---|---|\n| $long | 短 |\n';
      await tester.pumpWidget(host(data));
      await tester.pumpAndSettle();

      final MdStyles styles = stylesOf(tester);
      final double measured = tester.getSize(find.byType(MarkdownText)).height;
      final double predicted = MdMetrics.of(data).measureHeight(520, styles);
      expect(
        (predicted - measured).abs(),
        lessThan(2),
        reason: '折行的格子也要算准：predicted=$predicted measured=$measured',
      );
      expect(measured, greaterThan(3 * 21), reason: '这一格确实折成了多行');
    });
  });
}
