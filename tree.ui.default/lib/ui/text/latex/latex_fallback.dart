/// **常见未实现命令的主动修复表**（用户 2026-12-13 拍板：先主动修复常见问题，
/// 仍失败再回退半渲染）。
///
/// ## 为什么值得单独一个文件
///
/// 解析器（`latex_parser.dart`）的 `default` 分支原本一律产出 `LatexUnknown`，
/// 而渲染层把 `LatexUnknown` 当普通文本画、花括号分组又**不画任何符号**
/// （`latex_view.dart` 的 `_LatexComposer`）——于是 `\mathbf{R}^{n}` 在屏幕上
/// 变成 `\mathbfR^{n}`：命令名裸露、花括号消失、整串糊在一起。
///
/// 那不是"按原文显示"，是一段**半渲染乱码**。而实测 52 条常见写法里有 26 条
/// 落在这条路径上。修法有两条：
///
/// 1. **少写这张表**：让 `parseLatex` 见到不认识的就返回 null，整段退回原文。
///    干净，但用户看不到公式了 —— 一个 `\mathbb{R}` 会让整条式子变回源码。
/// 2. **先把"其实很好修"的修掉**（本文件），剩下的才退。
///
/// 拍板走 2。这张表只收**不需要新排版引擎**的命令：
///
/// - **字形别名**：`\lVert`→`‖`、`\cong`→`≅`、`\quad`→显式留白 —— 加一行就行，
///   却占实测退化量的三分之一；
/// - **字体样式**：`\mathbf` / `\mathbb` / `\mathcal` —— 参数照常排，
///   换字体或换字形即可；
/// - **重音**：`\hat` / `\bar` / `\vec` / `\overline` —— 基底照常排，标记画上面；
/// - **分式变体**：`\binom` / `\cfrac` —— 复用现成的分式排版。
///
/// **不收**：`\begin{…}` 环境（矩阵 / cases / aligned）。那要一整套网格排版与列宽
/// 分配，是独立一期的工作量（见 `.self/recon/latex-recon.md` §4 路线 A），
/// 塞进"修复表"里只会让这张表变成一个没有边界的第二解析器。
///
/// ## 与主题无关
///
/// 表里只有"命令 → 结构/字形"的映射，不碰字号、颜色、字体族 —— 于是修复结果与
/// 解析结果一样可以进 `parseLatexMemo` 缓存，换肤不必重解析。
library;

/// **尺寸命令**：只影响括号 / 符号的大小，本仓没有"可缩放定界符"，
/// 所以它们**什么也不画**（吃掉即可）。
///
/// 为什么必须显式收下：`\big(` / `\Big\{` 在真实公式里极常见（矩阵、分段函数、
/// 概率表达式都会用），它们一旦落进"未知命令"，屏幕上就会出现 `\big` 这串
/// 反斜杠字母 —— 那比括号小一号难看得多。
const Set<String> kLatexSizingCommands = <String>{
  'big',
  'Big',
  'bigg',
  'Bigg',
  'bigl',
  'bigr',
  'Bigl',
  'Bigr',
  'biggl',
  'biggr',
  'Biggl',
  'Biggr',
  'middle',
  // 样式切换：不影响内容，只是排版指令。
  'displaystyle',
  'textstyle',
  'scriptstyle',
  'scriptscriptstyle',
  'limits',
  'nolimits',
  // 间距 / 换行微调（本仓已有 `\quad` 一类，这几个是"零宽"的）。
  'left.',
  'right.',
  // 定界符尺寸的别名（`\lbrace` 已在字形表里，这里补"只影响尺寸"的）。
  'bigm',
  'Bigm',
};

/// **框选类**命令：画一个框/底色，本仓不画框，只保留内容。
///
/// `\boxed{x}` → 显示 `x`（不画框）。不画框是刻意的：框需要量内容尺寸再画边框，
/// 而"显示内容"已经满足读者需要；比起让 `\boxed` 三个字裸露在公式里，
/// 少一个框是明显的更优选择。
const Set<String> kLatexBoxCommands = <String>{
  'boxed',
  'fbox',
  'framebox',
  'colorbox',
  'fcolorbox',
};

