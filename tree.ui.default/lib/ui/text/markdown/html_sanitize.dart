/// HTML 白名单**净化器**（纯 Dart，不引任何包）。
///
/// 两条路都进这里：正文里的裸 HTML 块、```` ```html ```` 围栏块。
///
/// 口径（用户 2026-12-13：「两者都要，引 webview」）：
/// - **渲染**由 webview 做（`html_block_view.dart`），本文件只负责"把原文变成一份
///   安全的 HTML 字符串"；
/// - **安全三层**：本文件的白名单过滤 → [buildSandboxHtml] 注入 CSP →
///   webview 侧关 JS + 阻断导航。任一层单独失效都还有另外两层；
/// - **白名单外不静默丢弃**：出现白名单外的标签 ⇒ [isRenderable] 为 false，
///   调用方整块退化成代码块（原文可见）。绝不"悄悄删掉一半再画"。
///
/// 为什么退化而不是"尽力渲染"：用户看到半张页面会以为是渲染 bug，而看到代码块会
/// 立刻明白"这段没被当 HTML 处理"。宁可少画，不要画错。
library;

/// 白名单标签（小写）。只收"能改变文字排版"的那一撮，不含任何可执行 / 可交互标签。
const Set<String> kHtmlAllowedTags = <String>{
  'p', 'br', 'hr', 'div', 'span',
  'b', 'strong', 'i', 'em', 'u', 's', 'del', 'code', 'pre', 'blockquote',
  'ul', 'ol', 'li',
  'h1', 'h2', 'h3', 'h4', 'h5', 'h6',
  'table', 'thead', 'tbody', 'tr', 'th', 'td',
  'img', 'a', 'caption',
};

/// 允许的属性（按标签）。白名单外的属性**剥掉**（不是让整块退化——属性比标签温和，
/// 剥掉 `style` / `onclick` 之后内容仍然可读）。
const Map<String, Set<String>> kHtmlAllowedAttrs = <String, Set<String>>{
  'img': <String>{'src', 'alt', 'width', 'height'},
  'a': <String>{'href'},
  'td': <String>{'colspan', 'rowspan'},
  'th': <String>{'colspan', 'rowspan'},
  'ol': <String>{'start'},
  '*': <String>{},
};

/// 危险标签：出现就是**整块退化**（不是剥掉了继续画）。
///
/// 为什么这些比"白名单外"更严：`script` / `iframe` 这类标签即使用户只写了半截、
/// 或者属性里带了可执行内容，都不该被当成"排版内容"对待——它们的存在本身就说明
/// 这段文本的意图不是"给我看看排版"。
const Set<String> kHtmlForbiddenTags = <String>{
  'script', 'style', 'iframe', 'frame', 'frameset', 'object', 'embed',
  'applet', 'form', 'input', 'button', 'textarea', 'select', 'option',
  'link', 'meta', 'base', 'svg', 'math', 'video', 'audio', 'source',
  'canvas', 'template', 'noscript',
};

/// 是否值得交给 webview（false = 调用方整块退化成代码块）。
///
/// 判定用 [sanitizeHtml] 的结果：`renderable == false` 有三种原因——含危险标签、
/// 含白名单外标签、一个标签都认不出来（那段文本其实不是 HTML）。
final class HtmlSanitizeResult {
  const HtmlSanitizeResult({
    required this.renderable,
    required this.body,
    required this.reason,
    required this.images,
    required this.links,
  });

  /// 能不能交给 webview 画。
  final bool renderable;

  /// 净化后的 HTML 片段（`renderable == false` 时是空串）。
  final String body;

  /// 退化原因（给用户看的一句话；renderable 时为 null）。
  final String? reason;

  /// 正文里引用到的图片路径（原样，未解析成绝对路径）。
  final List<String> images;

  /// 正文里引用到的链接（原样）。
  final List<String> links;
}

