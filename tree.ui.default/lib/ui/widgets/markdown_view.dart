import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';
import 'package:markdown/markdown.dart' as md;

import '../app_radius.dart';
import '../services/code_highlight.dart';
import '../services/editor_settings.dart';
import '../services/file_open_request.dart';
import 'app_toast.dart';
import 'context_menu.dart';

/// 统一 Markdown 渲染（中栏消息 / 思考详情 / Markdown 文件预览共用）。
///
/// 为什么抽一份：以前三处各自 `MarkdownStyleSheet.fromTheme(...).copyWith(p: ...)`，
/// 标题、表格、引用、代码块全落在包里的默认值上——代码块没有语言条与复制键，
/// 行内代码与正文同色，表格没有表头底色，整体读起来像"纯文本加了几个加粗"。
/// 这里把口径收在一处：排版（标题层级 / 段落间距 / 表格 / 引用）与代码块
/// （语言标签 + 复制 + 按语言着色）只维护一份。
///
/// 另外两件事也在这里落到 markdown 语法层（**不改原文**，所以历史 / 测试里
/// 拿到的 `MarkdownBody.data` 仍是用户输入的原文）：
/// - 行内代码里的工作区路径（`` `docs/foo.md` ``）与正文里的裸路径
///   （`lib/ui/a.dart:12`）被识别成链接，点击 → [FileOpenRequest] → 右栏文件窗；
/// - 相对链接（`[work-log.md](work-log.md)`）同样按工作区路径打开。
class MarkdownView extends StatelessWidget {
  const MarkdownView({
    super.key,
    required this.data,
    this.selectable = true,
    this.bodyFontSize = 14,
    this.bodyHeight = 1.7,
    this.bodyWeight,
    this.textColor,
    this.compact = false,
    this.baseDir,
  });

  /// Markdown 原文。
  final String data;

  /// 是否允许框选复制（消息 / 思考详情同为 true）。
  final bool selectable;

  /// 正文字号（思考详情用 13，消息与文件预览用 14）。
  final double bodyFontSize;

  /// 正文行距（现代阅读口径：1.6~1.75）。
  final double bodyHeight;

  /// 正文字重（null = 跟随主题里的「界面字重」设置）。
  final FontWeight? bodyWeight;

  /// 正文颜色（null = 主题 onSurface）。
  final Color? textColor;

  /// 紧凑口径（思考详情）：块间距、标题上间距都收一档。
  final bool compact;

  /// 相对路径的基准目录（工作区相对路径）；Markdown 文件预览传所在目录，
  /// 中栏对话不传（null = 工作区根）。
  final String? baseDir;

  @override
  Widget build(BuildContext context) {
    // 链接 / 路径取「文件名高亮」色（EditorSettings）：设置一改就重算样式表
    return ListenableBuilder(
      listenable: EditorSettings.instance,
      builder: (BuildContext context, Widget? child) => _buildBody(context),
    );
  }

  Widget _buildBody(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    final Widget body = MarkdownBody(
      data: data,
      // **选择交给外层 [SelectionArea]，不交给 markdown 包**：包里的
      // `selectable: true` 是"每块一个 `SelectableText`"（段落一块、标题一块、
      // 代码块一块），一次拖拽跨块时只有起点那块被选中——表现就是"同一个 markdown
      // 渲染块被割裂开"、复制也只拿到半截（用户 2026-11-21 的截图）。
      // SelectionArea 是一棵选择树：段落 / 标题 / 代码块 / 表格都在同一个选区里。
      selectable: false,
      styleSheet: _styleSheetFor(
        context,
        fontSize: bodyFontSize,
        height: bodyHeight,
        weight: bodyWeight,
        textColor: textColor,
        compact: compact,
      ),
      // 两套路径语法放在包内建语法之前：先于 `code` 语法看到反引号，
      // 才能把「行内代码里的路径」整体换成"代码样式 + 可点击"。
      inlineSyntaxes: <md.InlineSyntax>[
        _CodePathSyntax(),
        _BarePathSyntax(),
      ],
      builders: <String, MarkdownElementBuilder>{
        'pre': _CodeBlockBuilder(),
      },
      onTapLink: (String text, String? href, String title) {
        _openLink(context, href, baseDir);
      },
      checkboxBuilder: (bool checked) => Icon(
        checked ? Icons.check_box : Icons.check_box_outline_blank,
        size: 14,
        color: checked ? cs.primary : cs.outline,
      ),
    );
    if (!selectable) return body;
    return SelectionArea(
      contextMenuBuilder: buildTreeSelectionToolbar,
      child: body,
    );
  }

