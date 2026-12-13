import '../settings/global_prompt_file.dart';
import '../settings/ssh_config.dart';
import 'private_paths.dart';
import 'prompt_sections.dart';
import '../store/records.dart';
import '../team/team_workspace.dart';

/// Spec 索引提供者（M9 Q9）：返回**当前**索引文本（空串 = 不注入）；默认 null。
///
/// 为什么用可设置的 provider，而不是给 [systemPromptWithWorkspace] 加必填参数：
/// 系统提示词在**两处**被拼装——会话生成（ConversationService 的 _contextOf）与压缩
/// 估算（CompactionService.estimateContextTokens）——两处必须看到逐字一致的字符串，
/// 否则压缩阈值会失真。provider 让两处自动同口径，接线只要一行（核心启动处）：
/// `specIndexProvider = (agent) => specs.indexSnapshot(agent.id)`。
///
/// 每轮拼提示词都会重新调它（这里不做缓存），因此 `spec create` / `spec update`
/// 之后下一轮的索引就是新的。
String Function(CoreAgent agent)? specIndexProvider;

/// 团队工作目录提供者（[TeamWorkspace]：成员与团队 TOP 共享同一个工作目录）。
///
/// 接线理由与 [specIndexProvider] 完全相同（提示词在会话生成与压缩估算两处拼装，
/// 必须逐字一致），另外本文件是**纯函数**："一路向上找到 TOP" 需要查 store，这里拿不到。
/// 返回 null = 不接管（旧口径：用 agent 自己的 `workspace_dir`）。
/// **TOP 自身接不接线结果一致**（owner 就是它自己），因此接线不会改动既有 agent 的
/// 系统提示词字节（前缀缓存不受影响，见 known-issues #8）。
TeamWorkspace? Function(CoreAgent agent)? teamWorkspaceProvider;

/// 已选 Spec 全文提供者（Q9 ⑧ 章）：按 **agent + session** 现取本会话挂 hook 的
/// 规范全文；空串 = 不注入（没挂 / 快照还没热）。
///
/// 与 [specIndexProvider] 同一接线理由（提示词在会话生成与压缩估算两处拼装，
/// 必须逐字一致），只是多一个 session 维度：`selected_spec_ids` 是**会话级**的。
///
/// 没有它，`spec select` 就只是"把全文塞进这一轮的工具结果"：压缩一轮之后
/// 摘要里不会再有规范正文，也没有任何机制把它重新注入——参考实现靠的正是这一章。
String Function(CoreAgent agent, String sessionId)? selectedSpecsProvider;

/// 记忆注入段提供者（AGENT-MEM M4 / D1）：返回**已经拼好**的 `## 记忆…` 段
/// （空串 = 不注入）。
///
/// 与 [specIndexProvider] 同一接线理由（提示词在会话生成与压缩估算两处拼装，
/// 必须逐字一致）。区别在**时机**（D1）：记忆段只在**快照重建**时计算一次并随
/// 快照钉住，之后异步管道怎么更新都不改当前会话的字节——所以这里只读缓存，
/// 真正的刷新由 `ConversationService.promptStatePrewarm` 在钉住前 await 完成。
///
/// **provider 内不做 IO**：读库是异步的，而本函数是同步拼装的一环；缓存为空时
/// 返回空串（本轮不注入），由预热补齐。
String Function(CoreAgent agent, String sessionId)? memorySectionProvider;

/// **UI 渲染能力段提供者**（用户 2026-12-12：UI 留接口，别把语法硬编码进 agent）。
///
/// 返回**已经拼好**的 `## UI 渲染支持的语法` 段（空串 = 不注入）。数据来自 UI 插件
/// 写的数据根文件（见 `ui_syntax_prompt.dart`），本仓不维护任何语法清单。
///
/// 与 [memorySectionProvider] 同一接线理由与同一时机：同步拼装只读缓存，
/// 读盘在 `promptStatePrewarm` 里 await——否则"冷启动读到空、之后读到内容"
/// 会让 `[0] system` 的字节在会话中途变一次，整条前缀缓存作废（known-issues #8）。
String Function(CoreAgent agent)? uiSyntaxProvider;

