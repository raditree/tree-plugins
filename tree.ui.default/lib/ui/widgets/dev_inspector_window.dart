import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../app_radius.dart';

/// 右栏「开发控制台」：把 Widget 树当浏览器 DevTools 的「元素」面板翻。
///
/// 用户 2026-11-15：「我在 UI 除了录视频好像也没有其他记录方式」——界面出问题时
/// 只能录像，看不到"是哪一棵子树、多大、在哪个坐标、滚动到哪"。这个窗口补上这一格：
/// - 左侧是**整棵 Element 树**（按需展开，行上是 widget 类型 + key）；
/// - 点一行，下方给它的 renderObject 类型 / 尺寸 / 约束 / 全局坐标 / 滚动位置；
/// - 「高亮」在屏幕上画出抓取时它的实际矩形（4 秒后自动消失），确认"跳的是哪一块"。
///
/// 设计取舍：
/// - **快照式**（点「刷新」才重扫），不是实时跟随：树的节点数几千，逐帧重扫会拖帧；
///   而且 Element 在重建里会被卸载（`Element.widget` 一旦卸载就抛 null check），
///   快照能保证"你看到的就是那一帧"，也便于对着复现步骤一步步刷。
/// - 快照里**只存已经量好的数据**（类型 / 尺寸 / 坐标 / 约束），不缓存 Element：
///   窗口自己每次 setState 都可能让子树换 element，留着就必须处理"已卸载"，
///   而这些数字恰恰是抓取那一刻才有效的。
/// - **不碰业务状态**：只读 Element / RenderObject，不发请求、不改窗口坐标。
class DevInspectorWindow extends StatefulWidget {
  const DevInspectorWindow({super.key});

  @override
  State<DevInspectorWindow> createState() => _DevInspectorWindowState();
}

/// 快照里的一格：**抓取那一刻**量到的全部信息（不持有 Element）。
class _InspectorNode {
  _InspectorNode({
    required this.path,
    required this.depth,
    required this.label,
    required this.keyText,
    required this.renderLabel,
    required this.sizeText,
    required this.offsetText,
    required this.constraintsText,
    required this.scrollText,
    required this.rect,
  });

  final String path;
  final int depth;

  /// widget 类型名（`Padding` / `ListView` …）。
  final String label;

  /// key 的短写（`ValueKey('x')` → `['x']`），没有 key 是空串。
  final String keyText;
  final String renderLabel;
  final String? sizeText;
  final String? offsetText;
  final String? constraintsText;

  /// 这一格自己就是可滚动区时，抓取那一刻的滚动位置。
  final String? scrollText;

  /// 抓取那一刻的全局矩形（高亮用；节点已卸载也不影响）。
  final Rect? rect;

  final List<_InspectorNode> children = <_InspectorNode>[];

  int get count {
    int n = 1;
    for (final _InspectorNode child in children) {
      n += child.count;
    }
    return n;
  }
}

/// 树上的一行（扁平化之后；[node] 的 [depth] 决定缩进）。
class _InspectorRow {
  const _InspectorRow(
    this.node, {
    this.hasChildren = false,
    this.expanded = false,
  });

  final _InspectorNode node;
  final bool hasChildren;
  final bool expanded;
}

class _DevInspectorWindowState extends State<DevInspectorWindow> {
  _InspectorNode? _root;
  final Map<String, _InspectorNode> _byPath = <String, _InspectorNode>{};
  final Set<String> _expanded = <String>{};
  String? _selectedPath;
  final TextEditingController _query = TextEditingController();
  int _nodeCount = 0;

  OverlayEntry? _highlight;
  Timer? _highlightTimer;

