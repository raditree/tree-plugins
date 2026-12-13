import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:tree_ui_default/io/api_service.dart';
import 'package:tree_ui_default/ui/models/file_content.dart';
import 'package:tree_ui_default/ui/services/chunked_text_source.dart';

/// 插座：`TextSource`（P4 T2-3）。
///
/// 钉三件事：
/// 1. **阈值判定只在一处**（[ChunkedTextSource.shouldChunk] / [textSourceFor]）；
/// 2. 分块源按行窗口拉取、`atEnd` 与行号偏移正确（大小文件走不同实现）；
/// 3. **降级契约**：分段失败就退回整份读；`loadAll` 遇到截断 / 二进制给可读原因
///    （编辑闸门要靠它，写回截断内容等于把用户文件截短）。
///
/// 假核心真起 HttpServer：只有真发一次请求，才能验证"打到的是哪组查询参数"。
class FakeCore {
  FakeCore._(this._http);
  final HttpServer _http;

  /// 每行形如 `line-<n>`，一共 [totalLines] 行
  int totalLines = 0;
  int byteSize = 0;
  bool binary = false;

  /// 整份读时是否被插件截断（模拟 > 8 MiB）
  bool wholeTruncated = false;

  /// 让它**不认**分段参数（返回整份、忽略 start_line）——模拟插件没升级
  bool ignoreWindowParams = false;

  /// 收到的查询串（每次请求一条）
  final List<Map<String, String>> queries = <Map<String, String>>[];

  static Future<FakeCore> start() async {
    final HttpServer http = await HttpServer.bind(
      InternetAddress.loopbackIPv4,
      0,
    );
    final FakeCore core = FakeCore._(http);
    http.listen(core._handle);
    return core;
  }

  String get baseUrl => 'http://127.0.0.1:${_http.port}';
  Future<void> close() => _http.close(force: true);

  String _lineAt(int n) => 'line-$n';

  Future<void> _handle(HttpRequest request) async {
    final Map<String, String> q = request.uri.queryParameters;
    queries.add(q);
    final int? startLine = int.tryParse(q['start_line'] ?? '');
    final int? lineCount = int.tryParse(q['line_count'] ?? '');
    final bool windowed =
        !ignoreWindowParams && (startLine != null || lineCount != null);

    String content;
    int start = 1;
    bool truncated;
    if (windowed) {
      start = startLine ?? 1;
      final int want = lineCount ?? totalLines;
      final int end = (start + want - 1).clamp(1, totalLines);
      final StringBuffer buffer = StringBuffer();
      for (int i = start; i <= end; i++) {
        buffer.writeln(_lineAt(i));
      }
      content = buffer.toString();
      truncated = end < totalLines;
    } else {
      // 老路：整份（或"被截断"的前 400 行）
      final int end = wholeTruncated ? (totalLines > 400 ? 400 : totalLines) : totalLines;
      final StringBuffer buffer = StringBuffer();
      for (int i = 1; i <= end; i++) {
        buffer.writeln(_lineAt(i));
      }
      content = buffer.toString();
      truncated = end < totalLines;
    }

    final Map<String, dynamic> payload = <String, dynamic>{
      'content': content,
      'path': q['path'] ?? '',
      'size': byteSize,
      'encoding': 'utf-8',
      'truncated': truncated,
      if (windowed) 'start_line': start,
      if (windowed) 'total_lines': totalLines,
      'binary': binary,
    };
    request.response.statusCode = 200;
    request.response.headers.contentType = ContentType.json;
    request.response.write(jsonEncode(payload));
    await request.response.close();
  }
}

