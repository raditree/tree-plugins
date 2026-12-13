import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:tree_ui_default/io/api_service.dart';
import 'package:tree_ui_default/ui/app_theme.dart';
import 'package:tree_ui_default/ui/models/message.dart';
import 'package:tree_ui_default/ui/services/file_kind.dart';
import 'package:tree_ui_default/ui/services/file_meta_cache.dart';
import 'package:tree_ui_default/ui/services/file_open_request.dart';
import 'package:tree_ui_default/ui/services/media_probe.dart';
import 'package:tree_ui_default/ui/text/markdown/embed_card.dart';
import 'package:tree_ui_default/ui/widgets/message_list.dart';

import 'fake_tree_core.dart';
import 'support/message_feed_test_utils.dart';

/// P5 回归（用户 2026-12-13 复测发现）：**附件卡里的图片/视频必须出缩略图**。
///
/// 用户原话：「为什么消息里的附件没持久化，没显示缩略图」。
/// 前一半是 tree.agent 没重新构建（T5-1 的代码在盘上、不在跑着的产物里），
/// 后一半是**实现漏了**：`_buildAttachments` 第一版写死 `image: false`，
/// 于是图片附件永远只显示一枚图标——而分册 E §1 的 C1 明确要求「图片缩略图」。
///
/// 这一组用例钉住修好之后的行为：
/// 1. 图片附件 ⇒ `MdEmbedCard.image == true`、高度是媒体档（4 行）、**真的出 `Image`**；
/// 2. 视频附件 ⇒ 出封面（同目录同名图）+ 播放角标；
/// 3. 非媒体附件（.md / .zip）⇒ 仍是文件卡档（3 行）、不出 `Image`；
/// 4. `path` 认不出时**按 MIME 兜底**判种类（上传产物可能没有扩展名）；
/// 5. 取图失败 ⇒ 退化成大图标，不画空框、不报错（降级契约不能因为修这个而破掉）。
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
    core.dirs[''] = <Map<String, dynamic>>[
      FakeTreeCore.dir('.input', '.input'),
    ];
    core.dirs['.input/20261213'] = <Map<String, dynamic>>[
      FakeTreeCore.file('.input/20261213/pic.png', 'pic.png', size: 4096),
      FakeTreeCore.file('.input/20261213/clip.mp4', 'clip.mp4', size: 1048576),
      FakeTreeCore.file('.input/20261213/clip.jpg', 'clip.jpg', size: 2048),
      FakeTreeCore.file('.input/20261213/spec.md', 'spec.md', size: 1832),
    ];
  });

  tearDown(() async {
    await core.close();
    FileMetaCache.instance.clear();
    MediaProbe.clearCache();
  });

  ChatMessage userWith(List<Attachment> attachments) => ChatMessage(
    id: 'm1',
    role: 'user',
    content: '带附件的消息',
    timestamp: DateTime(2026, 12, 13, 10),
    attachments: attachments,
  );

  Future<void> pump(WidgetTester tester, ChatMessage message) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light(const Color(0xFF00FF8C)),
        home: Scaffold(
          body: MessageList(
            feed: feedOf(<ChatMessage>[message]),
            revision: 1,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> settleIo(WidgetTester tester, {int rounds = 14}) async {
    for (int i = 0; i < rounds; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump();
    }
  }

  /// 1×1 透明 PNG（真实字节：验"图真的解码出来画了"）。
  final Uint8List png = Uint8List.fromList(<int>[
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

  group('判据（纯函数）', () {
    test('媒体种类值得出缩略图，其余不值得', () {
      expect(wantsThumbnail(FileKind.image), isTrue);
      expect(wantsThumbnail(FileKind.svg), isTrue);
      expect(wantsThumbnail(FileKind.video), isTrue);
      expect(wantsThumbnail(FileKind.audio), isTrue);
      expect(wantsThumbnail(FileKind.markdown), isFalse);
      expect(wantsThumbnail(FileKind.archive), isFalse);
      expect(wantsThumbnail(FileKind.text), isFalse);
      expect(wantsThumbnail(FileKind.unknown), isFalse);
    });

    test('媒体种类 + image=true ⇒ 媒体档 4 行（不是文件卡）', () {
      expect(embedTierOf(FileKind.image, image: true), MdEmbedTier.media);
      expect(embedTierOf(FileKind.video, image: true), MdEmbedTier.media);
      // 非媒体即使传 true 也退回文件卡档（语法写错不该给怪卡）
      expect(embedTierOf(FileKind.markdown, image: true), MdEmbedTier.standard);
    });
  });

  group('附件卡真出缩略图（用户复测的那条）', () {
    testWidgets('图片附件：image=true、媒体档高度、真的出 Image',
        (WidgetTester tester) async {
      core.imageBase64 = base64Encode(png);
      await pump(
        tester,
        userWith(<Attachment>[
          Attachment(
            name: 'pic.png',
            size: 4096,
            type: 'image/png',
            path: '.input/20261213/pic.png',
          ),
        ]),
      );
      await settleIo(tester);

      final MdEmbedCard card = tester.widget<MdEmbedCard>(
        find.byType(MdEmbedCard),
      );
      expect(
        card.image,
        isTrue,
        reason: '图片附件必须要求缩略图（第一版写死 false，用户看到的就是"没缩略图"）',
      );
      expect(
        find.byType(Image),
        findsOneWidget,
        reason: '真的画出来了一张图，而不是一枚图标',
      );
      expect(
        tester.getSize(find.byType(MdEmbedCard)).height,
        closeTo(embedTierHeight(MdEmbedTier.media, card.styles), 0.5),
        reason: '媒体档 4 行高',
      );
    });

    testWidgets('视频附件：出封面（同目录同名图）+ 播放角标',
        (WidgetTester tester) async {
      core.imageBase64 = base64Encode(png);
      await pump(
        tester,
        userWith(<Attachment>[
          Attachment(
            name: 'clip.mp4',
            size: 1048576,
            type: 'video/mp4',
            path: '.input/20261213/clip.mp4',
          ),
        ]),
      );
      await settleIo(tester, rounds: 18);

      final MdEmbedCard card = tester.widget<MdEmbedCard>(
        find.byType(MdEmbedCard),
      );
      expect(card.image, isTrue);
      expect(find.byIcon(Icons.play_arrow_rounded), findsOneWidget);
      expect(find.byType(Image), findsOneWidget, reason: '封面用的就是 clip.jpg');
    });

    testWidgets('非媒体附件（.md）：仍是文件卡档，不出 Image',
        (WidgetTester tester) async {
      await pump(
        tester,
        userWith(<Attachment>[
          Attachment(
            name: 'spec.md',
            size: 1832,
            type: 'text/markdown',
            path: '.input/20261213/spec.md',
          ),
        ]),
      );
      await settleIo(tester);

      final MdEmbedCard card = tester.widget<MdEmbedCard>(
        find.byType(MdEmbedCard),
      );
      expect(card.image, isFalse, reason: '.md 不出缩略图（那是文件卡）');
      expect(find.byType(Image), findsNothing);
      expect(
        tester.getSize(find.byType(MdEmbedCard)).height,
        closeTo(embedTierHeight(MdEmbedTier.standard, card.styles), 0.5),
        reason: '文件卡档 3 行高',
      );
    });
  });

  group('种类兜底：path 认不出时按 MIME', () {
    testWidgets('path 无扩展名 + type=image/png ⇒ 照样出缩略图',
        (WidgetTester tester) async {
      core.dirs['.input/20261213'] = <Map<String, dynamic>>[
        FakeTreeCore.file('.input/20261213/blob', 'blob', size: 4096),
      ];
      core.imageBase64 = base64Encode(png);
      await pump(
        tester,
        userWith(<Attachment>[
          Attachment(
            name: 'blob',
            size: 4096,
            // 真实上传产物可能没有扩展名，种类只能靠 MIME
            type: 'image/png',
            path: '.input/20261213/blob',
          ),
        ]),
      );
      await settleIo(tester);

      final MdEmbedCard card = tester.widget<MdEmbedCard>(
        find.byType(MdEmbedCard),
      );
      expect(
        card.image,
        isTrue,
        reason: '只看 path 会判成 unknown ⇒ 又退化成不显示图；MIME 兜底必须生效',
      );
      expect(find.byType(MdEmbedCard), findsOneWidget);
    });
  });

  group('降级：修缩略图不能把"取不到图"这条路弄坏', () {
    testWidgets('图片附件取图失败 ⇒ 大图标，不画空框、不报错',
        (WidgetTester tester) async {
      core.failContent = true;
      await pump(
        tester,
        userWith(<Attachment>[
          Attachment(
            name: 'pic.png',
            size: 4096,
            type: 'image/png',
            path: '.input/20261213/pic.png',
          ),
        ]),
      );
      await settleIo(tester, rounds: 18);

      expect(find.byType(MdEmbedCard), findsOneWidget);
      expect(find.byType(Image), findsNothing);
      expect(
        find.byIcon(Icons.image_outlined),
        findsOneWidget,
        reason: '缩略图区退化成大图标（空框会被读成加载失败）',
      );
    });

    testWidgets('没有 path 的旧附件：照常显示文件名、不出图、不挂点击',
        (WidgetTester tester) async {
      final int before = FileOpenRequest.instance.revision;
      await pump(
        tester,
        userWith(<Attachment>[
          Attachment(name: 'legacy.png', size: 100, type: 'image/png'),
        ]),
      );
      await settleIo(tester);

      expect(find.text('legacy.png'), findsOneWidget);
      expect(find.byType(Image), findsNothing, reason: '没有路径就取不到图');
      await tester.tap(find.byType(MdEmbedCard));
      await tester.pumpAndSettle();
      expect(
        FileOpenRequest.instance.revision,
        before,
        reason: '没有路径就绝不画"看着能点却没反应"的卡',
      );
    });
  });
}
