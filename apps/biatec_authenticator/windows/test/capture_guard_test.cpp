// BCHAT-091: the window of the app is protected from screen capture.
//
//   capture_guard_test.exe                 the calls and the state of windows that are never on the screen
//   capture_guard_test.exe --pixels        also shows a small coloured window for a moment and takes a screenshot of it (needs a real desktop)
//   capture_guard_test.exe --app <exe>     starts the built app, waits for its window, asks Windows whether it is protected, and ends the app. Not on a computer
//                                          with an enrollment: the app reads it.
#include "../runner/capture_guard.h"

#include <cstdio>
#include <cstring>
#include <string>

#ifndef WDA_EXCLUDEFROMCAPTURE
#define WDA_EXCLUDEFROMCAPTURE 0x00000011
#endif

using capture_guard::Api;
using capture_guard::KeepProtected;
using capture_guard::Protect;
using capture_guard::Protection;

static int failed = 0;
static void Check(bool ok, const char* what) {
  printf("  %s %s\n", ok ? "ok  " : "FAIL", what);
  if (!ok) failed++;
}

static DWORD AffinityOf(HWND window) {
  DWORD affinity = 0xFFFFFFFF;
  return ::GetWindowDisplayAffinity(window, &affinity) ? affinity : 0xFFFFFFFF;
}

// What was written to the debug output: OutputDebugStringW raises this exception, with the length and the text, before anything else.
static std::wstring g_logged;
static LONG CALLBACK OnException(EXCEPTION_POINTERS* info) {
  const EXCEPTION_RECORD& record = *info->ExceptionRecord;
  if (record.ExceptionCode == 0x4001000A && record.NumberParameters >= 2) {
    g_logged += reinterpret_cast<const wchar_t*>(record.ExceptionInformation[1]);
  }
  return EXCEPTION_CONTINUE_SEARCH;
}

constexpr COLORREF kColour = RGB(255, 0, 254);

// The window procedure of the app in short: every message goes to KeepProtected first.
static bool g_guarded = true;
static LRESULT CALLBACK OnMessage(HWND window, UINT message, WPARAM wparam, LPARAM lparam) {
  if (g_guarded) KeepProtected(window, message, lparam);
  return ::DefWindowProcW(window, message, wparam, lparam);
}

static HWND MakeWindow(int x, int y) {
  static const ATOM window_class = [] {
    WNDCLASSW c = {};
    c.lpfnWndProc = OnMessage;
    c.hInstance = ::GetModuleHandleW(nullptr);
    c.hbrBackground = ::CreateSolidBrush(kColour);
    c.lpszClassName = L"biatec_capture_guard_test";
    return ::RegisterClassW(&c);
  }();
  return ::CreateWindowExW(WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE | WS_EX_TOPMOST, MAKEINTATOM(window_class), L"", WS_POPUP, x, y, 80, 80,
                           nullptr, nullptr, ::GetModuleHandleW(nullptr), nullptr);
}

static void Pump(DWORD milliseconds) {
  const ULONGLONG end = ::GetTickCount64() + milliseconds;
  do {
    MSG message;
    while (::PeekMessageW(&message, nullptr, 0, 0, PM_REMOVE)) ::DispatchMessageW(&message);
    ::Sleep(10);
  } while (::GetTickCount64() < end);
}

// The colour of a screenshot at a point of the screen.
static COLORREF Screenshot(int x, int y) {
  const HDC screen = ::GetDC(nullptr);
  const HDC memory = ::CreateCompatibleDC(screen);
  const HBITMAP bitmap = ::CreateCompatibleBitmap(screen, 1, 1);
  const HGDIOBJ old = ::SelectObject(memory, bitmap);
  ::BitBlt(memory, 0, 0, 1, 1, screen, x, y, SRCCOPY | CAPTUREBLT);
  const COLORREF colour = ::GetPixel(memory, 0, 0);
  ::SelectObject(memory, old);
  ::DeleteObject(bitmap);
  ::DeleteDC(memory);
  ::ReleaseDC(nullptr, screen);
  return colour;
}

