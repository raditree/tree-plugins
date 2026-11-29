import '../io/core_api.dart';

/// 卡片按钮 / 表单提交时回传的动作名（`action.value.action`）。
///
/// 飞书回传的 `value` 是一个 **对象**（开放平台 SDK 只支持对象，不支持字符串），
/// 这里把「点了什么」压在一个键里，回调解析只认它（见 `RemoteService.onCardAction`）。
class CardAction {
  /// 表单提交：切换到所选 agent。
  static const String agentPick = 'agent.pick';

  /// 表单提交：切换到所选会话。
  static const String sessionPick = 'session.pick';

  /// 按钮：加载更早的会话（每次多 10 条）。
  static const String sessionMore = 'session.more';

  /// 按钮：打开「新建会话」表单。
  static const String sessionNew = 'session.new';

  /// 表单提交：创建会话并切换过去。
  static const String sessionCreate = 'session.create';

  /// 结果卡按钮：重新打开 agent 选择卡。
  static const String agentsOpen = 'agents.open';

  /// 结果卡按钮：重新打开会话选择卡。
  static const String sessionsOpen = 'sessions.open';
}

/// 会话选择器默认展示的条数（飞书卡片一屏放得下，也不用翻很久）。
const int kSessionPageSize = 10;

/// 卡片标题 / 选项文本的软上限：飞书对文案长度有限制，超了整张卡都发不出去。
const int _kLabelLimit = 40;

/// 会话条目的展示名：标题为空时给一个可读的占位（**永不**展示 session_id）。
String sessionLabel(AgentSessionSummary session) {
  final String title = session.title.trim();
  return _clamp(title.isEmpty ? '（未命名会话）' : title);
}

/// 会话条目的补充说明（最近更新时间），用于同名会话之间区分。
String sessionHint(AgentSessionSummary session, {DateTime? now}) {
  if (session.updatedAt <= 0) return '';
  final DateTime at = DateTime.fromMillisecondsSinceEpoch(session.updatedAt);
  final DateTime today = now ?? DateTime.now();
  String two(int value) => value.toString().padLeft(2, '0');
  final String clock = '${two(at.hour)}:${two(at.minute)}';
  if (at.year == today.year && at.month == today.month && at.day == today.day) {
    return '今天 $clock';
  }
  return '${two(at.month)}-${two(at.day)} $clock';
}

/// 第一个元素；空列表回退（不引入 `package:collection` 只为 `firstOrNull`）。
String _firstOr(Iterable<String> items, String fallback) {
  for (final String item in items) {
    return item;
  }
  return fallback;
}

String _clamp(String text) {
  final List<int> runes = text.runes.toList(growable: false);
  if (runes.length <= _kLabelLimit) return text;
  return '${String.fromCharCodes(runes.take(_kLabelLimit - 1))}…';
}

Map<String, dynamic> _plain(String content) =>
    <String, dynamic>{'tag': 'plain_text', 'content': content};

Map<String, dynamic> _md(String content) =>
    <String, dynamic>{'tag': 'markdown', 'content': content};

/// 卡片外壳（JSON 2.0）：标题 + 主题色 + 正文元素。
///
/// 用 2.0 而不是 1.0 的原因：表单容器 / 下拉选择 / 表单提交按钮在 2.0 上的语义
/// （`form_action_type: submit` + `action.form_value`）是飞书当前的主推写法，
/// `config.update_multi` 还保证 PATCH 更新对会话里所有人生效。
Map<String, dynamic> _card({
  required String title,
  String template = 'blue',
  required List<Map<String, dynamic>> elements,
}) => <String, dynamic>{
  'schema': '2.0',
  'config': <String, dynamic>{'update_multi': true},
  'header': <String, dynamic>{
    'title': _plain(_clamp(title)),
    'template': template,
  },
  'body': <String, dynamic>{
    'direction': 'vertical',
    'elements': elements,
  },
};

