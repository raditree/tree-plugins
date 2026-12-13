import 'package:flutter/foundation.dart';

/// 「在左栏文件树里定位某个工作区文件」的**全局请求**（插座⑥）。
///
/// 为什么要有这个文件：树的展开状态、已加载目录、选中项、滚动位置**全是私有态**
/// （`_FileTreeState._expanded` / `_listings` / `_selectedPath` / `_scrollController`），
/// 而"打开一个文件"发生在几个离它很远的地方——左栏树自己的点击、中栏 Markdown 里
/// 点的路径（[FileOpenRequest]）、tab 右键菜单的「在树中定位」。让每个调用方各自
/// 算一遍"哪些父目录要展开、该滚到哪里"，就是本仓反复吃过的亏（13 处菜单各写一遍
/// 的翻版）。所以这里只做**一件事**：把"要看哪个文件的树"广播出去，由树自己落地。
///
/// 范式与本仓既有的跨栏通信完全一致（[FileOpenRequest] / [DetailSelection] /
/// [TerminalToggleRequest]）：**一个全局对象 + 单向写入 + 消费者 claim**。
///
/// 为什么带 revision 与 claim：树可能同时挂载不止一个（左栏一个、窄面板里的一个），
/// 同一个请求只该落地一次；同时"同一文件再次请求"也必须能生效（用户从别的路径又点
/// 回来时树可能已经滚走了）——所以 revision **每次自增**，不像部分既有通道那样去重。
class FileTreeReveal extends ChangeNotifier {
  FileTreeReveal._();

  /// 全局单例（发请求的地方在右栏 / 中栏，落地的地方在左栏树）
  static final FileTreeReveal instance = FileTreeReveal._();

  String _workspaceId = '';
  String _path = '';
  int _revision = 0;

  /// 已经落地的请求序号（[claim] 用，避免同一个请求被重复处理）
  int _claimedRevision = 0;

  /// 请求要定位的工作区 ID（与 `FilePanel.workspaceId` / `FileTree.workspaceId` 同口径）
  String get workspaceId => _workspaceId;

  /// 要定位的工作区相对路径（正斜杠；为空 = 没有请求）
  String get path => _path;

  /// 请求序号（每次 [request] 自增）
  int get revision => _revision;

  /// 请求在树里定位 [path]。
  ///
  /// [workspaceId] 为空的调用方（还不知道当前工作区）**不该**发请求：
  /// 树收到空 workspaceId 会把它当成"不匹配"直接忽略，等于白广播一次。
  void request({required String workspaceId, required String path}) {
    final String normalized = path.replaceAll('\\', '/').trim();
    if (workspaceId.trim().isEmpty || normalized.isEmpty) return;
    _workspaceId = workspaceId.trim();
    _path = normalized;
    _revision++;
    notifyListeners();
  }

  /// 认领一次请求：同一条只落地一次。
  bool claim(int revision) {
    if (revision <= _claimedRevision) return false;
    _claimedRevision = revision;
    return true;
  }

  /// 测试用：把单例恢复到初始态（既有测试之间不串台）。
  ///
  /// 只清请求与认领序号，**不**通知监听者——否则正在挂载的树会收到一次空请求。
  @visibleForTesting
  void resetForTest() {
    _workspaceId = '';
    _path = '';
    _revision = 0;
    _claimedRevision = 0;
  }
}
