/// 全局系统提示词：**用户数据**，落在数据根，不再放 `.tree/<agent>/.self/`。
///
/// 用户 2026-12-12 拍板（P5 / P6 / Q1 / Q2）：
/// - 不再往工作空间播种（种子只影响新工作空间，老工作空间那份是用户文件，
///   改了也不生效——`known-issues` #5 就是这条带来的）；
/// - 内置提示词改为**用户数据**、在设置页编辑；
/// - **不放在 `.tree/`**（那是 agent 私有状态，卸载 agent 就没了，也不该手改）；
/// - 两层：全局一份（所有 agent 共用，本文件）+ 每 agent 追加（`agents/<id>.yaml`
///   的 `system_prompt`，现状不动）。
///
/// 位置：`<数据根>/config/system_prompt.md`。
///
/// **前后槽**：全局文件里有两块内容，中间由 [kEnvMarker] 切分——
///
/// ```
/// 前槽（②脚手架介绍 / ③安全规则：给模型的"环境与世界"认知）
/// <!-- tree:env -->
/// ← 环境信息（代码生成，插在这里）
/// 后槽（⑤指南 / ⑥回复格式 / ⑦术语约定）
/// ```
///
/// 为什么拆两槽：环境信息是**动态的**（每 agent 不同：本机 / SSH、工作空间根、
/// 数据根），不能塞进用户编辑的静态文本，但又必须排在"安全规则"与"指南"之间。
/// 用户删掉标记时整份当前槽（环境段退到最前）——可读的降级，不报错。
library;

import 'dart:io';

import 'package:path/path.dart' as p;

/// 前后槽的分隔标记。
///
/// 用 HTML 注释：Markdown 渲染器会把它当注释（`stripHtmlComments` 也认这种形状），
/// 用户手写时一眼能看出"这是给程序看的边界"。
const String kEnvMarker = '<!-- tree:env -->';

/// 数据根里那份全局提示词的绝对路径。
String globalPromptPath(String dataRoot) =>
    p.join(dataRoot, 'config', 'system_prompt.md');

/// 把一份全局提示词文本切成前后槽。
///
/// 返回的 `rear` 为空串表示"没有后槽"（文件里没有标记）——此时环境段插在最前
/// （降级：至少不让环境信息丢）。
({String front, String rear, bool split}) splitGlobalPrompt(String text) {
  final int at = text.indexOf(kEnvMarker);
  if (at < 0) {
    return (front: text.trim(), rear: '', split: false);
  }
  return (
    front: text.substring(0, at).trim(),
    rear: text.substring(at + kEnvMarker.length).trim(),
    split: true,
  );
}

/// 把前后槽拼回一份文件文本（写盘 / 重置出厂时用）。
String joinGlobalPrompt(String front, String rear) {
  final String f = front.trim();
  final String r = rear.trim();
  if (r.isEmpty) return f.isEmpty ? '' : '$f\n';
  if (f.isEmpty) return '$kEnvMarker\n$r\n';
  return '$f\n\n$kEnvMarker\n\n$r\n';
}

/// 读一份全局提示词（IO）。
///
/// 文件不存在 / 读失败 ⇒ null（**不**自动创建：调用方决定要不要写出厂默认，
/// 因为"缺失"与"用户清空了"是两件事）。
Future<String?> readGlobalPrompt(String dataRoot) async {
  final String root = dataRoot.trim();
  if (root.isEmpty) return null;
  try {
    final File file = File(globalPromptPath(root));
    if (!await file.exists()) return null;
    return await file.readAsString();
  } catch (_) {
    return null;
  }
}

/// 写一份全局提示词（原子写：同目录临时文件 + rename）。
///
/// 为什么原子：这份文件是**唯一**真源，写到一半崩掉就等于把用户的提示词弄丢。
Future<void> writeGlobalPrompt(String dataRoot, String text) async {
  final String root = dataRoot.trim();
  if (root.isEmpty) return;
  final File file = File(globalPromptPath(root));
  await file.parent.create(recursive: true);
  final File temp = File('${file.path}.tmp');
  await temp.writeAsString(text, flush: true);
  await temp.rename(file.path);
}

/// 备份文件路径（`.bak.<n>`），与 `PromptStore` 的惯例一致。
String globalPromptBackupPath(String dataRoot, int index) =>
    '${globalPromptPath(dataRoot)}.bak.$index';

/// 下一个可用的备份序号（扫描同目录 `system_prompt.md.bak.<n>`）。
Future<int> nextBackupIndex(String dataRoot) async {
  final String root = dataRoot.trim();
  if (root.isEmpty) return 1;
  try {
    final Directory dir = Directory(p.join(root, 'config'));
    if (!await dir.exists()) return 1;
    final String fileName = p.basename(globalPromptPath(root));
    final String prefix = '$fileName.bak.';
    int max = 0;
    await for (final FileSystemEntity entity in dir.list()) {
      final String name = p.basename(entity.path);
      if (!name.startsWith(prefix)) continue;
      final int? index = int.tryParse(name.substring(prefix.length));
      if (index != null && index > max) max = index;
    }
    return max + 1;
  } catch (_) {
    return 1;
  }
}

/// 旧位置的文件路径（迁移用）：`<工作空间>/.tree/<agent_id>/.self/system_prompt.md`。
///
/// 这里不引 `private_paths.dart`：那个模块属于 agent 私有目录布局，本文件只管
/// "数据根里的全局那一份"，迁移时由调用方把两个路径都算好传进来。
String legacyPromptPath(String privateSelfDir) => '$privateSelfDir/system_prompt.md';

/// 一条迁移结果（写日志与测试断言用）。
class PromptMigration {
  const PromptMigration({
    required this.agentId,
    required this.source,
    required this.migrated,
    this.backup = '',
    this.reason = '',
  });

  final String agentId;

  /// 旧文件路径。
  final String source;

  /// 内容被采用为新的全局提示词。
  final bool migrated;

  /// 旧文件留的备份路径（空 = 没动过它）。
  final String backup;

  /// 没迁移的原因（`migrated=false` 时有值）。
  final String reason;

  @override
  String toString() => migrated
      ? '已迁移 $agentId（$source → 全局；旧文件备份 $backup）'
      : '未迁移 $agentId（$reason）';
}
