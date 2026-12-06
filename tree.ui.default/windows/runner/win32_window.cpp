#include "win32_window.h"

#include <dwmapi.h>
#include <flutter_windows.h>

#include "resource.h"

namespace {

/// Window attribute that enables dark mode window decorations.
///
/// Redefined in case the developer's machine has a Windows SDK older than
/// version 10.0.22000.0.
/// See: https://docs.microsoft.com/windows/win32/api/dwmapi/ne-dwmapi-dwmwindowattribute
#ifndef DWMWA_USE_IMMERSIVE_DARK_MODE
#define DWMWA_USE_IMMERSIVE_DARK_MODE 20
#endif

/// Windows 11 的窗口圆角偏好（窗口属性 33）。
///
/// 旧 SDK 里没有这个常量，手动定义，免得为了一个圆角抬高 SDK 版本要求。
#ifndef DWMWA_WINDOW_CORNER_PREFERENCE
#define DWMWA_WINDOW_CORNER_PREFERENCE 33
#endif

/// DWM_WINDOW_CORNER_PREFERENCE 的取值：要圆角。
#ifndef DWMWCP_ROUND
#define DWMWCP_ROUND 2
#endif

constexpr const wchar_t kWindowClassName[] = L"FLUTTER_RUNNER_WIN32_WINDOW";

/// Registry key for app theme preference.
///
/// A value of 0 indicates apps should use dark mode. A non-zero or missing
/// value indicates apps should use light mode.
constexpr const wchar_t kGetPreferredBrightnessRegKey[] =
  L"Software\\Microsoft\\Windows\\CurrentVersion\\Themes\\Personalize";
constexpr const wchar_t kGetPreferredBrightnessRegValue[] = L"AppsUseLightTheme";

// The number of Win32Window objects that currently exist.
static int g_active_window_count = 0;

using EnableNonClientDpiScaling = BOOL __stdcall(HWND hwnd);

// Scale helper to convert logical scaler values to physical using passed in
// scale factor
int Scale(int source, double scale_factor) {
  return static_cast<int>(source * scale_factor);
}

// Dynamically loads the |EnableNonClientDpiScaling| from the User32 module.
// This API is only needed for PerMonitor V1 awareness mode.
void EnableFullDpiSupportIfAvailable(HWND hwnd) {
  HMODULE user32_module = LoadLibraryA("User32.dll");
  if (!user32_module) {
    return;
  }
  auto enable_non_client_dpi_scaling =
      reinterpret_cast<EnableNonClientDpiScaling*>(
          GetProcAddress(user32_module, "EnableNonClientDpiScaling"));
  if (enable_non_client_dpi_scaling != nullptr) {
    enable_non_client_dpi_scaling(hwnd);
  }
  FreeLibrary(user32_module);
}

}  // namespace

// Manages the Win32Window's window class registration.
class WindowClassRegistrar {
 public:
  ~WindowClassRegistrar() = default;

  // Returns the singleton registar instance.
  static WindowClassRegistrar* GetInstance() {
    if (!instance_) {
      instance_ = new WindowClassRegistrar();
    }
    return instance_;
  }

  // Returns the name of the window class, registering the class if it hasn't
  // previously been registered.
  const wchar_t* GetWindowClass();

  // Unregisters the window class. Should only be called if there are no
  // instances of the window.
  void UnregisterWindowClass();

 private:
  WindowClassRegistrar() = default;

  static WindowClassRegistrar* instance_;

  bool class_registered_ = false;
};

WindowClassRegistrar* WindowClassRegistrar::instance_ = nullptr;

const wchar_t* WindowClassRegistrar::GetWindowClass() {
  if (!class_registered_) {
    WNDCLASS window_class{};
    window_class.hCursor = LoadCursor(nullptr, IDC_ARROW);
    window_class.lpszClassName = kWindowClassName;
    window_class.style = CS_HREDRAW | CS_VREDRAW;
    window_class.cbClsExtra = 0;
    window_class.cbWndExtra = 0;
    window_class.hInstance = GetModuleHandle(nullptr);
    window_class.hIcon =
        LoadIcon(window_class.hInstance, MAKEINTRESOURCE(IDI_APP_ICON));
    window_class.hbrBackground = 0;
    window_class.lpszMenuName = nullptr;
    window_class.lpfnWndProc = Win32Window::WndProc;
    RegisterClass(&window_class);
    class_registered_ = true;
  }
  return kWindowClassName;
}

