/// 音频 / 视频格式的**轻量识别**（零依赖，只看扩展名与头几十字节）。
///
/// 用途只有一个：`read` 撞上非 UTF-8 内容时，判断它是不是「模型可能能吃下的
/// 音频 / 视频」，从而把路径交给引擎（`ToolOutcome.media`），而不是笼统地说一句
/// 「二进制文件」——后者会让模型以为这文件没救了。
///
/// **不看全量字节**：识别只需要头几十字节，几 GB 的视频也一样几毫秒出结果。
/// 扩展名会骗人，所以魔数优先；魔数认不出时才退回扩展名。
library;

/// 识别结果：模态 + MIME + 人类可读的格式名。
class MediaDigest {
  const MediaDigest({
    required this.kind,
    required this.mime,
    required this.format,
  });

  /// `audio` / `video`。
  final String kind;

  /// `audio/mpeg` / `video/mp4` 等（端点上传时要用）。
  final String mime;

  /// 格式名（`WAV` / `MP4` / `OGG`…），只用于给模型看的说明文案。
  final String format;

  /// 给模型看的标签：`WAV 音频` / `MP4 视频`。
  String get label => '$format ${kind == 'video' ? '视频' : '音频'}';
}

/// 音频扩展名 → MIME。
const Map<String, String> _audioMimes = <String, String>{
  'mp3': 'audio/mpeg',
  'wav': 'audio/wav',
  'ogg': 'audio/ogg',
  'oga': 'audio/ogg',
  'opus': 'audio/opus',
  'flac': 'audio/flac',
  'm4a': 'audio/mp4',
  'aac': 'audio/aac',
  'wma': 'audio/x-ms-wma',
  'amr': 'audio/amr',
  'aiff': 'audio/aiff',
  'aif': 'audio/aiff',
  'ape': 'audio/x-ape',
  'mid': 'audio/midi',
  'midi': 'audio/midi',
};

/// 视频扩展名 → MIME。
const Map<String, String> _videoMimes = <String, String>{
  'mp4': 'video/mp4',
  'm4v': 'video/x-m4v',
  'mov': 'video/quicktime',
  'avi': 'video/x-msvideo',
  'mkv': 'video/x-matroska',
  'webm': 'video/webm',
  'wmv': 'video/x-ms-wmv',
  'flv': 'video/x-flv',
  'mpeg': 'video/mpeg',
  'mpg': 'video/mpeg',
  'm2ts': 'video/mp2t',
  'mts': 'video/mp2t',
  'ts': 'video/mp2t',
  '3gp': 'video/3gpp',
  '3g2': 'video/3gpp2',
  'ogv': 'video/ogg',
};

/// 按扩展名识别；不认识的扩展名返回 null。
MediaDigest? mediaDigestOfExtension(String path) {
  final String ext = _extensionOf(path);
  final String? audio = _audioMimes[ext];
  if (audio != null) {
    return MediaDigest(kind: 'audio', mime: audio, format: ext.toUpperCase());
  }
  final String? video = _videoMimes[ext];
  if (video != null) {
    return MediaDigest(kind: 'video', mime: video, format: ext.toUpperCase());
  }
  return null;
}

/// 识别路径指向的媒体：**魔数优先，扩展名兜底**（扩展名会骗人）。
///
/// [head] 只需要头几十字节（见 `station_tool_runner.dart` 的 `_headBytes`）；
/// 给空列表时就只按扩展名判断。
MediaDigest? mediaDigestOf(String path, List<int> head) {
  return _byMagic(path, head) ?? mediaDigestOfExtension(path);
}

