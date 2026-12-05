import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:tree_agent_loop/src/llm/vision_files.dart';
import 'package:tree_agent_loop/src/settings/domain_settings.dart';
import 'package:tree_agent_loop/src/workspace/workspace_io.dart';

/// 只实现视觉链路用到的两项：`root` 与原始字节读取（走 [WorkspaceFiles]）。
class _FakeWorkspaceIo implements WorkspaceIO, WorkspaceFiles {
  _FakeWorkspaceIo({required this.root, required this.bytes});

  @override
  final String root;

  final Uint8List bytes;

  @override
  Future<Uint8List> readBytes(String relativePath) async => bytes;

  @override
  Future<FileContent> readFile(
    String relativePath, {
    int? startLine,
    int? lineCount,
    int? maxBytes,
  }) async => FileContent(
    path: relativePath,
    base64: base64Encode(bytes),
  );

  @override
  Future<int> writeFile(String relativePath, String content) =>
      throw UnimplementedError();

  @override
  Future<bool> deleteFile(String relativePath) =>
      throw UnimplementedError();

  @override
  Future<List<String>> listFiles({
    String relativePath = '.',
    int maxDepth = 2,
    int maxEntries = 500,
  }) => throw UnimplementedError();

  @override
  Future<void> writeBytes(String relativePath, List<int> data) =>
      throw UnimplementedError();

  @override
  Future<int> sizeOf(String relativePath) async => bytes.length;

  @override
  Future<void> makeDirectory(String relativePath) =>
      throw UnimplementedError();
}

