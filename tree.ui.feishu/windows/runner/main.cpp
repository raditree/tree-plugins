#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <windows.h>

#include <string>
#include <vector>

#include "flutter_window.h"
#include "utils.h"

namespace {

// 悬浮球默认边长（逻辑像素）与距工作区边缘的留白。
constexpr int kBallLogicalSize = 56;
constexpr int kMarginLogical = 12;

/// 系统 DPI（Win10 1607+ 的 GetDpiForSystem；取不到就按 96）。
UINT SystemDpi() {
  const HMODULE user32 = ::GetModuleHandleW(L"user32.dll");
  if (user32 != nullptr) {
    using GetDpiForSystemFn = UINT(WINAPI*)();
    const auto fn = reinterpret_cast<GetDpiForSystemFn>(
        ::GetProcAddress(user32, "GetDpiForSystem"));
    if (fn != nullptr) return fn();
  }
  return 96;
}

}  // namespace

int APIENTRY wWinMain(_In_ HINSTANCE instance, _In_opt_ HINSTANCE prev,
                      _In_ wchar_t *command_line, _In_ int show_command) {
  // Attach to console when present (e.g., 'flutter run') or create a
  // new console when running with a debugger.
  if (!::AttachConsole(ATTACH_PARENT_PROCESS) && ::IsDebuggerPresent()) {
    CreateAndAttachConsole();
  }

  // Initialize COM, so that it is available for use in the library and/or
  // plugins.
  ::CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);

  flutter::DartProject project(L"data");

  std::vector<std::string> command_line_arguments = GetCommandLineArguments();
  project.set_dart_entrypoint_arguments(std::move(command_line_arguments));

  // 工作区右下角（SPI_GETWORKAREA 已扣掉任务栏），留 12px 边距。注意这里**不做**
  // 默认界面的 RedirectionGuard 自重启：本进程由核心拉起，TREE_CORE_URL / TOKEN
  // 只在当前进程环境里，经 explorer 重启会丢掉附着信息，界面会直接打不开。
  //
  // DPI 口径（2026-11-28 修）：`Win32Window::Create` 会按窗口所在显示器的
  // scale_factor 再乘一次，所以这里必须给**逻辑像素**。以前给的是已按 DPI 换算
  // 过的物理像素 ⇒ 125%/150% 下被乘两次，窗口落到屏幕右下角之外，球整颗看不见
  // （100% 缩放时没事，所以一直没被发现）。
  RECT work_area{};
  if (!::SystemParametersInfoW(SPI_GETWORKAREA, 0, &work_area, 0)) {
    work_area = RECT{0, 0, ::GetSystemMetrics(SM_CXSCREEN),
                     ::GetSystemMetrics(SM_CYSCREEN)};
  }
  const UINT dpi = SystemDpi();
  const double scale = static_cast<double>(dpi) / 96.0;
  const int right = static_cast<int>(work_area.right / scale);
  const int bottom = static_cast<int>(work_area.bottom / scale);
  const int x = right - kBallLogicalSize - kMarginLogical;
  const int y = bottom - kBallLogicalSize - kMarginLogical;

  FlutterWindow window(project);
  Win32Window::Point origin(x, y);
  Win32Window::Size size(kBallLogicalSize, kBallLogicalSize);
  if (!window.Create(L"飞书远程控制", origin, size)) {
    return EXIT_FAILURE;
  }
  window.SetQuitOnClose(true);

  // 建完立刻把窗口摆出来，并且**用 SWP_SHOWWINDOW**（不是 ShowWindow）。
  // 现场（2026-11-28）：本进程由核心的 `Process.start` 拉起，窗口建好、Dart 侧
  // 也调了 `show()`，但用户等两分钟都看不到球，托盘里点一下（第二次 show）才
  // 出现。子进程带 `STARTF_USESHOWWINDOW = SW_HIDE` 时，**第一次 ShowWindow 会
  // 忽略参数按 SW_HIDE 处理**；而窗口藏着的时候引擎可能根本不出首帧，runner 的
  // `SetNextFrameCallback → Show()` 就永远等不到 —— 一路死锁到有人手动点托盘。
  // `SetWindowPos(... SWP_SHOWWINDOW)` 不受那条"首次规则"影响，最稳。
  if (HWND handle = window.GetHandle()) {
    ::SetWindowPos(handle, HWND_TOPMOST, 0, 0, 0, 0,
                   SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE | SWP_SHOWWINDOW);
  }

  ::MSG msg;
  while (::GetMessage(&msg, nullptr, 0, 0)) {
    ::TranslateMessage(&msg);
    ::DispatchMessage(&msg);
  }

  ::CoUninitialize();
  return EXIT_SUCCESS;
}
