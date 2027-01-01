#include <fcntl.h>
#include <sched.h>
#include <sys/mman.h>
#include <sys/wait.h>
#include <unistd.h>

#include <algorithm>
#include <chrono>
#include <cmath>
#include <condition_variable>
#include <cstdio>
#include <cstring>
#include <iostream>
#include <map>
#include <memory>
#include <mutex>
#include <string>
#include <utility>
#include <vector>

#include "visual.h"
#include "include/base/cef_callback.h"
#include "include/base/cef_compiler_specific.h"
#include "include/cef_app.h"
#include "include/cef_browser.h"
#include "include/cef_client.h"
#include "include/cef_context_menu_handler.h"
#include "include/cef_parser.h"
#include "include/cef_v8.h"
#include "include/wrapper/cef_closure_task.h"
#include "include/wrapper/cef_helpers.h"

#include "blocking.h"

namespace {

bool visual = false;

using Values = CefRefPtr<CefDictionaryValue>;

void Say(const std::string& event, int id, Values values = nullptr) {
  if (visual && event != "frame" && event != "ready" && event != "error" && event != "crashed" && event != "alive") return;
  static std::mutex lock;
  if (!values) values = CefDictionaryValue::Create();
  values->SetString("event", event);
  values->SetInt("id", id);
  auto root = CefValue::Create();
  root->SetDictionary(values);
  const std::string line = CefWriteJSON(root, JSON_WRITER_DEFAULT).ToString() + "\n";
  std::lock_guard<std::mutex> hold(lock);
  std::fwrite(line.data(), 1, line.size(), stdout);
  std::fflush(stdout);
}

bool IsWebAddress(const std::string& url) {
  for (const char* scheme : {"https:", "http:", "about:", "blob:", "data:"}) {
    if (url.rfind(scheme, 0) == 0) return true;
  }
  return false;
}

bool IsPopupAddress(const std::string& url) {
  return IsWebAddress(url) && !url.starts_with("data:");
}

bool IsHttpAddress(const std::string& url) {
  return url.rfind("https://", 0) == 0 || url.rfind("http://", 0) == 0;
}

const char* CursorName(cef_cursor_type_t type) {
  switch (type) {
    case CT_HAND: return "click";
    case CT_IBEAM: return "text";
    case CT_WAIT: return "wait";
    case CT_PROGRESS: return "progress";
    case CT_CROSS: return "precise";
    case CT_HELP: return "help";
    case CT_MOVE: return "move";
    case CT_GRAB: return "grab";
    case CT_GRABBING: return "grabbing";
    case CT_NOTALLOWED: return "forbidden";
    case CT_NONE: return "none";
    case CT_EASTRESIZE:
    case CT_WESTRESIZE:
    case CT_EASTWESTRESIZE:
    case CT_COLUMNRESIZE: return "resizeLeftRight";
    case CT_NORTHRESIZE:
    case CT_SOUTHRESIZE:
    case CT_NORTHSOUTHRESIZE:
    case CT_ROWRESIZE: return "resizeUpDown";
    default: return "basic";
  }
}

class Frame {
 public:
  explicit Frame(int id) : id_(id), name_(visual ? std::string(getenv("RUNTIME_DIRECTORY")) + "/frame" : "/canvelis-web-" + std::to_string(getpid()) + "-" + std::to_string(id)) {}

  ~Frame() {
    if (memory_) munmap(memory_, bytes_);
    if (file_ >= 0) {
      close(file_);
      if (!visual) shm_unlink(name_.c_str());
    }
  }

  bool Show(const uint8_t* view, int width, int height, const uint8_t* popup, const CefRect& popup_at) {
    if (reading_) {
      missed_ = true;
      return false;
    }
    const size_t bytes = static_cast<size_t>(width) * height * 4;
    if (!Fit(bytes)) return false;
    std::memcpy(memory_, view, bytes);
    const int left = std::max(0, popup_at.x);
    const int right = std::min(width, popup_at.x + popup_at.width);
    for (int y = std::max(0, popup_at.y); popup && left < right && y < std::min(height, popup_at.y + popup_at.height); ++y) {
      const size_t from = (static_cast<size_t>(y - popup_at.y) * popup_at.width + (left - popup_at.x)) * 4;
      std::memcpy(memory_ + (static_cast<size_t>(y) * width + left) * 4, popup + from, static_cast<size_t>(right - left) * 4);
    }
    reading_ = true;
    auto values = CefDictionaryValue::Create();
    values->SetString("memory", name_);
    values->SetInt("width", width);
    values->SetInt("height", height);
    Say("frame", id_, values);
    return true;
  }

  bool Taken() {
    reading_ = false;
    return std::exchange(missed_, false);
  }

 private:
  bool Fit(size_t bytes) {
    if (bytes == bytes_) return true;
    if (file_ < 0) {
      const int flags = O_CREAT | O_EXCL | O_RDWR | O_CLOEXEC;
      file_ = visual ? open(name_.c_str(), flags, 0600) : shm_open(name_.c_str(), flags, 0600);
    }
    if (memory_) munmap(memory_, bytes_);
    memory_ = nullptr;
    bytes_ = 0;
    if (file_ < 0 || posix_fallocate(file_, 0, static_cast<off_t>(bytes)) != 0 || ftruncate(file_, static_cast<off_t>(bytes)) != 0) return false;
    void* memory = mmap(nullptr, bytes, PROT_READ | PROT_WRITE, MAP_SHARED, file_, 0);
    if (memory == MAP_FAILED) return false;
    memory_ = static_cast<uint8_t*>(memory);
    bytes_ = bytes;
    return true;
  }