/// 字形别名：**纯替换**，一个命令换一个可画出来的字符。
///
/// 这是性价比最高的一类：实测退化清单里 `\lVert` / `\cong` / `\perp` /
/// `\parallel` / `\langle` / `\lfloor` 等十余条都属于它，加一行就消失。
const Map<String, String> kLatexGlyphAliases = <String, String>{
  // ── 定界符字形 ──────────────────────────────
  'lVert': '‖',
  'rVert': '‖',
  'Vert': '‖',
  'vert': '|',
  'lvert': '|',
  'rvert': '|',
  'langle': '⟨',
  'rangle': '⟩',
  'lfloor': '⌊',
  'rfloor': '⌋',
  'lceil': '⌈',
  'rceil': '⌉',
  'lbrace': '{',
  'rbrace': '}',
  'lbrack': '[',
  'rbrack': ']',
  'backslash': r'\',
  // ── 关系符 ──────────────────────────────────
  'cong': '≅',
  'ncong': '≇',
  'perp': '⊥',
  'parallel': '∥',
  'nparallel': '∦',
  'simeq': '≃',
  'asymp': '≍',
  'doteq': '≐',
  'models': '⊨',
  'vdash': '⊢',
  'dashv': '⊣',
  'smile': '⌣',
  'frown': '⌢',
  'prec': '≺',
  'succ': '≻',
  'preceq': '≼',
  'succeq': '≽',
  'sqsubset': '⊏',
  'sqsupset': '⊐',
  'sqsubseteq': '⊑',
  'sqsupseteq': '⊒',
  // ── 箭头（补充既有 `_kSymbols` 之外的高频项）──
  'longrightarrow': '⟶',
  'longleftarrow': '⟵',
  'Longrightarrow': '⟹',
  'Longleftarrow': '⟸',
  'longleftrightarrow': '⟷',
  'Longleftrightarrow': '⟺',
  'hookrightarrow': '↪',
  'hookleftarrow': '↩',
  'twoheadrightarrow': '↠',
  'rightsquigarrow': '⇝',
  'leadsto': '⇝',
  'uparrow': '↑',
  'downarrow': '↓',
  'updownarrow': '↕',
  'Uparrow': '⇑',
  'Downarrow': '⇓',
  'nearrow': '↗',
  'searrow': '↘',
  'swarrow': '↙',
  'nwarrow': '↖',
  'mapsto': '↦',
  'longmapsto': '⟼',
  // ── 集合 / 逻辑（补充）──────────────────────
  'setminus': '∖',
  'smallsetminus': '∖',
  'uplus': '⊎',
  'sqcup': '⊔',
  'sqcap': '⊓',
  'amalg': '⨿',
  'bigsqcup': '⨆',
  'therefore': '∴',
  'nexists': '∄',
  'varnothing': '∅',
  'complement': '∁',
  // ── 运算（补充）─────────────────────────────
  'cdotp': '·',
  'ldotp': '·',
  'ltimes': '⋉',
  'rtimes': '⋊',
  'boxplus': '⊞',
  'boxminus': '⊟',
  'boxtimes': '⊠',
  'boxdot': '⊡',
  'bigoplus': '⨁',
  'bigotimes': '⨂',
  'bigodot': '⨀',
  'bigvee': '⋁',
  'bigwedge': '⋀',
  'wedge': '∧',
  'vee': '∨',
  'dagger': '†',
  'ddagger': '‡',
  // ── 杂项 ────────────────────────────────────
  'aleph': 'ℵ',
  'beth': 'ℶ',
  'gimel': 'ℷ',
  'wp': '℘',
  'Re': 'ℜ',
  'Im': 'ℑ',
  'imath': 'ı',
  'jmath': 'ȷ',
  'top': '⊤',
  'bot': '⊥',
  'flat': '♭',
  'natural': '♮',
  'sharp': '♯',
  'checkmark': '✓',
  'triangle': '△',
  'square': '□',
  'blacksquare': '■',
  'diamond': '⋄',
  'bullet': '•',
  'clubsuit': '♣',
  'diamondsuit': '♢',
  'heartsuit': '♡',
  'spadesuit': '♠',
  'S': '§',
  'P': '¶',
  'copyright': '©',
  'pounds': '£',
  'euro': '€',
  'colon': ':',
};

/// 对齐 / 分隔用的"关系符"：中缀命令，两侧应当留出数学间距。
///
/// 与 `kLatexGlyphAliases` 分开，是因为它们**不只是换个字形**：
/// `f\colon A \mapsto B` 若不加间距会排成 `f:A↦B`，读起来像三个基底黏在一起。
const Map<String, String> kLatexRelationGlyphs = <String, String>{
  'mid': '∣',
  'nmid': '∤',
  'coloneqq': '≔',
  'eqqcolon': '≕',
  'coloneq': '≔',
  'dblcolon': '∷',
};

