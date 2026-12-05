import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';
import 'package:tree_agent_loop/src/agent/compaction_service.dart';
import 'package:tree_agent_loop/src/agent/scripted_agent.dart';
import 'package:tree_agent_loop/src/agent/subagent_service.dart';
import 'package:tree_agent_loop/src/agent/workspace_prompt.dart';
import 'package:tree_agent_loop/src/llm/llm_agent_engine.dart';
import 'package:tree_agent_loop/src/llm/vision_files.dart';
import 'package:tree_agent_loop/src/memory/memory_db.dart';
import 'package:tree_agent_loop/src/memory/memory_pipeline.dart';
import 'package:tree_agent_loop/src/memory/memory_pipeline_types.dart';
import 'package:tree_agent_loop/src/message/inbox_ledger.dart';
import 'package:tree_agent_loop/src/paths.dart';
import 'package:tree_agent_loop/src/runtime/agent_runtime.dart';
import 'package:tree_agent_loop/src/store/file_store.dart';
import 'package:tree_agent_loop/src/store/records.dart';
import 'package:tree_agent_loop/src/store/tree_paths.dart';
import 'package:tree_agent_loop/src/tool/subagent_tool.dart';
import 'package:tree_agent_loop/src/tool/tool_policy.dart';
import 'package:tree_agent_loop/src/workspace/workspace_io.dart';

