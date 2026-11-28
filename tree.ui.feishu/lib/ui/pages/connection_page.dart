import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../../io/config_store.dart';
import '../../io/sidecar_client.dart';
import '../app_state.dart';
import '../widgets.dart';

/// 连接页：飞书自建应用接入（扫码一键注册 / 手动填凭据）。
class ConnectionPage extends StatefulWidget {
  const ConnectionPage({super.key, required this.state});

  final AppState state;

  @override
  State<ConnectionPage> createState() => _ConnectionPageState();
}

class _ConnectionPageState extends State<ConnectionPage> {
  late final TextEditingController _appId;
  late final TextEditingController _appSecret;

  String _qrUrl = '';
  String _registerStatus = '';
  String _registerError = '';
  bool _registering = false;

  AppState get _state => widget.state;

  @override
  void initState() {
    super.initState();
    final FeishuConfig config = _state.config;
    _appId = TextEditingController(text: config.appId);
    _appSecret = TextEditingController(text: config.appSecret);
    final SidecarClient? sidecar = _state.sidecar;
    sidecar?.onRegisterQr = (String url, int expireIn) {
      if (!mounted) return;
      setState(() {
        _qrUrl = url;
        _registerError = '';
        _registerStatus = '请用飞书扫码或打开链接，${expireIn ~/ 60} 分钟内有效';
      });
    };
    sidecar?.onRegisterStatus = (String status, int interval) {
      if (!mounted) return;
      setState(() => _registerStatus = status == 'slow_down' ? '轮询降速中…' : '等待扫码确认…');
    };
    sidecar?.onRegisterDone = (String clientId, String secret, String openId) {
      if (!mounted) return;
      _appId.text = clientId;
      _appSecret.text = secret;
      setState(() {
        _registering = false;
        _qrUrl = '';
        _registerStatus = '注册成功，正在连接…';
        _registerError = '';
      });
      unawaited(_state.saveAndConnect(clientId, secret));
    };
    sidecar?.onRegisterError = (String code, String message) {
      if (!mounted) return;
      setState(() {
        _registering = false;
        _registerError = message.isEmpty ? code : message;
        _registerStatus = '';
      });
    };
  }

  @override
  void dispose() {
    final SidecarClient? sidecar = _state.sidecar;
    sidecar?.onRegisterQr = null;
    sidecar?.onRegisterStatus = null;
    sidecar?.onRegisterDone = null;
    sidecar?.onRegisterError = null;
    _appId.dispose();
    _appSecret.dispose();
    super.dispose();
  }

