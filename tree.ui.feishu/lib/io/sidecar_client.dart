import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../remote/ports.dart';

/// 一条来自飞书的文本消息（sidecar 归一化后的扁平帧）。
class SidecarMessage {
  const SidecarMessage({
    required this.chatId,
    required this.chatType,
    required this.messageId,
    required this.text,
    required this.openId,
    required this.mentioned,
    required this.createAt,
  });

  final String chatId;

  /// `p2p` / `group`。
  final String chatType;
  final String messageId;
  final String text;

  /// 发送者 open_id（绑定后用来校验"还是同一个人"）。
  final String openId;

  /// 群聊里是否 @ 了机器人。
  final bool mentioned;
  final int createAt;

  bool get isGroup => chatType == 'group';

  static SidecarMessage? fromFrame(Map<String, dynamic> frame) {
    final String text = '${frame['text'] ?? ''}';
    final String chatId = '${frame['chat_id'] ?? ''}';
    if (text.isEmpty || chatId.isEmpty) return null;
    return SidecarMessage(
      chatId: chatId,
      chatType: '${frame['chat_type'] ?? ''}',
      messageId: '${frame['message_id'] ?? ''}',
      text: text,
      openId: '${frame['open_id'] ?? ''}',
      mentioned: frame['mentioned'] == true,
      createAt: int.tryParse('${frame['create_at'] ?? ''}') ?? 0,
    );
  }
}

/// 一次卡片交互（按钮点击 / 表单提交）回调（sidecar 归一化后的扁平帧）。
class SidecarCardAction {
  const SidecarCardAction({
    required this.chatId,
    required this.messageId,
    required this.openId,
    required this.value,
    required this.formValue,
    required this.name,
  });

  /// 卡片所在会话（回调的 `context.open_chat_id`）。
  final String chatId;

  /// 卡片所在消息（回调的 `context.open_message_id`）——结果就 PATCH 回这张卡。
  final String messageId;

  /// 点击者的 open_id（与消息帧同一套鉴权口径）。
  final String openId;

  /// 组件上配置的回传参数（对象）；动作名取 `value['action']`。
  final Map<String, dynamic> value;

  /// 表单容器内各表单项的提交值（`name` → `value`）。
  final Map<String, String> formValue;

  /// 触发交互的组件 name（表单里的按钮 / 输入框标识）。
  final String name;

  String get action => '${value['action'] ?? ''}'.trim();

  /// 表单里某个表单项的值（没有就是空串）。
  String form(String key) => (formValue[key] ?? '').trim();

  static SidecarCardAction? fromFrame(Map<String, dynamic> frame) {
    final String chatId = '${frame['chat_id'] ?? ''}'.trim();
    if (chatId.isEmpty) return null;
    final Map<String, dynamic> value = _asMap(frame['value']);
    final Map<String, String> form = <String, String>{};
    _asMap(frame['form_value']).forEach((String key, dynamic item) {
      // 多选组件回传的是数组，这里统一压成逗号串（本项目只做单选）。
      form[key] = item is List ? item.join(',') : '$item';
    });
    return SidecarCardAction(
      chatId: chatId,
      messageId: '${frame['message_id'] ?? ''}'.trim(),
      openId: '${frame['open_id'] ?? ''}'.trim(),
      value: value,
      formValue: form,
      name: '${frame['name'] ?? ''}'.trim(),
    );
  }

  static Map<String, dynamic> _asMap(Object? raw) {
    if (raw is! Map) return <String, dynamic>{};
    return raw.map((Object? k, Object? v) => MapEntry(k.toString(), v));
  }
}

/// sidecar 进程与 Feishu 两个状态机会话。
enum SidecarProcessState { stopped, starting, ready, error }

/// Go sidecar（`feishu_sidecar.exe`）的宿主封装。
///
/// 进程用 stdio JSON 行协议通信：写一行请求、按 `id` 等回执；事件帧（飞书
/// 消息、连接状态、扫码进度）走回调。sidecar 异常退出时按 3 秒退避自动拉起
/// ——插件重启（核心重启 UI 插件）与 sidecar 崩溃都靠它恢复。
class SidecarClient extends ChangeNotifier implements FeishuSender {
  SidecarClient({this.executablePath});

