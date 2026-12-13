import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../io/api_service.dart';
import '../../io/platform_support.dart';
import '../app_radius.dart';
import '../models/file_content.dart';
import '../services/code_gutter_layout.dart';
import '../services/code_highlight.dart';
import '../services/file_perf_trace.dart';
import '../services/chunked_text_source.dart';
import '../services/download_center.dart';
import '../services/editor_buffer.dart';
import '../services/editor_commands.dart';
import '../services/editor_settings.dart';
import '../services/file_kind.dart';
import '../services/workspace_paths.dart';
import '../services/workspace_reveal.dart';
import 'app_toast.dart';
import 'find_bar.dart';
import 'input_style.dart';
import 'markdown_view.dart';
import 'pdf_preview.dart';

/// 文件种类判定**不在这里**：三张扩展名表（本文件的 `textExtensions` 等 5 张
/// `const List`、[file_tree_icon.dart] 的 3 个 `Set`）2026-12-13 已合并进
/// [file_kind.dart] 的 `FileKind` / `fileKindOf()`——同一件事只有一个家，
/// 否则每加一个能力就要在至少三处各改一遍，而三处迟早会漂（`.mdx` 就漂了）。
///
/// 本文件只做**投影**：把 [FileKind] 映射成"这个窗格该怎么渲染"（见 [_buildBody]）。

/// 源码视图正文的 contentPadding（上下左右都是它）。
///
/// 行号槽要把**上面这一份**算进纵向偏移（正文第一行从 padding.top 开始），量正文宽度
/// 时也要减掉左右两份——见 [_buildCodeArea]。
const double kCodeViewPadding = 12;

/// 文本渲染对象给光标留的宽度：_kCaretGap(1) + cursorWidth(2)。
///
/// 软换行按「可用宽度 − 这 3px」算（RenderEditable 的 _adjustConstraints），行号槽
/// 量宽时必须一起减掉：差的这 3px 在长行上会挪动折行点，**只要有一行折行**，从它开始
/// 的数字就整体错位。
const double kCodeCaretMargin = 3;

/// 行号槽左右的内边距（右边那一份就是数字与正文之间的缝）。
const double kCodeGutterPadding = 8;

/// 行号槽的 key：测试靠它找到「真正画出来的那几个数字」。
const Key codeGutterKey = ValueKey<String>('code-gutter');

/// 分块浏览态在离底部还剩几个视口时就开始补拉下一块。
///
/// 留一屏的余量：用户滚到底时下一块通常已经到位，不会看到"到底了等一次网络"。
const double kChunkPrefetchViewports = 1.0;

/// 后台懒加载**每块刷一次界面**（不再攒大批）。
///
/// 用户 2026-12-13 拍板：「不要求文件显示不卡，但要求不带整个 UI 卡」。
///
/// 这条要求直接否掉了"攒大批再刷"的方向：攒 64 KiB 再刷 = 把卡顿**攒成一次
/// 3.5 秒的大卡**（真机埋点实测：`刷新一批（+68552 字符）@250ms` →
/// `刷新一批（+30367 字符）@3821ms`，中间 3.5 秒就是上一次刷新的代价）。
///
/// 正确做法是**小步快跑**：每块（100 行）刷一次，单帧代价小（实测 100 行追加
/// 25ms 量级），刷完立刻 `_yieldToEventLoop` 让出帧——内容是慢慢长出来的，
/// 但 UI 全程能点、能滚、能切 tab。总时长可能还是几秒，**但不再冻住界面**。
///
/// 保留这个常量是为了让"攒批"这件事仍有单一出处：现在设为 0 表示"不攒，来一块刷一块"。
const int kChunkFlushChars = 0;

/// 文件查看器 - 支持多种文件格式的查看与预览
///
/// 根据文件扩展名自动选择合适的查看方式：
/// - 文本 / 源码：**按语言着色**（见 code_highlight.dart），纯文本可直接编辑并保存
///   （Ctrl+S 或文件 tab 右键菜单的「保存」；失焦 / 关窗格 / 换文件时自动保存，可在设置里关）
/// - Markdown：源码 / 预览切换，预览支持基础语法渲染
/// - SVG：源码 / 预览切换（预览暂显示提示与源码）
/// - 图片：通过 base64 解码后用 Image.memory 显示
/// - PDF / Office：显示文件信息与提示，提供下载按钮
///
/// **编辑只限纯文本**（[lib/README.md] 不变量 12）：图片 / PDF / Office 只读，
/// 被截断的大文件（只预览了前一段）与含 NUL 的二进制也只读——把截断的内容写回去
/// 等于把文件截短。保存统一走核心（本机与 SSH 同一套），前端不直接写盘。
///
/// **分屏里同一个文件的两个窗格共用一份 [EditorBuffer]**（同一个控制器 + 一份
/// dirty / saving / loadedSize）：两边都能编辑，一边打字另一边立刻可见，谁保存都只有
/// 一套语义（见 [lib/README.md] 不变量 13）。
class FileViewer extends StatefulWidget {
  /// 工作空间 ID
  final String workspaceId;

  /// 顶层 agent（team）ID，用于后端三模式分派；为空时后端按 workspaceId 兜底
  final String? teamId;

  /// 大文件的文本源工厂（**测试注入点**；生产一律走默认的 HTTP 实现）。
  ///
  /// 为什么需要这个口子：自动懒加载是"后台按块拉 + 每块渲染"的循环，只有在
  /// **真实 IO** 下才自然推进；而 `flutter_test` 用假时钟，HTTP 完成回调等不到推进、
  /// 推进又要等请求回来，互相等死（实测把这组用例挂到 10 分钟超时）。
  ///
  /// 注入之后：生产行为一个字都不变（默认 null ⇒ 走 [ChunkedTextSource]），
  /// 测试给一个内存实现就能稳定验证"每块 100 行 / 自动补 / 保存前补齐"。
  final TextSource Function()? textSourceFactory;

  /// 这个文件的字节数（**文件树已经知道**，由调用方传下来）。
  ///
  /// 为什么要传：判断"要不要分段读"只需要 size，而早先的实现为了拿 size 先发一次
  /// **整份读**（`getFileContentInfo` 不带参数）——115 KB 的文件在"打开那一刻"
  /// 就把全文拉回来解析一遍，然后再丢掉内容去分段（用户 2026-12-13：
  /// 「打开那一刻」卡）。拿到 size 之后可以**直接**走分段，一次小请求都不要浪费。
  ///
  /// 0 / null = 调用方不知道（此时只能退回"先读一次拿元信息"的老路）。
  final int? knownSize;

  /// 顶层 agent 显示名（下载列表里标注「来自哪个 team」）。
  final String? teamName;

  /// 文件相对路径
  final String filePath;

  /// 外部强制只读（其它调用方与测试用；分屏**不再**用它锁第二个窗格）
  final bool readOnly;

  /// 外部强制只读的原因（显示在锁图标与正文提示条上）
  final String readOnlyReason;

  /// 这份文档的**共享编辑缓冲**。
  ///
  /// 同一个路径的多个窗格传**同一个实例** ⇒ 两边共用一个控制器与一份
  /// dirty / saving / loadedSize（见 [EditorBuffer]），这就是"一个文件一份文档、
  /// 两个视图"。为 null 时本控件自己 new 一份并**自己负责 dispose**
  /// （既有调用方与测试零改动）；外部传入的那份由传入者释放（文件面板按路径持有）。
  final EditorBuffer? buffer;

  /// 非阻断的窗格提示（同文件双开时说明两侧共享同一份缓冲；空串 = 不显示）
  final String paneNotice;

  const FileViewer({
    super.key,
    required this.workspaceId,
    this.teamId,
    this.teamName,
    required this.filePath,
    this.readOnly = false,
    this.readOnlyReason = '',
    this.buffer,
    this.paneNotice = '',
    this.textSourceFactory,
    this.knownSize,
  });

  @override
  State<FileViewer> createState() => FileViewerState();
}

/// 文件类型分类**不在这里**了：种类判定收口到 [FileKind]（[file_kind.dart]）。
///
/// 原先这里有一张私有的 `enum _FileType { text, markdown, svg, image, pdf, office,
/// unknown }` + 5 张 `const List` 扩展名表 + 一个 `_fileType` getter。它们与
/// [file_tree_icon.dart] 的 3 个 `Set`、以及 files 插件自己的表各说各话，
/// 其中 `.mdx` 已经漂成"树里是 Markdown、查看器里是未知文本"。
///
/// 现在只有一条口径：`_kind` 取 [fileKindOf] 的结果，本文件只负责把它**投影**成
/// "这个窗格该怎么渲染"（见 [_buildBody] 与 [_documentReadOnlyReason]）。

/// 查看器状态。**公开**是为了让分屏（file_panel）能用 GlobalKey 在换文件 / 关窗格
/// 前调 [confirmLeave]——未保存的内容必须先处理掉。
class FileViewerState extends State<FileViewer> {
  /// 文件文本内容（文本 / Markdown / SVG）
  String _content = '';

  /// 图片解码后的字节数据
  Uint8List? _imageBytes;

  /// 是否正在加载
  bool _isLoading = true;

  /// 加载错误信息
  String? _error;

  /// 预览模式开关（Markdown / SVG 适用），true=预览，false=源码
  bool _showPreview = true;

  /// PDF 本地临时文件路径（M8c：流式下载到临时文件，pdfrx 按文件渐进加载）
  String? _pdfPath;

  /// PDF 总页数（来自核心的启发式 pdf_info，仅用于信息栏展示）
  int _totalPages = 0;

  /// 这份文档的共享编辑缓冲：外部传入的就用它，否则自己 new 一份（见 [_bindBuffer]）
  late EditorBuffer _buf;

  /// 自己 new 的那份缓冲（widget.buffer == null 时）；外部传入的由持有者释放
  EditorBuffer? _ownBuf;

  /// 编辑器控制器（可编辑时才有）。带高亮，见 code_highlight.dart。
  ///
  /// 委托到共享缓冲：控制器归缓冲所有，换窗格 / 换文件都不在这里释放。
  CodeEditingController? get _editor => _buf.controller;
  set _editor(CodeEditingController? value) => _buf.controller = value;

  /// 文本域的焦点节点：失焦就是「切走」，触发自动保存
  final FocusNode _editorFocus = FocusNode();

  /// 代码视图正文（文本域 / 只读正文）的滚动控制器：**行号槽跟着它的 offset 平移**
  /// （见 [_CodeGutter]）。
  ///
  /// 自己持有：传了 scrollController 的 TextField 就不再自己新建一条，行号槽与正文
  /// 因此共用同一个滚动位置——各挂一个 Scrollable 迟早会不同步（惯性、夹取各跳各的）。
  final ScrollController _codeScroll = ScrollController();

  /// 待落地的**定位行**（1 基；0 = 没有）。见 [revealLine]。
  ///
  /// 文件还在加载时只能先记着：内容没下来就没有滚动范围，跳了也是白跳。
  int _pendingRevealLine = 0;

  /// 待定位的**锚点文本**（`edit` 的行内点击：行号要读完文件才知道，见 [revealLine]）
  String _pendingRevealNeedle = '';

  /// 到位后是否框选整行
  bool _pendingRevealSelect = false;

  /// 只读正文里被**框住的那一行**（1 基；null = 没有）。见 [_buildReadOnlyText]。
  int? _selectedLine;

  /// 最近一次布局里**正文**的可用宽度（像素，已扣掉行号槽与左右 padding）。
  ///
  /// 只在只读正文跳行时用：软换行的行高要按同一套度量重量一遍（见 [_scrollToLine]），
  /// 复用布局里已经算好的那个宽度，才不会跟正文的折行点差半个字。
  double _codeTextWidth = 0;

  /// 预览（Markdown / SVG）那一层的滚动控制器：桌面端滚动条要常驻，
  /// 得有一条明确的控制器（见 [_buildMarkdownPreview]）。
  final ScrollController _previewScroll = ScrollController();

  /// 是否有未保存的改动（共享：任一窗格改了，两边都是未保存态）
  bool get _dirty => _buf.dirty;
  set _dirty(bool value) => _buf.dirty = value;

  /// 是否正在保存（共享，挡住重复提交：一次保存 = 一次 HTTP + 一次落盘）
  bool get _saving => _buf.saving;
  set _saving(bool value) => _buf.saving = value;

  /// 加载时文件的**真实**字节数：保存时作为 if_size 做外部改动检测（共享）
  int get _loadedSize => _buf.loadedSize;
  set _loadedSize(int value) => _buf.loadedSize = value;

  /// 内容被截断（大文件只回了前一段）⇒ 只读
  bool _truncated = false;

  /// 内容含 NUL ⇒ 二进制 ⇒ 只读
  bool _isBinary = false;

  // ===== 查找 / 替换（插座⑦，见 lib/README.md 不变量 41） =====

  /// 查找条是否开着
  bool _findOpen = false;

  /// 是否处于替换模式（查找条的第二行）
  bool _replaceMode = false;

  /// 查找词（空 = 没有在找）
  String _query = '';

  /// 区分大小写
  bool _caseSensitive = false;

  /// 命中区间（在**当前文本**里的 [start, end) 偏移，按出现顺序）
  List<({int start, int end})> _matches = <({int start, int end})>[];

  /// 当前停在第几条命中（0 基；-1 = 没有）
  int _matchIndex = -1;

