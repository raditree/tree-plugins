import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:tree_agent_loop/src/agent/agent_engine.dart';
import 'package:tree_agent_loop/src/agent/question_store.dart';
import 'package:tree_agent_loop/src/delegate.dart';
import 'package:tree_agent_loop/src/llm/model_catalog_client.dart';
import 'package:tree_agent_loop/src/model_meta.dart';
import 'package:tree_agent_loop/src/paths.dart';
import 'package:tree_agent_loop/src/settings/domain_settings.dart';
import 'package:tree_agent_loop/src/settings/provider_settings.dart';
import 'package:tree_agent_loop/src/runtime/agent_runtime.dart';
import 'package:tree_agent_loop/src/store/conversation_db.dart';
import 'package:tree_agent_loop/src/store/file_store.dart';
import 'package:tree_agent_loop/src/store/records.dart';
import 'package:tree_agent_loop/src/store/tree_paths.dart';
import 'package:tree_agent_loop/src/tool/question_channel.dart';

/// G-1 四条 agent 路由（POST / PATCH / DELETE / transcript）的委派层测试。
///
/// 直接走 `api/delegate` 的同一个分发函数：状态码 / 错误体 / 落盘副作用都按
/// `docs/pluginization/agent_api_contract.md` 的 §1.1 #2/#4/#5/#9 断言。
void main() {
  late Directory temp;
  late AgentDataPaths paths;

  setUp(() async {
    temp = Directory.systemTemp.createTempSync('tree_agent_delegate_');
    paths = AgentDataPaths(temp.path);
    _writeModels(paths);
    await AgentRuntime.debugCloseAll();
  });

  tearDown(() async {
    await AgentRuntime.debugCloseAll();
    try {
      if (temp.existsSync()) temp.deleteSync(recursive: true);
    } catch (_) {
      // Windows 偶发占用：临时目录交给系统清理。
    }
  });

  group('POST /api/agents', () {
    test('必填 / 模型校验与 500 类型口径', () async {
      _expectError(
        await _call('POST', '/api/agents', paths, body: <String, dynamic>{}),
        400,
        'name 不能为空',
      );
      _expectError(
        await _call(
          'POST',
          '/api/agents',
          paths,
          body: <String, dynamic>{'name': '   '},
        ),
        400,
        'name 不能为空',
      );
      _expectError(
        await _call(
          'POST',
          '/api/agents',
          paths,
          body: <String, dynamic>{'name': '夹具'},
        ),
        400,
        'model_id 不能为空',
      );
      _expectError(
        await _call(
          'POST',
          '/api/agents',
          paths,
          body: <String, dynamic>{'name': '夹具', 'model_id': 'nope'},
        ),
        400,
        '模型不存在：nope',
      );
      // 类型不符：与核心一致走未捕获异常 ⇒ 500（不是 400）。
      final Map<String, dynamic> badType = await _call(
        'POST',
        '/api/agents',
        paths,
        body: <String, dynamic>{'name': 123, 'model_id': 'm1'},
      );
      expect(badType['status'], 500);
      expect(_bodyOf(badType)['detail'], contains('核心进程内部错误'));
    });

    test('创建成功：22 键 / 默认会话 / 团队字段不可指定', () async {
      final Map<String, dynamic> reply = await _call(
        'POST',
        '/api/agents',
        paths,
        body: <String, dynamic>{
          'name': '新助手',
          'model_id': 'm1',
          'system_prompt': '你是新助手',
          'team_member_count': 2,
          'max_level': 9,
          'max_members_per_level': 1000,
          // 以下都是禁区：核心创建接口不接受，必须被忽略。
          'team_id': 'agt_top',
          'parent_agent_id': 'agt_top',
          'level': 2,
          'role': '成员',
          'review_status': 'approved',
        },
      );
      expect(reply['status'], 200);
      final Map<String, dynamic> body = _bodyOf(reply);
      expect(body['success'], true);
      final Map<String, dynamic> agent =
          (body['agent'] as Map).cast<String, dynamic>();
      final String id = agent['id'] as String;
      expect(id, startsWith('agt_'));
      expect(agent['name'], '新助手');
      expect(agent['type'], 'normal');
      expect(agent['system_prompt'], '你是新助手');
      expect(agent['model_id'], 'm1');
      expect(agent['workspace_id'], 'ws_$id');
      expect(agent['workspace_dir'], '');
      expect(agent['has_ssh'], false);
      expect(agent['last_message'], '');
      expect(agent['last_message_time'], isNull);
      expect(agent['unread_count'], 0);
      expect(agent['avatar_url'], isNull);
      expect(agent['pending_member_count'], 0);
      expect(agent['team_id'], '');
      expect(agent['parent_agent_id'], '');
      expect(agent['level'], 0);
      expect(agent['role'], '');
      expect(agent['duty'], '');
      expect(agent['can_lead_team'], true);
      expect(agent['review_status'], '');
      expect(agent['created_at'], isA<int>());
      expect(agent['updated_at'], isA<int>());

      // 默认会话：契约要求 create 建 `session_default`（并落盘）。
      expect(
        File(paths.sessionMetaFile(id, 'session_default')).existsSync(),
        isTrue,
      );
      final Map<String, dynamic> sessions = _bodyOf(
        await _call(
          'GET',
          '/api/agents/$id/sessions',
          paths,
          params: <String, String>{'agentId': id},
        ),
      );
      expect(
        (sessions['sessions'] as List<dynamic>)
            .map((dynamic s) => (s as Map)['session_id']),
        contains('session_default'),
      );
    });
  });

  group('PATCH /api/agents/{agentId}', () {
    test('404 / 禁区 / 字段级校验', () async {
      // 先落夹具再起运行时：插件进程内 store 的 agent 扫描只做一次（单写者形态）。
      await _seedAgent(paths);
      _expectError(
        await _call(
          'PATCH',
          '/api/agents/ghost',
          paths,
          params: <String, String>{'agentId': 'ghost'},
          body: <String, dynamic>{},
        ),
        404,
        'agent 不存在',
      );

      _expectError(
        await _call(
          'PATCH',
          '/api/agents/agt',
          paths,
          params: <String, String>{'agentId': 'agt'},
          body: <String, dynamic>{'model_id': 'nope'},
        ),
        400,
        '模型不存在：nope',
      );
      _expectError(
        await _call(
          'PATCH',
          '/api/agents/agt',
          paths,
          params: <String, String>{'agentId': 'agt'},
          body: <String, dynamic>{'workspace_dir': 'relative/dir'},
        ),
        400,
        'workspace_dir 必须是绝对路径或空串（空 = 用默认工作空间）',
      );
      _expectError(
        await _call(
          'PATCH',
          '/api/agents/agt',
          paths,
          params: <String, String>{'agentId': 'agt'},
          body: <String, dynamic>{'ssh': 5},
        ),
        400,
        'ssh 必须是对象或 null',
      );
      _expectError(
        await _call(
          'PATCH',
          '/api/agents/agt',
          paths,
          params: <String, String>{'agentId': 'agt'},
          body: <String, dynamic>{
            'ssh': <String, dynamic>{'host': ''},
          },
        ),
        400,
        'ssh.host 不能为空',
      );
      _expectError(
        await _call(
          'PATCH',
          '/api/agents/agt',
          paths,
          params: <String, String>{'agentId': 'agt'},
          body: <String, dynamic>{
            'ssh': <String, dynamic>{'host': '10.0.0.5'},
          },
        ),
        400,
        'SSH 需要 password 或 key_path 之一',
      );
      _expectError(
        await _call(
          'PATCH',
          '/api/agents/agt',
          paths,
          params: <String, String>{'agentId': 'agt'},
          body: <String, dynamic>{'max_seqlen': 0},
        ),
        400,
        'max_seqlen 必须为正整数，或 null 清除该项覆盖',
      );
      _expectError(
        await _call(
          'PATCH',
          '/api/agents/agt',
          paths,
          params: <String, String>{'agentId': 'agt'},
          body: <String, dynamic>{'max_output_tokens': -1},
        ),
        400,
        'max_output_tokens 必须为正整数，或 null 清除该项覆盖',
      );
      _expectError(
        await _call(
          'PATCH',
          '/api/agents/agt',
          paths,
          params: <String, String>{'agentId': 'agt'},
          body: <String, dynamic>{'compress_threshold': 0.05},
        ),
        400,
        'compress_threshold 必须在 0.1~0.95 之间，或 null 清除该项覆盖',
      );
      _expectError(
        await _call(
          'PATCH',
          '/api/agents/agt',
          paths,
          params: <String, String>{'agentId': 'agt'},
          body: <String, dynamic>{'thinking': 'yes'},
        ),
        400,
        'thinking 必须是 true / false，或 null 清除该项覆盖',
      );

      // 空 body：200，但仍重写 yaml 并 bump updated_at。
      final Map<String, dynamic> empty = await _call(
        'PATCH',
        '/api/agents/agt',
        paths,
        params: <String, String>{'agentId': 'agt'},
        body: <String, dynamic>{},
      );
      expect(empty['status'], 200);
      final Map<String, dynamic> emptyAgent =
          (_bodyOf(empty)['agent'] as Map).cast<String, dynamic>();
      expect(emptyAgent['name'], '旧名');
      expect(emptyAgent['updated_at'] as int, greaterThan(1));
    });

    test('更新成功：禁区不变 / SSH 脱敏 / 覆盖项 / 清除 / 镜像', () async {
      await _seedAgent(paths);
      final String dir = p.join(temp.path, '项目目录');
      final Map<String, dynamic> reply = await _call(
        'PATCH',
        '/api/agents/agt',
        paths,
        params: <String, String>{'agentId': 'agt'},
        body: <String, dynamic>{
          'name': '新名',
          'team_id': 'agt_top',
          'parent_agent_id': 'agt_top',
          'level': 9,
          'role': '成员',
          'review_status': 'approved',
          'system_prompt': '新提示',
          'model_id': 'm2',
          'workspace_dir': dir,
          'ssh': <String, dynamic>{
            'host': '10.0.0.5',
            'port': 2222,
            'username': 'dev',
            'password': 'secret',
            'root': '/srv/app',
          },
          'reasoning_effort': 'high',
          'max_seqlen': 64000,
          'max_output_tokens': 8192,
          'compress_threshold': 0.8,
          'thinking': true,
        },
      );
      expect(reply['status'], 200);
      final Map<String, dynamic> body = _bodyOf(reply);
      expect(body['success'], true);
      final Map<String, dynamic> agent =
          (body['agent'] as Map).cast<String, dynamic>();
      expect(agent['name'], '旧名', reason: 'PATCH 不能改 name');
      expect(agent['team_id'], '', reason: 'PATCH 不能改 team_id');
      expect(agent['parent_agent_id'], '');
      expect(agent['level'], 0);
      expect(agent['role'], '');
      expect(agent['review_status'], '');
      expect(agent['system_prompt'], '新提示');
      expect(agent['model_id'], 'm2');
      expect(agent['workspace_dir'], dir);
      expect(agent['has_ssh'], true);
      final Map<String, dynamic> ssh =
          (body['ssh'] as Map).cast<String, dynamic>();
      expect(ssh, <String, dynamic>{
        'host': '10.0.0.5',
        'port': 2222,
        'username': 'dev',
        'auth': 'password',
        'root': '/srv/app',
      });
      expect(ssh.containsKey('password'), false);
      expect(ssh.containsKey('key_passphrase'), false);

      final FileTreeStore store = FileTreeStore(TreePaths(temp.path));
      final CoreAgent saved = store.agent('agt')!;
      expect(saved.name, '旧名');
      expect(saved.teamId, '');
      expect(saved.level, 0);
      expect(saved.systemPrompt, '新提示');
      expect(saved.modelId, 'm2');
      expect(saved.workspaceDir, dir);
      expect(saved.reasoningEffort, 'high');
      expect(saved.maxSeqlenOverride, 64000);
      expect(saved.maxOutputTokens, 8192);
      expect(saved.compressThreshold, 0.8);
      expect(saved.thinkingOverride, true);
      expect(saved.sshConfig?.password, 'secret');
      await store.close();

      // PATCH ssh 缺 password ⇒ 保留旧密码；显式空串且无 key_path ⇒ 400。
      final Map<String, dynamic> keep = await _call(
        'PATCH',
        '/api/agents/agt',
        paths,
        params: <String, String>{'agentId': 'agt'},
        body: <String, dynamic>{
          'ssh': <String, dynamic>{'host': '10.0.0.6'},
        },
      );
      expect(keep['status'], 200);
      expect(
        ((_bodyOf(keep)['ssh'] as Map)['host']),
        '10.0.0.6',
      );
      final FileTreeStore store2 = FileTreeStore(TreePaths(temp.path));
      expect(store2.agent('agt')!.sshConfig?.password, 'secret');
      await store2.close();
      _expectError(
        await _call(
          'PATCH',
          '/api/agents/agt',
          paths,
          params: <String, String>{'agentId': 'agt'},
          body: <String, dynamic>{
            'ssh': <String, dynamic>{'host': '10.0.0.6', 'password': ''},
          },
        ),
        400,
        'SSH 需要 password 或 key_path 之一',
      );

      // clear_model_overrides：一次清空五项。
      final Map<String, dynamic> cleared = await _call(
        'PATCH',
        '/api/agents/agt',
        paths,
        params: <String, String>{'agentId': 'agt'},
        body: <String, dynamic>{'clear_model_overrides': true},
      );
      expect(cleared['status'], 200);
      final FileTreeStore store3 = FileTreeStore(TreePaths(temp.path));
      final CoreAgent afterClear = store3.agent('agt')!;
      expect(afterClear.reasoningEffort, '');
      expect(afterClear.maxSeqlenOverride, 0);
      expect(afterClear.maxOutputTokens, 0);
      expect(afterClear.compressThreshold, 0);
      expect(afterClear.thinkingOverride, isNull);
      await store3.close();

      // ssh: null 清除。
      final Map<String, dynamic> clearedSsh = await _call(
        'PATCH',
        '/api/agents/agt',
        paths,
        params: <String, String>{'agentId': 'agt'},
        body: <String, dynamic>{'ssh': null},
      );
      expect(clearedSsh['status'], 200);
      expect(_bodyOf(clearedSsh).containsKey('ssh'), false);
      expect(
        (_bodyOf(clearedSsh)['agent'] as Map)['has_ssh'],
        false,
      );
    });

    test('workspace_dir 变更把共享目录镜像给成员', () async {
      final FileTreeStore store = FileTreeStore(TreePaths(temp.path));
      final CoreAgent top = store.createAgent(name: '指挥', modelId: 'm1');
      final CoreAgent member = store.createAgent(name: '成员', modelId: 'm1')
        ..teamId = top.id
        ..parentAgentId = top.id
        ..level = 1;
      store.putAgent(member);
      await store.flush();
      await store.close();

      final String dir = p.join(temp.path, '共享目录');
      final Map<String, dynamic> reply = await _call(
        'PATCH',
        '/api/agents/${top.id}',
        paths,
        params: <String, String>{'agentId': top.id},
        body: <String, dynamic>{'workspace_dir': dir},
      );
      expect(reply['status'], 200);
      final FileTreeStore reloaded = FileTreeStore(TreePaths(temp.path));
      expect(reloaded.agent(top.id)!.workspaceDir, dir);
      expect(reloaded.agent(member.id)!.workspaceDir, dir);
      await reloaded.close();
    });
  });

  group('工具白名单（P2）', () {
    test('GET tool-policy：404 / 目录形状 / 未配置 = null', () async {
      await _seedAgent(paths);
      _expectError(
        await _call(
          'GET',
          '/api/agents/ghost/tool-policy',
          paths,
          params: <String, String>{'agentId': 'ghost'},
        ),
        404,
        'agent 不存在',
      );
      final Map<String, dynamic> reply = await _call(
        'GET',
        '/api/agents/agt/tool-policy',
        paths,
        params: <String, String>{'agentId': 'agt'},
      );
      expect(reply['status'], 200);
      final Map<String, dynamic> body = _bodyOf(reply);
      expect(body['agent_id'], 'agt');
      expect(body['tool_policy'], isNull);
      final List<dynamic> catalog = body['tool_catalog'] as List<dynamic>;
      final List<String> names = <String>[
        for (final dynamic entry in catalog) (entry as Map)['name'] as String,
      ];
      expect(
        names,
        containsAll(<String>['read', 'write', 'list', 'grep', 'terminal', 'edit']),
      );
      expect(
        catalog.every((dynamic entry) => (entry as Map)['enabled'] == true),
        isTrue,
      );
      expect((body['tool_groups'] as List<dynamic>).first, <String, dynamic>{
        'key': 'read',
        'label': '读',
      });
    });

    test('PATCH：写清单 / 全关 / 未知工具 400 / null 恢复默认', () async {
      await _seedAgent(paths);
      Future<Map<String, dynamic>> patch(Object? policy) => _call(
        'PATCH',
        '/api/agents/agt',
        paths,
        params: <String, String>{'agentId': 'agt'},
        body: <String, dynamic>{'tool_policy': policy},
      );
      Future<Map<String, dynamic>> readPolicy() async {
        final Map<String, dynamic> reply = await _call(
          'GET',
          '/api/agents/agt/tool-policy',
          paths,
          params: <String, String>{'agentId': 'agt'},
        );
        expect(reply['status'], 200);
        return _bodyOf(reply);
      }

      expect((await patch(<String>['read']))['status'], 200);
      Map<String, dynamic> body = await readPolicy();
      expect(body['tool_policy'], <String>['read']);
      final List<dynamic> catalog = body['tool_catalog'] as List<dynamic>;
      for (final dynamic entry in catalog) {
        final Map<dynamic, dynamic> row = entry as Map;
        expect(row['enabled'], row['name'] == 'read', reason: '${row['name']}');
      }

      // 空数组 = 显式全关（不能被当成"未配置"）。
      expect((await patch(<String>[]))['status'], 200);
      body = await readPolicy();
      expect(body['tool_policy'], isEmpty);
      expect(
        (body['tool_catalog'] as List<dynamic>).every(
          (dynamic entry) => (entry as Map)['enabled'] == false,
        ),
        isTrue,
      );

      // 未知工具名 fail-closed。
      _expectError(await patch(<String>['no_such_tool']), 400, '未知工具：no_such_tool');

      // null = 恢复全量默认。
      expect((await patch(null))['status'], 200);
      body = await readPolicy();
      expect(body['tool_policy'], isNull);
      expect(
        (body['tool_catalog'] as List<dynamic>).every(
          (dynamic entry) => (entry as Map)['enabled'] == true,
        ),
        isTrue,
      );
    });

    test('models-info 同样带 tool_policy 与目录', () async {
      await _seedAgent(paths);
      final Map<String, dynamic> reply = await _call(
        'GET',
        '/api/agents/agt/models-info',
        paths,
        params: <String, String>{'agentId': 'agt'},
      );
      expect(reply['status'], 200);
      final Map<String, dynamic> body = _bodyOf(reply);
      expect(body.containsKey('tool_policy'), isTrue);
      expect(body['tool_policy'], isNull);
      expect(body['tool_catalog'], isA<List<dynamic>>());
      expect(body['tool_groups'], isA<List<dynamic>>());
    });
  });

  group('DELETE /api/agents/{agentId}', () {
    test('404 / 未级联 409 / 叶→根级联删除', () async {
      // 先落团队夹具再起运行时：agent 扫描只做一次。
      final ({String top, String child, String grandchild}) ids =
          await _seedTeam(paths);
      _expectError(
        await _call(
          'DELETE',
          '/api/agents/ghost',
          paths,
          params: <String, String>{'agentId': 'ghost'},
        ),
        404,
        'agent 不存在',
      );
      final Map<String, dynamic> blocked = await _call(
        'DELETE',
        '/api/agents/${ids.top}',
        paths,
        params: <String, String>{'agentId': ids.top},
      );
      expect(blocked['status'], 409);
      final Map<String, dynamic> blockedBody = _bodyOf(blocked);
      expect(blockedBody['detail'], '该 agent 还有 2 个下级成员，未指定 cascade');
      expect(blockedBody['error'], blockedBody['detail']);
      expect(blockedBody['cascade_required'], <dynamic>[
        <String, dynamic>{
          'member_id': ids.child,
          'name': '成员',
          'level': 1,
          'parent_agent_id': ids.top,
        },
        <String, dynamic>{
          'member_id': ids.grandchild,
          'name': '下级',
          'level': 2,
          'parent_agent_id': ids.child,
        },
      ]);
      expect(blockedBody['hint'], isNotEmpty);

      final Map<String, dynamic> removed = await _call(
        'DELETE',
        '/api/agents/${ids.top}',
        paths,
        params: <String, String>{'agentId': ids.top},
        query: <String, String>{'cascade': '1'},
      );
      expect(removed['status'], 200);
      expect(_bodyOf(removed), <String, dynamic>{
        'success': true,
        'removed': <dynamic>[ids.grandchild, ids.child, ids.top],
        'cascade': true,
      });
      expect(File(paths.agentFile(ids.top)).existsSync(), isFalse);
      expect(File(paths.agentFile(ids.child)).existsSync(), isFalse);
      expect(File(paths.agentFile(ids.grandchild)).existsSync(), isFalse);
      expect(
        Directory(paths.agentDataDir(ids.top)).existsSync(),
        isFalse,
      );
    });

    test('删除清提问记录；questions_removed 仅 >0 时出现', () async {
      final FileTreeStore store = FileTreeStore(TreePaths(temp.path));
      store.putAgent(
        CoreAgent(
          id: 'agt',
          name: '夹具',
          createdAt: 1,
          updatedAt: 1,
          modelId: 'm1',
        ),
      );
      await store.flush();
      await store.close();
      final FileQuestionStore questions = FileQuestionStore(
        TreePaths(temp.path),
      );
      questions.add(
        QuestionRecord(
          qid: 'q1',
          agentId: 'agt',
          sessionId: 'session_default',
          question: '继续吗',
          createdAt: 1,
        ),
      );
      await questions.flush();

      final Map<String, dynamic> reply = await _call(
        'DELETE',
        '/api/agents/agt',
        paths,
        params: <String, String>{'agentId': 'agt'},
      );
      expect(reply['status'], 200);
      final Map<String, dynamic> body = _bodyOf(reply);
      expect(body['success'], true);
      expect(body['removed'], <dynamic>['agt']);
      expect(body['cascade'], false);
      expect(body['questions_removed'], 1);
      final FileQuestionStore reloaded = FileQuestionStore(
        TreePaths(temp.path),
      );
      expect(reloaded.byId('q1'), isNull);
    });

    test('运行中 409（不动数据）；空闲后可删', () async {
      final FileTreeStore store = FileTreeStore(TreePaths(temp.path));
      store.putAgent(
        CoreAgent(
          id: 'agt',
          name: '夹具',
          createdAt: 1,
          updatedAt: 1,
          modelId: 'm1',
          systemPrompt: '你是夹具',
        ),
      );
      await store.flush();
      await store.close();

      final _BlockingEngine engine = _BlockingEngine();
      final AgentRuntime runtime = AgentRuntime(paths: paths, engine: engine);
      await runtime.sendMessage(agentId: 'agt', content: '跑起来');
      for (int i = 0; i < 200 && !runtime.conversation.isRunning('agt'); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
      expect(runtime.conversation.isRunning('agt'), isTrue);

      final Map<String, dynamic> busy = await _call(
        'DELETE',
        '/api/agents/agt',
        paths,
        params: <String, String>{'agentId': 'agt'},
        runtimeFor: (_) => runtime,
      );
      expect(busy['status'], 409);
      final Map<String, dynamic> busyBody = _bodyOf(busy);
      expect(busyBody['detail'], 'agent 正在运行，不能删除');
      expect(busyBody['error'], 'agent 正在运行，不能删除');
      expect(busyBody['running'], <dynamic>['agt']);
      expect(busyBody['hint'], isNotEmpty);
      expect(File(paths.agentFile('agt')).existsSync(), isTrue);

      engine.release.complete();
      await runtime.waitIdle();
      final Map<String, dynamic> after = await _call(
        'DELETE',
        '/api/agents/agt',
        paths,
        params: <String, String>{'agentId': 'agt'},
        runtimeFor: (_) => runtime,
      );
      expect(after['status'], 200);
      expect(_bodyOf(after)['removed'], <dynamic>['agt']);
    });
  });

  group('GET transcript', () {
    test('按会话名册校验归属；只返回带 subagent_id 标记的消息', () async {
      await _seedTranscript(paths);
      final Map<String, dynamic> reply = await _call(
        'GET',
        '/api/agents/agt/subagents/sub_1/transcript',
        paths,
        params: <String, String>{'agentId': 'agt', 'subagentId': 'sub_1'},
        query: <String, String>{'session_id': 'session_default'},
      );
      expect(reply['status'], 200);
      final Map<String, dynamic> body = _bodyOf(reply);
      expect(body['agent_id'], 'agt');
      expect(body['subagent_id'], 'sub_1');
      expect(body['session_id'], 'session_default');
      expect(body['total'], 2);
      final List<dynamic> messages = body['messages'] as List<dynamic>;
      expect(
        messages.map((dynamic m) => (m as Map)['id']),
        <dynamic>['s1', 's3'],
        reason: '完成报告与别的临时员工消息都不进 transcript',
      );
      final Map<String, dynamic> first =
          (messages.first as Map).cast<String, dynamic>();
      expect(first['timestamp'], '2026-10-25T10:00:01.000');
      expect(first['subagent_id'], 'sub_1');
      expect(first['subagent_name'], '临时员工');
      expect(first['subagent_parent_id'], 'agt');
      expect(first['subagent_level'], 1);
      // 缺省 session_id ⇒ 用默认会话（与契约的"可选/默认 session_default"一致）。
      final Map<String, dynamic> defaulted = _bodyOf(
        await _call(
          'GET',
          '/api/agents/agt/subagents/sub_1/transcript',
          paths,
          params: <String, String>{'agentId': 'agt', 'subagentId': 'sub_1'},
        ),
      );
      expect(defaulted['session_id'], 'session_default');
      expect(defaulted['total'], 2);
      final Map<String, dynamic> question =
          (messages.last as Map).cast<String, dynamic>();
      expect(question['kind'], 'ask_user_question');
      expect(question['answered'], true);
      expect(question['answer'], '继续');
      expect(question['answers'], <dynamic>['继续']);
      expect(question['options'], <dynamic>['A', 'B']);
      expect(question['questions'], <dynamic>[
        <String, dynamic>{
          'question': '继续吗',
          'options': <String>['A', 'B'],
        },
      ]);
    });

    test('404：agent / 临时员工 / 跨会话', () async {
      await _seedTranscript(paths);
      _expectError(
        await _call(
          'GET',
          '/api/agents/ghost/subagents/sub_1/transcript',
          paths,
          params: <String, String>{
            'agentId': 'ghost',
            'subagentId': 'sub_1',
          },
        ),
        404,
        'agent 不存在',
      );
      _expectError(
        await _call(
          'GET',
          '/api/agents/agt/subagents/sub_999/transcript',
          paths,
          params: <String, String>{
            'agentId': 'agt',
            'subagentId': 'sub_999',
          },
        ),
        404,
        '临时员工不存在：sub_999',
      );
      // 先打开 ses_old 的名册（装载），再在默认会话里查它 ⇒ 跨会话 404。
      final Map<String, dynamic> other = await _call(
        'GET',
        '/api/agents/agt/subagents/sub_2/transcript',
        paths,
        params: <String, String>{'agentId': 'agt', 'subagentId': 'sub_2'},
        query: <String, String>{'session_id': 'ses_old'},
      );
      expect(other['status'], 200);
      expect(_bodyOf(other)['total'], 1);
      final Map<String, dynamic> crossed = await _call(
        'GET',
        '/api/agents/agt/subagents/sub_2/transcript',
        paths,
        params: <String, String>{'agentId': 'agt', 'subagentId': 'sub_2'},
        query: <String, String>{'session_id': 'session_default'},
      );
      expect(crossed['status'], 404);
      expect(
        _bodyOf(crossed)['detail'],
        '临时员工「旧员工」属于会话 ses_old，不在这个会话（session_default）里'
        '——跨会话不保留是硬不变量。',
      );
    });
  });

  group('MP-2 模型池校验与绑定', () {
    test('POST /api/models：kind/protocol 组合与类型必填项', () async {
      _expectError(
        await _call(
          'POST',
          '/api/models',
          paths,
          body: <String, dynamic>{
            'model_id': 'bad_chat',
            'base_url': 'https://x/v1',
            'api_key': 'k',
            'kind': 'chat',
            'protocol': 'jev',
          },
        ),
        400,
        'kind=chat 只能使用 protocol=openai / responses（收到 jev）',
      );
      _expectError(
        await _call(
          'POST',
          '/api/models',
          paths,
          body: <String, dynamic>{
            'model_id': 'bad_emb',
            'base_url': 'https://x/v1',
            'api_key': 'k',
            'kind': 'embedding',
          },
        ),
        400,
        'embedding 模型必须配置 dimensions（>0）',
      );
      _expectError(
        await _call(
          'POST',
          '/api/models',
          paths,
          body: <String, dynamic>{
            'model_id': 'bad_jev',
            'base_url': 'https://x/v1',
            'api_key': 'k',
            'kind': 'decision',
          },
        ),
        400,
        'decision 模型必须配置 confidence_threshold（(0,1)）',
      );
      final Map<String, dynamic> ok = await _call(
        'POST',
        '/api/models',
        paths,
        body: <String, dynamic>{
          'model_id': 'emb_new',
          'base_url': 'https://x/v1',
          'api_key': 'k',
          'kind': 'embedding',
          'dimensions': 1024,
        },
      );
      expect(ok['status'], 200);
      expect(
        ((_bodyOf(ok)['model'] as Map)['kind']),
        'embedding',
      );
    });

    test('PATCH /api/models：kind / protocol 创建后不可改', () async {
      _expectError(
        await _call(
          'PATCH',
          '/api/models/m1',
          paths,
          params: <String, String>{'modelId': 'm1'},
          body: <String, dynamic>{'kind': 'embedding'},
        ),
        400,
        'kind 创建后不可修改（当前 chat）',
      );
      _expectError(
        await _call(
          'PATCH',
          '/api/models/m1',
          paths,
          params: <String, String>{'modelId': 'm1'},
          body: <String, dynamic>{'protocol': 'jev'},
        ),
        400,
        'protocol 创建后不可修改（当前 openai）',
      );
      final Map<String, dynamic> renamed = await _call(
        'PATCH',
        '/api/models/m1',
        paths,
        params: <String, String>{'modelId': 'm1'},
        body: <String, dynamic>{'name': '改名'},
      );
      expect(renamed['status'], 200);
      expect((_bodyOf(renamed)['model'] as Map)['name'], '改名');
    });

    test('Agent 创建 / 修改拒绝非 chat 模型', () async {
      _expectError(
        await _call(
          'POST',
          '/api/agents',
          paths,
          body: <String, dynamic>{'name': '夹具', 'model_id': 'm_emb'},
        ),
        400,
        '该模型是 embedding，不能作为对话模型（需要 kind=chat）',
      );
      await _seedAgent(paths);
      _expectError(
        await _call(
          'PATCH',
          '/api/agents/agt',
          paths,
          params: <String, String>{'agentId': 'agt'},
          body: <String, dynamic>{'model_id': 'm_jev'},
        ),
        400,
        '该模型是 decision，不能作为对话模型（需要 kind=chat）',
      );
    });
  });

  group('D7 Provider 池', () {
    test('provider CRUD：校验 / 新增自动刷新缓存 / 列表与详情', () async {
      expect(_bodyOf(await _call('GET', '/api/providers', paths)), <String, dynamic>{
        'providers': <dynamic>[],
      });
      _expectError(
        await _call(
          'POST',
          '/api/providers',
          paths,
          body: <String, dynamic>{'name': 'x'},
        ),
        400,
        'base_url 不能为空',
      );

      final Map<String, dynamic> created = await _call(
        'POST',
        '/api/providers',
        paths,
        body: <String, dynamic>{
          'name': 'DeepSeek 官方',
          'base_url': 'https://api.deepseek.com/v1/',
          'api_key': 'sk-file',
          'api_key_env': 'DEEPSEEK_API_KEY',
        },
        modelCatalog: _FakeCatalog.entries(<Map<String, Object?>>[
          <String, Object?>{
            'id': 'deepseek-v4.1-flash',
            'name': 'DeepSeek V4.1 Flash',
            'context_length': 131072,
            'architecture': <String, Object?>{
              'input_modalities': <Object?>['text', 'image'],
            },
            'reasoning': <String, Object?>{
              'supported_efforts': <Object?>['low', 'high'],
            },
            'pricing': <String, Object?>{
              'prompt': '0.0000001',
              'completion': '0.0000002',
            },
          },
        ]),
      );
      expect(created['status'], 200);
      final Map<String, dynamic> createdBody = _bodyOf(created);
      final Map<String, dynamic> provider =
          (createdBody['provider'] as Map).cast<String, dynamic>();
      expect(provider['id'], 'deepseek');
      expect(provider['base_url'], 'https://api.deepseek.com', reason: '脱敏');
      expect(provider['has_api_key'], isTrue);
      expect(provider['api_key_env'], 'DEEPSEEK_API_KEY');
      expect(provider['cached_model_count'], 1);
      final Map<String, dynamic> cache =
          (createdBody['cache'] as Map).cast<String, dynamic>();
      final Map<String, dynamic> cachedModel =
          (cache['models'] as List<dynamic>).single as Map<String, dynamic>;
      expect(cachedModel['model_id'], 'deepseek-v4.1-flash');
      expect(cachedModel['input_modalities'], <dynamic>['text', 'image']);
      expect(cachedModel['reasoning_effort_options'], <dynamic>['low', 'high']);
      // 配置与缓存都落盘（密钥只在配置文件里）。
      expect(File(paths.providerFile('deepseek')).existsSync(), isTrue);
      expect(File(paths.providerModelsFile('deepseek')).existsSync(), isTrue);
      expect(
        File(paths.providerFile('deepseek')).readAsStringSync(),
        contains('api_key: sk-file'),
      );

      final Map<String, dynamic> listed = await _call(
        'GET',
        '/api/providers',
        paths,
      );
      expect(
        ((_bodyOf(listed)['providers'] as List<dynamic>).single
            as Map<String, dynamic>)['cached_model_count'],
        1,
      );

      final Map<String, dynamic> detail = await _call(
        'GET',
        '/api/providers/deepseek',
        paths,
        params: <String, String>{'providerId': 'deepseek'},
      );
      expect(detail['status'], 200);
      expect(
        ((_bodyOf(detail)['provider'] as Map)['name']),
        'DeepSeek 官方',
      );
      expect(
        ((_bodyOf(detail)['cache'] as Map)['models'] as List<dynamic>).length,
        1,
      );

      final Map<String, dynamic> patched = await _call(
        'PATCH',
        '/api/providers/deepseek',
        paths,
        params: <String, String>{'providerId': 'deepseek'},
        body: <String, dynamic>{'name': 'DS', 'api_key_env': ''},
      );
      expect(patched['status'], 200);
      final Map<String, dynamic> patchedProvider =
          (_bodyOf(patched)['provider'] as Map).cast<String, dynamic>();
      expect(patchedProvider['name'], 'DS');
      expect(patchedProvider['api_key_env'], '', reason: '显式空串 = 清空');
      expect(patchedProvider['has_api_key'], isTrue, reason: '明文密钥保留');
    });

    test('refresh：失败保留旧条目并记 error；/models 只读缓存', () async {
      _writeProvider(paths, 'deepseek');
      writeProviderModelCache(
        paths,
        ProviderModelCache(
          providerId: 'deepseek',
          fetchedAt: '2026-11-12T00:00:00.000Z',
          models: <ProviderModelEntry>[
            const ProviderModelEntry(modelId: 'flash', name: 'Flash'),
          ],
        ),
      );
      final Map<String, dynamic> refreshed = await _call(
        'POST',
        '/api/providers/deepseek/refresh',
        paths,
        params: <String, String>{'providerId': 'deepseek'},
        modelCatalog: _FakeCatalog.failure('端点不可达'),
      );
      expect(refreshed['status'], 200);
      final Map<String, dynamic> body = _bodyOf(refreshed);
      expect(body['success'], isFalse);
      expect(body['error'], '端点不可达');
      final Map<String, dynamic> cache =
          (body['cache'] as Map).cast<String, dynamic>();
      expect(
        (cache['models'] as List<dynamic>).single,
        containsPair('model_id', 'flash'),
        reason: '失败不丢上一次的目录',
      );

      final Map<String, dynamic> models = await _call(
        'GET',
        '/api/providers/deepseek/models',
        paths,
        params: <String, String>{'providerId': 'deepseek'},
      );
      expect(models['status'], 200);
      expect(
        ((_bodyOf(models)['models'] as List<dynamic>).single
            as Map<String, dynamic>)['model_id'],
        'flash',
      );

      _expectError(
        await _call(
          'POST',
          '/api/providers/nope/refresh',
          paths,
          params: <String, String>{'providerId': 'nope'},
        ),
        404,
        'provider 不存在',
      );
    });

    test('模型身份：provider 下免端点密钥 / 重复键 409 / 裸 id 歧义', () async {
      _writeProvider(paths, 'deepseek');
      final Map<String, dynamic> created = await _call(
        'POST',
        '/api/models',
        paths,
        body: <String, dynamic>{
          'provider': 'deepseek',
          'model_id': 'flash',
          'name': 'Flash',
        },
      );
      expect(created['status'], 200);
      final Map<String, dynamic> model =
          (_bodyOf(created)['model'] as Map).cast<String, dynamic>();
      expect(model['provider'], 'deepseek');
      expect(model['key'], 'deepseek/flash');
      expect(model['has_api_key'], isFalse, reason: '密钥在 provider 上');
      expect(
        File(paths.modelFileFor(provider: 'deepseek', modelId: 'flash'))
            .existsSync(),
        isTrue,
      );

      _expectError(
        await _call(
          'POST',
          '/api/models',
          paths,
          body: <String, dynamic>{'provider': 'deepseek', 'model_id': 'flash'},
        ),
        409,
        '模型已存在：deepseek/flash',
      );
      _expectError(
        await _call(
          'POST',
          '/api/models',
          paths,
          body: <String, dynamic>{'provider': 'nope', 'model_id': 'x'},
        ),
        400,
        'provider 不存在：nope',
      );

      // 旧模型（无 provider）在读接口里归到 legacy，但绑定 id 保持裸 model_id。
      final Map<String, dynamic> listed = await _call(
        'GET',
        '/api/models',
        paths,
      );
      final List<Map<String, dynamic>> models = (_bodyOf(listed)['models']
              as List<dynamic>)
          .cast<Map<String, dynamic>>();
      final Map<String, dynamic> legacy = models.firstWhere(
        (Map<String, dynamic> item) => item['model_id'] == 'm1',
      );
      expect(legacy['provider'], 'legacy');
      expect(legacy['key'], 'legacy/m1');

      // 再挂一个 provider 下的同名模型：裸 model_id 变成歧义。
      // 走接口创建（运行时已装载配置，直接写文件它看不见）。
      await _call(
        'POST',
        '/api/providers',
        paths,
        body: <String, dynamic>{
          'name': 'mirror',
          'base_url': 'https://api.mirror.example.com/v1',
          'api_key': 'sk-m',
        },
        modelCatalog: _FakeCatalog.entries(const <Map<String, Object?>>[]),
      );
      await _call(
        'POST',
        '/api/models',
        paths,
        body: <String, dynamic>{'provider': 'mirror', 'model_id': 'm1'},
      );
      final Map<String, dynamic> ambiguous = await _call(
        'PATCH',
        '/api/models/m1',
        paths,
        params: <String, String>{'modelId': 'm1'},
        body: <String, dynamic>{'name': '改名'},
      );
      expect(ambiguous['status'], 409);
      expect(
        (_bodyOf(ambiguous)['candidates'] as List<dynamic>),
        <dynamic>['legacy/m1', 'mirror/m1'],
      );

      // URL 编码的完整键仍能精确命中。
      final Map<String, dynamic> exact = await _call(
        'PATCH',
        '/api/models/mirror%2Fm1',
        paths,
        params: <String, String>{'modelId': 'mirror/m1'},
        body: <String, dynamic>{'name': '镜像'},
      );
      expect(exact['status'], 200);
      expect((_bodyOf(exact)['model'] as Map)['key'], 'mirror/m1');
    });

    test('DELETE provider：有绑定 409；删完绑定后删除并清缓存', () async {
      _writeProvider(paths, 'deepseek');
      writeProviderModelCache(
        paths,
        ProviderModelCache(providerId: 'deepseek'),
      );
      await _call(
        'POST',
        '/api/models',
        paths,
        body: <String, dynamic>{'provider': 'deepseek', 'model_id': 'flash'},
      );

      final Map<String, dynamic> blocked = await _call(
        'DELETE',
        '/api/providers/deepseek',
        paths,
        params: <String, String>{'providerId': 'deepseek'},
      );
      expect(blocked['status'], 409);
      expect(
        _bodyOf(blocked)['bound_models'],
        <dynamic>['deepseek/flash'],
      );

      expect(
        (await _call(
          'DELETE',
          '/api/models/deepseek%2Fflash',
          paths,
          params: <String, String>{'modelId': 'deepseek/flash'},
        ))['status'],
        200,
      );
      expect(
        (await _call(
          'DELETE',
          '/api/providers/deepseek',
          paths,
          params: <String, String>{'providerId': 'deepseek'},
        ))['status'],
        200,
      );
      expect(File(paths.providerFile('deepseek')).existsSync(), isFalse);
      expect(
        File(paths.providerModelsFile('deepseek')).existsSync(),
        isFalse,
      );
    });
  });

  group('P8 模型元数据路由', () {
    test('GET 无缓存 ⇒ meta:null；POST 成功写缓存并出现在 /api/models', () async {
      final Map<String, dynamic> empty = await _call(
        'GET',
        '/api/models/m1/meta',
        paths,
        params: <String, String>{'modelId': 'm1'},
      );
      expect(empty['status'], 200);
      expect(_bodyOf(empty)['meta'], isNull);

      final Map<String, dynamic> probed = await _call(
        'POST',
        '/api/models/m1/meta',
        paths,
        params: <String, String>{'modelId': 'm1'},
        modelCatalog: _FakeCatalog.success(_meta()),
      );
      expect(probed['status'], 200);
      expect(_bodyOf(probed)['success'], isTrue);
      expect(
        ((_bodyOf(probed)['meta'] as Map)['pricing'] as Map)['prompt_per_million'],
        3,
      );

      final Map<String, dynamic> listed = await _call('GET', '/api/models', paths);
      final List<dynamic> models = _bodyOf(listed)['models'] as List<dynamic>;
      final Map<String, dynamic> m1 = models
          .cast<Map<String, dynamic>>()
          .firstWhere((Map<String, dynamic> item) => item['model_id'] == 'm1');
      expect(
        ((m1['meta'] as Map)['pricing'] as Map)['prompt_per_million'],
        3,
      );
    });

    test('POST 失败 ⇒ 200 success:false，保留上次价格只追加 error', () async {
      writeModelMeta(paths, _meta());
      final Map<String, dynamic> reply = await _call(
        'POST',
        '/api/models/m1/meta',
        paths,
        params: <String, String>{'modelId': 'm1'},
        modelCatalog: _FakeCatalog.failure('端点不可达'),
      );
      expect(reply['status'], 200);
      expect(_bodyOf(reply)['success'], isFalse);
      expect(_bodyOf(reply)['error'], '端点不可达');
      expect(
        ((_bodyOf(reply)['meta'] as Map)['pricing'] as Map)['prompt_per_million'],
        3,
      );
      expect(readModelMeta(paths, 'm1')!.error, '端点不可达');
    });

    test('PATCH 只改 name 不清缓存；改 base_url / DELETE 清缓存', () async {
      writeModelMeta(paths, _meta());
      final Map<String, dynamic> renamed = await _call(
        'PATCH',
        '/api/models/m1',
        paths,
        params: <String, String>{'modelId': 'm1'},
        body: <String, dynamic>{'name': '改名'},
      );
      expect(renamed['status'], 200);
      expect(readModelMeta(paths, 'm1'), isNotNull);

      final Map<String, dynamic> moved = await _call(
        'PATCH',
        '/api/models/m1',
        paths,
        params: <String, String>{'modelId': 'm1'},
        body: <String, dynamic>{'base_url': 'https://new.example/v1'},
      );
      expect(moved['status'], 200);
      expect(readModelMeta(paths, 'm1'), isNull);

      writeModelMeta(paths, _meta(modelId: 'm2'));
      final Map<String, dynamic> deleted = await _call(
        'DELETE',
        '/api/models/m2',
        paths,
        params: <String, String>{'modelId': 'm2'},
      );
      expect(deleted['status'], 200);
      expect(readModelMeta(paths, 'm2'), isNull);
    });

    test('模型不存在 ⇒ 404（GET / POST 都不猜）', () async {
      _expectError(
        await _call(
          'GET',
          '/api/models/nope/meta',
          paths,
          params: <String, String>{'modelId': 'nope'},
        ),
        404,
        '模型不存在',
      );
      _expectError(
        await _call(
          'POST',
          '/api/models/nope/meta',
          paths,
          params: <String, String>{'modelId': 'nope'},
          modelCatalog: _FakeCatalog.failure('不会被调用'),
        ),
        404,
        '模型不存在',
      );
    });
  });

  group('会话历史视图口径（view）', () {
    test('view=main 只回主 agent 的行；缺省 / all / 非法值都等于改造前', () async {
      await _seedAgent(paths);
      final ConversationDb db = await ConversationDbRegistry.open(
        TreePaths(paths.root),
        'agt',
      );
      for (final CoreMessage m in <CoreMessage>[
        CoreMessage(
          id: 'm1',
          agentId: 'agt',
          sessionId: 'session_default',
          role: 'agent',
          content: '主一',
          timestamp: 1,
        ),
        CoreMessage(
          id: 's1',
          agentId: 'agt',
          sessionId: 'session_default',
          role: 'agent',
          content: '临时员工的话',
          timestamp: 2,
          subagentId: 'sub_1',
        ),
        CoreMessage(
          id: 'm2',
          agentId: 'agt',
          sessionId: 'session_default',
          role: 'agent',
          content: '主二',
          timestamp: 3,
        ),
      ]) {
        await db.appendMessage(m);
      }

      Future<Map<String, dynamic>> fetch([Map<String, String>? query]) async {
        final Map<String, dynamic> reply = await _call(
          'GET',
          '/api/conversations/agt',
          paths,
          params: <String, String>{'agentId': 'agt'},
          query: query ?? const <String, String>{},
        );
        expect(reply['status'], 200);
        return _bodyOf(reply);
      }

      List<Object?> ids(Map<String, dynamic> body) => <Object?>[
            for (final dynamic m in body['messages'] as List<dynamic>)
              (m as Map<String, dynamic>)['id'],
          ];

      final Map<String, dynamic> main = await fetch(
        <String, String>{'view': 'main'},
      );
      expect(main['view'], 'main');
      expect(main['total'], 2);
      expect(ids(main), <Object?>['m1', 'm2']);

      // 大写也认（服务端统一 lowerCase）
      final Map<String, dynamic> upper = await fetch(
        <String, String>{'view': 'MAIN'},
      );
      expect(upper['view'], 'main');
      expect(upper['total'], 2);

      // 缺省 / all / 非法值：逐字等于改造前（含临时员工行）
      for (final Map<String, String> query in <Map<String, String>>[
        const <String, String>{},
        <String, String>{'view': 'all'},
        <String, String>{'view': 'everything'},
      ]) {
        final Map<String, dynamic> body = await fetch(query);
        expect(body['view'], 'all');
        expect(body['total'], 3);
        expect(ids(body), <Object?>['m1', 's1', 'm2']);
      }

      // 被排掉的那条仍可按 id 即查详情（详情端点不受 view 影响）
      final Map<String, dynamic> detail = await _call(
        'GET',
        '/api/conversations/agt/messages/s1',
        paths,
        params: <String, String>{'agentId': 'agt', 'messageId': 's1'},
        query: <String, String>{'session_id': 'session_default'},
      );
      expect(detail['status'], 200);
      expect(_bodyOf(detail)['subagent_id'], 'sub_1');

      await ConversationDbRegistry.close(
        ConversationDbRegistry.pathFor(TreePaths(paths.root), 'agt'),
      );
    });
  });

  group('GET /api/conversations/{agentId}/units 与 /runs/{runId}', () {
    test('unit 分页回摘要；run 组员按需分页；非法 runId 回 400', () async {
      await _seedAgent(paths);
      final ConversationDb db = await ConversationDbRegistry.open(
        TreePaths(paths.root),
        'agt',
      );
      await db.appendMessage(
        CoreMessage(
          id: 'u1',
          agentId: 'agt',
          sessionId: 'session_default',
          role: 'user',
          content: '开始',
          timestamp: 1,
        ),
      );
      for (int i = 1; i <= 4; i++) {
        await db.appendMessage(
          CoreMessage(
            id: 't$i',
            agentId: 'agt',
            sessionId: 'session_default',
            role: 'agent',
            content: '',
            timestamp: 1 + i,
            kind: 'tool',
            toolName: 'read',
          ),
        );
      }
      await db.appendMessage(
        CoreMessage(
          id: 'a1',
          agentId: 'agt',
          sessionId: 'session_default',
          role: 'agent',
          content: '结束',
          timestamp: 10,
        ),
      );

      final Map<String, dynamic> unitsReply = await _call(
        'GET',
        '/api/conversations/agt/units',
        paths,
        params: <String, String>{'agentId': 'agt'},
        query: <String, String>{'session_id': 'session_default', 'limit': '2'},
      );
      expect(unitsReply['status'], 200);
      final Map<String, dynamic> unitsBody = _bodyOf(unitsReply);
      expect(unitsBody['total'], 3);
      expect(unitsBody['offset'], 1);
      expect(unitsBody['has_more'], isTrue);
      final List<Map<String, dynamic>> units =
          (unitsBody['units'] as List<dynamic>).cast<Map<String, dynamic>>();
      expect(units.map((Map<String, dynamic> u) => u['kind']), <String>[
        'run',
        'message',
      ]);
      expect(units.first['message_count'], 4);
      expect(units.first['tool_count'], 4);
      expect(units.first['tool_counts_by_name'], <String, int>{'read': 4});

      final Map<String, dynamic> olderReply = await _call(
        'GET',
        '/api/conversations/agt/units',
        paths,
        params: <String, String>{'agentId': 'agt'},
        query: <String, String>{
          'session_id': 'session_default',
          'limit': '2',
          'before': '${units.first['unit_id']}',
        },
      );
      expect(olderReply['status'], 200);
      expect(_bodyOf(olderReply)['offset'], 0);

      final Map<String, dynamic> runReply = await _call(
        'GET',
        '/api/conversations/agt/runs/run:2-5',
        paths,
        params: <String, String>{'agentId': 'agt', 'runId': 'run:2-5'},
        query: <String, String>{'session_id': 'session_default', 'limit': '2'},
      );
      expect(runReply['status'], 200);
      final Map<String, dynamic> runBody = _bodyOf(runReply);
      expect(runBody['total'], 4);
      expect(runBody['has_more'], isTrue);
      expect(
        (runBody['members'] as List<dynamic>)
            .cast<Map<String, dynamic>>()
            .map((Map<String, dynamic> m) => m['id']),
        <String>['t1', 't2'],
      );

      final Map<String, dynamic> badReply = await _call(
        'GET',
        '/api/conversations/agt/runs/bad',
        paths,
        params: <String, String>{'agentId': 'agt', 'runId': 'bad'},
      );
      expect(badReply['status'], 400);
      expect('${_bodyOf(badReply)['detail']}', contains('runId 非法'));

      await ConversationDbRegistry.close(
        ConversationDbRegistry.pathFor(TreePaths(paths.root), 'agt'),
      );
    });
  });

  group('委派回包字节预算', () {
    test('超过 768 KiB 的 body 落盘走 result_path，路径在插件命名空间内', () async {
      await _seedAgent(paths);
      final ConversationDb db = await ConversationDbRegistry.open(
        TreePaths(paths.root),
        'agt',
      );
      await db.appendMessage(
        CoreMessage(
          id: 'huge',
          agentId: 'agt',
          sessionId: 'session_default',
          role: 'agent',
          content: 'z' * 900000,
          timestamp: 1,
        ),
      );

      final Map<String, dynamic> reply = await _call(
        'GET',
        '/api/conversations/agt',
        paths,
        params: <String, String>{'agentId': 'agt'},
      );
      expect(reply['status'], 200);
      expect(reply['body'], isNull);
      final String resultPath = '${reply['result_path'] ?? ''}';
      expect(resultPath, isNotEmpty);
      final File file = File(resultPath);
      expect(file.existsSync(), isTrue);
      expect(
        p.normalize(resultPath),
        startsWith(
          p.normalize(
            p.join(paths.root, 'plugin-data', kDelegateOutPluginId),
          ),
        ),
      );
      final Map<String, dynamic> body =
          (jsonDecode(file.readAsStringSync()) as Map).cast<String, dynamic>();
      expect((body['messages'] as List<dynamic>).length, 1);
      await ConversationDbRegistry.close(
        ConversationDbRegistry.pathFor(TreePaths(paths.root), 'agt'),
      );
    });
  });

  group('GET /api/agents/state', () {
    test('返回晚订阅者快照，且 state 不会被当成 agentId', () async {
      final Map<String, dynamic> created = await _call(
        'POST',
        '/api/agents',
        paths,
        body: <String, dynamic>{'name': '夹具', 'model_id': 'm1'},
      );
      final String id = ((_bodyOf(created)['agent'] as Map)['id']).toString();

      final Map<String, dynamic> reply = await _call(
        'GET',
        '/api/agents/state',
        paths,
      );
      expect(reply['status'], 200);
      final Map<String, dynamic> body = _bodyOf(reply);
      expect(body['ok'], true);
      final Map<String, dynamic> mine = (body['agents'] as List<dynamic>)
          .cast<Map<String, dynamic>>()
          .firstWhere((Map<String, dynamic> a) => a['agent_id'] == id);
      // 空闲夹具：agent 与它自己的会话都必须报 idle / own_running=false
      // （界面据此把停止键换回发送键）。
      expect(mine['state'], 'idle');
      final Map<String, dynamic> session =
          (mine['sessions'] as List<dynamic>).cast<Map<String, dynamic>>().first;
      expect(session['own_running'], false);
      expect(session['subagent_running'], false);
    });
  });
  // ── 会话级停止 / 压缩闸门（Task 6.4）────────────────────────────────
  //
  // REST 的 compact / cancel 路由固定从 `AgentRuntime.forDataDir` 取**缓存**运行时
  // （不接受 `runtimeFor` 注入），所以要验证"会话 A 在跑、B 不受影响"，只能让真实
  // 传输层卡在等响应上：[_startHangingEndpoint] 起一个永不回包的本机端点制造在途轮次。
  group('会话级停止与压缩闸门（session_id）', () {
    test(
      'POST compact 的闸门按会话：A 在跑只挡 A，不挡 B',
      () => _settleAbortedConnections(() async {
      final HttpServer hanging = await _startHangingEndpoint(paths);
      final FileTreeStore store = FileTreeStore(TreePaths(paths.root));
      store.putAgent(
        CoreAgent(
          id: 'agt',
          name: '夹具',
          createdAt: 1,
          updatedAt: 1,
          modelId: 'm_hang',
        ),
      );
      store.createSession('agt', sessionId: 'session_a');
      store.createSession('agt', sessionId: 'session_b');
      await store.flush();
      await store.close();

      final AgentRuntime runtime = AgentRuntime.forDataDir(paths.root);
      try {
        await runtime.sendMessage(
          agentId: 'agt',
          content: 'A 跑',
          sessionId: 'session_a',
        );
        await _waitFor(
          () => runtime.conversation.isSessionRunning('agt', 'session_a'),
          'A 轮次进入在跑',
        );

        // B 会话没有在途轮次：其它会话在跑不得拒绝本次压缩。
        final Map<String, dynamic> replyB = await _call(
          'POST',
          '/api/agents/agt/compact',
          paths,
          params: <String, String>{'agentId': 'agt'},
          body: <String, dynamic>{'session_id': 'session_b'},
        );
        expect(replyB['status'], 200);
        expect(
          _bodyOf(replyB)['reason'],
          isNot('agent_working'),
          reason: 'B 无在途轮次，不得被 A 会话拖住',
        );
        expect(_bodyOf(replyB)['session_id'], 'session_b');

        final Map<String, dynamic> replyA = await _call(
          'POST',
          '/api/agents/agt/compact',
          paths,
          params: <String, String>{'agentId': 'agt'},
          body: <String, dynamic>{'session_id': 'session_a'},
        );
        expect(replyA['status'], 200);
        expect(
          _bodyOf(replyA)['reason'],
          'agent_working',
          reason: 'A 自己在跑，必须被同会话闸门挡住',
        );
      } finally {
        runtime.cancel('agt');
        await runtime.waitIdle();
        await hanging.close(force: true);
      }
      }),
    );

    test(
      'POST cancel 带 session_id 只停该会话；不带 session_id 仍级联团队',
      () => _settleAbortedConnections(() async {
      final HttpServer hanging = await _startHangingEndpoint(paths);
      final FileTreeStore store = FileTreeStore(TreePaths(paths.root));
      store.putAgent(
        CoreAgent(
          id: 'top',
          name: '指挥',
          createdAt: 1,
          updatedAt: 1,
          modelId: 'm_hang',
        ),
      );
      store.putAgent(
        CoreAgent(
          id: 'mem1',
          name: '成员',
          createdAt: 2,
          updatedAt: 2,
          modelId: 'm_hang',
        )
          ..teamId = 'top'
          ..parentAgentId = 'top'
          ..level = 1,
      );
      store.createSession('top', sessionId: 'session_a');
      store.createSession('top', sessionId: 'session_b');
      await store.flush();
      await store.close();

      final AgentRuntime runtime = AgentRuntime.forDataDir(paths.root);
      try {
        await runtime.sendMessage(
          agentId: 'top',
          content: 'A 跑',
          sessionId: 'session_a',
        );
        await runtime.sendMessage(
          agentId: 'top',
          content: 'B 跑',
          sessionId: 'session_b',
        );
        await _waitFor(
          () =>
              runtime.conversation.isSessionRunning('top', 'session_a') &&
              runtime.conversation.isSessionRunning('top', 'session_b'),
          '两会话都在跑',
        );

        final Map<String, dynamic> scoped = await _call(
          'POST',
          '/api/agents/top/cancel',
          paths,
          params: <String, String>{'agentId': 'top'},
          body: <String, dynamic>{'session_id': 'session_a'},
        );
        expect(scoped['status'], 200, reason: '带 session_id 的停止不得 404');
        final Map<String, dynamic> scopedBody = _bodyOf(scoped);
        expect(scopedBody['success'], true);
        expect(scopedBody['cascade'], isFalse, reason: '会话级停止不级联团队成员');
        expect(scopedBody['cascade_ids'], <dynamic>['top']);
        expect(scopedBody['any_running'], isTrue);
        expect(scopedBody['cancelled'], <dynamic>['top']);

        await _waitFor(
          () => !runtime.conversation.isSessionRunning('top', 'session_a'),
          'A 轮次收尾',
        );
        expect(runtime.conversation.isSessionRunning('top', 'session_a'), isFalse);
        expect(
          runtime.conversation.isSessionRunning('top', 'session_b'),
          isTrue,
          reason: 'B 会话继续跑',
        );

        // 对照：不带 session_id = agent 级全停（TOP 级联团队成员）。
        final Map<String, dynamic> all = _bodyOf(
          await _call(
            'POST',
            '/api/agents/top/cancel',
            paths,
            params: <String, String>{'agentId': 'top'},
          ),
        );
        expect(all['cascade'], isTrue);
        expect(all['cascade_ids'], containsAll(<String>['top', 'mem1']));
        expect(all['any_running'], isTrue, reason: 'B 会话此时仍在跑');
        await _waitFor(
          () => !runtime.conversation.isSessionRunning('top', 'session_b'),
          'B 轮次收尾',
        );
        expect(runtime.conversation.isSessionRunning('top', 'session_b'), isFalse);
      } finally {
        runtime.cancel('top');
        await runtime.waitIdle();
        await hanging.close(force: true);
      }
      }),
    );
  });

  group('POST /api/agents/{agentId}/messages：正文与附件', () {
    test(
      '仅附件、无正文是合法的（2026-11-28）',
      () => _settleAbortedConnections(() async {
        // 假端点只吞不回：这条消息会进入一轮"在跑"，但它落库发生在生成之前，
        // 本用例只断言落库与回包（不需要真模型）。
        final HttpServer hanging = await _startHangingEndpoint(paths);
        final FileTreeStore store = FileTreeStore(TreePaths(paths.root));
        store.putAgent(
          CoreAgent(
            id: 'agt',
            name: '夹具',
            createdAt: 1,
            updatedAt: 1,
            modelId: 'm_hang',
          ),
        );
        await store.flush();
        await store.close();
        final AgentRuntime runtime = AgentRuntime.forDataDir(paths.root);
        try {
          final Map<String, dynamic> reply = await _call(
            'POST',
            '/api/agents/agt/messages',
            paths,
            params: <String, String>{'agentId': 'agt'},
            body: <String, dynamic>{
              'content': '',
              'attachments': <Map<String, dynamic>>[
                <String, dynamic>{
                  'name': 'a.png',
                  'path': '.input/20261128/a.png',
                  'size': 10,
                  'type': 'png',
                },
              ],
            },
          );
          expect(reply['status'], 200, reason: '纯附件消息不能被 400 拦掉');
          final Map<String, dynamic> body = _bodyOf(reply);
          expect(body['success'], isTrue);
          final String sessionId = (body['session_id'] ?? '') as String;
          expect(sessionId, isNotEmpty);

          // 落库：历史里那条 user 消息带着附件（模型据此才能读到）。
          // 消息库是异步装载的（conversation.semdb），读之前先 ensure。
          await runtime.store.ensureMessagesLoaded('agt', sessionId);
          final List<CoreMessage> messages = runtime.store.sessionMessages(
            'agt',
            sessionId,
          );
          final CoreMessage user = messages.lastWhere(
            (CoreMessage m) => m.role == 'user',
          );
          expect(user.content, isEmpty);
          expect(user.attachments, isNotNull);
          expect(user.attachments!.single['path'], '.input/20261128/a.png');
        } finally {
          runtime.cancel('agt');
          // 强关连接后这一轮才能收尾（假端点永不回包）；给一个有界等待，
          // 万一仍未收敛也不让用例吊死——tearDown 的 debugCloseAll 兜底。
          await hanging.close(force: true);
          try {
            await runtime
                .waitIdle()
                .timeout(const Duration(seconds: 5));
          } catch (_) {}
        }
      }),
    );

    test('正文与附件都空 ⇒ 400（真的空消息）', () async {
      final FileTreeStore store = FileTreeStore(TreePaths(paths.root));
      store.putAgent(
        CoreAgent(
          id: 'agt',
          name: '夹具',
          createdAt: 1,
          updatedAt: 1,
          modelId: 'm1',
        ),
      );
      await store.flush();
      await store.close();
      final Map<String, dynamic> reply = await _call(
        'POST',
        '/api/agents/agt/messages',
        paths,
        params: <String, String>{'agentId': 'agt'},
        body: <String, dynamic>{'content': '   '},
      );
      expect(reply['status'], 400);
      expect('${_bodyOf(reply)['detail']}', contains('content 不能为空'));
    });
  });
}

ModelMeta _meta({String modelId = 'm1'}) => ModelMeta(
  modelId: modelId,
  pricing: const ModelPricing(
    promptPerMillion: 3,
    completionPerMillion: 15,
  ),
  reasoningEffortOptions: const <String>['low', 'high'],
  reasoningSupported: true,
  contextLength: 128000,
  source: 'openai.models',
  fetchedAt: '2026-11-10T10:00:00',
);

class _FakeCatalog extends ModelCatalogClient {
  _FakeCatalog.success(this.meta)
    : failure = null,
      entries = null;
  _FakeCatalog.failure(this.failure)
    : meta = null,
      entries = null;
  _FakeCatalog.entries(this.entries)
    : meta = null,
      failure = null;

  final ModelMeta? meta;
  final String? failure;
  final List<Map<String, Object?>>? entries;

  @override
  Future<ModelMeta> probe(
    CoreModelConfig model, {
    DateTime Function()? clock,
  }) async {
    final String? error = failure;
    if (error != null) throw ModelMetaFailure(error);
    return meta!;
  }

  @override
  Future<List<Map<String, Object?>>> fetchCatalog({
    required String baseUrl,
    required String apiKey,
  }) async {
    final String? error = failure;
    if (error != null) throw ModelMetaFailure(error);
    return entries ?? const <Map<String, Object?>>[];
  }
}

/// provider 夹具（含明文密钥）。
void _writeProvider(AgentDataPaths paths, String id) {
  File(paths.providerFile(id))
    ..createSync(recursive: true)
    ..writeAsStringSync(
      'id: $id\n'
      'name: $id provider\n'
      'base_url: https://api.deepseek.com/v1\n'
      'api_key: sk-$id\n'
      'protocol: openai\n'
      'enabled: true\n',
    );
}

Future<Map<String, dynamic>> _call(
  String method,
  String path,
  AgentDataPaths paths, {
  Map<String, String> params = const <String, String>{},
  Map<String, String> query = const <String, String>{},
  Map<String, dynamic>? body,
  AgentRuntime Function(String dataDir)? runtimeFor,
  ModelCatalogClient? modelCatalog,
}) => handleApiDelegate(
  <String, dynamic>{
    'method': method,
    'path': path,
    'params': params,
    'query': query,
    'headers': <String, dynamic>{},
    'scope': <String, dynamic>{},
    'workspace_dir': '',
    'data_dir': paths.root,
    'agent_id': params['agentId'] ?? '',
    'team_id': '',
    'request_id': 'test-$method-$path',
    'body': ?body,
  },
  runtimeFor: runtimeFor,
  modelCatalog: modelCatalog,
);

Map<String, dynamic> _bodyOf(Map<String, dynamic> reply) =>
    (jsonDecode('${reply['body'] ?? '{}'}') as Map).cast<String, dynamic>();

void _expectError(
  Map<String, dynamic> reply,
  int status,
  String detail,
) {
  expect(reply['status'], status);
  expect(_bodyOf(reply), <String, dynamic>{'detail': detail});
}

Future<void> _seedAgent(AgentDataPaths paths) async {
  final FileTreeStore store = FileTreeStore(TreePaths(paths.root));
  store.putAgent(
    CoreAgent(
      id: 'agt',
      name: '旧名',
      createdAt: 1,
      updatedAt: 1,
      modelId: 'm1',
      systemPrompt: '旧提示',
    ),
  );
  await store.flush();
  await store.close();
}

Future<({String top, String child, String grandchild})> _seedTeam(
  AgentDataPaths paths,
) async {
  final FileTreeStore store = FileTreeStore(TreePaths(paths.root));
  final CoreAgent top = store.createAgent(name: '指挥', modelId: 'm1');
  final CoreAgent child = store.createAgent(name: '成员', modelId: 'm1')
    ..teamId = top.id
    ..parentAgentId = top.id
    ..level = 1;
  store.putAgent(child);
  final CoreAgent grandchild = store.createAgent(name: '下级', modelId: 'm1')
    ..teamId = top.id
    ..parentAgentId = child.id
    ..level = 2;
  store.putAgent(grandchild);
  await store.flush();
  await store.close();
  return (top: top.id, child: child.id, grandchild: grandchild.id);
}

Future<void> _seedTranscript(AgentDataPaths paths) async {
  final FileTreeStore store = FileTreeStore(TreePaths(paths.root));
  store.putAgent(
    CoreAgent(
      id: 'agt',
      name: '夹具',
      createdAt: 1,
      updatedAt: 1,
      modelId: 'm1',
    ),
  );
  await store.flush();
  store.putSubagent(
    CoreSubagent(
      id: 'sub_1',
      name: '临时员工',
      ownerAgentId: 'agt',
      sessionId: 'session_default',
      parentId: 'agt',
      level: 1,
      createdAt: 1761360000000,
      updatedAt: 1761360000000,
      agent: CoreAgent(
        id: 'sub_1',
        name: '临时员工',
        createdAt: 1761360000000,
        updatedAt: 1761360000000,
        parentAgentId: 'agt',
      ),
    ),
  );
  store.putSubagent(
    CoreSubagent(
      id: 'sub_2',
      name: '旧员工',
      ownerAgentId: 'agt',
      sessionId: 'ses_old',
      parentId: 'agt',
      level: 1,
      createdAt: 1761360000000,
      updatedAt: 1761360000000,
      agent: CoreAgent(
        id: 'sub_2',
        name: '旧员工',
        createdAt: 1761360000000,
        updatedAt: 1761360000000,
        parentAgentId: 'agt',
      ),
    ),
  );
  store.createSession('agt', title: '旧会话', sessionId: 'ses_old');
  int at(String iso) => DateTime.parse(iso).millisecondsSinceEpoch;
  store.appendMessage(
    CoreMessage(
      id: 's1',
      agentId: 'agt',
      sessionId: 'session_default',
      role: 'agent',
      content: '整理日志',
      kind: 'text',
      timestamp: at('2026-10-25T10:00:01.000'),
      subagentId: 'sub_1',
      subagentName: '临时员工',
      subagentParentId: 'agt',
      subagentLevel: 1,
    ),
  );
  store.appendMessage(
    CoreMessage(
      id: 's2',
      agentId: 'agt',
      sessionId: 'session_default',
      role: 'agent',
      content: '完成了',
      kind: 'subagent_report',
      timestamp: at('2026-10-25T10:00:02.000'),
      subagentId: 'sub_1',
      subagentName: '临时员工',
      subagentParentId: 'agt',
      subagentLevel: 1,
    ),
  );
  store.appendMessage(
    CoreMessage(
      id: 's3',
      agentId: 'agt',
      sessionId: 'session_default',
      role: 'agent',
      content: '继续吗',
      kind: 'ask_user_question',
      timestamp: at('2026-10-25T10:00:03.000'),
      subagentId: 'sub_1',
      subagentName: '临时员工',
      subagentParentId: 'agt',
      subagentLevel: 1,
    ),
  );
  store.appendMessage(
    CoreMessage(
      id: 's4',
      agentId: 'agt',
      sessionId: 'session_default',
      role: 'agent',
      content: '别的临时员工',
      kind: 'text',
      timestamp: at('2026-10-25T10:00:04.000'),
      subagentId: 'sub_x',
    ),
  );
  store.appendMessage(
    CoreMessage(
      id: 's9',
      agentId: 'agt',
      sessionId: 'ses_old',
      role: 'agent',
      content: '旧会话里的活',
      kind: 'text',
      timestamp: at('2026-10-25T10:00:05.000'),
      subagentId: 'sub_2',
      subagentName: '旧员工',
      subagentParentId: 'agt',
      subagentLevel: 1,
    ),
  );
  await store.flush();
  await store.close();

  final FileQuestionStore questions = FileQuestionStore(TreePaths(paths.root));
  questions.add(
    QuestionRecord(
      qid: 's3',
      agentId: 'agt',
      sessionId: 'session_default',
      questions: <AskedQuestion>[
        AskedQuestion(question: '继续吗', options: <String>['A', 'B']),
      ],
      answers: <String>['继续'],
      answer: '继续',
      status: QuestionStatus.answered,
      createdAt: 1761360003000,
      answeredAt: 1761360004000,
    ),
  );
  await questions.flush();
}

/// 模型池：POST /api/agents 要求 model_id 已在池中。
void _writeModels(AgentDataPaths paths) {
  final Directory dir = Directory(paths.modelsDir)
    ..createSync(recursive: true);
  File(p.join(dir.path, 'm1.yaml')).writeAsStringSync(
    'model_id: m1\n'
    'name: 模型一\n'
    'base_url: https://api.example.com/v1\n'
    'api_key: sk-secret\n'
    'max_seqlen: 64000\n',
  );
  File(p.join(dir.path, 'm2.yaml')).writeAsStringSync(
    'model_id: m2\n'
    'name: 模型二\n'
    'base_url: http://127.0.0.1:8080/\n',
  );
  File(p.join(dir.path, 'm_emb.yaml')).writeAsStringSync(
    'model_id: m_emb\n'
    'name: 嵌入模型\n'
    'kind: embedding\n'
    'dimensions: 1024\n'
    'base_url: https://api.example.com/v1\n'
    'api_key: sk-emb\n',
  );
  File(p.join(dir.path, 'm_jev.yaml')).writeAsStringSync(
    'model_id: m_jev\n'
    'name: 决策模型\n'
    'kind: decision\n'
    'confidence_threshold: 0.7\n'
    'base_url: https://api.example.com/v1\n'
    'api_key: sk-jev\n',
  );
}

/// 起一个"永不回响应头"的本机端点，并写一个指向它的模型 `m_hang`。
///
/// 为什么需要它：REST 的 compact / cancel 路由固定从 `AgentRuntime.forDataDir`
/// 取缓存运行时（不接受 `runtimeFor` 注入），要让路由看到"某会话正在跑"，只能让
/// 真实 `LlmAgentEngine` 真的卡在等响应上。取消时传输层会 abort，轮次随即收尾。
Future<HttpServer> _startHangingEndpoint(AgentDataPaths paths) async {
  final HttpServer server = await HttpServer.bind(
    InternetAddress.loopbackIPv4,
    0,
  );
  Directory(paths.modelsDir).createSync(recursive: true);
  File(p.join(paths.modelsDir, 'm_hang.yaml')).writeAsStringSync(
    'model_id: m_hang\n'
    'name: 挂起模型\n'
    'base_url: http://127.0.0.1:${server.port}/v1\n'
    'api_key: sk-hang\n'
    'max_seqlen: 64000\n',
  );
  server.listen((HttpRequest request) async {
    try {
      // 只吞请求体、永不回包（handler 不结束，HttpServer 就不会自动收尾响应）：
      // 客户端停在"等响应头"，这一轮就一直在跑。
      await request.drain<void>();
      await Completer<void>().future;
    } catch (_) {
      // 测试结束强关连接时的正常噪音。
    }
  });
  return server;
}

/// 轮询等待条件成立（测试里的"在跑 / 收尾"都是异步落地的）。
Future<void> _waitFor(
  bool Function() predicate,
  String reason, {
  int tries = 5000,
}) async {
  for (int i = 0; i < tries; i++) {
    if (predicate()) return;
    await Future<void>.delayed(const Duration(milliseconds: 1));
  }
  fail('等待超时：$reason');
}

/// 等 abort 掉的 HTTP 连接把错误吐完，只吞掉那条连接噪音。
///
/// 停止生成时 `HttpSseTransport._awaitResponseHeaders` 会 `request.abort()`；它只
/// ignore 了响应 future，`HttpClient` 底层仍可能把
/// `HttpException: Connection closed before full header was received` 抛到当前 zone
/// （既有传输层行为，与本次改动无关）。不接住它，测试会以
/// "test failed after it had already completed" 把**已经通过的断言**判成失败。
/// 只屏蔽这一种错误，其余（含断言失败）原样上抛。
Future<void> _settleAbortedConnections(Future<void> Function() body) {
  final Completer<void> done = Completer<void>();
  runZonedGuarded<void>(
    () async {
      try {
        await body();
        if (!done.isCompleted) done.complete();
      } catch (error, stack) {
        if (!done.isCompleted) done.completeError(error, stack);
      }
    },
    (Object error, StackTrace stack) {
      if (error is HttpException &&
          '$error'.contains('Connection closed before full header')) {
        return;
      }
      if (!done.isCompleted) done.completeError(error, stack);
    },
  );
  return done.future;
}

/// 会一直挂到 [release] 的引擎：用于稳定触发"运行中不能删"的 409。
class _BlockingEngine implements AgentEngine {
  final Completer<void> release = Completer<void>();

  @override
  Stream<AgentEvent> run(
    AgentRunContext context, {
    required bool Function() isCancelled,
  }) async* {
    await release.future;
    yield const AgentDone(finishReason: 'stop');
  }

  @override
  Future<void> close() async {}
}
