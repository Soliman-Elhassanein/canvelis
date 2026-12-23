#include "flutter_window.h"

#include <flutter/standard_method_codec.h>

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <optional>
#include <variant>
#include <vector>

#include "flutter/generated_plugin_registrant.h"

namespace {

constexpr wchar_t kCursorWindowProp[] = L"CanvelisCursorWindow";

bool ReadInt(const flutter::EncodableMap& map, const char* key, int64_t* out) {
  const auto it = map.find(flutter::EncodableValue(key));
  if (it == map.end()) {
    return false;
  }
  if (const auto* v32 = std::get_if<int32_t>(&it->second)) {
    *out = *v32;
    return true;
  }
  if (const auto* v64 = std::get_if<int64_t>(&it->second)) {
    *out = *v64;
    return true;
  }
  return false;
}

bool ReadDouble(const flutter::EncodableMap& map,
                const char* key,
                double* out) {
  const auto it = map.find(flutter::EncodableValue(key));
  if (it == map.end()) {
    return false;
  }
  if (const auto* vd = std::get_if<double>(&it->second)) {
    *out = *vd;
    return true;
  }
  if (const auto* v32 = std::get_if<int32_t>(&it->second)) {
    *out = static_cast<double>(*v32);
    return true;
  }
  if (const auto* v64 = std::get_if<int64_t>(&it->second)) {
    *out = static_cast<double>(*v64);
    return true;
  }
  return false;
}

}  // namespace

FlutterWindow::FlutterWindow(const flutter::DartProject& project)
    : project_(project) {}

FlutterWindow::~FlutterWindow() {}

bool FlutterWindow::OnCreate() {
  if (!Win32Window::OnCreate()) {
    return false;
  }

  RECT frame = GetClientArea();

  // The size here must match the window dimensions to avoid unnecessary surface
  // creation / destruction in the startup path.
  flutter_controller_ = std::make_unique<flutter::FlutterViewController>(
      frame.right - frame.left, frame.bottom - frame.top, project_);
  // Ensure that basic setup of the controller was successful.
  if (!flutter_controller_->engine() || !flutter_controller_->view()) {
    return false;
  }
  RegisterPlugins(flutter_controller_->engine());
  SetChildContent(flutter_controller_->view()->GetNativeWindow());

  flutter_view_hwnd_ = flutter_controller_->view()->GetNativeWindow();
  if (flutter_view_hwnd_ != nullptr) {
    ::SetPropW(flutter_view_hwnd_, kCursorWindowProp, this);
    original_flutter_view_proc_ = reinterpret_cast<WNDPROC>(
        ::SetWindowLongPtrW(
            flutter_view_hwnd_, GWLP_WNDPROC,
            reinterpret_cast<LONG_PTR>(&FlutterWindow::FlutterViewCursorProc)));
  }
  RegisterCursorChannel();
  speech_ = std::make_unique<Speech>(
      flutter_controller_->engine()->messenger(), GetHandle());
  FlutterDesktopPluginRegistrarRef plugin_registrar =
      flutter_controller_->engine()->GetRegistrarForPlugin(
          "CanvelisVelloTexture");
  if (plugin_registrar != nullptr &&
      FlutterDesktopPluginRegistrarGetMessenger(plugin_registrar) != nullptr &&
      FlutterDesktopRegistrarGetTextureRegistrar(plugin_registrar) != nullptr) {
    vello_plugin_registrar_ =
        std::make_unique<flutter::PluginRegistrar>(plugin_registrar);
    vello_texture_channel_ = std::make_unique<VelloTextureChannel>(
        vello_plugin_registrar_->messenger(),
        vello_plugin_registrar_->texture_registrar());
  }

  flutter_controller_->engine()->SetNextFrameCallback([&]() {
    this->Show();
  });

  // Flutter can complete the first frame before the "show window" callback is
  // registered. The following call ensures a frame is pending to ensure the
  // window is shown. It is a no-op if the first frame hasn't completed yet.
  flutter_controller_->ForceRedraw();

  return true;
}