  /// 查找框的焦点节点（打开查找条时抢焦点）
  final FocusNode _findFocus = FocusNode(debugLabel: 'file_viewer_find');

  /// 查找条的 key（**常量**：不能每次重建都换 key，否则 State 与已输入的词都丢）
  final Key _findBarKey = UniqueKey();

  // ===== 大文件分块浏览（P4 T2-3/T2-4，见 lib/README.md 不变量 43） =====

  /// 现在是不是**分块浏览态**（只按行窗口拉过、手上没有全文 ⇒ 只读）
  bool _isChunkedBrowse = false;

  /// 当前分块源（浏览态用；null = 走老路）
  TextSource? _textSource;

  /// 后台连续加载是否在跑（同一时刻只允许一条链）
  bool _backgroundChunksRunning = false;

  /// 攒着还没拼进正文的块（见 [_flushPendingChunks]：攒够一批才重排一次界面）
  final StringBuffer _pendingChunkText = StringBuffer();

  /// 后台链当前那次"让出"用的定时器（`dispose` 要取消，见 [_yieldToEventLoop]）
  Timer? _chunkTicker;

  /// 那次让出的 completer（取消时要主动完成，否则后台链永远停在 await 上）
  Completer<void>? _chunkYield;

  /// 已拉到第几行 / 文件总共几行（懒加载进度；保存前补齐要看它）
  int _loadedThroughLine = 0;
  int _chunkTotalLines = 0;

  /// 这个文件该不该按分块浏览（T2-3 的**唯一**判定入口）
  ///
  /// 三个条件缺一不可：
  /// - 是文本类（图片 / PDF / Office / 二进制卡根本走不到这条分支）；
  /// - 插件报的字节数超过 [ChunkedTextSource.shouldChunk]；
  /// - **没有**已经在别的窗格编辑中的控制器（那是同一份文档的第二个视图，
  ///   必须看到**同一份**内容：共享缓冲里已经是完整文本，切片反而会两边不一致）。
  bool _shouldBrowseInChunks(
    FileContentInfo info, {
    CodeEditingController? open,
    required bool reload,
  }) {
    if (open != null && !reload) return false;
    if (info.binary) return false;
    if (!_kind.isTextual && _kind != FileKind.unknown) return false;
    // **整份读已经被截断**（> 插件上限）⇒ 不进懒加载：懒加载的每一块本身是完整的，
    // 但"这份文件大到连整份都读不全"时，编辑保存必然截短文件（不变量 12 的老理由）。
    // 让它走老路 → 只读 + 说明原因，用户知道要下载后用专门工具改。
    if (info.truncated) return false;
    return ChunkedTextSource.shouldChunk(info.size);
  }

  /// 只看**已知大小**判断要不要分段（不发任何请求）。
  ///
  /// 与 [_shouldBrowseInChunks] 的分工：这个用于"**打开那一刻**"——文件树已经把
  /// `size` 告诉我们了，够不够大是纯本地判断，没必要先读一次整份文件去拿这个数。
  /// 拿到内容之后（比如外部触发的 reload）再走带 `info` 的那个版本。
  ///
  /// 判据与 [_shouldBrowseInChunks] 保持一致（文本类 + 超过阈值），只是少了
  /// `info.binary` / `info.truncated` 两个"必须读内容才知道"的条件——它们由
  /// [_loadChunkedFirstWindow] 里第一块回来后再兜（`binary` 会把界面切成卡）。
  bool _shouldChunkByKnownSize() {
    final int? size = widget.knownSize;
    if (size == null || size <= 0) return false;
    if (!_kind.isTextual && _kind != FileKind.unknown) return false;
    return ChunkedTextSource.shouldChunk(size);
  }

  /// 不知道大小时先发一次**极小**的探测请求（`max_bytes` 取 4 KB）拿 size。
  ///
  /// 为什么需要它：不是所有打开路径都经过文件树（中栏 Markdown 里点路径走
  /// [FileOpenRequest]），那些路径没有 `knownSize`。这时**不能**退回"读整份"——
  /// 那正是用户在"打开那一刻"感知到的卡。用 4 KB 探测，代价可忽略。
  ///
  /// 返回 null = 探测失败（调用方退回老路）。
  Future<FileContentInfo?> _probeSize() async {
    try {
      final FileContentInfo info = await ApiService.getFileContentInfo(
        widget.workspaceId,
        widget.filePath,
        teamId: widget.teamId ?? '',
        lineCount: 1,
        maxBytes: 4096,
      );
      return info;
    } on Exception {
      return null;
    }
  }

