#include "vello_texture.h"
#include "vello_texture_lifecycle.h"

#include <d3d11_1.h>
#include <dxgi1_2.h>
#include <flutter/encodable_value.h>
#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>
#include <windows.h>
#include <wrl/client.h>

#include <chrono>
#include <cstdint>
#include <cstring>
#include <map>
#include <mutex>
#include <string>
#include <thread>
#include <variant>
#include <vector>

namespace {

using Microsoft::WRL::ComPtr;

constexpr int32_t kLost = 2;
constexpr int32_t kGone = 3;
constexpr size_t kMaxSlots = 8;
constexpr size_t kUuidSize = 16;

struct CanvelisVelloShared {
  uint64_t serial;
  uint64_t memory_size;
  uint32_t width;
  uint32_t height;
  uintptr_t handle;
};

struct CanvelisVelloEntry {
  int32_t (*acquire)(int64_t target, uint32_t slot, int64_t generation,
                     uint64_t known_serial, CanvelisVelloShared* out);
  int32_t (*release)(int64_t target, uint32_t slot, int64_t generation);
  int32_t (*discard)(int64_t target, uint32_t slot, int64_t generation);
};

struct Imported {
  uint64_t serial = 0;
  uint32_t width = 0;
  uint32_t height = 0;
  ComPtr<ID3D11Texture2D> shared_source;
  ComPtr<ID3D11Texture2D> legacy_target;
  ComPtr<ID3D11Query> copy_done_query;
  HANDLE dxgi_handle = nullptr;
};

struct Binding {
  int64_t generation = 0;
  bool acquired = false;
  bool retired = false;
  int active_samples = 0;
};

struct Retire {
  uint32_t slot;
  int64_t generation;
  int64_t after;
};

struct Stats {
  int64_t presented = 0;
  int64_t acquired = 0;
  int64_t imported = 0;
  int64_t released = 0;
  int64_t discarded = 0;
};

struct Target {
  int64_t id = 0;
  const CanvelisVelloEntry* entry = nullptr;
  ComPtr<ID3D11Device> device;
  ComPtr<ID3D11Device1> device1;
  ComPtr<ID3D11DeviceContext> context;
  std::mutex lock;
  std::vector<Binding> bindings;
  std::vector<Imported> imported;
  std::vector<Retire> retiring;
  std::vector<int64_t> texture_ids;
  std::vector<std::shared_ptr<flutter::TextureVariant>> variants;
  bool closed = false;
  std::string failure;
  Stats stats;
};

struct SurfaceFrame {
  std::shared_ptr<Target> target;
  ComPtr<ID3D11Texture2D> legacy_target;
  uint32_t slot = 0;
  int64_t generation = 0;
  FlutterDesktopGpuSurfaceDescriptor descriptor = {};
};

void ReleaseSurfaceFrame(void* release_context) {
  canvelis_vello::ReleaseSurfaceFrameRecord<Target>(
      static_cast<SurfaceFrame*>(release_context));
}

bool ReadInt(const flutter::EncodableMap& map, const char* key, int64_t* out) {
  const auto it = map.find(flutter::EncodableValue(key));
  if (it == map.end()) return false;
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

const std::vector<uint8_t>* ReadBytes(const flutter::EncodableMap& map,
                                      const char* key) {
  const auto it = map.find(flutter::EncodableValue(key));
  if (it == map.end()) return nullptr;
  return std::get_if<std::vector<uint8_t>>(&it->second);
}

const std::vector<int64_t>* ReadPairs(const flutter::EncodableMap& map,
                                      const char* key) {
  const auto it = map.find(flutter::EncodableValue(key));
  if (it == map.end()) return nullptr;
  const auto* list = std::get_if<std::vector<int64_t>>(&it->second);
  return list != nullptr && list->size() % 2 == 0 ? list : nullptr;
}

std::string CreateMatchingD3D11Device(const uint8_t* device_uuid,
                                      ComPtr<ID3D11Device>* out_device,
                                      ComPtr<ID3D11Device1>* out_device1,
                                      ComPtr<ID3D11DeviceContext>* out_context) {
  LUID wanted = {};
  std::memcpy(&wanted.LowPart, device_uuid, 4);
  std::memcpy(&wanted.HighPart, device_uuid + 4, 4);
  const bool match_luid = wanted.LowPart != 0 || wanted.HighPart != 0;

  ComPtr<IDXGIFactory1> factory;
  if (FAILED(::CreateDXGIFactory1(IID_PPV_ARGS(&factory)))) {
    return "DXGI factory unavailable";
  }

  ComPtr<IDXGIAdapter1> chosen;
  for (UINT i = 0;; ++i) {
    ComPtr<IDXGIAdapter1> adapter;
    if (factory->EnumAdapters1(i, &adapter) == DXGI_ERROR_NOT_FOUND) break;
    DXGI_ADAPTER_DESC1 desc = {};
    if (FAILED(adapter->GetDesc1(&desc))) continue;
    if ((desc.Flags & DXGI_ADAPTER_FLAG_SOFTWARE) != 0) continue;
    if (!match_luid || (desc.AdapterLuid.LowPart == wanted.LowPart &&
                        desc.AdapterLuid.HighPart == wanted.HighPart)) {
      chosen = adapter;
      break;
    }
  }
  if (!chosen) {
    return "D3D11 runs on another GPU than the D3D12 renderer";
  }

  const D3D_FEATURE_LEVEL levels[] = {D3D_FEATURE_LEVEL_11_1,
                                      D3D_FEATURE_LEVEL_11_0};
  const HRESULT hr = ::D3D11CreateDevice(
      chosen.Get(), D3D_DRIVER_TYPE_UNKNOWN, nullptr,
      D3D11_CREATE_DEVICE_BGRA_SUPPORT, levels,
      static_cast<UINT>(std::size(levels)), D3D11_SDK_VERSION,
      out_device->GetAddressOf(), nullptr, out_context->GetAddressOf());
  if (FAILED(hr) || !(*out_device) || !(*out_context)) {
    return "could not create a D3D11 device on the Vello GPU";
  }
  if (FAILED((*out_device).As(out_device1)) || !(*out_device1)) {
    return "D3D11.1 OpenSharedResource1 is unavailable";
  }
  return "";
}

bool ImportSharedHandle(Target& target, const CanvelisVelloShared& shared,
                        Imported& out) {
  HANDLE nt_handle = reinterpret_cast<HANDLE>(shared.handle);
  if (nt_handle == nullptr || nt_handle == INVALID_HANDLE_VALUE) return false;

  ComPtr<ID3D11Texture2D> shared_source;
  const HRESULT open_hr = target.device1->OpenSharedResource1(
      nt_handle, IID_PPV_ARGS(&shared_source));
  ::CloseHandle(nt_handle);
  if (FAILED(open_hr) || !shared_source) return false;

  D3D11_TEXTURE2D_DESC desc = {};
  desc.Width = shared.width;
  desc.Height = shared.height;
  desc.MipLevels = 1;
  desc.ArraySize = 1;
  desc.Format = DXGI_FORMAT_B8G8R8A8_UNORM;
  desc.SampleDesc.Count = 1;
  desc.Usage = D3D11_USAGE_DEFAULT;
  desc.BindFlags = D3D11_BIND_SHADER_RESOURCE | D3D11_BIND_RENDER_TARGET;
  desc.MiscFlags = D3D11_RESOURCE_MISC_SHARED;

  ComPtr<ID3D11Texture2D> legacy_target;
  if (FAILED(target.device->CreateTexture2D(&desc, nullptr, &legacy_target)) ||
      !legacy_target) {
    return false;
  }

  ComPtr<IDXGIResource> dxgi_resource;
  HANDLE dxgi_handle = nullptr;
  if (FAILED(legacy_target.As(&dxgi_resource)) ||
      FAILED(dxgi_resource->GetSharedHandle(&dxgi_handle)) ||
      dxgi_handle == nullptr) {
    return false;
  }

  D3D11_QUERY_DESC query_desc = {};
  query_desc.Query = D3D11_QUERY_EVENT;
  ComPtr<ID3D11Query> query;
  if (FAILED(target.device->CreateQuery(&query_desc, &query)) || !query) {
    return false;
  }

  out.serial = shared.serial;
  out.width = shared.width;
  out.height = shared.height;
  out.shared_source = std::move(shared_source);
  out.legacy_target = std::move(legacy_target);
  out.copy_done_query = std::move(query);
  out.dxgi_handle = dxgi_handle;
  return true;
}

bool WaitCopyComplete(ID3D11DeviceContext* context, ID3D11Query* query) {
  context->End(query);
  context->Flush();
  const auto deadline =
      std::chrono::steady_clock::now() + std::chrono::seconds(2);
  while (true) {
    const HRESULT hr = context->GetData(query, nullptr, 0, 0);
    if (hr == S_OK) return true;
    if (hr != S_FALSE) return false;
    if (std::chrono::steady_clock::now() >= deadline) return false;
    std::this_thread::yield();
  }
}

bool RetireThroughLocked(Target& target, int64_t generation) {
  std::vector<Retire> later;
  for (const Retire& retire : target.retiring) {
    if (retire.after > generation) {
      later.push_back(retire);
      continue;
    }
    Binding& binding = target.bindings[retire.slot];
    if (binding.generation != retire.generation) continue;
    if (binding.acquired) {
      if (binding.active_samples > 0) {
        binding.retired = true;
      } else {
        if (target.entry->release(target.id, retire.slot, retire.generation) != 0) {
          return false;
        }
        ++target.stats.released;
        binding = Binding();
      }
    } else {
      if (target.entry->discard(target.id, retire.slot, retire.generation) != 0) {
        return false;
      }
      ++target.stats.discarded;
      binding = Binding();
    }
  }
  target.retiring.swap(later);
  return true;
}

constexpr UINT kMsgFlushFailures = WM_APP + 1;
constexpr wchar_t kDispatcherWindowClass[] = L"CanvelisVelloTextureDispatcher";

LRESULT CALLBACK DispatcherWndProc(HWND hwnd, UINT msg, WPARAM wparam,
                                   LPARAM lparam) {
  if (msg == kMsgFlushFailures) {
    auto* dispatcher = reinterpret_cast<canvelis_vello::ChannelDispatcher*>(
        ::GetWindowLongPtrW(hwnd, GWLP_USERDATA));
    if (dispatcher != nullptr) {
      dispatcher->FlushOnPlatformThread();
    }
    return 0;
  }
  return ::DefWindowProcW(hwnd, msg, wparam, lparam);
}

const FlutterDesktopGpuSurfaceDescriptor* AcquireSurface(
    const std::weak_ptr<Target>& weak_target,
    const std::weak_ptr<canvelis_vello::ChannelDispatcher>& weak_dispatcher,
    uint32_t slot) {
  auto target = weak_target.lock();
  if (!target) return nullptr;
  std::string failure_to_report;
  SurfaceFrame* frame = nullptr;
  {
    std::lock_guard<std::mutex> guard(target->lock);
    if (target->closed || !target->failure.empty()) return nullptr;
    if (slot >= target->bindings.size()) return nullptr;
    Binding& binding = target->bindings[slot];
    if (binding.generation == 0) return nullptr;
    Imported& image = target->imported[slot];
    if (!binding.acquired) {
      CanvelisVelloShared shared = {};
      const int32_t code = target->entry->acquire(
          target->id, slot, binding.generation, image.serial, &shared);
      if (code == kLost || code == kGone) {
        failure_to_report = "the D3D12 renderer is gone";
      } else if (code != 0) {
        failure_to_report = "the D3D12 renderer refused the binding";
      } else {
        if (shared.handle != 0) {
          Imported fresh;
          if (!ImportSharedHandle(*target, shared, fresh)) {
            failure_to_report = "D3D11 could not import the shared texture";
          } else {
            image = std::move(fresh);
            ++target->stats.imported;
          }
        }
        if (failure_to_report.empty()) {
          target->context->CopyResource(image.legacy_target.Get(),
                                        image.shared_source.Get());
          if (!WaitCopyComplete(target->context.Get(),
                                image.copy_done_query.Get())) {
            failure_to_report = "D3D11 copy synchronization timed out";
          } else {
            binding.acquired = true;
            ++target->stats.acquired;
            if (!RetireThroughLocked(*target, binding.generation)) {
              failure_to_report = "D3D11 could not retire the previous images";
            }
          }
        }
      }
      if (!failure_to_report.empty()) {
        if (target->failure.empty()) {
          target->failure = failure_to_report;
        } else {
          failure_to_report.clear();
        }
      }
    }
    if (target->failure.empty() && image.dxgi_handle != nullptr &&
        image.legacy_target) {
      frame = new SurfaceFrame();
      frame->target = target;
      frame->legacy_target = image.legacy_target;
      frame->slot = slot;
      frame->generation = binding.generation;
      frame->descriptor.struct_size =
          sizeof(FlutterDesktopGpuSurfaceDescriptor);
      frame->descriptor.handle = image.dxgi_handle;
      frame->descriptor.width = image.width;
      frame->descriptor.height = image.height;
      frame->descriptor.visible_width = image.width;
      frame->descriptor.visible_height = image.height;
      frame->descriptor.format = kFlutterDesktopPixelFormatBGRA8888;
      frame->descriptor.release_callback = &ReleaseSurfaceFrame;
      frame->descriptor.release_context = frame;
      ++binding.active_samples;
    }
  }
  if (!failure_to_report.empty()) {
    if (auto dispatcher = weak_dispatcher.lock()) {
      dispatcher->EnqueueFailure(target->id, std::move(failure_to_report));
    }
  }
  return frame != nullptr ? &frame->descriptor : nullptr;
}

}

struct VelloTextureChannel::Impl {
  flutter::TextureRegistrar* registrar = nullptr;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> channel;
  std::shared_ptr<canvelis_vello::ChannelDispatcher> dispatcher;
  HWND message_hwnd = nullptr;
  std::map<int64_t, std::shared_ptr<Target>> targets;

