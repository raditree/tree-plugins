/// **块渲染注册表**（插座⑤ / W-9）：加一种新的 Markdown 块渲染能力 = 加一个文件 +
/// 注册一行。
///
/// 改造前 `render.dart` 的 `_buildBlock` 是一个 8 分支 `switch`，`metrics.dart` 里
/// 另有一个同样分支的 `_measureBlock`——每加一种块，这两个大文件都得同时改，而且两边
/// 的分支必须**长得一样**。一旦漂了，标尺就与实测对不上（界面上表现成"滚动条抖动"）。
///
/// ## 本期的落点（P6a：内建块已全部搬成独立 renderer）
/// 注册表**只查表**：7 种内建块（段落 / 标题 / 代码 / 引用 / 列表 / 表格 / 分隔线）、
/// 折叠块与"未配对"提示、两种围栏特殊化（HTML / 流程图）都在
/// [registerBuiltinMdRenderers] 里各登记一行。`render.dart` 里那个 switch 已删掉。
///
/// 兜底（**永不空白**）：查不到渲染器时 `render.dart` 用 [mdBlockPlain] 把块画成
/// 一段文字。这条路径只会在"AST 多了一种块却忘了注册"时走到，但它必须存在——
/// 分册 E 的降级契约要求任何时候都有可见内容。
///
/// ## 两个扩展点
/// 1. **[MdBlockRenderer]**：按 AST 类型注册（新块类型走这里）。
/// 2. **[MdFenceSpecializer]**：按**围栏语言标识**注册（```` ```html ```` /
///    ```` ```mermaid ````）。HTML 与流程图在 AST 里仍是 [MdCodeBlock]，靠围栏
///    info 分派——**解析层一行都不用改**，也不必为一个"画法不同"的块新增 AST 类型。
///
/// ## 降级契约（每一层都写清"画不出来时什么样"）
/// - [MdBlockRenderer.build] 永不返回 null：查不到就落到纯文本兜底，**绝不画空白**；
/// - [MdBlockRenderer.measure] 返回 null = 量不准（例如等异步探测的媒体），
///   调用方按 0 处理、以布局实测为准；
/// - [MdFenceSpecializer.build] 返回 null = **不管这块**，退化成普通代码块（原文可见）；
/// - 异步才失败的情况（WebView2 起不来）走 [MdRenderContext.onFallbackToCode]：
///   把已画出来的那块就地换成代码块，而不是留一个空白框。
///
/// 接口层（基类与两个上下文）在 [renderer_api.dart]：注册表要 import 每个内建渲染器
/// 来登记它们，而渲染器必须 import 基类——放同一个文件就是环。本文件 **re-export**
/// 它，所以消费者（`render.dart` / `metrics.dart` / 测试）只 import 这一个文件即可。
library;

import 'package:flutter/widgets.dart';

import 'ast.dart';
import 'block_code.dart';
import 'block_fold.dart';
import 'block_table.dart';
import 'block_text.dart';
import 'graph_parse.dart';
import 'graph_view.dart';
import 'html_block_view.dart';
import 'renderer_api.dart';

export 'renderer_api.dart';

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

  /// 按 AST 类型取渲染器；null = 没注册（调用方落到纯文本兜底）。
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

/// 内建注册入口：**所有**内建块渲染器与围栏特殊化器都在这里登记一行。
///
/// 新增一种块能力的完整步骤 = 写一个实现类 + 在这加一行。
/// 新块类型（AST 里新增一种 `final class MdXxx extends MdBlock`）同理：
/// 不登记也能跑（兜底画纯文本），但那样就丢了排版——登记是契约的另一半。
void registerBuiltinMdRenderers(MdRendererRegistry registry) {
  registry
    // 块（AST 类型 → renderer）：7 种内建块，P6a 从 `render.dart` 的 8 分支 switch 搬出
    ..register(const MdParagraphRenderer())
    ..register(const MdHeadingRenderer())
    ..register(const MdCodeBlockRenderer())
    ..register(const MdQuoteRenderer())
    ..register(const MdListRenderer())
    ..register(const MdTableRenderer())
    ..register(const MdDividerRenderer())
    // P6a 新增：折叠块与"未配对"提示
    ..register(const MdFoldRenderer())
    ..register(const MdFoldNoteRenderer())
    // 围栏（语言标识 → 特殊化器）：HTML 走 webview，流程图纯 Dart 自绘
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