static void TestWindows() {
  printf("-- real windows\n");
  HWND window = MakeWindow(-5000, -5000);
  Check(AffinityOf(window) == WDA_NONE, "a new window is not protected by itself");
  g_logged.clear();
  Check(Protect(window) == Protection::kExcluded, "a window is left out of captures");
  Check(AffinityOf(window) == WDA_EXCLUDEFROMCAPTURE, "Windows says so");
  Check(g_logged.empty(), "nothing to log");
  struct Step {
    int how;
    const char* name;
  };
  constexpr Step kSteps[] = {{SW_SHOWNOACTIVATE, "shown"}, {SW_SHOWMINNOACTIVE, "minimized"}, {SW_SHOWNOACTIVATE, "restored"},
                             {SW_HIDE, "hidden"},          {SW_SHOWNA, "shown again"}};
  for (const Step& step : kSteps) {
    ::ShowWindow(window, step.how);
    Check(AffinityOf(window) == WDA_EXCLUDEFROMCAPTURE, (std::string("still protected after it is ") + step.name).c_str());
  }
  // What Windows does by itself, for whoever reads the log: this is why KeepProtected is there.
  g_guarded = false;
  const HWND bare = MakeWindow(-5000, -5000);
  Protect(bare);
  for (const Step& step : kSteps) {
    ::ShowWindow(bare, step.how);
    printf("  (without KeepProtected, %s: %#lx)\n", step.name, AffinityOf(bare));
    Protect(bare);
  }
  ::DestroyWindow(bare);
  g_guarded = true;

  const HWND child = ::CreateWindowExW(0, L"STATIC", L"", WS_CHILD, 0, 0, 10, 10, window, nullptr, nullptr, nullptr);
  g_logged.clear();
  Check(Protect(child) == Protection::kNone, "a window Windows refuses is not reported as protected");
  Check(g_logged.find(L"NOT protected") != std::wstring::npos, "and that is written to the log");
  Check(Protect(nullptr) == Protection::kNone, "no window: not protected");
  ::DestroyWindow(window);

  window = MakeWindow(-5000, -5000);
  Check(AffinityOf(window) == WDA_NONE && Protect(window) == Protection::kExcluded, "a window made again needs, and gets, its own protection");
  ::DestroyWindow(window);
}

static DWORD g_state = WDA_NONE;

static void TestStandIns() {
  printf("-- older and failing Windows\n");
  Api older;
  older.set = [](HWND, DWORD affinity) -> BOOL {
    if (affinity > WDA_MONITOR) {
      ::SetLastError(ERROR_INVALID_PARAMETER);
      return FALSE;
    }
    g_state = affinity;
    return TRUE;
  };
  older.get = [](HWND, DWORD* affinity) -> BOOL {
    *affinity = g_state;
    return TRUE;
  };
  g_state = WDA_NONE;
  g_logged.clear();
  Check(Protect(nullptr, older) == Protection::kBlack && g_state == WDA_MONITOR, "a Windows that only knows the black window gets that");
  Check(!g_logged.empty(), "and it is logged");

  Api refusing = older;
  refusing.set = [](HWND, DWORD) -> BOOL {
    ::SetLastError(ERROR_ACCESS_DENIED);
    return FALSE;
  };
  g_state = WDA_NONE;
  g_logged.clear();
  Check(Protect(nullptr, refusing) == Protection::kNone, "refused: not protected");
  Check(g_logged.find(L"error 5") != std::wstring::npos, "the log names the error");

  const auto moved = [&refusing](UINT flags) {
    WINDOWPOS position = {};
    position.flags = flags;
    g_logged.clear();
    KeepProtected(nullptr, WM_WINDOWPOSCHANGED, reinterpret_cast<LPARAM>(&position), refusing);
    return !g_logged.empty();
  };
  Check(!moved(SWP_NOSIZE) && moved(SWP_SHOWWINDOW), "a refusal is logged when the window is shown, not at every move");

  Api silent = older;
  silent.set = [](HWND, DWORD) -> BOOL { return TRUE; };
  Check(Protect(nullptr, silent) == Protection::kNone, "accepted without an effect: not protected");

  Api blind = older;
  blind.get = [](HWND, DWORD*) -> BOOL { return FALSE; };
  Check(Protect(nullptr, blind) == Protection::kNone, "cannot be read back: not protected");
}

