/// **UI 渲染能力的唯一真源**（用户 2026-12-12：UI 留接口，别把语法硬编码进
/// `tree.agent`）。
///
/// 为什么要单独一个文件：模型写 Markdown / LaTeX 时该知道"这台机器上的界面到底
/// 认哪些写法"，而这份能力**只在 UI 插件里存在**（`block_parser` / `inline_parser`
/// / `latex_parser` / `code_highlight`）。把它抄进 agent 的提示词代码就是硬编码
/// ——渲染器一改，提示词就骗模型。所以这里做两件事：
///
/// 1. **从源码里的类型与常量推导**出 [UiRenderSyntax]（不手写第二份语法表）；
/// 2. 由 [writeToDataRoot] 写到 `<数据根>/config/ui_render_syntax.json`，
///    `tree.agent` 拼系统提示词时读它（见 `plugins/tree.agent/lib/src/agent/
///    ui_syntax_prompt.dart`）。
///
/// **完整性由编译器保证**：下面两个 `switch` 对 `MdBlock` / `MdInline` 穷举且不带
/// `default` —— AST 新增一个节点类型，这里不登记就**编译不过**（比"忘了更新文档"
/// 强得多）。LaTeX 侧同理用 `LatexNode` 穷举。
///
/// 契约版本：[kUiRenderSyntaxVersion]。字段只增不改；破坏性变更换新文件或升版本号
/// （agent 侧读到不认识的版本时按"未声明"处理，不猜）。
library;

import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../services/code_highlight.dart';
import '../text/latex/latex_ast.dart';
import '../text/markdown/ast.dart';

/// 契约版本（agent 侧按它判断能不能读）。
///
/// - 1：首版（2026-12-12）。
const int kUiRenderSyntaxVersion = 1;

/// 数据根里的文件名（`<数据根>/config/ui_render_syntax.json`）。
const String kUiRenderSyntaxFile = 'ui_render_syntax.json';

/// 一条"支持的写法"。
///
/// [syntax] 是给模型看的**可抄的写法**（`**粗体**`），[meaning] 是它排成什么样。
/// 不写"优先级 / 边界细节"这类只在实现里成立的规则——模型要的是"能不能这么写"。
class RenderSyntaxItem {
  const RenderSyntaxItem(this.syntax, this.meaning);

  /// 可抄的写法示例。
  final String syntax;

  /// 排出来的样子（一句话）。
  final String meaning;

  Map<String, dynamic> toJson() => <String, dynamic>{
    'syntax': syntax,
    'meaning': meaning,
  };
}

/// UI 当前支持的渲染能力（**整份**，序列化后就是给 agent 的契约）。
class UiRenderSyntax {
  const UiRenderSyntax({
    required this.pluginId,
    required this.pluginVersion,
    required this.updatedAt,
    required this.blocks,
    required this.inlines,
    required this.latex,
    required this.latexUnsupported,
    required this.codeLanguages,
    required this.notes,
  });

  /// 申报方（写这份清单的 UI 插件 id）。
  final String pluginId;

  /// 申报方版本（渲染器变了 ⇒ 版本变了 ⇒ agent 侧可据此判断"清单是不是新的"）。
  final String pluginVersion;

  /// 写入时刻（ISO-8601，本机时区）。
  final String updatedAt;

  /// 块级写法。
  final List<RenderSyntaxItem> blocks;

  /// 行内写法。
  final List<RenderSyntaxItem> inlines;

  /// LaTeX 支持的写法。
  final List<RenderSyntaxItem> latex;

  /// **明确不支持**的写法（写出来能让模型少试错；这是"负面清单"不是"待办"）。
  final List<String> latexUnsupported;

  /// 代码块语言标识（围栏后面写这些词才有着色；不写也能排，只是纯文本样式）。
  final List<String> codeLanguages;

  /// 补充说明（1~3 条，只写会改变模型写法的事）。
  final List<String> notes;

  Map<String, dynamic> toJson() => <String, dynamic>{
    'version': kUiRenderSyntaxVersion,
    'plugin_id': pluginId,
    'plugin_version': pluginVersion,
    'updated_at': updatedAt,
    'blocks': blocks.map((RenderSyntaxItem i) => i.toJson()).toList(),
    'inlines': inlines.map((RenderSyntaxItem i) => i.toJson()).toList(),
    'latex': latex.map((RenderSyntaxItem i) => i.toJson()).toList(),
    'latex_unsupported': latexUnsupported,
    'code_languages': codeLanguages,
    'notes': notes,
  };