  /// 加载首屏窗口（**大文件懒加载**，用户 2026-12-13 拍板：不要提示条、不要闸门，
  /// 自动边加载边渲染）
  ///
  /// 与上一版（浏览态只读 + 提示条 + 「加载全文并编辑」按钮）的差别：
  /// - **照样可编辑**：控制器照建，"懒加载"只是省首帧布局，不是只读的理由；
  /// - **没有提示条**：进度在内部消化，用户看到的就是正常编辑器；
  /// - 后续块由 [autoLoadMoreChunks] 自己补，不靠用户点。
  /// [info] 为 null 表示"打开那一刻按已知大小直接进分段"——此时 `size` 用
  /// [FileViewer.knownSize]，`binary` / `truncated` 等第一块回来后才知道。
  Future<void> _loadChunkedFirstWindow(FileContentInfo? info) async {
    final TextSource source = widget.textSourceFactory?.call() ??
        ChunkedTextSource(
          workspaceId: widget.workspaceId,
          path: widget.filePath,
          teamId: widget.teamId ?? '',
        );
    final TextWindow window = await source.loadFirst();
    if (!mounted) return;
    FilePerfTrace.mark('首块回来（${window.text.length} 字符 / '
        '总 ${window.totalLines} 行）');
    setState(() {
      _textSource = source;
      _isChunkedBrowse = true;
      _content = window.text;
      _loadedThroughLine = _countWindowLines(window.text) + window.startLine - 1;
      _chunkTotalLines = window.totalLines;
      _loadedSize = info?.size ?? widget.knownSize ?? window.byteSize;
      // 懒加载不是"读失败截断"，是**还没拉** ⇒ 不靠 _truncated 表达
      _truncated = false;
      _isBinary = window.binary;
      _isLoading = false;
    });
    _prepareEditor();
    FilePerfTrace.mark('建编辑器控制器');
    _publishBufferReason();
    // 首块上屏后**后台继续把整份拉完**（用户 2026-12-13：要看到拇指长高、
    // 但视界不许被顶走）。驱动方式见 [_pumpChunks]。
    _startBackgroundChunks();
    FilePerfTrace.end();
    // 首块 setState 之后那一帧：`TextField` 首次挂载 + 首次全文布局都发生在这里。
    // 用户报「着色前会卡 5~10s」而首块 9ms 就回来了 ⇒ 这 5~10s 只可能在这一帧。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      FilePerfTrace.mark('首帧画完（TextField 挂载 + 首次布局）');
      FilePerfTrace.end();
    });
  }

  /// 后台连续加载：把剩下的块一块块拉完，**每块之间真正让出事件循环**。
  ///
  /// 用户 2026-12-13：「应后台继续加载文件，用户可看到拇指长高，但钉住当前视界不移」，
  /// 随后质疑「现在真的是后台加载吗？为什么打开后整个 UI 一起卡」——**当时不是**：
  /// 让出点用的是 `await Future.microtask(...)`，微任务**不让出事件循环**（只是排进
  /// 同一 tick 的队列），于是整条 `while` 在一个 tick 里把几百块跑完了，UI 一帧都没画。
  ///
  /// 现在改成 `endOfFrame` + 超时兜底：
  /// - 正常有帧在画时：等这一帧真的画完（用户看得见内容在长、拇指在变）；
  /// - 没人画帧时（窗口最小化 / 测试假时钟）：50ms 后自己继续，**不会悬住**。
  ///
  /// 另外**不是每块都重建界面**（见 [_maybeFlushChunks]）：每块 setState 会让
  /// `TextField` 全文重排一次，实测 2700 行一次就 ~700ms，200 块就是灾难。
  void _startBackgroundChunks() {
    if (!mounted || !_isChunkedBrowse) return;
    if (_backgroundChunksRunning) return;
    _backgroundChunksRunning = true;
    unawaited(_pumpChunks());
  }

  Future<void> _pumpChunks() async {
    // 懒加载期间**暂停着色**：每追加一批都会触发全文词法 + 全文 span（112 KB 文本
    // 低于着色上限 128 KiB，所以走的是真着色路径），批批变慢就是用户看到的"随机卡住"。
    // 内容还在变，着色出来马上作废——这段时间直接单色，拉完再一次性着色。
    _editor?.pausedHighlight = true;
    try {
      while (mounted && _isChunkedBrowse) {
        final TextSource? source = _textSource;
        if (source == null) break;
        final TextWindow? next = await source.loadNext();
        if (!mounted || next == null) break;
        // 先攒进缓冲，够一批才刷新一次界面（见 _maybeFlushChunks）
        _pendingChunkText.write(next.text);
        _loadedThroughLine = _countWindowLines(next.text) + next.startLine - 1;
        if (next.totalLines > _chunkTotalLines) {
          _chunkTotalLines = next.totalLines;
        }
        final bool atEnd = next.atEnd;
        // 每块都刷（kChunkFlushChars = 0 ⇒ 条件恒真）：单帧轻，UI 全程可响应。
        if (_pendingChunkText.length >= kChunkFlushChars || atEnd) {
          _flushPendingChunks();
        }
        if (atEnd) break;
        // **真正让出一帧**：让这一块画出去，也让用户的点击 / 滚动插得进来。
        // 这是"不带整个 UI 卡"的落实处——没有这个 await，整条链会占满一个 tick。
        await _yieldToEventLoop();
      }
      // 收尾：还有没刷出去的
      if (mounted && _isChunkedBrowse) _flushPendingChunks();
    } on Exception catch (error, stack) {
      // 补块失败不炸界面：已拿到的内容照常可编辑；保存前会再补齐。
      //
      // **必须留痕**：用户 2026-12-13「着色前卡 5~10s」，埋点显示首块 35ms 回来后
      // **一条后续请求都没有**——正是这里把异常静默吞了，看上去像"卡住不动"。
      // 静默吞异常在"不炸界面"上是对的，在"能不能定位"上是灾难。
      FilePerfTrace.mark('后台链中断：$error');
      // ignore: avoid_print
      print('[FilePerf] 后台链中断 stack=$stack');
    } finally {
      _backgroundChunksRunning = false;
      // 拉完了：恢复着色并触发一次重绘（这一次全文着色只付一次，之后按键才重算）
      final CodeEditingController? editor = _editor;
      if (editor != null) {
        editor.pausedHighlight = false;
        if (mounted) setState(() {});
      }
    }
  }

  /// 让出事件循环**一整帧**，确保 UI 有机会画出来、也有机会处理输入。
  ///
  /// 用户 2026-12-13 拍板：「不要求文件显示不卡，但要求不带整个 UI 卡」。
  /// 这条要求决定了这里必须"让得够"：只让 6ms 的话，单帧追加 25ms 就又把帧吃掉了，
  /// 连续 31 块下来 UI 仍然是一顿一顿。
  ///
  /// 做法：`Timer(0)` 让出当前 tick → 再等 `endOfFrame`（真正画完这一帧）。
  /// - `Timer(0)` 保证一定回到事件循环（微任务不让出，实测踩过）；
  /// - `endOfFrame` 保证这一帧画完才继续（不给它上限会悬住：没人画帧时永不完成）；
  /// - 两者都成功时才继续；`endOfFrame` 超时 100ms 兜底（窗口最小化等场景）。
  ///
  /// 用 [_chunkTicker] / [_chunkYield] 持有，`dispose` 时取消并完成 future。
  Future<void> _yieldToEventLoop() {
    if (!mounted || !_isChunkedBrowse) return Future<void>.value();
    final Completer<void> done = Completer<void>();
    _chunkYield = done;
    _chunkTicker = Timer(Duration.zero, () async {
      // 先让出 tick（上面这个 Timer 已经做到），再等这一帧真的画完
      await WidgetsBinding.instance.endOfFrame
          .timeout(const Duration(milliseconds: 100), onTimeout: () {});
      if (!done.isCompleted) done.complete();
    });
    return done.future;
  }

  /// 取消当前那次让出，并**叫醒等它的人**（dispose 时调）
  void _cancelChunkTicker() {
    _chunkTicker?.cancel();
    _chunkTicker = null;
    // future 由定时器完成；取消了就没人完成了 ⇒ 后台链会永远等下去。
    // 这里不强留引用，直接让 `_pumpChunks` 在下一次循环判断里看到
    // `mounted == false` / `_isChunkedBrowse == false` 自然退出 —— 但那个判断
    // 要等 await 返回，所以取消时必须主动完成它。
    final Completer<void>? pending = _chunkYield;
    _chunkYield = null;
    if (pending != null && !pending.isCompleted) pending.complete();
  }

  /// 把攒着的块一次性拼进正文并刷新界面。
  ///
  /// 为什么攒：`TextField` 每改一次文本就要全文重排（实测 2700 行 ≈ 700ms）。
  /// 每块（100 行）刷一次 = 几十次全排；攒到 [kChunkFlushChars]（约 2000 行）再刷，
  /// 全排次数少一个数量级，而用户感知到的"一块块长出来"几乎不变。
  void _flushPendingChunks() {
    if (_pendingChunkText.isEmpty || !mounted) return;
    final String text = _pendingChunkText.toString();
    _pendingChunkText.clear();
    FilePerfTrace.mark('刷新一批（+${text.length} 字符，'
        '已到第 $_loadedThroughLine / $_chunkTotalLines 行）');
    _appendTextPreservingViewport(text);
  }

  /// 追加一块，并**把视界钉住**（用户 2026-12-13：「钉住当前视界不移」）。
  ///
  /// 做法：先记下"当前第一个可见行之前有多少内容"——这里用像素偏移
  /// `position.pixels`；追加发生在**正文末尾**，所以 `pixels` 本身不需要变
  /// （它量的是从顶部往下滚了多少）。真正会把视界顶走的是 `maxScrollExtent` 变大后
  /// Flutter 对 `pixels` 的**夹取**与 Scrollbar 的重新布局——两者都不会主动改 pixels。
  ///
  /// 所以这里要防的是另一件事：**用户此刻正贴在最底部**（滚动条为 1.0）。
  /// 那种情况下内容一长高，"底部"就跑到下面去了，视觉上像被顶走。规则：
  /// 现在是不是贴着底部（还差不到一行就算贴底）
  bool _isScrolledToBottom() {
    if (!_codeScroll.hasClients) return false;
    final ScrollPosition position = _codeScroll.position;
    return position.maxScrollExtent - position.pixels <= kCodeViewPadding * 2;
  }

  /// 把一段文本追加到正文末尾，并**保住视界/光标**（后台批量刷新与单块都走这里）。
  ///
  /// **同时同步控制器**：可编辑态的正文真源是控制器（`_editor.text`），只改
  /// `_content` 的话界面上看不到新块（实测：自动补拉跑了，文本域里还是首块）。
  void _appendTextPreservingViewport(String chunk) {
    final bool stickToBottom = _isScrolledToBottom();
    final double before =
        _codeScroll.hasClients ? _codeScroll.position.pixels : 0;
    setState(() {
      _content = _content.endsWith('\n') || _content.isEmpty
          ? '$_content$chunk'
          : '$_content\n$chunk';
      // 追加到控制器末尾（不动用户光标：只 append，不替换已有内容）
      final CodeEditingController? editor = _editor;
      if (editor != null) {
        final String appended =
            editor.text.endsWith('\n') || editor.text.isEmpty
            ? '${editor.text}$chunk'
            : '${editor.text}\n$chunk';
        if (appended != editor.text) {
          editor.value = editor.value.copyWith(
            text: appended,
            selection: editor.selection,
            composing: TextRange.empty,
          );
        }
      }
    });
    if (!mounted) return;
    // 帧后把偏移还原：追加只在末尾，越界夹取之外的任何位移都是不该发生的。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_codeScroll.hasClients) return;
      final ScrollPosition position = _codeScroll.position;
      if (stickToBottom) {
        position.jumpTo(position.maxScrollExtent);
      } else if ((position.pixels - before).abs() > 0.5) {
        position.jumpTo(before.clamp(
          position.minScrollExtent,
          position.maxScrollExtent,
        ));
      }
    });
  }

  static int _countWindowLines(String text) {
    if (text.isEmpty) return 0;
    int count = '\n'.allMatches(text).length + 1;
    if (text.endsWith('\n')) count--;
    return count;
  }

  /// 写盘前**补齐剩余块**（数据安全，不是 UI 闸门）。
  ///
  /// 为什么必须有：懒加载只拉了前 N 块时，控制器里的文本是**前缀**；直接写回去
  /// 等于把用户文件截短。这里把剩下的块按顺序取回来、拼在**当前已编辑文本**后面，
  /// 再交给保存——用户改过的前段保持原样，没加载的后段补全。
  ///
  /// **不复用 [loadNext] 的进度游标**：那个游标是给"边看边补"用的，保存时我们只需要
  /// 文件尾巴；而 `loadNext` 会推进它，保存失败再保存就会第二遍从更后面开始。
  /// 所以这里**按行号显式取**（从 `_loadedThroughLine + 1` 到末尾）。
  ///
  /// 返回补齐后的完整文本；补不齐就抛 [TextSourceException]（宁可报错不写坏文件）。
  Future<String> _completeTextForSave(String edited) async {
    if (!_isChunkedBrowse) return edited;
    final bool needMore =
        _chunkTotalLines <= 0 || _loadedThroughLine < _chunkTotalLines;
    if (!needMore) return edited; // 已经拉全

    final StringBuffer buffer = StringBuffer(
      edited.endsWith('\n') || edited.isEmpty ? edited : '$edited\n',
    );
    final int from = _loadedThroughLine + 1;
    final int loadedThrough = _loadedThroughLine;
    final TextSource? source = _textSource;
    if (source == null) {
      throw const TextSourceException('保存前补齐失败：文本源已失效，请重新打开该文件再改');
    }
    try {
      // **一次取完剩下的全部**（不按 100 行一块循环）：
      // 保存是同步语义，逐块 await 会把它变成一个长异步链（假时钟下每块要一帧，
      // 几十块就挂；真实网络下也白白多几十次往返）。
      final int want = _chunkTotalLines > 0
          ? _chunkTotalLines - from + 1
          : 1000000; // 总行数未知：让后端给到结尾
      if (want <= 0) return buffer.toString();
      final String tail = await source.loadRange(startLine: from, count: want);
      buffer.write(tail);
    } on TextSourceException {
      rethrow;
    } on Exception catch (e) {
      throw TextSourceException(
        '保存前补齐剩余内容失败（已保留前 $loadedThrough 行）：'
        '${e.toString().replaceFirst('Exception: ', '')}',
      );
    }
    return buffer.toString();
  }

  @override
  void initState() {
    super.initState();
    _bindBuffer();
    _editorFocus.addListener(_onEditorBlur);
    _startLoad();
    _registerEditorCommands();
  }

  /// 绑定这份文档的共享缓冲：外部传入就用它（同一个文件的两个窗格就是同一个实例），
  /// 否则自己 new 一份并自己负责 dispose。
  void _bindBuffer() {
    _ownBuf = widget.buffer == null ? EditorBuffer() : null;
    _buf = widget.buffer ?? _ownBuf!;
    _buf.addListener(_onBufferChanged);
  }

  /// 缓冲变了（另一个窗格在打字 / 保存）：本窗格跟着重建。
  ///
  /// 只重建，不在这里改缓冲——否则会在别的窗格的通知里再触发一轮通知。
  void _onBufferChanged() {
    if (!mounted) return;
    setState(() {});
  }

  /// 换文件：丢掉旧缓冲与编辑态，重新加载。
  ///
  /// 调用方（file_panel）在换之前已经问过 [confirmLeave]，所以这里不弹确认框。
  @override
  void didUpdateWidget(covariant FileViewer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.filePath == widget.filePath &&
        oldWidget.workspaceId == widget.workspaceId &&
        identical(oldWidget.buffer, widget.buffer)) {
      return;
    }
    // 换缓冲：旧的解绑。**自己 new 的那份**随旧文档一起作废（下一帧回收：本帧
    // TextField 还在用它换 controller）；外部传入的那份归持有者（文件面板），
    // 另一个窗格可能还在用，绝不能在这里 dispose。
    _buf.removeListener(_onBufferChanged);
    final EditorBuffer? orphan = _ownBuf;
    if (widget.buffer != null) {
      _ownBuf = null;
      _buf = widget.buffer!;
    } else {
      _ownBuf = EditorBuffer();
      _buf = _ownBuf!;
    }
    _buf.addListener(_onBufferChanged);
    if (orphan != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) => orphan.dispose());
    }
    // 只清**本窗格**自己的态：控制器 / dirty / saving / loadedSize 是共享缓冲的，
    // 新文档有它自己的那份（上面刚绑好）。
    _content = '';
    _truncated = false;
    _isBinary = false;
    _showPreview = true;
    // 定位行是**上一个文件**的事，换文件不能带着它跳
    _pendingRevealLine = 0;
    // 不在这里写共享缓冲的只读理由：此刻本窗格还没加载，算出来的"可编辑"可能是错的，
    // 而 target 缓冲对同一个路径本来就存着正确的那条（没有就等加载完成后再写，见
    // [_publishBufferReason]）。
    _startLoad();
  }

  /// 按类型分派加载
  void _startLoad() {
    FilePerfTrace.begin('打开 ${widget.filePath.split('/').last} '
        '(${widget.knownSize ?? -1} B)');
    final FileKind kind = _kind;
    // Office 为二进制格式，不支持预览，直接结束加载状态
    if (kind == FileKind.office) {
      setState(() {
        _isLoading = false;
      });
      // 这里跑在 build 里（initState / didUpdateWidget 直接调过来）：帧后再写
      _publishBufferReasonAfterFrame();
    } else if (kind == FileKind.pdf) {
      // PDF：核心给字节，前端用 pdfrx 渲染（M7e 方案②）
      unawaited(_loadPdf());
    } else {
      unawaited(_loadContent());
    }
  }

  /// 失焦即是「切走」：开了失焦保存就把改动写回去（不做定时器，见 EditorSettings）
  void _onEditorBlur() {
    if (!mounted) return;
    if (_editorFocus.hasFocus || !_dirty) return;
    if (!EditorSettings.instance.saveOnBlur) return;
    // 正在保存 / 正等用户决定冲突：别再加一次（弹冲突框会让焦点走掉，
    // 不挡的话会再发一次注定 409 的写，甚至叠出第二个框）
    if (_saving) return;
    unawaited(_save(silent: true));
  }

  /// 清掉 PDF 预览留下的临时目录（M8c：预览走临时文件，退出时要删）。
  void _cleanupPdfTemp() {
    final Directory? dir = _pdfPath == null ? null : File(_pdfPath!).parent;
    _pdfPath = null;
    if (dir == null) return;
    try {
      // 只删自己建的 tree_dl_ 前缀目录，避免误删用户文件
      if (dir.existsSync() && dir.path.contains('tree_dl_')) {
        dir.deleteSync(recursive: true);
      }
    } catch (_) {
      // 临时目录清理失败不影响预览结果
    }
  }

  @override
  void dispose() {
    // 先停后台懒加载链：它持有一个定时器，卸载后还挂着会被 flutter_test 判
    // "Timer is still pending"，真机上也是白耗一个回调。
    _isChunkedBrowse = false;
    _cancelChunkTicker();
    _editorFocus.removeListener(_onEditorBlur);
    // 关窗格 / 切文件时还有未保存内容：开了失焦保存就补一次静默写。
    // 参数先取出来——这个 future 可能在 State unmount 之后才跑完，那时不许再碰 widget。
    final CodeEditingController? editor = _editor;
    if (_dirty && editor != null && EditorSettings.instance.saveOnBlur) {
      unawaited(_writeQuietly(
        workspaceId: widget.workspaceId,
        teamId: widget.teamId ?? '',
        path: widget.filePath,
        content: editor.text,
        ifSize: _loadedSize,
      ));
    }
    _cleanupPdfTemp();
    _unregisterEditorCommands();
    // 控制器归共享缓冲所有：外部传入的缓冲由持有者（文件面板）在没有窗格再引用它时
    // 释放，**不能**被先关掉的那个窗格 dispose 掉；只有自己 new 的那份跟着本 State 走。
    _buf.removeListener(_onBufferChanged);
    _ownBuf?.dispose();
    _editorFocus.dispose();
    _findFocus.dispose();
    _codeScroll.dispose();
    _previewScroll.dispose();
    super.dispose();
  }

  // ==================== 查找 / 替换（插座⑦） ====================

  /// 往全局命令表登记本窗格能做的四件事（保存 / 查找 / 替换 / 刷新读盘）。
  ///
  /// 为什么由**查看器**注册而不是面板：只有它知道此刻在编辑哪份文档、内容在哪
  /// （共享缓冲的控制器 / 只读正文的 `_content`）。面板那边只登记"面板级"的两件
  /// （在资源管理器中显示 / 关闭 tab），见 file_panel。
  ///
  /// 可用性判据全部是**实时**的（`available:` 传闭包），菜单与键位读同一份答案。
  void _registerEditorCommands() {
    final EditorCommands commands = EditorCommands.instance;
    commands.register(
      EditorCommand.save,
      _onEditorCommand,
      available: () => _editableFile && _dirty,
    );
    commands.register(
      EditorCommand.find,
      _onEditorCommand,
      available: () => !_isLoading && _error == null && !_blockedForFind,
    );
    commands.register(
      EditorCommand.replace,
      _onEditorCommand,
      available: () => !_isLoading && _error == null && !_blockedForFind,
    );
  }

  void _unregisterEditorCommands() {
    final EditorCommands commands = EditorCommands.instance;
    for (final EditorCommand command in <EditorCommand>[
      EditorCommand.save,
      EditorCommand.find,
      EditorCommand.replace,
    ]) {
      commands.unregister(command, _onEditorCommand);
    }
  }

  void _onEditorCommand(EditorCommand command) {
    switch (command) {
      case EditorCommand.save:
        unawaited(_save());
      case EditorCommand.find:
        _openFindBar(replace: false);
      case EditorCommand.replace:
        _openFindBar(replace: true);
      case EditorCommand.revealInExplorer:
      case EditorCommand.closeTab:
        break; // 面板级命令，注册在 file_panel
    }
  }

  /// 没有可查找正文的形态（图片 / PDF / Office / 二进制卡 / Markdown 预览态）
  ///
  /// 判据与 [_buildBody] 的分支**同源**：那些分支根本不把文本摆出来，搜索就无从谈起。
  bool get _blockedForFind {
    if (_isBinary) return true;
    switch (_kind) {
      case FileKind.image:
      case FileKind.imageOther:
      case FileKind.pdf:
      case FileKind.office:
      case FileKind.archive:
      case FileKind.audio:
      case FileKind.video:
      case FileKind.directory:
        return true;
      case FileKind.markdown:
      case FileKind.svg:
        // 预览态渲染的是排版结果，不是可选文本流：切到源码才可搜
        return _showPreview;
      case FileKind.text:
      case FileKind.code:
      case FileKind.unknown:
        return false;
    }
  }

  /// 打开查找条（[replace] = 顺带展开替换行）
  void _openFindBar({required bool replace}) {
    if (_blockedForFind) return;
    setState(() {
      _findOpen = true;
      if (replace) _replaceMode = true;
    });
    // 重新算一遍命中：条子可能是关着的时候内容变了
    _recomputeMatches();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_findOpen) return;
      _findFocus.requestFocus();
    });
  }

  /// 关掉查找条（不改文档、不清输入——下次打开还接着上次的词）
  void _closeFindBar() {
    if (!_findOpen) return;
    setState(() {
      _findOpen = false;
      _replaceMode = false;
    });
  }

  /// 查找词变化：重算命中并从第一条开始
  void _onQueryChanged(String value) {
    setState(() {
      _query = value;
      _matchIndex = -1;
    });
    _recomputeMatches();
    if (_matches.isNotEmpty) _gotoMatch(0);
  }

  void _toggleCaseSensitive() {
    setState(() => _caseSensitive = !_caseSensitive);
    _recomputeMatches();
    if (_matches.isNotEmpty) _gotoMatch(0);
  }

  /// 跳下一条 / 上一条（**循环**：最后一条的"下一条"回到第一条）
  void _nextMatch() {
    if (_matches.isEmpty) return;
    _gotoMatch((_matchIndex + 1) % _matches.length);
  }

  void _previousMatch() {
    if (_matches.isEmpty) return;
    _gotoMatch((_matchIndex - 1 + _matches.length) % _matches.length);
  }

  /// 当前可见的文档文本（可编辑用控制器里的那份，只读用读回来的那份）
  String get _searchableText {
    final CodeEditingController? editor = _editor;
    if (editor != null) return editor.text;
    return _content;
  }

  /// 重算命中区间
  void _recomputeMatches() {
    final String query = _query;
    final String text = _searchableText;
    if (query.isEmpty || text.isEmpty) {
      _matches = <({int start, int end})>[];
      return;
    }
    final String haystack = _caseSensitive ? text : text.toLowerCase();
    final String needle = _caseSensitive ? query : query.toLowerCase();
    final List<({int start, int end})> found = <({int start, int end})>[];
    int from = 0;
    // **允许重叠推进**：不跳过匹配内容，避免 "aaa" 里搜 "aa" 只算一处
    while (true) {
      final int at = haystack.indexOf(needle, from);
      if (at < 0) break;
      found.add((start: at, end: at + needle.length));
      from = at + 1;
      // 防御：极长文本 + 单字符查找会炸出天文数字条命中，这里封顶
      if (found.length >= 10000) break;
    }
    _matches = found;
    if (_matchIndex >= _matches.length) _matchIndex = _matches.length - 1;
  }

  /// 跳到第 [index] 条命中：把那一行滚进视野（可编辑态另外选中它）
  void _gotoMatch(int index) {
    if (_matches.isEmpty || index < 0 || index >= _matches.length) return;
    final ({int start, int end}) match = _matches[index];
    setState(() => _matchIndex = index);

    // 行号（命中偏移 ⇒ 第几行）：只读正文按行号跳，可编辑态把选区放到命中处
    final String text = _searchableText;
    int line = 1;
    for (int i = 0; i < match.start && i < text.length; i++) {
      if (text.codeUnitAt(i) == 0x0A) line++;
    }
    final CodeEditingController? editor = _editor;
    if (editor != null) {
      // **不抢焦点**：查找条开着时焦点该留在查找框里——按 Enter 跳下一条、接着
      // 改关键词都是高频动作。抢到编辑器上，下一次 Enter 就到了正文（实测踩过：
      // 第二条用例里 Enter 不再触发"下一条"）。选区仍然设好，用户点到正文时
      // 就是那个命中处。
      editor.selection = TextSelection(
        baseOffset: match.start,
        extentOffset: match.end,
      );
    }
    unawaited(revealLine(line, select: editor == null));
  }

  /// 替换**当前**这一处命中
  void _replaceCurrent(String replacement) {
    final CodeEditingController? editor = _editor;
    if (editor == null || _matches.isEmpty) return;
    if (_matchIndex < 0 || _matchIndex >= _matches.length) return;
    final ({int start, int end}) match = _matches[_matchIndex];
    final String text = editor.text;
    if (match.end > text.length) return;
    final String next =
        text.replaceRange(match.start, match.end, replacement);
    // 走控制器 → onChanged 会把 dirty 点亮 → 保存仍是用户的事（不自动写盘）
    editor.value = editor.value.copyWith(
      text: next,
      selection: TextSelection.collapsed(
        offset: match.start + replacement.length,
      ),
      composing: TextRange.empty,
    );
    _recomputeMatches();
    if (_matches.isNotEmpty) _gotoMatch(_matchIndex.clamp(0, _matches.length - 1));
  }

  /// 替换**全部**命中（从后往前改，偏移不会失效）
  void _replaceAll(String replacement) {
    final CodeEditingController? editor = _editor;
    if (editor == null || _matches.isEmpty) return;
    String text = editor.text;
    final List<({int start, int end})> matches = _matches;
    for (int i = matches.length - 1; i >= 0; i--) {
      final ({int start, int end}) m = matches[i];
      if (m.end > text.length) continue;
      text = text.replaceRange(m.start, m.end, replacement);
    }
    editor.value = editor.value.copyWith(
      text: text,
      selection: const TextSelection.collapsed(offset: 0),
      composing: TextRange.empty,
    );
    setState(() {
      _matchIndex = -1;
    });
    _recomputeMatches();
  }

  /// 替换被禁的原因（空串 = 能替换）：写回去会把文件截短 / 打乱字节的那些形态
  String get _replaceBlockedReason {
    if (_kind.canEdit == false) return '${_kind.label}不支持编辑';
    if (_truncated) {
      return '文件较大，只预览了前一段：替换会把文件截短，因此只读（完整内容请下载）';
    }
    if (_isBinary) return '内容含二进制字节，不能替换';
    return _readOnlyReason;
  }

  /// 查找条（插在正文上方：不覆盖内容、不改变行号槽的度量）
  ///
  /// **类型恒为 [FindBar]**（关着时 `visible: false` 让它自己不占位），不用
  /// `if (open) FindBar() else SizedBox()`：那样列的子节点**类型**会在开 / 关之间变，
  /// 元素无法复用 ⇒ 每次输入（setState 重建）都会把 [FindBar] 的 State 连同两个
  /// `TextEditingController` 一起重建，焦点与已输入的词全丢（实测踩过：Enter 永远
  /// 不触发"下一条"，因为焦点每帧都被打回原位）。
  Widget _buildFindBarIfOpen() {
    final String blocked = _replaceBlockedReason;
    return FindBar(
      key: _findBarKey,
      visible: _findOpen,
      focusNode: _findFocus,
      currentCount: _matchIndex < 0 ? 0 : _matchIndex + 1,
      totalCount: _matches.length,
      hasQuery: _query.isNotEmpty,
      onQueryChanged: _onQueryChanged,
      onNext: _nextMatch,
      onPrevious: _previousMatch,
      onClose: _closeFindBar,
      replaceMode: _replaceMode,
      canReplace: blocked.isEmpty && _matches.isNotEmpty,
      replaceDisabledReason: blocked.isNotEmpty ? blocked : '先找到要替换的内容',
      onReplaceOne: _replaceCurrent,
      onReplaceAll: _replaceAll,
      onToggleReplaceMode: () {
        setState(() {
          _replaceMode = !_replaceMode;
        });
      },
      caseSensitive: _caseSensitive,
      onToggleCaseSensitive: _toggleCaseSensitive,
    );
  }

  /// 从文件路径提取文件名
  String get _fileName {    if (widget.filePath.isEmpty) return '未知文件';
    final int lastSlash = widget.filePath.lastIndexOf('/');
    if (lastSlash >= 0 && lastSlash < widget.filePath.length - 1) {
      return widget.filePath.substring(lastSlash + 1);
    }
    return widget.filePath;
  }

  /// 文件扩展名（小写，含点）
  String get _extension {
    final String name = _fileName;
    final int idx = name.lastIndexOf('.');
    if (idx < 0) return '';
    return name.substring(idx).toLowerCase();
  }

  /// 文件种类（**唯一判定的投影**，见 [fileKindOf]）。
  ///
  /// 本文件不再有扩展名表：种类判定收口到 `file_kind.dart`，查看器与树图标读同一份。
  /// `_buildBody` / `_documentReadOnlyReason` 只管"这种类在我的窗格里怎么显示"。
  FileKind get _kind => fileKindOf(widget.filePath);

  /// 加载文件内容
  ///
  /// PDF / Office 为二进制格式，不通过文本接口获取，直接展示信息卡片。
  /// 图片文件通过 getFileContent 获取 base64 编码内容后本地解码。
  ///
  /// [reload] = 这份文档已经在编辑（刷新 / 409 的"放弃我的改动并刷新"）：允许用磁盘
  /// 内容**覆盖**共享缓冲。普通加载（含同文件第二个窗格的首载）只读磁盘，
  /// 绝不用重读到的旧内容把另一个窗格正在编辑的那份重建或清掉。
  Future<void> _loadContent({bool reload = false}) async {
    final FileKind kind = _kind;
    // PDF 通过专用方法加载
    if (kind == FileKind.pdf) {
      await _loadPdf();
      return;
    }
    // Office 不获取内容
    if (kind == FileKind.office) {
      if (mounted) {
        setState(() {
          _isLoading = false;
          _error = null;
        });
      }
      return;
    }
    setState(() {
      _isLoading = true;
      _error = null;
    });
    try {
      // **先看已知的大小**：文件树已经告诉我们这个文件多大，判断"要不要分段"不需要
      // 再发一次整份读（早先为了拿 size 先拉全文——115 KB 在"打开那一刻"被完整
      // 拉回并解析一遍，是用户 2026-12-13 报的卡顿来源之一）。
      //
      // 只有在**确实要走分段**时才直接进分段；否则走老路（整份读一次，与 P4 之前一致）。
      if (_shouldChunkByKnownSize()) {
        await _loadChunkedFirstWindow(null);
        return;
      }
      // 不知道大小（不是从文件树打开的，如中栏点路径）：发一次**4 KB 探测**拿 size。
      // 不能在这里退回"读整份"——那正是"打开那一刻"卡的原因。
      final bool textLike = _kind.isTextual || _kind == FileKind.unknown;
      if (widget.knownSize == null && textLike) {
        final FileContentInfo? probe = await _probeSize();
        if (!mounted) return;
        // 探测也告诉我们 `truncated`（文件大到插件只回了一段）：那种文件**不许**
        // 走懒加载 —— 编辑保存必然截短用户文件（不变量 12/43④ 的老理由）。
        if (probe != null &&
            !probe.truncated &&
            ChunkedTextSource.shouldChunk(probe.size)) {
          await _loadChunkedFirstWindow(probe);
          return;
        }
      }
      // 用带元信息的接口：编辑要 size（外部改动检测）与 truncated（截断只读）
      final FileContentInfo info = await ApiService.getFileContentInfo(
        widget.workspaceId,
        widget.filePath,
        teamId: widget.teamId ?? '',
      );
      if (!mounted) return;
      if (kind == FileKind.image) {
        // 图片内容按 base64 解码
        final Uint8List? bytes = _decodeBase64(info.content);
        if (bytes == null) {
          setState(() {
            _error = '图片解码失败，后端可能未返回 base64 编码内容';
            _isLoading = false;
          });
          return;
        }
        setState(() {
          _imageBytes = bytes;
          _content = info.content;
          _loadedSize = info.size;
          _isLoading = false;
        });
        _publishBufferReason();
      } else if (_shouldBrowseInChunks(info, open: _buf.controller, reload: reload)) {
        // **大文件浏览态**（P4 T2-3）：整份不读，按行窗口来。
        //
        // 为什么要在这里分叉而不是"读完整份再决定"：那正是"3 MB 日志打开卡几秒"
        // 的成因（一次 HTTP 拉 8 MiB + 解成几万个行对象 + 全篇 TextPainter）。
        await _loadChunkedFirstWindow(info);
      } else {
        final CodeEditingController? open = _buf.controller;
        setState(() {
          // 同一份文档已在别的窗格打开：预览 / 复制看到的是**共享缓冲**里那份，
          // 不是刚读回来的旧磁盘内容（reload 例外——那正是要回到盘上那一份）。
          _content = (open != null && !reload) ? open.text : info.content;
          _loadedSize = info.size;
          _truncated = info.truncated;
          _isBinary = info.binary || info.content.contains('\u0000');
          _isChunkedBrowse = false;
          _textSource = null;
          _isLoading = false;
        });
        _publishBufferReason();
        _prepareEditor(reload: reload);
        // 打开时如果带着"定位到第 N 行"的请求，现在内容到了，补一次（见 revealLine）
        unawaited(_applyPendingReveal());
      }
    } on Exception catch (e) {
      if (!mounted) return;
      setState(() {
        _error = e.toString().replaceFirst('Exception: ', '');
        _isLoading = false;
      });
    }
  }

  /// 加载 PDF（M7e 方案② + M8c 流式）：核心提供元信息与字节，渲染交给前端 pdfrx。
  ///
  /// 字节**流式下载到临时文件**再交给 pdfrx：`PdfViewer.file` 能按文件渐进加载，
  /// 几百 MB 的 PDF 不必先整个读进内存（旧的 `downloadFile` 会把整文件读进 RAM）。
  Future<void> _loadPdf() async {
    setState(() {
      _isLoading = true;
      _error = null;
    });
    try {
      final Map<String, dynamic> info = await ApiService.getPdfInfo(
        widget.workspaceId,
        widget.filePath,
        teamId: widget.teamId ?? '',
      );
      final String path = await ApiService.downloadFileToTemp(
        widget.workspaceId,
        widget.filePath,
        teamId: widget.teamId ?? '',
      );
      if (!mounted) return;
      _cleanupPdfTemp();
      setState(() {
        _totalPages = (info['total_pages'] as num?)?.toInt() ?? 0;
        _pdfPath = path;
        _isLoading = false;
      });
      _publishBufferReason();
    } on Exception catch (e) {
      if (!mounted) return;
      setState(() {
        _error = e.toString().replaceFirst('Exception: ', '');
        _isLoading = false;
      });
    }
  }

  /// base64 解码，兼容 data URI 前缀与空白字符
  Uint8List? _decodeBase64(String raw) {
    String s = raw.trim();
    // 去除 data URI 前缀（如 data:image/png;base64,xxxx）
    final int commaIdx = s.indexOf(',');
    if (s.startsWith('data:') && commaIdx >= 0) {
      s = s.substring(commaIdx + 1);
    }
    // 去除所有空白字符
    s = s.replaceAll(RegExp(r'\s'), '');
    if (s.isEmpty) return null;
    try {
      return base64Decode(s);
    } catch (_) {
      return null;
    }
  }

  /// 复制文件内容到剪贴板
  Future<void> _copyContent() async {
    await Clipboard.setData(ClipboardData(text: _content));
    if (!mounted) return;
    AppToast.auto(
      context,
      '已复制到剪贴板',
      duration: const Duration(seconds: 2),
    );
  }

  /// 下载文件（单个文件，走流式 + 左栏「下载」列表）
  ///
  /// M8d：选保存目录后交给 [DownloadCenter] 后台流式落盘，进度与取消都在下载列表里。
  Future<void> _downloadFile() async {
    if (isMobile) {
      AppToast.auto(
        context,
        '移动端暂不支持保存到本地文件系统，请到桌面端下载',
      );
      return;
    }
    final String filename = widget.filePath.split('/').last;
    final String? dirPath = await FilePicker.getDirectoryPath(
      dialogTitle: '选择保存目录',
    );
    if (dirPath == null || dirPath.isEmpty) return;
    if (!mounted) return;
    final String savePath = '$dirPath${Platform.pathSeparator}$filename';
    unawaited(
      DownloadCenter.instance.startFileDownload(
        workspaceId: widget.workspaceId,
        path: widget.filePath,
        savePath: savePath,
        name: filename,
        sourceTeam: widget.teamName ?? '',
        sourceTeamId: widget.teamId ?? '',
        teamId: widget.teamId ?? '',
      ),
    );
    AppToast.auto(context, '已加入下载列表：$filename');
  }

  @override
  Widget build(BuildContext context) {
    // 用户 2026-10-19：「文件浏览页有一个标签了，旧的就可以去掉了（相应功能右键标签）」
    // ——多文件 tab 条上已经有文件名，旧头部（文件名 / 路径 / 预览源码 / 复制 / 下载 /
    // 刷新）整个退场：文件级动作改由文件面板的 **tab 右键菜单** 提供（file_panel 的
    // _showTabMenu），本控件只负责把内容摆出来。
    return Container(
      color: Theme.of(context).colorScheme.surface,
      child: Column(
        children: [
          // 非阻断的窗格提示（同文件双开：说明两侧共享同一份缓冲，不挡编辑）
          if (widget.paneNotice.isNotEmpty) _buildPaneNotice(),
          // 查找 / 替换条（Ctrl+F / Ctrl+H）：插在正文**上方**，不覆盖内容
          _buildFindBarIfOpen(),
          // 内容区域
          Expanded(child: _buildBody()),
        ],
      ),
    );
  }

  /// 窗格提示条：一条**不挡编辑**的说明（与只读提示条的区别是谁都能继续写）
  Widget _buildPaneNotice() {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
      color: cs.primary.withValues(alpha: 0.08),
      child: Row(
        children: <Widget>[
          Icon(Icons.sync_alt, size: 13, color: cs.primary),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              widget.paneNotice,
              style: TextStyle(fontSize: 11, color: cs.primary),
            ),
          ),
        ],
      ),
    );
  }

  /// ===== 文件 tab 右键菜单（file_panel）用的公开只读口 =====
  ///
  /// 旧头部退场后，预览/源码、复制、重新加载这些文件级动作挂在 tab 的右键菜单上
  /// （file_panel 的 _showTabMenu）；菜单要按「此刻能不能做」取舍条目，就问这里。
  /// 有没有未保存的改动（tab 上的脏点与「保存」菜单项都看它；改动本身在共享缓冲里）
  bool get isDirty => _dirty;

  /// 能不能切换预览/源码（Markdown / SVG，且加载成功）
  bool get canTogglePreview {
    if (_isLoading || _error != null) return false;
    final FileKind kind = _kind;
    return kind == FileKind.markdown || kind == FileKind.svg;
  }

  /// 当前是不是预览态（决定菜单写「切到源码」还是「切到预览」）
  bool get showingPreview => _showPreview;

  /// 现在有没有内容可复制
  bool get canCopyContent =>
      !_isLoading && _error == null && _content.isNotEmpty;

  /// 能不能重新读盘（PDF / Office 没有源码可重读）
  bool get canReload =>
      _kind != FileKind.pdf && _kind != FileKind.office && !_isLoading;

  /// 切预览/源码（仅 Markdown / SVG；不能切时不动）
  void togglePreview() {
    if (!canTogglePreview) return;
    setState(() => _showPreview = !_showPreview);
  }

  /// 复制全文到剪贴板（tab 右键菜单入口）
  Future<void> copyContent() => _copyContent();

  /// 重新读盘，放弃未保存的改动（tab 右键菜单入口；与旧头部「刷新」同一语义）
  Future<void> reloadFromDisk() => _loadContent(reload: true);

  /// 有未保存的改动就保存（tab 右键菜单入口）
  Future<bool> saveIfDirty() async {
    if (!_dirty) return true;
    return _save();
  }

  /// 构建内容主体
  ///
  /// 根据加载状态与文件种类分别展示对应视图。
  ///
  /// **投影**：种类（[FileKind]，全站唯一判定）→ 本窗格的渲染分支。
  /// 表里没点的种类（archive / audio / video / imageOther）落到 `_buildCodeView`
  /// 的文本兜底——这是**今天的行为**（P3 会用「二进制文件不支持查看」卡收口）。
  Widget _buildBody() {
    final FileKind kind = _kind;
    if (_isLoading) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_error != null) {
      return _buildErrorView(_error!);
    }
    switch (kind) {
      case FileKind.image:
        return _buildImageView();
      case FileKind.markdown:
        return _showPreview ? _buildMarkdownPreview() : _buildCodeView();
      case FileKind.svg:
        return _showPreview ? _buildSvgPreview() : _buildCodeView();
      case FileKind.pdf:
        return _buildPdfView();
      case FileKind.office:
        return _buildOfficeView();
      // 二进制（用户 2026-12-07 拍板 D1：树里不隐藏，点开显示「二进制文件不支持查看」）。
      //
      // 判定**不在这里重扫字节**：种类层面的（图片 / 压缩包 / 音视频 / Office …）
      // 由 [FileKind.isBinaryKind] 说，落到"未知类型"的那些看内容（`_isBinary`，
      // 前 4 KB 有 NUL ⇒ 二进制，扩展名骗人的文件也不会被渲染成乱码）。
      // 两条都是"这一份内容不能当文本看待"，所以给同一张卡。
      case FileKind.imageOther:
      case FileKind.archive:
      case FileKind.audio:
      case FileKind.video:
        return _buildBinaryView();
      case FileKind.directory:
      case FileKind.text:
      case FileKind.code:
      case FileKind.unknown:
        if (_isBinary) return _buildBinaryView();
        return _buildCodeView();
    }
  }

  /// 着色语言（按扩展名；认不出来是纯文本语言，不着色）
  CodeLanguage get _language => languageForPath(widget.filePath);

  /// 这个文件**允许**编辑吗：只看类型与内容特征，不看控制器是否就绪。
  ///
  /// 拒绝的四类情况（见 lib/README.md 不变量 12）：图片 / PDF / Office（复杂格式）、
  /// 被截断的大文件（写回去会把文件截短）、含 NUL 的二进制、以及外部显式传入的
  /// readOnly。**同文件双开不在其中**——那两个窗格共享同一份缓冲，两边都能编辑。
  bool get _editableFile =>
      _readOnlyReason.isEmpty && !_isLoading && _error == null;

  /// 只读原因（空串 = 可编辑）：外部强制只读优先；否则以共享缓冲里那条**跟着文件走**
  /// 的理由为准（同一个文件的两个窗格同一条），缓冲里还没有就按当前已知信息自己算一条。
  String get _readOnlyReason {
    if (widget.readOnly) {
      return widget.readOnlyReason.isEmpty ? '只读打开' : widget.readOnlyReason;
    }
    final String shared = _buf.readOnlyReason;
    return shared.isNotEmpty ? shared : _documentReadOnlyReason;
  }

  /// 这份**文档自身**不能编辑的原因（空串 = 可编辑）；外部 readOnly 不在这里判
  String get _documentReadOnlyReason {
    switch (_kind) {
      case FileKind.image:
        return '图片不支持编辑';
      case FileKind.pdf:
        return 'PDF 不支持编辑（复杂格式不在编辑范围内，需要下载后用专用工具改）';
      case FileKind.office:
        return 'Office 文档不支持编辑（复杂格式不在编辑范围内，需要下载后用专用工具改）';
      // 其余种类今天都按文本兜底打开，只受"内容层面"的两条闸门约束
      // （被截断 / 含 NUL）；这是合并前三张表里 unknown 分支的既有口径。
      case FileKind.directory:
      case FileKind.markdown:
      case FileKind.svg:
      case FileKind.text:
      case FileKind.code:
      case FileKind.imageOther:
      case FileKind.archive:
      case FileKind.audio:
      case FileKind.video:
      case FileKind.unknown:
        if (_truncated) {
          return '文件较大，只预览了前一段：保存会把文件截短，因此只读（完整内容请下载）';
        }
        if (_isBinary) return '内容含二进制字节，按只读打开';
        return '';
    }
  }

  /// 把这条**跟着文件走**的只读理由记进共享缓冲：同一个文件的两个窗格用同一条理由，
  /// 而不是各算各的（值没变时缓冲不通知，所以不会多出一次重建）。
  ///
  /// 只在**异步**路径（加载完成之后）调用：写缓冲会通知另一个窗格重建，
  /// build 期间通知会撞上"build 期间 markNeedsBuild"，那种场合走
  /// [_publishBufferReasonAfterFrame]。
  void _publishBufferReason() {
    _buf.readOnlyReason = _documentReadOnlyReason;
  }

  /// 帧后再把只读理由记进共享缓冲（initState / didUpdateWidget / _startLoad 跑在 build 里）。
  ///
  /// 到帧后**重算**一次（此时加载结果可能已经落地），值没变时缓冲自己就不通知。
  void _publishBufferReasonAfterFrame() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _publishBufferReason();
    });
  }

  /// 造 / 更新编辑器控制器（可编辑时才有）。
  ///
  /// **控制器只建一次**：同一个文件在第二个窗格里打开时缓冲里已经有控制器了，必须复用
  /// （另一个窗格可能已经在编辑），绝不能用刚读回来的磁盘内容把它重建或清掉。
  /// [reload] = 刷新 /「放弃我的改动并刷新」：这时才允许用磁盘内容覆盖，
  /// 两个窗格一起回到盘上那一份。
  void _prepareEditor({bool reload = false}) {
    if (!_editableFile) return;
    final CodeEditingController? open = _editor;
    if (open == null) {
      // 走 _editor 的 setter：控制器归共享缓冲所有（换文件 / 换窗格都不在这里释放）
      _editor = CodeEditingController(language: _language, text: _content);
      return;
    }
    if (!reload) return;
    open.text = _content;
    _buf.dirty = false;
  }

  /// Ctrl/Cmd+S 保存；其它按键一律不拦（回车、Tab、撤销都留给文本域自己）
  KeyEventResult _handleEditorKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    if (event.logicalKey != LogicalKeyboardKey.keyS) {
      return KeyEventResult.ignored;
    }
    final Set<LogicalKeyboardKey> pressed =
        HardwareKeyboard.instance.logicalKeysPressed;
    final bool modifier = pressed.contains(LogicalKeyboardKey.controlLeft) ||
        pressed.contains(LogicalKeyboardKey.controlRight) ||
        pressed.contains(LogicalKeyboardKey.metaLeft) ||
        pressed.contains(LogicalKeyboardKey.metaRight);
    if (!modifier) return KeyEventResult.ignored;
    unawaited(_save());
    return KeyEventResult.handled;
  }

  /// 保存当前内容；返回是否已保存。
  ///
  /// [force] = 覆盖保存（外部改动确认之后）；[silent] = 自动保存，成功不弹提示。
  Future<bool> _save({bool force = false, bool silent = false}) async {
    final CodeEditingController? editor = _editor;
    if (editor == null || _saving) return false;
    if (!_dirty && !force) return true;
    _saving = true;
    String content;
    try {
      // **懒加载保护**：控制器里可能只有前 N 块，直接写回去会把文件截短。
      // 保存前把剩余块补齐，拼在**用户已编辑的文本**后面（前段改动原样保留）。
      content = await _completeTextForSave(editor.text);
    } on TextSourceException catch (e) {
      _saving = false;
      if (!silent) _toast(e.message);
      return false;
    }
    try {
      final int written = await ApiService.saveFileContent(
        widget.workspaceId,
        widget.filePath,
        content,
        teamId: widget.teamId ?? '',
        ifSize: force ? null : _loadedSize,
        force: force,
      );
      _saving = false;
      if (mounted) {
        setState(() {
          _dirty = false;
          _loadedSize = written;
          _truncated = false;
        });
      }
      if (!silent) _toast('已保存（$written 字节）');
      return true;
    } on FileWriteConflict catch (conflict) {
      if (!mounted) {
        _saving = false;
        return false;
      }
      // 冲突框挂着期间保持 _saving：用户还在决定，别让失焦保存插一次进来。
      // 但**重试之前必须先放开**，否则覆盖保存会被自己挡掉（_saving 还是 true）。
      final String action = await _askConflict(conflict);
      _saving = false;
      if (action == 'overwrite') return _save(force: true);
      if (action == 'reload') await _loadContent(reload: true);
      return false;
    } catch (error) {
      _saving = false;
      final String reason = error.toString().replaceFirst('Exception: ', '');
      // 旧头部的状态行没了：失败原因只剩 AppToast，静默自动保存失败也要让人看见
      if (mounted) setState(() {});
      _toast('保存失败：$reason');
      return false;
    }
  }

  /// 409 冲突问用户：返回 'overwrite' / 'reload' / 'cancel'（由调用方决定下一步）
  Future<String> _askConflict(FileWriteConflict conflict) async {
    final String size = conflict.missing
        ? '文件已不存在'
        : '${conflict.currentSize} 字节';
    final String? choice = await showDialog<String>(
      context: context,
      builder: (BuildContext context) => AlertDialog(
        title: const Text('文件已被外部修改'),
        content: Text(
          '${conflict.detail}\n\n磁盘上的当前内容：$size\n你手上的改动：${_editor?.text.length ?? 0} 字符',
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(context).pop('cancel'),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.of(context).pop('reload'),
            child: const Text('放弃我的改动并刷新'),
          ),
          TextButton(
            onPressed: () => Navigator.of(context).pop('overwrite'),
            child: const Text('覆盖保存'),
          ),
        ],
      ),
    );
    return choice ?? 'cancel';
  }

  /// 离开当前文件前的收尾（关窗格 / 换文件 / 关查看器都走它）。
  ///
  /// 开着失焦保存：静默写回，返回写成功与否；关着：问一次（保存 / 不保存 / 取消）。
  Future<bool> confirmLeave() async {
    if (!_dirty) return true;
    if (EditorSettings.instance.saveOnBlur) return _save(silent: true);
    final String? choice = await showDialog<String>(
      context: context,
      builder: (BuildContext context) => AlertDialog(
        title: const Text('还有未保存的改动'),
        content: Text('$_fileName 有未保存的改动。'),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(context).pop('cancel'),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.of(context).pop('discard'),
            child: const Text('不保存'),
          ),
          TextButton(
            onPressed: () => Navigator.of(context).pop('save'),
            child: const Text('保存并继续'),
          ),
        ],
      ),
    );
    if (choice == 'save') return _save();
    return choice == 'discard';
  }

  /// dispose 里的静默补写：不能 setState、不需要回报。
  ///
  /// 参数全部显式传入：这个 future 可能在 State unmount 之后才跑完，那时不许再碰 widget。
  Future<void> _writeQuietly({
    required String workspaceId,
    required String teamId,
    required String path,
    required String content,
    required int ifSize,
  }) async {
    try {
      await ApiService.saveFileContent(
        workspaceId,
        path,
        content,
        teamId: teamId,
        ifSize: ifSize,
      );
    } catch (_) {
      // 关窗格时的补写失败只能放弃：此刻已经没有界面可以提示了
    }
  }

  /// 轻提示（保存成功 / 失败兜底）
  void _toast(String message) {
    if (!mounted) return;
    AppToast.auto(context, message, duration: const Duration(seconds: 2));
  }

  /// 错误视图（含重试按钮）
  Widget _buildErrorView(String message) {
    final cs = Theme.of(context).colorScheme;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.error_outline, size: 40, color: Color(0xFFEF4444)),
            const SizedBox(height: 8),
            Text(
              message,
              style: TextStyle(color: cs.outline, fontSize: 13),
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 16),
            OutlinedButton.icon(
              onPressed: _loadContent,
              icon: const Icon(Icons.refresh, size: 16),
              label: const Text('重试'),
              style: OutlinedButton.styleFrom(
                foregroundColor: cs.primary,
                side: BorderSide(color: cs.primary),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// 文本视图（等宽字体）——源码模式：左侧**行号槽** + 右侧正文。
  ///
  /// 可编辑是带高亮的文本域，只读是**同一份**着色 span 的 SelectableText.rich；两边
  /// 都有行号。图片 / PDF / Office 与 Markdown / SVG **预览**走各自的分支，没有行号。
  ///
  /// 行号必须与正文**同一套度量**（同一 TextStyle / textScaler / 内容宽度），见
  /// [CodeGutterLayout]：正文是软换行的，一条逻辑行可能占多个视觉行，量宽差几像素就会
  /// 挪动折行点、整块数字跟着错位（lib/README.md 不变量 12）。
  /// 把视图**定位到第 [line] 行**（1 基），可选把它们**框选住**。
  ///
  /// 为什么要有它（用户 2026-12-06）：工具行 / 详情页的「打开 <文件名>」是"去看**这次
  /// 改动的那一行**"，只把文件打开等于把人丢在两千行的开头。
  ///
  /// [select] = 到位后**框选整行**（用户：「edit 改成点文件名打开文件并定位到对应行
  /// （对应行要框选）」「read 工具导航后对应行也要框选」）：可编辑正文给出真实选区
  /// （整行文本被选中），只读正文用整行底色近似（[SelectableText] 没法程序化选中）。
  ///
  /// [needle] = 行号事先不知道时的锚点（`edit` 的 `new_text`）：内容加载完后在文件里
  /// 现找一次，找到哪行就定位哪行——比在点击处同步读文件更省事，读的还是用户马上要看的
  /// 那份内容。
  ///
  /// 文件还在加载就把这些记下来（[_pendingRevealLine] 等），加载完成后由
  /// [_loadContent] 补一次。
  Future<void> revealLine(
    int line, {
    bool select = false,
    String needle = '',
  }) async {
    if (line <= 0 && needle.isEmpty) return;
    _pendingRevealLine = line > 0 ? line : 0;
    _pendingRevealNeedle = needle;
    _pendingRevealSelect = select;
    // Markdown / SVG 默认停在预览（预览里没有行号可言）：要看某一行就得切回源码视图
    if (_showPreview && canTogglePreview) {
      setState(() {
        _showPreview = false;
      });
    }
    await _applyPendingReveal();
  }

  /// 落地待定位行；加载没完 / 出错就留到下一次（内容到了会再调一次）。
  Future<void> _applyPendingReveal() async {
    if (!mounted || _isLoading || _error != null) return;
    if (_pendingRevealLine <= 0 && _pendingRevealNeedle.isEmpty) return;
    // 内容刚 setState 出来：等这一帧把文本域 / 只读正文建出来，才有滚动范围与可用宽度
    await WidgetsBinding.instance.endOfFrame;
    if (!mounted) return;
    final CodeEditingController? editor = _editor;
    final bool editable = _editableFile && editor != null;
    final String text = editable ? editor.text : _content;
    // 锚点 → 行号（`edit` 的行内点击走这条：它事先不知道改动落在第几行）
    int line = _pendingRevealLine;
    if (line <= 0 && _pendingRevealNeedle.isNotEmpty) {
      line = _lineOfNeedle(text, _pendingRevealNeedle);
    }
    final bool select = _pendingRevealSelect;
    _pendingRevealLine = 0;
    _pendingRevealNeedle = '';
    _pendingRevealSelect = false;
    if (line <= 0) return;
    if (editable) {
      final int start = _lineStartOffsetIn(text, line);
      final int end = _lineEndOffsetIn(text, start);
      editor.selection = select
          ? TextSelection(baseOffset: start, extentOffset: end)
          : TextSelection.collapsed(offset: start);
      // 文本域拿到焦点后会自己把光标（或选区）滚进视野：软换行的行高由它自己算更准
      _editorFocus.requestFocus();
      return;
    }
    if (select) {
      setState(() {
        _selectedLine = line;
      });
    }
    _scrollToLine(line);
  }

  /// [needle] 在第几行（1 基；找不到 = 0）。
  ///
  /// 与核心 `edit` 同一套换行兼容口径：文件可能是 CRLF、模型给的是 LF，所以两边都
  /// 归一到 LF 再比；行号按归一后的文本数（逻辑行号不受换行符风格影响）。
  static int _lineOfNeedle(String text, String needle) {
    final String hay = _toLf(text);
    final String target = _toLf(needle);
    if (target.isEmpty) return 0;
    final int index = hay.indexOf(target);
    if (index < 0) return 0;
    int line = 1;
    for (int i = 0; i < index; i++) {
      if (hay.codeUnitAt(i) == 0x0A) line++;
    }
    return line;
  }

  static String _toLf(String text) =>
      text.contains('\r') ? text.replaceAll('\r\n', '\n').replaceAll('\r', '\n') : text;

  /// 只读正文：按**与正文同一套度量**算出目标行的位置再跳。
  ///
  /// 不能按"行号 × 行高"估：软换行让每行高度都可能不同（一行长代码能占 3 个视觉行），
  /// 估出来的位置会差出几屏。所以借 [CodeGutterMeasurer]（行号槽用的就是它）量到那一行为止。
  void _scrollToLine(int line) {
    if (!_codeScroll.hasClients || _codeTextWidth <= 0) return;
    final CodeGutterMeasurer measurer = CodeGutterMeasurer(
      text: _content,
      style: _codeTextStyle(Theme.of(context).colorScheme),
      maxWidth: _codeTextWidth,
      textScaler: MediaQuery.textScalerOf(context),
    );
    // + 正文的 contentPadding.top：measurer 的坐标从文本块顶边算起
    final double top = measurer.topOfLine(line) + kCodeViewPadding;
    final double viewport = _codeScroll.position.viewportDimension;
    // 目标行放在视口上缘往下 1/4 处：上面留几行上下文，看得出"这里是怎么走到这一步的"
    final double target = (top - viewport * 0.25).clamp(
      0.0,
      _codeScroll.position.maxScrollExtent,
    );
    _codeScroll.jumpTo(target);
  }

  /// 第 [line] 行（1 基）行首在 [text] 里的字符偏移（越界收到开头 / 末尾）。
  static int _lineStartOffsetIn(String text, int line) {
    if (line <= 1) return 0;
    int seen = 1;
    for (int i = 0; i < text.length; i++) {
      if (text.codeUnitAt(i) != 0x0A) continue;
      seen++;
      if (seen == line) return i + 1;
    }
    return text.length;
  }

  /// 从 [start]（行首）到行尾的偏移（**不含换行符**）——框选整行用这个区间。
  static int _lineEndOffsetIn(String text, int start) {
    if (start >= text.length) return text.length;
    final int nl = text.indexOf('\n', start);
    return nl < 0 ? text.length : nl;
  }

  /// 代码正文的文本样式（行号槽、正文、只读正文、跳行度量**四处共用这一份**）。
  TextStyle _codeTextStyle(ColorScheme cs) => TextStyle(
    fontSize: 13,
    height: 1.5,
    fontFamily: 'Consolas',
    fontFamilyFallback: const <String>['Cascadia Mono', 'monospace'],
    color: cs.onSurface,
  );

  Widget _buildCodeView() {
    if (_content.isEmpty && !_editableFile) {
      return Center(
        child: Text(
          '文件内容为空',
          style: TextStyle(
            color: Theme.of(context).colorScheme.outline,
            fontSize: 13,
          ),
        ),
      );
    }
    final CodeEditingController? editor = _editor;
    final bool editable = _editableFile && editor != null;
    // 文本变了行号就得跟着变，而可编辑时文本变化的**唯一来源**是控制器：TextField 自己
    // 会重建，但行号槽在文本域外面，得有人告诉它。整块代码区挂在控制器上重建即可
    // （位置与类型不变，文本域的 Element / 状态照旧复用，光标与输入法不受影响）。
    if (editable) {
      return ListenableBuilder(
        listenable: editor,
        builder: (BuildContext context, Widget? child) =>
            _buildCodeArea(editor: editor, editable: true),
      );
    }
    return _buildCodeArea(editor: editor, editable: false);
  }

  /// 代码区：左边行号槽，右边正文（可编辑 / 只读共用这一份布局与同一条滚动控制器）。
  ///
  /// 正文**内容宽度** = 窗格宽 − 行号槽宽 − 正文 contentPadding 左右 − 光标留白。
  /// 必须用 [LayoutBuilder] 拿真实窗格宽再逐项减掉，不能拿窗格宽直接量：软换行只认内容
  /// 宽度，差一点数字就整体错位（[CodeGutterLayout.compute] 的 maxWidth）。
  Widget _buildCodeArea({
    CodeEditingController? editor,
    required bool editable,
  }) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    final TextStyle baseStyle = _codeTextStyle(cs);
    final TextScaler textScaler = MediaQuery.textScalerOf(context);
    final String text = editable ? editor!.text : _content;
    final String reason = _readOnlyReason;
    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints constraints) {
        final double gutterWidth = _codeGutterWidth(text, baseStyle, textScaler);
        final double contentWidth = math.max(
          0.0,
          constraints.maxWidth -
              gutterWidth -
              2 * kCodeViewPadding -
              kCodeCaretMargin,
        );
        // 只读正文跳行时按这个宽度重量（见 _scrollToLine）：与正文折行点必须一致
        _codeTextWidth = contentWidth;
        final Widget area = Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            _CodeGutter(
              key: codeGutterKey,
              text: text,
              style: baseStyle,
              textScaler: textScaler,
              width: gutterWidth,
              contentWidth: contentWidth,
              viewportHeight: constraints.maxHeight,
              scrollController: _codeScroll,
              color: cs.onSurfaceVariant,
            ),
            Expanded(
              child: NotificationListener<ScrollNotification>(
                onNotification: _onCodeScroll,
                child: editable
                    ? _buildEditorField(cs, baseStyle, editor!)
                    : _buildReadOnlyText(baseStyle),
              ),
            ),
          ],
        );
        if (editable || reason.isEmpty) return area;
        // 只读时上面还有一条「为什么不能编辑」的提示条（行号槽跟着正文一起缩进到它下面）
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            _buildReadOnlyBanner(cs, reason),
            Expanded(child: area),
          ],
        );
      },
    );
  }

  /// 行号槽宽度：**最宽**的那个号（逻辑行数的位数）＋ 左右内边距。
  ///
  /// 只量一次几个字符：宽度定死之后槽宽不随滚动与文本内容抖，正文宽度也就不会跟着抖
  /// （否则折行点会在打字时来回跳）。
  ///
  /// 行数**手数换行符**而不是 `text.split('\n')`：后者每次重建都要分配一个 O(行数) 的
  /// 列表（敲一个键就重建一次，长文件上纯属白花的分配与内存）。
  double _codeGutterWidth(String text, TextStyle style, TextScaler textScaler) {
    final int digits = '${_logicalLineCount(text)}'.length;
    final TextPainter painter = TextPainter(
      text: TextSpan(text: '0' * digits, style: style),
      textDirection: TextDirection.ltr,
      textScaler: textScaler,
    )..layout();
    final double width = painter.width;
    painter.dispose();
    return width + 2 * kCodeGutterPadding;
  }

  /// 逻辑行数（= 换行符个数 + 1；末尾换行会多算一条空行，与编辑器口径一致）。
  static int _logicalLineCount(String text) {
    int count = 1;
    for (int i = 0; i < text.length; i++) {
      if (text.codeUnitAt(i) == 0x0A) count++;
    }
    return count;
  }

  /// 可编辑正文：文本域（高亮控制器 + **行号槽共用**的那条滚动控制器）。
  ///
  /// expands + maxLines:null 让它铺满窗格并自己滚动。
  ///
  /// **外面不再包 Scrollbar**（用户 2026-12-13：「多了一个拇指」）：`TextField`
  /// 自身已经挂了滚动条（`ScrollBehavior` 给 EditableText 的那条），再包一层就是
  /// 两条拇指贴在同一个右边缘。要常驻就把**里面那条**做成常驻（`scrollbars: true`
  /// 是默认，`ScrollbarTheme` 里配 thumbVisibility），别在外面重复包。
  Widget _buildEditorField(
    ColorScheme cs,
    TextStyle baseStyle,
    CodeEditingController editor,
  ) {
    return Focus(
      onKeyEvent: _handleEditorKey,
      child: TextField(
          controller: editor,
          focusNode: _editorFocus,
          // 行号槽跟着这一条平移（见 [_CodeGutter]）：不能再挂第二个 Scrollable
          scrollController: _codeScroll,
          maxLines: null,
          expands: true,
          textAlignVertical: TextAlignVertical.top,
          style: baseStyle,
          cursorColor: cs.primary,
          // 编辑器自己的框由外层窗格画；这里必须显式清掉主题的 enabled/focused 边框
          // （只写 border: none 会被 inputDecorationTheme 覆盖回来，见 input_style.dart）
          decoration: kBorderlessInput.copyWith(
            isDense: true,
            contentPadding: const EdgeInsets.all(kCodeViewPadding),
          ),
          onChanged: (String _) {
            if (!_dirty) {
              setState(() {
                _dirty = true;
              });
            }
          },
      ),
    );
  }

  /// 只读正文：同样按语言着色（着色开关关掉就退回单色），可选可复制。
  ///
  /// 滚动控制器与行号槽共用：只读也一样要跟着滚。
  Widget _buildReadOnlyText(TextStyle baseStyle) {
    final bool highlight = EditorSettings.instance.highlight;
    final TextSpan span = _readOnlySpan(baseStyle, highlight: highlight);
    return Scrollbar(
      controller: _codeScroll,
      thumbVisibility: true,
      child: SingleChildScrollView(
        controller: _codeScroll,
        padding: const EdgeInsets.all(kCodeViewPadding),
        child: SelectableText.rich(span),
      ),
    );
  }

  /// 滚动时**不再触发补块**（用户 2026-12-13：改成后台连续加载）。
  ///
  /// 保留这个方法只是为了让 `NotificationListener` 有个稳定入口；真正的补块由
  /// [_pumpChunks] 那个后台链条一路拉到底。**不能**同时留两条补块路径：它们共享
  /// `loadNext()` 的游标，谁先抢到谁跳一块，表现为"有时拉、有时不拉"（实测）。
  bool _onCodeScroll(ScrollNotification notification) => false;

  /// 只读正文的 span：按语言着色；有**框住的行**时把那一行垫上底色。
  ///
  /// 为什么用底色而不是"选中它"：[SelectableText] 没有可编程选区，只读正文里的
  /// "框选整行"只能画出来。带选中行时按「前段 / 目标行 / 后段」切三段拼，目标行因此
  /// 退回单色（只读 + 截断的大文件本来就不保证着色，见 kHighlightMaxChars）——
  /// 换来的是"一眼看到改动在哪一行"。
  TextSpan _readOnlySpan(TextStyle baseStyle, {required bool highlight}) {
    final int? marked = _selectedLine;
    final int markStart =
        marked == null ? -1 : _lineStartOffsetIn(_content, marked);
    if (markStart < 0 || markStart >= _content.length) {
      return highlight
          ? buildCodeTextSpan(
              text: _content,
              language: _language,
              theme: CodeTheme.of(context),
              baseStyle: baseStyle,
            )
          : TextSpan(style: baseStyle, text: _content);
    }
    final int markEnd = _lineEndOffsetIn(_content, markStart);
    final Color cs = Theme.of(context).colorScheme.onSurface;
    final TextStyle hitStyle = baseStyle.copyWith(
      color: cs,
      backgroundColor: EditorSettings.instance.textHighlightColor.withValues(
        alpha: 0.22,
      ),
    );
    return TextSpan(
      style: baseStyle,
      children: <TextSpan>[
        TextSpan(text: _content.substring(0, markStart)),
        TextSpan(
          text: _content.substring(markStart, markEnd),
          style: hitStyle,
        ),
        TextSpan(text: _content.substring(markEnd)),
      ],
    );
  }

  /// 只读提示条：说清**为什么**不能编辑（不然用户只会觉得保存键坏了）
  Widget _buildReadOnlyBanner(ColorScheme cs, String reason) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      color: cs.surfaceContainerHighest.withValues(alpha: 0.5),
      child: Row(
        children: <Widget>[
          Icon(Icons.lock_outline, size: 13, color: cs.onSurfaceVariant),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              reason,
              style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant),
            ),
          ),
        ],
      ),
    );
  }

  /// 图片视图（支持缩放）
  Widget _buildImageView() {
    if (_imageBytes == null) {
      return _buildErrorView('图片数据为空');
    }
    return InteractiveViewer(
      child: Center(
        child: Image.memory(
          _imageBytes!,
          fit: BoxFit.contain,
          errorBuilder: (BuildContext ctx, Object error, StackTrace? stack) {
            return _buildErrorView('图片渲染失败：$error');
          },
        ),
      ),
    );
  }

  /// Markdown 预览视图
  ///
  /// 用户 2026-10-19：原先这里挂的是自绘的 [_MarkdownRenderer]，只认"标题 / 列表 /
  /// 引用 / 行内强调"这几样，**代码块画出来跟正文没区别（底色取的就是面板底色）、
  /// 表格整段当普通段落显示**。改成与中栏消息同源的 [MarkdownView]（内部仍是
  /// `MarkdownBody`）：代码块 / 表格 / 任务列表 / 嵌套列表都按 GitHub 口径渲染，
  /// 代码块带语言条与复制键，正文里的工作区路径可直接点开——一份渲染器、多处复用。
  Widget _buildMarkdownPreview() {
    if (_content.isEmpty) {
      return Center(
        child: Text(
          '文件内容为空',
          style: TextStyle(
            color: Theme.of(context).colorScheme.outline,
            fontSize: 13,
          ),
        ),
      );
    }
    // 用户 2026-10-19：「还有这个为什么又没给滑动条」——桌面端滚动条不自动常驻，
    // 预览这里显式包一条（与 tab 条 / 只读正文同一口径）。
    return Scrollbar(
      controller: _previewScroll,
      thumbVisibility: true,
      child: SingleChildScrollView(
        controller: _previewScroll,
        padding: const EdgeInsets.all(16),
        child: MarkdownView(
          data: _content,
          bodyHeight: 1.75,
          // Markdown 里的相对链接 / 路径按**当前文件所在目录**解析
          baseDir: workspacePathParent(widget.filePath),
        ),
      ),
    );
  }

  /// SVG 预览视图（暂显示提示 + 源码）
  Widget _buildSvgPreview() {
    // 同 Markdown 预览：桌面端显式给一条常驻滚动条
    return Scrollbar(
      controller: _previewScroll,
      thumbVisibility: true,
      child: SingleChildScrollView(
        controller: _previewScroll,
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: const Color(0xFFFEF3C7),
                borderRadius: BorderRadius.circular(AppRadius.sm),
                border: Border.all(color: const Color(0xFFF59E0B), width: 1),
              ),
              child: Row(
                children: const [
                  Icon(Icons.info_outline, size: 16, color: Color(0xFFF59E0B)),
                  SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      'SVG 预览需要 svg 包支持，当前显示源码',
                      style: TextStyle(fontSize: 12, color: Color(0xFF92400E)),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 12),
            SelectableText(
              _content,
              style: TextStyle(
                fontSize: 13,
                height: 1.5,
                fontFamily: 'monospace',
                color: Theme.of(context).colorScheme.onSurface,
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// PDF 视图（M7e：**前端渲染**，pdfrx/pdfium）
  ///
  /// 核心只给字节；滚动、缩放、翻页、文本选择复制都由 pdfrx 处理——比"核心逐页
  /// 渲染成 PNG"少一次往返，也不再需要自绘页码导航。
  Widget _buildPdfView() {
    final String? path = _pdfPath;
    if (path == null) return _buildErrorView('PDF 内容为空');
    return Column(
      children: [
        Expanded(
          child: PdfPreview(filePath: path, fileName: _fileName),
        ),
        Container(
          height: 34,
          width: double.infinity,
          padding: const EdgeInsets.symmetric(horizontal: 16),
          alignment: Alignment.centerLeft,
          decoration: BoxDecoration(
            color: Theme.of(context).colorScheme.surface,
            border: Border(
              top: BorderSide(color: Theme.of(context).dividerColor, width: 1),
            ),
          ),
          child: Text(
            _totalPages > 0 ? '$_totalPages 页 · 可滚动缩放、选中文字复制' : '可滚动缩放、选中文字复制',
            style: TextStyle(
              fontSize: 12,
              color: Theme.of(context).colorScheme.onSurfaceVariant,
            ),
          ),
        ),
      ],
    );
  }

  /// Office 视图（信息卡片 + 提示）
  Widget _buildOfficeView() {
    return _buildUnsupportedView(
      icon: Icons.description,
      tip: '此文件格式需要外部应用打开',
      typeLabel: 'Office 文档',
    );
  }

  /// 二进制文件（用户 2026-12-07 拍板 D1）：**明确说不支持查看**，而不是把字节
  /// 当文本渲染成一屏乱码。
  ///
  /// 三颗动作按分册 C §4 的表：下载 / 在文件资源管理器中显示 / 用默认程序打开。
  Widget _buildBinaryView() {
    return _buildUnsupportedView(
      icon: Icons.data_array,
      tip: '这是二进制文件（图片 / 压缩包 / 音视频 / 可执行体等），或内容里含 NUL 字节'
          '——按文本打开只会是一屏乱码，所以这里不渲染正文',
      typeLabel: _kind.label,
      headline: '二进制文件不支持查看',
      showReveal: true,
      showOpenWith: true,
    );
  }

  /// 不支持直接查看的文件信息卡片
  ///
  /// [headline] 是卡片正文上方那句"为什么不能看"的大字（空 = 不显示，只有文件名，
  /// 保持 Office 那一支的既有样子）；[showReveal] / [showOpenWith] 决定除「下载」
  /// 之外的两颗动作要不要出现——它们都走 [WorkspacePathService]（插座②），
  /// 算不出本机路径时**置灰并说明原因**，不是整颗消失。
  Widget _buildUnsupportedView({
    required IconData icon,
    required String tip,
    required String typeLabel,
    String headline = '',
    bool showReveal = false,
    bool showOpenWith = false,
  }) {
    final cs = Theme.of(context).colorScheme;
    final String? revealReason = showReveal || showOpenWith
        ? WorkspacePathService.unavailableReasonSync(
            teamId: widget.teamId ?? '',
            relativePath: widget.filePath,
          )
        : null;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 48, color: cs.outline),
            const SizedBox(height: 12),
            Text(
              _fileName,
              style: TextStyle(
                fontSize: 15,
                fontWeight: FontWeight.w600,
                color: cs.onSurface,
              ),
              textAlign: TextAlign.center,
            ),
            if (headline.isNotEmpty) ...<Widget>[
              const SizedBox(height: 6),
              Text(
                headline,
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                  color: cs.onSurfaceVariant,
                ),
                textAlign: TextAlign.center,
              ),
            ],
            const SizedBox(height: 8),
            _buildInfoRow('类型', typeLabel),
            _buildInfoRow('路径', widget.filePath),
            _buildInfoRow('扩展名', _extension.isEmpty ? '-' : _extension),
            const SizedBox(height: 16),
            Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: Theme.of(context).scaffoldBackgroundColor,
                borderRadius: BorderRadius.circular(AppRadius.sm),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    Icons.info_outline,
                    size: 16,
                    color: cs.onSurfaceVariant,
                  ),
                  const SizedBox(width: 8),
                  Flexible(
                    child: Text(
                      tip,
                      style: TextStyle(
                        fontSize: 12,
                        color: cs.onSurfaceVariant,
                      ),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 16),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              alignment: WrapAlignment.center,
              children: <Widget>[
                OutlinedButton.icon(
                  onPressed: _downloadFile,
                  icon: const Icon(Icons.download, size: 16),
                  label: const Text('下载文件'),
                  style: OutlinedButton.styleFrom(
                    foregroundColor: cs.primary,
                    side: BorderSide(color: cs.primary),
                  ),
                ),
                if (showReveal)
                  OutlinedButton.icon(
                    onPressed: revealReason == null
                        ? () => _revealInExplorer()
                        : null,
                    icon: const Icon(Icons.folder_open_outlined, size: 16),
                    label: Tooltip(
                      message: revealReason ?? '在文件资源管理器中显示',
                      child: const Text('在资源管理器中显示'),
                    ),
                  ),
                if (showOpenWith)
                  OutlinedButton.icon(
                    onPressed: revealReason == null
                        ? () => _openWithSystem()
                        : null,
                    icon: const Icon(Icons.open_in_new, size: 16),
                    label: Tooltip(
                      message: revealReason ?? '用系统默认程序打开',
                      child: const Text('用默认程序打开'),
                    ),
                  ),
              ],
            ),
            // 「置灰」必须连原因一起说，否则用户会以为按钮坏了（与菜单同口径）
            if (revealReason != null && (showReveal || showOpenWith)) ...<Widget>[
              const SizedBox(height: 8),
              ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 420),
                child: Text(
                  revealReason,
                  style: TextStyle(fontSize: 11, color: cs.outline),
                  textAlign: TextAlign.center,
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  /// 在系统文件管理器里打开所在文件夹并选中它（插座②，与菜单同一条能力）
  Future<void> _revealInExplorer() async {
    final String? error = await WorkspacePathService.revealInExplorer(
      teamId: widget.teamId ?? '',
      relativePath: widget.filePath,
    );
    if (!mounted || error == null) return;
    AppToast.auto(context, error);
  }

  /// 用系统默认程序打开（与"在资源管理器中显示"是两件事）
  Future<void> _openWithSystem() async {
    final String? error = await WorkspacePathService.openWithSystem(
      teamId: widget.teamId ?? '',
      relativePath: widget.filePath,
    );
    if (!mounted || error == null) return;
    AppToast.auto(context, error);
  }

  /// 信息行（标签 + 值）
  Widget _buildInfoRow(String label, String value) {
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text('$label：', style: TextStyle(fontSize: 12, color: cs.outline)),
          const SizedBox(width: 4),
          ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 240),
            child: Text(
              value,
              style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
              overflow: TextOverflow.ellipsis,
              maxLines: 1,
            ),
          ),
        ],
      ),
    );
  }
}

