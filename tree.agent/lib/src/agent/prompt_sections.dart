/// 系统提示词的**代码生成段**（七段结构，用户 2026-12-12 拍板 P5/P6）。
///
/// 分工（`docs/architecture.md` §8.1）：
///
/// | 段 | 归属 | 为什么 |
/// | --- | --- | --- |
/// | ① 身份 | 代码 [roleSection]（在 `workspace_prompt.dart`） | 每人不同（名字 / id / role） |
/// | ② 脚手架介绍 | 代码 [kScaffoldSection] | 事实描述，改了要随代码走 |
/// | ③ 安全规则 | **用户数据**（前槽） | 用户可能按自己的合规要求收紧 |
/// | ④ 环境信息 | 代码 [environmentSectionFor] | **动态**（本机/SSH、工作目录、数据根） |
/// | ⑤ 指南 | **用户数据**（后槽） | 工作习惯，用户最该自己定 |
/// | ⑥ 回复格式 | **用户数据**（后槽） | 同上 |
/// | ⑦ 术语约定 | **用户数据**（后槽） | 同上 |
///
/// **确定性硬要求**（`known-issues` #8）：本文件产出的文本**不含时间戳、不含随机
/// 顺序**，同一输入必须逐字相同——否则每轮都断前缀缓存。环境信息按**固定键序**写。
library;

import 'dart:io';

import 'package:path/path.dart' as p;

import '../settings/ssh_config.dart';
import '../store/records.dart';
import '../team/team_workspace.dart';
import 'workspace_prompt.dart' show teamWorkspaceProvider;

/// ② 脚手架介绍（**不含** UI 渲染语法：那段由 UI 插件申报，见 `uiSyntaxProvider`）。
///
/// 与 [kSystemArchitectureSection] 分开：那一段讲"你是什么、消息怎么流"，
/// 这一段讲"你按什么顺序干活"——两件事，混在一起会让模型把流程当架构事实。
///
/// **路径语义不写在这里**：`.self/` 与 `.tree/<agent>/.self/` 的区别、活动日志在
/// 工作空间而不是数据根，都属于"这个环境长什么样"，归 [environmentSectionFor]
/// 与 `workspacePromptSuffix`。放在"怎么干活"里会被当成操作规范读，反而记不住。
const String kScaffoldSection = '''
## 怎么干活（脚手架给你的约定）

你在一套"先对齐、再动手"的流程里工作，不是因为流程好看，是因为**跳过对齐的返工
代价远高于问一句**：

1. **先对齐**：用一两句把任务复述成「目标 + 范围（做什么 / 不做什么）+ 验收标准」。
   验收标准要能被**执行或观察到**（跑什么命令、看什么输出），不允许"先探索一下再说"。
2. **再拆解**：多步骤任务先 `set_todo_list` 拆开，之后每完成一项立刻 update——
   待办是给用户看的进度契约，不是收尾时补写的总结。
3. **取证优先**：任何结论都要能指回证据（读到的文件行、命令输出、测试结果）。
   **关于自己/本系统/队友的"能力与权限"同样算结论**——"我没有这个工具""它不会
   自动通知我"这类话，先看本轮工具表、配置与代码再开口。
4. **改完就验**：改了文件就跑相关测试/analyze；不能跑的要说明为什么不能跑。
5. **范围克制**：只做被要求的事。发现额外问题**先告知，不擅自改**；确需扩大范围
   先说清理由。
''';

/// ④ 环境信息（**动态**，每 agent 不同）。
///
/// 值全部来自配置与进程环境，键序固定（[environmentFacts] 的固定顺序），
/// **不含时间戳**——`known-issues` #8：字节一变就断前缀缓存。
String environmentSectionFor(CoreAgent agent) {
  final Map<String, String> facts = environmentFacts(agent);
  if (facts.isEmpty) return '';
  final StringBuffer out = StringBuffer('## 环境信息');
  for (final MapEntry<String, String> e in facts.entries) {
    out.write('\n- **${e.key}**：${e.value}');
  }
  return out.toString();
}

/// 环境事实表（**固定键序**，值都已脱敏/归一）。
///
/// 抽成表是为了让测试能直接断言"同输入同表"（确定性），不必去比整段文本。
Map<String, String> environmentFacts(CoreAgent agent) {
  final Map<String, String> facts = <String, String>{};

  // ① 运行平台与 shell：命令工具怎么写（`/` 还是 `\\`、有没有 `&&`）取决于它。
  final String os = Platform.operatingSystem;
  facts['平台'] = switch (os) {
    'windows' => 'Windows（路径分隔符 `\\`，shell 为 PowerShell）',
    'macos' => 'macOS（POSIX shell）',
    _ => 'Linux（POSIX shell）',
  };

  // ② 模式：本机还是 SSH 远端。这是**最容易搞错**的一项——搞错了整轮命令都白跑。
  final TeamWorkspace? shared = teamWorkspaceProvider?.call(agent);
  final SshConfig? ssh = agent.sshConfig ?? shared?.owner.sshConfig;
  if (ssh != null) {
    final String root = ssh.root.trim();
    facts['模式'] = 'SSH 远端（登录用户 `${ssh.username}`）'
        '${root.isEmpty ? '' : '，工作根 `$root`'}';
  } else {
    facts['模式'] = '本机';
  }

  // ③ 工作空间根（与 `workspacePromptSuffix` 同口径：团队共享时取 TOP 那一份）。
  final String dir = (shared?.configuredDir ?? agent.workspaceDir).trim();
  final String ownerId = shared?.owner.id ?? agent.id;
  facts['工作空间根'] =
      dir.isEmpty ? '本机默认 `workspaces/$ownerId`（数据根之下）' : '`$dir`';

  // ④ 数据根：会话库、账本、配置、**全局提示词**都在它下面。
  //
  // 取法与环境变量同源（`TREE_HOME` 优先），**不做 IO**：这段是同步拼装的一环，
  // 读盘会把它拖成异步（`systemPromptWithWorkspace` 有同步契约）。
  final String dataRoot = _dataRootHint();
  if (dataRoot.isNotEmpty) facts['数据根'] = '`$dataRoot`';

  return facts;
}

/// 数据根的**提示值**（`TREE_HOME` → `%APPDATA%\Tree` / `~/.tree`）。
///
/// 只用于提示词里那句"东西在哪"，不参与任何路径解析——真解析仍以核心为准。
/// 拿不到就返回空串（该行不出现，字节更短但确定性不变）。
String _dataRootHint() {
  final String home = (Platform.environment['TREE_HOME'] ?? '').trim();
  if (home.isNotEmpty) return home;
  final String appData = (Platform.environment['APPDATA'] ?? '').trim();
  if (appData.isNotEmpty) return p.join(appData, 'Tree');
  final String userHome =
      (Platform.environment['HOME'] ?? Platform.environment['USERPROFILE'] ?? '')
          .trim();
  if (userHome.isNotEmpty) return p.join(userHome, '.tree');
  return '';
}