/// 工作空间系统提示词提供者（`<工作空间>/.self/system_prompt.md`）。
///
/// 与 [specIndexProvider] 同一接线理由：提示词在**两处**被拼装（会话生成与压缩
/// 估算），两处必须看到逐字一致的字符串。为空 = 不注入基础段（测试与无盘场景），
/// 行为与接线前完全一致。每轮现调（内部按 agent 缓存 + 后台刷新）。
String Function(CoreAgent agent)? systemPromptFileProvider;

/// 工作空间说明（M8a）——作为**软约束**追加在 agent 自己的系统提示词之后。
///
/// 三个设计决定：
/// - **运行时生成、不落库**：根目录来自 `workspace_dir` / `ssh.root`，用户改配置
///   就会变；写进 agent 配置文件只会在配置改动后留下过期副本，因此只在本轮上下文里拼。
/// - **根不收窄**：真实用法里数据文件与项目文件常分处根下不同子目录（如 `~/data` 与
///   `~/proj`）。SSH agent 的根就取用户填的那一级（留空 = 远端登录用户的 `$HOME`），
///   由提示词说明"布局是混合的、按用户指示定位"，而不是逼用户把根改到某个项目子目录。
/// - **与压缩估算共用同一个函数**：[CompactionService.estimateContextTokens] 必须看到
///   与引擎完全一致的字符串，否则加了这段之后阈值会失真。
String workspacePromptSuffix(CoreAgent agent) {
  // 团队口径（成员跟随 TOP，见 [TeamWorkspace]）：SSH 与工作目录都要取"团队那一份"，
  // 否则成员会被告知本机目录，而它的工具其实跑在 leader 的远端主机上。
  final TeamWorkspace? shared = teamWorkspaceProvider?.call(agent);
  final SshConfig? ssh = agent.sshConfig ?? shared?.owner.sshConfig;
  final String location;
  if (ssh != null) {
    final String root = ssh.root.trim();
    location = root.isEmpty
        ? '远端登录用户 `${ssh.username}` 的 `HOME`（核心连接后解析成绝对路径）'
        : '远端 `$root`（`~` 与相对路径按远端 `HOME` 展开）';
  } else {
    // 成员共享 TOP 的工作目录（provider 已接线时）：提示词必须说**真正在用的**那一份，
    // 否则模型会按 `workspaces/<member_id>` 拼路径，而工具根其实在 leader 的目录下。
    final String dir = (shared?.configuredDir ?? agent.workspaceDir).trim();
    final String ownerId = shared?.owner.id ?? agent.id;
    location = dir.isEmpty
        ? '本机默认工作目录 `workspaces/$ownerId`（Tree 数据根目录之下）'
        : '本机目录 `$dir`';
  }
  // 活动日志的边界与"跨 SSH 找本机那条线"的路径**按模式**给（用户 2026-10-03 指示）：
  // 本机 agent 的 terminal 跑在本机，能读本机数据根（完整记录）与绝对路径 ⇒ 它是 SSH
  // 那条线的代查/转发入口；反过来 SSH agent 看不到本机，只能发消息请它代查。
  final String remoteNote = ssh != null
      ? '- **你这条线在远端，看不到本机**：活动日志 `.tree/<agent_id>/.self/activity.log` '
            '也写在**远端那台机器**上（跟着远端工作空间走）。\n'
            '- **完整记录在本机，你够不着**：会话消息日志是**本机数据根的** '
            '`data/<agent>/<session>/messages.jsonl`（本机数据根默认 `%APPDATA%\\Tree`，'
            '可由 `TREE_HOME` / `--data-dir` 改）。注意**工作空间与数据根是两个不同的地方**：'
            '活动日志在工作空间里（你这台远端），消息日志在本机数据根里。\n'
            '- **要完整查询就借本机那条线**：用 `message send_message` 把要查的东西'
            '（agent id / 会话 / 时间范围 / 关键词）发给**工作空间在本机的 team**（"本地团队"，'
            '它的 terminal 跑在本机），请它代查，并在消息里明确要它把结论回给你。\n'
            '- **要原文件也直接在消息里要**：写明哪几份、放到你这台主机的哪个目录。'
            '`message` 的 `files` 附件**本机与远端之间都能投递**（跨机经**本机进程**中转、单文件上限 32 MB），'
            '所以远端也是可用的落点；量大 / 要搬整棵目录时再请本地团队用**它自己的终端**推过来'
            '（`scp` / `rsync` 之类，或按你们约定的共享位置）。'
      : '- **本机这条线能代查、也能转发文件**：你的 terminal 跑在本机，能读本机数据根'
            '（默认 `%APPDATA%\\Tree`，可由 `TREE_HOME` / `--data-dir` 改）、会话消息日志'
            '`data/<agent>/<session>/messages.jsonl` 与本机绝对路径。SSH 那边的同事需要完整记录或要原文件时，'
            '会发消息请你**代查**、或把**原文件推到远端**（用 `scp` / `rsync` 之类，或按约定放共享位置）；'
            '照做，并把结论或落地的远端路径回给对方。';

  return '''
## 工作空间（软约束）

- 你的工作空间根：$location。所有文件工具（read/write/edit/grep/terminal 等）的参数都是**相对这个根**的路径。
- **你的私有状态目录**：`${privateSelfDir(agent.id)}`（工作空间相对）。**路径就是它本身，没有别名**：文件工具与 `terminal` 同一口径，写 `.self/xxx` 不会自动翻译到私有目录（`.self/` 是**已废弃的旧位置**，只剩迁移时的历史含义）。要写私有状态就显式写 `${privateSelfDir(agent.id)}/xxx`。
- 根之下通常是**混合布局**：数据文件与项目文件可能分处不同子目录（例如 `data/` 与 `proj/`），也可能混着缓存与临时文件。请按用户当前的指示在正确的子目录里操作，不要假定目标文件一定在根目录下。
- 不要自行收窄工作范围：用户没有明确限制时，你可以在根下任意位置读写；只有用户明确说"只动某个目录"时才限制。反过来，也不要把根当成只读展示区。
- 布局不确定时先用 list/grep 看一眼，不要凭猜测拼路径。
- **`activity.log` 不是完整记录**：真实路径是 `${privateSelfDir(agent.id)}/activity.log`（**工作空间里**，不是数据根）——
  只有生命周期摘要（`[start]/[done]/[error]/[blocked]/[stale]`），写回时**还会截断**（更早的条目并成一行提示），
  而且**只在"作为成员收到消息"时才产生**（没被派过活就没有这个文件）。
  它够判断"谁在动、卡在哪"，**不够复盘"到底做了什么"**；要复盘得查会话消息日志。
$remoteNote''';
}

