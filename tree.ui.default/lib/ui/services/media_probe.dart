/// 媒体元信息端口（插座④）：音频时长 + 视频封面。
///
/// 为什么要有这个端口：内嵌卡要知道"这个 mp3 多长""这个 mp4 用什么当封面"，
/// 而这两件事**都不该由调用点自己算**——调用点（`render.dart` 的内嵌卡、
/// 未来的播放器 / 图库）只该问一句 [MediaProbe.probe]，实现替换（v2 的核心侧抽帧）
/// 时它们零改动。这就是主索引 §1 的插座口径。
///
/// ## 零依赖、只读头部有限字节
///
/// 用户 2026-12-07 拍板「不内嵌播放，但封面缩略图要做」。落地方式全部是**纯 Dart
/// 读头部 + 纯算术**，不引包、不解码：
///
/// | 格式 | 时长来源 | 读多少 |
/// | --- | --- | --- |
/// | wav | `RIFF` 的 `fmt `（byteRate）+ `data` 长度 | 头部若干 KB |
/// | flac | `STREAMINFO`（采样率 20 bit + 总样本数 36 bit） | 头部 8 KB |
/// | m4a / mp4 | `moov/mvhd`（timescale + duration） | 头部 [kProbeHeadBytes] |
/// | mp3 | `Xing`/`Info`/`VBRI` 帧数；没有就按首帧位率 CBR 估算 | 头部 [kProbeHeadBytes] |
/// | ogg | **不支持**（时长在末页 granule position，本仓没有"读文件尾"的能力） | — |
///
/// 读不到就返回 null —— 卡片**不显示时长**，而不是显示 `00:00`（分册 E §2 的口径）。
///
/// ## 视频封面三级来源（任一成功即返回）
///
/// 1. **同目录同名图**（`a.mp4` 旁边有 `a.jpg` / `a.png` / `a.webp` / `a.poster.jpg`）：
///    零成本、离线可用，内容型仓库最常见；
/// 2. **容器内嵌封面**：mp4 的 `moov/udta/meta/ilst/covr`，纯 Dart 从头部窗口里找；
/// 3. **核心侧抽帧**：v2，需 ffmpeg / 平台解码器，本期不做——但 [MediaInfo.coverBytes]
///    这个位置已经留好，v2 换实现时调用方零改动。
///
/// 已知限制（**如实写在这里，不假装做到**）：`content` 端点只回**文件头一段**
/// （没有字节偏移参数），所以 `moov` 落在文件尾（非 faststart 的 mp4）时第 2 条
/// 会落空——那种视频退化成"没有封面的媒体卡"，第 1 条仍可能命中。
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show visibleForTesting;

import '../../io/api_service.dart';
import '../models/file_content.dart';
import 'file_kind.dart';
import 'file_meta_cache.dart';

/// 探测结果（[durationMs] 与 [coverBytes] 至少有一个非空，否则 `probe` 回 null）。
class MediaInfo {
  const MediaInfo({this.durationMs, this.coverBytes});

  /// 时长（毫秒）；读不出来为 null（**不显示 `00:00`**）。
  final int? durationMs;

  /// 封面 / 缩略图字节（JPEG / PNG 原始字节）；没有为 null。
  final Uint8List? coverBytes;

  /// 时长的 `mm:ss`（超过一小时 `h:mm:ss`）；没有时长返回空串。
  ///
  /// 取整口径：**四舍五入到秒**（用户看的是"大概多长"，5 分 59.6 秒显示 6:00
  /// 比 5:59 更符合直觉）。
  String get durationText {
    final int? ms = durationMs;
    if (ms == null || ms <= 0) return '';
    final int total = (ms / 1000).round();
    final int hours = total ~/ 3600;
    final int minutes = (total % 3600) ~/ 60;
    final int seconds = total % 60;
    final String two = seconds.toString().padLeft(2, '0');
    if (hours > 0) {
      return '$hours:${minutes.toString().padLeft(2, '0')}:$two';
    }
    return '$minutes:$two';
  }

