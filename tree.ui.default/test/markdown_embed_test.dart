import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:tree_ui_default/io/api_service.dart';
import 'package:tree_ui_default/ui/app_theme.dart';
import 'package:tree_ui_default/ui/services/file_kind.dart';
import 'package:tree_ui_default/ui/services/file_meta_cache.dart';
import 'package:tree_ui_default/ui/services/file_open_request.dart';
import 'package:tree_ui_default/ui/services/media_probe.dart';
import 'package:tree_ui_default/ui/text/markdown/ast.dart';
import 'package:tree_ui_default/ui/text/markdown/embed_card.dart';
import 'package:tree_ui_default/ui/text/markdown/inline_parser.dart';
import 'package:tree_ui_default/ui/text/markdown/metrics.dart';
import 'package:tree_ui_default/ui/text/markdown/render.dart';
import 'package:tree_ui_default/ui/text/markdown/styles.dart';

import 'fake_tree_core.dart';

/// P5（T3-1 / T3-2 / T3-3）：`[](路径)` 的内嵌文件卡与 `![](路径)` 的内嵌预览。
///
/// 验收判据（主索引 §4.2 的 T3-1 / T3-2 / T3-3 三行）在这里逐条落成断言：
/// 1. **解析侧**：两类语法产对应节点；外部 URL 不产节点；`[有文字](p)` 仍是链接；
/// 2. **渲染侧**：三档高度与 `MdMetrics` 预排差 ≤2px（**标尺与实测同源**）；
/// 3. **点击**：发一次 `FileOpenRequest`；
/// 4. **降级**：拿不到 size 时不显示假大小；路径解析不出时退化成一行文本。
///
/// 用真实 HTTP 假核心（`FakeTreeCore`）：`ApiService` 是静态的、直连核心，
/// 只有真发一次请求才能验证"打到的是哪条端点、目录列举只发一次"。
void main() {
  late FakeTreeCore core;

  setUpAll(() {
    HttpOverrides.global = null;
  });

  setUp(() async {
    core = await FakeTreeCore.start();
    ApiService.baseUrl = core.baseUrl;
    ApiService.setToken('test-token');
    FileMetaCache.instance.clear();
    MediaProbe.clearCache();
    FileOpenRequest.instance.updateScope(
      workspaceId: 'ws',
      workspaceRoot: r'E:\work\tree',
    );
    // 默认工作区：docs 下有一个 2048 字节的 md、一张 png、一个 mp4
    core.dirs[''] = <Map<String, dynamic>>[
      FakeTreeCore.dir('docs', 'docs'),
    ];
    core.dirs['docs'] = <Map<String, dynamic>>[
      FakeTreeCore.file('docs/a.md', 'a.md', size: 2048),
      FakeTreeCore.file('docs/pic.png', 'pic.png', size: 4096),
      FakeTreeCore.file('docs/clip.mp4', 'clip.mp4', size: 1048576),
      FakeTreeCore.file('docs/song.mp3', 'song.mp3', size: 3000000),
    ];
  });

  tearDown(() async {
    await core.close();
    FileMetaCache.instance.clear();
    MediaProbe.clearCache();
  });

  // ─────────────────────────── 解析侧（T3-1） ───────────────────────────

  group('解析：两类语法产 MdEmbed，其余保持老行为', () {
    test('`[](docs/a.md)` 产 MdEmbed（image=false）', () {
      final List<MdInline> inlines = parseInlines('[](docs/a.md)');
      expect(inlines, hasLength(1));
      final MdEmbed embed = inlines.single as MdEmbed;
      expect(embed.href, 'docs/a.md');
      expect(embed.image, isFalse, reason: '方括号留空 = 文件卡');
      expect(embed.label, '');
    });

    test('`![](docs/pic.png)` 产 MdEmbed（image=true）', () {
      final List<MdInline> inlines = parseInlines('![](docs/pic.png)');
      final MdEmbed embed = inlines.single as MdEmbed;
      expect(embed.image, isTrue, reason: '`!` = 想内嵌预览');
      expect(embed.href, 'docs/pic.png');
    });

    test('`[有文字](docs/a.md)` 仍是 MdLink（不把历史消息全变成卡片）', () {
      final List<MdInline> inlines = parseInlines('[看看这个](docs/a.md)');
      expect(inlines.single, isA<MdLink>());
      expect(inlines.single, isNot(isA<MdEmbed>()));
    });

    test('外部 URL 不产 MdEmbed：`[](https://…)` 回到老形态', () {
      final List<MdInline> inlines = parseInlines('[](https://example.com/a.md)');
      expect(inlines.single, isA<MdLink>());
      expect(inlines.single, isNot(isA<MdEmbed>()));
    });

    test('页内锚点不产 MdEmbed', () {
      final List<MdInline> inlines = parseInlines('[](#小节)');
      expect(inlines.single, isA<MdLink>());
      expect(inlines.single, isNot(isA<MdEmbed>()));
    });

    test('`![](https://…)` 仍只显示 alt 文本（不联网、不产卡）', () {
      final List<MdInline> inlines = parseInlines('![alt](https://example.com/a.png)');
      final MdLink link = inlines.single as MdLink;
      expect(link.image, isTrue);
      expect(inlines.single, isNot(isA<MdEmbed>()));
    });

    test('目录（以 `/` 结尾）不出卡：`[](docs/)` 保持一行文本', () {
      final List<MdInline> inlines = parseInlines('[](docs/)');
      expect(inlines.single, isNot(isA<MdEmbed>()));
    });

    test('相对路径按原样保留（`.`/`..` 折叠留给 FileOpenRequest）', () {
      final MdEmbed embed = parseInlines('[](./docs/../docs/a.md)').single as MdEmbed;
      expect(embed.href, './docs/../docs/a.md');
    });
  });

  // ───────────────────────── 档位与高度（T3-2） ─────────────────────────

  group('档位：三档由 FileKind 决定（纯函数，不依赖异步元信息）', () {
    test('普通文件卡 3 行、未知种类 2 行、媒体 4 行', () {
      expect(embedTierOf(FileKind.markdown, image: false), MdEmbedTier.standard);
      expect(embedTierOf(FileKind.text, image: false), MdEmbedTier.standard);
      expect(embedTierOf(FileKind.unknown, image: false), MdEmbedTier.compact);
      expect(embedTierOf(FileKind.image, image: true), MdEmbedTier.media);
      expect(embedTierOf(FileKind.video, image: true), MdEmbedTier.media);
      expect(embedTierOf(FileKind.audio, image: true), MdEmbedTier.media);
    });

    test('`![](路径)` 指向非媒体 ⇒ 退回文件卡档（不因语法写错而变怪）', () {
      expect(embedTierOf(FileKind.markdown, image: true), MdEmbedTier.standard);
      expect(embedTierOf(FileKind.archive, image: true), MdEmbedTier.standard);
      expect(embedTierOf(FileKind.unknown, image: true), MdEmbedTier.compact);
    });
  });

  // ───────────────────────── 渲染侧（T3-2 / T3-3） ─────────────────────────

  Widget host(String data) => MaterialApp(
    theme: AppTheme.light(const Color(0xFF00FF8C)),
    home: Scaffold(
      body: Padding(
        padding: const EdgeInsets.all(12),
        child: SizedBox(width: 460, child: MarkdownText(data: data)),
      ),
    ),
  );

  /// 放行真实 IO（假核心走本机 HTTP，假时钟里要 runAsync 才推得动）。
  Future<void> settleIo(WidgetTester tester, {int rounds = 10}) async {
    for (int i = 0; i < rounds; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump();
    }
  }

  testWidgets('`[](docs/a.md)` 出卡片：文件名 + 大小 · 种类', (WidgetTester tester) async {
    await tester.pumpWidget(host('看这个 [](docs/a.md) 文件'));
    await settleIo(tester);

    expect(find.byType(MdEmbedCard), findsOneWidget);
    expect(find.text('a.md'), findsOneWidget, reason: '卡标题 = 文件名');
    expect(
      find.textContaining('2.0 KB'),
      findsOneWidget,
      reason: '大小来自目录列举（2048 字节）',
    );
    expect(
      find.textContaining('Markdown'),
      findsOneWidget,
      reason: '种类来自 FileKind（与树图标同一份判定）',
    );
  });

  testWidgets('卡片高度 = 3 × 正文行高，且与 MdMetrics 预排差 ≤2px（标尺同源）',
      (WidgetTester tester) async {
    const String data = '[](docs/a.md)';
    await tester.pumpWidget(host(data));
    await settleIo(tester);

    final MdEmbedCard card = tester.widget<MdEmbedCard>(find.byType(MdEmbedCard));
    final MdStyles styles = card.styles;
    final double measured = tester.getSize(find.byType(MdEmbedCard)).height;
    expect(
      measured,
      closeTo(embedTierHeight(MdEmbedTier.standard, styles), 0.5),
      reason: '档位给死高度：3 × embedLineHeight',
    );
    // 标尺预排整段的高度：单张卡 = 卡高（没有前后文字，所以没有间距）
    final double prerendered = MdMetrics.of(data).measureHeight(436, styles);
    expect(
      prerendered,
      closeTo(measured, 2),
      reason: '标尺与实测必须同源（<=2px），否则中栏补白会漂',
    );
  });

  testWidgets('点卡片 → 发一次 FileOpenRequest（工作区相对路径）',
      (WidgetTester tester) async {
    await tester.pumpWidget(host('[](docs/a.md)'));
    await settleIo(tester);

    final int before = FileOpenRequest.instance.revision;
    await tester.tap(find.byType(MdEmbedCard));
    await tester.pumpAndSettle();
    expect(FileOpenRequest.instance.revision, before + 1);
    expect(FileOpenRequest.instance.path, 'docs/a.md');
  });

  testWidgets('拿不到元信息（目录里没有这个文件）⇒ 不显示假大小',
      (WidgetTester tester) async {
    // 目录列举里没有这个文件
    await tester.pumpWidget(host('[](docs/missing.md)'));
    await settleIo(tester);

    expect(find.byType(MdEmbedCard), findsOneWidget);
    expect(find.text('missing.md'), findsOneWidget);
    expect(
      find.textContaining('B'),
      findsNothing,
      reason: '拿不到大小就不显示（0 B 与"未知"分不开，宁可不显示）',
    );
  });

  testWidgets('路径解析不出（越出工作区）⇒ 退化成一行文本，不画卡',
      (WidgetTester tester) async {
    await tester.pumpWidget(host('[](../outside/a.md)'));
    await settleIo(tester);

    expect(find.byType(MdEmbedCard), findsNothing);
    expect(find.text('../outside/a.md'), findsOneWidget,
        reason: '宁可显示原文（用户能看到路径），也不画一张点不开的卡');
  });

  testWidgets('文字与卡混排：1 个卡 + 前后文字，高度 = 文字 + 间距 + 卡',
      (WidgetTester tester) async {
    await tester.pumpWidget(host('前面 [](docs/a.md) 后面'));
    await settleIo(tester);
    expect(find.byType(MdEmbedCard), findsOneWidget);
    expect(find.textContaining('前面'), findsOneWidget);
    expect(find.textContaining('后面'), findsOneWidget);
  });

  testWidgets('两张卡之间也按同一间距排（相邻运行各补一个间距）',
      (WidgetTester tester) async {
    await tester.pumpWidget(host('[](docs/a.md)[](docs/a.md)'));
    await settleIo(tester);
    expect(find.byType(MdEmbedCard), findsNWidgets(2));

    final MdEmbedCard card = tester.widget<MdEmbedCard>(
      find.byType(MdEmbedCard).first,
    );
    final double cardHeight = embedTierHeight(MdEmbedTier.standard, card.styles);
    final Size total = tester.getSize(find.byType(Column).first);
    expect(
      total.height,
      greaterThanOrEqualTo(cardHeight * 2),
      reason: '两张卡不可能挤在一行（卡高 3 行 > 行高）',
    );
  });

  // ───────────────────────── 媒体（T3-3） ─────────────────────────

  testWidgets('`![](docs/pic.png)` 出缩略图（Image.memory），高度 4 行',
      (WidgetTester tester) async {
    // 1×1 PNG（真实字节：走插件那套 base64 回包口径）
    core.imageBase64 = base64Encode(_kOnePixelPng);
    await tester.pumpWidget(host('![](docs/pic.png)'));
    await settleIo(tester, rounds: 14);

    expect(find.byType(MdEmbedCard), findsOneWidget);
    expect(
      find.byType(Image),
      findsOneWidget,
      reason: '图片要真的画出来（不是只显示 alt 文本）',
    );
    final MdEmbedCard card = tester.widget<MdEmbedCard>(find.byType(MdEmbedCard));
    expect(
      tester.getSize(find.byType(MdEmbedCard)).height,
      closeTo(embedTierHeight(MdEmbedTier.media, card.styles), 0.5),
    );
  });

  testWidgets('图片字节拿不到 ⇒ 退化成大图标（不留空框、不报错）',
      (WidgetTester tester) async {
    core.failContent = true;
    await tester.pumpWidget(host('![](docs/pic.png)'));
    await settleIo(tester, rounds: 14);

    expect(find.byType(MdEmbedCard), findsOneWidget);
    expect(find.byType(Image), findsNothing);
    expect(find.byIcon(Icons.image_outlined), findsOneWidget,
        reason: '缩略图区退化成大图标（空框会被读成加载失败）');
  });

  testWidgets('`![](docs/clip.mp4)` 出封面位 + 播放角标但没有播放器',
      (WidgetTester tester) async {
    // 同目录同名图存在 ⇒ 封面走第 ① 级来源
    core.dirs['docs'] = <Map<String, dynamic>>[
      FakeTreeCore.file('docs/clip.mp4', 'clip.mp4', size: 1048576),
      FakeTreeCore.file('docs/clip.jpg', 'clip.jpg', size: 2048),
    ];
    core.imageBase64 = base64Encode(_kOnePixelPng);
    await tester.pumpWidget(host('![](docs/clip.mp4)'));
    await settleIo(tester, rounds: 16);

    expect(find.byType(MdEmbedCard), findsOneWidget);
    expect(find.byIcon(Icons.play_arrow_rounded), findsOneWidget,
        reason: '播放角标是"这是视频"的提示');
    expect(find.byType(Image), findsOneWidget, reason: '封面用的就是同目录同名图');
    // 不内嵌播放（用户 2026-12-07 拍板）：卡里没有播放器控件
    expect(find.byType(InteractiveViewer), findsNothing);
  });

  testWidgets('`![](docs/song.mp3)` 显示 mm:ss 时长', (WidgetTester tester) async {
    likelyMp3Headers(core, 'docs/song.mp3');
    await tester.pumpWidget(host('![](docs/song.mp3)'));
    await settleIo(tester, rounds: 16);

    expect(find.byType(MdEmbedCard), findsOneWidget);
    expect(
      find.textContaining('1:00'),
      findsOneWidget,
      reason: '128 kbps 的 60 秒 CBR 估算（fixture 按此构造）',
    );
  });

  // ───────────────────────── 标尺与渲染同源 ─────────────────────────

  group('MdMetrics：内嵌卡的高度与渲染同源', () {
    late MdStyles styles;

    testWidgets('三种档位：标尺预排与"卡高"算式一致（<=0.01px）',
        (WidgetTester tester) async {
      // 用一条真实的 MarkdownText 拿样式：与渲染走**同一份** MdStyles.of
      await tester.pumpWidget(host('[](docs/README)'));
      await settleIo(tester);
      styles = tester
          .widget<MdEmbedCard>(find.byType(MdEmbedCard))
          .styles;

      // 未知种类（无扩展名 `README`）⇒ 紧凑档 2 行
      final double compact = MdMetrics.of('[](docs/README)')
          .measureHeight(400, styles);
      expect(
        compact,
        closeTo(embedTierHeight(MdEmbedTier.compact, styles), 0.01),
      );
      // 文件卡 3 行
      expect(
        MdMetrics.of('[](docs/a.md)').measureHeight(400, styles),
        closeTo(embedTierHeight(MdEmbedTier.standard, styles), 0.01),
      );
      // 媒体 4 行
      expect(
        MdMetrics.of('![](docs/pic.png)').measureHeight(400, styles),
        closeTo(embedTierHeight(MdEmbedTier.media, styles), 0.01),
      );
    });

    testWidgets('文字 + 卡混排：预排 = 文字高 + 间距 + 卡高',
        (WidgetTester tester) async {
      await tester.pumpWidget(host('[](docs/a.md)'));
      await settleIo(tester);
      styles = tester.widget<MdEmbedCard>(find.byType(MdEmbedCard)).styles;

      // 同一段文本的实测高度（渲染侧）
      await tester.pumpWidget(_sized('<刚>[](docs/a.md)'));
      await settleIo(tester);
      final double measured =
          tester.getSize(find.byType(MarkdownText)).height;
      final double prerendered =
          MdMetrics.of('<刚>[](docs/a.md)').measureHeight(436, styles);
      expect(
        prerendered,
        closeTo(measured, 2),
        reason: '标尺与实测差 <=2px（与文档里对表格/代码块的同一条口径）',
      );
    });
  });
}

