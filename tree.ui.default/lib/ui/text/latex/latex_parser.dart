/// 自研公式解析（RENDER M3）：公式源码 → [LatexNode]。
///
/// 单遍、纯函数、**不碰 Widget**：可以在 `build` 之外调用，渲染层按原文记忆化
/// （[parseLatexMemo]）。解析失败一律返回 `null`，由调用方按原文显示 —— 公式是
/// "锦上添花"的排版，遇到没见过的写法宁可退回源代码，也绝不抛异常把整条消息搞没。
///
/// 覆盖范围（用户拍板的首批，见 R-D4）：上下标、希腊字母、分式、根号、求和/积分，
/// 另加一批常用的关系/运算符号与 `\left…\right`。**不支持**的写法（矩阵/多行
/// `\begin{…}`、`\\` 换行、`\color`、`\overbrace` 之类）直接判 `null`。
///
/// 几处与 LaTeX 对齐但看着"少字"的行为：
/// - 数学模式里的空白无意义 ⇒ `a + b` 排出 `a+b`（`\ ` / `\,` 才给细空格）；
/// - `^` / `_` 只吃一个原子：`x^2n` = `x²·n`（不是 `x^(2n)`），要整体请写花括号。
library;

import 'latex_ast.dart';
import 'latex_fallback.dart';

/// 解析一段公式源码（**不含** `$` 定界符）。
///
/// 返回 `null` 的三种情况：
/// - 空串 / 全空白（没有可画的东西）；
/// - 括号不配对（`\frac{a}{b`、`x^{2`、游离的 `}`）；
/// - 有结构但不完整的命令（`\frac{a}`、`\sqrt`、`\left(` 没有配对的 `\right`），
///   以及明确不支持的写法（`\begin{…}`、`\\`）。
///
/// 纯函数：同一份源码永远得到同一棵树（调用方可以放心缓存）。
LatexNode? parseLatex(String source) {
  if (source.trim().isEmpty) return null;
  final _LatexParser parser = _LatexParser(source);
  try {
    final List<LatexNode> nodes = parser.parseRow(group: false);
    if (nodes.isEmpty) return null;
    return nodes.length == 1 ? nodes.single : LatexRow(nodes);
  } on _LatexError {
    return null;
  }
}

/// 按原文记忆化的 [parseLatex]。
///
/// 为什么放在解析层：消息流每帧重建，`LatexView.build` 里都会拿到同一份源码；
/// 树是纯值（不可变、与主题无关），缓存的收益是"滚一屏只解析一次"。
/// 容量上限取 256（一条消息里的公式数足够，超了就整表清掉 —— 公式解析很便宜，
/// 没必要上 LRU）。
LatexNode? parseLatexMemo(String source) {
  final Map<String, LatexNode?> cache = _memo;
  if (cache.containsKey(source)) return cache[source];
  if (cache.length >= _kMemoCapacity) cache.clear();
  final LatexNode? parsed = parseLatex(source);
  cache[source] = parsed;
  return parsed;
}

const int _kMemoCapacity = 256;
final Map<String, LatexNode?> _memo = <String, LatexNode?>{};

/// 嵌套上限（花括号 / `\left`）：超过就判解析失败。正常公式不会超过十几层。
const int _kMaxDepth = 64;

/// 解析中途的"放弃信号"：只在库内流转，[parseLatex] 一律翻成 `null`。
///
/// 用异常而不是逐层返回 `null`：递归下降里出错点很碎，层层判空会把主流程淹掉。
final class _LatexError implements Exception {
  const _LatexError();
}

/// 一次性收集到的上/下标（`_` 与 `^` 的出现顺序无关）。
final class _Scripts {
  const _Scripts({this.sup, this.sub});

  final LatexNode? sup;
  final LatexNode? sub;
}

/// 一个环境名的解析口径（定界符样式 + `&` 的含义）。
///
/// 单独一个值类而不是直接返回 `(LatexEnvFence, bool)` 记录：
/// [parseEnvironment] 里要用两次，具名字段读起来比 `.` `$1` `$2` 清楚。
final class _LatexEnvironmentSpec {
  const _LatexEnvironmentSpec(this.fence, {this.alignAtAmpersand = false});

  final LatexEnvFence fence;
  final bool alignAtAmpersand;
}

/// 递归下降解析器：`pos` 单调前进，全程只扫一遍源码。
final class _LatexParser {
  _LatexParser(this.source);

  final String source;
  int pos = 0;

  /// 当前嵌套深度（`{…}` / `\left…\right` 每进一层 +1）。
  int _depth = 0;

  bool get atEnd => pos >= source.length;

  String get current => source[pos];

  /// 吞掉空白（数学模式里空白不产生任何宽度）。
  void skipSpaces() {
    while (!atEnd) {
      final int c = source.codeUnitAt(pos);
      if (c == 0x20 || c == 0x09 || c == 0x0A || c == 0x0D) {
        pos++;
      } else {
        break;
      }
    }
  }