  void InitDispatcher() {
    HINSTANCE instance = ::GetModuleHandleW(nullptr);
    WNDCLASSEXW wc = {};
    wc.cbSize = sizeof(WNDCLASSEXW);
    wc.lpfnWndProc = &DispatcherWndProc;
    wc.hInstance = instance;
    wc.lpszClassName = kDispatcherWindowClass;
    ::RegisterClassExW(&wc);
    message_hwnd = ::CreateWindowExW(0, kDispatcherWindowClass, L"", 0, 0, 0, 0,
                                     0, HWND_MESSAGE, nullptr, instance,
                                     nullptr);
    HWND hwnd = message_hwnd;
    dispatcher = std::make_shared<canvelis_vello::ChannelDispatcher>(
        [hwnd]() {
          if (hwnd != nullptr) {
            ::PostMessageW(hwnd, kMsgFlushFailures, 0, 0);
          }
        },
        [this](int64_t target_id, const std::string& reason) {
          ReportFailure(target_id, reason);
        });
    if (message_hwnd != nullptr) {
      ::SetWindowLongPtrW(message_hwnd, GWLP_USERDATA,
                          reinterpret_cast<LONG_PTR>(dispatcher.get()));
    }
  }

  void Shutdown() {
    if (dispatcher) {
      dispatcher->Shutdown();
    }
    if (message_hwnd != nullptr) {
      ::SetWindowLongPtrW(message_hwnd, GWLP_USERDATA, 0);
      ::DestroyWindow(message_hwnd);
      message_hwnd = nullptr;
    }
    if (channel) {
      channel->SetMethodCallHandler(nullptr);
    }
    std::vector<int64_t> ids;
    for (const auto& kv : targets) ids.push_back(kv.first);
    for (int64_t id : ids) CloseTarget(id);
    channel.reset();
  }

