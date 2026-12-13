import 'dart:convert';

import '../spec/spec_service.dart';
import '../workspace/workspace_io.dart';
import 'tool_doc.dart';
import 'tool_runner.dart';

/// `spec` 工具（S1）：Spec 规范域的**工具入口**。
///
/// 语义（与 Q9 的“索引注入系统提示词”互补）：
/// - `list`：列出当前工作空间里的全部规范（内置 + 自定义）与本会话已选 id，
///   方便模型在提示词索引之外核对 id / 版本；
/// - `read`：按 id 取一份规范全文（不挂 hook，适合只查一次历史决策）；
/// - `select`：选择 / 取消选择（空数组 = 取消），并在结果里**直接带全文**；
/// - `create` / `update`：沉淀、维护自定义规范（内置规范不可改）；
/// - `reset`：备份并重建 `.tree/<agent_id>/.self/spec/`（**破坏性**：会清掉自定义规范，只应在
///   用户明确要求时调用）。
///
/// 工具层只做参数归一与结果格式化；文件与语义全部经 [SpecService] + [WorkspaceIO]，
/// 工作空间由运行时按 agent 解析（本机 / SSH 同一条执行站路径）。
abstract final class SpecTool {
  static const String name = 'spec';

  /// 动作词表（顺序稳定，直接作为 JSON Schema 的 enum）。
  static const List<String> actions = <String>[
    'list',
    'read',
    'select',
    'create',
    'update',
    'reset',
  ];

  /// tree.agent 自建 `agent_tools` 执行站命令（extra-tools 等插件经站调用）。
  ///
  /// 与 [actions] 一一对应；命令名是“域 + 动作”，参数与工具参数同形。
  static const List<String> stationCommands = <String>[
    'spec.list',
    'spec.read',
    'spec.select',
    'spec.create',
    'spec.update',
    'spec.reset',
  ];

  /// 模型面向的工具声明。
  ///
  /// 描述只写**改变调用决策**的三件事：何时必须挂（开工第一步）、每个动作的语义、
  /// 两条边界（reset 是破坏性的、内置规范只读）。原先的"先探索再说也不行"式反复
  /// 强调与逐字段说明都压掉了——它们不改变任何一次调用，却每轮都重发一遍。
  static ToolSpec spec() => ToolSpec(
    name: name,
    description: toolDoc(
      domain: '[规范]',
      summary: '开工前挂上任务规范，收尾把经验沉淀成新规范。',
      routes: const <ToolRoute>[
        ToolRoute('会改动文件 / 需要多步执行的任务，第一步挂规范（select）',
            <String>['action', 'spec_ids']),
        ToolRoute('列出清单与本会话已选（list）', <String>['action']),
        ToolRoute('不挂、只读一篇原文（read）', <String>['action', 'spec_id']),
        ToolRoute('取消全部已挂规范（select + 空数组）', <String>['action', 'spec_ids']),
        ToolRoute('把经验沉淀成新规范（create）', <String>[
          'action', 'title', 'task_type', 'description', 'when', 'workflow', 'rules',
        ]),
        ToolRoute('改一篇自定义规范（update）', <String>['action', 'spec_id']),
        ToolRoute('备份并重建规范目录（reset，破坏性）', <String>['action']),
      ],
      tips: const <String>[
        '会改动文件或需要多步执行的任务，第一步就必须 select（"先探索再说"也不行）；'
            '只有纯问答/查资料（不改任何文件）可以不挂。',
        'select 会挂 hook 并**直接返回全文**（不必先 read）；空数组 = 取消全部，会话级。',
        '内置规范只读（update 改不了它，只能 create 一份自定义的）；'
            'reset 是**破坏性**的（先备份再重建规范目录），只在用户明确要求时调用。',
      ],
    ).render(),
    parameters: <String, dynamic>{
      'type': 'object',
      'properties': <String, dynamic>{
        'action': <String, dynamic>{
          'type': 'string',
          'description': '[规范] list=清单 / read=读全文 / select=挂载 / '
              'create=新建 / update=改自定义 / reset=备份重建',
          'enum': actions,
        },
        'spec_id': <String, dynamic>{
          'type': 'string',
          'description': 'read/update 的目标规范 id（create 时可省略，按 title 生成）',
        },
        'spec_ids': <String, dynamic>{
          'type': 'array',
          'items': <String, dynamic>{'type': 'string'},
          'description': 'select 的目标 id 列表；空数组 = 取消全部选择',
        },
        // create / update 的正文类字段：字段名已自解释，逐条描述删掉
        // （8 个字段的 description 合计 ~300 字符，却不改变任何一次填法）。
        'title': <String, dynamic>{
          'type': 'string',
          'description': 'create 必填',
        },
        'task_type': <String, dynamic>{'type': 'string'},
        'description': <String, dynamic>{'type': 'string'},
        'classification': <String, dynamic>{'type': 'string'},
        'risk': <String, dynamic>{'type': 'string'},
        'when': <String, dynamic>{
          'type': 'array',
          'items': <String, dynamic>{'type': 'string'},
        },
        'workflow': <String, dynamic>{'type': 'string'},
        'rules': <String, dynamic>{'type': 'string'},
        'notes': <String, dynamic>{'type': 'string'},
      },
      'required': <String>['action'],
    },
  );

