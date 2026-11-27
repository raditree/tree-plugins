/// 自研 Markdown 渲染样式（RENDER M1）。
///
/// 口径沿用旧 `flutter_markdown_plus` 那一套排版（标题层级 / 段落间距 / 引用 /
/// 列表 / 代码块），但**只维护一份**并且按主题缓存：消息流每帧重建，`styleSheet`
/// 那种"每次 new 一份"的做法会把重排版钉在每一帧上（计划 §4.3 红线 1 的同一条理由）。
///
/// 缓存键 = `(ThemeData 实例, 字号/行距/字重/颜色/紧凑)`：`ThemeData` 换一份就等于
/// 换肤，整份样式重算一次；同一主题下滚动 / 流式帧全部命中。
library;

import 'package:flutter/material.dart';

import '../../app_radius.dart';

/// 等宽字体回退栈：Consolas 覆盖英文/数字，汉字依次回退到系统中文（与右栏详情同口径）。
const List<String> _monoFallback = <String>[
  'Cascadia Mono',
  'Microsoft YaHei',
  'PingFang SC',
  'Noto Sans CJK SC',
  'monospace',
];

/// 一份主题下解析好的 Markdown 样式。
final class MdStyles {
  MdStyles._({
    required this.body,
    required this.strong,
    required this.em,
    required this.del,
    required this.code,
    required this.link,
    required this.quote,
    required this.bullet,
    required this.headings,
    required this.mono,
    required this.codeLabel,
    required this.codeBackground,
    required this.quoteLine,
    required this.dividerColor,
    required this.blockSpacing,
    required this.headingSpacing,
    required this.listIndent,
    required this.compact,
    required this.key,
    required this.quotePadding,
    required this.dividerSpacing,
    required this.codePadding,
    required this.codeLabelTop,
  });

  /// 正文
  final TextStyle body;

  /// 粗体 / 斜体 / 删除线
  final TextStyle strong;
  final TextStyle em;
  final TextStyle del;

  /// 行内代码
  final TextStyle code;

  /// 链接文字（M1 弱色、不可点；M4 接上点击）
  final TextStyle link;

  /// 引用正文（弱化色）
  final TextStyle quote;

  /// 列表标记（`•` / `1.`）
  final TextStyle bullet;

  /// 六级标题
  final List<TextStyle> headings;

  /// 代码块正文（等宽）
  final TextStyle mono;

  /// 代码块语言标签
  final TextStyle codeLabel;

  final Color codeBackground;
  final Color quoteLine;
  final Color dividerColor;

  /// 块与块之间的间距
  final double blockSpacing;

  /// 标题上间距
  final double headingSpacing;

  /// 列表每层缩进
  final double listIndent;

  final bool compact;

  /// 这份样式的**稳定键**（字号/行距/字重/颜色/紧凑），行高标尺的缓存键要用它。
  final String key;

  /// 引用块的内边距（左竖线 + 内容留白）——渲染与[标尺](metrics.dart)共用。
  final EdgeInsets quotePadding;

  /// 分隔线上下各留的空（渲染与标尺共用）。
  final double dividerSpacing;

  /// 代码块正文的内边距（左右 / 上下）——渲染与标尺共用。
  final EdgeInsets codePadding;

  /// 代码块语言标签上方的留白。
  final double codeLabelTop;

  /// 等宽字的一行高度（字号 × 行距）：代码块按"行数 × 行高"算，不折行。
  double get monoLineHeight => (mono.fontSize ?? 12) * (mono.height ?? 1.5);

  /// 引用内部：正文整体换成弱化色的同一套样式（懒算，一份样式只会建一次）。
  late final MdStyles onQuote = _tone(quote.color ?? const Color(0xFF000000));

  /// 取（并缓存）这份主题下的样式。
  static MdStyles of(
    BuildContext context, {
    required double fontSize,
    required double height,
    FontWeight? weight,
    Color? color,
    bool compact = false,
  }) {
    final ThemeData theme = Theme.of(context);
    final String key = <String>[
      fontSize.toString(),
      height.toString(),
      weight?.value.toString() ?? 'inherit',
      color?.toARGB32().toString() ?? 'default',
      compact ? 'compact' : 'normal',
    ].join('|');
    final Map<String, MdStyles> byKey =
        _cache[theme] ??= <String, MdStyles>{};
    return byKey.putIfAbsent(
      key,
      () => _build(
        theme,
        key: key,
        fontSize: fontSize,
        height: height,
        weight: weight,
        color: color,
        compact: compact,
      ),
    );
  }

