/// 流程图（mermaid 的 `graph TD/LR` 子集）**解析**——纯 Dart，零新依赖。
///
/// 为什么自研而不引 mermaid：Dart 没有 mermaid 实现，引 JS 引擎等于引一个新运行时。
/// 这里只认最常用的一小撮语法，**任何一行不认识就整块退化成代码块**（原文可见）——
/// 半张画错的图比不画更误导人。
///
/// 认的写法：
/// ```
/// graph TD                  # 方向：TD / TB（上下）、LR / RL（左右）
///   A[矩形] --> B(圆角)
///   B -->|标签| C{菱形}
///   A --> D                 # 只写 id 时，id 自己当文字
///   E                        # 裸节点声明
/// ```
/// 不认：`subgraph` / `classDef` / `click` / `style` / 一行两个箭头 / 无向线 `---`。
///
/// 限制（宁可退化，不画错）：节点 > [kGraphMaxNodes]、层数 > [kGraphMaxLayers]、
/// 成环，三者任一成立就整块退化。
library;

import 'dart:math' as math;

/// 节点数上限。
const int kGraphMaxNodes = 60;

/// 层数上限。
const int kGraphMaxLayers = 8;

/// 方向。
enum GraphDirection {
  /// `TD` / `TB`：自上而下。
  topDown,

  /// `LR` / `RL`：自左向右。
  leftRight,
}

/// 节点形状。
enum GraphNodeShape {
  /// `A[文字]`
  rect,

  /// `A(文字)`
  rounded,

  /// `A{文字}`
  diamond,
}

/// 一个节点（布局前的声明，层号由 [parseGraph] 计算后填）。
final class GraphNode {
  const GraphNode({
    required this.id,
    required this.label,
    required this.shape,
    this.layer = 0,
    this.indexInLayer = 0,
  });

  final String id;

  /// 显示文字（`A[文字]` 的「文字」；只写 id 时为 id）。
  final String label;
  final GraphNodeShape shape;

  /// 第几层（0 = 最上游），由 [parseGraph] 填。
  final int layer;

  /// 本层内第几个（按原文出现顺序）。
  final int indexInLayer;

  GraphNode placedAt(int newLayer, int index) => GraphNode(
        id: id,
        label: label,
        shape: shape,
        layer: newLayer,
        indexInLayer: index,
      );
}

/// 一条边。
final class GraphEdge {
  const GraphEdge({required this.from, required this.to, this.label});

  final String from;
  final String to;

  /// `-->|标签|` 的标签；null = 无标签。
  final String? label;
}

/// 解析好的图。
final class GraphDiagram {
  const GraphDiagram({
    required this.direction,
    required this.nodes,
    required this.edges,
    required this.layerCount,
  });

  final GraphDirection direction;
  final List<GraphNode> nodes;
  final List<GraphEdge> edges;

  /// 层数（最长路径 + 1）。
  final int layerCount;

  GraphNode? nodeOf(String id) {
    for (final GraphNode node in nodes) {
      if (node.id == id) return node;
    }
    return null;
  }

  /// 第 [layer] 层的节点（按原文顺序）。
  List<GraphNode> nodesInLayer(int layer) => <GraphNode>[
        for (final GraphNode node in nodes)
          if (node.layer == layer) node,
      ]..sort((GraphNode a, GraphNode b) => a.indexInLayer - b.indexInLayer);
}

/// 解析结果：成功给图，失败给一句**给用户看的**原因。
final class GraphParseResult {
  const GraphParseResult.diagram(GraphDiagram this.diagram) : reason = null;

  const GraphParseResult.fallback(String this.reason) : diagram = null;

  final GraphDiagram? diagram;

  /// 退化原因（用户可见的一句话）。
  final String? reason;

  bool get isDiagram => diagram != null;
}

// ───────────────────────── 词法 ─────────────────────────

/// 节点 id：字母数字下划线（含中文）、点、连字符。
const String _idChars = r'A-Za-z0-9_\u4e00-\u9fa5\.\-';

/// 节点 token：id + 可选的形状包裹。
const String _nodePattern =
    '[$_idChars]+(?:\\[[^\\]]*\\]|\\([^\\)]*\\)|\\{[^\\}]*\\})?';

final RegExp _nodeRe = RegExp('^($_nodePattern)\$');

