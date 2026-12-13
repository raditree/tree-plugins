// 内置工具归 **agent 配置**（用户 2026-12-13 拍板）而不是模型池。
//
// 为什么钉三态：`null`（未配置）/ `[]`（显式全关）/ 非空（声明这几个）在**行为上
// 必须可区分**——混了就会出现"我没配过它，怎么内置工具被关了"或者反过来
// "我明明关掉了，怎么又声明了"。这一层最容易在"顺手用 `?? []`"的时候塌掉。
import 'package:test/test.dart';
import 'package:tree_agent_loop/src/agent_config.dart';

import 'ported_core.dart';

void main() {
  CoreAgent makeAgent() => MemoryStore().createAgent(name: '内置工具用例', modelId: 'demo');

  group('CoreAgent：yaml 读写', () {
    test('老 yaml 没有这两个键 ⇒ null / 空串（行为与改动前逐字一致）', () {
      final CoreAgent agent = CoreAgent.fromJson(<String, dynamic>{
        'id': 'agt_1',
        'name': 'A',
        'model_id': 'demo',
      });
      expect(agent.builtinTools, isNull, reason: '未配置 ≠ 全关');
      expect(agent.builtinToolChoice, '');
    });

    test('空数组读回来是"显式全关"，不是"未配置"', () {
      final CoreAgent agent = CoreAgent.fromJson(<String, dynamic>{
        'id': 'agt_1',
        'name': 'A',
        'model_id': 'demo',
        'builtin_tools': <String>[],
      });
      expect(agent.builtinTools, isNotNull);
      expect(agent.builtinTools, isEmpty);
    });

    test('null 不落盘（旧文件语义不变）；空数组要落盘（否则"全关"会变"未配置"）', () {
      final CoreAgent unset = makeAgent();
      unset.builtinTools = null;
      expect(unset.toJson().containsKey('builtin_tools'), isFalse);

      final CoreAgent off = makeAgent();
      off.builtinTools = <String>[];
      expect(off.toJson()['builtin_tools'], <String>[]);
    });

    test('tool_choice 空串不落盘', () {
      final CoreAgent agent = makeAgent();
      expect(agent.toJson().containsKey('builtin_tool_choice'), isFalse);
      agent.builtinToolChoice = 'required';
      expect(agent.toJson()['builtin_tool_choice'], 'required');
    });
  });

  group('memberOverridesOf：传给模型的覆盖', () {
    test('未配置 ⇒ 不下发这个键（不是下发空表）', () {
      final CoreAgent agent = makeAgent(); // builtinTools 默认 null
      final Map<String, Object?> overrides = memberOverridesOf(_viewOf(agent));
      expect(overrides.containsKey('builtin_tools'), isFalse,
          reason: '下发空表等于"全关"——那是另一个意思');
    });

    test('显式全关 ⇒ 下发空表', () {
      final CoreAgent agent = makeAgent()..builtinTools = <String>[];
      final Map<String, Object?> overrides = memberOverridesOf(_viewOf(agent));
      expect(overrides['builtin_tools'], isEmpty);
    });

    test('声明了工具 ⇒ 原样下发；tool_choice 只在与工具同时存在时下发', () {
      final CoreAgent agent = makeAgent()
        ..builtinTools = <String>['web_search'] as List<String>?
        ..builtinToolChoice = 'required';
      final Map<String, Object?> overrides = memberOverridesOf(_viewOf(agent));
      expect(overrides['builtin_tools'], <String>['web_search']);
      expect(overrides['builtin_tool_choice'], 'required');
    });
  });

  group('withOverrides：agent 覆盖落到模型配置上', () {
    CoreModelConfig base() => CoreModelConfig(
      modelId: 'demo',
      name: '演示',
      protocol: kModelProtocolResponses,
      baseUrl: 'https://api.example.com/v1',
      apiKey: 'sk-test',
      builtinTools: <String>['file_search'],
    );

    test('覆盖里的 builtin_tools 替换模型池那份', () {
      final CoreModelConfig config = base()
          .withOverrides(<String, Object?>{'builtin_tools': <String>['web_search']});
      expect(config.builtinTools, <String>['web_search'],
          reason: '同一模型，主 agent 可以联网、只读代码的子 agent 不必');
    });

    test('覆盖是空表 ⇒ 显式全关（模型池里声明过也不生效）', () {
      final CoreModelConfig config = base()
          .withOverrides(<String, Object?>{'builtin_tools': <String>[]});
      expect(config.builtinTools, isEmpty);
    });

    test('覆盖里没有这个键 ⇒ 保留模型池那份', () {
      final CoreModelConfig config =
          base().withOverrides(<String, Object?>{'max_seqlen': 1000});
      expect(config.builtinTools, <String>['file_search'], reason: '没配就不动');
    });
  });
}

/// 造一个只带内置工具字段的视图（其它字段给安全的默认值）。
AgentConfigView _viewOf(CoreAgent agent) => AgentConfigView(
  id: agent.id,
  modelId: agent.modelId,
  systemPrompt: agent.systemPrompt,
  reasoningEffort: '',
  maxSeqlenOverride: 0,
  maxOutputTokens: 0,
  compressThreshold: 0,
  thinkingOverride: null,
  toolPolicy: null,
  builtinTools: agent.builtinTools,
  builtinToolChoice: agent.builtinToolChoice,
);
