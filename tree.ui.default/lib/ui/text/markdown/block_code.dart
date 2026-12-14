/// **代码块**块渲染器（P6a / W-9：从 `render.dart` 的 switch 搬出）。
///
/// 围栏代码块：浅底 + 等宽 + 语言标签，无描边（R-D2：复制是卡片时代的装饰，
/// 正文本身就是可选中复制的——但用户 2026-11-28 要求把复制键加回来，
/// 所以标签行右侧有「复制」与「全屏」两个动作）。
///
/// ## 为什么 `MdCodeBlockView` 是**公开**的
/// 围栏特殊化器（HTML / 流程图）画不出来时要退化成它，所以注册表那一层与本文件
/// 之外的降级路径都得能引用——这是"降级成代码块"这条契约的**落点控件**。
/// 把它做成私有类，降级就只能靠字符串或复制一份布局，两条路都会漂。
library;

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../services/code_highlight.dart';
import '../../services/editor_settings.dart';
import 'ast.dart';
import 'block_view_bar.dart';
import 'renderer_api.dart';
import 'styles.dart';

/// 围栏代码块的 renderer（注册表用）。
class MdCodeBlockRenderer extends MdBlockRenderer {
  const MdCodeBlockRenderer();

  @override
  Type get blockType => MdCodeBlock;

  @override
  Widget build(MdRenderContext context, MdBlock block) {
    return MdCodeBlockView(
      block: block as MdCodeBlock,
      styles: context.styles,
    );
  }

  @override
  double? measure(MdMeasureContext context, MdBlock block) {
    final MdCodeBlock code = block as MdCodeBlock;
    final int lines = code.code.isEmpty ? 1 : '\n'.allMatches(code.code).length + 1;
    // 代码块不折行（横向滚动），高度 = 标签行 + 行数 × 等宽行高 + 内边距。
    // 标签行高按 [MdStyles.codeLabelRowHeight] 取：它是渲染与标尺的**同源常量**
    // （含右侧复制 / 全屏键）。以前按字号 × 行高估算 ⇒ 加键之后就漂了。
    final double label =
        context.styles.codeLabelTop + context.styles.codeLabelRowHeight;
    return label + context.styles.codePadding.vertical + lines * context.styles.monoLineHeight;
  }
}

/// 围栏代码块：浅底 + 等宽 + 语言标签，标签订阅区带「复制」「全屏」。
class MdCodeBlockView extends StatefulWidget {
  const MdCodeBlockView({super.key, required this.block, required this.styles});

  final MdCodeBlock block;
  final MdStyles styles;

  @override
  State<MdCodeBlockView> createState() => MdCodeBlockViewState();
}

class MdCodeBlockViewState extends State<MdCodeBlockView> {
  /// 代码块自己的横向滚动（不吃中栏纵向手势；不挂原生滚动条）。
  final ScrollController _hScroll = ScrollController();

  /// 刚复制过：按钮就地翻成「已复制」，1.2s 后自己复位（用户 2026-11-28 要求加回）。
  bool _copied = false;
  Timer? _copiedTimer;

  Future<void> _copy() async {
    await Clipboard.setData(ClipboardData(text: widget.block.code));
    if (!mounted) return;
    setState(() => _copied = true);
    _copiedTimer?.cancel();
    _copiedTimer = Timer(const Duration(milliseconds: 1200), () {
      if (mounted) setState(() => _copied = false);
    });
  }

  @override
  void dispose() {
    _copiedTimer?.cancel();
    _hScroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final MdCodeBlock block = widget.block;
    final MdStyles styles = widget.styles;
    final CodeLanguage? language = codeLanguageForInfo(block.info);
    final String label = language?.label ??
        (block.info?.trim().isNotEmpty == true ? block.info!.trim() : '代码');
    final bool highlight = EditorSettings.instance.highlight &&
        block.code.length <= kHighlightMaxChars;
    final TextSpan span = highlight
        ? buildCodeTextSpan(
            text: block.code,
            language: language ?? kPlainLanguage,
            theme: CodeTheme.of(context),
            baseStyle: styles.mono,
          )
        : TextSpan(text: block.code, style: styles.mono);

    return Container(
      decoration: BoxDecoration(
        color: styles.codeBackground,
        borderRadius: MdStyles.codeRadius,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Padding(
            padding: EdgeInsets.fromLTRB(12, styles.codeLabelTop, 6, 0),
            child: SizedBox(
              height: styles.codeLabelRowHeight,
              child: Row(
                children: <Widget>[
                  Expanded(
                    child: Text(
                      label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: styles.codeLabel,
                    ),
                  ),
                  // 「复制」键（用户 2026-11-28 要求加回）：点完就地翻「已复制」，
                  // 不弹 AppToast；代码块本身仍可框选，两条路并存。
                  InkWell(
                    borderRadius: BorderRadius.circular(4),
                    onTap: _copy,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 6,
                        vertical: 2,
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: <Widget>[
                          Icon(
                            _copied ? Icons.check : Icons.copy,
                            size: 12,
                            color: styles.codeLabel.color,
                          ),
                          const SizedBox(width: 4),
                          Text(
                            _copied ? '已复制' : '复制',
                            style: styles.codeLabel,
                          ),
                        ],
                      ),
                    ),
                  ),
                  // 「全屏」（用户 2026-12-13）：长代码在窄栏里读不动，铺满看。
                  // 代码块**没有**「预览 / 源码」切换——代码本来就只有一种呈现方式，
                  // 给个切换按钮只会让人以为点错了。
                  BlockFullscreenButton(
                    title: label,
                    styles: styles,
                    // 代码块没有两种模式：忽略 mode，永远给同一份高亮正文。
                    builder: (BuildContext ctx, BlockViewMode _) =>
                        _fullscreenBody(ctx, span),
                  ),
                ],
              ),
            ),
          ),
          Scrollbar(
            controller: _hScroll,
            child: SingleChildScrollView(
              controller: _hScroll,
              scrollDirection: Axis.horizontal,
              padding: styles.codePadding,
              child: Text.rich(span),
            ),
          ),
        ],
      ),
    );
  }

  /// 全屏里的正文：同一份高亮 span，只是不再限宽（横着滚）。
  Widget _fullscreenBody(BuildContext context, TextSpan span) {
    return Scrollbar(
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: SingleChildScrollView(
          child: Text.rich(span, style: widget.styles.mono),
        ),
      ),
    );
  }
}
