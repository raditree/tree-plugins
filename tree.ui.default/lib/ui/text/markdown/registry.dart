/// **块渲染注册表**（插座⑤ / W-9）：加一种新的 Markdown 块渲染能力 = 加一个文件 +
/// 注册一行。
///
/// 改造前 `render.dart` 的 `_buildBlock` 是一个 8 分支 `switch`，`metrics.dart` 里
/// 另有一个同样分支的 `_measureBlock`——每加一种块，这两个大文件都得同时改，而且两边
/// 的分支必须**长得一样**。一旦漂了，标尺就与实测对不上（界面上表现成"滚动条抖动"）。
///
/// ## 本期的落点（务实口径，不是最终形态）
/// 注册表**先查**、查不到再落到 `render.dart` 里的内建 `switch`：
/// - 好处：新能力（HTML / 流程图）只加文件 + 注册，完全不动那两个大文件的分支结构；
///   同时既有 8 种块的渲染路径**一行未改**，回归风险为零；
/// - 代价：内建 switch 还在。把它整体搬成 8 个独立 renderer 文件是 P6a 的活
///   （≈520 行搬移），与"加能力"是两件风险面完全不同的事，不该混在一次改动里。
///
/// ## 两个扩展点
/// 1. **[MdBlockRenderer]**：按 AST 类型注册（新块类型走这里）。
/// 2. **[MdFenceSpecializer]**：按**围栏语言标识**注册（```` ```html ```` /
///    ```` ```mermaid ````）。HTML 与流程图在 AST 里仍是 [MdCodeBlock]，靠围栏
///    info 分派——**解析层一行都不用改**，也不必为一个"画法不同"的块新增 AST 类型。
///
/// ## 降级契约（每一层都写清"画不出来时什么样"）
/// - [MdBlockRenderer.build] 永不返回 null：查不到就落到内建 switch，**绝不画空白**；
/// - [MdBlockRenderer.measure] 返回 null = 量不准（例如等异步探测的媒体），
///   调用方按 0 处理、以布局实测为准；
/// - [MdFenceSpecializer.build] 返回 null = **不管这块**，退化成普通代码块（原文可见）；
/// - 异步才失败的情况（WebView2 起不来）走 [MdRenderContext.onFallbackToCode]：
///   把已画出来的那块就地换成代码块，而不是留一个空白框。
library;

import 'package:flutter/widgets.dart';

import 'ast.dart';
import 'graph_parse.dart';
import 'graph_view.dart';
import 'html_block_view.dart';
import 'render.dart';
import 'styles.dart';

/// 一种块的渲染器：**画**与**量**必须成对实现。
abstract class MdBlockRenderer {
  const MdBlockRenderer();

  /// 负责的 AST 类型（注册表的键，按 `runtimeType` 匹配）。
  Type get blockType;

  /// 画成一个 widget（永不返回 null）。
  Widget build(MdRenderContext context, MdBlock block);

  /// 预排高度；null = 量不准。
  ///
  /// **必须与 [build] 用同一份间距常量**（都从 [MdStyles] 取），否则标尺会跟实测漂。
  double? measure(MdMeasureContext context, MdBlock block);
}

/// 按围栏语言标识分派的渲染器（```` ```html ```` / ```` ```mermaid ````）。
///
/// 返回 null 即"不管这块"——调用方退回成普通代码块（今天的形态）。这条降级路径
/// 保证语法写歪时（例如 ```` ```mermaid ```` 后面跟的是时序图）用户看到的是源码，
/// 而不是空白或半张画错的图。
abstract class MdFenceSpecializer {
  const MdFenceSpecializer();

  /// 负责哪些围栏语言标识（小写）。
  Set<String> get infoTokens;

  /// 画。返回 null = 交回代码块渲染。
  Widget? build(MdRenderContext context, MdCodeBlock block);

  /// 预排高度。返回 null = 交回代码块的高度算法（**默认答案**：只有真画成图或
  /// 页面时，高度才与代码块不同）。
  double? measure(MdMeasureContext context, MdCodeBlock block) => null;
}

/// 渲染期上下文：把"递归画子块"与"行内依赖"一起递下去。
///
/// 为什么包一层：`build` 的签名已经够长，每加一种能力就多一个参数的话，
/// 注册表里每个实现都得跟着改一遍。
class MdRenderContext {
  const MdRenderContext({
    required this.styles,
    required this.depth,
    required this.deps,
    required this.buildBlocks,
    this.onFallbackToCode,
  });

