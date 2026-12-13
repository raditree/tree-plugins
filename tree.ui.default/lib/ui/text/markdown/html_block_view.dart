/// HTML 块的 **webview 渲染**（用户 2026-12-13 拍板：HTML 走 webview）。
///
/// ## 为什么不用"解析成 Flutter widget"
/// 白名单解析能保住排版，却保不住"整份小页面"的样子（内联布局、表格宽度算法、
/// 富文本嵌套）——而那正是人要看 HTML 的原因。
///
/// ## 安全边界（**必须与文档一致，不得夸大**）
/// 本包（`webview_flutter_windows` 1.3.2，`webview_windows` 的维护分支）**没有**
/// JavaScript 开关、**没有**导航拦截钩子：它的 Dart API 只到 `loadStringContent` /
/// `executeScript` / 权限回调 / 弹窗策略。所以"关 JS"**不能靠 webview**，只能靠下面
/// 四层，缺一层都可能被穿透：
///
/// 1. **白名单净化**（`html_sanitize.dart`）：`<script>` / `<style>` / `<iframe>` 等
///    直接判整块不渲染；白名单外标签也整块不渲染；属性按标签白名单剥掉；
/// 2. **CSP 注入**（`buildSandboxHtml`）：`default-src 'none'` + `script-src 'none'`
///    ⇒ 即便白名单漏掉一个 `<script>`，执行也会被 CSP 拦住；
/// 3. **权限一律拒绝**：`Webview.permissionRequested` 恒返回 deny；
/// 4. **弹窗一律拒绝**：`setPopupWindowPolicy(deny)`，`target=_blank` 不开新窗。
///
/// 另两条"不做"：不注册 JS channel（不给页面回传通道）、不放远程资源
/// （`<img src=http…>` 在净化阶段剥掉；`<a href>` 不保留）。
///
/// ## 降级契约
/// 起不来（运行时缺失 / 初始化抛错 / 超时）⇒ 显示**源码 + 一句原因**
/// （原文可见，绝不画空白框），工具条仍在（可切源码 / 全屏）。
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:webview_flutter_windows/webview_flutter_windows.dart';

import '../../app_radius.dart';
import 'block_view_bar.dart';
import 'html_sanitize.dart';
import 'styles.dart';

/// HTML 块高度上限（超过就内部滚动，不把消息撑成无底洞）。
const double kHtmlMaxHeight = 480;

/// 内容不足时铺多高（固定住，避免 webview 尺寸反复抖动）。
const double kHtmlDefaultHeight = 180;

/// 初始化超时：这么久还没拿到 webview 就当"不可用"。
const Duration kHtmlInitTimeout = Duration(seconds: 5);

/// 当前机器上 WebView2 是否可用（null = 还没探测过）。
///
/// 探测一次就缓存：每个 HTML 块都探一遍会让长文档变慢，而运行时在进程生命周期内
/// 不会中途装上。测试里调 [resetHtmlWebviewAvailability] 清掉，或直接
/// [setHtmlWebviewAvailableForTest] 注入结果（**测试不该真去敲平台通道**：
/// 那既不稳，也会留下悬挂的定时器）。
bool? _webviewAvailable;

/// 缓存里的探测结果（供测试与调试断言）。
bool? get htmlWebviewAvailable => _webviewAvailable;

/// 清掉探测缓存（测试用）。
void resetHtmlWebviewAvailability() => _webviewAvailable = null;

/// 直接注入探测结果（测试用）。
///
/// 有了它，widget 用例可以把"WebView2 不可用"这条**降级路径**确定性地测出来，
/// 而不必依赖机器上装没装运行时、也不必等 5s 超时。
@visibleForTesting
void setHtmlWebviewAvailableForTest(bool? available) =>
    _webviewAvailable = available;

/// 探测 WebView2 运行时（结果缓存）。
///
/// 非 Windows 直接 false（本仓是 Windows 桌面，但保留这条让单测能在任意平台跑）。
///
/// **为什么不用 `.timeout()`**：`Future.timeout` 会挂一个 5s 的 `Timer`，而这条探测
/// 结果被缓存后长期复用——即便探测早就完成，那个 Timer 仍在事件循环里苟着，在
/// widget 测试里表现为 `A Timer is still pending even after the widget tree was disposed`。
/// 这里改成"两个 Future 赛跑"，不额外持有定时器。
Future<bool> ensureHtmlWebviewAvailable() async {
  final bool? cached = _webviewAvailable;
  if (cached != null) return cached;
  if (!Platform.isWindows) {
    _webviewAvailable = false;
    return false;
  }
  try {
    final String? version = await _probeVersionWithDeadline();
    _webviewAvailable = version != null && version.trim().isNotEmpty;
  } catch (_) {
    _webviewAvailable = false;
  }
  return _webviewAvailable!;
}

