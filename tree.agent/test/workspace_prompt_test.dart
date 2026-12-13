import 'package:test/test.dart';
import 'ported_core.dart';

import 'package:tree_agent_loop/src/settings/global_prompt_file.dart';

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

      // 路径口径（2026-12-13 用户追问后改）：活动日志在**工作空间**里，不在数据根。
      // 旧写法用废弃的 `.self/activity.log` 当主语、括号里补"真实路径"，读起来像
      // `.self/` 还活着；现在直接给真实路径 + 明说"工作空间里，不是数据根"。
      expect(local, contains('工作空间里'), reason: '要明说日志在工作空间，不在数据根');
      expect(local, contains('不是数据根'));
      expect(local, contains('.tree/'), reason: '真实路径形态要给出（.tree/<agent>/.self/）');
      expect(
        local,
        contains('只在'),
        reason: '要说清"只在被派活时才产生"——不被派活的 agent 根本没有这个文件',
      );
      expect(
        local,
        isNot(contains('每个 agent 的 `.self/activity.log`')),
        reason: '不许再把废弃的 .self/ 当主语（那是旧位置，已由 migrateLegacySelfDir 搬走）',
      );
    });

    test('远端那段：工作空间与数据根必须分开说（不许让"本机=数据根"的读法成立）', () {
      final CoreAgent remote = makeAgent();
      remote.sshConfig = const SshConfig(
        host: '192.168.0.208',
        username: 'open',
        keyPath: '/home/me/.ssh/id_ed25519',
      );
      final String text = workspacePromptSuffix(remote);
      expect(text, contains('远端那台机器'));
      expect(
        text,
        contains('工作空间与数据根是两个不同的地方'),
        reason: '数据根在本机、工作空间在远端：连成一气说会让模型找错地方',
      );
      expect(text, contains('messages.jsonl'));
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

    test('身份段：名字/role/duty 进系统提示词，且是第一段（收据里也带）', () {      final CoreAgent agent = makeAgent()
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

  // ── 七段结构（用户 2026-12-12 拍板 P5/P6）────────────────────────────────
  //
  // 顺序：① 身份 → ② 脚手架(+UI 渲染语法) → ③ 安全(前槽) → ④ 环境(代码)
  //       → ⑤指南/⑥回复格式/⑦术语(后槽) → ⑧工作空间软约束 → ⑨Spec 索引
  //       → ⑩已选全文 → ⑪记忆段
  group('七段结构（P5/P6）', () {
    /// 造一份带前后槽的用户数据文件。
    String userData({String front = '', String rear = ''}) =>
        joinGlobalPrompt(front, rear);

    tearDown(() {
      systemPromptFileProvider = null;
      uiSyntaxProvider = null;
      teamWorkspaceProvider = null;
    });

    test('七段都在，且顺序正确', () {
      uiSyntaxProvider = (CoreAgent _) => '## UI 渲染支持的语法\n\n- `**粗**`';
      systemPromptFileProvider = (CoreAgent _) => userData(
            front: '## 安全与边界护栏\n\n- 不输出密钥。',
            rear: '## 回复格式\n\n- 用 `[文件](路径)`。\n\n## 术语约定\n\n- 会话 = session',
          );

      final String text = systemPromptWithWorkspace(makeAgent());

      // 每段的定位点（按期望顺序）
      final List<(String, String)> ordered = <(String, String)>[
        ('②架构', '## 系统架构（TREE）'),
        ('②脚手架', '## 怎么干活'),
        ('UI 渲染语法', '## UI 渲染支持的语法'),
        ('③安全（前槽）', '## 安全与边界护栏'),
        ('④环境', '## 环境信息'),
        ('⑤⑥⑦后槽', '## 回复格式'),
        ('⑧工作空间', '## 工作空间'),
      ];
      int last = -1;
      for (final (String name, String needle) in ordered) {
        final int at = text.indexOf(needle);
        expect(at, greaterThan(-1), reason: '$name 段缺失（找不到 `$needle`）');
        expect(at, greaterThan(last), reason: '$name 段位置不对：它必须在上一段之后');
        last = at;
      }
      // 后槽里两段也保持它们自己的顺序
      expect(
        text.indexOf('## 术语约定'),
        greaterThan(text.indexOf('## 回复格式')),
        reason: '后槽内部按用户写的顺序保留',
      );
    });

    test('环境段由代码生成，插在前槽与后槽之间', () {
      systemPromptFileProvider = (CoreAgent _) => userData(
            front: '前槽标记行 FRONT',
            rear: '后槽标记行 REAR',
          );
      final String text = systemPromptWithWorkspace(makeAgent());
      expect(text.indexOf('前槽标记行'), lessThan(text.indexOf('## 环境信息')));
      expect(text.indexOf('## 环境信息'), lessThan(text.indexOf('后槽标记行')),
          reason: '环境段必须夹在两槽之间（这就是拆两槽的全部理由）');
    });

    test('没有标记的文件：整份当前槽，环境段仍出现（可读降级，不报错）', () {
      systemPromptFileProvider = (CoreAgent _) => '一整份没切分的内容';
      final String text = systemPromptWithWorkspace(makeAgent());
      expect(text, contains('一整份没切分的内容'));
      expect(text, contains('## 环境信息'),
          reason: '环境段不能因为没标记就消失，它退到前槽里那份内容之前');
      expect(text, isNot(contains('tree:env')), reason: '标记本身不许漏给模型看');
    });

    test('确定性：同一输入两次调用，字节逐字相同', () {
      uiSyntaxProvider = (CoreAgent _) => '## UI 渲染支持的语法\n\n- `x`';
      systemPromptFileProvider = (CoreAgent _) => userData(
            front: '前槽',
            rear: '后槽',
          );
      final CoreAgent agent = makeAgent()..systemPrompt = '个人段';
      final String a = systemPromptWithWorkspace(agent, sessionId: 's1');
      final String b = systemPromptWithWorkspace(agent, sessionId: 's1');
      expect(a, b, reason: '系统提示词一变就断前缀缓存（known-issues #8）');
    });

    test('环境事实表的键序固定（同输入同表）', () {
      final CoreAgent agent = makeAgent();
      final Map<String, String> first = environmentFacts(agent);
      final Map<String, String> second = environmentFacts(agent);
      expect(first.keys.toList(), second.keys.toList(),
          reason: '键序不稳 ⇒ 每轮字节不同 ⇒ 缓存每轮失效');
      expect(first.keys, contains('平台'));
      expect(first.keys, contains('模式'));
      expect(first.keys, contains('工作空间根'));
      expect(
        first.keys.toList().indexOf('平台'),
        lessThan(first.keys.toList().indexOf('模式')),
        reason: '平台/模式/根/数据根 的固定顺序',
      );
    });

    test('环境段：SSH 与本机必须能区分开（这是最容易搞错的一项）', () {
      final CoreAgent local = makeAgent();
      expect(environmentFacts(local)['模式'], contains('本机'));

      final CoreAgent remote = makeAgent()
        ..sshConfig = const SshConfig(
          host: '192.168.0.208',
          username: 'open',
          keyPath: '/home/me/.ssh/id_ed25519',
          root: '/srv/work',
        );
      final Map<String, String> facts = environmentFacts(remote);
      expect(facts['模式'], contains('SSH'));
      expect(facts['模式'], contains('open'));
      expect(facts['模式'], contains('/srv/work'));
    });

    test('脚手架段不含路径语义（.self/ 归环境与软约束，不归"怎么干活"）', () {
      expect(kScaffoldSection, isNot(contains('activity.log')),
          reason: '活动日志属于环境事实，放在流程里会被当操作规范读');
      expect(kScaffoldSection, isNot(contains('`.self/`')));
    });

    test('全空输入时不留悬空空段（字节干净）', () {
      systemPromptFileProvider = null;
      uiSyntaxProvider = null;
      final String text = systemPromptWithWorkspace(makeAgent());
      expect(text, isNot(contains('\n\n\n')), reason: '段间只留一个空行，不许堆空行');
      expect(text.trim(), text, reason: '首尾不留空白');
    });
  });
}