  const int id_;
  const std::string name_;
  int file_ = -1;
  uint8_t* memory_ = nullptr;
  size_t bytes_ = 0;
  bool reading_ = false;
  bool missed_ = false;
};

std::mutex open_lock;
std::condition_variable none_open;
int open_pages = 0;

class Page;
std::map<int, CefRefPtr<Page>>& Pages();

class Page : public CefClient,
             public CefResourceRequestHandler,
             public CefContextMenuHandler,
             public CefDownloadHandler,
             public CefRenderHandler,
             public CefLifeSpanHandler,
             public CefLoadHandler,
             public CefDisplayHandler,
             public CefRequestHandler,
             public CefPermissionHandler,
             public CefJSDialogHandler,
             public CefDialogHandler {
 public:
  Page(int id, int width, int height, double scale, std::string start_url = {}, std::string start_referer = {})
      : id_(id), width_(width), height_(height), scale_(scale), frame_(id),
        start_url_(std::move(start_url)), start_referer_(std::move(start_referer)) {}

  bool sign_in = false;
  bool selection_action = false;

  CefRefPtr<CefContextMenuHandler> GetContextMenuHandler() override {
    return selection_action ? this : nullptr;
  }

  bool SelectionMenu(CefRefPtr<CefFrame> frame, CefRefPtr<CefContextMenuParams> params) const {
    return selection_action && frame && frame->IsMain() && frame->IsFocused() && !params->IsEditable() &&
           (params->GetTypeFlags() & CM_TYPEFLAG_SELECTION) && params->GetXCoord() == selection_x_ &&
           params->GetYCoord() == selection_y_ && selection_x_ >= 0 && selection_x_ < width_ &&
           selection_y_ >= 0 && selection_y_ < height_ && popup_.empty() && !styling_ && !stretched_;
  }

  void OnBeforeContextMenu(CefRefPtr<CefBrowser>, CefRefPtr<CefFrame> frame, CefRefPtr<CefContextMenuParams> params,
                           CefRefPtr<CefMenuModel> menu) override {
    const int press = std::exchange(selection_press_, 0);
    selection_menu_ = 0;
    if (press && SelectionMenu(frame, params) && menu->AddItem(MENU_ID_USER_FIRST, "Add selection to assistant")) {
      selection_menu_ = press;
    }
  }

  bool OnContextMenuCommand(CefRefPtr<CefBrowser>, CefRefPtr<CefFrame> frame, CefRefPtr<CefContextMenuParams> params,
                            int command, CefContextMenuHandler::EventFlags) override {
    const int press = std::exchange(selection_menu_, 0);
    if (command != MENU_ID_USER_FIRST) return false;
    if (press && SelectionMenu(frame, params)) {
      auto values = CefDictionaryValue::Create();
      values->SetInt("press", press);
      Say("selectionAction", id_, values);
    }
    return true;
  }

  void OnContextMenuDismissed(CefRefPtr<CefBrowser>, CefRefPtr<CefFrame>) override {
    selection_menu_ = 0;
  }

  CefRefPtr<CefDownloadHandler> GetDownloadHandler() override { return visual ? this : nullptr; }
  bool CanDownload(CefRefPtr<CefBrowser>, const CefString&, const CefString&) override { return false; }

  ReturnValue OnBeforeResourceLoad(CefRefPtr<CefBrowser>, CefRefPtr<CefFrame>, CefRefPtr<CefRequest> request,
                                  CefRefPtr<CefCallback>) override {
    const std::string url = request->GetURL();
    return url.starts_with("data:") || url == "about:srcdoc" ? RV_CONTINUE : RV_CANCEL;
  }

  bool OnConsoleMessage(CefRefPtr<CefBrowser>, cef_log_severity_t, const CefString&, const CefString&, int) override {
    return visual;
  }

  CefRefPtr<CefRenderHandler> GetRenderHandler() override { return this; }
  CefRefPtr<CefLifeSpanHandler> GetLifeSpanHandler() override { return this; }
  CefRefPtr<CefLoadHandler> GetLoadHandler() override { return this; }
  CefRefPtr<CefDisplayHandler> GetDisplayHandler() override { return this; }
  CefRefPtr<CefRequestHandler> GetRequestHandler() override { return this; }
  CefRefPtr<CefPermissionHandler> GetPermissionHandler() override { return this; }
  CefRefPtr<CefJSDialogHandler> GetJSDialogHandler() override { return this; }
  CefRefPtr<CefDialogHandler> GetDialogHandler() override { return this; }

  bool OnProcessMessageReceived(CefRefPtr<CefBrowser>, CefRefPtr<CefFrame> frame, CefProcessId, CefRefPtr<CefProcessMessage> message) override {
    if (visual) {
      if (message->GetName() == "alive") {
        auto values = CefDictionaryValue::Create();
        auto args = message->GetArgumentList();
        const bool checking_height = args->GetSize() == 3;
        if (auto parent = frame->GetParent(); parent && parent->IsMain()) Stretch(checking_height);
        if (checking_height) {
          CefPostDelayedTask(TID_UI, base::BindOnce(&Page::AskSize, frame, args->GetDouble(2)), 16);
          return true;
        }
        if (args->GetSize() >= 2) {
          values->SetDouble("top", args->GetDouble(0));
          values->SetDouble("end", args->GetDouble(1));
        }
        if (args->GetSize() == 4) {
          values->SetDouble("naturalWidth", args->GetDouble(2));
          values->SetDouble("naturalHeight", args->GetDouble(3));
        }
        Say("alive", id_, values);
      }
      if (message->GetName() == "error") {
        auto values = CefDictionaryValue::Create();
        values->SetString("text", message->GetArgumentList()->GetString(0).ToString16().substr(0, 200));
        Say("error", id_, values);
      }
      return true;
    }
    if (message->GetName() == "styled") {
      FinishStyling(message->GetArgumentList()->GetInt(0));
      return true;
    }
    auto values = CefDictionaryValue::Create();
    values->SetString("text", message->GetArgumentList()->GetString(0));
    Say("copied", id_, values);
    return true;
  }

  void Do(const std::string& what, Values with) {
    if (!browser_) {
      if (what == "close") closed_early_ = true;
      return;
    }
    if (visual && what == "ping") {
      std::vector<CefString> frames;
      browser_->GetFrameIdentifiers(frames);
      for (const auto& name : frames) {
        auto frame = browser_->GetFrameByIdentifier(name);
        if (!frame || frame->IsMain()) continue;
        auto ping = CefProcessMessage::Create("ping");
        if (with->HasKey("top")) ping->GetArgumentList()->SetDouble(0, Number(with, "top"));
        if (with->HasKey("fit")) ping->GetArgumentList()->SetDouble(1, Number(with, "fit"));
        frame->SendProcessMessage(PID_RENDERER, ping);
      }
      return;
    }
    if (visual && what != "taken" && what != "size" && what != "move" && what != "press" && what != "wheel" &&
        what != "touch" && what != "focus" && what != "close" && what != "key") return;
    auto host = browser_->GetHost();
    if (selection_action && (what == "go" || what == "back" || what == "forward" || what == "reload" ||
        what == "size" || what == "hide" || what == "rest" || what == "key" || what == "wheel" ||
        what == "touch" || what == "close" || (what == "focus" && !with->GetBool("on")))) {
      selection_press_ = selection_menu_ = 0;
    }
    if (what == "taken") {
      if (frame_.Taken()) host->Invalidate(PET_VIEW);
    } else if (what == "size") {
      width_ = with->GetInt("width");
      height_ = with->GetInt("height");
      const double scale = Number(with, "scale");
      if (scale != std::exchange(scale_, scale)) host->NotifyScreenInfoChanged();
      host->WasResized();
    } else if (what == "go") {
      const std::string url = with->GetString("url");
      if (IsWebAddress(url)) Navigate(url, with->GetString("referer"));
    } else if (what == "back") {
      browser_->GoBack();
    } else if (what == "forward") {
      browser_->GoForward();
    } else if (what == "reload") {
      browser_->Reload();
    } else if (what == "stop") {
      browser_->StopLoad();
    } else if (what == "focus") {
      host->SetFocus(with->GetBool("on"));
    } else if (what == "hide") {
      host->WasHidden(with->GetBool("on"));
    } else if (what == "rest") {
      Rest(with->GetBool("on"), with->GetString("script"));
    } else if (what == "move") {
      host->SendMouseMoveEvent(Mouse(with), with->GetBool("left"));
    } else if (what == "press") {
      const int button = with->GetInt("button");
      const auto mouse = Mouse(with);
      if (selection_action && !with->GetBool("up")) {
        selection_menu_ = 0;
        selection_press_ = button == 1 ? with->GetInt("selectionPress") : 0;
        selection_x_ = mouse.x;
        selection_y_ = mouse.y;
      }
      host->SendMouseClickEvent(mouse, button == 1 ? MBT_RIGHT : button == 2 ? MBT_MIDDLE : MBT_LEFT,
                                with->GetBool("up"), with->GetInt("count"));
    } else if (what == "wheel") {
      host->SendMouseWheelEvent(Mouse(with), with->GetInt("dx"), with->GetInt("dy"));
    } else if (what == "touch") {
      CefTouchEvent touch;
      touch.id = with->GetInt("finger");
      touch.x = static_cast<float>(Number(with, "x"));
      touch.y = static_cast<float>(Number(with, "y"));
      const std::string phase = with->GetString("phase");
      touch.type = phase == "down" ? CEF_TET_PRESSED : phase == "move" ? CEF_TET_MOVED : phase == "up" ? CEF_TET_RELEASED : CEF_TET_CANCELLED;
      host->SendTouchEvent(touch);
    } else if (what == "key") {
      CefKeyEvent key;
      const std::string kind = with->GetString("kind");
      key.type = kind == "down" ? KEYEVENT_RAWKEYDOWN : kind == "char" ? KEYEVENT_CHAR : KEYEVENT_KEYUP;
      key.windows_key_code = with->GetInt("code");
      key.native_key_code = with->GetInt("native");
      key.character = key.unmodified_character = static_cast<char16_t>(with->GetInt("character"));
      key.modifiers = with->GetInt("held");
      if (!visual || !(key.modifiers & (EVENTFLAG_CONTROL_DOWN | EVENTFLAG_ALT_DOWN | EVENTFLAG_COMMAND_DOWN))) host->SendKeyEvent(key);
    } else if (what == "insert") {
      host->ImeCommitText(with->GetString("text"), CefRange::InvalidRange(), 0);
    } else if (what == "cut") {
      browser_->GetFocusedFrame()->Cut();
    } else if (what == "answer") {
      if (auto asked = std::exchange(asked_, nullptr)) {
        asked->Continue(with->GetBool("allow") ? CEF_MEDIA_PERMISSION_DEVICE_AUDIO_CAPTURE : CEF_MEDIA_PERMISSION_NONE);
      }
    } else if (what == "close") {
      host->CloseBrowser(true);
    }
  }

  void GetViewRect(CefRefPtr<CefBrowser>, CefRect& rect) override { rect = CefRect(0, 0, std::max(1, width_), std::max(1, height_)); }

  bool GetScreenInfo(CefRefPtr<CefBrowser> browser, CefScreenInfo& info) override {
    CefRect rect;
    GetViewRect(browser, rect);
    info.device_scale_factor = static_cast<float>(scale_);
    info.rect = info.available_rect = rect;
    return true;
  }

  void OnPopupShow(CefRefPtr<CefBrowser> browser, bool show) override {
    if (!show) {
      popup_.clear();
      popup_place_ = CefRect();
    }
    browser->GetHost()->Invalidate(PET_VIEW);
  }

  void OnPopupSize(CefRefPtr<CefBrowser>, const CefRect& rect) override { popup_place_ = rect; }

  void OnPaint(CefRefPtr<CefBrowser>, PaintElementType type, const RectList&, const void* buffer, int width, int height) override {
    if (styling_ || stretched_) return;
    const auto* pixels = static_cast<const uint8_t*>(buffer);
    const size_t bytes = static_cast<size_t>(width) * height * 4;
    if (type == PET_POPUP) {
      popup_.assign(pixels, pixels + bytes);
      popup_at_ = CefRect(static_cast<int>(popup_place_.x * scale_), static_cast<int>(popup_place_.y * scale_), width, height);
      if (view_.empty()) return;
      frame_.Show(view_.data(), view_width_, view_height_, popup_.data(), popup_at_);
      return;
    }
    if (popup_place_.width > 0) view_.assign(pixels, pixels + bytes);
    view_width_ = width;
    view_height_ = height;
    frame_.Show(pixels, width, height, popup_.empty() ? nullptr : popup_.data(), popup_at_);
  }

  void OnTextSelectionChanged(CefRefPtr<CefBrowser>, const CefString& text, const CefRange&) override {
    selection_press_ = selection_menu_ = 0;
    auto values = CefDictionaryValue::Create();
    values->SetString("text", text);
    Say("selection", id_, values);
  }

  void OnVirtualKeyboardRequested(CefRefPtr<CefBrowser>, TextInputMode mode) override {
    auto values = CefDictionaryValue::Create();
    values->SetBool("on", mode != CEF_TEXT_INPUT_MODE_NONE);
    Say("typing", id_, values);
  }

  bool OnBeforePopup(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame>, int, const CefString& url, const CefString&,
                     CefLifeSpanHandler::WindowOpenDisposition, bool user_gesture, const CefPopupFeatures&, CefWindowInfo& window,
                     CefRefPtr<CefClient>& client, CefBrowserSettings&, CefRefPtr<CefDictionaryValue>&, bool*) override {
    if (visual || !user_gesture || opener_ || has_popup_) return true;
    if (!sign_in) {
      if (IsWebAddress(url)) browser->GetMainFrame()->LoadURL(url);
      return true;
    }
    if (!url.empty() && !IsPopupAddress(url)) return true;
    static int next_popup = 0;
    CefRefPtr<Page> child = new Page(--next_popup, 480, 551, scale_);
    child->opener_ = this;
    has_popup_ = true;
    window.SetAsWindowless(0);
    client = child;
    return false;
  }

  void OnBeforePopupAborted(CefRefPtr<CefBrowser>, int) override { has_popup_ = false; }

  void OnAfterCreated(CefRefPtr<CefBrowser> browser) override {
    browser_ = browser;
    {
      std::lock_guard<std::mutex> hold(open_lock);
      ++open_pages;
    }
    if (opener_) {
      if (!Pages().contains(opener_->id_)) {
        browser->GetHost()->CloseBrowser(true);
        return;
      }
      Pages()[id_] = this;
      auto values = CefDictionaryValue::Create();
      values->SetInt("child", id_);
      Say("popup", opener_->id_, values);
    }
    if (closed_early_) {
      browser->GetHost()->CloseBrowser(true);
    } else if (!start_url_.empty()) {
      Navigate(std::exchange(start_url_, {}), std::exchange(start_referer_, {}));
    }
  }

  void OnBeforeClose(CefRefPtr<CefBrowser>) override {
    browser_ = nullptr;
    if (opener_) {
      opener_->has_popup_ = false;
      Pages().erase(id_);
    }
    Say("closed", id_);
    std::lock_guard<std::mutex> hold(open_lock);
    if (--open_pages == 0) none_open.notify_all();
  }

  void OnLoadingStateChange(CefRefPtr<CefBrowser>, bool loading, bool back, bool forward) override {
    auto values = CefDictionaryValue::Create();
    values->SetBool("loading", loading);
    values->SetBool("back", back);
    values->SetBool("forward", forward);
    Say("state", id_, values);
  }

  void OnLoadStart(CefRefPtr<CefBrowser>, CefRefPtr<CefFrame> frame, TransitionType) override {
    selection_press_ = selection_menu_ = 0;
    if (frame->IsMain()) {
      ++document_;
      styling_ = false;
      Say("started", id_);
    }
    auto rules = blocking.load();
    if (!rules || !(rules->mask & 5)) return;
    const std::string url = frame->GetURL();
    if (!rules->Active(frame->IsMain() ? url : browser_->GetMainFrame()->GetURL().ToString())) return;
    std::string css;
    rules->css(rules->mask, url.c_str(), [](const char* data, size_t size, void* out) {
      static_cast<std::string*>(out)->assign(data, size);
    }, &css);
    if (css.empty()) return;
    auto message = CefProcessMessage::Create("style");
    message->GetArgumentList()->SetString(0, css);
    if (frame->IsMain()) {
      styling_ = true;
      message->GetArgumentList()->SetInt(1, document_);
      CefPostDelayedTask(TID_UI, base::BindOnce(&Page::FinishStyling, CefRefPtr<Page>(this), document_), 1000);
    }
    frame->SendProcessMessage(PID_RENDERER, message);
  }

  void OnLoadError(CefRefPtr<CefBrowser>, CefRefPtr<CefFrame> frame, ErrorCode code, const CefString&, const CefString& url) override {
    if (!frame->IsMain() || code == ERR_ABORTED) return;
    auto values = CefDictionaryValue::Create();
    values->SetInt("code", code);
    values->SetString("url", url);
    Say("failed", id_, values);
  }

  void OnAddressChange(CefRefPtr<CefBrowser>, CefRefPtr<CefFrame> frame, const CefString& url) override {
    selection_press_ = selection_menu_ = 0;
    if (!frame->IsMain()) return;
    auto values = CefDictionaryValue::Create();
    values->SetString("url", url);
    Say("address", id_, values);
  }

  void OnTitleChange(CefRefPtr<CefBrowser>, const CefString& title) override {
    auto values = CefDictionaryValue::Create();
    values->SetString("title", title);
    Say("title", id_, values);
  }

  bool OnCursorChange(CefRefPtr<CefBrowser>, CefCursorHandle, cef_cursor_type_t type, const CefCursorInfo&) override {
    auto values = CefDictionaryValue::Create();
    values->SetString("name", CursorName(type));
    Say("cursor", id_, values);
    return true;
  }

  void OnMediaAccessChange(CefRefPtr<CefBrowser>, bool, bool microphone) override {
    auto values = CefDictionaryValue::Create();
    values->SetBool("on", microphone);
    Say("microphone", id_, values);
  }

  CefRefPtr<CefResourceRequestHandler> GetResourceRequestHandler(
      CefRefPtr<CefBrowser>, CefRefPtr<CefFrame>, CefRefPtr<CefRequest> request,
      bool, bool, const CefString& initiator, bool&) override {
    if (visual) return this;
    auto rules = blocking.load();
    if (!rules || !(rules->mask & 3) || request->GetResourceType() == RT_MAIN_FRAME) return nullptr;
    return new Filter(initiator);
  }

  void ReloadIfShieldChanged(const Blocking& old, const Blocking& next) {
    if (!browser_) return;
    const std::string top = browser_->GetMainFrame()->GetURL();
    if (old.Active(top) != next.Active(top)) browser_->Reload();
  }

  bool OnBeforeBrowse(CefRefPtr<CefBrowser>, CefRefPtr<CefFrame> frame, CefRefPtr<CefRequest> request, bool, bool) override {
    selection_press_ = selection_menu_ = 0;
    const std::string url = request->GetURL();
    if (visual) {
      if (frame->IsMain()) return !url.starts_with("data:text/html") || std::exchange(opened_, true);
      return url != "about:srcdoc" || std::exchange(framed_, true);
    }
    return opener_ ? !IsPopupAddress(url) : !IsWebAddress(url);
  }

  void OnRenderProcessTerminated(CefRefPtr<CefBrowser>, TerminationStatus, int, const CefString&) override {
    selection_press_ = selection_menu_ = 0;
    FinishStyling(document_);
    Say("crashed", id_);
  }

  bool OnRequestMediaAccessPermission(CefRefPtr<CefBrowser>, CefRefPtr<CefFrame>, const CefString& origin, uint32_t wanted,
                                      CefRefPtr<CefMediaAccessCallback> callback) override {
    if (visual || wanted != CEF_MEDIA_PERMISSION_DEVICE_AUDIO_CAPTURE || asked_) {
      callback->Cancel();
      return true;
    }
    asked_ = callback;
    auto values = CefDictionaryValue::Create();
    values->SetString("origin", origin);
    Say("ask", id_, values);
    return true;
  }

  bool OnShowPermissionPrompt(CefRefPtr<CefBrowser>, uint64_t, const CefString&, uint32_t,
                              CefRefPtr<CefPermissionPromptCallback> callback) override {
    callback->Continue(CEF_PERMISSION_RESULT_DENY);
    return true;
  }

  bool OnJSDialog(CefRefPtr<CefBrowser>, const CefString&, JSDialogType, const CefString&, const CefString&,
                  CefRefPtr<CefJSDialogCallback>, bool& suppress) override {
    suppress = true;
    return false;
  }

  bool OnFileDialog(CefRefPtr<CefBrowser>, FileDialogMode, const CefString&, const CefString&, const std::vector<CefString>&,
                    const std::vector<CefString>&, const std::vector<CefString>&, CefRefPtr<CefFileDialogCallback> callback) override {
    callback->Cancel();
    return true;
  }

  bool OnBeforeUnloadDialog(CefRefPtr<CefBrowser>, const CefString&, bool, CefRefPtr<CefJSDialogCallback> callback) override {
    callback->Continue(true, CefString());
    return true;
  }

 private:
  static void AskSize(CefRefPtr<CefFrame> frame, double limit) {
    if (!frame->IsValid()) return;
    auto ping = CefProcessMessage::Create("ping");
    ping->GetArgumentList()->SetDouble(1, limit);
    frame->SendProcessMessage(PID_RENDERER, ping);
  }

  void Stretch(bool on) {
    if (!browser_ || std::exchange(stretched_, on) == on) return;
    browser_->GetMainFrame()->ExecuteJavaScript(
        on ? "document.body.style.overflow = 'hidden'; document.querySelector('iframe').style.height = 'calc(100vh + 64px)';"
           : "document.querySelector('iframe').style.height = ''; document.body.style.overflow = '';",
        CefString(), 0);
    if (!on) browser_->GetHost()->Invalidate(PET_VIEW);
  }

  void FinishStyling(int document) {
    if (!styling_ || document != document_) return;
    styling_ = false;
    if (browser_) browser_->GetHost()->Invalidate(PET_VIEW);
  }

  void Navigate(const std::string& url, const std::string& referer) {
    if (IsHttpAddress(referer)) {
      auto params = CefDictionaryValue::Create();
      params->SetString("url", url);
      params->SetString("referrer", referer);
      params->SetString("referrerPolicy", "strictOriginWhenCrossOrigin");
      browser_->GetHost()->ExecuteDevToolsMethod(0, "Page.navigate", params);
    } else {
      browser_->GetMainFrame()->LoadURL(url);
    }
  }

  void Rest(bool on, const CefString& script) {
    std::vector<CefString> frames;
    if (on) browser_->GetFrameIdentifiers(frames);
    for (const auto& name : frames) {
      if (auto frame = browser_->GetFrameByIdentifier(name)) frame->ExecuteJavaScript(script, CefString(), 0);
    }
    auto state = CefDictionaryValue::Create();
    state->SetString("state", on ? "frozen" : "active");
    browser_->GetHost()->ExecuteDevToolsMethod(0, "Page.setWebLifecycleState", state);
  }

  static double Number(Values from, const char* key) {
    return from->GetType(key) == VTYPE_INT ? from->GetInt(key) : from->GetDouble(key);
  }

  static CefMouseEvent Mouse(Values from) {
    CefMouseEvent mouse;
    mouse.x = static_cast<int>(Number(from, "x"));
    mouse.y = static_cast<int>(Number(from, "y"));
    mouse.modifiers = from->GetInt("held");
    return mouse;
  }

  const int id_;
  int width_;
  int height_;
  double scale_;
  Frame frame_;
  int selection_press_ = 0;
  int selection_menu_ = 0;
  int selection_x_ = 0;
  int selection_y_ = 0;
  int document_ = 0;
  bool styling_ = false;
  bool stretched_ = false;
  std::vector<uint8_t> view_;
  std::vector<uint8_t> popup_;
  CefRect popup_place_;
  CefRect popup_at_;
  int view_width_ = 0;
  int view_height_ = 0;
  CefRefPtr<Page> opener_;
  bool opened_ = false;
  bool framed_ = false;
  bool has_popup_ = false;
  bool closed_early_ = false;
  CefRefPtr<CefBrowser> browser_;
  CefRefPtr<CefMediaAccessCallback> asked_;
  std::string start_url_;
  std::string start_referer_;

  IMPLEMENT_REFCOUNTING(Page);
};

class Copied : public CefV8Handler {
 public:
  bool Execute(const CefString&, CefRefPtr<CefV8Value>, const CefV8ValueList& arguments, CefRefPtr<CefV8Value>&, CefString&) override {
    if (arguments.size() != 1 || !arguments[0]->IsString()) return false;
    auto message = CefProcessMessage::Create("copied");
    message->GetArgumentList()->SetString(0, arguments[0]->GetStringValue());
    CefV8Context::GetCurrentContext()->GetFrame()->SendProcessMessage(PID_BROWSER, message);
    return true;
  }

