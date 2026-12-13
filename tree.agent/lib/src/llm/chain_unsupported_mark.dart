import 'dart:io';

import 'package:path/path.dart' as p;

/// 「这个会话的这个端点/模型组合，已经确认不支持增量链」的**持久化**标记。
///
/// ## 为什么必须落盘（而不是只放进程内存）
///
/// 口径（2026-12-13 用户拍板）：开启增量链后**每个会话开始时试一次**，失败后本会话
/// 走全量——用一次试错成本换"端点将来支持了能被立刻用上"。但用户随后补了一条边界：
/// **系统重启后不应再试**。理由是成本结构完全不同：
///
/// - 会话内首次试错：上下文刚起步（几千字符），被拒一次几乎不花钱；
/// - 重启后续跑：上下文可能已经很长。实测现场 `ses_1797090595078_2332b9_7e2`
///   重启后第一跳就是 **1,422,035 字符**（≈49 万 token），这一次被拒的代价与
///   "刚开始的新会话"差了两个数量级。
///
/// 而"是否已经试过"天然是**跨进程**的属性（重启前试过了，重启后不该再付一遍），
/// 进程内存必然丢失 ⇒ 只能落盘。
///
/// ## 为什么按 `模型|端点` 记，而不是只按会话记
///
/// 不支持是**端点/模型**的属性，不是会话的属性。同一个会话换到原生 Responses 模型
/// （`gpt-6-luna` / `grok-4.x`）就该重新获得试错机会——所以标记里存 modelKey，
/// 只有 modelKey 一致时才认定"已确认不支持"。
///
/// ## 文件形态
///
/// `<data>/<agent>/<session>/chain_unsupported.json`：
/// `{"model_key": "deepseek-v4.1-flash|https://…", "at": "2026-12-13T08:24:24.638"}`
///
/// 写失败**绝不打断生成**（与 usage 落盘同口径）：标记写不进去最多让下次多试一次，
/// 不影响本轮正确性。
class ChainUnsupportedMark {
  ChainUnsupportedMark(this.path);

  /// 标记文件路径。
  final String path;

  static const String fileName = 'chain_unsupported.json';

  /// 拼出某会话的标记文件路径。
  static String fileFor(String sessionDir) => p.join(sessionDir, fileName);

  /// 该会话是否已经确认"这个 modelKey 不支持增量链"。
  ///
  /// 任何异常（文件不存在 / 内容坏 / 读不到）一律当**未标记**处理：
  /// 宁可多试一次，也不因为读盘问题永久关掉一个可能可用的能力。
  bool matchesModelKey(String modelKey) {
    if (modelKey.trim().isEmpty) return false;
    try {
      final File file = File(path);
      if (!file.existsSync()) return false;
      final String text = file.readAsStringSync();
      if (text.trim().isEmpty) return false;
      // 不引 json 依赖进这个小模块：格式只有一个已知键，用字符串比对足够，
      // 且对"多写了个换行 / 缩进"这类差异天然免疫。
      final int idx = text.indexOf('"model_key"');
      if (idx < 0) return false;
      final int colon = text.indexOf(':', idx);
      if (colon < 0) return false;
      final int quoteStart = text.indexOf('"', colon);
      if (quoteStart < 0) return false;
      final int quoteEnd = text.indexOf('"', quoteStart + 1);
      if (quoteEnd < 0) return false;
      final String stored = text.substring(quoteStart + 1, quoteEnd);
      return stored.trim() == modelKey.trim();
    } catch (_) {
      return false;
    }
  }

  /// 记下"该 modelKey 不支持"。返回是否真的写成功（失败不抛）。
  bool write(String modelKey, {DateTime? at}) {
    if (modelKey.trim().isEmpty) return false;
    try {
      final File file = File(path);
      file.parent.createSync(recursive: true);
      final String stamp = (at ?? DateTime.now()).toIso8601String();
      file.writeAsStringSync(
        '{"model_key": "${_escape(modelKey.trim())}", "at": "$stamp"}\n',
        flush: true,
      );
      return true;
    } catch (_) {
      return false;
    }
  }

  /// 换到支持的模型后，标记要作废（否则白丢能力）。
  bool clear() {
    try {
      final File file = File(path);
      if (file.existsSync()) file.deleteSync();
      return true;
    } catch (_) {
      return false;
    }
  }

  /// JSON 字符串转义（只需处理会出现在 modelKey 里的字符：引号与反斜杠）。
  static String _escape(String value) =>
      value.replaceAll(r'\', r'\\').replaceAll('"', r'\"');
}
