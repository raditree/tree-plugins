import 'dart:async';

import 'package:flutter/material.dart';

import '../app_radius.dart';
import '../app_theme.dart';

/// 轻提示的语义档位：只决定图标与强调色，不改信息本身。
enum AppToastKind { info, success, warning, error }

/// 应用级轻提示（右下角堆叠的浮层卡片）。
///
/// **为什么不用 `SnackBar`**（用户 2026-12-04：「用起来让人不舒服」）：
/// `SnackBar` 是 `Scaffold` 底部的**全宽横幅**，桌面窗口里它正好压在触发它的
/// 内容上（集成终端的最后一行就是光标所在行）；`ScaffoldMessenger` 又是
/// **队列**语义——连续三次粘贴会排队播三条、每条各占几秒。桌面端（VS Code /
/// Cursor / Zed）的做法是右下角的小卡片：
///
/// - **不遮挡**工作区：右下角起、宽 ≤ [maxWidth]，堆叠最多 [maxVisible] 条；
/// - **重复消息原地计数**：同一个 `dedupeKey` 再来一次只把「×N」加一、重置计时，
///   不排队、不刷屏；
/// - **鼠标悬停暂停倒计时**（触摸端不需要，桌面端必须有：看清再移开才继续走）；
/// - 可点 × 立刻关掉；成功类短（1.6s）错误类长（4.5s）；
/// - 零第三方依赖：一个 `OverlayEntry` + 隐式动画。
///
/// 调用口径统一走 [AppToast.show] 一族，全站不再直接构造 `SnackBar`。
class AppToast {
  const AppToast._();

  /// 同时最多显示几条；超出的丢最旧的一条。
  static const int maxVisible = 3;

  /// 单条最大宽度（再宽就压到主内容了）。
  static const double maxWidth = 360;

  /// 距窗口右下角的边距。
  static const EdgeInsets margin = EdgeInsets.only(right: 16, bottom: 16);

  /// 每个 Overlay 一份控制器（多窗口时各窗口自己堆叠，互不串台）。
  static final Map<OverlayState, _ToastController> _controllers =
      <OverlayState, _ToastController>{};

  /// 显示一条提示。
  ///
  /// [dedupeKey] 缺省为「档位 + 文案」：同一条重复出现时原地计数（「×2」）并
  /// 重置倒计时，而不是再排一条。
  static void show(
    BuildContext context,
    String message, {
    AppToastKind kind = AppToastKind.info,
    Duration? duration,
    String? dedupeKey,
  }) {
    if (!context.mounted) return;
    final OverlayState? overlay = Overlay.maybeOf(context, rootOverlay: true);
    // 没有 Overlay（比如在极早期的启动错误页之前）：静默不弹，绝不因为
    // 「提示没地方放」把调用方的正常流程打断。
    if (overlay == null) return;
    final _ToastController controller = _controllers.putIfAbsent(
      overlay,
      () => _ToastController(overlay),
    );
    controller.push(
      message: message,
      kind: kind,
      duration: duration ?? _defaultDuration(kind),
      dedupeKey: dedupeKey ?? '${kind.name}\u0000$message',
    );
  }

  /// 中性信息（「已复制」「已保存」这类确认也走这一档）。
  static void info(BuildContext context, String message, {Duration? duration}) =>
      show(context, message, duration: duration);

  /// 成功。
  static void success(BuildContext context, String message,
          {Duration? duration}) =>
      show(context, message, kind: AppToastKind.success, duration: duration);

  /// 警告（能继续，但用户要知道）。
  static void warning(BuildContext context, String message,
          {Duration? duration}) =>
      show(context, message, kind: AppToastKind.warning, duration: duration);

  /// 失败（必须看一眼的错误）。
  static void error(BuildContext context, String message,
          {Duration? duration}) =>
      show(context, message, kind: AppToastKind.error, duration: duration);

