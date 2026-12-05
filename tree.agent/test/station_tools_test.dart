import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:tree_agent_loop/src/tool/station_tool_runner.dart';
import 'package:tree_agent_loop/src/tool/tool_run_registry.dart';
import 'package:tree_agent_loop/src/tool/tool_runner.dart';

import 'test_workspace_io.dart';

/// 执行站工具层：read/write/list/grep/terminal 全部经 station/command。
void main() {
  late Directory temp;
  late TestWorkspaceIO io;
  late List<Map<String, dynamic>> calls;

  StationToolRunner runnerFor({
    String agentId = 'agt',
    Future<ToolOutcome> Function(ToolInvocation invocation)? toolRuns,
  }) {
    Future<Map<String, dynamic>> client(
      String command,
      Map<String, dynamic> arguments,
      Map<String, dynamic> scope,
    ) async {
      calls.add(<String, dynamic>{
        'command': command,
        'arguments': arguments,
        'scope': scope,
      });
      switch (command) {
        case 'local.file.read':
          final content = await io.readFile(arguments['path'].toString());
          final int? count = (arguments['line_count'] as num?)?.toInt();
          // 与 local_executor 同口径：line_count 只回前 N 行（首行保留行尾的 \r）。
          final String text = count != null && count > 0
              ? content.text.split('\n').take(count).join('\n')
              : content.text;
          return <String, dynamic>{
            'path': arguments['path'],
            'content': text,
            'total_lines': content.text.split('\n').length,
            'start_line': 1,
            'truncated': false,
          };
        case 'local.file.write':
          final bytes = await io.writeFile(
            arguments['path'].toString(),
            arguments['content'].toString(),
          );
          return <String, dynamic>{'bytes_written': bytes};
        case 'local.file.list':
          final entries = await io.listFiles(
            relativePath: arguments['path'].toString(),
          );
          return <String, dynamic>{'entries': entries};
        case 'local.file.grep':
          return <String, dynamic>{
            'matches': <Map<String, dynamic>>[
              <String, dynamic>{'path': '.self/a.md', 'line': 1, 'text': '命中'},
            ],
          };
        case 'local.exec.command':
          return <String, dynamic>{
            'text': 'exit=0\nhello',
            'is_error': false,
          };
        default:
          throw StateError('未知命令：$command');
      }
    }
    return StationToolRunner(
      client: client,
      toolRunsRunner: toolRuns,
      scopeFor: (String agentId, String sessionId) => <String, dynamic>{
        'agent_id': agentId,
        'team_id': 'top',
        'mode_key': 'local',
        if (sessionId.isNotEmpty) 'session_id': sessionId,
      },
    );
  }

  setUp(() {
    temp = Directory.systemTemp.createTempSync('tree_agent_tools_');
    io = TestWorkspaceIO(temp.path);
    calls = <Map<String, dynamic>>[];
  });

  tearDown(() {
    try {
      if (temp.existsSync()) temp.deleteSync(recursive: true);
    } catch (_) {}
  });

  test('specs：read/write/list/grep/terminal 都声明', () {
    final StationToolRunner runner = runnerFor();
    final names = runner
        .specsFor(agentId: 'agt', sessionId: 'session_default')
        .map((ToolSpec spec) => spec.name)
        .toList();
    expect(names, <String>['read', 'write', 'list', 'grep', 'terminal', 'edit']);
  });

  test('terminal schema：purpose 为必填，供 UI 行内展示', () {
    final ToolSpec terminal = runnerFor()
        .specsFor(agentId: 'agt', sessionId: 'session_default')
        .firstWhere((ToolSpec spec) => spec.name == 'terminal');
    final Map<String, dynamic> parameters = terminal.parameters;
    final Map<String, dynamic> properties =
        (parameters['properties'] as Map).cast<String, dynamic>();
    expect(properties.containsKey('purpose'), isTrue);
    expect(parameters['required'], containsAll(<String>['purpose', 'command']));
  });

  test('工具执行期间登记到运行中登记表，结束后收掉（右栏可见）', () async {
    final ToolRunRegistry registry = ToolRunRegistry();
    final Completer<void> gate = Completer<void>();
    final StationToolRunner runner = StationToolRunner(
      client: (String command, Map<String, dynamic> arguments,
          Map<String, dynamic> scope) async {
        if (command == 'local.file.grep') await gate.future;
        return <String, dynamic>{'matches': <Map<String, dynamic>>[]};
      },
      scopeFor: (String agentId, String sessionId) => <String, dynamic>{
        'agent_id': agentId,
        'mode_key': 'local',
      },
      toolRuns: registry,
    );
    final Future<ToolOutcome> pending = runner.run(
      const ToolInvocation(
        id: 'call_1',
        name: 'grep',
        arguments: <String, dynamic>{'pattern': 'needle'},
        agentId: 'agt',
        sessionId: 'ses',
      ),
    );
    await Future<void>.delayed(Duration.zero);
    expect(registry.list().single.tool, 'grep');
    expect(registry.list().single.agentId, 'agt');
    gate.complete();
    await pending;
    expect(registry.length, 0, reason: '工具返回后登记项必须收掉');
  });

  test('edit：唯一匹配替换；重复匹配需 replace_all', () async {
    final StationToolRunner runner = runnerFor();
    await io.writeFile('notes/a.md', 'alpha beta alpha');
    final ToolOutcome unique = await runner.run(
      const ToolInvocation(
        id: 'e1',
        name: 'edit',
        arguments: <String, dynamic>{
          'file_path': 'notes/a.md',
          'old_text': 'beta',
          'new_text': 'BETA',
        },
        agentId: 'agt',
        sessionId: 'session_default',
      ),
    );
    expect(unique.isError, isFalse, reason: unique.content);
    expect(File(p.join(temp.path, 'notes', 'a.md')).readAsStringSync(), 'alpha BETA alpha');

    final ToolOutcome ambiguous = await runner.run(
      const ToolInvocation(
        id: 'e2',
        name: 'edit',
        arguments: <String, dynamic>{
          'file_path': 'notes/a.md',
          'old_text': 'alpha',
          'new_text': 'A',
        },
        agentId: 'agt',
        sessionId: 'session_default',
      ),
    );
    expect(ambiguous.isError, isTrue);
    expect(ambiguous.content, contains('2 次'));

    final ToolOutcome all = await runner.run(
      const ToolInvocation(
        id: 'e3',
        name: 'edit',
        arguments: <String, dynamic>{
          'file_path': 'notes/a.md',
          'old_text': 'alpha',
          'new_text': 'A',
          'replace_all': true,
        },
        agentId: 'agt',
        sessionId: 'session_default',
      ),
    );
    expect(all.isError, isFalse, reason: all.content);
    expect(File(p.join(temp.path, 'notes', 'a.md')).readAsStringSync(), 'A BETA A');
  });

  test('edit/write：CRLF 文件用 LF 片段编辑，写回仍是纯 CRLF', () async {
    final StationToolRunner runner = runnerFor();
    final File file = File(p.join(temp.path, 'notes', 'crlf.md'));
    await io.writeFile('notes/crlf.md', 'one\r\ntwo\r\nthree\r\n');

    final ToolOutcome edited = await runner.run(
      const ToolInvocation(
        id: 'e4',
        name: 'edit',
        arguments: <String, dynamic>{
          'file_path': 'notes/crlf.md',
          'old_text': 'one\ntwo',
          'new_text': 'ONE\nTWO',
        },
        agentId: 'agt',
        sessionId: 'session_default',
      ),
    );
    expect(edited.isError, isFalse, reason: edited.content);
    final String afterEdit = file.readAsStringSync();
    expect(afterEdit, 'ONE\r\nTWO\r\nthree\r\n');
    expect(
      afterEdit.replaceAll('\r\n', '').contains('\n'),
      isFalse,
      reason: '写回后不允许出现裸 LF（行尾混排）',
    );

    final ToolOutcome written = await runner.run(
      const ToolInvocation(
        id: 'w4',
        name: 'write',
        arguments: <String, dynamic>{
          'path': 'notes/crlf.md',
          'content': 'x\ny\n',
        },
        agentId: 'agt',
        sessionId: 'session_default',
      ),
    );
    expect(written.isError, isFalse, reason: written.content);
    expect(file.readAsStringSync(), 'x\r\ny\r\n');

    // 新文件没有"已有风格"可沿用：按模型给的原文（LF）照写。
    final ToolOutcome created = await runner.run(
      const ToolInvocation(
        id: 'w5',
        name: 'write',
        arguments: <String, dynamic>{
          'path': 'notes/new.md',
          'content': 'x\ny\n',
        },
        agentId: 'agt',
        sessionId: 'session_default',
      ),
    );
    expect(created.isError, isFalse, reason: created.content);
    expect(
      File(p.join(temp.path, 'notes', 'new.md')).readAsStringSync(),
      'x\ny\n',
    );
  });

  test('terminal：hook 参数透传到执行器', () async {
    final StationToolRunner runner = runnerFor();
    await runner.run(
      const ToolInvocation(
        id: 't9',
        name: 'terminal',
        arguments: <String, dynamic>{'command': 'x', 'hook': true},
        agentId: 'agt',
        sessionId: 'session_default',
      ),
    );
    final Map<String, dynamic> last = calls.last;
    expect(last['command'], 'local.exec.command');
    expect((last['arguments'] as Map)['hook'], isTrue);
  });

  test('tool_runs：接线后进工具表，执行落到回调', () async {
    final StationToolRunner runner = runnerFor(
      toolRuns: (ToolInvocation invocation) async =>
          ToolOutcome('runs: ${invocation.arguments['action']}'),
    );
    final List<String> names = runner
        .specsFor(agentId: 'agt', sessionId: 'session_default')
        .map((ToolSpec spec) => spec.name)
        .toList();
    expect(names, contains('tool_runs'));
    final ToolOutcome outcome = await runner.run(
      const ToolInvocation(
        id: 'r1',
        name: 'tool_runs',
        arguments: <String, dynamic>{'action': 'list'},
        agentId: 'agt',
        sessionId: 'session_default',
      ),
    );
    expect(outcome.content, 'runs: list');
  });

  test('read/write/list：经执行站读写工作空间，scope 带身份', () async {
    final StationToolRunner runner = runnerFor();
    final ToolOutcome written = await runner.run(
      const ToolInvocation(
        id: 't1',
        name: 'write',
        arguments: <String, dynamic>{'path': '.self/a.md', 'content': 'hello'},
        agentId: 'agt',
        sessionId: 'session_default',
      ),
    );
    expect(written.isError, isFalse);
    expect(File(p.join(temp.path, '.self', 'a.md')).readAsStringSync(), 'hello');

    final ToolOutcome read = await runner.run(
      const ToolInvocation(
        id: 't2',
        name: 'read',
        arguments: <String, dynamic>{'path': '.self/a.md'},
        agentId: 'agt',
        sessionId: 'session_default',
      ),
    );
    expect(read.content, 'hello');

    final ToolOutcome listed = await runner.run(
      const ToolInvocation(
        id: 't3',
        name: 'list',
        arguments: <String, dynamic>{'path': '.self'},
        agentId: 'agt',
        sessionId: 'session_default',
      ),
    );
    expect(listed.content, contains('a.md'));
    expect(calls.first['scope'], <String, dynamic>{
      'agent_id': 'agt',
      'team_id': 'top',
      'mode_key': 'local',
      'session_id': 'session_default',
    });
  });

  group('read：「没有文本」不等于「空文件」', () {
    // 2026-11-21 的真实事故：一张 11 KB 的 PNG 被 read 报成「（空文件）」，
    // agent 于是对用户说"这文件读出来是空的"。执行站对非 UTF-8 的内容把字节放
    // 在 base64 里、content 留空；start_line 越过末尾也是同一种形态。三种情况
    // 必须分开说，否则错的是**提示本身**。
    StationToolRunner runnerReturning(Map<String, dynamic> payload) =>
        StationToolRunner(
          client: (String command, Map<String, dynamic> arguments,
                  Map<String, dynamic> scope) =>
              Future<Map<String, dynamic>>.value(payload),
          scopeFor: (String agentId, String sessionId) => <String, dynamic>{
            'agent_id': agentId,
            'mode_key': 'local',
          },
        );

    Future<ToolOutcome> readWith(Map<String, dynamic> payload) =>
        runnerReturning(payload).run(
          const ToolInvocation(
            id: 'r1',
            name: 'read',
            arguments: <String, dynamic>{'path': '.input/a.png'},
            agentId: 'agt',
            sessionId: 'session_default',
          ),
        );

    test('二进制（PNG）：说清是二进制与字节数，绝不再说「空文件」', () async {
      final ToolOutcome outcome = await readWith(<String, dynamic>{
        'path': '.input/a.png',
        'size': 11047,
        'content': '',
        'total_lines': 0,
        'start_line': 1,
        'truncated': false,
        'base64': 'iVBORw0KGgo=',
      });
      expect(outcome.isError, isFalse, reason: outcome.content);
      expect(outcome.content, contains('二进制'));
      expect(outcome.content, contains('11047 字节'));
      expect(outcome.content, contains('不是空文件'));
      expect(
        outcome.content,
        isNot(contains('（空文件）')),
        reason: '模型会照着假信息继续往下编，这条不许回退',
      );
    });


    test('带 offset / length：走按字节通道，回 base64 分块与 eof', () async {
      final List<Map<String, dynamic>> args = <Map<String, dynamic>>[];
      final StationToolRunner runner = StationToolRunner(
        client: (String command, Map<String, dynamic> arguments,
            Map<String, dynamic> scope) async {
          args.add(arguments);
          return <String, dynamic>{
            'path': 'bin/a.dat',
            'base64': base64Encode(<int>[1, 2, 3, 4]),
            'offset': 0,
            'size': 10,
            'eof': false,
          };
        },
        scopeFor: (String agentId, String sessionId) => <String, dynamic>{
          'agent_id': agentId,
          'mode_key': 'local',
        },
      );
      final ToolOutcome outcome = await runner.run(
        const ToolInvocation(
          id: 'r2',
          name: 'read',
          arguments: <String, dynamic>{
            'path': 'bin/a.dat',
            'offset': 0,
            'length': 4,
          },
          agentId: 'agt',
          sessionId: 'session_default',
        ),
      );
      expect(args.single['raw'], isTrue, reason: '必须走执行站的按字节通道');
      expect(args.single['offset'], 0);
      expect(args.single['length'], 4);
      expect(outcome.content, contains('二进制分块'));
      expect(outcome.content, contains('本块 4 字节'));
      expect(outcome.content, contains('文件共 10 字节'));
      expect(outcome.content, contains('eof=false'));
      expect(outcome.content, contains(base64Encode(<int>[1, 2, 3, 4])));
      expect(outcome.images, isEmpty, reason: '按字节取的是原文，不是给模型看的图像');
    });

    test('读到图片：报格式与宽高，并把路径交给引擎（images）', () async {
      // 真 PNG 头：8 字节签名 + IHDR（808×88）
      const int w = 808, h = 88;
      final Uint8List png = Uint8List.fromList(<int>[
        0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A,
        0x00, 0x00, 0x00, 0x0D,
        0x49, 0x48, 0x44, 0x52,
        (w >> 24) & 0xFF, (w >> 16) & 0xFF, (w >> 8) & 0xFF, w & 0xFF,
        (h >> 24) & 0xFF, (h >> 16) & 0xFF, (h >> 8) & 0xFF, h & 0xFF,
        8, 6, 0, 0, 0,
      ]);
      final ToolOutcome outcome = await readWith(<String, dynamic>{
        'path': '.input/a.png',
        'size': png.length,
        'content': '',
        'total_lines': 0,
        'start_line': 1,
        'truncated': false,
        'base64': base64Encode(png),
      });
      expect(outcome.isError, isFalse, reason: outcome.content);
      expect(outcome.content, contains('图像'));
      expect(outcome.content, contains('PNG 808×88'));
      expect(outcome.images, hasLength(1), reason: '这张图要交给引擎');
      expect(outcome.images.single.path, '.input/a.png');
      expect(outcome.images.single.mime, 'image/png');
      expect(
        outcome.images.single.base64,
        base64Encode(png),
        reason: '**字节要一起带上**：它要落进会话库，后面轮次回放时模型还得能看见',
      );
      expect(outcome.content, isNot(contains('（空文件）')));
    });

    test('读到音频（WAV）：交给引擎（media），不揣字节', () async {
      // RIFF....WAVE 头（12 字节），足够按魔数认成音频
      final Uint8List wav = Uint8List.fromList(<int>[
        0x52, 0x49, 0x46, 0x46, 0x24, 0x00, 0x00, 0x00,
        0x57, 0x41, 0x56, 0x45,
      ]);
      final ToolOutcome outcome = await runnerReturning(<String, dynamic>{
        'path': '.input/a.wav',
        'size': wav.length,
        'content': '',
        'total_lines': 0,
        'start_line': 1,
        'truncated': false,
        'base64': base64Encode(wav),
      }).run(
        const ToolInvocation(
          id: 'r1',
          name: 'read',
          arguments: <String, dynamic>{'path': '.input/a.wav'},
          agentId: 'agt',
          sessionId: 'session_default',
        ),
      );
      expect(outcome.isError, isFalse, reason: outcome.content);
      expect(outcome.content, contains('音频'));
      expect(outcome.images, isEmpty, reason: '音频不是图像，不该进图像载荷');
      expect(outcome.media, hasLength(1), reason: '媒体要交给引擎按能力位送达');
      expect(outcome.media.single.path, '.input/a.wav');
      expect(outcome.media.single.kind, 'audio');
      expect(outcome.media.single.mime, 'audio/wav');
      expect(outcome.media.single.size, wav.length);
      expect(outcome.media.single.toJson().containsKey('base64'), isFalse);
    });

    test('读到视频（MP4）：media.kind = video', () async {
      final Uint8List mp4 = Uint8List.fromList(<int>[
        0x00, 0x00, 0x00, 0x18, // box size
        0x66, 0x74, 0x79, 0x70, // ftyp
        0x69, 0x73, 0x6F, 0x6D, // isom
      ]);
      final ToolOutcome outcome = await runnerReturning(<String, dynamic>{
        'path': '.input/a.mp4',
        'size': mp4.length,
        'content': '',
        'total_lines': 0,
        'start_line': 1,
        'truncated': false,
        'base64': base64Encode(mp4),
      }).run(
        const ToolInvocation(
          id: 'r1',
          name: 'read',
          arguments: <String, dynamic>{'path': '.input/a.mp4'},
          agentId: 'agt',
          sessionId: 'session_default',
        ),
      );
      expect(outcome.content, contains('视频'));
      expect(outcome.media.single.kind, 'video');
      expect(outcome.media.single.mime, 'video/mp4');
    });

    test('真正的空文件：保留「（空文件）」，并给出 0 字节', () async {
      final ToolOutcome outcome = await readWith(<String, dynamic>{
        'path': '.self/empty.md',
        'size': 0,
        'content': '',
        'total_lines': 0,
        'start_line': 1,
        'truncated': false,
      });
      expect(outcome.content, contains('（空文件）'));
      expect(outcome.content, contains('0 字节'));
    });

    test('start_line 越过末尾：报越界并要求改小，不叫空文件', () async {
      final ToolOutcome outcome = await readWith(<String, dynamic>{
        'path': '.self/big.md',
        'size': 9000,
        'content': '',
        'total_lines': 520,
        'start_line': 520,
        'truncated': false,
      });
      expect(outcome.isError, isTrue);
      expect(outcome.content, contains('越界'));
      expect(outcome.content, contains('520 行'));
      expect(outcome.content, isNot(contains('（空文件）')));
    });

    test('只读到一段（truncated）：如实标注行数与字节数', () async {
      final ToolOutcome outcome = await readWith(<String, dynamic>{
        'path': '.self/big.md',
        'size': 4096,
        'content': 'a\nb\n',
        'total_lines': 900,
        'start_line': 1,
        'truncated': true,
      });
      expect(outcome.content, startsWith('a\nb\n'));
      expect(outcome.content, contains('已截断'));
      expect(outcome.content, contains('900 行'));
      expect(outcome.content, contains('4096 字节'));
    });

    test('正常读到文本：原样返回，不加任何包装', () async {
      final ToolOutcome outcome = await readWith(<String, dynamic>{
        'path': '.self/a.md',
        'size': 5,
        'content': 'hello',
        'total_lines': 1,
        'start_line': 1,
        'truncated': false,
      });
      expect(outcome.content, 'hello');
    });
  });

  test('grep / terminal：回包格式化成模型可读文本', () async {
    final StationToolRunner runner = runnerFor();
    final ToolOutcome grep = await runner.run(
      const ToolInvocation(
        id: 't4',
        name: 'grep',
        arguments: <String, dynamic>{'pattern': '命中'},
        agentId: 'agt',
        sessionId: 'session_default',
      ),
    );
    expect(grep.content, contains('.self/a.md:1: 命中'));

    final ToolOutcome terminal = await runner.run(
      const ToolInvocation(
        id: 't5',
        name: 'terminal',
        arguments: <String, dynamic>{'command': 'echo hello'},
        agentId: 'agt',
        sessionId: 'session_default',
      ),
    );
    expect(terminal.isError, isFalse);
    expect(terminal.content, contains('hello'));
  });

  test('参数缺失给可读错误；执行站异常收敛成工具错误', () async {
    final StationToolRunner runner = StationToolRunner(
      client: (String command, Map<String, dynamic> arguments, Map<String, dynamic> scope) async {
        throw StateError('station down');
      },
      scopeFor: (String agentId, String sessionId) => <String, dynamic>{'agent_id': agentId},
    );
    expect(
      (await runner.run(
        const ToolInvocation(
          id: 't6',
          name: 'read',
          arguments: <String, dynamic>{},
          agentId: 'agt',
          sessionId: 's',
        ),
      )).isError,
      isTrue,
    );
    final ToolOutcome failed = await runner.run(
      const ToolInvocation(
        id: 't7',
        name: 'read',
        arguments: <String, dynamic>{'path': 'x'},
        agentId: 'agt',
        sessionId: 's',
      ),
    );
    expect(failed.isError, isTrue);
    expect(failed.content, contains('station down'));
  });
}