import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:tree_agent_loop/src/effort_declaration.dart';
import 'package:tree_agent_loop/src/llm/llm_types.dart';
import 'package:tree_agent_loop/src/paths.dart';
import 'package:tree_agent_loop/src/settings/domain_settings.dart';
import 'package:tree_agent_loop/src/settings/provider_settings.dart';

void main() {
  late Directory tmp;
  late AgentDataPaths paths;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('tree_effort_decl_');
    paths = AgentDataPaths(tmp.path);
    Directory(paths.providerModelsDir).createSync(recursive: true);
  });

  tearDown(() {
    if (tmp.existsSync()) tmp.deleteSync(recursive: true);
  });

  void writeProviderCache(String providerId, Map<String, Object?> payload) {
    File(paths.providerModelsFile(providerId))
      ..createSync(recursive: true)
      ..writeAsStringSync(jsonEncode(payload));
  }

  CoreModelConfig cfg(String modelId, {String provider = ''}) =>
      CoreModelConfig(modelId: modelId, provider: provider);

  group('声明档位：从 provider 池缓存读（Moonshot 实测形态）', () {
    test('命中条目 ⇒ 返回声明档位', () {
      writeProviderCache('kimi', <String, Object?>{
        'provider_id': 'kimi',
        'fetched_at': '2026-12-14T21:53:50',
        'error': '',
        'models': <Object?>[
          <String, Object?>{
            'model_id': 'kimi-k3.1-pro',
            'reasoning_effort_options': <String>['low', 'high', 'max'],
          },
          <String, Object?>{
            'model_id': 'kimi-k2.6',
            'reasoning_effort_options': <String>[],
          },
        ],
      });
      expect(
        declaredEffortsFor(paths, cfg('kimi-k3.1-pro', provider: 'kimi')),
        <String>['low', 'high', 'max'],
      );
      // 不声明档位的模型 ⇒ 空（不裁剪）
      expect(
        declaredEffortsFor(paths, cfg('kimi-k2.6', provider: 'kimi')),
        isEmpty,
      );
    });

    test('末段互认：provider 里写的是裸名，配置里带前缀（或反过来）', () {
      writeProviderCache('p1', <String, Object?>{
        'provider_id': 'p1',
        'models': <Object?>[
          <String, Object?>{
            'model_id': 'moonshotai/Kimi-K3.1-Pro',
            'reasoning_effort_options': <String>['low', 'high', 'max'],
          },
        ],
      });
      expect(
        declaredEffortsFor(paths, cfg('Kimi-K3.1-Pro', provider: 'p1')),
        <String>['low', 'high', 'max'],
      );
    });

    test('缓存缺失 / 坏 JSON ⇒ 空（不裁剪，零变化）', () {
      expect(declaredEffortsFor(paths, cfg('x', provider: 'nope')), isEmpty);
      File(paths.providerModelsFile('bad'))
        ..createSync(recursive: true)
        ..writeAsStringSync('{{{');
      expect(declaredEffortsFor(paths, cfg('x', provider: 'bad')), isEmpty);
    });
  });

  group('声明档位：回退到单模型探测缓存', () {
    test('provider 池没有该模型 ⇒ 读 model_meta.json（provider/model 与裸名都试）', () {
      Directory(p.join(paths.root, 'config')).createSync(recursive: true);
      File(p.join(paths.root, 'config', 'model_meta.json')).writeAsStringSync(
        jsonEncode(<String, Object?>{
          'go/deepseek-v4.1-flash': <String, Object?>{
            'model_id': 'go/deepseek-v4.1-flash',
            'reasoning_effort_options': <String>['low', 'high', 'max'],
            'reasoning_supported': true,
            'context_length': 1000000,
            'source': 'openai.models',
            'fetched_at': 'now',
          },
        }),
      );
      expect(
        declaredEffortsFor(
          paths,
          cfg('deepseek-v4.1-flash', provider: 'go'),
        ),
        <String>['low', 'high', 'max'],
      );
    });
  });

  group('端到端口径：声明驱动裁剪（不碰网络）', () {
    test('Moonshot 声明 [low,high,max] 时，none 会被对齐到 max', () {
      writeProviderCache('kimi', <String, Object?>{
        'provider_id': 'kimi',
        'models': <Object?>[
          <String, Object?>{
            'model_id': 'kimi-k3.1-pro',
            'reasoning_effort_options': <String>['low', 'high', 'max'],
          },
        ],
      });
      final List<String> declared =
          declaredEffortsFor(paths, cfg('kimi-k3.1-pro', provider: 'kimi'));
      expect(declared, <String>['low', 'high', 'max']);
      // 与 LlmRequest.effectiveEffort 同一口径
      final LlmRequestProbe probe = LlmRequestProbe(declared);
      expect(probe.effort('none'), 'max');
      expect(probe.effort('ultra'), 'max');
      expect(probe.effort('low'), 'low');
    });
  });

  group('调试助手', () {
    test('declaredEffortsFromCache 与主路径同口径', () {
      final ProviderModelCache? cache = providerCacheFromJson(jsonEncode(
        <String, Object?>{
          'provider_id': 'p',
          'models': <Object?>[
            <String, Object?>{
              'model_id': 'm',
              'reasoning_effort_options': <String>['minimal', 'high'],
            },
          ],
        },
      ));
      expect(cache, isNotNull);
      expect(declaredEffortsFromCache(cache!, 'm'), <String>['minimal', 'high']);
      expect(declaredEffortsFromCache(cache, 'other'), isEmpty);
    });
  });
}

/// 用真实 `LlmRequest.effectiveEffort` 做口径验证（避免测试里复制一份规则）。
class LlmRequestProbe {
  LlmRequestProbe(this.declared);
  final List<String> declared;

  String? effort(String wanted) => LlmRequest(
        model: 'm',
        messages: const <LlmMessage>[
          LlmMessage(role: LlmRole.user, content: 'hi'),
        ],
        reasoningEffort: wanted,
        declaredEfforts: declared,
      ).effectiveEffort;
}