  String encode() =>
      '${const JsonEncoder.withIndent('  ').convert(toJson())}\n';
}

/// `MdBlock` 的**每一个**子类型都必须在这里出现（`switch` 穷举，新增类型编译不过）。
///
/// 返回 null = 这个块类型不面向模型（例如 [MdParagraph] 是兜底形态，没有"写法"）。
List<RenderSyntaxItem> _blockItems() {
  final List<RenderSyntaxItem> out = <RenderSyntaxItem>[];

  // 穷举校验：这个函数只用来"让编译器盯着"，结果不参与输出。
  // 新增 MdBlock 子类型时它会报 switch 不完整。
  void assertCovered(MdBlock block) {
    switch (block) {
      case MdParagraph():
      case MdHeading():
      case MdCodeBlock():
      case MdQuote():
      case MdList():
      case MdTable():
      case MdDivider():
      case MdFold():
      case MdFoldNote():
        return;
    }
  }

  assertCovered(const MdParagraph(<MdInline>[]));

  out
    ..add(const RenderSyntaxItem('# 标题', '一到六级标题；`#` 后要有空格，`#hashtag` 不算'))
    ..add(const RenderSyntaxItem('```dart … ```', '围栏代码块：带语言标签、语法高亮、可复制；'
        '语言标签见 code_languages'))
    ..add(const RenderSyntaxItem('> 引用', '引用块：左侧竖线 + 弱化色'))
    ..add(const RenderSyntaxItem('- 项 / 1. 项', '无序 / 有序列表；可嵌套（项内续行、'
        '项内再起列表都行）'))
    ..add(const RenderSyntaxItem('| 表头 | 表头 |\\n|---|---|\\n| 格 | 格 |',
        '表格：`:` 控制对齐（`:---` 左 / `:---:` 中 / `---:` 右），可横向滚动'))
    ..add(const RenderSyntaxItem('---', '分隔线（`***` / `___` 同效）'))
    ..add(const RenderSyntaxItem('\$\$ … \$\$', '块级公式：独占一行、居中'))
    ..add(const RenderSyntaxItem('```html … ```', 'HTML 子集：```` ```html ```` 围栏（或正文里'
        '独立的 HTML 块）按白名单渲染成真实排版；白名单外标签 / `<script>` 等危险标签'
        '整块显示源码。不执行脚本、不加载远程资源'))
    ..add(const RenderSyntaxItem('```mermaid\\ngraph TD\\n A --> B\\n```',
        '流程图：只认 `graph`/`flowchart` 的 TD/TB/LR/RL 子集（`A[矩形]` / `B(圆角)` / '
        '`C{菱形}`、`A -->|标签| B`）；其余 mermaid 语法（时序图 / 类图 / subgraph）'
        '整块显示源码'))
    ..add(const RenderSyntaxItem(
        '<|TreeFoldStart|> 标题\\n被折叠的内容\\n<|/TreeFoldEnd|>',
        '折叠块：标记后可跟**同行标题**（可省略，省略时显示「展开详情」）；标记必须行首'
        '（前导空白允许），内容可以是任意 markdown 块、可再嵌套；标题右侧显示块数，'
        '点击标题展开 / 收起（**默认收起**）。大小写敏感；'
        '未配对或顺序错误时标记会原样显示并给一行灰字说明（**不会吞掉你的内容**）'))
    ..add(const RenderSyntaxItem('空行分段', '普通段落；行内换行不保留（要换行请分段或用列表）'));
  return out;
}

/// `MdInline` 的**每一个**子类型都必须在这里出现（同上，穷举）。
List<RenderSyntaxItem> _inlineItems() {
  final List<RenderSyntaxItem> out = <RenderSyntaxItem>[];

  void assertCovered(MdInline inline) {
    switch (inline) {
      case MdText():
      case MdCodeSpan():
      case MdStrong():
      case MdEm():
      case MdDel():
      case MdLink():
      case MdEmbed():
      case MdLatex():
        return;
    }
  }

  assertCovered(const MdText(''));

  out
    ..add(const RenderSyntaxItem('`代码`', '行内代码：等宽 + 浅底，可框选'))
    ..add(const RenderSyntaxItem('**粗体** / __粗体__', '粗体'))
    ..add(const RenderSyntaxItem('*斜体* / _斜体_', '斜体；词内下划线不生效（`file_name` 不会被当斜体）'))
    ..add(const RenderSyntaxItem('~~删除线~~', '删除线'))
    ..add(const RenderSyntaxItem('[文字](docs/a.md)', '工作区相对路径可点开右侧文件；'
        '`http(s)` 外链与 `#锚点` 不响应点击，按普通文本显示'))
    ..add(const RenderSyntaxItem('[](docs/a.md)', '**内嵌文件卡**（方括号留空才是卡片）：'
        '类型图标 + 文件名 + 大小/种类，点击在右栏打开'))
    ..add(const RenderSyntaxItem('![](a.png)', '**内嵌预览**：图片出缩略图、视频出封面 + 播放角标'
        '（不内嵌播放）、音频出时长；非媒体文件退回文件卡；`http(s)` 外链只显示 alt 文本'))
    ..add(const RenderSyntaxItem('\$x^2\$', '行内公式；判定保守：`\$HOME`、`\$1`、`echo \$x\$y` '
        '不会被当成公式'));
  return out;
}

