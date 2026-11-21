import 'dart:convert';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:tree_agent_loop/src/tool/image_digest.dart';

/// 图像头解析（零依赖）：只认魔数，不看扩展名。
///
/// 为什么要它：`read` 读到图片时，模型最需要的两句事实是「这是什么图」和「多大」。
/// 支持视觉时，它是「这图会不会超内联上限」的第一个判据；不支持视觉时，
/// 这两句就是模型能拿到的全部。
void main() {
  /// PNG：8 字节签名 + 13 字节 IHDR（宽高各 4 字节大端）
  Uint8List png(int width, int height) {
    final BytesBuilder b = BytesBuilder();
    b.add(<int>[0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]);
    b.add(<int>[0x00, 0x00, 0x00, 0x0D]);
    b.add(ascii.encode('IHDR'));
    b.add(<int>[
      (width >> 24) & 0xFF, (width >> 16) & 0xFF, (width >> 8) & 0xFF, width & 0xFF,
      (height >> 24) & 0xFF, (height >> 16) & 0xFF, (height >> 8) & 0xFF, height & 0xFF,
      8, 6, 0, 0, 0,
    ]);
    return b.toBytes();
  }

  /// GIF：`GIF89a` + 宽高各 2 字节小端
  Uint8List gif(int width, int height) => Uint8List.fromList(<int>[
    ...ascii.encode('GIF89a'),
    width & 0xFF, (width >> 8) & 0xFF,
    height & 0xFF, (height >> 8) & 0xFF,
    0, 0, 0,
  ]);

  /// JPEG：SOI + 一个 SOF0 段（段头 2 字节长度 + 精度 + 高 + 宽）
  Uint8List jpeg(int width, int height) => Uint8List.fromList(<int>[
    0xFF, 0xD8, // SOI
    0xFF, 0xC0, 0x00, 0x11, 0x08,
    (height >> 8) & 0xFF, height & 0xFF,
    (width >> 8) & 0xFF, width & 0xFF,
    0x03, 0, 0, 0, 0, 0, 0, 0, 0,
    0xFF, 0xD9,
  ]);

  /// WebP（无损 VP8L）：RIFF...WEBP + VP8L 块（位域 14 位宽 / 高，都减 1）
  Uint8List webpLossless(int width, int height) {
    final int w = width - 1;
    final int h = height - 1;
    return Uint8List.fromList(<int>[
      ...ascii.encode('RIFF'), 0, 0, 0, 0, ...ascii.encode('WEBP'),
      ...ascii.encode('VP8L'), 0, 0, 0, 0, 0x2F,
      w & 0xFF,
      ((w >> 8) & 0x3F) | ((h & 0x03) << 6),
      (h >> 2) & 0xFF,
      (h >> 10) & 0x0F,
      0, 0, 0, 0,
    ]);
  }

  test('PNG：808×88（用户那张截图的真实尺寸）', () {
    final ImageDigest? digest = imageDigestOf(png(808, 88));
    expect(digest, isNotNull);
    expect(digest!.format, 'PNG');
    expect(digest.width, 808);
    expect(digest.height, 88);
    expect(digest.label, 'PNG 808×88');
  });

  test('GIF / JPEG / WebP 各自认得出宽高', () {
    expect(imageDigestOf(gif(64, 32))!.label, 'GIF 64×32');
    expect(imageDigestOf(jpeg(1600, 900))!.label, 'JPEG 1600×900');
    expect(imageDigestOf(webpLossless(640, 480))!.label, 'WebP 640×480');
  });

  test('不是图（魔数不对）一律 null，绝不按扩展名猜', () {
    expect(imageDigestOf(Uint8List.fromList(ascii.encode('%PDF-1.7'))), isNull);
    expect(imageDigestOf(Uint8List.fromList(<int>[0, 1, 2, 3])), isNull);
    expect(imageDigestOf(Uint8List(0)), isNull);
    expect(
      imageDigestOf(Uint8List.fromList(ascii.encode('<head>html</head>'))),
      isNull,
    );
  });

  test('头不完整也不抛：给格式、宽高报 0', () {
    final Uint8List truncated = Uint8List.fromList(
      <int>[0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 0x0D],
    );
    final ImageDigest? digest = imageDigestOf(truncated);
    expect(digest, isNotNull, reason: '魔数对就是 PNG，只是头不完整');
    expect(digest!.format, 'PNG');
    expect(digest.width, 0);
    expect(digest.label, 'PNG', reason: '宽高未知时不要编一个假尺寸');
  });
}