  /// 显式指定 sidecar 路径（测试 / 开发用）；空 = 插件 exe 同目录。
  final String? executablePath;

  Process? _process;
  StreamSubscription<String>? _stdoutSub;
  StreamSubscription<String>? _stderrSub;
  int _nextId = 0;
  bool _wanted = false;
  Timer? _restartTimer;
  bool _disposed = false;
  Completer<void>? _readyCompleter;

  final Map<String, Completer<Map<String, dynamic>>> _pending =
      <String, Completer<Map<String, dynamic>>>{};

  SidecarProcessState processState = SidecarProcessState.stopped;

  /// 飞书侧状态：`idle` / `connecting` / `online` / `error`。
  String feishuState = 'idle';
  String feishuDetail = '';

  void Function(SidecarMessage message)? onMessage;

  /// 卡片交互回调（按钮 / 表单提交）。未在飞书后台开启长连接回调时永远不会触发。
  void Function(SidecarCardAction action)? onCardAction;

  /// sidecar 就绪（首次与每次自动重启后都会触发）。
  void Function()? onReady;
  void Function(String url, int expireIn)? onRegisterQr;
  void Function(String status, int interval)? onRegisterStatus;
  void Function(String clientId, String clientSecret, String openId)?
  onRegisterDone;
  void Function(String code, String message)? onRegisterError;

  bool get online => feishuState == 'online';

  /// 解析 sidecar 可执行文件路径：
  /// 1. 显式参数；2. `TREE_FEISHU_SIDECAR` 环境变量；3. 插件 exe 同目录。
  String resolveExecutable() {
    final String explicit = (executablePath ?? '').trim();
    if (explicit.isNotEmpty) return explicit;
    final String fromEnv = (Platform.environment['TREE_FEISHU_SIDECAR'] ?? '')
        .trim();
    if (fromEnv.isNotEmpty) return fromEnv;
    final String dir = File(Platform.resolvedExecutable).parent.path;
    return '$dir${Platform.pathSeparator}feishu_sidecar.exe';
  }

  /// 启动 sidecar（幂等；已在跑则直接返回）。
  ///
  /// 返回值在 sidecar 报 `ready` 后完成（最多等 10 秒，超时静默返回——调用方
  /// 不该因为 sidecar 起不来而卡住 UI）。
  Future<void> start() async {
    _wanted = true;
    _restartTimer?.cancel();
    _restartTimer = null;
    if (_process != null) {
      await _waitReady();
      return;
    }
    final String path = resolveExecutable();
    if (!File(path).existsSync()) {
      processState = SidecarProcessState.error;
      feishuDetail = '找不到 sidecar：$path';
      notifyListeners();
      return;
    }
    processState = SidecarProcessState.starting;
    _readyCompleter = Completer<void>();
    notifyListeners();
    try {
      final Process process = await Process.start(
        path,
        const <String>[],
        runInShell: false,
        workingDirectory: File(path).parent.path,
      );
      _process = process;
      _stdoutSub = process.stdout
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .listen(_onLine);
      _stderrSub = process.stderr
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .listen((String line) {
            if (line.trim().isNotEmpty) debugPrint('[feishu-sidecar] $line');
          });
      unawaited(process.exitCode.then(_onExit));
    } catch (error) {
      processState = SidecarProcessState.error;
      feishuDetail = 'sidecar 启动失败：$error';
      notifyListeners();
      _scheduleRestart();
      return;
    }
    await _waitReady();
  }

  Future<void> _waitReady() async {
    final Completer<void>? completer = _readyCompleter;
    if (completer == null) return;
    try {
      await completer.future.timeout(const Duration(seconds: 10));
    } catch (_) {
      // 超时不打断 UI：连接动作会自己失败并显示原因。
    }
  }

  /// 把当前凭据交给 sidecar 并建立长连接（凭据错误会抛 [SidecarException]）。
  Future<void> connect(String appId, String appSecret) async {
    await request('connect', <String, dynamic>{
      'app_id': appId,
      'app_secret': appSecret,
    });
  }

  Future<void> disconnect() => request('disconnect', const <String, dynamic>{});