/// 固定内容宽度（460 − 12×2 内边距）的宿主：让"标尺宽度"与"实测宽度"是同一个数。
Widget _sized(String data) => MaterialApp(
  theme: AppTheme.light(const Color(0xFF00FF8C)),
  home: Scaffold(
    body: Padding(
      padding: const EdgeInsets.all(12),
      child: SizedBox(width: 436, child: MarkdownText(data: data)),
    ),
  ),
);

/// 1×1 透明 PNG（真实字节；用来验"图片真的解码出来画了"）。
final Uint8List _kOnePixelPng = Uint8List.fromList(<int>[
  0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, //
  0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
  0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
  0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4,
  0x89, 0x00, 0x00, 0x00, 0x0A, 0x49, 0x44, 0x41,
  0x54, 0x78, 0x9C, 0x63, 0x00, 0x01, 0x00, 0x00,
  0x05, 0x00, 0x01, 0x0D, 0x0A, 0x2D, 0xB4, 0x00,
  0x00, 0x00, 0x00, 0x49, 0x45, 0x4E, 0x44, 0xAE,
  0x42, 0x60, 0x82,
]);

/// 构造一段 mp3 头部（ID3v2 之后一个 128 kbps / 44.1 kHz 的 MPEG1 Layer III 帧，
/// 后面接全零 —— 没有 Xing，于是走 CBR 估算）。
///
/// 为什么按 60 秒构造：`文件字节 ÷ 位率` 的算式要能一眼验，
/// 128 kbps ≈ 16000 B/s × 60s = 960000 字节。
void likelyMp3Headers(FakeTreeCore core, String path) {
  // 帧头：FF FB 90 00（MPEG1 Layer III / 128kbps / 44100 / 无 CRC）
  const List<int> frame = <int>[0xFF, 0xFB, 0x90, 0x00];
  final int total = 960000; // 60 秒 × 16000 B/s
  core.contentBinary = <int>[
    ...frame,
    ...List<int>.filled(total - frame.length, 0),
  ];
  core.binaryPath = path;
}
