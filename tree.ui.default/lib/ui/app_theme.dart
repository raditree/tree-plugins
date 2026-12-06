import 'package:flutter/material.dart';

import 'app_radius.dart';
import 'theme_service.dart';

/// 全局主题（用户 2026-11-08：背景中性化——普通 IDE 的黑 / 深灰 / 白，
/// 绿色只留在标志性位置：品牌字标、选中/激活、主操作、焦点与链接、状态语义）。
///
/// 为什么单独抽一层：中性化只动 token，组件全部走 `Theme.of(context)` 取值，
/// 所以这里是"去绿"的唯一主战场；抽出来后可由 `test/theme_neutral_test.dart`
/// 直接断言各 token 的取值，不必启动整个 App。
///
/// 主题色（accent）仍然由 [ThemeService] 派生主色与容器色；但背景 / 表面 /
/// 层次 / 边框 / 正文不再随主题色变化（那是"满屏绿"的根源）。
///
/// 圆角（用户 2026-11-10：更多圆角化）：统一走 [AppRadius] 的 2/6/8/16/999，
/// 主题层只在这里配一次；组件层的散落字面值见 `docs/pluginization/ui-roundness-visual-upgrade-recon.md`。
class AppTheme {
  const AppTheme._();

  /// 控件档（按钮 / 菜单 / 输入框 / 面板 chip）：全主题共用同一个 shape。
  static final RoundedRectangleBorder _controlShape = RoundedRectangleBorder(
    borderRadius: BorderRadius.circular(AppRadius.sm),
  );

  // ==================== 深色（VS Code 风格中性灰阶） ====================
  /// 窗口外壳底 / 边界灰（圆角面板之外露出的一档中性灰，比内部面板浅，
  /// 撑出"卡片沉在灰壳上"的层次；用户 2026-12-06 定稿 #2B2B2B）
  static const Color shellBg = Color(0xFF2B2B2B);
  /// 窗口底色
  static const Color neutralBg = Color(0xFF1E1E1E);
  /// 表面（AppBar / 卡片 / 对话框）
  static const Color neutralSurface = Color(0xFF252526);
  /// 抬升面（选中底、路由格、输入区）
  static const Color neutralOverlay = Color(0xFF2D2D2D);
  /// 分割线 / 卡片与对话框描边
  static const Color neutralBorder = Color(0xFF333333);
  /// 默认描边（输入框常态边）
  static const Color neutralOutline = Color(0xFF3C3C3C);
  /// 正文
  static const Color neutralText = Color(0xFFE6E6E6);
  /// 次要文字
  static const Color neutralTextMuted = Color(0xFF9E9E9E);

  // ==================== 浅色（中性白灰阶） ====================
  /// 窗口外壳底（圆角面板之外露出的一档灰，衬出卡片层次）
  static const Color lightShellBg = Color(0xFFE8E8E8);
  /// 窗口底色
  static const Color lightBg = Color(0xFFF3F3F3);
  /// 抬升面
  static const Color lightOverlay = Color(0xFFE4E4E4);
  /// 分割线 / 卡片与对话框描边
  static const Color lightBorder = Color(0xFFE0E0E0);
  /// 默认描边（输入框常态边）
  static const Color lightOutline = Color(0xFFD4D4D4);
  /// 正文
  static const Color lightText = Color(0xFF1F1F1F);
  /// 次要文字
  static const Color lightTextMuted = Color(0xFF616161);

  // ==================== 消息流（用户气泡，中性化） ====================
  /// 深色下用户气泡底色（中性抬升面，不再用主色满色底）
  static const Color userBubbleDark = Color(0xFF2D2D2D);
  /// 浅色下用户气泡底色
  static const Color userBubbleLight = Color(0xFFEEEEEE);