/// `LatexNode` 的每一个子类型都必须在这里出现（穷举）。
List<RenderSyntaxItem> _latexItems() {
  final List<RenderSyntaxItem> out = <RenderSyntaxItem>[];

  void assertCovered(LatexNode node) {
    switch (node) {
      case LatexText():
      case LatexRow():
      case LatexGroup():
      case LatexScript():
      case LatexFraction():
      case LatexSqrt():
      case LatexBigOperator():
      case LatexDelimited():
      case LatexSpace():
      case LatexStyled():
      case LatexAccent():
      case LatexBinom():
      case LatexEnvironment():
      case LatexMulticolumn():
      case LatexUnknown():
        return;
    }
  }

  assertCovered(const LatexText(''));

  out
    ..add(const RenderSyntaxItem(r'x^2 / a_1', '上下标（只吃一个原子：`x^2n` = x²·n，'
        r'要整体请写花括号 `x^{2n}`）'))
    ..add(const RenderSyntaxItem(r'\frac{a}{b}', r'分式（`\dfrac` / `\tfrac` / `\cfrac` 同效）'))
    ..add(const RenderSyntaxItem(r'\binom{n}{k}', '选纸 / 组合数（上下两个参数，外面一对圆括号）'))
    ..add(const RenderSyntaxItem(r'\sqrt{x} / \sqrt[3]{x}', '根号（可带根指数）'))
    ..add(const RenderSyntaxItem(r'\left( … \right)', '自动适配高度的括号（必须成对）'))
    ..add(const RenderSyntaxItem(r'\sum_{i=1}^{n} / \int_a^b', r'大算子：`\sum` `\prod` `\int` '
        r'`\oint` 等，上下限自动排布'))
    ..add(const RenderSyntaxItem(r'\mathbf{x} / \mathbb{R} / \mathcal{L}',
        r'字体样式：**粗体** / 黑板体（`R`→`ℝ`）/ 花体（`L`→`ℒ`）/ 哥特体（`A`→`𝔄`）/ '
        r'斜体（`x`→`𝑥`）/ 无衬线 / 等宽；整套 6 个字母表都能排'))
    ..add(const RenderSyntaxItem(r'\hat{x} / \vec{v} / \overline{AB}',
        r'重音与上划线：`\hat` `\bar` `\vec` `\dot` `\tilde` `\overline` `\underbrace` 等'))
    ..add(const RenderSyntaxItem(r'\quad / \qquad', '显式留白（数学模式里的普通空格不占宽度）'))
    ..add(const RenderSyntaxItem(r'\odot / \oplus / \otimes',
        '点积 / 直和 / 张量积等运算符号'))
    ..add(const RenderSyntaxItem(r'\big( / \Big\{ / \boxed{x}',
        r'尺寸命令（`\big` `\Big` 等）只影响大小、不画多余字符；'
        r'`\boxed` 保留内容但不画框'))
    ..add(const RenderSyntaxItem(
        r'\begin{pmatrix} a & b \\ c & d \end{pmatrix}',
        '矩阵 / 分段函数 / 对齐：`pmatrix` `bmatrix` `vmatrix` `Vmatrix` `matrix` '
        '（`&` 分列、`\\\\` 分行）；`cases` 左花括号、`aligned` 按 `&` 对齐；'
        '没有 `\\end` 会整段回退成源码'))
    ..add(const RenderSyntaxItem(r'\hline', '环境里的横线：`\\hline` 画在它所在位置'))
    ..add(const RenderSyntaxItem(r'\multicolumn{2}{c}{x}',
        '环境里跨列：第一个参数是跨几列、第二个是对齐（`c`/`l`/`r`）、第三个是内容'))
    ..add(const RenderSyntaxItem(r'\alpha \beta \pi \Omega …', '希腊字母'))
    ..add(const RenderSyntaxItem(r'\leq \geq \neq \approx \to \in \cup \infty …',
        r'常用运算 / 关系 / 箭头 / 集合符号（含 `\cong` `\perp` `\parallel` `\mapsto` '
        r'`\lVert` `\langle` `\lfloor` 等）'))
    ..add(const RenderSyntaxItem(r'\text{中文}', '公式里的正体文字（保留空格）'))
    ..add(const RenderSyntaxItem(r'\log \sin \lim \max …', '直立函数名'));
  return out;
}