/// 字体样式命令 → 字母表。
///
/// `plain` 是"认识、但本仓没有专门字体"的一档：参数照常排版，只是不加粗 /
/// 不换字形。**放进这张表而不是当未知命令**，是为了让 `\mathit{ABC}` 至少
/// 显示成 `ABC`，而不是 `\mathitABC`。
const Map<String, LatexAlphabetCommand> kLatexAlphabetCommands =
    <String, LatexAlphabetCommand>{
  'mathbf': LatexAlphabetCommand.bold,
  'boldsymbol': LatexAlphabetCommand.bold,
  'bm': LatexAlphabetCommand.bold,
  'mathbfit': LatexAlphabetCommand.bold,
  'mathrm': LatexAlphabetCommand.roman,
  'textrm': LatexAlphabetCommand.roman,
  'text': LatexAlphabetCommand.roman,
  'operatorname': LatexAlphabetCommand.roman,
  'mathup': LatexAlphabetCommand.roman,
  'mathbb': LatexAlphabetCommand.blackboard,
  'mathbbm': LatexAlphabetCommand.blackboard,
  'mathcal': LatexAlphabetCommand.script,
  'mathscr': LatexAlphabetCommand.script,
  'mathfrak': LatexAlphabetCommand.fraktur,
  'mathit': LatexAlphabetCommand.italic,
  'mathsf': LatexAlphabetCommand.sansSerif,
  'mathtt': LatexAlphabetCommand.monospace,
  'mathnormal': LatexAlphabetCommand.plain,
  'textnormal': LatexAlphabetCommand.plain,
  'textit': LatexAlphabetCommand.italic,
  'textbf': LatexAlphabetCommand.bold,
  'textsf': LatexAlphabetCommand.sansSerif,
  'texttt': LatexAlphabetCommand.monospace,
};

/// 字体样式命令的分类（与 `latex_ast.dart` 的 [LatexAlphabet] 一一对应）。
///
/// 为什么不直接 import `LatexAlphabet`：这张表要能被"只看命令 → 结构"的地方复用
/// （例如 `render_syntax.dart` 生成负面清单时的自查），保持它对渲染层零依赖。
enum LatexAlphabetCommand {
  bold,
  roman,
  blackboard,
  script,
  fraktur,
  italic,
  sansSerif,
  monospace,
  plain,
}

/// 重音 / 上划线命令 → (标记字形, 是否横跨基底宽度)。
const Map<String, LatexAccentCommand> kLatexAccentCommands =
    <String, LatexAccentCommand>{
  'hat': LatexAccentCommand('^', stretch: false),
  'widehat': LatexAccentCommand('^', stretch: true),
  'bar': LatexAccentCommand('‾', stretch: false),
  'overline': LatexAccentCommand('‾', stretch: true),
  'underline': LatexAccentCommand('_', stretch: true),
  'vec': LatexAccentCommand('→', stretch: false),
  'overrightarrow': LatexAccentCommand('→', stretch: true),
  'overleftarrow': LatexAccentCommand('←', stretch: true),
  'dot': LatexAccentCommand('˙', stretch: false),
  'ddot': LatexAccentCommand('¨', stretch: false),
  'dddot': LatexAccentCommand('⃛', stretch: false),
  'tilde': LatexAccentCommand('~', stretch: false),
  'widetilde': LatexAccentCommand('~', stretch: true),
  'acute': LatexAccentCommand('´', stretch: false),
  'grave': LatexAccentCommand('`', stretch: false),
  'breve': LatexAccentCommand('˘', stretch: false),
  'check': LatexAccentCommand('ˇ', stretch: false),
  'mathring': LatexAccentCommand('˚', stretch: false),
  'overbrace': LatexAccentCommand('⏞', stretch: true),
  'underbrace': LatexAccentCommand('⏟', stretch: true),
};

/// 一个重音命令的排版口径。
final class LatexAccentCommand {
  const LatexAccentCommand(this.mark, {required this.stretch});

  /// 标记字形。
  final String mark;

  /// 是否横跨整个基底宽度。
  final bool stretch;
}

/// 间距命令 → 以 em 为单位的宽度。
///
/// 数学模式里普通空格不占宽度（`latex_parser.dart` 的 `skipSpaces`），
/// 所以这些命令必须给出**显式**宽度，否则 `a \quad b` 会排成 `ab`。
const Map<String, double> kLatexSpaceCommands = <String, double>{
  'quad': 1.0,
  'qquad': 2.0,
  'thinspace': 1 / 6,
  'medspace': 2 / 9,
  'thickspace': 5 / 18,
  'negthinspace': -1 / 6,
  'enspace': 0.5,
  'space': 1 / 3,
};

/// 字形别名里"应当作为中缀关系符"的那一小撮。
///
/// 判断方式：查 [kLatexRelationGlyphs] 而不是再维护一份命令名列表 ——
/// 两份列表迟早会漂。
String? latexRelationGlyph(String command) => kLatexRelationGlyphs[command];
