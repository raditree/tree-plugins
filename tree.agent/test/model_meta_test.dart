import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:tree_agent_loop/src/llm/model_catalog_client.dart';
import 'package:tree_agent_loop/src/model_meta.dart';
import 'package:tree_agent_loop/src/paths.dart';
import 'package:tree_agent_loop/src/settings/domain_settings.dart';

void main() {
  group('模型目录端点（P8）', () {
    test('base_url 归一：补 /models，去掉已带的 completions 后缀', () {
      expect(
        modelsEndpointFor('https://openrouter.ai/api/v1'),
        'https://openrouter.ai/api/v1/models',
      );
      expect(
        modelsEndpointFor('https://api.example.com/v1/'),
        'https://api.example.com/v1/models',
      );
      expect(
        modelsEndpointFor('https://api.example.com/v1/chat/completions'),
        'https://api.example.com/v1/models',
      );
      expect(
        () => modelsEndpointFor('  '),
        throwsA(isA<ModelMetaFailure>()),
      );
    });
  });

  group('OpenAI /models 回包解析（P8）', () {
    final Map<String, Object?> payload = <String, Object?>{
      'data': <Object?>[
        <String, Object?>{
          'id': 'other/model',
          'pricing': <String, Object?>{'prompt': '0.000001'},
        },
        <String, Object?>{
          'id': 'openai/gpt-x',
          'pricing': <String, Object?>{
            'prompt': '0.000003',
            'completion': '0.000015',
          },
          'supported_parameters': <String>['tools', 'reasoning'],
          'reasoning': <String, Object?>{
            'supported_efforts': <String>['low', 'medium', 'high'],
          },
          'top_provider': <String, Object?>{'context_length': 128000},
        },
      ],
    };

    test('挑条目：全等 / 忽略大小写 / 末段互认', () {
      expect(
        selectOpenAiModelEntry(payload, 'openai/gpt-x')['id'],
        'openai/gpt-x',
      );
      expect(selectOpenAiModelEntry(payload, 'GPT-X')['id'], 'openai/gpt-x');
      expect(selectOpenAiModelEntry(payload, 'gpt-x')['id'], 'openai/gpt-x');
      expect(
        () => selectOpenAiModelEntry(payload, 'nope'),
        throwsA(isA<ModelMetaFailure>()),
      );
    });

    test('价格折算每 1M；档位来自 supported_efforts；上下文取 top_provider', () {
      final ModelMeta meta = parseModelMetaEntry(
        selectOpenAiModelEntry(payload, 'gpt-x'),
        modelId: 'gpt-x',
        fetchedAt: '2026-11-10T10:00:00',
      );
      expect(meta.pricing!.promptPerMillion, 3.0);
      expect(meta.pricing!.completionPerMillion, 15.0);
      expect(meta.pricing!.currency, 'USD');
      expect(meta.reasoningEffortOptions, <String>['low', 'medium', 'high']);
      expect(meta.reasoningSupported, isTrue);
      expect(meta.contextLength, 128000);
      expect(meta.error, isEmpty);
    });

    test('端点只回 id：按"未声明"处理，价格为空', () {
      final ModelMeta meta = parseModelMetaEntry(
        <String, Object?>{'id': 'bare'},
        modelId: 'bare',
        fetchedAt: '2026-11-10T10:00:00',
      );
      expect(meta.pricing, isNull);
      expect(meta.reasoningEffortOptions, isEmpty);
      expect(meta.reasoningSupported, isFalse);
    });

    test('单模型对象回包也能解析', () {
      final Map<String, Object?> single = <String, Object?>{
        'id': 'solo',
        'pricing': <String, Object?>{'input_per_million': 2.5},
      };
      expect(selectOpenAiModelEntry(single, 'solo')['id'], 'solo');
      final ModelMeta meta = parseModelMetaEntry(
        single,
        modelId: 'solo',
        fetchedAt: '2026-11-10T10:00:00',
      );
      expect(meta.pricing!.promptPerMillion, 2.5);
    });
  });

  group('端点 HTTP 错误分支（P8）', () {
    /// 起一个只回固定回包的本地端点，跑一次 `fetchModelEntry`。
    Future<Object?> fetch(
      int status,
      String body, {
      String apiKey = 'k',
      String modelId = 'm',
    }) async {
      final HttpServer server = await HttpServer.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      server.listen((HttpRequest request) {
        request.response.statusCode = status;
        request.response.write(body);
        request.response.close();
      });
      final ModelCatalogClient client = ModelCatalogClient();
      try {
        return await client.fetchModelEntry(
          baseUrl: 'http://127.0.0.1:${server.port}/v1',
          apiKey: apiKey,
          modelId: modelId,
        );
      } finally {
        client.close();
        await server.close(force: true);
      }
    }

    Matcher failure(String code) => throwsA(
      isA<ModelMetaFailure>().having(
        (ModelMetaFailure error) => error.code,
        'code',
        code,
      ),
    );

    test('401 / 非 JSON / 条目缺失 / 缺密钥都给可读错误码', () async {
      await expectLater(fetch(401, '{"error":"unauthorized"}'), failure('model_meta_http'));
      await expectLater(fetch(200, '<html>not json</html>'), failure('model_meta_shape'));
      await expectLater(
        fetch(200, '{"data":[{"id":"other"}]}'),
        failure('model_not_in_catalog'),
      );
      await expectLater(
        fetch(200, '{"data":[]}', apiKey: '  '),
        failure('invalid_model'),
      );
    });

    test('非 OpenAI 协议不探测（可读拒绝）', () async {
      final ModelCatalogClient client = ModelCatalogClient();
      try {
        await expectLater(
          client.probe(
            CoreModelConfig(
              modelId: 'jev',
              kind: kModelKindDecision,
              baseUrl: 'https://api.example.com/v1',
              apiKey: 'k',
            ),
          ),
          failure('model_meta_unsupported'),
        );
      } finally {
        client.close();
      }
    });
  });

  group('元数据缓存（P8）', () {
    late Directory temp;
    late AgentDataPaths paths;

    setUp(() {
      temp = Directory.systemTemp.createTempSync('tree_agent_meta_');
      paths = AgentDataPaths(temp.path);
    });

    tearDown(() {
      try {
        if (temp.existsSync()) temp.deleteSync(recursive: true);
      } catch (_) {}
    });

    test('读-改-写：按 model_id 排序、坏缓存回空表、可删除', () {
      expect(readModelMeta(paths, 'm1'), isNull);
      writeModelMeta(
        paths,
        const ModelMeta(
          modelId: 'm2',
          pricing: ModelPricing(
            promptPerMillion: 3,
            completionPerMillion: 15,
          ),
          reasoningEffortOptions: <String>['low', 'high'],
          source: 'openai.models',
          fetchedAt: '2026-11-10T10:00:00',
        ),
      );
      writeModelMeta(
        paths,
        const ModelMeta(
          modelId: 'm1',
          contextLength: 32000,
          fetchedAt: '2026-11-10T10:01:00',
        ),
      );
      final Map<String, Map<String, dynamic>> cache = readModelMetaCache(paths);
      expect(cache.keys.toList(), <String>['m1', 'm2']);
      expect(readModelMeta(paths, 'm2')!.pricing!.completionPerMillion, 15);
      expect(
        readModelMeta(paths, 'm2')!.reasoningEffortOptions,
        <String>['low', 'high'],
      );

      // 失败保留上次成功信息，只追加错误。
      final ModelMeta failed = readModelMeta(paths, 'm2')!.withError(
        '端点不可达',
        at: '2026-11-10T10:02:00',
      );
      expect(failed.pricing!.promptPerMillion, 3);
      expect(failed.error, '端点不可达');
      expect(failed.reasoningEffortOptions, <String>['low', 'high']);

      removeModelMeta(paths, 'm2');
      expect(readModelMeta(paths, 'm2'), isNull);
      expect(readModelMeta(paths, 'm1'), isNotNull);

      File(modelMetaFile(paths)).writeAsStringSync('{{{');
      expect(readModelMetaCache(paths), isEmpty);
      expect(p.join(paths.root, 'config', 'model_meta.json'), modelMetaFile(paths));
    });
  });

  group('端点规则表：各家「OpenAI 兼容」并不同构（2026-12-14 实测）', () {
    test('标准 /v1 端点：通用拼接，不补前缀', () {
      expect(
        modelsEndpointFor('https://openrouter.ai/api/v1'),
        'https://openrouter.ai/api/v1/models',
      );
      expect(
        modelsEndpointFor('https://api.deepseek.com'),
        'https://api.deepseek.com/models',
      );
      expect(
        modelsEndpointFor('https://opencode.ai/zen/go/v1'),
        'https://opencode.ai/zen/go/v1/models',
      );
    });

    test('智谱 /api 只是前缀：必须换成 /api/paas/v4，否则静默 404', () {
      // 用户按"OpenAI 兼容"习惯填 /api —— 朴素拼接会得到 /api/models（实测 404）
      expect(
        modelsEndpointFor('https://open.bigmodel.cn/api'),
        'https://open.bigmodel.cn/api/paas/v4/models',
      );
      // 已经填对的不重复补
      expect(
        modelsEndpointFor('https://open.bigmodel.cn/api/paas/v4'),
        'https://open.bigmodel.cn/api/paas/v4/models',
      );
      expect(
        modelsEndpointFor('https://open.bigmodel.cn/api/paas/v4/chat/completions'),
        'https://open.bigmodel.cn/api/paas/v4/models',
      );
    });

    test('月之暗面 / 中转站：补 /v1（根路径直接 /models 是 404）', () {
      expect(
        modelsEndpointFor('https://api.moonshot.cn'),
        'https://api.moonshot.cn/v1/models',
      );
      expect(
        modelsEndpointFor('https://api.moonshot.cn/v1'),
        'https://api.moonshot.cn/v1/models',
      );
      expect(
        modelsEndpointFor('https://token.ai-galaxy.com'),
        'https://token.ai-galaxy.com/v1/models',
      );
    });

    test('阿里百炼：compatible-mode/v1，含带工作空间的 maas 域名', () {
      expect(
        modelsEndpointFor('https://dashscope.aliyuncs.com'),
        'https://dashscope.aliyuncs.com/compatible-mode/v1/models',
      );
      expect(
        modelsEndpointFor('https://ws1.cn-beijing.maas.aliyuncs.com'),
        'https://ws1.cn-beijing.maas.aliyuncs.com/compatible-mode/v1/models',
      );
      expect(
        modelsEndpointFor('https://maas.qianwenaiapi.com'),
        'https://maas.qianwenaiapi.com/compatible-mode/v1/models',
      );
    });

    test('其它非 /v1 网关：Groq / 方舟 / 千帆 / 阶跃', () {
      expect(
        modelsEndpointFor('https://api.groq.com'),
        'https://api.groq.com/openai/v1/models',
      );
      expect(
        modelsEndpointFor('https://ark.cn-beijing.volces.com'),
        'https://ark.cn-beijing.volces.com/api/v3/models',
      );
      expect(
        modelsEndpointFor('https://qianfan.baidubce.com'),
        'https://qianfan.baidubce.com/v2/models',
      );
      expect(
        modelsEndpointFor('https://api.stepfun.com'),
        'https://api.stepfun.com/v1/models',
      );
    });

    test('带端口/自定义子路径：已含前缀则不覆盖', () {
      expect(
        modelsEndpointFor('http://192.168.0.208:8080/v1'),
        'http://192.168.0.208:8080/v1/models',
      );
      expect(
        modelsEndpointFor('https://api.example.com/proxy/v1'),
        'https://api.example.com/proxy/v1/models',
      );
    });
  });

  group('思考档位：认形状不认路径（三家真实回包）', () {
    test('DeepSeek 官方：effort.supported_levels + context_window', () {
      final Map<String, Object?> entry = <String, Object?>{
        'id': 'deepseek-flash',
        'context_window': 1048576,
        'input_modalities': <String>['text', 'image'],
        'output_modalities': <String>['text'],
        'effort': <String, Object?>{
          'supported_levels': <String>['low', 'high', 'max'],
          'default_level': 'high',
        },
      };
      final ModelMeta meta =
          parseModelMetaEntry(entry, modelId: 'deepseek-flash', fetchedAt: 'now');
      expect(meta.reasoningEffortOptions, <String>['low', 'high', 'max']);
      expect(meta.reasoningSupported, isTrue);
      expect(meta.contextLength, 1048576);
    });

    test('opencode zen：capabilities.reasoning.effort + limit.context', () {
      final Map<String, Object?> entry = <String, Object?>{
        'id': 'deepseek-v4.1-flash',
        'capabilities': <String, Object?>{
          'tools': <String, Object?>{'supported': true},
          'reasoning': <String, Object?>{
            'supported': true,
            'effort': <String>['low', 'high', 'max'],
          },
        },
        'limit': <String, Object?>{'context': 1000000, 'output': 384000},
      };
      final ModelMeta meta = parseModelMetaEntry(
        entry,
        modelId: 'deepseek-v4.1-flash',
        fetchedAt: 'now',
      );
      expect(meta.reasoningEffortOptions, <String>['low', 'high', 'max']);
      expect(meta.reasoningSupported, isTrue);
      expect(meta.contextLength, 1000000);
    });

    test('未知新形态：键名沾边就在任意层级认出来', () {
      final Map<String, Object?> entry = <String, Object?>{
        'id': 'future-model',
        'vendor_ext': <String, Object?>{
          'deep': <String, Object?>{
            'thinking_strength_levels': <String>['minimal', 'medium', 'ultra'],
          },
        },
      };
      final ModelMeta meta =
          parseModelMetaEntry(entry, modelId: 'future', fetchedAt: 'now');
      expect(meta.reasoningEffortOptions, <String>['minimal', 'medium', 'ultra']);
    });

    test('不误判：模态表 / 工具 choice / 布尔 reasoning 都不算档位', () {
      final Map<String, Object?> entry = <String, Object?>{
        'id': 'x',
        'reasoning': true,
        'modalities': <String, Object?>{
          'input': <String>['text', 'image'],
          'output': <String>['text'],
        },
        'api': <String, Object?>{
          'chat-completions': <String, Object?>{
            'capabilities': <String, Object?>{
              'tools': <String, Object?>{
                'choice': <String>['auto', 'none', 'required', 'tool'],
              },
            },
          },
        },
      };
      final ModelMeta meta =
          parseModelMetaEntry(entry, modelId: 'x', fetchedAt: 'now');
      expect(meta.reasoningEffortOptions, isEmpty);
      // 但 `reasoning: true` 仍要认成"支持思考"
      expect(meta.reasoningSupported, isTrue);
    });

    test('档位词表覆盖各家见过的值', () {
      // 这张表是启发式判定的唯一依据：缺词就会漏判
      expect(
        kKnownEffortLevels,
        containsAll(<String>[
          'none', 'minimal', 'low', 'medium', 'high', 'xhigh', 'max', 'ultra',
        ]),
      );
    });
  });
}
