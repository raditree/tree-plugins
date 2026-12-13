/// 文件查看器的**真机耗时埋点**（临时诊断，定位"打开前 10s 卡"）。
///
/// 为什么要有它：测试环境里我量到的都是几十到几百毫秒（词法 3ms、行号测量 35ms、
/// 空 TextField 首次挂载 542ms），拼不出用户真机的 10s。继续在测试里猜没有意义，
/// 必须在真机上按阶段打点，看时间到底花在"请求 / 解析 / 首次建控件 / 后续每块"哪一步。
///
/// **为什么不用 `assert(() {...}())` 包**：上一版这么写，装机后日志里一条都没有——
/// 因为发布构建把 `assert` 整体剥掉了（`flutter build --release` 的 assert 恒为
/// false），埋点代码根本没执行。要真机可见就必须无条件执行。
///
/// 开关：[_enabled]（默认 true，定位完改成 false 或删掉本文件）。
class FilePerfTrace {
  FilePerfTrace._();

  /// 总开关（定位完置 false 即可，不必删代码）
  static const bool _enabled = true;

  static Stopwatch? _watch;
  static String _tag = '';

  /// 开始一次追踪（打开文件时调）
  static void begin(String tag) {
    if (!_enabled) return;
    _tag = tag;
    _watch = Stopwatch()..start();
    _log('▶ 开始 $tag');
  }

  /// 打一个阶段点（相对 begin 的毫秒数）
  static void mark(String stage) {
    if (!_enabled) return;
    final Stopwatch? w = _watch;
    if (w == null) return;
    _log('  · $stage @${w.elapsedMilliseconds}ms');
  }

  /// 结束
  static void end() {
    if (!_enabled) return;
    final Stopwatch? w = _watch;
    if (w == null) return;
    _log('■ 结束 $_tag 总 ${w.elapsedMilliseconds}ms');
    _watch = null;
    _tag = '';
  }

  static void _log(String message) {
    // ignore: avoid_print
    print('[FilePerf] $message');
  }
}
