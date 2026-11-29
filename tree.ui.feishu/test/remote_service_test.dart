import 'package:flutter_test/flutter_test.dart';
import 'package:tree_ui_feishu/io/config_store.dart';
import 'package:tree_ui_feishu/io/core_api.dart';
import 'package:tree_ui_feishu/io/sidecar_client.dart';
import 'package:tree_ui_feishu/remote/cards.dart';
import 'package:tree_ui_feishu/remote/chat_bindings.dart';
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

  /// 最近一次 `sendEditable` / `sendCard` 返回的消息 id（测试断言卡片更新用）。
  String lastEditableId = '';
  String lastCardId = '';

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
    lastCardId = 'card${++_seq}';
    return lastCardId;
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

  /// 会话卡片的打底历史（默认空：多数用例只想看本轮消息）。
  List<SessionHistoryEntry> historyList = <SessionHistoryEntry>[];

  final List<(String agentId, String sessionId)> historyCalls =
      <(String, String)>[];

  @override
  Future<List<AgentSummary>> agents() async => const <AgentSummary>[
    AgentSummary(id: 'a1', name: '一号', modelId: 'm', hasSsh: false),
    AgentSummary(id: 'a2', name: '二号', modelId: 'm', hasSsh: false),
  ];

  @override
  Future<List<SessionHistoryEntry>> recentHistory(
    String agentId,
    String sessionId, {
    int limit = 20,
  }) async {
    historyCalls.add((agentId, sessionId));
    return historyList;
  }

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

SidecarMessage _msg(
  String text, {
  String chat = 'c1',
  String type = 'p2p',
  bool mentioned = false,
}) => SidecarMessage(
  chatId: chat,
  chatType: type,
  messageId: 'x',
  text: text,
  openId: 'u1',
  mentioned: mentioned,
  createAt: 0,
);

