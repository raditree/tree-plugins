import 'dart:async';
import 'dart:io';
// AppExitResponse 定义在 dart:ui（material/widgets 只转引类型，不导出枚举本体）
import 'dart:ui' show AppExitResponse;

import 'package:flutter/material.dart';
import 'package:window_manager/window_manager.dart';

import 'io/api_service.dart';
import 'io/app_user_model.dart';
import 'io/autostart_service.dart';
import 'io/core_attachment.dart';
import 'io/frame_router.dart';
import 'io/single_instance.dart';
import 'io/station_client.dart';
import 'io/tray_service.dart';
import 'io/ui_identity.dart';
import 'io/ui_lifecycle.dart';
import 'io/ui_state.dart';
import 'io/websocket_service.dart';
import 'ui/app_radius.dart';
import 'ui/app_theme.dart';
import 'ui/font_service.dart';
import 'ui/pages/main_page.dart';
import 'ui/personalization_service.dart';
import 'ui/rail_style_service.dart';
import 'ui/run_window_service.dart';
import 'ui/scroll_damping_service.dart';
import 'ui/services/editor_settings.dart';
import 'ui/services/session_pin_store.dart';
import 'ui/text/render_syntax.dart';
import 'ui/theme_service.dart';
import 'ui/text_scale_service.dart';
import 'ui/widgets/close_to_tray_dialog.dart';
import 'ui/widgets/window_chrome.dart';

