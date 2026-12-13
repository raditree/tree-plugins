import 'dart:async';

import '../../io/api_service.dart';
import '../models/file_content.dart';

/// 「查看器怎么拿到文本」的**唯一插座**（P4 T2-3，分册 C §3 的 `TextSource`）。
///
/// 为什么要有这层抽象：大文件不该一次整份读进来，小文件却完全不必分段——但"哪个文件
/// 走哪条路"的判断**不该散在查看器里**。散着的后果本仓已经吃过（三张扩展名表）：阈值、
/// 分块大小、预取策略各写一遍，改一处漏两处。所以：
/// - 阈值 / 分块 / 预取全部集中在 [ChunkedTextSource]，查看器只认 [TextSource] 接口；
/// - [WholeTextSource] 就是今天的老路（**零行为变化**），小文件走它；
/// - 将来加"按需搜全文"、"跳转到任意行"也只需要改这一个文件。
///
/// 降级契约（主索引 §1 反直觉纪律 (b)）：分段读失败（插件没升级 / 端点不认参数 /
/// 断网）时，[ChunkedTextSource] 退回整份读（`loadAll`）；整份也失败才把异常抛给
/// 查看器，由它显示可读错误。**绝不画"看着能滚却没内容"的东西**。
abstract class TextSource {
  /// 文件总行数（分块源在第一块回来之后才知道；未知时返回 0）
  int get totalLines;

  /// 文件真实字节数（0 = 未知）
  int get byteSize;

  /// 插件判定的二进制（前端不重扫字节）
  bool get isBinary;

  /// 是否已经拿到全文（分块浏览态为 false，编辑前要靠 [loadAll]）
  bool get isComplete;

  /// 首个窗口（浏览态首屏）
  Future<TextWindow> loadFirst();

  /// 追加下一个窗口（往下滚）
  Future<TextWindow?> loadNext();

  /// 取**完整**全文（编辑闸门 / 小文件）。失败抛异常。
  Future<String> loadAll();

  /// 按行号取一段（保存前补齐剩余块用）。
  ///
  /// 与 [loadNext] 的区别：这个**不推进游标**——保存失败再保存不该从更后面开始。
  Future<String> loadRange({required int startLine, required int count});
}

/// 一次读取返回的窗口。
class TextWindow {
  const TextWindow({
    required this.text,
    required this.startLine,
    required this.totalLines,
    required this.atEnd,
    required this.truncated,
    required this.binary,
    required this.byteSize,
  });

  /// 这段文本（已按行切好，`\n` 连接）
  final String text;

  /// 这段从第几行开始（1 基）
  final int startLine;

  /// 文件总行数（0 = 插件没给）
  final int totalLines;

  /// 后面没有更多行了
  final bool atEnd;

  /// 后端按字节截断（内容不完整 ⇒ 不可编辑）
  final bool truncated;

  /// 二进制
  final bool binary;

  /// 文件真实字节数
  final int byteSize;
}

/// **小文件 / 老路**：一次整份读（与 P4 之前逐字节等价）。
class WholeTextSource implements TextSource {
  WholeTextSource({
    required this.workspaceId,
    required this.path,
    this.teamId = '',
  });

  final String workspaceId;
  final String path;
  final String teamId;

  String _text = '';
  bool _loaded = false;
  int _totalLines = 0;
  int _byteSize = 0;
  bool _binary = false;
  bool _truncated = false;

  @override
  int get totalLines => _totalLines;

  @override
  int get byteSize => _byteSize;

  @override
  bool get isBinary => _binary;

  @override
  bool get isComplete => _loaded && !_truncated;

  @override
  Future<TextWindow> loadFirst() async {
    final FileContentInfo info = await ApiService.getFileContentInfo(
      workspaceId,
      path,
      teamId: teamId,
    );
    _text = info.content;
    _byteSize = info.size;
    _binary = info.binary || info.content.contains('\u0000');
    _truncated = info.truncated;
    _totalLines = info.totalLines > 0 ? info.totalLines : _countLines(_text);
    _loaded = true;
    return TextWindow(
      text: _text,
      startLine: 1,
      totalLines: _totalLines,
      atEnd: true,
      truncated: _truncated,
      binary: _binary,
      byteSize: _byteSize,
    );
  }

  @override
  Future<TextWindow?> loadNext() async => null;

  @override
  Future<String> loadAll() async {
    if (_loaded) return _text;
    await loadFirst();
    return _text;
  }