void FlutterWindow::OnDestroy() {
  if (cursor_channel_) {
    cursor_channel_->SetMethodCallHandler(nullptr);
    cursor_channel_.reset();
  }
  speech_.reset();
  vello_texture_channel_.reset();
  vello_plugin_registrar_.reset();
  if (flutter_view_hwnd_ != nullptr && ::IsWindow(flutter_view_hwnd_)) {
    if (original_flutter_view_proc_ != nullptr) {
      ::SetWindowLongPtrW(
          flutter_view_hwnd_, GWLP_WNDPROC,
          reinterpret_cast<LONG_PTR>(original_flutter_view_proc_));
    }
    ::RemovePropW(flutter_view_hwnd_, kCursorWindowProp);
  }
  flutter_view_hwnd_ = nullptr;
  original_flutter_view_proc_ = nullptr;
  ClearCustomCursor();

  if (flutter_controller_) {
    flutter_controller_ = nullptr;
  }

  Win32Window::OnDestroy();
}

void FlutterWindow::ClearCustomCursor() {
  if (custom_cursor_ != nullptr) {
    ::DestroyIcon(custom_cursor_);
    custom_cursor_ = nullptr;
  }
}

bool FlutterWindow::ApplyImageCursor(const flutter::EncodableMap& args) {
  const auto bytes_it = args.find(flutter::EncodableValue("bytes"));
  if (bytes_it == args.end()) {
    return false;
  }
  const auto* bytes = std::get_if<std::vector<uint8_t>>(&bytes_it->second);
  int64_t width = 0;
  int64_t height = 0;
  double hot_x = 0.0;
  double hot_y = 0.0;
  double scale = 1.0;
  if (bytes == nullptr || !ReadInt(args, "width", &width) ||
      !ReadInt(args, "height", &height) || !ReadDouble(args, "hotX", &hot_x) ||
      !ReadDouble(args, "hotY", &hot_y) || !ReadDouble(args, "scale", &scale)) {
    return false;
  }
  if (width < 1 || width > 256 || height < 1 || height > 256) {
    return false;
  }
  const size_t px_count =
      static_cast<size_t>(width) * static_cast<size_t>(height);
  if (bytes->size() != px_count * 4) {
    return false;
  }
  if (!std::isfinite(hot_x) || !std::isfinite(hot_y) ||
      !std::isfinite(scale) || !(scale >= 1.0 && scale <= 8.0)) {
    return false;
  }

  BITMAPV5HEADER bi = {};
  bi.bV5Size = sizeof(BITMAPV5HEADER);
  bi.bV5Width = static_cast<LONG>(width);
  bi.bV5Height = -static_cast<LONG>(height);
  bi.bV5Planes = 1;
  bi.bV5BitCount = 32;
  bi.bV5Compression = BI_BITFIELDS;
  bi.bV5RedMask = 0x00FF0000;
  bi.bV5GreenMask = 0x0000FF00;
  bi.bV5BlueMask = 0x000000FF;
  bi.bV5AlphaMask = 0xFF000000;

  HDC hdc = ::GetDC(nullptr);
  void* bits = nullptr;
  HBITMAP color = ::CreateDIBSection(
      hdc, reinterpret_cast<const BITMAPINFO*>(&bi), DIB_RGB_COLORS, &bits,
      nullptr, 0);
  if (hdc != nullptr) {
    ::ReleaseDC(nullptr, hdc);
  }
  if (color == nullptr || bits == nullptr) {
    if (color != nullptr) {
      ::DeleteObject(color);
    }
    return false;
  }

  auto* dst = static_cast<uint8_t*>(bits);
  for (size_t i = 0; i < px_count; ++i) {
    const uint32_t r = (*bytes)[i * 4 + 0];
    const uint32_t g = (*bytes)[i * 4 + 1];
    const uint32_t b = (*bytes)[i * 4 + 2];
    const uint32_t a = (*bytes)[i * 4 + 3];
    dst[i * 4 + 0] = static_cast<uint8_t>((b * a + 127) / 255);
    dst[i * 4 + 1] = static_cast<uint8_t>((g * a + 127) / 255);
    dst[i * 4 + 2] = static_cast<uint8_t>((r * a + 127) / 255);
    dst[i * 4 + 3] = static_cast<uint8_t>(a);
  }

  const size_t mask_stride = ((static_cast<size_t>(width) + 15) / 16) * 2;
  std::vector<uint8_t> mask_bits(mask_stride * static_cast<size_t>(height), 0);
  HBITMAP mask = ::CreateBitmap(static_cast<int>(width), static_cast<int>(height),
                                1, 1, mask_bits.data());
  if (mask == nullptr) {
    ::DeleteObject(color);
    return false;
  }

  const long hot_x_px =
      std::clamp(std::lround(hot_x * scale), 0L, static_cast<long>(width - 1));
  const long hot_y_px =
      std::clamp(std::lround(hot_y * scale), 0L, static_cast<long>(height - 1));

  ICONINFO ii = {};
  ii.fIcon = FALSE;
  ii.xHotspot = static_cast<DWORD>(hot_x_px);
  ii.yHotspot = static_cast<DWORD>(hot_y_px);
  ii.hbmMask = mask;
  ii.hbmColor = color;

  HCURSOR cursor = ::CreateIconIndirect(&ii);
  ::DeleteObject(color);
  ::DeleteObject(mask);
  if (cursor == nullptr) {
    return false;
  }

  ClearCustomCursor();
  custom_cursor_ = cursor;
  ::SetCursor(custom_cursor_);
  return true;
}

