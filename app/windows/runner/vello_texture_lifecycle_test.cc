#include "vello_texture_lifecycle.h"

#include <atomic>
#include <cassert>
#include <cstdint>
#include <functional>
#include <iostream>
#include <map>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <utility>
#include <vector>

namespace {

std::atomic<int> g_live_targets{0};
std::atomic<int> g_live_variants{0};
std::atomic<int> g_live_frames{0};

struct FakeEntry {
  int release_calls = 0;
  int discard_calls = 0;
  int64_t last_released_target = 0;
  uint32_t last_released_slot = 0;
  int64_t last_released_gen = 0;

  int32_t release(int64_t target, uint32_t slot, int64_t generation) {
    ++release_calls;
    last_released_target = target;
    last_released_slot = slot;
    last_released_gen = generation;
    return 0;
  }

  int32_t discard(int64_t, uint32_t, int64_t) {
    ++discard_calls;
    return 0;
  }
};

struct FakeBinding {
  int64_t generation = 0;
  bool acquired = false;
  bool retired = false;
  int active_samples = 0;
};

struct FakeImported {
  int serial = 0;
};

struct FakeStats {
  int64_t released = 0;
};

struct FakeDescriptor {
  void (*release_callback)(void*) = nullptr;
  void* release_context = nullptr;
};

struct FakeVariant {
  using Callback = std::function<const FakeDescriptor*(size_t, size_t)>;

  explicit FakeVariant(Callback cb) : callback(std::move(cb)) {
    g_live_variants.fetch_add(1, std::memory_order_relaxed);
  }

  ~FakeVariant() { g_live_variants.fetch_sub(1, std::memory_order_relaxed); }

  Callback callback;
};

struct FakeTarget {
  FakeTarget() { g_live_targets.fetch_add(1, std::memory_order_relaxed); }
  ~FakeTarget() { g_live_targets.fetch_sub(1, std::memory_order_relaxed); }

  int64_t id = 0;
  FakeEntry* entry = nullptr;
  std::mutex lock;
  std::vector<FakeBinding> bindings;
  std::vector<FakeImported> imported;
  std::vector<int64_t> texture_ids;
  std::vector<std::shared_ptr<FakeVariant>> variants;
  bool closed = false;
  std::string failure;
  FakeStats stats;
};

struct FakeSurfaceFrame {
  FakeSurfaceFrame() { g_live_frames.fetch_add(1, std::memory_order_relaxed); }
  ~FakeSurfaceFrame() { g_live_frames.fetch_sub(1, std::memory_order_relaxed); }

  std::shared_ptr<FakeTarget> target;
  uint32_t slot = 0;
  int64_t generation = 0;
  FakeDescriptor descriptor;
};

void ReleaseFakeFrame(void* ctx) {
  canvelis_vello::ReleaseSurfaceFrameRecord<FakeTarget>(
      static_cast<FakeSurfaceFrame*>(ctx));
}

class FakeRegistrar {
 public:
  int fail_after = -1;
  int register_attempts = 0;
  int64_t next_id = 100;
  std::map<int64_t, FakeVariant*> active;
  std::vector<std::pair<int64_t, std::function<void()>>> pending_unregisters;

  int64_t RegisterTexture(FakeVariant* variant) {
    if (fail_after >= 0 && register_attempts >= fail_after) {
      ++register_attempts;
      return -1;
    }
    ++register_attempts;
    const int64_t id = next_id++;
    active[id] = variant;
    return id;
  }

  void UnregisterTexture(int64_t texture_id, std::function<void()> callback) {
    pending_unregisters.emplace_back(texture_id, std::move(callback));
  }

  const FakeDescriptor* InvokeRasterCallback(int64_t texture_id) {
    auto it = active.find(texture_id);
    assert(it != active.end());
    return it->second->callback(64, 64);
  }