/// 应用入口（UI 插件形态：无登录、无后端地址配置）。
///
/// 启动顺序：
/// 1. 从 `TREE_CORE_URL` / `TREE_CORE_TOKEN` 读取**已运行核心**的地址；
/// 2. 把 HTTP/WS 基址与 token 交给 [ApiService] / [WebSocketService]；
/// 3. 加载本地主题与窗口偏好，进入主界面；
/// 4. 缺少附着信息时显示可操作的错误页（**绝不自行拉起核心**）。
Future<void> main() async {
  // 任务栏 / 通知身份：必须赶在任何窗口出现之前（Windows 进程内 API）。
  // 核心（及开发者手动启动时的兜底）通过环境变量交下同一个 id，多窗口才会
  // 归到同一个任务栏按钮；非 Windows / 老核心下是空操作。
  applyAppUserModelId(
    Platform.environment[kAppUserModelIdEnv] ?? kAppUserModelId,
  );

  // shared_preferences / path_provider 等插件依赖绑定先初始化
  WidgetsFlutterBinding.ensureInitialized();

  // U1：UI 只附着、不拉核心。缺失环境变量时给出可读错误页。
  final CoreAttachment attachment = CoreAttachment.instance;
  if (!attachment.attach()) {
    runApp(CoreStartupErrorApp(message: attachment.lastError));
    return;
  }

  // **单实例判定**：只对"不是核心拉起的窗口"生效（开发期手动运行 / 老核心）。
  // 多窗口：核心拉起的每个窗口都带自己的 `TREE_UI_WINDOW_ID`，它们本来就该并存，
  // 再抢同一把锁会把第二个窗口直接关掉。
  if (attachment.windowId.isEmpty) {
    final SingleInstanceState instanceState = await SingleInstanceLock.instance
        .acquire(key: attachment.instanceKey);
    if (instanceState == SingleInstanceState.alreadyRunning) {
      // 已经请那个实例把窗口叫到前面了（托盘里的窗口会自己出来）。这个窗口只说明
      // 一句就自己关闭：**手动重复启动**只保留一个 UI 实例；要多窗口请用托盘
      // 菜单里的「新建窗口」（由核心拉起新进程，互不影响）。
      runApp(const AlreadyRunningApp());
      return;
    }
  }

  // 关闭行为与主题一样属于本地偏好：先读出来，再决定关窗怎么做
  await TrayService.instance.load();

  // 窗口控制插件先初始化（关闭拦截放到"核心起来了"之后：见下面的注释）
  await windowManager.ensureInitialized();

  // 多窗口：第 2 个及以后的窗口默认与主窗口完全重叠，往右下错开并标上窗口号——
  // 否则用户点了「新建窗口」会觉得“什么都没发生”。
  if (attachment.windowId.isNotEmpty &&
      attachment.windowId != 'w1') {
    try {
      final Offset origin = await windowManager.getPosition();
      await windowManager.setPosition(origin + const Offset(36, 36));
      await windowManager.setTitle('Tree — ${attachment.windowId}');
    } catch (error) {
      debugPrint('多窗口：错开新窗口位置失败（忽略）：$error');
    }
  }

  // 加载本地保存的主题模式
  await ThemeService.instance.load();
  // 编辑器偏好（高亮 / 失焦保存）：读了才画界面，避免先默认再跳一次
  await EditorSettings.instance.load();
  // 文字缩放：读了才画界面，避免先默认再跳一次
  await TextScaleService.instance.load();
  // 字体族 / 字重：同上（读了才画界面，免得先默认再跳一次）
  await FontService.instance.load();
  // 滚动阻尼：消息列表滚轮系数（读了才画界面，免得首帧按默认值滚一下再跳）
  await ScrollDampingService.instance.load();
  // 时间线连接线宽度（外观设置）：画第一帧就要对，否则线的粗细会跳一下
  await RailStyleService.instance.load();
  // 展开组窗口高度（外观设置）：同上，第一帧就要对
  await RunWindowService.instance.load();
  // 个性化（设置页「个性化」分类）：右栏启动折叠 / 两侧自动拉大的比值。
  // 读了才画界面——首帧的折叠态与比值都要立即成立，否则会先三栏再跳一次。
  await PersonalizationSettings.instance.load();
  // 开机自启动：**注册表才是真源**，偏好里只是用户表达过的意愿。
  // 冷启动时按意愿对齐一次注册表（用户上次开着，重装 / 手删注册表后能自愈；
  // 失败不致命，只留一行诊断，不挡启动）。
  unawaited(_syncAutostart());
  // 会话置顶记录：左栏画列表前就要拿到，免得置顶项先画在下面再跳上去
  await SessionPinStore.instance.load();

  // HTTP 与 WS 同源（由 UiHost 注入的 URL 推导）
  ApiService.baseUrl = attachment.httpBaseUrl;
  WebSocketService.baseUrl = attachment.wsBaseUrl;
  ApiService.setToken(attachment.token);
  // U3：装成插件时（同目录有 plugin.json）连上即声明身份；开发期不发。
  // 多窗口：把本窗口 id 一并带上，核心据此把“连接”与“窗口”对上。
  final UiIdentity identity = UiIdentity.load();
  WebSocketService.helloFrame = identity.helloFrame(
    windowId: attachment.windowId,
  );
  // U4：站点订阅依赖 ui.hello 归属；没有身份时（开发期）不建这条连接。
  if (WebSocketService.helloFrame != null) {
    StationClient.instance.start();
    // A4：把站点投递翻译回旧帧名，交给面板（FrameRouter → LegacyFrameBus）。
    FrameRouter.instance.start();
    // UI 热重启（2026-11-26）：生命周期握手挂到同一条站点连接上——核心会按
    // `ui.lifecycle` 能力指名它收 `plugin.suspend`，新世 hello 后推 `plugin.resume`。
    UiLifecycleClient.instance.attach(
      station: StationClient.instance,
      identity: identity,
      windowId: attachment.windowId,
    );
  }

  // **渲染能力申报**（用户 2026-12-12：UI 留接口，别把语法硬编码进 tree.agent）：
  // 把"这台机器上的界面认哪些 Markdown / LaTeX 写法"写成一份 JSON 放到数据根，
  // `tree.agent` 拼系统提示词时读它（`plugins/tree.agent/.../ui_syntax_prompt.dart`）。
  // 只有内容变了才写（启动就写会让提示词快照天天重建，白废一次前缀缓存）；
  // 数据根为空（未接线 / 开发期）时静默跳过——不猜路径。
  unawaited(
    writeRenderSyntaxFile(
      dataRoot: attachment.dataRoot,
      syntax: currentRenderSyntax(
        pluginId: identity.pluginId,
        pluginVersion: identity.version,
        now: DateTime.now(),
      ),
    ),
  );

  // **托盘归属**：同一核心的多个窗口里只有一个装托盘（否则会出现多个图标与多个
  // “退出”入口）。抢不到的窗口按普通窗口处理：关窗即退出。
  TrayService.instance.uiPluginId = identity.fromManifest
      ? identity.pluginId
      : '';
  final bool trayOwner = await TrayService.instance.claimTrayOwner(
    attachment.instanceKey,
  );
  if (trayOwner) {
    // **拦截关闭按钮**：默认只隐藏窗口（见 [TrayService]），真正的退出走托盘菜单 /
    // 设置页的退出入口。桌面端的长任务正在跑时，误点关闭等于终止整轮工作。
    //
    // 放在核心就绪之后：错误页那条路没有窗口监听者，拦下关闭会让用户关不掉窗口。
    await windowManager.setPreventClose(true);

    // 托盘装不上**不致命**，但必须显式告诉用户：此时关闭按钮会直接退出（见 TrayService）
    await TrayService.instance.install();
  }

  // 另一个实例想启动时（用户又双击了桌面图标）：把本窗口叫到前面——用户期望看到的是
  // "窗口回来了"，而不是"点了图标什么都没发生"。托盘不可用时也要能唤起（show 与托盘无关）。
  SingleInstanceLock.instance.onActivate = TrayService.instance.showWindow;

  // 首帧前先等一次 `plugin.resume`：有快照 ⇒ 视图状态已就绪；没有 ⇒ 冷启动。
  // 等的是**帧本身**（或离线横幅这一确定事件），不是定时器——计划 §4.5-1。
  if (WebSocketService.helloFrame != null) {
    await UiLifecycleClient.instance.ready;
    await _restoreWindowGeometry();
  }

  // 启动期诊断（例如核心产物比界面旧、托盘不可用）随 App 一起渲染：这类问题一旦
  // 发生，现象是"界面有新功能、核心按旧行为跑"或"关窗行为与预期不符"，不主动提示
  // 几乎无法自证。
  runApp(AgentTeamApp(startupWarning: _startupWarning()));
}