  @override
  Future<String> loadRange({required int startLine, required int count}) async {
    // 整份源：手上就是全文，按行切一段返回（与分段源同语义，供保存补齐复用）
    if (!_loaded) await loadFirst();
    final List<String> lines = _text.split('\n');
    final int from = (startLine - 1).clamp(0, lines.length);
    final int to = (from + count).clamp(0, lines.length);
    if (from >= to) return '';
    return '${lines.sublist(from, to).join('\n')}\n';
  }

  static int _countLines(String text) {
    if (text.isEmpty) return 0;
    int count = 1;
    for (int i = 0; i < text.length; i++) {
      if (text.codeUnitAt(i) == 0x0A) count++;
    }
    // 末尾换行不算多一行（与 LineSplitter / 插件的 total_lines 同口径）
    if (text.endsWith('\n')) count--;
    return count;
  }
}

/// **大文件**：按行窗口拉取（浏览态只读、滚到底再拉下一块）。
///
/// 口径（分册 C §3 的表）：
/// - **每块 [kChunkLines]（100）行**，首屏就是第一块，后续块同节奏；
/// - 块的**行号偏移**由 [TextWindow.startLine] 给出，查看器据此把行号槽对齐到真实行号；
/// - [loadAll] 是**编辑闸门**：整份拉回来并校验未截断，才允许进编辑态
///   （拿分块内容写回去会把文件截短，这正是老 `truncated` 只读的理由）；
/// - 分段失败（参数不被认 / 网络抖）⇒ [loadFirst] 退回整份读，见 [_fallbackWhole]。
///
/// 为什么阈值定在 512 KiB：[ChunkedTextSource.shouldChunk] 一处判定，改只改这里。
class ChunkedTextSource implements TextSource {
  ChunkedTextSource({
    required this.workspaceId,
    required this.path,
    this.teamId = '',
    this.firstWindowLines = kFirstWindowLines,
    this.nextWindowLines = kNextWindowLines,
  });

  final String workspaceId;
  final String path;
  final String teamId;
  final int firstWindowLines;
  final int nextWindowLines;

  /// 分块阈值：超过它才走分段读（小文件走 [WholeTextSource]，零风险）
  ///
  /// **2026-12-13 从 512 KiB 降到 64 KiB**（用户实测：115 KB / 2721 行的 .dart
  /// 打开要 10s+ 且整个 UI 卡住）。根因不是 IO 也不是词法（基准实测词法只 25ms），
  /// 而是**全文布局**：`TextField` / `SelectableText` 要对 2700+ 行做一次同步布局，
  /// 叠加 2948 个子 span（高亮）与行号槽首量，一帧里干完整篇。
  ///
  /// 64 KiB ≈ 1300–2700 行，正好卡在"一帧能顺畅布局"与"要好几秒"之间；
  /// 它也低于着色上限 [kHighlightMaxChars]（128 KiB），于是"超大文件"与
  /// "超大可编辑文件"两条线不再有一大段重叠的灰区。
  static const int kChunkThresholdBytes = 64 * 1024;

  /// 每次拉取的行数（**每块 100 行**）
  ///
  /// 用户 2026-12-13：「每块 100 行，边加载边渲染」。首屏与后续用同一个块大小，
  /// 于是"首屏"就是"第一块"，不用维护两套数字、也不用在滚动时换节奏。
  static const int kChunkLines = 100;

  /// 首屏行数（= 第一块的行数；保留这个名字是为了让"首屏"这个概念仍有单一出处）
  static const int kFirstWindowLines = kChunkLines;

  /// 后续每块行数（与首屏同值：一条流水线、一个节奏）
  static const int kNextWindowLines = kChunkLines;

  /// 这个大小的文件该不该走分段读
  static bool shouldChunk(int byteSize) => byteSize > kChunkThresholdBytes;

  /// 已拉到的行数（1 基上的"最后一行"）
  int _loadedThroughLine = 0;

  int _totalLines = 0;
  int _byteSize = 0;
  bool _binary = false;
  bool _atEnd = false;

  /// 分段失败时退回的整份源（懒建）
  WholeTextSource? _fallbackWhole;

  @override
  int get totalLines => _totalLines;

  @override
  int get byteSize => _byteSize;

  @override
  bool get isBinary => _binary;

  @override
  bool get isComplete => false; // 分块源本身永远"不完整"，完整要靠 loadAll

