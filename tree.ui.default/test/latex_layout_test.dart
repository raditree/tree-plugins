import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:tree_ui_default/ui/text/latex/latex_view.dart';

/// 自研公式排版的**尺寸口径**（RENDER M3）。
///
/// 锁四件事（用户拍板 R-D4 的验收点）：
/// 1. 行内公式是个"小 Widget"：宽 > 0，高 ≈ 同字号一行（不撑正文行高）；
/// 2. 块级公式在可用宽度内**水平居中**；
/// 3. 上下标真的更小，而且**不改布局高度**（靠 `Transform` 挪绘制，不靠加高）；
/// 4. 指数变宽公式就变宽（`x^{n+1}` > `x^{n}`）—— 说明角标是按内容排的，不是占位。
void main() {
  /// 可用宽度（块级公式居中的参照系）。
  const double kWidth = 360;

  /// 正文样式（消息正文口径：14 / 1.55）。
  const TextStyle kBody = TextStyle(fontSize: 14, height: 1.55);

  /// 正文一行的行盒高度：行内公式也不该超过它。
  const double kBodyLine = 14 * 1.55;

  /// 把被测组件挂在一段**松约束**里（宽度上限 360、宽度由内容决定）。
  ///
  /// 用 `Align` 而不是 `SizedBox`：`SizedBox` 会给死宽度，被测组件的宽度就永远是
  /// 360，量不出"公式本身多宽"。
  Future<void> pumpLatex(WidgetTester tester, Widget child) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Align(
            alignment: Alignment.topLeft,
            child: SizedBox(
              width: kWidth,
              child: Align(alignment: Alignment.topLeft, child: child),
            ),
          ),
        ),
      ),
    );
  }

  testWidgets('行内公式：宽 > 0，高 ≈ 同字号一行（±3px），不撑正文行高',
      (WidgetTester tester) async {
    await pumpLatex(
      tester,
      Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          const LatexView(source: r'x^2+\alpha', style: kBody),
          // 参照物：与公式内部同样的字号 / 行高的一行文本
          const Text(
            'x',
            key: ValueKey<String>('ref'),
            style: TextStyle(fontSize: 13, height: kLatexLineHeight),
          ),
        ],
      ),
    );

    final Size formula = tester.getSize(find.byType(LatexView));
    final Size reference = tester.getSize(find.byKey(const ValueKey<String>('ref')));

    expect(formula.width, greaterThan(0));
    expect(
      (formula.height - reference.height).abs(),
      lessThanOrEqualTo(3),
      reason: '行内公式的高度应与同字号单行文本一致（实测 ${formula.height} vs ${reference.height}）',
    );
    expect(
      formula.height,
      lessThanOrEqualTo(kBodyLine),
      reason: '行内公式不能撑高正文行盒（正文一行 ${kBodyLine}px）',
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('块级公式：独占一行，且在可用宽度内水平居中',
      (WidgetTester tester) async {
    await pumpLatex(
      tester,
      const LatexView(source: r'x^{n}', style: kBody, display: true),
    );

    final Finder align = find.descendant(
      of: find.byType(LatexView),
      matching: find.byType(Align),
    );
    expect(align, findsOneWidget, reason: '块级公式要自己居中');
    expect(tester.widget<Align>(align).alignment, Alignment.center);

    final Rect box = tester.getRect(align);
    final Rect formula = tester.getRect(
      find.descendant(of: align, matching: find.byType(Row)),
    );

    expect(box.width, kWidth, reason: '块级公式占满一行宽度');
    expect(formula.width, lessThan(kWidth), reason: '公式本身比可用宽度窄，才谈得上居中');
    expect(
      formula.center.dx,
      closeTo(box.center.dx, 0.5),
      reason: '公式中心应落在可用宽度的中线上',
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('块级公式的每一类结构都能排且不抛异常（分式 / 根号 / 求和）',
      (WidgetTester tester) async {
    await pumpLatex(
      tester,
      Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: const <Widget>[
          LatexView(source: r'\frac{1}{2}', style: kBody, display: true),
          LatexView(source: r'\sqrt[3]{x+1}', style: kBody, display: true),
          LatexView(source: r'\sum_{i=1}^{n} i', style: kBody, display: true),
        ],
      ),
    );

    expect(tester.takeException(), isNull);
    for (final Element element in find.byType(LatexView).evaluate()) {
      final Size size = element.size!;
      expect(size.width, greaterThan(0));
      expect(size.height, greaterThan(0));
    }
  });

  testWidgets('矩阵能排出来，且行列结构真的画成了网格', (WidgetTester tester) async {
    await pumpLatex(
      tester,
      const Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          LatexView(
            source: r'\begin{pmatrix} a & b \\ c & d \end{pmatrix}',
            style: kBody,
            display: true,
          ),
          LatexView(
            source: r'\begin{cases} 1 & x>0 \\ 0 & x\leq 0 \end{cases}',
            style: kBody,
            display: true,
          ),
          LatexView(
            source: r'\begin{aligned} x &= 1 \\ y &= 2 \end{aligned}',
            style: kBody,
            display: true,
          ),
        ],
      ),
    );

    expect(tester.takeException(), isNull);
    // 三个环境都必须铺成 `Table`（列宽按全表算，手拼 Row 会歪列）。
    expect(find.byType(Table), findsNWidgets(3));
    for (final Element element in find.byType(LatexView).evaluate()) {
      final Size size = element.size!;
      expect(size.width, greaterThan(0));
      expect(size.height, greaterThan(0));
    }
  });

  testWidgets('矩阵两行比一行高（行数真的影响高度）', (WidgetTester tester) async {
    await pumpLatex(
      tester,
      const Row(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          LatexView(
            key: ValueKey<String>('one'),
            source: r'\begin{pmatrix} a & b \end{pmatrix}',
            style: kBody,
            display: true,
          ),
          LatexView(
            key: ValueKey<String>('three'),
            source: r'\begin{pmatrix} a & b \\ c & d \\ e & f \end{pmatrix}',
            style: kBody,
            display: true,
          ),
        ],
      ),
    );

    expect(tester.takeException(), isNull);
    // 高度同理量里面的 Table（外层 Align 只影响宽度，但保持一致更省心）。
    final List<Size> tables = <Size>[
      for (final Element e in find.byType(Table).evaluate()) e.size!,
    ];
    expect(tables, hasLength(2));
    expect(
      tables[1].height,
      greaterThan(tables[0].height),
      reason: '三行矩阵必须比单行高',
    );
  });

  testWidgets('行列越多越宽（列数真的影响宽度）', (WidgetTester tester) async {
    await pumpLatex(
      tester,
      const Row(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          LatexView(
            key: ValueKey<String>('narrow'),
            source: r'\begin{pmatrix} a \end{pmatrix}',
            style: kBody,
            display: true,
          ),
          LatexView(
            key: ValueKey<String>('wide'),
            source: r'\begin{pmatrix} a & b & c & d \end{pmatrix}',
            style: kBody,
            display: true,
          ),
        ],
      ),
    );

    expect(tester.takeException(), isNull);
    // `LatexView(display: true)` 外面包了 `Align`，宽度会被拉到可用宽度，
    // 所以宽度要量**里面的 Table**（真正承载内容的那一层）。
    final List<Size> tables = <Size>[
      for (final Element e in find.byType(Table).evaluate()) e.size!,
    ];
    expect(tables, hasLength(2));
    expect(
      tables[1].width,
      greaterThan(tables[0].width),
      reason: '四列必须比一列宽',
    );
  });

  testWidgets(r'环境画线：\hline 画出来且不撑高，\multicolumn 跨列能排',
      (WidgetTester tester) async {
    await pumpLatex(
      tester,
      const Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          // 无线的对照
          LatexView(
            key: ValueKey<String>('plain'),
            source: r'\begin{array}{c} a \\ b \end{array}',
            style: kBody,
            display: true,
          ),
          // 有线的同一内容
          LatexView(
            key: ValueKey<String>('lined'),
            source: r'\begin{array}{c} a \\ \hline b \end{array}',
            style: kBody,
            display: true,
          ),
          // 跨列
          LatexView(
            key: ValueKey<String>('span'),
            source: r'\begin{array}{cc} \multicolumn{2}{c}{x} \\ a & b \end{array}',
            style: kBody,
            display: true,
          ),
        ],
      ),
    );

    expect(tester.takeException(), isNull);
    // 三个环境都铺成 Table。
    expect(find.byType(Table), findsNWidgets(3));

    // 画线**不占布局高度**：用上边框画的，所以「有线」与「无线」高度应当接近
    // （差不超过 2px：只允许边框线宽本身的细微差别）。
    final Size plain =
        tester.getSize(find.byKey(const ValueKey<String>('plain')));
    final Size lined =
        tester.getSize(find.byKey(const ValueKey<String>('lined')));
    expect(
      (lined.height - plain.height).abs(),
      lessThan(2),
      reason: r'\hline 用边框画，不该把矩阵撑高',
    );

    // 跨列那格能排出来。
    final Size span =
        tester.getSize(find.byKey(const ValueKey<String>('span')));
    expect(span.width, greaterThan(0));
    expect(span.height, greaterThan(0));
  });

  testWidgets('上下标更小，且只挪绘制、不加布局高度', (WidgetTester tester) async {
    await pumpLatex(
      tester,
      const LatexView(source: r'x_i^2', style: kBody),
    );

    final List<Text> texts = tester
        .widgetList<Text>(
          find.descendant(
            of: find.byType(LatexView),
            matching: find.byType(Text),
          ),
        )
        .toList();
    expect(texts.length, greaterThanOrEqualTo(3), reason: '基底 + 上标 + 下标');

    final List<double> sizes = <double>[
      for (final Text text in texts) text.style!.fontSize!,
    ];
    final double base = sizes.reduce(math.max);
    final double script = sizes.reduce(math.min);

    expect(base, 13, reason: '行内公式比正文（14）小一档');
    expect(script, lessThan(base), reason: '角标必须比基底小');
    expect(
      script,
      closeTo(base * 0.66, 0.01),
      reason: '角标按 0.66 缩一档，行内要塞得进去',
    );
    expect(
      tester.getSize(find.byType(LatexView)).height,
      lessThanOrEqualTo(13 * kLatexLineHeight + 0.5),
      reason: '上下标靠 Transform 抬高，不能把公式盒子撑高',
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('指数变宽 ⇒ 公式变宽：x^{n+1} 比 x^{n} 宽',
      (WidgetTester tester) async {
    Future<double> widthOf(String source) async {
      await pumpLatex(tester, LatexView(source: source, style: kBody));
      return tester.getSize(find.byType(LatexView)).width;
    }

    final double narrow = await widthOf(r'x^{n}');
    final double wide = await widthOf(r'x^{n+1}');

    expect(narrow, greaterThan(0));
    expect(wide, greaterThan(narrow), reason: '指数从 n 变成 n+1，公式必须更宽');
  });

  testWidgets('行内分式只比一行高一点点（横线与上下两块都压紧）',
      (WidgetTester tester) async {
    await pumpLatex(
      tester,
      const LatexView(source: r'\frac{a}{b}', style: kBody),
    );

    final double height = tester.getSize(find.byType(LatexView)).height;
    expect(
      height,
      lessThanOrEqualTo(kBodyLine * 1.1),
      reason: '行内分式天生比一行高，但要压在正文行盒附近（实测 ${height}px）',
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('角标里塞分式也不报 overflow（角标区自动放宽）',
      (WidgetTester tester) async {
    await pumpLatex(
      tester,
      const LatexView(source: r'x^{\frac{1}{2}}', style: kBody),
    );

    expect(find.byType(LatexView), findsOneWidget);
    expect(
      tester.takeException(),
      isNull,
      reason: '角标区高锁在行高，装不下分式时应该放宽而不是压出 overflow',
    );
  });

  testWidgets('解析不了按原文显示，绝不抛异常', (WidgetTester tester) async {
    await pumpLatex(
      tester,
      const LatexView(source: r'\frac{a}{b', style: kBody),
    );

    expect(find.text(r'\frac{a}{b'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('空公式不占地方', (WidgetTester tester) async {
    await pumpLatex(tester, const LatexView(source: '  ', style: kBody));

    expect(tester.getSize(find.byType(LatexView)), Size.zero);
    expect(tester.takeException(), isNull);
  });
}