  /// 把整套样式换成另一个正文色（引用块用）。
  MdStyles _tone(Color color) {
    TextStyle recolor(TextStyle style) => style.copyWith(
      color: color,
      decorationColor: color,
    );
    return MdStyles._(
      body: recolor(body),
      strong: recolor(strong),
      em: recolor(em),
      del: recolor(del),
      code: recolor(code),
      link: recolor(link),
      quote: recolor(quote),
      bullet: recolor(bullet),
      headings: <TextStyle>[for (final TextStyle h in headings) recolor(h)],
      mono: recolor(mono),
      codeLabel: recolor(codeLabel),
      codeBackground: codeBackground,
      quoteLine: quoteLine,
      dividerColor: dividerColor,
      blockSpacing: blockSpacing,
      headingSpacing: headingSpacing,
      listIndent: listIndent,
      compact: compact,
      key: key,
      quotePadding: quotePadding,
      dividerSpacing: dividerSpacing,
      codePadding: codePadding,
      codeLabelTop: codeLabelTop,
    );
  }

  static MdStyles _build(
    ThemeData theme, {
    required String key,
    required double fontSize,
    required double height,
    required FontWeight? weight,
    required Color? color,
    required bool compact,
  }) {
    final ColorScheme cs = theme.colorScheme;
    final Color bodyColor = color ?? cs.onSurface;
    final TextStyle base = theme.textTheme.bodyMedium ?? const TextStyle();
    final double codeFontSize = (fontSize - 1.5).clamp(10, 20);

    TextStyle text(
      double size, {
      FontWeight? fontWeight,
      Color? textColor,
      double? lineHeight,
      FontStyle? fontStyle,
      TextDecoration? decoration,
    }) {
      return base.copyWith(
        fontSize: size,
        height: lineHeight ?? height,
        color: textColor ?? bodyColor,
        fontWeight: fontWeight,
        fontStyle: fontStyle,
        decoration: decoration,
        decorationColor: textColor ?? bodyColor,
      );
    }

    final TextStyle monoBase = TextStyle(
      fontFamily: 'Consolas',
      fontFamilyFallback: _monoFallback,
      fontSize: fontSize - 1,
      height: 1.5,
      color: bodyColor,
    );

    return MdStyles._(
      body: text(fontSize, fontWeight: weight),
      strong: text(fontSize, fontWeight: FontWeight.w700),
      em: text(fontSize, fontStyle: FontStyle.italic),
      del: text(fontSize, decoration: TextDecoration.lineThrough),
      code: TextStyle(
        fontFamily: 'Consolas',
        fontFamilyFallback: _monoFallback,
        fontSize: codeFontSize,
        height: 1.45,
        color: bodyColor,
        backgroundColor: cs.surfaceContainerHighest.withValues(alpha: 0.55),
      ),
      link: text(fontSize, textColor: cs.primary),
      quote: text(fontSize, textColor: cs.onSurfaceVariant),
      bullet: text(fontSize, textColor: cs.onSurfaceVariant),
      headings: <TextStyle>[
        text(fontSize + 6, fontWeight: FontWeight.w700),
        text(fontSize + 3, fontWeight: FontWeight.w700),
        text(fontSize + 1.5, fontWeight: FontWeight.w600),
        text(fontSize + 1, fontWeight: FontWeight.w600),
        text(fontSize, fontWeight: FontWeight.w600),
        text(fontSize - 0.5,
            fontWeight: FontWeight.w600, textColor: cs.onSurfaceVariant),
      ],
      mono: monoBase,
      codeLabel: TextStyle(
        fontSize: 11,
        height: 1.2,
        color: cs.onSurfaceVariant,
        fontWeight: FontWeight.w500,
      ),
      codeBackground: cs.surfaceContainerHighest.withValues(alpha: 0.45),
      quoteLine: cs.primary.withValues(alpha: 0.7),
      dividerColor: cs.outlineVariant,
      blockSpacing: compact ? 6 : 10,
      headingSpacing: compact ? 8 : 14,
      listIndent: 20,
      compact: compact,
      key: key,
      // 下面四个是**渲染与行高标尺共用**的间距常量：改这里两边一起变，
      // 标尺不会跟实测漂（`metrics.dart` 直接读它们算高度）。
      quotePadding: const EdgeInsets.fromLTRB(12, 6, 6, 6),
      dividerSpacing: 8,
      codePadding: const EdgeInsets.fromLTRB(12, 5, 12, 8),
      codeLabelTop: 6,
    );
  }

  /// 代码块圆角（与容器档统一）
  static BorderRadius get codeRadius => BorderRadius.circular(AppRadius.sm);
}

/// 每份 `ThemeData` 一套样式表（与 [MdStyles.of] 配合）。
final Expando<Map<String, MdStyles>> _cache =
    Expando<Map<String, MdStyles>>('markdown-styles-v1');
