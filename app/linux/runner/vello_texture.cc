#include "vello_texture.h"

#include <epoxy/gl.h>
#include <unistd.h>

#include <cstdint>
#include <cstring>
#include <map>
#include <memory>
#include <mutex>
#include <string>
#include <vector>

struct CanvelisVelloShared {
  uint64_t serial;
  uint64_t memory_size;
  uint32_t width;
  uint32_t height;
  int32_t memory_fd;
  int32_t acquire_fd;
  int32_t release_fd;
};

struct CanvelisVelloEntry {
  int32_t (*acquire)(int64_t target, uint32_t slot, int64_t generation,
                     uint64_t known_serial, CanvelisVelloShared* out);
  int32_t (*release)(int64_t target, uint32_t slot, int64_t generation);
  int32_t (*discard)(int64_t target, uint32_t slot, int64_t generation);
};

namespace {

constexpr int32_t kLost = 2;
constexpr int32_t kGone = 3;
constexpr GLenum kLayout = GL_LAYOUT_COLOR_ATTACHMENT_EXT;
constexpr size_t kMaxSlots = 8;

struct Imported {
  uint64_t serial = 0;
  uint32_t width = 0;
  uint32_t height = 0;
  GLuint memory = 0;
  GLuint texture = 0;
  GLuint acquire = 0;
  GLuint release = 0;
};

struct Binding {
  int64_t generation = 0;
  bool acquired = false;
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

struct ImportCounters {
  int64_t retired = 0;
  int64_t collected = 0;
  int64_t pending = 0;
  int64_t seq = 0;
};

struct CollectResult {
  int64_t pending = 0;
  int64_t seq = 0;
};

class Imports {
 public:
  void retire(const Imported& image) {
    if (image.serial == 0) return;
    std::lock_guard<std::mutex> guard(lock_);
    retired_.push_back(image);
    ++retired_total_;
    ++retire_seq_;
  }

  CollectResult collect() {
    std::vector<Imported> dead;
    int64_t collected_seq = 0;
    {
      std::lock_guard<std::mutex> guard(lock_);
      dead.swap(retired_);
      collected_seq = retire_seq_;
    }
    for (const Imported& image : dead) {
      glDeleteTextures(1, &image.texture);
      if (image.memory != 0) glDeleteMemoryObjectsEXT(1, &image.memory);
      if (image.acquire != 0) glDeleteSemaphoresEXT(1, &image.acquire);
      if (image.release != 0) glDeleteSemaphoresEXT(1, &image.release);
    }
    std::lock_guard<std::mutex> guard(lock_);
    collected_total_ += static_cast<int64_t>(dead.size());
    return CollectResult{static_cast<int64_t>(retired_.size()), collected_seq};
  }

  ImportCounters counters() {
    std::lock_guard<std::mutex> guard(lock_);
    return ImportCounters{retired_total_, collected_total_,
                          static_cast<int64_t>(retired_.size()), retire_seq_};
  }

