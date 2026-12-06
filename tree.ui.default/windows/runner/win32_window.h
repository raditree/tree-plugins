#ifndef RUNNER_WIN32_WINDOW_H_
#define RUNNER_WIN32_WINDOW_H_

#include <windows.h>

#include <functional>
#include <memory>
#include <string>

// A class abstraction for a high DPI-aware Win32 Window. Intended to be
// inherited from by classes that wish to specialize with custom
// rendering and input handling
class Win32Window {
 public:
  struct Point {
    unsigned int x;
    unsigned int y;
    Point(unsigned int x, unsigned int y) : x(x), y(y) {}
  };

  struct Size {
    unsigned int width;
    unsigned int height;
    Size(unsigned int width, unsigned int height)
        : width(width), height(height) {}
  };

  Win32Window();
  virtual ~Win32Window();

  // Creates a win32 window with |title| that is positioned and sized using
  // |origin| and |size|. New windows are created on the default monitor. Window
  // sizes are specified to the OS in physical pixels, hence to ensure a
  // consistent size this function will scale the inputted width and height as
  // as appropriate for the default monitor. The window is invisible until
  // |Show| is called. Returns true if the window was created successfully.
  bool Create(const std::wstring& title, const Point& origin, const Size& size);

  // Show the current window. Returns true if the window was successfully shown.
  bool Show();

  // Release OS resources associated with window.
  void Destroy();

  // Inserts |content| into the window tree.
  void SetChildContent(HWND content);

  // Returns the backing Window handle to enable clients to set icon and other
  // window properties. Returns nullptr if the window has been destroyed.
  HWND GetHandle();

  // If true, closing this window will quit the application.
  void SetQuitOnClose(bool quit_on_close);

  // Return a RECT representing the bounds of the current client area.
  RECT GetClientArea();

 protected:
  // Processes and route salient window messages for mouse handling,
  // size change and DPI. Delegates handling of these to member overloads that
  // inheriting classes can handle.
  virtual LRESULT MessageHandler(HWND window,
                                 UINT const message,
                                 WPARAM const wparam,
                                 LPARAM const lparam) noexcept;

  // Called when CreateAndShow is called, allowing subclass window-related
  // setup. Subclasses should return false if setup fails.
  virtual bool OnCreate();

  // Called when Destroy is called.
  virtual void OnDestroy();

 private:
  friend class WindowClassRegistrar;

  /// 子类化的窗口过程：只干一件事——把最大化矩形钉在**工作区**上。
  ///
  /// 为什么不用 [WM_GETMINMAXINFO] 分支：`window_manager` 插件通过
  /// `TopLevelWindowProcDelegate` **无条件**接管这条消息（它 `return 0`），
  /// runner 的消息处理根本轮不到，最大化矩形就还是系统默认的"整屏 + 边框"，
  /// 结果内容盖住任务栏（用户 2026-12-06：「全屏时把 Taskbar 都给遮掉了」）。
  /// 换成 WNDPROC 子类化：我们排在整条链的最前面，改完 mmi 再原样往下传。
  static LRESULT CALLBACK WorkAreaWindowProc(HWND hwnd, UINT message,
                                             WPARAM wparam,
                                             LPARAM lparam) noexcept;

  /// 子类化之前的窗口过程（本窗口类共用同一个）。
  static WNDPROC original_window_proc_;

  // OS callback called by message pump. Handles the WM_NCCREATE message which
  // is passed when the non-client area is being created and enables automatic
  // non-client DPI scaling so that the non-client area automatically
  // responsponds to changes in DPI. All other messages are handled by
  // MessageHandler.
  static LRESULT CALLBACK WndProc(HWND const window,
                                  UINT const message,
                                  WPARAM const wparam,
                                  LPARAM const lparam) noexcept;

  // Retrieves a class instance pointer for |window|
  static Win32Window* GetThisFromHandle(HWND const window) noexcept;

  // Update the window frame's theme to match the system theme.
  static void UpdateTheme(HWND const window);

  // 记录"窗口顶边 → 客户区顶边"的高度（即标题栏 + 上边框）。
  // 必须在 [RemoveCaption] 之前调用：去掉标题栏之后这个差值就恒为 0 了。
  void CaptureNonClientTop();

  // 把 WS_CAPTION 从窗口样式里去掉（自绘标题栏 / 用户 2026-12-05）。
  //
  // 只去掉标题栏：WS_THICKFRAME（缩放边框）、WS_MAXIMIZEBOX、WS_MINIMIZEBOX、
  // WS_SYSMENU 全部保留——DWM 阴影、圆角、Aero Snap 与 Win+方向键都靠它们。
  void RemoveCaption();

  bool quit_on_close_ = false;

  // 带标题栏时窗口顶边到客户区顶边的物理像素高度（见 [CaptureNonClientTop]）。
  int non_client_top_ = 0;

  // 最近一次 [WM_NCCALCSIZE] 里定下来的客户区尺寸（物理像素）。
  //
  // 为什么不用 `GetClientRect()`：跨进程 `SetWindowPos` 期间，窗口过程收到
  // `WM_SIZE` 时 `GetClientRect()/GetWindowRect()` 读到的还是**旧**矩形
  // （2026-12-05 实测：窗口已经是 1000×720@(150,120)，读出来仍是
  // 900×700@(120,90)）。照它 MoveWindow，Flutter 视图就永远比窗口慢一步，
  // 表现为"窗口顶部一段内容看不见 / 内容整块错位"。所以以自己算的为准。
  int client_width_ = 0;
  int client_height_ = 0;
  bool has_client_size_ = false;

  // window handle for top level window.
  HWND window_handle_ = nullptr;

  // window handle for hosted content.
  HWND child_content_ = nullptr;
};

#endif  // RUNNER_WIN32_WINDOW_H_