/// 按用户意愿对齐开机自启动的注册表状态（冷启动跑一次）。
///
/// **为什么不无条件写**：
/// 1. 用户从没表过态（新装 / 升级上来）⇒ 按出厂意愿 [PersonalizationSettings.autostart]
///    写一次，让"默认开"真的兑现；
/// 2. 表过态 ⇒ 只在**注册表与意愿不一致**时补写（用户手删过注册表能自愈）；
/// 3. 一致 ⇒ 什么都不做（每次启动都重写注册表既无必要，也会不断刷新时间戳）。
///
/// 失败不致命：注册表写不进去（受限环境 / 非发行版布局）只留一行诊断，
/// 设置页会如实显示"当前不可用"，绝不假装已开启。
Future<void> _syncAutostart() async {
  final AutostartService autostart = AutostartService.instance;
  if (!Platform.isWindows) return;
  final PersonalizationSettings prefs = PersonalizationSettings.instance;
  try {
    final bool actual = await autostart.isEnabled();
    final bool stored = await prefs.hasStoredAutostart();
    final bool wanted = prefs.autostart;
    if (stored && actual == wanted) return;
    if (!stored && !wanted) return; // 没表过态且出厂关闭：什么都不做
    final bool ok = await autostart.setEnabled(wanted);
    if (!ok) {
      debugPrint('开机自启动对齐失败（设置页会如实显示）：${autostart.lastError}');
    }
  } catch (error) {
    debugPrint('开机自启动对齐失败（设置页会如实显示）：$error');
  }
}

