/// 图像头解析（零依赖，只看头几个字节）：格式 + 宽高。
///
/// 为什么需要它：`read` 读到图片时，模型最需要的两句事实是「这是什么图」与「多大」。
/// 尺寸就在头部，任何解码器都不必引——**模型不支持视觉时，这一句就是它能拿到的全部**；
/// 支持视觉时，它也是「这图会不会超内联上限」的第一个判据。
///
/// 只认四族（PNG / JPEG / GIF / WebP），按**魔数**判断而不是扩展名：扩展名骗人的
/// 文件（`.png` 里装着 PDF）在这里会老实返回 null，上层就退回「二进制」口径。
library;

/// 一份图像头信息。
class ImageDigest {
  const ImageDigest({
    required this.format,
    required this.width,
    required this.height,
  });

  /// 格式名：`PNG` / `JPEG` / `GIF` / `WebP`。
  final String format;

  /// 像素宽（头部不完整或解析不出时为 0）。
  final int width;

  /// 像素高（同上）。
  final int height;

  /// `PNG 808×88`；宽高未知时只报格式。
  String get label =>
      (width > 0 && height > 0) ? '$format $width×$height' : format;

  @override
  String toString() => label;
}

/// 从字节头认出图像格式与宽高；认不出（或头不完整）返回 null。
ImageDigest? imageDigestOf(List<int> bytes) {
  if (bytes.length < 12) return null;
  // PNG：89 50 4E 47 0D 0A 1A 0A + 13 字节 IHDR（宽高各 4 字节大端，从第 16 字节起）
  if (_starts(bytes, const <int>[0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])) {
    if (!_ascii(bytes, 12, 'IHDR') || bytes.length < 24) {
      return const ImageDigest(format: 'PNG', width: 0, height: 0);
    }
    return ImageDigest(
      format: 'PNG',
      width: _be(bytes, 16, 4),
      height: _be(bytes, 20, 4),
    );
  }
  // GIF：GIF87a / GIF89a + 宽高各 2 字节小端
  if (_ascii(bytes, 0, 'GIF87a') || _ascii(bytes, 0, 'GIF89a')) {
    if (bytes.length < 10) return const ImageDigest(format: 'GIF', width: 0, height: 0);
    return ImageDigest(
      format: 'GIF',
      width: _le(bytes, 6, 2),
      height: _le(bytes, 8, 2),
    );
  }
  // WebP：RIFF....WEBP + 三种块头
  if (_ascii(bytes, 0, 'RIFF') && _ascii(bytes, 8, 'WEBP')) {
    return _webp(bytes);
  }
  // JPEG：FF D8 之后扫段，找 SOFn（C0~CF 里除去 C4 / C8 / CC）
  if (bytes[0] == 0xFF && bytes[1] == 0xD8) return _jpeg(bytes);
  return null;
}

ImageDigest? _webp(List<int> bytes) {
  if (bytes.length < 16) return const ImageDigest(format: 'WebP', width: 0, height: 0);
  final String chunk = String.fromCharCodes(bytes.sublist(12, 16));
  if (chunk == 'VP8X') {
    if (bytes.length < 30) return const ImageDigest(format: 'WebP', width: 0, height: 0);
    // 有损/无损混合：24 位小端，值 = 实际尺寸 - 1
    return ImageDigest(
      format: 'WebP',
      width: 1 + _le(bytes, 24, 3),
      height: 1 + _le(bytes, 27, 3),
    );
  }
  if (chunk == 'VP8 ') {
    if (bytes.length < 30) return const ImageDigest(format: 'WebP', width: 0, height: 0);
    // 有损：14 位（去掉 2 位缩放）
    return ImageDigest(
      format: 'WebP',
      width: _le(bytes, 26, 2) & 0x3FFF,
      height: _le(bytes, 28, 2) & 0x3FFF,
    );
  }
  if (chunk == 'VP8L') {
    // 无损：25 字节起就够（签名 1 + 位域 4）
    if (bytes.length < 25) return const ImageDigest(format: 'WebP', width: 0, height: 0);
    // 无损：位域拼装（14 位宽 + 14 位高，都减 1）
    final int b0 = bytes[21], b1 = bytes[22], b2 = bytes[23], b3 = bytes[24];
    final int width = 1 + (((b1 & 0x3F) << 8) | b0);
    final int height = 1 + (((b3 & 0x0F) << 10) | (b2 << 2) | ((b1 & 0xC0) >> 6));
    return ImageDigest(format: 'WebP', width: width, height: height);
  }
  return const ImageDigest(format: 'WebP', width: 0, height: 0);
}

ImageDigest? _jpeg(List<int> bytes) {
  int i = 2;
  while (i + 9 <= bytes.length) {
    if (bytes[i] != 0xFF) {
      i++;
      continue;
    }
    final int marker = bytes[i + 1];
    if (marker == 0xFF) {
      i++;
      continue;
    }
    // 无长度的独立标记
    if (marker == 0x01 || (marker >= 0xD0 && marker <= 0xD9)) {
      i += 2;
      continue;
    }
    final int length = _be(bytes, i + 2, 2);
    if (length < 2) return const ImageDigest(format: 'JPEG', width: 0, height: 0);
    final bool isSof = marker >= 0xC0 &&
        marker <= 0xCF &&
        marker != 0xC4 &&
        marker != 0xC8 &&
        marker != 0xCC;
    if (isSof) {
      if (i + 9 > bytes.length) break;
      return ImageDigest(
        format: 'JPEG',
        height: _be(bytes, i + 5, 2),
        width: _be(bytes, i + 7, 2),
      );
    }
    i += 2 + length;
  }
  return const ImageDigest(format: 'JPEG', width: 0, height: 0);
}

bool _starts(List<int> bytes, List<int> magic) {
  if (bytes.length < magic.length) return false;
  for (int i = 0; i < magic.length; i++) {
    if (bytes[i] != magic[i]) return false;
  }
  return true;
}

bool _ascii(List<int> bytes, int offset, String text) {
  if (bytes.length < offset + text.length) return false;
  for (int i = 0; i < text.length; i++) {
    if (bytes[offset + i] != text.codeUnitAt(i)) return false;
  }
  return true;
}

int _be(List<int> bytes, int offset, int length) {
  int value = 0;
  for (int i = 0; i < length; i++) {
    value = (value << 8) | (bytes[offset + i] & 0xFF);
  }
  return value;
}

int _le(List<int> bytes, int offset, int length) {
  int value = 0;
  for (int i = length - 1; i >= 0; i--) {
    value = (value << 8) | (bytes[offset + i] & 0xFF);
  }
  return value;
}
