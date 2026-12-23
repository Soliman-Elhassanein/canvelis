import AVFoundation

#if os(iOS)
import Flutter
#else
import FlutterMacOS
#endif

final class Speech: NSObject, AVSpeechSynthesizerDelegate {
  private let channel: FlutterMethodChannel
  private let synthesizer = AVSpeechSynthesizer()
  private var current: (utterance: AVSpeechUtterance, id: Int)?

  init(messenger: FlutterBinaryMessenger) {
    channel = FlutterMethodChannel(name: "canvelis/speech", binaryMessenger: messenger)
    super.init()
    synthesizer.delegate = self
    channel.setMethodCallHandler { [weak self] call, result in
      switch call.method {
      case "speak":
        result(self?.speak(call.arguments) ?? false)
      case "stop":
        self?.stop()
        result(nil)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }

  private func speak(_ arguments: Any?) -> Bool {
    guard let map = arguments as? [String: Any],
          let id = map["id"] as? Int,
          let text = map["text"] as? String else {
      return false
    }
    let utterance = AVSpeechUtterance(string: text)
    if let language = map["language"] as? String {
      guard let voice = AVSpeechSynthesisVoice(language: language) else { return false }
      utterance.voice = voice
    }
    stop()
    #if os(iOS)
    try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio, options: .duckOthers)
    #endif
    current = (utterance, id)
    synthesizer.speak(utterance)
    return true
  }

  private func stop() {
    current = nil
    synthesizer.stopSpeaking(at: .immediate)
  }

  func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
    DispatchQueue.main.async { [weak self] in
      guard let self = self, let current = self.current, current.utterance === utterance else { return }
      self.current = nil
      self.channel.invokeMethod("ended", arguments: [current.id, true] as [Any])
    }
  }
}