/// Spec 索引段（Q9）：索引文本来自 [specIndexProvider] 或调用方显式传入的 [explicit]。
///
/// 行格式（`- id [task_type] 标题（内置）（适用: when 摘要）`，id 自带反引号）与截断口径
/// 都在 `SpecService.renderIndex` 里——这里只加章节标题与用法说明，不重复实现格式。
String specIndexSection(String explicit) {
  final String index = explicit.trim();
  if (index.isEmpty) return '';
  return '\n\n## Spec 索引（任务型规范）\n\n$index\n\n'
      // 口径必须与 `[Warning]spec 未选择` 一致：那条 Warning 只在"该挂没挂"时成立。
      // 原先写的"没有合适的就不挂（不要硬凑）"是一张无限期的免挂通行证，模型据此
      // 一路"先探索再说"，把挂规范无限期推后（实测整场 143 次工具调用只挂 1 次）。
      '**开工第一步**：按上表的 id 与适用条件判型并 `spec select`（**直接返回全文**并挂 hook）；'
      '会改动文件或需要多步执行的任务不允许跳过这一步，"先探索再说"也不行——探索之前就该挂好。'
      '只有"不改动任何文件、只需回答问题"的纯问答/查资料才可以不挂。'
      '挂上的规范全文会作为「已选 Spec 全文」**持续注入本会话的系统提示词**（不是只在这一轮有效）；'
      '任务收尾可用 `spec create` 把经验沉淀成新规范。';
}

/// ⑧ 已选 Spec 全文段（Q9）：本会话 `spec select` 挂上的 hook 在这里落地。
///
/// 参考实现在**每次重建 system prompt** 时注入这一段（`agent/chat.py` 的第 ⑧ 章）；
/// 这边原先只搬了第 ⑦ 章索引，于是 `spec select` 对上下文没有持续影响、
/// 压缩后规范正文也不会回来——这一段就是补上那个缺口。
String selectedSpecsSection(String explicit) {
  final String text = explicit.trim();
  if (text.isEmpty) return '';
  return '\n\n## 已选 Spec 全文（本会话挂的 hook）\n\n$text';
}