/// 表单提交按钮（嵌在 [form] 里）。
Map<String, dynamic> _submitButton({
  required String name,
  required String text,
  required Map<String, dynamic> value,
  String type = 'primary_filled',
}) => <String, dynamic>{
  'tag': 'button',
  'text': _plain(text),
  'type': type,
  'form_action_type': 'submit',
  'name': name,
  'behaviors': <Map<String, dynamic>>[
    <String, dynamic>{'type': 'callback', 'value': value},
  ],
};

/// 普通回传按钮（不在表单里，点一下就回调）。
Map<String, dynamic> _actionButton({
  required String text,
  required Map<String, dynamic> value,
  String type = 'default',
}) => <String, dynamic>{
  'tag': 'button',
  'text': _plain(text),
  'type': type,
  'behaviors': <Map<String, dynamic>>[
    <String, dynamic>{'type': 'callback', 'value': value},
  ],
};

/// agent 选择卡：一个下拉（**只显示名字**，回传 value 才是 id）+ 一个提交按钮。
Map<String, dynamic> agentPickerCard({
  required List<AgentSummary> agents,
  required String currentAgentId,
  required String currentAgentName,
}) {
  final String current = currentAgentName.trim().isNotEmpty
      ? currentAgentName.trim()
      : _firstOr(
          agents
              .where((AgentSummary agent) => agent.id == currentAgentId)
              .map((AgentSummary agent) => agent.name),
          '（未选择）',
        );
  final Map<String, dynamic> select = <String, dynamic>{
    'tag': 'select_static',
    'name': 'agent_pick',
    'placeholder': _plain('选择 agent'),
    'required': true,
    'options': <Map<String, dynamic>>[
      for (final AgentSummary agent in agents)
        <String, dynamic>{'text': _plain(_clamp(agent.name)), 'value': agent.id},
    ],
  };
  // 当前 agent 不在候选里（例如刚被删）时不要去设 initial_option：飞书会整卡报错。
  if (agents.any((AgentSummary agent) => agent.id == currentAgentId)) {
    select['initial_option'] = _clamp(
      _firstOr(
        agents
            .where((AgentSummary agent) => agent.id == currentAgentId)
            .map((AgentSummary agent) => agent.name),
        current,
      ),
    );
  }
  return _card(
    title: '切换 Agent',
    elements: <Map<String, dynamic>>[
      _md('当前 agent：**$current**\n选一个，再点下面的按钮切换。'),
      <String, dynamic>{
        'tag': 'form',
        'name': 'form_agent',
        'direction': 'vertical',
        'elements': <Map<String, dynamic>>[
          select,
          _submitButton(
            name: 'btn_agent_submit',
            text: '切换到所选 Agent',
            value: <String, dynamic>{'action': CardAction.agentPick},
          ),
        ],
      },
    ],
  );
}