/// 源码视图左侧的**行号槽**（lib/README.md 不变量 12）。
///
/// 数字来自 [CodeGutterLayout]：它逐**视觉行**给出「这一行该画几号」，软换行的续行是
/// null（留空不画）。因此必须与正文用**同一套度量**排出来——同一 TextStyle、同一
/// textScaler、同一内容宽度——只要有一行折行，后面的号就整体错位。
///
/// 三条口径：
/// - **不参与命中与选择**（IgnorePointer + ExcludeSemantics）：它是贴在正文左边的标尺，
///   点它不该移动光标，选中正文也不该把行号一起选进去；
/// - **跟着正文那条滚动控制器平移**（不挂第二个 Scrollable：两个滚动体迟早不同步）；
/// - 布局**只在文本或宽度变了才重算**（缓存住，不是每帧算）。
class _CodeGutter extends StatefulWidget {
  const _CodeGutter({
    super.key,
    required this.text,
    required this.style,
    required this.textScaler,
    required this.width,
    required this.contentWidth,
    required this.viewportHeight,
    required this.scrollController,
    required this.color,
  });

  /// 正文文本（与正文同一个字符串：行号是按它量出来的）
  final String text;

  /// 正文的 TextStyle（行号共用它，字号与行高才对得上）
  final TextStyle style;

