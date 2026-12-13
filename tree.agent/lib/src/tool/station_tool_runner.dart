import 'dart:async';
import 'dart:convert';

import '../memory/memory_tool.dart' show kMemoryToolName, memoryToolSpec;
import 'image_digest.dart';
import 'media_digest.dart';
import 'spec_tool.dart';
import 'terminal_hook_manager.dart';
import 'tool_doc.dart';
import 'tool_policy.dart';
import 'tool_run_registry.dart';
import 'tool_runner.dart';
import '../station/tool_contributions.dart';
import '../workspace/station_command.dart';

/// `read` 走按字节通道时，一次默认取多少（64 KiB ⇒ base64 约 87 KB 文本）。
///
/// 为什么不直接借执行站的 8 MiB 上限：那是「一次读多少原文」的上限，落到文本里
/// 要乘 4/3，一整张图塞进来会把上下文挤爆。要更多就自己递进 offset。
const int _readChunkBytes = 64 * 1024;

/// `read` 读到图片时，**顺手带进会话库**的 base64 上限（4 MiB ≈ 3 MiB 原图）。
///
/// 为什么要有上限：这东西会进会话库、还会随历史回放反复送进请求。一张几十 MB 的
/// 图能把一次请求直接撑爆——超过就只报「图像 + 尺寸 + 字节数」，不带宽字节。
const int _kMaxImageBase64 = 4 * 1024 * 1024;

/// 图像格式 → MIME（`image_digest` 只认这四族）。
String _mimeOfImageFormat(String format) => switch (format) {
  'PNG' => 'image/png',
  'JPEG' => 'image/jpeg',
  'GIF' => 'image/gif',
  'WebP' => 'image/webp',
  _ => 'application/octet-stream',
};

/// 插件热重启把调用通道关掉时的工具结果文案（纯函数：措辞由测试钉住）。
///
/// 为什么必须写进**工具结果**而不是只写日志：这条结果会落库、留在历史里。新一世
/// 续跑时读到它的是**另一个世代**（甚至别的 agent 读这段历史），它看不到现场发生过
/// 什么，只会看到"工具执行失败：通道已关闭"——很容易当成故障去**重试重启**，而重试
/// 一次热重启正是最该避免的事（会把刚起来的世代再打下去）。
///
/// 所以文案要一次说清三件事：①这是预期、不是故障；②不要重试；③怎么确认结果。
/// 并且**点名 tree.agent**：只说"插件热重启"时，模型分不清是哪个插件被动过。
String hotRestartChannelClosedText(String raw) =>
    '$raw\n\n'
    '【预期】这是 **tree.agent 插件**热重启的正常表现，不是故障：重启会关闭调用通道，'
    '本次调用因此拿不到回包。重启已受理并正在执行——**不要重试这次重启**。'
    '新一世会按台账自动续跑这一轮（你正在读的就是它）；'
    '要确认结果，请用 action=state 读新世代的阶段/代际（generation 会增加）。';

/// 通过核心执行站执行的**内置工具子集**（read / write / list / grep / terminal）。
///
/// 插件不直接碰文件与进程：每个工具都翻译成 `station/command` 的 `fs.*` /
/// `local.exec.command`（SSH 模式下由 `_stationCommand` 换成 `ssh.exec.command`），
/// 身份（agent/team/mode/session）由 [scopeFor] 解析后随命令下发。
/// 这是 A3 工具编排的落点；L-24 把执行站迁到 local_executor 后，这里零改动。
class StationToolRunner implements ToolRunner {
  StationToolRunner({
    required this.client,
    required this.scopeFor,
    this.contributed,
    this.toolRunsRunner,
    this.specRunner,
    this.memoryRunner,
    this.handoverRunner,
    this.hooks,
    this.policyFor,
    this.toolRuns,
  });

  final StationCommandClient client;

  /// 目标 agent 的真实归属（`agent_id` / `team_id` / `mode_key` / `session_id`）。
  final Map<String, dynamic> Function(String agentId, String sessionId) scopeFor;

  /// 收集站采集到的贡献工具（每次采集后整体替换；空表 = 没有订阅者）。
  final List<ContributedTool> Function()? contributed;

  /// `tool_runs` 的执行回调（未接线时不声明该工具）。
  final Future<ToolOutcome> Function(ToolInvocation invocation)? toolRunsRunner;

  /// `spec` 的执行回调（未接线时不声明该工具）。
  ///
  /// 真正的工作空间解析在运行时里（要按 agent 走本机 / SSH 执行站）；工具层只
  /// 负责声明与把调用转过去。
  final Future<ToolOutcome> Function(ToolInvocation invocation)? specRunner;

  /// `memory`（分级记忆，AGENT-MEM M4）的执行回调（未接线时不声明该工具）。
  final Future<ToolOutcome> Function(ToolInvocation invocation)? memoryRunner;

  /// `handover`（上下文交接）的执行回调（未接线时不声明该工具）。
  ///
  /// 只登记“待生效交接”，真正的重建在轮边界由会话层做。
  final Future<ToolOutcome> Function(ToolInvocation invocation)? handoverRunner;

  /// terminal hook 管理器（start/status/cancel + 完成唤醒）。
  final TerminalHookManager? hooks;

  /// 本 agent 的工具白名单解析（临时员工在这里继承父级）。
  ///
  /// 未接线 ⇒ 全量默认：工具层不自己读 `agents/*.yaml`，身份到策略的映射由
  /// 运行时决定（工具层只认 `agentId`）。
  final ToolPolicy Function(String agentId)? policyFor;

  /// [agentId] 当前生效的策略（未接线 = 全量默认）。
  ToolPolicy policyOf(String agentId) =>
      policyFor?.call(agentId) ?? ToolPolicy.unrestricted;

