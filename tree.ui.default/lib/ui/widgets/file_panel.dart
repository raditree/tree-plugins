import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';

import '../../io/api_service.dart';
import '../../io/local_executor_service.dart';
import '../../io/platform_support.dart';
import '../app_radius.dart';
import '../services/active_file_store.dart';
import '../services/download_center.dart';
import '../services/editor_buffer.dart';
import '../services/editor_commands.dart';
import '../services/file_open_request.dart';
import '../services/file_tree_reveal.dart';
import '../services/workspace_paths.dart';
import '../services/workspace_reveal.dart';
import 'app_toast.dart';
import 'context_menu.dart';
import 'file_sync_button.dart';
import 'file_tree.dart';
import 'file_viewer.dart';
import 'split_panes.dart';

/// 同文件双开时的窗格提示：两侧**共享同一份缓冲**，不是两份各写各的。
const String _sharedBufferNotice = '同一文件已在另一窗格打开：两侧共享同一份缓冲，就地编辑即同步';

/// 文件管理面板——右栏「文件」**窗口**的身体。
///
/// 用户 2026-10-18 把右栏改成了窗口宿主（见 [RightPanelHost]）：原先这里一口气
/// 挂着「文件 / MCP 配置 / 模型信息 / 问题回复 / 正在执行的 tool / 详情 + 插件面板」
/// 六个顶层页签，现在拆成一个个**按需打开的窗口**——本控件只保留「文件」这一格。
///
/// 用户 2026-10-19 又做了两处调整：
/// - **Git 历史 / Todo 从本窗移出**，各归一个独立窗口（见 main_page 的
///   `git` / `todo` 窗口条目）——文件窗只干"看文件"这一件事；
/// - **支持多文件同时存在**：打开的文件排成一条 tab（[FileViewer] 上方的选项卡），
///   点文件树 / 点 tab 都能切，一个文档一份 [EditorBuffer]，切 tab 不丢改动；
///   分屏仍是"当前文件再开一个视图"（两侧共享同一份缓冲）。
///
/// 本窗口**不再需要 agent 的 workspace 才存在**：未选中 agent 时由宿主渲染
/// 「请先选择 Agent」的空态（见 main_page），所以右栏在没有 agent 时也长期在。
///
/// 点击文件时在**查看器**打开它：树与查看器**同屏**（左右分栏，比例默认 0.3，
/// 太窄时按 [SplitPanes] 的既有口径降级成一次只显示一个）；没打开文件时树独占整个区域。
/// 关闭查看器（tab 上的 × / tab 右键菜单 / 工具条）回到树独占。见 lib/README.md 不变量 16。
///
/// **分屏是"一个文件一份文档、两个视图"**：两侧共用同一个
/// [EditorBuffer]（同一个控制器 + 一份 dirty / saving / loadedSize），两边都能编辑、
/// 一边打字另一边立刻可见，保存只有一套语义（见 [lib/README.md] 不变量 13）。
class FilePanel extends StatefulWidget {
  /// 工作空间 ID
  final String workspaceId;

  /// 所属团队 ID（下载标注 / Todo 面板本地模式读取）
  final String? teamId;

  /// 所属团队显示名（下载列表里标注「来自哪个 team」）；为空时退回 [teamId]。
  final String teamName;

  /// 文件区外部刷新触发（由宿主监听 `WorkspaceArea.files` 递进来；本面板只叠加内部计数）
  final int fileRefreshTrigger;

  const FilePanel({
    super.key,
    required this.workspaceId,
    this.teamId,
    this.teamName = '',
    this.fileRefreshTrigger = 0,
  });

  @override
  State<FilePanel> createState() => _FilePanelState();
}

class _FilePanelState extends State<FilePanel> {
  /// 文件区**内部**刷新计数：本面板自己的动作（上传等）递增，与外部触发相加后交给 FileTree。
  int _fileRefreshTrigger = 0;

  /// 已打开的文件（查看器上方的 tab 条），顺序即 tab 顺序。
  ///
  /// 用户 2026-10-19：「支持多文件同时存在（目前仅支持单文件+二分屏）」。
  /// 一个路径只留一份：再点已开着的就切过去，不会叠出两个同名 tab。
  final List<String> _openFiles = <String>[];

  /// 每个已打开文件的**共享编辑缓冲**：一个文档一份 [EditorBuffer]，窗格只是它的视图
  /// （同文件双开时两个窗格取同一个实例，见 [EditorBuffer]）。
  final Map<String, EditorBuffer> _buffers = <String, EditorBuffer>{};

  /// 非分屏时，每个已打开文件那个查看器的 key：换文件 / 关 tab 前问它「未保存怎么办」。
  final Map<String, GlobalKey<FileViewerState>> _fileKeys =
      <String, GlobalKey<FileViewerState>>{};

  /// tab 条的水平滚动控制器：常显滑块 + 滚轮横滚 + 活动 tab 自动滚入视野。
  final ScrollController _tabScroll = ScrollController();

  /// 每个 tab 的 key：切到远处的 tab 时 `Scrollable.ensureVisible` 用它。
  final Map<String, GlobalKey> _tabKeys = <String, GlobalKey>{};

  /// 分屏时两格的 key（两格都看**当前文件**，共用同一份缓冲）。
  ///
  /// 固定两个实例：换文件时 viewing 的路径变了，[FileViewer] 的 didUpdateWidget 会重载，
  /// 不用重建 key（重建会把展开态 / 滚动位置丢掉）。
  final List<GlobalKey<FileViewerState>> _splitKeys =
      <GlobalKey<FileViewerState>>[
    GlobalKey<FileViewerState>(),
    GlobalKey<FileViewerState>(),
  ];

  /// 当前活动文件（null = 查看器关着，只剩文件树）
  String? _activeFile;

  /// 是否分屏（把当前文件再开一个视图）
  bool _split = false;

  /// 分屏方向（horizontal = 左右）与分隔比例
  Axis _splitAxis = Axis.horizontal;
  double _splitRatio = 0.5;

  /// 分屏时当前聚焦的窗格（0/1）
  int _activePane = 0;

  /// 窗格分隔条宽度（查看器内部两格 + 树/查看器上下分栏共用）
  static const double _paneDividerWidth = 7;

  /// 树与查看器**同屏分栏**时树占的比例（默认 0.3：目录当侧栏、查看器拿大头）。
  ///
  /// 左右分栏下这个比例会随面板宽度伸缩（400px ⇒ 树 200px；1000px ⇒ 树 300px），
  /// 拖过就记在面板状态里；夹取与最小宽度交给 [SplitPanes]。
  double _treeSplitRatio = 0.3;

  /// 同屏分栏每一侧的最小**宽度**（目录这边至少要放得下头部那排动作键与 Tab）
  static const double _treeSplitMinExtent = 200;

  /// 可用**宽度**低于它就降级成"只显示查看器"：再窄下去两侧都不够用（用户 2026-10-04：
  /// 与其把查看器压成一条，不如让它占满，目录用工具条上的按钮随时叫回来）
  static const double _treeSplitDegradeBelow = 400;

