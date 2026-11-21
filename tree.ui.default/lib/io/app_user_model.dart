import 'dart:ffi';
import 'dart:io';

/// 界面进程的统一应用标识（AppUserModelID）。
///
/// 与核心侧 `tree_core` 的 `kAppUserModelId` 是**同一个值**：核心通过环境变量
/// [kAppUserModelIdEnv] 交下来，这里只在变量缺失（开发期手动运行 / 老核心）时
/// 用常量兜底。本插件零依赖，所以这段 FFI 不共享核心代码（见 lib/README 不变量 4）。
const String kAppUserModelId = 'Tree.Desktop';

/// 核心注入的环境变量名（与 `tree_core` 的 `kAppUserModelIdEnv` 对齐）。
const String kAppUserModelIdEnv = 'TREE_APP_USER_MODEL_ID';

typedef _SetAumidNative = Int32 Function(Pointer<Uint16>);
typedef _SetAumidDart = int Function(Pointer<Uint16>);
typedef _GetAumidNative = Int32 Function(Pointer<Pointer<Uint16>>);
typedef _GetAumidDart = int Function(Pointer<Pointer<Uint16>>);
typedef _LocalAllocNative = Pointer<Void> Function(Uint32, UintPtr);
typedef _LocalAllocDart = Pointer<Void> Function(int, int);
typedef _LocalFreeNative = Pointer<Void> Function(Pointer<Void>);
typedef _LocalFreeDart = Pointer<Void> Function(Pointer<Void>);
typedef _CoTaskMemFreeNative = Void Function(Pointer<Void>);
typedef _CoTaskMemFreeDart = void Function(Pointer<Void>);

/// 给**当前进程**设置显式 AUMID（仅 Windows；其它平台空操作）。
///
/// 必须在 `runApp` 之前调用，且失败一律吞掉：AUMID 只决定任务栏 / 通知把窗口
/// 归到哪个应用，绝不能因为一次 FFI 调用挡住界面启动。
void applyAppUserModelId([String id = kAppUserModelId]) {
  if (!Platform.isWindows || id.trim().isEmpty) return;
  try {
    final _SetAumidDart set = DynamicLibrary.open('shell32.dll')
        .lookupFunction<_SetAumidNative, _SetAumidDart>(
          'SetCurrentProcessExplicitAppUserModelID',
        );
    final _KernelHeap heap = _KernelHeap.open();
    final Pointer<Uint16> buffer = heap
        .alloc((id.codeUnits.length + 1) * 2)
        .cast<Uint16>();
    if (buffer == nullptr) return;
    try {
      buffer.asTypedList(id.codeUnits.length).setAll(0, id.codeUnits);
      (buffer + id.codeUnits.length).value = 0; // NUL 终止
      set(buffer);
    } finally {
      heap.free(buffer.cast<Void>());
    }
  } catch (_) {
    // 见函数注释：展示口径，失败不影响界面。
  }
}

/// 读回当前进程的显式 AUMID（'' = 没设 / 非 Windows）。只用于自检与诊断。
String currentAppUserModelId() {
  if (!Platform.isWindows) return '';
  try {
    final _GetAumidDart get = DynamicLibrary.open('shell32.dll')
        .lookupFunction<_GetAumidNative, _GetAumidDart>(
          'GetCurrentProcessExplicitAppUserModelID',
        );
    final _CoTaskMemFreeDart freeTask = DynamicLibrary.open(
      'ole32.dll',
    ).lookupFunction<_CoTaskMemFreeNative, _CoTaskMemFreeDart>('CoTaskMemFree');
    final _KernelHeap heap = _KernelHeap.open();
    final Pointer<Pointer<Uint16>> slot = heap
        .alloc(sizeOf<Pointer<Void>>())
        .cast<Pointer<Uint16>>();
    if (slot == nullptr) return '';
    try {
      slot.value = nullptr;
      if (get(slot) != 0) return '';
      final Pointer<Uint16> text = slot.value;
      if (text == nullptr) return '';
      final List<int> units = <int>[];
      for (int i = 0; (text + i).value != 0; i++) {
        units.add((text + i).value);
      }
      freeTask(text.cast<Void>());
      return String.fromCharCodes(units);
    } finally {
      heap.free(slot.cast<Void>());
    }
  } catch (_) {
    return '';
  }
}

/// kernel32 的本地堆（不引入 `package:ffi`，保持插件依赖表不变）。
final class _KernelHeap {
  _KernelHeap._(DynamicLibrary library)
    : _localAlloc = library.lookupFunction<_LocalAllocNative, _LocalAllocDart>(
        'LocalAlloc',
      ),
      _localFree = library.lookupFunction<_LocalFreeNative, _LocalFreeDart>(
        'LocalFree',
      );

  factory _KernelHeap.open() =>
      _KernelHeap._(DynamicLibrary.open('kernel32.dll'));

  /// LMEM_FIXED：返回值就是可用内存指针。
  static const int _lmemFixed = 0x0000;

  final _LocalAllocDart _localAlloc;
  final _LocalFreeDart _localFree;

  Pointer<Void> alloc(int bytes) => _localAlloc(_lmemFixed, bytes);

  void free(Pointer<Void> memory) => _localFree(memory);
}