  bool get isEmpty => durationMs == null && coverBytes == null;
}

/// 媒体探测（插座④的实现）。全静态 + 一份内存缓存。
class MediaProbe {
  const MediaProbe._();

  /// 一次探测最多读多少字节（头部窗口）。
  ///
  /// 为什么是 256 KB：mp4 的 `moov` 常见在 100 KB 内（faststart），flac 的
  /// `STREAMINFO` 在前 8 KB，wav/mp3 都只需几 KB；再大就是纯浪费带宽。
  static const int kProbeHeadBytes = 256 * 1024;

  /// 同目录同名图的后缀候选（顺序即优先级：同名 `.jpg` 最常见）。
  static const List<String> kPosterSuffixes = <String>[
    '.jpg',
    '.png',
    '.jpeg',
    '.webp',
    '.poster.jpg',
    '.poster.png',
  ];

  /// `(workspaceId|路径|种类)` → 结果（null 也缓存：失败的探测不该每帧重试）。
  static final Map<String, Future<MediaInfo?>> _cache =
      <String, Future<MediaInfo?>>{};

  /// 缓存条数上限（滚动历史时的音频卡 / 视频卡通常远小于它）。
  static const int _cacheLimit = 128;

  /// 探测一个媒体文件的元信息。**拿不到任何信息就返回 null**（调用方退化）。
  ///
  /// [kind] 由调用方给（它已经从 `FileKind` 拿到了，不必再判一次）；
  /// 只有 [FileKind.audio] / [FileKind.video] 会真的去读 —— 其它种类直接 null
  /// （图片走 `FileMetaCache.imageBytes`，那是解码不是探测）。
  static Future<MediaInfo?> probe({
    required String workspaceId,
    required String path,
    required FileKind kind,
    String teamId = '',
  }) {
    if (workspaceId.trim().isEmpty || path.trim().isEmpty) {
      return Future<MediaInfo?>.value();
    }
    if (kind != FileKind.audio && kind != FileKind.video) {
      return Future<MediaInfo?>.value();
    }
    final String key = '$workspaceId|${path.replaceAll('\\', '/')}|$kind';
    final Future<MediaInfo?>? hit = _cache[key];
    if (hit != null) return hit;
    if (_cache.length >= _cacheLimit) _cache.clear();
    final Future<MediaInfo?> pending = _probe(
      workspaceId: workspaceId,
      path: path,
      kind: kind,
      teamId: teamId,
    );
    _cache[key] = pending;
    return pending;
  }

  static Future<MediaInfo?> _probe({
    required String workspaceId,
    required String path,
    required FileKind kind,
    required String teamId,
  }) async {
    final Uint8List? head = await _headBytes(
      workspaceId: workspaceId,
      path: path,
      teamId: teamId,
    );
    if (head == null) return null;
    final MediaInfo? info = kind == FileKind.audio
        ? _probeAudio(path, head)
        : await _probeVideo(
            workspaceId: workspaceId,
            path: path,
            teamId: teamId,
            head: head,
          );
    return (info == null || info.isEmpty) ? null : info;
  }

  /// 读文件头一段的**原始字节**。
  ///
  /// 这里有一件容易做错的事：`content` 端点对非图片扩展名回的是**文本**
  /// （`_contentJson`：先 `utf8.decode`，失败退 `latin1.decode`），只有图片扩展名
  /// 才回 base64。所以还原字节必须按插件当时用的那条分支来：
  ///
  /// - `encoding == 'base64'` ⇒ 直接解 base64；
  /// - 否则用 `latin1.encode`：字符码点 ≤ 0xFF 时它是**逐字节精确**的逆运算
  ///   （`latin1.decode` 的逆）；而只要原始字节是合法 UTF-8 且含多字节字符，
  ///   `latin1.encode` 会抛 `ArgumentError` —— 那正好说明"这不是二进制容器"，
  ///   返回 null 走退化，**不会把假字节喂给解析器**。
  ///
  /// 换句话说：能还原的都能精确还原，还原不了的明确放弃，不做"差不多"的猜测。
  static Future<Uint8List?> _headBytes({
    required String workspaceId,
    required String path,
    required String teamId,
  }) async {
    try {
      final FileContentInfo info = await ApiService.getFileContentInfo(
        workspaceId,
        path,
        teamId: teamId,
        maxBytes: kProbeHeadBytes,
      );
      return mediaBytesOf(info);
    } catch (_) {
      return null;
    }
  }

