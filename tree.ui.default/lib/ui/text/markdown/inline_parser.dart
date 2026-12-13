/// 行内解析：把一行文本切成行内节点序列（RENDER M1 / M4 补公式）。
///
/// 覆盖：`` `code` ``、`**strong**` / `__strong__`、`*em*` / `_em_`、`~~del~~`、
/// `[text](href)`、`![alt](src)`、`$…$` 行内公式。转义 `\*` 按字面量处理。
///
/// **P5 加了一条分流**（T3-1）：`[](路径)` 与 `![](路径)` 在 href 是工作区路径时产
/// [MdEmbed]（内嵌卡片 / 内嵌预览），否则保持老形态（`MdLink`，图片只留 alt 文本）。
/// 判据在 [embeddablePathOf]（纯函数，只回答"语法上像不像工作区文件"）。
///
/// **`$…$` 的口径（M4）**：正文里的 `$` 绝大多数是 shell 变量（`$HOME`、`$1`、
/// `${VAR}`），所以公式判定刻意保守——三条同时满足才认：
/// 1. 开 `$` 后面紧邻的字符不是空白；
/// 2. 开 `$` 前面紧邻的字符不是字母 / 数字 / 下划线 / `$`（`a$b$` 不当公式）；
/// 3. 同一行内能找到闭 `$`，且闭 `$` 前面不贴空白、后面不贴字母 / 数字
///    （`echo $x$y` 是两个 shell 变量）。
///
/// 口径与 CommonMark 对齐的两处（其余按"模型输出够用"简化）：
/// - `_` 不做词内强调：`file_name_x` 不会被当成斜体；
/// - 开闭标记两侧不能贴空白：`* 星号 *` 保持字面量。
library;

import 'ast.dart';
import 'embed_path.dart';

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

    // 图片 `![alt](src)`：**工作区路径产 MdEmbed（P5 的内嵌预览）**，
    // 其余（外链 / 锚点 / 空）保持 M1 的老形态 `MdLink(image: true)`（只显示 alt 文本）。
    if (c == 0x21 &&
        i + 1 < text.length &&
        text.codeUnitAt(i + 1) == 0x5B) {
      final _LinkParts? parts = _readLink(text, i + 1);
      if (parts != null) {
        flush();
        out.add(
          embeddablePathOf(parts.href) != null
              ? MdEmbed(parts.href, label: parts.label, image: true)
              : MdLink(parseInlines(parts.label), parts.href, image: true),
        );
        i = parts.end;
        continue;
      }
      buffer.writeCharCode(c);
      i++;
      continue;
    }

    // 链接 `[label](href)`：**只有文字为空**（`[](docs/a.md)`，用户点名的"矩形卡"写法）
    // 且 href 是工作区路径时才产 MdEmbed；`[有文字](p)` 仍是可点链接（行为不变）。
    //
    // 为什么用"文字为空"当判据而不是"所有相对路径都出卡"：`[work-log.md](work-log.md)`
    // 这类写法在历史消息里成千上万（模型习惯），把它们全变成卡片等于改掉全部既有渲染，
    // 而 `[](p)` 是一个**显式**的空文字语法 —— 想写卡的人自然会这么写。
    if (c == 0x5B) {
      final _LinkParts? parts = _readLink(text, i);
      if (parts != null) {
        flush();
        final bool card = parts.label.trim().isEmpty &&
            embeddablePathOf(parts.href) != null;
        out.add(
          card
              ? MdEmbed(parts.href, label: parts.label)
              : MdLink(parseInlines(parts.label), parts.href),
        );
        i = parts.end;
        continue;
      }
      buffer.writeCharCode(c);
      i++;
      continue;
    }

    // 行内公式 `$…$`
    if (c == 0x24) {
      final _MathSpan? math = _readInlineMath(text, i);
      if (math != null) {
        flush();
        out.add(MdLatex(math.source));
        i = math.end;
        continue;
      }
      // 不成公式：美元符原样留着（`$HOME` / `$1` 一个字符都不许吞）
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

// ───────────────────────── 公式 ─────────────────────────

/// 一次行内公式命中：[source] 是不含 `$` 的公式体，[end] 是闭 `$` 之后的下标。
class _MathSpan {
  const _MathSpan(this.source, this.end);

  final String source;
  final int end;
}

/// 从 [at]（必须是一个 `$`）读一段行内公式。
_MathSpan? _readInlineMath(String src, int at) {
  // `$$` 归块级（`block_parser.dart` 的 `_readDisplayMath`）：行内一律不认，
  // 免得 `$$x$$` 这种写法在两种规则下各解析一次、结果还不一样。
  if (at + 1 >= src.length) return null;
  final int nextChar = src.codeUnitAt(at + 1);
  if (nextChar == 0x24 || _isWhitespace(nextChar)) return null;

  // 左侧：`a$b$` / `1$2$` / `$$` 都不是公式开头（标识符、数字、金额、变量拼接里
  // 美元符后面贴字母数字的情况远多于真公式）
  if (at > 0) {
    final int prev = src.codeUnitAt(at - 1);
    if (prev == 0x24 || _isWordChar(prev)) return null;
  }

  for (int k = at + 1; k < src.length; k++) {
    final int ch = src.codeUnitAt(k);
    if (ch == 0x0A) return null; // 同一行内
    if (ch != 0x24) continue;
    // 闭 `$` 前面贴空白 ⇒ 这不是闭合（`价格 $5 到 $10` 的两段都不算公式）
    if (_isWhitespace(src.codeUnitAt(k - 1))) return null;
    // 闭 `$` 后面贴字母 / 数字 ⇒ 是 shell 变量拼接（`echo $x$y`）而不是公式
    if (k + 1 < src.length && _isWordChar(src.codeUnitAt(k + 1))) return null;
    // 公式体不含 `$`（上面已挡）且不能是空白（`$$` 与 `$ $` 都不算）
    if (src.substring(at + 1, k).trim().isEmpty) return null;
    return _MathSpan(src.substring(at + 1, k), k + 1);
  }
  return null;
}

// ───────────────────────── 小工具 ─────────────────────────

bool _isSpecial(int c) =>
    c == 0x5C || // \
    c == 0x60 || // `
    c == 0x2A || // *
    c == 0x5F || // _
    c == 0x7E || // ~
    c == 0x21 || // !
    c == 0x24 || // $（公式；同时让 `\$` 成为转义写法）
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
