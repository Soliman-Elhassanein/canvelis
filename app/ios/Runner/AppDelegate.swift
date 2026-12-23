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
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "WebPicture") {
      FlutterMethodChannel(name: "canvelis/web_picture", binaryMessenger: registrar.messenger())
        .setMethodCallHandler { call, result in
          guard call.method == "take", let id = (call.arguments as? NSNumber)?.int64Value,
                let page = FWFWebViewFlutterWKWebViewExternalAPI.webView(forIdentifier: id, withPluginRegistrar: registrar) else {
            result(nil)
            return
          }
          page.takeSnapshot(with: nil) { image, _ in
            result(image?.pngData().map { FlutterStandardTypedData(bytes: $0) })
          }
        }
    }
  }
}