 private:
  std::mutex lock_;
  std::vector<Imported> retired_;
  int64_t retired_total_ = 0;
  int64_t collected_total_ = 0;
  int64_t retire_seq_ = 0;
};

struct Target {
  int64_t id = 0;
  const CanvelisVelloEntry* entry = nullptr;
  uint8_t device_uuid[GL_UUID_SIZE_EXT] = {};
  uint8_t driver_uuid[GL_UUID_SIZE_EXT] = {};
  std::mutex lock;
  std::shared_ptr<Imports> imports;
  std::vector<Binding> bindings;
  std::vector<Imported> imported;
  std::vector<Retire> retiring;
  bool checked = false;
  bool closed = false;
  std::string failure;
  Stats stats;
};

std::string gl_refusal(const Target& target) {
  for (const char* extension :
       {"GL_EXT_memory_object", "GL_EXT_memory_object_fd", "GL_EXT_semaphore",
        "GL_EXT_semaphore_fd"}) {
    if (!epoxy_has_gl_extension(extension)) {
      return std::string("OpenGL lacks ") + extension;
    }
  }
  GLint devices = 0;
  glGetIntegerv(GL_NUM_DEVICE_UUIDS_EXT, &devices);
  bool same_device = false;
  for (GLint i = 0; i < devices; ++i) {
    GLubyte uuid[GL_UUID_SIZE_EXT] = {};
    glGetUnsignedBytei_vEXT(GL_DEVICE_UUID_EXT, i, uuid);
    same_device |= std::memcmp(uuid, target.device_uuid, GL_UUID_SIZE_EXT) == 0;
  }
  GLubyte driver[GL_UUID_SIZE_EXT] = {};
  glGetUnsignedBytevEXT(GL_DRIVER_UUID_EXT, driver);
  if (!same_device ||
      std::memcmp(driver, target.driver_uuid, GL_UUID_SIZE_EXT) != 0) {
    return "OpenGL runs on another GPU or driver than the Vulkan renderer";
  }
  return "";
}

void close_fds(const CanvelisVelloShared& shared) {
  for (int fd : {shared.memory_fd, shared.acquire_fd, shared.release_fd}) {
    if (fd >= 0) close(fd);
  }
}

bool import_image(CanvelisVelloShared& shared, Imported& image) {
  image.serial = shared.serial;
  image.width = shared.width;
  image.height = shared.height;
  glCreateMemoryObjectsEXT(1, &image.memory);
  const GLint dedicated = GL_TRUE;
  glMemoryObjectParameterivEXT(image.memory, GL_DEDICATED_MEMORY_OBJECT_EXT,
                               &dedicated);
  if (glGetError() != GL_NO_ERROR) return false;
  glImportMemoryFdEXT(image.memory, shared.memory_size,
                      GL_HANDLE_TYPE_OPAQUE_FD_EXT, shared.memory_fd);
  if (glGetError() != GL_NO_ERROR) return false;
  shared.memory_fd = -1;

  GLint bound = 0;
  glGetIntegerv(GL_TEXTURE_BINDING_2D, &bound);
  glGenTextures(1, &image.texture);
  glBindTexture(GL_TEXTURE_2D, image.texture);
  glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_TILING_EXT, GL_OPTIMAL_TILING_EXT);
  glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
  glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_NEAREST);
  glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
  glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
  glTexStorageMem2DEXT(GL_TEXTURE_2D, 1, GL_RGBA8, shared.width, shared.height,
                       image.memory, 0);
  glBindTexture(GL_TEXTURE_2D, bound);
  glGenSemaphoresEXT(1, &image.acquire);
  glGenSemaphoresEXT(1, &image.release);
  if (glGetError() != GL_NO_ERROR) return false;
  glImportSemaphoreFdEXT(image.acquire, GL_HANDLE_TYPE_OPAQUE_FD_EXT,
                         shared.acquire_fd);
  if (glGetError() != GL_NO_ERROR) return false;
  shared.acquire_fd = -1;
  glImportSemaphoreFdEXT(image.release, GL_HANDLE_TYPE_OPAQUE_FD_EXT,
                         shared.release_fd);
  if (glGetError() != GL_NO_ERROR) return false;
  shared.release_fd = -1;
  return true;
}

}

struct _VelloTextureChannel {
  FlView* view;
  FlTextureRegistrar* registrar;
  FlMethodChannel* channel;
  FlTexture* collector = nullptr;
  std::shared_ptr<Imports> imports = std::make_shared<Imports>();
  std::map<int64_t, std::shared_ptr<Target>> targets;
  std::map<int64_t, std::vector<FlTexture*>> textures;
};

struct Failure {
  FlMethodChannel* channel;
  int64_t target;
  std::string reason;
};

struct Collected {
  FlMethodChannel* channel;
  int64_t pending;
  int64_t seq;
};

static gboolean report_failure(gpointer data) {
  std::unique_ptr<Failure> failure(static_cast<Failure*>(data));
  g_autoptr(FlValue) args = fl_value_new_map();
  fl_value_set_string_take(args, "target", fl_value_new_int(failure->target));
  fl_value_set_string_take(args, "reason",
                           fl_value_new_string(failure->reason.c_str()));
  fl_method_channel_invoke_method(failure->channel, "failed", args, nullptr,
                                  nullptr, nullptr);
  g_object_unref(failure->channel);
  return G_SOURCE_REMOVE;
}

static gboolean report_collected(gpointer data) {
  std::unique_ptr<Collected> done(static_cast<Collected*>(data));
  g_autoptr(FlValue) args = fl_value_new_map();
  fl_value_set_string_take(args, "pending", fl_value_new_int(done->pending));
  fl_value_set_string_take(args, "seq", fl_value_new_int(done->seq));
  fl_method_channel_invoke_method(done->channel, "collected", args, nullptr,
                                  nullptr, nullptr);
  g_object_unref(done->channel);
  return G_SOURCE_REMOVE;
}

