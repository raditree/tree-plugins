import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

import 'package:tree_ui_default/ui/models/file_content.dart';
import 'package:tree_ui_default/ui/services/media_probe.dart';

/// P5（W-8 / T3-3）：`MediaProbe` 的**纯算术**部分。
///
/// 这一层不碰网络（网络路径由 `markdown_embed_test.dart` 用假核心覆盖），
/// 只验两件事：
/// 1. **字节还原是精确的**（`mediaBytesOf`）——整个媒体探测的地基。插件对非图片
///    扩展名回的是**文本**（utf8 成功就文本、失败退 latin1），还原错一个字节，
///    后面所有容器解析都是垃圾；
/// 2. **各格式的时长算式**：用最小可解析的容器头构造 fixture，断言算出来的毫秒数。
///
/// fixture 全部手写字节（不引包、不塞二进制文件）：容器格式的头都是几十字节的小结构，
/// 手写反而看得清"这条用例到底在验什么"。
void main() {
  group('字节还原：插件回的文本 ⇒ 原始字节', () {
    test('encoding=base64 ⇒ 直接解码（图片那条路）', () {
      final Uint8List raw = Uint8List.fromList(<int>[0x89, 0x50, 0x4E, 0x47, 0x00]);
      final FileContentInfo info = FileContentInfo(
        content: base64Encode(raw),
        size: raw.length,
        encoding: 'base64',
      );
      expect(MediaProbe.mediaBytesOf(info), raw);
    });

    test('encoding=utf-8（latin1 回退后的文本）⇒ 逐字节还原', () {
      // 二进制容器头里必然有 >0x7F 的字节（mp4 的 box size、mp3 的帧头 0xFF…）
      final Uint8List raw = Uint8List.fromList(<int>[
        0x00, 0x00, 0x00, 0x20, // box size
        0x66, 0x74, 0x79, 0x70, // 'ftyp'
        0xFF, 0xFB, 0x90, 0x00, // 一个 mp3 帧头的样子
        0x80, 0xA0, 0xFE,
      ]);
      final FileContentInfo info = FileContentInfo(
        // 插件那条路：utf8.decode 失败 ⇒ latin1.decode
        content: latin1.decode(raw),
        size: raw.length,
        encoding: 'utf-8',
      );
      expect(
        MediaProbe.mediaBytesOf(info),
        raw,
        reason: 'latin1.encode 是 latin1.decode 的逐字节精确逆运算',
      );
    });

    test('真 UTF-8 文本（含多字节字符）⇒ 返回 null（不是二进制容器，别喂垃圾）', () {
      final FileContentInfo info = FileContentInfo(
        content: '这段是中文，utf8.decode 会成功所以插件回的就是文本',
        size: 100,
        encoding: 'utf-8',
      );
      expect(
        MediaProbe.mediaBytesOf(info),
        isNull,
        reason: 'latin1.encode 遇到 >0xFF 的码点会抛 —— 明确放弃，不做"差不多"',
      );
    });

    test('坏的 base64 ⇒ null（不抛异常）', () {
      final FileContentInfo info = FileContentInfo(
        content: '!!!not base64!!!',
        size: 10,
        encoding: 'base64',
      );
      expect(MediaProbe.mediaBytesOf(info), isNull);
    });
  });

  group('音频时长', () {
    test('wav：RIFF + fmt（byteRate）+ data 长度', () async {
      // 44.1kHz / 16bit / 单声道 ⇒ byteRate = 44100 × 2 = 88200 B/s
      // data 882000 字节 ⇒ 10 秒
      final Uint8List wav = _wav(bytesPerSecond: 88200, dataBytes: 882000);
      final MediaInfo? info = await _probeBytes('a.wav', wav);
      expect(info?.durationMs, 10000);
      expect(info?.durationText, '0:10');
    });

    test('flac：STREAMINFO 的采样率与总样本数', () async {
      // 44100 Hz、441000 个样本 ⇒ 10 秒
      final Uint8List flac = _flac(sampleRate: 44100, totalSamples: 441000);
      final MediaInfo? info = await _probeBytes('a.flac', flac);
      expect(info?.durationMs, 10000);
    });

    test('m4a：moov/mvhd（v0）的 timescale 与 duration', () async {
      // timescale 1000、duration 12500 ⇒ 12.5 秒
      final Uint8List m4a = _mvhdV0(timescale: 1000, duration: 12500);
      final MediaInfo? info = await _probeBytes('a.m4a', m4a);
      expect(info?.durationMs, 12500);
      expect(info?.durationText, '0:13', reason: '四舍五入到秒');
    });

    test('mp3 CBR：帧头 128kbps/44.1kHz，无 Xing ⇒ 按字节估算', () async {
      // 128 kbps = 16000 B/s；160000 字节 ⇒ 10 秒
      final Uint8List mp3 = _mp3Cbr(totalBytes: 160000, hasXing: false);
      final MediaInfo? info = await _probeBytes('a.mp3', mp3);
      expect(info?.durationMs, 10000);
    });

    test('mp3 + Xing 帧数优先于 CBR 估算（VBR 才算得准）', () async {
      // 44100 Hz、每帧 1152 样本、1000 帧 ⇒ 26.12 秒
      final Uint8List mp3 = _mp3Cbr(totalBytes: 100000, hasXing: true, xingFrames: 1000);
      final MediaInfo? info = await _probeBytes('a.mp3', mp3);
      expect(info?.durationMs, closeTo(26122, 5));
    });

    test('mp3 带 ID3v2 标签：先跳过标签再找帧头', () async {
      final Uint8List bare = _mp3Cbr(totalBytes: 160000, hasXing: false);
      final Uint8List tagged = Uint8List.fromList(<int>[
        ..._id3v2(payloadBytes: 128),
        ...bare,
      ]);
      final MediaInfo? info = await _probeBytes('a.mp3', tagged);
      expect(
        info?.durationMs,
        closeTo(10000, 20),
        reason: '跳过 ID3 后估算仍应接近 10 秒（标签本身不算音频）',
      );
    });

    test('ogg 本期不支持时长 ⇒ null（不显示假的 00:00）', () async {
      final MediaInfo? info = await _probeBytes(
        'a.ogg',
        Uint8List.fromList(utf8.encode('OggS....and.the.rest')),
      );
      expect(info, isNull);
    });

    test('垃圾字节 ⇒ null（不猜）', () async {
      final MediaInfo? info = await _probeBytes(
        'a.wav',
        Uint8List.fromList(<int>[1, 2, 3, 4, 5, 6, 7, 8]),
      );
      expect(info, isNull);
    });
  });

  group('视频封面：容器内嵌 covr', () {
    test('moov/udta/meta/ilst/covr/data ⇒ 取出图像字节', () async {
      final Uint8List jpeg = Uint8List.fromList(<int>[0xFF, 0xD8, 0xFF, 0xE0, 1, 2, 3, 4]);
      final Uint8List mp4 = _mp4WithCover(jpeg);
      final MediaInfo? info = await _probeBytes(
        'a.mp4',
        mp4,
        // 没有同目录同名图 ⇒ 走第 ② 级（容器内嵌）
        kind: null,
      );
      expect(info?.coverBytes, jpeg);
    });

    test('没有 covr ⇒ null（视频卡退化成大图标）', () async {
      final MediaInfo? info = await _probeBytes(
        'a.mp4',
        _mvhdV0(timescale: 1000, duration: 5000),
      );
      expect(info, isNull);
    });
  });

  group('时长文本', () {
    test('mm:ss / h:mm:ss / 空', () {
      expect(const MediaInfo(durationMs: 0).durationText, '');
      expect(const MediaInfo(durationMs: -5).durationText, '');
      expect(const MediaInfo(durationMs: 5000).durationText, '0:05');
      expect(const MediaInfo(durationMs: 59999).durationText, '1:00',
          reason: '四舍五入到秒');
      expect(const MediaInfo(durationMs: 3661000).durationText, '1:01:01');
    });

    test('拿不到时长就是空串（不显示 00:00）', () {
      expect(const MediaInfo().durationText, '');
      expect(const MediaInfo().isEmpty, isTrue);
    });
  });
}

