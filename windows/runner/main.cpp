#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <windows.h>
#include <shobjidl.h>

#include "flutter_window.h"
#include "utils.h"

int APIENTRY wWinMain(_In_ HINSTANCE instance, _In_opt_ HINSTANCE prev,
                      _In_ wchar_t *command_line, _In_ int show_command) {
  // There must be only one local writer, even when both the installer
  // and the portable build are on this machine. The mutex lives until
  // process exit and does not match the upstream app.
  HANDLE instance_guard = ::CreateMutexW(
      nullptr, FALSE, L"Local\\SaberDriveDev-4FE4A091-A775-4D65-A9D3-20D88D4413F0");
  if (!instance_guard) {
    return EXIT_FAILURE;
  }
  if (::GetLastError() == ERROR_ALREADY_EXISTS) {
    if (HWND previous = ::FindWindowW(L"SABER_DRIVE_DEV_WINDOW", nullptr)) {
      if (::IsIconic(previous)) ::ShowWindow(previous, SW_RESTORE);
      ::SetForegroundWindow(previous);
    }
    ::CloseHandle(instance_guard);
    return EXIT_SUCCESS;
  }
  ::SetCurrentProcessExplicitAppUserModelID(L"SaberNotes.DriveDev.Windows");

  // Attach to console when present (e.g., 'flutter run') or create a
  // new console when running with a debugger.
  if (!::AttachConsole(ATTACH_PARENT_PROCESS) && ::IsDebuggerPresent()) {
    CreateAndAttachConsole();
  }

  // Initialize COM, so that it is available for use in the library and/or
  // plugins.
  ::CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);

  flutter::DartProject project(L"data");

  std::vector<std::string> command_line_arguments =
      GetCommandLineArguments();

  project.set_dart_entrypoint_arguments(std::move(command_line_arguments));

  FlutterWindow window(project);
  Win32Window::Point origin(10, 10);
  Win32Window::Size size(1280, 720);
  if (!window.CreateAndShow(L"Saber Drive Dev", origin, size)) {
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