  /// 正文的 textScaler
  final TextScaler textScaler;

  /// 槽宽（含两侧内边距）
  final double width;

  /// 正文的**内容宽度**（[CodeGutterLayout.compute] 的 maxWidth）
  final double contentWidth;

  /// 视口高度（只建可见那一段的控件；无限高就全建）
  final double viewportHeight;

  /// 正文的滚动控制器（行号跟着它的 offset 平移）
  final ScrollController scrollController;

  /// 数字颜色（低调：cs.onSurfaceVariant）
  final Color color;

  @override
  State<_CodeGutter> createState() => _CodeGutterState();
}

class _CodeGutterState extends State<_CodeGutter> {
  /// 上一次的**增量测量器**与它的输入：只在文本 / 宽度 / 缩放 / 度量变了才换新的。
  ///
  /// 每帧重算等于每次滚动都跑一遍全篇 TextPainter（几千行就是几千次 layout），
  /// 而且敲一个键（文本变）就再来一遍——这正是"长文件卡、打字涩"的根。改成
  /// [_measurerFor] 拿一个可**增量**往下量的 [CodeGutterMeasurer]：换文件才换测量器，
  /// 打字时只重量看得见的那一段（见 [CodeGutterMeasurer]）。
  CodeGutterMeasurer? _measurer;
  String? _mText;
  double? _mWidth;
  TextScaler? _mScaler;
  TextStyle? _mStyle;