 private:
  IMPLEMENT_REFCOUNTING(Copied);
};

constexpr char kTellCopies[] = R"((tell) => {
  const clipboard = navigator.clipboard;
  if (!clipboard) return;
  const writeText = clipboard.writeText.bind(clipboard);
  const write = clipboard.write.bind(clipboard);
  clipboard.writeText = async (text) => {
    await writeText(text);
    tell(String(text));
  };
  clipboard.write = async (items) => {
    await write(items);
    for (const item of items) {
      if (item.types.includes('text/plain')) tell(await (await item.getType('text/plain')).text());
    }
  };
})";

constexpr char kRefusePasskeys[] = R"((() => {
  const credentials = navigator.credentials;
  if (!credentials) return;
  for (const name of ['get', 'create']) {
    const ask = credentials[name].bind(credentials);
    credentials[name] = (wanted) => wanted?.publicKey
        ? Promise.reject(new DOMException('Passkeys are not available here.', 'NotAllowedError'))
        : ask(wanted);
  }
})())";

class App : public CefApp, public CefRenderProcessHandler, public CefBrowserProcessHandler {
 public:
  void OnBeforeCommandLineProcessing(const CefString& process, CefRefPtr<CefCommandLine> line) override {
    if (!process.empty()) return;
    line->AppendSwitchWithValue("ozone-platform", "headless");
    line->AppendSwitchWithValue("autoplay-policy", "document-user-activation-required");
    line->AppendSwitchWithValue("password-store", "basic");
    if (visual) {
      line->AppendSwitchWithValue("host-resolver-rules", "MAP * ~NOTFOUND");
      line->AppendSwitchWithValue("force-webrtc-ip-handling-policy", "disable_non_proxied_udp");
      line->AppendSwitchWithValue("js-flags", "--max-old-space-size=256");
      line->AppendSwitch("disable-gpu");
      line->AppendSwitch("disable-background-networking");
      line->AppendSwitch("disable-extensions");
    }
    line->AppendSwitchWithValue("disable-blink-features", "WebAuth");
  }