void WindowClassRegistrar::UnregisterWindowClass() {
  UnregisterClass(kWindowClassName, nullptr);
  class_registered_ = false;
}

Win32Window::Win32Window() {
  ++g_active_window_count;
}
Win32Window::~Win32Window() {
  --g_active_window_count;
  Destroy();
}

bool Win32Window::Create(const std::wstring& title,
                         const Point& origin,
                         const Size& size) {
  Destroy();

  const wchar_t* window_class =
      WindowClassRegistrar::GetInstance()->GetWindowClass();

  const POINT target_point = {static_cast<LONG>(origin.x),
                              static_cast<LONG>(origin.y)};
  HMONITOR monitor = MonitorFromPoint(target_point, MONITOR_DEFAULTTONEAREST);
  UINT dpi = FlutterDesktopGetDpiForMonitor(monitor);
  double scale_factor = dpi / 96.0;

  HWND window = CreateWindow(
      window_class, title.c_str(), WS_OVERLAPPEDWINDOW,
      Scale(origin.x, scale_factor), Scale(origin.y, scale_factor),
      Scale(size.width, scale_factor), Scale(size.height, scale_factor),
      nullptr, nullptr, GetModuleHandle(nullptr), this);

  if (!window) {
    return false;
  }

  UpdateTheme(window);

  // 自绘标题栏（用户 2026-12-05）：先量出标题栏高度，再把标题栏从样式里摘掉。
  // 顺序不能反——摘掉之后这个差值就是 0，再量也量不出来了。
  CaptureNonClientTop();
  RemoveCaption();

  // 子类化窗口过程：抢在 window_manager 的 TopLevelWindowProcDelegate 前面把
  // 最大化尺寸钉到工作区（见 [WorkAreaWindowProc] 的注释）。
  original_window_proc_ = reinterpret_cast<WNDPROC>(SetWindowLongPtr(
      window_handle_, GWLP_WNDPROC,
      reinterpret_cast<LONG_PTR>(&Win32Window::WorkAreaWindowProc)));

  return OnCreate();
}

// static
WNDPROC Win32Window::original_window_proc_ = nullptr;

// static
LRESULT CALLBACK Win32Window::WorkAreaWindowProc(
    HWND const hwnd,
    UINT const message,
    WPARAM const wparam,
    LPARAM const lparam) noexcept {
  // 只插手"最大化到多大"这一件事：Windows 默认把最大化窗口放成整屏（含任务栏
  // 那 48px），内容就会盖住任务栏。这里把最大化矩形压回工作区，其余消息原样
  // 往下传。
  //
  // 为什么必须在这一层：`window_manager` 插件通过 `TopLevelWindowProcDelegate`
  // 无条件接管 `WM_GETMINMAXINFO`（它直接 `return 0`），runner 自己的消息分支
  // 永远轮不到——2026-12-06 实测，加了日志也一条没打到。
  if (message == WM_GETMINMAXINFO) {
    auto* mmi = reinterpret_cast<MINMAXINFO*>(lparam);
    MONITORINFO info{};
    info.cbSize = sizeof(info);
    if (GetMonitorInfo(MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST),
                       &info)) {
      const RECT& work = info.rcWork;
      const RECT& screen = info.rcMonitor;
      mmi->ptMaxPosition.x = work.left - screen.left;
      mmi->ptMaxPosition.y = work.top - screen.top;
      mmi->ptMaxSize.x = work.right - work.left;
      mmi->ptMaxSize.y = work.bottom - work.top;
    }
  }
  if (original_window_proc_ == nullptr) {
    return DefWindowProc(hwnd, message, wparam, lparam);
  }
  return CallWindowProc(original_window_proc_, hwnd, message, wparam, lparam);
}

bool Win32Window::Show() {
  return ShowWindow(window_handle_, SW_SHOWNORMAL);
}