  /// 取（必要时新建）增量测量器：键 = 文本 + 内容宽度 + 缩放 + 字体度量。
  ///
  /// **文本只是尾部增长时复用已有测量结果**（[CodeGutterMeasurer.extendTail]）：
  /// 懒加载每追加一块就换新文本，早先这里直接新建测量器 ⇒ 每块都重切全文、重头量，
  /// 越拉越慢（用户 2026-12-13「打开那一刻」卡，实测 O(n²)）。
  /// 现在只量新增的那几行，成本与追加量成正比。
  CodeGutterMeasurer _measurerFor() {
    final CodeGutterMeasurer? cached = _measurer;
    final bool sameShape =
        cached != null &&
        _mWidth == widget.contentWidth &&
        _mScaler == widget.textScaler &&
        _mStyle == widget.style;
    if (sameShape) {
      if (_mText == widget.text) return cached;
      // 文本变了：**先试尾部追加**（懒加载的常见情形），失败再重建
      final CodeGutterMeasurer? extended = cached.extendTail(widget.text);
      if (extended != null) {
        _measurer = extended;
        _mText = widget.text;
        return extended;
      }
    }
    final CodeGutterMeasurer next = CodeGutterMeasurer(
      text: widget.text,
      style: widget.style,
      maxWidth: widget.contentWidth,
      textScaler: widget.textScaler,
    );
    _measurer = next;
    _mText = widget.text;
    _mWidth = widget.contentWidth;
    _mScaler = widget.textScaler;
    _mStyle = widget.style;
    return next;
  }

