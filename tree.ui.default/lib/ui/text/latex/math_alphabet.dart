/// **Unicode 数学字母表映射**（`\mathbf` / `\mathbb` / `\mathfrak` 等）。
///
/// ## 为什么用 Unicode 码位而不是打包字体
///
/// 数学字母表在 Unicode 里有专门区段（U+1D400 起：粗体、斜体、手写体、哥特体、
/// 双线体、无衬线、等宽，各 52 个字母 + 数字）。**系统自带的 Cambria Math
/// 完整覆盖这 7 个字母表**（实测其 cmap 有 4649 个码位，7 个字母表代表字符
/// 全部命中；Segoe UI / Times New Roman 一个都不覆盖）。
///
/// 于是本仓不需要打包任何字体文件：只要把字符换成对应码位、并把字体族指向
/// `Cambria Math`，字形就出来了。代价为零（安装包不变大）、许可无风险
/// （Cambria Math 随 Windows 提供，本仓不分发）。
///
/// ## 降级链（永远不把命令名画给用户看）
///
/// 1. 有大写/小写/数字对应码位 → 换成码位；
/// 2. 该字母表在 Unicode 里**故意留空**的码位（`h` 的手写体、`C/H/I/R/Z` 的
///    哥特体等，Unicode 为了兼容旧编码把这些位置留作空洞）→ 退回同形状的
///    符号字符（`ℌ` `ℑ` `ℜ` `ℨ` 这类"字母式符号"块里的现成字形）；
/// 3. 仍没有 → 保留原字符（看上去"没换字体"，但内容正确、不会出现乱码）。
///
/// ## 与 AST 的关系
///
/// 这张表只在**渲染**时用：AST 记录"作者写的是 `\mathbf{x}`"，
/// 换不换字形取决于渲染环境的字体能力。将来若接了真数学字体，只改这里。
library;

import '../latex/latex_ast.dart';

/// 渲染公式时应优先使用的字体族。
///
/// `Cambria Math` 是 Windows 10/11 自带的数学字体，覆盖全部 Unicode 数学字母表
/// 与常用数学符号。指定它不会让**普通正文**换字体（只作用于公式内部的文本）：
/// 公式是"数学排版"，本就该用数学字体。
///
/// 找不到这个字体族时（极老的系统 / 非 Windows 构建）Flutter 会回退到默认字体，
/// 此时数学字母表字符会显示成方框 —— 但**普通字母仍然正常**，
/// 因为 [mathLetterFor] 在没有对应码位时会保留原字符。
const String kMathFontFamily = 'Cambria Math';

/// 一个字母表的码位编排。
///
/// 每个字母表在 Unicode 里通常是**连续 52 个位置**（A-Z 然后 a-z），
/// 但数学字母表有一批"历史空洞"（Unicode 早年把某些字母收在
/// `Letterlike Symbols` 块里，就不在新的数学块里重复编码）。
/// [holes] 记录这些位置对应的替代字形。
class MathAlphabet {
  const MathAlphabet({
    required this.upperStart,
    required this.lowerStart,
    this.digitStart,
    this.holes = const <String, String>{},
  });

  /// 大写 `A` 的码位。
  final int upperStart;

  /// 小写 `a` 的码位。
  final int lowerStart;

  /// 数字 `0` 的码位（null = 该字母表没有数字）。
  final int? digitStart;

  /// Unicode 有意留空的字符 → 现成的替代字形。
  final Map<String, String> holes;

  /// 把一个 ASCII 字母 / 数字映射到该字母表的字形。
  ///
  /// 返回 null = 这个字符不在本字母表范围内（标点、中文、希腊字母…），
  /// 调用方应当**保留原字符**。
  String? map(String ch) {
    final String? hole = holes[ch];
    if (hole != null) return hole;

    final int code = ch.codeUnitAt(0);
    // A-Z
    if (code >= 0x41 && code <= 0x5A) {
      return String.fromCharCode(upperStart + (code - 0x41));
    }
    // a-z
    if (code >= 0x61 && code <= 0x7A) {
      return String.fromCharCode(lowerStart + (code - 0x61));
    }
    // 0-9
    final int? digits = digitStart;
    if (digits != null && code >= 0x30 && code <= 0x39) {
      return String.fromCharCode(digits + (code - 0x30));
    }
    return null;
  }
}

/// 粗体（`\mathbf`）：U+1D400 起，**没有空洞**（全部 52 个字母 + 数字都在）。
///
/// 但真实场景里粗体用 `FontWeight.w700` 更稳：U+1D400 区的粗体字母要求字体
/// 真的带这些码位，而"把字重加粗"在任何字体上都成立、观感也一致。
/// 所以 [mathLetterFor] 对 [LatexAlphabet.bold] 走字重而不是码位 ——
/// 这张表留着是为了完整性（以及将来若要严格排版时可切换）。
const MathAlphabet kMathBold = MathAlphabet(
  upperStart: 0x1D400,
  lowerStart: 0x1D41A,
  digitStart: 0x1D7CE,
);