  /// [FileContentInfo] → 原始字节（口径见 [_headBytes]）。
  ///
  /// **导出给测试用**（`test/media_probe_test.dart` 直接验"字节还原是精确的"），
  /// 生产路径只经 `probe`。
  static Uint8List? mediaBytesOf(FileContentInfo info) {
    if (info.encoding == 'base64') {
      try {
        return base64Decode(info.content.replaceAll(RegExp(r'\s'), ''));
      } catch (_) {
        return null;
      }
    }
    try {
      return Uint8List.fromList(latin1.encode(info.content));
    } on ArgumentError {
      return null; // 含 >0xFF 的字符 ⇒ 文本文件，不是二进制容器
    }
  }

  // ───────────────────────── 音频：时长 ─────────────────────────

  /// **测试专用**：把"一段容器字节"直接解析成 [MediaInfo]（绕过网络）。
  ///
  /// 为什么要有它：容器解析是**纯算术**，值得用手写的最小 fixture 逐格式验（比塞
  /// 十几个二进制文件清楚得多）；而 `probe()` 会去发 HTTP。生产路径不经过这里
  /// —— 它只 `@visibleForTesting` 给 `test/media_probe_test.dart`。
  @visibleForTesting
  static MediaInfo? parseBytesForTest(String path, Uint8List bytes) {
    final String ext = fileExtensionOf(path);
    final bool video = kVideoExtensions.contains(ext);
    if (video) {
      final Uint8List? cover = _mp4Cover(bytes);
      return cover == null ? null : MediaInfo(coverBytes: cover);
    }
    final int? ms = switch (ext) {
      'wav' => _wavDurationMs(bytes),
      'flac' => _flacDurationMs(bytes),
      'm4a' || 'mp4' || 'aac' => _mp4DurationMs(bytes),
      'mp3' => _mp3DurationMs(bytes),
      _ => null,
    };
    return ms == null ? null : MediaInfo(durationMs: ms);
  }

  static MediaInfo? _probeAudio(String path, Uint8List bytes) {
    final String ext = fileExtensionOf(path);
    final int? ms = switch (ext) {
      'wav' => _wavDurationMs(bytes),
      'flac' => _flacDurationMs(bytes),
      'm4a' || 'mp4' || 'aac' => _mp4DurationMs(bytes),
      'mp3' => _mp3DurationMs(bytes),
      _ => null,
    };
    return ms == null ? null : MediaInfo(durationMs: ms);
  }