  final MdStyles styles;

  /// 当前嵌套深度（列表 / 引用内部会 +1）。
  final int depth;

  /// 行内点击 / hover 的跨帧状态（可为 null）。
  final MdInlineDeps? deps;

  /// 递归画一段块序列（引用 / 列表项内部要用）。
  final List<Widget> Function(
    List<MdBlock> blocks,
    MdStyles styles, {
    int depth,
    MdInlineDeps? deps,
  }) buildBlocks;

  /// "画不出来"时的退路：返回一个**普通代码块的 widget**（原文可见）。
  ///
  /// 为什么返回 widget 而不是回调：`HtmlBlockView` 在异步失败后需要把**自己**
  /// 换成代码块（`setState` 里直接换子树），返回 widget 比"回调再触发外层重建"
  /// 简单得多，也不会出现"外层还没重建、内层已空白"的一帧。
  final Widget Function(MdCodeBlock block)? onFallbackToCode;

  MdRenderContext copyWith({
    MdStyles? styles,
    int? depth,
    MdInlineDeps? deps,
  }) {
    return MdRenderContext(
      styles: styles ?? this.styles,
      depth: depth ?? this.depth,
      deps: deps ?? this.deps,
      buildBlocks: buildBlocks,
      onFallbackToCode: onFallbackToCode,
    );
  }
}

/// 度量期上下文。
class MdMeasureContext {
  const MdMeasureContext({
    required this.styles,
    required this.width,
    required this.depth,
    required this.measureBlocks,
    this.codeBlockHeight,
  });

  final MdStyles styles;

  /// 可用宽度（预排折行用）。
  final double width;
  final int depth;

  /// 递归量一段块序列。
  final double Function(
    List<MdBlock> blocks,
    MdStyles styles,
    double width, {
    int depth,
  }) measureBlocks;

  /// "当成普通代码块"的高度（特殊化器退化时复用，避免重写一遍算法）。
  final double Function(MdCodeBlock block)? codeBlockHeight;

  MdMeasureContext copyWith({
    MdStyles? styles,
    double? width,
    int? depth,
  }) {
    return MdMeasureContext(
      styles: styles ?? this.styles,
      width: width ?? this.width,
      depth: depth ?? this.depth,
      measureBlocks: measureBlocks,
      codeBlockHeight: codeBlockHeight,
    );
  }
}

/// 注册表本体（启动时注册一次，运行期只读）。
class MdRendererRegistry {
  MdRendererRegistry._();

  static final MdRendererRegistry instance = MdRendererRegistry._();

  final Map<Type, MdBlockRenderer> _byType = <Type, MdBlockRenderer>{};
  final Map<String, MdFenceSpecializer> _byToken = <String, MdFenceSpecializer>{};
  bool _builtinsRegistered = false;

  /// 注册块渲染器（同类型覆盖：后注册的赢，便于测试临时替换）。
  void register(MdBlockRenderer renderer) {
    _byType[renderer.blockType] = renderer;
  }

  /// 注册围栏特殊化器（按 [MdFenceSpecializer.infoTokens] 逐个登记）。
  void registerFence(MdFenceSpecializer specializer) {
    for (final String token in specializer.infoTokens) {
      _byToken[token.toLowerCase()] = specializer;
    }
  }

  /// 按 AST 类型取渲染器；null = 没注册（调用方落到内建 switch）。
  ///
  /// **自己保证已初始化**（[ensureBuiltins] 幂等，命中只是一次 bool 判断）：
  /// 让"取用"这条路不依赖调用方记得先初始化。曾经就是因为只提供
  /// `ensureBuiltins()` 而没有任何生产代码调用它，注册表在真机上永远是空的——
  /// 测试里各文件在 `setUp` 手动初始化，把这个缺陷盖住了。
  MdBlockRenderer? rendererFor(MdBlock block) {
    ensureBuiltins();
    return _byType[block.runtimeType];
  }