  CefRefPtr<CefBrowserProcessHandler> GetBrowserProcessHandler() override { return this; }

  bool OnAlreadyRunningAppRelaunch(CefRefPtr<CefCommandLine>, const CefString&) override { return true; }

  CefRefPtr<CefRenderProcessHandler> GetRenderProcessHandler() override { return this; }

  void OnBrowserCreated(CefRefPtr<CefBrowser>, Values extra) override {
    visual = extra && extra->GetBool("visual");
  }

  bool OnProcessMessageReceived(CefRefPtr<CefBrowser>, CefRefPtr<CefFrame> frame, CefProcessId,
                                CefRefPtr<CefProcessMessage> message) override {
    if (visual) {
      if (message->GetName() != "ping") return false;
      auto reply = CefProcessMessage::Create("alive");
      auto context = frame->GetV8Context();
      if (context && context->Enter()) {
        CefRefPtr<CefV8Value> read;
        CefRefPtr<CefV8Exception> error;
        const char* measure = R"(((top, limit) => {
          const page = document.scrollingElement;
          if (!page || document.readyState === 'loading') return;
          if (top !== undefined) page.scrollTo({top, behavior: 'instant'});
          const scroll = [page.scrollTop, page.scrollHeight - page.clientHeight];
          if (!limit || !document.body) return scroll;
          const key = Symbol.for('canvelis.firstLayout');
          if (!window[key]) {
            const state = window[key] = {until: performance.now() + 1000};
            const body = document.body;
            const px = value => parseFloat(value) || 0;
            const bounds = () => {
              const box = body.getBoundingClientRect();
              const css = getComputedStyle(body);
              const bottom = Math.max(box.bottom, box.top + body.scrollHeight) + px(css.marginBottom);
              return [Math.ceil(box.right + px(css.marginRight)), Math.ceil(bottom)];
            };
            let last;
            const measure = () => {
              const next = bounds();
              if (!last || next[0] !== last[0] || next[1] !== last[1]) {
                last = next;
                tick();
                return;
              }
              if (Math.abs(next[0] - innerWidth) > 1 || Math.abs(next[1] - innerHeight) > 1) {
                fit();
                return;
              }
              const near = (element, name, side) => Math.abs(parseFloat(element.getAttribute(name)) - side) <= 1;
              const sizedToView = [...document.querySelectorAll('canvas, svg')].some(element =>
                near(element, 'width', innerWidth) && near(element, 'height', innerHeight));
              if (sizedToView || parent !== parent.parent) {
                state.size = [0, 0];
                return;
              }
              const height = innerHeight;
              const resized = () => {
                if (innerHeight === height) return;
                removeEventListener('resize', resized);
                requestAnimationFrame(() => requestAnimationFrame(() => {
                  if (state.size) return;
                  if (Math.abs(bounds()[1] - next[1]) > 1) state.size = [0, 0];
                  else fit();
                }));
              };
              addEventListener('resize', resized);
              state.checkingHeight = true;
            };
            const fit = () => {
              const root = document.documentElement;
              const original = root.getAttribute('style');
              try {
                root.style.setProperty('width', 'max-content', 'important');
                const width = Math.min(limit, Math.max(340, bounds()[0]));
                root.style.setProperty('width', width + 'px', 'important');
                state.size = [width, bounds()[1]];
              } finally {
                if (original === null) root.removeAttribute('style');
                else root.setAttribute('style', original);
              }
            };
            const tick = () => {
              if (performance.now() <= state.until) requestAnimationFrame(measure);
            };
            document.fonts.ready.then(tick);
          }
          const state = window[key];
          if (state.checkingHeight && !state.size && performance.now() > state.until) state.size = [0, 0];
          return state.size ? scroll.concat(state.size) : state.checkingHeight ? scroll.concat(limit) : scroll;
        }))";
        if (context->Eval(measure, CefString(), 0, read, error) && read->IsFunction()) {
          CefV8ValueList args;
          auto request = message->GetArgumentList();
          if (request->GetSize() == 1) args.push_back(CefV8Value::CreateDouble(request->GetDouble(0)));
          if (request->GetSize() == 2) {
            args.push_back(CefV8Value::CreateUndefined());
            args.push_back(CefV8Value::CreateDouble(request->GetDouble(1)));
          }
          auto result = read->ExecuteFunction(nullptr, args);
          if (result && result->IsArray()) {
            for (int i = 0; i < std::min(4, result->GetArrayLength()); ++i) {
              auto value = result->GetValue(i);
              if (!value || !(value->IsInt() || value->IsDouble()) || !std::isfinite(value->GetDoubleValue())) break;
              reply->GetArgumentList()->SetDouble(i, std::clamp(value->GetDoubleValue(), 0.0, 33554432.0));
            }
          }
        }
        context->Exit();
      }
      frame->SendProcessMessage(PID_BROWSER, reply);
      return true;
    }
    if (message->GetName() != "style") return false;
    auto args = message->GetArgumentList();
    auto context = frame->GetV8Context();
    if (context && context->Enter()) {
      CefRefPtr<CefV8Value> install;
      CefRefPtr<CefV8Exception> error;
      if (context->Eval(kInstallRules, CefString(), 0, install, error) && install->IsFunction()) {
        install->ExecuteFunction(nullptr, {CefV8Value::CreateString(args->GetString(0))});
      }
      context->Exit();
    }
    if (frame->IsMain()) {
      auto reply = CefProcessMessage::Create("styled");
      reply->GetArgumentList()->SetInt(0, args->GetInt(1));
      frame->SendProcessMessage(PID_BROWSER, reply);
    }
    return true;
  }

  void OnUncaughtException(CefRefPtr<CefBrowser>, CefRefPtr<CefFrame> frame, CefRefPtr<CefV8Context>,
                           CefRefPtr<CefV8Exception> exception, CefRefPtr<CefV8StackTrace>) override {
    if (!visual || frame->IsMain() || std::exchange(reported_, true)) return;
    auto message = CefProcessMessage::Create("error");
    message->GetArgumentList()->SetString(0, exception->GetMessage());
    frame->SendProcessMessage(PID_BROWSER, message);
  }

  void OnContextCreated(CefRefPtr<CefBrowser>, CefRefPtr<CefFrame>, CefRefPtr<CefV8Context> context) override {
    if (visual) return;
    CefRefPtr<CefV8Value> wrap;
    CefRefPtr<CefV8Exception> error;
    context->Eval(kRefusePasskeys, CefString(), 0, wrap, error);
    if (!context->Eval(kTellCopies, CefString(), 0, wrap, error) || !wrap->IsFunction()) return;
    wrap->ExecuteFunction(nullptr, {CefV8Value::CreateFunction("tell", new Copied)});
  }

 private:
  bool reported_ = false;
  IMPLEMENT_REFCOUNTING(App);
};