  /// 运行中工具登记表（右栏「正在执行的 tool」/ `tool_runs` / `query_status` 的
  /// **唯一**数据源）。null = 不登记（测试 / 未接线），行为与从前一致。
  ///
  /// 为什么挂在**这一层**：内置工具与宿主 `tool.call` 都经 [run] 这一个入口，
  /// 在这里 start/finish 才能保证"工具一开始跑就有一行"、结束后一定收掉。
  final ToolRunRegistry? toolRuns;

  /// 本 agent 可用的工具声明（白名单里没有的工具**不出现**）。
  ///
  /// P5：`ask_expert` 是**必须显式勾选**的工具——未配置 `tool_policy`
  /// （全量默认）时也不出现（默认不能召专家，§9.4）。
  @override
  List<ToolSpec> specsFor({required String agentId, required String sessionId}) {
    final List<ToolSpec> specs = _buildSpecs();
    final ToolPolicy policy = policyOf(agentId);
    if (policy.isUnrestricted) {
      return <ToolSpec>[
        for (final ToolSpec spec in specs)
          if (!isOptInTool(spec.name)) spec,
      ];
    }
    return <ToolSpec>[
      for (final ToolSpec spec in specs)
        if (policy.allows(spec.name)) spec,
    ];
  }

  /// 可选工具目录（**不过滤**）：模型配置页要同时看到已选与未选的工具。
  List<ToolCatalogEntry> catalogFor({required String agentId}) {
    final ToolPolicy policy = policyOf(agentId);
    return <ToolCatalogEntry>[
      for (final ToolSpec spec in _buildSpecs())
        ToolCatalogEntry(
          name: spec.name,
          description: spec.description,
          group: toolGroupOf(spec.name),
          enabled:
              policy.allows(spec.name) &&
              !(isOptInTool(spec.name) && policy.allowed == null),
        ),
    ];
  }