  void CompleteAllUnregisters() {
    auto batch = std::move(pending_unregisters);
    pending_unregisters.clear();
    for (auto& item : batch) {
      active.erase(item.first);
      if (item.second) item.second();
    }
  }
};

const FakeDescriptor* AcquireFakeSurface(
    const std::weak_ptr<FakeTarget>& weak_target,
    const std::weak_ptr<canvelis_vello::ChannelDispatcher>& weak_dispatcher,
    uint32_t slot,
    bool simulate_failure) {
  auto target = weak_target.lock();
  if (!target) return nullptr;
  std::string failure_to_report;
  FakeSurfaceFrame* frame = nullptr;
  {
    std::lock_guard<std::mutex> guard(target->lock);
    if (target->closed || !target->failure.empty()) return nullptr;
    if (slot >= target->bindings.size()) return nullptr;
    FakeBinding& binding = target->bindings[slot];
    if (binding.generation == 0) return nullptr;
    if (simulate_failure) {
      failure_to_report = "the D3D12 renderer is gone";
      target->failure = failure_to_report;
    } else {
      binding.acquired = true;
      frame = new FakeSurfaceFrame();
      frame->target = target;
      frame->slot = slot;
      frame->generation = binding.generation;
      frame->descriptor.release_callback = &ReleaseFakeFrame;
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

void TestRepeatedOpenCloseNoLeaks() {
  FakeRegistrar registrar;
  FakeEntry entry;
  auto dispatcher = std::make_shared<canvelis_vello::ChannelDispatcher>(
      []() {}, [](int64_t, const std::string&) {});

  for (int i = 0; i < 10; ++i) {
    auto target = std::make_shared<FakeTarget>();
    target->id = i + 1;
    target->entry = &entry;
    target->bindings.resize(3);
    target->imported.resize(3);
    std::weak_ptr<FakeTarget> weak_target(target);
    std::weak_ptr<canvelis_vello::ChannelDispatcher> weak_disp(dispatcher);

    std::vector<int64_t> ids;
    const bool ok = canvelis_vello::RegisterTargetSlots<FakeTarget, FakeRegistrar,
                                                        FakeVariant>(
        target, &registrar, 3,
        [weak_target, weak_disp](uint32_t slot) {
          return std::make_shared<FakeVariant>(
              [weak_target, weak_disp, slot](size_t, size_t) {
                return AcquireFakeSurface(weak_target, weak_disp, slot, false);
              });
        },
        &ids);
    assert(ok);
    assert(ids.size() == 3);
    assert(g_live_targets.load() == 1);
    assert(g_live_variants.load() == 3);

    canvelis_vello::CloseTargetSlots<FakeTarget, FakeRegistrar, FakeVariant>(
        *target, &registrar);
    target.reset();
    assert(weak_target.expired());
    assert(g_live_targets.load() == 0);
    assert(g_live_variants.load() == 3);

    for (int64_t id : ids) {
      assert(registrar.InvokeRasterCallback(id) == nullptr);
    }

    registrar.CompleteAllUnregisters();
    assert(g_live_variants.load() == 0);
    assert(registrar.active.empty());
  }
  dispatcher->Shutdown();
}

void TestPartialRegistrationFailure() {
  FakeRegistrar registrar;
  registrar.fail_after = 2;
  FakeEntry entry;
  auto dispatcher = std::make_shared<canvelis_vello::ChannelDispatcher>(
      []() {}, [](int64_t, const std::string&) {});

  std::weak_ptr<FakeTarget> weak_target;
  std::vector<int64_t> registered_before_fail;
  {
    auto target = std::make_shared<FakeTarget>();
    target->id = 42;
    target->entry = &entry;
    target->bindings.resize(3);
    target->imported.resize(3);
    weak_target = target;
    std::weak_ptr<canvelis_vello::ChannelDispatcher> weak_disp(dispatcher);

    std::vector<int64_t> ids;
    const bool ok = canvelis_vello::RegisterTargetSlots<FakeTarget, FakeRegistrar,
                                                        FakeVariant>(
        target, &registrar, 3,
        [weak_target, weak_disp](uint32_t slot) {
          return std::make_shared<FakeVariant>(
              [weak_target, weak_disp, slot](size_t, size_t) {
                return AcquireFakeSurface(weak_target, weak_disp, slot, false);
              });
        },
        &ids);
    assert(!ok);
    assert(ids.empty());
    assert(registrar.pending_unregisters.size() == 2);
    for (const auto& item : registrar.pending_unregisters) {
      registered_before_fail.push_back(item.first);
    }
  }

  assert(weak_target.expired());
  assert(g_live_targets.load() == 0);
  assert(g_live_variants.load() == 2);

  for (int64_t id : registered_before_fail) {
    assert(registrar.InvokeRasterCallback(id) == nullptr);
  }

  registrar.CompleteAllUnregisters();
  assert(g_live_variants.load() == 0);
  assert(registrar.active.empty());
  dispatcher->Shutdown();
}

void TestHeldFrameAndLateCallbackAfterChannelDestruction() {
  FakeRegistrar registrar;
  FakeEntry entry;
  std::vector<std::pair<int64_t, std::string>> delivered;
  auto dispatcher = std::make_shared<canvelis_vello::ChannelDispatcher>(
      []() {},
      [&delivered](int64_t id, const std::string& reason) {
        delivered.emplace_back(id, reason);
      });

  std::weak_ptr<FakeTarget> weak_target;
  std::vector<int64_t> ids;
  const FakeDescriptor* held = nullptr;
  {
    auto target = std::make_shared<FakeTarget>();
    target->id = 99;
    target->entry = &entry;
    target->bindings.resize(2);
    target->imported.resize(2);
    target->bindings[0].generation = 7;
    weak_target = target;
    std::weak_ptr<canvelis_vello::ChannelDispatcher> weak_disp(dispatcher);

    const bool ok = canvelis_vello::RegisterTargetSlots<FakeTarget, FakeRegistrar,
                                                        FakeVariant>(
        target, &registrar, 2,
        [weak_target, weak_disp](uint32_t slot) {
          return std::make_shared<FakeVariant>(
              [weak_target, weak_disp, slot](size_t, size_t) {
                return AcquireFakeSurface(weak_target, weak_disp, slot, false);
              });
        },
        &ids);
    assert(ok);

    held = registrar.InvokeRasterCallback(ids[0]);
    assert(held != nullptr);
    assert(g_live_frames.load() == 1);

    dispatcher->Shutdown();
    dispatcher.reset();
    canvelis_vello::CloseTargetSlots<FakeTarget, FakeRegistrar, FakeVariant>(
        *target, &registrar);
  }

  assert(!weak_target.expired());
  assert(g_live_targets.load() == 1);
  assert(entry.release_calls == 0);
  assert(registrar.InvokeRasterCallback(ids[0]) == nullptr);
  assert(registrar.InvokeRasterCallback(ids[1]) == nullptr);

  registrar.CompleteAllUnregisters();
  assert(g_live_variants.load() == 0);
  assert(g_live_targets.load() == 1);

  held->release_callback(held->release_context);
  assert(entry.release_calls == 1);
  assert(entry.last_released_target == 99);
  assert(entry.last_released_slot == 0);
  assert(entry.last_released_gen == 7);
  assert(g_live_frames.load() == 0);
  assert(g_live_targets.load() == 0);
  assert(weak_target.expired());
  assert(delivered.empty());
}

void TestFailureThreadAffinityAndShutdownDrop() {
  FakeRegistrar registrar;
  FakeEntry entry;
  const std::thread::id platform_tid = std::this_thread::get_id();
  std::atomic<int> wake_count{0};
  std::vector<std::pair<int64_t, std::string>> delivered;
  auto dispatcher = std::make_shared<canvelis_vello::ChannelDispatcher>(
      [&wake_count]() { wake_count.fetch_add(1, std::memory_order_relaxed); },
      [&delivered, platform_tid](int64_t id, const std::string& reason) {
        assert(std::this_thread::get_id() == platform_tid);
        delivered.emplace_back(id, reason);
      });

  auto target = std::make_shared<FakeTarget>();
  target->id = 55;
  target->entry = &entry;
  target->bindings.resize(1);
  target->imported.resize(1);
  target->bindings[0].generation = 1;
  std::weak_ptr<FakeTarget> weak_target(target);
  std::weak_ptr<canvelis_vello::ChannelDispatcher> weak_disp(dispatcher);

  std::vector<int64_t> ids;
  const bool ok = canvelis_vello::RegisterTargetSlots<FakeTarget, FakeRegistrar,
                                                      FakeVariant>(
      target, &registrar, 1,
      [weak_target, weak_disp](uint32_t slot) {
        return std::make_shared<FakeVariant>(
            [weak_target, weak_disp, slot](size_t, size_t) {
              return AcquireFakeSurface(weak_target, weak_disp, slot, true);
            });
      },
      &ids);
  assert(ok);

  std::thread raster_thread([&]() {
    assert(registrar.InvokeRasterCallback(ids[0]) == nullptr);
  });
  raster_thread.join();

  assert(wake_count.load() == 1);
  assert(delivered.empty());
  dispatcher->FlushOnPlatformThread();
  assert(delivered.size() == 1);
  assert(delivered[0].first == 55);
  assert(delivered[0].second == "the D3D12 renderer is gone");

  dispatcher->EnqueueFailure(55, "before shutdown");
  dispatcher->Shutdown();
  dispatcher->FlushOnPlatformThread();
  dispatcher->EnqueueFailure(55, "after shutdown");
  assert(delivered.size() == 1);

  canvelis_vello::CloseTargetSlots<FakeTarget, FakeRegistrar, FakeVariant>(
      *target, &registrar);
  target.reset();
  registrar.CompleteAllUnregisters();
  assert(g_live_targets.load() == 0);
  assert(g_live_variants.load() == 0);
  assert(g_live_frames.load() == 0);
}

}

int main() {
  TestRepeatedOpenCloseNoLeaks();
  TestPartialRegistrationFailure();
  TestHeldFrameAndLateCallbackAfterChannelDestruction();
  TestFailureThreadAffinityAndShutdownDrop();
  std::cout << "vello_texture_lifecycle_test: all 4 tests passed\n";
  return 0;
}
