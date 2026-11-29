import 'package:flutter_test/flutter_test.dart';
import 'package:tree_ui_feishu/io/config_store.dart';
import 'package:tree_ui_feishu/io/core_api.dart';
import 'package:tree_ui_feishu/io/sidecar_client.dart';
import 'package:tree_ui_feishu/remote/chat_bindings.dart';
import 'package:tree_ui_feishu/remote/cards.dart';
import 'package:tree_ui_feishu/remote/commands.dart';
import 'package:tree_ui_feishu/remote/ports.dart';
import 'package:tree_ui_feishu/remote/remote_service.dart';

import 'dart:io';

class _FakeSender implements FeishuSender {
  final List<(String chatId, String text)> sent = <(String, String)>[];
  final List<(String chatId, String text)> editable = <(String, String)>[];
  final Map<String, String> updates = <String, String>{};
  final List<(String chatId, Map<String, dynamic> card)> cards =
      <(String, Map<String, dynamic>)>[];
  final Map<String, Map<String, dynamic>> cardUpdates =
      <String, Map<String, dynamic>>{};
  bool failUpdates = false;
  int _seq = 0;

  /// 最近一次 `sendEditable` 返回的消息 id（测试要按它断言卡片更新）。
  String lastEditableId = '';

  @override
  Future<String> sendText(String chatId, String text) async {
    sent.add((chatId, text));
    return 'm${++_seq}';
  }

  @override
  Future<String> sendEditable(String chatId, String text) async {
    editable.add((chatId, text));
    lastEditableId = 'm${++_seq}';
    return lastEditableId;
  }

  @override
  Future<void> updateText(String messageId, String text) async {
    if (failUpdates) {
      throw StateError('This message is NOT a card. (code=230001)');
    }
    updates[messageId] = text;
  }

  @override
  Future<String> sendCard(String chatId, Map<String, dynamic> card) async {
    cards.add((chatId, card));
    return 'card${++_seq}';
  }

  @override
  Future<void> updateCard(
    String messageId,
    Map<String, dynamic> card,
  ) async {
    cardUpdates[messageId] = card;
  }
}

class _FakeGateway implements AgentGateway {
  final List<(String agentId, String content, String sessionId)> sent =
      <(String, String, String)>[];
  final List<(String questionId, List<String> answers)> answers =
      <(String, List<String>)>[];
  String sessionToReturn = 'sess-1';

  /// 会话列表（默认 15 个，用于验证「默认 10 个 + 加载更早」）。
  List<AgentSessionSummary> sessionList = <AgentSessionSummary>[
    for (int i = 0; i < 15; i++)
      AgentSessionSummary(
        id: 'sess-$i',
        title: '会话 $i',
        updatedAt: 1795000000000 - i * 60000,
        messageCount: 1,
      ),
  ];

  List<String> createdTitles = <String>[];

  @override
  Future<List<AgentSummary>> agents() async => const <AgentSummary>[
    AgentSummary(id: 'a1', name: '一号', modelId: 'm', hasSsh: false),
    AgentSummary(id: 'a2', name: '二号', modelId: 'm', hasSsh: false),
  ];

  @override
  Future<List<AgentSessionSummary>> sessions(String agentId) async =>
      sessionList;

  @override
  Future<String> createSession(String agentId, {String title = ''}) async {
    createdTitles.add(title);
    return sessionToReturn;
  }

  @override
  Future<String> sendMessage(
    String agentId,
    String content, {
    String sessionId = '',
  }) async {
    sent.add((agentId, content, sessionId));
    return sessionToReturn;
  }

  @override
  Future<void> cancel(String agentId, String sessionId) async {}

  @override
  Future<void> answerQuestion(String questionId, List<String> answers) async {
    this.answers.add((questionId, answers));
  }
}

SidecarMessage _msg(String text, {String chat = 'c1', String type = 'p2p', bool mentioned = false}) =>
    SidecarMessage(
      chatId: chat,
      chatType: type,
      messageId: 'x',
      text: text,
      openId: 'u1',
      mentioned: mentioned,
      createAt: 0,
    );