  /// 打开链接：工作区文件 → 右栏；其它 http(s) 链接维持原样（本仓没有外部打开器）。
  void _openLink(BuildContext context, String? href, String? baseDir) {
    if (href == null || href.isEmpty) return;
    if (href.startsWith('#')) return;
    final bool explicitFile = href.startsWith(_kFileHref);
    String raw;
    if (explicitFile) {
      raw = Uri.decodeComponent(href.substring(_kFileHref.length));
    } else {
      final Uri? uri = Uri.tryParse(href);
      // 带 scheme 的是外部链接（http / https / mailto …）：不抢行为
      if (uri != null && uri.hasScheme) return;
      // 相对链接：去掉 `#片段`，路径部分解码后按工作区路径打开
      raw = (uri != null && uri.path.isNotEmpty) ? uri.path : href;
    }
    final bool ok = FileOpenRequest.instance.open(raw, baseDir: baseDir);
    if (ok || !context.mounted) return;
    AppToast.auto(
      context,
      '无法在当前工作区打开：$raw',
      duration: const Duration(seconds: 2),
    );
  }
}

/// 工作区文件链接的 href 前缀（由本文件的内联语法生成，只在本文件消费）。
const String _kFileHref = 'tree-file:';

// ─────────────────────────── 排版（主题缓存） ───────────────────────────

/// 每份 ThemeData 一套样式表缓存。
///
/// MarkdownWidget 只在 `styleSheet` **实例**变化时重解析（没有 == 重载），
/// 而消息流会随滚动 / 流式帧频繁重建——每帧 new 一份样式表等于每帧全文重排版。
final Expando<Map<String, MarkdownStyleSheet>> _styleSheetCache =
    Expando<Map<String, MarkdownStyleSheet>>('markdown-style-sheets');

MarkdownStyleSheet _styleSheetFor(
  BuildContext context, {
  required double fontSize,
  required double height,
  required FontWeight? weight,
  required Color? textColor,
  required bool compact,
}) {
  final ThemeData theme = Theme.of(context);
  final String key = <String>[
    fontSize.toString(),
    height.toString(),
    weight?.value.toString() ?? 'inherit',
    textColor?.toARGB32().toString() ?? 'default',
    compact ? 'compact' : 'normal',
    theme.brightness.name,
  ].join('|');
  final Map<String, MarkdownStyleSheet> sheetByKey =
      _styleSheetCache[theme] ??= <String, MarkdownStyleSheet>{};
  return sheetByKey.putIfAbsent(
    key,
    () => _buildStyleSheet(
      theme,
      fontSize: fontSize,
      height: height,
      weight: weight,
      textColor: textColor,
      compact: compact,
    ),
  );
}

