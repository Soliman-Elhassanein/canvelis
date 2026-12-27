#ifndef RUNNER_FLUTTER_WINDOW_H_
#define RUNNER_FLUTTER_WINDOW_H_

#include <flutter/dart_project.h>
#include <flutter/encodable_value.h>
#include <flutter/flutter_view_controller.h>
#include <flutter/method_channel.h>
#include <flutter/plugin_registrar.h>

#include <memory>
#include <optional>

#include "speech.h"
#include "vello_texture.h"
#include "win32_window.h"

class FlutterWindow : public Win32Window {
 public:
  explicit FlutterWindow(const flutter::DartProject& project);
  virtual ~FlutterWindow();

 protected:
  bool OnCreate() override;
  void OnDestroy() override;
  LRESULT MessageHandler(HWND window, UINT const message, WPARAM const wparam,
                         LPARAM const lparam) noexcept override;

 private:
  void RegisterCursorChannel();
  void RegisterWindowChannel();
  void ReportMaximized();
  void ClearCustomCursor();
  bool ApplyImageCursor(const flutter::EncodableMap& args);
  static LRESULT CALLBACK FlutterViewCursorProc(HWND hwnd, UINT message,
                                                WPARAM wparam,
                                                LPARAM lparam) noexcept;

  flutter::DartProject project_;

  std::unique_ptr<flutter::FlutterViewController> flutter_controller_;
  std::unique_ptr<flutter::PluginRegistrar> vello_plugin_registrar_;

  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>>
      cursor_channel_;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>>
      window_channel_;
  HICON window_icon_ = nullptr;
  bool integrated_ = false;
  std::optional<bool> maximized_;
  std::unique_ptr<VelloTextureChannel> vello_texture_channel_;
  std::unique_ptr<Speech> speech_;
  HCURSOR custom_cursor_ = nullptr;
  HWND flutter_view_hwnd_ = nullptr;
  WNDPROC original_flutter_view_proc_ = nullptr;
};

#endif
