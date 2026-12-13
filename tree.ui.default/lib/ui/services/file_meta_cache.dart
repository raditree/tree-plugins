/// 工作区文件的**元信息与图片字节**缓存（P5 的内嵌卡数据源）。
///
/// 为什么需要缓存层而不是让 `MdEmbedCard` 各自发请求：
/// 1. **一次目录列举拿全同目录文件的 size/type**（分册 E §2 的口径）——
///    一条消息里挂了 5 个附件卡，如果每张卡各发一次 `content` 只为取 `size`，
///    切一次会话就是 5 次 HTTP；按目录列举一次就够（与文件树同一条端点）；
/// 2. 滚动 / 流式帧会反复重建消息，没有缓存就是每帧发请求（本仓红线：
///    build 里不许跑 IO，见 `lib/README.md` 不变量 12/43）。
///
/// **降级契约**（主索引 §1 反补丁纪律 (b)）：拿不到就返回 null，调用方
/// （`MdEmbedCard`）退化成"只有文件名 + 种类"的卡——绝不显示假大小、也不画
/// "看着能点却没反应"的东西。
///
/// 缓存键：`(workspaceId, 目录)` 一个 in-flight future；`(workspaceId, 文件)` 一个
/// 图片字节。工作区切换（`workspaceId` 变）时旧的键自然失配，不会串台。
library;

import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../../io/api_service.dart';
import '../models/file_content.dart';
import '../models/file_listing.dart';
import '../models/file_node.dart';
import 'file_kind.dart';

/// 一个工作区文件的**只读事实**（全部来自既有端点，没有第二套判定）。
@immutable
class FileMeta {
  const FileMeta({
    required this.path,
    required this.name,
    required this.size,
    required this.modified,
    required this.kind,
  });

  /// 工作区相对路径（与 `FileNode.path` 同口径）。
  final String path;

  /// 文件名（不含目录）。
  final String name;

  /// 字节数（0 = 空文件**或**核心没给；用 [hasSize] 区分"空"与"未知"时要注意
  /// 这里只能表达"没有可用大小"，所以卡片对 0 不显示大小）。
  final int size;

  /// 修改时间（核心回的字符串，原样带着，UI 不解析）。
  final String modified;

  /// 种类（**唯一判定**，见 `file_kind.dart`）。
  final FileKind kind;

  /// 有没有可用的大小（0 字节不显示"0 B"：空文件不靠大小表达信息，
  /// 而且与"未知"分不开）。
  bool get hasSize => size > 0;

  /// 人话大小（[hasSize] 为假时是空串，调用方据此不显示）。
  String get formattedSize => formatFileSize(size);
}

/// 字节数 → 人话（`512 B` / `1.2 KB` / `3.4 MB` / `1.1 GB`）。
///
/// 与 [FileNode.formattedSize] 同口径（那里是实例方法、且目录回 `-`）——
/// 内嵌卡要的是"任意字节数 → 一段文本"的纯函数，所以单独一份；两处取值一致由
/// `test/markdown_embed_test.dart` 的对照用例钉住（不是靠注释约定）。
String formatFileSize(int bytes) {
  if (bytes <= 0) return '';
  const int kb = 1024;
  const int mb = kb * 1024;
  const int gb = mb * 1024;
  if (bytes >= gb) return '${(bytes / gb).toStringAsFixed(1)} GB';
  if (bytes >= mb) return '${(bytes / mb).toStringAsFixed(1)} MB';
  if (bytes >= kb) return '${(bytes / kb).toStringAsFixed(1)} KB';
  return '$bytes B';
}

/// 文件元信息 / 图片字节的唯一入口（全站一份缓存）。
class FileMetaCache {
  FileMetaCache._();

  /// 全局单例：内嵌卡遍布中栏与右栏，没有理由各持一份。
  static final FileMetaCache instance = FileMetaCache._();

  /// 目录列举结果的缓存上限（一屏历史消息通常只涉及十几个目录）。
  static const int _dirCacheLimit = 64;

  /// 图片字节的缓存上限（条数）。**单张**的字节上限见 [kImageBytesLimit]。
  static const int _imageCacheLimit = 16;

  /// 单张图片的字节上限（与 files 插件的 `maxContentBytes` 同口径：超了它插件也
  /// 只回前 8 MiB，解出来的图必然是坏的，所以直接不当可显示的图）。
  static const int kImageBytesLimit = 8 * 1024 * 1024;

  /// `(workspaceId|目录)` → 该目录下"文件名 → FileMeta"。
  final Map<String, Future<Map<String, FileMeta>>> _dirs =
      <String, Future<Map<String, FileMeta>>>{};

  /// `(workspaceId|文件路径)` → 解码后的图片字节（null = 读不出来，**也缓存**，
  /// 免得每帧重试一次必然失败的请求）。
  final Map<String, Future<Uint8List?>> _images =
      <String, Future<Uint8List?>>{};