  void ReportFailure(int64_t target_id, const std::string& reason) {
    if (!channel) return;
    flutter::EncodableMap args;
    args[flutter::EncodableValue("target")] = flutter::EncodableValue(target_id);
    args[flutter::EncodableValue("reason")] = flutter::EncodableValue(reason);
    channel->InvokeMethod("failed",
                          std::make_unique<flutter::EncodableValue>(args));
  }

  void HandleOpen(
      const flutter::EncodableMap& args,
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
    int64_t id = 0;
    int64_t entry_addr = 0;
    int64_t slots = 0;
    const auto* device_uuid = ReadBytes(args, "deviceUuid");
    const auto* driver_uuid = ReadBytes(args, "driverUuid");
    if (!ReadInt(args, "target", &id) || !ReadInt(args, "entry", &entry_addr) ||
        !ReadInt(args, "slots", &slots) || id <= 0 || entry_addr == 0 ||
        slots <= 0 || slots > static_cast<int64_t>(kMaxSlots) ||
        targets.count(id) != 0 || device_uuid == nullptr ||
        device_uuid->size() != kUuidSize || driver_uuid == nullptr ||
        driver_uuid->size() != kUuidSize) {
      result->Error("invalid", "bad open arguments");
      return;
    }

    auto target = std::make_shared<Target>();
    target->id = id;
    target->entry = reinterpret_cast<const CanvelisVelloEntry*>(
        static_cast<uintptr_t>(entry_addr));
    const std::string why = CreateMatchingD3D11Device(
        device_uuid->data(), &target->device, &target->device1,
        &target->context);
    if (!why.empty()) {
      result->Error("unsupported", why);
      return;
    }

    target->bindings.resize(static_cast<size_t>(slots));
    target->imported.resize(static_cast<size_t>(slots));

    std::vector<int64_t> registered_ids;
    std::weak_ptr<Target> weak_target(target);
    std::weak_ptr<canvelis_vello::ChannelDispatcher> weak_dispatcher(
        dispatcher);
    const bool registered = canvelis_vello::RegisterTargetSlots<
        Target, flutter::TextureRegistrar, flutter::TextureVariant>(
        target, registrar, static_cast<size_t>(slots),
        [weak_target, weak_dispatcher](uint32_t slot) {
          return std::make_shared<flutter::TextureVariant>(
              flutter::GpuSurfaceTexture(
                  kFlutterDesktopGpuSurfaceTypeDxgiSharedHandle,
                  [weak_target, weak_dispatcher, slot](
                      size_t, size_t) -> const FlutterDesktopGpuSurfaceDescriptor* {
                    return AcquireSurface(weak_target, weak_dispatcher, slot);
                  }));
        },
        &registered_ids);
    if (!registered) {
      result->Error("unsupported", "Flutter could not register DXGI textures");
      return;
    }
    flutter::EncodableList ids;
    for (int64_t tex_id : registered_ids) {
      ids.push_back(flutter::EncodableValue(tex_id));
    }
    targets[id] = std::move(target);
    result->Success(flutter::EncodableValue(ids));
  }

