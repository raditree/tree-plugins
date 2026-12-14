/// 块渲染注册表的**接口层**：渲染器基类 + 两个上下文对象。
///
/// 为什么和 [MdRendererRegistry]（在 `registry.dart`）分开：注册表要 `import`
/// 每一个内建渲染器来登记它们，而每个渲染器又必须 `import` 基类。合成一个文件就
/// 是**环**（`registry → block_* → registry`）。切成"接口层 + 注册表"之后依赖是
/// 单向的：
///
/// ```
/// renderer_api.dart           ← 谁都能 import（无依赖）
///   ↑            ↑
/// block_*.dart  registry.dart ← 登记所有 block_*，并 re-export 本文件
///   ↑            ↑
///   └── render.dart / metrics.dart / 测试
/// ```
///
/// 口径（P6a 保持原样，只是搬了家）：
/// - **[MdBlockRenderer] 的 `build` 与 `measure` 必须成对实现**：画与量分开写就会漂，
///   而中栏是"布局前算高度"的模型（见 `metrics.dart` 文件头），漂几像素表现为滚动抖动；
/// - **[MdFenceSpecializer] 返回 null = 不管这块**：交回普通代码块渲染（原文可见）。
library;

import 'package:flutter/widgets.dart';

import 'ast.dart';
import 'inline_render.dart';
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

  /// 递归画一段块序列（引用 / 列表项 / 折叠块内部要用）。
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