void main() {
  late FakeCore core;

  setUpAll(() {
    HttpOverrides.global = null;
  });

  setUp(() async {
    core = await FakeCore.start();
    ApiService.baseUrl = core.baseUrl;
    ApiService.setToken('test-token');
    core.totalLines = 900;
    core.byteSize = 3 * 1024 * 1024; // 3 MB：典型"打开就卡"的日志
  });

  tearDown(() async {
    await core.close();
  });

  group('阈值：该不该分段只在一处判', () {
    test('64 KiB 是分界线（超过才分段）', () {
      // 2026-12-13 从 512 KiB 降到 64 KiB：115 KB / 2721 行的 .dart 打开要 10s+
      // （根因是全文本一次性布局，见 lib/README.md 不变量 43 与 perf 用例的实测）
      expect(ChunkedTextSource.shouldChunk(64 * 1024), isFalse);
      expect(ChunkedTextSource.shouldChunk(64 * 1024 + 1), isTrue);
      expect(ChunkedTextSource.shouldChunk(115 * 1024), isTrue, reason: '用户那份 112 KB 的文件');
      expect(ChunkedTextSource.shouldChunk(3 * 1024 * 1024), isTrue);
    });

    test('textSourceFor 按大小给出对应实现', () {
      expect(
        textSourceFor(
          workspaceId: 'ws',
          path: 'a.txt',
          teamId: '',
          byteSize: 1024,
        ),
        isA<WholeTextSource>(),
      );
      expect(
        textSourceFor(
          workspaceId: 'ws',
          path: 'big.log',
          teamId: '',
          byteSize: 3 * 1024 * 1024,
        ),
        isA<ChunkedTextSource>(),
      );
    });
  });

  group('分块源：按行窗口拉', () {
    test('首屏只拉 1 块（100 行），带准确的行号偏移与总行数', () async {
      final ChunkedTextSource source = ChunkedTextSource(
        workspaceId: 'ws',
        path: 'big.log',
      );
      final TextWindow first = await source.loadFirst();

      final List<String> lines = first.text
          .split('\n')
          .where((String l) => l.isNotEmpty)
          .toList();
      expect(lines.first, 'line-1');
      expect(lines.last, 'line-100', reason: '每块 100 行（2026-12-13 拍板）');
      expect(first.startLine, 1);
      expect(first.totalLines, 900);
      expect(first.atEnd, isFalse, reason: '后面还有 800 行');
      expect(source.isComplete, isFalse, reason: '分块源永远不算"完整"');

      // 真的只请求了一块（不是整份）
      expect(core.queries, hasLength(1));
      expect(core.queries.single['start_line'], '1');
      expect(core.queries.single['line_count'], '100');
    });

    test('往下滚继续拉：行号接得上，拉到底 atEnd', () async {
      final ChunkedTextSource source = ChunkedTextSource(
        workspaceId: 'ws',
        path: 'big.log',
      );
      await source.loadFirst();
      final TextWindow second = (await source.loadNext())!;
      expect(second.startLine, 101, reason: '接着上一块的行号，不重叠');
      expect(second.text.split('\n').first, 'line-101');

      // 900 行 / 每块 100 ⇒ 共 9 个**渲染块**（second 是第 2 块，循环再取 7 块）
      TextWindow window = second;
      int renderBlocks = 2;
      while (!window.atEnd) {
        final TextWindow? next = await source.loadNext();
        expect(next, isNotNull);
        window = next!;
        renderBlocks++;
        expect(renderBlocks, lessThan(30), reason: '别死循环');
      }
      expect(window.atEnd, isTrue);
      expect(window.totalLines, 900);
      expect(renderBlocks, 9, reason: '900 行 / 每块 100 行 = 9 个渲染块');
      // **渲染块数**与**请求次数**是两件事（用户 2026-12-13）：
      // - 首块单独发一次（100 行，保证首屏快）；
      // - 之后每次请求拉 kFetchLines=1000 行，供 10 次渲染。
      // 900 行 ⇒ 首块 1 次 + 后续 1 次 = **2 次**往返（不是 9 次）。
      final List<Map<String, String>> windowed = core.queries
          .where((Map<String, String> q) => q.containsKey('start_line'))
          .toList();
      expect(
        windowed,
        hasLength(2),
        reason: '首块 100 行 + 后续一次 1000 行 = 2 次往返（早先是 9 次）',
      );
      expect(windowed.last['line_count'], '1000', reason: '后续请求按 kFetchLines 拉');
      expect(
        await source.loadNext(),
        isNull,
        reason: '到底就不再发请求',
      );
    });

    test('小文件走整份源：一次请求、atEnd 立即为真', () async {
      core.totalLines = 20;
      core.byteSize = 800;
      final TextSource source = textSourceFor(
        workspaceId: 'ws',
        path: 'small.txt',
        teamId: '',
        byteSize: 800,
      );
      final TextWindow window = await source.loadFirst();
      expect(window.atEnd, isTrue);
      expect(window.text.split('\n').first, 'line-1');
      expect(core.queries, hasLength(1));
      expect(
        core.queries.single.containsKey('start_line'),
        isFalse,
        reason: '小文件走老路：不许带分段参数',
      );
    });
  });

  group('降级契约', () {
    test('插件不认分段参数 ⇒ 退回整份读（不报错、内容仍对）', () async {
      core.ignoreWindowParams = true;
      final ChunkedTextSource source = ChunkedTextSource(
        workspaceId: 'ws',
        path: 'big.log',
      );
      final TextWindow window = await source.loadFirst();
      // 插件忽略了窗口参数、回了整份：内容有 line-900（说明拿到了全文）。
      //
      // 这里**不**断言 atEnd：那是"后端有没有按行切"的知识，插件不认参数时它
      // 自己也不知道边界；能保证的是**内容对、不报错**（降级契约的全部承诺）。
      expect(window.text, contains('line-900'));
      expect(window.text, contains('line-1'));
      expect(window.binary, isFalse);
      // 关键：这条路**真的走通了**，没有把异常抛给查看器
      expect(source.byteSize, greaterThan(0));
    });

    test('loadAll 读到截断 ⇒ 抛出可读原因（编辑闸门不许把文件截短）', () async {
      core.wholeTruncated = true;
      final ChunkedTextSource source = ChunkedTextSource(
        workspaceId: 'ws',
        path: 'big.log',
      );
      await expectLater(
        source.loadAll(),
        throwsA(
          isA<TextSourceException>().having(
            (TextSourceException e) => e.message,
            'message',
            contains('完整内容请下载'),
          ),
        ),
      );
    });

    test('loadAll 读到二进制 ⇒ 抛出可读原因', () async {
      core.binary = true;
      final ChunkedTextSource source = ChunkedTextSource(
        workspaceId: 'ws',
        path: 'big.log',
      );
      await expectLater(
        source.loadAll(),
        throwsA(
          isA<TextSourceException>().having(
            (TextSourceException e) => e.message,
            'message',
            contains('二进制'),
          ),
        ),
      );
    });

    test('loadAll 正常：不给分段参数，一次拿全文', () async {
      final ChunkedTextSource source = ChunkedTextSource(
        workspaceId: 'ws',
        path: 'big.log',
      );
      final String all = await source.loadAll();
      expect(all, contains('line-900'));
      expect(
        core.queries.last.containsKey('start_line'),
        isFalse,
        reason: '整份读必须不带行参数（这才是老路）',
      );
    });
  });

  group('FileContentInfo 解析新字段', () {
    test('start_line / total_lines / binary 从响应里读出来', () async {
      final FileContentInfo info = await ApiService.getFileContentInfo(
        'ws',
        'big.log',
        startLine: 101,
        lineCount: 50,
      );
      expect(info.startLine, 101);
      expect(info.totalLines, 900);
      expect(info.binary, isFalse);
    });
  });
}