  /// 查一个文件的元信息；拿不到（目录不存在、文件不在列举里、网络失败）返回 null。
  ///
  /// **不抛异常**：内嵌卡是正文的一部分，一个文件读不到不该让整条消息渲染失败。
  Future<FileMeta?> lookup({
    required String workspaceId,
    required String path,
  }) async {
    final String normalized = path.replaceAll('\\', '/');
    if (workspaceId.trim().isEmpty || normalized.trim().isEmpty) return null;
    final int slash = normalized.lastIndexOf('/');
    final String dir = slash <= 0 ? '' : normalized.substring(0, slash);
    final String name = slash < 0 ? normalized : normalized.substring(slash + 1);
    if (name.isEmpty) return null;
    final Map<String, FileMeta> entries = await _listing(workspaceId, dir);
    return entries[name];
  }

  /// 取一张图片的原始字节（解码后）；拿不到返回 null。
  ///
  /// 只在**块真的进入可见区**时才该调用（图片解码的内存代价与尺寸成正比，
  /// 主索引 §6 风险表的处置口径）。
  Future<Uint8List?> imageBytes({
    required String workspaceId,
    required String path,
  }) {
    final String key = '$workspaceId|${path.replaceAll('\\', '/')}';
    final Future<Uint8List?>? hit = _images[key];
    if (hit != null) return hit;
    if (_images.length >= _imageCacheLimit) {
      // 超上限整清（不做 LRU）：一屏历史消息的图通常只有个位数，
      // 整清最多让已滚过去的图重下一次，比维护 LRU 简单且没有隐性内存。
      _images.clear();
    }
    final Future<Uint8List?> pending = _loadImage(workspaceId, path);
    _images[key] = pending;
    return pending;
  }

  Future<Uint8List?> _loadImage(String workspaceId, String path) async {
    try {
      final FileContentInfo info = await ApiService.getFileContentInfo(
        workspaceId,
        path,
      );
      if (info.truncated) return null; // 只回了一段 ⇒ 图不完整，不解
      final Uint8List? bytes = _decodeBase64(info.content);
      if (bytes == null || bytes.isEmpty) return null;
      if (bytes.length > kImageBytesLimit) return null;
      return bytes;
    } catch (_) {
      return null;
    }
  }

  /// 目录列举（带缓存）。**失败不进缓存**：目录可能是刚建出来的，
  /// 缓存空表会让新文件永远不出现。
  Future<Map<String, FileMeta>> _listing(String workspaceId, String dir) {
    final String key = '$workspaceId|$dir';
    final Future<Map<String, FileMeta>>? hit = _dirs[key];
    if (hit != null) return hit;
    if (_dirs.length >= _dirCacheLimit) _dirs.clear();
    final Future<Map<String, FileMeta>> pending = _loadListing(workspaceId, dir);
    _dirs[key] = pending;
    return pending;
  }

  Future<Map<String, FileMeta>> _loadListing(
    String workspaceId,
    String dir,
  ) async {
    try {
      final FileListing listing = await ApiService.getFilesWithMeta(
        workspaceId,
        path: dir,
      );
      return <String, FileMeta>{
        for (final FileNode node in listing.nodes)
          if (!node.isDirectory)
            node.name: FileMeta(
              path: node.path.isEmpty ? _join(dir, node.name) : node.path,
              name: node.name,
              size: node.size,
              modified: node.modified,
              kind: fileKindOf(
                node.path.isEmpty ? _join(dir, node.name) : node.path,
              ),
            ),
      };
    } catch (_) {
      // 失败不进缓存：调用方拿到"这一档是空的"，下一次问还会真的再问一遍。
      _dirs.remove('$workspaceId|$dir');
      return const <String, FileMeta>{};
    }
  }

  /// 清空全部缓存（切工作区 / 测试隔离）。
  void clear() {
    _dirs.clear();
    _images.clear();
  }

  /// 只清某条路径的图片缓存（图片被覆盖保存后调用）。
  void evictImage({required String workspaceId, required String path}) {
    _images.remove('$workspaceId|${path.replaceAll('\\', '/')}');
  }

  static String _join(String dir, String name) =>
      dir.isEmpty ? name : '$dir/$name';

  /// base64 → 字节，兼容 data URI 前缀与空白（与 `file_viewer.dart` 同口径）。
  static Uint8List? _decodeBase64(String raw) {
    String s = raw.trim();
    final int comma = s.indexOf(',');
    if (s.startsWith('data:') && comma >= 0) s = s.substring(comma + 1);
    s = s.replaceAll(RegExp(r'\s'), '');
    if (s.isEmpty) return null;
    try {
      return base64Decode(s);
    } catch (_) {
      return null;
    }
  }
}
