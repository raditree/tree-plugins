import 'dart:async';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'ported_core.dart';
import 'test_workspace_io.dart';

/// 团队消息派发（M5c）：寻址、审核闸门、非阻塞投递、广播、等待、附件与日志。
void main() {
  late MemoryStore store;
  late CoreSettings settings;
  late TeamService teams;
  late Directory temp;
  late CoreAgent top;
  late List<Map<String, String>> delivered;
  late Set<String> working;
  Completer<void>? blocker;
  late TeamMessageDispatcher dispatcher;

  setUp(() {
    store = MemoryStore();
    settings = CoreSettings();
    settings.createModel(<String, dynamic>{
      'model_id': 'demo',
      'base_url': 'https://api.example.com/v1',
      'api_key': 'sk-test',
    });
    working = <String>{};
    teams = TeamService(
      store: store,
      settings: settings,
      isWorking: (String id) => working.contains(id),
    );
    temp = Directory.systemTemp.createTempSync('tree_msg_');
    top = store.createAgent(name: '队长', modelId: 'demo');
    delivered = <Map<String, String>>[];
    blocker = null;
    dispatcher = TeamMessageDispatcher(
      store: store,
      teams: teams,
      deliver:
          ({
            required String agentId,
            required String sessionId,
            required String content,
            String senderId = '',
            String senderName = '',
          }) {
            delivered.add(<String, String>{
              'agentId': agentId,
              'sessionId': sessionId,
              'content': content,
              'senderId': senderId,
            });
            return blocker?.future ?? Future<void>.value();
          },
      workspaceDirOf: (String id) => p.join(temp.path, id),
      // 活动日志走工作空间 IO（与 SSH 模式同一口径）：每个 agent 的私有目录是
      // `<工作空间>/.tree/<agent_id>/.self/`。
      ioFor: (String id) async => TestPrivateWorkspaceIO(
        TestWorkspaceIO(p.join(temp.path, id)),
        id,
      ),
      startGrace: const Duration(milliseconds: 40),
      pollInterval: const Duration(milliseconds: 10),
    );
  });

  tearDown(() async {
    for (int i = 0; i < 5; i++) {
      try {
        if (temp.existsSync()) temp.deleteSync(recursive: true);
        return;
      } catch (_) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
    }
  });

  String member({String name = '成员甲', bool approved = false}) {
    final String id =
        teams.createMember(top.id, <String, dynamic>{
              'action': 'create_member',
              'member_name': name,
            })['member_id']
            as String;
    if (approved) {
      teams.assignModel(
        topId: top.id,
        memberId: id,
        body: <String, dynamic>{
          'model_id': 'demo',
          'review_status': 'approved',
        },
      );
    }
    return id;
  }

  test('未就绪成员：拒绝 + 活动日志 [blocked] + 向 agent 发送方回传原因', () async {
    final String unready = member();
    final Map<String, dynamic> result = await dispatcher.run(
      top.id,
      <String, dynamic>{
        'action': 'send_message',
        'target_member_id': unready,
        'message': '去做 A',
      },
    );
    expect(result['status'], 'error');
    expect((result['rejected'] as List<dynamic>), hasLength(1));
    // 只给发送方回了一条错误提示，**没有**投递给成员
    expect(delivered, hasLength(1));
    expect(delivered.single['agentId'], top.id);
    expect(delivered.single['content'], contains('无法处理消息'));
    expect(delivered.single['content'], contains('尚未分配模型'));
    // 私有状态按 agent 分栏：<工作空间>/.tree/<agent_id>/.self/activity.log
    final String logFile = p.join(
      temp.path,
      unready,
      '.tree',
      unready,
      '.self',
      'activity.log',
    );
    expect(File(logFile).readAsStringSync(), contains('[blocked]'));
  });

  test('已就绪成员：投递带 [来自] 前缀且**不阻塞**（send_message 立即返回）', () async {
    final String ready = member(approved: true);
    blocker = Completer<void>(); // 投递的 future 永不完成，模拟成员还在干活
    final Map<String, dynamic> result = await dispatcher.run(
      top.id,
      <String, dynamic>{
        'action': 'send_message',
        'target_member_id': ready,
        'message': '去做 A',
      },
    );
    expect(result['status'], 'sent');
    expect(delivered.single['agentId'], ready);
    expect(delivered.single['content'], '去做 A');
    expect(delivered.single['senderId'], top.id);
    final String logFile = p.join(
      temp.path,
      ready,
      '.tree',
      ready,
      '.self',
      'activity.log',
    );
    expect(File(logFile).readAsStringSync(), contains('[start(成员)]'));
    blocker!.complete();
  });

  test('message 工具：默认把接收方归集到**发起会话**（而不是 session_default）', () async {
    final String ready = member(approved: true);
    final ToolOutcome outcome = await MessageTool.run(
      ToolInvocation(
        id: 'call_1',
        name: MessageTool.name,
        arguments: <String, dynamic>{
          'action': 'send_message',
          'target_member_id': ready,
          'message': '去做 A',
        },
        agentId: top.id,
        sessionId: 'ses_team',
      ),
      dispatcher,
    );
    expect(outcome.isError, isFalse);
    expect(
      delivered.single['sessionId'],
      'ses_team',
      reason: '派活落在发起会话里，teammates 窗口（按当前会话过滤）才看得到成员进度',
    );
  });

  test('message 工具：显式 session_id 优先于发起会话', () async {
    final String ready = member(approved: true);
    await MessageTool.run(
      ToolInvocation(
        id: 'call_2',
        name: MessageTool.name,
        arguments: <String, dynamic>{
          'action': 'send_message',
          'target_member_id': ready,
          'message': '去做 B',
          'session_id': TreeStore.defaultSessionId,
        },
        agentId: top.id,
        sessionId: 'ses_team',
      ),
      dispatcher,
    );
    expect(delivered.single['sessionId'], TreeStore.defaultSessionId);
  });

  test('SSH 模式（本机拿不到工作目录）：日志照样写进该 agent 的 .self', () async {
    final String ready = member(approved: true);
    // 模拟 SSH 模式：workspaceDirOf 指不出本机目录，只有工作空间 IO 能写。
    final TeamMessageDispatcher remote = TeamMessageDispatcher(
      store: store,
      teams: teams,
      deliver:
          ({
            required String agentId,
            required String sessionId,
            required String content,
            String senderId = '',
            String senderName = '',
          }) => Future<void>.value(),
      workspaceDirOf: (String _) => '',
      ioFor: (String id) async =>
          TestPrivateWorkspaceIO(TestWorkspaceIO(p.join(temp.path, id)), id),
      startGrace: const Duration(milliseconds: 40),
      pollInterval: const Duration(milliseconds: 10),
    );
    final Map<String, dynamic> result = await remote.run(
      top.id,
      <String, dynamic>{
        'action': 'send_message',
        'target_member_id': ready,
        'message': '去做 C',
      },
    );
    expect(result['status'], 'sent');
    final String logFile = p.join(
      temp.path,
      ready,
      '.tree',
      ready,
      '.self',
      'activity.log',
    );
    expect(
      File(logFile).readAsStringSync(),
      contains('[start(成员)]'),
      reason: '远端工作空间也要有日志（真实路径 .tree/<agent_id>/.self/activity.log）',
    );
    // 读日志 API 同样走 IO：远端模式与本地同一个实现
    final Map<String, dynamic> read = await remote.readActivityLog(ready, lines: 10);
    expect(read['log'], contains('[start(成员)]'));
    expect(read['path'], '.self/activity.log');
  });

  test('SSH 模式：附件经工作空间 IO 投递（两侧都在远端，走本机中转）', () async {
    final String ready = member(approved: true);
    final List<Map<String, String>> got = <Map<String, String>>[];
    final TeamMessageDispatcher remote = TeamMessageDispatcher(
      store: store,
      teams: teams,
      deliver:
          ({
            required String agentId,
            required String sessionId,
            required String content,
            String senderId = '',
            String senderName = '',
          }) {
            got.add(<String, String>{'agentId': agentId, 'content': content});
            return Future<void>.value();
          },
      // 与 CLI 接线同口径：teamSshConfigFor 非空 ⇒ workspaceDirOf 给空串（远端拿不到本机目录）
      workspaceDirOf: (String _) => '',
      ioFor: (String id) async =>
          TestPrivateWorkspaceIO(TestWorkspaceIO(p.join(temp.path, id)), id),
      startGrace: const Duration(milliseconds: 40),
      pollInterval: const Duration(milliseconds: 10),
    );
    Directory(p.join(temp.path, top.id, 'docs')).createSync(recursive: true);
    File(p.join(temp.path, top.id, 'docs', 'a.txt')).writeAsStringSync('hello');

    final Map<String, dynamic> result = await remote.run(
      top.id,
      <String, dynamic>{
        'action': 'send_message',
        'target_member_id': ready,
        'message': '看附件',
        'files': <String>['docs/a.txt'],
      },
    );

    expect(result['status'], 'sent', reason: '消息本身照常送达');
    expect(got.single['agentId'], ready);
    expect(
      got.single['content'],
      contains('附件已投递 1 个'),
      reason: '远端工作空间同样经工作空间 IO 收到附件（不再回"未投递"）',
    );
    final Directory dest = Directory(p.join(temp.path, ready, '.input'));
    expect(dest.existsSync(), isTrue, reason: '落在接收方**自己的**工作空间里');
    final File copied = dest
        .listSync(recursive: true)
        .whereType<File>()
        .firstWhere((File f) => p.basename(f.path) == 'a.txt');
    expect(copied.readAsStringSync(), 'hello');
  });

  test('未接工作空间 IO：退回本机绝对路径 + AtomicFile（兜底不回归）', () async {
    final String ready = member(approved: true);
    final TeamMessageDispatcher localFallback = TeamMessageDispatcher(
      store: store,
      teams: teams,
      deliver:
          ({
            required String agentId,
            required String sessionId,
            required String content,
            String senderId = '',
            String senderName = '',
          }) => Future<void>.value(),
      workspaceDirOf: (String id) => p.join(temp.path, id),
      startGrace: const Duration(milliseconds: 40),
      pollInterval: const Duration(milliseconds: 10),
    );
    await localFallback.run(top.id, <String, dynamic>{
      'action': 'send_message',
      'target_member_id': ready,
      'message': '去做 D',
    });
    final String logFile = p.join(
      temp.path,
      ready,
      '.tree',
      ready,
      '.self',
      'activity.log',
    );
    expect(File(logFile).readAsStringSync(), contains('[start(成员)]'));
    final Map<String, dynamic> read = await localFallback.readActivityLog(ready);
    expect(read['log'], contains('[start(成员)]'));
  });

  test('寻址：未知目标 not_found；成员跨 TOP 被拒（cross_top_denied）', () async {
    final CoreAgent other = store.createAgent(name: '别的队');
    final Map<String, dynamic> unknown = await dispatcher.run(
      top.id,
      <String, dynamic>{
        'action': 'send_message',
        'target_member_id': '不存在',
        'message': 'x',
      },
    );
    expect(unknown['status'], 'error');
    expect(
      ((unknown['unknown'] as List<dynamic>).single
          as Map<String, dynamic>)['reason'],
      'not_found',
    );

    final String ready = member(approved: true);
    final Map<String, dynamic> cross = await dispatcher.run(
      ready,
      <String, dynamic>{
        'action': 'send_message',
        'target_member_id': other.name,
        'message': 'x',
      },
    );
    expect(cross['status'], 'error');
    expect(
      ((cross['unknown'] as List<dynamic>).single
          as Map<String, dynamic>)['reason'],
      'cross_top_denied',
    );
    expect(cross['hint'], contains('仅 TOP'));
  });

  test('一对多：target_ids 逐个投递，部分失败记为 partial', () async {
    final String a = member(name: '甲', approved: true);
    final String b = member(name: '乙');
    final Map<String, dynamic> result = await dispatcher.run(
      top.id,
      <String, dynamic>{
        'action': 'send_message',
        'target_ids': <String>[a, b],
        'message': '一起做',
      },
    );
    expect(result['status'], 'partial');
    expect((result['sent'] as List<dynamic>), <String>[a]);
    expect((result['rejected'] as List<dynamic>), hasLength(1));
  });

  test('broadcast：无直属 → no_recipients；有直属 → 只发给直属', () async {
    final Map<String, dynamic> empty = await dispatcher.run(
      top.id,
      <String, dynamic>{'action': 'broadcast', 'message': '大家好'},
    );
    expect(empty['status'], 'no_recipients');
    expect(empty['sent'], isEmpty, reason: '不得伪装成功');

    final String direct = member(name: '直属', approved: true);
    final String grand =
        teams.createMember(direct, <String, dynamic>{
              'action': 'create_member',
              'member_name': '孙',
            })['member_id']
            as String;
    teams.assignModel(
      topId: top.id,
      memberId: grand,
      body: <String, dynamic>{'model_id': 'demo', 'review_status': 'approved'},
    );
    final Map<String, dynamic> result = await dispatcher.run(
      top.id,
      <String, dynamic>{'action': 'broadcast', 'message': '大家好'},
    );
    // 只发给直属：孙成员即便已就绪也不会收到（不跨层级）
    expect(result['status'], 'broadcast');
    expect(result['recipients'], <String>[direct]);
    expect(delivered.single['agentId'], direct);
    expect(delivered.single['agentId'], isNot(grand));
  });

  test('wait_for：把成员这一轮的最后一段正文带回（旧轮正文不掺）', () async {
    final String worker = member(name: '干活的', approved: true);
    const String sid = 'ses_report';
    store.createSession(worker, sessionId: sid);
    // 基线：上一轮任务留下的旧正文（不能被当成本次结果）
    store.appendMessage(
      CoreMessage(
        id: 'm_old',
        agentId: worker,
        sessionId: sid,
        role: 'agent',
        content: '上一轮的旧结论：车道 G 还没开工',
        timestamp: DateTime.now().millisecondsSinceEpoch,
      ),
    );
    working.add(worker);
    final Future<Map<String, dynamic>> pending = dispatcher.run(
      top.id,
      <String, dynamic>{
        'action': 'wait_for',
        'target_member_ids': worker,
        'session_id': sid,
      },
    );
    await Future<void>.delayed(const Duration(milliseconds: 30));
    // 这一轮：思考 + 工具 + 最终正文，只有最后那条 agent 文本该被带回
    store.appendMessage(
      CoreMessage(
        id: 'm_think',
        agentId: worker,
        sessionId: sid,
        role: 'agent',
        content: '先跑 verify',
        timestamp: DateTime.now().millisecondsSinceEpoch,
        kind: 'thinking',
      ),
    );
    store.appendMessage(
      CoreMessage(
        id: 'm_tool',
        agentId: worker,
        sessionId: sid,
        role: 'agent',
        content: '',
        timestamp: DateTime.now().millisecondsSinceEpoch,
        kind: 'tool',
        toolName: 'terminal',
        toolResult: 'pnpm verify 绿',
      ),
    );
    store.appendMessage(
      CoreMessage(
        id: 'm_new',
        agentId: worker,
        sessionId: sid,
        role: 'agent',
        content: '车道 G 完成：pnpm verify 绿，冒烟通过。',
        timestamp: DateTime.now().millisecondsSinceEpoch,
      ),
    );
    working.remove(worker);
    final Map<String, dynamic> result = await pending;
    final Map<String, dynamic> view =
        (result['members'] as List<dynamic>).single as Map<String, dynamic>;
    expect(view['outcome'], 'completed');
    expect(view['report'], contains('pnpm verify 绿，冒烟通过'));
    expect(view['report'], isNot(contains('旧结论')), reason: '基线之前的旧正文不能掺进来');
    expect(view['report'], isNot(contains('先跑 verify')), reason: '思考不算正文');
    expect(result.containsKey('hint'), isFalse, reason: '有正文就不用额外提示');
  });

  test('wait_for：完成但没有正文 ⇒ 如实说明并给出下一步', () async {
    final String worker = member(name: '只调工具的', approved: true);
    working.add(worker);
    final Future<Map<String, dynamic>> pending = dispatcher.run(
      top.id,
      <String, dynamic>{'action': 'wait_for', 'target_member_ids': worker},
    );
    await Future<void>.delayed(const Duration(milliseconds: 30));
    working.remove(worker);
    final Map<String, dynamic> result = await pending;
    final Map<String, dynamic> view =
        (result['members'] as List<dynamic>).single as Map<String, dynamic>;
    expect(view['outcome'], 'completed');
    expect(view.containsKey('report'), isFalse, reason: '空正文不出键（回包要小）');
    expect(result['hint'], contains('没有产出文本正文'));
    expect(result['hint'], contains('send_message'));
  });

  test('wait_for：正文超限 ⇒ 首尾保留并标记 report_truncated', () async {
    final String worker = member(name: '话痨', approved: true);
    const String sid = 'ses_long';
    store.createSession(worker, sessionId: sid);
    working.add(worker);
    final Future<Map<String, dynamic>> pending = dispatcher.run(
      top.id,
      <String, dynamic>{
        'action': 'wait_for',
        'target_member_ids': worker,
        'session_id': sid,
      },
    );
    await Future<void>.delayed(const Duration(milliseconds: 30));
    final String head = '结论：全部绿。${'甲' * 3000}';
    final String tail = '${'乙' * 3000}遗留项：契约 C-2 尚未同步。';
    store.appendMessage(
      CoreMessage(
        id: 'm_long',
        agentId: worker,
        sessionId: sid,
        role: 'agent',
        content: '$head$tail',
        timestamp: DateTime.now().millisecondsSinceEpoch,
      ),
    );
    working.remove(worker);
    final Map<String, dynamic> result = await pending;
    final Map<String, dynamic> view =
        (result['members'] as List<dynamic>).single as Map<String, dynamic>;
    expect(view['report_truncated'], isTrue);
    final String report = view['report'] as String;
    expect(report, contains('结论：全部绿'), reason: '结论在第一段，要保留头');
    expect(report, contains('遗留项：契约 C-2'), reason: '遗留项在末尾，要保留尾');
    expect(report, contains('省略'), reason: '折叠处要写明省略了多少');
  });

  test(
    'wait_for：completed / never_started；静态时长上限已取消（timeout 参数不再生效）',
    () async {
      final String idleMember = member(name: '没开工', approved: true);
      final Map<String, dynamic> never = await dispatcher.run(
        top.id,
        <String, dynamic>{
          'action': 'wait_for',
          'target_member_ids': idleMember,
        },
      );
      expect(
        (never['members'] as List<dynamic>).single['outcome'],
        'never_started',
      );
      expect(never['partial'], isTrue, reason: '未接单也算未响应者（部分结果）');
      expect(never['liveness_lost'], isFalse, reason: '未接单不是心跳丢失');
      expect(
        (never['unresponsive'] as List<dynamic>).single['kind'],
        'not_started',
      );
      expect(
        never.containsKey('timed_out'),
        isFalse,
        reason: 'M9 §1.1：静态时长判据已取消，不再有 timed_out',
      );

      final String worker = member(name: '干活的', approved: true);
      working.add(worker);
      // 老参数 timeout=1 传进来也**不再有时长上限**：等成员真的做完才返回
      final Future<Map<String, dynamic>> pending = dispatcher.run(
        top.id,
        <String, dynamic>{
          'action': 'wait_for',
          'target_member_ids': worker,
          'timeout': 1,
        },
      );
      await Future<void>.delayed(const Duration(milliseconds: 1200));
      working.remove(worker);
      final Map<String, dynamic> done = await pending;
      expect((done['members'] as List<dynamic>).single['outcome'], 'completed');
      expect(done['partial'], isFalse);
      expect(done['completed'], <String>['干活的']);
      expect(
        (done['waited'] as num).toDouble(),
        greaterThan(1.0),
        reason: '超过旧的 1s 夹取仍继续等（静态上限已取消）',
      );
    },
  );

  test('wait_for：成员心跳丢失 ⇒ 返回已收集的部分结果 + 未响应者清单（不整体失败）', () async {
    final String finished = member(name: '干完的', approved: true);
    final String lost = member(name: '失联的', approved: true);
    working.addAll(<String>[finished, lost]);
    bool lostJudged = false;
    dispatcher.memberLiveness = (String agentId) => agentId == lost
        ? (lostJudged
              ? const MemberLivenessState.lost('成员进程已退出')
              : const MemberLivenessState.alive(detail: '在途生成'))
        : const MemberLivenessState.unknown();

    final Future<Map<String, dynamic>> pending = dispatcher.run(
      top.id,
      <String, dynamic>{
        'action': 'wait_for',
        'target_member_ids': '$finished,$lost',
      },
    );
    await Future<void>.delayed(const Duration(milliseconds: 60));
    working.remove(finished); // 干完的先收工
    lostJudged = true; // 另一个成员心跳丢失
    final Map<String, dynamic> result = await pending;

    expect(result.containsKey('error'), isFalse, reason: '部分结果不是整体失败');
    expect(result['partial'], isTrue);
    expect(result['liveness_lost'], isTrue);
    expect(result['completed'], <String>['干完的']);
    final Map<String, dynamic> lostView =
        (result['unresponsive'] as List<dynamic>).single
            as Map<String, dynamic>;
    expect(lostView['member_id'], lost);
    expect(lostView['kind'], 'heartbeat_lost');
    expect(lostView['reason'], contains('心跳丢失'));
    expect(lostView['reason'], contains('成员进程已退出'));
    final Map<String, dynamic> lostMember = (result['members'] as List<dynamic>)
        .cast<Map<String, dynamic>>()
        .firstWhere((Map<String, dynamic> m) => m['member_id'] == lost);
    expect(lostMember['outcome'], 'unresponsive');
    expect(lostMember['reason'], contains('心跳丢失'));
    expect(result['hint'], contains('部分结果'));
  });

  test('wait_for：连接心跳丢失 ⇒ 立刻按部分结果收口（不整体失败）', () async {
    final String worker = member(name: '干活的', approved: true);
    working.add(worker);
    final LivenessTracker link = LivenessTracker(
      label: 'WS 链路',
      interval: const Duration(seconds: 10),
      maxMisses: 1,
    );
    dispatcher.linkLiveness = link;
    link.recordMiss(); // 判链路失活

    final Map<String, dynamic> result = await dispatcher.run(
      top.id,
      <String, dynamic>{'action': 'wait_for', 'target_member_ids': worker},
    );
    expect(result.containsKey('error'), isFalse, reason: '不整体失败');
    expect(result['liveness_lost'], isTrue);
    expect(result['partial'], isTrue);
    final Map<String, dynamic> view =
        (result['unresponsive'] as List<dynamic>).single
            as Map<String, dynamic>;
    expect(view['kind'], 'heartbeat_lost');
    expect(view['reason'], contains('连接心跳丢失'));
    expect(
      (result['waited'] as num).toDouble(),
      lessThan(1.0),
      reason: '链路判死就收口，不空等',
    );
  });

  test('list_teams / list_members 与 team 工具同一实现（结构一致）', () async {
    member();
    final Map<String, dynamic> listed = await dispatcher.run(
      top.id,
      <String, dynamic>{'action': 'list_members'},
    );
    expect(listed['total'], 1);
    expect(listed['not_ready_count'], 1);
    expect(listed.containsKey('groups'), isTrue);
    final Map<String, dynamic> teamsResult = await dispatcher.run(
      top.id,
      <String, dynamic>{'action': 'list_teams'},
    );
    expect(teamsResult['total'], 1);
  });

  test('附件：复制到接收方 .input/<日期>/；越界路径不复制', () async {
    final String ready = member(approved: true);
    final String fromDir = p.join(temp.path, top.id);
    Directory(p.join(fromDir, 'docs')).createSync(recursive: true);
    File(p.join(fromDir, 'docs', 'a.txt')).writeAsStringSync('hello');
    final Map<String, dynamic> result = await dispatcher.run(
      top.id,
      <String, dynamic>{
        'action': 'send_message',
        'target_member_id': ready,
        'message': '看附件',
        'files': <String>['docs/a.txt', '../escape.txt'],
      },
    );
    expect(result['status'], 'sent');
    expect(delivered.single['content'], contains('附件已投递 1 个'));
    final Directory dest = Directory(p.join(temp.path, ready, '.input'));
    expect(dest.existsSync(), isTrue);
    final File copied = dest
        .listSync(recursive: true)
        .whereType<File>()
        .firstWhere((File f) => p.basename(f.path) == 'a.txt');
    expect(copied.readAsStringSync(), 'hello');
  });

  test('用户直发（sendFromUser）：未就绪 → success:false 且没有 auto_reply', () async {
    final String unready = member();
    final Map<String, dynamic> result = await dispatcher.sendFromUser(
      targetId: unready,
      content: '帮个忙',
      sessionId: TreeStore.defaultSessionId,
    );
    expect(result['success'], isFalse);
    expect(result['error'], contains('投递失败'));
    expect(delivered, isEmpty, reason: '用户自己发的消息不回传给任何人');

    final String ready = member(name: '就绪', approved: true);
    final Map<String, dynamic> ok = await dispatcher.sendFromUser(
      targetId: ready,
      content: '帮个忙',
      sessionId: TreeStore.defaultSessionId,
    );
    expect(ok['success'], isTrue);
    expect(delivered.single['agentId'], ready);
    expect(delivered.single['content'], '帮个忙', reason: '用户发送没有 [来自] 前缀');
  });

  test('cascadeIds：TOP 停整棵树，成员只停自己', () {
    final String a = member(name: '甲');
    final String b =
        teams.createMember(a, <String, dynamic>{
              'action': 'create_member',
              'member_name': '乙',
            })['member_id']
            as String;
    final List<String> tree = teams.cascadeIds(top.id);
    expect(tree.first, top.id, reason: '先自身');
    expect(tree.toSet(), <String>{top.id, a, b});
    expect(teams.cascadeIds(a), <String>[a]);
  });
}