  /// wav：`RIFF` … `WAVE`，随后是若干 chunk；`fmt ` 给 `byteRate`，`data` 给长度。
  ///
  /// **字节序**（踩过一次）：RIFF 的 chunk 长度与 `byteRate` 都是**小端**，
  /// 而 mp4 的 box 与 FLAC 的位字段是大端 —— 两套读者不能混用，所以下面用 `_u32le`。
  ///
  /// 只读头部窗口：`data` 的**长度字段**在头部就有（音频本体不在窗口里也没关系），
  /// 所以 10 秒的 wav 也能从 256 KB 的窗口里算出时长。
  static int? _wavDurationMs(Uint8List b) {
    if (b.length < 12) return null;
    if (_ascii(b, 0, 4) != 'RIFF' || _ascii(b, 8, 4) != 'WAVE') return null;
    int at = 12;
    int? byteRate;
    int? dataSize;
    while (at + 8 <= b.length) {
      final String id = _ascii(b, at, 4);
      final int size = _u32le(b, at + 4);
      if (size < 0) return null;
      if (id == 'fmt ' && at + 8 + 16 <= b.length) {
        // audioFormat(2) channels(2) sampleRate(4) byteRate(4)
        byteRate = _u32le(b, at + 8 + 8);
      } else if (id == 'data') {
        dataSize = size;
        break; // `data` 之后就是音频数据，不再扫
      }
      // chunk 长度按偶数对齐（RIFF 规范）
      final int next = at + 8 + size + (size.isOdd ? 1 : 0);
      if (next <= at) return null; // 长度字段坏掉，别死循环
      at = next;
    }
    if (byteRate == null || byteRate <= 0 || dataSize == null) return null;
    return (dataSize * 1000 / byteRate).round();
  }

  /// flac：`fLaC` + 元数据块；`STREAMINFO`（type 0，长 34）内有采样率与总样本数。
  static int? _flacDurationMs(Uint8List b) {
    if (b.length < 42) return null;
    if (_ascii(b, 0, 4) != 'fLaC') return null;
    int at = 4;
    while (at + 4 <= b.length) {
      final int header = b[at];
      final bool last = (header & 0x80) != 0;
      final int type = header & 0x7F;
      final int size = (b[at + 1] << 16) | (b[at + 2] << 8) | b[at + 3];
      final int body = at + 4;
      if (type == 0 && size >= 34 && body + 34 <= b.length) {
        // STREAMINFO 布局：minBlock(2) maxBlock(2) minFrame(3) maxFrame(3) 之后
        // 8 字节打包：sampleRate(20) channels(3) bitsPerSample(5) totalSamples(36)
        final int o = body + 10;
        final int sampleRate =
            (b[o] << 12) | (b[o + 1] << 4) | (b[o + 2] >> 4);
        final int totalSamples = ((b[o + 3] & 0x0F) << 32) |
            (b[o + 4] << 24) |
            (b[o + 5] << 16) |
            (b[o + 6] << 8) |
            b[o + 7];
        if (sampleRate <= 0 || totalSamples <= 0) return null;
        return (totalSamples * 1000 / sampleRate).round();
      }
      if (last) return null;
      at = body + size;
    }
    return null;
  }

  /// mp4 / m4a：找 `moov` → `mvhd`（v0/v1 两种布局）。
  static int? _mp4DurationMs(Uint8List b) {
    final _Box? moov = _findBox(b, 0, b.length, 'moov');
    if (moov == null) return null;
    final _Box? mvhd = _findBox(b, moov.body, moov.end, 'mvhd');
    if (mvhd == null) return null;
    final int at = mvhd.body;
    if (at + 20 > mvhd.end) return null;
    final int version = b[at];
    if (version == 1) {
      if (at + 32 > mvhd.end) return null;
      final int timescale = _u32(b, at + 20);
      final int duration = _u64(b, at + 24);
      if (timescale <= 0 || duration <= 0) return null;
      return (duration * 1000 / timescale).round();
    }
    final int timescale = _u32(b, at + 12);
    final int duration = _u32(b, at + 16);
    if (timescale <= 0 || duration <= 0) return null;
    return (duration * 1000 / timescale).round();
  }

