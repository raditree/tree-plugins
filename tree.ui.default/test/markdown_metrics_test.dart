import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:tree_ui_default/ui/app_theme.dart';
import 'package:tree_ui_default/ui/text/markdown/metrics.dart';
import 'package:tree_ui_default/ui/text/markdown/render.dart';
import 'package:tree_ui_default/ui/text/markdown/styles.dart';

/// 自研渲染的**内部计算标尺**（`docs/message-render-plan.md` §8 / RENDER M1.1）。
///
/// 锁三件事：
/// 1. 结构指纹**与宽度无关、与原文一一对应**（文本变了指纹就变，不会拿旧高度套新内容）；
/// 2. `measureHeight` 预排出来的高度与**真实渲染高度**一致（误差 < 2px）——
///    这是"布局前就能知道高度"的前提，S3/S7 靠它把补白从"帧后猜"改成"一次算定"；
/// 3. 预排结果有缓存，且宽度不同各自成键。
void main() {
  const String sample = '# 标题\n'
      '\n'
      '第一段正文，带 `行内代码` 与 **粗体**，长度足够折一到两行。\n'
      '\n'
      '```dart\n'
      'void main() {\n'
      '  run();\n'
      '}\n'
      '```\n'
      '\n'
      '- 甲项\n'
      '- 乙项\n'
      '\n'
      '1. 有序一\n'
      '2. 有序二\n'
      '\n'
      '> 引用一段\n'
      '\n'
      '---\n';

  test('结构指纹：与宽度无关、同文本恒等、文本一变就变', () {
    final MdMetrics a = MdMetrics.of(sample);
    final MdMetrics b = MdMetrics.of(sample);
    expect(identical(a, b), isTrue, reason: '同一段文本只统计一次（挂在解析结果上）');

    expect(a.blockCount, greaterThan(5), reason: '标题/段落/代码/列表/引用/分隔线都在');
    expect(a.codeLineCount, 3, reason: '代码块三行');
    expect(a.listItemCount, 4, reason: '两项无序 + 两项有序');
    expect(a.hardLineCount, greaterThanOrEqualTo(a.codeLineCount + a.listItemCount));

    // 指纹只描述"结构 + 字符数"，宽度、主题都不参与 ⇒ 同一段文本永不变
    expect(MdMetrics.of(sample).structureKey, a.structureKey);
    expect(MdMetrics.of('$sample\n再补一段。').structureKey, isNot(a.structureKey),
        reason: '文本变了指纹必须变（行高缓存靠它换键）');
    expect(MdMetrics.of('短句').structureKey, isNot(a.structureKey));
  });

  testWidgets('预排高度与真实渲染高度一致（误差 < 2px）', (WidgetTester tester) async {
    const double width = 520;
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light(const Color(0xFF00FF8C)),
        home: Scaffold(
          body: Padding(
            padding: const EdgeInsets.all(16),
            child: SizedBox(
              width: width,
              child: MarkdownText(
                data: sample,
                fontSize: 14,
                height: 1.55,
                weight: FontWeight.w500,
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final BuildContext context = tester.element(find.byType(MarkdownText));
    final MdStyles styles = MdStyles.of(
      context,
      fontSize: 14,
      height: 1.55,
      weight: FontWeight.w500,
    );
    final double measured = tester.getSize(find.byType(MarkdownText)).height;
    final double predicted = MdMetrics.of(sample).measureHeight(width, styles);

    expect(
      (predicted - measured).abs(),
      lessThan(2),
      reason: '标尺与实测漂了：predicted=$predicted measured=$measured'
          '（间距常量必须都取自 MdStyles，渲染与标尺同源）',
    );
  });

  testWidgets('宽度不同各自成键；缓存命中后同宽同值', (WidgetTester tester) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light(const Color(0xFF00FF8C)),
        home: Scaffold(body: SizedBox(width: 400, child: MarkdownText(data: sample))),
      ),
    );
    final BuildContext context = tester.element(find.byType(MarkdownText));
    final MdStyles styles = MdStyles.of(context, fontSize: 14, height: 1.55);

    final MdMetrics metrics = MdMetrics.of(sample);
    final double narrow = metrics.measureHeight(300, styles);
    final double wide = metrics.measureHeight(700, styles);
    expect(wide, lessThan(narrow), reason: '越宽越矮（同一段长正文折行变少）');

    expect(metrics.measureHeight(300, styles), narrow, reason: '同宽命中缓存，值相同');
    MdMetrics.clearHeightCache();
    expect(metrics.measureHeight(300, styles), narrow, reason: '清缓存后重算也一致');
  });
}
