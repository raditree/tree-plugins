import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:tree_ui_default/io/api_service.dart';
import 'package:tree_ui_default/ui/services/chunked_text_source.dart';
import 'package:tree_ui_default/ui/services/editor_settings.dart';
import 'package:tree_ui_default/ui/widgets/file_viewer.dart';

/// 大文件分段浏览与编辑闸门（P4 T2-3 / T2-4）的**端到端**接线。
///
/// 单测在 test/chunked_text_source_test.dart（插座本身）；这里只钉"查看器看到什么"：
/// 大文件首帧进浏览态（只读、带提示条、不一次读整份）、滚到底补拉、点「加载全文并编辑」
/// 之后的三种结局（成功 / 截断 / 二进制）。
class FakeCore {
  FakeCore._(this._http);
  final HttpServer _http;

  int totalLines = 0;
  int byteSize = 0;
  bool binary = false;

  /// 整份读（不带行参数）被插件截断
  bool wholeTruncated = false;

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

  Future<void> _handle(HttpRequest request) async {
    final Map<String, String> q = request.uri.queryParameters;
    queries.add(q);
    final int? startLine = int.tryParse(q['start_line'] ?? '');
    final int? lineCount = int.tryParse(q['line_count'] ?? '');
    final bool windowed = startLine != null || lineCount != null;

    String content;
    bool truncated;
    if (windowed) {
      final int start = startLine ?? 1;
      final int want = lineCount ?? totalLines;
      final int end = (start + want - 1).clamp(1, totalLines);
      final StringBuffer buffer = StringBuffer();
      for (int i = start; i <= end; i++) {
        buffer.writeln('line-$i');
      }
      content = buffer.toString();
      truncated = end < totalLines;
    } else {
      final int end = wholeTruncated
          ? (totalLines > 400 ? 400 : totalLines)
          : totalLines;
      final StringBuffer buffer = StringBuffer();
      for (int i = 1; i <= end; i++) {
        buffer.writeln('line-$i');
      }
      content = buffer.toString();
      truncated = end < totalLines;
    }

    request.response.statusCode = 200;
    request.response.headers.contentType = ContentType.json;
    request.response.write(
      jsonEncode(<String, dynamic>{
        'content': content,
        'path': q['path'] ?? '',
        'size': byteSize,
        'encoding': 'utf-8',
        'truncated': truncated,
        if (windowed) 'start_line': startLine,
        if (windowed) 'total_lines': totalLines,
        'binary': binary,
      }),
    );
    await request.response.close();
  }
}

