import 'dart:convert';

/// UI 插件的**视图状态**登记表（热重启续跑，2026-11-26）。
///
/// 边界（`docs/pluginization/ui-hot-restart-recon.md` §4.5 / §5.2）：
/// - 只放"用户此刻看到 / 正在编辑什么"：窗口几何、选中项、滚动锚点、展开态、草稿、
///   右栏页签；**不放**任何领域事实（消息正文、工具结果、轮次状态、提问答案）；
/// - 快照**不落盘**：它只经由 `plugin.suspendAck` 交给核心内存里的状态池；
/// - 载荷对核心不透明：本文件是唯一知道字段形状的地方。
///
/// 为什么用"分片"而不是一个上帝类：谁的状态谁提供。窗口几何归 [UiLifecycleClient]，
/// 选中项归 `MainPage`，滚动锚点归 `MessagePanel`，草稿归 `MessageInput`——这样
/// 每个部件只在它真的活着的窗口里登记，也不会有人为了加一个字段去改一个巨类。
/// 分片键（唯一一份常量表：采集方与恢复方都用它，避免两边写错字）。
abstract final class UiStatePartKeys {
  /// 主页面：选中的 agent / team / session。
  static const String selection = 'selection';

  /// 主页面：右栏页签与宽度。
  static const String rightPanel = 'right_panel';

  /// 主页面：当前路由。
  static const String route = 'route';

  /// 消息面板：窗口两端下标、锚点、是否跟随、展开组。
  static const String middle = 'middle';

  /// 输入框：草稿。
  static const String drafts = 'drafts';
}

/// 一份视图状态切片（由某个部件提供）。
abstract class UiStatePart {
  const UiStatePart();

  /// 分片键（`selection` / `middle` / `drafts` / `right_panel` ...）。
  String get key;

  /// 采集（**同步、只读内存**：不许 await 网络 / REST / 磁盘）。
  Map<String, dynamic> snapshot();

  /// 恢复（在部件自己的生命周期里调用：早于首帧或随首屏一起）。
  void restore(Map<String, dynamic> data);
}

/// 视图状态登记表（app 级单例）。
class UiStateRegistry {
  UiStateRegistry();

  static final UiStateRegistry instance = UiStateRegistry();

  /// 快照信封的 schema（与核心侧 `schema: 1` 同一口径；版本不符按冷启动）。
  static const int schema = 1;

  final Map<String, UiStatePart> _parts = <String, UiStatePart>{};

  /// 待恢复的分片（由 `plugin.resume` 灌入；每个键只取一次）。
  Map<String, dynamic> _pending = <String, dynamic>{};

  /// 本次快照所属窗口号（诊断 / 窗口几何恢复用）。
  String windowId = '';

  /// 是否拿到过一份可恢复的切片。
  bool get hasPending => _pending.isNotEmpty;

  void register(UiStatePart part) => _parts[part.key] = part;

  void unregister(String key) => _parts.remove(key);

  /// 清空待恢复内容（冷启动 / 离线时调用）。
  void reset() {
    _pending = <String, dynamic>{};
    windowId = '';
  }

  /// 采一份完整切片：`{schema, window, ...parts}`。
  ///
  /// 单个分片抛错**不拖垮整份快照**：丢掉它、记一行，其余照常交出去
  /// （宁可少续一个页签，也不能让核心等不到 ack）。
  Map<String, dynamic> snapshot({
    List<double>? windowBounds,
    bool maximized = false,
    double dpi = 1.0,
    void Function(String message)? log,
  }) {
    final Map<String, dynamic> out = <String, dynamic>{'schema': schema};
    if (windowBounds != null && windowBounds.length == 4) {
      out['window'] = <String, dynamic>{
        'bounds': windowBounds,
        'maximized': maximized,
        'dpi': dpi,
      };
    }
    for (final UiStatePart part in _parts.values) {
      try {
        out[part.key] = part.snapshot();
      } catch (error) {
        log?.call('视图状态分片 ${part.key} 采集失败（丢弃该片）：$error');
      }
    }
    return out;
  }

  /// 接收核心推回来的切片（`plugin.resume.data.payload`）。
  ///
  /// 坏 JSON / 版本不符 / 形状不对一律**当作没有快照**（冷启动），并且不抛：
  /// 续跑是增强，不是启动前置。
  bool adopt(Object? payload, {String windowId = ''}) {
    _pending = <String, dynamic>{};
    this.windowId = windowId;
    if (payload is! Map) return false;
    final Map<String, dynamic> data = payload.map(
      (Object? k, Object? v) => MapEntry(k.toString(), v),
    );
    final Object? version = data['schema'];
    if (version is! num || version.toInt() != schema) return false;
    data.forEach((String key, Object? value) {
      if (key == 'schema') return;
      if (value is Map) {
        _pending[key] = value.map(
          (Object? k, Object? v) => MapEntry(k.toString(), v),
        );
      }
    });
    return _pending.isNotEmpty;
  }

  /// 取走某分片（只喂一次：取后即删）。
  Map<String, dynamic>? take(String key) {
    final Object? hit = _pending.remove(key);
    if (hit is Map) {
      return hit.map((Object? k, Object? v) => MapEntry(k.toString(), v));
    }
    return null;
  }

  /// 只读窥视（诊断 / 测试用；不改消费位）。
  Map<String, dynamic>? peek(String key) {
    final Object? hit = _pending[key];
    if (hit is Map) {
      return hit.map((Object? k, Object? v) => MapEntry(k.toString(), v));
    }
    return null;
  }

  /// 窗口几何（`[x, y, w, h]`；没有则 null）。
  List<double>? windowBounds() {
    final Object? raw = _pending['window'];
    if (raw is! Map) return null;
    final Object? bounds = raw['bounds'];
    if (bounds is! List || bounds.length != 4) return null;
    final List<double> out = <double>[];
    for (final Object? item in bounds) {
      if (item is! num) return null;
      out.add(item.toDouble());
    }
    return out;
  }

  /// 上次是否最大化。
  bool windowMaximized() {
    final Object? raw = _pending['window'];
    return raw is Map && raw['maximized'] == true;
  }

  /// 草稿上限（与计划 §5.2 同口径）：单条 ≤ 8 KiB、总量 ≤ 256 KiB。
  static const int maxDraftBytes = 8 << 10;
  static const int maxDraftsBytes = 256 << 10;

  /// 按字节上限裁剪草稿（超限丢最旧；顺序由调用方给的插入序决定）。
  static Map<String, dynamic> capDrafts(
    Map<String, dynamic> drafts, {
    void Function(String message)? log,
  }) {
    final Map<String, dynamic> out = <String, dynamic>{};
    int total = 0;
    for (final MapEntry<String, dynamic> entry in drafts.entries) {
      final int bytes = jsonEncode(entry.value).length;
      if (bytes > maxDraftBytes) {
        log?.call('草稿 ${entry.key} 超过单条上限（$bytes > $maxDraftBytes 字节），已丢弃');
        continue;
      }
      if (total + bytes > maxDraftsBytes) {
        log?.call('草稿总量超过上限（$maxDraftsBytes 字节），丢弃较旧条目');
        break;
      }
      out[entry.key] = entry.value;
      total += bytes;
    }
    return out;
  }
}
