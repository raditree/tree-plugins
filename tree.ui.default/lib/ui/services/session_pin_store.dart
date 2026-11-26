import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 会话**置顶**状态（左栏会话列表用，用户 2026-11-26：「支持会话置顶」）。
///
/// 为什么放 SharedPreferences 而不是核心：置顶是**这台机器上这个用户**的界面
/// 偏好（想让谁排最前），与会话本身的数据无关——核心的 `CoreSession` 没有这个
/// 字段，也不该为它加协议。与 [OnboardingState] / `McpTrustStore` 同一范式。
///
/// 键形态 `agentId` + NUL + `sessionId`：不同 agent 的会话 id 会撞（各 agent 都有
/// `session_default`），agent 必须参与键，否则置顶了 A 的默认会话会把 B 的
/// 也顶上去。
class SessionPinStore extends ChangeNotifier {
  SessionPinStore._();

  /// 全局单例（与 [SessionListBridge] 同一范式）。
  static final SessionPinStore instance = SessionPinStore._();

  /// 存储键（带版本号：将来语义变了可以换键，老数据直接作废）。
  static const String _storageKey = 'tree.session.pins.v1';

  /// 内存缓存（[isPinned] 要在 build 里同步读；落盘/读盘都是异步的）。
  final Set<String> _pinned = <String>{};

  /// 是否已经读过盘（[load] 幂等）。
  bool _loaded = false;

  static String _key(String agentId, String sessionId) =>
      '$agentId\u0000$sessionId';

  /// 该会话是否被置顶。纯内存读：盘在启动期就已读好（main 里 `await load()`，
  /// 与主题 / 编辑器偏好同一口径——读了才画界面，免得先默认再跳一次）。
  bool isPinned(String agentId, String sessionId) =>
      _pinned.contains(_key(agentId, sessionId));

  /// 读一次本地记录（幂等；失败按"没有置顶"处理）。
  Future<void> load() async {
    if (_loaded) return;
    _loaded = true;
    try {
      final SharedPreferences prefs = await SharedPreferences.getInstance();
      final List<String> saved =
          prefs.getStringList(_storageKey) ?? const <String>[];
      if (saved.isEmpty) return;
      _pinned.addAll(saved);
      notifyListeners();
    } catch (_) {
      // 平台存储不可用：当作没有置顶。
    }
  }

  /// 翻转置顶状态：先改内存并通知（列表立刻重排），再落盘。
  Future<void> toggle(String agentId, String sessionId) async {
    if (agentId.isEmpty || sessionId.isEmpty) return;
    final String k = _key(agentId, sessionId);
    if (!_pinned.remove(k)) _pinned.add(k);
    notifyListeners();
    try {
      final SharedPreferences prefs = await SharedPreferences.getInstance();
      await prefs.setStringList(_storageKey, _pinned.toList());
    } catch (_) {
      // 平台存储不可用：内存里这一会话仍然置顶，只是重启后不保留。
    }
  }

  /// 清空状态（仅测试用：单例跨用例存活，必须能复位）。
  @visibleForTesting
  void resetForTest() {
    _pinned.clear();
    _loaded = false;
  }
}
