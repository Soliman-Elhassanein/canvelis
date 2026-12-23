#include "speech.h"

#include <flutter/standard_method_codec.h>

#include <cwchar>
#include <utility>
#include <variant>

using Microsoft::WRL::ComPtr;

namespace {

std::wstring Wide(const std::string& text) {
  const int length = static_cast<int>(text.size());
  const int size = ::MultiByteToWideChar(CP_UTF8, 0, text.data(), length, nullptr, 0);
  std::wstring wide(static_cast<size_t>(size), L'\0');
  ::MultiByteToWideChar(CP_UTF8, 0, text.data(), length, wide.data(), size);
  return wide;
}

template <typename T>
const T* Find(const flutter::EncodableMap& map, const char* key) {
  const auto it = map.find(flutter::EncodableValue(key));
  return it == map.end() ? nullptr : std::get_if<T>(&it->second);
}

}  // namespace

Speech::Speech(flutter::BinaryMessenger* messenger, HWND window)
    : channel_(messenger, "canvelis/speech",
               &flutter::StandardMethodCodec::GetInstance()),
      window_(window) {
  channel_.SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                 result) {
        if (call.method_name() == "speak") {
          const auto* map =
              std::get_if<flutter::EncodableMap>(call.arguments());
          result->Success(
              flutter::EncodableValue(map != nullptr && Speak(*map)));
        } else if (call.method_name() == "stop") {
          Stop();
          result->Success();
        } else {
          result->NotImplemented();
        }
      });
}

Speech::~Speech() {
  channel_.SetMethodCallHandler(nullptr);
  if (voice_) {
    Stop();
    voice_->SetNotifySink(nullptr);
  }
}

bool Speech::Open() {
  if (voice_) {
    return true;
  }
  ComPtr<ISpVoice> voice;
  if (FAILED(::CoCreateInstance(__uuidof(SpVoice), nullptr, CLSCTX_ALL,
                                IID_PPV_ARGS(&voice)))) {
    return false;
  }
  const ULONGLONG ended = SPFEI(SPEI_END_INPUT_STREAM);
  if (FAILED(voice->SetNotifyWindowMessage(window_, kSpeechMessage, 0, 0)) ||
      FAILED(voice->SetInterest(ended, ended))) {
    return false;
  }
  voice_ = voice;
  return true;
}

bool Speech::ChooseVoice(const std::string& language) {
  const LCID locale = ::LocaleNameToLCID(Wide(language).c_str(), 0);
  if (locale == 0) {
    return false;
  }
  wchar_t wanted[32];
  ::swprintf_s(wanted, L"Language=%x", static_cast<unsigned>(LANGIDFROMLCID(locale)));
  ComPtr<ISpObjectTokenCategory> voices;
  ComPtr<IEnumSpObjectTokens> found;
  ComPtr<ISpObjectToken> token;
  return SUCCEEDED(::CoCreateInstance(__uuidof(SpObjectTokenCategory), nullptr,
                                      CLSCTX_ALL, IID_PPV_ARGS(&voices))) &&
         SUCCEEDED(voices->SetId(SPCAT_VOICES, FALSE)) &&
         SUCCEEDED(voices->EnumTokens(wanted, nullptr, &found)) &&
         found->Next(1, &token, nullptr) == S_OK &&
         SUCCEEDED(voice_->SetVoice(token.Get()));
}

bool Speech::Speak(const flutter::EncodableMap& call) {
  const auto* id = Find<int32_t>(call, "id");
  const auto* text = Find<std::string>(call, "text");
  const auto* language = Find<std::string>(call, "language");
  if (id == nullptr || text == nullptr || !Open()) {
    return false;
  }
  if (language != nullptr ? !ChooseVoice(*language)
                          : FAILED(voice_->SetVoice(nullptr))) {
    return false;
  }
  id_ = *id;
  return SUCCEEDED(voice_->Speak(
      Wide(*text).c_str(), SPF_ASYNC | SPF_PURGEBEFORESPEAK | SPF_IS_NOT_XML,
      &stream_));
}

void Speech::Stop() {
  stream_ = 0;
  if (voice_) {
    voice_->Speak(nullptr, SPF_ASYNC | SPF_PURGEBEFORESPEAK, nullptr);
  }
}

void Speech::HandleEvents() {
  SPEVENT event = {};
  ULONG fetched = 0;
  while (voice_ && voice_->GetEvents(1, &event, &fetched) == S_OK &&
         fetched == 1) {
    if (event.eEventId != SPEI_END_INPUT_STREAM || stream_ == 0 ||
        event.ulStreamNum != stream_) {
      continue;
    }
    stream_ = 0;
    channel_.InvokeMethod(
        "ended",
        std::make_unique<flutter::EncodableValue>(flutter::EncodableList{
            flutter::EncodableValue(id_), flutter::EncodableValue(true)}));
  }
}