// static
LRESULT CALLBACK Win32Window::WndProc(HWND const window,
                                      UINT const message,
                                      WPARAM const wparam,
                                      LPARAM const lparam) noexcept {
  if (message == WM_NCCREATE) {
    auto window_struct = reinterpret_cast<CREATESTRUCT*>(lparam);
    SetWindowLongPtr(window, GWLP_USERDATA,
                     reinterpret_cast<LONG_PTR>(window_struct->lpCreateParams));

    auto that = static_cast<Win32Window*>(window_struct->lpCreateParams);
    EnableFullDpiSupportIfAvailable(window);
    that->window_handle_ = window;
  } else if (Win32Window* that = GetThisFromHandle(window)) {
    return that->MessageHandler(window, message, wparam, lparam);
  }

  return DefWindowProc(window, message, wparam, lparam);
}

LRESULT
Win32Window::MessageHandler(HWND hwnd,
                            UINT const message,
                            WPARAM const wparam,
                            LPARAM const lparam) noexcept {
  switch (message) {
    case WM_DESTROY:
      window_handle_ = nullptr;
      Destroy();
      if (quit_on_close_) {
        PostQuitMessage(0);
      }
      return 0;

    case WM_DPICHANGED: {
      auto newRectSize = reinterpret_cast<RECT*>(lparam);
      LONG newWidth = newRectSize->right - newRectSize->left;
      LONG newHeight = newRectSize->bottom - newRectSize->top;

      SetWindowPos(hwnd, nullptr, newRectSize->left, newRectSize->top, newWidth,
                   newHeight, SWP_NOZORDER | SWP_NOACTIVATE);

      return 0;
    }
    case WM_SIZE: {
      // 最小化：窗口被系统挪到屏幕外显示成一条，客户区尺寸没有意义。
      // 拿它去缩 Flutter 视图，恢复后内容会按小尺寸重排（2026-12-05 现场：
      // 最小化再恢复，界面缩成一小块）。
      if (wparam == SIZE_MINIMIZED) return 0;
      // 客户区尺寸以 [WM_NCCALCSIZE] 里自己算的为准（见 client_width_）：
      // 跨进程 resize 期间 GetClientRect() 读到的可能还是旧值。
      int cw;
      int ch;
      if (has_client_size_) {
        cw = client_width_;
        ch = client_height_;
      } else {
        RECT rect = GetClientArea();
        cw = rect.right - rect.left;
        ch = rect.bottom - rect.top;
      }
      if (child_content_ != nullptr) {
        // 子窗口铺满客户区：坐标相对客户区左上角，恒为 (0,0)。
        MoveWindow(child_content_, 0, 0, cw, ch, TRUE);
      }
      return 0;
    }

    case WM_ACTIVATE:
      if (child_content_ != nullptr) {
        SetFocus(child_content_);
      }
      return 0;

    case WM_DWMCOLORIZATIONCOLORCHANGED:
      UpdateTheme(hwnd);
      return 0;

    case WM_GETMINMAXINFO: {
      // 自绘标题栏（用户 2026-12-05）：把最大化矩形钉在工作区上。
      //
      // Windows 默认把最大化窗口放成"屏幕 + 每边 7px 边框"（矩形比工作区
      // 大一圈）。客户区的算法见 [WM_NCCALCSIZE]（我们按屏幕矩形算，那条缝
      // 已经不存在了），这里再把窗口本身收到工作区，任务栏不会被内容压住。
      auto* mmi = reinterpret_cast<MINMAXINFO*>(lparam);
      MONITORINFO info{};
      info.cbSize = sizeof(info);
      const HMONITOR monitor =
          MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST);
      if (GetMonitorInfo(monitor, &info)) {
        const RECT& work = info.rcWork;
        const RECT& screen = info.rcMonitor;
        mmi->ptMaxPosition.x = work.left - screen.left;
        mmi->ptMaxPosition.y = work.top - screen.top;
        mmi->ptMaxSize.x = work.right - work.left;
        mmi->ptMaxSize.y = work.bottom - work.top;
      }
      return 0;
    }

    case WM_NCCALCSIZE: {
      // 自绘标题栏（用户 2026-12-05）：把标题栏那条非客户区并进客户区，
      // 窗口顶部直接就是 Flutter 内容——红黄绿三颗窗口键由 Dart 侧画。
      //
      // **客户区一律自己算，不再沿用系统传进来的 rgrc[0]。** 系统给的值在
      // 两个时刻都是错的（2026-12-05 实测日志）：
      //   1. 从最大化还原/缩放的那一帧，它送的还是上一次（最大化时）的客户区；
      //   2. 最大化那一帧 IsZoomed() 还残留 true，按它分支会把"窗口 900×700、
      //      客户区 1920×1032"这种错配写进去。
      // 两种错配的表现都是**窗口顶部一段内容看不见**（客户区原点跑到窗口外面）。
      //
      // 规则改成纯几何：
      //   - 窗口没盖满屏幕 → 客户区 = 窗口矩形（顶部就是窗口顶边）；
      //   - 窗口盖满屏幕（最大化）→ 客户区 = 屏幕可见矩形。最大化时窗口矩形
      //     比屏幕大一圈边框（-7,-7 ~ +7,+7），若照窗口矩形算，客户区会伸出
      //     屏幕，顶部 7px 内容画在屏幕外看不见；而如果像早先那样收到 rcWork，
      //     底部又会空出一条没有内容覆盖的非客户区（"最底下有一块白色"）。
      //     取屏幕矩形，上下都刚好贴边。
      if (wparam == TRUE) {
        auto* params = reinterpret_cast<NCCALCSIZE_PARAMS*>(lparam);
        // **窗口矩形以 lppos 为准，不用 GetWindowRect。**
        //
        // 跨进程 SetWindowPos 期间，窗口过程处理 NCCALCSIZE 时内核里的窗口
        // 矩形还是旧值（实测：lppos 已是 1000×720@(150,120)，GetWindowRect
        // 仍返回 900×700@(120,90)）。用旧值算客户区，系统就照着错值定客户区，
        // 于是客户区永远比窗口慢一步——这正是"顶部一段内容看不见"的根因。
        RECT window_rect{};
        const WINDOWPOS* pos = params->lppos;
        if (pos != nullptr) {
          RECT cur{};
          GetWindowRect(hwnd, &cur);
          if (pos->flags & SWP_NOMOVE) {
            window_rect.left = cur.left;
            window_rect.top = cur.top;
          } else {
            window_rect.left = pos->x;
            window_rect.top = pos->y;
          }
          const int cw =
              (pos->flags & SWP_NOSIZE) ? (cur.right - cur.left) : pos->cx;
          const int ch =
              (pos->flags & SWP_NOSIZE) ? (cur.bottom - cur.top) : pos->cy;
          window_rect.right = window_rect.left + cw;
          window_rect.bottom = window_rect.top + ch;
        } else {
          GetWindowRect(hwnd, &window_rect);
        }
        // 最小化（含"伪最小化"：窗口被放到 -32000、IsIconic 却还是 false）：
        // 不要碰客户区，也不要更新缓存。窗口这时只有 160×28 那条，拿它算客户区
        // 会把缓存写脏（恢复后内容错乱），还会打乱系统对还原矩形的记录——
        // 现象就是"最小化后点任务栏图标恢复不了"（2026-12-05 用户报告）。
        if (IsIconic(hwnd) || window_rect.left <= -30000 ||
            window_rect.top <= -30000) {
          return 0;
        }
        MONITORINFO info{};
        info.cbSize = sizeof(info);
        const bool has_monitor =
            GetMonitorInfo(MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST),
                           &info) != 0;
        RECT area = window_rect;
        bool maximized = false;
        if (has_monitor) {
          const RECT& work = info.rcWork;
          // 窗口盖满**工作区** = 最大化（Aero Snap 半屏只盖一半，不成立）。
          // 客户区收到工作区：底部那 48px 留给任务栏，不再被内容遮住
          // （用户 2026-12-06：「全屏时把 Taskbar 都给遮掉了」）。
          maximized = window_rect.left <= work.left &&
                      window_rect.top <= work.top &&
                      window_rect.right >= work.right &&
                      window_rect.bottom >= work.bottom;
          if (maximized) area = work;
        }
        params->rgrc[0] = area;
        client_width_ = area.right - area.left;
        client_height_ = area.bottom - area.top;
        has_client_size_ = client_width_ > 0 && client_height_ > 0;
        return 0;
      }
      break;
    }
  }

  return DefWindowProc(window_handle_, message, wparam, lparam);
}