MarkdownStyleSheet _buildStyleSheet(
  ThemeData theme, {
  required double fontSize,
  required double height,
  required FontWeight? weight,
  required Color? textColor,
  required bool compact,
}) {
  final ColorScheme cs = theme.colorScheme;
  final Color bodyColor = textColor ?? cs.onSurface;
  final TextStyle base = theme.textTheme.bodyMedium ?? const TextStyle();

  TextStyle text(
    double size, {
    FontWeight? weight,
    Color? color,
    double? lineHeight,
    FontStyle? fontStyle,
    TextDecoration? decoration,
  }) {
    return base.copyWith(
      fontSize: size,
      height: lineHeight ?? height,
      color: color ?? bodyColor,
      fontWeight: weight,
      fontStyle: fontStyle,
      decoration: decoration,
    );
  }

  final EdgeInsets headingPadding = EdgeInsets.only(
    top: compact ? 8 : 14,
    bottom: compact ? 3 : 6,
  );
  final double codeFontSize = (fontSize - 1.5).clamp(10, 20);

  return MarkdownStyleSheet.fromTheme(theme).copyWith(
    p: text(fontSize, weight: weight),
    a: text(fontSize, color: EditorSettings.instance.fileNameColor),
    strong: text(fontSize, weight: FontWeight.w700),
    em: text(fontSize, fontStyle: FontStyle.italic),
    del: text(fontSize, decoration: TextDecoration.lineThrough),
    code: TextStyle(
      fontFamily: 'monospace',
      fontSize: codeFontSize,
      height: 1.45,
      color: bodyColor,
      backgroundColor: cs.surfaceContainerHighest.withValues(alpha: 0.55),
    ),
    h1: text(fontSize + 6, weight: FontWeight.w700),
    h1Padding: headingPadding,
    h2: text(fontSize + 3, weight: FontWeight.w700),
    h2Padding: headingPadding,
    h3: text(fontSize + 1.5, weight: FontWeight.w600),
    h3Padding: headingPadding,
    h4: text(fontSize + 1, weight: FontWeight.w600),
    h4Padding: headingPadding,
    h5: text(fontSize, weight: FontWeight.w600),
    h5Padding: headingPadding,
    h6: text(fontSize - 0.5, weight: FontWeight.w600, color: cs.onSurfaceVariant),
    h6Padding: headingPadding,
    blockSpacing: compact ? 6 : 10,
    listIndent: 20,
    listBullet: text(fontSize, color: cs.onSurfaceVariant),
    listBulletPadding: const EdgeInsets.only(right: 6),
    blockquote: text(fontSize, color: cs.onSurfaceVariant),
    blockquotePadding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
    blockquoteDecoration: BoxDecoration(
      color: cs.surfaceContainerHighest.withValues(alpha: 0.35),
      border: Border(
        left: BorderSide(color: cs.primary.withValues(alpha: 0.7), width: 3),
      ),
    ),
    codeblockPadding: EdgeInsets.zero,
    codeblockDecoration: BoxDecoration(
      color: cs.surfaceContainerHighest.withValues(alpha: 0.45),
      borderRadius: BorderRadius.circular(AppRadius.sm),
      border: Border.all(color: cs.outlineVariant),
    ),
    tableHead: text(fontSize, weight: FontWeight.w600),
    tableBody: text(fontSize, lineHeight: 1.45),
    tableHeadAlign: TextAlign.left,
    tableBorder: TableBorder.all(
      color: cs.outlineVariant,
      width: 1,
      borderRadius: BorderRadius.circular(AppRadius.sm),
    ),
    tableColumnWidth: const IntrinsicColumnWidth(),
    tableCellsPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
    tableHeadCellsPadding:
        const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
    tableHeadCellsDecoration: BoxDecoration(
      color: cs.surfaceContainerHighest.withValues(alpha: 0.6),
    ),
    // 表格横向滑动条按需出现（常驻会在短表格下面挂一条满宽滑块，反而脏）
    tableScrollbarThumbVisibility: false,
    horizontalRuleDecoration: BoxDecoration(
      border: Border(top: BorderSide(color: cs.outlineVariant)),
    ),
    checkbox: TextStyle(color: cs.primary, fontSize: fontSize),
  );
}

// ─────────────────────────── 代码块（语言条 + 复制 + 着色） ───────────────────────────

class _CodeBlockBuilder extends MarkdownElementBuilder {
  @override
  bool isBlockElement() => true;

  @override
  Widget? visitElementAfterWithContext(
    BuildContext context,
    md.Element element,
    TextStyle? preferredStyle,
    TextStyle? parentStyle,
  ) {
    String? info;
    final List<md.Node>? children = element.children;
    if (children != null) {
      for (final md.Node child in children) {
        if (child is md.Element && child.tag == 'code') {
          final String? className = child.attributes['class'];
          if (className != null && className.startsWith('language-')) {
            info = className.substring('language-'.length);
          }
          break;
        }
      }
    }
    String code = element.textContent;
    if (code.endsWith('\n')) code = code.substring(0, code.length - 1);
    return _CodeBlockCard(code: code, info: info);
  }
}

class _CodeBlockCard extends StatefulWidget {
  const _CodeBlockCard({required this.code, this.info});

  final String code;
  final String? info;

  @override
  State<_CodeBlockCard> createState() => _CodeBlockCardState();
}

class _CodeBlockCardState extends State<_CodeBlockCard> {
  final ScrollController _hScroll = ScrollController();
  Timer? _copiedTimer;
  bool _copied = false;

  @override
  void dispose() {
    _copiedTimer?.cancel();
    _hScroll.dispose();
    super.dispose();
  }

