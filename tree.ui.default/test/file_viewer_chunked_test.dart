import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:tree_ui_default/io/api_service.dart';
import 'package:tree_ui_default/ui/services/chunked_text_source.dart';
import 'package:tree_ui_default/ui/services/editor_settings.dart';
import 'package:tree_ui_default/ui/widgets/file_viewer.dart';

/// 大文件**自动懒加载**（用户 2026-12-13 拍板）：
/// 「按需加载与编辑不矛盾，不用显示按需加载，自动懒加载，每块 100 行，边加载边渲染」
///
/// 钉四件事：
/// 1. 大文件**照样可编辑**，且**没有**「按需加载」提示条 / 「加载全文并编辑」按钮；
/// 2. 每块 **100 行**，自动补（用户不滚也会长）；
/// 3. 小文件走老路（一次整份、不带分段参数）；
/// 4. **保存前补齐剩余块**——懒加载不许把文件截短（数据安全）。
///
/// 为什么给 [FileViewer] 注入 [TextSource]：自动补是"后台按块拉 + 每块渲染"的循环，
/// 只有在**真实 IO** 下才自然推进；`flutter_test` 的假时钟里 HTTP 完成回调等不到
/// 推进、推进又要等请求回来，两者互等把用例挂了 10 分钟（实测）。注入内存实现后
/// 逻辑照样真跑，且可以精确用 `pump()` 步进。
class FakeCore {
  FakeCore._(this._http);
  final HttpServer _http;

  int totalLines = 0;
  int byteSize = 0;

  final List<Map<String, String>> queries = <Map<String, String>>[];
  final List<String> saves = <String>[];

  static Future<FakeCore> start() async {
    final HttpServer http = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final FakeCore core = FakeCore._(http);
    http.listen(core._handle);
    return core;
  }

  String get baseUrl => 'http://127.0.0.1:${_http.port}';
  Future<void> close() => _http.close(force: true);

  Future<void> _handle(HttpRequest request) async {
    final String raw = await utf8.decoder.bind(request).join();
    if (request.method == 'PUT') {
      final Map<String, dynamic> body = jsonDecode(raw) as Map<String, dynamic>;
      saves.add(body['content'] as String? ?? '');
      request.response.statusCode = 200;
      request.response.headers.contentType = ContentType.json;
      request.response.write(
        jsonEncode(<String, dynamic>{
          'success': true,
          'size': (body['content'] as String? ?? '').length,
        }),
      );
      await request.response.close();
      return;
    }
    final Map<String, String> q = request.uri.queryParameters;
    queries.add(q);
    final int? startLine = int.tryParse(q['start_line'] ?? '');
    final int? lineCount = int.tryParse(q['line_count'] ?? '');
    final bool windowed = startLine != null || lineCount != null;

    String content;
    final int start = windowed ? (startLine ?? 1) : 1;
    final int want = windowed ? (lineCount ?? totalLines) : totalLines;
    final int end = (start + want - 1).clamp(1, totalLines);
    final StringBuffer buffer = StringBuffer();
    for (int i = start; i <= end; i++) {
      buffer.writeln('line-$i');
    }
    content = buffer.toString();

    request.response.statusCode = 200;
    request.response.headers.contentType = ContentType.json;
    request.response.write(
      jsonEncode(<String, dynamic>{
        'content': content,
        'path': q['path'] ?? '',
        'size': byteSize,
        'encoding': 'utf-8',
        'truncated': end < totalLines,
        if (windowed) 'start_line': startLine,
        if (windowed) 'total_lines': totalLines,
        'binary': false,
      }),
    );
    await request.response.close();
  }
}

/// **内存文本源**（测试专用）：同步给块，不碰网络。
class MemoryTextSource implements TextSource {
  MemoryTextSource({required this.lines, this.chunk = 100});

  /// 全文行（`line-1` … `line-N`）
  final int lines;
  final int chunk;

  int _cursor = 1;
  int _total = 0;
  int _loaded = 0;

  /// 每块取了几次（测试断言"是不是真的按块拉"）
  final List<int> requestedStarts = <int>[];

  @override
  int get totalLines => _total;

  @override
  int get byteSize => lines * 8;

  @override
  bool get isBinary => false;

  @override
  bool get isComplete => _loaded >= lines;

  @override
  Future<TextWindow> loadFirst() async {
    _total = lines;
    return _windowFrom(1);
  }