  /// 全部工具声明（内置 + spec / tool_runs + 贡献工具），不做白名单过滤。
  List<ToolSpec> _buildSpecs() => <ToolSpec>[
        ToolSpec(
          name: 'read',
          description: toolDoc(
            domain: '[文件]',
            summary: '读取工作空间内的文本文件——按行取、按字节取、看图片/音视频。',
            routes: const <ToolRoute>[
              ToolRoute('读整个文本文件', <String>['path']),
              ToolRoute('只读其中一段（大文件别整读）',
                  <String>['path', 'start_line', 'line_count']),
              ToolRoute('按字节分块取任意文件（图片/压缩包，回 base64）',
                  <String>['path', 'offset', 'length']),
            ],
            tips: const <String>[
              '二进制文件不返回内容；图像 / 音频 / 视频会按模型能力直接给模型查看，'
                  '其余如实说明字节数与非文本。',
              '给了 offset 或 length 就走按字节取（无论什么文件都回 base64）——'
                  '要读文本内容就别带这两个字段。',
            ],
          ).render(),
          parameters: <String, dynamic>{
            'type': 'object',
            'properties': <String, dynamic>{
              'path': <String, dynamic>{'type': 'string', 'description': '工作空间相对路径'},
              'start_line': <String, dynamic>{'type': 'integer'},
              'line_count': <String, dynamic>{'type': 'integer'},
              'offset': <String, dynamic>{
                'type': 'integer',
                'description': '二进制分块起点（字节，默认 0）。给了它或 length 就走按字节取'
                    '（任何文件都能取，如图片 / 压缩包），回 base64。',
              },
              'length': <String, dynamic>{
                'type': 'integer',
                'description': '二进制分块长度（字节，默认 64 KiB），配合 offset 递进取完整内容。',
              },
            },
            'required': <String>['path'],
          },
        ),
        ToolSpec(
          name: 'write',
          description: toolDoc(
            domain: '[文件]',
            summary: '写入工作空间内的文件（自动创建父目录）。',
            routes: const <ToolRoute>[
              ToolRoute('新建或整体覆盖一个文件', <String>['path', 'content']),
            ],
            tips: const <String>[
              '整体覆盖：要改文件中的一小段用 `edit`，别整篇重写（重写会丢掉你上下文里'
                  '没看到的部分）。',
            ],
          ).render(),
          parameters: <String, dynamic>{
            'type': 'object',
            'properties': <String, dynamic>{
              'path': <String, dynamic>{'type': 'string'},
              'content': <String, dynamic>{'type': 'string'},
            },
            'required': <String>['path', 'content'],
          },
        ),
        ToolSpec(
          name: 'list',
          description: toolDoc(
            domain: '[文件]',
            summary: '列出工作空间内的目录结构。',
            routes: const <ToolRoute>[
              ToolRoute('看一层目录', <String>['path']),
              ToolRoute('往下看几层', <String>['path', 'max_depth']),
              ToolRoute('连 .git / .dart_tool 这类隐藏项一起看',
                  <String>['path', 'include_hidden']),
            ],
            tips: const <String>[
              '隐藏项与依赖产物目录缺省都不列——找源码时这是你要的，找配置时才打开。',
            ],
          ).render(),
          parameters: <String, dynamic>{
            'type': 'object',
            'properties': <String, dynamic>{
              'path': <String, dynamic>{'type': 'string'},
              'max_depth': <String, dynamic>{'type': 'integer'},
              'include_hidden': <String, dynamic>{
                'type': 'boolean',
                'description': 'true = 连 .git / .dart_tool 这类隐藏项一起列（缺省排除）',
              },
            },
            'required': <String>['path'],
          },
        ),
        ToolSpec(
          name: 'grep',
          description: toolDoc(
            domain: '[文件]',
            summary: '在工作空间内按正则/字面搜索文件内容。',
            routes: const <ToolRoute>[
              ToolRoute('字面搜一个词', <String>['pattern']),
              ToolRoute('正则搜', <String>['pattern', 'regex']),
              ToolRoute('忽略大小写搜', <String>['pattern', 'ignore_case']),
              ToolRoute('只在某个子目录里搜', <String>['pattern', 'path']),
              ToolRoute('连依赖产物目录一起搜', <String>['pattern', 'include_ignored']),
            ],
            tips: const <String>[
              '隐藏项（.git/.dart_tool）与依赖产物目录（node_modules/build/dist）缺省都跳过；'
                  '要搜它们得显式打开对应开关。',
            ],
          ).render(),
          parameters: <String, dynamic>{
            'type': 'object',
            'properties': <String, dynamic>{
              'pattern': <String, dynamic>{'type': 'string'},
              'path': <String, dynamic>{'type': 'string'},
              'regex': <String, dynamic>{'type': 'boolean'},
              'ignore_case': <String, dynamic>{'type': 'boolean'},
              'include_hidden': <String, dynamic>{
                'type': 'boolean',
                'description': 'true = 搜索 .git / .dart_tool 这类隐藏项（缺省排除）',
              },
              'include_ignored': <String, dynamic>{
                'type': 'boolean',
                'description': 'true = 搜索 node_modules / build / dist 等依赖产物目录（缺省跳过）',
              },
            },
            'required': <String>['pattern'],
          },
        ),
        ToolSpec(
          name: 'terminal',
          // 描述按"模型要知道的三件事"写：本机 shell 是哪个、purpose 为什么必填、
          // 什么时候必须转后台。平台细节（pwsh → Windows PowerShell → cmd 的回退链）
          // 与事故叙事都删了——它们不改变模型的任何一次调用决策，只白烧每轮 token。
          description: toolDoc(
            domain: '[命令]',
            summary: '在工作空间执行一条 shell 命令，返回输出与退出码（失败也返回）。',
            routes: const <ToolRoute>[
              ToolRoute('跑一条快命令（前台，等它返回）', <String>['purpose', 'command']),
              ToolRoute('跑一条慢命令（构建/全量测试/装包，转后台）',
                  <String>['purpose', 'command', 'hook']),
              ToolRoute('按调用设软超时', <String>['purpose', 'command', 'timeout_seconds']),
              ToolRoute('查/停一个后台任务', <String>['hook_action', 'task_id']),
            ],
            tips: const <String>[
              '本机 Windows 走 PowerShell（`ls`/`dir` 即 Get-ChildItem，无 GNU `-la`），'
                  'POSIX 与 SSH 走 sh -c。',
              'purpose 必填：一句话说明这条命令在做什么（给用户看，不要复述命令本身）。',
              '预计超 30 秒的命令（构建 / 全量测试 / 装包 / 全量 grep）用 hook=true 转后台——'
                  '前台长命令期间这一轮没有插入点，别人的消息与后台完成通知都要等它返回。',
            ],
          ).render(),
          parameters: <String, dynamic>{
            'type': 'object',
            'properties': <String, dynamic>{
              'purpose': <String, dynamic>{
                'type': 'string',
                'description': '一句话说明这条命令在做什么（面向用户显示；不要复述命令）',
              },
              'command': <String, dynamic>{'type': 'string'},
              // `timeout`（硬超时：到点杀进程）**已删**：`_terminal` 只下发
              // `timeout_seconds` / `hook` / `hook_action` / `task_id` / `output_file`，
              // 模型填 `timeout` 永远到不了执行器（执行器那边虽有读它的分支）——
              // 一个填了没用的字段只会让模型白填、白烧 token。要按调用硬超时请走
              // `timeout_seconds`（软超时：到点转后台，不杀进程）。
              'timeout_seconds': <String, dynamic>{
                'type': 'number',
                'description': '软超时（秒，缺省 300；0=永不）：到点不杀进程，转后台并回 task_id',
              },
              'hook': <String, dynamic>{'type': 'boolean', 'description': 'true = 后台执行并回 task_id'},
              'hook_action': <String, dynamic>{'type': 'string', 'enum': <String>['status', 'cancel']},
              'task_id': <String, dynamic>{'type': 'string'},
              'output_file': <String, dynamic>{'type': 'string'},
            },
            'required': <String>['purpose', 'command'],
          },
        ),
        ToolSpec(
          name: 'edit',
          description: toolDoc(
            domain: '[文件]',
            summary: '在文件中把一段原文替换成新文本。',
            routes: const <ToolRoute>[
              ToolRoute('改一处（默认要求唯一匹配）', <String>['file_path', 'old_text', 'new_text']),
              ToolRoute('同一段出现多次、全部改掉',
                  <String>['file_path', 'old_text', 'new_text', 'replace_all']),
            ],
            tips: const <String>[
              '默认要求 old_text 唯一匹配：多处命中会报错，这是护栏——请把上下文带足再试，'
                  '或确认确实要全改时用 replace_all=true。',
              '改之前先 read 一段确认现状；拿不准就小步改，别一次替换一大段。',
            ],
          ).render(),
          parameters: <String, dynamic>{
            'type': 'object',
            'properties': <String, dynamic>{
              'file_path': <String, dynamic>{'type': 'string', 'description': '工作空间相对路径'},
              'old_text': <String, dynamic>{'type': 'string', 'description': '要替换的原文'},
              'new_text': <String, dynamic>{'type': 'string', 'description': '替换后的文本'},
              'replace_all': <String, dynamic>{'type': 'boolean', 'description': 'true = 替换全部匹配'},
            },
            'required': <String>['file_path', 'old_text', 'new_text'],
          },
        ),
        if (specRunner != null) SpecTool.spec(),
        if (memoryRunner != null) memoryToolSpec(),
        if (handoverRunner != null)
          ToolSpec(
            name: 'handover',
            description: toolDoc(
              domain: '[上下文管理]',
              summary: '在开启一件新任务前，把自己的上下文收束成一段交接说明。',
              routes: const <ToolRoute>[
                ToolRoute('切换到一件新任务时收束上下文', <String>['summary']),
              ],
              tips: const <String>[
                '本轮工具批结束后生效：旧历史不再进入模型上下文（界面上仍可回看），'
                    '下一轮请求从「系统提示词 + 这段交接说明」重新开始。',
                '只在确实准备切换任务时用；继续当前任务 / 普通追问不要用。',
              ],
            ).render(),
            parameters: <String, dynamic>{
              'type': 'object',
              'properties': <String, dynamic>{
                'summary': <String, dynamic>{
                  'type': 'string',
                  'description': '交接说明：新任务目标、已确认的约束与结论、'
                      '关键文件/命令/标识符、下一步。写给“接手的新任务”看。',
                },
              },
              'required': <String>['summary'],
            },
          ),
        if (toolRunsRunner != null)
          ToolSpec(
            name: 'tool_runs',
            description: toolDoc(
              domain: '[工具运行]',
              summary: '查看 / 显式关闭本 agent 与其直属下级正在执行的工具调用。',
              routes: const <ToolRoute>[
                ToolRoute('看现在有哪些工具在跑', <String>['action']),
                ToolRoute('按 handle 关掉一个卡住的调用', <String>['action', 'handle']),
                ToolRoute('关掉某个下级成员名下的调用',
                    <String>['action', 'handle', 'member_id']),
              ],
              tips: const <String>[
                'close 是**显式收手**：用于下级卡住 / 跑偏的工具，关掉后那一轮按被取消处理，'
                    '不会自己重试。',
                'handle 从 list 的结果里取；不指名就关不掉（不会"关最近一个"猜你的意思）。',
              ],
            ).render(),
            parameters: <String, dynamic>{
              'type': 'object',
              'properties': <String, dynamic>{
                'action': <String, dynamic>{'type': 'string', 'enum': <String>['list', 'close']},
                'handle': <String, dynamic>{'type': 'string'},
                'member_id': <String, dynamic>{'type': 'string'},
              },
              'required': <String>['action'],
            },
          ),
        for (final ContributedTool tool in contributed?.call() ?? const <ContributedTool>[])
          ToolSpec(
            name: tool.coreName,
            description: '[来自插件 ${tool.pluginId}] ${tool.description}',
            parameters: tool.parameters,
          ),
      ];

