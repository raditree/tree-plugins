import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:tree_ui_default/ui/app_theme.dart';
import 'package:tree_ui_default/ui/text/markdown/graph_parse.dart';
import 'package:tree_ui_default/ui/text/markdown/graph_view.dart';
import 'package:tree_ui_default/ui/text/markdown/styles.dart';

/// 流程图解析（`mermaid` 的 `graph TD/LR` 子集，P6b / T6-2）。
///
/// 锁四件事：
/// 1. **认得的语法真能解析**（节点数 / 边数 / 形状 / 标签边 / 方向）；
/// 2. **分层正确**（最长路径定层，上游在第 0 层，同层按原文顺序）；
/// 3. **不认识的语法整块退化**（不是跳过那一行继续画半张图）；
/// 4. **超限退化**（节点 > 60 / 层 > 8 / 成环）。
void main() {
  group('认得的语法', () {
    test('两条边的线性图：节点数、边数、分三层', () {
      final GraphParseResult result = parseGraph('graph TD\n'
          '  A[开始] --> B[处理]\n'
          '  B --> C[结束]');

      expect(result.isDiagram, isTrue, reason: '这是标准写法，必须能画');
      final GraphDiagram diagram = result.diagram!;
      expect(diagram.nodes.length, 3);
      expect(diagram.edges.length, 2);
      expect(diagram.layerCount, 3, reason: 'A → B → C 是三层');
      expect(diagram.nodeOf('A')!.layer, 0, reason: '最上游在第 0 层');
      expect(diagram.nodeOf('B')!.layer, 1);
      expect(diagram.nodeOf('C')!.layer, 2);
      expect(diagram.nodeOf('A')!.label, '开始');
    });

    test('三种节点形状：矩形 / 圆角 / 菱形', () {
      final GraphDiagram diagram = parseGraph('graph TD\n'
          '  A[矩形] --> B(圆角)\n'
          '  B --> C{菱形}')
          .diagram!;
      expect(diagram.nodeOf('A')!.shape, GraphNodeShape.rect);
      expect(diagram.nodeOf('B')!.shape, GraphNodeShape.rounded);
      expect(diagram.nodeOf('C')!.shape, GraphNodeShape.diamond);
    });

    test('标签边：`-->|文字|` 的标签进边，节点标签不受影响', () {
      final GraphDiagram diagram = parseGraph('graph TD\n'
          '  A[甲] -->|是| B[乙]\n'
          '  A -->|否| C[丙]')
          .diagram!;
      expect(diagram.edges.length, 2);
      expect(diagram.edges[0].label, '是');
      expect(diagram.edges[1].label, '否');
      expect(diagram.nodeOf('B')!.label, '乙', reason: '边标签不许污染节点文字');
    });

    test('只写 id 的节点：id 自己当文字', () {
      final GraphDiagram diagram = parseGraph('graph TD\n  Start --> End').diagram!;
      expect(diagram.nodeOf('Start')!.label, 'Start');
      expect(diagram.nodes.length, 2);
    });

    test('方向：TD/TB 上下，LR/RL 左右；省略默认上下', () {
      expect(
        parseGraph('graph TD\n A --> B').diagram!.direction,
        GraphDirection.topDown,
      );
      expect(
        parseGraph('graph TB\n A --> B').diagram!.direction,
        GraphDirection.topDown,
      );
      expect(
        parseGraph('graph LR\n A --> B').diagram!.direction,
        GraphDirection.leftRight,
      );
      expect(
        parseGraph('graph\n A --> B').diagram!.direction,
        GraphDirection.topDown,
        reason: '不写方向按 TD',
      );
      expect(
        parseGraph('flowchart LR\n A --> B').diagram!.direction,
        GraphDirection.leftRight,
        reason: '`flowchart` 是 `graph` 的别名',
      );
    });

    test('分层按最长路径：短支路不会把长链的节点挤到同一层', () {
      // A → B → C → D 与 A → D：D 必须落在最后一层（最长路径），不是第二层
      final GraphDiagram diagram = parseGraph('graph TD\n'
          '  A --> B\n  B --> C\n  C --> D\n  A --> D')
          .diagram!;
      expect(diagram.nodeOf('D')!.layer, 3, reason: '（最长路径定层）');
      expect(diagram.layerCount, 4);
    });

    test('同层内按原文出现顺序，不按字典序', () {
      final GraphDiagram diagram = parseGraph('graph TD\n'
          '  R --> Z\n  R --> A')
          .diagram!;
      final List<GraphNode> layer1 = diagram.nodesInLayer(1);
      expect(
        layer1.map((GraphNode n) => n.id).toList(),
        <String>['Z', 'A'],
        reason: '原文先写 Z 后写 A，就按这个顺序摆',
      );
    });

    test('中文 id 与分号结尾都认', () {
      final GraphDiagram diagram = parseGraph('graph TD;\n'
          '  开始 --> 结束;')
          .diagram!;
      expect(diagram.nodes.length, 2);
      expect(diagram.nodeOf('开始')!.label, '开始');
    });
  });

  group('不认识的语法整块退化', () {
    test('时序图 / 类图 / 状态图：首行就不是 graph', () {
      for (final String source in <String>[
        'sequenceDiagram\n  A->>B: 你好',
        'classDiagram\n  class A',
        'stateDiagram\n  [*] --> A',
      ]) {
        final GraphParseResult result = parseGraph(source);
        expect(result.isDiagram, isFalse, reason: '`$source` 不该被画成流程图');
        expect(result.reason, isNotNull, reason: '必须给出退化原因');
      }
    });

    test('subgraph / classDef 这类不认的行：整块退化，而不是跳过那行继续画', () {
      for (final String source in <String>[
        'graph TD\n  subgraph 一组\n  A --> B\n  end',
        'graph TD\n  classDef red fill:#f00',
        'graph TD\n  click A callback',
      ]) {
        expect(
          parseGraph(source).isDiagram,
          isFalse,
          reason: '`$source` 里有不认识的行 ⇒ 整块退化（半张图比没图更误导）',
        );
      }
    });

    test('一行两个箭头 / 无向线：退化', () {
      expect(parseGraph('graph TD\n  A --> B --> C').isDiagram, isFalse);
      expect(parseGraph('graph TD\n  A --- B').isDiagram, isFalse);
    });

    test('形状符号不配对：退化（不猜作者想要哪种）', () {
      expect(parseGraph('graph TD\n  A[文字) --> B').isDiagram, isFalse);
    });

    test('空内容 / 只有首行：退化', () {
      expect(parseGraph('').isDiagram, isFalse);
      expect(parseGraph('graph TD').isDiagram, isFalse,
          reason: '一个节点都没有，没什么可画');
    });
  });

  group('超限退化（宁可不画，不画错）', () {
    test('节点数超过 60：退化', () {
      final StringBuffer source = StringBuffer('graph TD\n');
      for (int i = 0; i <= kGraphMaxNodes; i++) {
        source.writeln('  N$i');
      }
      final GraphParseResult result = parseGraph(source.toString());
      expect(result.isDiagram, isFalse);
      expect(result.reason, contains('节点太多'));
    });

    test('层数超过 8：退化', () {
      final StringBuffer source = StringBuffer('graph TD\n');
      for (int i = 0; i < kGraphMaxLayers + 1; i++) {
        source.writeln('  N$i --> N${i + 1}');
      }
      final GraphParseResult result = parseGraph(source.toString());
      expect(result.isDiagram, isFalse);
      expect(result.reason, contains('层级太深'));
    });

    test('成环：退化（环没法画成从上到下）', () {
      final GraphParseResult result = parseGraph('graph TD\n'
          '  A --> B\n  B --> C\n  C --> A');
      expect(result.isDiagram, isFalse);
      expect(result.reason, contains('环'));
    });

    test('自环也算环', () {
      expect(parseGraph('graph TD\n  A --> A').isDiagram, isFalse);
    });
  });

  group('记忆化（不许每帧重解析）', () {
    test('同一段源码只解析一次，返回同一个对象', () {
      clearGraphMemo();
      const String source = 'graph TD\n  A --> B';
      final GraphParseResult first = parseGraphCached(source);
      final GraphParseResult second = parseGraphCached(source);
      expect(identical(first, second), isTrue);
      expect(graphMemoSize, 1);
    });

    test('缓存有条数上限', () {
      clearGraphMemo();
      for (int i = 0; i < kGraphMemoLimit + 5; i++) {
        parseGraphCached('graph TD\n  A$i --> B$i');
      }
      expect(graphMemoSize, kGraphMemoLimit);
    });

    test('退化结果也进缓存（省得每帧重复失败）', () {
      clearGraphMemo();
      const String bad = 'sequenceDiagram\n A->>B: x';
      expect(identical(parseGraphCached(bad), parseGraphCached(bad)), isTrue);
    });
  });

  group('布局几何（用户 2026-12-13 报的两个视觉问题）', () {
    /// 用真实主题量布局：节点宽高与居中都要与实际渲染一致。
    Future<GraphLayout> layoutOf(
      WidgetTester tester,
      String source, {
      double width = 520,
    }) async {
      late GraphLayout layout;
      final GraphDiagram diagram = parseGraph(source).diagram!;
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.light(const Color(0xFF00FF8C)),
          home: Scaffold(
            body: Builder(
              builder: (BuildContext ctx) {
                final MdStyles styles =
                    MdStyles.of(ctx, fontSize: 14, height: 1.55);
                layout = GraphLayout.compute(
                  diagram,
                  maxWidth: width,
                  style: GraphPaintStyle.of(styles),
                );
                return const SizedBox();
              },
            ),
          ),
        ),
      );
      return layout;
    }

    testWidgets('中英混排的节点文字要被量准（不许截成 `Markdown ...`）',
        (WidgetTester tester) async {
      const String label = 'Markdown 原文';
      final GraphLayout layout =
          await layoutOf(tester, 'graph TD\n  A[$label] --> B[结束]');

      final GraphNodeBox box = layout.boxes.values
          .firstWhere((GraphNodeBox b) => b.node.label == label);

      // 节点内容宽度必须真的放得下这段文字（留出左右内边距）。
      // 曾经按 `label.length * 6.6` 估宽，汉字被低估近一半 ⇒ 文字被
      // `maxWidth` 折成 `Markdown ...`。
      final TextPainter painter = TextPainter(
        text: TextSpan(text: label, style: layout.style.textStyle),
        textDirection: TextDirection.ltr,
        maxLines: 1,
      )..layout();
      final double intrinsic = painter.width;
      painter.dispose();

      expect(
        box.rect.width,
        greaterThanOrEqualTo(intrinsic),
        reason: '节点框(${box.rect.width}) 必须容得下单行文字($intrinsic)，'
            '否则绘制时会被折行/截断成 `Markdown ...`',
      );
    });

    testWidgets('横向图（LR）在画布内水平居中，不贴左边', (WidgetTester tester) async {
      final GraphLayout layout = await layoutOf(
        tester,
        'graph LR\n  A[原文] --> B{围栏语言}\n  B -->|html| C[webview]',
        width: 520,
      );

      double minLeft = double.infinity;
      double maxRight = double.negativeInfinity;
      for (final GraphNodeBox box in layout.boxes.values) {
        minLeft = box.rect.left < minLeft ? box.rect.left : minLeft;
        maxRight = box.rect.right > maxRight ? box.rect.right : maxRight;
      }
      final double leftGap = minLeft;
      final double rightGap = layout.size.width - maxRight;
      expect(
        (leftGap - rightGap).abs(),
        lessThan(2),
        reason: '横向图要居中：左边空 $leftGap / 右边空 $rightGap '
            '（曾经 layerCursor 从 0 起，整张贴左，右侧空一大块）',
      );
    });

    testWidgets('纵向图（TD）也垂直居中', (WidgetTester tester) async {
      final GraphLayout layout = await layoutOf(
        tester,
        'graph TD\n  A[甲] --> B[乙]',
        width: 520,
      );
      double minTop = double.infinity;
      double maxBottom = double.negativeInfinity;
      for (final GraphNodeBox box in layout.boxes.values) {
        minTop = box.rect.top < minTop ? box.rect.top : minTop;
        maxBottom = box.rect.bottom > maxBottom ? box.rect.bottom : maxBottom;
      }
      final double topGap = minTop;
      final double bottomGap = layout.size.height - maxBottom;
      expect(
        (topGap - bottomGap).abs(),
        lessThan(2),
        reason: '纵向图要居中：上边空 $topGap / 下边空 $bottomGap',
      );
    });

    testWidgets('菱形节点留出斜边余量（不然它比矩形先被截断）',
        (WidgetTester tester) async {
      final GraphLayout layout =
          await layoutOf(tester, 'graph TD\n  A[短] --> B{白名单净化}');

      final GraphNodeBox diamond = layout.boxes.values
          .firstWhere((GraphNodeBox b) => b.node.shape == GraphNodeShape.diamond);
      final GraphNodeBox rect = layout.boxes.values
          .firstWhere((GraphNodeBox b) => b.node.shape == GraphNodeShape.rect);

      // 同一段长度的文字，菱形要比矩形更宽才装得下（斜边吃掉横向空间）。
      expect(
        GraphLayout.textWidthFor(diamond.rect.width, GraphNodeShape.diamond),
        lessThan(GraphLayout.textWidthFor(diamond.rect.width, GraphNodeShape.rect)),
        reason: '菱形可用文字宽度必须小于同宽矩形',
      );
      // 菱形净空必须 ≥ 文字实测宽（否则折行/截断）
      final TextPainter painter = TextPainter(
        text: TextSpan(text: '白名单净化', style: layout.style.textStyle),
        textDirection: TextDirection.ltr,
        maxLines: 1,
      )..layout();
      final double intrinsic = painter.width;
      painter.dispose();
      expect(
        GraphLayout.textWidthFor(diamond.rect.width, GraphNodeShape.diamond),
        greaterThanOrEqualTo(intrinsic - 0.5),
        reason: '菱形的文字净空(${GraphLayout.textWidthFor(diamond.rect.width, GraphNodeShape.diamond)})'
            ' 必须容得下「白名单净化」($intrinsic)',
      );
      expect(rect.rect.width, greaterThan(0));
    });

    testWidgets('画布永远不小于可用宽度（短图不缩成一小条）',
        (WidgetTester tester) async {
      final GraphLayout layout = await layoutOf(
        tester,
        'graph TD\n  A[甲]',
        width: 520,
      );
      expect(layout.size.width, greaterThanOrEqualTo(520));
    });
  });
}
