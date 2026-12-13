// 设置页「Agent」分类里的**全局系统提示词**编辑卡片（用户 2026-12-12 拍板 P5/P6/Q1）。
//
// 为什么是全局一份：内置系统提示词从"每 agent 一份的工作空间文件"改成**用户数据**，
// 落在 `<数据根>/config/system_prompt.md`，所有 agent 共用；每 agent 的追加仍在
// 「agent 配置 → 系统提示词」（那个入口不动，所以这里只做全局那份）。
//
// 为什么分成**两个编辑区**：提示词里有一段是**动态环境信息**（本机/SSH、工作空间根、
// 数据根），它不能塞进用户编辑的静态文本，但必须排在"安全规则"与"指南"之间。所以
// 文件被一个标记（`<!-- tree:env -->`）切成前后两槽，环境段由 agent 在中间现生成。
//
// 这一层只做"读 / 编辑 / 保存 / 重置"，所有文件落盘逻辑都在 tree.agent 插件里
// （`GET/POST/DELETE /api/settings/system-prompt`）——UI 不碰数据根的路径解析规则。
import 'package:flutter/material.dart';

import '../../io/api_service.dart';

/// 全局系统提示词卡片。
///
/// 自取数据（进页面时 GET 一次），保存与重置各自 POST / DELETE；成功后把响应里的
/// 备份路径显示出来（`.bak.<n>`），让用户知道"旧版本还在"。
class GlobalPromptCard extends StatefulWidget {
  const GlobalPromptCard({super.key, this.api});

  /// 测试注入点：默认走 [ApiService]。
  final GlobalPromptApi? api;

  @override
  State<GlobalPromptCard> createState() => _GlobalPromptCardState();
}

/// 这几个 HTTP 调用的最小接口（测试用假实现替换，不必起真服务器）。
abstract class GlobalPromptApi {
  Future<GlobalPromptSnapshot> load();
  Future<GlobalPromptSaveResult> save({
    required String front,
    required String rear,
  });
  Future<GlobalPromptSaveResult> reset();
}

/// 一次读取的结果。
class GlobalPromptSnapshot {
  const GlobalPromptSnapshot({
    required this.front,
    required this.rear,
    required this.path,
    required this.exists,
    required this.isDefault,
    required this.split,
  });

  final String front;
  final String rear;
  final String path;
  final bool exists;
  final bool isDefault;

  /// 文件里有 `<!-- tree:env -->` 标记 = true。
  /// 没有标记时环境段会退到最前（可读降级），界面上要说一句。
  final bool split;

  static GlobalPromptSnapshot fromJson(Map<String, dynamic> json) =>
      GlobalPromptSnapshot(
        front: '${json['front'] ?? ''}',
        rear: '${json['rear'] ?? ''}',
        path: '${json['path'] ?? ''}',
        exists: json['exists'] == true,
        isDefault: json['is_default'] == true,
        split: json['split'] == true,
      );
}

/// 保存 / 重置的结果（备份路径是给人看的）。
class GlobalPromptSaveResult {
  const GlobalPromptSaveResult({required this.ok, this.path = '', this.backup = '', this.error = ''});

  final bool ok;
  final String path;
  final String backup;
  final String error;

  static GlobalPromptSaveResult fromJson(Map<String, dynamic> json) =>
      GlobalPromptSaveResult(
        ok: json['success'] == true,
        path: '${json['path'] ?? ''}',
        backup: '${json['backup'] ?? ''}',
        error: '${json['error'] ?? ''}',
      );
}