  /// 读一串节点。
  ///
  /// [group] 为 true 表示"花括号内部"：读到 `}` 收工，读到结尾说明花括号没闭合
  /// （判 [parseLatex] 失败）；为 false 表示顶层：游离的 `}` 同样是错误。
  /// 解析 `\left` 内部时用 [stopAtRight]，遇到 `\right` 就交回上一层。
  List<LatexNode> parseRow({required bool group, bool stopAtRight = false}) {
    // 防御性上限：`{{{{…}}}}` 这种病态输入不至于把栈递归爆掉（爆栈 = 整条消息没了，
    // 判 null 退回原文才是这条链路的正确姿势）。
    _depth++;
    if (_depth > _kMaxDepth) throw const _LatexError();
    try {
      final List<LatexNode> out = <LatexNode>[];
      while (true) {
        skipSpaces();
        if (stopAtRight && _atRightDelimiter) break;
        if (atEnd) {
          if (group || stopAtRight) throw const _LatexError();
          break;
        }
        if (current == '}') {
          if (!group) throw const _LatexError();
          pos++;
          break;
        }

        // `^{14}C` 这类不带基底的写法：基底给一个空文本。
        LatexNode atom;
        if (current == '^' || current == '_') {
          atom = const LatexText('');
        } else {
          atom = parseAtom();
        }

        final _Scripts? scripts = parseScripts();
        if (scripts == null) {
          out.add(atom);
        } else if (atom is LatexBigOperator) {
          // 极限写进算子自己的字段：渲染层要靠它决定"排上下还是排右侧"。
          out.add(LatexBigOperator(
            atom.symbol,
            lower: scripts.sub,
            upper: scripts.sup,
            limits: atom.limits,
          ));
        } else {
          out.add(LatexScript(base: atom, sup: scripts.sup, sub: scripts.sub));
        }
      }
      return out;
    } finally {
      _depth--;
    }
  }

  /// 当前是否站在 `\right` 上。
  ///
  /// 必须判"后面不是字母"：`\rightarrow` 也以前缀 `\right` 开头，直接
  /// `startsWith` 会把箭头当成右定界符，整段公式跟着错位。
  bool get _atRightDelimiter {
    const String tag = r'\right';
    if (!source.startsWith(tag, pos)) return false;
    final int next = pos + tag.length;
    return next >= source.length || !_isAsciiLetter(source.codeUnitAt(next));
  }

  /// 连续收集 `^` / `_`（顺序随意，重复即错误：`x^1^2`）。
  _Scripts? parseScripts() {
    LatexNode? sup;
    LatexNode? sub;
    while (true) {
      skipSpaces();
      if (atEnd) break;
      final String c = current;
      if (c != '^' && c != '_') break;
      pos++;
      final LatexNode arg = parseArgument();
      if (c == '^') {
        if (sup != null) throw const _LatexError();
        sup = arg;
      } else {
        if (sub != null) throw const _LatexError();
        sub = arg;
      }
    }
    if (sup == null && sub == null) return null;
    return _Scripts(sup: sup, sub: sub);
  }

  /// 单个参数：`{…}` 整组，或**紧跟的一个原子**（`x^2` 的 `2`）。
  ///
  /// LaTeX 的口径就是"花括号外的命令/上下标只吃一个记号"，这里照抄，
  /// 免得 `x^2n` 被误读成 `x^{2n}`。
  LatexNode parseArgument() {
    skipSpaces();
    if (atEnd) throw const _LatexError();
    final String c = current;
    if (c == '{') {
      pos++;
      return LatexGroup(parseRow(group: true));
    }
    if (c == '}') throw const _LatexError();
    if (c == '\\') return parseCommand();
    return parseAtom(single: true);
  }

  /// 一个原子：命令 / 花括号组 / 一段普通字符。
  ///
  /// [single] 为 true 时只吃一个字符（参数位用）。
  LatexNode parseAtom({bool single = false}) {
    final String c = current;
    if (c == '\\') return parseCommand();
    if (c == '{') {
      pos++;
      return LatexGroup(parseRow(group: true));
    }
    if (c == '}' || c == '^' || c == '_') throw const _LatexError();

    if (single) {
      // BMP 之外的字符（代理对）要一次吃两个码元，否则会切出半个字符。
      final bool pair = _isHighSurrogate(source.codeUnitAt(pos)) &&
          pos + 1 < source.length &&
          _isLowSurrogate(source.codeUnitAt(pos + 1));
      final String one = pair ? source.substring(pos, pos + 2) : c;
      pos += pair ? 2 : 1;
      return LatexText(one);
    }

    // 普通字符攒成一段：`x+1` 是**一个** LatexText，AST 更小、渲染少一层 Row。
    // 上标/下标/命令/花括号是天然的切点，其余（含 `+ - = ( ) [ ] ,` 与中文）都算了进去。
    final StringBuffer buffer = StringBuffer();
    while (!atEnd) {
      final int cu = source.codeUnitAt(pos);
      if (cu == 0x5C || cu == 0x7B || cu == 0x7D || cu == 0x5E || cu == 0x5F) break;
      if (cu == 0x20 || cu == 0x09 || cu == 0x0A || cu == 0x0D) {
        // 数学模式空白无宽度：跳过（`a + b` 与 `a+b` 排出来一样）。
        pos++;
        continue;
      }
      buffer.writeCharCode(cu);
      pos++;
    }
    return LatexText(buffer.toString());
  }