  void HandlePresent(
      const flutter::EncodableMap& args,
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
    int64_t id = 0;
    int64_t slot = -1;
    int64_t generation = 0;
    const auto* retire = ReadPairs(args, "retire");
    const auto* drop = ReadPairs(args, "drop");
    const auto found =
        ReadInt(args, "target", &id) ? targets.find(id) : targets.end();
    if (found == targets.end() || !ReadInt(args, "slot", &slot) ||
        !ReadInt(args, "generation", &generation) || generation <= 0 ||
        retire == nullptr || drop == nullptr) {
      result->Error("invalid", "bad present arguments");
      return;
    }
    Target& target = *found->second;
    int64_t tex_id = -1;
    {
      std::lock_guard<std::mutex> guard(target.lock);
      if (!target.failure.empty()) {
        result->Error("failed", target.failure);
        return;
      }
      if (slot < 0 || slot >= static_cast<int64_t>(target.bindings.size())) {
        result->Error("invalid", "no such slot");
        return;
      }
      for (size_t i = 0; i + 1 < drop->size(); i += 2) {
        const int64_t ds = (*drop)[i];
        const int64_t dg = (*drop)[i + 1];
        if (ds < 0 || ds >= static_cast<int64_t>(target.bindings.size())) {
          continue;
        }
        Binding& binding = target.bindings[static_cast<size_t>(ds)];
        if (binding.generation != dg || binding.acquired) continue;
        if (target.entry->discard(target.id, static_cast<uint32_t>(ds),
                                  binding.generation) == 0) {
          ++target.stats.discarded;
        }
        binding = Binding();
      }
      if (target.bindings[static_cast<size_t>(slot)].generation != 0) {
        result->Error("invalid", "slot is not free");
        return;
      }
      target.bindings[static_cast<size_t>(slot)] = Binding{generation, false};
      for (size_t i = 0; i + 1 < retire->size(); i += 2) {
        const int64_t rs = (*retire)[i];
        const int64_t rg = (*retire)[i + 1];
        if (rs < 0 || rs >= static_cast<int64_t>(target.bindings.size())) {
          continue;
        }
        target.retiring.push_back(
            Retire{static_cast<uint32_t>(rs), rg, generation});
      }
      ++target.stats.presented;
      tex_id = target.texture_ids[static_cast<size_t>(slot)];
    }
    if (!registrar->MarkTextureFrameAvailable(tex_id)) {
      result->Error("failed", "Flutter rejected the texture frame");
      return;
    }
    result->Success();
  }