/// 净化一段 HTML（**只做白名单过滤，不做路径解析**）。
///
/// [imageResolver] 把 `<img src>` 的原始值映射成一个**可以放进 webview 的 src**
/// （通常是 `file:///…` 绝对路径）；返回 null 表示这张图不放（剥掉 src，留 alt 文字）。
/// 传 null 则所有图片都被剥掉 src——这是"非浏览器环境"的安全默认值。
HtmlSanitizeResult sanitizeHtml(
  String source, {
  String? Function(String raw)? imageResolver,
}) {
  final String text = source;
  final List<String> images = <String>[];
  final List<String> links = <String>[];
  final StringBuffer out = StringBuffer();
  int i = 0;
  int tagsSeen = 0;

  /// 退化：把已经拼的丢掉，返回原因。
  HtmlSanitizeResult fail(String reason) => HtmlSanitizeResult(
        renderable: false,
        body: '',
        reason: reason,
        images: const <String>[],
        links: const <String>[],
      );

  while (i < text.length) {
    final int open = text.indexOf('<', i);
    if (open < 0) {
      out.write(_escapeText(text.substring(i)));
      break;
    }
    if (open > i) out.write(_escapeText(text.substring(i, open)));

    // 注释：直接丢掉（内容不可见，留着反而可能被下游当成标签解析）
    if (text.startsWith('<!--', open)) {
      final int end = text.indexOf('-->', open + 4);
      if (end < 0) return fail('HTML 注释没有闭合');
      i = end + 3;
      continue;
    }

    final int close = text.indexOf('>', open);
    if (close < 0) return fail('有一个标签没有闭合的 `>`');
    final String rawTag = text.substring(open + 1, close);
    final bool closing = rawTag.startsWith('/');
    // 标签名：去掉前导 `/` 与尾随 `/`（自闭合），取到第一个空白为止
    final String namePart = rawTag
        .substring(closing ? 1 : 0)
        .trim()
        .replaceFirst(RegExp(r'/$'), '')
        .trim();
    final int space = namePart.indexOf(RegExp(r'[\s/]'));
    final String tag = (space < 0 ? namePart : namePart.substring(0, space))
        .toLowerCase();

    if (tag.isEmpty) {
      // `<>` 这种不是标签：按文本原样输出
      out.write(_escapeText(text.substring(open, close + 1)));
      i = close + 1;
      continue;
    }
    if (kHtmlForbiddenTags.contains(tag)) {
      return fail('含 `<$tag>`（出于安全不渲染带脚本 / 表单 / 外部资源的 HTML）');
    }
    if (!kHtmlAllowedTags.contains(tag)) {
      return fail('含不在白名单里的 `<$tag>` 标签');
    }
    tagsSeen++;

    if (closing) {
      out.write('</$tag>');
      i = close + 1;
      continue;
    }

    final Map<String, String> attrs = _parseAttrs(
      space < 0 ? '' : namePart.substring(space),
      allowed: kHtmlAllowedAttrs[tag] ?? kHtmlAllowedAttrs['*']!,
    );

    if (tag == 'img') {
      final String rawSrc = attrs['src'] ?? '';
      final String? resolved = imageResolver == null ? null : imageResolver(rawSrc);
      if (rawSrc.trim().isNotEmpty) images.add(rawSrc.trim());
      if (resolved == null) {
        // 不放这张图：保留 alt 文字的语义（`<img alt="x">` → 一句斜体 x），
        // 但绝不能画出"坏图图标"——那看起来像 bug。
        final String alt = (attrs['alt'] ?? '').trim();
        out.write(alt.isEmpty ? '' : '<em>${_escapeText(alt)}</em>');
      } else {
        final StringBuffer img = StringBuffer('<img src="${_escapeAttr(resolved)}"');
        for (final MapEntry<String, String> attr in attrs.entries) {
          if (attr.key == 'src') continue;
          img.write(' ${attr.key}="${_escapeAttr(attr.value)}"');
        }
        img.write('>');
        out.write(img);
      }
      i = close + 1;
      continue;
    }

    if (tag == 'a') {
      final String href = (attrs['href'] ?? '').trim();
      if (href.isNotEmpty) links.add(href);
      // 链接只保留语义（可读文字），**不给 href**：webview 里任何导航都会被阻断，
      // 留着 href 只会让用户点了没反应（那正是"看着能点却没反应"的反面教材）。
      out.write('<span>');
      i = close + 1;
      continue;
    }

    if (tag == 'br' || tag == 'hr') {
      out.write('<$tag>');
      i = close + 1;
      continue;
    }

    final StringBuffer tagOut = StringBuffer('<$tag');
    for (final MapEntry<String, String> attr in attrs.entries) {
      tagOut.write(' ${attr.key}="${_escapeAttr(attr.value)}"');
    }
    tagOut.write('>');
    out.write(tagOut);
    i = close + 1;
  }

  // `</a>` 要跟开标签配对：上面把 `<a>` 换成了 `<span>`，闭标签也得跟着换
  final String body = out.toString().replaceAll('</a>', '</span>');

  if (tagsSeen == 0) {
    return fail('这段文本里没有可渲染的 HTML 标签');
  }
  return HtmlSanitizeResult(
    renderable: true,
    body: body,
    reason: null,
    images: images,
    links: links,
  );
}

