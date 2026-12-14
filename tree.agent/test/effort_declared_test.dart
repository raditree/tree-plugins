import 'package:test/test.dart';
import 'package:tree_agent_loop/src/llm/llm_types.dart';
import 'package:tree_agent_loop/src/llm/openai_codec.dart';
import 'package:tree_agent_loop/src/llm/responses_codec.dart';
import 'package:tree_agent_loop/src/model_meta.dart';

void main() {
  group('思考档位：端点声明驱动（2026-12-14 三家实测）', () {
    LlmRequest req({String? effort, List<String> declared = const <String>[]}) =>
        LlmRequest(
          model: 'm',
          messages: <LlmMessage>[
            LlmMessage(role: LlmRole.user, content: 'hi'),
          ],
          reasoningEffort: effort,
          declaredEfforts: declared,
        );

    test('未配置档位 ⇒ 一个字节都不发（零变化）', () {
      expect(req().effectiveEffort, isNull);
      expect(OpenAiCodec.requestBody(req(), stream: true).containsKey('reasoning_effort'), isFalse);
      expect(
        ResponsesCodec().requestBody(req(), stream: true).containsKey('reasoning'),
        isFalse,
      );
    });

    test('端点未声明 ⇒ 原样发（无从判断，不瞎猜）', () {
      expect(req(effort: 'max').effectiveEffort, 'max');
      expect(req(effort: 'ultra').effectiveEffort, 'ultra');
    });

    test('声明里有 ⇒ 用声明里的写法（大小写归一）', () {
      expect(req(effort: 'MAX', declared: <String>['low', 'high', 'max'])
          .effectiveEffort, 'max');
    });

    test('声明里没有 ⇒ 退到 max，再退到声明首个', () {
      // Moonshot kimi-k3.1-pro 实测：none / minimal 直接 400
      expect(req(effort: 'none', declared: <String>['low', 'high', 'max'])
          .effectiveEffort, 'max');
      // 声明里没有 max ⇒ 取第一个（grok 的 max 会被静默降成 xhigh）
      expect(
        req(effort: 'max',
                declared: <String>['low', 'medium', 'high', 'xhigh'])
            .effectiveEffort,
        'low',
      );
    });

    test('裁剪后真的进了请求体（两个协议都算）', () {
      final LlmRequest r =
          req(effort: 'none', declared: <String>['low', 'high', 'max']);
      expect(OpenAiCodec.requestBody(r, stream: true)['reasoning_effort'], 'max');
      final Map<String, dynamic> body =
          ResponsesCodec().requestBody(r, stream: true);
      expect((body['reasoning'] as Map)['effort'], 'max');
    });
  });

  group('档位发现：supports_reasoning 布尔（Moonshot 实测出的 bug）', () {
    test('只有 supports_reasoning=true 的模型判为"支持思考"', () {
      // kimi-k2.6 / kimi-k2.7-code 的真实形状：会思考，但不声明可选档位
      final ModelMeta meta = parseModelMetaEntry(
        <String, Object?>{
          'id': 'kimi-k2.6',
          'supports_reasoning': true,
          'context_length': 262144,
        },
        modelId: 'kimi-k2.6',
        fetchedAt: 'now',
      );
      expect(meta.reasoningSupported, isTrue);
      expect(meta.reasoningEffortOptions, isEmpty); // 确实没有档位可选
    });

    test('Moonshot 四套并列的档位键都能读出（valid_efforts）', () {
      final ModelMeta meta = parseModelMetaEntry(
        <String, Object?>{
          'id': 'kimi-k3.1-pro',
          'supports_reasoning': true,
          'think_efforts': <String, Object?>{
            'support': true,
            'valid_efforts': <String>['low', 'high', 'max'],
            'default_effort': 'max',
          },
          'reasoning': <String, Object?>{
            'type': 'only',
            'effort': <String, Object?>{
              'valid': <String>['low', 'high', 'max'],
              'default': 'max',
            },
          },
        },
        modelId: 'kimi-k3.1-pro',
        fetchedAt: 'now',
      );
      expect(meta.reasoningEffortOptions, <String>['low', 'high', 'max']);
      expect(meta.reasoningSupported, isTrue);
    });
  });

  group('思考正文：item 里的 content 数组（DeepSeek/Together/DeepInfra）', () {
    test('没有思考增量时，从 reasoning item 的 content 补发正文', () {
      final ResponsesCodec codec = ResponsesCodec();
      final List<String> texts = <String>[];
      for (final LlmStreamEvent e in codec.decodeChunk(
        '{"type":"response.output_item.done","item":{"id":"rs_1",'
        '"type":"reasoning","content":[{"type":"reasoning_text",'
        '"text":"先算 1+1"}],"summary":[]}}',
      )) {
        if (e is LlmThinkingDelta) texts.add(e.text);
      }
      expect(texts, <String>['先算 1+1']);
    });

    test('已有思考增量时不再重复补发', () {
      final ResponsesCodec codec = ResponsesCodec();
      // 先来一路 delta
      codec.decodeChunk(
        '{"type":"response.reasoning_summary_text.delta","delta":"已流式"}',
      );
      final List<String> texts = <String>[];
      for (final LlmStreamEvent e in codec.decodeChunk(
        '{"type":"response.output_item.done","item":{"id":"rs_2",'
        '"type":"reasoning","content":[{"type":"reasoning_text",'
        '"text":"重复内容"}]}}',
      )) {
        if (e is LlmThinkingDelta) texts.add(e.text);
      }
      expect(texts, isEmpty);
    });
  });
}