  Future<void> _startRegister() async {
    final SidecarClient? sidecar = _state.sidecar;
    if (sidecar == null) return;
    setState(() {
      _registering = true;
      _qrUrl = '';
      _registerError = '';
      _registerStatus = '正在向飞书申请注册链接…';
    });
    try {
      await sidecar.registerStart();
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _registering = false;
        _registerError = '$error';
      });
    }
  }

  Future<void> _cancelRegister() async {
    await _state.sidecar?.registerStop();
    if (!mounted) return;
    setState(() {
      _registering = false;
      _qrUrl = '';
      _registerStatus = '';
    });
  }

  Future<void> _saveAndConnect() async {
    await _state.saveAndConnect(_appId.text.trim(), _appSecret.text.trim());
  }

  Future<void> _saveOnly() async {
    await _state.update(
      _state.config.copyWith(
        appId: _appId.text.trim(),
        appSecret: _appSecret.text.trim(),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return PagePadding(
      child: ListView(
        children: <Widget>[
          const SectionTitle('TREE 核心'),
          ListenableBuilder(
            listenable: _state.ws,
            builder: (BuildContext context, _) {
              final bool isConnected = _state.ws.connected;
              return InfoCard(
                child: Row(
                  children: <Widget>[
                    Icon(
                      isConnected ? Icons.link : Icons.link_off,
                      size: 18,
                      color: isConnected
                          ? Colors.green.shade600
                          : theme.colorScheme.error,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        isConnected ? '已连接 TREE 核心' : '未连接 TREE 核心',
                      ),
                    ),
                  ],
                ),
              );
            },
          ),
          // 启动期"上屏自愈"记录（正常情况下不会出现）：让用户一句话说清是哪种
          // —— 窗口可见=False 说明是被隐藏掉了，置顶=False 说明被别的窗口盖住。
          if (_state.bootNote.isNotEmpty)
            InfoCard(
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Icon(
                    Icons.info_outline,
                    size: 18,
                    color: theme.colorScheme.outline,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      '上屏自检：${_state.bootNote}',
                      style: theme.textTheme.bodySmall,
                    ),
                  ),
                ],
              ),
            ),
          const SizedBox(height: 20),
          const SectionTitle('飞书应用'),
          _FeishuStatusCard(state: _state),
          const SizedBox(height: 12),
          if (_registering || _qrUrl.isNotEmpty)
            InfoCard(
              child: Column(
                children: <Widget>[
                  if (_qrUrl.isNotEmpty)
                    Container(
                      padding: const EdgeInsets.all(8),
                      decoration: BoxDecoration(
                        color: Colors.white,
                        borderRadius: BorderRadius.circular(8),
                      ),
                      child: QrImageView(
                        data: _qrUrl,
                        version: QrVersions.auto,
                        size: 168,
                      ),
                    ),
                  const SizedBox(height: 8),
                  SelectableText(
                    _registerStatus.isEmpty ? '等待飞书返回二维码…' : _registerStatus,
                    style: theme.textTheme.bodySmall,
                    textAlign: TextAlign.center,
                  ),
                  if (_qrUrl.isNotEmpty) ...<Widget>[
                    const SizedBox(height: 8),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: <Widget>[
                        TextButton.icon(
                          onPressed: () async {
                            await Clipboard.setData(
                              ClipboardData(text: _qrUrl),
                            );
                          },
                          icon: const Icon(Icons.copy, size: 16),
                          label: const Text('复制链接'),
                        ),
                        const SizedBox(width: 8),
                        TextButton(
                          onPressed: _cancelRegister,
                          child: const Text('取消'),
                        ),
                      ],
                    ),
                  ],
                ],
              ),
            ),
          if (_registerError.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Text(
                _registerError,
                style: TextStyle(color: theme.colorScheme.error),
              ),
            ),
          OutlinedButton.icon(
            onPressed: _registering ? null : _startRegister,
            icon: const Icon(Icons.qr_code_2, size: 18),
            label: Text(_registering ? '等待扫码…' : '扫码注册飞书应用（推荐）'),
          ),
          const SizedBox(height: 16),
          const Divider(),
          const SizedBox(height: 8),
          TextField(
            controller: _appId,
            decoration: const InputDecoration(
              labelText: 'App ID',
              hintText: 'cli_xxx（扫码注册会自动填入）',
              border: OutlineInputBorder(),
              isDense: true,
            ),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _appSecret,
            obscureText: true,
            decoration: const InputDecoration(
              labelText: 'App Secret',
              hintText: '仅保存在本机 config.json',
              border: OutlineInputBorder(),
              isDense: true,
            ),
          ),
          const SizedBox(height: 12),
          Row(
            children: <Widget>[
              Expanded(
                child: FilledButton(
                  onPressed: _state.connectBusy ? null : _saveAndConnect,
                  child: Text(_state.connectBusy ? '连接中…' : '保存并连接'),
                ),
              ),
              const SizedBox(width: 8),
              OutlinedButton(
                onPressed: _state.connectBusy ? null : _saveOnly,
                child: const Text('仅保存'),
              ),
              const SizedBox(width: 8),
              TextButton(
                onPressed: () async {
                  await _state.sidecar?.disconnect();
                },
                child: const Text('断开'),
              ),
            ],
          ),
          const SizedBox(height: 12),
          const HintText(
            '凭据只留在本机数据根下的 config.json，不写入插件清单、不上传。\n'
            '扫码注册基于飞书 OAuth 2.0 Device Authorization Grant（RFC 8628），'
            '等价于在开放平台手动建应用并开通机器人能力。',
          ),
        ],
      ),
    );
  }
}

/// 飞书连接状态卡（sidecar 进程 + 长连接）。
class _FeishuStatusCard extends StatelessWidget {
  const _FeishuStatusCard({required this.state});

  final AppState state;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final SidecarClient? sidecar = state.sidecar;
    final String process = switch (sidecar?.processState) {
      SidecarProcessState.ready => '运行中',
      SidecarProcessState.starting => '启动中',
      SidecarProcessState.error => '异常',
      _ => '未启动',
    };
    final String feishu = switch (sidecar?.feishuState) {
      'online' => '已连接',
      'connecting' => '连接中',
      'error' => '连接失败',
      _ => '未连接',
    };
    final bool online = sidecar?.online == true;
    final String detail = (state.feishuError.isNotEmpty)
        ? state.feishuError
        : (sidecar?.feishuDetail ?? '');
    return InfoCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              Icon(
                online ? Icons.cloud_done : Icons.cloud_off,
                size: 18,
                color: online
                    ? Colors.green.shade600
                    : theme.colorScheme.outline,
              ),
              const SizedBox(width: 8),
              Expanded(child: Text('飞书：$feishu（sidecar $process）')),
            ],
          ),
          if (detail.trim().isNotEmpty) ...<Widget>[
            const SizedBox(height: 6),
            Text(
              detail,
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.error,
              ),
            ),
          ],
        ],
      ),
    );
  }
}

