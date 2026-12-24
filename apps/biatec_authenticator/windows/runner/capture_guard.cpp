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

}  // namespace capture_guard
