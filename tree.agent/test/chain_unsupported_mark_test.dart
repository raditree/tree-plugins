import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'ported_core.dart';

/// 「重启后不再试」的门禁（2026-12-13 用户拍板）。
///
/// 背景：口径本来是"每个会话开始时试一次增量"（成本低，换端点将来支持时能用上）。
/// 用户补充了一条边界：**系统重启后不应再试**——那时上下文可能已经很长。
/// 实测现场 `ses_1797090595078_2332b9_7e2` 重启后第一跳就是 1,422,035 字符
/// （≈49 万 token），再撞一次 400 与"新建会话试一次"差两个数量级。
///
/// 因此"已确认不支持"必须**落盘**：进程内存活不过重启。
void main() {
  late Directory temp;

  setUp(() {
    temp = Directory.systemTemp.createTempSync('chain_mark_test_');
  });

  tearDown(() {
    if (temp.existsSync()) temp.deleteSync(recursive: true);
  });

  group('ChainUnsupportedMark 落盘标记', () {
    test('没写过 ⇒ 不匹配（新会话照常拥有一次试错机会）', () {
      final ChainUnsupportedMark mark = ChainUnsupportedMark(
        ChainUnsupportedMark.fileFor(temp.path),
      );
      expect(mark.matchesModelKey('m|https://x'), isFalse);
    });

    test('写了 ⇒ 同一 modelKey 匹配，别的 modelKey 不匹配（换模型要重新试）', () {
      final ChainUnsupportedMark mark = ChainUnsupportedMark(
        ChainUnsupportedMark.fileFor(temp.path),
      );
      expect(mark.write('deepseek-v4.1-flash|https://go'), isTrue);
      expect(mark.matchesModelKey('deepseek-v4.1-flash|https://go'), isTrue);
      expect(
        mark.matchesModelKey('gpt-6-luna|https://go'),
        isFalse,
        reason: '换成原生 Responses 模型必须重新获得试错机会',
      );
    });

    test('标记文件落在会话目录下，文件名固定', () {
      final String path = ChainUnsupportedMark.fileFor(temp.path);
      expect(p.basename(path), 'chain_unsupported.json');
      final ChainUnsupportedMark mark = ChainUnsupportedMark(path);
      mark.write('m|x');
      expect(File(path).existsSync(), isTrue);
    });

    test('坏文件 / 空文件一律当未标记（宁可多试一次，也不因读盘问题永久关掉能力）', () {
      final String path = ChainUnsupportedMark.fileFor(temp.path);
      File(path).writeAsStringSync('');
      expect(ChainUnsupportedMark(path).matchesModelKey('m|x'), isFalse);

      File(path).writeAsStringSync('这不是 JSON');
      expect(ChainUnsupportedMark(path).matchesModelKey('m|x'), isFalse);

      File(path).writeAsStringSync('{"model_key": }');
      expect(ChainUnsupportedMark(path).matchesModelKey('m|x'), isFalse);
    });

    test('clear 后回到未标记（模型改回支持时会重新试）', () {
      final ChainUnsupportedMark mark = ChainUnsupportedMark(
        ChainUnsupportedMark.fileFor(temp.path),
      );
      mark.write('m|x');
      expect(mark.matchesModelKey('m|x'), isTrue);
      expect(mark.clear(), isTrue);
      expect(mark.matchesModelKey('m|x'), isFalse);
    });

    test('写进不存在的深层目录会自建父目录', () {
      final String deep = p.join(temp.path, 'a', 'b', 'c');
      final ChainUnsupportedMark mark = ChainUnsupportedMark(
        ChainUnsupportedMark.fileFor(deep),
      );
      expect(mark.write('m|x'), isTrue);
      expect(mark.matchesModelKey('m|x'), isTrue);
    });
  });
}