void Win32Window::CaptureNonClientTop() {
  if (window_handle_ == nullptr) {
    return;
  }
  POINT client_origin{0, 0};
  RECT window_rect{};
  if (!ClientToScreen(window_handle_, &client_origin)) {
    return;
  }
  if (!GetWindowRect(window_handle_, &window_rect)) {
    return;
  }
  const int top = static_cast<int>(client_origin.y - window_rect.top);
  non_client_top_ = top > 0 ? top : 0;
}

void Win32Window::RemoveCaption() {
  if (window_handle_ == nullptr) {
    return;
  }
  LONG style = GetWindowLong(window_handle_, GWL_STYLE);
  style &= ~static_cast<LONG>(WS_CAPTION);
  SetWindowLong(window_handle_, GWL_STYLE, style);
  SetWindowPos(window_handle_, nullptr, 0, 0, 0, 0,
               SWP_NOMOVE | SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE |
                   SWP_FRAMECHANGED);

  // 样式变更会让 DWM 重算边框，顺手再声明一次圆角，免得这一下回落到直角。
  const int corner_preference = DWMWCP_ROUND;
  DwmSetWindowAttribute(window_handle_, DWMWA_WINDOW_CORNER_PREFERENCE,
                        &corner_preference, sizeof(corner_preference));
}

