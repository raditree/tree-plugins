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

  // 工作区右下角（SPI_GETWORKAREA 已扣掉任务栏）。注意这里**不做**默认界面的
  // RedirectionGuard 自重启：本进程由核心拉起，TREE_CORE_URL / TOKEN 只在当前
  // 进程环境里，经 explorer 重启会丢掉附着信息，界面会直接打不开。
  RECT work_area{};
  if (!::SystemParametersInfoW(SPI_GETWORKAREA, 0, &work_area, 0)) {
    work_area = RECT{0, 0, ::GetSystemMetrics(SM_CXSCREEN),
                     ::GetSystemMetrics(SM_CYSCREEN)};
  }
  const UINT dpi = SystemDpi();
  const int ball = ::MulDiv(kBallLogicalSize, static_cast<int>(dpi), 96);
  const int margin = ::MulDiv(kMarginLogical, static_cast<int>(dpi), 96);
  const int x = work_area.right - ball - margin;
  const int y = work_area.bottom - ball - margin;

  FlutterWindow window(project);
  Win32Window::Point origin(x, y);
  Win32Window::Size size(ball, ball);
  if (!window.Create(L"飞书远程控制", origin, size)) {
    return EXIT_FAILURE;
  }
  window.SetQuitOnClose(true);

  ::MSG msg;
  while (::GetMessage(&msg, nullptr, 0, 0)) {
    ::TranslateMessage(&msg);
    ::DispatchMessage(&msg);
  }

  ::CoUninitialize();
  return EXIT_SUCCESS;
}
