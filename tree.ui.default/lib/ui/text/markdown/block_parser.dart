/// 块解析：把 Markdown 原文切成块序列（RENDER M1）。
///
/// 纯函数、与主题无关 ⇒ 结果可以按原文记忆化（[parseMarkdownMemo]）。渲染层
/// **不许**在 `build` 里跑全文解析（计划 §4.3 红线 1），所以中栏一律走记忆化入口。
///
/// 首批支持的块（计划 §4.2）：围栏代码块 / 标题 / 引用 / 无序列表 / 有序列表 /
/// 分隔线 / 段落。表格与可点链接是 M4，这里刻意不认（`|` 原样留在段落里）。
library;

import 'ast.dart';
import 'inline_parser.dart';

/// 围栏开始：``` 或 ~~~（最多 3 个前导空格），后面是语言标识。
final RegExp _fenceOpen = RegExp(r'^ {0,3}(`{3,}|~{3,})(.*)$');

/// 标题：`#` ~ `######`（ATX）。`#hashtag` 这种没有空格的**不算**标题。
final RegExp _heading = RegExp(r'^ {0,3}(#{1,6})(?:[ \t]+(.*))?$');

/// 引用行：`> 内容`（`>` 后面那一格空格可有可无）。
final RegExp _quoteLine = RegExp(r'^ {0,3}> ?(.*)$');

/// 列表项：缩进 + 标记 + 内容（内容可空：`-` 单独一行）。
final RegExp _listItem = RegExp(r'^([ \t]*)([-*+]|\d{1,9}[.)])(?:[ \t]+(.*))?$');

/// 分隔线：三个以上同类字符，中间可有空白。
final RegExp _divider = RegExp(
  r'^ {0,3}(?:(?:-[ \t]*){3,}|(?:\*[ \t]*){3,}|(?:_[ \t]*){3,})$',
);

/// 标题行尾那串 `###`（`## 标题 ##` 的收尾）。
final RegExp _headingTail = RegExp(r'[ \t]*#+[ \t]*$');

/// 解析 Markdown 原文（不做记忆化）。
MdDocument parseMarkdown(String source) {
  final String normalized = source.contains('\r')
      ? source.replaceAll('\r\n', '\n').replaceAll('\r', '\n')
      : source;
  if (normalized.trim().isEmpty) return const MdDocument(<MdBlock>[]);
  return MdDocument(
    _parseBlocks(normalized.split('\n')),
  );
}

// ───────────────────────── 记忆化（红线 1） ─────────────────────────

/// 解析结果缓存上限。以**原文**为键：同一段文本只解析一次，滚动 / 重画都命中。
///
/// 满一条的淘汰走 FIFO（`Map` 保插入序）：流式尾块每帧都是一段新文本，会不断
/// 顶掉旧条目，所以上限不能太大（否则是隐性内存）；48 条足够覆盖一屏历史消息。
const int kMarkdownMemoLimit = 48;

final Map<String, MdDocument> _memo = <String, MdDocument>{};

/// 记忆化入口：渲染层只调它。
MdDocument parseMarkdownMemo(String source) {
  final MdDocument? hit = _memo[source];
  if (hit != null) return hit;
  final MdDocument doc = parseMarkdown(source);
  _memo[source] = doc;
  while (_memo.length > kMarkdownMemoLimit) {
    _memo.remove(_memo.keys.first);
  }
  return doc;
}

/// 当前缓存条数（测试用：验证"同一段文本只解析一次"）。
int get markdownMemoSize => _memo.length;

/// 清空缓存（测试用：跨用例隔离）。
void clearMarkdownMemo() => _memo.clear();

// ───────────────────────── 块扫描 ─────────────────────────

List<MdBlock> _parseBlocks(List<String> lines) {
  final List<MdBlock> blocks = <MdBlock>[];
  final StringBuffer paragraph = StringBuffer();

  void flushParagraph() {
    if (paragraph.isEmpty) return;
    blocks.add(MdParagraph(parseInlines(paragraph.toString())));
    paragraph.clear();
  }

  // 软换行 = 一个空格（CommonMark 口径）：单个 `\n` 在段落里不产生硬换行，
  // 否则模型输出的长段落会被切碎成一堆短行。
  void addParagraphLine(String text) {
    if (paragraph.isNotEmpty) paragraph.write(' ');
    paragraph.write(text.trim());
  }

  int i = 0;
  while (i < lines.length) {
    final String line = lines[i];

    if (line.trim().isEmpty) {
      flushParagraph();
      i++;
      continue;
    }

    // ① 围栏代码块
    final Match? fence = _fenceOpen.firstMatch(line);
    if (fence != null) {
      flushParagraph();
      final String marker = fence.group(1)!;
      final String info = fence.group(2)!.trim();
      final List<String> code = <String>[];
      i++;
      while (i < lines.length && !_isFenceClose(lines[i], marker)) {
        code.add(lines[i]);
        i++;
      }
      if (i < lines.length) i++; // 吃掉闭合围栏
      blocks.add(
        MdCodeBlock(code.join('\n'), info.isEmpty ? null : _firstToken(info)),
      );
      continue;
    }

    // ② 分隔线（要在列表之前判：`---` 也能被当成列表标记）
    if (_divider.hasMatch(line)) {
      flushParagraph();
      blocks.add(const MdDivider());
      i++;
      continue;
    }

    // ③ 标题
    final Match? heading = _heading.firstMatch(line);
    if (heading != null) {
      flushParagraph();
      final String text =
          (heading.group(2) ?? '').replaceFirst(_headingTail, '').trim();
      blocks.add(MdHeading(heading.group(1)!.length, parseInlines(text)));
      i++;
      continue;
    }

    // ④ 引用（连续 `>` 行 + 懒续行，空行结束）
    if (_quoteLine.hasMatch(line)) {
      flushParagraph();
      final List<String> inner = <String>[];
      while (i < lines.length) {
        final String current = lines[i];
        final Match? quoted = _quoteLine.firstMatch(current);
        if (quoted != null) {
          inner.add(quoted.group(1) ?? '');
          i++;
          continue;
        }
        if (current.trim().isEmpty) break;
        inner.add(current);
        i++;
      }
      blocks.add(MdQuote(_parseBlocks(inner)));
      continue;
    }

    // ⑤ 列表
    if (_listItem.hasMatch(line)) {
      flushParagraph();
      final (MdList list, int next) = _parseListLines(lines, i);
      blocks.add(list);
      // 保险：解析器不许"不前移"（否则是死循环）
      i = next > i ? next : i + 1;
      continue;
    }

    addParagraphLine(line);
    i++;
  }
  flushParagraph();
  return blocks;
}