G_DECLARE_FINAL_TYPE(VelloCollectorTexture, vello_collector_texture, VELLO,
                     COLLECTOR_TEXTURE, FlTextureGL)

struct _VelloCollectorTexture {
  FlTextureGL parent_instance;
  std::shared_ptr<Imports>* imports;
  FlMethodChannel* channel;
  GLuint dummy;
};

G_DEFINE_TYPE(VelloCollectorTexture, vello_collector_texture,
              fl_texture_gl_get_type())

static gboolean vello_collector_texture_populate(FlTextureGL* texture,
                                                 uint32_t* gl_target,
                                                 uint32_t* name,
                                                 uint32_t* width,
                                                 uint32_t* height,
                                                 GError** error) {
  VelloCollectorTexture* self = VELLO_COLLECTOR_TEXTURE(texture);
  const CollectResult done = (*self->imports)->collect();
  if (self->dummy == 0) {
    static const uint8_t clear[4] = {0, 0, 0, 0};
    GLint bound = 0;
    glGetIntegerv(GL_TEXTURE_BINDING_2D, &bound);
    glGenTextures(1, &self->dummy);
    glBindTexture(GL_TEXTURE_2D, self->dummy);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_NEAREST);
    glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA8, 1, 1, 0, GL_RGBA,
                 GL_UNSIGNED_BYTE, clear);
    glBindTexture(GL_TEXTURE_2D, bound);
  }
  g_idle_add(report_collected,
             new Collected{FL_METHOD_CHANNEL(g_object_ref(self->channel)),
                           done.pending, done.seq});
  *gl_target = GL_TEXTURE_2D;
  *name = self->dummy;
  *width = 1;
  *height = 1;
  return TRUE;
}

static void vello_collector_texture_dispose(GObject* object) {
  VelloCollectorTexture* self = VELLO_COLLECTOR_TEXTURE(object);
  delete self->imports;
  self->imports = nullptr;
  g_clear_object(&self->channel);
  G_OBJECT_CLASS(vello_collector_texture_parent_class)->dispose(object);
}

static void vello_collector_texture_class_init(
    VelloCollectorTextureClass* klass) {
  FL_TEXTURE_GL_CLASS(klass)->populate = vello_collector_texture_populate;
  G_OBJECT_CLASS(klass)->dispose = vello_collector_texture_dispose;
}

static void vello_collector_texture_init(VelloCollectorTexture* self) {
  self->dummy = 0;
}

G_DECLARE_FINAL_TYPE(VelloGlTexture, vello_gl_texture, VELLO, GL_TEXTURE,
                     FlTextureGL)

struct _VelloGlTexture {
  FlTextureGL parent_instance;
  std::shared_ptr<Target>* target;
  FlMethodChannel* channel;
  uint32_t slot;
};

G_DEFINE_TYPE(VelloGlTexture, vello_gl_texture, fl_texture_gl_get_type())

static gboolean fail(VelloGlTexture* self, Target& target, const std::string& why,
                     GError** error) {
  if (target.failure.empty()) {
    target.failure = why;
    g_idle_add(report_failure,
               new Failure{FL_METHOD_CHANNEL(g_object_ref(self->channel)),
                           target.id, why});
  }
  g_set_error(error, g_quark_from_static_string("canvelis"), 0, "%s",
              why.c_str());
  return FALSE;
}

static bool retire_through(Target& target, int64_t generation) {
  std::vector<Retire> later;
  std::vector<Retire> released;
  for (const Retire& retire : target.retiring) {
    if (retire.after > generation) {
      later.push_back(retire);
      continue;
    }
    Binding& binding = target.bindings[retire.slot];
    if (binding.generation != retire.generation) continue;
    if (binding.acquired) {
      Imported& image = target.imported[retire.slot];
      glSignalSemaphoreEXT(image.release, 0, nullptr, 1, &image.texture,
                           &kLayout);
      if (glGetError() != GL_NO_ERROR) return false;
      released.push_back(retire);
    } else {
      if (target.entry->discard(target.id, retire.slot, retire.generation) != 0) {
        return false;
      }
      ++target.stats.discarded;
    }
    binding = Binding();
  }
  target.retiring.swap(later);
  if (released.empty()) return true;
  glFlush();
  if (glGetError() != GL_NO_ERROR) return false;
  for (const Retire& retire : released) {
    if (target.entry->release(target.id, retire.slot, retire.generation) != 0) {
      return false;
    }
    ++target.stats.released;
  }
  return true;
}

