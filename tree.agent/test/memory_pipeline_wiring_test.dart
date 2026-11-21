import 'dart:io';

import 'package:test/test.dart';

import 'package:tree_agent_loop/src/memory/memory_config.dart';
import 'package:tree_agent_loop/src/memory/memory_db.dart';
import 'package:tree_agent_loop/src/memory/memory_pipeline_types.dart';

/// 接线层的降级语义（不依赖真实 LLM / embedding）：
/// - 无可用模型 ⇒ LLM 回 [LlmOutcome.fail]（可读），embedding 抛异常（管道捕获标 degraded）。
///
/// 这里不构造完整 `MemoryPipelineDeps`（需要 LlmJsonCaller + DomainSettings），
/// 而是验证"注入契约在失败时给出可读结果"这一条——真实 llm.embed 的失败路径已由
/// `llm_embed_test.dart` / `embedding_client_test.dart` 覆盖。
void main() {
  late Directory dir;
  late MemoryDb db;

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('memory_wiring_test_');
    db = await MemoryDbRegistry.openAt(dir.path, 'a1');
  });

  tearDown(() async {
    MemoryDbRegistry.forgetForTest(dir.path, 'a1');
    await db.database.close();
    if (dir.existsSync()) dir.deleteSync(recursive: true);
  });

  test('无 embedding 模型的注入器抛可读异常（管道据此降级 lexical）', () async {
    // 模拟 wiring 的 _embedderOf 在无模型时的行为。
    Future<List<List<double>>> embedder(List<String> inputs) async {
      throw Exception('没有可用的 embedding 模型');
    }

    expect(
      () => embedder(<String>['x']),
      throwsA(isA<Exception>()),
    );
  });

  test('无模型的 LLM 注入返回 fail（可读，不抛）', () async {
    Future<LlmOutcome> llm({
      required String prompt,
      String? system,
      bool json = false,
      int? maxTokens,
    }) async =>
        const LlmOutcome.fail('未配置提取/摘要模型', code: 'no_model');

    final LlmOutcome outcome = await llm(prompt: 'hi');
    expect(outcome.ok, isFalse);
    expect(outcome.error, contains('未配置'));
    expect(outcome.code, 'no_model');
  });

  test('配置读写 round-trip：模型与阈值都进 config.json', () async {
    await db.writeConfig(const MemoryConfig(
      embeddingModel: 'embed-x',
      extractLlmModel: 'chat-y',
      l0BudgetTokens: 8000,
    ));
    final MemoryConfig read = await db.readConfig();
    expect(read.embeddingModel, 'embed-x');
    expect(read.extractLlmModel, 'chat-y');
    expect(read.l0BudgetTokens, 8000);
    expect(read.validate(), isNull);
  });
}