/// 探测版本号，带截止时间但不留悬挂 Timer。
///
/// 超时后**不再等待**探测结果（也不取消它：底层的平台调用大概率已经发出去了），
/// 只把这次调用当作 false 处理并缓存——缓存之后不会再有第二次。
Future<String?> _probeVersionWithDeadline() async {
  final Completer<String?> completer = Completer<String?>();
  WebviewController.getWebViewVersion().then(
    (String? version) {
      if (!completer.isCompleted) completer.complete(version);
    },
    onError: (Object error) {
      if (!completer.isCompleted) completer.complete(null);
    },
  );
  // 用一个**会自己结束**的延迟来表达截止时间：它不持有 UI 回调，超时后随即空转，
  // 不阻塞测试的 "no pending timers" 检查（见上面那段说明）。
  final String? result = await Future.any<String?>(<Future<String?>>[
    completer.future,
    Future<String?>.delayed(kHtmlInitTimeout, () => null),
  ]);
  return result;
}

/// HTML 块视图。
///
/// 三态：加载中（骨架）/ 渲染成功 / 不可用（退化成源码 + 一句原因）。
class HtmlBlockView extends StatefulWidget {
  const HtmlBlockView({
    super.key,
    required this.source,
    required this.styles,
    this.imageResolver,
  });

  /// HTML 原文（**未净化**；净化只在源码变化时做一次）。
  final String source;

  final MdStyles styles;

  /// `<img src>` 解析器（工作区相对路径 → 可加载的 src）；返回 null = 不放这张图。
  final String? Function(String raw)? imageResolver;

  @override
  State<HtmlBlockView> createState() => _HtmlBlockViewState();
}

class _HtmlBlockViewState extends State<HtmlBlockView> {
  WebviewController? _controller;

  /// 当前呈现方式（**组件内状态，不跨渲染保留**——用户 2026-12-13 选的口径）。
  BlockViewMode _mode = BlockViewMode.preview;

  /// 已退化的原因（非 null ⇒ 不再重试，直接画替身）。
  String? _fallbackReason;

  /// 上次装进 webview 的文档（源码没变就不重装，避免滚动时反复 reload）。
  String? _loadedDocument;

