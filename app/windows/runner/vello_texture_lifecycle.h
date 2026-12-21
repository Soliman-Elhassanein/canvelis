#ifndef RUNNER_VELLO_TEXTURE_LIFECYCLE_H_
#define RUNNER_VELLO_TEXTURE_LIFECYCLE_H_

#include <cstdint>
#include <functional>
#include <memory>
#include <mutex>
#include <string>
#include <utility>
#include <vector>

namespace canvelis_vello {

class ChannelDispatcher {
 public:
  using WakeCallback = std::function<void()>;
  using DeliverCallback = std::function<void(int64_t, const std::string&)>;

  ChannelDispatcher(WakeCallback wake, DeliverCallback deliver)
      : wake_(std::move(wake)), deliver_(std::move(deliver)) {}

  void EnqueueFailure(int64_t target_id, std::string reason) {
    std::lock_guard<std::mutex> guard(lock_);
    if (!alive_) return;
    pending_.emplace_back(target_id, std::move(reason));
    if (wake_) wake_();
  }

  void FlushOnPlatformThread() {
    std::vector<std::pair<int64_t, std::string>> batch;
    DeliverCallback deliver;
    {
      std::lock_guard<std::mutex> guard(lock_);
      if (!alive_ || pending_.empty()) return;
      batch.swap(pending_);
      deliver = deliver_;
    }
    if (!deliver) return;
    for (const auto& item : batch) {
      deliver(item.first, item.second);
    }
  }

  void Shutdown() {
    std::lock_guard<std::mutex> guard(lock_);
    alive_ = false;
    pending_.clear();
    wake_ = nullptr;
    deliver_ = nullptr;
  }

 private:
  std::mutex lock_;
  bool alive_ = true;
  std::vector<std::pair<int64_t, std::string>> pending_;
  WakeCallback wake_;
  DeliverCallback deliver_;
};

template <typename RegistrarT, typename VariantT>
void UnregisterVariants(RegistrarT* registrar,
                        std::vector<int64_t>& texture_ids,
                        std::vector<std::shared_ptr<VariantT>>& variants) {
  const size_t count = texture_ids.size();
  for (size_t i = 0; i < count; ++i) {
    std::shared_ptr<VariantT> variant =
        i < variants.size() ? std::move(variants[i]) : nullptr;
    if (registrar != nullptr) {
      registrar->UnregisterTexture(
          texture_ids[i], [variant = std::move(variant)]() mutable {
            variant.reset();
          });
    }
  }
  texture_ids.clear();
  variants.clear();
}

template <typename TargetT, typename FrameT>
void ReleaseSurfaceFrameRecord(FrameT* frame) {
  if (frame == nullptr) return;
  if (frame->target) {
    TargetT& target = *frame->target;
    std::lock_guard<std::mutex> guard(target.lock);
    if (frame->slot < target.bindings.size()) {
      auto& binding = target.bindings[frame->slot];
      if (binding.generation == frame->generation) {
        if (binding.active_samples > 0) --binding.active_samples;
        if (binding.active_samples == 0 && (binding.retired || target.closed)) {
          if (target.entry->release(target.id, frame->slot,
                                    frame->generation) == 0) {
            ++target.stats.released;
          }
          binding = {};
        }
      }
    }
  }
  delete frame;
}

template <typename TargetT, typename RegistrarT, typename VariantT>
void CloseTargetSlots(TargetT& target, RegistrarT* registrar) {
  std::vector<int64_t> ids;
  std::vector<std::shared_ptr<VariantT>> variants;
  {
    std::lock_guard<std::mutex> guard(target.lock);
    target.closed = true;
    for (size_t slot = 0; slot < target.bindings.size(); ++slot) {
      auto& binding = target.bindings[slot];
      if (binding.generation != 0 && !binding.acquired) {
        target.entry->discard(target.id, static_cast<uint32_t>(slot),
                              binding.generation);
        binding = {};
      } else if (binding.generation != 0 && binding.active_samples == 0) {
        target.entry->release(target.id, static_cast<uint32_t>(slot),
                              binding.generation);
        binding = {};
      }
      target.imported[slot] = {};
    }
    ids.swap(target.texture_ids);
    variants.swap(target.variants);
  }
  UnregisterVariants(registrar, ids, variants);
}

template <typename TargetT, typename RegistrarT, typename VariantT,
          typename MakeVariantFn>
bool RegisterTargetSlots(const std::shared_ptr<TargetT>& target,
                         RegistrarT* registrar,
                         size_t slots,
                         MakeVariantFn&& make_variant,
                         std::vector<int64_t>* out_ids) {
  for (size_t slot = 0; slot < slots; ++slot) {
    auto variant = make_variant(static_cast<uint32_t>(slot));
    const int64_t tex_id = registrar->RegisterTexture(variant.get());
    if (tex_id < 0) {
      UnregisterVariants(registrar, target->texture_ids, target->variants);
      out_ids->clear();
      return false;
    }
    target->texture_ids.push_back(tex_id);
    target->variants.push_back(std::move(variant));
    out_ids->push_back(tex_id);
  }
  return true;
}

}

#endif
