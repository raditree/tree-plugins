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