static gboolean vello_gl_texture_populate(FlTextureGL* texture,
                                          uint32_t* gl_target, uint32_t* name,
                                          uint32_t* width, uint32_t* height,
                                          GError** error) {
  VelloGlTexture* self = VELLO_GL_TEXTURE(texture);
  Target& target = **self->target;
  target.imports->collect();
  std::lock_guard<std::mutex> guard(target.lock);
  if (!target.failure.empty() || target.closed) {
    g_set_error(error, g_quark_from_static_string("canvelis"), 0,
                "the Vello target is closed");
    return FALSE;
  }
  if (!target.checked) {
    const std::string why = gl_refusal(target);
    if (!why.empty()) return fail(self, target, why, error);
    target.checked = true;
  }
  Binding& binding = target.bindings[self->slot];
  if (binding.generation == 0) {
    g_set_error(error, g_quark_from_static_string("canvelis"), 0,
                "no frame presented");
    return FALSE;
  }
  Imported& image = target.imported[self->slot];
  if (!binding.acquired) {
    CanvelisVelloShared shared = {};
    const int32_t code = target.entry->acquire(
        target.id, self->slot, binding.generation, image.serial, &shared);
    if (code == kLost || code == kGone) {
      return fail(self, target, "the Vulkan renderer is gone", error);
    }
    if (code != 0) {
      return fail(self, target, "the Vulkan renderer refused the binding", error);
    }
    if (shared.memory_fd >= 0) {
      Imported fresh;
      if (!import_image(shared, fresh)) {
        close_fds(shared);
        target.imports->retire(fresh);
        return fail(self, target, "OpenGL could not import the image", error);
      }
      target.imports->retire(image);
      image = fresh;
      ++target.stats.imported;
    }
    glWaitSemaphoreEXT(image.acquire, 0, nullptr, 1, &image.texture, &kLayout);
    if (glGetError() != GL_NO_ERROR) {
      return fail(self, target, "OpenGL could not acquire the image", error);
    }
    binding.acquired = true;
    ++target.stats.acquired;
    if (!retire_through(target, binding.generation)) {
      return fail(self, target, "OpenGL could not retire the previous images", error);
    }
  }
  *gl_target = GL_TEXTURE_2D;
  *name = image.texture;
  *width = image.width;
  *height = image.height;
  return TRUE;
}

static void vello_gl_texture_dispose(GObject* object) {
  VelloGlTexture* self = VELLO_GL_TEXTURE(object);
  delete self->target;
  self->target = nullptr;
  g_clear_object(&self->channel);
  G_OBJECT_CLASS(vello_gl_texture_parent_class)->dispose(object);
}

static void vello_gl_texture_class_init(VelloGlTextureClass* klass) {
  FL_TEXTURE_GL_CLASS(klass)->populate = vello_gl_texture_populate;
  G_OBJECT_CLASS(klass)->dispose = vello_gl_texture_dispose;
}

static void vello_gl_texture_init(VelloGlTexture* self) {}

static std::string probe(FlView* view, const Target& target) {
  const gchar* renderer = g_getenv("FLUTTER_LINUX_RENDERER");
  if (g_strcmp0(renderer, "software") == 0) {
    return "Flutter renders in software";
  }
  GdkWindow* window = gtk_widget_get_window(GTK_WIDGET(view));
  if (window == nullptr) return "the view has no window";
  g_autoptr(GError) error = nullptr;
  g_autoptr(GdkGLContext) context =
      gdk_window_create_gl_context(window, &error);
  if (context == nullptr || !gdk_gl_context_realize(context, &error)) {
    return std::string("no OpenGL: ") +
           (error != nullptr ? error->message : "unknown");
  }
  g_autoptr(GdkGLContext) flutter = gdk_gl_context_get_current();
  if (flutter != nullptr) g_object_ref(flutter);
  gdk_gl_context_make_current(context);
  std::string why = gl_refusal(target);
  if (flutter != nullptr) {
    gdk_gl_context_make_current(flutter);
  } else {
    gdk_gl_context_clear_current();
  }
  return why;
}

