import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:tree_ui_default/ui/services/chunked_text_source.dart';
import 'package:tree_ui_default/ui/services/code_highlight.dart';

/// **性能门禁**：一份 112 KB / 2721 行的 Dart 源码，全文一次性布局要多久。
///
/// 用户 2026-12-13：「虽然只有 112k，但打开时还是要 10s+，且打开期间整个 UI 卡住」。
/// 这条用例把**根因**钉成可回归的数字，同时守住修法：
///
/// - 实测（本机 · flutter test · 软件渲染）：全文 2721 行首帧布局
///   **可编辑 TextField 691ms / 只读 SelectableText 549ms**；单帧重建 0~1ms。
///   真机放大到 10s+ 与这个量级相符（真机还要叠行号槽逐行 `TextPainter` 量宽 +
///   高亮 span + 软件光栅化）。
/// - 因此"打开慢"**不是 IO、不是词法**（词法实测 25ms），是**一次性布局全文**。
///   修法就是分块阈值不再把 100+ KB 的文件放进"全文可编辑"那条路。
void main() {
  late String sample;

  setUpAll(() {
    // 用户给的样本在桌面仓根的 `.input/`（本用例跑在 plugins/tree.ui.default/）
    final File given = File('../../.input/20261213/main_page.dart');
    if (given.existsSync()) {
      sample = given.readAsStringSync();
    } else {
      // 没有样本也要能跑：合成一份行数与字符量相当的 Dart 风格文本
      final StringBuffer buffer = StringBuffer();
      for (int i = 0; i < 2565; i++) {
        buffer.writeln(
          '  // 第 $i 行注释，用来凑字符量与行数\n'
          '  final String name$i = \'value-$i\';',
        );
      }
      sample = buffer.toString();
    }
  });

  const CodeTheme theme = CodeTheme(
    keyword: Colors.purple,
    type: Colors.teal,
    string: Colors.green,
    comment: Colors.grey,
    number: Colors.orange,
    annotation: Colors.blue,
    function: Colors.indigo,
  );

  Widget host(Widget child) => MaterialApp(
    home: Scaffold(body: SizedBox(width: 900, height: 620, child: child)),
  );

  /// 全文布局的**单次**成本（测试环境下；真机更慢）。
  Future<int> measureFullLayout(WidgetTester tester, Widget child) async {
    final Stopwatch sw = Stopwatch()..start();
    await tester.pumpWidget(host(child));
    sw.stop();
    return sw.elapsedMilliseconds;
  }

  testWidgets('全文一次性布局是"打开卡住"的根因（且分块阈值必须挡住它）', (
    WidgetTester tester,
  ) async {
    // 预热：首次布局含 JIT / 字体，单跑一次不计入（否则会把预热误判成性能问题）
    await tester.pumpWidget(
      host(const SingleChildScrollView(child: SelectableText('warm up'))),
    );
    await tester.pump();

    final TextSpan span = buildCodeTextSpan(
      text: sample,
      language: kDartLanguage,
      theme: theme,
      baseStyle: const TextStyle(fontSize: 13, height: 1.45),
    );
    final int readonlyMs = await measureFullLayout(
      tester,
      SingleChildScrollView(
        padding: const EdgeInsets.all(12),
        child: SelectableText.rich(span),
      ),
    );

    final CodeEditingController editing = CodeEditingController(
      language: kDartLanguage,
      text: sample,
    );
    final int editableMs = await measureFullLayout(
      tester,
      TextField(
        controller: editing,
        maxLines: null,
        expands: true,
        style: const TextStyle(fontSize: 13, height: 1.45),
        decoration: const InputDecoration(
          isDense: true,
          border: InputBorder.none,
          contentPadding: EdgeInsets.all(12),
        ),
      ),
    );

    final int lineCount = '\n'.allMatches(sample).length + 1;
    // ignore: avoid_print
    print('PERF 全文 $lineCount 行首帧布局：只读 ${readonlyMs}ms / 可编辑 ${editableMs}ms');

    // ① 断言"一次性布局全文确实很贵"——这是修法的依据。若哪天 Flutter 把它优化到
    //    几十毫秒，这条会红，那时应当重新评估分块阈值（而不是删掉这条用例）。
    expect(
      editableMs + readonlyMs,
      greaterThan(300),
      reason: '全文布局实测 $readonlyMs+$editableMs ms；明显变快说明前提变了，'
          '要重新评估分块阈值而不是放任这条门禁失效',
    );

    // ② **门禁**：这类文件必须被分块阈值挡住（不许进"全文可编辑"那条路）
    expect(
      ChunkedTextSource.shouldChunk(sample.length),
      isTrue,
      reason: '${sample.length} 字符（112 KB 量级）必须走分块浏览，否则打开就卡',
    );
    expect(
      ChunkedTextSource.shouldChunk(10 * 1024),
      isFalse,
      reason: '小文件仍走老路（整份读，零行为变化）',
    );
  });
}
