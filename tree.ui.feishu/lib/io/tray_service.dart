import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:tray_manager/tray_manager.dart';

/// 系统托盘：显示悬浮球 / 打开配置 / 退出。
///
/// 窗口本身是无边框的悬浮球，没有关闭按钮；托盘是"找不到球了"时的兜底入口。
/// 装不上托盘不致命（球还在），但要留下可读原因给启动日志。
class TrayService {
  TrayService._();

  static final TrayService instance = TrayService._();

  static const String trayIconAsset = 'assets/tray_icon.ico';
  static const String menuShowBall = '显示悬浮球';
  static const String menuOpenConfig = '打开配置';
  static const String menuQuit = '退出';

  TrayIcon? _icon;

  /// 装不上时的可读原因（成功时为 null）。
  String? installError;

  /// 菜单动作（由 main 接线）。
  Future<void> Function()? onShowBall;
  Future<void> Function()? onOpenConfig;
  Future<void> Function()? onQuit;

  bool get installed => _icon != null;

  /// 装上托盘图标与菜单；幂等。
  Future<bool> install() async {
    if (_icon != null) return true;
    try {
      final TrayIcon? icon = TrayIcon.create();
      if (icon == null) return _fail('托盘图标创建失败');
      final Image? image = ImageAsset.fromAsset(trayIconAsset);
      if (image == null) {
        icon.dispose();
        return _fail('托盘图标资源不可读（$trayIconAsset）');
      }
      icon.icon = image;
      icon.setTooltip('Tree 飞书远程控制');

      final Menu? menu = Menu.create();
      final MenuItem? showItem = MenuItem.createWithLabelAndType(
        menuShowBall,
        MenuItemType.normal,
      );
      final MenuItem? openItem = MenuItem.createWithLabelAndType(
        menuOpenConfig,
        MenuItemType.normal,
      );
      final MenuItem? quitItem = MenuItem.createWithLabelAndType(
        menuQuit,
        MenuItemType.normal,
      );
      if (menu == null || showItem == null || openItem == null ||
          quitItem == null) {
        icon.dispose();
        return _fail('托盘菜单创建失败');
      }
      showItem.addListener((MenuEvent event) {
        if (event is MenuItemClickedEvent) unawaited(onShowBall?.call());
      });
      openItem.addListener((MenuEvent event) {
        if (event is MenuItemClickedEvent) unawaited(onOpenConfig?.call());
      });
      quitItem.addListener((MenuEvent event) {
        if (event is MenuItemClickedEvent) unawaited(onQuit?.call());
      });
      menu.addItem(showItem);
      menu.addItem(openItem);
      menu.addSeparator();
      menu.addItem(quitItem);
      icon.setContextMenu(menu);
      icon.setContextMenuTrigger(ContextMenuTrigger.rightClicked);
      // 左键 / 双击：直接把配置窗叫出来（球的入口不唯一）。
      icon.addListener((TrayIconEvent event) {
        if (event is TrayIconClickedEvent ||
            event is TrayIconDoubleClickedEvent) {
          unawaited(onOpenConfig?.call());
        }
      });
      if (!icon.setVisible(true)) {
        icon.dispose();
        return _fail('托盘图标显示失败（该桌面环境可能不支持托盘）');
      }
      _icon = icon;
      installError = null;
      return true;
    } catch (error) {
      return _fail('$error');
    }
  }

  bool _fail(String reason) {
    installError = reason;
    debugPrint('[Tray] $reason');
    return false;
  }

  Future<void> destroy() async {
    _icon?.dispose();
    _icon = null;
  }
}