  @override
  void initState() {
    super.initState();
    // 首帧之后再扫：initState 期间子树还没建完，扫出来只有根那一层。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _refresh();
    });
  }

  @override
  void dispose() {
    _highlightTimer?.cancel();
    _removeHighlight();
    _query.dispose();
    super.dispose();
  }

  // ── 扫描 ───────────────────────────────────────────────────────

  void _refresh() {
    final Element? root = WidgetsBinding.instance.rootElement;
    if (root == null) return;
    final Map<String, _InspectorNode> byPath = <String, _InspectorNode>{};
    final Set<String> keepExpanded = <String>{};
    int count = 0;

    _InspectorNode visit(Element element, String path, int depth) {
      count++;
      if (_expanded.contains(path)) keepExpanded.add(path);
      final _InspectorNode node = _snapshotOf(element, path, depth);
      byPath[path] = node;
      int i = 0;
      element.visitChildren((Element child) {
        node.children.add(visit(child, '$path/$i', depth + 1));
        i++;
      });
      return node;
    }

    final _InspectorNode snapshot = visit(root, '0', 0);
    setState(() {
      _root = snapshot;
      _byPath
        ..clear()
        ..addAll(byPath);
      _expanded
        ..clear()
        ..addAll(keepExpanded);
      // 默认把根和它下面一层展开：不然打开是一片折叠的 `RootWidget → View`
      if (_expanded.isEmpty) {
        _expanded.add('0');
        for (final _InspectorNode child in snapshot.children) {
          _expanded.add(child.path);
        }
      }
      _nodeCount = count;
      if (_selectedPath != null && !_byPath.containsKey(_selectedPath)) {
        _selectedPath = null;
      }
    });
  }

  /// 把一个 Element **当场**量成纯数据（之后它被卸载也不影响这份快照）。
  _InspectorNode _snapshotOf(Element element, String path, int depth) {
    final Widget widget = element.widget;
    final RenderObject? ro = element.renderObject;
    Rect? rect;
    String? sizeText;
    String? offsetText;
    String? constraintsText;
    if (ro is RenderBox && ro.attached && ro.hasSize) {
      rect = ro.localToGlobal(Offset.zero) & ro.size;
      sizeText = '${ro.size.width.toStringAsFixed(1)} × '
          '${ro.size.height.toStringAsFixed(1)}';
      offsetText = '(${rect.left.toStringAsFixed(1)}, '
          '${rect.top.toStringAsFixed(1)})';
      constraintsText = '${ro.constraints}';
    }
    String? scrollText;
    if (widget is Scrollable) {
      final State state = (element as StatefulElement).state;
      if (state is ScrollableState) {
        final ScrollPosition p = state.position;
        final bool ready = p.hasContentDimensions;
        scrollText = 'pixels ${p.pixels.toStringAsFixed(1)}'
            ' / max ${ready ? p.maxScrollExtent.toStringAsFixed(1) : '—'}'
            ' / viewport ${ready ? p.viewportDimension.toStringAsFixed(1) : '—'}';
      }
    }
    return _InspectorNode(
      path: path,
      depth: depth,
      label: widget.runtimeType.toString(),
      keyText: _keyTextOf(widget.key),
      renderLabel: '${ro?.runtimeType ?? '—'}',
      sizeText: sizeText,
      offsetText: offsetText,
      constraintsText: constraintsText,
      scrollText: scrollText,
      rect: rect,
    );
  }

  String _keyTextOf(Key? key) {
    if (key == null) return '';
    if (key is ValueKey<Object?>) return '[${key.value}]';
    return key.toString();
  }

  // ── 扁平化（展开态 + 过滤） ─────────────────────────────────────

  List<_InspectorRow> _rows() {
    final List<_InspectorRow> rows = <_InspectorRow>[];
    final String q = _query.text.trim().toLowerCase();
    final bool filtering = q.isNotEmpty;

    // 过滤时只留命中的行（平铺，缩进仍按真实深度）；不命中就继续往下找。
    void walk(_InspectorNode node) {
      final bool hit = !filtering ||
          node.label.toLowerCase().contains(q) ||
          node.keyText.toLowerCase().contains(q);
      final bool open = filtering || _expanded.contains(node.path);
      if (hit) {
        rows.add(
          _InspectorRow(
            node,
            hasChildren: node.children.isNotEmpty,
            expanded: open && node.children.isNotEmpty,
          ),
        );
      }
      if (!open) return;
      for (final _InspectorNode child in node.children) {
        walk(child);
      }
    }

    final _InspectorNode? root = _root;
    if (root != null) walk(root);
    return rows;
  }

  void _toggle(_InspectorNode node) {
    if (node.children.isEmpty) return;
    setState(() {
      if (!_expanded.remove(node.path)) _expanded.add(node.path);
    });
  }

  // ── 高亮（在屏幕上画出抓取时这一格的矩形） ──────────────────────

  void _highlightNode(_InspectorNode node) {
    _removeHighlight();
    final Rect? rect = node.rect;
    final OverlayState? overlay = Overlay.maybeOf(context, rootOverlay: true);
    if (rect == null || overlay == null) return;
    _highlight = OverlayEntry(
      builder: (BuildContext context) => Positioned(
        left: rect.left,
        top: rect.top,
        width: rect.width,
        height: rect.height,
        child: IgnorePointer(
          child: DecoratedBox(
            decoration: BoxDecoration(
              color: const Color(0x2233A9FF),
              border: Border.all(color: const Color(0xFF33A9FF), width: 1.5),
            ),
          ),
        ),
      ),
    );
    overlay.insert(_highlight!);
    _highlightTimer = Timer(const Duration(seconds: 4), _removeHighlight);
  }

  void _removeHighlight() {
    _highlight?.remove();
    _highlight = null;
    _highlightTimer?.cancel();
    _highlightTimer = null;
  }

  // ── 详情 ───────────────────────────────────────────────────────

  String _describe(_InspectorNode node) {
    final StringBuffer b = StringBuffer()
      ..writeln('${node.label}${node.keyText.isEmpty ? '' : ' ${node.keyText}'}')
      ..writeln('路径 ${node.path}（深度 ${node.depth}，子树 ${node.count} 个节点）')
      ..writeln('renderObject ${node.renderLabel}');
    if (node.sizeText != null) {
      b
        ..writeln('size ${node.sizeText}')
        ..writeln('全局坐标 ${node.offsetText}')
        ..writeln('约束 ${node.constraintsText}');
    }
    if (node.scrollText != null) b.writeln('滚动 ${node.scrollText}');
    return b.toString().trimRight();
  }

  // ── UI ────────────────────────────────────────────────────────

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    final List<_InspectorRow> rows = _rows();
    // 缩进按「当前显示的最浅一行」算，并封顶：
    // 过滤时命中的可能是深达上百层的一格（实测 Scaffold 在 135 层），
    // 按真实深度缩进会把它推出视口右边，看得见名字却点不到。
    int minDepth = 0;
    if (rows.isNotEmpty) {
      minDepth = rows.first.node.depth;
      for (final _InspectorRow row in rows) {
        if (row.node.depth < minDepth) minDepth = row.node.depth;
      }
    }
    final _InspectorNode? selected =
        _selectedPath == null ? null : _byPath[_selectedPath];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        _buildHeader(cs),
        Expanded(
          flex: 3,
          child: DecoratedBox(
            decoration: BoxDecoration(
              color: cs.surfaceContainerHighest.withValues(alpha: 0.25),
              borderRadius: BorderRadius.circular(AppRadius.sm),
            ),
            child: _root == null
                ? Center(
                    child: Text(
                      '点「刷新」抓一帧 Widget 树',
                      style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                    ),
                  )
                // 行里用 InkWell 做点选/悬停：它必须有个 Material 祖先（否则点上去
                // 会抛 "No Material widget found"），这里补一层透明 Material。
                : Material(
                    type: MaterialType.transparency,
                    child: ListView.builder(
                      padding: const EdgeInsets.symmetric(vertical: 4),
                      itemCount: rows.length,
                      itemBuilder: (BuildContext context, int i) =>
                          _buildRow(cs, rows[i], minDepth),
                    ),
                  ),
          ),
        ),
        const SizedBox(height: 8),
        Expanded(flex: 2, child: _buildDetails(cs, selected)),
      ],
    );
  }

  Widget _buildHeader(ColorScheme cs) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Row(
            children: <Widget>[
              Icon(Icons.account_tree_outlined, size: 16, color: cs.primary),
              const SizedBox(width: 6),
              const Text(
                '开发控制台',
                style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
              ),
              const SizedBox(width: 8),
              Text(
                _root == null ? '' : '$_nodeCount 个节点',
                style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant),
              ),
              const Spacer(),
              IconButton(
                visualDensity: VisualDensity.compact,
                padding: EdgeInsets.zero,
                icon: const Icon(Icons.refresh, size: 16),
                tooltip: '重新抓取当前帧的 Widget 树',
                onPressed: _refresh,
              ),
            ],
          ),
          const SizedBox(height: 6),
          SizedBox(
            height: 30,
            child: TextField(
              controller: _query,
              onChanged: (_) => setState(() {}),
              style: const TextStyle(fontSize: 12),
              decoration: InputDecoration(
                isDense: true,
                prefixIcon: const Icon(Icons.search, size: 15),
                suffixIcon: _query.text.isEmpty
                    ? null
                    : IconButton(
                        padding: EdgeInsets.zero,
                        icon: const Icon(Icons.close, size: 14),
                        onPressed: () => setState(_query.clear),
                      ),
                hintText: '按 widget 类型 / key 过滤',
                hintStyle: const TextStyle(fontSize: 12),
                contentPadding:
                    const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(AppRadius.sm),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildRow(ColorScheme cs, _InspectorRow row, int minDepth) {
    final _InspectorNode node = row.node;
    final bool selected = node.path == _selectedPath;
    // 相对缩进 + 封顶 14 级：再深也只是这一格自己在往下嵌，
    // 留 1/3 宽度给名字比继续右移更有用。
    final int steps = math.min(node.depth - minDepth, 14);
    return InkWell(
      onTap: () {
        setState(() => _selectedPath = node.path);
      },
      child: Container(
        color: selected ? cs.primary.withValues(alpha: 0.12) : null,
        padding: EdgeInsets.only(
          left: 4 + steps * 12.0,
          right: 6,
          top: 2,
          bottom: 2,
        ),
        child: Row(
          children: <Widget>[
            SizedBox(
              width: 16,
              child: row.hasChildren
                  ? InkWell(
                      onTap: () => _toggle(node),
                      child: Icon(
                        row.expanded
                            ? Icons.keyboard_arrow_down
                            : Icons.keyboard_arrow_right,
                        size: 15,
                        color: cs.onSurfaceVariant,
                      ),
                    )
                  : const SizedBox.shrink(),
            ),
            Flexible(
              child: Text(
                node.label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 11.5,
                  color: selected ? cs.primary : cs.onSurface,
                  fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
                ),
              ),
            ),
            if (node.keyText.isNotEmpty)
              Flexible(
                child: Text(
                  ' ${node.keyText}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant),
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildDetails(ColorScheme cs, _InspectorNode? node) {
    if (node == null) {
      return Center(
        child: Text(
          '点树上一行看尺寸 / 约束 / 坐标 / 滚动位置',
          style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
        ),
      );
    }
    final List<Widget> lines = <Widget>[
      _kv(cs, 'widget',
          '${node.label}${node.keyText.isEmpty ? '' : ' ${node.keyText}'}'),
      _kv(cs, '路径', '${node.path}（深度 ${node.depth}，子树 ${node.count} 个）'),
      _kv(cs, 'renderObject', node.renderLabel),
      if (node.sizeText != null) ...<Widget>[
        _kv(cs, 'size', node.sizeText!),
        _kv(cs, '全局坐标', node.offsetText!),
        _kv(cs, '约束', node.constraintsText!),
      ],
      if (node.scrollText != null) _kv(cs, '滚动', node.scrollText!),
    ];
    return DecoratedBox(
      decoration: BoxDecoration(
        color: cs.surfaceContainerHighest.withValues(alpha: 0.25),
        borderRadius: BorderRadius.circular(AppRadius.sm),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.fromLTRB(8, 6, 4, 0),
            child: Row(
              children: <Widget>[
                Text(
                  '这一格（抓取时）',
                  style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant),
                ),
                const Spacer(),
                IconButton(
                  visualDensity: VisualDensity.compact,
                  padding: EdgeInsets.zero,
                  icon: const Icon(Icons.highlight_alt, size: 15),
                  tooltip: '在屏幕上高亮它的实际矩形（4 秒）',
                  onPressed: node.rect == null
                      ? null
                      : () => _highlightNode(node),
                ),
                IconButton(
                  visualDensity: VisualDensity.compact,
                  padding: EdgeInsets.zero,
                  icon: const Icon(Icons.copy_all_outlined, size: 15),
                  tooltip: '复制这段信息',
                  onPressed: () {
                    final String text = _describe(node);
                    Clipboard.setData(ClipboardData(text: text));
                    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
                      const SnackBar(content: Text('已复制到剪贴板')),
                    );
                  },
                ),
              ],
            ),
          ),
          Expanded(
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(8, 0, 8, 8),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: lines,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _kv(ColorScheme cs, String key, String value) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 4),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          SizedBox(
            width: 78,
            child: Text(
              key,
              style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant),
            ),
          ),
          Expanded(
            child: SelectableText(
              value,
              style: const TextStyle(fontSize: 11.5),
            ),
          ),
        ],
      ),
    );
  }
}
