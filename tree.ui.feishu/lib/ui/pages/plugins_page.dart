import 'dart:io';

import 'package:flutter/material.dart';

import '../../io/core_api.dart';
import '../app_state.dart';
import '../widgets.dart';

/// 插件管理页：**只**管理 UI 类插件的启用 / 停用。
///
/// 悬浮球声明了 `plugin.manage`，核心因此不再自动打开默认引导窗口；这里承担
/// 最小管理面，并提供"打开引导页"的逃生口（`POST /api/bootstrap/ticket` + 浏览器）。
class PluginsPage extends StatefulWidget {
  const PluginsPage({super.key, required this.state});

  final AppState state;

  @override
  State<PluginsPage> createState() => _PluginsPageState();
}

class _PluginsPageState extends State<PluginsPage> {
  List<UiPluginEntry> _entries = const <UiPluginEntry>[];
  final Set<String> _busy = <String>{};
  bool _loading = false;
  String _error = '';

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = '';
    });
    try {
      final List<UiPluginEntry> entries = await widget.state.api.uiPlugins();
      if (!mounted) return;
      setState(() {
        _entries = entries;
        _loading = false;
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _error = '$error';
        _loading = false;
      });
    }
  }

  Future<void> _toggle(UiPluginEntry entry, bool enabled) async {
    if (entry.id == widget.state.selfPluginId && !enabled) {
      final bool? confirmed = await showDialog<bool>(
        context: context,
        builder: (BuildContext context) => AlertDialog(
          title: const Text('停用飞书远程控制？'),
          content: const Text('停用后本悬浮球会被核心关闭，配置窗也会一起消失。\n'
              '要重新启用，需要先打开默认界面。'),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.of(context).pop(false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(context).pop(true),
              child: const Text('仍然停用'),
            ),
          ],
        ),
      );
      if (confirmed != true) return;
    }
    setState(() {
      _busy.add(entry.id);
    });
    try {
      await widget.state.api.setPluginEnabled(entry.id, enabled);
      await _load();
    } catch (error) {
      if (mounted) setState(() => _error = '$error');
    } finally {
      if (mounted) {
        setState(() {
          _busy.remove(entry.id);
        });
      }
    }
  }

  Future<void> _openBootstrap() async {
    try {
      final String url = await widget.state.api.bootstrapUrl();
      if (!Platform.isWindows) {
        throw const CoreApiException('当前平台不支持自动打开浏览器');
      }
      await Process.start('explorer.exe', <String>[url]);
    } catch (error) {
      if (mounted) setState(() => _error = '打开引导页失败：$error');
    }
  }

  @override
  Widget build(BuildContext context) {
    return PagePadding(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          SectionTitle(
            'UI 插件',
            trailing: IconButton(
              tooltip: '刷新',
              onPressed: _loading ? null : _load,
              icon: const Icon(Icons.refresh, size: 18),
            ),
          ),
          if (_loading) const LinearProgressIndicator(minHeight: 2),
          if (_error.isNotEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 8),
              child: Text(
                _error,
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
            ),
          Expanded(
            child: _entries.isEmpty && !_loading
                ? const Center(child: Text('没有可管理的 UI 插件'))
                : ListView.builder(
                    itemCount: _entries.length,
                    itemBuilder: (BuildContext context, int index) {
                      final UiPluginEntry entry = _entries[index];
                      final bool busy = _busy.contains(entry.id);
                      return SwitchListTile(
                        contentPadding: EdgeInsets.zero,
                        title: Row(
                          children: <Widget>[
                            Expanded(
                              child: Text(
                                entry.name,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                            if (entry.id == widget.state.selfPluginId)
                              Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 6,
                                  vertical: 1,
                                ),
                                decoration: BoxDecoration(
                                  color: Theme.of(
                                    context,
                                  ).colorScheme.secondaryContainer,
                                  borderRadius: BorderRadius.circular(4),
                                ),
                                child: const Text(
                                  '本插件',
                                  style: TextStyle(fontSize: 10),
                                ),
                              ),
                          ],
                        ),
                        subtitle: HintText(
                          '${entry.id}\n'
                          '${entry.running ? '运行中' : '未运行'}'
                          '${entry.health.isEmpty ? '' : ' · ${entry.health}'}',
                        ),
                        value: entry.enabled,
                        onChanged: busy
                            ? null
                            : (bool value) => _toggle(entry, value),
                      );
                    },
                  ),
          ),
          const Divider(height: 16),
          SizedBox(
            width: double.infinity,
            child: OutlinedButton.icon(
              onPressed: _openBootstrap,
              icon: const Icon(Icons.open_in_browser, size: 16),
              label: const Text('打开插件引导页'),
            ),
          ),
          const SizedBox(height: 8),
          const HintText('只列出 runtime = ui 的插件；headless 插件的启停请用默认界面。'),
        ],
      ),
    );
  }
}
