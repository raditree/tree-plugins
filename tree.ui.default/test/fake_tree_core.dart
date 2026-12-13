import 'dart:convert';
import 'dart:io';

/// 假核心：只实现文件面板（目录树 / 新建 / 改名 / 删除）用得上的端点。
///
/// 为什么真起一个本机 HttpServer（与 test/file_editor_test.dart 同一套路）：ApiService
/// 是静态的、直连核心，只有让它真发一次请求，才能验证"打到的是哪个端点、路径与 body
/// 是什么"——这正是不一致时最先坏掉的地方。
class FakeTreeCore {
  FakeTreeCore._(this._http);

  final HttpServer _http;

  /// 目录列举：相对路径（'' = 根）→ 条目（没登记过的路径给空目录）
  final Map<String, List<Map<String, dynamic>>> dirs =
      <String, List<Map<String, dynamic>>>{};

  /// 这些目录的列举请求回 404 + detail（钉"加载失败"那一行）
  final Set<String> failingDirs = <String>{};

  /// `GET .../git-status` 的脚本化响应。默认「不是仓库」——文件树静默不着色，
  /// 与真核心在非仓库工作空间上的回包同形。
  Map<String, dynamic> gitStatus = <String, dynamic>{
    'is_repo': false,
    'entries': <dynamic>[],
    'truncated': false,
  };

  /// git 状态端点的脚本化失败（钉"端点没申报 → 404 也要静默"）
  int gitStatusStatus = 200;
  String gitStatusDetail = '';

  /// git 状态被问了几次（钉"一次重拉只问一次"）
  int gitStatusCalls = 0;

  /// 根列举是否被核心截断（truncated 标记）
  bool truncatedRoot = false;

  /// 收到的请求（方法 + 路径 + 查询串 + body）
  final List<
    ({String method, String path, String query, Map<String, dynamic> body})
  >
  calls =
      <({String method, String path, String query, Map<String, dynamic> body})>[];

  /// 三个写端点的脚本化响应（默认 200 + success）
  int mkdirStatus = 200;
  String mkdirDetail = '';
  int renameStatus = 200;
  String renameDetail = '';
  int deleteStatus = 200;
  String deleteDetail = '';

  /// `POST /api/agents/{id}/ssh/reconnect` 的脚本化响应（默认 200 = 重连成功）。
  /// 非 200 时按**真核心口径**回顶层的 `{"detail": reconnectDetail}`（核心的错误体
  /// 统一由 `http_io.dart` 的 `errorBody` 产出，就是顶层 `detail`）。
  int reconnectStatus = 200;
  String reconnectDetail = '';
  bool reconnectStale = false;

  /// `GET /api/agents/{id}` 的脚本化响应（执行器配置：`has_ssh` / `workspace_dir`）。
  ///
  /// 为什么要这条：`WorkspacePathService` 的三段判定全靠它——
  /// `has_ssh=true` ⇒ 远端（不能在本机定位）、`workspace_dir` 空 ⇒ 算不出绝对路径。
  /// 没登记过的 agentId 回 404（与真核心一致），调用方据此保持"未启用"。
  final Map<String, Map<String, dynamic>> agents = <String, Map<String, dynamic>>{};

  /// PUT content（新建文件 / 保存）收到的写入
  final List<({String path, String content})> writes =
      <({String path, String content})>[];

  /// GET content 的返回（查看器用）
  String content = 'hello';
  int contentSize = 5;
  bool contentTruncated = false;

  /// P5（内嵌卡 / 媒体探测）用：图片扩展名走 base64，非图片走文本。
  ///
  /// 与真插件同口径（`local_files.dart` 的 `_contentJson`：`imageExtensions`
  /// 命中 ⇒ `base64`；其余 ⇒ `utf8.decode` 失败退 `latin1.decode`）。**必须模拟
  /// 这条分支**，否则"媒体探测能不能把字节还原回来"这件事根本没被测到。
  String imageBase64 = '';

  /// 二进制内容（非图片）：按**插件真实的 latin1 回退**编码，供 `MediaProbe` 还原。
  ///
  /// 只对 [binaryPath] 生效（其它路径仍回 [content]），免得一条用例的影响面扩散。
  List<int>? contentBinary;

  /// 哪个路径走 [contentBinary]（空 = 不走）。
  String binaryPath = '';

  /// 脚本化"读文件失败"（详情页的变更块读不到文件时给可读原因）
  bool failContent = false;

  /// 哪些路径按图片回包（扩展名 ∈ 插件那份图片表）。
  ///
  /// 与 `plugins/files/lib/src/local_files.dart` 的 `imageExtensions` 同集合：
  /// 这是**插件行为**的一部分，假核心必须照抄，不然"图片走 base64"这条分支
  /// 在 UI 侧永远测不到。
  static const Set<String> _imageExtensions = <String>{
    'png',
    'jpg',
    'jpeg',
    'gif',
    'webp',
    'bmp',
    'ico',
    'tif',
    'tiff',
  };