/// 组装当前 UI 的完整能力清单。
///
/// [pluginId] / [pluginVersion] / [now] 由调用方给（本文件不读环境、不取时钟，
/// 便于单测拿到确定性结果）。
UiRenderSyntax currentRenderSyntax({
  required String pluginId,
  required String pluginVersion,
  required DateTime now,
}) {
  return UiRenderSyntax(
    pluginId: pluginId,
    pluginVersion: pluginVersion,
    updatedAt: now.toIso8601String(),
    blocks: _blockItems(),
    inlines: _inlineItems(),
    latex: _latexItems(),
    latexUnsupported: const <String>[
      // 硬失败：整段回退成源码（`parseLatex` 返回 null）。
      r'\begin{…} 缺 \end{…}——整段回退成源码（成对的环境已支持，见上方矩阵条目）',
      r'环境里的竖线分隔（{c|c} 的 `|`）——不生效，只影响列宽不影响画线',
      // 认识但**不生效**：参数照常排版，只是效果没做（命令名不会裸露）。
      //
      // 为什么必须写准：2026-12-13 之前这里写的是"按原文显示"，而实际行为是
      // `\color` 之类让屏幕出现 `\colorredx` 这种半渲染乱码。现在这些命令要么
      // 进了修复表、要么明确吞掉参数，**不会再出现命令名裸露**。
      r'\color / \textcolor——颜色不生效（参数被吃掉，字形照常排）',
      // 2026-12-13 起 HTML 有了白名单渲染（见 blocks 里的 ```html 条目），这句改准：
      // 能渲染的是"白名单内的标签"，白名单外仍然按原文显示。
      '白名单外的 HTML 标签——整块按原文显示，不渲染',
      '`<script>` / `<style>` / `<iframe>` 等危险标签——整块按原文显示，绝不执行',
      '网络图片与链接——远程资源一律不加载',
      '任务列表 `- [ ]`——按普通列表项显示（没有勾选框）',
      '脚注——按原文显示',
    ],
    codeLanguages: kHighlightLanguageIds,
    notes: const <String>[
      '行内换行不保留：要换行请分段或用列表。',
      '公式里**没见过的命令**只显示命令名（不带反斜杠），不会把反斜杠源码画到屏幕上；'
      '写成上面列出的样子最稳。',
      '代码块不写语言标签也能排（纯文本样式），写了才有高亮。',
    ],
  );
}

/// 写到 `<数据根>/config/ui_render_syntax.json`（原子写）。
///
/// **只有内容真的变了才写**：每次启动都动文件会让 `tree.agent` 的"文件指纹"
/// 天天变，白白让提示词快照重建（前缀缓存一次性作废）。
///
/// 返回 true = 真写了；false = 内容相同跳过 / 数据根为空（未接线，不猜路径）。
Future<bool> writeRenderSyntaxFile({
  required String dataRoot,
  required UiRenderSyntax syntax,
}) async {
  final String root = dataRoot.trim();
  if (root.isEmpty) return false; // 未接线：不猜路径
  final File file = File(p.join(root, 'config', kUiRenderSyntaxFile));
  final String content = syntax.encode();
  try {
    final String? existing =
        await file.exists() ? await file.readAsString() : null;
    if (existing == content) return false;
    await file.parent.create(recursive: true);
    // 原子写：先写临时文件再改名，避免 agent 读到半份 JSON。
    final File temp = File('${file.path}.tmp');
    await temp.writeAsString(content, flush: true);
    await temp.rename(file.path);
    return true;
  } catch (error) {
    // 写不进去不该影响界面启动：agent 侧读到旧文件（或没有文件）会走兜底。
    stderr.writeln('[render-syntax] 写 $kUiRenderSyntaxFile 失败（已忽略）：$error');
    return false;
  }
}
