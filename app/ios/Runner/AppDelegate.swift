import AVFoundation
import Flutter
import UIKit
import webview_flutter_wkwebview

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  private var speech: Speech?

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "InkLayer") {
      InkLayer.register(with: registrar)
    }
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "VelloTexturePlugin") {
      VelloTexturePlugin.register(with: registrar)
    }
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "Recorder") {
      FlutterMethodChannel(name: "canvelis/microphone", binaryMessenger: registrar.messenger())
        .setMethodCallHandler { call, result in
          guard call.method == "request" else {
            result(FlutterMethodNotImplemented)
            return
          }
          AVCaptureDevice.requestAccess(for: .audio) { allowed in
            DispatchQueue.main.async { result(allowed) }
          }
        }
      let recorder = FlutterMethodChannel(name: "canvelis/recorder", binaryMessenger: registrar.messenger())
      NotificationCenter.default.addObserver(
        forName: AVAudioSession.interruptionNotification, object: nil, queue: .main
      ) { notification in
        if let type = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
           type == AVAudioSession.InterruptionType.began.rawValue {
          recorder.invokeMethod("stop", arguments: nil)
        }
      }
    }
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "Speech") {
      speech = Speech(messenger: registrar.messenger())
    }
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "OpenUrl") {
      FlutterMethodChannel(name: "canvelis/updates", binaryMessenger: registrar.messenger())
        .setMethodCallHandler { call, result in
          if call.method == "websiteDirectory" {
            result(FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?.path)
            return
          }
          guard call.method == "openUrl" else {
            result(FlutterMethodNotImplemented)
            return
          }
          guard let address = call.arguments as? String, let url = URL(string: address),
                let scheme = url.scheme, ["http", "https", "mailto"].contains(scheme) else {
            result(false)
            return
          }
          UIApplication.shared.open(url, options: [:]) { opened in result(opened) }
        }
    }
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "ThemeExport") {
      FlutterMethodChannel(name: "canvelis/export", binaryMessenger: registrar.messenger())
        .setMethodCallHandler { call, result in
          guard call.method == "exportTheme", let bytes = call.arguments as? FlutterStandardTypedData else {
            result(FlutterMethodNotImplemented)
            return
          }
          let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
          guard var presenter = scenes.flatMap({ $0.windows }).first(where: { $0.isKeyWindow })?.rootViewController else {
            result(FlutterError(code: "window", message: "No active window", details: nil))
            return
          }
          while let next = presenter.presentedViewController { presenter = next }
          let file = FileManager.default.temporaryDirectory.appendingPathComponent("Canvelis theme.json")
          do {
            try bytes.data.write(to: file, options: .atomic)
            let picker: UIDocumentPickerViewController
            if #available(iOS 14.0, *) {
              picker = UIDocumentPickerViewController(forExporting: [file], asCopy: true)
            } else {
              picker = UIDocumentPickerViewController(url: file, in: .exportToService)
            }
            presenter.present(picker, animated: true) { result(nil) }
          } catch {
            result(FlutterError(code: "write", message: error.localizedDescription, details: nil))
          }
        }
    }
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "WebPicture") {
      FlutterMethodChannel(name: "canvelis/web_page", binaryMessenger: registrar.messenger())
        .setMethodCallHandler { call, result in
          let options = call.arguments as? [String: Any]
          guard let id = ((options?["id"] ?? call.arguments) as? NSNumber)?.int64Value,
                let page = FWFWebViewFlutterWKWebViewExternalAPI.webView(forIdentifier: id, withPluginRegistrar: registrar) else {
            result(nil)
            return
          }
          if call.method == "configureBlocking", let options = options {
            WebBlocking.configure(page, options, result)
            return
          }
          guard call.method == "take" else {
            if #available(iOS 15.0, *) {
              page.setAllMediaPlaybackSuspended(call.method == "rest") { result(nil) }
            } else {
              result(nil)
            }
            return
          }
          page.takeSnapshot(with: nil) { image, _ in
            result(image?.pngData().map { FlutterStandardTypedData(bytes: $0) })
          }
        }
    }
  }
}