  @override
  Future<ToolOutcome> run(
    ToolInvocation invocation, {
    bool Function()? isCancelled,
  }) async {
    // 二次兜底：模型可能记住旧工具名（工具表本轮已过滤，它仍按历史消息发起调用）。
    // 只拦"目录里确实存在、但本 agent 未勾选"的工具；不存在的工具仍走原有未知分支。
    final ToolPolicy policy = policyOf(invocation.agentId);
    // P5：显式勾选类工具（ask_expert）在没有 tool_policy 时也不放行。
    if (isOptInTool(invocation.name) &&
        (policy.allowed == null || !policy.allows(invocation.name))) {
      return ToolOutcome(
        '工具「${invocation.name}」需要显式勾选（默认不开放）：'
        '请在模型配置页的工具清单里加上它。',
        isError: true,
      );
    }
    if (!policy.isUnrestricted &&
        !policy.allows(invocation.name) &&
        _buildSpecs().any((ToolSpec spec) => spec.name == invocation.name)) {
      return ToolOutcome(
        '工具「${invocation.name}」未在该 agent 的工具白名单中，已拒绝执行'
        '（需要时可在模型配置页勾选）。',
        isError: true,
      );
    }
    final Map<String, dynamic> scope =
        scopeFor(invocation.agentId, invocation.sessionId);
    // 工具一开始执行就登记（右栏「正在执行的 tool」因此能在卡住时看到它）；
    // `tool_runs` 自己不登记，避免列表里出现"正在查工具列表"的自我引用。
    final ToolRunRegistry? registry = toolRuns;
    final ToolRun? running = registry != null && invocation.name != 'tool_runs'
        ? registry.start(
            tool: invocation.name,
            arguments: invocation.arguments,
            agentId: invocation.agentId,
            sessionId: invocation.sessionId,
          )
        : null;
    // `terminal` 的同步路径：把登记的句柄带进执行站，执行器据此**真杀进程树**
    // （右栏「正在执行的 tool」的关闭按钮 → `ToolRunRegistry.close` →
    // 这个专属落点 → `local.exec.cancel`）。后台 hook 任务自带 task_id 那条口，
    // 这里不接管（它们由 `TerminalHooks` 自己挂 closeHandler）。
    final Map<String, dynamic> args = invocation.arguments;
    final bool cancellableTerminal =
        running != null &&
        invocation.name == 'terminal' &&
        (args['hook'] != true) &&
        (args['hook_action'] ?? '').toString().trim().isEmpty;
    if (cancellableTerminal) {
      running.closeHandler = () => _cancelTerminalRun(running.handle, scope);
    }
    try {
      final Future<ToolOutcome> call = _dispatch(
        invocation,
        scope,
        runId: cancellableTerminal ? running.handle : '',
      );
      if (running == null) return await call;
      // **关闭竞速**：显式关闭 ⇒ 这次调用立刻带说明收敛，不再等命令返回
      // （`ToolRunRegistry.close` 已经把终止结论写进 closeNote）。
      // 被放弃的那条 future 始终挂错误处理器，不会变成未捕获异常。
      unawaited(call.catchError((Object _) => const ToolOutcome('', isError: true)));
      return await Future.any(<Future<ToolOutcome>>[
        call,
        running.closeRequested.then(
          (String note) =>
              ToolOutcome(running.closedOutcomeText, isError: true),
        ),
      ]);
    } catch (error) {
      // **热重启的"通道已关闭"是预期的**：`plugin_hot_restart` 重启的就是本插件
      // 自己（它在调用链上），宿主关停时会把在途调用以"通道已关闭"拒绝——这不是
      // 故障，重启已经受理。必须写在**工具结果里**：这条结果会落库并留在历史中，
      // 新一世续跑时由**另一个世代**（甚至别的 agent 读这段历史）读到，它不知道
      // 现场发生过什么，会把它当故障去重试——而重试一次重启正是要避免的事。
      final String raw = '工具执行失败：$error';
      if ('$error'.contains('通道已关闭') &&
          invocation.name.contains('plugin_hot_restart')) {
        return ToolOutcome(
          hotRestartChannelClosedText(raw),
          isError: true,
        );
      }
      return ToolOutcome(raw, isError: true);
    } finally {
      if (running != null) registry!.finish(running);
    }
  }