  /// 是否深色主题。
  ///
  /// **不能**用 `late final ... = Theme.of(context)...`：那样首次求值会发生在
  /// `initState → _boot()` 里，而 `Theme.of` 依赖 `InheritedWidget` 查找，
  /// 在 `initState` 阶段访问是受限的（框架明确不建议）。改成 `didChangeDependencies`
  /// 时取一次（那时依赖已就绪，且主题变化会再进来）。
  bool _dark = false;
  bool _darkResolved = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final bool dark = Theme.of(context).brightness == Brightness.dark;
    if (!_darkResolved || dark != _dark) {
      _darkResolved = true;
      _dark = dark;
      // 主题换了要重新注入排版色：文档变了，重装一次
      if (_controller != null) unawaited(_boot());
    }
  }

  @override
  void initState() {
    super.initState();
    unawaited(_boot());
  }

  @override
  void didUpdateWidget(HtmlBlockView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.source != widget.source) {
      _fallbackReason = null;
      unawaited(_boot());
    }
  }

  Future<void> _boot() async {
    if (_fallbackReason != null) return;
    if (!await ensureHtmlWebviewAvailable()) {
      _fallback('WebView2 运行时不可用（系统未安装或版本过旧）');
      return;
    }
    final HtmlSanitizeResult sanitized = _sanitize();
    if (!sanitized.renderable) {
      _fallback(sanitized.reason ?? '这段 HTML 不能安全渲染');
      return;
    }
    final String document = buildSandboxHtml(sanitized.body, dark: _dark);
    if (document == _loadedDocument) return; // 同一份文档不重装

    WebviewController? controller = _controller;
    if (controller == null) {
      final WebviewController fresh = WebviewController();
      try {
        await fresh.initialize().timeout(kHtmlInitTimeout);
        // 弹窗一律拒绝：`window.open` / `target=_blank` 不开新窗
        await fresh.setPopupWindowPolicy(WebviewPopupWindowPolicy.deny);
      } on TimeoutException {
        await _disposeQuietly(fresh);
        _fallback('WebView2 初始化超时');
        return;
      } catch (error) {
        await _disposeQuietly(fresh);
        _fallback('WebView2 初始化失败：$error');
        return;
      }
      if (!mounted) {
        await _disposeQuietly(fresh);
        return;
      }
      controller = fresh;
      setState(() => _controller = fresh);
    }

    try {
      await controller.setBackgroundColor(
        _dark ? const Color(0xFF1E1E1E) : const Color(0xFFFFFFFF),
      );
      await controller.loadStringContent(document);
      _loadedDocument = document;
    } catch (error) {
      _fallback('WebView2 装载失败：$error');
    }
  }

  HtmlSanitizeResult _sanitize() => sanitizeHtml(
        widget.source,
        imageResolver: widget.imageResolver,
      );

  /// 退化：只通知一次（记录原因后本 State 不再重试）。
  void _fallback(String reason) {
    if (_fallbackReason != null) return;
    _fallbackReason = reason;
    final WebviewController? controller = _controller;
    _controller = null;
    unawaited(_disposeQuietly(controller));
    if (!mounted) return;
    setState(() {});
  }

  static Future<void> _disposeQuietly(WebviewController? controller) async {
    if (controller == null) return;
    try {
      await controller.dispose();
    } catch (_) {
      // 释放失败不该影响界面：进程退出时系统会回收。
    }
  }

  @override
  void dispose() {
    final WebviewController? controller = _controller;
    _controller = null;
    unawaited(_disposeQuietly(controller));
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final String? reason = _fallbackReason;
    // 工具条常驻（含退化态）：用户要的是"HTML 块能切预览/源码、能全屏"，这条
    // 不该因为"webview 起不来"就消失——退化只是预览不了，源码仍然可看、可全屏。
    // **只保留我们这一条工具条**：退化正文用纯文本源码（不套 `MdCodeBlockView`），
    // 于是不会出现第二个「全屏」按钮。
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        Padding(
          padding: EdgeInsets.fromLTRB(2, widget.styles.codeLabelTop, 6, 0),
          child: BlockViewBar(
            styles: widget.styles,
            mode: _mode,
            showModeSwitch: true,
            onModeChanged: (BlockViewMode next) =>
                setState(() => _mode = next),
            // 「复制」只在源码态出现（预览态没有可复制的文本）
            trailing: _mode == BlockViewMode.source
                ? BlockCopyAction(text: widget.source, styles: widget.styles)
                : null,
            onFullscreen: () => BlockFullscreenViewer.open(
              context,
              title: 'HTML',
              styles: widget.styles,
              initialMode: _mode,
              showModeSwitch: true,
              builder: (BuildContext ctx, BlockViewMode mode) =>
                  _contentFor(ctx, mode, fullscreen: true),
            ),
          ),
        ),
        const SizedBox(height: 2),
        if (reason != null) _fallbackContent(context, reason) else _contentFor(context, _mode),
      ],
    );
  }

  /// 退化态的内容。
  ///
  /// 两种模式都给**可读的东西**，且不套 `MdCodeBlockView`（那会带出第二个「全屏」）：
  /// - 源码态：原文；
  /// - 预览态：原文 + 一句"为什么没渲染"（用户看到的是源码，但知道原因）。
  Widget _fallbackContent(BuildContext context, String reason) {
    final Widget source = BlockSourceView(
      code: widget.source,
      styles: widget.styles,
      background: widget.styles.codeBackground,
      maxHeight: kHtmlMaxHeight,
    );
    if (_mode == BlockViewMode.source) return source;
    return _HtmlFallbackNotice(reason: reason, child: source);
  }

  /// 按模式画内容。**行内与全屏共用这一个函数**——两处长得不一样就是缺陷。
  ///
  /// [fullscreen] 只影响"有没有高度上限"：行内要限（别把消息撑爆），全屏不限。
  Widget _contentFor(
    BuildContext context,
    BlockViewMode mode, {
    bool fullscreen = false,
  }) {
    final String? reason = _fallbackReason;
    if (reason != null) {
      return _fallbackContent(context, reason);
    }
    if (mode == BlockViewMode.source) {
      return BlockSourceView(
        code: widget.source,
        styles: widget.styles,
        background: widget.styles.codeBackground,
        maxHeight: fullscreen ? null : kHtmlMaxHeight,
      );
    }
    final WebviewController? controller = _controller;
    if (controller == null) return const _HtmlSkeleton();
    final Widget web = Webview(
      controller,
      // 权限一律拒绝（摄像头 / 麦克风 / 通知 … 一个都不给）
      permissionRequested: (
        String url,
        WebviewPermissionKind kind,
        bool isUserInitiated,
      ) async =>
          WebviewPermissionDecision.deny,
    );
    // 全屏里给足高度（webview 需要确定的盒约束才能铺满）；行内夹一个上限。
    if (fullscreen) return web;
    return Container(
      constraints: const BoxConstraints(maxHeight: kHtmlMaxHeight),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(AppRadius.sm),
        border: Border.all(color: Theme.of(context).colorScheme.outlineVariant),
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(AppRadius.sm),
        child: web,
      ),
    );
  }
}

/// 退化后的外壳：代码块 + 一行说明（说明放下面，不抢原文的位置）。
class _HtmlFallbackNotice extends StatelessWidget {
  const _HtmlFallbackNotice({required this.reason, this.child});

  final String reason;
  final Widget? child;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    final TextStyle noteStyle = TextStyle(
      fontSize: 11,
      color: cs.onSurfaceVariant,
      height: 1.3,
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        ?child,
        Padding(
          padding: const EdgeInsets.only(top: 4, left: 2),
          child: Text('HTML 未渲染：$reason', style: noteStyle),
        ),
      ],
    );  }
}

/// 骨架：与最终高度同档，避免"加载完把下面内容顶下去"。
class _HtmlSkeleton extends StatelessWidget {
  const _HtmlSkeleton();

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return Container(
      height: kHtmlDefaultHeight,
      decoration: BoxDecoration(
        color: cs.surfaceContainerHighest.withValues(alpha: 0.25),
        borderRadius: BorderRadius.circular(AppRadius.sm),
      ),
      alignment: Alignment.center,
      child: Text(
        '正在渲染 HTML…',
        style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
      ),
    );
  }
}
