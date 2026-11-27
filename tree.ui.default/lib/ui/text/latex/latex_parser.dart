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
  // 环境（矩阵 / 对齐）没有实现：整段回退成原文，比画出一堆 `\begin` 更像话。
  if (source.contains(r'\begin')) return null;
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
            'det' || 'gcd' || 'mod':
        return LatexText(command);

      // 4) 原样正文：花括号里按字面量收（保留空格，也不再解析上下标）。
      case 'text' || 'mathrm' || 'operatorname' || 'textrm':
        return LatexText(readRawGroup());

      default:
        // 未知命令：原样显示，绝不吞字。
        return LatexUnknown('\\$command');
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