std::map<int, CefRefPtr<Page>>& Pages() {
  static std::map<int, CefRefPtr<Page>> pages;
  return pages;
}

void Handle(std::string line) {
  CEF_REQUIRE_UI_THREAD();
  auto value = CefParseJSON(line, JSON_PARSER_RFC);
  if (!value || value->GetType() != VTYPE_DICTIONARY) return;
  auto with = value->GetDictionary();
  const std::string what = with->GetString("do");
  const int id = with->GetInt("id");
  if (what != "open") {
    const auto page = Pages().find(id);
    if (page == Pages().end()) return;
    auto target = page->second;
    if (what == "close") Pages().erase(page);
    target->Do(what, with);
    return;
  }
  const std::string url = with->GetString("url");
  if (!IsWebAddress(url) || (visual && (!Pages().empty() || !url.starts_with("data:text/html")))) return;
  const std::string referer = with->GetString("referer");
  const double scale = with->GetType("scale") == VTYPE_INT ? with->GetInt("scale") : with->GetDouble("scale");
  const bool with_referer = !visual && IsHttpAddress(referer);
  CefRefPtr<Page> page = with_referer
      ? new Page(id, with->GetInt("width"), with->GetInt("height"), scale, url, referer)
      : new Page(id, with->GetInt("width"), with->GetInt("height"), scale);
  page->sign_in = !visual && with->GetBool("signIn");
  page->selection_action = !visual && !page->sign_in && with->GetBool("selectionAction");
  Pages()[id] = page;
  CefWindowInfo window;
  window.SetAsWindowless(0);
  CefBrowserSettings settings;
  settings.windowless_frame_rate = 60;
  settings.background_color = 0xFFFFFFFF;
  Values extra;
  if (visual) {
    extra = CefDictionaryValue::Create();
    extra->SetBool("visual", true);
    settings.javascript_access_clipboard = STATE_DISABLED;
    settings.javascript_dom_paste = STATE_DISABLED;
    settings.local_storage = STATE_DISABLED;
  }
  CefBrowserHost::CreateBrowser(window, page, with_referer ? "" : url, settings, extra, nullptr);
}