void main() {
  late HttpServer server;
  late String baseUrl;
  late Uint8List imageBytes;
  late List<String> logs;

  CoreModelConfig configFor() => CoreModelConfig(
    modelId: 'm1',
    baseUrl: baseUrl,
    apiKey: 'sk-test',
    ifVision: true,
  );

  Map<String, dynamic> attachmentFor() => <String, dynamic>{
    'name': 'shot.png',
    'path': '.input/20261120/shot.png',
    'size': imageBytes.length,
    'type': 'png',
  };

  Future<WorkspaceVisionFileResolver> resolver() async {
    final _FakeWorkspaceIo io = _FakeWorkspaceIo(
      root: '/ws/demo',
      bytes: imageBytes,
    );
    return WorkspaceVisionFileResolver(
      ioFor: (String agentId) async => io,
      cache: VisionFileCache(),
      log: logs.add,
    );
  }

  setUp(() async {
    imageBytes = Uint8List.fromList(<int>[137, 80, 78, 71, 13, 10, 26, 10]);
    logs = <String>[];
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    baseUrl = 'http://127.0.0.1:${server.port}/v1';
  });

  tearDown(() async {
    await server.close(force: true);
  });

  test('端点没有 Files API（404）⇒ 自动回退内联 base64，本轮不失败', () async {
    int requests = 0;
    server.listen((HttpRequest request) async {
      requests++;
      await request.drain<void>();
      request.response.statusCode = HttpStatus.notFound;
      await request.response.close();
    });

    final WorkspaceVisionFileResolver vision = await resolver();
    final VisionImageRef? image = await vision.resolve(
      config: configFor(),
      agentId: 'agt',
      attachment: attachmentFor(),
    );
    expect(requests, 1, reason: '仍会先试一次 Files API');
    expect(image, isNotNull);
    expect(image!.isFile, isFalse);
    expect(image.base64, base64Encode(imageBytes));
    expect(image.contentType, 'image/png');
    expect(image.dataUrl, startsWith('data:image/png;base64,'));
    expect(
      logs.any((String line) => line.contains('回退为内联 base64')),
      isTrue,
    );
    await vision.close();
  });

  test('中转站 400 同样回退内联（new-api 未实现 Files API 的实测形状）', () async {
    server.listen((HttpRequest request) async {
      await request.drain<void>();
      request.response.statusCode = HttpStatus.badRequest;
      request.response.write(
        '{"error":{"message":"Model name not specified","type":"new_api_error"}}',
      );
      await request.response.close();
    });

    final WorkspaceVisionFileResolver vision = await resolver();
    final VisionImageRef? image = await vision.resolve(
      config: configFor(),
      agentId: 'agt',
      attachment: attachmentFor(),
    );
    expect(image?.isFile, isFalse);
    expect(image?.base64, base64Encode(imageBytes));
    await vision.close();
  });

  test('Files API 可用 ⇒ 走 file_id，并在第二轮命中缓存不再上传', () async {
    int requests = 0;
    server.listen((HttpRequest request) async {
      requests++;
      await request.drain<void>();
      request.response.headers.contentType = ContentType.json;
      request.response.write('{"id":"file-abc"}');
      await request.response.close();
    });

    final WorkspaceVisionFileResolver vision = await resolver();
    final VisionImageRef? first = await vision.resolve(
      config: configFor(),
      agentId: 'agt',
      attachment: attachmentFor(),
    );
    expect(first?.isFile, isTrue);
    expect(first?.fileId, 'file-abc');

    final VisionImageRef? second = await vision.resolve(
      config: configFor(),
      agentId: 'agt',
      attachment: attachmentFor(),
    );
    expect(second?.fileId, 'file-abc');
    expect(requests, 1, reason: '同一张图不应重复上传');
    await vision.close();
  });

  group('音频 / 视频上传（只走 Files API，不内联）', () {
    CoreModelConfig mediaConfig() => CoreModelConfig(
      modelId: 'm1',
      baseUrl: baseUrl,
      apiKey: 'sk-test',
      ifAudio: true,
      ifVideo: true,
    );

    Future<WorkspaceMediaFileResolver> mediaResolver() async =>
        WorkspaceMediaFileResolver(
          ioFor: (String agentId) async =>
              _FakeWorkspaceIo(root: '/ws/demo', bytes: imageBytes),
          cache: VisionFileCache(),
          log: logs.add,
        );

    Future<String?> upload(
      WorkspaceMediaFileResolver resolver, {
      String path = '.input/a.mp4',
      String mime = 'video/mp4',
    }) => resolver.resolveFileId(
      config: mediaConfig(),
      agentId: 'agt',
      path: path,
      mime: mime,
    );

    test('Files API 可用 ⇒ 返回 file_id', () async {
      server.listen((HttpRequest request) async {
        await request.drain<void>();
        request.response.headers.contentType = ContentType.json;
        request.response.write('{"id":"file-media"}');
        await request.response.close();
      });

      final WorkspaceMediaFileResolver resolver = await mediaResolver();
      expect(await upload(resolver), 'file-media');
      await resolver.close();
    });

    test('端点 404 ⇒ 返回 null（媒体没有内联回退）', () async {
      server.listen((HttpRequest request) async {
        await request.drain<void>();
        request.response.statusCode = HttpStatus.notFound;
        await request.response.close();
      });

      final WorkspaceMediaFileResolver resolver = await mediaResolver();
      expect(await upload(resolver), isNull);
      expect(
        logs.any(
          (String line) => line.contains('[media]') && line.contains('上传失败'),
        ),
        isTrue,
        reason: '失败要留可读日志，但不能把媒体字节内联进请求体',
      );
      await resolver.close();
    });

    test('命中缓存 ⇒ 同一文件不重复上传', () async {
      int requests = 0;
      server.listen((HttpRequest request) async {
        requests++;
        await request.drain<void>();
        request.response.headers.contentType = ContentType.json;
        request.response.write('{"id":"file-media"}');
        await request.response.close();
      });

      final WorkspaceMediaFileResolver resolver = await mediaResolver();
      expect(await upload(resolver), 'file-media');
      expect(await upload(resolver), 'file-media');
      expect(requests, 1, reason: '同一个文件不该重复上传');
      await resolver.close();
    });
  });
}
