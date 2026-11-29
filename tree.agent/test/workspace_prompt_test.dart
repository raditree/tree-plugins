import 'package:test/test.dart';
import 'ported_core.dart';

/// M8a：工作空间**软约束**。
///
/// 锁两件事：
/// 1. **根不收窄**——本地 agent 的根是 \`workspace_dir\`，SSH agent 的根就是
///    \`ssh.root\`（留空 = 远端登录用户的 \`HOME\`）。数据文件与项目文件常分处
///    根下不同子目录，所以提示词只做"按用户指示定位"的软引导，不逼用户改根。
/// 2. 提示词与压缩估算**共用同一个函数**：估算若只看 \`agent.systemPrompt\`，
///    加了这段之后压缩阈值就会失真，因此这里直接对比两者。
void main() {
  CoreAgent makeAgent() {
    final MemoryStore store = MemoryStore();
    return store.createAgent(name: '工作空间用例', modelId: 'demo');
  }

  group('工作空间软约束（M8a）', () {
    test('本机 agent：根取 workspace_dir；未配置时说明默认目录', () {
      final CoreAgent agent = makeAgent();
      final String byDefault = workspacePromptSuffix(agent);
      expect(byDefault, contains('workspaces/${agent.id}'));
      expect(byDefault, contains('本机'));

      agent.workspaceDir = 'E:/proj/tree';
      final String configured = workspacePromptSuffix(agent);
      expect(configured, contains('E:/proj/tree'));
      expect(configured, isNot(contains('workspaces/${agent.id}')));
    });

    test('SSH agent：根就是 ssh.root；留空 = 远端登录用户 HOME（不收窄）', () {
      final CoreAgent agent = makeAgent();
      agent.sshConfig = const SshConfig(
        host: '192.168.0.208',
        username: 'open',
        keyPath: '/home/me/.ssh/id_ed25519',
      );
      final String byHome = workspacePromptSuffix(agent);
      expect(byHome, contains('open'));
      expect(byHome, contains('HOME'));

      agent.sshConfig = const SshConfig(
        host: '192.168.0.208',
        username: 'open',
        keyPath: '/home/me/.ssh/id_ed25519',
        root: '/mnt/space',
      );
      final String rooted = workspacePromptSuffix(agent);
      expect(rooted, contains('/mnt/space'));
      expect(rooted, isNot(contains('远端登录用户')));
    });

    test('是软约束：说明数据/项目文件可能分处不同子目录、不得自行收窄', () {
      final String text = workspacePromptSuffix(makeAgent());
      expect(text, contains('软约束'));
      expect(text, contains('数据文件与项目文件'));
      expect(text, contains('不要自行收窄'));
    });

    test('activity.log 不是事实源；SSH 那条线要完整查询就找本机团队（附件跨机可用）', () {
      final String local = workspacePromptSuffix(makeAgent());
      expect(local, contains('activity.log'));
      expect(local, contains('不是完整记录'));
      expect(local, contains('本机数据根'));
      expect(local, contains('代查'));
      expect(local, isNot(contains('你这条线在远端')), reason: '本机那条线不谈"远端看不到本机"');

      final CoreAgent remote = makeAgent();
      remote.sshConfig = const SshConfig(
        host: '192.168.0.208',
        username: 'open',
        keyPath: '/home/me/.ssh/id_ed25519',
      );
      final String text = workspacePromptSuffix(remote);
      expect(text, contains('你这条线在远端'));
      expect(text, contains('完整记录在本机'));
      expect(text, contains('message send_message'));
      expect(text, contains('本地团队'));
      expect(
        text,
        contains('本机与远端之间都能投递'),
        reason: '跨机附件经本机中转可用（2026-10-03 口径），别让模型还按"远端带不了附件"绕路',
      );
      expect(text, contains('scp'));
    });

    test('追加不覆盖用户自己的提示词；空/空白提示词只留约束段', () {
      final CoreAgent agent = makeAgent()..systemPrompt = '你是助手。';
      final String appended = systemPromptWithWorkspace(agent);
      expect(appended, contains('你是助手。'));
      expect(
        appended.indexOf('你是助手。'),
        greaterThan(appended.indexOf('## 系统架构（TREE）')),
        reason: '顺序：身份段 → 系统架构段 → 个人指令',
      );
      expect(appended, contains('## 工作空间'));

      agent.systemPrompt = '   ';
      final String onlyConstraint = systemPromptWithWorkspace(agent);
      expect(onlyConstraint, contains('## 工作空间'));
      expect(onlyConstraint, isNot(contains('   \n')));
    });

    test('身份段：名字/role/duty 进系统提示词，且是第一段（收据里也带）', () {
      final CoreAgent agent = makeAgent()
        ..role = '实现者'
        ..duty = '负责代码落地与验证';
      final String text = systemPromptWithWorkspace(agent);
      expect(
        text,
        startsWith('你是 **工作空间用例**（agent id `${agent.id}`）。'),
        reason: '第一段就是"你是谁"：模型先知道自己的身份，再读约定与软约束',
      );
      expect(text, contains('- 角色：实现者'));
      expect(text, contains('- 职责：负责代码落地与验证'));
      expect(text, contains('## 系统架构（TREE）'), reason: '架构段紧随身份段');

      // 未命名 agent：不产生身份段（不产出"你是 ****"这种半句）
      agent.name = '   ';
      expect(
        systemPromptWithWorkspace(agent),
        startsWith('## 系统架构（TREE）'),
        reason: '名字为空时只跳过身份段，架构段照旧',
      );
    });

    test('Q9：Spec 索引随提示词注入（provider / 显式参数），默认不注入', () {
      final CoreAgent agent = makeAgent();
      // 默认（核心没接线 Spec 服务）：与 M8a 完全一致
      expect(systemPromptWithWorkspace(agent), isNot(contains('Spec 索引')));

      // 可设置的 provider：会话生成与压缩估算两处自动同口径
      addTearDown(() => specIndexProvider = null);
      specIndexProvider = (CoreAgent _) => '- `general-task` [easy] 简单任务（内置）';
      final String wired = systemPromptWithWorkspace(agent);
      expect(wired, contains('## Spec 索引（任务型规范）'));
      expect(wired, contains('`general-task`'));
      expect(
        wired.indexOf('## Spec 索引（任务型规范）'),
        greaterThan(wired.indexOf('## 工作空间')),
        reason: '索引追加在软约束之后',
      );

      // 显式参数优先于 provider（调用方已经算好索引时用）
      final String explicit = systemPromptWithWorkspace(
        agent,
        specIndex: '- `custom-x` [custom] 自定义',
      );
      expect(explicit, contains('`custom-x`'));
      expect(explicit, isNot(contains('`general-task`')));

      // provider 返回空白 = 不注入（不要多出一个空章节）
      specIndexProvider = (CoreAgent _) => '   ';
      expect(systemPromptWithWorkspace(agent), isNot(contains('Spec 索引')));
    });

    test('Q9 ⑧：已选 Spec 全文按会话注入（provider / 显式参数 / 空则不注入）', () {
      final CoreAgent agent = makeAgent();
      expect(
        systemPromptWithWorkspace(agent, sessionId: 'ses_1'),
        isNot(contains('已选 Spec 全文')),
      );

      final List<String> asked = <String>[];
      addTearDown(() => selectedSpecsProvider = null);
      selectedSpecsProvider = (CoreAgent _, String sessionId) {
        asked.add(sessionId);
        return '### Spec: general-task\n先侦察再规划';
      };
      final String wired = systemPromptWithWorkspace(agent, sessionId: 'ses_1');
      expect(wired, contains('## 已选 Spec 全文（本会话挂的 hook）'));
      expect(wired, contains('### Spec: general-task'));
      expect(wired, contains('先侦察再规划'), reason: '注入的是全文，不是只有 id');
      expect(asked, <String>['ses_1'], reason: 'hook 是会话级的，必须把 sessionId 传下去');
      expect(
        wired.indexOf('## Spec 索引'),
        lessThan(wired.indexOf('## 已选 Spec 全文')),
        reason: '顺序照参考实现：先索引，再已选全文',
      );

      final String explicit = systemPromptWithWorkspace(
        agent,
        sessionId: 'ses_1',
        selectedSpecs: '### Spec: custom-x\n自定义正文',
      );
      expect(explicit, contains('custom-x'));
      expect(explicit, isNot(contains('general-task')));

      selectedSpecsProvider = (CoreAgent _, String _) => '   ';
      expect(
        systemPromptWithWorkspace(agent, sessionId: 'ses_1'),
        isNot(contains('已选 Spec 全文')),
        reason: 'provider 返回空白时不多出一个空章节',
      );
    });

  });

  group('工作空间基础段（Q6）', () {
    test('基础段来自 provider（按 agent），个人段与软约束仍在其后', () {
      final CoreAgent agent = makeAgent()..systemPrompt = '个人指令';
      addTearDown(() => systemPromptFileProvider = null);
      expect(systemPromptWithWorkspace(agent), isNot(contains('全局约定')));

      systemPromptFileProvider = (CoreAgent _) => '全局约定';
      final String text = systemPromptWithWorkspace(agent);
      expect(text, contains('全局约定'));
      expect(
        text.indexOf('全局约定'),
        greaterThan(text.indexOf('## 系统架构（TREE）')),
        reason: '身份段与架构段在最前，全局约定在其后',
      );
      expect(text, contains('个人指令'));
      expect(
        text.indexOf('全局约定'),
        lessThan(text.indexOf('个人指令')),
        reason: '工作空间基础段在前，agent 个人指令在后',
      );
      expect(text, contains('## 工作空间'));

      // 只有基础段时也成立
      agent.systemPrompt = '';
      expect(systemPromptWithWorkspace(agent), contains('全局约定'));

      // provider 空白 = 不注入（不产生空章节）
      systemPromptFileProvider = (CoreAgent _) => '   ';
      expect(systemPromptWithWorkspace(agent), contains('## 工作空间'));
    });
  });

  group('记忆段注入（AGENT-MEM M4）', () {
    test('未接 provider 时字节不变；接上后追加在最后且两处同字节', () {
      final CoreAgent agent = makeAgent()..systemPrompt = '个人指令';
      final String before = systemPromptWithWorkspace(agent, sessionId: 's1');
      expect(before, isNot(contains('## 记忆')));

      addTearDown(() => memorySectionProvider = null);
      memorySectionProvider = (CoreAgent _, String _) =>
          '\n\n## 记忆（本次快照，按 score 排序）\n\n- 记住这条';
      final String after = systemPromptWithWorkspace(agent, sessionId: 's1');
      expect(after, contains('记住这条'));
      expect(after, endsWith('- 记住这条'));
      expect(
        after.indexOf('## 记忆'),
        greaterThan(after.indexOf('## 工作空间')),
        reason: '记忆段是最后一节（与 kPromptSectionTitles 顺序一致）',
      );
      expect(
        systemPromptWithWorkspace(agent, sessionId: 's1'),
        after,
        reason: '会话生成与压缩估算共用同一函数 ⇒ 必须逐字一致',
      );

      // 空白 provider = 不注入（字节回到接线前）
      memorySectionProvider = (CoreAgent _, String _) => '   ';
      expect(systemPromptWithWorkspace(agent, sessionId: 's1'), before);
    });
  });
}