void ReadCommands() {
  std::string line;
  while (std::getline(std::cin, line)) {
    if (line.find(R"("blocking")") != std::string::npos) {
      auto value = CefParseJSON(line, JSON_PARSER_RFC);
      if (value && value->GetType() == VTYPE_DICTIONARY && value->GetDictionary()->GetString("do") == "blocking") {
        auto next = LoadBlocking(value->GetDictionary());
        CefPostTask(TID_UI, base::BindOnce([](std::shared_ptr<Blocking> next) {
          auto old = blocking.exchange(next);
          if (!old || !next || old->mask != next->mask) return;
          for (const auto& [id, page] : Pages()) page->ReloadIfShieldChanged(*old, *next);
        }, next));
        continue;
      }
    }
    CefPostTask(TID_UI, base::BindOnce(&Handle, line));
  }
}

void CloseAll() {
  for (const auto& [id, page] : std::exchange(Pages(), {})) page->Do("close", nullptr);
}

bool CanSandbox() {
  const pid_t child = fork();
  if (child == 0) _exit(unshare(CLONE_NEWUSER | CLONE_NEWPID | CLONE_NEWNET) == 0 ? 0 : 1);
  int status = 1;
  return child > 0 && waitpid(child, &status, 0) == child && WIFEXITED(status) && WEXITSTATUS(status) == 0;
}

}

