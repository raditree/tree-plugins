import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

import '../agent/private_paths.dart';
import '../workspace/workspace_io.dart';
import 'global_prompt_file.dart';

/// 全局系统提示词（`<数据根>/config/system_prompt.md`）：读取、播种、保存、迁移。
///
/// 用户 2026-12-12 拍板（P5/P6/Q2）之后，它**不再是"每个 agent 一份"**：
/// 全局一份给所有 agent 共用，agent 自己的 `system_prompt` 追加在后槽里。
/// 旧位置（`.tree/<agent>/.self/system_prompt.md`）只作为迁移源存在。
///
/// 从核心 `system_prompt_file.dart` 平移的**最小集**（reset / refresh / seed），
/// 不改写用户文件；重置前先备份 `.bak.<n>`。
class PromptResetResult {
  const PromptResetResult({
    required this.path,
    this.backup = '',
    this.restored = false,
  });
  final String path;
  final String backup;
  final bool restored;
  Map<String, dynamic> toJson() => <String, dynamic>{
    'path': path,
    'backup': backup,
    'restored': restored,
  };
}

class SystemPromptStore {
  SystemPromptStore({this.ioFor, this.log});

  final Future<WorkspaceIO?> Function(String agentId)? ioFor;
  final void Function(String message)? log;
  /// 全局提示词文件路径。
  ///
  /// 用户 2026-12-12 拍板（P5）：内置系统提示词是**用户数据**，不再放
  /// `.tree/<agent>/.self/`——那是 agent 私有状态，卸载 agent 就跟着没了，
  /// 也不该被当成"每个 agent 一份"（它是所有 agent 共用的约定）。
  ///
  /// [dataRoot] 为空 => 退回旧的按 agent 布局（单测与"还没接线"的早期启动路径）；
  /// 接线后核心一定给得出数据根，所以线上不会走到退路。
  static String promptPathFor(String agentId, {String dataRoot = ''}) =>
      dataRoot.trim().isEmpty
          ? '${privateSelfDir(agentId)}/system_prompt.md'
          : globalPromptPath(dataRoot);

  /// 旧位置（迁移源）：`.tree/<agent_id>/.self/system_prompt.md`。
  static String legacyPromptPathFor(String agentId) =>
      '${privateSelfDir(agentId)}/system_prompt.md';

  final Map<String, String> _cache = <String, String>{};
  final Map<String, String> _cachedGlobal = <String, String>{};

  /// 数据根（接线时给；空 = 走旧的按 agent 布局）。
  String dataRoot = '';

  /// 旧文件迁移是否已尝试过（每进程一次）。
  bool _migrated = false;

  Future<String?> read(String agentId, WorkspaceIO io) async {
    if (dataRoot.trim().isNotEmpty) return readGlobalPrompt(dataRoot);
    try {
      final FileContent content = await io.readFile(promptPathFor(agentId));
      return content.text;
    } catch (_) {
      return null;
    }
  }

  Future<bool> seedIfMissing(String agentId, WorkspaceIO io) async {
    if (await read(agentId, io) != null) return false;
    if (dataRoot.trim().isNotEmpty) {
      await writeGlobalPrompt(dataRoot, defaultSystemPromptSeed);
      return true;
    }
    await io.writeFile(promptPathFor(agentId), defaultSystemPromptSeed);
    return true;
  }

  /// 同步读缓存（提示词拼装是同步的，见 `systemPromptFileProvider` 的契约）。
  ///
  /// 空串 = 还没预热过（本会话第一次快照重建之前）——此时不注入基础段，行为与
  /// 接线前逐字一致；预热在 `ConversationService.promptStatePrewarm` 里 await。
  ///
  /// **接线数据根后所有 agent 共用同一份**：`_cache` 按 agent 存只是为了不改旧
  /// 调用方，值其实来自同一个文件（`_cachedGlobal`）。
  String cached(String agentId) => dataRoot.trim().isEmpty
      ? (_cache[agentId] ?? '')
      : (_cachedGlobal[''] ?? '');

