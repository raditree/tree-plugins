import 'dart:io';

import 'package:path/path.dart' as p;

/// 每个 agent 的**私有状态目录**（工作空间相对路径，`<agent>` 是 **agent id**）。
///
/// 为什么需要它：团队成员与 leader **共享同一个工作目录**（[TeamWorkspace]），但 `.self`
/// 装的都是"这个 agent 自己的东西"——系统提示词、规范文件、规范附带文档、超长工具结果的
/// 落点、活动日志、计划/侦察笔记……共享一个根就会互相覆盖（实测：成员的
/// `[start(成员)]/[done(成员)]` 与 leader 的条目混进同一个 `.self/activity.log`）。
/// 因此在共享根下按 agent 分栏：
///
/// ```
/// <共享工作目录>/
///   <项目文件…>            所有成员共用（leader 与成员看到同一份）
///   .input/<日期>/…        共享输入（附件上传落点）
///   .tree/<agent_id>/.self/   ← 本函数：这个 agent 的私有状态
/// ```
///
/// **这是唯一口径，也是模型看到的路径**（用户 2026-11-29）。工作空间根的 `.self/`
/// 是**已废弃的旧位置**（启动时由 [migrateLegacySelfDir] 搬走）。
///
/// **不做路径自动路由**（同上决定）：`read` / `write` / `edit` / `grep` / `terminal`
/// 一律按传入的相对路径原样落到工作空间根之下，**没有**任何"写 `.self/xxx` 就自动
/// 翻译成私有目录"的魔法。原因：terminal 没法参与这种翻译，两套语义同时存在只会让
/// 模型（和人）分不清"`.self/x` 到底指哪一个"。
String privateSelfDir(String agentId) => '.tree/$agentId/.self';

/// 一次性迁移：把旧的 `<工作空间>/.self` 搬到 `.tree/<agent_id>/.self`（幂等）。
///
/// 为什么需要：2026-10-02 起私有状态按 agent 分栏，旧工作空间的 `.self` 里可能装着
/// 用户改过的系统提示词、自定义规范、计划笔记（这些**只在本机**，丢了就找不回来）。
/// 只在**目标还不存在**时搬；搬不动（跨卷 / 占用）就记日志、不阻断启动。
///
/// 只应由"该工作空间的主人"（团队 TOP）调用：团队成员与 leader 共享目录，旧 `.self`
/// 不可能是成员留下的（成员以前有自己的目录，那份留在原地）。
void migrateLegacySelfDir({
  required String workspaceDir,
  required String agentId,
  void Function(String message)? log,
}) {
  final Directory legacy = Directory(p.join(workspaceDir, '.self'));
  final Directory target = Directory(
    p.join(workspaceDir, '.tree', agentId, '.self'),
  );
  if (!legacy.existsSync() || target.existsSync()) return;
  try {
    target.parent.createSync(recursive: true);
    legacy.renameSync(target.path);
    log?.call('私有状态已迁移到 ${privateSelfDir(agentId)}（$workspaceDir）');
  } catch (error) {
    log?.call('私有状态迁移失败（$workspaceDir）：$error');
  }
}
