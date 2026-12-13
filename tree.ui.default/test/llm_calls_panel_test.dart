import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:tree_ui_default/ui/services/context_reading_store.dart';
import 'package:tree_ui_default/ui/services/conversation_view.dart';
import 'package:tree_ui_default/ui/widgets/llm_calls_panel.dart';

/// 右栏「LLM 调用」窗的接线测试：账本 → 汇总 / 图例（按 来源 × 模型 分组）/ 分页
/// + **上下文读数条**（用户 2026-12-06：从对话页搬到这一窗）。
void main() {
  late Directory tempDir;
  late String usagePath;

  setUp(() {
    tempDir = Directory.systemTemp.createTempSync('tree_llm_calls_');
    usagePath = '${tempDir.path}${Platform.pathSeparator}usage.jsonl';
    ContextReadingStore.instance.resetForTest();
  });

  tearDown(() {
    ContextReadingStore.instance.resetForTest();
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
    int? builtinToolCalls,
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
        // 加法键：不传就**不写这个键**（老账本的形状），与核心侧口径一致。
        'builtin_tool_calls': ?builtinToolCalls,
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

  group('上下文读数条（用户 2026-12-06：从对话页搬到这一窗）', () {
    testWidgets('中栏发布的那条优先：显示 输入 / 上限 与进度条',
        (WidgetTester tester) async {
      writeLedger(<String>[
        line(
          at: '2026-12-06T10:00:00',
          source: 'turn',
          model: 'qwen3',
          prompt: 999,
        ),
      ]);
      await pumpPanel(tester);

      ContextReadingStore.instance.publish(
        owner: 'panel-test',
        agentId: 'a1',
        sessionId: 'session_default',
        reading: const ContextReading(promptTokens: 1200, maxTokens: 64000),
      );
      await tester.pump();

      final Finder bar =
          find.byKey(const ValueKey<String>('llm-calls-context'));
      expect(bar, findsOneWidget, reason: '读数条就在这一窗里（对话页不再有它）');
      expect(find.text('上下文'), findsOneWidget);
      expect(find.text('1.2k / 64.0k'), findsOneWidget);
      expect(
        find.descendant(of: bar, matching: find.byType(LinearProgressIndicator)),
        findsOneWidget,
        reason: '有上限才画进度条',
      );
    });

    testWidgets('中栏没发布过：退到账本里最近一次 turn 的输入长度（只有分子）',
        (WidgetTester tester) async {
      writeLedger(<String>[
        line(
          at: '2026-12-06T10:00:00',
          source: 'turn',
          model: 'qwen3',
          prompt: 1000,
        ),
        line(
          at: '2026-12-06T10:05:00',
          source: 'compact',
          model: 'qwen3',
          prompt: 9000,
        ),
        line(
          at: '2026-12-06T10:01:00',
          source: 'turn',
          model: 'qwen3',
          prompt: 2500,
        ),
      ]);
      await pumpPanel(tester);

      expect(find.text('2.5k'), findsOneWidget,
          reason: '取最近一次 turn 的输入，不被压缩那笔带偏');
      expect(
        find.descendant(
          of: find.byKey(const ValueKey<String>('llm-calls-context')),
          matching: find.byType(LinearProgressIndicator),
        ),
        findsNothing,
        reason: '账本里没有上限 → 不画进度条，也不编一个分母',
      );
    });

    testWidgets('换会话 = 换读数：不把上一个会话的数字留在屏上',
        (WidgetTester tester) async {
      writeLedger(<String>[
        line(
          at: '2026-12-06T10:00:00',
          source: 'turn',
          model: 'qwen3',
          prompt: 1000,
        ),
      ]);
      await pumpPanel(tester);
      ContextReadingStore.instance.publish(
        owner: 'panel-test',
        agentId: 'a1',
        sessionId: 'session_default',
        reading: const ContextReading(promptTokens: 1200, maxTokens: 64000),
      );
      await tester.pump();
      expect(find.text('1.2k / 64.0k'), findsOneWidget);

      // 切到另一个会话（同一个 agent）：那个会话没发布过读数 ⇒ 走这一窗的账本兜底
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 520,
              height: 760,
              child: LlmCallsPanel(
                agentId: 'a1',
                sessionId: 'session_other',
                usageFileOverride: usagePath,
              ),
            ),
          ),
        ),
      );
      for (int i = 0; i < 10; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump();
      }
      expect(find.text('1.2k / 64.0k'), findsNothing,
          reason: '上一个会话的读数不许串到这一屏');
      expect(
        find.descendant(
          of: find.byKey(const ValueKey<String>('llm-calls-context')),
          matching: find.text('1.0k'),
        ),
        findsOneWidget,
        reason: '退到本会话账本的兜底（汇总条上那个 1.0k 是另一处）',
      );
    });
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

  // ── 三口径：① 请求次数 / ② 内置工具次数 / ③ 计费 token ────────────────
  group('三口径（用户 2026-12-12 拍板 P3）', () {
    testWidgets('② 内置工具次数：汇总合计 + 每行一列，与账本读数一致',
        (WidgetTester tester) async {
      writeLedger(<String>[
        // ① 第 1 次请求：这一跳端点跑了 3 次内置工具
        line(
          at: '2026-12-12T10:00:00',
          source: 'turn',
          model: 'gpt-5',
          prompt: 1000,
          completion: 100,
          builtinToolCalls: 3,
        ),
        // ① 第 2 次请求：没有内置工具（老账本形状，没有这个键）
        line(
          at: '2026-12-12T10:01:00',
          source: 'turn',
          model: 'gpt-5',
          prompt: 2000,
          completion: 200,
        ),
        // ① 第 3 次请求：2 次
        line(
          at: '2026-12-12T10:02:00',
          source: 'turn',
          model: 'gpt-5',
          prompt: 3000,
          completion: 300,
          builtinToolCalls: 2,
        ),
      ]);

      await pumpPanel(tester);

      // ① 请求次数：3 行 = 3 次（不受工具次数影响）
      expect(find.text('共 3 次 · 每页 20 条'), findsOneWidget);
      // ② 汇总合计 = 3 + 0 + 2 = 5
      final Finder summary =
          find.byKey(const ValueKey<String>('llm-calls-builtin-summary'));
      expect(summary, findsOneWidget);
      expect(
        find.descendant(of: summary, matching: find.text('5 次')),
        findsOneWidget,
        reason: '汇总与账本逐条读数之和一致',
      );
      // 每行一列：3 次 / —（0 次显示占位）/ 2 次
      expect(find.text('工具 3'), findsOneWidget);
      expect(find.text('工具 2'), findsOneWidget);
    });

    testWidgets('账本里完全没有内置工具次数 ⇒ 汇总不出现（零变化）',
        (WidgetTester tester) async {
      writeLedger(<String>[
        line(
          at: '2026-12-12T10:00:00',
          source: 'turn',
          model: 'qwen3',
          prompt: 1000,
        ),
      ]);
      await pumpPanel(tester);
      expect(
        find.byKey(const ValueKey<String>('llm-calls-builtin-summary')),
        findsNothing,
        reason: '0 次时不占位置：界面与改动前一致',
      );
      expect(find.textContaining('工具 '), findsNothing);
    });

    testWidgets('展开明细：内置工具与 token 是两格（不混算）',
        (WidgetTester tester) async {
      writeLedger(<String>[
        line(
          at: '2026-12-12T10:00:00',
          source: 'turn',
          model: 'gpt-5',
          prompt: 1000,
          completion: 100,
          builtinToolCalls: 4,
        ),
      ]);
      await pumpPanel(tester);
      await tester.tap(find.text('1,100 tok'));
      await tester.pumpAndSettle();

      // 汇总条与展开明细里各有一个「内置工具」标签：明细那一格才是要断言的对象。
      expect(
        find.text('内置工具'),
        findsNWidgets(2),
        reason: '汇总一格 + 明细一格（两个入口都能看到这条读数）',
      );
      expect(find.text('4 次'), findsWidgets, reason: '② 的读数');
      expect(find.text('总计'), findsOneWidget, reason: '③ 的 token 合计另有一格');
      expect(
        find.text('1,100'),
        findsOneWidget,
        reason: '③ 的合计仍是 1000 + 100，不被工具次数污染',
      );
    });

    testWidgets('筛选某个来源后，② 跟着一起收敛', (WidgetTester tester) async {
      writeLedger(<String>[
        line(
          at: '2026-12-12T10:00:00',
          source: 'turn',
          model: 'gpt-5',
          prompt: 1000,
          builtinToolCalls: 2,
        ),
        line(
          at: '2026-12-12T10:01:00',
          source: 'compact',
          model: 'gpt-5',
          prompt: 9000,
          builtinToolCalls: 7,
        ),
      ]);
      await pumpPanel(tester);
      expect(
        find.descendant(
          of: find.byKey(const ValueKey<String>('llm-calls-builtin-summary')),
          matching: find.text('9 次'),
        ),
        findsOneWidget,
        reason: '全部来源：2 + 7',
      );

      await tester.tap(
        find.byKey(const ValueKey<String>('llm-calls-source-filter')),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('内置压缩').last);
      await tester.pumpAndSettle();

      expect(
        find.descendant(
          of: find.byKey(const ValueKey<String>('llm-calls-builtin-summary')),
          matching: find.text('7 次'),
        ),
        findsOneWidget,
        reason: '筛选后只算内置压缩那一笔',
      );
    });
  });
}