  /// 反斜杠命令。
  LatexNode parseCommand() {
    pos++; // 吃掉 `\`
    if (atEnd) throw const _LatexError();
    final StringBuffer name = StringBuffer();
    while (!atEnd && _isAsciiLetter(source.codeUnitAt(pos))) {
      name.write(current);
      pos++;
    }

    if (name.isEmpty) {
      // 控制符号（一个非字母字符）：`\{` `\%` `\,` `\\` 这一类。
      final String symbol = current;
      pos++;
      if (_kEscapedChars.contains(symbol)) return LatexText(symbol);
      if (_kThinSpaceCmds.contains(symbol)) return const LatexText('\u2009');
      // `\|` 是**范数双竖线**（`\|x\|` → `‖x‖`），不是转义字符。
      // 放在这里而不是 `_kEscapedChars` 里：那张表是"原样输出这个符号"，
      // 而 `\|` 输出的是另一个字形（双竖线），语义不同。
      if (symbol == '|') return const LatexText('‖');
      if (symbol == '!') return const LatexText('');
      // `\\` 是换行 / 矩阵分隔：不支持（宁可整段回退成原文，也不吃掉换行）。
      throw const _LatexError();
    }

    final String command = name.toString();

    // 1) 大型算子要抢在字形表前面：它们的字形同样来自符号表，但节点类型不同
    //    （极限要排上下还是排右侧，只有算子节点知道）。
    final ({String glyph, bool limits})? big = _kBigOperators[command];
    if (big != null) {
      return LatexBigOperator(big.glyph, limits: big.limits);
    }

    // 2) 字形表（希腊字母 + 常用符号）：直接变成文本。
    final String? glyph = _kGreek[command] ?? _kSymbols[command];
    if (glyph != null) return LatexText(glyph);

    switch (command) {
      case 'frac':
      case 'dfrac':
      case 'tfrac':
        final LatexNode numerator = parseArgument();
        final LatexNode denominator = parseArgument();
        return LatexFraction(numerator: numerator, denominator: denominator);

      case 'sqrt':
        return parseSqrt();

      case 'left':
        return parseLeftRight();

      case 'right':
        // 孤立的 `\right`：没有对应的 `\left`，按不支持处理。
        throw const _LatexError();

      // 3) 直立函数名：按文本排（`\log_2 n` 的下标走通用上下标）。
      case 'log' || 'ln' || 'lg' || 'exp' || 'sin' || 'cos' || 'tan' || 'cot' ||
            'sec' || 'csc' || 'arcsin' || 'arccos' || 'arctan' || 'sinh' ||
            'cosh' || 'tanh' || 'lim' || 'max' || 'min' || 'sup' || 'inf' ||
            'det' || 'gcd' || 'mod' || 'bmod' || 'pmod':
        return LatexText(command);

      // 4b) `\color{red}`：颜色体系在本仓公式里没有接线（`LatexView` 的样式
      //     由调用方的正文样式决定，公式内部不另开一套配色）。**吃掉它的参数、
      //     保留后面的内容**：`\color{red}{x}` 应当显示成 `x`，而不是
      //     `\colorredx` —— 颜色没生效是小事，命令名裸露在公式里才是乱的。
      case 'color' || 'textcolor' || 'colorbox':
        readRawGroup(); // 丢掉颜色名
        return const LatexText('');

      // 4c) `\phantom` / `\hphantom` / `\vphantom`：占位但不显示。
      //     最接近意图的实现是"留空但占宽度"，这里退化成透明文本占位。
      case 'phantom' || 'hphantom' || 'vphantom':
        readRawGroup();
        return const LatexText('');

      // 4) 原样正文：花括号里按字面量收（保留空格，也不再解析上下标）。
      case 'text' || 'mathrm' || 'operatorname' || 'textrm':
        return LatexText(readRawGroup());

      // 5) 环境（矩阵 / 分段函数 / 对齐）：`\begin{pmatrix} … \end{pmatrix}`。
      case 'begin':
        return parseEnvironment();

      case 'end':
        // 孤立的 `\end{…}`：没有对应的 `\begin`，按不支持处理。
        throw const _LatexError();

      // 5a) `\multicolumn{n}{align}{content}`：单元格跨列。
      //
      // 在这里而不只在 `_parseCell` 里处理，是因为 `_parseCell` 内部调的就是
      // `parseLatex` → `parseCommand`。放进命令分支后，**顶层、单元格、
      // 嵌套环境里都能一致识别**；`_parseCell` 里那段只是"在环境语境下
      // 额外兜一层"（顺带处理单元格级失败降级）。
      case 'multicolumn':
        return parseMulticolumn();

      // 5b) 选纸 / 组合数：复用分式的上下两块排版，但不画横线。
      case 'binom' || 'dbinom' || 'tbinom' || 'choose':
        final LatexNode upper = parseArgument();
        final LatexNode lower = parseArgument();
        return LatexBinom(upper: upper, lower: lower);

      // 6) 连续分式：与 `\frac` 同构（本仓分式本来就是"上下两块 + 一条横线"，
      //    没有"只在块级才放大"的口径，所以 cfrac 与 frac 排出来一样）。
      case 'cfrac':
        final LatexNode numerator = parseArgument();
        final LatexNode denominator = parseArgument();
        return LatexFraction(numerator: numerator, denominator: denominator);

      // 7) `\not`：否定前缀，直接吞掉（`\not\equiv` 的 `\equiv` 已能自己排）。
      //
      //    为什么不尝试画组合斜线：`\not` 需要一个"叠在下一个字形上的斜线"，
      //    那是新的排版能力；而它绝大多数时候只是让作者以为自己在写 ≠。
      //    吞掉比让 `\not` 三个字符裸露在公式里更接近阅读意图。
      case 'not':
        return const LatexText('');

      default:
        // 8) **主动修复**：常见但本仓没有专门排版命令，先在
        //    `latex_fallback.dart` 里找一遍（字形别名 / 字体样式 / 重音 / 间距）。
        //    查到 → 按认识的方式排版；查不到 → 才落到下面的未知命令。
        final LatexNode? repaired = _tryFallbackCommand(command);
        if (repaired != null) return repaired;
        // 9) 未知命令：原样显示，绝不吞字。
        return LatexUnknown('\\$command');
    }
  }