NO_STACK_PROTECTOR int main(int argc, char* argv[]) {
  CefMainArgs args(argc, argv);
  CefRefPtr<App> app = new App;
  const int child = CefExecuteProcess(args, app, nullptr);
  if (child >= 0) return child;
  visual = argc == 4 && std::string(argv[3]) == "--visual";
  if (argc != 3 && !visual) return 2;
  if (!CanSandbox() || (visual && !IsolateVisual())) {
    std::puts("{\"event\":\"unsafe\",\"id\":0}");
    return 3;
  }
  CefSettings settings;
  if (visual) settings.uncaught_exception_stack_size = 1;
  settings.windowless_rendering_enabled = true;
  settings.multi_threaded_message_loop = true;
  settings.persist_session_cookies = !visual;
  settings.log_severity = LOGSEVERITY_ERROR;
  settings.command_line_args_disabled = true;
  CefString(&settings.root_cache_path) = visual ? getenv("RUNTIME_DIRECTORY") : argv[1];
  if (!visual) CefString(&settings.cache_path) = std::string(argv[1]) + "/Default";
  CefString(&settings.accept_language_list) = argv[2];
  CefString(&settings.log_file) = "/dev/null";
  if (!CefInitialize(args, settings, app, nullptr)) return CefGetExitCode();
  Say("ready", 0);
  ReadCommands();
  if (visual) _exit(0);
  CefPostTask(TID_UI, base::BindOnce(&CloseAll));
  {
    std::unique_lock<std::mutex> hold(open_lock);
    none_open.wait_for(hold, std::chrono::seconds(3), [] { return open_pages == 0; });
  }
  CefShutdown();
  return 0;
}