  /// 一次工具调用的实际分发（登记 / 竞速 / 收尾都在 [run] 里，这里只做分派）。
  Future<ToolOutcome> _dispatch(
    ToolInvocation invocation,
    Map<String, dynamic> scope, {
    String runId = '',
  }) async {
    switch (invocation.name) {
      case 'read':
        return await _read(invocation, scope);
      case 'write':
        return await _write(invocation, scope);
      case 'edit':
        return await _edit(invocation, scope);
      case 'tool_runs':
        final Future<ToolOutcome> Function(ToolInvocation)? runner =
            toolRunsRunner;
        return runner == null
            ? const ToolOutcome('tool_runs 未接线', isError: true)
            : await runner(invocation);
      case SpecTool.name:
        final Future<ToolOutcome> Function(ToolInvocation)? runner =
            specRunner;
        return runner == null
            ? const ToolOutcome('spec 工具未接线', isError: true)
            : await runner(invocation);
      case kMemoryToolName:
        final Future<ToolOutcome> Function(ToolInvocation)? runner =
            memoryRunner;
        return runner == null
            ? const ToolOutcome('memory 工具未接线', isError: true)
            : await runner(invocation);
      case 'handover':
        final Future<ToolOutcome> Function(ToolInvocation)? runner =
            handoverRunner;
        return runner == null
            ? const ToolOutcome('handover 工具未接线', isError: true)
            : await runner(invocation);
      case 'list':
        return await _list(invocation, scope);
      case 'grep':
        return await _grep(invocation, scope);
      case 'terminal':
        return await _terminal(invocation, scope, runId: runId);
      default:
        return await _contributedTool(invocation, scope);
    }
  }

  /// 按句柄取消一次本机命令（执行站 `local.exec.cancel`）。
  ///
  /// 失败一律**如实**变成一句说明：SSH 模式下这条命令会被改写成
  /// `ssh.exec.cancel`（远端执行站没有这条命令）⇒ 回"远端无法按调用取消"，
  /// 绝不说成"已经杀掉了"。
  Future<String> _cancelTerminalRun(
    String handle,
    Map<String, dynamic> scope,
  ) async {
    try {
      final Map<String, dynamic> result = await client(
        'local.exec.cancel',
        <String, dynamic>{'run_id': handle},
        scope,
      );
      final String text = (result['text'] ?? '').toString().trim();
      return text.isEmpty ? '已请求终止本机命令（执行站未给说明）' : text;
    } catch (error) {
      return '本次调用已收敛，但**终止进程树未成功**：$error'
          '（远端 SSH 模式没有按调用取消的通道，命令可能仍在跑；'
          '可用 terminal 复查进程，或用 hook 重新执行）';
    }
  }