  @override
  Future<TextWindow> loadFirst() async {
    try {
      return await _fetch(startLine: 1, lineCount: firstWindowLines);
    } catch (_) {
      // 降级：插件没升级 / 端点不认参数 / 网络抖 ⇒ 说明这份文件其实读不成分块，
      // 退回整份读（老路确定可用）。整份也失败就把异常抛给查看器。
      final WholeTextSource whole = WholeTextSource(
        workspaceId: workspaceId,
        path: path,
        teamId: teamId,
      );
      _fallbackWhole = whole;
      return whole.loadFirst();
    }
  }

  @override
  Future<TextWindow?> loadNext() async {
    if (_atEnd) return null;
    if (_fallbackWhole != null) return null;
    return _fetch(
      startLine: _loadedThroughLine + 1,
      lineCount: nextWindowLines,
    );
  }

  @override
  Future<String> loadAll() async {
    final WholeTextSource? fallback = _fallbackWhole;
    if (fallback != null) return fallback.loadAll();
    // 编辑闸门：**不带**行参数（= 整份），并校验未截断
    final FileContentInfo info = await ApiService.getFileContentInfo(
      workspaceId,
      path,
      teamId: teamId,
    );
    if (info.truncated) {
      throw TextSourceException(
        '文件较大，只读到了前一段（${_mb(info.size)}）：完整内容请下载后用专用工具编辑',
      );
    }
    if (info.binary || info.content.contains('\u0000')) {
      throw TextSourceException('内容含二进制字节，不能作为文本编辑');
    }
    return info.content;
  }

  @override
  Future<String> loadRange({required int startLine, required int count}) async {
    final FileContentInfo info = await ApiService.getFileContentInfo(
      workspaceId,
      path,
      teamId: teamId,
      startLine: startLine,
      lineCount: count,
    );
    return info.content;
  }

  Future<TextWindow> _fetch({
    required int startLine,
    required int lineCount,
  }) async {
    final FileContentInfo info = await ApiService.getFileContentInfo(
      workspaceId,
      path,
      teamId: teamId,
      startLine: startLine,
      lineCount: lineCount,
    );
    final String text = info.content;
    final int linesInThisWindow =
        text.isEmpty ? 0 : '\n'.allMatches(text).length + (text.endsWith('\n') ? 0 : 1);
    if (startLine == 1) {
      _byteSize = info.size;
      _binary = info.binary;
      _totalLines = info.totalLines;
    }
    if (linesInThisWindow > 0) {
      _loadedThroughLine = startLine + linesInThisWindow - 1;
    }
    // atEnd 的判据：插件给了总行数就用它；没给就看这次有没有拉满
    final bool atEnd = _totalLines > 0
        ? _loadedThroughLine >= _totalLines
        : linesInThisWindow < lineCount;
    _atEnd = atEnd;
    return TextWindow(
      text: text,
      startLine: startLine,
      totalLines: _totalLines,
      atEnd: atEnd,
      truncated: info.truncated,
      binary: info.binary,
      byteSize: info.size > 0 ? info.size : _byteSize,
    );
  }

  static String _mb(int bytes) =>
      '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
}

/// `TextSource` 层的可读异常（查看器直接显示 message）
class TextSourceException implements Exception {
  const TextSourceException(this.message);
  final String message;
  @override
  String toString() => message;
}

/// 按"已知字节数"挑一个实现（**唯一**的"该不该分段"判断入口）。
///
/// 查看器在拿不到 size 的时候（首帧）先按小文件起一个 [WholeTextSource]，
/// 读到 size 之后再按 [ChunkedTextSource.shouldChunk] 决定要不要换成它——
/// 所以这个工厂只需要管"已经知道大小"的情形。
TextSource textSourceFor({
  required String workspaceId,
  required String path,
  required String teamId,
  required int byteSize,
}) {
  if (ChunkedTextSource.shouldChunk(byteSize)) {
    return ChunkedTextSource(
      workspaceId: workspaceId,
      path: path,
      teamId: teamId,
    );
  }
  return WholeTextSource(
    workspaceId: workspaceId,
    path: path,
    teamId: teamId,
  );
}

/// 分段阈值（查看器在"还没读到 size"时给个保守决策用）
int get kChunkedLoadThreshold => ChunkedTextSource.kChunkThresholdBytes;

/// 首屏 / 每块行数（查看器要按它算"还差多少行没拉"）
int get kFirstChunkLines => ChunkedTextSource.kFirstWindowLines;
