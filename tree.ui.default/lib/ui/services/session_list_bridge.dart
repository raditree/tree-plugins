import 'dart:async';

import 'package:flutter/foundation.dart';

import '../models/session.dart';

/// 「左栏会话列表」的数据桥：中栏 [MessagePanel] 与左栏 [SessionListPanel] 之间
/// 只走这一条线（用户 2026-11-22：「现在 agent 列表的位置放会话」）。
///
/// 为什么要有它：会话的**真源**在中栏（`_sessions` / `_currentSession` /
/// `_modeLocked`，还有 WS 推来的 `session_created` / `session_renamed` 帧），
/// 左栏只是一个**视图**。把状态往 MainPage 搬等于把 184 KB 的会话逻辑拆成两半；
/// 让左栏反过来持有会话，又会与中栏各存一份、切 agent 时分叉。
/// 所以：中栏**发布**快照（[publish]），左栏**只画**，用户操作**回调**回中栏
/// （[selectSession] / [createSession] / [renameSession] / [deleteSession]）——
/// 与 [TerminalToggleRequest] / [DetailSelection] 同一范式（全局单例 ChangeNotifier）。
///
/// 三条硬口径：
/// 1. **发布方身份校验**（[owner]）：中栏在移动端与桌面端各有一份实例，页面销毁
///    顺序不定；旧实例的 [release] 绝不能清掉新实例刚发布的快照（否则左栏会短暂
///    退回「请先选择 Agent」假空态）。
/// 2. **快照相等就不通知**：中栏每帧都可能调 [publish]（它在 build 里排帧后回调），
///    内容没变就 `notifyListeners` 会让左栏每帧重建。
/// 3. **没有发布方 ≠ 没有会话**：面板据 [hasPublisher] 区分"中栏还没挂载"与
///    "真的没有会话"，避免闪一下空态。
class SessionListBridge extends ChangeNotifier {
  SessionListBridge._();

  /// 全局单例（与 [TerminalToggleRequest] / [EditorSettings] 同一范式）。
  static final SessionListBridge instance = SessionListBridge._();

  /// 当前发布者（中栏实例）；null = 没有中栏在发布。
  Object? _owner;

  String _agentId = '';
  String _agentName = '';
  List<ChatSession> _sessions = const <ChatSession>[];
  String _currentSessionId = '';
  Set<String> _workingSessionIds = const <String>{};
  bool _locked = false;
  String _error = '';

  /// 上一次发布内容的指纹（相等就不通知，见不变量 2）。
  String _signature = '';

  ValueChanged<ChatSession>? _select;
  Future<void> Function()? _create;
  Future<void> Function(ChatSession)? _rename;
  Future<void> Function(ChatSession)? _delete;

  /// 当前发布者（仅调试 / 测试用）。
  Object? get owner => _owner;

  /// 会话列表属于哪个 agent（空串 = 还没选 agent）。
  String get agentId => _agentId;

  /// 该 agent 的显示名（标题栏与面板小标题用）。
  String get agentName => _agentName;

  /// 会话列表（中栏发布的那一份，按接口顺序）。
  List<ChatSession> get sessions => List<ChatSession>.unmodifiable(_sessions);

  /// 当前选中的会话 id（中栏口径，缺省 `session_default`）。
  String get currentSessionId => _currentSessionId;

  /// 正在生成（"工作中"）的会话 id 集合（左栏据此给会话行画标记）。
  Set<String> get workingSessionIds => _workingSessionIds;

  /// 运行模式是否已锁定（会话已有消息）：锁定时不许切会话。
  bool get locked => _locked;

  /// 会话列表加载失败的可读原因（空串 = 没出问题）。
  String get error => _error;

  /// 有没有中栏在发布（false = 中栏还没挂载）。
  bool get hasPublisher => _owner != null;

  /// 是否已经有选中的 agent。
  bool get hasAgent => _agentId.isNotEmpty;