/// 直接喂字节走探测（绕过网络）：把字节包成插件那种"文本回包"再还原。
///
/// 为什么这样绕：`probe()` 的网络路径由 widget 测试覆盖，这里要验的是**算式**。
/// 走 `mediaBytesOf` 而不是直接调私有方法，是为了同时证明"还原 → 解析"这条链是通的。
Future<MediaInfo?> _probeBytes(String name, Uint8List bytes, {Object? kind}) async {
  final FileContentInfo info = FileContentInfo(
    content: latin1.decode(bytes),
    size: bytes.length,
    encoding: 'utf-8',
  );
  final Uint8List? restored = MediaProbe.mediaBytesOf(info);
  if (restored == null) return null;
  // 用公开入口无法只给字节，所以这里直接借用"还原后的字节"验算式：
  // 通过 probe 的纯算术部分（组装成 MediaInfo）由下面的 helper 完成。
  return MediaProbeProbeHelper.parse(name, restored);
}

/// 只读测试用的转发壳（见 `MediaProbe` 末尾的 `@visibleForTesting` 段）。
class MediaProbeProbeHelper {
  static MediaInfo? parse(String name, Uint8List bytes) =>
      MediaProbe.parseBytesForTest(name, bytes);
}

// ───────────────────────── fixture 构造 ─────────────────────────

