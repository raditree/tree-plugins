/// 行内解析：把一行文本切成行内节点序列（RENDER M1）。
///
/// 覆盖：`` `code` ``、`**strong**` / `__strong__`、`*em*` / `_em_`、`~~del~~`、
/// `[text](href)`、`![alt](src)`（只留 alt）。转义 `\*` 按字面量处理。
///
/// **`$…$` 在 M1 不解析**：M1 的渲染层还不会排公式，若在这里先把 `$` 吃掉，正文里的
/// `$HOME` / `$1` 会被吞掉美元符（命令与脚本里满地都是）。公式的解析与排版一起放进
/// M3，AST 里的 [MdLatex] 已留好位置。
///
/// 口径与 CommonMark 对齐的两处（其余按"模型输出够用"简化）：
/// - `_` 不做词内强调：`file_name_x` 不会被当成斜体；
/// - 开闭标记两侧不能贴空白：`* 星号 *` 保持字面量。
library;

import 'ast.dart';

/// 解析一段行内文本。
List<MdInline> parseInlines(String text) {
  if (text.isEmpty) return const <MdInline>[];
  final List<MdInline> out = <MdInline>[];
  final StringBuffer buffer = StringBuffer();

  void flush() {
    if (buffer.isEmpty) return;
    out.add(MdText(buffer.toString()));
    buffer.clear();
  }

  int i = 0;
  while (i < text.length) {
    final int c = text.codeUnitAt(i);

    // 转义：`\*` → `*`
    if (c == 0x5C) {
      if (i + 1 < text.length && _isSpecial(text.codeUnitAt(i + 1))) {
        buffer.writeCharCode(text.codeUnitAt(i + 1));
        i += 2;
      } else {
        buffer.writeCharCode(c);
        i++;
      }
      continue;
    }

    // 行内代码
    if (c == 0x60) {
      final int run = _runLength(text, i, 0x60);
      final int close = _findRun(text, i + run, 0x60, run);
      if (close < 0) {
        buffer.write(text.substring(i, i + run));
        i += run;
        continue;
      }
      flush();
      String code = text.substring(i + run, close);
      // CommonMark：` `` a `` ` 这类两侧各留一个空格是"包住反引号"的写法
      if (code.length >= 2 &&
          code.startsWith(' ') &&
          code.endsWith(' ') &&
          code.trim().isNotEmpty) {
        code = code.substring(1, code.length - 1);
      }
      out.add(MdCodeSpan(code));
      i = close + run;
      continue;
    }

    // 粗体 / 斜体
    if (c == 0x2A || c == 0x5F) {
      final bool doubled = i + 1 < text.length && text.codeUnitAt(i + 1) == c;
      final int delimLen = doubled ? 2 : 1;
      if (_canOpen(text, i, c, delimLen)) {
        final int close = _findEmphasisClose(text, i + delimLen, c, delimLen);
        if (close > i + delimLen) {
          flush();
          final List<MdInline> children =
              parseInlines(text.substring(i + delimLen, close));
          out.add(doubled ? MdStrong(children) : MdEm(children));
          i = close + delimLen;
          continue;
        }
      }
      // 不成对：原样输出（星号在下划线命名里很常见，不许吞）
      buffer.write(text.substring(i, i + delimLen));
      i += delimLen;
      continue;
    }

    // 删除线
    if (c == 0x7E) {
      final int run = _runLength(text, i, 0x7E);
      if (run >= 2) {
        final int close = text.indexOf('~~', i + 2);
        if (close > i + 2 && !_hasNewline(text, i, close)) {
          flush();
          out.add(MdDel(parseInlines(text.substring(i + 2, close))));
          i = close + 2;
          continue;
        }
      }
      buffer.write(text.substring(i, i + run));
      i += run;
      continue;
    }

    // 图片（M1 只留 alt 文本）
    if (c == 0x21 &&
        i + 1 < text.length &&
        text.codeUnitAt(i + 1) == 0x5B) {
      final _LinkParts? parts = _readLink(text, i + 1);
      if (parts != null) {
        flush();
        out.add(MdLink(parseInlines(parts.label), parts.href, image: true));
        i = parts.end;
        continue;
      }
      buffer.writeCharCode(c);
      i++;
      continue;
    }

    // 链接
    if (c == 0x5B) {
      final _LinkParts? parts = _readLink(text, i);
      if (parts != null) {
        flush();
        out.add(MdLink(parseInlines(parts.label), parts.href));
        i = parts.end;
        continue;
      }
      buffer.writeCharCode(c);
      i++;
      continue;
    }

    // 普通字符：整段搬（长文本里避免逐字符 write）
    final int next = _nextSpecial(text, i + 1);
    buffer.write(text.substring(i, next));
    i = next;
  }
  flush();
  return out;
}