/// 恢复窗口几何（一次；`windowManager` 已 ready 之后）。
///
/// 只在真的拿到上一世几何时动窗口：冷启动不要凭空改用户当前的窗口位置。
Future<void> _restoreWindowGeometry() async {
  final UiStateRegistry registry = UiStateRegistry.instance;
  final List<double>? bounds = registry.windowBounds();
  if (bounds == null) return;
  // 坏几何直接丢弃：最小化时存的 -32000 / 160×28 会把窗口放到屏幕外，
  // 表现为"重启后窗口不见了、点任务栏也回不来"。
  if (bounds[0] <= -30000 || bounds[1] <= -30000) return;
  if (bounds[2] < 100 || bounds[3] < 100) return;
  try {
    await windowManager.setBounds(
      Rect.fromLTWH(bounds[0], bounds[1], bounds[2], bounds[3]),
    );
    if (registry.windowMaximized()) await windowManager.maximize();
  } catch (error) {
    debugPrint('恢复窗口几何失败（忽略）：$error');
  }
}

/// 启动期诊断（合并多条；都为空时返回 null）。
String? _startupWarning() {
  final List<String> parts = <String>[
    if (TrayService.instance.installError != null)
      '系统托盘不可用（${TrayService.instance.installError}）：关闭窗口会直接退出 Tree。',
  ];
  return parts.isEmpty ? null : parts.join('\n');
}

/// 根 Widget - Agent 团队效率工具应用
///
/// 配置应用主题（浅色/深色/跟随系统）与主界面路由，并在应用退出时回收核心
/// 子进程（否则会留下孤儿进程，用户再也连不上旧实例）。
class AgentTeamApp extends StatefulWidget {
  const AgentTeamApp({super.key, this.startupWarning});

  /// 启动期诊断横幅（非致命）：非空时显示在主界面顶部，可关闭。
  ///
  /// 典型来源是「核心产物比界面旧」——核心是独立进程，界面新、核心旧时现象是
  /// 功能莫名缺失（工具表缺项、系统提示词缺章节），不提示几乎无法自证。
  final String? startupWarning;

  // ==================== 品牌色板 ====================
  // 主题色可在设置页选择（荧光绿/豆沙绿/薄荷绿/自定义，见 ThemeService），
  // 但**背景 / 表面 / 层次 / 边框 / 正文一律中性**（见 ui/app_theme.dart）；
  // 这里只剩品牌主亮绿：默认主题色，也是核心未就绪时错误页的强调色。
  /// 图标主亮绿（HUD 弧线）= 默认主题色
  static const Color brandBright = Color(0xFF00FF8C);

  /// 浅色主题（中性白灰底 + 主题色作主色，见 [AppTheme.light]）
  ///
  /// [accent] 来自 [ThemeService.accentColor]：换主题色时整个 ThemeData 重建，
  /// 所有用 `colorScheme.primary` 的控件（选中态、滑杆、聚焦环等）跟着换；
  /// 背景不再被染色（用户 2026-11-08：去绿底）。
  static ThemeData _buildLightTheme(Color accent) {
    final UiFontFamily uiFont = FontService.instance.family;
    return _withUiFont(AppTheme.light(
      accent,
      fontFamily: uiFont.family,
      fontFamilyFallback: uiFont.fallback,
    ));
  }

  /// 深色主题（中性灰阶底 + 主题色 HUD 强调，见 [AppTheme.dark]）
  ///
  /// 荧光绿晃眼时可换豆沙绿/薄荷绿/自定义：主色及其容器/选中态前景仍从
  /// 同一个色算出（见 ThemeService 的派生注释），背景与边框保持中性。
  static ThemeData _buildDarkTheme(Color accent) {
    final UiFontFamily uiFont = FontService.instance.family;
    return _withUiFont(AppTheme.dark(
      accent,
      fontFamily: uiFont.family,
      fontFamilyFallback: uiFont.fallback,
    ));
  }