/// wav：RIFF/WAVE + fmt（byteRate）+ data。
Uint8List _wav({required int bytesPerSecond, required int dataBytes}) {
  final Uint8List out = Uint8List(44 + 8);
  final ByteData d = ByteData.view(out.buffer);
  // RIFF header
  _asciiInto(out, 0, 'RIFF');
  d.setUint32(4, out.length - 8, Endian.little);
  _asciiInto(out, 8, 'WAVE');
  // fmt  chunk（16 字节）
  _asciiInto(out, 12, 'fmt ');
  d.setUint32(16, 16, Endian.little);
  d.setUint16(20, 1, Endian.little); // PCM
  d.setUint16(22, 1, Endian.little); // 单声道
  d.setUint32(24, 44100, Endian.little); // sampleRate
  d.setUint32(28, bytesPerSecond, Endian.little); // byteRate
  d.setUint16(32, 2, Endian.little); // blockAlign
  d.setUint16(34, 16, Endian.little); // bitsPerSample
  // data chunk
  _asciiInto(out, 36, 'data');
  d.setUint32(40, dataBytes, Endian.little);
  return out;
}

/// flac：`fLaC` + STREAMINFO（type 0，34 字节，last=1）。
Uint8List _flac({required int sampleRate, required int totalSamples}) {
  final Uint8List out = Uint8List(4 + 4 + 34);
  _asciiInto(out, 0, 'fLaC');
  out[4] = 0x80; // last-metadata-block + type 0
  out[5] = 0x00;
  out[6] = 0x00;
  out[7] = 34; // 长度 34
  // STREAMINFO 正文从 8 开始：minBlock(2) maxBlock(2) minFrame(3) maxFrame(3) ⇒ 偏移 10
  final int o = 8 + 10;
  // sampleRate(20) channels(3) bps(5) totalSamples(36)
  out[o] = (sampleRate >> 12) & 0xFF;
  out[o + 1] = (sampleRate >> 4) & 0xFF;
  out[o + 2] = ((sampleRate & 0x0F) << 4) | (1 << 1); // channels-1 = 0 → 单声道
  out[o + 3] = ((totalSamples >> 32) & 0x0F);
  out[o + 4] = (totalSamples >> 24) & 0xFF;
  out[o + 5] = (totalSamples >> 16) & 0xFF;
  out[o + 6] = (totalSamples >> 8) & 0xFF;
  out[o + 7] = totalSamples & 0xFF;
  return out;
}