  /// 请求路径是不是图片（只看扩展名，与插件同口径）。
  static bool _isImagePath(String path) {
    final int dot = path.lastIndexOf('.');
    if (dot < 0 || dot == path.length - 1) return false;
    return _imageExtensions.contains(path.substring(dot + 1).toLowerCase());
  }

  static Future<FakeTreeCore> start() async {
    final HttpServer http = await HttpServer.bind(
      InternetAddress.loopbackIPv4,
      0,
    );
    final FakeTreeCore core = FakeTreeCore._(http);
    http.listen(core._handle);
    return core;
  }

  String get baseUrl => 'http://127.0.0.1:${_http.port}';

  Future<void> close() => _http.close(force: true);

  // ── 条目工厂（测试里拼目录内容用） ──

  static Map<String, dynamic> dir(String path, String name) =>
      <String, dynamic>{
        'name': name,
        'path': path,
        'type': 'dir',
        'size': 0,
        'modified': '2026-10-02T11:31:00',
      };

  static Map<String, dynamic> file(
    String path,
    String name, {
    int size = 10,
    String modified = '2026-10-02T11:31:00',
  }) => <String, dynamic>{
    'name': name,
    'path': path,
    'type': 'file',
    'size': size,
    'modified': modified,
  };

  /// 某次请求是否发生过（方法 + 路径后缀 + 可选查询串）
  bool called(
    String method,
    String pathSuffix, {
    String? queryContains,
  }) => calls.any(
    (({String method, String path, String query, Map<String, dynamic> body}) c) =>
        c.method == method &&
        c.path.endsWith(pathSuffix) &&
        (queryContains == null || c.query.contains(queryContains)),
  );