static bool read_uuid(FlValue* args, const char* key, uint8_t* out) {
  FlValue* value = fl_value_lookup_string(args, key);
  if (value == nullptr || fl_value_get_type(value) != FL_VALUE_TYPE_UINT8_LIST ||
      fl_value_get_length(value) != GL_UUID_SIZE_EXT) {
    return false;
  }
  std::memcpy(out, fl_value_get_uint8_list(value), GL_UUID_SIZE_EXT);
  return true;
}

static int64_t read_int(FlValue* args, const char* key, int64_t fallback) {
  FlValue* value = fl_value_lookup_string(args, key);
  return value != nullptr && fl_value_get_type(value) == FL_VALUE_TYPE_INT
             ? fl_value_get_int(value)
             : fallback;
}

static void respond_error(FlMethodCall* call, const char* code,
                          const std::string& message) {
  fl_method_call_respond_error(call, code, message.c_str(), nullptr, nullptr);
}

static void open_target(VelloTextureChannel* self, FlMethodCall* call,
                        FlValue* args) {
  auto target = std::make_shared<Target>();
  target->id = read_int(args, "target", 0);
  target->entry =
      reinterpret_cast<const CanvelisVelloEntry*>(read_int(args, "entry", 0));
  const int64_t slots = read_int(args, "slots", 0);
  if (target->id <= 0 || target->entry == nullptr || slots <= 0 ||
      slots > static_cast<int64_t>(kMaxSlots) ||
      self->targets.count(target->id) != 0 ||
      !read_uuid(args, "deviceUuid", target->device_uuid) ||
      !read_uuid(args, "driverUuid", target->driver_uuid)) {
    respond_error(call, "invalid", "bad open arguments");
    return;
  }
  const std::string why = probe(self->view, *target);
  if (!why.empty()) {
    respond_error(call, "unsupported", why);
    return;
  }
  target->imports = self->imports;
  target->bindings.resize(slots);
  target->imported.resize(slots);
  std::vector<FlTexture*> textures;
  g_autoptr(FlValue) ids = fl_value_new_list();
  for (int64_t slot = 0; slot < slots; ++slot) {
    VelloGlTexture* texture =
        VELLO_GL_TEXTURE(g_object_new(vello_gl_texture_get_type(), nullptr));
    texture->target = new std::shared_ptr<Target>(target);
    texture->channel = FL_METHOD_CHANNEL(g_object_ref(self->channel));
    texture->slot = static_cast<uint32_t>(slot);
    if (!fl_texture_registrar_register_texture(self->registrar, FL_TEXTURE(texture))) {
      g_object_unref(texture);
      for (FlTexture* registered : textures) {
        fl_texture_registrar_unregister_texture(self->registrar, registered);
        g_object_unref(registered);
      }
      respond_error(call, "unsupported", "Flutter could not register the textures");
      return;
    }
    textures.push_back(FL_TEXTURE(texture));
    fl_value_append_take(ids, fl_value_new_int(fl_texture_get_id(FL_TEXTURE(texture))));
  }
  if (self->collector == nullptr) {
    VelloCollectorTexture* collector = VELLO_COLLECTOR_TEXTURE(
        g_object_new(vello_collector_texture_get_type(), nullptr));
    collector->imports = new std::shared_ptr<Imports>(self->imports);
    collector->channel = FL_METHOD_CHANNEL(g_object_ref(self->channel));
    if (fl_texture_registrar_register_texture(self->registrar,
                                              FL_TEXTURE(collector))) {
      self->collector = FL_TEXTURE(collector);
    } else {
      g_object_unref(collector);
    }
  }
  self->targets[target->id] = target;
  self->textures[target->id] = textures;
  fl_method_call_respond_success(call, ids, nullptr);
}

static FlValue* read_pairs(FlValue* args, const char* key) {
  FlValue* value = fl_value_lookup_string(args, key);
  return value != nullptr && fl_value_get_type(value) == FL_VALUE_TYPE_INT64_LIST &&
                 fl_value_get_length(value) % 2 == 0
             ? value
             : nullptr;
}