  /// 立刻清掉某个 context 所在 Overlay 上的所有提示（切会话、退出登录等）。
  static void dismissAll(BuildContext context) {
    if (!context.mounted) return;
    final OverlayState? overlay = Overlay.maybeOf(context, rootOverlay: true);
    if (overlay == null) return;
    _controllers[overlay]?.clear();
  }

  /// 按文案推断档位——**迁移用**：全站原先有几十个把文案包成一句话的私有薄封装，
  /// 改成显式档位要把每个调用点
  /// 都改一遍（几百处、包含异步上下文），收益不抵风险。这里给一张关键词表兜底，
  /// 让「保存失败：$e」「已保存」这类文案各自落到正确的档位；
  /// 关键路径（需要精确控制的）仍应显式用 [success] / [warning] / [error]。
  ///
  /// 判定顺序：错误 → 警告 → 成功 → 中性。先判错误是因为
  /// 「保存失败」里也含「保存」，先判成功就会被错归为绿色。
  static AppToastKind inferKind(String message) {
    if (_containsAny(message, _errorWords)) return AppToastKind.error;
    if (_containsAny(message, _warningWords)) return AppToastKind.warning;
    if (_containsAny(message, _successWords)) return AppToastKind.success;
    return AppToastKind.info;
  }

  /// 迁移期的便利入口：按 [inferKind] 分档显示。
  static void auto(BuildContext context, String message, {Duration? duration}) =>
      show(context, message, kind: inferKind(message), duration: duration);

  static const List<String> _errorWords = <String>[
    '失败', '错误', '异常', '无法', '不能', '不可用', '拒绝', '超时',
    '不存在', '非法', '不合法', '未选中', '已失效',
  ];

  static const List<String> _warningWords = <String>[
    '暂不', '尚不', '不支持', '请', '可能', '注意', '需要', '警告',
  ];

  static const List<String> _successWords = <String>[
    '成功', '已复制', '已保存', '已粘贴', '已删除', '已创建', '已重命名',
    '已恢复', '已重置', '已加入', '已信任', '已撤销', '已重连', '已新建',
    '已移入', '已清空', '已发送', '已同步',
  ];

  static bool _containsAny(String message, List<String> words) {
    for (final String word in words) {
      if (message.contains(word)) return true;
    }
    return false;
  }

  /// 档位 → 缺省停留时长：确认类短、错误类长。
  static Duration _defaultDuration(AppToastKind kind) => switch (kind) {
        AppToastKind.info || AppToastKind.success =>
          const Duration(milliseconds: 1600),
        AppToastKind.warning => const Duration(milliseconds: 3200),
        AppToastKind.error => const Duration(milliseconds: 4500),
      };

  /// 控制器自行清理时回调（条目空了就把 OverlayEntry 摘掉）。
  static void _drop(OverlayState overlay) => _controllers.remove(overlay);
}

/// 一条提示的数据（不含动画状态——动画归 [AppToastCard] 自己）。
class AppToastItem {
  AppToastItem({
    required this.id,
    required this.message,
    required this.kind,
    required this.duration,
    required this.dedupeKey,
  });

  final int id;
  final String message;
  final AppToastKind kind;
  final Duration duration;
  final String dedupeKey;

  /// 同一条消息又来了几次（>1 时显示「×N」）。
  int count = 1;

  /// 计数每 +1 就递增；卡片靠它判断「该重新计时了」（[didUpdateWidget]）。
  int generation = 0;

  void bump() {
    count++;
    generation++;
  }
}

/// 一个 Overlay 上的提示堆叠。条目到齐后自己 insert，空了就 remove。
class _ToastController extends ChangeNotifier {
  _ToastController(this.overlay) {
    _entry = OverlayEntry(builder: (_) => _ToastHost(controller: this));
    overlay.insert(_entry);
  }

  final OverlayState overlay;
  late final OverlayEntry _entry;
  final List<AppToastItem> items = <AppToastItem>[];
  int _seq = 0;
  bool _disposed = false;