static void TestPixels() {
  printf("-- a screenshot\n");
  g_guarded = false;  // showing the window would protect it
  const HWND window = MakeWindow(100, 100);
  ::ShowWindow(window, SW_SHOWNOACTIVATE);
  ::UpdateWindow(window);
  Pump(500);
  Check(Screenshot(140, 140) == kColour, "without protection the window is in the screenshot (otherwise this desktop cannot show the difference)");
  g_guarded = true;
  Protect(window);
  Pump(500);
  Check(Screenshot(140, 140) != kColour, "with protection it is not");
  ::ShowWindow(window, SW_HIDE);
  Pump(200);
  ::ShowWindow(window, SW_SHOWNOACTIVATE);
  Pump(500);
  Check(Screenshot(140, 140) != kColour, "and not after it was hidden and shown again");
  ::DestroyWindow(window);
}

struct Search {
  DWORD process;
  HWND found;
};
static BOOL CALLBACK FindAppWindow(HWND window, LPARAM parameter) {
  auto* search = reinterpret_cast<Search*>(parameter);
  DWORD process = 0;
  ::GetWindowThreadProcessId(window, &process);
  wchar_t name[64] = {};
  ::GetClassNameW(window, name, 64);
  if (process != search->process || !::IsWindowVisible(window) || std::wstring(name) != L"FLUTTER_RUNNER_WIN32_WINDOW") return TRUE;
  search->found = window;
  return FALSE;
}

static void TestApp(const char* path) {
  printf("-- the app\n");
  std::string command = std::string("\"") + path + "\"";
  STARTUPINFOA startup = {};
  startup.cb = sizeof(startup);
  PROCESS_INFORMATION process = {};
  if (!::CreateProcessA(path, command.data(), nullptr, nullptr, FALSE, 0, nullptr, nullptr, &startup, &process)) {
    Check(false, "the app starts");
    return;
  }
  Search search = {process.dwProcessId, nullptr};
  // The window is shown with the first frame.
  for (int i = 0; i < 600 && search.found == nullptr; i++) {
    ::EnumWindows(FindAppWindow, reinterpret_cast<LPARAM>(&search));
    if (::WaitForSingleObject(process.hProcess, 100) == WAIT_OBJECT_0) break;
  }
  Check(search.found != nullptr, "the app shows its window");
  if (search.found != nullptr) {
    Check(AffinityOf(search.found) == WDA_EXCLUDEFROMCAPTURE, "the window of the app is left out of captures");
    bool kept = true;
    for (const int how : {SW_MINIMIZE, SW_RESTORE, SW_HIDE, SW_SHOW}) {
      ::ShowWindow(search.found, how);
      kept = kept && AffinityOf(search.found) == WDA_EXCLUDEFROMCAPTURE;
    }
    Check(kept, "and still is after it is minimized, restored, hidden and shown again");
  }
  ::TerminateProcess(process.hProcess, 0);
  ::WaitForSingleObject(process.hProcess, 10000);
  ::CloseHandle(process.hThread);
  ::CloseHandle(process.hProcess);
}

int main(int argc, char** argv) {
  setvbuf(stdout, nullptr, _IONBF, 0);
  if (argc == 3 && std::strcmp(argv[1], "--app") == 0) {
    TestApp(argv[2]);
  } else if (argc == 1 || (argc == 2 && std::strcmp(argv[1], "--pixels") == 0)) {
    ::AddVectoredExceptionHandler(1, OnException);
    TestWindows();
    TestStandIns();
    if (argc == 2) TestPixels();
  } else {
    printf("usage: capture_guard_test [--pixels | --app <exe>]\n");
    return 2;
  }
  printf(failed ? "FAILED: %d\n" : "ALL OK\n", failed);
  return failed;
}