  /// 用 [kLatexGlyphAliases] / [kLatexAlphabetCommands] / [kLatexAccentCommands] /
  /// [kLatexSpaceCommands] 修一个"本仓没专门实现、但其实很好修"的命令。  ///
  /// 返回 null = 这张表也救不了，交给调用方产出 `LatexUnknown`。
  ///
  /// **顺序有讲究**：
  /// 1. 间距最先判 —— 它**不吃参数**，若放在字体样式之后，`\quad` 之后的内容
  ///    会被当成它的参数吃掉一半；
  /// 2. 字体样式在重音之前 —— 两者都吃一个参数，但 `\mathbf` 包裹的通常是整体，
  ///    而重音包裹的是单个基底；判反了 `\hat{\mathbf{x}}` 会少一层样式（不影响
  ///    正确性，所以这条只是让嵌套的写法更符合直觉）。
  LatexNode? _tryFallbackCommand(String command) {
    // ⓪ 尺寸 / 样式指令：**什么也不画**。
    //
    // `\big(` / `\displaystyle` 这类只影响排版大小与样式，本仓没有可缩放定界符，
    // 所以"吃掉"就是正确行为。**必须放在最前面**：它们不吃参数、也不产出节点，
    // 一旦落进后面的"未知命令"，屏幕上就会出现 `\big` 这串反斜杠字母。
    if (kLatexSizingCommands.contains(command)) return const LatexText('');

    // ⓪' 框选类：保留内容、不画框。
    //
    // `\boxed{x}` 在真实公式里用来强调结论（例如步长公式整条被框起来）。
    // 本仓不画框（那需要先量内容尺寸再画边框），但**内容必须照常排** ——
    // 让 `\boxed` 三个字裸露比少一个框糟得多。
    if (kLatexBoxCommands.contains(command)) {
      final LatexNode child = parseArgument();
      return child;
    }

    // ① 间距：不吃参数，只占宽度。
    final double? spaceEm = kLatexSpaceCommands[command];
    if (spaceEm != null) return LatexSpace(spaceEm);

    // ② 字形别名：不吃参数，只换字形。
    final String? glyph = kLatexGlyphAliases[command];
    if (glyph != null) return LatexText(glyph);

    // ③ 中缀关系符：字形 + 两侧数学间距。
    final String? relation = latexRelationGlyph(command);
    if (relation != null) {
      return LatexRow(<LatexNode>[
        const LatexSpace(0.28),
        LatexText(relation),
        const LatexSpace(0.28),
      ]);
    }

    // ④ 字体样式：吃一个参数，换字母表/字重。
    final LatexAlphabetCommand? alphabet = kLatexAlphabetCommands[command];
    if (alphabet != null) {
      // `\text` / `\mathrm` 这类走的是"原样正文"语义（保留空格、不再解析），
      // 与上面 switch 里的 `case 'text' ...` 保持同一口径。
      if (alphabet == LatexAlphabetCommand.roman) {
        return LatexText(readRawGroup());
      }
      final LatexNode child = parseArgument();
      return LatexStyled(
        alphabet: switch (alphabet) {
          LatexAlphabetCommand.bold => LatexAlphabet.bold,
          LatexAlphabetCommand.blackboard => LatexAlphabet.blackboard,
          LatexAlphabetCommand.script => LatexAlphabet.script,
          LatexAlphabetCommand.fraktur => LatexAlphabet.fraktur,
          LatexAlphabetCommand.italic => LatexAlphabet.italic,
          LatexAlphabetCommand.sansSerif => LatexAlphabet.sansSerif,
          LatexAlphabetCommand.monospace => LatexAlphabet.monospace,
          LatexAlphabetCommand.roman => LatexAlphabet.roman,
          LatexAlphabetCommand.plain => LatexAlphabet.plain,
        },
        child: child,
      );
    }

    // ⑤ 重音 / 上划线：吃一个参数，标记画在基底上方。
    final LatexAccentCommand? accent = kLatexAccentCommands[command];
    if (accent != null) {
      final LatexNode child = parseArgument();
      return LatexAccent(
        mark: accent.mark,
        child: child,
        stretch: accent.stretch,
      );
    }

    return null;
  }

