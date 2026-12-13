import 'package:flutter/foundation.dart';

/// 「右栏文件窗此刻打开着哪个文件」的**只读广播**。
///
/// 为什么要有它：设置 → 个性化里那条「文件查看自动拉大右栏」的触发条件之一是
/// **"右侧选择到文件"**——而"选了哪个文件"这件事原本只活在
/// [ui/widgets/file_panel.dart] 的私有状态里（`_activeFile`），三栏骨架看不见它。
/// 本仓库对这类跨栏只读状态已有固定范式（[DetailSelection] / [FileOpenRequest] /
/// [TerminalToggleRequest]）：一个全局对象 + 单向写入，别人只听。
///
/// 方向是**单向**的：FilePanel 发布，主页面只读（据此决定要不要把右栏拉大）。
/// 主页面绝不反向写这里——文件 tab 的开关归文件面板。
class ActiveFileStore extends ChangeNotifier {
  ActiveFileStore._();

  /// 全局单例
  static final ActiveFileStore instance = ActiveFileStore._();

  String _workspaceId = '';
  String _path = '';

  /// 发布者所属的工作区 ID（与 `FilePanel.workspaceId` 同口径）
  String get workspaceId => _workspaceId;

  /// 当前活动文件的工作区相对路径（空串 = 没有打开任何文件）
  String get path => _path;

  /// 是否**真有**一个文件开着（文件树独占 / 全部 tab 关掉时为 false）
  bool get hasActiveFile => _path.isNotEmpty;

  /// 发布当前状态（值没变不通知：主页面按它做布局决策，重复通知会白重建）。
  void publish({required String workspaceId, String? path}) {
    final String nextPath = (path ?? '').trim();
    final String nextWorkspace = (workspaceId).trim();
    if (_path == nextPath && _workspaceId == nextWorkspace) return;
    _workspaceId = nextWorkspace;
    _path = nextPath;
    notifyListeners();
  }

  /// 某个面板卸下时收回它的发布（**只在身份仍吻合时**清）。
  ///
  /// 为什么要判身份：换 agent = 换工作空间，右栏文件窗是整块重建的（`ValueKey`），
  /// 新面板可能已经先发布了新文件，老面板的 dispose 不能把它抹掉。
  void clear({required String workspaceId, String? path}) {
    if (_workspaceId != workspaceId.trim()) return;
    if (_path != (path ?? '').trim()) return;
    if (_path.isEmpty && _workspaceId.isEmpty) return;
    _path = '';
    _workspaceId = '';
    notifyListeners();
  }

  /// 测试用：回到"没有打开任何文件"。
  void resetForTest() {
    _workspaceId = '';
    _path = '';
  }
}