void FlutterWindow::RegisterCursorChannel() {
  cursor_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(), "canvelis/cursor",
          &flutter::StandardMethodCodec::GetInstance());
  cursor_channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                 result) {
        if (call.method_name() == "resetCursor") {
          ClearCustomCursor();
          ::SetCursor(::LoadCursor(nullptr, IDC_ARROW));
          result->Success();
          return;
        }
        if (call.method_name() == "setImageCursor") {
          const auto* args = call.arguments();
          const auto* map = args == nullptr
                                ? nullptr
                                : std::get_if<flutter::EncodableMap>(args);
          const bool applied = map != nullptr && ApplyImageCursor(*map);
          result->Success(flutter::EncodableValue(applied));
          return;
        }
        result->NotImplemented();
      });
}

LRESULT CALLBACK FlutterWindow::FlutterViewCursorProc(HWND hwnd, UINT message,
                                                      WPARAM wparam,
                                                      LPARAM lparam) noexcept {
  auto* self = reinterpret_cast<FlutterWindow*>(
      ::GetPropW(hwnd, kCursorWindowProp));
  WNDPROC orig = self != nullptr ? self->original_flutter_view_proc_ : nullptr;
  if (message == WM_SETCURSOR && LOWORD(lparam) == HTCLIENT &&
      self != nullptr && self->custom_cursor_ != nullptr) {
    ::SetCursor(self->custom_cursor_);
    return TRUE;
  }
  if (message == WM_NCDESTROY && self != nullptr) {
    if (orig != nullptr) {
      ::SetWindowLongPtrW(hwnd, GWLP_WNDPROC, reinterpret_cast<LONG_PTR>(orig));
    }
    ::RemovePropW(hwnd, kCursorWindowProp);
    self->flutter_view_hwnd_ = nullptr;
    self->original_flutter_view_proc_ = nullptr;
  }
  return orig != nullptr ? ::CallWindowProcW(orig, hwnd, message, wparam, lparam)
                         : ::DefWindowProcW(hwnd, message, wparam, lparam);
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
  if (message == WM_SETCURSOR && LOWORD(lparam) == HTCLIENT &&
      custom_cursor_ != nullptr) {
    ::SetCursor(custom_cursor_);
    return TRUE;
  }

  if (message == kSpeechMessage && speech_) {
    speech_->HandleEvents();
    return 0;
  }

  // Give Flutter, including plugins, an opportunity to handle window messages.
  if (flutter_controller_) {
    std::optional<LRESULT> result =
        flutter_controller_->HandleTopLevelWindowProc(hwnd, message, wparam,
                                                      lparam);
    if (result) {
      return *result;
    }
  }

  switch (message) {
    case WM_FONTCHANGE:
      flutter_controller_->engine()->ReloadSystemFonts();
      break;
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}
