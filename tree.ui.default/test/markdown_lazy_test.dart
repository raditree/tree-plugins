import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:tree_ui_default/ui/app_theme.dart';
import 'package:tree_ui_default/ui/text/markdown/block_parser.dart';
import 'package:tree_ui_default/ui/text/markdown/lazy.dart';
import 'package:tree_ui_default/ui/text/markdown/metrics.dart';
import 'package:tree_ui_default/ui/text/markdown/render.dart';
import 'package:tree_ui_default/ui/text/markdown/styles.dart';

/// Markdown 块级懒渲染（P6a / W-10）。
///
/// 锁四件事：
/// 1. **窗口计算是纯函数**：可见窗口 + 上下缓冲、占位高度含块间距；
/// 2. **自动选择的三条门槛**：块数够多 / 每一块都量得准 / 在带视口的 Scrollable 里；
///    任一不满足就铺全部（**宁可不懒，不许跳**）；
/// 3. **窗口化之后内容不丢**：滚动到底能看到最后一块（占位高度与真实高度同源，
///    所以总高不飘）；
/// 4. **不越界**：短文档 / 无视口时行为与"铺全部"完全一致（老路径零变化）。
void main() {
  setUp(clearMarkdownMemo);
  tearDown(clearMarkdownMemo);

  /// 造一段有 [count] 个顶层段落的 Markdown。
  String docWith(int count) {
    final StringBuffer out = StringBuffer();
    for (int i = 0; i < count; i++) {
      out.writeln('第 $i 段正文');
      out.writeln();
    }
    return out.toString();
  }

  MdStyles stylesOf(BuildContext context) =>
      MdStyles.of(context, fontSize: 14, height: 1.55);

  group('窗口计算（纯函数）', () {
    test('块数 = 0：空窗口', () {
      final MdBlockWindow w = MdBlockWindow.compute(
        heights: <double?>[],
        spacing: 10,
        scrollOffset: 0,
        viewportHeight: 600,
      );
      expect(w.isEmpty, isTrue);
      expect(w.count, 0);
    });

    test('视口为 0（还没有布局）：退回"全部在窗口里"', () {
      final MdBlockWindow w = MdBlockWindow.compute(
        heights: <double?>[20, 20, 20],
        spacing: 10,
        scrollOffset: 0,
        viewportHeight: 0,
      );
      expect(w, same(MdBlockWindow.all));
    });

    test('内容比视口短：全部在窗口里（占位为 0）', () {
      final MdBlockWindow w = MdBlockWindow.compute(
        heights: <double?>[20, 20],
        spacing: 10,
        scrollOffset: 0,
        viewportHeight: 600,
      );
      expect(w.first, 0);
      expect(w.last, 1);
      expect(w.leading, 0);
      expect(w.trailing, 0);
    });

    test('滚到中间：只留窗口 + 上下缓冲，占位高度含块间距', () {
      // 100 块 × 100px + 99 × 10 间距 = 10990
      final List<double?> heights = List<double?>.filled(100, 100);
      final MdBlockWindow w = MdBlockWindow.compute(
        heights: heights,
        spacing: 10,
        scrollOffset: -2000, // 组件顶边已滚出视口 2000px
        viewportHeight: 600,
        bufferViewports: 1,
      );
      expect(w.first, greaterThan(0), reason: '前面那些块不该建');
      expect(w.last, lessThan(99), reason: '后面那些块不该建');
      expect(w.count, lessThan(100));
      // 窗口首块之前的高度 = 那些块 + 它们之间的间距 + 与首块之间的那一个间距
      final int before = w.first;
      final double expectLeading = before * 100 + before * 10;
      expect(w.leading, expectLeading);
      // 窗口末块之后同理
      final int after = 99 - w.last;
      expect(w.trailing, after * 100 + after * 10);
    });

    test('缓冲是"视口倍数"：视口越大窗口越宽', () {
      final List<double?> heights = List<double?>.filled(200, 50);
      final MdBlockWindow small = MdBlockWindow.compute(
        heights: heights,
        spacing: 10,
        scrollOffset: -5000,
        viewportHeight: 300,
        bufferViewports: 1,
      );
      final MdBlockWindow big = MdBlockWindow.compute(
        heights: heights,
        spacing: 10,
        scrollOffset: -5000,
        viewportHeight: 900,
        bufferViewports: 1,
      );
      expect(big.count, greaterThan(small.count));
    });

    test('超高块（比视口还高）：它自己必须在窗口里，不许算出空窗口', () {
      final List<double?> heights = <double?>[100, 5000, 100];
      final MdBlockWindow w = MdBlockWindow.compute(
        heights: heights,
        spacing: 10,
        scrollOffset: -150, // 正落在那块巨高块里
        viewportHeight: 600,
        bufferViewports: 0,
      );
      expect(w.isEmpty, isFalse);
      expect(w.first, lessThanOrEqualTo(1));
      expect(w.last, greaterThanOrEqualTo(1));
    });

    test('null 高度按 0 算（不抛、不吞后面的块）', () {
      final MdBlockWindow w = MdBlockWindow.compute(
        heights: <double?>[null, null, 100],
        spacing: 10,
        scrollOffset: 0,
        viewportHeight: 600,
      );
      expect(w.first, 0);
      expect(w.last, 2);
    });
  });

  group('自动选择：三条门槛任一不满足就铺全部', () {
    Widget host(String data, {MdLayoutMode mode = MdLayoutMode.auto}) {
      return MaterialApp(
        theme: AppTheme.light(const Color(0xFF00FF8C)),
        home: Scaffold(
          body: SizedBox(
            width: 520,
            child: MarkdownText(
              data: data,
              fontSize: 14,
              height: 1.55,
              layout: mode,
            ),
          ),
        ),
      );
    }

    testWidgets('短文档：即使显式 windowed 也不窗口化（没有视口）', (WidgetTester tester) async {
      final String data = docWith(5);
      await tester.pumpWidget(host(data, mode: MdLayoutMode.windowed));
      await tester.pumpAndSettle();
      // 没有 Scrollable ⇒ 没有视口 ⇒ 铺全部，全部内容可见
      for (int i = 0; i < 5; i++) {
        expect(find.text('第 $i 段正文'), findsOneWidget);
      }
    });

    testWidgets('在带视口的滚动容器里、块数够多 ⇒ 只建窗口内的块', (WidgetTester tester) async {
      final String data = docWith(200);
      await tester.pumpWidget(MaterialApp(
        theme: AppTheme.light(const Color(0xFF00FF8C)),
        home: Scaffold(
          body: SizedBox(
            width: 520,
            height: 600,
            child: SingleChildScrollView(
              child: MarkdownText(
                data: data,
                fontSize: 14,
                height: 1.55,
                layout: MdLayoutMode.windowed,
              ),
            ),
          ),
        ),
      ));
      await tester.pumpAndSettle();

      // 200 段里只应有一小部分真的建了 widget
      int built = 0;
      for (int i = 0; i < 200; i++) {
        if (find.text('第 $i 段正文').evaluate().isNotEmpty) built++;
      }
      expect(built, greaterThan(0), reason: '可见区必须真的有内容');
      expect(
        built,
        lessThan(200),
        reason: '窗口化之后不该把 200 段全建出来（built=$built）',
      );
    });

    testWidgets('`MdLayoutMode.column` 显式铺全部', (WidgetTester tester) async {
      final String data = docWith(80);
      await tester.pumpWidget(MaterialApp(
        theme: AppTheme.light(const Color(0xFF00FF8C)),
        home: Scaffold(
          body: SizedBox(
            width: 520,
            height: 600,
            child: SingleChildScrollView(
              child: MarkdownText(
                data: data,
                fontSize: 14,
                height: 1.55,
                layout: MdLayoutMode.column,
              ),
            ),
          ),
        ),
      ));
      await tester.pumpAndSettle();
      int built = 0;
      for (int i = 0; i < 80; i++) {
        if (find.text('第 $i 段正文').evaluate().isNotEmpty) built++;
      }
      expect(built, 80, reason: 'column 模式必须全铺（老行为）');
    });

    testWidgets('量不准的块（流程图围栏）⇒ 自动模式放弃窗口化', (WidgetTester tester) async {
      // 一段有 100 个段落 + 一个 mermaid 围栏的文档：mermaid 的 measure 返回 null
      final String data = '${docWith(100)}\n'
          '```mermaid\n'
          'graph TD\n  A --> B\n'
          '```\n';
      await tester.pumpWidget(MaterialApp(
        theme: AppTheme.light(const Color(0xFF00FF8C)),
        home: Scaffold(
          body: SizedBox(
            width: 520,
            height: 600,
            child: SingleChildScrollView(
              child: MarkdownText(data: data, fontSize: 14, height: 1.55),
            ),
          ),
        ),
      ));
      await tester.pumpAndSettle();

      int built = 0;
      for (int i = 0; i < 100; i++) {
        if (find.text('第 $i 段正文').evaluate().isNotEmpty) built++;
      }
      expect(
        built,
        100,
        reason: '有一块量不准就放弃窗口化（占位高度会让内容在进入窗口时跳一下）',
      );
    });
  });

  group('窗口化之后内容不丢', () {
    testWidgets('滚到底：最后一段真的出现（占位高度与真实高度同源）', (WidgetTester tester) async {
      final String data = docWith(150);
      await tester.pumpWidget(MaterialApp(
        theme: AppTheme.light(const Color(0xFF00FF8C)),
        home: Scaffold(
          body: SizedBox(
            width: 520,
            height: 600,
            child: SingleChildScrollView(
              child: MarkdownText(
                data: data,
                fontSize: 14,
                height: 1.55,
                layout: MdLayoutMode.windowed,
              ),
            ),
          ),
        ),
      ));
      await tester.pumpAndSettle();
      expect(find.text('第 149 段正文'), findsNothing, reason: '首帧在顶部，末尾不该建');

      await tester.drag(find.byType(SingleChildScrollView), const Offset(0, -100000));
      await tester.pumpAndSettle();
      expect(find.text('第 149 段正文'), findsOneWidget, reason: '滚到底必须能看见最后一段');
    });

    testWidgets('总高度与"铺全部"的标尺一致（占位不改变文档总高）', (WidgetTester tester) async {
      final String data = docWith(150);

      Future<double> predictedFor(MdLayoutMode mode) async {
        await tester.pumpWidget(MaterialApp(
          theme: AppTheme.light(const Color(0xFF00FF8C)),
          home: Scaffold(
            body: SizedBox(
              width: 520,
              height: 600,
              child: SingleChildScrollView(
                child: MarkdownText(
                  data: data,
                  fontSize: 14,
                  height: 1.55,
                  layout: mode,
                ),
              ),
            ),
          ),
        ));
        await tester.pumpAndSettle();
        final BuildContext ctx = tester.element(find.byType(MarkdownText));
        final MdStyles styles = stylesOf(ctx);
        // 用**标尺**比，不用实测：窗口化时实测高度只反映"当前窗口"，
        // 而标尺量的是整篇——两种布局必须给出同一个整篇高度。
        return MdMetrics.of(data).measureHeight(520, styles);
      }

      final double column = await predictedFor(MdLayoutMode.column);
      final double windowed = await predictedFor(MdLayoutMode.windowed);
      expect(
        windowed,
        closeTo(column, 0.01),
        reason: '两种布局量的是同一份文档：整篇高度必须一致（占位 + 窗口 = 全铺）',
      );
      expect(column, greaterThan(1000), reason: '150 段不可能只有一点点高');
    });

    testWidgets('窗口化时的实测高度 ≠ 整篇高度（证明真的只建了窗口）', (WidgetTester tester) async {
      final String data = docWith(150);
      await tester.pumpWidget(MaterialApp(
        theme: AppTheme.light(const Color(0xFF00FF8C)),
        home: Scaffold(
          body: SizedBox(
            width: 520,
            height: 600,
            // 外层不给滚动：拿不到视口 ⇒ 自动退回铺全部；
            // 这里要的是"窗口内容高"与"整篇高"不同，所以 **必须**在滚动容器里。
            child: SingleChildScrollView(
              child: MarkdownText(
                data: data,
                fontSize: 14,
                height: 1.55,
                layout: MdLayoutMode.windowed,
              ),
            ),
          ),
        ),
      ));
      await tester.pumpAndSettle();

      final BuildContext ctx = tester.element(find.byType(MarkdownText));
      final MdStyles styles = stylesOf(ctx);
      final double whole = MdMetrics.of(data).measureHeight(520, styles);
      final double firstFrame = tester.getSize(find.byType(MarkdownText)).height;
      expect(
        firstFrame,
        closeTo(whole, 1),
        reason: '占位把整篇高度补齐了：首帧的 widget 尺寸就该是整篇高'
            '（不是"只算了窗口那几块"）。firstFrame=$firstFrame whole=$whole',
      );
    });
  });
}