void main() {
  late Directory temp;
  late AgentDataPaths paths;

  setUp(() async {
    temp = Directory.systemTemp.createTempSync('tree_agent_runtime_');
    paths = AgentDataPaths(temp.path);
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
    await AgentRuntime.debugCloseAll();
  });

  tearDown(() async {
    AgentRuntime.stationClient = null;
    AgentRuntime.stationTrigger = null;
    // 提示词 provider 是全局变量：runtime 构造器会赋值，跑完必须还原，否则会串到
    // 后续用例（它们用的是另一个 runtime / 压根没接线的场景）。
    specIndexProvider = null;
    selectedSpecsProvider = null;
    systemPromptFileProvider = null;
    await AgentRuntime.debugCloseAll();
    try {
      if (temp.existsSync()) temp.deleteSync(recursive: true);
    } catch (_) {}
  });

  test('Spec 两段按工具策略注入：没勾 spec 就连索引都不给（用户 2026-11-29）', () async {
    final AgentRuntime runtime = AgentRuntime(paths: paths);
    runtime.store.putAgent(
      CoreAgent(
        id: 'agt_no_spec',
        name: '没勾规范',
        createdAt: 1,
        updatedAt: 1,
        modelId: 'm1',
        toolPolicy: <String>['read', 'grep', 'terminal'],
      ),
    );
    runtime.store.putAgent(
      CoreAgent(
        id: 'agt_with_spec',
        name: '勾了规范',
        createdAt: 1,
        updatedAt: 1,
        modelId: 'm1',
        toolPolicy: <String>['read', 'spec'],
      ),
    );
    final CoreAgent noSpec = runtime.store.agent('agt_no_spec')!;
    final CoreAgent withSpec = runtime.store.agent('agt_with_spec')!;

    // provider 层：没这个工具 ⇒ 直接空串（连内置模板也不给，免得诱导它去 select）
    expect(specIndexProvider!(noSpec), isEmpty);
    expect(selectedSpecsProvider!(noSpec, 'session_default'), isEmpty);
    // 有这个工具 ⇒ 索引照给（冷的时候回内置模板），没挂 hook 时全文仍为空
    expect(specIndexProvider!(withSpec), isNotEmpty);
    expect(
      selectedSpecsProvider!(withSpec, 'session_default'),
      isEmpty,
      reason: '没挂 hook 就没有全文段',
    );

    // 拼装层：这才是"快照生成时"真正看到的字节
    expect(
      systemPromptWithWorkspace(noSpec),
      isNot(contains('Spec 索引')),
      reason: '没勾 spec 的 agent 提示词里不该出现索引段',
    );
    expect(systemPromptWithWorkspace(withSpec), contains('Spec 索引'));
    await runtime.close();
  });

  test('默认引擎接线了视觉 / 媒体解析器（if_vision·if_audio·if_video 的送达链路）', () async {
    final AgentRuntime runtime = AgentRuntime(paths: paths);
    expect(
      runtime.llmEngine?.visionResolver,
      isA<WorkspaceVisionFileResolver>(),
    );
    expect(
      runtime.llmEngine?.mediaResolver,
      isA<WorkspaceMediaFileResolver>(),
      reason: '音频 / 视频要在出站时现读现传，漏接就只剩路径说明',
    );
    await runtime.close();
  });

  test('记忆管道钩子：消息落库后触发 tick；单飞；异常不阻断回答', () async {
    final MemoryDb db = await MemoryDbRegistry.openAt(temp.path, 'agt');
    final List<String> reads = <String>[];
    final MemoryPipeline pipeline = MemoryPipeline(
      db: db,
      readMessages: (String agentId, String sessionId, int watermark) async {
        reads.add('$agentId|$sessionId@$watermark');
        return const <PipelineMessage>[];
      },
      llm: ({
        required String prompt,
        String? system,
        bool json = false,
        int? maxTokens,
      }) async =>
          const LlmOutcome.ok(''),
      embedder: (List<String> inputs) async => EmbeddingBatch(
        modelId: 'embed-test',
        vectors: <List<double>>[
          for (final String _ in inputs) <double>[1, 0],
        ],
      ),
      clock: () => 0,
    );

    final AgentRuntime runtime = AgentRuntime(
      paths: paths,
      engine: ScriptedAgent(chunkDelay: Duration.zero),
    );
    runtime.memoryPipelineFactory = (String _) async => pipeline;
    final Map<String, dynamic> sent = (await runtime.sendMessage(
      agentId: 'agt',
      content: '你好',
    ))!;
    await runtime.waitIdle();
    expect(sent['success'], isTrue);
    expect(reads, isNotEmpty, reason: '入站 / 轮次收尾至少触发一次');

    // 单飞：并发两次 tick，后到的那次报"已在运行"。
    final List<PipelineTickResult> results = await Future.wait(
      <Future<PipelineTickResult>>[
        pipeline.tick(agentId: 'agt', sessionId: 's1'),
        pipeline.tick(agentId: 'agt', sessionId: 's1'),
      ],
    );
    expect(
      results.any((PipelineTickResult r) =>
          r.errors.any((String e) => e.contains('已在运行'))),
      isTrue,
    );
    await runtime.close();

    // 工厂抛异常 ⇒ 钩子吞掉并记日志，回答链路不受影响。
    final AgentRuntime broken = AgentRuntime(
      paths: paths,
      engine: ScriptedAgent(chunkDelay: Duration.zero),
    );
    broken.memoryPipelineFactory =
        (String _) async => throw StateError('boom');
    final Map<String, dynamic> ok = (await broken.sendMessage(
      agentId: 'agt',
      content: '照常回复',
    ))!;
    await broken.waitIdle();
    expect(ok['success'], isTrue);
    await broken.close();
    MemoryDbRegistry.forgetForTest(temp.path, 'agt');
    await db.database.close();
  });

  test('运行时能认出临时员工（subagent 不再报"未注册或已被清理"）', () async {
    final AgentRuntime runtime = AgentRuntime(
      paths: paths,
      engine: ScriptedAgent(chunkDelay: Duration.zero),
    );
    const String subId = 'sub_runtime_1';
    runtime.registry.put(
      CoreSubagent(
        id: subId,
        name: '临时员工',
        ownerAgentId: 'agt',
        sessionId: 's1',
        parentId: 'agt',
        level: 1,
        agent: CoreAgent(
          id: subId,
          name: '临时员工',
          createdAt: 1,
          updatedAt: 1,
          modelId: 'm1',
        ),
        createdAt: 1,
        updatedAt: 1,
      ),
    );
    expect(runtime.subagentStore.agent(subId), isNotNull);
    final SubagentTurnResult result = await runtime.conversation.runSubagent(
      const SubagentTurnRequest(
        tag: SubagentTag(id: subId, name: '临时员工', parentId: 'agt', level: 1),
        ownerAgentId: 'agt',
        sessionId: 's1',
        task: '列出工作空间根目录',
      ),
    );
    expect(result.error, isNot(contains('未注册')));
    // 停止临时员工（`sub_…`）：按名册解析归属会话，不再因为"真实 agent 名册里
    // 查不到"而返回 null（端点 404）；会话级、不级联团队。
    final Map<String, dynamic>? stopped = runtime.cancel(subId, sessionId: 's1');
    expect(stopped, isNotNull);
    expect(stopped!['cascade'], isFalse);
    expect(stopped['cascade_ids'], <String>[subId]);
    expect(stopped['any_running'], isFalse, reason: '这一轮已跑完');
    expect(runtime.cancel('sub_ghost', sessionId: 's1'), isNull, reason: '名册里没有 ⇒ 404');
    await runtime.close();
  });

  test('工具贡献收集：信封带 team_id，插件工具进入目录（核心缺 team 会 skipped_scope）', () async {
    final AgentRuntime runtime = AgentRuntime(
      paths: paths,
      engine: ScriptedAgent(chunkDelay: Duration.zero),
    );
    Map<String, dynamic>? seenScope;
    AgentRuntime.stationTrigger =
        (
          String stationId,
          Object? payload,
          Map<String, dynamic> meta,
          Map<String, dynamic> scope, {
          String? topic,
        }) async {
          seenScope = scope;
          return <String, dynamic>{
            'ok': true,
            'result': <String, dynamic>{
              'items': <Map<String, dynamic>>[
                <String, dynamic>{
                  'plugin_id': 'extra-tools',
                  'payload': <String, dynamic>{
                    'tools': <Map<String, dynamic>>[
                      <String, dynamic>{
                        'name': 'hello_tool',
                        'description': '贡献工具',
                        'parameters': <String, dynamic>{
                          'type': 'object',
                          'properties': <String, dynamic>{},
                        },
                      },
                    ],
                  },
                },
              ],
            },
          };
        };
    await runtime.refreshContributedTools(agentId: 'agt');
    expect(seenScope, isNotNull);
    expect(seenScope!['team_id'], 'agt', reason: 'TOP 的团队就是自己；空 team 会被核心丢弃');
    expect(seenScope!['mode_key'], 'local');
    final List<String> names = runtime.stationToolRunner
        .catalogFor(agentId: 'agt')
        .map((ToolCatalogEntry entry) => entry.name)
        .toList();
    expect(names, contains('plugin__extra-tools__hello_tool'));
  });

  test('工具贡献收集：tools/list（无 team 归属）的工具在采集期按调用点 team 并入目录', () async {
    final AgentRuntime runtime = AgentRuntime(
      paths: paths,
      engine: ScriptedAgent(chunkDelay: Duration.zero),
    );
    AgentRuntime.stationTrigger =
        (
          String stationId,
          Object? payload,
          Map<String, dynamic> meta,
          Map<String, dynamic> scope, {
          String? topic,
        }) async => <String, dynamic>{
          'ok': true,
          'result': <String, dynamic>{'items': <Map<String, dynamic>>[]},
        };
    Map<String, dynamic>? seenScope;
    AgentRuntime.stationClient =
        (
          String command,
          Map<String, dynamic> arguments,
          Map<String, dynamic> scope,
        ) async {
          expect(command, 'plugin.list');
          expect(arguments['include_tools'], isTrue);
          seenScope = scope;
          return <String, dynamic>{
            'ok': true,
            'plugins': <Map<String, dynamic>>[
              <String, dynamic>{
                'plugin_id': 'self_updater',
                'running': true,
                'tools': <Map<String, dynamic>>[
                  <String, dynamic>{
                    'name': 'plugin_hot_restart',
                    'description': '热重启插件',
                    'parameters': <String, dynamic>{'type': 'object'},
                  },
                ],
              },
            ],
          };
        };
    await runtime.refreshContributedTools(agentId: 'agt');
    expect(seenScope, isNotNull);
    expect(seenScope!['team_id'], 'agt', reason: '采集期按调用点 team 归属');
    final List<String> names = runtime.stationToolRunner
        .catalogFor(agentId: 'agt')
        .map((ToolCatalogEntry entry) => entry.name)
        .toList();
    expect(names, contains('plugin__self_updater__plugin_hot_restart'));
    await runtime.close();
  });

  /// 压缩中转点的公共夹具：取 agent / 会话，并在用例结束时收尾。
  Future<(AgentRuntime, CoreAgent, CoreSession)> compactFixture() async {
    final AgentRuntime runtime = AgentRuntime(
      paths: paths,
      engine: ScriptedAgent(chunkDelay: Duration.zero),
    );
    return (
      runtime,
      runtime.store.agent('agt')!,
      runtime.store.ensureDefaultSession('agt'),
    );
  }

  test('压缩中转点：插件接管 ⇒ 回包翻译成整份上下文（含引擎口径的 request）', () async {
    final (AgentRuntime runtime, CoreAgent agent, CoreSession session) =
        await compactFixture();
    String? seenStation;
    Map<String, dynamic>? seenPayload;
    Map<String, dynamic>? seenScope;
    AgentRuntime.stationTrigger =
        (
          String stationId,
          Object? payload,
          Map<String, dynamic> meta,
          Map<String, dynamic> scope, {
          String? topic,
        }) async {
          seenStation = stationId;
          seenPayload = payload is Map
              ? payload.map((dynamic k, dynamic v) => MapEntry(k.toString(), v))
              : null;
          seenScope = scope;
          return <String, dynamic>{
            'ok': true,
            'result': <String, dynamic>{
              'handled': true,
              'replaced': true,
              'plugin_id': 'compact',
              'data': <String, dynamic>{
                'messages': <Map<String, dynamic>>[
                  <String, dynamic>{'role': 'system', 'content': '插件摘要'},
                  <String, dynamic>{'role': 'user', 'content': '最近一轮'},
                ],
                'covered_message_count': 3,
              },
            },
          };
        };
    final CompactionRelayReply? reply = await runtime.compaction.relayHook!(
      agent: agent,
      session: session,
      systemPrompt: '系统提示词',
      totalMessageCount: 5,
      compactedMessageCount: 2,
      existingSummary: '上次摘要',
      wireRequest: <String, dynamic>{
        'model': 'm1',
        'messages': <Map<String, dynamic>>[
          <String, dynamic>{'role': 'user', 'content': '你好'},
        ],
      },
    );
    expect(seenStation, 'system.relay.context.compact');
    expect(seenPayload!['agent_id'], 'agt');
    expect(seenPayload!['team_id'], 'agt', reason: '核心不持有领域数据，归属由这里自报');
    expect(seenPayload!['mode_key'], 'local');
    expect(seenPayload!['total_message_count'], 5);
    expect(seenPayload!['compacted_message_count'], 2);
    expect(seenPayload!['existing_summary'], '上次摘要');
    expect(seenPayload!['request'], isNotNull, reason: '线形请求是插件的唯一原料');
    expect(seenScope!['team_id'], 'agt', reason: 'TOP 的团队就是自己');
    expect(seenScope!['mode_key'], 'local');
    expect(reply, isNotNull);
    expect(reply!.coveredMessageCount, 3);
    expect(reply.messages.length, 2);
    expect(reply.messages.first['role'], 'system');
    await runtime.close();
  });

  test('压缩中转点：订阅者回 null 载荷（原数据放行）⇒ 回 null 且原因原样保留', () async {
    final (AgentRuntime runtime, CoreAgent agent, CoreSession session) =
        await compactFixture();
    AgentRuntime.stationTrigger =
        (
          String stationId,
          Object? payload,
          Map<String, dynamic> meta,
          Map<String, dynamic> scope, {
          String? topic,
        }) async => <String, dynamic>{
          'ok': true,
          'result': <String, dynamic>{
            // 总线口径：订阅者回 null 载荷 = "已响应、放行原数据"——
            // handled 仍是 true，data 还是我们发出去的那份，只有 replaced=false。
            'handled': true,
            'replaced': false,
            'data': <String, dynamic>{
              'agent_id': 'agt',
              'total_message_count': 5,
            },
            'plugin_id': 'compact',
            'reason': '没有可压的内容（整段都要保留）',
          },
        };
    final CompactionRelayReply? reply = await runtime.compaction.relayHook!(
      agent: agent,
      session: session,
      systemPrompt: '系统提示词',
      totalMessageCount: 5,
      compactedMessageCount: 2,
      existingSummary: '',
      wireRequest: null,
    );
    expect(reply, isNull);
    final ({String reason, bool hasSubscriber})? skip = runtime.compaction
        .relaySkipOf('agt', session.sessionId);
    expect(skip, isNotNull);
    expect(skip!.reason, contains('没有可压的内容'));
    expect(skip.hasSubscriber, isTrue, reason: '有订阅者却没接管才该写进会话通知');
    await runtime.close();
  });

  test('压缩中转点：回包形状非法 ⇒ 不接管（不猜水位线）', () async {
    final (AgentRuntime runtime, CoreAgent agent, CoreSession session) =
        await compactFixture();
    AgentRuntime.stationTrigger =
        (
          String stationId,
          Object? payload,
          Map<String, dynamic> meta,
          Map<String, dynamic> scope, {
          String? topic,
        }) async => <String, dynamic>{
          'ok': true,
          'result': <String, dynamic>{
            'handled': true,
            'replaced': true,
            'plugin_id': 'compact',
            'data': <String, dynamic>{'messages': <Object?>[]},
          },
        };
    final CompactionRelayReply? reply = await runtime.compaction.relayHook!(
      agent: agent,
      session: session,
      systemPrompt: '系统提示词',
      totalMessageCount: 5,
      compactedMessageCount: 2,
      existingSummary: '',
      wireRequest: null,
    );
    expect(reply, isNull);
    expect(
      runtime.compaction.relaySkipOf('agt', session.sessionId)?.reason,
      contains('messages'),
    );
    await runtime.close();
  });

  test('sendMessage：新会话 + 落库 + 脚本回复 + 帧序列；第二次复用会话', () async {
    final AgentRuntime runtime = AgentRuntime(
      paths: paths,
      engine: ScriptedAgent(chunkDelay: Duration.zero),
    );
    final Map<String, dynamic> first = (await runtime.sendMessage(
      agentId: 'agt',
      content: '你好',
    ))!;
    expect(first['success'], isTrue);
    expect(first['agent_id'], 'agt');
    expect(first['session_created'], isTrue);
    final String sessionId = first['session_id'] as String;
    expect(sessionId, isNotEmpty);
    await runtime.waitIdle();
    await runtime.store.flush();

    // 新实例是冷缓存：同步读前先将会话库装载进内存（F1 起的固定姿势）。
    final FileTreeStore reader = FileTreeStore(TreePaths(paths.root));
    await reader.ensureMessagesLoaded('agt', sessionId);
    final List<CoreMessage> messages = reader.sessionMessages('agt', sessionId);
    expect(messages.first.role, 'user');
    expect(messages.first.content, '你好');
    expect(
      messages.where((CoreMessage m) => m.role == 'agent').single.content,
      contains('【占位回复】'),
    );
    expect(
      runtime.frames.any(
        (Map<String, dynamic> f) => f['type'] == 'session_created',
      ),
      isTrue,
    );
    final List<String> types = runtime.frames
        .map((Map<String, dynamic> f) => '${f['type']}')
        .toList();
    expect(
      types,
      containsAll(<String>[
        'msg_start',
        'msg_chunk',
        'msg_end',
        'agent_status',
      ]),
    );

    final Map<String, dynamic> second = (await runtime.sendMessage(
      agentId: 'agt',
      content: '再来',
      sessionId: sessionId,
    ))!;
    expect(second['session_created'], isFalse);
    expect(second['session_id'], sessionId);
    await runtime.waitIdle();
  });

  test('工作空间租约：先 local.lease.register，再让 local.* 带 local_lease_id', () async {
    final AgentRuntime runtime = AgentRuntime(
      paths: paths,
      engine: ScriptedAgent(chunkDelay: Duration.zero),
    );
    final List<Map<String, dynamic>> calls = <Map<String, dynamic>>[];
    AgentRuntime.stationClient =
        (
          String command,
          Map<String, dynamic> arguments,
          Map<String, dynamic> scope,
        ) async {
          calls.add(<String, dynamic>{
            'command': command,
            'arguments': arguments,
            'scope': scope,
          });
          if (command == 'local.lease.register') {
            return <String, dynamic>{
              'ok': true,
              'lease_id': arguments['local_lease_id'],
              'root': arguments['dir'],
            };
          }
          return <String, dynamic>{
            'content': 'hello',
            'total_lines': 1,
            'start_line': 1,
            'truncated': false,
          };
        };
    final WorkspaceIO? io = await runtime.workspaceIoFor(
      'agt',
      'session_default',
    );
    expect(io, isNotNull);
    final content = await io!.readFile('a.txt');
    expect(content.text, 'hello');
    expect(calls, hasLength(2));
    expect(calls.first['command'], 'local.lease.register');
    final Map<String, dynamic> registerArgs =
        calls.first['arguments'] as Map<String, dynamic>;
    expect('${registerArgs['dir']}', contains(temp.path));
    expect(calls.last['command'], 'local.file.read');
    final Map<String, dynamic> args =
        calls.last['arguments'] as Map<String, dynamic>;
    expect(args['local_lease_id'], registerArgs['local_lease_id']);
    expect(args.containsKey('root'), isFalse, reason: 'root 只在执行器那张租约表里');
    expect(args.containsKey('lease_id'), isFalse, reason: '核心租约簿记已撤');

    await io.deleteFile('b.txt');
    final WorkspaceFiles files = io as WorkspaceFiles;
    await files.writeBytes('c.bin', <int>[1, 2, 3]);
    await files.makeDirectory('d');
    final List<String> commands = calls
        .map((Map<String, dynamic> call) => '${call['command']}')
        .toList();
    expect(
      commands,
      containsAll(<String>[
        'local.file.delete',
        'local.file.writeBytes',
        'local.file.mkdir',
      ]),
    );
    expect(
      commands.where((String c) => c == 'local.lease.register').length,
      1,
      reason: '同一个根只登记一次',
    );
  });

  test('默认引擎是 LlmAgentEngine（生产路径）；未知 agent 返回 null（端点 404）', () async {
    final AgentRuntime runtime = AgentRuntime.forDataDir(paths.root);
    expect(runtime.conversation.engine, isA<LlmAgentEngine>());
    expect(await runtime.sendMessage(agentId: 'ghost', content: '你好'), isNull);
  });

  test('cancel：TOP 级联自身 + 成员；成员只停自己；空态仍回摘要', () async {
    final FileTreeStore store = FileTreeStore(TreePaths(paths.root));
    store.putAgent(
      CoreAgent(
        id: 'top',
        name: '指挥',
        createdAt: 2,
        updatedAt: 2,
        modelId: 'm1',
      ),
    );
    store.putAgent(
      CoreAgent(
        id: 'm1',
        name: '成员',
        createdAt: 3,
        updatedAt: 3,
        modelId: 'm1',
        teamId: 'top',
        parentAgentId: 'top',
        level: 1,
      ),
    );
    await store.flush();
    await store.close();
    final AgentRuntime runtime = AgentRuntime.forDataDir(paths.root);
    final Map<String, dynamic> top = runtime.cancel('top')!;
    expect(top['cascade'], isTrue);
    expect(top['cascade_ids'], <String>['top', 'm1']);
    expect(top['any_running'], isFalse);
    expect(top['idle'], containsAll(<String>['top', 'm1']));
    final Map<String, dynamic> member = runtime.cancel('m1')!;
    expect(member['cascade'], isFalse);
    expect(member['cascade_ids'], <String>['m1']);
    expect(runtime.cancel('ghost'), isNull);
  });

  // ── 热重启：转储 / 续跑（2026-11-21）──────────────────────────────

  test('热重启转储：快照带数据根与 agent 清单，且是纯 JSON', () async {
    final AgentRuntime runtime = AgentRuntime(paths: paths);
    final Map<String, dynamic> snapshot = runtime.suspendSnapshot();
    expect(snapshot['root'], paths.root);
    final Map<String, dynamic> conv =
        snapshot['conversation'] as Map<String, dynamic>;
    expect(conv['agent_ids'], contains('agt'));
    expect(conv['counts'], isA<Map<String, dynamic>>());
    // 跨进程边界必须能编码（对象引用 / 闭包会在这里直接失败）。
    expect(jsonEncode(snapshot), isNotEmpty);
    await runtime.close();
  });

  test('热重启续跑：上一世 inflight 按失败收尾（不重放半截轮次）', () async {
    const String sid = CoreSession.defaultSessionId;
    final FileTreeStore store = FileTreeStore(TreePaths(temp.path));
    store.ensureDefaultSession('agt');
    await store.flush();
    await store.close();
    final MessageInbox inbox = MessageInbox(
      path: paths.inboxFile('agt', sid),
    );
    await inbox.appendPending(<String, dynamic>{
      'message_id': 'msg_prev_running',
      'type': 'common_message',
      'subtype': 'task',
      'source': <String, dynamic>{
        'team_id': 'inner',
        'agent_id': 'user',
        'session_id': 'main',
      },
      'target': <String, dynamic>{'agent_id': 'agt', 'session_id': sid},
      'content': '上一世在跑',
    });
    await inbox.markInflight('msg_prev_running');

    final AgentRuntime runtime = AgentRuntime(paths: paths);
    final Map<String, dynamic> snapshot = runtime.suspendSnapshot();
    final dynamic report = await runtime.resumeSnapshot(snapshot);
    expect(report.interrupted, 1);
    final List<InboxEntry> entries = await inbox.readAll();
    expect(entries.single.status, InboxStatus.failed);
    await runtime.close();
  });

  // ── 会话自动命名（TITLE-AUTO T1）──────────────────────────────────

  test('首条用户消息触发规则命名：标题清洗落盘，来源 auto', () async {
    final AgentRuntime runtime = AgentRuntime(
      paths: paths,
      engine: ScriptedAgent(chunkDelay: Duration.zero),
    );
    final Map<String, dynamic>? sent = await runtime.sendMessage(
      agentId: 'agt',
      content: '帮我看看登录页白屏怎么修？',
      sessionId: CoreSession.defaultSessionId,
    );
    expect(sent?['success'], isTrue);
    await runtime.waitIdle();
    await _waitFor(
      () =>
          runtime.store
              .session('agt', CoreSession.defaultSessionId)
              ?.titleSource ==
          CoreSession.titleSourceAuto,
    );
    final CoreSession session =
        runtime.store.session('agt', CoreSession.defaultSessionId)!;
    expect(session.title, '看看登录页白屏怎么修');
    expect(session.titleSource, CoreSession.titleSourceAuto);
    await runtime.close();
  });

  test('手动改名的标题不会被自动命名覆盖（来源 manual 优先）', () async {
    final AgentRuntime runtime = AgentRuntime(
      paths: paths,
      engine: ScriptedAgent(chunkDelay: Duration.zero),
    );
    runtime.store.ensureDefaultSession('agt');
    runtime.store.renameSession(
      'agt',
      CoreSession.defaultSessionId,
      '我的标题',
    );
    final Map<String, dynamic>? sent = await runtime.sendMessage(
      agentId: 'agt',
      content: '帮我看看登录页白屏怎么修',
      sessionId: CoreSession.defaultSessionId,
    );
    expect(sent?['success'], isTrue);
    await runtime.waitIdle();
    final CoreSession session =
        runtime.store.session('agt', CoreSession.defaultSessionId)!;
    expect(session.title, '我的标题');
    expect(session.titleSource, CoreSession.titleSourceManual);
    await runtime.close();
  });
}

/// 自动命名是 fire-and-forget，等它落地（最多 3 秒）。
Future<void> _waitFor(bool Function() predicate) async {
  final DateTime deadline = DateTime.now().add(const Duration(seconds: 3));
  while (!predicate()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('自动命名未在 3 秒内完成');
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}