/// 斜体（`\mathit`）：U+1D434 起。`h` 是空洞（U+210E 的 `ℎ`）。
const MathAlphabet kMathItalic = MathAlphabet(
  upperStart: 0x1D434,
  lowerStart: 0x1D44E,
  holes: <String, String>{'h': 'ℎ'},
);

/// 手写体 / 花体（`\mathcal` / `\mathscr`）：U+1D49C 起。
///
/// Unicode 在这块留了 12 个空洞（早年收在 Letterlike Symbols 里）：
/// `B ℬ` `E ℰ` `F ℱ` `H ℋ` `I ℐ` `L ℒ` `M ℳ` `R ℛ` 与
/// `e ℯ` `g ℊ` `o ℴ`。补齐它们才能让"任意单词"都排得出来。
const MathAlphabet kMathScript = MathAlphabet(
  upperStart: 0x1D49C,
  lowerStart: 0x1D4B6,
  holes: <String, String>{
    'B': 'ℬ',
    'E': 'ℰ',
    'F': 'ℱ',
    'H': 'ℋ',
    'I': 'ℐ',
    'L': 'ℒ',
    'M': 'ℳ',
    'R': 'ℛ',
    'e': 'ℯ',
    'g': 'ℊ',
    'o': 'ℴ',
  },
);

/// 哥特体 / 德文尖角体（`\mathfrak`）：U+1D504 起。
///
/// 空洞最多的一块：`C ℭ` `H ℌ` `I ℑ` `R ℜ` `Z ℨ`。
const MathAlphabet kMathFraktur = MathAlphabet(
  upperStart: 0x1D504,
  lowerStart: 0x1D51E,
  holes: <String, String>{
    'C': 'ℭ',
    'H': 'ℌ',
    'I': 'ℑ',
    'R': 'ℜ',
    'Z': 'ℨ',
  },
);

/// 双线体 / 黑板体（`\mathbb`）：U+1D538 起。
///
/// 空洞：`C ℂ` `H ℍ` `N ℕ` `P ℙ` `Q ℚ` `R ℝ` `Z ℤ`
/// —— 恰好也是真实公式里**最常用的那几个**（`ℝ` `ℕ` `ℤ` `ℚ` `ℂ`）。
const MathAlphabet kMathBlackboard = MathAlphabet(
  upperStart: 0x1D538,
  lowerStart: 0x1D552,
  digitStart: 0x1D7D8,
  holes: <String, String>{
    'C': 'ℂ',
    'H': 'ℍ',
    'N': 'ℕ',
    'P': 'ℙ',
    'Q': 'ℚ',
    'R': 'ℝ',
    'Z': 'ℤ',
  },
);

/// 无衬线（`\mathsf`）：U+1D5A0 起，无空洞。
const MathAlphabet kMathSansSerif = MathAlphabet(
  upperStart: 0x1D5A0,
  lowerStart: 0x1D5BA,
  digitStart: 0x1D7E2,
);

/// 等宽（`\mathtt`）：U+1D670 起，无空洞。
const MathAlphabet kMathMonospace = MathAlphabet(
  upperStart: 0x1D670,
  lowerStart: 0x1D68A,
  digitStart: 0x1D7F6,
);

/// 取某字母表下的字符字形；null = 保留原字符。
///
/// [LatexAlphabet.bold] 与 [LatexAlphabet.roman] **不走码位**：
/// - 粗体用 `FontWeight.w700`（任何字体都成立，观感一致）；
/// - 直立体用 `FontStyle.normal`（数学模式默认斜体，这里只是"取消斜体"）。
///
/// [LatexAlphabet.plain] 也返回 null（= 什么都不换）。
String? mathLetterFor(LatexAlphabet alphabet, String ch) {
  final MathAlphabet? table = switch (alphabet) {
    LatexAlphabet.blackboard => kMathBlackboard,
    LatexAlphabet.script => kMathScript,
    LatexAlphabet.fraktur => kMathFraktur,
    LatexAlphabet.sansSerif => kMathSansSerif,
    LatexAlphabet.monospace => kMathMonospace,
    LatexAlphabet.italic => kMathItalic,
    // 粗体走字重、直立体走 fontStyle、plain 不换 —— 三者都不需要码位。
    LatexAlphabet.bold || LatexAlphabet.roman || LatexAlphabet.plain => null,
  };
  return table?.map(ch);
}

/// 这是不是"数学排版该自己接管"的字符？
///
/// 只对 ASCII 字母与数字换码位：中文、希腊字母、运算符**原样保留** ——
/// 它们本来就该用正文字体排，换码位只会变成别的字形或方框。
bool isMathLetterCandidate(String ch) {
  final int c = ch.codeUnitAt(0);
  return (c >= 0x30 && c <= 0x39) ||
      (c >= 0x41 && c <= 0x5A) ||
      (c >= 0x61 && c <= 0x7A);
}