/// 把净化后的片段包成一份完整的、**能力被掐死**的 HTML 文档。
///
/// 三层在这里落了两层：
/// - `<meta http-equiv="Content-Security-Policy">`：`default-src 'none'` ⇒ 页面拿不到
///   任何默认能力；只放开 `img-src data: file:` 与 `style-src 'unsafe-inline'`
///   （内联样式是我们自己注入的排版，不含用户内容里的 style——那些已被剥掉）；
/// - `<base target="_self">`：让任何残余链接都在本页面内就地导航（而导航本身会被
///   webview 的 NavigationDelegate 阻断，见 `html_block_view.dart`）。
///
/// [dark] 决定注入的排版色（webview 里没有 Flutter 的主题，必须显式给）。
String buildSandboxHtml(String sanitizedBody, {required bool dark}) {
  final String fg = dark ? '#E6E6E6' : '#1A1A1A';
  final String bg = dark ? '#1E1E1E' : '#FFFFFF';
  final String muted = dark ? '#A8A8A8' : '#555555';
  final String border = dark ? '#3A3A3A' : '#DDDDDD';
  return '<!DOCTYPE html><html><head><meta charset="utf-8">'
      '<meta http-equiv="Content-Security-Policy" content="'
      "default-src 'none'; img-src data: file:; style-src 'unsafe-inline'; "
      "font-src 'none'; script-src 'none'; connect-src 'none'; "
      // 显式列 object / frame / media：即便某个 WebView2 版本把 default-src
      // 当"建议"而不是硬约束，这几条也把可执行 / 可外联的口子单独堵上。
      "object-src 'none'; frame-src 'none'; media-src 'none'; "
      "form-action 'none'; base-uri 'none'"
      '">'
      '<base target="_self">'
      '<style>'
      'html,body{margin:0;padding:0;background:$bg;color:$fg;'
      'font-family:"Microsoft YaHei","PingFang SC","Noto Sans CJK SC",sans-serif;'
      'font-size:13px;line-height:1.6;word-break:break-word;}'
      'body{padding:10px 12px;}'
      'p{margin:0 0 8px;}p:last-child{margin-bottom:0;}'
      'h1,h2,h3,h4,h5,h6{margin:10px 0 6px;font-weight:600;line-height:1.35;}'
      'h1{font-size:19px;}h2{font-size:17px;}h3{font-size:15px;}'
      'h4,h5,h6{font-size:13px;}'
      'code,pre{font-family:Consolas,"Cascadia Mono",monospace;font-size:12px;}'
      'code{background:${dark ? '#2D2D2D' : '#F2F2F2'};padding:1px 4px;border-radius:3px;}'
      'pre{background:${dark ? '#2D2D2D' : '#F7F7F7'};padding:8px 10px;'
      'border-radius:4px;overflow-x:auto;}'
      'pre code{background:none;padding:0;}'
      'blockquote{margin:8px 0;padding:2px 0 2px 10px;'
      'border-left:3px solid ${dark ? '#4A4A4A' : '#D8D8D8'};color:$muted;}'
      'ul,ol{margin:0 0 8px;padding-left:22px;}li{margin:2px 0;}'
      'table{border-collapse:collapse;margin:8px 0;}'
      'th,td{border:1px solid $border;padding:4px 8px;text-align:left;}'
      'th{background:${dark ? '#2D2D2D' : '#F5F5F5'};font-weight:600;}'
      'img{max-width:100%;height:auto;}'
      'hr{border:0;border-top:1px solid $border;margin:10px 0;}'
      '</style></head><body>$sanitizedBody</body></html>';
}