  Future<void> _handle(HttpRequest request) async {
    final String raw = await utf8.decoder.bind(request).join();
    final Map<String, dynamic> body = raw.trim().isEmpty
        ? <String, dynamic>{}
        : jsonDecode(raw) as Map<String, dynamic>;
    calls.add((
      method: request.method,
      path: Uri.decodeComponent(request.uri.path),
      query: request.uri.query,
      body: body,
    ));

    Map<String, dynamic> payload = <String, dynamic>{'success': true};
    int status = 200;
    final String path = request.uri.path;
    if (request.method == 'GET') {
      // `GET /api/agents/{id}`：执行器配置。**必须排在目录列举之前**——
      // 否则 `/api/agents/x` 会被当成目录路径而回一个空目录（静默错答案）。
      if (path.startsWith('/api/agents/') && !path.endsWith('/git-status')) {
        final String agentId = Uri.decodeComponent(
          path.substring('/api/agents/'.length),
        );
        final Map<String, dynamic>? agent = agents[agentId];
        if (agent == null) {
          status = 404;
          payload = <String, dynamic>{'detail': 'agent 不存在：$agentId'};
        } else {
          payload = <String, dynamic>{'agent': agent};
        }
      } else if (path.endsWith('/git-status')) {
        // 文件树的状态着色：不是仓库 / 端点脚本化失败都回可读原因（树静默不着色）
        gitStatusCalls++;
        if (gitStatusStatus != 200) {
          status = gitStatusStatus;
          payload = <String, dynamic>{'detail': gitStatusDetail};
        } else {
          payload = gitStatus;
        }
      } else if (path.endsWith('/content')) {
        final String askedPath = request.uri.queryParameters['path'] ?? '';
        if (failContent) {
          status = 500;
          payload = <String, dynamic>{'detail': '读文件失败（脚本化）'};
        } else if (contentBinary != null &&
            binaryPath.isNotEmpty &&
            askedPath == binaryPath) {
          // 非图片的二进制：按插件那套"utf8 失败 ⇒ latin1"的回包形态给，
          // 让 `MediaProbe.mediaBytesOf` 真的把字节还原一遍（不是喂原始字节）。
          payload = <String, dynamic>{
            'content': latin1.decode(contentBinary!),
            'path': askedPath,
            'size': contentBinary!.length,
            'encoding': 'utf-8',
          };
        } else if (_isImagePath(askedPath) && imageBase64.isNotEmpty) {
          payload = <String, dynamic>{
            'content': imageBase64,
            'path': askedPath,
            'size': base64Decode(imageBase64).length,
            'encoding': 'base64',
          };
        } else {
          payload = <String, dynamic>{
            'content': content,
            'path': askedPath,
            'size': contentSize,
            if (contentTruncated) 'truncated': true,
          };
        }
      } else {
        final String dirPath = request.uri.queryParameters['path'] ?? '';
        if (failingDirs.contains(dirPath)) {
          status = 404;
          payload = <String, dynamic>{'detail': '目录不存在：$dirPath'};
        } else {
          payload = <String, dynamic>{
            'files': dirs[dirPath] ?? <Map<String, dynamic>>[],
            'path': dirPath,
            if (truncatedRoot && dirPath.isEmpty) 'truncated': true,
          };
        }
      }
    } else if (request.method == 'PUT') {
      final String target = request.uri.queryParameters['path'] ?? '';
      writes.add((
        path: target,
        content: (body['content'] as String?) ?? '',
      ));
      // 真核心的 writeFile 会把文件写出来：这里也落成一条条目，界面重拉才看得到
      if (target.isNotEmpty) {
        _removeEntry(target);
        _ensureDir(_parent(target)).add(
          file(target, _name(target), size: 0),
        );
      }
      payload = <String, dynamic>{
        'success': true,
        'size': ((body['content'] as String?) ?? '').length,
      };
    } else if (request.method == 'POST') {
      if (path.contains('/api/agents/') && path.endsWith('/ssh/reconnect')) {
        // 手动重建远端链路（文件面板根错误块上的「重连」按钮）。**无请求体**，
        // agentId 在路径里——这里照核心路由口径回，供断言"打到的是真 agentId"。
        if (reconnectStatus != 200) {
          status = reconnectStatus;
          payload = <String, dynamic>{'detail': reconnectDetail};
        } else {
          payload = <String, dynamic>{
            'ok': true,
            'agent_id': Uri.decodeComponent(
              path.substring(
                '/api/agents/'.length,
                path.length - '/ssh/reconnect'.length,
              ),
            ),
            'stale': reconnectStale,
          };
        }
      } else if (path.endsWith('/mkdir')) {
        if (mkdirStatus != 200) {
          status = mkdirStatus;
          payload = <String, dynamic>{'detail': mkdirDetail};
        } else {
          final String target = (body['path'] as String?) ?? '';
          _ensureDir(target);
          payload = <String, dynamic>{'success': true, 'path': target};
        }
      } else if (path.endsWith('/rename')) {
        if (renameStatus != 200) {
          status = renameStatus;
          payload = <String, dynamic>{'detail': renameDetail};
        } else {
          final String from = (body['from'] as String?) ?? '';
          final String to = (body['to'] as String?) ?? '';
          if (_exists(to)) {
            status = 409;
            payload = <String, dynamic>{'detail': '目标已存在：$to'};
          } else {
            _removeEntry(from);
            if (dirs.containsKey(from)) {
              final List<Map<String, dynamic>> children =
                  dirs.remove(from) ?? <Map<String, dynamic>>[];
              dirs[to] = children;
              _ensureDir(_parent(to)).add(dir(to, _name(to)));
            } else {
              _ensureDir(_parent(to)).add(file(to, _name(to)));
            }
            payload = <String, dynamic>{'success': true, 'from': from, 'to': to};
          }
        }
      }
    } else if (request.method == 'DELETE') {
      if (deleteStatus != 200) {
        status = deleteStatus;
        payload = <String, dynamic>{'detail': deleteDetail};
      } else {
        final String target = request.uri.queryParameters['path'] ?? '';
        if (!_exists(target)) {
          status = 404;
          payload = <String, dynamic>{'detail': '路径不存在：$target'};
        } else {
          _removeEntry(target);
          dirs.removeWhere(
            (String key, _) => key == target || key.startsWith('$target/'),
          );
          payload = <String, dynamic>{'success': true, 'path': target};
        }
      }
    }

    request.response.statusCode = status;
    request.response.headers.contentType = ContentType.json;
    request.response.write(jsonEncode(payload));
    await request.response.close();
  }

  List<Map<String, dynamic>> _ensureDir(String path) =>
      dirs.putIfAbsent(path, () => <Map<String, dynamic>>[]);

  void _removeEntry(String path) {
    dirs[_parent(path)]?.removeWhere(
      (Map<String, dynamic> entry) => entry['name'] == _name(path),
    );
  }

  bool _exists(String path) {
    if (path.isEmpty) return true;
    if (dirs.containsKey(path)) return true;
    return (dirs[_parent(path)] ?? <Map<String, dynamic>>[]).any(
      (Map<String, dynamic> entry) => entry['name'] == _name(path),
    );
  }

  static String _parent(String path) {
    final int at = path.lastIndexOf('/');
    return at < 0 ? '' : path.substring(0, at);
  }

  static String _name(String path) {
    final int at = path.lastIndexOf('/');
    return at < 0 ? path : path.substring(at + 1);
  }
}
