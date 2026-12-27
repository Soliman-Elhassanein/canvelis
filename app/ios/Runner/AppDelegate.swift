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
