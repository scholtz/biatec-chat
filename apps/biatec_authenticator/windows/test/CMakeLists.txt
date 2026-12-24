# Tests of the native code of the Windows app. They are part of its CMake project so that they are compiled with its settings (_HAS_EXCEPTIONS=0 matters for
# key_error_test), and are left out of the app's own build. After `flutter build windows`, in apps/biatec_authenticator:
#
#   cmake --build build/windows/x64 --config Release --target native_tests
#   build/windows/x64/test/Release/key_error_test.exe
#   build/windows/x64/test/Release/capture_guard_test.exe
#
# keystore_soft_test MAKES AND DELETES the keys of the app for the signed-in Windows user (keystore_test.cpp): it is not in native_tests, and CI runs it.
function(native_test NAME)
  add_executable(${NAME} EXCLUDE_FROM_ALL ${ARGN})
  apply_standard_settings(${NAME})
  target_compile_definitions(${NAME} PRIVATE "NOMINMAX")
  target_link_libraries(${NAME} PRIVATE "ncrypt.lib" "bcrypt.lib" "crypt32.lib" "user32.lib" "gdi32.lib")
endfunction()

native_test(key_error_test "key_error_test.cpp")
native_test(capture_guard_test "capture_guard_test.cpp" "../runner/capture_guard.cpp")
native_test(keystore_soft_test "keystore_test.cpp")
target_compile_definitions(keystore_soft_test PRIVATE "BIATEC_KEYSTORE_WITHOUT_TPM")

add_custom_target(native_tests DEPENDS key_error_test capture_guard_test)