static void present(VelloTextureChannel* self, FlMethodCall* call,
                    FlValue* args) {
  const int64_t id = read_int(args, "target", 0);
  const int64_t slot = read_int(args, "slot", -1);
  const int64_t generation = read_int(args, "generation", 0);
  FlValue* retire = read_pairs(args, "retire");
  FlValue* drop = read_pairs(args, "drop");
  auto found = self->targets.find(id);
  if (found == self->targets.end() || generation <= 0 || retire == nullptr ||
      drop == nullptr) {
    respond_error(call, "invalid", "bad present arguments");
    return;
  }
  Target& target = *found->second;
  {
    std::lock_guard<std::mutex> guard(target.lock);
    if (!target.failure.empty()) {
      respond_error(call, "failed", target.failure);
      return;
    }
    if (slot < 0 || slot >= static_cast<int64_t>(target.bindings.size())) {
      respond_error(call, "invalid", "no such slot");
      return;
    }
    const int64_t* dropped = fl_value_get_int64_list(drop);
    for (size_t i = 0; i + 1 < fl_value_get_length(drop); i += 2) {
      if (dropped[i] < 0 || dropped[i] >= static_cast<int64_t>(target.bindings.size())) {
        continue;
      }
      Binding& binding = target.bindings[dropped[i]];
      if (binding.generation != dropped[i + 1] || binding.acquired) continue;
      if (target.entry->discard(target.id, dropped[i], binding.generation) == 0) {
        ++target.stats.discarded;
      }
      binding = Binding();
    }
    if (target.bindings[slot].generation != 0) {
      respond_error(call, "invalid", "slot is not free");
      return;
    }
    target.bindings[slot] = Binding{generation, false};
    const int64_t* pairs = fl_value_get_int64_list(retire);
    for (size_t i = 0; i + 1 < fl_value_get_length(retire); i += 2) {
      if (pairs[i] < 0 || pairs[i] >= static_cast<int64_t>(target.bindings.size())) {
        continue;
      }
      target.retiring.push_back(
          Retire{static_cast<uint32_t>(pairs[i]), pairs[i + 1], generation});
    }
    ++target.stats.presented;
  }
  if (!fl_texture_registrar_mark_texture_frame_available(
          self->registrar, self->textures[id][slot])) {
    respond_error(call, "failed", "Flutter rejected the texture frame");
    return;
  }
  fl_method_call_respond_success(call, nullptr, nullptr);
}

static void drop_unused(VelloTextureChannel* self, FlMethodCall* call,
                        FlValue* args) {
  const auto found = self->targets.find(read_int(args, "target", 0));
  const int64_t slot = read_int(args, "slot", -1);
  const int64_t generation = read_int(args, "generation", 0);
  if (found == self->targets.end() || slot < 0 || generation <= 0) {
    respond_error(call, "invalid", "bad drop arguments");
    return;
  }
  Target& target = *found->second;
  std::lock_guard<std::mutex> guard(target.lock);
  if (slot >= static_cast<int64_t>(target.bindings.size())) {
    respond_error(call, "invalid", "no such slot");
    return;
  }
  Binding& binding = target.bindings[slot];
  if (binding.generation != generation || binding.acquired ||
      target.entry->discard(target.id, slot, generation) != 0) {
    respond_error(call, "failed", "the image could not be dropped unused");
    return;
  }
  binding = Binding();
  ++target.stats.discarded;
  fl_method_call_respond_success(call, nullptr, nullptr);
}

struct CloseResult {
  int64_t collector = 0;
  int64_t seq = 0;
};

static CloseResult close_target(VelloTextureChannel* self, int64_t id) {
  auto found = self->targets.find(id);
  if (found == self->targets.end()) return CloseResult{};
  Target& target = *found->second;
  {
    std::lock_guard<std::mutex> guard(target.lock);
    target.closed = true;
    for (size_t slot = 0; slot < target.bindings.size(); ++slot) {
      const Binding& binding = target.bindings[slot];
      if (binding.generation != 0 && !binding.acquired) {
        target.entry->discard(target.id, slot, binding.generation);
      }
      target.imports->retire(target.imported[slot]);
      target.imported[slot] = Imported();
    }
  }
  for (FlTexture* texture : self->textures[id]) {
    fl_texture_registrar_unregister_texture(self->registrar, texture);
    g_object_unref(texture);
  }
  self->textures.erase(id);
  self->targets.erase(found);
  const ImportCounters ic = self->imports->counters();
  if (self->collector != nullptr && ic.pending > 0) {
    fl_texture_registrar_mark_texture_frame_available(self->registrar,
                                                      self->collector);
    return CloseResult{fl_texture_get_id(self->collector), ic.seq};
  }
  return CloseResult{};
}