  /// 执行一次工具调用（工具层入口）。
  ///
  /// [io] 为 null（执行站未接线 / SSH 配置不完整）时显式报错，绝不假装成功。
  static Future<ToolOutcome> run(
    ToolInvocation invocation,
    SpecService service,
    WorkspaceIO? io,
  ) async {
    if (io == null) {
      return const ToolOutcome(
        '工作空间不可用（未接线 / SSH 配置不完整），无法执行 spec 工具',
        isError: true,
      );
    }
    try {
      final Map<String, dynamic> result = await runAction(
        service: service,
        io: io,
        invocation: invocation,
      );
      return ToolOutcome(
        const JsonEncoder.withIndent('  ').convert(result),
        isError: result.containsKey('error'),
      );
    } catch (error) {
      return ToolOutcome('spec 工具执行失败：$error', isError: true);
    }
  }

  /// 执行一个动作并返回结构化结果（工具层与 agent_tools 执行站共用）。
  ///
  /// [action] 为 null 时取 `arguments['action']`；执行站命令会显式传命令后缀。
  /// 返回 Map 里带 `error` 表示业务失败（不是异常）。
  static Future<Map<String, dynamic>> runAction({
    required SpecService service,
    required WorkspaceIO io,
    required ToolInvocation invocation,
    String? action,
  }) async {
    final String verb = (action ?? invocation.arguments['action'] ?? '')
        .toString()
        .trim()
        .toLowerCase();
    switch (verb) {
      case 'list':
        final List<SpecDocument> documents = await service.index(
          invocation.agentId,
          io,
        );
        final List<String> selected =
            service.store
                .session(invocation.agentId, invocation.sessionId)
                ?.selectedSpecIds ??
            const <String>[];
        return <String, dynamic>{
          'action': 'list',
          'spec_dir': SpecService.specDirFor(invocation.agentId),
          'session_id': invocation.sessionId,
          'count': documents.length,
          'specs': <Map<String, dynamic>>[
            for (final SpecDocument document in documents)
              document.toMetaJson(),
          ],
          'selected_spec_ids': selected,
        };
      case 'read':
        final String id =
            (invocation.arguments['spec_id'] ?? invocation.arguments['id'] ?? '')
                .toString()
                .trim();
        if (id.isEmpty) {
          return <String, dynamic>{'error': 'read 需要 spec_id'};
        }
        final SpecDocument? document = await service.detail(
          invocation.agentId,
          io,
          id,
        );
        if (document == null) {
          return <String, dynamic>{
            'error': 'Spec 不存在: $id（可用 spec list 查看可用 id）',
          };
        }
        return <String, dynamic>{
          'action': 'read',
          'spec': document.toMetaJson(),
          'content': document.raw,
        };
      case 'reset':
        final Map<String, dynamic> reset = await service.reset(invocation.agentId, io);
        // reset 会重建内置副本：索引与已选全文快照都要跟着热一次。
        await service.refreshIndex(invocation.agentId, io);
        await service.refreshSelectedSpecs(
          invocation.agentId,
          invocation.sessionId,
          io,
        );
        return <String, dynamic>{'action': 'reset', ...reset};
      case 'select':
      case 'create':
      case 'update':
        // 既有 Q9 语义（选择 / 沉淀 / 维护）全部复用 SpecService.run。
        final Map<String, dynamic> arguments = <String, dynamic>{
          ...invocation.arguments,
          'action': verb,
        };
        return service.run(
          ToolInvocation(
            id: invocation.id,
            name: invocation.name,
            arguments: arguments,
            agentId: invocation.agentId,
            sessionId: invocation.sessionId,
            rawArguments: invocation.rawArguments,
          ),
          io,
        );
      default:
        return <String, dynamic>{
          'error': '未知 spec 动作: ${verb.isEmpty ? '(空)' : verb}'
              '（支持 ${actions.join(' / ')}）',
        };
    }
  }
}