MediaDigest? _byMagic(String path, List<int> bytes) {
  final String ext = _extensionOf(path);
  bool startsWith(List<int> sig, [int offset = 0]) {
    if (bytes.length < offset + sig.length) return false;
    for (int i = 0; i < sig.length; i++) {
      if (bytes[offset + i] != sig[i]) return false;
    }
    return true;
  }

  // RIFF：WAVE（音频）/ AVI（视频）
  if (startsWith(const <int>[0x52, 0x49, 0x46, 0x46]) &&
      startsWith(const <int>[0x57, 0x41, 0x56, 0x45], 8)) {
    return const MediaDigest(kind: 'audio', mime: 'audio/wav', format: 'WAV');
  }
  if (startsWith(const <int>[0x52, 0x49, 0x46, 0x46]) &&
      startsWith(const <int>[0x41, 0x56, 0x49, 0x20], 8)) {
    return const MediaDigest(
      kind: 'video',
      mime: 'video/x-msvideo',
      format: 'AVI',
    );
  }
  // FLAC
  if (startsWith(const <int>[0x66, 0x4C, 0x61, 0x43])) {
    return const MediaDigest(kind: 'audio', mime: 'audio/flac', format: 'FLAC');
  }
  // Ogg（音频 / 视频共用容器，按扩展名细分）
  if (startsWith(const <int>[0x4F, 0x67, 0x67, 0x53])) {
    return ext == 'ogv'
        ? const MediaDigest(kind: 'video', mime: 'video/ogg', format: 'OGG')
        : const MediaDigest(kind: 'audio', mime: 'audio/ogg', format: 'OGG');
  }
  // MP3：ID3 标签或帧同步
  if (startsWith(const <int>[0x49, 0x44, 0x33])) {
    return const MediaDigest(kind: 'audio', mime: 'audio/mpeg', format: 'MP3');
  }
  if (bytes.length >= 2 && bytes[0] == 0xFF && (bytes[1] & 0xE0) == 0xE0) {
    // ADTS AAC 与 MP3 的帧同步头同形：用扩展名区分，缺省按 MP3。
    if (ext == 'aac' || bytes[1] == 0xF1 || bytes[1] == 0xF9) {
      return const MediaDigest(kind: 'audio', mime: 'audio/aac', format: 'AAC');
    }
    return const MediaDigest(kind: 'audio', mime: 'audio/mpeg', format: 'MP3');
  }
  // ISO BMFF（MP4 / MOV / M4A）：第 4~8 字节是 `ftyp`
  if (startsWith(const <int>[0x66, 0x74, 0x79, 0x70], 4)) {
    if (ext == 'm4a') {
      return const MediaDigest(kind: 'audio', mime: 'audio/mp4', format: 'M4A');
    }
    if (ext == 'mov') {
      return const MediaDigest(
        kind: 'video',
        mime: 'video/quicktime',
        format: 'MOV',
      );
    }
    return const MediaDigest(kind: 'video', mime: 'video/mp4', format: 'MP4');
  }
  // Matroska / WebM
  if (startsWith(const <int>[0x1A, 0x45, 0xDF, 0xA3])) {
    return ext == 'webm'
        ? const MediaDigest(kind: 'video', mime: 'video/webm', format: 'WebM')
        : const MediaDigest(
            kind: 'video',
            mime: 'video/x-matroska',
            format: 'MKV',
          );
  }
  // FLV
  if (startsWith(const <int>[0x46, 0x4C, 0x56])) {
    return const MediaDigest(kind: 'video', mime: 'video/x-flv', format: 'FLV');
  }
  // MPEG-PS / MPEG-TS 起始码
  if (startsWith(const <int>[0x00, 0x00, 0x01, 0xBA]) ||
      startsWith(const <int>[0x00, 0x00, 0x01, 0xB3])) {
    return const MediaDigest(kind: 'video', mime: 'video/mpeg', format: 'MPEG');
  }
  // AMR
  if (startsWith(const <int>[0x23, 0x21, 0x41, 0x4D, 0x52])) {
    return const MediaDigest(kind: 'audio', mime: 'audio/amr', format: 'AMR');
  }
  return null;
}

String _extensionOf(String path) {
  final String name = path.replaceAll('\\', '/').split('/').last;
  final int dot = name.lastIndexOf('.');
  if (dot <= 0 || dot >= name.length - 1) return '';
  return name.substring(dot + 1).toLowerCase();
}
