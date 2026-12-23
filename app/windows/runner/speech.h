#ifndef RUNNER_SPEECH_H_
#define RUNNER_SPEECH_H_

#include <flutter/binary_messenger.h>
#include <flutter/encodable_value.h>
#include <flutter/method_channel.h>

#include <windows.h>

#include <sapi.h>
#include <wrl/client.h>

#include <cstdint>
#include <memory>
#include <string>

constexpr UINT kSpeechMessage = WM_APP + 71;

class Speech {
 public:
  Speech(flutter::BinaryMessenger* messenger, HWND window);
  ~Speech();

  Speech(const Speech&) = delete;
  Speech& operator=(const Speech&) = delete;

  void HandleEvents();

 private:
  bool Open();
  bool Speak(const flutter::EncodableMap& call);
  bool ChooseVoice(const std::string& language);
  void Stop();

  flutter::MethodChannel<flutter::EncodableValue> channel_;
  HWND window_;
  Microsoft::WRL::ComPtr<ISpVoice> voice_;
  int32_t id_ = 0;
  ULONG stream_ = 0;
};

#endif  // RUNNER_SPEECH_H_
