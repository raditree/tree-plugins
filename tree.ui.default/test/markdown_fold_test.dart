import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:tree_ui_default/ui/app_theme.dart';
import 'package:tree_ui_default/ui/metrics/expand_store.dart';
import 'package:tree_ui_default/ui/text/markdown/ast.dart';
import 'package:tree_ui_default/ui/text/markdown/block_fold.dart';
import 'package:tree_ui_default/ui/text/markdown/block_parser.dart';
import 'package:tree_ui_default/ui/text/markdown/metrics.dart';
import 'package:tree_ui_default/ui/text/markdown/render.dart';
import 'package:tree_ui_default/ui/text/markdown/styles.dart';

/// Markdown 折叠块（P6a / T4-1 解析 + T4-2 渲染）。
///
/// 用户 2026-12-07 拍板 B10：「`<|TreeFoldStart|>` 后面同行带标题」。
///
/// 锁五件事：
/// 1. **标题取标记后的同行文本**；空标题退到默认文案「展开详情」；
/// 2. **嵌套**：内层折叠是内层的折叠（真树），不是一层扁平；
/// 3. **未配对 / 顺序错误不吞内容**：标记原样显示 + 一行灰字说明；
/// 4. **尾标记同行的残留内容不丢**（用户明确要求"不吞内容"）；
/// 5. **展开 / 收起零位移**：标尺（`measureHeight`）与实测一致（≤2px），
///    且收起之后高度真的变矮了（说明高度缓存键带上了展开态）。
void main() {
  setUp(() {
    clearMarkdownMemo();
    RowExpandStore.instance.clear();
    MdMetrics.clearHeightCache();
  });

  tearDown(() {
    RowExpandStore.instance.clear();
    clearMarkdownMemo();
    MdMetrics.clearHeightCache();
  });

  /// 取顶层块序列。
  List<MdBlock> blocksOf(String source) => parseMarkdown(source).blocks;

  /// 取第一个折叠块。
  MdFold firstFold(String source) {
    final List<MdBlock> blocks = blocksOf(source);
    return blocks.whereType<MdFold>().first;
  }

  group('解析（T4-1）', () {
    test('标题取标记后的同行文本', () {
      final MdFold fold = firstFold(
        '<|TreeFoldStart|> 这里是标题\n'
        '正文一段\n'
        '<|/TreeFoldEnd|>\n',
      );
      expect(fold.title, '这里是标题');
      expect(fold.blocks, hasLength(1));
      expect(fold.blocks.single, isA<MdParagraph>());
      expect(fold.depth, 0);
    });

    test('空标题：title 为空串（默认文案由渲染层给，解析层不造文案）', () {
      final MdFold fold = firstFold(
        '<|TreeFoldStart|>\n'
        '正文\n'
        '<|/TreeFoldEnd|>\n',
      );
      expect(fold.title, '');
      expect(foldTitleOrDefault(fold.title), '展开详情');
    });

    test('前导空白允许（缩进的标记也认）', () {
      final MdFold fold = firstFold(
        '   <|TreeFoldStart|>缩进标题\n'
        '正文\n'
        '   <|/TreeFoldEnd|>\n',
      );
      expect(fold.title, '缩进标题');
    });

    test('嵌套：内层是内层的折叠（真树），层数递增', () {
      final MdFold outer = firstFold(
        '<|TreeFoldStart|> 外层\n'
        '外层的正文\n'
        '<|TreeFoldStart|> 内层\n'
        '内层的正文\n'
        '<|/TreeFoldEnd|>\n'
        '<|/TreeFoldEnd|>\n',
      );
      expect(outer.title, '外层');
      expect(outer.depth, 0);
      final List<MdFold> inner =
          outer.blocks.whereType<MdFold>().toList(growable: false);
      expect(inner, hasLength(1), reason: '内层折叠必须落在外层的内容里');
      expect(inner.single.title, '内层');
      expect(inner.single.depth, 1, reason: '层数进 AST：渲染按它决定缩进');
      expect(inner.single.blocks, hasLength(1));
    });

    test('三层嵌套：层数依次 0 / 1 / 2', () {
      final MdFold l0 = firstFold(
        '<|TreeFoldStart|> A\n'
        '<|TreeFoldStart|> B\n'
        '<|TreeFoldStart|> C\n'
        'x\n'
        '<|/TreeFoldEnd|>\n'
        '<|/TreeFoldEnd|>\n'
        '<|/TreeFoldEnd|>\n',
      );
      final MdFold l1 = l0.blocks.whereType<MdFold>().single;
      final MdFold l2 = l1.blocks.whereType<MdFold>().single;
      expect(<int>[l0.depth, l1.depth, l2.depth], <int>[0, 1, 2]);
    });

    test('尾标记同行的残留内容**不丢**（作为折叠块之后的段落）', () {
      final List<MdBlock> blocks = blocksOf(
        '<|TreeFoldStart|> 标题\n'
        '被折叠的\n'
        '<|/TreeFoldEnd|> 后面还有字\n',
      );
      expect(blocks.first, isA<MdFold>());
      final MdParagraph tail =
          blocks.skip(1).whereType<MdParagraph>().first;
      expect(tail.inlines.single, isA<MdText>());
      expect((tail.inlines.single as MdText).text, '后面还有字');
    });

    test('未配对（只写开始标记）：不吞内容，标记原样显示 + 一行灰字说明', () {
      final List<MdBlock> blocks = blocksOf(
        '<|TreeFoldStart|> 没有结束标记\n'
        '这段本该在折叠里\n'
        '但它必须仍然可见\n',
      );
      // 头一行原样当段落（含标记原文）
      final MdParagraph first = blocks.first as MdParagraph;
      expect(
        (first.inlines.first as MdText).text,
        contains('<|TreeFoldStart|>'),
        reason: '宁可显示原文，也不许把内容吞掉',
      );
      // 紧跟一行提示
      expect(blocks[1], isA<MdFoldNote>());
      // 后面的内容照常解析（没被折叠块吃掉）
      expect(
        blocks.whereType<MdParagraph>().length,
        greaterThanOrEqualTo(2),
        reason: '标记之后的内容必须继续按普通块解析',
      );
      expect(
        blocks.whereType<MdFold>(),
        isEmpty,
        reason: '未配对不产折叠块',
      );
    });

    test('孤立的结束标记：同样原样显示 + 说明（顺序错误不静默）', () {
      final List<MdBlock> blocks = blocksOf(
        '<|/TreeFoldEnd|>\n'
        '后面的正文\n',
      );
      final MdParagraph first = blocks.first as MdParagraph;
      expect(
        (first.inlines.first as MdText).text,
        contains('/TreeFoldEnd'),
      );
      expect(blocks[1], isA<MdFoldNote>());
      expect(blocks.whereType<MdFold>(), isEmpty);
    });

    test('折叠内容里可以有任意块（代码块 / 列表 / 标题都行）', () {
      final MdFold fold = firstFold(
        '<|TreeFoldStart|> 混合\n'
        '## 小标题\n'
        '- 甲\n'
        '- 乙\n'
        '```dart\nvoid main() {}\n```\n'
        '<|/TreeFoldEnd|>\n',
      );
      final List<Type> kinds =
          fold.blocks.map((MdBlock b) => b.runtimeType).toList();
      expect(kinds, contains(MdHeading));
      expect(kinds, contains(MdList));
      expect(kinds, contains(MdCodeBlock));
    });

    test('大小写敏感：`treefoldstart` 不认（清单里写的是什么就认什么）', () {
      final List<MdBlock> blocks = blocksOf(
        '<|treefoldstart|> 小写\n'
        'x\n'
        '<|/treefoldend|>\n',
      );
      expect(blocks.whereType<MdFold>(), isEmpty);
    });
  });

  group('默认展开口径（用户 2026-12-14 拍板：默认收起）', () {
    test('不论块数多少，默认都是收起', () {
      expect(foldDefaultExpanded(1), isFalse);
      expect(foldDefaultExpanded(2), isFalse);
      expect(foldDefaultExpanded(19), isFalse);
      expect(foldDefaultExpanded(20), isFalse);
      expect(foldDefaultExpanded(200), isFalse);
    });

    test('键里带标题、块数与层（三者任一变了就是另一个折叠块）', () {
      final String a = foldExpandKey(title: 'A', blockCount: 3, depth: 0);
      final String b = foldExpandKey(title: 'B', blockCount: 3, depth: 0);
      final String c = foldExpandKey(title: 'A', blockCount: 4, depth: 0);
      final String d = foldExpandKey(title: 'A', blockCount: 3, depth: 1);
      expect(<String>{a, b, c, d}, hasLength(4));
    });

    test('空标题与默认文案同键（用户看到的标题一样，展开态就该一样）', () {
      expect(
        foldExpandKey(title: '', blockCount: 2, depth: 0),
        foldExpandKey(title: kFoldDefaultTitle, blockCount: 2, depth: 0),
      );
    });

    test('键里**不带正文**：同样标题块数的两段不同内容共用一个展开态', () {
      // 这条钉的是"流式追加时展开态不乱跳"：正文一变就换键的话，
      // 用户点开的折叠块会在下一帧自己收回去。
      expect(
        foldExpandKey(title: '同标题', blockCount: 2, depth: 0),
        foldExpandKey(title: '同标题', blockCount: 2, depth: 0),
      );
    });
  });

  group('渲染（T4-2）', () {
    Widget host(String data, {double width = 520}) {
      return MaterialApp(
        theme: AppTheme.light(const Color(0xFF00FF8C)),
        home: Scaffold(
          body: Padding(
            padding: const EdgeInsets.all(16),
            child: SizedBox(
              width: width,
              child: MarkdownText(data: data, fontSize: 14, height: 1.55),
            ),
          ),
        ),
      );
    }

    testWidgets('默认收起：只有标题与块数在屏上，内容不建', (WidgetTester tester) async {
      await tester.pumpWidget(host(
        '<|TreeFoldStart|> 一组细节\n'
        '里面的第一段\n'
        '<|/TreeFoldEnd|>\n',
      ));
      await tester.pumpAndSettle();

      expect(find.text('一组细节'), findsOneWidget);
      expect(find.text('1 块'), findsOneWidget, reason: '标题右侧给块数');
      expect(find.text('里面的第一段'), findsNothing, reason: '默认收起（用户 2026-12-14）');
      expect(find.byIcon(Icons.chevron_right), findsOneWidget, reason: '收起朝右');
    });

    testWidgets('点标题展开 / 再点收起（内容真的出现又消失）', (WidgetTester tester) async {
      await tester.pumpWidget(host(
        '<|TreeFoldStart|> 可收起\n'
        '里面的秘密\n'
        '<|/TreeFoldEnd|>\n',
      ));
      await tester.pumpAndSettle();
      expect(find.text('里面的秘密'), findsNothing, reason: '默认收起');

      await tester.tap(find.text('可收起'));
      await tester.pumpAndSettle();
      expect(find.text('里面的秘密'), findsOneWidget, reason: '点了展开');
      expect(find.byIcon(Icons.expand_more), findsOneWidget, reason: '展开朝下');
      expect(find.text('1 块'), findsOneWidget, reason: '块数一直在');

      await tester.tap(find.text('可收起'));
      await tester.pumpAndSettle();
      expect(find.text('里面的秘密'), findsNothing, reason: '再点收起');
    });

    testWidgets('展开态进 RowExpandStore（标尺读同一份）', (WidgetTester tester) async {
      const String src = '<|TreeFoldStart|> 共享态\n'
          '内容\n'
          '<|/TreeFoldEnd|>\n';
      await tester.pumpWidget(host(src));
      await tester.pumpAndSettle();

      final String key = foldExpandKey(title: '共享态', blockCount: 1, depth: 0);
      expect(
        RowExpandStore.instance.isExpanded(key, fallback: foldDefaultExpanded(1)),
        isFalse,
        reason: '没点过时按默认口径（收起）',
      );

      await tester.tap(find.text('共享态'));
      await tester.pumpAndSettle();
      expect(
        RowExpandStore.instance.isExpanded(key, fallback: false),
        isTrue,
        reason: '点过之后以 store 为准（标尺要读得到）',
      );
    });

    testWidgets('空标题显示「展开详情」', (WidgetTester tester) async {
      await tester.pumpWidget(host(
        '<|TreeFoldStart|>\n'
        'x\n'
        '<|/TreeFoldEnd|>\n',
      ));
      await tester.pumpAndSettle();
      expect(find.text('展开详情'), findsOneWidget);
    });

    testWidgets('未配对的灰字提示可见，且原文没丢', (WidgetTester tester) async {
      await tester.pumpWidget(host(
        '<|TreeFoldStart|> 漏了结束\n'
        '正文\n',
      ));
      await tester.pumpAndSettle();
      expect(find.textContaining('<|TreeFoldStart|>'), findsOneWidget);
      expect(find.textContaining('折标记未配对'), findsOneWidget);
      expect(find.text('正文'), findsOneWidget);
    });

    testWidgets('块数很多也照样默认收起（块数不再影响默认口径）', (WidgetTester tester) async {
      final StringBuffer body = StringBuffer();
      for (int i = 0; i < 25; i++) {
        body.writeln('第 $i 段');
        body.writeln();
      }
      await tester.pumpWidget(host(
        '<|TreeFoldStart|> 很长\n$body<|/TreeFoldEnd|>\n',
      ));
      await tester.pumpAndSettle();
      expect(find.text('第 0 段'), findsNothing, reason: '默认收起');
      expect(find.text('25 块'), findsOneWidget);
    });

    testWidgets('嵌套折叠：内层也能各自展开 / 收起（互不影响）', (WidgetTester tester) async {
      await tester.pumpWidget(host(
        '<|TreeFoldStart|> 外层\n'
        '外层字\n'
        '<|TreeFoldStart|> 内层\n'
        '内层字\n'
        '<|/TreeFoldEnd|>\n'
        '<|/TreeFoldEnd|>\n',
      ));
      await tester.pumpAndSettle();
      // 两层都默认收起 ⇒ 外层的内容（包括内层的头行）都不建
      expect(find.text('内层字'), findsNothing);
      expect(find.text('外层字'), findsNothing);

      await tester.tap(find.text('外层'));
      await tester.pumpAndSettle();
      expect(find.text('外层字'), findsOneWidget, reason: '展开外层');
      expect(find.text('内层'), findsOneWidget, reason: '内层的头行随外层一起出现');
      expect(find.text('内层字'), findsNothing, reason: '内层仍按自己的默认（收起）');

      await tester.tap(find.text('内层'));
      await tester.pumpAndSettle();
      expect(find.text('内层字'), findsOneWidget, reason: '收内层与展开内层互不影响外层');

      await tester.tap(find.text('内层'));
      await tester.pumpAndSettle();
      expect(find.text('内层字'), findsNothing);
      expect(find.text('外层字'), findsOneWidget, reason: '收内层不动外层');
    });
  });

  group('标尺（标尺与实测同源，展开/收起都 ≤2px）', () {
    Widget host(String data, {double width = 520}) {
      return MaterialApp(
        theme: AppTheme.light(const Color(0xFF00FF8C)),
        home: Scaffold(
          body: Padding(
            padding: const EdgeInsets.all(16),
            child: SizedBox(
              width: width,
              child: MarkdownText(data: data, fontSize: 14, height: 1.55),
            ),
          ),
        ),
      );
    }

    testWidgets('默认收起态：预排与实测一致', (WidgetTester tester) async {
      const String src = '<|TreeFoldStart|> 标题一行\n'
          '里面的正文，长度足够折一到两行，用来验证标尺与实测。\n'
          '\n'
          '第二段。\n'
          '<|/TreeFoldEnd|>\n';
      await tester.pumpWidget(host(src));
      await tester.pumpAndSettle();

      final BuildContext context = tester.element(find.byType(MarkdownText));
      final MdStyles styles =
          MdStyles.of(context, fontSize: 14, height: 1.55);
      final double measured = tester.getSize(find.byType(MarkdownText)).height;
      final double predicted = MdMetrics.of(src).measureHeight(520, styles);
      expect(
        (predicted - measured).abs(),
        lessThan(2),
        reason: 'predicted=$predicted measured=$measured'
            '（折叠块的头行高度必须与渲染同一算式）',
      );
    });

    testWidgets('展开 / 收起两种态各自都对得上（缓存键必须带展开态）', (WidgetTester tester) async {
      const String src = '<|TreeFoldStart|> 标题\n'
          '这一段很长，收起之后整块应该明显变矮，否则说明高度缓存拿了旧值。\n'
          '这一段也很长，收起之后整块应该明显变矮，否则说明高度缓存拿了旧值。\n'
          '这一段还是很长，收起之后整块应该明显变矮。\n'
          '<|/TreeFoldEnd|>\n';
      await tester.pumpWidget(host(src));
      await tester.pumpAndSettle();

      final BuildContext context = tester.element(find.byType(MarkdownText));
      final MdStyles styles =
          MdStyles.of(context, fontSize: 14, height: 1.55);

      // ① 默认收起：先量
      final double collapsedPredicted =
          MdMetrics.of(src).measureHeight(520, styles);
      final double collapsedMeasured =
          tester.getSize(find.byType(MarkdownText)).height;
      expect(
        (collapsedPredicted - collapsedMeasured).abs(),
        lessThan(2),
        reason: 'predicted=$collapsedPredicted measured=$collapsedMeasured',
      );

      // ② 点开：变高，且仍然对得上
      await tester.tap(find.text('标题'));
      await tester.pumpAndSettle();

      final double expandedPredicted =
          MdMetrics.of(src).measureHeight(520, styles);
      final double expandedMeasured =
          tester.getSize(find.byType(MarkdownText)).height;

      expect(
        expandedPredicted,
        greaterThan(collapsedPredicted + 20),
        reason: '展开后预排必须变高（否则键里没带展开态，命中收起时的缓存）',
      );
      expect(
        (expandedPredicted - expandedMeasured).abs(),
        lessThan(2),
        reason: 'predicted=$expandedPredicted measured=$expandedMeasured',
      );
    });

    test('结构指纹带上标题长度 / 层 / 子块数（不同折叠块不许碰撞）', () {
      final String a = '<|TreeFoldStart|> 短\nx\n<|/TreeFoldEnd|>\n';
      final String b = '<|TreeFoldStart|> 长很多很多很多\nx\n<|/TreeFoldEnd|>\n';
      expect(
        MdMetrics.of(a).structureKey,
        isNot(MdMetrics.of(b).structureKey),
        reason: '标题长度决定头行宽度，必须进指纹',
      );
    });
  });
}
