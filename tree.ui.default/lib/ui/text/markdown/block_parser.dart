/// 块解析：把 Markdown 原文切成块序列（RENDER M1）。
///
/// 纯函数、与主题无关 ⇒ 结果可以按原文记忆化（[parseMarkdownMemo]）。渲染层
/// **不许**在 `build` 里跑全文解析（计划 §4.3 红线 1），所以中栏一律走记忆化入口。
///
/// 首批支持的块（计划 §4.2）：围栏代码块 / 标题 / 引用 / 无序列表 / 有序列表 /
/// 分隔线 / 表格（M4）/ 块级公式（M4）/ 段落。可点链接是 M4 的渲染侧（`render.dart`），
/// 解析侧 M1 就已经产出 `MdLink`。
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

/// 表格分隔行的单个单元格：`:---` / `:---:` / `---:` / `---`。
///
/// 至少一个 `-`（GFM 要求三个以上，这里放宽：模型输出的短分隔行很常见，
/// 放宽只是多认几张表，不会误伤别的语法——分隔行必须整行只有 `-:`/`|`）。
final RegExp _tableDelimCell = RegExp(r'^:?-+:?$');

/// 块级公式的围栏：独占一行（行首）的 `$$`。
final RegExp _displayMathOpen = RegExp(r'^ {0,3}\$\$');

/// 折叠开始标记（T4-1）：**行首**（前导空白允许）+ 可选的同行标题。
///
/// 大小写**敏感**（`TreeFoldStart` 就是这几个字母）：模型照着渲染能力清单写字，
/// 清单里写的是什么就只认什么。放宽大小写只会让"写歪了也生效"变成新的隐式口径。
final RegExp _foldOpen = RegExp(r'^[ \t]*<\|TreeFoldStart\|>(.*)$');

/// 折叠结束标记 + 同行残留内容（残留要**保留**，不能吞）。
final RegExp _foldClose = RegExp(r'^[ \t]*<\|/TreeFoldEnd\|>(.*)$');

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