/// 把卡片里的文案（markdown / plain_text）摊平成一段文本，便于断言。
String cardText(Map<String, dynamic> card) {
  final List<String> out = <String>[];
  void walk(Object? node) {
    if (node is List) {
      for (final Object? item in node) {
        walk(item);
      }
      return;
    }
    if (node is! Map) return;
    final String tag = '${node['tag'] ?? ''}';
    if (tag == 'markdown' || tag == 'plain_text') {
      final Object? content = node['content'];
      if (content != null) out.add('$content');
    }
    for (final Object? value in node.values) {
      walk(value);
    }
  }

  walk(card);
  return out.join('\n');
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
      await remote.onMessage(
        _msg('/bind $code', type: 'group', mentioned: true),
      );
      expect(sender.sent.last.$2, contains('群聊远程控制未开启'));
    });
  });

  /// 一轮执行的帧序列小工具。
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

  group('会话卡片（唯一推送载体）', () {
    setUp(() async {
      final String code = remote.generateBindCode();
      await remote.onMessage(_msg('/bind $code'));
      sender.sent.clear();
      sender.editable.clear();
      sender.updates.clear();
      sender.cards.clear();
      sender.cardUpdates.clear();
      gateway.sent.clear();
      gateway.historyCalls.clear();
      gateway.historyList = <SessionHistoryEntry>[];
    });

    test('一条用户消息只发一张卡，本轮所有帧都更新这一张', () async {
      await remote.onMessage(_msg('帮我看下构建'));
      expect(gateway.sent.single.$2, '帮我看下构建');
      expect(sender.cards, hasLength(1), reason: '不再发占位卡 + 中途消息');
      final String cardId = sender.lastCardId;
      expect(cardText(sender.cards.single.$2), contains('帮我看下构建'));

      const String session = 'sess-1';
      frame(session, <String, dynamic>{'type': 'msg_start', 'id': 's1', 'kind': 'text'});
      frame(session, <String, dynamic>{'type': 'msg_chunk', 'id': 's1', 'chunk': '先看构建脚本'});
      frame(session, <String, dynamic>{'type': 'msg_end', 'id': 's1'});
      frame(session, <String, dynamic>{
        'type': 'agent_status',
        'status': 'idle',
        'session_running': false,
      });
      await Future<void>.delayed(const Duration(milliseconds: 30));

      expect(sender.cards, hasLength(1), reason: '全程只有一张卡');
      expect(
        sender.sent,
        isEmpty,
        reason: '不再发零散文本消息（命令回复除外）',
      );
      final String text = cardText(sender.cardUpdates[cardId]!);
      expect(text, contains('先看构建脚本'));
      expect(text, contains('工作结束'));
      expect(text, contains('本会话现在 idle'));
      expect(remote.activeCount, 0);
    });

    test('最近一条 agent 回复之后的工具调用次数会显示出来', () async {
      await remote.onMessage(_msg('跑一下'));
      final String cardId = sender.lastCardId;
      const String session = 'sess-1';
      // 新一轮：本地配置默认不推工具行，但计数照算。
      frame(session, <String, dynamic>{'type': 'msg_start', 'id': 's1', 'kind': 'text'});
      frame(session, <String, dynamic>{'type': 'msg_chunk', 'id': 's1', 'chunk': '我先跑一下测试'});
      frame(session, <String, dynamic>{'type': 'msg_end', 'id': 's1'});
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(
        cardText(sender.cardUpdates[cardId]!),
        contains('最近一条回复后还没有工具调用'),
        reason: '刚回复完，还没调工具',
      );

      for (int i = 0; i < 3; i++) {
        frame(session, <String, dynamic>{'type': 'tool_start', 'name': 'terminal'});
      }
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(
        cardText(sender.cardUpdates[cardId]!),
        contains('已调用工具 3 次'),
        reason: '用户要的进度读数：最近一条回复后调了几次工具',
      );
      // 再回一条 ⇒ 计数归零。
      frame(session, <String, dynamic>{'type': 'msg_start', 'id': 's2', 'kind': 'text'});
      frame(session, <String, dynamic>{'type': 'msg_chunk', 'id': 's2', 'chunk': '测试通过'});
      frame(session, <String, dynamic>{'type': 'msg_end', 'id': 's2'});
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(
        cardText(sender.cardUpdates[cardId]!),
        contains('最近一条回复后还没有工具调用'),
      );
    });

    test('工具行展示开关打开时，工具调用进卡片列表', () async {
      config = config.copyWith(pushToolCalls: true);
      await remote.onMessage(_msg('跑一下'));
      final String cardId = sender.lastCardId;
      frame('sess-1', <String, dynamic>{'type': 'tool_start', 'name': 'terminal'});
      await Future<void>.delayed(const Duration(milliseconds: 20));
      final String text = cardText(sender.cardUpdates[cardId]!);
      expect(text, contains('工具'));
      expect(text, contains('terminal'));
      expect(text, contains('已调用工具 1 次'));
    });

    test('提问进卡片，用户回序号即作答', () async {
      await remote.onMessage(_msg('继续'));
      final String cardId = sender.lastCardId;
      frame('sess-1', <String, dynamic>{
        'type': 'ask_user_question',
        'id': 'q1',
        'questions': <Object?>[
          <String, dynamic>{
            'question': '选哪个？',
            'options': <String>['甲', '乙'],
          },
        ],
      });
      await Future<void>.delayed(const Duration(milliseconds: 30));
      final String text = cardText(sender.cardUpdates[cardId]!);
      expect(text, contains('选哪个？'));
      expect(text, contains('等待你的确认'));
      expect(sender.sent, isEmpty, reason: '提问也不再额外发消息');

      await remote.onMessage(_msg('2'));
      expect(gateway.answers.single.$1, 'q1');
      expect(gateway.answers.single.$2, <String>['乙']);
    });

    test('最终答复超长时按消息分片补发全文，卡片只放摘要', () async {
      await remote.onMessage(_msg('写一篇长报告'));
      final String cardId = sender.lastCardId;
      final String long = '要点' * 2000; // 4000 字 > kCardMessageLimitLong
      frame('sess-1', <String, dynamic>{'type': 'msg_start', 'id': 's1', 'kind': 'text'});
      frame('sess-1', <String, dynamic>{'type': 'msg_chunk', 'id': 's1', 'chunk': long});
      frame('sess-1', <String, dynamic>{'type': 'msg_end', 'id': 's1'});
      frame('sess-1', <String, dynamic>{
        'type': 'agent_status',
        'status': 'idle',
        'session_running': false,
      });
      await Future<void>.delayed(const Duration(milliseconds: 60));

      final List<String> texts = sender.sent.map((item) => item.$2).toList();
      expect(texts, isNotEmpty, reason: '超长最终答复必须补发全文');
      expect(
        texts.join().contains(long),
        isTrue,
        reason: '补发的是完整内容，不是再截断一次',
      );
      final String card = cardText(sender.cardUpdates[cardId]!);
      expect(card, contains('省略'), reason: '卡片里只放阶梯额度内的摘要');
      expect(card, contains('完整回复见上方'));
    });

    test('不超过卡片额度的最终答复不额外补发', () async {
      await remote.onMessage(_msg('简短问题'));
      frame('sess-1', <String, dynamic>{'type': 'msg_start', 'id': 's1', 'kind': 'text'});
      frame('sess-1', <String, dynamic>{'type': 'msg_chunk', 'id': 's1', 'chunk': '简短答案'});
      frame('sess-1', <String, dynamic>{'type': 'msg_end', 'id': 's1'});
      frame('sess-1', <String, dynamic>{
        'type': 'agent_status',
        'status': 'idle',
        'session_running': false,
      });
      await Future<void>.delayed(const Duration(milliseconds: 40));
      expect(
        sender.sent,
        isEmpty,
        reason: '卡片装得下就不该再发消息',
      );
    });

    test('思考内容默认不进卡片，只显示「思考中」（避免插进来又消失）', () async {
      await remote.onMessage(_msg('想一想'));
      final String cardId = sender.lastCardId;
      const String thinking = '这是内部推理，不该出现在卡片里';
      frame('sess-1', <String, dynamic>{'type': 'msg_start', 'id': 't1', 'kind': 'thinking'});
      frame('sess-1', <String, dynamic>{'type': 'msg_chunk', 'id': 't1', 'chunk': thinking});
      // tool_start 会强制刷新卡片（msg_chunk 本身有 1.2 s 节流）。
      frame('sess-1', <String, dynamic>{'type': 'tool_start', 'name': 'read'});
      await Future<void>.delayed(const Duration(milliseconds: 30));
      String text = cardText(sender.cardUpdates[cardId]!);
      expect(text, isNot(contains(thinking)), reason: '思考正文不能画进卡片');
      expect(text, contains('思考中'), reason: '但要让人知道它在想');

      frame('sess-1', <String, dynamic>{'type': 'msg_end', 'id': 't1'});
      await Future<void>.delayed(const Duration(milliseconds: 30));
      text = cardText(sender.cardUpdates[cardId]!);
      expect(text, isNot(contains(thinking)));
      expect(text, isNot(contains('思考中')), reason: '思考结束就收起提示');
    });

    test('打开 pushThinking 后思考内容才进卡片（带 💭 前缀）', () async {
      config = config.copyWith(pushThinking: true);
      await remote.onMessage(_msg('想一想'));
      final String cardId = sender.lastCardId;
      const String thinking = '先看一眼构建脚本';
      frame('sess-1', <String, dynamic>{'type': 'msg_start', 'id': 't1', 'kind': 'thinking'});
      frame('sess-1', <String, dynamic>{'type': 'msg_chunk', 'id': 't1', 'chunk': thinking});
      frame('sess-1', <String, dynamic>{'type': 'msg_end', 'id': 't1'});
      await Future<void>.delayed(const Duration(milliseconds: 30));
      final String text = cardText(sender.cardUpdates[cardId]!);
      expect(text, contains('💭'));
      expect(text, contains(thinking));
    });

    test('/stop 也写卡片状态行，不发新消息', () async {
      await remote.onMessage(_msg('跑一下'));
      final String cardId = sender.lastCardId;
      await remote.onMessage(_msg('/stop'));
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(
        cardText(sender.cardUpdates[cardId]!),
        contains('已停止（用户 /stop）'),
      );
      expect(sender.sent, isEmpty);
      expect(remote.activeCount, 0);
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
      gateway.historyList = <SessionHistoryEntry>[];
    });

    test('飞书触发的一轮未结束时也能 /new，旧卡收口、绑定换到新会话', () async {
      await remote.onMessage(_msg('跑一下'));
      expect(remote.activeCount, 1);
      final String oldCard = sender.lastCardId;
      gateway.sessionToReturn = 'sess-new';
      await remote.onMessage(_msg('/new 新会话'));
      expect(bindings.get('c1')?.sessionId, 'sess-new');
      expect(bindings.get('c1')?.title, '新会话');
      expect(remote.activeCount, 0, reason: '旧轮次从推送表里摘掉');
      expect(
        cardText(sender.cardUpdates[oldCard]!),
        contains('不再更新'),
        reason: '旧卡要说明后续不再更新',
      );
      expect(sender.sent.last.$2, contains('已新建会话'));
    });

    test('运行中也能继续发消息（不拒绝），新一轮接管同一张卡', () async {
      await remote.onMessage(_msg('跑一下'));
      expect(remote.activeCount, 1);
      final String oldCard = sender.lastCardId;
      await remote.onMessage(_msg('再补一句'));
      expect(
        gateway.sent.length,
        2,
        reason: '第二条消息必须照常发给 agent（核心按入队处理）',
      );
      expect(remote.activeCount, 1, reason: '同一会话只有一张当前卡');
      expect(cardText(sender.cardUpdates[oldCard]!), contains('再补一句'));
      expect(
        sender.sent.any((item) => item.$2.contains('上一轮还在执行')),
        isFalse,
        reason: '旧的「上一轮还在执行」拒绝必须消失',
      );
    });

    test('桌面端发起的执行未结束时也允许 /new', () async {
      final ChatBinding existing = bindings.get('c1')!;
      existing.sessionId = 'sess-1';
      await bindings.put(existing);
      frame('sess-1', <String, dynamic>{'type': 'agent_status', 'status': 'working'});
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
      gateway.historyCalls.clear();
      gateway.historyList = <SessionHistoryEntry>[];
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

    test('切换会话后发一张会话卡：最近 10 条历史 + 状态与工具计数', () async {
      gateway.historyList = <SessionHistoryEntry>[
        SessionHistoryEntry(
          id: 'm1',
          role: 'user',
          kind: 'text',
          text: '帮我看下构建',
          timestamp: 1795000000000,
          hidden: false,
        ),
        SessionHistoryEntry(
          id: 'm2',
          role: 'agent',
          kind: 'text',
          text: '构建通过，产物在 dist/',
          timestamp: 1795000060000,
          hidden: false,
        ),
        SessionHistoryEntry(
          id: 'm3',
          role: 'agent',
          kind: 'tool',
          text: '',
          toolName: 'terminal',
          preview: 'npm run build',
          timestamp: 1795000120000,
          hidden: false,
        ),
        SessionHistoryEntry(
          id: 'm4',
          role: 'system',
          kind: 'text',
          text: '（内部注入的提示，不该显示）',
          timestamp: 1795000180000,
          hidden: true,
        ),
      ];
      await remote.onCardAction(
        card(
          CardAction.sessionPick,
          form: <String, String>{'session_pick': 'sess-5'},
        ),
      );
      expect(bindings.get('c1')?.sessionId, 'sess-5');
      expect(gateway.historyCalls.single.$2, 'sess-5');
      expect(sender.cards, hasLength(1), reason: '切会话只发一张卡');
      final String text = cardText(sender.cards.single.$2);
      expect(text, contains('帮我看下构建'));
      expect(text, contains('构建通过'));
      expect(text, contains('已切换到该会话'));
      expect(text, contains('已调用工具 1 次'), reason: '最近一条回复后调了 1 次工具');
      expect(text, isNot(contains('内部注入的提示')));
      expect(sender.sent, isEmpty, reason: '推送已经收敛到卡片');
    });

    test('切到的会话正在跑时，卡片复用那一轮的卡并显示工作中', () async {
      final ChatBinding existing = bindings.get('c1')!;
      existing.sessionId = 'sess-1';
      await bindings.put(existing);
      frame('sess-1', <String, dynamic>{'type': 'agent_status', 'status': 'working'});
      await Future<void>.delayed(const Duration(milliseconds: 20));
      await remote.onCardAction(
        card(
          CardAction.sessionPick,
          form: <String, String>{'session_pick': 'sess-1'},
        ),
      );
      expect(sender.cards, hasLength(1), reason: '同一会话只有一张卡');
      expect(cardText(sender.cards.single.$2), contains('工作中'));
    });

    test('没有历史时卡片照发，写明还没有消息', () async {
      await remote.onCardAction(
        card(
          CardAction.sessionPick,
          form: <String, String>{'session_pick': 'sess-2'},
        ),
      );
      expect(cardText(sender.cards.single.$2), contains('这个会话还没有消息'));
    });

    test('切换 agent 后清空会话', () async {
      final ChatBinding existing = bindings.get('c1')!;
      existing.sessionId = 'sess-0';
      await bindings.put(existing);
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

    test('卡片输入框发送：走普通消息路径，不解析 / 命令', () async {
      await remote.onCardAction(
        card(
          CardAction.chatSend,
          form: <String, String>{'chat_input': '/new 我不是命令'},
        ),
      );
      expect(gateway.sent.single.$2, '/new 我不是命令');
      expect(
        gateway.createdTitles,
        isEmpty,
        reason: '卡片内发送不解析命令，不能触发 /new',
      );
      expect(sender.cards, hasLength(1), reason: '会开一张会话卡承载这一轮');
    });

    test('卡片输入为空时不发送', () async {
      await remote.onCardAction(
        card(CardAction.chatSend, form: <String, String>{'chat_input': '   '}),
      );
      expect(gateway.sent, isEmpty);
      expect(sender.sent.last.$2, contains('空的'));
    });

    test('未绑定 / 他人 / 群聊未开启都拒绝', () async {
      await remote.onCardAction(card(CardAction.sessionPick, chat: 'c2'));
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

  group('会话级自动推送（桌面端发起）', () {
    setUp(() async {
      final String code = remote.generateBindCode();
      await remote.onMessage(_msg('/bind $code'));
      sender.sent.clear();
      sender.cards.clear();
      sender.cardUpdates.clear();
      gateway.historyList = <SessionHistoryEntry>[];
      final ChatBinding binding = bindings.get('c1')!;
      binding.sessionId = 'sess-1';
      await bindings.put(binding);
    });

    test('桌面端发起的执行也会开一张卡并持续更新', () async {
      frame('sess-1', <String, dynamic>{'type': 'agent_status', 'status': 'working'});
      frame('sess-1', <String, dynamic>{'type': 'msg_start', 'id': 's1', 'kind': 'text'});
      frame('sess-1', <String, dynamic>{'type': 'msg_chunk', 'id': 's1', 'chunk': '第一次'});
      frame('sess-1', <String, dynamic>{'type': 'msg_end', 'id': 's1'});
      frame('sess-1', <String, dynamic>{
        'type': 'agent_status',
        'status': 'idle',
        'session_running': false,
      });
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(sender.cards, hasLength(1), reason: '自动轮次也只用一张卡');
      final String text = cardText(sender.cards.single.$2);
      expect(text, contains('第一次'));
      expect(sender.sent, isEmpty);
      expect(remote.activeCount, 0);
    });
  });
}