/// 会话选择卡：下拉列最近 [kSessionPageSize] 条会话（只显示标题），
/// 底部两个按钮——「加载更早会话」「新建会话」。
Map<String, dynamic> sessionPickerCard({
  required String agentName,
  required List<AgentSessionSummary> sessions,
  required int total,
  required int limit,
  required String currentSessionId,
  required String currentSessionTitle,
  DateTime? now,
}) {
  final bool hasCurrent = currentSessionId.isNotEmpty;
  final String current = hasCurrent
      ? (currentSessionTitle.trim().isNotEmpty
            ? _clamp(currentSessionTitle.trim())
            : _firstOr(
                sessions
                    .where((AgentSessionSummary s) => s.id == currentSessionId)
                    .map(sessionLabel),
                '（当前会话）',
              ))
      : '（下一条消息自动创建）';
  final Map<String, dynamic> select = <String, dynamic>{
    'tag': 'select_static',
    'name': 'session_pick',
    'placeholder': _plain('选择会话'),
    'required': true,
    'options': <Map<String, dynamic>>[
      for (final AgentSessionSummary session in sessions)
        <String, dynamic>{
          'text': _plain(_optionText(session, now)),
          // value 是 session_id：用户看不到它，提交时由飞书原样回传。
          'value': session.id,
        },
    ],
  };
  if (hasCurrent && sessions.any((AgentSessionSummary s) => s.id == currentSessionId)) {
    select['initial_option'] = _optionText(
      sessions.firstWhere((AgentSessionSummary s) => s.id == currentSessionId),
      now,
    );
  }
  final int shown = sessions.length;
  return _card(
    title: '切换会话',
    elements: <Map<String, dynamic>>[
      _md(
        '当前 agent：**$agentName**\n'
        '当前会话：**$current**\n'
        '已列出最近 $shown 个，共 $total 个。',
      ),
      <String, dynamic>{
        'tag': 'form',
        'name': 'form_session',
        'direction': 'vertical',
        'elements': <Map<String, dynamic>>[
          if (sessions.isEmpty)
            _md('这个 agent 还没有会话，点下面的「新建会话」开一个。')
          else
            select,
          if (sessions.isNotEmpty)
            _submitButton(
              name: 'btn_session_submit',
              text: '切换到所选会话',
              value: <String, dynamic>{'action': CardAction.sessionPick},
            ),
        ],
      },
      <String, dynamic>{
        'tag': 'column_set',
        'flex_mode': 'bisect',
        'horizontal_spacing': '8px',
        'columns': <Map<String, dynamic>>[
          <String, dynamic>{
            'tag': 'column',
            'width': 'auto',
            'elements': <Map<String, dynamic>>[
              _actionButton(
                text: shown < total ? '加载更早会话' : '已经到底了',
                value: <String, dynamic>{
                  'action': CardAction.sessionMore,
                  'limit': limit + kSessionPageSize,
                },
              ),
            ],
          },
          <String, dynamic>{
            'tag': 'column',
            'width': 'auto',
            'elements': <Map<String, dynamic>>[
              _actionButton(
                text: '新建会话',
                type: 'primary',
                value: <String, dynamic>{'action': CardAction.sessionNew},
              ),
            ],
          },
        ],
      },
    ],
  );
}

String _optionText(AgentSessionSummary session, DateTime? now) {
  final String hint = sessionHint(session, now: now);
  final String label = sessionLabel(session);
  return _clamp(hint.isEmpty ? label : '$label（$hint）');
}

/// 新建会话表单卡（标题可留空，留空按时间自动命名）。
Map<String, dynamic> newSessionCard({required String agentName}) => _card(
  title: '新建会话',
  elements: <Map<String, dynamic>>[
    _md('为 agent **$agentName** 新建一个会话，建好就切过去。'),
    <String, dynamic>{
      'tag': 'form',
      'name': 'form_new_session',
      'direction': 'vertical',
      'elements': <Map<String, dynamic>>[
        <String, dynamic>{
          'tag': 'input',
          'name': 'session_title',
          'placeholder': _plain('会话标题（可留空）'),
          'required': false,
        },
        _submitButton(
          name: 'btn_session_create',
          text: '创建并切换',
          value: <String, dynamic>{'action': CardAction.sessionCreate},
        ),
      ],
    },
  ],
);

/// 结果卡：把用户刚操作的那张卡换成「做成了什么」。
///
/// 单独一张而不是直接发文本：卡片按钮点完必须**有可见变化**，否则用户不知道
/// 点击是否生效（飞书客户端只在回调失败时才报错）。
Map<String, dynamic> resultCard({
  required String title,
  required String content,
  List<Map<String, dynamic>> actions = const <Map<String, dynamic>>[],
  String template = 'green',
}) => _card(
  title: title,
  template: template,
  elements: <Map<String, dynamic>>[
    _md(content),
    if (actions.isNotEmpty)
      <String, dynamic>{
        'tag': 'column_set',
        'flex_mode': 'bisect',
        'columns': <Map<String, dynamic>>[
          for (final Map<String, dynamic> action in actions)
            <String, dynamic>{
              'tag': 'column',
              'width': 'auto',
              'elements': <Map<String, dynamic>>[action],
            },
        ],
      },
  ],
);

/// 结果卡上的「继续操作」按钮（重新打开某个表单）。
Map<String, dynamic> reopenButton({
  required String text,
  required String action,
}) => _actionButton(
  text: text,
  type: 'primary',
  value: <String, dynamic>{'action': action},
);
