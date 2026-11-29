import 'package:flutter_test/flutter_test.dart';
import 'package:tree_ui_feishu/io/core_api.dart';
import 'package:tree_ui_feishu/remote/cards.dart';

AgentSessionSummary _session({
  required String id,
  String title = '会话',
  int updatedAt = 1795000000000,
}) => AgentSessionSummary(
  id: id,
  title: title,
  updatedAt: updatedAt,
  messageCount: 3,
);

void main() {
  group('会话展示', () {
    test('标题为空时不展示 session_id，给可读占位', () {
      expect(sessionLabel(_session(id: 'sess_abc', title: '')), '（未命名会话）');
      expect(sessionLabel(_session(id: 'sess_abc', title: '   ')), '（未命名会话）');
    });

    test('超长标题被截断（否则整张卡发不出去）', () {
      final String label = sessionLabel(_session(id: 's', title: 'x' * 80));
      expect(label.runes.length, lessThanOrEqualTo(40));
      expect(label.endsWith('…'), isTrue);
    });

    test('最近更新时间：今天显示时刻，其他天显示月-日', () {
      final DateTime now = DateTime(2026, 11, 29, 20, 10);
      final String today = sessionHint(
        _session(
          id: 's',
          updatedAt: DateTime(2026, 11, 29, 9, 5).millisecondsSinceEpoch,
        ),
        now: now,
      );
      expect(today, '今天 09:05');
      final String older = sessionHint(
        _session(
          id: 's',
          updatedAt: DateTime(2026, 11, 3, 18, 42).millisecondsSinceEpoch,
        ),
        now: now,
      );
      expect(older, '11-03 18:42');
    });

    test('没有更新时间就不加括号说明', () {
      expect(sessionHint(_session(id: 's', updatedAt: 0)), '');
    });
  });

  group('agent 选择卡', () {
    test('下拉选项只显示名字，value 才是 id；提交按钮带表单提交语义', () {
      final Map<String, dynamic> card = agentPickerCard(
        agents: const <AgentSummary>[
          AgentSummary(id: 'agt_1', name: '小助手', modelId: 'm', hasSsh: false),
          AgentSummary(id: 'agt_2', name: '二号', modelId: 'm', hasSsh: false),
        ],
        currentAgentId: 'agt_2',
        currentAgentName: '二号',
      );
      expect(card['schema'], '2.0');
      final Map<String, dynamic> form = _formOf(card);
      expect(form['name'], 'form_agent');
      final Map<String, dynamic> select = _selectOf(form);
      expect(select['name'], 'agent_pick');
      final List<Map<String, dynamic>> options = _optionsOf(select);
      expect(options.map((o) => o['text']['content']), <String>['小助手', '二号']);
      expect(options.map((o) => o['value']), <String>['agt_1', 'agt_2']);
      expect(select['initial_option'], '二号');
      final Map<String, dynamic> button = _buttonOf(form);
      expect(button['form_action_type'], 'submit');
      expect(button['behaviors'][0]['value']['action'], CardAction.agentPick);
    });

    test('当前 agent 不在候选里时不设 initial_option（否则整卡报错）', () {
      final Map<String, dynamic> card = agentPickerCard(
        agents: const <AgentSummary>[
          AgentSummary(id: 'agt_1', name: '小助手', modelId: 'm', hasSsh: false),
        ],
        currentAgentId: 'agt_gone',
        currentAgentName: '',
      );
      expect(_selectOf(_formOf(card)).containsKey('initial_option'), isFalse);
      expect(card.toString(), contains('（未选择）'));
    });
  });

  group('会话选择卡', () {
    List<AgentSessionSummary> sessions(int count) => <AgentSessionSummary>[
      for (int i = 0; i < count; i++)
        _session(id: 'sess_$i', title: '会话 $i', updatedAt: 1795000000000 - i),
    ];

    test('选项文本 = 标题（含时间），value = session_id', () {
      final Map<String, dynamic> card = sessionPickerCard(
        agentName: '小助手',
        sessions: sessions(10),
        total: 12,
        limit: 10,
        currentSessionId: 'sess_2',
        currentSessionTitle: '会话 2',
        now: DateTime(2026, 11, 29, 12),
      );
      final List<Map<String, dynamic>> options = _optionsOf(
        _selectOf(_formOf(card)),
      );
      expect(options, hasLength(10));
      expect(options[0]['value'], 'sess_0');
      expect(options[0]['text']['content'], startsWith('会话 0'));
      expect(options[0]['text']['content'], isNot(contains('sess_')));
    });

    test('还有更早会话时按钮可点，到底了文案变成「已经到底了」', () {
      bool hasMoreButton(Map<String, dynamic> card) =>
          card.toString().contains('加载更早会话');
      expect(
        hasMoreButton(
          sessionPickerCard(
            agentName: 'a',
            sessions: sessions(10),
            total: 25,
            limit: 10,
            currentSessionId: '',
            currentSessionTitle: '',
          ),
        ),
        isTrue,
      );
      expect(
        hasMoreButton(
          sessionPickerCard(
            agentName: 'a',
            sessions: sessions(10),
            total: 10,
            limit: 10,
            currentSessionId: '',
            currentSessionTitle: '',
          ),
        ),
        isFalse,
      );
    });

    test('没有会话时不放空下拉，提示去新建', () {
      final Map<String, dynamic> card = sessionPickerCard(
        agentName: 'a',
        sessions: const <AgentSessionSummary>[],
        total: 0,
        limit: 10,
        currentSessionId: '',
        currentSessionTitle: '',
      );
      expect(card.toString(), contains('还没有会话'));
      expect(card.toString(), contains('新建会话'));
      expect(card.toString(), isNot(contains('select_static')));
    });
  });

  group('结果卡 / 新建卡', () {
    test('结果卡带标题与正文，按钮回到选择卡', () {
      final Map<String, dynamic> card = resultCard(
        title: '已切换会话',
        content: '当前会话：**X**',
        actions: <Map<String, dynamic>>[
          reopenButton(text: '再换一个', action: CardAction.sessionsOpen),
        ],
      );
      expect(card['header']['title']['content'], '已切换会话');
      expect(card.toString(), contains('再换一个'));
      expect(card.toString(), contains(CardAction.sessionsOpen));
    });

    test('新建会话表单：input 选填 + 提交按钮', () {
      final Map<String, dynamic> card = newSessionCard(agentName: '小助手');
      final Map<String, dynamic> form = _formOf(card);
      expect(form['name'], 'form_new_session');
      final List<dynamic> elements = form['elements'] as List<dynamic>;
      final Map<String, dynamic> input = elements.first as Map<String, dynamic>;
      expect(input['tag'], 'input');
      expect(input['name'], 'session_title');
      expect(input['required'], isFalse);
      final Map<String, dynamic> button = _buttonOf(form);
      expect(button['form_action_type'], 'submit');
      expect(
        button['behaviors'][0]['value']['action'],
        CardAction.sessionCreate,
      );
    });
  });
  group('会话卡片（列表 = 最近 10 条消息）', () {
    test('每条消息一行，带角色与时间；状态行在底部', () {
      final Map<String, dynamic> card = sessionCard(
        title: '会话：构建',
        agentName: '小助手',
        messages: <CardMessage>[
          CardMessage(
            role: 'user',
            text: '帮我看下构建',
            timestamp: DateTime(2026, 11, 29, 9, 5).millisecondsSinceEpoch,
          ),
          CardMessage(
            role: 'agent',
            text: '构建通过',
            timestamp: DateTime(2026, 11, 29, 9, 6).millisecondsSinceEpoch,
          ),
        ],
        statusLine: '工作结束，共 2 min · 最近一条回复后还没有工具调用 · 本会话现在 idle',
      );
      final String text = _allTextOf(card);
      expect(text, contains('**你** · 09:05'));
      expect(text, contains('帮我看下构建'));
      expect(text, contains('**agent** · 09:06'));
      expect(text, contains('构建通过'));
      expect(text, contains('工作结束'));
      expect(text, contains('最近一条回复后还没有工具调用'));
      expect(card['schema'], '2.0');
    });

    test('工具行显示工具名', () {
      final Map<String, dynamic> card = sessionCard(
        title: '会话',
        agentName: 'a',
        messages: const <CardMessage>[
          CardMessage(role: 'tool', toolName: 'terminal', text: '调用工具：terminal'),
        ],
        statusLine: '工作中',
      );
      expect(_allTextOf(card), contains('**工具**（terminal）'));
    });

    test('超过 10 条只保留最近 10 条（由调用方裁剪，这里验证渲染不超限）', () {
      final List<CardMessage> messages = <CardMessage>[
        for (int i = 0; i < 10; i++)
          CardMessage(role: 'agent', text: '第 $i 条', timestamp: 0),
      ];
      final Map<String, dynamic> card = sessionCard(
        title: '会话',
        agentName: 'a',
        messages: messages,
        statusLine: '工作中',
      );
      expect(kCardMessages, 10);
      final String text = _allTextOf(card);
      expect(text, contains('第 0 条'));
      expect(text, contains('第 9 条'));
    });

    test('阶梯额度：最新 3000 / 再 3 条 800 / 再 3 条 300 / 其余 100', () {
      expect(cardLimitForReverseIndex(0), kCardLimitNewest);
      for (final int index in <int>[1, 2, 3]) {
        expect(cardLimitForReverseIndex(index), kCardLimitRecent);
      }
      for (final int index in <int>[4, 5, 6]) {
        expect(cardLimitForReverseIndex(index), kCardLimitOlder);
      }
      for (final int index in <int>[7, 8, 9]) {
        expect(cardLimitForReverseIndex(index), kCardLimitOldest);
      }
    });

    test('截断保留前 30% + 后 70%，中间标明省略多少字', () {
      final String body = '${'头' * 1000}${'尾' * 1000}'; // 2000 字
      final String clipped = clipCardBody(body, 800);
      expect(clipped, startsWith('头' * 240), reason: '头 30% = 240 字');
      expect(clipped, endsWith('尾' * 560), reason: '尾 70% = 560 字');
      expect(clipped, contains('省略 1200 字'));
      expect(clipped.runes.length, lessThan(2000));
    });

    test('不超额度时不截断、不加省略标记', () {
      final String body = '短消息' * 10;
      expect(clipCardBody(body, 1000), body);
    });

    test('瘦身剥掉标题/围栏/加粗/链接/行内代码等符号，保留内容', () {
      const String raw = '## 结论\n'
          '**重点**：`flutter test` 全绿\n'
          '```dart\n'
          'final x = 1;\n'
          '```\n'
          '- 第一条\n'
          '[看文档](https://example.com/doc)\n'
          '> 引用一句话\n'
          '---\n';
      final String slim = stripMarkdownForCard(raw);
      expect(slim, contains('结论'));
      expect(slim, contains('重点'));
      expect(slim, contains('flutter test'));
      expect(slim, contains('final x = 1;'));
      expect(slim, contains('第一条'));
      expect(slim, contains('看文档'));
      expect(slim, contains('引用一句话'));
      expect(slim, isNot(contains('##')));
      expect(slim, isNot(contains('**')));
      expect(slim, isNot(contains('```')));
      expect(slim, isNot(contains('https://example.com')));
    });

    test('瘦身不误伤正文里的下划线与乘号', () {
      const String raw = '看 session_id 和 2*3 这两个例子，以及 a_b_c。';
      expect(stripMarkdownForCard(raw), raw);
    });

    test('最早 6 条走瘦身，更靠后的条目保留原样', () {
      final List<CardMessage> messages = <CardMessage>[
        // 最早那条（索引 0，reverseIndex 9 → 额度 100）
        const CardMessage(role: 'agent', text: '## 老标题\n**粗体**内容'),
        for (int i = 1; i < 9; i++)
          CardMessage(role: 'agent', text: '第 $i 条'),
        // 最新那条（索引 9，不瘦身）
        const CardMessage(role: 'agent', text: '**最新**的回复'),
      ];
      final String text = _allTextOf(
        sessionCard(
          title: '会话',
          agentName: 'a',
          messages: messages,
          statusLine: '工作中',
        ),
      );
      expect(text, contains('老标题'));
      expect(text, isNot(contains('## 老标题')), reason: '最早 6 条被瘦身');
      expect(text, contains('**最新**的回复'), reason: '最新一条保留 Markdown');
    });

    test('没有消息时写明「这个会话还没有消息」，且卡片仍可用', () {
      final Map<String, dynamic> card = sessionCard(
        title: '会话',
        agentName: 'a',
        messages: const <CardMessage>[],
        statusLine: '已切换到该会话 · 当前状态：空闲',
      );
      expect(_allTextOf(card), contains('这个会话还没有消息'));
      expect(_allTextOf(card), contains('切换会话'));
    });

    test('会话卡底部带输入窗口与发送按钮（提交动作 chat.send）', () {
      final Map<String, dynamic> card = sessionCard(
        title: '会话',
        agentName: 'a',
        messages: const <CardMessage>[
          CardMessage(role: 'agent', text: '在'),
        ],
        statusLine: '工作中',
      );
      final String text = card.toString();
      expect(text, contains('chat_input'));
      expect(text, contains('btn_chat_send'));
      expect(text, contains(CardAction.chatSend));
      expect(text, contains('不解析'));
    });

    test('流式中的那一段带光标', () {
      final Map<String, dynamic> card = sessionCard(
        title: '会话',
        agentName: 'a',
        messages: const <CardMessage>[
          CardMessage(role: 'agent', text: '正在写', live: true),
        ],
        statusLine: '工作中',
      );
      expect(_allTextOf(card), contains('▌'));
    });
  });
}