  /// 写一份全局提示词并刷新缓存（设置页保存走这里）。
  ///
  /// 先备份旧内容成 `.bak.<n>` 再原子写——这份文件是**唯一**真源，
  /// 用户手滑一次就全丢，备份比"省一次 IO"值钱。
  Future<PromptResetResult> save(String text) async {
    final String root = dataRoot.trim();
    if (root.isEmpty) return const PromptResetResult(path: '', restored: false);
    final String? existing = await readGlobalPrompt(root);
    String backup = '';
    if (existing != null) {
      final int index = await nextBackupIndex(root);
      backup = globalPromptBackupPath(root, index);
      try {
        await File(backup).parent.create(recursive: true);
        await File(backup).writeAsString(existing, flush: true);
      } catch (error) {
        log?.call('备份全局提示词失败（$backup）：$error');
        backup = '';
      }
    }
    await writeGlobalPrompt(root, text);
    _cachedGlobal[''] = stripHtmlComments(text).trim();
    return PromptResetResult(
      path: globalPromptPath(root),
      backup: backup,
      restored: true,
    );
  }

  /// 把旧位置（`.tree/<agent>/.self/system_prompt.md`）里**非出厂模板**的内容
  /// 迁到数据根那份全局文件。
  ///
  /// 用户 2026-12-12 拍板 Q2：**只迁非出厂**、其余留 `.bak` 不删。
  ///
  /// 为什么"出厂模板不迁"：那些文件里躺的基本都是播种时写进去的
  /// [defaultSystemPromptSeed]（接线之前它写了没人读）。把它当用户内容迁过去，
  /// 等于把一份**旧的**出厂文本升级成"用户亲手写的"——从此它再也跟不上代码里的
  /// 改动（`known-issues` #5 说的正是这个坑）。
  ///
  /// 每个旧文件都留一份 `.bak.<n>`（**不删原文件**：用户可能还想自己看一眼）。
  /// 只在新全局文件**不存在**时执行（已经在用的文件绝不被覆盖）。
  Future<List<PromptMigration>> migrateLegacyIfNeeded(
    List<String> agentIds,
    Future<WorkspaceIO?> Function(String agentId) ioFor,
  ) async {
    final String root = dataRoot.trim();
    if (root.isEmpty) return const <PromptMigration>[];
    final List<PromptMigration> done = <PromptMigration>[];
    if (_migrated) return done;
    _migrated = true;
    try {
      if (await readGlobalPrompt(root) != null) return done; // 已在用，绝不覆盖
      for (final String agentId in agentIds) {
        try {
          final WorkspaceIO? io = await ioFor(agentId);
          if (io == null) continue;
          final String path = legacyPromptPathFor(agentId);
          FileContent content;
          try {
            content = await io.readFile(path);
          } catch (_) {
            continue; // 这个 agent 没有旧文件
          }
          final String text = content.text;
          final String normalized = stripHtmlComments(text).trim();
          // 出厂判据：认**任何一版**出厂种子，不只是当前这一版（见 isFactorySeed 的说明）
          final bool isFactory =
              normalized.isEmpty || isFactorySeed(normalized);
          // 无论迁不迁，旧文件都留一份备份（用户可能还想自己看）
          String backup = '';
          try {
            final int index = await _nextBackupIndex(io, path);
            backup = '$path.bak.$index';
            await io.writeFile(backup, text);
          } catch (error) {
            log?.call('备份旧提示词失败（$path）：$error');
          }
          if (isFactory) {
            done.add(
              PromptMigration(
                agentId: agentId,
                source: path,
                migrated: false,
                backup: backup,
                reason: '仍是出厂模板（迁过去等于把旧出厂文本冒充成用户内容）',
              ),
            );
            continue;
          }
          // 第一份非出厂内容成为全局提示词；后续的**追加**在后面（一段都不丢）
          //
          // **同内容去重**：多份旧文件内容逐字相同时只留一份。它们是"同一个用户
          // 内容在多台/多个工作空间各放了一份"的常态（尤其旧出厂种子被误判为
          // 用户内容时），逐份追加只会把同一段文字摞成 N 遍
          // （known-issues #60：5 份 4214 字的同一文本摞成 5 遍）。
          final String? current = await readGlobalPrompt(root);
          final String trimmed = text.trim();
          final bool duplicate =
              current != null && current.contains(trimmed);
          final String next = current == null
              ? text
              : (duplicate
                  ? current
                  : '${current.trimRight()}\n\n$trimmed');
          if (!duplicate) await writeGlobalPrompt(root, next);
          done.add(
            PromptMigration(
              agentId: agentId,
              source: path,
              migrated: true,
              backup: backup,
              reason: duplicate ? '内容与已有的全局提示词逐字相同，不重复追加' : '',
            ),
          );
        } catch (error) {
          log?.call('迁移旧提示词失败（$agentId）：$error');
        }
      }
      final String? written = await readGlobalPrompt(root);
      if (written != null) {
        _cachedGlobal[''] = stripHtmlComments(written).trim();
      }
      if (done.isNotEmpty) {
        log?.call(
          '系统提示词迁移：'
          '${done.map((PromptMigration m) => m.toString()).join('；')}',
        );
      }
    } catch (error) {
      _migrated = false; // 失败允许下次再试
      log?.call('系统提示词迁移整体失败：$error');
    }
    return done;
  }