  /// 当前选中的会话（找不到就给列表首个）。
  ChatSession? get current {
    for (final ChatSession s in _sessions) {
      if (s.sessionId == _currentSessionId) return s;
    }
    return _sessions.isNotEmpty ? _sessions.first : null;
  }

  /// 中栏发布一份快照。
  ///
  /// [owner] 是中栏 State 自身（身份校验用）；后台回调是用户操作时转交给中栏的
  /// 入口（与中栏标题栏那颗 [SessionPicker] 走的是**同一条**函数，不另写一套）。
  void publish({
    required Object owner,
    required String agentId,
    required String agentName,
    required List<ChatSession> sessions,
    required String currentSessionId,
    required bool locked,
    required String error,
    required ValueChanged<ChatSession> select,
    required Future<void> Function() create,
    required Future<void> Function(ChatSession) rename,
    required Future<void> Function(ChatSession) remove,
    Set<String> workingSessionIds = const <String>{},
  }) {
    final String signature = _signatureOf(
      agentId: agentId,
      agentName: agentName,
      sessions: sessions,
      currentSessionId: currentSessionId,
      locked: locked,
      error: error,
      workingSessionIds: workingSessionIds,
    );
    final bool sameOwner = identical(_owner, owner);
    _owner = owner;
    _select = select;
    _create = create;
    _rename = rename;
    _delete = remove;
    if (sameOwner && signature == _signature) return;
    _signature = signature;
    _agentId = agentId;
    _agentName = agentName;
    _sessions = List<ChatSession>.unmodifiable(sessions);
    _currentSessionId = currentSessionId;
    _workingSessionIds = Set<String>.unmodifiable(workingSessionIds);
    _locked = locked;
    _error = error;
    notifyListeners();
  }

  /// 中栏销毁时交还发布权（只认自己的身份，见不变量 1）。
  void release(Object owner) {
    if (!identical(_owner, owner)) return;
    _owner = null;
    _select = null;
    _create = null;
    _rename = null;
    _delete = null;
    _signature = '';
    _agentId = '';
    _agentName = '';
    _sessions = const <ChatSession>[];
    _currentSessionId = '';
    _workingSessionIds = const <String>{};
    _locked = false;
    _error = '';
    notifyListeners();
  }

  /// 切到某个会话（转交中栏）。
  void selectSession(ChatSession session) => _select?.call(session);

  /// 新建会话（转交中栏，成功后会由中栏发布新快照）。
  void createSession() {
    final Future<void> Function()? f = _create;
    if (f != null) unawaited(f());
  }

  /// 重命名会话（转交中栏：弹窗、调接口、更新列表都在那边）。
  void renameSession(ChatSession session) {
    final Future<void> Function(ChatSession)? f = _rename;
    if (f != null) unawaited(f(session));
  }

  /// 删除会话（转交中栏）。
  void deleteSession(ChatSession session) {
    final Future<void> Function(ChatSession)? f = _delete;
    if (f != null) unawaited(f(session));
  }

  /// 快照指纹：只要界面上可能看到的东西变了就算变。
  static String _signatureOf({
    required String agentId,
    required String agentName,
    required List<ChatSession> sessions,
    required String currentSessionId,
    required bool locked,
    required String error,
    required Set<String> workingSessionIds,
  }) {
    final StringBuffer b = StringBuffer()
      ..write(agentId)
      ..write('\u0001')
      ..write(agentName)
      ..write('\u0001')
      ..write(currentSessionId)
      ..write('\u0001')
      ..write(locked ? '1' : '0')
      ..write('\u0001')
      ..write(error);
    for (final ChatSession s in sessions) {
      b
        ..write('\u0002')
        ..write(s.sessionId)
        ..write('\u0003')
        ..write(s.title)
        ..write('\u0003')
        ..write(s.updatedAt)
        ..write('\u0003')
        ..write(s.messageCount);
    }
    // 工作中集合无序：排序后入指纹，保证"内容没变就不通知"与顺序无关。
    final List<String> working = workingSessionIds.toList()..sort();
    for (final String id in working) {
      b
        ..write('\u0004')
        ..write(id);
    }
    return b.toString();
  }
}