Future<void> settleIo(WidgetTester tester, {int rounds = 14}) async {
  for (int i = 0; i < rounds; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 15)),
    );
    await tester.pump();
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

  Future<void> pumpViewer(WidgetTester tester, {required String path}) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: 900,
            height: 620,
            child: FileViewer(
              workspaceId: 'ws1',
              teamId: 'ws1',
              filePath: path,
            ),
          ),
        ),
      ),
    );
    await settleIo(tester);
  }

  group('T2-3 大文件首帧进浏览态', () {
    testWidgets('3 MB 文件：只读、带「已加载 N / M 行」提示条、首屏只拉一块', (
      WidgetTester tester,
    ) async {
      core.totalLines = 5000;
      core.byteSize = 3 * 1024 * 1024;
      await pumpViewer(tester, path: 'huge.log');

      // 只读：没有文本域（浏览态不建控制器）
      expect(find.byType(TextField), findsNothing);
      // 提示条如实说进度与总大小
      expect(find.textContaining('大文件按需加载'), findsOneWidget);
      expect(find.textContaining('已加载 120 / 5000 行'), findsOneWidget);
      expect(find.textContaining('3.0 MB'), findsOneWidget);
      // 有「加载全文并编辑」这颗入口
      expect(find.byKey(const ValueKey<String>('chunked-load-all')), findsOneWidget);
      // **首屏只发了一次分段请求**（不是整份）
      final List<Map<String, String>> windowed = core.queries
          .where((Map<String, String> q) => q.containsKey('start_line'))
          .toList();
      expect(windowed, hasLength(1));
      expect(windowed.single['line_count'], '120');
    });

    testWidgets('小文件不受影响：照常出文本域、没有浏览提示条', (WidgetTester tester) async {
      core.totalLines = 30;
      core.byteSize = 900;
      await pumpViewer(tester, path: 'small.txt');
      expect(find.byType(TextField), findsWidgets);
      expect(find.textContaining('大文件按需加载'), findsNothing);
    });

    testWidgets('滚到底补拉下一块：提示条进度跟着涨', (WidgetTester tester) async {
      core.totalLines = 5000;
      core.byteSize = 3 * 1024 * 1024;
      await pumpViewer(tester, path: 'huge.log');
      expect(find.textContaining('已加载 120 / 5000 行'), findsOneWidget);

      // 滚到底（触发 NotificationListener 的补拉）。补拉一次多一块，
      // 每次滚动后内容变长、maxScrollExtent 也跟着变大，所以反复滚。
      //
      // 断言用"进度**单调递增且确实补到了**"，不钉死具体行数：每块多少行是
      // `nextWindowLines` 的事（首屏 120 / 后续 400），改常量不该让这条用例红。
      final Finder scrollable = find
          .descendant(
            of: find.byType(FileViewer),
            matching: find.byType(Scrollable),
          )
          .first;
      int previous = 120;
      for (int i = 0; i < 3; i++) {
        final ScrollableState state = tester.state<ScrollableState>(scrollable);
        state.position.jumpTo(state.position.maxScrollExtent);
        await tester.pump();
        await settleIo(tester);
        final String banner = tester
            .widgetList<Text>(find.byType(Text))
            .map((Text t) => t.data ?? '')
            .firstWhere((String s) => s.contains('已加载'));
        final int loaded = int.parse(
          RegExp(r'已加载 (\d+) /').firstMatch(banner)!.group(1)!,
        );
        expect(loaded, greaterThan(previous), reason: '第 $i 次滚动后应当补拉了');
        previous = loaded;
      }
      expect(previous, greaterThan(120), reason: '确实补过块');
    });
  });

  group('T2-4 编辑闸门', () {
    testWidgets('点「加载全文并编辑」：拉全文成功后变成可编辑', (WidgetTester tester) async {
      core.totalLines = 1200;
      core.byteSize = 2 * 1024 * 1024;
      await pumpViewer(tester, path: 'huge.log');
      expect(find.byType(TextField), findsNothing, reason: '浏览态只读');

      await tester.tap(find.byKey(const ValueKey<String>('chunked-load-all')));
      await settleIo(tester);

      // 变成可编辑：有文本域，浏览提示条消失
      expect(find.byType(TextField), findsOneWidget);
      expect(find.textContaining('大文件按需加载'), findsNothing);
      // 内容确实是全文（能看到最后一行）
      final TextField field = tester.widget<TextField>(find.byType(TextField).first);
      expect(field.controller!.text, contains('line-1200'));
    });

    testWidgets('全文仍被截断 ⇒ 保持只读并给出可读原因', (WidgetTester tester) async {
      core.totalLines = 20000;
      core.byteSize = 12 * 1024 * 1024;
      core.wholeTruncated = true; // 整份读也只回了前 400 行
      await pumpViewer(tester, path: 'huge.log');

      await tester.tap(find.byKey(const ValueKey<String>('chunked-load-all')));
      await settleIo(tester);

      expect(find.byType(TextField), findsNothing, reason: '拿不到全文就不许编辑');
      expect(
        find.textContaining('完整内容请下载'),
        findsOneWidget,
        reason: '必须说清为什么不给编辑（不是静默拒绝）',
      );
    });

    testWidgets('全文判为二进制 ⇒ 保持只读并说明', (WidgetTester tester) async {
      core.totalLines = 3000;
      core.byteSize = 2 * 1024 * 1024;
      await pumpViewer(tester, path: 'huge.log');
      core.binary = true;

      await tester.tap(find.byKey(const ValueKey<String>('chunked-load-all')));
      await settleIo(tester);

      expect(find.byType(TextField), findsNothing);
      expect(find.textContaining('二进制'), findsOneWidget);
    });
  });

  group('阈值常量与查看器同源', () {
    test('kChunkedLoadThreshold 就是插座里的那个阈值', () {
      expect(kChunkedLoadThreshold, ChunkedTextSource.kChunkThresholdBytes);
      // 2026-12-13 从 512 KiB 降到 64 KiB：115 KB 的文件打开要 10s+（全文本一次性布局）
      expect(kChunkedLoadThreshold, 64 * 1024);
    });
  });
}