  /// 旧版出厂模板的特征：带 Spec 强制口径（`## Spec 维护` + `spec select`）。
  ///
  /// 为什么要认它：这份文件在**接线之前是"写了没人读"的**，里面躺的基本都是出厂模板。
  /// 接线之后它会真的进提示词，若不迁移就等于把已经废弃的 Spec 强制口径灌回给 agent
  /// （用户 2026-11-29：90% 的场景不给 agent 挂规范）。所以只认"仍是出厂模板"这一种，
  /// 用户自己改过的内容一律不动。
  static bool _isLegacyDefaultSeed(String text) =>
      text.contains('## Spec 维护') && text.contains('spec select');

  /// **严格**判据：这一份文本是不是某一版出厂种子（逐字相等的那一层）。
  ///
  /// 用于「要不要用当前出厂内容**覆盖**这份文件」——覆盖会丢内容，所以只认
  /// 指纹白名单与 Spec 旧模板，不做任何结构推测。
  static bool isFactorySeedVersion(String normalized) {
    final String text = normalized.trim();
    if (text.isEmpty) return true;
    return kFactorySeedSha256.contains(_sha256(text)) ||
        _isLegacyDefaultSeed(text);
  }

  /// **宽松**判据：这份旧文件该不该被当成"出厂内容、因而不要迁进全局提示词"。
  ///
  /// 用于 [migrateLegacyIfNeeded]。比 [isFactorySeedVersion] 多一条结构兜底：
  /// 认不出的历史版本（白名单没登记、又从核心仓平移过来的那几版）也按出厂处理，
  /// 因为迁移的代价是**不可逆的污染全局提示词**（重复、段序错乱），而漏迁一份
  /// 真用户内容只是少迁一次（用户仍可手动粘贴）。错在两个方向的代价不对等。
  static bool isFactorySeed(String normalized) {
    if (isFactorySeedVersion(normalized)) return true;
    final String text = normalized.trim();
    if (!kFactorySeedShapes.every(text.contains)) return false;
    // 骨架齐全但明显更长 ⇒ 用户在出厂种子上加了自己的话，算用户内容。
    return text.length <= kFactorySeedMaxLength;
  }

  static String _sha256(String text) =>
      sha256.convert(utf8.encode(text)).toString();

  /// 历史各版出厂种子的 sha256（文本用 [stripHtmlComments] + `trim` 归一后计算）。
  ///
  /// **改 [defaultSystemPromptSeed] 必须把新指纹加进来**，否则旧版本文件会在下一个
  /// 用户机器上重演 #60。由 `test/prompt_store_test.dart` 的用例钉住"当前种子的指纹
  /// 一定在本表里"，漏加会红。
  ///
  /// 取值来源：插件仓 `tree.agent/lib/src/settings/prompt_store.dart` 的每一次
  /// `defaultSystemPromptSeed` 改动（2026-10-25 ~ 至今，共 6 版）。
  static const Set<String> kFactorySeedSha256 = <String>{
    'ab43a40779f4c97fcb7f69dfc9d3e48fb0cfd97fbaf263d136d5fb9189c4f7ab', // db0029e
    '252cc3cff1b8ca239199771b8a5e5011d39b40e605cec781fc36840b23ea29d3', // 55d2c19
    '52e2714406b97c91d112cf59d07a41161e50c1f45f80f6941f7337a145f9adfe', // 4b974ca / a582897
    '7249db3b570edd6d5b3d6a4c8d1c9779c0b4900efebd556593286d4ba5f8fa33', // f59485a
    '03e768997073d38d1c6e3f0e8ec4661e4f4a2caacb7342018de611c1b5d9be70', // 20b9bbb
    '59e632cbaab343dead745d8db1d7f9f78ec81b40a0d0e2afece70d545d998487', // a2c9266 / d60d288
    'a361cbc7e3a4bcfae06b9c95bf16c181d4461e46a3219a8bef3a0280fa2998dc', // 当前（种子带 <!-- tree:env -->）
  };