static FlValue* stats_of(VelloTextureChannel* self, int64_t id) {
  const ImportCounters ic = self->imports->counters();
  FlValue* stats = fl_value_new_map();
  fl_value_set_string_take(stats, "retiredImports", fl_value_new_int(ic.retired));
  fl_value_set_string_take(stats, "collectedImports", fl_value_new_int(ic.collected));
  fl_value_set_string_take(stats, "pendingImports", fl_value_new_int(ic.pending));
  fl_value_set_string_take(stats, "activeTargets",
                           fl_value_new_int(static_cast<int64_t>(self->targets.size())));
  auto found = self->targets.find(id);
  if (found == self->targets.end()) return stats;
  Target& target = *found->second;
  std::lock_guard<std::mutex> guard(target.lock);
  fl_value_set_string_take(stats, "presented", fl_value_new_int(target.stats.presented));
  fl_value_set_string_take(stats, "acquired", fl_value_new_int(target.stats.acquired));
  fl_value_set_string_take(stats, "imported", fl_value_new_int(target.stats.imported));
  fl_value_set_string_take(stats, "released", fl_value_new_int(target.stats.released));
  fl_value_set_string_take(stats, "discarded", fl_value_new_int(target.stats.discarded));
  fl_value_set_string_take(stats, "failure", fl_value_new_string(target.failure.c_str()));
  return stats;
}

static void method_call_cb(FlMethodChannel* channel, FlMethodCall* call,
                           gpointer user_data) {
  VelloTextureChannel* self = static_cast<VelloTextureChannel*>(user_data);
  const gchar* method = fl_method_call_get_name(call);
  FlValue* args = fl_method_call_get_args(call);
  if (args == nullptr || fl_value_get_type(args) != FL_VALUE_TYPE_MAP) {
    respond_error(call, "invalid", "arguments must be a map");
    return;
  }
  if (std::strcmp(method, "open") == 0) {
    open_target(self, call, args);
  } else if (std::strcmp(method, "present") == 0) {
    present(self, call, args);
  } else if (std::strcmp(method, "dropUnused") == 0) {
    drop_unused(self, call, args);
  } else if (std::strcmp(method, "close") == 0) {
    const CloseResult closed = close_target(self, read_int(args, "target", 0));
    g_autoptr(FlValue) result = nullptr;
    if (closed.collector > 0) {
      result = fl_value_new_map();
      fl_value_set_string_take(result, "collector",
                               fl_value_new_int(closed.collector));
      fl_value_set_string_take(result, "seq", fl_value_new_int(closed.seq));
    } else {
      result = fl_value_new_null();
    }
    fl_method_call_respond_success(call, result, nullptr);
  } else if (std::strcmp(method, "stats") == 0) {
    g_autoptr(FlValue) stats = stats_of(self, read_int(args, "target", 0));
    fl_method_call_respond_success(call, stats, nullptr);
  } else {
    fl_method_call_respond_not_implemented(call, nullptr);
  }
}

VelloTextureChannel* vello_texture_channel_new(FlView* view) {
  FlEngine* engine = fl_view_get_engine(view);
  auto* self = new VelloTextureChannel();
  self->view = view;
  self->registrar = FL_TEXTURE_REGISTRAR(g_object_ref(fl_engine_get_texture_registrar(engine)));
  g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
  self->channel = fl_method_channel_new(fl_engine_get_binary_messenger(engine),
                                        "canvelis/vello_texture",
                                        FL_METHOD_CODEC(codec));
  fl_method_channel_set_method_call_handler(self->channel, method_call_cb,
                                            self, nullptr);
  return self;
}

void vello_texture_channel_free(VelloTextureChannel* self) {
  if (self == nullptr) return;
  fl_method_channel_set_method_call_handler(self->channel, nullptr, nullptr,
                                            nullptr);
  std::vector<int64_t> ids;
  for (const auto& entry : self->targets) ids.push_back(entry.first);
  for (int64_t id : ids) close_target(self, id);
  if (self->collector != nullptr) {
    fl_texture_registrar_unregister_texture(self->registrar, self->collector);
    g_clear_object(&self->collector);
  }
  g_clear_object(&self->channel);
  g_clear_object(&self->registrar);
  delete self;
}