  Future<void> _copy() async {
    await Clipboard.setData(ClipboardData(text: widget.code));
    if (!mounted) return;
    setState(() => _copied = true);
    _copiedTimer?.cancel();
    _copiedTimer = Timer(const Duration(milliseconds: 1200), () {
      if (mounted) setState(() => _copied = false);
    });
  }

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    final CodeLanguage? language = _languageForInfo(widget.info);
    final String label = language?.label ??
        (widget.info?.trim().isNotEmpty == true ? widget.info!.trim() : '代码');
    final TextStyle monoStyle = TextStyle(
      fontFamily: 'monospace',
      fontSize: 12.5,
      height: 1.5,
      color: cs.onSurface,
    );
    final bool highlight = EditorSettings.instance.highlight &&
        widget.code.length <= kHighlightMaxChars;
    final TextSpan span = highlight
        ? buildCodeTextSpan(
            text: widget.code,
            language: language ?? kPlainLanguage,
            theme: CodeTheme.of(context),
            baseStyle: monoStyle,
          )
        : TextSpan(style: monoStyle, text: widget.code);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        Container(
          height: 30,
          padding: const EdgeInsets.only(left: 10, right: 4),
          decoration: BoxDecoration(
            border: Border(
              bottom: BorderSide(color: cs.outlineVariant),
            ),
          ),
          child: Row(
            children: <Widget>[
              Icon(Icons.terminal_outlined, size: 13, color: cs.onSurfaceVariant),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant),
                ),
              ),
              InkWell(
                borderRadius: BorderRadius.circular(AppRadius.xs),
                onTap: _copy,
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      Icon(
                        _copied ? Icons.check : Icons.copy,
                        size: 12,
                        color: _copied ? cs.primary : cs.onSurfaceVariant,
                      ),
                      const SizedBox(width: 4),
                      Text(
                        _copied ? '已复制' : '复制',
                        style: TextStyle(
                          fontSize: 11,
                          color: _copied ? cs.primary : cs.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
        Scrollbar(
          controller: _hScroll,
          child: SingleChildScrollView(
            controller: _hScroll,
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            // 用 `Text.rich` 而不是自己 `SelectableText`：代码块要跟正文**同一个
            // 选区**（自己起 SelectableText 会在选择树里另立一块，选区跨到它就断）。
            child: Text.rich(span),
          ),
        ),
      ],
    );
  }
}

/// 围栏语言名 → 词法规则（code_highlight 按文件扩展名分派，这里补常用别名）。
CodeLanguage? _languageForInfo(String? info) {
  final String raw = info?.trim().toLowerCase() ?? '';
  if (raw.isEmpty) return null;
  final String key = raw.split(RegExp(r'[\s{,}]')).first;
  switch (key) {
    case 'dart':
      return kDartLanguage;
    case 'py':
    case 'python':
    case 'python3':
      return kPythonLanguage;
    case 'js':
    case 'javascript':
    case 'jsx':
    case 'ts':
    case 'typescript':
    case 'tsx':
      return kJsLanguage;
    case 'java':
    case 'kt':
    case 'kotlin':
    case 'cs':
    case 'csharp':
    case 'swift':
      return kJavaLikeLanguage;
    case 'go':
    case 'golang':
      return kGoLanguage;
    case 'rs':
    case 'rust':
      return kRustLanguage;
    case 'c':
    case 'h':
    case 'cpp':
    case 'c++':
    case 'cc':
    case 'hpp':
      return kCLanguage;
    case 'sh':
    case 'bash':
    case 'zsh':
    case 'shell':
      return kShellLanguage;
    case 'ps1':
    case 'powershell':
      return kPowerShellLanguage;
    case 'sql':
      return kSqlLanguage;
    case 'json':
    case 'jsonc':
      return kJsonLanguage;
    case 'yaml':
    case 'yml':
    case 'toml':
    case 'ini':
      return kYamlLanguage;
    case 'html':
    case 'xml':
    case 'svg':
    case 'vue':
      return kHtmlLanguage;
    case 'css':
    case 'scss':
    case 'less':
      return kCssLanguage;
    case 'bat':
    case 'cmd':
    case 'batch':
      return kBatchLanguage;
    default:
      final CodeLanguage byExtension = languageForPath('x.$key');
      return identical(byExtension, kPlainLanguage) ? null : byExtension;
  }
}