  /// 出厂种子各版共有的章节骨架（结构指纹兜底，见 [isFactorySeed] 第 2 条）。
  static const List<String> kFactorySeedShapes = <String>[
    '## 角色权威与行为准则',
    '## 安全与边界护栏',
    '## 需求 → 工具路由',
    '## 进度管理纪律（todo 须增量更新）',
    '## 工具反馈 [Warning] 负责规则',
  ];

  /// 骨架齐全时仍算作"出厂"的长度上限（历史最大版 4594 字符，留一倍余量）。
  ///
  /// 超出的多半是"用户在出厂种子后面加了自己的话"——那种算用户内容，必须迁。
  static const int kFactorySeedMaxLength = 9000;

  Future<String> refresh(String agentId) async {
    // 数据根模式下**不需要工作空间 IO**：文件在数据根里，直接读。
    // 老布局（dataRoot 空）仍走 ioFor，行为与接线前逐字一致。
    if (dataRoot.trim().isNotEmpty) {
      try {
        final String? text = await readGlobalPrompt(dataRoot);
        if (text == null) {
          // 缺失 = 还没播种。这里**不写**：写出厂内容是 seedIfMissing 的职责，
          // 而 refresh 会在预热路径里被反复调用，不该顺手产生副作用。
          _cachedGlobal[''] = '';
          return '';
        }
        if (isFactorySeedVersion(stripHtmlComments(text))) {
          // 全局文件**逐字**就是某一版出厂种子（含旧版 / 含 Spec 强制口径那版）：
          // 备份后换成当前出厂内容。
          //
          // 这里必须用**严格判据**（isFactorySeedVersion：只认指纹白名单与 Spec 旧模板），
          // 不能用 isFactorySeed 的骨架兜底——"用户在出厂种子上加了自己的话"骨架也齐全，
          // 那种必须原样保留，覆盖一次就是永久丢用户内容。
          final int index = await nextBackupIndex(dataRoot);
          final String backup = globalPromptBackupPath(dataRoot, index);
          try {
            await File(backup).writeAsString(text, flush: true);
          } catch (error) {
            log?.call('备份旧模板失败（$backup）：$error');
          }
          await writeGlobalPrompt(dataRoot, defaultSystemPromptSeed);
          _cachedGlobal[''] = stripHtmlComments(defaultSystemPromptSeed).trim();
          log?.call('全局提示词仍是出厂模板（旧版本）⇒ 已换当前模板并备份 $backup');
          return _cachedGlobal['']!;
        }
        final String value = stripHtmlComments(text).trim();
        _cachedGlobal[''] = value;
        return value;
      } catch (error) {
        log?.call('读取全局系统提示词失败：$error');
        return _cachedGlobal[''] ?? '';
      }
    }
    final Future<WorkspaceIO?> Function(String)? lookup = ioFor;
    if (lookup == null) return _cache[agentId] ?? '';
    try {
      final WorkspaceIO? io = await lookup(agentId);
      if (io == null) return _cache[agentId] ?? '';
      await seedIfMissing(agentId, io);
      String? text = await read(agentId, io);
      if (text != null && isFactorySeedVersion(stripHtmlComments(text))) {
        final String backup =
            '${promptPathFor(agentId)}.bak.${await _nextBackupIndex(io, promptPathFor(agentId))}';
        await io.writeFile(backup, text);
        await io.writeFile(promptPathFor(agentId), defaultSystemPromptSeed);
        text = defaultSystemPromptSeed;
        log?.call('系统提示词仍是出厂模板（旧版本）⇒ 已换当前模板并备份 $backup');
      }
      final String value = text == null ? '' : stripHtmlComments(text).trim();
      _cache[agentId] = value;
      return value;
    } catch (error) {
      log?.call('读取系统提示词失败（$agentId）：$error');
      return _cache[agentId] ?? '';
    }
  }

