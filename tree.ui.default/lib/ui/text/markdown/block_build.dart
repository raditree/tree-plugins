/// **块 → widget** 的唯一入口（`buildMdBlocks` / `buildMdBlock`）。
///
/// 为什么单独一层（P6a）：块渲染现在有两个消费者——
/// 1. `render.dart` 的宿主（消息 / 思考详情）；
/// 2. `lazy.dart` 的窗口化布局（要逐块建，不能整段铺）。
///
/// 两处各写一份"查注册表 + 围栏分派 + 兜底"，就是本仓反复吃过的那类补丁
/// （第二份判断 ⇒ 下一次漂移）。这里只写一份，两边都调它。
///
/// 也顺便解掉了 import 环：`render.dart` 要用 `lazy.dart`（布局策略），
/// `lazy.dart` 要用块构建；若块构建留在 `render.dart` 里就成了
/// `render → lazy → render`。
library;

import 'package:flutter/widgets.dart';

import 'ast.dart';
import 'block_code.dart';
import 'inline_render.dart';
import 'registry.dart';
import 'styles.dart';

/// 把块序列铺成 widget 序列（块间按样式补间距）。
List<Widget> buildMdBlocks(
  List<MdBlock> blocks,
  MdStyles styles, {
  int depth = 0,
  MdInlineDeps? deps,
}) {
  final List<Widget> out = <Widget>[];
  for (int i = 0; i < blocks.length; i++) {
    if (i > 0) out.add(SizedBox(height: styles.blockSpacing));
    out.add(buildMdBlock(blocks[i], styles, depth: depth, deps: deps));
  }
  return out;
}

/// 画**一个**块（窗口化布局逐块调用；与 [buildMdBlocks] 的单块行为完全一致）。
Widget buildMdBlock(
  MdBlock block,
  MdStyles styles, {
  int depth = 0,
  MdInlineDeps? deps,
}) {
  // ① 围栏块按语言标识分派（```html / ```mermaid）——**必须在注册表之前**。
  //
  // 因为 `MdCodeBlockRenderer` 自己也登记在注册表里（它负责普通代码块），
  // 先查表就会让围栏永远分不到特殊化器（实测：mermaid 被当普通代码块画出来，
  // `markdown_registry_test` 立刻红）。围栏是"同一个 AST 类型、按 info 换画法"，
  // 优先级天然高于按类型查表。
  if (block is MdCodeBlock) {
    final MdFenceSpecializer? fence =
        MdRendererRegistry.instance.fenceFor(block.info);
    if (fence != null) {
      final Widget? special =
          fence.build(mdRenderContextFor(styles, depth, deps), block);
      // 返回 null = 这个特殊化器不管这块（语法不认识）⇒ 落到普通代码块
      if (special != null) return special;
    }
  }

  // ② 注册表（内建块 + 未来新增块都走这里）
  final MdBlockRenderer? registered =
      MdRendererRegistry.instance.rendererFor(block);
  if (registered != null) {
    return registered.build(mdRenderContextFor(styles, depth, deps), block);
  }

  // ③ 兜底：纯文本（可见，绝不空白）
  return Text(mdBlockPlain(block), style: styles.body);
}

/// 渲染期上下文（注册表用的那一套）。
MdRenderContext mdRenderContextFor(
  MdStyles styles,
  int depth,
  MdInlineDeps? deps,
) {
  return MdRenderContext(
    styles: styles,
    depth: depth,
    deps: deps,
    buildBlocks: buildMdBlocks,
    // 降级落点：特殊化器画不出来 ⇒ 交回普通代码块（原文可见）
    onFallbackToCode: (MdCodeBlock codeBlock) =>
        MdCodeBlockView(block: codeBlock, styles: styles),
  );
}