  /// 用户是否要显示目录（工具条按钮切换）。**意愿与"这一刻能不能显示"分开**：
  /// 面板太窄时 [SplitPanes] 会降级成只看查看器，但这里不清掉用户的意愿——
  /// 拖宽之后目录自己回来，不用再点一次。
  ///
  /// 用户 2026-12-13：「右栏长度小于半屏时默认收起文件树（可手动打开）」——
  /// "默认"这一层由 [_treeAutoCollapsed] 表达（见下），不写死这个意愿值：
  /// 用户手动点过之后就按他的选择来，拖宽拖窄都不再覆盖他的意愿。
  bool _treeWanted = true;

  /// 用户是否**手动**表达过意愿（点过那颗「收起 / 显示文件树」）。
  ///
  /// 一旦为真，[treeWanted] 的自动判定就不再改它——"默认收起"只作用于**没表态**的
  /// 用户，不能在他点开之后因为窗口窄了又给他收回去。
  bool _treeChoiceExplicit = false;

  /// 最近一次布局给树/查看器区域的可用宽度（只用来把"面板太窄"如实说给用户听）
  double _lastTreeAreaWidth = 0;

  /// 文件树那块的 key。
  ///
  /// 为什么需要它：打开 / 关闭查看器会把这块从「Expanded 的独子」**搬到** SplitPanes
  /// 的上格（或反过来）。没有 GlobalKey 的话元素树会重建——展开的目录、已加载的层、
  /// 选中项全丢（用户每开一个文件树就塌一次）；GlobalKey 让它被"搬"过去而不是重建。
  final GlobalKey _fileTabsKey = GlobalKey(debugLabel: 'file_panel_tabs');

  /// 已打开文件的**已知大小**（相对路径 → 字节数），由树在打开文件时告知。
  ///
  /// 用户 2026-12-13：「打开那一刻」卡 —— 查看器为了拿 size 判断"要不要分段"，
  /// 会先发一次**整份读**；而树列举目录时本来就有 `FileNode.size`。这里把它存下来
  /// 传给查看器，于是"打开那一刻"只需要**一次 100 行的分段请求**。
  ///
  /// 缓存只增不减的量级很小（每个打开过的文件一条），文件名/大小变化由树的刷新覆盖。
  final Map<String, int> _knownSizes = <String, int>{};

  int? _knownSizeOf(String path) => _knownSizes[path];

  /// 是否正显示查看器
  bool get _viewerOpen => _activeFile != null;

  /// 文件树当前所在目录（空 = 根）；「同步到本地」按它限定作用域（M8b）
  String _treePath = '';

  /// 刷新文件树（本面板自己的动作，如上传完成；与外部触发叠加后交给 FileTree）
  void _refreshFileTree() {
    setState(() {
      _fileRefreshTrigger++;
    });
  }

  /// 一键重置工作空间里的 Spec（核心侧先备份 `.bak.<n>` 再写回默认内容）。
  ///
  /// 系统提示词不再走"播种文件"：M5 起提示词源是 `agent.system_prompt`，
  /// 重置 = 清空它（见 [_resetSystemPromptSource]）。
  Future<void> _resetSpec() async {
    final String agentId = widget.teamId ?? '';
    if (agentId.isEmpty) {
      _toast('未选中 agent，无法重置');
      return;
    }
    try {
      await ApiService.resetAgentWorkspace(agentId, target: 'spec');
      if (!mounted) return;
      _toast('已重置 Spec（旧文件已备份为 .bak.<n>）');
      _refreshFileTree();
    } catch (error) {
      if (!mounted) return;
      _toast('重置失败：$error');
    }
  }

  /// 重置 agent 自己的提示词源：清空 `agent.system_prompt`（不再播种
  /// `.self/system_prompt.md`）。已钉住的快照不受影响，下次重建才生效。
  Future<void> _resetSystemPromptSource() async {
    final String agentId = widget.teamId ?? '';
    if (agentId.isEmpty) {
      _toast('未选中 agent，无法重置');
      return;
    }
    try {
      await ApiService.updateAgent(agentId, systemPrompt: '');
      if (!mounted) return;
      _toast('已清空 agent 自己的提示词源（下次快照重建生效）');
    } catch (error) {
      if (!mounted) return;
      _toast('重置失败：$error');
    }
  }

