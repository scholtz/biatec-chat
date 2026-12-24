// BCHAT-091: keeps the app's window out of screenshots, screen recordings and shared screens, as FLAG_SECURE does on Android and ScreenCover on iOS.
//
// Like there, every screen is covered and not only some: the window is protected before its first frame and stays so until it is destroyed, also while it is
// hidden, minimized and shown again (Windows can drop it then, so KeepProtected looks). A dialog, menu or tooltip of the app is drawn inside this window. Windows of others are not covered: the file picker, the
// share dialog and the Windows Hello prompt.
#pragma once

#include <windows.h>

namespace capture_guard {

enum class Protection {
  kExcluded,  // not in the capture at all (Windows 10 version 2004 and later)
  kBlack,     // in the capture as an empty window (older Windows)
  kNone,      // not protected
};

// The two calls of Windows, so a test can stand in for an older or a failing one.
struct Api {
  BOOL(WINAPI* set)(HWND, DWORD) = ::SetWindowDisplayAffinity;
  BOOL(WINAPI* get)(HWND, DWORD*) = ::GetWindowDisplayAffinity;
};

// Protects the top-level `window` of this process, and answers what Windows then says about it, not what was asked for. Anything less than kExcluded is written
// to the debug output.
Protection Protect(HWND window, const Api& api = Api());

// For the window's message handler, with every message: protects the window again when it is shown, hidden, minimized or restored and Windows dropped the
// protection.
void KeepProtected(HWND window, UINT message, LPARAM lparam, const Api& api = Api());

}  // namespace capture_guard