  void HandleDropUnused(
      const flutter::EncodableMap& args,
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
    int64_t id = 0;
    int64_t slot = -1;
    int64_t generation = 0;
    const auto found =
        ReadInt(args, "target", &id) ? targets.find(id) : targets.end();
    if (found == targets.end() || !ReadInt(args, "slot", &slot) ||
        !ReadInt(args, "generation", &generation) || slot < 0 ||
        generation <= 0) {
      result->Error("invalid", "bad drop arguments");
      return;
    }
    Target& target = *found->second;
    std::lock_guard<std::mutex> guard(target.lock);
    if (slot >= static_cast<int64_t>(target.bindings.size())) {
      result->Error("invalid", "no such slot");
      return;
    }
    Binding& binding = target.bindings[static_cast<size_t>(slot)];
    if (binding.generation != generation || binding.acquired ||
        target.entry->discard(target.id, static_cast<uint32_t>(slot),
                              generation) != 0) {
      result->Error("failed", "the image could not be dropped unused");
      return;
    }
    binding = Binding();
    ++target.stats.discarded;
    result->Success();
  }

  void CloseTarget(int64_t id) {
    auto found = targets.find(id);
    if (found == targets.end()) return;
    auto target = found->second;
    targets.erase(found);
    canvelis_vello::CloseTargetSlots<Target, flutter::TextureRegistrar,
                                     flutter::TextureVariant>(*target,
                                                              registrar);
  }