  @override
  Future<TextWindow?> loadNext() async {
    if (_loaded >= lines) return null;
    return _windowFrom(_cursor);
  }

  @override
  Future<String> loadAll() async => _range(1, lines);

  @override
  Future<String> loadRange({required int startLine, required int count}) async =>
      _range(startLine, count);

  TextWindow _windowFrom(int start) {
    requestedStarts.add(start);
    final int end = (start + chunk - 1).clamp(1, lines);
    final String text = _range(start, end - start + 1);
    _cursor = end + 1;
    _loaded = end;
    return TextWindow(
      text: text,
      startLine: start,
      totalLines: lines,
      atEnd: end >= lines,
      truncated: end < lines,
      binary: false,
      byteSize: lines * 8,
    );
  }

  String _range(int start, int count) {
    if (start > lines || count <= 0) return '';
    final int end = (start + count - 1).clamp(1, lines);
    final StringBuffer buffer = StringBuffer();
    for (int i = start; i <= end; i++) {
      buffer.writeln('line-$i');
    }
    return buffer.toString();
  }
}

Future<void> settleIo(WidgetTester tester, {int rounds = 12}) async {
  for (int i = 0; i < rounds; i++) {
    // 后台懒加载用**真实定时器 + endOfFrame** 让出（产品代码必须这样，
    // 见 `_yieldToEventLoop` 的注释）。flutter_test 里两件事都要显式做：
    // ① runAsync 推真实事件循环（放行 Timer）；② pump 真正画一帧（放行 endOfFrame）。
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 10)),
    );
    await tester.pump(const Duration(milliseconds: 16));
  }
}