/// 把卡片里的文案（markdown / plain_text）摊平成一段文本。
String _allTextOf(Map<String, dynamic> card) {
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

Map<String, dynamic> _asMap(Object? value) =>
    (value as Map).map((Object? k, Object? v) => MapEntry(k.toString(), v));

List<Map<String, dynamic>> _elementsOf(Map<String, dynamic> node) {
  final Object? elements = node['elements'];
  if (elements is! List) return const <Map<String, dynamic>>[];
  return <Map<String, dynamic>>[
    for (final Object? item in elements)
      if (item is Map)
        item.map((Object? k, Object? v) => MapEntry(k.toString(), v)),
  ];
}

Map<String, dynamic> _formOf(Map<String, dynamic> card) {
  for (final Map<String, dynamic> element in _elementsOf(
    _asMap(card['body']),
  )) {
    if (element['tag'] == 'form') return element;
  }
  fail('卡片里没有 form');
}

Map<String, dynamic> _selectOf(Map<String, dynamic> form) {
  for (final Map<String, dynamic> element in _elementsOf(form)) {
    if (element['tag'] == 'select_static') return element;
  }
  fail('表单里没有 select_static');
}

Map<String, dynamic> _buttonOf(Map<String, dynamic> form) {
  for (final Map<String, dynamic> element in _elementsOf(form)) {
    if (element['tag'] == 'button') return element;
  }
  fail('表单里没有提交按钮');
}

List<Map<String, dynamic>> _optionsOf(Map<String, dynamic> select) {
  final Object? options = select['options'];
  if (options is! List) return const <Map<String, dynamic>>[];
  return <Map<String, dynamic>>[
    for (final Object? option in options)
      if (option is Map)
        option.map((Object? k, Object? v) => MapEntry(k.toString(), v)),
  ];
}