  /// 发一条文本消息，返回 `message_id`。
  @override
  Future<String> sendText(String chatId, String text) =>
      _sendText(chatId, text, card: false);

  /// 发一条互动卡片（后续用 `updateText` 原地改），返回 `message_id`。
  @override
  Future<String> sendEditable(String chatId, String text) =>
      _sendText(chatId, text, card: true);

  Future<String> _sendText(
    String chatId,
    String text, {
    required bool card,
  }) async {
    final Map<String, dynamic> data = await request('send', <String, dynamic>{
      'chat_id': chatId,
      'text': text,
      if (card) 'card': true,
    });
    return '${data['message_id'] ?? ''}'.trim();
  }

  /// 原地更新一条已发出的文本消息。
  @override
  Future<void> updateText(String messageId, String text) =>
      request('update', <String, dynamic>{
        'message_id': messageId,
        'text': text,
      });

  /// 发一张结构任意（JSON 2.0）的互动卡片，返回 `message_id`。
  @override
  Future<String> sendCard(String chatId, Map<String, dynamic> card) async {
    final Map<String, dynamic> data = await request(
      'send_card',
      <String, dynamic>{'chat_id': chatId, 'card_json': card},
    );
    return '${data['message_id'] ?? ''}'.trim();
  }

  /// 原地把一条卡片消息换成新卡片（卡片按钮点完的结果反馈）。
  @override
  Future<void> updateCard(String messageId, Map<String, dynamic> card) =>
      request('update_card', <String, dynamic>{
        'message_id': messageId,
        'card_json': card,
      });

  Future<void> registerStart() =>
      request('register_start', const <String, dynamic>{});

  Future<void> registerStop() =>
      request('register_stop', const <String, dynamic>{});

  /// 发一条请求并等回执（30 秒；建连 / 凭据校验都在这个预算内）。
  Future<Map<String, dynamic>> request(
    String cmd, [
    Map<String, dynamic> args = const <String, dynamic>{},
  ]) async {
    final Process? process = _process;
    if (process == null) {
      throw const SidecarException('sidecar 未运行', 'not_running');
    }
    final String id = '${_nextId++}';
    final Completer<Map<String, dynamic>> completer =
        Completer<Map<String, dynamic>>();
    _pending[id] = completer;
    final Map<String, dynamic> frame = <String, dynamic>{
      'id': id,
      'cmd': cmd,
      ...args,
    };
    process.stdin.writeln(jsonEncode(frame));
    try {
      return await completer.future.timeout(const Duration(seconds: 30));
    } on TimeoutException {
      _pending.remove(id);
      throw const SidecarException('sidecar 响应超时', 'timeout');
    }
  }

  void _onLine(String line) {
    if (line.trim().isEmpty) return;
    Map<String, dynamic> frame;
    try {
      final Object? decoded = jsonDecode(line);
      if (decoded is! Map) return;
      frame = decoded.map((Object? k, Object? v) => MapEntry(k.toString(), v));
    } catch (error) {
      debugPrint('[Sidecar] 非协议行（已忽略）：$line');
      return;
    }
    switch ('${frame['type'] ?? ''}') {
      case 'ready':
        processState = SidecarProcessState.ready;
        final Completer<void>? ready = _readyCompleter;
        if (ready != null && !ready.isCompleted) ready.complete();
        notifyListeners();
        onReady?.call();
        return;
      case 'ack':
        _onAck(frame);
        return;
      case 'status':
        feishuState = '${frame['state'] ?? 'idle'}';
        feishuDetail = '${frame['detail'] ?? ''}';
        notifyListeners();
        return;
      case 'message':
        final SidecarMessage? message = SidecarMessage.fromFrame(frame);
        if (message != null) onMessage?.call(message);
        return;
      case 'card_action':
        final SidecarCardAction? action = SidecarCardAction.fromFrame(frame);
        if (action != null) onCardAction?.call(action);
        return;
      case 'register_qr':
        onRegisterQr?.call(
          '${frame['url'] ?? ''}',
          (frame['expire_in'] as num?)?.toInt() ?? 0,
        );
        return;
      case 'register_status':
        onRegisterStatus?.call(
          '${frame['status'] ?? ''}',
          (frame['interval'] as num?)?.toInt() ?? 0,
        );
        return;
      case 'register_done':
        onRegisterDone?.call(
          '${frame['client_id'] ?? ''}',
          '${frame['client_secret'] ?? ''}',
          '${frame['open_id'] ?? ''}',
        );
        return;
      case 'register_error':
        onRegisterError?.call(
          '${frame['code'] ?? ''}',
          '${frame['message'] ?? ''}',
        );
        return;
      case 'log':
        debugPrint('[Sidecar] ${frame['level'] ?? 'info'}: ${frame['message'] ?? ''}');
        return;
    }
  }