  /// 把当前字体偏好（字体族已在上面传进 ThemeData，字重走 textTheme）落到主题上。
  ///
  /// 单独一层是因为字重只能落 textTheme：Material 的 textTheme 各样式默认 w400，
  /// 逐样式 `TextStyle.apply(fontWeightDelta:)` 整体抬档，覆盖所有没写死
  /// fontWeight 的 Text（含只写了 fontSize 的那些——它们会与默认样式合并）。
  /// primaryTextTheme 一起改，否则 AppBar 里的文字会保持旧粗细。
  static ThemeData _withUiFont(ThemeData theme) {
    final TextTheme text = FontService.instance.applyTo(theme.textTheme);
    final TextTheme primary = FontService.instance.applyTo(theme.primaryTextTheme);
    if (identical(text, theme.textTheme) && identical(primary, theme.primaryTextTheme)) {
      return theme;
    }
    return theme.copyWith(textTheme: text, primaryTextTheme: primary);
  }

  @override
  State<AgentTeamApp> createState() => _AgentTeamAppState();
}

class _AgentTeamAppState extends State<AgentTeamApp> with WindowListener {
  /// 对话框用的导航器 key（`onWindowClose` 是插件回调，手里没有 BuildContext）。
  final GlobalKey<NavigatorState> _navigatorKey = GlobalKey<NavigatorState>();

  /// 应用退出钩子：请求核心优雅关闭（stdin 写 shutdown，超时再强杀）。
  ///
  /// 用 AppLifecycleListener 而不是 dispose：dispose 在窗口关闭流程中不保证
  /// 被调用，而 onExitRequested 是桌面端"用户要求退出"的明确信号。
  ///
  /// **必须在 initState 里立即创建**：若写成 `late final _lifecycle = ...`
  /// 惰性初始化，则该监听器直到 dispose 才被构造（那时再注册观察者已无意义），
  /// 实测表现为"关窗后应用退出、核心进程变成孤儿继续占着端口与内存"。
  ///
  /// 注意它与 [onWindowClose] 的分工：`setPreventClose(true)` 之后，**点关闭按钮**
  /// 由 window_manager 拦下（走 [onWindowClose]）；`onExitRequested` 只在平台自己
  /// 发起退出时出现（如系统注销），那时不再问"要不要进托盘"，直接优雅退出。
  AppLifecycleListener? _lifecycle;

  @override
  void initState() {
    super.initState();
    windowManager.addListener(this);
    _lifecycle = AppLifecycleListener(
      onExitRequested: () async {
        await TrayService.instance.quit();
        return AppExitResponse.exit;
      },
    );
  }

  @override
  void dispose() {
    windowManager.removeListener(this);
    _lifecycle?.dispose();
    super.dispose();
  }

  /// 用户点了关闭按钮（`setPreventClose(true)` 之后由 window_manager 转发）。
  ///
  /// 默认**只隐藏窗口**：核心与正在跑的任务继续。首次会问一次并记住选择；
  /// 托盘不可用时 [TrayService.decideClose] 直接给 quit（绝不把用户关在门外）。
  @override
  void onWindowClose() {
    unawaited(_handleWindowClose());
  }

  Future<void> _handleWindowClose() async {
    final TrayService tray = TrayService.instance;
    final TrayCloseAction action = TrayService.decideClose(
      closeToTray: tray.closeToTray,
      trayReady: tray.trayReady,
    );
    if (action == TrayCloseAction.quit) {
      await tray.quit();
      return;
    }
    if (tray.askOnClose) {
      final CloseToTrayChoice? choice = await _askCloseToTray();
      if (choice != null && choice.remember) {
        await tray.setAskOnClose(false);
        await tray.setCloseToTray(choice.hideToTray);
      }
      if (choice != null && !choice.hideToTray) {
        await tray.quit();
        return;
      }
    }
    await tray.hideWindow();
    // 这条行为在界面上没有痕迹（窗口直接消失），日志是唯一的自证材料
    debugPrint('关闭窗口：已隐藏到系统托盘，核心与任务继续运行');
  }

