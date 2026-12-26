#include <dlfcn.h>
#include <atomic>
#include <filesystem>
#include <set>

#include "include/cef_resource_request_handler.h"

namespace {

struct Blocking {
  unsigned char mask = 0;
  std::set<std::string> paused;
  void (*load)(unsigned char) = nullptr;
  bool (*check)(unsigned char, const char*, const char*, const char*, const char*, const char*) = nullptr;
  void (*css)(unsigned char, const char*, void (*)(const char*, size_t, void*), void*) = nullptr;

  bool Active(const std::string& top) const {
    if (!mask) return false;
    CefURLParts parts;
    return CefParseURL(top, parts) && !paused.contains(CefString(&parts.host).ToString());
  }
};

std::atomic<std::shared_ptr<const Blocking>> blocking;

std::shared_ptr<Blocking> LoadBlocking(CefRefPtr<CefDictionaryValue> values) {
  auto next = std::make_shared<Blocking>();
  next->mask = values->GetInt("mask") & 7;
  if (!next->mask) return nullptr;
  auto hosts = values->GetList("paused");
  if (hosts) {
    for (size_t i = 0; i < hosts->GetSize(); ++i) next->paused.insert(hosts->GetString(i));
  }
  static void* library = dlopen((std::filesystem::canonical("/proc/self/exe").parent_path() /
                               "../lib/libcanvelis_core.so").c_str(), RTLD_NOW | RTLD_LOCAL);
  if (!library) return nullptr;
  next->load = reinterpret_cast<decltype(next->load)>(dlsym(library, "web_blocking_load"));
  next->check = reinterpret_cast<decltype(next->check)>(dlsym(library, "web_blocking_check"));
  next->css = reinterpret_cast<decltype(next->css)>(dlsym(library, "web_blocking_css"));
  if (!next->load || !next->check || !next->css) return nullptr;
  next->load(next->mask);
  return next;
}

const char* ResourceKind(cef_resource_type_t type) {
  switch (type) {
    case RT_SUB_FRAME: return "subdocument";
    case RT_STYLESHEET: return "stylesheet";
    case RT_WORKER:
    case RT_SHARED_WORKER:
    case RT_SERVICE_WORKER:
    case RT_SCRIPT: return "script";
    case RT_FAVICON:
    case RT_IMAGE: return "image";
    case RT_FONT_RESOURCE: return "font";
    case RT_OBJECT: return "object";
    case RT_MEDIA: return "media";
    case RT_XHR: return "xmlhttprequest";
    case RT_PING: return "ping";
    default: return "other";
  }
}

class Filter : public CefResourceRequestHandler {
 public:
  explicit Filter(std::string source) : source_(std::move(source)) {}

  ReturnValue OnBeforeResourceLoad(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame>, CefRefPtr<CefRequest> request,
                                   CefRefPtr<CefCallback>) override {
    auto rules = blocking.load();
    auto main = browser ? browser->GetMainFrame() : nullptr;
    if (!rules || !main) return RV_CONTINUE;
    const std::string top = main->GetURL();
    if (!rules->Active(top)) return RV_CONTINUE;
    const std::string url = request->GetURL();
    const std::string method = request->GetMethod();
    const auto& source = source_.empty() || source_ == "null" ? top : source_;
    return rules->check(rules->mask, url.c_str(), source.c_str(), top.c_str(), ResourceKind(request->GetResourceType()),
                        method.c_str()) ? RV_CANCEL : RV_CONTINUE;
  }

 private:
  std::string source_;
  IMPLEMENT_REFCOUNTING(Filter);
};

constexpr char kInstallRules[] = R"(((rules) => {
  const sheet = new CSSStyleSheet();
  const text = [];
  sheet.replaceSync(rules.replace(/^(.+):has-text\(Shorts\)\{display:none!important\}$/gm, (_, selector) => {
    text.push(selector);
    return '';
  }));
  document.adoptedStyleSheets = [...document.adoptedStyleSheets, sheet];
  if (!text.length) return;
  const selector = text.join(',');
  const update = () => {
    for (const node of document.querySelectorAll(selector)) {
      if (node.textContent.includes('Shorts')) node.style.setProperty('display', 'none', 'important');
    }
  };
  new MutationObserver(update).observe(document, {childList:true, characterData:true, subtree:true});
  update();
}))";

}