/// 从 [start] 起吃一段同层列表，返回列表与下一行下标。
(MdList, int) _parseListLines(List<String> lines, int start) {
  final Match first = _listItem.firstMatch(lines[start])!;
  final int baseIndent = _indentWidth(first.group(1)!);
  final bool ordered = _isOrderedMarker(first.group(2)!);
  final String marker = first.group(2)!;
  final int startNumber = ordered
      ? (int.tryParse(marker.substring(0, marker.length - 1)) ?? 1)
      : 1;

  final List<MdListItem> items = <MdListItem>[];
  List<String>? current;

  void closeItem() {
    if (current == null) return;
    items.add(MdListItem(_parseBlocks(current!)));
    current = null;
  }

  int i = start;
  while (i < lines.length) {
    final String line = lines[i];
    final Match? item = _listItem.firstMatch(line);
    if (item != null) {
      final int indent = _indentWidth(item.group(1)!);
      if (indent == baseIndent) {
        // 同层换标记类型（`-` ↔ `1.`）= 另一个列表，交回上层继续解析
        if (_isOrderedMarker(item.group(2)!) != ordered) break;
        closeItem();
        current = <String>[item.group(3) ?? ''];
        i++;
        continue;
      }
      if (indent < baseIndent) break;
      // 更深：嵌套列表 / 项内续行，剥掉本层缩进后留在当前项里递归解析
      current ??= <String>[];
      current!.add(_dedent(line, baseIndent + 2));
      i++;
      continue;
    }
    if (line.trim().isEmpty) {
      // 空行：往后看第一行非空，仍属于这一层就继续，否则列表结束
      int j = i + 1;
      while (j < lines.length && lines[j].trim().isEmpty) {
        j++;
      }
      if (j >= lines.length) {
        i = j;
        break;
      }
      final Match? next = _listItem.firstMatch(lines[j]);
      final bool continues;
      if (next == null) {
        continues = _indentWidth(lines[j]) > baseIndent;
      } else {
        final int nextIndent = _indentWidth(next.group(1)!);
        // 同层但换了标记类型（`-` ↔ `1.`）= 另一个列表，这里必须收住
        continues = nextIndent > baseIndent ||
            (nextIndent == baseIndent &&
                _isOrderedMarker(next.group(2)!) == ordered);
      }
      if (!continues) break;
      current ??= <String>[];
      current!.add('');
      i++;
      continue;
    }
    final int indent = _indentWidth(line);
    if (indent > baseIndent) {
      current ??= <String>[];
      current!.add(_dedent(line, baseIndent + 2));
      i++;
      continue;
    }
    break;
  }
  closeItem();
  return (MdList(ordered: ordered, start: startNumber, items: items), i);
}

// ───────────────────────── 小工具 ─────────────────────────

/// 前导缩进宽度（制表符按 4 个空格算；遇到第一个非空白字符就停）。
int _indentWidth(String text) {
  int width = 0;
  for (int i = 0; i < text.length; i++) {
    final int c = text.codeUnitAt(i);
    if (c == 0x20) {
      width += 1;
      continue;
    }
    if (c == 0x09) {
      width += 4;
      continue;
    }
    break;
  }
  return width;
}

/// 去掉至多 [n] 个前导空格（不够就有几个去几个；制表符当一个空格）。
String _dedent(String line, int n) {
  int taken = 0;
  int i = 0;
  while (i < line.length && taken < n) {
    final int c = line.codeUnitAt(i);
    if (c != 0x20 && c != 0x09) break;
    taken += c == 0x09 ? 4 : 1;
    i++;
  }
  return line.substring(i);
}

/// 列表标记是不是有序的（`1.` / `2)`）。
bool _isOrderedMarker(String marker) {
  final int c = marker.codeUnitAt(0);
  return c >= 0x30 && c <= 0x39;
}

/// 围栏闭合：整行只由同一字符组成，且不少于开启围栏的长度。
bool _isFenceClose(String line, String marker) {
  final String trimmed = line.trim();
  if (trimmed.length < marker.length) return false;
  final int first = marker.codeUnitAt(0);
  for (int i = 0; i < trimmed.length; i++) {
    if (trimmed.codeUnitAt(i) != first) return false;
  }
  return true;
}

/// 围栏语言标识的第一个词（```` ```dart {1,2} ```` → `dart`）。
String _firstToken(String info) {
  for (int i = 0; i < info.length; i++) {
    final int c = info.codeUnitAt(i);
    if (c == 0x20 || c == 0x09 || c == 0x2C || c == 0x7B) {
      return info.substring(0, i);
    }
  }
  return info;
}
