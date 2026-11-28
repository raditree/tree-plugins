import 'package:flutter/foundation.dart';

import '../io/config_store.dart';
import '../io/core_api.dart';
import '../io/core_ws.dart';
import '../io/sidecar_client.dart';
import '../remote/chat_bindings.dart';
import '../remote/remote_service.dart';

/// 配置窗共享的应用状态（配置 + 核心连接 + 本插件身份 + 飞书控制面）。
class AppState extends ChangeNotifier {
  AppState({
    required this.store,
    required this.api,
    required this.ws,
    required this.config,
    required this.selfPluginId,
  });

  final ConfigStore store;
  final CoreApi api;
  final CoreWs ws;

  /// 本插件 id（停用自身时要做二次确认）。
  final String selfPluginId;

  FeishuConfig config;

  /// sidecar / 控制面 / 会话绑定（main 里创建后回填；页面按需判空）。
  SidecarClient? sidecar;
  RemoteService? remote;
  ChatBindingStore? bindings;

  /// 最近一次保存失败的原因（'' = 正常）。
  String saveError = '';

  /// 启动期「上屏自检」的记录（'' = 一切正常）。
  ///
  /// 现场排障用：如果窗口起来时没能显示/置顶，插件会自己补一次并把原因记在这里，
  /// 配置窗「连接」页会把它显示出来 —— 用户截个图就能说清是哪一种。
  String bootNote = '';

  void noteBoot(String text) {
    bootNote = text;
    notifyListeners();
  }

  /// 最近一次飞书连接错误（'' = 正常）。
  String feishuError = '';

  /// 飞书长连接态（透传 sidecar：`idle` / `connecting` / `online` …）；空 = 未知。
  ///
  /// 标题栏的状态胶囊读它；sidecar 变化时 main 已经把 `ping()` 接到这里。
  String get feishuState => sidecar?.feishuState ?? '';

  /// 正在保存并连接（界面禁用按钮）。
  bool connectBusy = false;

  /// 通知页面重绘（main 把 sidecar 的变更转接到这里）。
  void ping() => notifyListeners();

  /// 当前配置并落盘；凭据变化时顺手重连一次。
  Future<void> update(FeishuConfig next) async {
    final bool credentialsChanged =
        next.appId != config.appId || next.appSecret != config.appSecret;
    config = next;
    notifyListeners();
    await store.save(next);
    saveError = store.lastError;
    notifyListeners();
    if (credentialsChanged) await applyCredentials();
  }

  /// 用当前配置连接飞书（凭据为空则清空错误直接返回）。
  Future<void> applyCredentials() async {
    final SidecarClient? client = sidecar;
    if (client == null) return;
    if (config.appId.isEmpty || config.appSecret.isEmpty) {
      feishuError = '';
      notifyListeners();
      return;
    }
    connectBusy = true;
    feishuError = '';
    notifyListeners();
    try {
      await client.connect(config.appId, config.appSecret);
    } catch (error) {
      feishuError = '$error';
    } finally {
      connectBusy = false;
      notifyListeners();
    }
  }

  /// 保存凭据并立即连接（连接页「保存并连接」）。
  Future<void> saveAndConnect(String appId, String appSecret) async {
    final bool changed =
        appId != config.appId || appSecret != config.appSecret;
    await update(config.copyWith(appId: appId, appSecret: appSecret));
    // update 里凭据变化已经连过一次；没变化时这里补一次（用户点的是"连接"）。
    if (!changed) await applyCredentials();
  }

  /// 重新读会话绑定（绑定 / 解绑后刷新安全页）。
  void reloadBindings() {
    bindings?.load();
    notifyListeners();
  }
}

