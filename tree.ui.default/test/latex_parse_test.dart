import 'package:flutter_test/flutter_test.dart';

import 'package:tree_ui_default/ui/text/latex/latex_ast.dart';
import 'package:tree_ui_default/ui/text/latex/latex_parser.dart';

/// 语法树里是否还含"未知命令"节点。
///
/// 2026-12-13 起这个断言的方向变了：常见命令（字体 / 重音 / 选纸 / 符号 / 间距）
/// 都进了 `latex_fallback.dart` 的修复表，**认识的命令永不裸露命令名** ——
/// 所以"结果里还有 LatexUnknown"就是"屏幕上会出现半渲染乱码"。
bool containsUnknown(LatexNode node) => switch (node) {
  LatexUnknown() => true,
  LatexRow(:final List<LatexNode> children) ||
  LatexGroup(:final List<LatexNode> children) ||
  LatexDelimited(:final List<LatexNode> children) => children.any(containsUnknown),
  LatexScript(
    :final LatexNode base,
    :final LatexNode? sup,
    :final LatexNode? sub,
  ) =>
    containsUnknown(base) ||
        (sup != null && containsUnknown(sup)) ||
        (sub != null && containsUnknown(sub)),
  LatexFraction(:final LatexNode numerator, :final LatexNode denominator) =>
    containsUnknown(numerator) || containsUnknown(denominator),
  LatexSqrt(:final LatexNode radicand, :final LatexNode? index) =>
    containsUnknown(radicand) || (index != null && containsUnknown(index)),
  LatexBigOperator(:final LatexNode? lower, :final LatexNode? upper) =>
    (lower != null && containsUnknown(lower)) ||
        (upper != null && containsUnknown(upper)),
  LatexBinom(:final LatexNode upper, :final LatexNode lower) =>
    containsUnknown(upper) || containsUnknown(lower),
  LatexEnvironment(:final List<List<List<LatexNode>>> rows) => rows.any(
    (List<List<LatexNode>> r) =>
        r.any((List<LatexNode> cell) => cell.any(containsUnknown)),
  ),
  LatexMulticolumn(:final LatexNode child) => containsUnknown(child),
  LatexStyled(:final LatexNode child) => containsUnknown(child),
  LatexAccent(:final LatexNode child) => containsUnknown(child),
  LatexText() || LatexSpace() => false,
};