  /// 可见窗口：返回 [first, last) 与窗口第一行的纵向位置。
  ///
  /// 上下各留一屏（快速滚动时数字不会晚一帧才贴上）。行按下标递增排好序，线性扫一遍。
  /// 只扫**已量出**的那一段（[CodeGutterMeasurer.rows]）；调用方已先按需量到窗口底部，
  /// 所以这里看到的就是"该显示的那批"。
  (int, int, double) _window(CodeGutterMeasurer measurer, double offset) {
    final List<CodeGutterRow> rows = measurer.rows;
    final int count = rows.length;
    if (count == 0) return (0, 0, 0);
    final double height = widget.viewportHeight;
    if (!height.isFinite || height <= 0) return (0, count, 0);
    final double from = offset - height;
    final double to = offset + height + height;
    int first = 0;
    while (first < count &&
        rows[first].top + rows[first].height < from) {
      first++;
    }
    int last = first;
    while (last < count && rows[last].top <= to) {
      last++;
    }
    return (first, last, first < count ? rows[first].top : 0);
  }

  /// 一个视觉行：高度与正文那一个视觉行一致，行首画号（续行留空）。
  Widget _buildRow(CodeGutterRow row, TextStyle numberStyle) {
    if (row.number == null) return SizedBox(height: row.height);
    return SizedBox(
      height: row.height,
      child: Align(
        // 顶部对齐（不是居中）：同一套度量下数字的基线才与正文那一行一致
        alignment: Alignment.topRight,
        child: Padding(
          padding: const EdgeInsets.only(right: kCodeGutterPadding),
          child: Text(
            '${row.number}',
            style: numberStyle,
            textScaler: widget.textScaler,
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final CodeGutterMeasurer measurer = _measurerFor();
    final TextStyle numberStyle = widget.style.copyWith(color: widget.color);
    return SizedBox(
      width: widget.width,
      child: ClipRect(
        child: IgnorePointer(
          child: ExcludeSemantics(
            child: AnimatedBuilder(
              // 只跟着**正文那条**控制器重画：动画值就是滚动位置
              animation: widget.scrollController,
              builder: (BuildContext context, Widget? child) {
                final double offset = widget.scrollController.hasClients
                    ? widget.scrollController.offset
                    : 0;
                final double height = widget.viewportHeight;
                // **按需增量**测量：只量到看得见的那一段（上下各留一屏）。
                // 打开长文件只付第一屏的代价，往下滚才继续量——这是"懒加载"的核心。
                // 视口高度不定（测试里没给约束）就退回全篇，行为与旧实现一致。
                if (!height.isFinite || height <= 0) {
                  measurer.measureAll();
                } else {
                  measurer.measureUntilHeight(offset + height + height);
                }
                final (int first, int last, double firstTop) =
                    _window(measurer, offset);
                return OverflowBox(
                  // 行号列比视口高（只裁不报溢出）：裁剪由外层 ClipRect 做
                  alignment: Alignment.topCenter,
                  maxHeight: double.infinity,
                  child: Transform.translate(
                    // 正文顶部还有 contentPadding（代码视图 = 12），行号槽没有——要一起算；
                    // 再减去滚动偏移：正文往上滚多少，行号就往上走多少。
                    offset: Offset(0, kCodeViewPadding - offset + firstTop),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: <Widget>[
                        for (int i = first; i < last; i++)
                          _buildRow(measurer.rows[i], numberStyle),
                      ],
                    ),
                  ),
                );
              },
            ),
          ),
        ),
      ),
    );
  }
}