  flutter::EncodableMap StatsOf(int64_t id) {
    flutter::EncodableMap stats;
    stats[flutter::EncodableValue("retiredImports")] =
        flutter::EncodableValue(int64_t{0});
    stats[flutter::EncodableValue("collectedImports")] =
        flutter::EncodableValue(int64_t{0});
    stats[flutter::EncodableValue("pendingImports")] =
        flutter::EncodableValue(int64_t{0});
    stats[flutter::EncodableValue("activeTargets")] =
        flutter::EncodableValue(static_cast<int64_t>(targets.size()));
    const auto found = targets.find(id);
    if (found == targets.end()) return stats;
    Target& target = *found->second;
    std::lock_guard<std::mutex> guard(target.lock);
    stats[flutter::EncodableValue("presented")] =
        flutter::EncodableValue(target.stats.presented);
    stats[flutter::EncodableValue("acquired")] =
        flutter::EncodableValue(target.stats.acquired);
    stats[flutter::EncodableValue("imported")] =
        flutter::EncodableValue(target.stats.imported);
    stats[flutter::EncodableValue("released")] =
        flutter::EncodableValue(target.stats.released);
    stats[flutter::EncodableValue("discarded")] =
        flutter::EncodableValue(target.stats.discarded);
    stats[flutter::EncodableValue("failure")] =
        flutter::EncodableValue(target.failure);
    return stats;
  }
};

VelloTextureChannel::VelloTextureChannel(flutter::BinaryMessenger* messenger,
                                         flutter::TextureRegistrar* registrar)
    : impl_(std::make_unique<Impl>()) {
  impl_->registrar = registrar;
  impl_->channel =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          messenger, "canvelis/vello_texture",
          &flutter::StandardMethodCodec::GetInstance());
  impl_->InitDispatcher();
  impl_->channel->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                 result) {
        const auto* args = call.arguments();
        const auto* map = args == nullptr
                              ? nullptr
                              : std::get_if<flutter::EncodableMap>(args);
        if (map == nullptr) {
          result->Error("invalid", "arguments must be a map");
          return;
        }
        if (call.method_name() == "open") {
          impl_->HandleOpen(*map, std::move(result));
        } else if (call.method_name() == "present") {
          impl_->HandlePresent(*map, std::move(result));
        } else if (call.method_name() == "dropUnused") {
          impl_->HandleDropUnused(*map, std::move(result));
        } else if (call.method_name() == "close") {
          int64_t id = 0;
          ReadInt(*map, "target", &id);
          impl_->CloseTarget(id);
          result->Success();
        } else if (call.method_name() == "stats") {
          int64_t id = 0;
          ReadInt(*map, "target", &id);
          result->Success(flutter::EncodableValue(impl_->StatsOf(id)));
        } else {
          result->NotImplemented();
        }
      });
}

VelloTextureChannel::~VelloTextureChannel() {
  if (!impl_) return;
  impl_->Shutdown();
}