  /// mp3：跳过 ID3v2，读首帧定采样率 / 位率；有 `Xing`/`Info`/`VBRI` 就用帧数，
  /// 没有就按 CBR 估算（`文件字节 / 位率`）。
  static int? _mp3DurationMs(Uint8List b) {
    int at = 0;
    // ID3v2：`ID3` + 版本(2) + flags(1) + syncsafe 长度(4)
    if (b.length > 10 && _ascii(b, 0, 3) == 'ID3') {
      final int size = ((b[6] & 0x7F) << 21) |
          ((b[7] & 0x7F) << 14) |
          ((b[8] & 0x7F) << 7) |
          (b[9] & 0x7F);
      at = 10 + size;
    }
    final _Mp3Frame? frame = _mp3FrameAt(b, at);
    if (frame == null) return null;
    final int samplesPerFrame = frame.version == 1 ? 1152 : 576;
    // Xing / Info：位于首帧的 side info 之后
    final int sideInfo = frame.version == 1
        ? (frame.channelMode == 3 ? 17 : 32)
        : (frame.channelMode == 3 ? 9 : 17);
    final int tagAt = frame.offset + 4 + sideInfo;
    final int? frames = _xingFrameCount(b, tagAt) ?? _vbriFrameCount(b, frame.offset);
    if (frames != null && frames > 0 && frame.sampleRate > 0) {
      return (frames * samplesPerFrame * 1000 / frame.sampleRate).round();
    }
    // CBR 估算：全长（含 ID3 之外的音频）÷ 位率
    if (frame.bitrate <= 0) return null;
    final int audioBytes = b.length - frame.offset;
    if (audioBytes <= 0) return null;
    return (audioBytes * 8 * 1000 / frame.bitrate).round();
  }

  static int? _xingFrameCount(Uint8List b, int at) {
    if (at + 12 > b.length) return null;
    final String tag = _ascii(b, at, 4);
    if (tag != 'Xing' && tag != 'Info') return null;
    final int flags = _u32(b, at + 4);
    if ((flags & 0x1) == 0) return null; // 没有 frames 字段
    return _u32(b, at + 8);
  }

  static int? _vbriFrameCount(Uint8List b, int frameOffset) {
    // VBRI 固定在首帧头之后的 32 字节处
    final int at = frameOffset + 4 + 32;
    if (at + 18 > b.length) return null;
    if (_ascii(b, at, 4) != 'VBRI') return null;
    return _u32(b, at + 14);
  }

  /// 在 [at] 起找第一个有效帧头。
  static _Mp3Frame? _mp3FrameAt(Uint8List b, int at) {
    // 最多往后找 4 KB（ID3 后面偶尔有零填充 / 垃圾字节）
    final int limit = (at + 4096).clamp(0, b.length);
    for (int i = at; i + 4 <= limit; i++) {
      if (b[i] != 0xFF || (b[i + 1] & 0xE0) != 0xE0) continue;
      final int versionBits = (b[i + 1] >> 3) & 0x3;
      final int layerBits = (b[i + 1] >> 1) & 0x3;
      final int bitrateIndex = (b[i + 2] >> 4) & 0xF;
      final int sampleRateIndex = (b[i + 2] >> 2) & 0x3;
      if (versionBits == 1 || layerBits == 0) continue; // 保留值
      if (bitrateIndex == 0 || bitrateIndex == 0xF) continue; // free / bad
      if (sampleRateIndex == 3) continue;
      // version：0=MPEG2.5 / 2=MPEG2 / 3=MPEG1 ⇒ 按"每帧样本数 1152/576"归两档
      final int version = versionBits == 3 ? 1 : 2;
      final int layer = 4 - layerBits; // 3 → Layer I；1 → Layer III
      final int bitrate = _mp3BitrateKbps(
        version: version,
        layer: layer,
        index: bitrateIndex,
      );
      final int sampleRate = _mp3SampleRate(versionBits, sampleRateIndex);
      if (bitrate <= 0 || sampleRate <= 0) continue;
      final int channelMode = (b[i + 3] >> 6) & 0x3;
      return _Mp3Frame(
        offset: i,
        version: version,
        sampleRate: sampleRate,
        bitrate: bitrate * 1000,
        channelMode: channelMode,
      );
    }
    return null;
  }