/// 边：`A --> B` / `A -->|标签| B`（箭头 `--+>`，行尾可分号）。
final RegExp _edgeRe = RegExp(
  '^\\s*($_nodePattern)\\s*-{2,}>\\s*(?:\\|([^|]*)\\|\\s*)?($_nodePattern)\\s*;?\\s*\$',
);

/// 首行：`graph TD` / `flowchart LR`（方向可省，默认 TD）。
final RegExp _headerRe = RegExp(
  r'^\s*(?:graph|flowchart)\s*(TD|TB|LR|RL)?\s*;?\s*$',
  caseSensitive: false,
);

/// 从 [token] 里读出 (id, 文字, 形状)。形状符号必须配对，否则整行不认。
({String id, String label, GraphNodeShape shape})? _readNode(String token) {
  final String t = token.trim();
  if (t.isEmpty) return null;
  final int open = t.indexOf(RegExp(r'[\[\(\{]'));
  if (open < 0) {
    // 纯 id
    return _nodeRe.hasMatch(t) ? (id: t, label: t, shape: GraphNodeShape.rect) : null;
  }
  final String id = t.substring(0, open).trim();
  if (id.isEmpty) return null;
  final String rest = t.substring(open);
  final String opener = rest[0];
  final String closer = rest[rest.length - 1];
  final GraphNodeShape shape;
  final String expectedClose;
  switch (opener) {
    case '[':
      shape = GraphNodeShape.rect;
      expectedClose = ']';
    case '(':
      shape = GraphNodeShape.rounded;
      expectedClose = ')';
    case '{':
      shape = GraphNodeShape.diamond;
      expectedClose = '}';
    default:
      return null;
  }
  // 开闭必须配对：`A[文字)` 这种写歪的不认（整块退化，不猜）
  if (closer != expectedClose) return null;
  final String label = rest.substring(1, rest.length - 1).trim();
  return (
    id: id,
    label: label.isEmpty ? id : label,
    shape: shape,
  );
}

// ───────────────────────── 解析 ─────────────────────────