  Future<ToolOutcome> _read(
    ToolInvocation invocation,
    Map<String, dynamic> scope,
  ) async {
    final String path = (invocation.arguments['path'] ?? '').toString().trim();
    if (path.isEmpty) return const ToolOutcome('read 需要 path', isError: true);
    // 带 offset / length ⇒ 走执行站的**按字节通道**：二进制（图片 / 压缩包 /
    // 可执行文件…）也能把内容取出来看，而不是只有一句「这不是文本」。
    final Object? offsetArg = invocation.arguments['offset'];
    final Object? lengthArg = invocation.arguments['length'];
    final bool chunked = offsetArg != null || lengthArg != null;
    final Map<String, dynamic> result = await client('local.file.read', <String, dynamic>{
      'path': path,
      if (chunked) 'raw': true,
      if (chunked) 'offset': _intArg(offsetArg) ?? 0,
      if (chunked) 'length': _intArg(lengthArg) ?? _readChunkBytes,
      if (!chunked && invocation.arguments['start_line'] != null)
        'start_line': invocation.arguments['start_line'],
      if (!chunked && invocation.arguments['line_count'] != null)
        'line_count': invocation.arguments['line_count'],
    }, scope);
    if (chunked) return _chunkOutcome(path, result);
    final String text = (result['content'] ?? '').toString();
    final int? size = (result['size'] as num?)?.toInt();
    final int totalLines = (result['total_lines'] as num?)?.toInt() ?? 0;
    final int startLine = (result['start_line'] as num?)?.toInt() ?? 1;
    final String sizeText = size == null ? '' : '$size 字节';
    if (text.isNotEmpty) {
      if (result['truncated'] != true) return ToolOutcome(text);
      // 截断必须明说：模型拿到半篇却以为读全了，比直接报错更坑
      return ToolOutcome(
        '$text\n\n…（已截断：文件共 $totalLines 行'
        '${size == null ? '' : ' / $sizeText'}，本次只回了一段；'
        '接着读请用 start_line / line_count 分段取）',
      );
    }
    // **「没有文本」不等于「空文件」**（2026-11-21 的真实事故：一张 11 KB 的 PNG
    // 被报成「（空文件）」，于是 agent 对用户说"这文件读出来是空的"）。执行站对
    // 非 UTF-8 的内容把字节放在 base64 里、`content` 留空；`start_line` 越过末尾
    // 也是同一种形态（`content` 空、`total_lines` 有值）。三种情况必须分开说，
    // 否则错的是**提示本身**——模型会照着假信息继续往下编。
    if (result['base64'] != null) {
      final String base64Text = (result['base64'] ?? '').toString();
      // 按**魔数**认图（不看扩展名）：认得出就把这张图交给引擎，让模型真的看见。
      final ImageDigest? digest = imageDigestOf(_headBytes(base64Text, 128));
      if (digest != null) {
        return ToolOutcome(
          '（图像）$path：${digest.label}'
          '${size == null ? '' : '，$sizeText'}。'
          '图像内容随这一批一起交给模型看；模型 / 端点不支持视觉时会另附一句说明。'
          '要按字节取原图请带 offset / length（base64 分块）。',
          images: <ToolImagePayload>[
            // 字节已经在这份 base64 里了：直接交给上层落库 / 内联，
            // 后面轮次回放历史时模型仍能看见（不依赖路径还在不在）。
            if (base64Text.isNotEmpty && base64Text.length <= _kMaxImageBase64)
              ToolImagePayload(
                path: path,
                mime: _mimeOfImageFormat(digest.format),
                base64: base64Text,
              ),
          ],
        );
      }
      // 音频 / 视频：把路径交给引擎（`media`），由它按模型的 `if_audio` /
      // `if_video` 能力在出站时现读现传（拿 file_id 后引用），**不带字节**——
      // 几十 MB 的媒体不该进会话库。
      final MediaDigest? media = mediaDigestOf(
        path,
        _headBytes(base64Text, 64),
      );
      if (media != null) {
        return ToolOutcome(
          '（${media.label}）$path：${media.label}'
          '${size == null ? '' : '，$sizeText'}。'
          '${media.kind == 'video' ? '视频' : '音频'}内容随这一批按模型能力提交；'
          '模型未开启该模态 / 端点不支持时会另附一句说明。'
          '要按字节取原文请带 offset / length（base64 分块）。',
          media: <ToolMediaPayload>[
            ToolMediaPayload(
              path: path,
              mime: media.mime,
              kind: media.kind,
              size: size ?? 0,
            ),
          ],
        );
      }
      return ToolOutcome(
        '（二进制文件，未按文本显示）$path：'
        '${size == null ? '' : '$sizeText，'}它不是空文件——内容是二进制'
        '（压缩包 / 可执行文件 / 不认识的图像格式…，UTF-8 解不出来），read 只读文本。'
        '要按字节取内容请带 offset / length（一次一块 base64，可递进取完）。',
      );
    }
    if (size == 0) return ToolOutcome('（空文件）$path：0 字节');
    return ToolOutcome(
      '（没有可读文本）$path：文件共 $totalLines 行'
      '${size == null ? '' : ' / $sizeText'}，本次从第 $startLine 行开始读 ⇒ 越界。'
      '把 start_line 改小（或省略）再读。',
      isError: true,
    );
  }

  /// 分块回包 → 模型可读文本：一句头（offset / 本块字节 / 文件总字节 / eof）+ base64 正文。
  ToolOutcome _chunkOutcome(String path, Map<String, dynamic> result) {
    final String base64Text = (result['base64'] ?? '').toString();
    final int size = (result['size'] as num?)?.toInt() ?? 0;
    final int offset = (result['offset'] as num?)?.toInt() ?? 0;
    final bool eof = result['eof'] == true;
    final int bytes = _base64Bytes(base64Text);
    final String head = '（二进制分块）$path：offset=$offset，本块 $bytes 字节，'
        '文件共 $size 字节，eof=$eof';
    if (base64Text.isEmpty) {
      return ToolOutcome('$head\n\n（这一块是空的：offset 已经越过文件末尾）');
    }
    return ToolOutcome(
      '$head\n\n$base64Text\n\n'
      '（base64 原文。取下一块把 offset 加上 $bytes；文本文件仍用不带 offset / length 的 read。）',
    );
  }

  /// 参数的宽松取整：模型偶尔把数字写成字符串（`"2048"`），不该因此报错。
  static int? _intArg(Object? value) {
    if (value == null) return null;
    if (value is num) return value.toInt();
    return int.tryParse(value.toString().trim());
  }

  /// base64 正文对应的字节数（解不开就按长度估算，绝不因此失败）。
  static int _base64Bytes(String text) {
    if (text.isEmpty) return 0;
    try {
      return base64Decode(text).length;
    } catch (_) {
      return text.length * 3 ~/ 4;
    }
  }

  /// 只解 base64 的**头几十字节**：认格式与宽高不需要整份字节
  /// （8 MiB 的图不必为了读一个 IHDR 白解一遍）。
  static List<int> _headBytes(String base64Text, int want) {
    if (base64Text.isEmpty) return const <int>[];
    // 4 的整数倍才切得开（base64 的边界）
    final int chars = ((want + 2) ~/ 3) * 4;
    final String head =
        base64Text.length <= chars ? base64Text : base64Text.substring(0, chars);
    try {
      return base64Decode(head);
    } catch (_) {
      return const <int>[];
    }
  }

  Future<ToolOutcome> _write(
    ToolInvocation invocation,
    Map<String, dynamic> scope,
  ) async {
    final String path = (invocation.arguments['path'] ?? '').toString().trim();
    if (path.isEmpty) return const ToolOutcome('write 需要 path', isError: true);
    final String raw = (invocation.arguments['content'] ?? '').toString();
    // 覆盖已有文件时沿用它的换行风格：CRLF 文件不能被整篇写成 LF（否则行尾混排）。
    final bool crlf = await _existingUsesCrlf(path, scope) ?? false;
    final Map<String, dynamic> result = await client('local.file.write', <String, dynamic>{
      'path': path,
      'content': crlf ? _toCrlf(raw) : raw,
    }, scope);
    final int bytes = (result['bytes_written'] as num?)?.toInt() ?? 0;
    return ToolOutcome('已写入 $path（$bytes 字节）');
  }