void Win32Window::Destroy() {
  OnDestroy();

  if (window_handle_) {
    DestroyWindow(window_handle_);
    window_handle_ = nullptr;
  }
  if (g_active_window_count == 0) {
    WindowClassRegistrar::GetInstance()->UnregisterWindowClass();
  }
}

Win32Window* Win32Window::GetThisFromHandle(HWND const window) noexcept {
  return reinterpret_cast<Win32Window*>(
      GetWindowLongPtr(window, GWLP_USERDATA));
}

void Win32Window::SetChildContent(HWND content) {
  child_content_ = content;
  SetParent(content, window_handle_);
  // 同上：尺寸优先用 [WM_NCCALCSIZE] 里算好的值。
  int cw;
  int ch;
  if (has_client_size_) {
    cw = client_width_;
    ch = client_height_;
  } else {
    RECT frame = GetClientArea();
    cw = frame.right - frame.left;
    ch = frame.bottom - frame.top;
  }
  MoveWindow(content, 0, 0, cw, ch, true);

  SetFocus(child_content_);
}

RECT Win32Window::GetClientArea() {
  RECT frame;
  GetClientRect(window_handle_, &frame);
  return frame;
}

HWND Win32Window::GetHandle() {
  return window_handle_;
}

void Win32Window::SetQuitOnClose(bool quit_on_close) {
  quit_on_close_ = quit_on_close;
}

bool Win32Window::OnCreate() {
  // No-op; provided for subclasses.
  return true;
}

void Win32Window::OnDestroy() {
  // No-op; provided for subclasses.
}

void Win32Window::UpdateTheme(HWND const window) {
  DWORD light_mode;
  DWORD light_mode_size = sizeof(light_mode);
  LSTATUS result = RegGetValue(HKEY_CURRENT_USER, kGetPreferredBrightnessRegKey,
                               kGetPreferredBrightnessRegValue,
                               RRF_RT_REG_DWORD, nullptr, &light_mode,
                               &light_mode_size);

  if (result == ERROR_SUCCESS) {
    BOOL enable_dark_mode = light_mode == 0;
    DwmSetWindowAttribute(window, DWMWA_USE_IMMERSIVE_DARK_MODE,
                          &enable_dark_mode, sizeof(enable_dark_mode));
  }

  // 圆角（用户 2026-12-06：「四角是尖角，期望圆角」）。
  //
  // Windows 11 的 DWM 只给"看起来像普通窗口"的窗口画圆角；WS_CAPTION 摘掉
  // 之后它把我们的窗口当成无边框窗口，四角就变成直角。这里显式要求圆角：
  // 半径由系统给（Win11 是 8px），最大化 / 贴边时系统自己会切成直角，不用
  // 我们判断。Windows 10 没有这个属性，调用会失败——忽略即可。
  const int corner_preference = DWMWCP_ROUND;
  DwmSetWindowAttribute(window, DWMWA_WINDOW_CORNER_PREFERENCE,
                        &corner_preference, sizeof(corner_preference));
}