  /// 浅色主题：中性白灰底 + 主题色只用于主色 / 选中 / 聚焦。
  ///
  /// [fontFamily] / [fontFamilyFallback] 是运行期字体偏好（字体族）；字重由
  /// `main.dart` 的 `_withUiFont` 落到 textTheme（这里不碰，避免两处各改一半）。
  static ThemeData light(
    Color accent, {
    String? fontFamily,
    List<String>? fontFamilyFallback,
  }) {
    final Color deep = ThemeService.deriveDeep(accent);
    return ThemeData(
      fontFamily: fontFamily,
      fontFamilyFallback: fontFamilyFallback,
      primaryColor: deep,
      scaffoldBackgroundColor: lightBg,
      cardColor: Colors.white,
      dividerColor: lightBorder,
      dividerTheme: const DividerThemeData(color: lightBorder, thickness: 1),
      appBarTheme: AppBarTheme(
        backgroundColor: Colors.white,
        foregroundColor: deep,
        elevation: 0,
        shape: const Border(
          bottom: BorderSide(color: lightBorder, width: 1),
        ),
      ),
      colorScheme: ColorScheme.light(
        primary: deep,
        onPrimary: Colors.white,
        secondary: deep,
        onSecondary: Colors.white,
        primaryContainer: ThemeService.deriveContainerLight(accent),
        onPrimaryContainer: ThemeService.deriveOnContainerLight(accent),
        secondaryContainer: ThemeService.deriveContainerLight(accent),
        onSecondaryContainer: ThemeService.deriveOnContainerLight(accent),
        surface: Colors.white,
        onSurface: lightText,
        // 显式补充（ColorScheme.light 未传时默认黑色/极端值，会在浅色底上
        // 造成同色不可读或过重描边）：中性灰阶。
        surfaceContainerHighest: lightOverlay,
        onSurfaceVariant: lightTextMuted,
        outline: lightOutline,
        // 不传时 getter 回退到已废弃的 onBackground（默认纯黑/纯白）：
        // 全库 20+ 处 0.5~1px 描边/分割线用 outlineVariant，会画成刺眼黑线/白线。
        outlineVariant: lightBorder,
      ),
      // 输入框常态中性描边（聚焦时转主题色）
      inputDecorationTheme: InputDecorationTheme(
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(AppRadius.sm),
          borderSide: const BorderSide(color: lightOutline),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(AppRadius.sm),
          borderSide: BorderSide(color: deep, width: 1.5),
        ),
      ),
      // 卡片 / 对话框：白底 + 中性描边
      cardTheme: CardThemeData(
        color: Colors.white,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(AppRadius.md),
          side: const BorderSide(color: lightBorder),
        ),
      ),
      dialogTheme: DialogThemeData(
        backgroundColor: Colors.white,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(AppRadius.md),
          side: const BorderSide(color: lightBorder),
        ),
      ),
      // 控件统一档（8）：三翼按钮 / 菜单 / SnackBar。FilledButton 不配，
      // 保持它自带的 StadiumBorder（改 8 反而变方）。
      elevatedButtonTheme: ElevatedButtonThemeData(
        style: ElevatedButton.styleFrom(shape: _controlShape),
      ),
      outlinedButtonTheme: OutlinedButtonThemeData(
        style: OutlinedButton.styleFrom(shape: _controlShape),
      ),
      textButtonTheme: TextButtonThemeData(
        style: TextButton.styleFrom(shape: _controlShape),
      ),
      popupMenuTheme: PopupMenuThemeData(shape: _controlShape),
      // SnackBar 已全站退役（提示统一走 AppToast，见 lib/README.md 不变量 38）：
      // 这一条只作兜底口径，万一还有旧代码 / 第三方用 SnackBar 至少不是方角。
      snackBarTheme: SnackBarThemeData(shape: _controlShape),
      tooltipTheme: TooltipThemeData(
        decoration: BoxDecoration(
          color: Colors.grey[700],
          borderRadius: BorderRadius.circular(AppRadius.sm),
        ),
      ),
      checkboxTheme: CheckboxThemeData(
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(AppRadius.xs),
        ),
      ),
      scrollbarTheme: ScrollbarThemeData(
        radius: const Radius.circular(AppRadius.pill),
      ),
      chipTheme: ChipThemeData(shape: const StadiumBorder()),
      // 文字选区跟主题色走（属"选中"类），但**半透明**：不透明色块把底下
      // 的字压成剪影，是"老"的根源（用户 2026-11-21：「这个看上去好老啊」）。
      // 一层 20% 的深主色既看得见选中范围，又不吃掉正文与行距。
      textSelectionTheme: TextSelectionThemeData(
        selectionColor: deep.withValues(alpha: 0.20),
        selectionHandleColor: deep,
      ),
      useMaterial3: false,
    );
  }

  /// 深色主题：中性灰阶底 + 主题色只用于主色 / 选中 / 聚焦。
  static ThemeData dark(
    Color accent, {
    String? fontFamily,
    List<String>? fontFamilyFallback,
  }) {
    return ThemeData(
      fontFamily: fontFamily,
      fontFamilyFallback: fontFamilyFallback,
      brightness: Brightness.dark,
      primaryColor: accent,
      scaffoldBackgroundColor: neutralBg,
      cardColor: neutralSurface,
      dividerColor: neutralBorder,
      dividerTheme: const DividerThemeData(color: neutralBorder, thickness: 1),
      appBarTheme: const AppBarTheme(
        backgroundColor: neutralSurface,
        foregroundColor: neutralText,
        elevation: 0,
        shape: Border(
          bottom: BorderSide(color: neutralBorder, width: 1),
        ),
      ),
      colorScheme: ColorScheme.dark(
        primary: accent,
        onPrimary: ThemeService.deriveOnBright(accent),
        secondary: accent,
        onSecondary: ThemeService.deriveOnBright(accent),
        primaryContainer: ThemeService.deriveContainerDark(accent),
        onPrimaryContainer: ThemeService.deriveOnContainerDark(accent),
        secondaryContainer: ThemeService.deriveContainerDark(accent),
        onSecondaryContainer: ThemeService.deriveOnContainerDark(accent),
        surface: neutralSurface,
        onSurface: neutralText,
        // 显式补充（ColorScheme.dark 未传时默认白色，半透明表层/状态文字
        // 会亮到与深底失去层次，甚至同色不可见）：中性灰阶。
        surfaceContainerHighest: neutralOverlay,
        onSurfaceVariant: neutralTextMuted,
        outline: neutralOutline,
        // 同上：不传会回退到 onBackground（默认 Colors.white），
        // agent 配置页 tab 栏右侧那条纯白分隔线就是这么来的。
        outlineVariant: neutralBorder,
      ),
      inputDecorationTheme: InputDecorationTheme(
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(AppRadius.sm),
          borderSide: const BorderSide(color: neutralOutline),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(AppRadius.sm),
          borderSide: BorderSide(color: accent, width: 1.5),
        ),
      ),
      cardTheme: CardThemeData(
        color: neutralSurface,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(AppRadius.md),
          side: const BorderSide(color: neutralBorder),
        ),
      ),
      dialogTheme: DialogThemeData(
        backgroundColor: neutralSurface,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(AppRadius.md),
          side: const BorderSide(color: neutralBorder),
        ),
      ),
      elevatedButtonTheme: ElevatedButtonThemeData(
        style: ElevatedButton.styleFrom(shape: _controlShape),
      ),
      outlinedButtonTheme: OutlinedButtonThemeData(
        style: OutlinedButton.styleFrom(shape: _controlShape),
      ),
      textButtonTheme: TextButtonThemeData(
        style: TextButton.styleFrom(shape: _controlShape),
      ),
      popupMenuTheme: PopupMenuThemeData(shape: _controlShape),
      // SnackBar 已全站退役（提示统一走 AppToast，见 lib/README.md 不变量 38）：
      // 这一条只作兜底口径，万一还有旧代码 / 第三方用 SnackBar 至少不是方角。
      snackBarTheme: SnackBarThemeData(shape: _controlShape),
      tooltipTheme: TooltipThemeData(
        decoration: BoxDecoration(
          color: Colors.grey[700],
          borderRadius: BorderRadius.circular(AppRadius.sm),
        ),
      ),
      checkboxTheme: CheckboxThemeData(
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(AppRadius.xs),
        ),
      ),
      scrollbarTheme: ScrollbarThemeData(
        radius: const Radius.circular(AppRadius.pill),
      ),
      chipTheme: ChipThemeData(shape: const StadiumBorder()),
      // 深色下也跟主题色走、同样半透明：原来那块 `#4DD0E1` 不透明高饱和青
      // 覆盖整段正文，观感像十年前的选区（用户 2026-11-21 的截图）。薄涂 30%
      // 在深灰底上够醒目，也不会把字吃掉；手柄仍用实色（要能拖得住）。
      textSelectionTheme: TextSelectionThemeData(
        selectionColor: accent.withValues(alpha: 0.30),
        selectionHandleColor: accent,
      ),
      useMaterial3: false,
    );
  }
}