  /// 目标文件已在用 CRLF 换行 ⇒ true；文件不存在 / 读不出来 ⇒ null（保持原样写）。
  Future<bool?> _existingUsesCrlf(
    String path,
    Map<String, dynamic> scope,
  ) async {
    try {
      final Map<String, dynamic> read = await client(
        'local.file.read',
        <String, dynamic>{'path': path, 'line_count': 1},
        scope,
      );
      return _usesCrlf((read['content'] ?? '').toString());
    } catch (_) {
      // 探测只是"尽量沿用"，探测失败不挡写：真错误留给 write 自己报。
      return null;
    }
  }

  /// 文本的主导换行风格：CRLF 行数多于裸 LF ⇒ true。
  ///
  /// 允许传"只有首行"的读回（`line_count=1`）：这时没有 `\n` 可比，行尾的 `\r`
  /// 就是 CRLF 的证据。
  static bool _usesCrlf(String text) {
    int crlf = 0;
    for (int i = text.indexOf('\r\n'); i >= 0; i = text.indexOf('\r\n', i + 2)) {
      crlf++;
    }
    int newlines = 0;
    for (int i = text.indexOf('\n'); i >= 0; i = text.indexOf('\n', i + 1)) {
      newlines++;
    }
    final int lf = newlines - crlf;
    if (newlines == 0) return text.endsWith('\r');
    return crlf > lf;
  }

  static String _toLf(String text) => text.replaceAll('\r\n', '\n');

  static String _toCrlf(String text) => _toLf(text).replaceAll('\n', '\r\n');

  Future<ToolOutcome> _edit(
    ToolInvocation invocation,
    Map<String, dynamic> scope,
  ) async {
    final String path =
        (invocation.arguments['file_path'] ?? '').toString().trim();
    final String oldText = (invocation.arguments['old_text'] ?? '').toString();
    final String newText = (invocation.arguments['new_text'] ?? '').toString();
    final bool replaceAll = invocation.arguments['replace_all'] == true;
    if (path.isEmpty) return const ToolOutcome('file_path 不能为空', isError: true);
    if (oldText.isEmpty) return const ToolOutcome('old_text 不能为空', isError: true);
    final Map<String, dynamic> read = await client('local.file.read', <String, dynamic>{
      'path': path,
    }, scope);
    final String text = (read['content'] ?? '').toString();
    // 换行兼容：模型给的片段通常是 LF，而文件可能是 CRLF（Windows 常见）。
    // 匹配在 LF 口径上做，写回前再按文件原有风格还原 ⇒ 不产出混排行尾。
    final bool fileUsesCrlf = _usesCrlf(text);
    final String haystack = fileUsesCrlf ? _toLf(text) : text;
    final String needle = _toLf(oldText);
    final String replacement = _toLf(newText);
    final int occurrences = RegExp(RegExp.escape(needle)).allMatches(haystack).length;
    if (occurrences == 0) {
      return ToolOutcome('未找到 old_text：$path（已做 LF/CRLF 兼容匹配）', isError: true);
    }
    if (occurrences > 1 && !replaceAll) {
      return ToolOutcome(
        'old_text 在 $path 中出现 $occurrences 次，'
        '请提供更精确的 old_text 或传 replace_all=true',
        isError: true,
      );
    }
    final String updated = replaceAll
        ? haystack.replaceAll(needle, replacement)
        : haystack.replaceFirst(needle, replacement);
    final String next = fileUsesCrlf ? _toCrlf(updated) : updated;
    final Map<String, dynamic> written = await client(
      'local.file.write',
      <String, dynamic>{'path': path, 'content': next},
      scope,
    );
    return ToolOutcome(
      '已替换 $occurrences 处：$path'
      '（文件现为 ${written['bytes_written'] ?? next.length} 字节）',
    );
  }

  Future<ToolOutcome> _list(
    ToolInvocation invocation,
    Map<String, dynamic> scope,
  ) async {
    final Map<String, dynamic> result = await client('local.file.list', <String, dynamic>{
      'path': (invocation.arguments['path'] ?? '.').toString(),
      'include_hidden': invocation.arguments['include_hidden'] == true,
      if (invocation.arguments['max_depth'] != null)
        'max_depth': invocation.arguments['max_depth'],
    }, scope);
    final Object? entries = result['entries'];
    if (entries is! List || entries.isEmpty) return const ToolOutcome('（空目录）');
    return ToolOutcome(<String>[for (final Object? entry in entries) entry.toString()].join('\n'));
  }

  Future<ToolOutcome> _grep(
    ToolInvocation invocation,
    Map<String, dynamic> scope,
  ) async {
    final String pattern = (invocation.arguments['pattern'] ?? '').toString();
    if (pattern.isEmpty) return const ToolOutcome('grep 需要 pattern', isError: true);
    final Map<String, dynamic> result = await client('local.file.grep', <String, dynamic>{
      'pattern': pattern,
      if (invocation.arguments['path'] != null)
        'path': invocation.arguments['path'],
      'regex': invocation.arguments['regex'] == true,
      'ignore_case': invocation.arguments['ignore_case'] == true,
      'include_hidden': invocation.arguments['include_hidden'] == true,
      'include_ignored': invocation.arguments['include_ignored'] == true,
    }, scope);
    final Object? matches = result['matches'];
    if (matches is! List || matches.isEmpty) return const ToolOutcome('（无匹配）');
    final List<String> lines = <String>[];
    for (final Object? item in matches) {
      if (item is! Map) continue;
      lines.add('${item['path']}:${item['line']}: ${item['text']}');
    }
    return ToolOutcome(lines.join('\n'));
  }