  void push({
    required String message,
    required AppToastKind kind,
    required Duration duration,
    required String dedupeKey,
  }) {
    final int existing =
        items.indexWhere((AppToastItem i) => i.dedupeKey == dedupeKey);
    if (existing >= 0) {
      final AppToastItem item = items[existing];
      item.bump();
      // 搬到队尾（离右下角最近）——用户刚触发的这条最该被看见
      items
        ..removeAt(existing)
        ..add(item);
    } else {
      items.add(AppToastItem(
        id: ++_seq,
        message: message,
        kind: kind,
        duration: duration,
        dedupeKey: dedupeKey,
      ));
      while (items.length > AppToast.maxVisible) {
        items.removeAt(0);
      }
    }
    notifyListeners();
  }

  void remove(AppToastItem item) {
    if (!items.remove(item)) return;
    if (items.isEmpty) {
      _teardown();
    } else {
      notifyListeners();
    }
  }

  void clear() {
    items.clear();
    _teardown();
  }

  void _teardown() {
    if (_disposed) return;
    _disposed = true;
    _entry.remove();
    AppToast._drop(overlay);
    // OverlayEntry 摘除后本对象不再有人引用，notify 也没意义
    dispose();
  }
}

/// 堆叠本身：右下角、自下而上、新的离角最近。
class _ToastHost extends StatelessWidget {
  const _ToastHost({required this.controller});

  final _ToastController controller;

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: controller,
      builder: (BuildContext context, _) {
        final List<AppToastItem> items = controller.items;
        if (items.isEmpty) return const SizedBox.shrink();
        return Positioned(
          right: AppToast.margin.right,
          bottom: AppToast.margin.bottom,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.end,
            children: <Widget>[
              for (final AppToastItem item in items)
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: AppToastCard(
                    key: ValueKey<int>(item.id),
                    item: item,
                    onDone: () => controller.remove(item),
                  ),
                ),
            ],
          ),
        );
      },
    );
  }
}

/// 单条提示卡片（公开类型：测试用 `find.byType(AppToastCard)` 定位）。
///
/// 生命周期：进入动画 → 倒计时（悬停暂停）→ 退出动画 → [onDone]。
class AppToastCard extends StatefulWidget {
  const AppToastCard({super.key, required this.item, required this.onDone});

  final AppToastItem item;

  /// 走完退出动画后调用（控制器据此从列表里摘掉）。
  final VoidCallback onDone;

  @override
  State<AppToastCard> createState() => _AppToastCardState();
}