  void _onAck(Map<String, dynamic> frame) {
    final String id = '${frame['id'] ?? ''}';
    final Completer<Map<String, dynamic>>? completer = _pending.remove(id);
    if (completer == null || completer.isCompleted) return;
    if (frame['ok'] == true) {
      final Object? data = frame['data'];
      completer.complete(
        data is Map
            ? data.map((Object? k, Object? v) => MapEntry(k.toString(), v))
            : <String, dynamic>{},
      );
      return;
    }
    completer.completeError(
      SidecarException(
        '${frame['error'] ?? 'sidecar 请求失败'}',
        '${frame['code'] ?? 'error'}',
      ),
    );
  }

  void _onExit(int code) {
    _process = null;
    _stdoutSub?.cancel();
    _stdoutSub = null;
    _stderrSub?.cancel();
    _stderrSub = null;
    feishuState = 'idle';
    final Completer<void>? ready = _readyCompleter;
    if (ready != null && !ready.isCompleted) {
      ready.completeError(const SidecarException('sidecar 已退出', 'exited'));
    }
    _readyCompleter = null;
    // 未完成的请求全部失败，避免调用方一直挂着。
    final List<Completer<Map<String, dynamic>>> pending = _pending.values
        .toList(growable: false);
    _pending.clear();
    for (final Completer<Map<String, dynamic>> completer in pending) {
      if (!completer.isCompleted) {
        completer.completeError(
          const SidecarException('sidecar 已退出', 'exited'),
        );
      }
    }
    if (_disposed) return;
    processState = SidecarProcessState.error;
    feishuDetail = 'sidecar 退出（code=$code）';
    notifyListeners();
    if (_wanted) _scheduleRestart();
  }

  void _scheduleRestart() {
    if (!_wanted || _disposed) return;
    _restartTimer?.cancel();
    _restartTimer = Timer(const Duration(seconds: 3), () {
      if (_wanted) unawaited(start());
    });
  }

  /// **挂起 / 退出前**的优雅停止：关 stdin（Go 侧见 EOF 即 return）→ 等退出
  /// （宽限 [grace]）→ 到点才 kill。
  ///
  /// 为什么不直接 [dispose]：`dispose` 里是 `process.kill()`，父进程被硬杀时
  /// Go 侧只能靠 EOF 有延迟地退出；下一次拉起就会短暂出现两条飞书长连接
  /// （计划 §3.4）。这里等的是**进程退出事件**，不是"等一会儿"。
  Future<void> stop({Duration grace = const Duration(seconds: 1)}) async {
    _wanted = false;
    _restartTimer?.cancel();
    _restartTimer = null;
    final Process? process = _process;
    _process = null;
    if (process == null) return;
    try {
      await process.stdin.close();
    } catch (error) {
      debugPrint('sidecar 关闭 stdin 失败（继续等退出）：$error');
    }
    try {
      await process.exitCode.timeout(grace);
      return;
    } on TimeoutException {
      process.kill();
    }
    try {
      await process.exitCode.timeout(grace);
    } catch (_) {
      // 仍然不退：交给作业对象（核心退出时一并收走）。
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _wanted = false;
    _restartTimer?.cancel();
    _restartTimer = null;
    _stdoutSub?.cancel();
    _stderrSub?.cancel();
    final Process? process = _process;
    _process = null;
    if (process != null) {
      process.kill();
    }
    super.dispose();
  }
}

/// sidecar 调用失败（code 来自 Go 侧，便于界面区分提示）。
class SidecarException implements Exception {
  const SidecarException(this.message, this.code);

  final String message;
  final String code;

  @override
  String toString() => message;
}