/// mp4：只有一个 `moov` 包着 `mvhd`（version 0）。
Uint8List _mvhdV0({required int timescale, required int duration}) {
  final Uint8List mvhdBody = Uint8List(100);
  final ByteData d = ByteData.view(mvhdBody.buffer);
  mvhdBody[0] = 0; // version 0
  d.setUint32(12, timescale, Endian.big);
  d.setUint32(16, duration, Endian.big);
  return _box('moov', <Uint8List>[_box('mvhd', <Uint8List>[mvhdBody])]);
}

/// mp4：moov/udta/meta/ilst/covr/data —— 内嵌封面。
Uint8List _mp4WithCover(Uint8List image) {
  final Uint8List dataPayload = Uint8List(8 + image.length);
  final ByteData d = ByteData.view(dataPayload.buffer);
  d.setUint32(0, 0); // version/flags
  d.setUint32(4, 13); // type（13 = JPEG）
  dataPayload.setRange(8, dataPayload.length, image);
  final Uint8List covr = _box('covr', <Uint8List>[_box('data', <Uint8List>[dataPayload])]);
  final ByteData metaBody = ByteData(4); // meta 是 FullBox：4 字节 version/flags 之后才是子 box
  final Uint8List ilst = _box('ilst', <Uint8List>[covr]);
  final Uint8List meta = _box('meta', <Uint8List>[
    metaBody.buffer.asUint8List(),
    ilst,
  ]);
  final Uint8List udta = _box('udta', <Uint8List>[meta]);
  return _box('moov', <Uint8List>[udta]);
}

/// 拼一个 mp4 box（`size(4) + type(4) + 内容`）。
Uint8List _box(String type, List<Uint8List> children) {
  final int contentLength =
      children.fold<int>(0, (int sum, Uint8List c) => sum + c.length);
  final Uint8List out = Uint8List(8 + contentLength);
  final ByteData d = ByteData.view(out.buffer);
  d.setUint32(0, out.length, Endian.big);
  _asciiInto(out, 4, type);
  int at = 8;
  for (final Uint8List child in children) {
    out.setRange(at, at + child.length, child);
    at += child.length;
  }
  return out;
}

/// mp3：ID3v2（可选的标签）+ 一个 128kbps/44.1kHz 帧头 + 填充到指定字节数。
Uint8List _mp3Cbr({
  required int totalBytes,
  required bool hasXing,
  int xingFrames = 0,
}) {
  final Uint8List out = Uint8List(totalBytes);
  // 帧头：FF FB 90 00
  out[0] = 0xFF;
  out[1] = 0xFB;
  out[2] = 0x90;
  out[3] = 0x00;
  if (hasXing) {
    // Xing 位于帧头(4) + side info(32，立体声 MPEG1) 之后
    const int xingAt = 4 + 32;
    _asciiInto(out, xingAt, 'Xing');
    final ByteData d = ByteData.view(out.buffer);
    d.setUint32(xingAt + 4, 0x1, Endian.big); // flags：有 frames 字段
    d.setUint32(xingAt + 8, xingFrames, Endian.big);
  }
  return out;
}

/// 一个 128 字节 payload 的 ID3v2.3 标签头（total = 10 + payload）。
Uint8List _id3v2({required int payloadBytes}) {
  final Uint8List out = Uint8List(10 + payloadBytes);
  _asciiInto(out, 0, 'ID3');
  out[3] = 3; // version
  out[4] = 0;
  out[5] = 0; // flags
  // syncsafe：每字节 7 bit
  out[6] = (payloadBytes >> 21) & 0x7F;
  out[7] = (payloadBytes >> 14) & 0x7F;
  out[8] = (payloadBytes >> 7) & 0x7F;
  out[9] = payloadBytes & 0x7F;
  return out;
}

void _asciiInto(Uint8List out, int at, String text) {
  for (int i = 0; i < text.length; i++) {
    out[at + i] = text.codeUnitAt(i);
  }
}
