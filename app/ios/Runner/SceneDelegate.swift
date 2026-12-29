import Flutter
import UIKit

class SceneDelegate: FlutterSceneDelegate {

}

final class CanvasViewController: FlutterViewController {
  private var focusMode = false

  override var prefersStatusBarHidden: Bool {
    focusMode || super.prefersStatusBarHidden
  }

  override func viewDidLoad() {
    super.viewDidLoad()
    FlutterMethodChannel(name: "canvelis/status_bar", binaryMessenger: binaryMessenger)
      .setMethodCallHandler { [weak self] call, result in
        guard call.method == "setFocusMode", let enabled = call.arguments as? Bool else {
          result(FlutterMethodNotImplemented)
          return
        }
        self?.focusMode = enabled
        self?.setNeedsStatusBarAppearanceUpdate()
        result(nil)
      }
  }
}