/// 解析一段 mermaid 源码。
GraphParseResult parseGraph(String source) {
  final List<String> lines = <String>[
    for (final String raw in source.replaceAll('\r\n', '\n').split('\n'))
      if (raw.trim().isNotEmpty) raw,
  ];
  if (lines.isEmpty) return const GraphParseResult.fallback('流程图是空的');

  final Match? header = _headerRe.firstMatch(lines.first);
  if (header == null) {
    return const GraphParseResult.fallback('只认 graph / flowchart 开头的流程图');
  }
  final String dir = (header.group(1) ?? 'TD').toUpperCase();
  final GraphDirection direction = (dir == 'LR' || dir == 'RL')
      ? GraphDirection.leftRight
      : GraphDirection.topDown;

  // 保持原文出现顺序：布局时同层内按它排，作者意图比字典序重要。
  final List<String> order = <String>[];
  final Map<String, GraphNode> nodes = <String, GraphNode>{};
  final List<GraphEdge> edges = <GraphEdge>[];

  void declare(String id, String label, GraphNodeShape shape) {
    final GraphNode? existing = nodes[id];
    // 裸写法（`A --> B` 里的 `B`，没有形状、文字就是 id）**不覆盖**已经写全的声明：
    // `A[甲] --> B(圆角)` 之后再出现 `B --> C` 时，B 必须还是圆角 —— 否则同一个节点
    // 的样子取决于它在文里最后出现在哪一行，读起来就像 bug。
    final bool bare = label == id && shape == GraphNodeShape.rect;
    if (existing != null && bare) return;
    if (existing == null) order.add(id);
    nodes[id] = GraphNode(id: id, label: label, shape: shape);
  }

  for (int i = 1; i < lines.length; i++) {
    final String line = lines[i];

    final Match? edge = _edgeRe.firstMatch(line);
    if (edge != null) {
      final ({String id, String label, GraphNodeShape shape})? from =
          _readNode(edge.group(1)!);
      final ({String id, String label, GraphNodeShape shape})? to =
          _readNode(edge.group(3)!);
      if (from == null || to == null) {
        return GraphParseResult.fallback('第 ${i + 1} 行的连线写不完整');
      }
      declare(from.id, from.label, from.shape);
      declare(to.id, to.label, to.shape);
      final String label = (edge.group(2) ?? '').trim();
      edges.add(GraphEdge(
        from: from.id,
        to: to.id,
        label: label.isEmpty ? null : label,
      ));
      continue;
    }

    // 一行里有箭头但没匹配上 ⇒ 不认（不要默默跳过，那就画漏了一条线）
    if (line.contains('>')) {
      return GraphParseResult.fallback(
        '第 ${i + 1} 行不是认识的连线写法（一行只能写一个箭头 `A --> B`）',
      );
    }

    final ({String id, String label, GraphNodeShape shape})? single =
        _readNode(line);
    if (single == null) {
      return GraphParseResult.fallback('第 ${i + 1} 行不是认识的流程图语法');
    }
    declare(single.id, single.label, single.shape);
  }

  if (nodes.isEmpty) return const GraphParseResult.fallback('流程图里没有节点');
  if (nodes.length > kGraphMaxNodes) {
    return GraphParseResult.fallback(
      '节点太多（${nodes.length} 个 > $kGraphMaxNodes），改为显示源码',
    );
  }

  // 分层：按"到最下游的最长路径"算深度，再翻转成"上游在第 0 层"。
  // 用最长路径而不是最短：最短会让长链的节点挤在同一层，画出来线是斜的。
  final Map<String, List<String>> out = <String, List<String>>{
    for (final String id in order) id: <String>[],
  };
  for (final GraphEdge edge in edges) {
    out[edge.from]!.add(edge.to);
  }

  final Map<String, int> depth = <String, int>{};
  final Set<String> onStack = <String>{};

  /// 返回 null = 遇到环。
  int? computeDepth(String id) {
    final int? cached = depth[id];
    if (cached != null) return cached;
    if (!onStack.add(id)) return null; // 环
    int deepest = 0;
    for (final String next in out[id]!) {
      final int? d = computeDepth(next);
      if (d == null) return null;
      deepest = math.max(deepest, d + 1);
    }
    onStack.remove(id);
    depth[id] = deepest;
    return deepest;
  }

  for (final String id in order) {
    if (computeDepth(id) == null) {
      return const GraphParseResult.fallback(
        '流程图里有环（或节点互相指向），改为显示源码',
      );
    }
  }

  final int maxDepth = depth.values.reduce(math.max);
  final int layerCount = maxDepth + 1;
  if (layerCount > kGraphMaxLayers) {
    return GraphParseResult.fallback(
      '层级太深（$layerCount 层 > $kGraphMaxLayers），改为显示源码',
    );
  }

  // 翻转：maxDepth 那些（最下游）在最底层 ⇒ 上游落在第 0 层。
  final Map<int, int> counters = <int, int>{};
  final List<GraphNode> laid = <GraphNode>[];
  for (final String id in order) {
    final int layer = maxDepth - depth[id]!;
    final int index = counters[layer] ?? 0;
    counters[layer] = index + 1;
    laid.add(nodes[id]!.placedAt(layer, index));
  }

  return GraphParseResult.diagram(
    GraphDiagram(
      direction: direction,
      nodes: laid,
      edges: edges,
      layerCount: layerCount,
    ),
  );
}

// ───────────────────────── 记忆化 ─────────────────────────

/// 解析缓存条数上限。
///
/// 为什么需要缓存：`build` 每次滚动 / 流式帧都会重跑，一段 20 行的 mermaid 解析
/// 本身不贵，但"每帧每块都解析一遍"在长文档里会积成可见的抖动（与
/// `parseMarkdownMemo` 同一条理由）。以源码为键，同源码恒等。
const int kGraphMemoLimit = 32;

final Map<String, GraphParseResult> _graphMemo = <String, GraphParseResult>{};

/// 记忆化入口（渲染层只调它）。
GraphParseResult parseGraphCached(String source) {
  final GraphParseResult? hit = _graphMemo[source];
  if (hit != null) return hit;
  final GraphParseResult result = parseGraph(source);
  _graphMemo[source] = result;
  while (_graphMemo.length > kGraphMemoLimit) {
    _graphMemo.remove(_graphMemo.keys.first);
  }
  return result;
}

/// 清空缓存（测试用：跨用例隔离）。
void clearGraphMemo() => _graphMemo.clear();

/// 当前缓存条数（测试用）。
int get graphMemoSize => _graphMemo.length;