  /// 按围栏语言标识取特殊化器；null = 按普通代码块渲染。同样自带初始化。
  MdFenceSpecializer? fenceFor(String? info) {
    ensureBuiltins();
    final String token = (info ?? '').trim().toLowerCase();
    if (token.isEmpty) return null;
    // 围栏 info 可能带参数（```` ```mermaid {theme=dark} ````），只取第一个词
    final String head = token.split(RegExp(r'[\s{,}]')).first;
    return _byToken[head];
  }

  int get registeredCount => _byType.length;

  Set<Type> get registeredTypes => Set<Type>.unmodifiable(_byType.keys);

  Set<String> get registeredFenceTokens =>
      Set<String>.unmodifiable(_byToken.keys);

  bool get builtinsRegistered => _builtinsRegistered;

  /// 注册全部内建能力（幂等）。
  void ensureBuiltins() {
    if (_builtinsRegistered) return;
    _builtinsRegistered = true;
    registerBuiltinMdRenderers(this);
  }

  /// 清空注册表（测试用：验证"漏注册会红"）。
  @visibleForTesting
  void resetForTest() {
    _byType.clear();
    _byToken.clear();
    _builtinsRegistered = false;
  }
}

/// 内建注册入口：**所有**围栏特殊化器都在这里登记一行。
///
/// 新增一种围栏能力的完整步骤 = 写一个实现类 + 在这加一行。
void registerBuiltinMdRenderers(MdRendererRegistry registry) {
  registry
    ..registerFence(const HtmlFenceSpecializer())
    ..registerFence(const MermaidFenceSpecializer());
}

/// ```` ```html ```` / ```` ```htm ````：交给 webview（白名单外整块退化）。
class HtmlFenceSpecializer extends MdFenceSpecializer {
  const HtmlFenceSpecializer();

  @override
  Set<String> get infoTokens => const <String>{'html', 'htm'};

  @override
  Widget? build(MdRenderContext context, MdCodeBlock block) {
    return HtmlBlockView(
      source: block.code,
      styles: context.styles,
      // 图片解析暂不接线（P5 的 `MdEmbed` 解析器在并发改动里）：传 null 时
      // `sanitizeHtml` 会剥掉所有 `<img src>`、只留 alt 文字——安全默认值。
      imageResolver: null,
    );
  }

  @override
  double? measure(MdMeasureContext context, MdCodeBlock block) {
    // 代码块高度是"退化后的真实高度"：与 `onFallbackToCode` 画出来的东西一致。
    // 但**正常情况下**会画成图 / 页面（高度由内容异步决定），标尺给不出准确值。
    // 两者矛盾时选 null：宁可让调用方按 0 处理（布局后以实测为准），也不给一个
    // 必然错的数字——错的数字会让补白系统在"图比预估高"时一次性抖一大截。
    return null;
  }
}

/// ```` ```mermaid ```` / ```` ```mmd ````：只认 `graph TD/LR` 子集，其余退化。
class MermaidFenceSpecializer extends MdFenceSpecializer {
  const MermaidFenceSpecializer();

  @override
  Set<String> get infoTokens => const <String>{'mermaid', 'mmd'};

  @override
  Widget? build(MdRenderContext context, MdCodeBlock block) {
    final GraphParseResult parsed = parseGraphCached(block.code);
    final GraphDiagram? diagram = parsed.diagram;
    if (diagram == null) {
      // 不认识就交回代码块（原文可见）；`parsed.reason` 是给用户看的一句话，
      // 当前留在解析结果里（退化后的代码块本身就说明了"没被当图处理"）。
      return context.onFallbackToCode?.call(block);
    }
    return GraphView(
      // key 用源码：源码一变就是"另一个块"，State 必须重建（否则切换态会被沿用，
      // 与"切换状态不跨渲染保留"的口径冲突）。同源码重滚动则不重建，省一次布局。
      key: ValueKey<String>('md-graph-${block.code}'),
      diagram: diagram,
      styles: context.styles,
      // 源码态要显示 mermaid 原文（用户 2026-12-13 要「源码」切换）
      source: block.code,
    );
  }

  @override
  double? measure(MdMeasureContext context, MdCodeBlock block) {
    // 图的高度由 `GraphLayout.compute` 在渲染期按真实宽度算出；标尺侧重算必然与它漂
    // （同 `MdEmbed` 那类"要算才知道"的块），返回 null 让调用方按 0 兜底。
    return null;
  }
}