class _AppToastCardState extends State<AppToastCard>
    with SingleTickerProviderStateMixin {
  static const Duration _fade = Duration(milliseconds: 160);

  late final AnimationController _anim = AnimationController(
    vsync: this,
    duration: _fade,
  );
  late final Animation<double> _fadeAnim = CurvedAnimation(
    parent: _anim,
    curve: Curves.easeOutCubic,
  );
  late final Animation<Offset> _slideAnim = Tween<Offset>(
    begin: const Offset(0, 0.16),
    end: Offset.zero,
  ).animate(_fadeAnim);

  final Stopwatch _clock = Stopwatch();
  Timer? _timer;
  Duration _remaining = Duration.zero;
  bool _closing = false;
  bool _hovered = false;

  @override
  void initState() {
    super.initState();
    _anim.forward();
    _arm(widget.item.duration);
  }

  @override
  void didUpdateWidget(covariant AppToastCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 同一条消息又来了：重新计时（文案/计数由 build 读 item，无需额外处理）
    if (oldWidget.item.generation != widget.item.generation) {
      _arm(widget.item.duration);
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    _anim.dispose();
    super.dispose();
  }

  void _arm(Duration total) {
    _timer?.cancel();
    _remaining = total;
    if (_hovered) return; // 悬停期间不启动，等移开
    _clock
      ..reset()
      ..start();
    _timer = Timer(total, _close);
  }

  void _pause() {
    if (_closing || _timer == null) return;
    _timer!.cancel();
    _timer = null;
    _clock.stop();
    final Duration left = _remaining - _clock.elapsed;
    _remaining = left.isNegative ? Duration.zero : left;
  }

  void _resume() {
    if (_closing || _timer != null) return;
    if (_remaining <= Duration.zero) {
      unawaited(_close());
      return;
    }
    _clock
      ..reset()
      ..start();
    _timer = Timer(_remaining, _close);
  }

  Future<void> _close() async {
    if (_closing || !mounted) return;
    setState(() => _closing = true);
    _timer?.cancel();
    _timer = null;
    await _anim.reverse();
    if (mounted) widget.onDone();
  }

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme cs = theme.colorScheme;
    final bool dark = theme.brightness == Brightness.dark;
    final AppToastItem item = widget.item;
    final Color accent = _accent(cs, dark, item.kind);

    return FadeTransition(
      opacity: _fadeAnim,
      child: SlideTransition(
        position: _slideAnim,
        child: MouseRegion(
          onEnter: (_) {
            _hovered = true;
            _pause();
          },
          onExit: (_) {
            _hovered = false;
            _resume();
          },
          child: Semantics(
            liveRegion: true,
            container: true,
            label: item.message,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: AppToast.maxWidth),
              child: Container(
                padding: const EdgeInsets.fromLTRB(10, 8, 6, 8),
                decoration: BoxDecoration(
                  color: dark ? AppTheme.neutralOverlay : Colors.white,
                  borderRadius: BorderRadius.circular(AppRadius.sm),
                  border: Border.all(
                    color: dark ? AppTheme.neutralBorder : AppTheme.lightBorder,
                  ),
                  boxShadow: <BoxShadow>[
                    BoxShadow(
                      color: Colors.black.withValues(alpha: dark ? 0.42 : 0.10),
                      blurRadius: 14,
                      offset: const Offset(0, 4),
                    ),
                  ],
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Padding(
                      padding: const EdgeInsets.only(top: 1),
                      child: Icon(_icon(item.kind), size: 14, color: accent),
                    ),
                    const SizedBox(width: 8),
                    Flexible(
                      child: Text(
                        item.message,
                        style: TextStyle(
                          fontSize: 12.5,
                          height: 1.35,
                          color: cs.onSurface,
                        ),
                      ),
                    ),
                    if (item.count > 1)
                      Padding(
                        padding: const EdgeInsets.only(left: 6, top: 1),
                        child: Text(
                          '×${item.count}',
                          style: TextStyle(
                            fontSize: 11,
                            height: 1.4,
                            color: cs.onSurfaceVariant,
                          ),
                        ),
                      ),
                    const SizedBox(width: 2),
                    _buildClose(cs),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildClose(ColorScheme cs) {
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () => unawaited(_close()),
        child: Tooltip(
          message: '关闭',
          waitDuration: const Duration(milliseconds: 600),
          child: Padding(
            padding: const EdgeInsets.all(3),
            child: Icon(
              Icons.close,
              size: 12,
              color: cs.onSurfaceVariant,
            ),
          ),
        ),
      ),
    );
  }

  static IconData _icon(AppToastKind kind) => switch (kind) {
        AppToastKind.info => Icons.info_outline,
        AppToastKind.success => Icons.check_circle_outline,
        AppToastKind.warning => Icons.warning_amber_rounded,
        AppToastKind.error => Icons.error_outline,
      };

  /// 强调色只落在图标上：设计语言里「主题色只用于主色/选中/聚焦」，
  /// 所以成功用 `primary`、失败用 `error`、警告用一个中性的琥珀。
  static Color _accent(ColorScheme cs, bool dark, AppToastKind kind) =>
      switch (kind) {
        AppToastKind.info => cs.onSurfaceVariant,
        AppToastKind.success => cs.primary,
        AppToastKind.warning =>
          dark ? const Color(0xFFE0A54A) : const Color(0xFF9A6200),
        AppToastKind.error => cs.error,
      };
}