  /// MPEG1 / MPEG2(Layer III) 位率表（kbps）。只取 Layer III 与 Layer II 的常用档。
  static int _mp3BitrateKbps({
    required int version,
    required int layer,
    required int index,
  }) {
    const List<int> v1l3 = <int>[
      0, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 0,
    ];
    const List<int> v2l3 = <int>[
      0, 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160, 0,
    ];
    if (layer == 3) {
      return (version == 1 ? v1l3 : v2l3)[index];
    }
    // Layer I / II 用同一张"MPEG1"表的前段（够算时长；不覆盖冷门码率表）
    const List<int> v1l12 = <int>[
      0, 32, 64, 96, 128, 160, 192, 224, 256, 288, 320, 352, 384, 416, 448, 0,
    ];
    const List<int> v2l12 = <int>[
      0, 32, 48, 56, 64, 80, 96, 112, 128, 144, 160, 176, 192, 224, 256, 0,
    ];
    return (version == 1 ? v1l12 : v2l12)[index];
  }

  /// 采样率表（MPEG1 / MPEG2 / MPEG2.5 各一组）。
  static int _mp3SampleRate(int versionBits, int index) {
    const List<int> v1 = <int>[44100, 48000, 32000];
    const List<int> v2 = <int>[22050, 24000, 16000];
    const List<int> v25 = <int>[11025, 12000, 8000];
    if (versionBits == 3) return v1[index];
    if (versionBits == 2) return v2[index];
    return v25[index];
  }

  // ───────────────────────── 视频：封面 ─────────────────────────

  static Future<MediaInfo?> _probeVideo({
    required String workspaceId,
    required String path,
    required String teamId,
    required Uint8List head,
  }) async {
    // ① 同目录同名图（零成本、离线可用）
    final Uint8List? poster = await _sameNamePoster(
      workspaceId: workspaceId,
      path: path,
    );
    if (poster != null) return MediaInfo(coverBytes: poster);
    // ② 容器内嵌封面（mp4 的 covr / mkv 的附件不在本期：mkv 的 attachment
    //    在本仓既有的可读窗口里定位不稳定，先只做 mp4）
    final Uint8List? embedded = _mp4Cover(head);
    if (embedded != null) return MediaInfo(coverBytes: embedded);
    return null;
  }

  /// 同目录同名图：`a.mp4` → `a.jpg` / `a.png` / `a.webp` / `a.poster.jpg` …
  ///
  /// 命中判据是**目录列举里真的有这个文件名**（不是猜一个 URL 去试），
  /// 所以不会出现"请求 404 一屏红字"。
  static Future<Uint8List?> _sameNamePoster({
    required String workspaceId,
    required String path,
  }) async {
    final String normalized = path.replaceAll('\\', '/');
    final int slash = normalized.lastIndexOf('/');
    final String dir = slash <= 0 ? '' : normalized.substring(0, slash);
    final String name = slash < 0 ? normalized : normalized.substring(slash + 1);
    final int dot = name.lastIndexOf('.');
    final String stem = dot <= 0 ? name : name.substring(0, dot);
    for (final String suffix in kPosterSuffixes) {
      final String candidate = '$stem$suffix';
      final FileMeta? meta = await FileMetaCache.instance.lookup(
        workspaceId: workspaceId,
        path: dir.isEmpty ? candidate : '$dir/$candidate',
      );
      if (meta == null) continue;
      // 后缀与真实种类对不上（例如 `a.jpg` 其实是个目录 / 未知类型）就别当封面
      if (meta.kind != FileKind.image && meta.kind != FileKind.imageOther) {
        continue;
      }
      final Uint8List? bytes = await FileMetaCache.instance.imageBytes(
        workspaceId: workspaceId,
        path: meta.path,
      );
      if (bytes != null) return bytes;
    }
    return null;
  }

