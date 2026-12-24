#include "capture_guard.h"

#include <string>

// Not in a Windows SDK older than 10.0.19041.
#ifndef WDA_EXCLUDEFROMCAPTURE
#define WDA_EXCLUDEFROMCAPTURE 0x00000011
#endif

namespace capture_guard {

Protection Protect(HWND window, const Api& api) {
  DWORD error = ERROR_SUCCESS;
  if (!api.set(window, WDA_EXCLUDEFROMCAPTURE)) {
    error = ::GetLastError();
    // An older Windows can refuse the value; the black window is what it has.
    if (!api.set(window, WDA_MONITOR)) error = ::GetLastError();
  }
  DWORD affinity = WDA_NONE;
  if (!api.get(window, &affinity)) {
    error = ::GetLastError();
    affinity = WDA_NONE;
  }
  if (affinity == WDA_EXCLUDEFROMCAPTURE) return Protection::kExcluded;
  if (affinity == WDA_MONITOR) {
    ::OutputDebugStringW(L"biatec_authenticator: this Windows shows the window as black in a screen capture and does not leave it out.\n");
    return Protection::kBlack;
  }
  ::OutputDebugStringW((L"biatec_authenticator: the window is NOT protected from screen capture (error " + std::to_wstring(error) + L").\n").c_str());
  return Protection::kNone;
}

void KeepProtected(HWND window, UINT message, LPARAM lparam, const Api& api) {
  if (message == WM_WINDOWPOSCHANGED) {
    // Sent after every move too: only a change of what is visible counts. SWP_STATECHANGED (minimized, restored) is not in the headers.
    constexpr UINT kStateChanged = 0x8000;
    const UINT flags = reinterpret_cast<const WINDOWPOS*>(lparam)->flags;
    if ((flags & (SWP_SHOWWINDOW | SWP_HIDEWINDOW | kStateChanged)) == 0) return;
  } else if (message != WM_SHOWWINDOW) {
    return;
  }
  DWORD affinity = WDA_NONE;
  if (api.get(window, &affinity) && affinity != WDA_NONE) return;
  Protect(window, api);
}

}  // namespace capture_guard