  /// 首次关闭的说明框；拿不到上下文（极端时机）时返回 null，调用方按默认隐藏。
  Future<CloseToTrayChoice?> _askCloseToTray() async {
    final BuildContext? context = _navigatorKey.currentContext;
    if (context == null) {
      // 这条路只该在"界面还没建起来"时出现；记一行日志，免得"没弹说明框"变成谜
      debugPrint('关闭窗口：拿不到对话框上下文，按默认隐藏到托盘');
      return null;
    }
    return showDialog<CloseToTrayChoice>(
      context: context,
      builder: (BuildContext context) => const CloseToTrayDialog(),
    );
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      // 合并三个 Listenable：主题、字号、字体任一变化都会重建
      animation: Listenable.merge(<Listenable>[
        ThemeService.instance,
        TextScaleService.instance,
        FontService.instance,
      ]),
      builder: (BuildContext context, _) {
        return MaterialApp(
          title: 'Agent 团队效率工具',
          navigatorKey: _navigatorKey,
          debugShowCheckedModeBanner: false,
          // 主题色（荧光绿/豆沙绿/薄荷绿/自定义）变化时这两个 builder
          // 会随 ThemeService 的 notifyListeners 重建，全局实时生效；
          // 字体族 / 字重同理，随 FontService 重建（见 _withUiFont）
          theme: AgentTeamApp._buildLightTheme(ThemeService.instance.accentColor),
          darkTheme: AgentTeamApp._buildDarkTheme(ThemeService.instance.accentColor),
          themeMode: ThemeService.instance.mode,
          // 把 App 内字号缩放注入 MediaQuery，全应用 Text 自动跟随
          builder: (BuildContext context, Widget? child) {
            final MediaQueryData media = MediaQuery.of(context);
            return MediaQuery(
              data: media.copyWith(
                textScaler: TextScaler.linear(TextScaleService.instance.scale),
              ),
              // 自绘标题栏之后窗口四边不再可拖（客户区铺满整窗，Flutter 子窗口
              // 把边框那圈鼠标事件全吃了）——在应用根上补一圈边缘热区。
              child: WindowResizeEdge(
                child: child ?? const SizedBox.shrink(),
              ),
            );
          },
          // 单一入口：桌面分支没有登录页
          home: _StartupWarningHost(
            warning: widget.startupWarning,
            child: const MainPage(),
          ),
        );
      },
    );
  }
}

/// 启动期诊断横幅的宿主：把非致命警告显示在主界面顶部，可关闭。
///
/// 为什么不做成 SnackBar / Toast：这类问题（核心是旧产物）在整个会话里都成立，一闪而过
/// 的提示等于没提示；横幅留在顶部直到用户主动关掉。
class _StartupWarningHost extends StatefulWidget {
  const _StartupWarningHost({required this.warning, required this.child});

  final String? warning;
  final Widget child;

  @override
  State<_StartupWarningHost> createState() => _StartupWarningHostState();
}

class _StartupWarningHostState extends State<_StartupWarningHost> {
  bool _dismissed = false;

  @override
  Widget build(BuildContext context) {
    final String? warning = widget.warning;
    if (warning == null || warning.isEmpty || _dismissed) {
      return widget.child;
    }
    final ColorScheme cs = Theme.of(context).colorScheme;
    return Column(
      children: <Widget>[
        Material(
          color: cs.errorContainer,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 10, 4, 10),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Icon(Icons.warning_amber_rounded, color: cs.onErrorContainer),
                const SizedBox(width: 10),
                Expanded(
                  child: SelectableText(
                    warning,
                    style: TextStyle(
                      color: cs.onErrorContainer,
                      fontSize: 12.5,
                      height: 1.35,
                    ),
                  ),
                ),
                IconButton(
                  tooltip: '知道了',
                  icon: Icon(Icons.close, size: 18, color: cs.onErrorContainer),
                  onPressed: () => setState(() => _dismissed = true),
                ),
              ],
            ),
          ),
        ),
        Expanded(child: widget.child),
      ],
    );
  }
}