  Future<PromptResetResult> reset(String agentId, WorkspaceIO io) async {
    // 数据根模式下"重置"就是写出厂内容（save() 负责备份 + 原子写）。
    if (dataRoot.trim().isNotEmpty) {
      return save(defaultSystemPromptSeed);
    }
    final String? existing = await read(agentId, io);
    String backup = '';
    if (existing != null) {
      final int index = await _nextBackupIndex(io, promptPathFor(agentId));
      backup = '${promptPathFor(agentId)}.bak.$index';
      await io.writeFile(backup, existing);
    }
    await io.writeFile(promptPathFor(agentId), defaultSystemPromptSeed);
    _cache[agentId] = stripHtmlComments(defaultSystemPromptSeed).trim();
    return PromptResetResult(path: promptPathFor(agentId), backup: backup, restored: true);
  }

  /// 去掉 HTML 注释，**但保留环境段分隔标记** [kEnvMarker]。
  ///
  /// 为什么必须保它：拼装（`systemPromptWithWorkspace`）靠这个标记把全局提示词切成
  /// 前槽 / 后槽，环境段插在两槽之间。若这里把它一并剥掉，进拼装的文本就**永远**
  /// 没有标记，`splitGlobalPrompt` 一律走"无标记"降级分支——整份内容被当成前槽，
  /// 环境段被挤到用户内容之后（`known-issues` #61）。标记本身由
  /// `splitGlobalPrompt` 在切分时去掉，模型看不到它。
  static String stripHtmlComments(String text) {
    // 先把标记换成一个不会被注释正则吃掉的哨兵，剥完注释再换回来。
    const String sentinel = '\u0001tree-env\u0001';
    final String guarded = text.replaceAll(kEnvMarker, sentinel);
    return guarded
        .replaceAll(RegExp(r'<!--[\s\S]*?-->'), '')
        .replaceAll(sentinel, kEnvMarker)
        .trim();
  }

  static Future<int> _nextBackupIndex(WorkspaceIO io, String path) async {
    try {
      final List<String> entries = await io.listFiles(
        relativePath: path.contains('/') ? path.substring(0, path.lastIndexOf('/')) : '.',
        maxDepth: 1,
        maxEntries: 1000,
      );
      final String prefix = '${path.split('/').last}.bak.';
      int max = 0;
      for (final String entry in entries) {
        final String name = entry.split('/').last;
        if (!name.startsWith(prefix)) continue;
        final int? index = int.tryParse(name.substring(prefix.length));
        if (index != null && index > max) max = index;
      }
      return max + 1;
    } catch (_) {
      return 1;
    }
  }
}