  /// mp4 内嵌封面：`moov` → `udta` → `meta` → `ilst` → `covr` → `data`。
  ///
  /// `meta` 是个 FullBox（4 字节 version/flags 之后才是子 box），别当成普通容器。
  static Uint8List? _mp4Cover(Uint8List b) {
    final _Box? moov = _findBox(b, 0, b.length, 'moov');
    if (moov == null) return null;
    final _Box? udta = _findBox(b, moov.body, moov.end, 'udta');
    if (udta == null) return null;
    final _Box? meta = _findBox(b, udta.body, udta.end, 'meta');
    if (meta == null) return null;
    final _Box? ilst = _findBox(b, meta.body + 4, meta.end, 'ilst');
    if (ilst == null) return null;
    final _Box? covr = _findBox(b, ilst.body, ilst.end, 'covr');
    if (covr == null) return null;
    final _Box? data = _findBox(b, covr.body, covr.end, 'data');
    if (data == null) return null;
    // `data`：version/flags(4) + type/flags(4) + locale(4) + 图像字节
    final int start = data.body + 8;
    if (start <= 0 || start >= data.end) return null;
    return Uint8List.sublistView(b, start, data.end);
  }

  /// 在 `[from, to)` 里找第一个 `type` box（只扫**直接子 box**，与 mp4 语义一致）。
  static _Box? _findBox(Uint8List b, int from, int to, String type) {
    int at = from;
    while (at + 8 <= to) {
      final int size = _u32(b, at);
      final String id = _ascii(b, at + 4, 4);
      if (size == 0) {
        // 0 = 到底（盒子的 size 为 0 表示延续到文件末尾）
        return id == type ? _Box(at + 8, to) : null;
      }
      final int boxEnd = size < 8 ? to : at + size;
      if (boxEnd > to || boxEnd <= at) return null;
      if (id == type) return _Box(at + 8, boxEnd);
      at = boxEnd;
    }
    return null;
  }

  // ───────────────────────── 小工具 ─────────────────────────

  static String _ascii(Uint8List b, int at, int len) {
    if (at < 0 || at + len > b.length) return '';
    return String.fromCharCodes(b.sublist(at, at + len));
  }

  static int _u32(Uint8List b, int at) {
    if (at < 0 || at + 4 > b.length) return 0;
    return (b[at] << 24) | (b[at + 1] << 16) | (b[at + 2] << 8) | b[at + 3];
  }

  /// **小端** u32（RIFF / WAV 用；mp4 与 FLAC 都是大端，别混用）。
  static int _u32le(Uint8List b, int at) {
    if (at < 0 || at + 4 > b.length) return 0;
    return (b[at + 3] << 24) | (b[at + 2] << 16) | (b[at + 1] << 8) | b[at];
  }

  /// 64 位无符号（用两个 32 位拼，避免 Dart int 在大值上溢出符号位）。
  static int _u64(Uint8List b, int at) {
    final int hi = _u32(b, at);
    final int lo = _u32(b, at + 4);
    if (hi > 0x7FFFFFFF) return 0x7FFFFFFFFFFFFFFF; // 超大值按上限处理
    return (hi << 32) | lo;
  }

  /// 清空缓存（切工作区 / 测试隔离）。
  static void clearCache() => _cache.clear();
}

/// mp4 的一个盒子：`[body, end)` 是内容区间（不含 8 字节头）。
class _Box {
  const _Box(this.body, this.end);

  final int body;
  final int end;
}

/// 一个已识别的 mp3 帧头（只装算时长要用的四项）。
class _Mp3Frame {
  const _Mp3Frame({
    required this.offset,
    required this.version,
    required this.sampleRate,
    required this.bitrate,
    required this.channelMode,
  });

  /// 帧头在文件里的偏移。
  final int offset;

  /// 1 = MPEG1（每帧 1152 样本），2 = MPEG2 / MPEG2.5（每帧 576 样本）。
  final int version;

  final int sampleRate;

  /// 位率（bps）。
  final int bitrate;

  /// 声道模式（3 = 单声道，决定 side info 长度）。
  final int channelMode;
}