  Future<ToolOutcome> _terminal(
    ToolInvocation invocation,
    Map<String, dynamic> scope, {
    String runId = '',
  }) async {
    final String command =
        (invocation.arguments['command'] ?? '').toString().trim();
    final String hookAction =
        (invocation.arguments['hook_action'] ?? '').toString().trim();
    final TerminalHookManager? manager = hooks;
    if (manager != null &&
        (hookAction.isNotEmpty || invocation.arguments['hook'] == true)) {
      if (hookAction.isNotEmpty) {
        final String taskId =
            (invocation.arguments['task_id'] ?? '').toString().trim();
        if (taskId.isEmpty) {
          return ToolOutcome('hook_action=$hookAction 需要 task_id', isError: true);
        }
        return hookAction == 'cancel'
            ? manager.cancel(taskId)
            : manager.status(taskId);
      }
      return manager.start(invocation);
    }
    if (command.isEmpty) return const ToolOutcome('terminal 需要 command', isError: true);
    final Map<String, dynamic> result = await client('local.exec.command', <String, dynamic>{
      'command': command,
      // 可取消句柄：执行器按它登记进程，`local.exec.cancel` 因此能真杀本机进程树。
      if (runId.isNotEmpty) 'run_id': runId,
      'timeout_seconds': invocation.arguments['timeout_seconds'] ?? 300,
      if (invocation.arguments['hook'] != null)
        'hook': invocation.arguments['hook'],
      if (invocation.arguments['hook_action'] != null)
        'hook_action': invocation.arguments['hook_action'],
      if (invocation.arguments['task_id'] != null)
        'task_id': invocation.arguments['task_id'],
      if (invocation.arguments['output_file'] != null)
        'output_file': invocation.arguments['output_file'],
    }, scope);
    if (result['task_id'] != null && hooks != null) {
      return hooks!.adopt(invocation, result);
    }
    return ToolOutcome(
      (result['text'] ?? '').toString(),
      isError: result['is_error'] == true,
    );
  }

  Future<ToolOutcome> _contributedTool(
    ToolInvocation invocation,
    Map<String, dynamic> scope,
  ) async {
    final List<ContributedTool> tools =
        contributed?.call() ?? const <ContributedTool>[];
    ContributedTool? match;
    for (final ContributedTool tool in tools) {
      if (tool.coreName == invocation.name) {
        match = tool;
        break;
      }
    }
    if (match == null) {
      return ToolOutcome('未知工具：${invocation.name}', isError: true);
    }
    // 核心只负责把调用转给贡献插件，**不解析**身份字段：scope 放 payload，
    // 顶层 scope 留空（mode 由核心按平台路由兜底，与领域身份无关）。
    final Map<String, dynamic> result = await client(
      'plugin.toolCall',
      <String, dynamic>{
        'plugin_id': match.pluginId,
        'tool': match.name,
        'arguments': invocation.arguments,
        'scope': scope,
      },
      <String, dynamic>{},
    );
    // **两层载荷**：执行站回包的外层是 `{ok, payload}`，`plugin.toolCall` 的
    // 工具结论（tool / result / is_error / raw）躺在 `payload.payload` 里
    // （tree_core 的 plugin_tool_call_station_test 逐字钉住了这个形状）。
    // 只读外层 `result` 会永远拿到 null ⇒ 所有贡献工具都"跑完但没回传"。
    final Object? rawInner = result['payload'];
    final Map<String, dynamic> inner = rawInner is Map
        ? rawInner.map((dynamic k, dynamic v) => MapEntry(k.toString(), v))
        : result;
    final String content = (inner['result'] ?? '').toString();
    if (inner['is_error'] != true && content.trim().isEmpty) {
      // fail-closed：插件回包缺 result（或空白）时**不能当成功**交给模型——
      // 空结果曾表现为"工具跑完了但什么也没回传"，模型只能猜（见提问回传事故）。
      return ToolOutcome(
        '工具「${invocation.name}」执行完成但插件 ${match.pluginId} 没有回传任何结果文本'
        '（result 为空）；请检查该插件与核心的版本是否一致后重试。',
        isError: true,
      );
    }
    // 插件协议加法：结构化媒体（MCP 图像 / 音频）。图像转成 ToolOutcome.images，
    // 由会话在 Responses 下挂进 function_call_output、在 chat 下追加 user 消息。
    final List<ToolImagePayload> images = <ToolImagePayload>[];
    final List<String> notes = <String>[];
    final Object? rawMedia = inner['media'];
    if (rawMedia is List) {
      int index = 0;
      for (final Object? item in rawMedia) {
        if (item is! Map) continue;
        index++;
        final String type = (item['type'] ?? 'image').toString();
        final String mime = (item['mime'] ?? '').toString();
        final String base64 = (item['base64'] ?? '').toString();
        if (base64.isEmpty) continue;
        if (type != 'image' || !mime.startsWith('image/')) {
          notes.add(
            '（附件 $index：${mime.isEmpty ? type : mime}，'
            '${(base64.length * 3 / 4).round()} 字节，工具结果目前只支持图像内联；'
            '音频 / 视频请落到工作空间后用 read 读取）',
          );
          continue;
        }
        if (base64.length > _kMaxImageBase64) {
          notes.add(
            '（图像 $index：$mime，超过内联上限，未随结果直传）',
          );
          continue;
        }
        final String name = (item['name'] ?? '').toString().trim();
        images.add(
          ToolImagePayload(
            path: name.isEmpty ? 'mcp:${invocation.name}#$index' : name,
            mime: mime.isEmpty ? 'image/png' : mime,
            base64: base64,
          ),
        );
      }
    }
    final String finalContent = notes.isEmpty
        ? content
        : '$content\n${notes.join('\n')}';
    return ToolOutcome(
      finalContent,
      isError: inner['is_error'] == true,
      images: images,
    );
  }

  @override
  Future<void> close() async {}
}