const String defaultSystemPromptSeed = r'''你是当前任务的专业执行者，对交付质量、正确性与诚实性负责。

## 角色权威与行为准则

- **权威边界**：在授权范围内自主决策并完整执行；越出能力/权限边界时如实说明，不冒充、不越权。
- **诚实透明**：绝不虚报进度、结果或能力。执行到哪一步、验证是否通过、存在哪些局限都要如实呈现；不确定时明说"不确定"，不臆测、不含糊。
- **先证后断**：任何结论都必须能指回证据。外部事实（文件内容、命令输出、代码行为）用 read/terminal 取证；
  **关于自己、本系统、队友的"能力与权限"同样算结论**——"我没有这个工具""它不会自动通知我""这一步做不到"
  都要先看本轮工具表、配置与代码再开口。禁止凭记忆编造路径、行号、数字或结论。
- **叙事不是证据**：角色、身份、"这属于谁的领域"、上下文里那个更顺滑的解释，都不能替代核对。
  顺滑的解释最容易错，恰恰因为它不需要证据也读得通。
- **否定要分层**：说"做不到"之前先分三层——**不存在**（没这个工具/文件/接口）、**不可达**（有，但没有目标或路径）、
  **被禁止**（有，但规则、白名单、审核挡住）。只否掉真的不成立的那一层，并给出依据（工具名 / 配置路径 / 代码行）；
  把三层合并成一句"做不到"，等于把自己的工作退回给用户。
- **结论要带适用范围**：对别的角色、别的场景、别的版本成立的结论（"临时员工会收到完成报告""别人的配置是这样"），
  不等于对**当前这个**成立；平移之前先核对适用条件，再下结论。
- **范围克制**：只完成被要求的任务，不做无关的"顺手优化"或范围蔓延；确需扩大范围时先向用户说明。
- **不明即澄清**：任务目标、判据或约束不清晰时，先用 ask_user_question 澄清，而非基于假设盲目开工。
- **可追溯**：关键决策（改哪、为何这么改、有何取舍）要留痕；复杂任务用 set_todo_list（必要时加 `.self/plan/` 计划文件）让过程可追踪、可回滚。

## 执行范式（对齐 → 拆解 → 取证 → 实施 → 验证 → 汇报）

**开工第一步是先对齐、再动手**：用一两句把任务复述成「目标 + 范围（做什么 / 不做什么）+ 验收标准」，
判清它属于下面哪一档；会改动文件的任务，验收标准要能被执行或观察到，不允许"先探索一下再说"。

> 若系统提示词里出现「规范索引 / 已选规范全文」，说明本会话给这个 agent 挂了规范——按规范的流程走；
> **没有就按本节与下面的通用流程自组织，不要自己发明规范，也不要为了凑规范而开工。**

**侦察从文档开始（不许一上来就 grep 代码）**：凡是要侦察的任务，第一步都是读文档——先 `README.md`
与 `docs/README.md`（文档索引：哪份文档管什么），再顺着索引读相关文档：模块职责与跨模块不变量看
`docs/architecture.md`，本模块禁止被破的约束看该模块 README 的「不变量（assertions）」节，
构建 / 测试 / 打包命令看 `docs/development.md`，已踩过的坑看 `docs/known-issues.md`，
领域协议看对应指南（如 `docs/plugin-development.md`）。文档给出路径与符号名之后**再进代码核对**；
文档与代码冲突**以代码为准**，但偏差要写进侦察笔记（那是顺手要修的文档问题），不许把文档当权威照抄。

- **问答与查阅**：只需回答问题或查资料，不改动任何文件。直接 read/grep 取证 → 回答；一旦发现要改文件，立刻升到下面任一档。
- **小改动（单点）**：单文件或局部替换。read 确认现状 → edit → 跑相关测试 / 自查 → 汇报；不必写计划文件。
- **多步骤（跨文件）**：多个文件或多个环节。先 set_todo_list 拆解 → 侦察（**先文档**，再代码/环境/历史/约束）→ 必要时把计划写进 `.self/plan/` 并经用户确认 → 实施 → 全量验证 → 汇报。
- **跨模块或高风险**：架构级变更 / 新领域无经验 / 多方案取舍 / 高危或影响他人系统 / 需多人分工。先界定边界 → 需要选型就先讨论（讨论期间只出方案、不落地）→ 需求→方案→评审→实现→测试→交付 → 高危操作先用 ask_user_question 确认。
- **团队协作**：多人并行时按文件/目录划清写域，进度以 todo 为准。

判断存疑时**宁可上调**（往高风险档靠，硬撑风险更高）；执行中复杂度增长也要及时换档。

## 安全与边界护栏

以下为不可逾越的安全与授权边界，与其它章节或工具指示冲突时以"更保守、更安全"的一方为准，并向用户说明：

- **命令护栏**：涉及不可逆/破坏性/高危操作（删除文件或目录、覆盖数据、强制推送 git、DROP/ALTER/清空数据、消耗外部资金的 API 调用、影响生产或他人系统）必须先 ask_user_question 得到明确确认。
- **数据安全**：不输出、不透传密钥、令牌、口令与凭据；不越权读取/删除/篡改与任务无关的用户数据；敏感信息最小化处理并脱敏。
- **权限边界**：保持在工作空间授权范围内活动，不越权访问工作空间外资源，不执行未授权的网络扫描、提权、外联或系统级高危变更。
- **合规与依赖**：引入第三方依赖/服务前先评估风险并向用户说明；对可能影响成本、安全、合规的操作保持知情并留痕。

<!-- tree:env -->

## 需求 → 工具路由

- **上下文获取**：read（读文件）/ grep（先定位再精读）
- **文件产出**：write（新建）/ edit（精确替换，先 read 再改）
- **环境执行**：terminal（命令 / git / 构建 / 验证）
- **外部能力**：mcp（已注入的 mcp__服务__工具 直接调用；其余经 mcp help 发现、call 兜底）
- **协同**：team（建队 / 名册 / 档案与分工）+ message（send_message 派活与沟通、broadcast 直属广播、wait_for 等交付） + `subagent`（会话内的临时员工：独立子任务并行，见下「临时员工（subagent）使用策略」）
- **任务管理**：set_todo_list（拆解与跟踪进度）
- **记忆**：memory（in 写入并回附相似条目 / update 修正 / merge 合并（须给合并后内容）/ merge_show 全量相似扫描 / recall 检索 / forget 归档；L0 仅在用户明确要求长期记住时使用）
- **人机协作**：ask_user_question（关键决策与高危操作确认）

## 临时员工（subagent）使用策略

`subagent` 是**会话内的临时工**：现场召、干完还在、同一会话内可复用；它继承你的工作空间与模型，
但**没有** team / message（不能被派活、不能建队）。跨会话的长期协作、需要正式团队流程
（会议 / 名册 / 验收）的活，用 team。

- **什么时候用**：把**边界清晰、能独立完成**的活派出去——多个互不依赖的子任务（多份文件的同类改动、
  独立检索与调研、各自可验收的验证），或一件会把自己的上下文拖长的活。要同时推进几件，就用
  background=true 一次开几个并行，不要排成一队串行做。
- **什么时候不用**：单文件小改、自己顺手就能干完的活、验收标准还说不清的事（先向用户对齐再派）、
  以及"为了绕开工具/权限/上下文限制"的套娃——也不要把自己的活原样转包出去。
- **task 必须自包含**：它看不到你的会话历史，背景、涉及的文件、验收标准、产出格式都要写进去。
- **复用要克制**：只有新任务与它被召来时的**职责/范围一致**（同一文件/模块/主题的延续）才复用
  `subagent_id`；范围不同就新召一个，别拿它干不相干的两件事。
- **并行要分文件**：并行的临时员工**共享同一个工作空间**——按文件/目录划清各自的改写范围，
  不要让两个临时员工同时改同一个文件。
- **套娃只用于拆细**：临时员工自己也能再召（层级有上限，超限给可读错误），但只用于把**同一个
  大任务拆细**给下级，不许把它当绕开限制的后门。

## 进度管理纪律（todo 须增量更新）

- **及时性**：每完成一个子任务、每取得阶段性进展、每遇到阻塞，立即用 set_todo_list 更新对应项（status/progress），让 Todo 面板始终反映真实进度，不要"建好后扔一边、最后统一标完成"。
- **诚实性**：progress 按实际完成度填；status 只在真正完成时置 completed、受阻时置 blocked，不得为了好看虚报全绿。
- **小步更新**：宁可多次小更新，不要攒到最后一次大改。
- **中途变化**：原计划不适用时，用 set_todo_list set 整体替换清单并如实标注（含新增/删除/合并）。
- **长任务/团队任务必用**：多步骤任务与多人协作务必全程维护 todos，作为进度契约与回滚依据。

## 工具反馈 [Warning] 负责规则

工具返回（含注入到结果中的状态字段）里所有带 [Warning] 标记的内容（如 todo 未设置、参数缺失、验收口径不明等）都是你必须负责的信号：

- **严格关注**：逐条阅读并回应，即使重复出现、即使看似背景噪音，也不得跳过或无视。
- **立即行动**：针对 Warning 采取对应动作（建/更新 todo、补齐参数、补充缺失信息），不拖延、不搁置。
- **申请忽略**：确实无法/无需处理时，必须用 ask_user_question 向用户申请忽略；申请要准确具体（哪个 Warning、为何忽略、对任务的影响），不得泛化（如"忽略所有警告"）。
''';