class _GlobalPromptCardState extends State<GlobalPromptCard>
    implements GlobalPromptApi {
  late final GlobalPromptApi _api = widget.api ?? this;

  late final TextEditingController _front = TextEditingController();
  late final TextEditingController _rear = TextEditingController();

  bool _loading = true;
  bool _saving = false;
  String _error = '';
  String _notice = '';
  bool _split = true;
  String _path = '';

  @override
  void initState() {
    super.initState();
    _reload();
  }

  @override
  void dispose() {
    _front.dispose();
    _rear.dispose();
    super.dispose();
  }

  Future<void> _reload() async {
    setState(() {
      _loading = true;
      _error = '';
      _notice = '';
    });
    try {
      final GlobalPromptSnapshot snapshot = await _api.load();
      if (!mounted) return;
      setState(() {
        _front.text = snapshot.front;
        _rear.text = snapshot.rear;
        _split = snapshot.split;
        _path = snapshot.path;
        _loading = false;
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = '读取失败：$error';
      });
    }
  }

  Future<void> _save() async {
    setState(() {
      _saving = true;
      _error = '';
      _notice = '';
    });
    try {
      final GlobalPromptSaveResult r = await _api.save(
        front: _front.text,
        rear: _rear.text,
      );
      if (!mounted) return;
      setState(() {
        _saving = false;
        if (r.ok) {
          _notice = r.backup.isEmpty
              ? '已保存。'
              : '已保存（旧版本备份在 ${r.backup}）。';
        } else {
          _error = r.error.isEmpty ? '保存失败' : r.error;
        }
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        _error = '保存失败：$error';
      });
    }
  }

  Future<void> _reset() async {
    // 重置是**破坏性**的（覆盖用户手写内容），但旧内容会先备份成 .bak.<n>。
    final bool? ok = await showDialog<bool>(
      context: context,
      builder: (BuildContext ctx) => AlertDialog(
        title: const Text('重置为出厂内容？'),
        content: const Text(
          '当前内容会先备份成 `.bak.<n>`，再写回出厂默认。\n'
          '这份提示词是所有 agent 共用的，重置会影响全部会话的下一次快照重建。',
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('重置'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    setState(() {
      _saving = true;
      _error = '';
      _notice = '';
    });
    try {
      final GlobalPromptSaveResult r = await _api.reset();
      if (!mounted) return;
      setState(() {
        _saving = false;
        _notice = r.backup.isEmpty
            ? '已重置为出厂内容。'
            : '已重置（旧版本备份在 ${r.backup}）。';
      });
      await _reload();
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        _error = '重置失败：$error';
      });
    }
  }

  // ── GlobalPromptApi（默认实现：走真接口）──────────────────────────────
  @override
  Future<GlobalPromptSnapshot> load() async =>
      GlobalPromptSnapshot.fromJson(await ApiService.getSystemPrompt());

  @override
  Future<GlobalPromptSaveResult> save({
    required String front,
    required String rear,
  }) async => GlobalPromptSaveResult.fromJson(
    await ApiService.saveSystemPrompt(front: front, rear: rear),
  );

  @override
  Future<GlobalPromptSaveResult> reset() async =>
      GlobalPromptSaveResult.fromJson(await ApiService.resetSystemPrompt());

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    if (_loading) {
      return const Padding(
        padding: EdgeInsets.symmetric(vertical: 24),
        child: Center(child: CircularProgressIndicator()),
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Text(
          '这段文字进**每一个** agent 的系统提示词（所有 agent 共用一份）。'
          '中间那段环境信息（本机/远端、工作空间根、数据根）由程序按当前 agent 现算，'
          '不在这里编辑——所以它被分成前后两块。',
          style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant, height: 1.5),
        ),
        if (!_split)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Text(
              '当前文件里没有分隔标记，环境信息会排在整份内容之后。'
              '想让它插在中间，在希望它出现的位置单独写一行 `<!-- tree:env -->`。',
              style: TextStyle(fontSize: 12, color: cs.tertiary, height: 1.5),
            ),
          ),
        const SizedBox(height: 14),
        _labeled(
          cs,
          '前槽（脚手架之后、环境信息之前）',
          '放「安全规则」这类：模型先知道边界，再看自己这台机器的环境。',
        ),
        const SizedBox(height: 6),
        _editor(cs, _front, '例如：## 安全与边界护栏 …'),
        const SizedBox(height: 16),
        _labeled(
          cs,
          '后槽（环境信息之后）',
          '放「指南 / 回复格式 / 术语约定」这类：模型知道环境之后，再知道怎么干活、怎么说话。',
        ),
        const SizedBox(height: 6),
        _editor(cs, _rear, '例如：## 回复格式 …'),
        const SizedBox(height: 14),
        if (_error.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Text(_error, style: TextStyle(fontSize: 12, color: cs.error)),
          ),
        if (_notice.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Text(
              _notice,
              style: TextStyle(fontSize: 12, color: cs.primary),
            ),
          ),
        Row(
          children: <Widget>[
            FilledButton(
              onPressed: _saving ? null : _save,
              child: _saving
                  ? const SizedBox(
                      width: 14,
                      height: 14,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Text('保存'),
            ),
            const SizedBox(width: 8),
            TextButton(
              onPressed: _saving ? null : _reset,
              child: const Text('重置为出厂'),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Text(
                _path.isEmpty ? '' : _path,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant),
              ),
            ),
          ],
        ),
        const SizedBox(height: 8),
        Text(
          '改完不会让正在跑的会话立刻换字节：系统提示词在**快照重建**时才生效'
          '（新会话 / 压缩之后）。这是有意的——中途换字节会让整条前缀缓存作废。',
          style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant, height: 1.5),
        ),
      ],
    );
  }

  Widget _labeled(ColorScheme cs, String title, String hint) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: <Widget>[
      Text(
        title,
        style: TextStyle(
          fontSize: 13,
          fontWeight: FontWeight.w600,
          color: cs.onSurface,
        ),
      ),
      const SizedBox(height: 2),
      Text(
        hint,
        style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant, height: 1.4),
      ),
    ],
  );

  Widget _editor(
    ColorScheme cs,
    TextEditingController controller,
    String hint,
  ) => TextField(
    controller: controller,
    minLines: 6,
    maxLines: 16,
    style: const TextStyle(fontSize: 12, height: 1.5),
    decoration: InputDecoration(
      hintText: hint,
      hintStyle: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
      border: OutlineInputBorder(borderRadius: BorderRadius.circular(8)),
      isDense: true,
      contentPadding: const EdgeInsets.all(12),
    ),
  );
}