  // ─────────────────── 环境（矩阵 / cases / aligned）───────────────────

  /// `\begin{name} 行1 \\ 行2 \end{name}`。
  ///
  /// 与其它命令的最大不同：环境体内的 `&` 是**列分隔**、`\\` 是**行分隔**，
  /// 而这两个记号在普通公式里没有词法地位（`&` 不是数学字符，`\\` 原本直接判错）。
  /// 所以这里不能复用 `parseRow` —— 它会把整段当一个水平序列读，`&` 只会变成
  /// 普通文本、`\\` 直接抛错。做法是**先按这两个记号把源码切片**，
  /// 每一片再交给 `parseLatex` 走正常公式解析。
  ///
  /// 切片的难点只有一个：`&` / `\\` 出现在**嵌套结构里**时不是分隔符。
  /// 例如单元格里的分式 `\frac{a&b}{c}` 或子环境。所以扫描时维护花括号深度
  /// `brace` 与子环境计数 `env`，只有**两者都为 0** 时看到的 `&` / `\\` 才算分隔符。
  LatexNode parseEnvironment() {
    final String name = _readRawEnvironmentName();
    final _LatexEnvironmentSpec spec = _specOf(name);

    // **环境自身的参数**（`\begin{array}{cc}` / `\begin{tabular}{c|r}`）要在这里吃掉。
    //
    // 不吃的后果很隐蔽：`{cc}` 会变成第一格的内容，于是
    // `\multicolumn{2}{c}{x}` 与它一起被解析成 `LatexRow[Group(cc), Multicolumn]`，
    // 跨列失效（位置也错）。只有"紧跟在 `\begin{name}` 后面、且 name 是
    // 需要列说明符的环境"才吃，免得把 `\begin{pmatrix}{a}` 这种当成参数。
    if (_takesColumnSpec(name)) {
      skipSpaces();
      if (!atEnd && current == '{') {
        readRawGroup();
      }
    }

    // 行 → 该行各格（每格是节点列表）。
    final List<List<List<LatexNode>>> cells = <List<List<LatexNode>>>[];
    List<List<LatexNode>> row = <List<LatexNode>>[];
    final Set<int> hlines = <int>{};
    final StringBuffer cell = StringBuffer();
    int brace = 0;
    int env = 0;

    void endCell() {
      row.add(_parseCell(cell.toString()));
      cell.clear();
    }

    void endRow() {
      endCell();
      cells.add(row);
      row = <List<LatexNode>>[];
    }

    while (!atEnd) {
      final String c = current;

      // 子环境的开始 / 结束：进出都算"还在嵌套里"，其中的 `&` `\\` 不切。
      if (source.startsWith(r'\begin', pos) && _afterCommandIs(pos + 6, '{')) {
        env++;
        cell.write(r'\begin');
        pos += 6;
        continue;
      }
      if (source.startsWith(r'\end', pos)) {
        // 是本环境的结束符吗？是就收尾返回。
        final StringBuffer probe = StringBuffer();
        int k = pos + 4;
        if (k < source.length && source.codeUnitAt(k) == 0x7B) {
          k++;
          while (k < source.length && source.codeUnitAt(k) != 0x7D) {
            probe.writeCharCode(source.codeUnitAt(k));
            k++;
          }
          if (k < source.length && probe.toString().trim() == name && env == 0) {
            pos = k + 1; // 吃掉 `}`
            if (cell.isNotEmpty || row.isNotEmpty) endRow();
            // 行尾多写一个 `\\` 是常见手误（`a & b \\ \end`）：`endRow()` 已经收走了
            // 真正的最后一行，剩下一个"一格空内容"的全空行 —— 丢掉它，
            // 免得矩阵底部多出一条空白（空白行会让居中算法把整体推偏）。
            while (cells.isNotEmpty &&
                cells.last.length == 1 &&
                cells.last.single.isEmpty) {
              cells.removeLast();
            }
            return LatexEnvironment(
              name: name,
              rows: cells,
              fence: spec.fence,
              alignAtAmpersand: spec.alignAtAmpersand,
              hlines: hlines,
            );
          }
        }
        if (env > 0) env--;
        cell.write(r'\end');
        pos += 4;
        continue;
      }

      if (c == '{' || c == '}') {
        if (c == '{') {
          brace++;
        } else if (brace > 0) {
          brace--;
        }
        cell.write(c);
        pos++;
        continue;
      }

      // `\hline`：在该位置画一条横线（只在最外层环境体里生效）。
      //
      // 它**不是行**、也不是格内容，而是"第 i 条水平缝"上的装饰，
      // 所以单独记进 `hlines` 集合，且**不进 cell 缓冲** ——
      // 若把它写进 cell，格子里就会多出一段 `\hline` 文本。
      if (source.startsWith(r'\hline', pos) &&
          brace == 0 &&
          env == 0 &&
          _afterCommandIs(
            pos + 6,
            '',
            anyOf: <String>['', r'\', '&', '}', '['],
          )) {
        pos += 6;
        // 记在"当前已完成的行数"上：此时 cells 里已有 k 行 ⇒ 线画在第 k 行下方
        // （也就是下一个将要加入的行上方），与 `a \\ \hline b` 的直觉一致。
        hlines.add(cells.length + (row.isEmpty ? 0 : 1));
        continue;
      }

      // `&`：列分隔（只在最外层环境体里生效）。
      if (c == '&' && brace == 0 && env == 0) {
        endCell();
        pos++;
        continue;
      }

      // `\\`：行分隔（只在最外层环境体里生效）。
      if (c == r'\' &&
          pos + 1 < source.length &&
          source.codeUnitAt(pos + 1) == 0x5C &&
          brace == 0 &&
          env == 0) {
        pos += 2;
        // `\\[2pt]` 的可选行距：吃掉，不参与排版。
        if (!atEnd && current == '[') {
          final int close = source.indexOf(']', pos + 1);
          if (close > 0) pos = close + 1;
        }
        endRow();
        continue;
      }

      cell.write(c);
      pos++;
    }

    // `\end{…}` 缺失：整段判失败（宁可回退原文，也不画半个矩阵）。
    throw const _LatexError();
  }

  /// 解析环境名（`\begin` 之后紧跟的 `{…}`）。
  String _readRawEnvironmentName() {
    skipSpaces();
    if (atEnd || current != '{') throw const _LatexError();
    final int close = source.indexOf('}', pos + 1);
    if (close < 0) throw const _LatexError();
    final String name = source.substring(pos + 1, close).trim();
    pos = close + 1;
    if (name.isEmpty) throw const _LatexError();
    return name;
  }

  /// [from] 处跳过空白后是否紧跟字符 [ch]。
  ///
  /// [anyOf] 给"多个可接受的下一个字符"用：`\hline` 后面可能是空白、`\`、`&`、
  /// `}`（结束环境）或源码结尾。传了 [anyOf] 就忽略 [ch]。
  bool _afterCommandIs(
    int from,
    String ch, {
    List<String>? anyOf,
  }) {
    int k = from;
    while (k < source.length) {
      final int c = source.codeUnitAt(k);
      if (c == 0x20 || c == 0x09 || c == 0x0A || c == 0x0D) {
        k++;
        continue;
      }
      final String next = source.substring(k, k + 1);
      if (anyOf != null) {
        return anyOf.contains(next) || anyOf.contains('');
      }
      return next == ch;
    }
    // 走到源码末尾：`\hline` 在环境收尾处（`… \hline \end`）也合法。
    return anyOf != null && anyOf.contains('');
  }

  /// `\multicolumn{2}{c}{x}` → [LatexMulticolumn]（命令名与 `\` 已由调用方吃掉）。
  ///
  /// 三个参数**都是必需**的（LaTeX 就是这么要求的）。前两个按花括号原文读：
  /// 列数是数字、对齐是 `c` / `l` / `r`（可带竖线 `c|l`，本仓不画格内竖线，
  /// 直接忽略竖线部分）。第三个才是内容，走正常公式解析。
  LatexNode parseMulticolumn() {
    final String spanRaw = readRawGroup();
    final String alignRaw = readRawGroup();
    final String bodyRaw = readRawGroup();

    final int? span = int.tryParse(spanRaw.trim());
    if (span == null || span < 1) throw const _LatexError();

    // 对齐参数可能是 `c|l`：只读第一个字符，竖线不管。
    final String key = alignRaw.trim();
    final LatexColumnAlign align = key.startsWith('l')
        ? LatexColumnAlign.left
        : key.startsWith('r')
            ? LatexColumnAlign.right
            : LatexColumnAlign.center;

    final LatexNode? body = parseLatex(bodyRaw.trim());
    return LatexMulticolumn(
      span: span,
      child: body ?? LatexText(bodyRaw.trim()),
      align: align,
    );
  }

  /// 把一格源码解析成节点列表。
  ///
  /// 用**同一个纯函数**递归：格子里完全可以再有分式、角标、甚至嵌套环境。
  /// 解析失败时**不抛**，而是把那格按原文当文本 —— 一格坏了不该让整个矩阵消失。
  ///
  /// `\multicolumn{n}{align}{content}` 在这里识别：它是**单元格级**语法糖，
  /// 不该让 `parseLatex` 的顶层语法去管（在顶层它没有意义）。
  List<LatexNode> _parseCell(String raw) {
    final String text = raw.trim();
    if (text.isEmpty) return const <LatexNode>[];
    final LatexNode? node = parseLatex(text);
    if (node == null) return <LatexNode>[LatexText(text)];
    return <LatexNode>[node];
  }


  /// 这个环境是否**紧跟一个列说明符参数**（`{cc}` / `{c|r}`）。
  ///
  /// 只有 `array` / `tabular` / `tabularx` / `alignedat` 这类环境有它；
  /// `matrix` / `cases` / `aligned` 都没有 —— 对它们多吃一个 `{…}`
  /// 会把真正的第一格内容吃掉（例如 `\begin{pmatrix}{a}`）。
  static bool _takesColumnSpec(String name) =>
      name == 'array' ||
      name == 'tabular' ||
      name == 'tabularx' ||
      name == 'alignedat' ||
      name == 'subarray';

  /// 环境名 → 定界符样式与"`&` 是否是对齐点"。
  ///
  /// 认不出的环境名**不当错误**：按 `matrix` 的样式排版（无定界符、逐格居中）。
  /// 理由与修复表一致 —— 少画一对括号比让整条公式回退成源码更接近阅读意图。
  static _LatexEnvironmentSpec _specOf(String name) {
    switch (name) {
      case 'pmatrix':
        return const _LatexEnvironmentSpec(LatexEnvFence.paren);
      case 'bmatrix':
        return const _LatexEnvironmentSpec(LatexEnvFence.bracket);
      case 'vmatrix':
        return const _LatexEnvironmentSpec(LatexEnvFence.bar);
      case 'Vmatrix':
        return const _LatexEnvironmentSpec(LatexEnvFence.doubleBar);
      case 'cases' || 'dcases':
        return const _LatexEnvironmentSpec(LatexEnvFence.leftBrace);
      case 'aligned' ||
            'align' ||
            'align*' ||
            'split' ||
            'eqnarray' ||
            'gathered':
        return const _LatexEnvironmentSpec(
          LatexEnvFence.none,
          alignAtAmpersand: true,
        );
      case 'matrix' || 'smallmatrix' || 'array' || 'subarray' || 'alignedat':
      default:
        return const _LatexEnvironmentSpec(LatexEnvFence.none);
    }
  }

  /// `\sqrt{x}` / `\sqrt[3]{x}`。
  LatexNode parseSqrt() {
    skipSpaces();
    LatexNode? index;
    if (!atEnd && current == '[') {
      final int close = source.indexOf(']', pos + 1);
      if (close < 0) throw const _LatexError();
      final String raw = source.substring(pos + 1, close);
      pos = close + 1;
      // 根指数本身也是一小段公式（`[n+1]`）：递归用同一个纯函数解析。
      index = parseLatex(raw);
      if (index == null) throw const _LatexError();
    }
    final LatexNode radicand = parseArgument();
    return LatexSqrt(radicand: radicand, index: index);
  }

  /// `\left( … \right)`：括号按内容高度画在两侧。
  ///
  /// `\left.` / `\right.` 是"这一侧不画括号"，收成空串。
  LatexNode parseLeftRight() {
    final String open = readDelimiter();
    final List<LatexNode> children = parseRow(group: false, stopAtRight: true);
    if (!_atRightDelimiter) throw const _LatexError();
    pos += r'\right'.length;
    final String close = readDelimiter();
    return LatexDelimited(open: open, close: close, children: children);
  }

  /// 读 `\left` / `\right` 后面的定界符（`.` 表示不画）。
  String readDelimiter() {
    skipSpaces();
    if (atEnd) throw const _LatexError();
    final String c = current;
    if (c == '\\') {
      // `\{` `\}` `\|` 这类命令形式的定界符。
      pos++;
      if (atEnd) throw const _LatexError();
      final String symbol = current;
      pos++;
      return symbol == '.' ? '' : symbol;
    }
    pos++;
    if (c == '.') return '';
    if ('()[]|/'.contains(c)) return c;
    throw const _LatexError();
  }

  /// 收一对花括号里的**原文**（`\text{…}` 用：保留空格，不再解析）。
  String readRawGroup() {
    skipSpaces();
    if (atEnd || current != '{') throw const _LatexError();
    final int start = pos + 1;
    int depth = 0;
    while (!atEnd) {
      final String c = current;
      if (c == '{') {
        depth++;
      } else if (c == '}') {
        depth--;
        if (depth == 0) {
          final String raw = source.substring(start, pos);
          pos++;
          return raw;
        }
      }
      pos++;
    }
    throw const _LatexError();
  }

  static bool _isAsciiLetter(int c) =>
      (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A);

  static bool _isHighSurrogate(int c) => c >= 0xD800 && c <= 0xDBFF;

  static bool _isLowSurrogate(int c) => c >= 0xDC00 && c <= 0xDFFF;
}

/// 可以直接写出来的转义字符（`\{ \% \$` 等）。
const String _kEscapedChars = r'{}%$#&_';

/// 表示"细空格"的控制符号。
const String _kThinSpaceCmds = ',;: ';

/// 希腊字母（小写 + 常用大写）。
const Map<String, String> _kGreek = <String, String>{
  'alpha': 'α',
  'beta': 'β',
  'gamma': 'γ',
  'delta': 'δ',
  'epsilon': 'ε',
  'varepsilon': 'ϵ',
  'zeta': 'ζ',
  'eta': 'η',
  'theta': 'θ',
  'vartheta': 'ϑ',
  'iota': 'ι',
  'kappa': 'κ',
  'lambda': 'λ',
  'mu': 'μ',
  'nu': 'ν',
  'xi': 'ξ',
  'omicron': 'ο',
  'pi': 'π',
  'varpi': 'ϖ',
  'rho': 'ρ',
  'varrho': 'ϱ',
  'sigma': 'σ',
  'varsigma': 'ς',
  'tau': 'τ',
  'upsilon': 'υ',
  'phi': 'φ',
  'varphi': 'ϕ',
  'chi': 'χ',
  'psi': 'ψ',
  'omega': 'ω',
  'Gamma': 'Γ',
  'Delta': 'Δ',
  'Theta': 'Θ',
  'Lambda': 'Λ',
  'Xi': 'Ξ',
  'Pi': 'Π',
  'Sigma': 'Σ',
  'Upsilon': 'Υ',
  'Phi': 'Φ',
  'Psi': 'Ψ',
  'Omega': 'Ω',
};

/// 大型算子：字形 + "默认把极限排在字形上下吗"。
///
/// `\sum_{i=1}^{n}` 的极限排在字形上下，`\int_a^b` 按惯例排在右侧 —— 这条约定记在
/// 解析结果里（块级渲染时两者都会排成上下，见 `latex_view.dart`）。
const Map<String, ({String glyph, bool limits})> _kBigOperators =
    <String, ({String glyph, bool limits})>{
  'sum': (glyph: '∑', limits: true),
  'prod': (glyph: '∏', limits: true),
  'coprod': (glyph: '∐', limits: true),
  'bigcup': (glyph: '⋃', limits: true),
  'bigcap': (glyph: '⋂', limits: true),
  'int': (glyph: '∫', limits: false),
  'iint': (glyph: '∬', limits: false),
  'iiint': (glyph: '∭', limits: false),
  'oint': (glyph: '∮', limits: false),
};

/// 常用运算 / 关系 / 集合符号。
const Map<String, String> _kSymbols = <String, String>{
  // 二元运算
  'cdot': '·',
  'times': '×',
  'div': '÷',
  'pm': '±',
  'mp': '∓',
  'ast': '∗',
  'star': '⋆',
  'oplus': '⊕',
  'otimes': '⊗',
  'circ': '∘',
  // 点积家族：`\odot` 在真实公式里出现频率很高（逐元素乘、门控相乘都用它）。
  'odot': '⊙',
  'ominus': '⊖',
  'oslash': '⊘',
  'ocirc': '⦾',
  // 关系
  'leq': '≤',
  'le': '≤',
  'geq': '≥',
  'ge': '≥',
  'neq': '≠',
  'ne': '≠',
  'approx': '≈',
  'equiv': '≡',
  'sim': '∼',
  'propto': '∝',
  'll': '≪',
  'gg': '≫',
  // 箭头
  'to': '→',
  'rightarrow': '→',
  'leftarrow': '←',
  'Rightarrow': '⇒',
  'Leftarrow': '⇐',
  'leftrightarrow': '↔',
  'leftrightarrows': '⇆',
  'iff': '⇔',
  // 集合 / 逻辑
  'in': '∈',
  'notin': '∉',
  'subset': '⊂',
  'subseteq': '⊆',
  'supset': '⊃',
  'supseteq': '⊇',
  'cup': '∪',
  'cap': '∩',
  'emptyset': '∅',
  'forall': '∀',
  'exists': '∃',
  'neg': '¬',
  'land': '∧',
  'lor': '∨',
  // 杂项
  'infty': '∞',
  'partial': '∂',
  'nabla': '∇',
  'cdots': '⋯',
  'ldots': '…',
  'dots': '…',
  'vdots': '⋮',
  'degree': '°',
  'prime': '′',
  'angle': '∠',
  'therefore': '∴',
  'because': '∵',
  'hbar': 'ℏ',
  'ell': 'ℓ',
};
