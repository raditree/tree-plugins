import 'package:flutter_test/flutter_test.dart';

import 'package:tree_ui_default/ui/text/markdown/html_sanitize.dart';

/// HTML 白名单净化（P6b / T6-1）——这是**安全边界**，用例要按攻击面写。
///
/// 背景：`webview_windows` 0.4.0 **没有** JavaScript 开关、**没有**导航拦截钩子
/// （见 `html_block_view.dart` 的文件头）。所以"关 JS"这件事不能靠 webview，
/// 只能靠本文件的白名单 + 注入的 CSP。换句话说：**这里的每一条用例都是一道防线**。
///
/// 锁五件事：
/// 1. 白名单内的排版标签能过，且文本被正确转义；
/// 2. `<script>` / `<style>` / `<iframe>` 等危险标签 ⇒ **整块不渲染**（不是剥掉继续画）；
/// 3. 白名单外的标签 ⇒ 整块不渲染（原文可见，用户能看出"这段没当 HTML 处理"）；
/// 4. 属性按标签白名单剥（`onclick` / `style` 一律进不来）；
/// 5. 注入的 CSP 真的禁掉了脚本与默认资源。
void main() {
  group('白名单内的排版标签', () {
    test('段落 / 强调 / 列表 / 标题 / 表格能过，标签原样保留', () {
      final HtmlSanitizeResult r = sanitizeHtml(
        '<h1>标题</h1><p>正文 <b>粗</b> <i>斜</i> <code>x</code></p>'
        '<ul><li>甲</li><li>乙</li></ul>'
        '<table><tr><th>列</th></tr><tr><td>值</td></tr></table>',
      );
      expect(r.renderable, isTrue, reason: '这些都是纯排版标签，必须能渲染');
      expect(r.body, contains('<h1>标题</h1>'));
      expect(r.body, contains('<b>粗</b>'));
      expect(r.body, contains('<ul><li>甲</li>'));
      expect(r.body, contains('<th>列</th>'));
    });

    test('文本里的 `<` `>` `&` 被转义（不会变成标签）', () {
      final HtmlSanitizeResult r = sanitizeHtml('<p>5 &lt; 6 &amp; 7 &gt; 3</p>');
      expect(r.renderable, isTrue);
      // 已有的实体不再重复转义：`&lt;` 进、`&lt;` 出
      expect(r.body, contains('5 &lt; 6 &amp; 7 &gt; 3'));
    });

    test('注释被丢掉（内容不可见，留着反而可能被下游当标签解析）', () {
      final HtmlSanitizeResult r = sanitizeHtml('<p>前</p><!-- 悄悄话 --><p>后</p>');
      expect(r.renderable, isTrue);
      expect(r.body, isNot(contains('悄悄话')));
      expect(r.body, contains('前'));
      expect(r.body, contains('后'));
    });

    test('<br> / <hr> 这类自闭合标签正确输出', () {
      final HtmlSanitizeResult r = sanitizeHtml('<p>一<br>二</p><hr>');
      expect(r.renderable, isTrue);
      expect(r.body, contains('<br>'));
      expect(r.body, contains('<hr>'));
    });
  });

  group('危险标签 ⇒ 整块不渲染（安全第一道防线）', () {
    test('`<script>` 整块不渲染（不是剥掉标签后继续画）', () {
      final HtmlSanitizeResult r = sanitizeHtml(
        '<p>正文</p><script>alert(1)</script>',
      );
      expect(r.renderable, isFalse, reason: '出现脚本就必须整块退化，原文可见');
      expect(r.body, isEmpty, reason: '不可渲染时不给任何 body（调用方会转成代码块）');
      expect(r.reason, contains('script'));
    });

    test('`<style>` / `<iframe>` / `<object>` / `<embed>` / `<form>` 同样整块退化', () {
      for (final String forbidden in <String>[
        '<style>p{color:red}</style>',
        '<iframe src="https://x"></iframe>',
        '<object data="x"></object>',
        '<embed src="x">',
        '<form><input></form>',
        '<svg><circle/></svg>',
        '<video src="x"></video>',
        '<link rel="stylesheet" href="x">',
        '<meta http-equiv="refresh" content="0">',
      ]) {
        final HtmlSanitizeResult r = sanitizeHtml('<p>正文</p>$forbidden');
        expect(
          r.renderable,
          isFalse,
          reason: '`$forbidden` 必须让整块退化（它是可执行 / 外部资源类标签）',
        );
      }
    });

    test('大写标签名同样被拦（大小写不敏感）', () {
      for (final String variant in <String>[
        '<SCRIPT>alert(1)</SCRIPT>',
        '<Script>alert(1)</Script>',
        '<iframe/>',
        '<STYLE>x</STYLE>',
      ]) {
        expect(
          sanitizeHtml('<p>ok</p>$variant').renderable,
          isFalse,
          reason: '`$variant` 不能因为大小写就绕过白名单',
        );
      }
    });
  });

  group('白名单外的标签 ⇒ 整块不渲染（第三道防线）', () {
    test('`<custom>` 这类未知标签退化，而不是静默丢弃', () {
      final HtmlSanitizeResult r = sanitizeHtml('<p>正文</p><custom>内容</custom>');
      expect(r.renderable, isFalse);
      expect(
        r.reason,
        contains('custom'),
        reason: '原因里要点名是哪个标签，否则用户无从判断为什么没渲染',
      );
    });

    test('一个标签都认不出来 ⇒ 退化（那段文本其实不是 HTML）', () {
      final HtmlSanitizeResult r = sanitizeHtml('就是一句普通的话');
      expect(r.renderable, isFalse);
      expect(r.reason, contains('没有可渲染的 HTML 标签'));
    });
  });

  group('属性白名单（onclick / style 进不来）', () {
    test('`onclick` / `onerror` / `style` 被剥掉，标签本身仍渲染', () {
      final HtmlSanitizeResult r = sanitizeHtml(
        '<p style="color:red" onclick="alert(1)">正文</p>',
      );
      expect(r.renderable, isTrue, reason: '属性比标签温和：剥掉属性后内容仍可读');
      expect(r.body, isNot(contains('onclick')));
      expect(r.body, isNot(contains('style=')));
      expect(r.body, contains('正文'));
    });

    test('`<img onerror=...>` 的事件属性被剥掉', () {
      final HtmlSanitizeResult r = sanitizeHtml(
        '<img src="a.png" onerror="alert(1)" alt="x">',
        imageResolver: (String raw) => 'file:///w/$raw',
      );
      expect(r.renderable, isTrue);
      expect(r.body, isNot(contains('onerror')));
      expect(r.body, contains('alt="x"'));
    });

    test('属性值里的引号被转义（不能闭合属性再注入新属性）', () {
      final HtmlSanitizeResult r = sanitizeHtml(
        '<img src="a.png" alt=\'x" onerror="alert(1)\'>',
        imageResolver: (String raw) => 'file:///w/$raw',
      );
      expect(r.renderable, isTrue);
      // 注入串必须已被转义成普通文字，不会变成又一个属性
      expect(r.body, isNot(contains('onerror="alert(1)"')));
      expect(r.body, contains('&quot;'));
    });

    test('`<td colspan>` 这类表格属性保留（白名单里明确放行）', () {
      final HtmlSanitizeResult r = sanitizeHtml('<table><tr><td colspan="2">合</td></tr></table>');
      expect(r.renderable, isTrue);
      expect(r.body, contains('colspan="2"'));
    });
  });

  group('图片与链接（不放远程资源）', () {
    test('给了解析器才放图；没给就剥掉 src 只留 alt 文字', () {
      const String source = '<p>看图</p><img src="a.png" alt="说明文字">';

      final HtmlSanitizeResult without = sanitizeHtml(source);
      expect(without.renderable, isTrue);
      expect(without.body, isNot(contains('<img')), reason: '不给解析器 ⇒ 一张图都不放');
      expect(without.body, contains('说明文字'), reason: 'alt 要留成可见文字，不能凭空消失');
      expect(without.images, <String>['a.png'], reason: '调用方仍需知道原文引用了哪张图');

      final HtmlSanitizeResult withResolver = sanitizeHtml(
        source,
        imageResolver: (String raw) => 'file:///w/$raw',
      );
      expect(withResolver.body, contains('src="file:///w/a.png"'));
    });

    test('解析器返回 null（远程 URL / 越界）⇒ 这张图不放', () {
      final HtmlSanitizeResult r = sanitizeHtml(
        '<img src="https://evil.example/x.png" alt="远程图">',
        imageResolver: (String raw) =>
            raw.startsWith('https:') ? null : 'file:///w/$raw',
      );
      expect(r.renderable, isTrue);
      expect(r.body, isNot(contains('evil.example')), reason: '远程地址绝不能进 webview');      expect(r.body, contains('远程图'));
    });

    test('`<a href>` 不保留（webview 里导航会被拦，留着只会"点了没反应"）', () {
      final HtmlSanitizeResult r = sanitizeHtml('<a href="https://x">点我</a>');
      expect(r.renderable, isTrue);
      expect(r.body, isNot(contains('href')));
      expect(r.body, isNot(contains('https://x')));
      expect(r.body, contains('点我'), reason: '文字要留着（链接语义降级成普通文字）');
      expect(r.links, <String>['https://x'], reason: '原文引用了哪个链接仍要能查');
    });
  });

  group('CSP 注入（第二道防线：即便白名单漏了也拦得住）', () {
    test('注入的文档禁掉脚本与默认资源', () {
      final String doc = buildSandboxHtml('<p>正文</p>', dark: false);
      expect(doc, contains('Content-Security-Policy'));
      expect(doc, contains("default-src 'none'"), reason: '默认什么都不许');
      expect(doc, contains("script-src 'none'"), reason: '脚本必须禁死');
      expect(doc, contains("object-src 'none'"));
      expect(doc, contains('img-src data: file:'), reason: '只放开本地图片');
      expect(doc, contains('正文'));
    });

    test('深浅两套底色不同，但安全策略一致', () {
      final String light = buildSandboxHtml('<p>x</p>', dark: false);
      final String dark = buildSandboxHtml('<p>x</p>', dark: true);
      expect(light, isNot(equals(dark)), reason: '底色要跟着主题走');
      expect(light, contains("script-src 'none'"));
      expect(dark, contains("script-src 'none'"));
    });

    test('注入的文档不引用任何远程资源', () {
      final String doc = buildSandboxHtml('<p>正文</p>', dark: false);
      expect(doc, isNot(contains('http://')));
      expect(doc, isNot(contains('https://')));
    });
  });

  group('畸形输入不崩（宁可退化，不要抛异常）', () {
    test('未闭合标签 / 未闭合注释 / 裸 `<` 都给出退化而不是异常', () {
      for (final String bad in <String>[
        '<p>没闭合',
        '<p>a<!-- 没闭合的注释',
        '<',
        '<>',
        '<p class="x">引号没闭合',
        '</>',
      ]) {
        late HtmlSanitizeResult result;
        expect(
          () => result = sanitizeHtml(bad),
          returnsNormally,
          reason: '`$bad` 不该让净化器抛异常（那会让整条消息渲染失败）',
        );
        // 要么能渲染（占位文本），要么退化给原因——都不许"什么都不说"
        expect(
          result.renderable || (result.reason?.isNotEmpty ?? false),
          isTrue,
          reason: '`$bad` 必须要么渲染、要么明确说明为什么没渲染',
        );
      }
    });

    test('空串退化', () {
      expect(sanitizeHtml('').renderable, isFalse);
    });
  });
}