/// 身份段：让模型知道"我是谁"（用户 2026-11-29：「系统提示词收据加角色信息」）。
///
/// 放在系统提示词**第一段**：它是模型的自我认知，后面的全局约定 / 个人指令 / 工作空间
/// 软约束都是"对谁说"。写法固定为 `你是 **<名字>**（agent id `xxx`）。`，`role` / `duty`
/// 非空时逐条附上（团队成员这两项往往是用户写的工作口径，原样保留，不改写）。
///
/// 名字为空时不产生这一段（未命名 agent 的输出与接线前逐字一致）。
String roleSectionFor(CoreAgent agent) {
  final String name = agent.name.trim();
  if (name.isEmpty) return '';
  final StringBuffer out = StringBuffer('你是 **$name**（agent id `${agent.id}`）。');
  final String role = agent.role.trim();
  if (role.isNotEmpty) out.write('\n- 角色：$role');
  final String duty = agent.duty.trim();
  if (duty.isNotEmpty) out.write('\n- 职责：$duty');
  return out.toString();
}

/// 系统架构段（用户 2026-11-29：「还希望加系统架构信息（脚手架为 TREE）」）。
///
/// 只讲**对干活有用**的结构：你是什么、你在哪、你的工具经谁下发、重启与续跑怎么回事。
/// 不展开各插件的实现细节——那些属于各自的文档，写进来只会每轮白烧上下文。
/// 与身份段相邻：先"我是谁"，再"我在什么系统里"。
const String kSystemArchitectureSection = '''
## 系统架构（TREE）

你在 **TREE** 里运行：一个「核心 + 插件」分层的桌面 agent 脚手架，不是单体。

- **核心（tree_core）**：插件宿主。负责插件的拉起 / 热重启 / 快照池、执行站（`station/command`）路由、HTTP 与 WS 网关；**核心不做领域逻辑**。
- **插件**：各领域各自成进程，与核心用 **stdio 上的 JSON-RPC** 对话。核心只认两件事：配置里的**启动命令**（`command` + `args`）与**协议**——产物形态不限（原生 exe、python / node 脚本都行），只要能按协议说话。**你（agent 循环）自己就是一个插件**；界面、存储、命令执行器、热重启等也各自是插件。**具体装了哪些不写死在这里**（安装态随时会变）：要清单用 `plugin_hot_restart` 的 `action=list`，要某个插件的阶段/代际用 `action=state`。
- **执行站**：插件向核心申报的 `{method, pattern, handler}` 委派路由。你的文件与命令工具（`fs.*` / `local.exec.*` / `ssh.*`）都经它下发，身份（team / agent / session / mode）由核心强制带上，插件伪造无效。
- **会话与台账**：会话消息与会话库在数据根 `data/<agent>/<session>/`；`inbox.jsonl` 是消息台账（`pending` / `inflight` / `done` / `failed` / `cancelled`），热重启后的续跑就按它判定。
- **热重启与续跑**：插件可声明 `suspension: keep`；重启前转储进快照池，启动后按台账续跑。`tree.agent` 会把在途轮次保持 `inflight`，新一世按历史末尾判「接着跑」——所以「重启后这一轮接着跑」是正常现象，不是故障。
- **改完怎么生效**：插件的本质是**「启动命令 + RPC 协议」**，不是某种文件格式。让启动命令指向新代码（重新构建替换产物，或直接把命令指向新入口），再 `plugin_hot_restart`；否则重启拉起的仍是旧代码。
''';