// ───────────────────────── 链接 ─────────────────────────

class _LinkParts {
  const _LinkParts(this.label, this.href, this.end);

  final String label;
  final String href;

  /// `(href)` 之后的下标。
  final int end;
}

/// 从 [at]（必须是 `[`）读一个 `[label](href)`。
_LinkParts? _readLink(String src, int at) {
  if (at >= src.length || src.codeUnitAt(at) != 0x5B) return null;
  int depth = 0;
  for (int k = at; k < src.length; k++) {
    final int ch = src.codeUnitAt(k);
    if (ch == 0x0A) return null;
    if (ch == 0x5B) {
      depth++;
      continue;
    }
    if (ch != 0x5D) continue;
    depth--;
    if (depth != 0) continue;
    if (k + 1 >= src.length || src.codeUnitAt(k + 1) != 0x28) return null;
    final int close = src.indexOf(')', k + 2);
    if (close < 0) return null;
    if (_hasNewline(src, k, close)) return null;
    return _LinkParts(
      src.substring(at + 1, k),
      src.substring(k + 2, close).trim(),
      close + 1,
    );
  }
  return null;
}

// ───────────────────────── 强调 ─────────────────────────

/// 开标记能不能开：后面必须紧跟非空白；`_` 还要求前面不是单词字符。
bool _canOpen(String text, int at, int c, int delimLen) {
  final int next = at + delimLen;
  if (next >= text.length) return false;
  if (_isWhitespace(text.codeUnitAt(next))) return false;
  if (c == 0x5F && at > 0 && _isWordChar(text.codeUnitAt(at - 1))) return false;
  return true;
}

/// 找闭标记：前面必须是非空白；`_` 还要求后面不是单词字符。
int _findEmphasisClose(String text, int from, int c, int delimLen) {
  int k = from;
  while (k < text.length) {
    if (text.codeUnitAt(k) != c) {
      k++;
      continue;
    }
    final int run = _runLength(text, k, c);
    final bool prevOk = k > 0 && !_isWhitespace(text.codeUnitAt(k - 1));
    final bool nextOk = c != 0x5F ||
        k + run >= text.length ||
        !_isWordChar(text.codeUnitAt(k + run));
    if (run >= delimLen && prevOk && nextOk) return k;
    k += run;
  }
  return -1;
}

// ───────────────────────── 小工具 ─────────────────────────

bool _isSpecial(int c) =>
    c == 0x5C || // \
    c == 0x60 || // `
    c == 0x2A || // *
    c == 0x5F || // _
    c == 0x7E || // ~
    c == 0x21 || // !
    c == 0x5B; // [

int _nextSpecial(String text, int from) {
  for (int k = from; k < text.length; k++) {
    if (_isSpecial(text.codeUnitAt(k))) return k;
  }
  return text.length;
}

/// [at] 起连续 [c] 的个数。
int _runLength(String text, int at, int c) {
  int n = 0;
  while (at + n < text.length && text.codeUnitAt(at + n) == c) {
    n++;
  }
  return n;
}

/// 从 [from] 起找长度不少于 [need] 的 [c] 连续段，返回段首下标。
int _findRun(String text, int from, int c, int need) {
  int k = from;
  while (k < text.length) {
    if (text.codeUnitAt(k) != c) {
      k++;
      continue;
    }
    final int run = _runLength(text, k, c);
    if (run >= need) return k;
    k += run;
  }
  return -1;
}

bool _hasNewline(String text, int from, int to) {
  for (int k = from; k < to && k < text.length; k++) {
    if (text.codeUnitAt(k) == 0x0A) return true;
  }
  return false;
}

bool _isWhitespace(int c) =>
    c == 0x20 || c == 0x09 || c == 0x0A || c == 0x0D;

bool _isWordChar(int c) {
  if (c >= 0x30 && c <= 0x39) return true; // 0-9
  if (c >= 0x41 && c <= 0x5A) return true; // A-Z
  if (c >= 0x61 && c <= 0x7A) return true; // a-z
  return c == 0x5F; // _
}