/// 核心进程启动失败时的兜底界面。
///
/// 桌面分支没有后端，核心进程就是全部能力来源；启动失败必须给出**可操作的**
/// 原因与修复指引，而不是白屏或反复重连的登录页。
class CoreStartupErrorApp extends StatelessWidget {
  const CoreStartupErrorApp({super.key, required this.message});

  /// 失败原因（含已尝试的路径与修复命令）。
  final String message;

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Agent 团队效率工具 - 核心启动失败',
      debugShowCheckedModeBanner: false,
      theme: AppTheme.dark(
        AgentTeamApp.brandBright,
        fontFamily: 'Microsoft YaHei',
        fontFamilyFallback: const <String>[
          'PingFang SC',
          'Noto Sans CJK SC',
          'sans-serif',
        ],
      ),
      home: Scaffold(
        body: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 720),
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(32),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  Text(
                    '核心进程未能启动',
                    style: Theme.of(context).textTheme.headlineSmall?.copyWith(
                          color: AgentTeamApp.brandBright,
                        ),
                  ),
                  const SizedBox(height: 16),
                  const Text('桌面分支不再使用后端服务：全部逻辑由本机核心进程提供，'
                      '核心未就绪时应用无法工作。'),
                  const SizedBox(height: 16),
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: AppTheme.neutralOverlay,
                      border: Border.all(color: AppTheme.neutralBorder),
                      borderRadius: BorderRadius.circular(AppRadius.md),
                    ),
                    child: SelectableText(
                      message,
                      style: const TextStyle(fontFamily: 'Consolas', fontSize: 12),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 已经有一个实例在跑时的提示窗口。
///
/// 为什么不静默退出：用户双击桌面图标时期望的是"窗口回来了"。锁的持有者已经被
/// [SingleInstanceLock.onActivate] 叫到前面——这里再给一句可读的解释，免得"窗口一闪
/// 就没了"被当成启动失败。本进程**没有**拉起核心，所以自动关闭时直接 `exit(0)`
/// 不会留下孤儿进程。
class AlreadyRunningApp extends StatefulWidget {
  const AlreadyRunningApp({
    super.key,
    this.autoCloseAfter = const Duration(seconds: 4),
  });

  /// 自动关闭时间（用户不点也自己退，不留一个无意义的窗口）。
  final Duration autoCloseAfter;

  @override
  State<AlreadyRunningApp> createState() => _AlreadyRunningAppState();
}

class _AlreadyRunningAppState extends State<AlreadyRunningApp> {
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    _timer = Timer(widget.autoCloseAfter, _dismiss);
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  void _dismiss() => exit(0);

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Tree 已在运行',
      debugShowCheckedModeBanner: false,
      theme: AppTheme.dark(
        AgentTeamApp.brandBright,
        fontFamily: 'Microsoft YaHei',
        fontFamilyFallback: const <String>[
          'PingFang SC',
          'Noto Sans CJK SC',
          'sans-serif',
        ],
      ),
      home: Scaffold(
        body: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 560),
            child: Padding(
              padding: const EdgeInsets.all(32),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  const Text(
                    'Tree 已经在运行',
                    style: TextStyle(
                      color: AgentTeamApp.brandBright,
                      fontSize: 20,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(height: 12),
                  const Text(
                    '已经有一个 Tree 实例在跑（可能收在系统托盘里），已为你把它的窗口叫到前面。\n'
                    '同一个数据根只允许一个实例，这个窗口会自动关闭。',
                  ),
                  const SizedBox(height: 20),
                  Align(
                    alignment: Alignment.centerRight,
                    child: FilledButton(
                      onPressed: _dismiss,
                      child: const Text('知道了'),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