// ───────────────────────── 内部 ─────────────────────────

/// 解析属性串（`name="v" a='w' b=c d`），只保留 [allowed] 里的键。
///
/// 手写而不是用 `markdown` 包的 HTML 解析：那个包对畸形 HTML 的宽容度不可控，
/// 而安全过滤需要"我能一眼看懂它怎么处理畸形输入"。
Map<String, String> _parseAttrs(String source, {required Set<String> allowed}) {
  final Map<String, String> out = <String, String>{};
  int i = 0;
  while (i < source.length) {
    // 跳过空白与自闭合斜杠
    while (i < source.length &&
        (source[i].trim().isEmpty || source[i] == '/')) {
      i++;
    }
    if (i >= source.length) break;
    final int nameStart = i;
    while (i < source.length &&
        source[i] != '=' &&
        source[i].trim().isNotEmpty &&
        source[i] != '/') {
      i++;
    }
    final String name = source.substring(nameStart, i).toLowerCase();
    while (i < source.length && source[i].trim().isEmpty) {
      i++;
    }
    String value = '';
    if (i < source.length && source[i] == '=') {
      i++;
      while (i < source.length && source[i].trim().isEmpty) {
        i++;
      }
      if (i < source.length && (source[i] == '"' || source[i] == "'")) {
        final String quote = source[i];
        final int end = source.indexOf(quote, i + 1);
        if (end < 0) {
          value = source.substring(i + 1);
          i = source.length;
        } else {
          value = source.substring(i + 1, end);
          i = end + 1;
        }
      } else {
        final int start = i;
        while (i < source.length && source[i].trim().isNotEmpty) {
          i++;
        }
        value = source.substring(start, i);
      }
    }
    if (name.isEmpty) continue;
    if (allowed.contains(name)) out[name] = value;
  }
  return out;
}

/// 文本节点转义。
///
/// `&` 只在**不是**合法实体时才转：原文里的 `&lt;` / `&amp;` / `&#39;` 本来就表示
/// 对应字符，再转一次会变成字面的 "&lt;"（用户看到 `&lt;` 而不是 `<`）。
final RegExp _kNonEntityAmp = RegExp(
  r'&(?!(?:[a-zA-Z][a-zA-Z0-9]*|#\d+|#[xX][0-9a-fA-F]+);)',
);

String _escapeText(String text) => text
    .replaceAll('<', '&lt;')
    .replaceAll('>', '&gt;')
    .replaceAllMapped(_kNonEntityAmp, (Match _) => '&amp;');

/// 属性值转义（引号也要转，否则能闭合当前属性并注入新属性）。
String _escapeAttr(String value) => value
    .replaceAll('&', '&amp;')
    .replaceAll('<', '&lt;')
    .replaceAll('>', '&gt;')
    .replaceAll('"', '&quot;')
    .replaceAll("'", '&#39;');
