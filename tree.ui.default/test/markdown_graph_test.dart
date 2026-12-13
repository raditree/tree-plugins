import 'package:flutter_test/flutter_test.dart';

import 'package:tree_ui_default/ui/text/markdown/graph_parse.dart';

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
}