// ─────────────────────────── 路径 → 可点击链接 ───────────────────────────

/// 裸路径：至少两段、末段带扩展名才认（`docs/a.md`、`lib/x/y.dart:12`、
/// `C:\a\b.md`）。URL 由前后文的否定断言排除。
final RegExp _barePathPattern = RegExp(
  r'(?<![\w./:\\-])'
  r'(?:[A-Za-z]:[\\/]|\.{1,2}[\\/]|/)?'
  r'[\w.@\-\u4e00-\u9fa5]+'
  r'(?:[\\/][\w.@\-\u4e00-\u9fa5]+)+'
  r'(?::\d+(?::\d+)?)?'
  r'(?![\w./\\-])',
);

final RegExp _lineSuffixPattern = RegExp(r':\d+(?::\d+)?$');
final RegExp _extensionPattern = RegExp(r'\.[A-Za-z0-9]{1,10}$');

/// 可能是路径开头的字符：字母 / 数字 / `.` `/` `\` `_` `~` `-` / 中文。
bool _plausiblePathStart(int c) {
  if (c >= 0x30 && c <= 0x39) return true; // 0-9
  if (c >= 0x41 && c <= 0x5A) return true; // A-Z
  if (c >= 0x61 && c <= 0x7A) return true; // a-z
  if (c >= 0x4E00 && c <= 0x9FA5) return true; // 中文
  return c == 0x2E || // .
      c == 0x2F || // /
      c == 0x5C || // \
      c == 0x5F || // _
      c == 0x7E || // ~
      c == 0x2D; // -
}

bool _looksLikePath(String token) {
  final String core = token.replaceFirst(_lineSuffixPattern, '');
  if (core.isEmpty || core.contains('://')) return false;
  final List<String> segments = core
      .replaceAll('\\', '/')
      .split('/')
      .where((String s) => s.isNotEmpty && s != '.' && s != '..')
      .toList();
  if (segments.length < 2) return false;
  return _extensionPattern.hasMatch(segments.last);
}

String _fileHref(String token) => '$_kFileHref${Uri.encodeComponent(token)}';

/// 正文里的裸路径（`lib/ui/a.dart:12`）。
class _BarePathSyntax extends md.InlineSyntax {
  _BarePathSyntax() : super(_barePathPattern.pattern);

  @override
  bool tryMatch(md.InlineParser parser, [int? startMatchPos]) {
    final int pos = startMatchPos ?? parser.pos;
    if (pos >= parser.source.length) return false;
    // 廉价前置判断：长文本（思考可到 10 万+ 字）里逐字符跑带 lookbehind 的
    // 正则太浪费，先按首字符筛掉绝大多数位置。
    if (!_plausiblePathStart(parser.source.codeUnitAt(pos))) return false;
    final Match? match = pattern.matchAsPrefix(parser.source, pos);
    if (match == null || !_looksLikePath(match[0]!)) return false;
    parser.writeText();
    if (onMatch(parser, match)) parser.consume(match[0]!.length);
    return true;
  }

  @override
  bool onMatch(md.InlineParser parser, Match match) {
    final String token = match[0]!;
    parser.addNode(
      md.Element.text('a', token)..attributes['href'] = _fileHref(token),
    );
    return true;
  }
}

/// 行内代码里的路径（`` `docs/a.md` ``）：保留代码样式，同时可点击。
class _CodePathSyntax extends md.InlineSyntax {
  _CodePathSyntax() : super(r'`([^`\n]+)`', startCharacter: 0x60);

  @override
  bool tryMatch(md.InlineParser parser, [int? startMatchPos]) {
    final int pos = startMatchPos ?? parser.pos;
    if (pos >= parser.source.length) return false;
    if (parser.source.codeUnitAt(pos) != 0x60) return false;
    final Match? match = pattern.matchAsPrefix(parser.source, pos);
    if (match == null || !_looksLikePath(match[1]!.trim())) return false;
    parser.writeText();
    if (onMatch(parser, match)) parser.consume(match[0]!.length);
    return true;
  }

  @override
  bool onMatch(md.InlineParser parser, Match match) {
    final String code = match[1]!.trim();
    parser.addNode(
      md.Element('a', <md.Node>[md.Element.text('code', code)])
        ..attributes['href'] = _fileHref(code),
    );
    return true;
  }
}