List<MdBlock> _parseBlocks(List<String> lines, {int foldDepth = 0}) {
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

    // ⓪ 折叠标记（T4-1）：**必须最先判**。
    //
    // 放在围栏与其它块之前，是因为折叠内容里允许出现任意块——只有"先认标记"才能
    // 把内容整体交给递归解析（否则内容的第一行会被列表 / 引用 / 表格先认走半行）。
    // 尾标记也在这里判：走到这一层说明当前**不在**折叠内部（内部内容由递归处理），
    // 那么一个孤立的尾标记就是"顺序错误"，与未配对同等对待。
    final Match? foldOpen = _foldOpen.firstMatch(line);
    final Match? foldCloseAlone = _foldClose.firstMatch(line);
    if (foldOpen != null || foldCloseAlone != null) {
      flushParagraph();
      if (foldOpen != null) {
        final (MdFold? fold, int next, String trailing) =
            _readFold(lines, i, foldDepth);
        if (fold != null) {
          blocks.add(fold);
          // 尾标记同行的残留内容**原样保留**（不吞内容）：作为折叠块之后的段落。
          if (trailing.trim().isNotEmpty) {
            blocks.add(MdParagraph(parseInlines(trailing.trim())));
          }
          i = next > i ? next : i + 1;
          continue;
        }
      }
      // 未配对 / 顺序错误：标记**原样留在正文里**（宁可显示原文，也不吞内容），
      // 紧跟一行灰字说明。只消费这一行——后面的内容照常按普通块解析。
      blocks.add(MdParagraph(parseInlines(line.trim())));
      blocks.add(const MdFoldNote('折标记未配对：这一行的标记被当成普通文字显示'));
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

    // ② 表格（GFM 管道表）：表头行 + 分隔行 + 若干数据行
    //
    // 放在分隔线之前判：表格的分隔行（`|---|:--:|`）本身也带着一堆 `-`，
    // 让表格先认，后面 `_divider` 就不会把 `|---|` 这种行当成分隔线。
    if (_hasPipe(line)) {
      final (MdTable? table, int next) = _tryTable(lines, i);
      if (table != null) {
        flushParagraph();
        blocks.add(table);
        i = next > i ? next : i + 1;
        continue;
      }
    }

    // ③ 块级公式：独占一行的 `$$…$$`（同一行闭合或跨行到下一个 `$$`）
    //
    // 为什么在块层成块、而不是行内层产出 `display: true` 的 `MdLatex`：
    // 块级公式要**独占一行并居中**，而行内节点只会落在某个段落的行内位置，
    // 渲染层再想把它提升成整块就得回头改页面结构；在块层直接产出一个
    // "只含一个 display 公式的段落"，渲染层看到这个形态就单独铺一块（见 render.dart）。
    // AST 里刻意**不新增**块节点：`MdParagraph([MdLatex(display: true)])` 已经够表达。
    if (_displayMathOpen.hasMatch(line)) {
      final (String? latex, int after) = _readDisplayMath(lines, i);
      if (latex != null) {
        flushParagraph();
        blocks.add(
          MdParagraph(<MdInline>[MdLatex(latex, display: true)]),
        );
        i = after > i ? after : i + 1;
        continue;
      }
    }

    // ④ 分隔线（要在列表之前判：`---` 也能被当成列表标记）
    if (_divider.hasMatch(line)) {
      flushParagraph();
      blocks.add(const MdDivider());
      i++;
      continue;
    }

    // ⑤ 标题
    final Match? heading = _heading.firstMatch(line);
    if (heading != null) {
      flushParagraph();
      final String text =
          (heading.group(2) ?? '').replaceFirst(_headingTail, '').trim();
      blocks.add(MdHeading(heading.group(1)!.length, parseInlines(text)));
      i++;
      continue;
    }

    // ⑥ 引用（连续 `>` 行 + 懒续行，空行结束）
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

    // ⑦ 列表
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

// ───────────────────────── 折叠（T4-1） ─────────────────────────

/// 从 [start]（开始标记行）读一个折叠块。
///
/// 返回 `(折叠块, 下一行下标, 尾标记同行的残留文本)`：
/// - 折叠块为 null = **未配对**（读到文末都没遇到本层的尾标记）：调用方把开始标记
///   原样当段落显示 + 一行灰字，然后**只消费这一行**，后面的内容照常解析——
///   这样"漏写一个 End"不会把后半篇文章整段吞进折叠块（宁可显示原文）；
/// - 残留文本 = 尾标记**同一行** `TreeFoldEnd|>` 之后的字（用户要求不吞内容）。
///
/// ## 嵌套怎么认（为什么必须数层数）
/// 内容里可以再出现开始标记，那么**第一个遇到的尾标记属于内层**。所以扫描时必须
/// 维护一个层数：遇到开始标记 +1、遇到尾标记 −1，**减到 0 的那个才是本层的结束**。
///
/// 第一版没数层数（"遇到第一个尾标记就收"），结果外层把内层的 End 当成自己的结束，
/// 整个嵌套直接塌成一层——`markdown_fold_test` 的嵌套用例当场抓到。
///
/// 内层漏写 End 时：它会被这个计数"吃掉"本层的 End，于是本层也判为未配对，
/// 整段退回原文 + 灰字提示。**这也是刻意的**：宁可显示原文（用户看得见）、
/// 不要靠猜去补一个结束位置（那会静默吞掉/重排用户内容）。
(MdFold?, int, String) _readFold(List<String> lines, int start, int foldDepth) {
  final String title = _foldOpen.firstMatch(lines[start])!.group(1)!.trim();
  final List<String> inner = <String>[];
  int nested = 0;
  int i = start + 1;
  while (i < lines.length) {
    final String line = lines[i];
    final Match? close = _foldClose.firstMatch(line);
    if (close != null) {
      if (nested > 0) {
        nested--;
        inner.add(line);
        i++;
        continue;
      }
      // 本层的结束：内容递归解析（含更深层的折叠，由递归自己配对）。
      return (
        MdFold(
          title: title,
          blocks: _parseBlocks(inner, foldDepth: foldDepth + 1),
          depth: foldDepth,
        ),
        i + 1,
        close.group(1) ?? '',
      );
    }
    if (_foldOpen.hasMatch(line)) nested++;
    inner.add(line);
    i++;
  }
  return (null, start + 1, '');
}

// ───────────────────────── 表格（RENDER M4） ─────────────────────────

/// 行里有没有竖线（表格的入场券：没有竖线就不可能是管道表）。
bool _hasPipe(String line) => line.contains('|');

/// 试着从 [start]（表头行）解析一张表；不是表格就返回 `(null, start)`。
///
/// 判定口径（GFM 的简化版）：
/// 1. 表头行含 `|`；
/// 2. 下一行是**分隔行**（整行只有 `-` `:` `|` 与空白），且列数与表头一致；
/// 3. 数据行一直吃到空行、不含 `|` 的行、或另一个块的开头（围栏 / 标题 / 引用 /
///    分隔线）——GFM 是"表格在空行或另一个块开始时结束"，这里按行首特征提前收住。
(MdTable?, int) _tryTable(List<String> lines, int start) {
  final String head = lines[start];
  if (start + 1 >= lines.length) return (null, start);
  final String delim = lines[start + 1];
  // 分隔行必须自带 `|`：否则 `| a |` + `---` 会被当成单列表格，把原来
  // "标题行下面一条分隔线"（setext 风格 / 分隔线）的既有口径吃掉一半。
  if (!_hasPipe(delim)) return (null, start);

  final List<String> headCells = _splitTableRow(head);
  final List<String> delimCells = _splitTableRow(delim);
  if (headCells.isEmpty || delimCells.length != headCells.length) {
    return (null, start);
  }

  final List<MdTableAlign> aligns = <MdTableAlign>[];
  for (final String cell in delimCells) {
    final String token = cell.trim();
    if (!_tableDelimCell.hasMatch(token)) return (null, start);
    final bool left = token.startsWith(':');
    final bool right = token.endsWith(':');
    aligns.add(
      left && right
          ? MdTableAlign.center
          : right
              ? MdTableAlign.right
              : MdTableAlign.left,
    );
  }

  MdTableCell cell(String text) => MdTableCell(parseInlines(text.trim()));

  final List<MdTableCell> header = <MdTableCell>[
    for (final String text in headCells) cell(text),
  ];
  final int columns = header.length;
  final List<List<MdTableCell>> rows = <List<MdTableCell>>[];

  int i = start + 2;
  while (i < lines.length) {
    final String line = lines[i];
    if (line.trim().isEmpty) break;
    if (!_hasPipe(line)) break; // 不含竖线 ⇒ 表格结束，余下内容回到正文
    // 另一个块的开头：`_divider` 只对纯 `-` 行成立，这里额外挡围栏/标题/引用/列表
    if (_fenceOpen.hasMatch(line) ||
        _heading.hasMatch(line) ||
        _quoteLine.hasMatch(line) ||
        _divider.hasMatch(line) ||
        _listItem.hasMatch(line)) {
      break;
    }
    final List<String> cells = _splitTableRow(line);
    rows.add(<MdTableCell>[
      // 列数取表头：短行补空单元格、长行截断（GFM 也是"多出来的单元格丢弃"）
      for (int c = 0; c < columns; c++) cell(c < cells.length ? cells[c] : ''),
    ]);
    i++;
  }

  return (MdTable(header: header, rows: rows, aligns: aligns), i);
}

/// 把一行切成单元格，`\|` 是单元格里的**字面竖线**。
///
/// 首尾的 `|` 是可选的（`| a | b |` 与 `a | b` 同义），切出来的首尾空壳要丢掉。
///
/// 已知限制：代码段里的竖线（`` `a|b` ``）也会被当成分隔符——GFM 要求这里必须写成
/// `\|`，本实现跟随 GFM，不做"先认代码段再切"的两趟扫描（表格行是热路径，
/// 两趟扫描会把解析成本翻倍，而模型输出里这种写法极少）。
List<String> _splitTableRow(String line) {
  final List<String> cells = <String>[];
  final StringBuffer cell = StringBuffer();
  for (int i = 0; i < line.length; i++) {
    final int c = line.codeUnitAt(i);
    if (c == 0x5C && i + 1 < line.length && line.codeUnitAt(i + 1) == 0x7C) {
      cell.write('|');
      i++;
      continue;
    }
    if (c == 0x7C) {
      cells.add(cell.toString());
      cell.clear();
      continue;
    }
    cell.writeCharCode(c);
  }
  cells.add(cell.toString());

  final String trimmed = line.trim();
  if (cells.length > 1 && cells.first.trim().isEmpty && trimmed.startsWith('|')) {
    cells.removeAt(0);
  }
  if (cells.length > 1 &&
      cells.last.trim().isEmpty &&
      trimmed.endsWith('|') &&
      !trimmed.endsWith(r'\|')) {
    cells.removeLast();
  }
  return cells;
}

// ───────────────────────── 块级公式（RENDER M4） ─────────────────────────

/// 读一段块级公式，返回公式体（不含 `$$`，null = 这一行不是块级公式）与下一行下标。
///
/// 只认两种写法，**都是"整行"口径**：
/// - 独占一行 `$$`，读到出现 `$$` 的那一行为止；
/// - 同一行闭合 `$$…$$`（整行就是这一条）。
///
/// **未闭合一律判"不是块级公式"**（返回 null，由调用方把这一行退回正文）。
///
/// 这里**不能**沿用"未闭合代码块吃到文末"的口径：代码块是显式围栏、读者预期它包住
/// 多行；而 `$$` 只是一个两字符的记号，流式输出被截断、用户手滑、模型少写一半时都会
/// 出现未闭合。吃到文末会把后面所有正文（标题 / 列表 / 链接）一起塞进公式体，
/// 那些正文随后按"公式源码"绘制：既不再解析 Markdown，也不可点，等于正文被吞。
/// 宁可少认一个公式（那两行 `$$` 以纯文本显示，读者仍能看懂），也不能吞掉正文。
///
/// 反例 `$$x$$ 后面还有字` 不算块级公式（行尾还有别的字）：交给正文，行内解析也不会
/// 认 `$$`，所以整行原样显示。
(String?, int) _readDisplayMath(List<String> lines, int start) {
  final String first = lines[start].trim();
  final String rest = first.substring(2);

  if (rest.isEmpty) {
    final StringBuffer body = StringBuffer();
    int i = start + 1;
    while (i < lines.length) {
      final String current = lines[i];
      final int close = current.indexOf(r'$$');
      if (close >= 0) {
        final String tail = current.substring(0, close);
        if (tail.isNotEmpty) {
          if (body.isNotEmpty) body.write('\n');
          body.write(tail);
        }
        i++;
        return (body.toString().trim(), i);
      }
      if (body.isNotEmpty) body.write('\n');
      body.write(current);
      i++;
    }
    // 走到文末都没有闭合的 `$$`：这一行不是块级公式，整段退回正文。
    return (null, start);
  }

  if (rest.length >= 2 && rest.endsWith(r'$$')) {
    return (rest.substring(0, rest.length - 2).trim(), start + 1);
  }
  return (null, start);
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