  @override
  void initState() {
    super.initState();
    // 本地模式开关/工作目录变化时重新加载文件列表
    LocalExecutorService.instance.addListener(_onLocalModeChanged);
    // 中栏 Markdown 里点到工作区路径 → 在本窗的 tab 条里打开它
    FileOpenRequest.instance.addListener(_onFileOpenRequested);
    // 面板级命令（插座⑦）：在资源管理器中显示 / 关闭 tab。
    // 查看器自己注册 save/find/replace（只有它知道文档在哪）。
    EditorCommands.instance.register(
      EditorCommand.revealInExplorer,
      _onPanelCommand,
      available: () =>
          _activeFile != null &&
          WorkspacePathService.unavailableReasonSync(
                teamId: widget.teamId ?? '',
                relativePath: _activeFile!,
              ) ==
              null,
    );
    EditorCommands.instance.register(
      EditorCommand.closeTab,
      _onPanelCommand,
      available: () => _activeFile != null,
    );
    // 本窗可能是**因为这次请求才被打开**的（右栏此前没开文件窗）：监听器加得比
    // 广播晚，所以补一次"挂载后认领当前请求"。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _applyFileOpenRequest();
    });
  }

  @override
  void dispose() {
    EditorCommands.instance.unregister(
      EditorCommand.revealInExplorer,
      _onPanelCommand,
    );
    EditorCommands.instance.unregister(
      EditorCommand.closeTab,
      _onPanelCommand,
    );
    FileOpenRequest.instance.removeListener(_onFileOpenRequested);
    LocalExecutorService.instance.removeListener(_onLocalModeChanged);
    // 面板没了 ⇒ 收回它发布的那份"当前文件"（判身份：新面板可能已经先发布了
    // 新文件，这时不能抹掉别人的）。
    ActiveFileStore.instance.clear(
      workspaceId: widget.workspaceId,
      path: _activeFile,
    );
    // 面板没了，手里那些共享缓冲（及其控制器）一起收掉；
    // 同文件双开时两格是同一个实例，去重后再 dispose。
    for (final EditorBuffer buffer in <EditorBuffer>{..._buffers.values}) {
      buffer.dispose();
    }
    _buffers.clear();
    _tabScroll.dispose();
    super.dispose();
  }

  /// 把"此刻打开着哪个文件"发布出去（设置 → 个性化「文件查看自动拉大右栏」要用）。
  ///
  /// 方向是单向的：文件 tab 的真源仍在 [_activeFile]，这里只是广播一份只读副本
  /// （见 [ActiveFileStore]）。**必须在改完状态之后调**：在 build 期间发布会让
  /// 监听方（主页面）在同帧里 setState，那是非法路径。
  void _publishActiveFile() {
    ActiveFileStore.instance.publish(
      workspaceId: widget.workspaceId,
      path: _activeFile,
    );
  }

  /// 本地执行模式状态变化（切换开关/选择工作目录）时刷新文件树。
  ///
  /// 切换执行模式会改变文件面板的数据源（本机目录 / 远端工作空间），
  /// 若不刷新则仍显示上一个数据源的文件列表。
  void _onLocalModeChanged() {
    if (!mounted) return;
    _refreshFileTree();
  }

  /// 文件树里重命名成功：已打开文件（或其后代）的路径**跟着改名**。
  ///
  /// 只换路径字符串：缓冲实例不动（同一份文档换了个名字，不是两份文档），
  /// [FileViewer] 的 didUpdateWidget 会按新路径重新加载。
  void _onTreePathRenamed(String from, String to) {
    bool changed = false;
    for (int i = 0; i < _openFiles.length; i++) {
      final String old = _openFiles[i];
      final String next = workspacePathRemap(old, from, to);
      if (next == old) continue;
      _openFiles[i] = next;
      final EditorBuffer? buffer = _buffers.remove(old);
      if (buffer != null) _buffers[next] = buffer;
      final GlobalKey<FileViewerState>? key = _fileKeys.remove(old);
      if (key != null) _fileKeys[next] = key;
      final GlobalKey? tabKey = _tabKeys.remove(old);
      if (tabKey != null) _tabKeys[next] = tabKey;
      if (_activeFile == old) _activeFile = next;
      changed = true;
    }
    if (!changed || !mounted) return;
    setState(() {});
  }

  /// 文件树里删除了路径：指向它的 tab 一起关掉。
  ///
  /// 不再问"未保存的改动怎么办"——删除前已经确认过一次（那时文件还在，用户选了删），
  /// 删完再弹一次确认只会自相矛盾。缓冲按"还有没有别的 tab 引用"释放。
  void _onTreePathDeleted(String path) {
    final List<String> closing = <String>[
      for (final String p in _openFiles)
        if (workspacePathAtOrUnder(p, path)) p,
    ];
    if (closing.isEmpty) return;
    final List<EditorBuffer> released = <EditorBuffer>[];
    setState(() {
      for (final String p in closing) {
        _openFiles.remove(p);
        final EditorBuffer? buffer = _buffers.remove(p);
        if (buffer != null) released.add(buffer);
        _fileKeys.remove(p);
        _tabKeys.remove(p);
      }
      if (_activeFile == null || !_openFiles.contains(_activeFile)) {
        _activeFile = _openFiles.isEmpty ? null : _openFiles.last;
      }
      if (_openFiles.length < 2) _split = false;
      _activePane = 0;
    });
    _publishActiveFile();
    if (_activeFile != null) _ensureTabVisible(_activeFile!);
    for (final EditorBuffer buffer in released) {
      _releaseBuffer(buffer);
    }
    _toast('文件已删除，查看器已关闭：$path');
  }

  /// 面板级命令的处理（插座⑦）：作用在**当前活动的那个文件**上。
  ///
  /// 无活动文件时两条命令的 `available` 都为假，派发根本到不了这里（见
  /// [EditorCommands.dispatch]）——所以这里不需要再判空，但保留判空是为了**无 tab 时
  /// 按 Ctrl+W 不报错**这条验收要求（分册 C §5）。
  void _onPanelCommand(EditorCommand command) {
    final String? path = _activeFile;
    switch (command) {
      case EditorCommand.revealInExplorer:
        if (path == null) return;
        unawaited(_revealInExplorer(path));
      case EditorCommand.closeTab:
        if (path == null) return;
        unawaited(_closeFile(path));
      case EditorCommand.save:
      case EditorCommand.find:
      case EditorCommand.replace:
        break; // 查看器级命令，注册在 FileViewer
    }
  }

  /// 全局「打开工作区文件」请求到达（中栏 Markdown 里点了路径）。
  void _onFileOpenRequested() {
    if (!mounted) return;
    _applyFileOpenRequest();
  }

  /// 认领并落地当前请求：只认**本窗作用域**的请求，同一条只开一次。
  ///
  /// 作用域不匹配（例如右栏正停在某条产线、而请求来自 Agent 对话）时直接忽略，
  /// 避免把路径开到错误的工作区里。
  void _applyFileOpenRequest() {
    final FileOpenRequest request = FileOpenRequest.instance;
    if (request.path.isEmpty) return;
    if (request.workspaceId != widget.workspaceId) return;
    if (!request.claim(request.revision)) return;
    final String path = request.path;
    final int line = request.line;
    final String needle = request.needle;
    final bool selectLine = request.selectLine;
    _openFile(path);
    if (line > 0 || needle.isNotEmpty) {
      _revealLineWhenReady(path, line, select: selectLine, needle: needle);
    }
  }

  /// 打开后把视图**定位到第 [line] 行**（工具行 / 详情页「打开 <文件名>」的要求）。
  ///
  /// 为什么要等一帧：[_openFile] 只是 setState 出一个新 tab，查看器要到下一帧才挂载
  /// （而且它自己还在异步加载文件内容——加载没完就没有滚动范围可跳，见
  /// [FileViewerState.revealLine]，那里会把行号 / 锚点记下来等加载完）。
  void _revealLineWhenReady(
    String path,
    int line, {
    required bool select,
    required String needle,
  }) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final FileViewerState? state =
          path == _activeFile ? _activePaneState : null;
      if (state == null) return;
      unawaited(state.revealLine(line, select: select, needle: needle));
    });
  }

  /// 打开文件：已开着就切过去，否则加一个 tab 并切过去（别的文件一个字都不丢）。
  ///
  /// 与旧实现的关键差别：换文件**不再问"未保存的改动怎么办"**——旧实现是把窗格里的
  /// 文件顶掉，那才有丢改动的风险；现在是"再多开一个选项卡"，上一个文件的缓冲还挂在
  /// [_buffers] 里。只有**关掉一个 tab** 才需要问（见 [_closeFile]）。
  void _openFile(String path) {
    final bool isNew = !_openFiles.contains(path);
    setState(() {
      if (isNew) {
        _openFiles.add(path);
        _buffers[path] = EditorBuffer();
        _fileKeys[path] = GlobalKey<FileViewerState>();
      }
      _activeFile = path;
      _activePane = 0;
    });
    _publishActiveFile();
    _ensureTabVisible(path);
    _revealInTree(path);
  }

  /// 让左栏树展开到 [path] 并选中它（插座⑥，见 lib/README.md 不变量 16⑫）。
  ///
  /// 从**树里**点开文件时这一发是幂等的：树本来就已经展开到那一行、也已经是选中态
  /// （`_handleRowTap` 先选中再回调），所以多一次广播只产生"已经是这样"的结果。
  /// 一致性优先于省一次广播——不然这里就要长出一个"这次是谁打开的"的入参，
  /// 而调用方有四五处（树、中栏路径、tab 菜单、FileOpenRequest）。
  ///
  /// **不在这里判断"树可不可见"**：面板太窄时树本来就没显示（`_treeSplitDegradeBelow`），
  /// 悄悄把它拉出来会挤掉查看器（主索引 D5 的拍板）。树没挂载 ⇒ 没有监听者 ⇒ 广播自然落空。
  void _revealInTree(String path) {
    FileTreeReveal.instance.request(workspaceId: widget.workspaceId, path: path);
  }

  /// 某个文件此刻**挂载着**的查看器 state（分屏时取第一格；非活动文件没挂载）。
  FileViewerState? _mountedStateFor(String path) {
    if (path != _activeFile) return null;
    if (_split) return _splitKeys[0].currentState;
    return _fileKeys[path]?.currentState;
  }

  /// 活动窗格里挂载着的查看器 state（tab 右键菜单的预览/源码、复制、重新加载
  /// 落在用户正看着的那一格；非活动文件没挂载查看器，没有这些动作）。
  FileViewerState? get _activePaneState {
    if (_activeFile == null) return null;
    if (_split) return _splitKeys[_activePane.clamp(0, 1)].currentState;
    return _fileKeys[_activeFile]?.currentState;
  }

  /// 离开某个文件前把未保存内容处理掉（true = 可以离开）。
  ///
  /// 非活动文件没挂载查看器 ⇒ 未保存内容只留在它的缓冲里、不会因为切 tab 丢
  /// （切走时 [FileViewer] 的 dispose 若开了失焦保存已经补写过），这里直接放行。
  Future<bool> _confirmLeavePath(String path) async {
    final FileViewerState? state = _mountedStateFor(path);
    if (state == null) return true;
    return state.confirmLeave();
  }

  /// 关掉一个文件的 tab（未保存的内容按设置自动保存或问一次）。返回是否真的关掉了。
  Future<bool> _closeFile(String path) async {
    final int index = _openFiles.indexOf(path);
    if (index < 0) return true;
    if (!await _confirmLeavePath(path)) return false;
    if (!mounted) return false;
    final EditorBuffer? buffer = _buffers.remove(path);
    setState(() {
      _openFiles.removeAt(index);
      _fileKeys.remove(path);
      _tabKeys.remove(path);
      if (_activeFile == path) {
        _activeFile = _openFiles.isEmpty
            ? null
            : _openFiles[index.clamp(0, _openFiles.length - 1)];
      }
      if (_openFiles.length < 2) _split = false;
      _activePane = 0;
    });
    _publishActiveFile();
    if (_activeFile != null) _ensureTabVisible(_activeFile!);
    if (buffer != null) _releaseBuffer(buffer);
    return true;
  }

  /// 没有 tab 再引用这份缓冲了就释放它（控制器随 dispose 一起收掉）。
  ///
  /// 下一帧再释放：本帧刚被换掉的 TextField 还在拿它换 controller。
  /// **同文件双开时先关掉的那个视图不能把另一个视图正在用的控制器 dispose 掉**，
  /// 所以这里按实例判断"还有没有引用"。
  void _releaseBuffer(EditorBuffer buffer) {
    for (final EditorBuffer other in _buffers.values) {
      if (identical(other, buffer)) return;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) => buffer.dispose());
  }

  /// 分屏：把当前文件再开一个视图（两侧共享**同一份**缓冲，见 [EditorBuffer]）
  void _splitViewer() {
    if (_split || _activeFile == null) return;
    setState(() {
      _split = true;
      _activePane = 1;
    });
  }

  /// 关掉分屏的第二个视图（回到单视图）；两侧是同一份缓冲，不用问未保存。
  void _unsplitViewer() {
    if (!_split) return;
    setState(() {
      _split = false;
      _activePane = 0;
    });
  }

  /// 关闭整个查看器：每个打开的**文件**都要先处理未保存的改动，任何一个取消就整体不关。
  ///
  /// 逐个来：非活动文件先切过去把它的查看器挂起来，[FileViewer.confirmLeave] 才有得问。
  Future<void> _closeViewer() async {
    while (_openFiles.isNotEmpty) {
      final String path = _openFiles.contains(_activeFile)
          ? _activeFile!
          : _openFiles.first;
      if (_activeFile != path) {
        setState(() => _activeFile = path);
        await WidgetsBinding.instance.endOfFrame;
        if (!mounted) return;
      }
      if (!await _closeFile(path)) return;
    }
    final List<EditorBuffer> closing = _buffers.values.toList(growable: false);
    setState(() {
      _openFiles.clear();
      _buffers.clear();
      _fileKeys.clear();
      _activeFile = null;
      _split = false;
      _activePane = 0;
    });
    for (final EditorBuffer buffer in closing) {
      _releaseBuffer(buffer);
    }
  }

  /// 当前文件的查看器是否在分屏里（两侧共享同一份缓冲 ⇒ 提示用户）
  bool get _isDuplicateView => _split && _activeFile != null;

  /// 处理文件/文件夹下载（M8c/M8d）
  ///
  /// - 文件：选保存目录后**流式**写盘，任务交给 [DownloadCenter] 在左栏「下载」
  ///   里展示进度（后台进行，不阻塞界面）；
  /// - 文件夹：核心先打成 tar.gz 再交给系统保存对话框（受核心打包上限约束）。
  Future<void> _handleDownload(String path, bool isDirectory) async {
    if (isMobile) {
      _toast('移动端暂不支持保存到本地文件系统，请到桌面端下载');
      return;
    }
    final String name = path.isEmpty ? 'workspace' : path.split('/').last;
    if (isDirectory) {
      final DownloadTask task = DownloadCenter.instance.begin(
        kind: DownloadKind.folder,
        name: '$name.tar.gz',
        sourceTeam: widget.teamName,
        sourceTeamId: widget.teamId ?? '',
      );
      try {
        _toast('正在打包 $name ...');
        final Uint8List bytes = await ApiService.downloadFolder(
          widget.workspaceId,
          path,
          teamId: widget.teamId ?? '',
        );
        final Uri? savedUri = await FilePicker.saveFile(
          dialogTitle: '保存文件夹',
          fileName: '$name.tar.gz',
          bytes: bytes,
        );
        if (!mounted) return;
        if (savedUri == null) {
          DownloadCenter.instance.cancel(task);
          return;
        }
        DownloadCenter.instance.complete(
          task,
          localPath: _uriToPath(savedUri),
          totalBytes: bytes.length,
        );
        _toast('已保存：${_uriBaseName(savedUri)}');
      } on Exception catch (e) {
        final String msg = e.toString().replaceFirst('Exception: ', '');
        DownloadCenter.instance.fail(task, msg);
        _toast('下载失败：$msg');
      }
      return;
    }

    final String? dirPath = await FilePicker.getDirectoryPath(
      dialogTitle: '选择保存目录',
    );
    if (dirPath == null || dirPath.isEmpty) return;
    if (!mounted) return;
    final String savePath = '$dirPath${Platform.pathSeparator}$name';
    unawaited(
      DownloadCenter.instance.startFileDownload(
        workspaceId: widget.workspaceId,
        path: path,
        savePath: savePath,
        name: name,
        sourceTeam: widget.teamName,
        sourceTeamId: widget.teamId ?? '',
        teamId: widget.teamId ?? '',
      ),
    );
    _toast('已加入下载列表：$name');
  }

  /// file_picker 返回的 Uri → 本地路径（非 file 协议时给原样字符串）。
  static String _uriToPath(Uri uri) =>
      uri.scheme == 'file' ? uri.toFilePath() : uri.toString();

  static String _uriBaseName(Uri uri) {
    final String path = _uriToPath(uri);
    return path.split(Platform.pathSeparator).last;
  }

  /// 统一的轻量提示（右下角 Toast，见 [AppToast]）。
  void _toast(String message) =>
      AppToast.auto(context, message, duration: const Duration(seconds: 2));

  @override
  Widget build(BuildContext context) {
    // 本控件就是「文件」窗口的身体：只有一块文件区（文件树 + 多文件查看器）。
    // 顶层没有 Tab 栏——窗口 chip、关闭、折叠都在宿主 [RightPanelHost] 的顶栏里；
    // Git 历史 / Todo 已于 2026-10-19 移出本窗，各归独立窗口。
    //
    // 键位挂在这一层（插座⑦）：面板里所有编辑器命令只有一个派发点，
    // 键位表在 `services/editor_commands.dart`（改键位改那一处）。
    // 为什么不是每个 widget 各挂一份 `CallbackShortcuts`：那样"菜单能点、快捷键没
    // 反应"迟早出现（本仓已经吃过一次，见不变量 41）。
    return CallbackShortcuts(
      bindings: editorShortcutBindings(),
      child: Focus(
        canRequestFocus: false,
        skipTraversal: true,
        includeSemantics: false,
        child: Container(
          color: Theme.of(context).scaffoldBackgroundColor,
          child: _buildFileSection(),
        ),
      ),
    );
  }

  /// 查看器上方那条：文件 tab 条 + 视图动作（不再有横贯面板的顶栏）。
  ///
  /// IDE 口径（用户 2026-11-10）：tab 属于**编辑器组**，只贴在查看器上方，
  /// 不横跨左侧目录树；工作空间动作挂到目录树头部，视图动作留在这里。
  ///
  /// 「目录」这颗键（用户 2026-10-04）：目录在左时一键收起、收起后一键叫回来；
  /// 面板窄到放不下并排两栏时，这里**如实写出原因**（而不是让用户对着一个看起来
  /// 没反应的按钮猜）。
  Widget _buildViewerTabBar(ColorScheme cs) {
    final bool twoPanes = _split;
    // 树这一刻到底显示没有（与 `_buildFileSection` 同一判据，图标/提示跟着它走）
    final bool treeShown = _treeShouldShow(MediaQuery.sizeOf(context).width);
    return SizedBox(
      height: 28,
      child: Row(
        children: <Widget>[
          Expanded(child: _buildFileTabStrip()),
          // 目录在左但**这一刻显示不出来**（面板太窄被 SplitPanes 降级）：如实说原因。
          if (_treeWanted && _treeAreaTooNarrow)
            Flexible(
              child: Padding(
                padding: const EdgeInsets.only(left: 6),
                child: Text(
                  '面板太窄 · 目录已收起（拖宽右栏恢复）',
                  key: const ValueKey<String>('tree-too-narrow-hint'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant),
                ),
              ),
            ),
          // 视图动作：目录收放 / 分屏 / 关闭查看器。
          _toolbarAction(
            // 目录在左：收起 = 箭头朝左、显示 = 箭头朝右（`left_panel_*` 这套图标
            // 在当前的 Flutter 版本里不存在，别用）
            icon: treeShown
                ? Icons.keyboard_double_arrow_left
                : Icons.keyboard_double_arrow_right,
            tooltip: treeShown ? '收起文件树（查看器占满）' : '显示文件树（目录在左）',
            color: cs.onSurfaceVariant,
            onPressed: () {
              setState(() {
                // 用户一表态就**锁定**他的选择：之后窗口再窄也不自动给他收回去
                // （"默认收起"只作用于没表态的用户）。
                _treeChoiceExplicit = true;
                _treeWanted = !treeShown;
              });
            },
          ),
          if (twoPanes)
            _toolbarAction(
              icon: _splitAxis == Axis.horizontal
                  ? Icons.splitscreen_outlined
                  : Icons.view_agenda_outlined,
              tooltip: _splitAxis == Axis.horizontal ? '切成上下分屏' : '切成左右分屏',
              color: cs.onSurfaceVariant,
              onPressed: () {
                setState(() {
                  _splitAxis = _splitAxis == Axis.horizontal
                      ? Axis.vertical
                      : Axis.horizontal;
                });
              },
            ),
          if (!twoPanes)
            _toolbarAction(
              icon: Icons.vertical_split_outlined,
              tooltip: '分屏：同一个文件再开一个窗格（两侧共享同一份缓冲）',
              color: cs.onSurfaceVariant,
              onPressed: _splitViewer,
            ),
          if (twoPanes)
            _toolbarAction(
              icon: Icons.close_fullscreen,
              tooltip: '关闭当前窗格',
              color: cs.onSurfaceVariant,
              onPressed: _unsplitViewer,
            ),
          _toolbarAction(
            icon: Icons.close,
            tooltip: '关闭查看器',
            color: cs.onSurfaceVariant,
            onPressed: () => unawaited(_closeViewer()),
          ),
        ],
      ),
    );
  }

  /// 工作空间动作挂到目录树头部（IDE 的「资源管理器 ···」位置），
  /// 不再单独占一条横贯面板的顶栏。
  List<Widget> _workspaceActions() {
    return <Widget>[
      // 固定 22×22：IconButton 的默认 tap target 会撑到 40+，把目录头撑高/撑宽。
      SizedBox(
        width: 22,
        height: 22,
        child: IconButton(
          tooltip: '重置自己的提示词源（清空 agent.system_prompt）',
          visualDensity: VisualDensity.compact,
          padding: EdgeInsets.zero,
          icon: const Icon(Icons.assignment_return_outlined, size: 16),
          onPressed: _resetSystemPromptSource,
        ),
      ),
      SizedBox(
        width: 22,
        height: 22,
        child: IconButton(
          tooltip: '重置 Spec（备份 .bak.<n>）',
          visualDensity: VisualDensity.compact,
          padding: EdgeInsets.zero,
          icon: const Icon(Icons.rule_folder_outlined, size: 16),
          onPressed: _resetSpec,
        ),
      ),
      // 同步按钮自带菜单，压到与头部图标同高，别把目录头撑高。
      SizedBox(
        width: 22,
        height: 22,
        child: FileSyncButton(
          workspaceId: widget.workspaceId,
          teamId: widget.teamId ?? '',
          currentPath: _treePath,
          onUploaded: _refreshFileTree,
        ),
      ),
    ];
  }

  /// 面板太窄、目录**这一刻**显示不出来（[SplitPanes] 会把并排两栏降级成只显示查看器）。
  ///
  /// 判据与 [SplitPanes] 逐字对齐：可用宽度 = 面板宽度 − 分隔条宽度。
  bool get _treeAreaTooNarrow =>
      _lastTreeAreaWidth > 0 &&
      (_lastTreeAreaWidth - _paneDividerWidth) < _treeSplitDegradeBelow;

  /// 「右栏宽度 < 窗口宽度的一半」⇒ 默认收起文件树（用户 2026-12-13）。
  ///
  /// 为什么用**窗口宽度的一半**而不是右栏自己的像素阈值：三栏布局里右栏可拖宽，
  /// 同一个 900px 右栏在 1600 窗口里很宽、在 2400 窗口里只占一小条。按窗口比例判
  /// 才符合用户的直觉（"这么窄的一块地方，别再塞两栏了"）。
  ///
  /// [windowWidth] <= 0（还没量到）时视为"宽"，即**不**自动收起——宁可先显示，
  /// 也不要因为一次没量到就把树藏掉。
  bool _treeAutoCollapsedFor(double windowWidth) {
    if (windowWidth <= 0) return false;
    if (_lastTreeAreaWidth <= 0) return false;
    return _lastTreeAreaWidth < windowWidth / 2;
  }

  /// 这一刻树到底该不该显示：用户表过态就听他的，没表过态按窗口比例自动判。
  bool _treeShouldShow(double windowWidth) {
    if (_treeChoiceExplicit) return _treeWanted;
    return !_treeAutoCollapsedFor(windowWidth);
  }

  /// 工具条上的紧凑图标键：默认 IconButton 是 48×48，五颗键在 240px 的面板里会溢出
  /// （黄条警告）；这里与文件树头部同一种口径（22×22、内边距 2）。
  Widget _toolbarAction({
    required IconData icon,
    required String tooltip,
    required VoidCallback onPressed,
    Color? color,
  }) => IconButton(
    icon: Icon(icon, size: 16),
    tooltip: tooltip,
    color: color,
    visualDensity: VisualDensity.compact,
    padding: const EdgeInsets.all(2),
    constraints: const BoxConstraints(minWidth: 22, minHeight: 22),
    onPressed: onPressed,
  );

  /// 已打开文件的 tab 条：一个文件一个选项卡（点 = 切过去，× = 关掉）。
  ///
  /// 用户 2026-10-19：「支持多文件同时存在（目前仅支持单文件+二分屏）」——
  /// 这一排 tab 就是"同时开着"的可见形态（与 VS Code 同一套心智）；一个文档一份
  /// 缓冲，切 tab 不丢改动，只有**关闭 tab** 才问未保存。
  ///
  /// 这条只占**查看器那一格**的宽度（IDE 口径）；tab 装不下时底部常显滑块，
  /// 滚轮落在上面也能横向翻。
  Widget _buildFileTabStrip() {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return Listener(
      // 桌面端滚轮是竖直的：落在 tab 条上时转成横向滚动。
      onPointerSignal: _onTabPointerSignal,
      child: Scrollbar(
        key: const ValueKey<String>('file-tab-scrollbar'),
        controller: _tabScroll,
        // tab 多到装不下时，底部常显滑块——否则用户不知道右边还有 tab。
        thumbVisibility: true,
        scrollbarOrientation: ScrollbarOrientation.bottom,
        thickness: 4,
        radius: Radius.circular(AppRadius.pill),
        child: SingleChildScrollView(
          controller: _tabScroll,
          scrollDirection: Axis.horizontal,
          child: Row(
            children: <Widget>[
              for (final String path in _openFiles)
                KeyedSubtree(
                  key: _tabKeyFor(path),
                  child: _buildFileTab(cs, path),
                ),
            ],
          ),
        ),
      ),
    );
  }

  GlobalKey _tabKeyFor(String path) => _tabKeys.putIfAbsent(
        path,
        () => GlobalKey(debugLabel: 'file_panel_tab_$path'),
      );

  /// 一个文件 tab：图标 + 文件名 + 未保存圆点 + 关闭；**右键**弹菜单——旧头部的
  /// 文件级动作（预览/源码、复制、下载、重新加载、关闭）都收在这里。
  ///
  /// 视觉**对标标准代码编辑器**（用户 2026-10-19）：扁平**矩形**（不再是圆角胶囊）、
  /// 活动 tab 顶部一条 2px 主色细条 + 用正文底色连成一片、非活动 tab 融进顶栏底色、
  /// 相邻 tab 之间一条竖直分隔线。整块铺满顶栏高度（32）。
  Widget _buildFileTab(ColorScheme cs, String path) {
    final bool active = path == _activeFile;
    final String name = path.isEmpty ? '未知文件' : path.split('/').last;
    final EditorBuffer buffer = _buffers[path]!; // tab 开着 ⇔ 缓冲一定在
    final Color divider = Theme.of(context).dividerColor;
    final Color editorBg = Theme.of(context).scaffoldBackgroundColor;
    return Material(
      color: active ? editorBg : Colors.transparent,
      child: InkWell(
        key: ValueKey<String>('file-tab-$path'),
        onTap: () => _activateFile(path),
        onSecondaryTapUp: (TapUpDetails details) =>
            unawaited(_showTabMenu(path, details.globalPosition)),
        child: Container(
          height: 28,
          decoration: BoxDecoration(
            border: Border(
              // 活动 tab 顶部那条主色细条（VS Code 口径：活动文档一眼可辨）
              top: BorderSide(
                color: active ? cs.primary : Colors.transparent,
                width: 2,
              ),
              // tab 之间的竖直分隔线：非活动 tab 画，活动 tab 不画（与内容连成一片）
              right: BorderSide(
                color: active ? Colors.transparent : divider,
                width: 1,
              ),
            ),
          ),
          padding: const EdgeInsets.only(left: 10, right: 2),
          // 缓冲一变（打字 / 保存）就重建 tab：未保存的圆点要实时亮 / 熄
          child: ListenableBuilder(
            listenable: buffer,
            builder: (BuildContext context, Widget? _) => Row(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Icon(
                  Icons.description_outlined,
                  size: 13,
                  color: active ? cs.primary : cs.onSurfaceVariant,
                ),
                const SizedBox(width: 4),
                Text(
                  name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12,
                    color: active ? cs.onSurface : cs.onSurfaceVariant,
                  ),
                ),
                // 未保存的改动：tab 上一颗小圆点（旧头部的状态行随头部一起去掉了）
                if (buffer.dirty) ...<Widget>[
                  const SizedBox(width: 3),
                  Icon(
                    Icons.fiber_manual_record,
                    size: 8,
                    color: cs.primary,
                  ),
                ],
                const SizedBox(width: 2),
                InkWell(
                  key: ValueKey<String>('file-tab-close-$path'),
                  borderRadius: BorderRadius.circular(AppRadius.xs),
                  onTap: () => unawaited(_closeFile(path)),
                  child: Padding(
                    padding: const EdgeInsets.all(3),
                    child: Icon(
                      Icons.close,
                      size: 12,
                      color: cs.onSurfaceVariant,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// 切到某个已打开的文件（不丢别的文件，也不必问未保存——缓冲还在）
  ///
  /// **左键点 tab = 把树重新定位到它**（用户 2026-12-13：「左键单击一次文件 tab 时
  /// 目录树重新移到对应文件处——用户可能在看别的路径时移开了」）。这一发**在提前
  /// 返回之前**：点**已经是活动的**那个 tab 同样要把树叫回来（这正是最容易踩的场景
  /// ——用户在树里逛到别处，回头点一下当前 tab 想回到它所在位置）。若把广播放在
  /// 提前返回之后，那一次点击就成了"点了没反应"。
  ///
  /// 与 [_openFile] 的那一发是**两条路**：那边是"打开 / 切换文件"，这边是"把树的
  /// 视线拉回来"，语义不同但落点相同（都是 [_revealInTree]）。
  void _activateFile(String path) {
    _revealInTree(path);
    if (_activeFile == path) return;
    setState(() {
      _activeFile = path;
      _activePane = 0;
    });
    _ensureTabVisible(path);
  }

  /// 把某个 tab 滚进视野（tab 多到超出面板宽度时，点树里的文件也能看到它）。
  void _ensureTabVisible(String path) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final BuildContext? context = _tabKeys[path]?.currentContext;
      if (context == null) return;
      // 直接跳到位：tab 切换是高频动作，不要额外动画抢注意力，
      // 也让"打开远处文件后 tab 立刻可见"在测试里可断言。
      Scrollable.ensureVisible(
        context,
        alignment: 0.5,
        duration: Duration.zero,
      );
    });
  }

  /// 鼠标滚轮落在 tab 条上：竖直增量转成横向滚动（与右栏 chip 行同口径）。
  void _onTabPointerSignal(PointerSignalEvent event) {
    if (event is! PointerScrollEvent) return;
    if (!_tabScroll.hasClients) return;
    final double delta =
        event.scrollDelta.dy != 0 ? event.scrollDelta.dy : event.scrollDelta.dx;
    if (delta == 0) return;
    final double next = (_tabScroll.offset + delta)
        .clamp(0.0, _tabScroll.position.maxScrollExtent);
    if (next == _tabScroll.offset) return;
    _tabScroll.jumpTo(next);
  }

  /// tab 右键菜单：旧头部退场后，文件级动作的入口（用户 2026-10-19：
  /// 「相应功能右键标签」）。
  ///
  /// 预览/源码、复制、重新加载、保存要落在**挂载着的查看器 state** 上，只对活动
  /// 文件给（非活动文件没挂载查看器）；下载与关闭对任何 tab 都可用。
  ///
  /// **四组排布**（用户 2026-12-07 拍板，口径见分册 C §1.1）：
  /// ① 编辑（保存 / 切预览源码）② 内容（复制内容 / 复制路径 / 复制相对路径）
  /// ③ 磁盘（在资源管理器中显示 / 重新加载）④ 其它（下载 / 关闭）。
  ///
  /// 「保存」只在**有未保存改动**时出现（不是缺项，见分册 C §1.1 的说明）；
  /// 「在文件资源管理器中显示」在算不出绝对路径时**置灰 + 说明原因**，不整条隐藏。
  ///
  /// 分组顺序与树右键菜单同源（都由 [TreeMenuEntry] 表达），
  /// 两处的条目顺序不会各写一遍。
  Future<void> _showTabMenu(String path, Offset position) async {
    final FileViewerState? state =
        path == _activeFile ? _activePaneState : null;
    // 只有文件（不是目录）才有"定位 / 复制"的意义；tab 里只会有文件
    final String? revealReason = WorkspacePathService.unavailableReasonSync(
      teamId: widget.teamId ?? '',
      relativePath: path,
    );
    if (!mounted) return;

    final String? action = await showContextMenu<String>(
      context: context,
      globalPosition: position,
      entries: <TreeMenuEntry<String>>[
        // ① 编辑
        if (state != null && state.isDirty)
          const TreeMenuEntry<String>.item(
            'save',
            label: '保存',
            icon: Icons.save_outlined,
            shortcut: 'Ctrl+S',
          ),
        if (state != null && state.canTogglePreview)
          TreeMenuEntry<String>.item(
            'toggle',
            label: state.showingPreview ? '切到源码' : '切到预览',
            icon: Icons.code,
          ),
        // ② 内容
        if (state != null && state.canTogglePreview ||
            state != null && state.canCopyContent)
          const TreeMenuEntry<String>.divider(),
        if (state != null && state.canCopyContent)
          const TreeMenuEntry<String>.item(
            'copy',
            label: '复制内容',
            icon: Icons.content_copy,
          ),
        // 拍板：Copy Path = 绝对路径（算不出时置灰并说明原因）
        TreeMenuEntry<String>.item(
          'copy_path',
          label: '复制路径',
          icon: Icons.link,
          enabled: revealReason == null,
        ),
        const TreeMenuEntry<String>.item(
          'copy_relative',
          label: '复制相对路径',
          icon: Icons.insert_drive_file_outlined,
        ),
        // ③ 磁盘
        const TreeMenuEntry<String>.divider(),
        TreeMenuEntry<String>.item(
          'reveal',
          label: '在文件资源管理器中显示',
          icon: Icons.folder_open_outlined,
          shortcut: 'Ctrl+O',
          enabled: revealReason == null,
        ),
        if (state != null && state.canReload)
          const TreeMenuEntry<String>.item(
            'reload',
            label: '重新加载（放弃未保存的改动）',
            icon: Icons.refresh,
          ),
        // 「在树中定位」：树是本窗左侧那一格，同属这一个面板（不跨面板，所以不做置灰判定——
        // 面板太窄时树会被收起，这条点下去只是"没显示出来"，不是"这文件不能定位"）。
        const TreeMenuEntry<String>.item(
          'reveal_in_tree',
          label: '在树中定位',
          icon: Icons.account_tree_outlined,
        ),
        // ④ 其它
        const TreeMenuEntry<String>.divider(),
        const TreeMenuEntry<String>.item(
          'download',
          label: '下载',
          icon: Icons.download,
        ),
        const TreeMenuEntry<String>.item(
          'close',
          label: '关闭',
          icon: Icons.close,
          shortcut: 'Ctrl+W',
        ),
      ],
    );
    if (action == null || !mounted) return;
    switch (action) {
      case 'save':
        unawaited(state!.saveIfDirty());
      case 'toggle':
        state!.togglePreview();
      case 'copy':
        unawaited(state!.copyContent());
      case 'copy_path':
        unawaited(_copyAbsolutePath(path));
      case 'copy_relative':
        unawaited(_copyRelativePath(path));
      case 'reveal':
        unawaited(_revealInExplorer(path));
      case 'reload':
        unawaited(state!.reloadFromDisk());
      case 'reveal_in_tree':
        _revealInTree(path);
      case 'download':
        unawaited(_handleDownload(path, false));
      case 'close':
        unawaited(_closeFile(path));
    }
  }

  /// 复制**绝对路径**（VS Code 的 Copy Path 口径）。算不出时如实说原因。
  Future<void> _copyAbsolutePath(String path) async {
    final ({String? path, String? reason}) absolute =
        await WorkspacePathService.absolutePath(
          teamId: widget.teamId ?? '',
          relativePath: path,
        );
    if (!mounted) return;
    final String? resolved = absolute.path;
    if (resolved == null) {
      _toast(absolute.reason ?? '算不出绝对路径');
      return;
    }
    final String? error = await WorkspacePathService.copyPath(
      teamId: widget.teamId ?? '',
      relativePath: path,
    );
    if (!mounted) return;
    _toast(error ?? '已复制路径：$resolved');
  }

  /// 复制**工作区相对路径**（VS Code 的 Copy Relative Path 口径）
  Future<void> _copyRelativePath(String path) async {
    final String? error = await WorkspacePathService.copyRelativePath(path);
    if (!mounted) return;
    _toast(
      error ?? '已复制相对路径：${workspacePathNormalize(path)}',
    );
  }

  /// 在系统文件管理器里**打开所在文件夹并选中该文件**（用户 2026-12-07 拍板）
  Future<void> _revealInExplorer(String path) async {
    final String? error = await WorkspacePathService.revealInExplorer(
      teamId: widget.teamId ?? '',
      relativePath: path,
    );
    if (!mounted || error == null) return;
    _toast(error);
  }

  /// 窗格区：单视图铺满；分屏（同一个文件两个视图）交给 [SplitPanes]
  /// （方向 / 比例 / 太窄降级都在那里，可单测）
  Widget _buildPanes() {
    final String? path = _activeFile;
    if (path == null) return const SizedBox.shrink();
    if (!_split) return _buildPaneFor(path, _fileKeys[path], 0);
    final int active = _activePane.clamp(0, 1);
    return SplitPanes(
      axis: _splitAxis,
      ratio: _splitRatio,
      dividerWidth: _paneDividerWidth,
      onRatioChanged: (double next) {
        setState(() {
          _splitRatio = next;
        });
      },
      first: _buildPaneFor(path, _splitKeys[0], 0),
      second: _buildPaneFor(path, _splitKeys[1], 1),
      degraded: _buildPaneFor(path, _splitKeys[active], active),
    );
  }

  /// 单个窗格：点它成为活动窗格；分屏时两侧共享同一份缓冲（只提示，不锁只读）
  Widget _buildPaneFor(
    String path,
    GlobalKey<FileViewerState>? key,
    int index,
  ) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    final bool active = index == _activePane;
    final Widget viewer = FileViewer(
      key: key,
      workspaceId: widget.workspaceId,
      teamId: widget.teamId,
      teamName: widget.teamName,
      filePath: path,
      // 同一个文件的另一个视图共用这一份缓冲：就地编辑即同步（见 EditorBuffer）
      buffer: _buffers[path],
      paneNotice: _isDuplicateView ? _sharedBufferNotice : '',
      // **已知大小**：文件树列举时就有它，传下去让查看器省掉"为拿 size 先读整份"
      // 的那次请求（用户 2026-12-13：「打开那一刻」卡）。
      knownSize: _knownSizeOf(path),
    );
    if (!_split) return viewer;
    return Stack(
      children: <Widget>[
        Listener(
          onPointerDown: (_) {
            if (_activePane != index) {
              setState(() {
                _activePane = index;
              });
            }
          },
          child: viewer,
        ),
        // 活动窗格的描边：一眼看出保存键与文件树点击会落到哪个窗格
        Positioned.fill(
          child: IgnorePointer(
            child: Container(
              decoration: BoxDecoration(
                border: Border.all(
                  color: active
                      ? cs.primary.withValues(alpha: 0.7)
                      : Colors.transparent,
                  width: 1,
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }

  /// 文件分区：顶部**单行**（tab 条 / 标题 + 各类动作）+ 内容
  ///
  /// 内容区两种形态：没打开文件 = 文件树独占；打开文件 = 左右分栏（目录在左、查看器在右）。
  Widget _buildFileSection() {
    // IDE 口径（用户 2026-11-10）：tab 只贴在查看器上方，目录树保留自己的头部；
    // 不再有横跨整块面板的 tab / 工具条。
    final double windowWidth = MediaQuery.sizeOf(context).width;
    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints constraints) {
        _lastTreeAreaWidth = constraints.maxWidth;
        if (!_viewerOpen) return _buildFileTree();
        final Widget viewer = _buildViewerArea();
        // 用户 2026-12-13：右栏 < 窗口一半 ⇒ 默认收起（用户表过态就听他的）。
        //
        // **收起不等于销毁**：树用 [Offstage] 留在元素树上（放在 Stack 底层），
        // 所以展开的目录、已加载清单、选中项、滚动位置**原样保留**，
        // 再点开就是刚才那个样子（用户 2026-12-13 的第二条要求）。
        // 早先是 `if (!_treeWanted) return viewer;`——直接不建，状态全丢。
        final bool treeVisible = _treeShouldShow(windowWidth);
        final Widget treePane = Offstage(
          offstage: !treeVisible,
          child: TickerMode(
            enabled: treeVisible,
            child: _buildFileTree(),
          ),
        );
        final Widget viewerOnly = Stack(
          children: <Widget>[
            // 树留在底层（不可见、不参与布局、不跑动画，但 State 与滚动位置都在）
            Positioned.fill(child: treePane),
            Positioned.fill(child: viewer),
          ],
        );
        if (!treeVisible) return viewerOnly;
        // 为什么左右而不是上下（2026-10-04）：上下分栏把查看器压扁（代码按行看，
        // 高度比宽度更吃紧）；目录当左侧栏也更接近 VS Code。
        // 面板太窄（< [_treeSplitDegradeBelow]）时按 [SplitPanes] 的既有口径降级成
        // **只显示查看器**——查看器 tab 条上写着原因，拖宽右栏目录自己回来。
        return SplitPanes(
          axis: Axis.horizontal,
          ratio: _treeSplitRatio,
          minExtent: _treeSplitMinExtent,
          degradeBelow: _treeSplitDegradeBelow,
          dividerWidth: _paneDividerWidth,
          onRatioChanged: (double next) {
            setState(() {
              _treeSplitRatio = next;
            });
          },
          first: _buildFileTree(),
          second: viewer,
          degraded: viewer,
        );
      },
    );
  }

  /// 查看器一格：tab 条 + 分隔线 + 窗格。
  Widget _buildViewerArea() {
    return Column(
      children: <Widget>[
        _buildViewerTabBar(Theme.of(context).colorScheme),
        Divider(height: 1, thickness: 1, color: Theme.of(context).dividerColor),
        Expanded(child: _buildPanes()),
      ],
    );
  }

  /// 文件树那一格（原先文件子 Tab 的第一页）。
  ///
  /// 外面套 [KeyedSubtree] + [_fileTabsKey]：开 / 关查看器时这块会被搬进 / 搬出分栏，
  /// 有 key 才不会被重建（展开状态、选中项、已加载的目录都留着）。
  Widget _buildFileTree() {
    return KeyedSubtree(
      key: _fileTabsKey,
      child: FileTree(
        workspaceId: widget.workspaceId,
        teamId: widget.teamId,
        trailingActions: _workspaceActions(),
        refreshTrigger: _fileRefreshTrigger + widget.fileRefreshTrigger,
        onDownload: _handleDownload,
        onPathChanged: (String path) {
          if (path == _treePath) return;
          setState(() {
            _treePath = path;
          });
        },
        onFileSelected: _openFile,
        // 树列举时就有 size：顺手告诉面板，查看器打开时不必再为拿 size 读整份
        onFileSizeKnown: (String path, int size) {
          if (size <= 0) return;
          _knownSizes[path] = size;
        },
        // 改名 / 删除之后查看器要跟着走（见 _onTreePathRenamed / _onTreePathDeleted）
        onPathRenamed: _onTreePathRenamed,
        onPathDeleted: _onTreePathDeleted,
      ),
    );
  }
}