/// 全局基础提示词（用户数据文件）+ agent 自己的系统提示词 + 工作空间软约束 +
/// Spec 索引（Q9）+ 已选 Spec 全文（Q9 ⑧）。
///
/// **七段顺序**（用户 2026-12-12 拍板 P5/P6，见 `docs/architecture.md` §8.1）：
///
/// ```
/// ① 身份（代码 roleSectionFor）
/// ② 脚手架介绍（代码 kSystemArchitectureSection + kScaffoldSection）
///    → UI 渲染能力段（UI 插件申报，跟在脚手架之后）
/// ③ 安全规则 ┐ 用户数据前槽（config/system_prompt.md 里 <!-- tree:env --> 之前）
/// ④ 环境信息（代码 environmentSectionFor，动态）
/// ⑤ 指南    ┐
/// ⑥ 回复格式├ 用户数据后槽（标记之后）
/// ⑦ 术语约定┘
/// ⑧ 工作空间软约束（代码）
/// ⑨ Spec 索引 ⑩ 已选 Spec 全文 ⑪ 记忆段（代码）
/// ```
///
/// **为什么 ③⑤⑥⑦ 在用户数据里而 ②④ 在代码里**：②（脚手架是什么）与④（我这台
/// 机器什么环境）是**事实**，必须随代码/配置走；③⑤⑥⑦是**约定**，用户最该自己定。
/// 前槽/后槽拆开是因为④是动态的，得插在③与⑤之间（见 `global_prompt_file.dart`）。
///
/// 空段直接跳过、非空段原样保留并用空行分隔——原文一字不改，便于用户对照自己
/// 写在文件 / agent 配置里的内容。索引为空（没接 Spec 服务）时输出与 M8a 一致；
/// 全局基础段为空（没接文件）时输出与接线前一致。
///
/// **确定性**（`known-issues` #8）：本函数是纯函数，产出字节只取决于入参与
/// 各 provider 的当前值；不含时间戳、不含随机顺序。同一输入必须逐字相同。
String systemPromptWithWorkspace(
  CoreAgent agent, {
  String sessionId = '',
  String specIndex = '',
  String selectedSpecs = '',
}) {
  // 身份段：模型的自我认知，永远是第一段。
  final String role = roleSectionFor(agent);
  // ③⑤⑥⑦ 用户数据（前槽 / 后槽）+ agent 自己的提示词。
  //
  // 后槽从**全局基础段**里切出来，插在 ④ 环境信息之后（切分见
  // `settings/global_prompt_file.dart` 的 `splitGlobalPrompt`）；**没带标记**时
  // 整份当前槽、环境段退到最前——可读降级，不报错。
  final String globalRaw = (systemPromptFileProvider?.call(agent) ?? '')
      .trimRight();
  final ({String front, String rear, bool split}) slots =
      splitGlobalPrompt(globalRaw);
  // agent 自己的提示词（`agents/<id>.yaml` 的 system_prompt）接在后槽里：
  // 它比全局约定更具体，应当更靠近"现在该干什么"的那一段。
  final String own = agent.systemPrompt.trimRight();
  final String rearData = <String>[
    if (slots.rear.isNotEmpty) slots.rear,
    if (own.isNotEmpty) own,
  ].join('\n\n');
  // 身份段 + 架构段 + 脚手架段在前（名字为空时不产生身份段，其余仍保留）；
  // 下面 head 在各段都为空时退化成 base（字节与接线前一致）。
  //
  // UI 渲染能力段紧跟在脚手架段之后：模型先知道"我在什么系统里、怎么干活"，
  // 再知道"我这边的界面认哪些写法"。它由 UI 插件申报（`uiSyntaxProvider`），
  // 本仓不硬编码语法名。
  final String uiSyntax = (uiSyntaxProvider?.call(agent) ?? '').trimRight();
  final String environment = environmentSectionFor(agent).trim();
  final String preamble = <String>[
    if (role.isNotEmpty) role,
    kSystemArchitectureSection.trim(),
    kScaffoldSection.trim(),
    if (uiSyntax.isNotEmpty) uiSyntax,
    if (slots.front.isNotEmpty) slots.front,
    if (environment.isNotEmpty) environment,
    if (rearData.isNotEmpty) rearData,
  ].join('\n\n');
  final String head = preamble;
  final String suffix = workspacePromptSuffix(agent);
  final String index = specIndexSection(
    specIndex.trim().isEmpty
        ? (specIndexProvider?.call(agent) ?? '')
        : specIndex,
  );
  // ⑧ 已选 Spec 全文：会话级，所以要 sessionId 才取得到（见 [selectedSpecsProvider]）
  final String hook = selectedSpecsSection(
    selectedSpecs.trim().isEmpty
        ? (selectedSpecsProvider?.call(agent, sessionId) ?? '')
        : selectedSpecs,
  );
  // 记忆段（AGENT-MEM M4）：**最后**一节，与 memory_section.dart 的
  // kPromptSectionTitles 顺序一致；空串不产生空段（未接记忆库时字节不变）。
  final String memory = (memorySectionProvider?.call(agent, sessionId) ?? '')
      .trimRight();
  final String tail = '$suffix$index$hook$memory';
  return head.isEmpty ? tail : '$head\n\n$tail';
}