/// 自研公式解析的口径（RENDER M3，用户拍板 R-D4 的首批语法）。
///
/// 这里只测**纯函数**：AST 结构与"解析不了就返回 null"。
/// 排版形态（尺寸 / 居中 / 角标更小）在 `latex_layout_test.dart` 里按 widget 断言。
void main() {
  /// 取顶层序列的第 [index] 个子节点（顶层多节点会被包成 [LatexRow]）。
  LatexNode childOf(LatexNode? node, int index) {
    if (node is LatexRow) return node.children[index];
    expect(index, 0, reason: '单节点结果不能取第 $index 个');
    return node!;
  }

  group('上下标', () {
    test(r'x^2：基底 + 上标', () {
      final LatexNode node = parseLatex('x^2')!;
      expect(node, isA<LatexScript>());
      final LatexScript script = node as LatexScript;
      expect((script.base as LatexText).text, 'x');
      expect((script.sup! as LatexText).text, '2');
      expect(script.sub, isNull);
      expect(script.hasScripts, isTrue);
    });

    test(r'a_1：只有下标', () {
      final LatexScript script = parseLatex('a_1')! as LatexScript;
      expect((script.base as LatexText).text, 'a');
      expect((script.sub! as LatexText).text, '1');
      expect(script.sup, isNull);
    });

    test(r'x^{n+1}：花括号组整体当指数（一个节点，不是三个）', () {
      final LatexScript script = parseLatex(r'x^{n+1}')! as LatexScript;
      expect(script.sup, isA<LatexGroup>());
      final LatexGroup group = script.sup! as LatexGroup;
      expect(group.children, hasLength(1));
      expect((group.children.single as LatexText).text, 'n+1');
    });

    test(r'a_{ij}', () {
      final LatexScript script = parseLatex(r'a_{ij}')! as LatexScript;
      final LatexGroup group = script.sub! as LatexGroup;
      expect((group.children.single as LatexText).text, 'ij');
    });

    test(r'x_i^2：上下标同体（同一次挂载，不分两个节点）', () {
      final LatexNode node = parseLatex('x_i^2')!;
      expect(node, isA<LatexScript>());
      final LatexScript script = node as LatexScript;
      expect(script.sup, isNotNull);
      expect(script.sub, isNotNull);
      expect((script.sub! as LatexText).text, 'i');
      expect((script.sup! as LatexText).text, '2');
    });

    test(r'x^2n：`^` 只吃一个原子，后面的 n 是同级节点', () {
      final LatexNode node = parseLatex('x^2n')!;
      expect(node, isA<LatexRow>(), reason: 'x^2 与 n 是两个并排节点');
      expect((childOf(node, 0) as LatexScript).sup, isA<LatexText>());
      expect((childOf(node, 1) as LatexText).text, 'n');
    });

    test(r'嵌套角标 x^{2^{n}}', () {
      final LatexScript outer = parseLatex(r'x^{2^{n}}')! as LatexScript;
      final LatexGroup group = outer.sup! as LatexGroup;
      final LatexScript inner = group.children.single as LatexScript;
      expect((inner.base as LatexText).text, '2');
      expect(inner.sup, isA<LatexGroup>());
    });
  });

  group('希腊字母', () {
    test('常用小写', () {
      const Map<String, String> cases = <String, String>{
        r'\alpha': 'α',
        r'\beta': 'β',
        r'\gamma': 'γ',
        r'\theta': 'θ',
        r'\lambda': 'λ',
        r'\mu': 'μ',
        r'\pi': 'π',
        r'\sigma': 'σ',
        r'\phi': 'φ',
        r'\omega': 'ω',
      };
      cases.forEach((String source, String glyph) {
        final LatexNode? node = parseLatex(source);
        expect(node, isA<LatexText>(), reason: source);
        expect((node! as LatexText).text, glyph, reason: source);
      });
    });

    test('常用大写', () {
      const Map<String, String> cases = <String, String>{
        r'\Delta': 'Δ',
        r'\Sigma': 'Σ',
        r'\Omega': 'Ω',
        r'\Theta': 'Θ',
        r'\Lambda': 'Λ',
      };
      cases.forEach((String source, String glyph) {
        expect((parseLatex(source)! as LatexText).text, glyph, reason: source);
      });
    });

    test(r'公式里的希腊字母不会被吞：\alpha+\beta 是三个节点', () {
      final LatexNode node = parseLatex(r'\alpha+\beta')!;
      expect(node, isA<LatexRow>());
      expect((childOf(node, 0) as LatexText).text, 'α');
      expect((childOf(node, 1) as LatexText).text, '+');
      expect((childOf(node, 2) as LatexText).text, 'β');
    });

    test(r'希腊字母也能带角标：\theta_1', () {
      final LatexScript script = parseLatex(r'\theta_1')! as LatexScript;
      expect((script.base as LatexText).text, 'θ');
      expect((script.sub! as LatexText).text, '1');
    });
  });

  group('分式', () {
    test(r'\frac{a}{b}：分子分母都是花括号组', () {
      final LatexNode node = parseLatex(r'\frac{a}{b}')!;
      expect(node, isA<LatexFraction>());
      final LatexFraction fraction = node as LatexFraction;
      expect(
        ((fraction.numerator as LatexGroup).children.single as LatexText).text,
        'a',
      );
      expect(
        ((fraction.denominator as LatexGroup).children.single as LatexText).text,
        'b',
      );
    });

    test(r'\frac{1}{x+1}：分母里还能有结构', () {
      final LatexFraction fraction = parseLatex(r'\frac{1}{x+1}')! as LatexFraction;
      final LatexGroup denominator = fraction.denominator as LatexGroup;
      expect((denominator.children.single as LatexText).text, 'x+1');
    });

    test(r'分式里套角标：\frac{x^2}{2}', () {
      final LatexFraction fraction = parseLatex(r'\frac{x^2}{2}')! as LatexFraction;
      final LatexGroup numerator = fraction.numerator as LatexGroup;
      expect(numerator.children.single, isA<LatexScript>());
    });

    test(r'\frac{a}：缺分母 ⇒ 解析失败（null）', () {
      expect(parseLatex(r'\frac{a}'), isNull);
    });
  });

  group('根号', () {
    test(r'\sqrt{x}：没有根指数', () {
      final LatexNode node = parseLatex(r'\sqrt{x}')!;
      expect(node, isA<LatexSqrt>());
      final LatexSqrt sqrt = node as LatexSqrt;
      expect(sqrt.index, isNull);
      expect(((sqrt.radicand as LatexGroup).children.single as LatexText).text, 'x');
    });

    test(r'\sqrt[3]{x}：根指数单独解析', () {
      final LatexSqrt sqrt = parseLatex(r'\sqrt[3]{x}')! as LatexSqrt;
      expect(sqrt.index, isA<LatexText>());
      expect((sqrt.index! as LatexText).text, '3');
      expect(((sqrt.radicand as LatexGroup).children.single as LatexText).text, 'x');
    });

    test(r'\sqrt[n+1]{x}：根指数本身可以是一小段公式', () {
      final LatexSqrt sqrt = parseLatex(r'\sqrt[n+1]{x}')! as LatexSqrt;
      expect((sqrt.index! as LatexText).text, 'n+1');
    });

    test(r'\sqrt[3{x}：`[` 没闭合 ⇒ null', () {
      expect(parseLatex(r'\sqrt[3{x}'), isNull);
    });

    test(r'\sqrt：没有参数 ⇒ null', () {
      expect(parseLatex(r'\sqrt'), isNull);
    });
  });

  group('求和 / 积分', () {
    test(r'\sum_{i=1}^{n}：极限进算子字段，默认排上下', () {
      final LatexNode node = parseLatex(r'\sum_{i=1}^{n}')!;
      expect(node, isA<LatexBigOperator>());
      final LatexBigOperator op = node as LatexBigOperator;
      expect(op.symbol, '∑');
      expect(op.limits, isTrue);
      expect(
        ((op.lower! as LatexGroup).children.single as LatexText).text,
        'i=1',
      );
      expect(((op.upper! as LatexGroup).children.single as LatexText).text, 'n');
    });

    test(r'\int_{a}^{b}：积分按惯例排右侧（limits = false）', () {
      final LatexBigOperator op = parseLatex(r'\int_{a}^{b}')! as LatexBigOperator;
      expect(op.symbol, '∫');
      expect(op.limits, isFalse);
      expect(op.lower, isNotNull);
      expect(op.upper, isNotNull);
    });

    test(r'不带极限也成立：\sum 与 \prod', () {
      final LatexBigOperator sum = parseLatex(r'\sum')! as LatexBigOperator;
      expect(sum.symbol, '∑');
      expect(sum.lower, isNull);
      expect(sum.upper, isNull);
      expect((parseLatex(r'\prod')! as LatexBigOperator).symbol, '∏');
    });

    test(r'\sum_{i=1}^{n} i：主体与算子并排', () {
      final LatexNode node = parseLatex(r'\sum_{i=1}^{n} i')!;
      expect(node, isA<LatexRow>());
      expect(childOf(node, 0), isA<LatexBigOperator>());
      expect((childOf(node, 1) as LatexText).text, 'i');
    });
  });

  group('括号分组与未知命令', () {
    test(r'\left( a+b \right)：定界符进 AST', () {
      final LatexNode node = parseLatex(r'\left( a+b \right)')!;
      expect(node, isA<LatexDelimited>());
      final LatexDelimited delimited = node as LatexDelimited;
      expect(delimited.open, '(');
      expect(delimited.close, ')');
      expect(delimited.children, hasLength(1));
    });

    test(r'\left( 没有配对的 \right ⇒ null', () {
      expect(parseLatex(r'\left( a+b'), isNull);
    });

    test(r'真的不认识的命令 \foo 仍按原文显示（修复表也救不了它）', () {
      final LatexNode node = parseLatex(r'\foo')!;
      expect(node, isA<LatexUnknown>());
      expect((node as LatexUnknown).command, r'\foo');
    });

    test(r'未知命令后面的花括号照常解析：\foo{x} 不丢内容', () {
      final LatexNode node = parseLatex(r'\foo{x}')!;
      expect(node, isA<LatexRow>());
      expect(childOf(node, 0), isA<LatexUnknown>());
      expect(childOf(node, 1), isA<LatexGroup>());
    });

    // ── 2026-12-13：常见命令进修复表，**不再裸露命令名** ──────────────
    //
    // 之前这些命令全部落进 `LatexUnknown`，而渲染层把 LatexUnknown 当普通文本画、
    // 花括号分组又不画符号 ⇒ 屏幕上出现 `\mathbfR^{n}` 这种半渲染乱码。
    // 现在它们必须被修成真排版节点，一个 `LatexUnknown` 都不许留。
    for (final (String label, String src) in <(String, String)>[
      ('粗体', r'\mathbf{x}'),
      ('黑板体', r'\mathbb{R}'),
      ('花体', r'\mathcal{L}'),
      ('重音', r'\hat{x}'),
      ('向量', r'\vec{v}'),
      ('上划线', r'\overline{AB}'),
      ('选纸', r'\binom{n}{k}'),
      ('连分式', r'\cfrac{1}{2}'),
      ('范数', r'\lVert x \rVert'),
      ('尖括号', r'\langle x \rangle'),
      ('同构', r'A \cong B'),
      ('垂直', r'a \perp b'),
      ('映射', r'f\colon A \mapsto B'),
      ('集合减', r'A \setminus B'),
      ('四元空格', r'a \quad b'),
      ('颜色', r'\color{red}{x}'),
    ]) {
      test('$label 不再产出未知命令（$src）', () {
        final LatexNode? node = parseLatex(src);
        expect(node, isNotNull, reason: '$src 应当能解析');
        expect(
          containsUnknown(node!),
          isFalse,
          reason: '$src 含未修复命令 ⇒ 屏幕上会出现命令名裸露的半渲染乱码',
        );
      });
    }

    test(r'希腊字母前缀不能被误判：\rightarrow 是箭头，不是 \right', () {
      final LatexNode node = parseLatex(r'a \rightarrow b')!;
      expect(node, isA<LatexRow>());
      expect((childOf(node, 1) as LatexText).text, '→');
    });
  });

  // ── 2026-12-14：环境（矩阵 / cases / aligned）────────────────────────
  //
  // 之前 `parseLatex` 见到 `\begin` 就整段返回 null。现在按环境名解析成
  // `LatexEnvironment`：`&` 分列、`\\` 分行，`\\[2pt]` 的可选行距被吃掉。
  group('环境：矩阵 / cases / aligned', () {
    LatexEnvironment envOf(String src) {
      final LatexNode? node = parseLatex(src);
      expect(node, isNotNull, reason: '$src 应当能解析成环境');
      return node! as LatexEnvironment;
    }

    test(r'pmatrix 2×2：`&` 分列、`\\` 分行', () {
      final LatexEnvironment env =
          envOf(r'\begin{pmatrix} a & b \\ c & d \end{pmatrix}');
      expect(env.name, 'pmatrix');
      expect(env.fence, LatexEnvFence.paren);
      expect(env.rows, hasLength(2));
      expect(env.rows[0], hasLength(2));
      expect(env.rows[1], hasLength(2));
    });

    test('定界符按环境名走：bmatrix / vmatrix / Vmatrix / matrix', () {
      expect(envOf(r'\begin{bmatrix} a \end{bmatrix}').fence,
          LatexEnvFence.bracket);
      expect(envOf(r'\begin{vmatrix} a \end{vmatrix}').fence,
          LatexEnvFence.bar);
      expect(envOf(r'\begin{Vmatrix} a \end{Vmatrix}').fence,
          LatexEnvFence.doubleBar);
      expect(envOf(r'\begin{matrix} a \end{matrix}').fence,
          LatexEnvFence.none);
    });

    test('cases 是左花括号单边', () {
      final LatexEnvironment env =
          envOf(r'\begin{cases} 1 & x>0 \\ 0 & x\leq 0 \end{cases}');
      expect(env.fence, LatexEnvFence.leftBrace);
      expect(env.rows, hasLength(2));
    });

    test(r'aligned 的 `&` 是对齐点', () {
      final LatexEnvironment env =
          envOf(r'\begin{aligned} x &= 1 \\ y &= 2 \end{aligned}');
      expect(env.alignAtAmpersand, isTrue);
      expect(env.fence, LatexEnvFence.none);
    });

    test('单行 / 单列矩阵', () {
      expect(envOf(r'\begin{pmatrix} a & b \end{pmatrix}').rows, hasLength(1));
      final LatexEnvironment col =
          envOf(r'\begin{pmatrix} a \\ b \end{pmatrix}');
      expect(col.rows, hasLength(2));
    });

    test('格子里的结构照常解析（分式 / 角标 / 根号）', () {
      final LatexEnvironment env =
          envOf(r'\begin{pmatrix} \frac{1}{2} & x^2 \\ 0 & \sqrt{y} \end{pmatrix}');
      expect(containsUnknown(env), isFalse);
    });

    test('空白格不吞掉行列结构', () {
      final LatexEnvironment env =
          envOf(r'\begin{pmatrix} a & \\ c & d \end{pmatrix}');
      expect(env.rows[0], hasLength(2));
      expect(env.rows[0][1], isEmpty, reason: '右上角是空的');
    });

    test(r'行尾多写一个 `\\` 不产生空行', () {
      final LatexEnvironment env =
          envOf(r'\begin{pmatrix} a & b \\ c & d \\ \end{pmatrix}');
      expect(env.rows, hasLength(2), reason: '尾部的空行要丢掉');
    });

    test(r'`\\[2pt]` 的可选行距被吃掉（不参与排版）', () {
      final LatexEnvironment env =
          envOf(r'\begin{pmatrix} a \\[2pt] b \end{pmatrix}');
      expect(env.rows, hasLength(2));
    });

    test(r'缺 `\end` ⇒ 整段判失败（不画半个矩阵）', () {
      expect(parseLatex(r'\begin{pmatrix} a & b'), isNull);
    });

    test('矩阵可以和别的内容并排', () {
      final LatexNode node =
          parseLatex(r'A = \begin{pmatrix} 1 & 0 \\ 0 & 1 \end{pmatrix} + B')!;
      expect(node, isA<LatexRow>());
    });

    // ── 2026-12-14：环境里的画线与跨列 ────────────────────────────────
    test(r'\hline 记在"第几条水平缝"上', () {
      // 首行上方
      expect(envOf(r'\begin{array}{c} \hline a \\ b \end{array}').hlines,
          <int>{0});
      // 两行之间
      expect(envOf(r'\begin{array}{c} a \\ \hline b \end{array}').hlines,
          <int>{1});
      // 最后一行之后
      expect(envOf(r'\begin{array}{c} a \\ b \\ \hline \end{array}').hlines,
          <int>{2});
      // 多条
      expect(
        envOf(r'\begin{array}{c} \hline a \\ \hline b \\ \hline \end{array}')
            .hlines,
        <int>{0, 1, 2},
      );
    });

    test(r'没有 \hline 的环境不带线', () {
      expect(envOf(r'\begin{pmatrix} a & b \end{pmatrix}').hlines, isEmpty);
    });

    test(r'\multicolumn 跨列：span / 对齐 / 内容都进 AST', () {
      final LatexEnvironment env =
          envOf(r'\begin{array}{cc} \multicolumn{2}{c}{x} \\ a & b \end{array}');
      final LatexNode cell = env.rows[0].single.single;
      expect(cell, isA<LatexMulticolumn>());
      final LatexMulticolumn mc = cell as LatexMulticolumn;
      expect(mc.span, 2);
      expect(mc.align, LatexColumnAlign.center);
      expect(containsUnknown(mc), isFalse);
    });

    test(r'\multicolumn 的对齐参数 c / l / r 各自生效（含 c|l 带竖线）', () {
      LatexMulticolumn mcOf(String align) {
        final LatexEnvironment env = envOf(
          r'\begin{array}{cc} \multicolumn{2}{' '$align' r'}{y} \end{array}',
        );
        return env.rows[0].single.single as LatexMulticolumn;
      }

      expect(mcOf('c').align, LatexColumnAlign.center);
      expect(mcOf('l').align, LatexColumnAlign.left);
      expect(mcOf('r').align, LatexColumnAlign.right);
      // 带竖线的写法：只读第一个字母，竖线忽略。
      expect(mcOf('c|l').align, LatexColumnAlign.center);
    });

    test(r'\multicolumn 内容里的结构照常解析', () {
      final LatexEnvironment env = envOf(
        r'\begin{array}{cc} \multicolumn{2}{c}{\frac{a}{b}} \end{array}',
      );
      final LatexMulticolumn mc =
          env.rows[0].single.single as LatexMulticolumn;
      expect(containsUnknown(mc), isFalse);
    });
  });

  group('容错：解析不了就返回 null（调用方按原文显示）', () {
    test('空串 / 全空白', () {
      expect(parseLatex(''), isNull);
      expect(parseLatex('   '), isNull);
    });

    test('花括号不配对', () {
      expect(parseLatex('{a'), isNull, reason: '左括号没闭合');
      expect(parseLatex('a}'), isNull, reason: '游离的右括号');
      expect(parseLatex(r'x^{2'), isNull, reason: '角标的花括号没闭合');
    });

    test('不支持的写法整体回退', () {
      // 2026-12-14：**成对的环境已经支持**（见上面「环境」组），这里只剩
      // "环境缺收尾"与"不在环境里的裸 `\\`"两种。
      expect(
        parseLatex(r'\begin{matrix} a & b'),
        isNull,
        reason: '缺 `\\end` 的环境：不画半个矩阵',
      );
      expect(parseLatex(r'a \\ b'), isNull, reason: '裸换行（不在环境里）');
    });

    test('重复角标 x^1^2 ⇒ null', () {
      expect(parseLatex(r'x^1^2'), isNull);
    });

    test('病态深嵌套不炸栈（有深度上限）', () {
      final String deep = '${'{' * 200}x${'}' * 200}';
      expect(parseLatex(deep), isNull, reason: '超过上限判失败，而不是 StackOverflow');
    });

    test('空白不影响结构：a + b 与 a+b 同构', () {
      final LatexNode? spaced = parseLatex('a + b');
      final LatexNode? tight = parseLatex('a+b');
      expect((spaced! as LatexText).text, (tight! as LatexText).text);
      expect((spaced as LatexText).text, 'a+b');
    });
  });

  group('契约：不可变 + 记忆化', () {
    test('AST 节点都能 const 构造（解析结果可以多帧复用）', () {
      const LatexText text = LatexText('x');
      const LatexRow row = LatexRow(<LatexNode>[text]);
      const LatexGroup group = LatexGroup(<LatexNode>[text]);
      const LatexScript script =
          LatexScript(base: text, sup: LatexText('2'), sub: LatexText('i'));
      const LatexFraction fraction = LatexFraction(numerator: text, denominator: text);
      const LatexSqrt sqrt = LatexSqrt(radicand: text, index: text);
      const LatexBigOperator op = LatexBigOperator('∑', upper: text, limits: true);
      const LatexDelimited delimited = LatexDelimited(
        open: '(',
        close: ')',
        children: <LatexNode>[text],
      );
      const LatexUnknown unknown = LatexUnknown(r'\foo');

      expect(<LatexNode>[
        text,
        row,
        group,
        script,
        fraction,
        sqrt,
        op,
        delimited,
        unknown,
      ], hasLength(9));
    });

    test('parseLatexMemo：同一份源码返回同一个对象', () {
      final LatexNode? a = parseLatexMemo(r'\frac{a}{b}');
      final LatexNode? b = parseLatexMemo(r'\frac{a}{b}');
      expect(identical(a, b), isTrue);
    });

    test('parseLatexMemo：解析失败（null）也会被记住，不重复失败', () {
      expect(parseLatexMemo('{未闭合'), isNull);
      expect(parseLatexMemo('{未闭合'), isNull);
    });
  });
}
