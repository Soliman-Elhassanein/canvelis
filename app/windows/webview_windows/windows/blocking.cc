#include "webview_host.h"
#include "util/string_converter.h"

#include <bit>
#include <urlmon.h>
#include <wil/resource.h>
#include <wrl.h>

namespace {
using Check = bool (*)(unsigned char, const char*, const char*, const char*, const char*, const char*);
using Script = void (*)(unsigned char, void (*)(const char*, size_t, void*), void*);

std::string Header(ICoreWebView2HttpRequestHeaders* headers, LPCWSTR name) {
  wil::unique_cotaskmem_string value;
  if (!headers || FAILED(headers->GetHeader(name, &value)) || !value) return {};
  return util::Utf8FromUtf16(value.get());
}

const char* Kind(COREWEBVIEW2_WEB_RESOURCE_CONTEXT context) {
  switch (context) {
    case COREWEBVIEW2_WEB_RESOURCE_CONTEXT_DOCUMENT: return "subdocument";
    case COREWEBVIEW2_WEB_RESOURCE_CONTEXT_STYLESHEET: return "stylesheet";
    case COREWEBVIEW2_WEB_RESOURCE_CONTEXT_SCRIPT: return "script";
    case COREWEBVIEW2_WEB_RESOURCE_CONTEXT_IMAGE: return "image";
    case COREWEBVIEW2_WEB_RESOURCE_CONTEXT_FONT: return "font";
    case COREWEBVIEW2_WEB_RESOURCE_CONTEXT_MEDIA: return "media";
    case COREWEBVIEW2_WEB_RESOURCE_CONTEXT_XML_HTTP_REQUEST:
    case COREWEBVIEW2_WEB_RESOURCE_CONTEXT_FETCH: return "xmlhttprequest";
    case COREWEBVIEW2_WEB_RESOURCE_CONTEXT_PING: return "ping";
    case COREWEBVIEW2_WEB_RESOURCE_CONTEXT_WEBSOCKET: return "websocket";
    default: return "other";
  }
}
}

void Webview::RemoveBlocking() {
  if (!filtering_) return;
  webview_->remove_WebResourceRequested(request_token_);
  webview_->RemoveWebResourceRequestedFilter(L"*", COREWEBVIEW2_WEB_RESOURCE_CONTEXT_ALL);
  filtering_ = false;
}

bool Webview::ConfigureBlocking(unsigned char mask, std::set<std::string> paused, std::string& script) {
  RemoveBlocking();
  if (!mask) return true;
  static const auto library = LoadLibraryExW(L"canvelis_core.dll", nullptr, LOAD_LIBRARY_SEARCH_APPLICATION_DIR);
  if (!library) return false;
  if (mask & 5) {
    auto style = std::bit_cast<Script>(GetProcAddress(library, "web_blocking_script"));
    if (!style) return false;
    style(mask, [](const char* data, size_t size, void* output) {
      static_cast<std::string*>(output)->assign(data, size);
    }, &script);
  }
  if (!(mask & 3)) return true;
  auto check = std::bit_cast<Check>(GetProcAddress(library, "web_blocking_check"));
  if (!check) return false;
  auto handler = Microsoft::WRL::Callback<ICoreWebView2WebResourceRequestedEventHandler>(
      [mask, paused = std::move(paused), check, environment = host_->environment()](
          ICoreWebView2* view, ICoreWebView2WebResourceRequestedEventArgs* args) -> HRESULT {
        wil::com_ptr<ICoreWebView2WebResourceRequest> request;
        wil::unique_cotaskmem_string url, method, top;
        COREWEBVIEW2_WEB_RESOURCE_CONTEXT context;
        if (FAILED(args->get_Request(request.put())) || FAILED(args->get_ResourceContext(&context)) ||
            FAILED(request->get_Uri(&url)) || FAILED(request->get_Method(&method)) ||
            FAILED(view->get_Source(&top)) || !top || !url || !method) return S_OK;
        wil::com_ptr<ICoreWebView2HttpRequestHeaders> headers;
        request->get_Headers(headers.put());
        if (context == COREWEBVIEW2_WEB_RESOURCE_CONTEXT_DOCUMENT) {
          const auto dest = Header(headers.get(), L"Sec-Fetch-Dest");
          if (dest != "iframe" && dest != "frame") return S_OK;
        }
        wil::com_ptr<IUri> uri;
        wil::unique_bstr host;
        if (!paused.empty() && SUCCEEDED(CreateUri(top.get(), 0, 0, uri.put())) &&
            SUCCEEDED(uri->GetHost(&host)) && host && paused.contains(util::Utf8FromUtf16(host.get()))) return S_OK;
        auto source = Header(headers.get(), L"Referer");
        auto page = util::Utf8FromUtf16(top.get());
        if (source.empty()) source = page;
        if (!check(mask, util::Utf8FromUtf16(url.get()).c_str(), source.c_str(), page.c_str(),
                   Kind(context), util::Utf8FromUtf16(method.get()).c_str())) return S_OK;
        wil::com_ptr<ICoreWebView2WebResourceResponse> response;
        if (FAILED(environment->CreateWebResourceResponse(nullptr, 204, L"No Content",
                                                         L"Content-Length: 0", response.put()))) return S_OK;
        return args->put_Response(response.get());
      });
  if (FAILED(webview_->AddWebResourceRequestedFilter(L"*", COREWEBVIEW2_WEB_RESOURCE_CONTEXT_ALL))) return false;
  filtering_ = SUCCEEDED(webview_->add_WebResourceRequested(handler.Get(), &request_token_));
  if (!filtering_) webview_->RemoveWebResourceRequestedFilter(L"*", COREWEBVIEW2_WEB_RESOURCE_CONTEXT_ALL);
  return filtering_;
}