void main() {
  late Directory dir;
  late ChatBindingStore bindings;
  late FeishuConfig config;
  late _FakeSender sender;
  late _FakeGateway gateway;
  late RemoteService remote;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('feishu_remote_test');
    bindings = ChatBindingStore(dir);
    config = FeishuConfig(agentId: 'a1');
    sender = _FakeSender();
    gateway = _FakeGateway();
    remote = RemoteService(
      sender: sender,
      gateway: gateway,
      bindings: bindings,
      configOf: () => config,
      onBindingsChanged: () {},
    );
  });

  tearDown(() {
    remote.dispose();
    dir.deleteSync(recursive: true);
  });

  group('parseCommand', () {
    test('普通文本不是命令', () {
      expect(parseCommand('你好'), isNull);
    });
    test('命令与参数', () {
      final FeishuCommand? command = parseCommand(' /new 新会话 ');
      expect(command?.name, 'new');
      expect(command?.args, '新会话');
    });
    test('群聊 @ 后缀被去掉', () {
      expect(parseCommand('/help@tree_bot')?.name, 'help');
    });
  });

  group('splitForFeishu', () {
    test('不超限原样返回', () {
      expect(splitForFeishu('abc', 10), <String>['abc']);
    });
    test('按 rune 切且不切坏 emoji', () {
      final List<String> chunks = splitForFeishu('😀😀😀😀', 2);
      expect(chunks, <String>['😀😀', '😀😀']);
    });
  });

  group('RemoteService 绑定', () {
    test('未绑定且不是 /bind 时拒绝', () async {
      await remote.onMessage(_msg('你好'));
      expect(sender.sent.single.$2, contains('还没有绑定'));
      expect(gateway.sent, isEmpty);
    });

    test('绑定码正确后建立绑定', () async {
      final String code = remote.generateBindCode();
      await remote.onMessage(_msg('/bind $code'));
      expect(bindings.get('c1')?.isBound, isTrue);
      expect(sender.sent.single.$2, contains('绑定成功'));
      expect(remote.hasBindCode, isFalse);
    });

    test('错误绑定码被拒绝', () async {
      remote.generateBindCode();
      await remote.onMessage(_msg('/bind 000000'));
      expect(bindings.get('c1'), isNull);
      expect(sender.sent.single.$2, contains('不正确'));
    });

    test('群聊默认拒绝', () async {
      final String code = remote.generateBindCode();
      await remote.onMessage(_msg('/bind $code', type: 'group', mentioned: true));
      expect(sender.sent.last.$2, contains('群聊远程控制未开启'));
    });
  });

  group('RemoteService 转发与回复', () {
    setUp(() async {
      final String code = remote.generateBindCode();
      await remote.onMessage(_msg('/bind $code'));
      sender.sent.clear();
      sender.editable.clear();
      sender.updates.clear();
      sender.failUpdates = false;
      gateway.sent.clear();
    });

    test('转发后按 msg 帧原地更新最终答复', () async {
      await remote.onMessage(_msg('帮我读一下 README'));
      expect(gateway.sent.single.$1, 'a1');
      expect(gateway.sent.single.$2, '帮我读一下 README');
      expect(remote.activeCount, 1);
      const String session = 'sess-1';
      remote.handleFrame(<String, dynamic>{
        'type': 'station_delivery',
        'payload': <String, dynamic>{
          'type': 'msg_start',
          'id': 's1',
          'kind': 'text',
          'agent_id': 'a1',
          'session_id': session,
        },
      });
      remote.handleFrame(<String, dynamic>{
        'type': 'station_delivery',
        'payload': <String, dynamic>{
          'type': 'msg_chunk',
          'id': 's1',
          'chunk': '最终',
          'agent_id': 'a1',
          'session_id': session,
        },
      });
      remote.handleFrame(<String, dynamic>{
        'type': 'station_delivery',
        'payload': <String, dynamic>{
          'type': 'msg_chunk',
          'id': 's1',
          'chunk': '答复',
          'agent_id': 'a1',
          'session_id': session,
        },
      });
      remote.handleFrame(<String, dynamic>{
        'type': 'station_delivery',
        'payload': <String, dynamic>{
          'type': 'msg_end',
          'id': 's1',
          'agent_id': 'a1',
          'session_id': session,
        },
      });
      remote.handleFrame(<String, dynamic>{
        'type': 'station_delivery',
        'payload': <String, dynamic>{
          'type': 'agent_status',
          'data': <String, dynamic>{'agent_id': 'a1', 'status': 'idle'},
        },
      });
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(remote.activeCount, 0);
      // 收尾卡：正文 + 状态行（用户 2026-11-25：「最后一个卡片是『工作结束，
      // 共 xxx min，本会话现在 idle』」）。
      expect(
        sender.updates.values.any((String t) => t.startsWith('最终答复')),
        isTrue,
      );
      expect(sender.updates.values.last, contains('工作结束'));
      expect(sender.updates.values.last, contains('本会话现在 idle'));
      expect(bindings.get('c1')?.hasActive, isFalse);
    });

    test('中途消息之后另起一张进度卡，后续与收尾都写最新那张', () async {
      // 现场（用户 2026-11-25）：「出现了一条 agent 中途消息后，后续消息就不再推送了」。
      // 口径：中途消息（思考/工具）照发，但**换一张新的进度卡**继续承载状态与最终答复。
      config = config.copyWith(pushThinking: true, pushToolCalls: true);
      await remote.onMessage(_msg('跑一下'));
      expect(sender.editable, hasLength(1), reason: '先是占位卡');
      const String session = 'sess-1';

      void frame(Map<String, dynamic> payload) =>
          remote.handleFrame(<String, dynamic>{
            'type': 'station_delivery',
            'payload': <String, dynamic>{
              'agent_id': 'a1',
              'session_id': session,
              ...payload,
            },
          });

      frame(<String, dynamic>{'type': 'msg_start', 'id': 't1', 'kind': 'thinking'});
      frame(<String, dynamic>{'type': 'msg_chunk', 'id': 't1', 'chunk': '先想一想'});
      frame(<String, dynamic>{'type': 'msg_end', 'id': 't1'});
      await Future<void>.delayed(const Duration(milliseconds: 20));

      expect(
        sender.sent.map(((String, String) item) => item.$2),
        contains('💭 先想一想'),
        reason: '中途消息要单独发出去',
      );
      expect(
        sender.editable.length,
        2,
        reason: '中途消息之后必须换一张新进度卡（否则后续状态无处可写）',
      );

      frame(<String, dynamic>{'type': 'tool_start', 'name': 'terminal'});
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(
        sender.sent.map(((String, String) item) => item.$2),
        contains('🔧 调用工具：terminal'),
        reason: '换卡之后仍要继续推送',
      );

      // 收尾：只认**这一轮所在会话**的 idle（agent 里别的会话还在跑也不影响）。
      frame(<String, dynamic>{
        'type': 'agent_status',
        'status': 'idle',
        'own_running': true,
        'session_running': false,
      });
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(remote.activeCount, 0);
      final String last = sender.updates.values.last;
      expect(last, contains('工作结束'));
      expect(last, contains('本会话现在 idle'));
    });

    test('别的会话的 idle 不终结本轮（多会话并行）', () async {
      await remote.onMessage(_msg('跑一下'));
      expect(remote.activeCount, 1);
      remote.handleFrame(<String, dynamic>{
        'type': 'station_delivery',
        'payload': <String, dynamic>{
          'type': 'agent.state',
          'data': <String, dynamic>{
            'agent_id': 'a1',
            'session_id': 'sess-other',
            'state': 'idle',
            'status': 'idle',
            'session_running': false,
          },
        },
      });
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(remote.activeCount, 1, reason: '别的会话收尾，不能把这一轮也结束掉');
    });

    test('占位消息走卡片形态（飞书只允许 PATCH 卡片）', () async {
      await remote.onMessage(_msg('你好'));
      expect(sender.editable.single.$2, contains('已收到'));
      expect(sender.sent, isEmpty, reason: '占位不该再发纯文本');
    });

    test('原地更新失败时改发新消息（不丢答复）', () async {
      sender.failUpdates = true;
      await remote.onMessage(_msg('你好'));
      remote.handleFrame(<String, dynamic>{
        'type': 'station_delivery',
        'payload': <String, dynamic>{
          'type': 'agent_status',
          'data': <String, dynamic>{'agent_id': 'a1', 'status': 'idle'},
        },
      });
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(remote.activeCount, 0);
      // 没有正文时也必须有收尾状态行（旧文案「本轮没有文本输出」已被状态行取代）。
      expect(sender.sent.single.$2, contains('工作结束'));
      expect(sender.sent.single.$2, contains('本会话现在 idle'));
    });

    test('/new 新建会话并写回绑定', () async {
      gateway.sessionToReturn = 'sess-new';
      await remote.onMessage(_msg('/new 测试会话'));
      expect(bindings.get('c1')?.sessionId, 'sess-new');
      expect(sender.sent.single.$2, contains('已新建会话'));
    });

    test('/agent 切换后清空旧会话', () async {
      await remote.onMessage(_msg('/agent 二号'));
      expect(bindings.get('c1')?.agentId, 'a2');
      expect(bindings.get('c1')?.sessionId, isEmpty);
    });

    test('提问帧会推送选项并接受序号作答', () async {
      await remote.onMessage(_msg('继续'));
      remote.handleFrame(<String, dynamic>{
        'type': 'station_delivery',
        'payload': <String, dynamic>{
          'type': 'ask_user_question',
          'id': 'q1',
          'questions': <Object?>[
            <String, dynamic>{
              'question': '选哪个？',
              'options': <String>['甲', '乙'],
            },
          ],
          'agent_id': 'a1',
          'session_id': 'sess-1',
        },
      });
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(sender.sent.last.$2, contains('选哪个'));
      await remote.onMessage(_msg('2'));
      expect(gateway.answers.single.$1, 'q1');
      expect(gateway.answers.single.$2, <String>['乙']);
    });

    test('/unbind 解除绑定', () async {
      await remote.onMessage(_msg('/unbind'));
      expect(bindings.get('c1'), isNull);
      expect(sender.sent.single.$2, contains('已解除绑定'));
    });
  });

  group('会话级自动推送', () {
    setUp(() async {
      final String code = remote.generateBindCode();
      await remote.onMessage(_msg('/bind $code'));
      sender.sent.clear();
      sender.editable.clear();
      sender.updates.clear();
      gateway.sent.clear();
    });

    Future<void> bindSession(String sessionId) async {
      final ChatBinding binding = bindings.get('c1')!;
      binding.sessionId = sessionId;
      await bindings.put(binding);
    }

    void frame(String session, Map<String, dynamic> payload) {
      remote.handleFrame(<String, dynamic>{
        'type': 'station_delivery',
        'payload': <String, dynamic>{
          'agent_id': 'a1',
          'session_id': session,
          ...payload,
        },
      });
    }

    test('桌面端发起（无飞书消息）也自动推送中途正文与收尾', () async {
      config = config.copyWith(pushToolCalls: true);
      await bindSession('sess-1');

      frame('sess-1', <String, dynamic>{'type': 'agent_status', 'status': 'working'});
      frame('sess-1', <String, dynamic>{'type': 'msg_start', 'id': 's1', 'kind': 'text'});
      frame('sess-1', <String, dynamic>{'type': 'msg_chunk', 'id': 's1', 'chunk': '先看一下'});
      frame('sess-1', <String, dynamic>{'type': 'msg_end', 'id': 's1'});
      frame('sess-1', <String, dynamic>{'type': 'tool_start', 'name': 'terminal'});
      frame('sess-1', <String, dynamic>{'type': 'msg_start', 'id': 's2', 'kind': 'text'});
      frame('sess-1', <String, dynamic>{'type': 'msg_chunk', 'id': 's2', 'chunk': '最终结果'});
      frame('sess-1', <String, dynamic>{'type': 'msg_end', 'id': 's2'});
      frame('sess-1', <String, dynamic>{
        'type': 'agent_status',
        'status': 'idle',
        'session_running': false,
      });
      await Future<void>.delayed(const Duration(milliseconds: 50));

      expect(
        sender.sent.map(((String, String) item) => item.$2),
        contains('先看一下'),
        reason: '中途正文要推送（旧实现只推最后回复）',
      );
      expect(
        sender.sent.map(((String, String) item) => item.$2),
        contains('🔧 调用工具：terminal'),
      );
      expect(
        sender.updates.values.last,
        contains('最终结果'),
        reason: '最后一张卡承载最终答复',
      );
      expect(sender.updates.values.last, contains('工作结束'));
      expect(remote.activeCount, 0);
    });

    test('收尾后唤醒继续工作会重新开一轮推送', () async {
      await bindSession('sess-1');
      frame('sess-1', <String, dynamic>{'type': 'agent_status', 'status': 'working'});
      frame('sess-1', <String, dynamic>{'type': 'msg_start', 'id': 's1', 'kind': 'text'});
      frame('sess-1', <String, dynamic>{'type': 'msg_chunk', 'id': 's1', 'chunk': '第一次'});
      frame('sess-1', <String, dynamic>{'type': 'msg_end', 'id': 's1'});
      frame('sess-1', <String, dynamic>{
        'type': 'agent_status',
        'status': 'idle',
        'session_running': false,
      });
      await Future<void>.delayed(const Duration(milliseconds: 40));
      expect(sender.updates.values.last, contains('第一次'));
      sender.sent.clear();
      sender.editable.clear();
      sender.updates.clear();

      // 唤醒后同一会话继续跑。
      frame('sess-1', <String, dynamic>{'type': 'agent.state', 'state': 'working'});
      frame('sess-1', <String, dynamic>{'type': 'msg_start', 'id': 's2', 'kind': 'text'});
      frame('sess-1', <String, dynamic>{'type': 'msg_chunk', 'id': 's2', 'chunk': '续跑结果'});
      frame('sess-1', <String, dynamic>{'type': 'msg_end', 'id': 's2'});
      frame('sess-1', <String, dynamic>{
        'type': 'agent.state',
        'state': 'idle',
        'session_running': false,
      });
      await Future<void>.delayed(const Duration(milliseconds: 50));

      expect(
        sender.editable.any(
          ((String, String) item) => item.$2.contains('会话开始执行'),
        ),
        isTrue,
        reason: '唤醒续跑也要让飞书侧看到开始',
      );
      expect(sender.updates.values.last, contains('续跑结果'));
    });
  });

  group('取消会话锁（2026-11-29 口径）', () {
    setUp(() async {
      final String code = remote.generateBindCode();
      await remote.onMessage(_msg('/bind $code'));
      sender.sent.clear();
      sender.editable.clear();
      sender.updates.clear();
      sender.cards.clear();
      sender.cardUpdates.clear();
      gateway.sent.clear();
    });

    test('飞书触发的一轮未结束时也能 /new，旧卡收口、绑定换到新会话', () async {
      await remote.onMessage(_msg('跑一下'));
      expect(remote.activeCount, 1);
      final String oldCard = sender.lastEditableId;
      gateway.sessionToReturn = 'sess-new';
      await remote.onMessage(_msg('/new 新会话'));
      expect(bindings.get('c1')?.sessionId, 'sess-new');
      expect(bindings.get('c1')?.title, '新会话');
      expect(remote.activeCount, 0, reason: '旧轮次从推送表里摘掉');
      expect(
        sender.updates[oldCard],
        contains('已新建会话'),
        reason: '旧进度卡要说明后续不再更新',
      );
      expect(sender.sent.last.$2, contains('已新建会话'));
    });

    test('运行中也能继续发消息（不拒绝），新一轮接管推送', () async {
      await remote.onMessage(_msg('跑一下'));
      expect(remote.activeCount, 1);
      final String oldCard = sender.lastEditableId;
      await remote.onMessage(_msg('再补一句'));
      expect(
        gateway.sent.length,
        2,
        reason: '第二条消息必须照常发给 agent（核心按入队处理）',
      );
      expect(remote.activeCount, 1, reason: '同一会话只有一张当前进度卡');
      expect(sender.updates[oldCard], contains('新消息'));
      expect(
        sender.sent.any((item) => item.$2.contains('上一轮还在执行')),
        isFalse,
        reason: '旧的「上一轮还在执行」拒绝必须消失',
      );
    });

    test('桌面端发起的执行未结束时也允许 /new', () async {
      final ChatBinding binding = bindings.get('c1')!;
      binding.sessionId = 'sess-1';
      await bindings.put(binding);
      remote.handleFrame(<String, dynamic>{
        'type': 'station_delivery',
        'payload': <String, dynamic>{
          'type': 'agent_status',
          'agent_id': 'a1',
          'session_id': 'sess-1',
          'status': 'working',
        },
      });
      await Future<void>.delayed(const Duration(milliseconds: 20));
      gateway.sessionToReturn = 'sess-new';
      await remote.onMessage(_msg('/new 新会话'));
      expect(bindings.get('c1')?.sessionId, 'sess-new');
    });
  });

  group('卡片交互', () {
    setUp(() async {
      final String code = remote.generateBindCode();
      await remote.onMessage(_msg('/bind $code'));
      sender.sent.clear();
      sender.editable.clear();
      sender.updates.clear();
      sender.cards.clear();
      sender.cardUpdates.clear();
      gateway.sent.clear();
      gateway.createdTitles.clear();
    });

    SidecarCardAction card(
      String action, {
      Map<String, String> form = const <String, String>{},
      Map<String, dynamic> extra = const <String, dynamic>{},
      String messageId = 'om_card',
      String chat = 'c1',
      String openId = 'u1',
    }) => SidecarCardAction(
      chatId: chat,
      messageId: messageId,
      openId: openId,
      value: <String, dynamic>{'action': action, ...extra},
      formValue: form,
      name: 'btn',
    );

    test('/agents 发卡片，且选项文本里不出现 agent id', () async {
      await remote.onMessage(_msg('/agents'));
      expect(sender.cards, hasLength(1));
      final Map<String, dynamic> built = sender.cards.single.$2;
      final List<Map<String, dynamic>> options = _optionsOf(built);
      expect(options.map((o) => o['text']['content']), <String>['一号', '二号']);
      expect(
        options.map((o) => o['value']),
        <String>['a1', 'a2'],
        reason: 'id 只放在回传 value 里，用户在下拉里只看到名字',
      );
      expect(built['schema'], '2.0');
    });

    test('/sessions 默认只列最近 10 个会话', () async {
      await remote.onMessage(_msg('/sessions'));
      expect(sender.cards, hasLength(1));
      final Map<String, dynamic> built = sender.cards.single.$2;
      final List<Map<String, dynamic>> options = _optionsOf(built);
      expect(options, hasLength(10));
      expect(options.first['value'], 'sess-0');
      expect(options.first['text']['content'], contains('会话 0'));
      expect(built.toString(), contains('加载更早会话'));
      expect(built.toString(), contains('新建会话'));
    });

    test('加载更早会话把 limit 带上去，卡片列 15 个', () async {
      await remote.onCardAction(
        card(CardAction.sessionMore, extra: <String, dynamic>{'limit': 20}),
      );
      final Map<String, dynamic>? updated = sender.cardUpdates['om_card'];
      expect(updated, isNotNull);
      expect(_optionsOf(updated!), hasLength(15));
      expect(updated.toString(), contains('已经到底了'));
    });

    test('选择会话后绑定切换，并可继续抓取推送', () async {
      final ChatBinding binding = bindings.get('c1')!;
      binding.sessionId = 'sess-0';
      await bindings.put(binding);
      await remote.onCardAction(
        card(
          CardAction.sessionPick,
          form: <String, String>{'session_pick': 'sess-3'},
        ),
      );
      expect(bindings.get('c1')?.sessionId, 'sess-3');
      expect(bindings.get('c1')?.title, '会话 3');
      expect(sender.cardUpdates['om_card']?['header']?['title']?['content'], contains('已切换会话'));

      // 切换后只盯新会话：新会话的帧会开一轮推送。
      remote.handleFrame(<String, dynamic>{
        'type': 'station_delivery',
        'payload': <String, dynamic>{
          'type': 'agent_status',
          'agent_id': 'a1',
          'session_id': 'sess-3',
          'status': 'working',
        },
      });
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(remote.activeCount, 1);
    });

    test('切换 agent 后清空会话', () async {
      final ChatBinding binding = bindings.get('c1')!;
      binding.sessionId = 'sess-0';
      await bindings.put(binding);
      await remote.onCardAction(
        card(CardAction.agentPick, form: <String, String>{'agent_pick': 'a2'}),
      );
      expect(bindings.get('c1')?.agentId, 'a2');
      expect(bindings.get('c1')?.sessionId, isEmpty);
      expect(
        sender.cardUpdates['om_card']?['header']?['title']?['content'],
        contains('已切换 Agent'),
      );
    });

    test('新建会话表单 → 提交创建并切换', () async {
      await remote.onCardAction(card(CardAction.sessionNew));
      expect(
        sender.cardUpdates['om_card']?.toString(),
        contains('session_title'),
      );
      gateway.sessionToReturn = 'sess-created';
      await remote.onCardAction(
        card(
          CardAction.sessionCreate,
          form: <String, String>{'session_title': '飞书里新建的'},
        ),
      );
      expect(gateway.createdTitles, contains('飞书里新建的'));
      expect(bindings.get('c1')?.sessionId, 'sess-created');
      expect(bindings.get('c1')?.title, '飞书里新建的');
    });

    test('未绑定 / 他人 / 群聊未开启都拒绝', () async {
      await remote.onCardAction(
        card(CardAction.sessionPick, chat: 'c2'),
      );
      expect(
        sender.cardUpdates['om_card']?['header']?['title']?['content'],
        contains('还没有绑定'),
      );

      await remote.onCardAction(
        card(
          CardAction.sessionPick,
          openId: 'someone-else',
          form: <String, String>{'session_pick': 'sess-1'},
        ),
      );
      expect(
        sender.cardUpdates['om_card']?['header']?['title']?['content'],
        contains('已拒绝'),
      );
      expect(bindings.get('c1')?.sessionId, isEmpty);
    });
  });
}

/// 从卡片里取出所有 select_static 的选项（测试用）。
List<Map<String, dynamic>> _optionsOf(Map<String, dynamic> card) {
  final List<Map<String, dynamic>> out = <Map<String, dynamic>>[];
  void walk(Object? node) {
    if (node is List) {
      for (final Object? item in node) {
        walk(item);
      }
      return;
    }
    if (node is! Map) return;
    if ('${node['tag'] ?? ''}' == 'select_static') {
      final Object? options = node['options'];
      if (options is List) {
        for (final Object? option in options) {
          if (option is Map) {
            out.add(
              option.map((Object? k, Object? v) => MapEntry(k.toString(), v)),
            );
          }
        }
      }
    }
    for (final Object? value in node.values) {
      walk(value);
    }
  }

  walk(card);
  return out;
}
