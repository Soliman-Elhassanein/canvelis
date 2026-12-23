#ifndef RUNNER_FLUTTER_WINDOW_H_
#define RUNNER_FLUTTER_WINDOW_H_

#include <flutter/dart_project.h>
#include <flutter/encodable_value.h>
#include <flutter/flutter_view_controller.h>
#include <flutter/method_channel.h>
#include <flutter/plugin_registrar.h>

#include <memory>

#include "speech.h"
#include "vello_texture.h"
#include "win32_window.h"

// A window that does nothing but host a Flutter view.
class FlutterWindow : public Win32Window {
 public:
  // Creates a new FlutterWindow hosting a Flutter view running |project|.
  explicit FlutterWindow(const flutter::DartProject& project);
  virtual ~FlutterWindow();

 protected:
  // Win32Window:
  bool OnCreate() override;
  void OnDestroy() override;
  LRESULT MessageHandler(HWND window, UINT const message, WPARAM const wparam,
                         LPARAM const lparam) noexcept override;

 private:
  void RegisterCursorChannel();
  void ClearCustomCursor();
  bool ApplyImageCursor(const flutter::EncodableMap& args);
  static LRESULT CALLBACK FlutterViewCursorProc(HWND hwnd, UINT message,
                                                WPARAM wparam,
                                                LPARAM lparam) noexcept;

  // The project to run.
  flutter::DartProject project_;

  // The Flutter instance hosted by this window.
  std::unique_ptr<flutter::FlutterViewController> flutter_controller_;
  std::unique_ptr<flutter::PluginRegistrar> vello_plugin_registrar_;

  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>>
      cursor_channel_;
  std::unique_ptr<VelloTextureChannel> vello_texture_channel_;
  std::unique_ptr<Speech> speech_;
  HCURSOR custom_cursor_ = nullptr;
  HWND flutter_view_hwnd_ = nullptr;
  WNDPROC original_flutter_view_proc_ = nullptr;
};

#endif  // RUNNER_FLUTTER_WINDOW_H_