void main() {
  late FakeCore core;

  setUpAll(() {
    HttpOverrides.global = null;
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    await EditorSettings.instance.setSaveOnBlur(false);
    await EditorSettings.instance.setHighlight(false);
    core = await FakeCore.start();
    ApiService.baseUrl = core.baseUrl;
    ApiService.setToken('test-token');
  });

  tearDown(() async {
    await core.close();
  });

  FileViewer viewer({MemoryTextSource? source, String path = 'huge.log'}) =>
      FileViewer(
        workspaceId: 'ws1',
        teamId: 'ws1',
        filePath: path,
        textSourceFactory: source == null ? null : () => source,
      );

  Future<void> pump(
    WidgetTester tester,
    FileViewer widget, {
    double width = 900,
    double height = 620,
  }) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SizedBox(width: width, height: height, child: widget),
        ),
      ),
    );
    await settleIo(tester);
  }

  group('自动懒加载：可编辑、无提示条、每块 100 行', () {
    testWidgets('大文件照样可编辑，且没有「按需加载」提示条与按钮', (
      WidgetTester tester,
    ) async {
      core.totalLines = 3000;
      core.byteSize = 3 * 1024 * 1024;
      final MemoryTextSource source = MemoryTextSource(lines: 3000);
      await pump(tester, viewer(source: source));

      expect(
        find.byType(TextField),
        findsOneWidget,
        reason: '懒加载与编辑不矛盾：照样给文本域',
      );
      expect(find.textContaining('大文件按需加载'), findsNothing);
      expect(find.textContaining('加载全文'), findsNothing);
      expect(find.byKey(const ValueKey<String>('chunked-load-all')), findsNothing);
    });

    testWidgets('每块 100 行；后台自动把全文拉完（无需滚动）', (
      WidgetTester tester,
    ) async {
      core.totalLines = 5000;
      core.byteSize = 3 * 1024 * 1024;
      final MemoryTextSource source = MemoryTextSource(lines: 5000);
      await pump(tester, viewer(source: source));

      // 首块从第 1 行起；后台连续加载会按 100 行一块一路拉下去
      expect(source.requestedStarts.first, 1);
      expect(
        source.requestedStarts[1],
        101,
        reason: '每块 100 行：第二块从第 101 行起',
      );
      // 用户 2026-12-13：「应后台继续加载文件」——不用滚也会一路拉到结尾。
      // 每块之间产品代码让出**一整帧**（为了不冻住 UI），所以这里要给足轮次。
      await settleIo(tester, rounds: 400);
      expect(
        source.requestedStarts.last,
        greaterThan(4900),
        reason: '后台把 5000 行拉完（最后一块的起点接近末尾）',
      );

      final TextField field =
          tester.widget<TextField>(find.byType(TextField).first);
      expect(field.controller!.text, contains('line-5000'));
    });

    testWidgets('小文件不受影响：一次整份读，不带分段参数', (
      WidgetTester tester,
    ) async {
      core.totalLines = 30;
      core.byteSize = 900;
      await pump(tester, viewer(path: 'small.txt'));
      expect(find.byType(TextField), findsWidgets);
      expect(
        core.queries.where((Map<String, String> q) => q.containsKey('start_line')),
        isEmpty,
        reason: '小文件走老路',
      );
    });
  });

  group('数据安全：保存前补齐剩余块（不许把文件截短）', () {
    testWidgets('只加载了前几块就保存 → 写回去的是**完整**文件', (
      WidgetTester tester,
    ) async {
      core.totalLines = 5000;
      core.byteSize = 3 * 1024 * 1024;
      final MemoryTextSource source = MemoryTextSource(lines: 5000);
      await pump(tester, viewer(source: source));

      // 后台会自动补完全文（用户 2026-12-13 要求）；这里要验的是**保存结果完整**：
      // 在末尾加一行，保存后文件必须既含全部原始行、也含用户加的那行。
      final TextField before =
          tester.widget<TextField>(find.byType(TextField).first);
      final String beforeEdit = before.controller!.text;
      await tester.tap(find.byType(TextField).first);
      await tester.pump();
      await tester.enterText(
        find.byType(TextField).first,
        '$beforeEdit用户加的一行\n',
      );
      await tester.pumpAndSettle();

      final FileViewerState state =
          tester.state<FileViewerState>(find.byType(FileViewer));
      expect(state.isDirty, isTrue, reason: '前提：改动要点亮脏标记');
      // **不要直接 await**：saveIfDirty 里有真实 HTTP（补齐 + PUT），
      // 在假时钟里那个 await 永不返回（实测把用例挂到 10 分钟超时）。
      // 正确做法是发起后交给 settleIo 逐帧推进真实事件循环。
      unawaited(state.saveIfDirty());
      // 后台会一路拉完（每块之间让出一整帧，给足轮次）
      await settleIo(tester, rounds: 400);

      expect(core.saves, isNotEmpty, reason: '确实写了盘');
      final String written = core.saves.last;
      expect(
        written,
        contains('line-5000'),
        reason: '**保存前必须补齐**：懒加载只拉了前几块，直接写回会把文件截短',
      );
      expect(written, contains('用户加的一行'), reason: '用户的改动要保留');
    });
  });

  group('用户 2026-12-13 的两个反馈', () {
    testWidgets('① 只有一个滚动条拇指（TextField 自带那条，外面不重复包）', (
      WidgetTester tester,
    ) async {
      core.totalLines = 5000;
      core.byteSize = 3 * 1024 * 1024;
      final MemoryTextSource source = MemoryTextSource(lines: 5000);
      await pump(tester, viewer(source: source));

      // 可编辑正文里出现 **0 个**外挂 Scrollbar（TextField 自己的滚动条不是
      // Scrollbar 控件，是 ScrollBehavior 挂的 RawScrollbar）
      final Iterable<Widget> scrollbars = tester.widgetList<Scrollbar>(
        find.byType(Scrollbar),
      );
      expect(
        scrollbars,
        isEmpty,
        reason: '「多了一个拇指」：TextField 自身已有滚动条，外面不能再包一层',
      );
    });

    testWidgets('② 后台连续把全文拉完（不经用户滚动）', (
      WidgetTester tester,
    ) async {
      core.totalLines = 20000;
      core.byteSize = 3 * 1024 * 1024;
      final MemoryTextSource source = MemoryTextSource(lines: 20000);
      await pump(tester, viewer(source: source), height: 620);

      // 后台继续拉（不用滚）。每块之间产品代码让出**一整帧**，所以这里要给足轮次。
      await settleIo(tester, rounds: 200);
      expect(
        source.requestedStarts.first,
        1,
        reason: '首块从第 1 行起',
      );
      expect(
        source.requestedStarts.last,
        greaterThan(19900),
        reason: '后台一路拉到第 19901 行（20000 行文件）',
      );
      final TextField after =
          tester.widget<TextField>(find.byType(TextField).first);
      expect(after.controller!.text, contains('line-20000'));
    });
  });

  group('常量', () {
    test('每块 100 行（首屏与后续同值）', () {
      expect(ChunkedTextSource.kChunkLines, 100);
      expect(ChunkedTextSource.kFirstWindowLines, 100);
      expect(ChunkedTextSource.kNextWindowLines, 100);
    });
  });
}
