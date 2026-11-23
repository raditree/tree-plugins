import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:tree_ui_default/ui/widgets/llm_calls_panel.dart';

/// 右栏「LLM 调用」窗的接线测试：账本 → 汇总 / 图例（按 来源 × 模型 分组）/ 分页。
void main() {
  late Directory tempDir;
  late String usagePath;

  setUp(() {
    tempDir = Directory.systemTemp.createTempSync('tree_llm_calls_');
    usagePath = '${tempDir.path}${Platform.pathSeparator}usage.jsonl';
  });

  tearDown(() {
    try {
      if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
    } catch (_) {}
  });

  String line({
    required String at,
    required String source,
    required String model,
    required int prompt,
    int completion = 100,
    int? durationMs = 500,
  }) =>
      jsonEncode(<String, dynamic>{
        'at': at,
        'source': source,
        'model': model,
        'prompt_tokens': prompt,
        'cached_tokens': null,
        'completion_tokens': completion,
        'estimated': false,
        'duration_ms': durationMs,
      });

  void writeLedger(List<String> lines) {
    File(usagePath).writeAsStringSync('${lines.join('\n')}\n');
  }

  Future<void> pumpPanel(WidgetTester tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: 520,
            height: 760,
            child: LlmCallsPanel(
              agentId: 'a1',
              sessionId: 'session_default',
              usageFileOverride: usagePath,
            ),
          ),
        ),
      ),
    );
    // 真文件 I/O：多飞几轮再断言（与 usage_log_files_test 同一套路）。
    for (int i = 0; i < 10; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump();
    }
  }

  testWidgets('分页：25 条 → 第 1/2 页各 20 条，翻页到第 2 页', (WidgetTester tester) async {
    writeLedger(<String>[
      for (int i = 1; i <= 25; i++)
        line(
          at: '2026-11-23T10:${i.toString().padLeft(2, '0')}:00',
          source: 'turn',
          model: 'qwen3',
          prompt: i * 100,
          completion: 0,
          durationMs: i * 10,
        ),
    ]);

    await pumpPanel(tester);

    expect(find.text('共 25 次 · 每页 20 条'), findsOneWidget);
    expect(find.text('1 / 2'), findsOneWidget);
    // 最新一条（第 25 次，输入 2500）在列表里；最早一页的 100 不在。
    expect(find.text('2,500 tok'), findsOneWidget);
    expect(find.text('100 tok'), findsNothing);

    await tester.tap(find.byKey(const ValueKey<String>('llm-calls-page-next')));
    await tester.pump();

    expect(find.text('2 / 2'), findsOneWidget);
    expect(find.text('100 tok'), findsOneWidget);
    expect(find.text('2,500 tok'), findsNothing);
  });

  testWidgets('图例按 (来源, 模型) 分组：同模型不同来源是两条线', (WidgetTester tester) async {
    writeLedger(<String>[
      line(
        at: '2026-11-23T10:00:00',
        source: 'turn',
        model: 'qwen3',
        prompt: 1000,
      ),
      line(
        at: '2026-11-23T10:01:00',
        source: 'compact',
        model: 'qwen3',
        prompt: 9000,
      ),
      line(
        at: '2026-11-23T10:02:00',
        source: 'turn',
        model: 'gpt-5',
        prompt: 2000,
      ),
      line(
        at: '2026-11-23T10:03:00',
        source: 'turn',
        model: 'qwen3',
        prompt: 3000,
      ),
    ]);

    await pumpPanel(tester);

    expect(find.text('对话 · qwen3（2 次）'), findsOneWidget);
    expect(find.text('内置压缩 · qwen3（1 次）'), findsOneWidget);
    expect(find.text('对话 · gpt-5（1 次）'), findsOneWidget);
  });

  testWidgets('来源筛选后图与表一起收敛', (WidgetTester tester) async {
    writeLedger(<String>[
      line(
        at: '2026-11-23T10:00:00',
        source: 'turn',
        model: 'qwen3',
        prompt: 1000,
      ),
      line(
        at: '2026-11-23T10:01:00',
        source: 'compact',
        model: 'qwen3',
        prompt: 9000,
      ),
    ]);

    await pumpPanel(tester);
    expect(find.text('共 2 次 · 每页 20 条'), findsOneWidget);

    // 打开来源下拉并选「内置压缩」
    await tester.tap(find.byKey(const ValueKey<String>('llm-calls-source-filter')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('内置压缩').last);
    await tester.pumpAndSettle();

    expect(find.text('共 1 次 · 每页 20 条'), findsOneWidget);
    expect(find.text('对话 · qwen3（1 次）'), findsNothing);
    expect(find.text('内置压缩 · qwen3（1 次）'), findsOneWidget);
  });

  testWidgets('账本不存在：给可读原因，不抛不红', (WidgetTester tester) async {
    await pumpPanel(tester);
    expect(find.textContaining('还没有 usage.jsonl'), findsOneWidget);
  });

  testWidgets('明细默认收起，点行展开全部字段', (WidgetTester tester) async {
    writeLedger(<String>[
      line(
        at: '2026-11-23T10:00:00',
        source: 'turn',
        model: 'qwen3',
        prompt: 1000,
        completion: 100,
        durationMs: 832,
      ),
    ]);

    await pumpPanel(tester);
    expect(find.text('缓存命中'), findsNothing);

    await tester.tap(find.text('1,100 tok'));
    await tester.pumpAndSettle();

    expect(find.text('缓存命中'), findsOneWidget);
    expect(find.text('输入'), findsWidgets);
    expect(find.text('输出'), findsWidgets);
    expect(find.text('总计'), findsOneWidget);
    expect(find.text('832ms'), findsWidgets);
    expect(find.text('端点返回'), findsOneWidget);
  });
}
