import AVFoundation
import Cocoa
import FlutterMacOS
import webview_flutter_wkwebview

class MainFlutterWindow: NSWindow {
  private var cursorChannel: FlutterMethodChannel?
  private var velloTextureChannel: VelloTextureChannel?
  private var speech: Speech?
  private var activeCustomCursor: NSCursor?

  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    let windowFrame = self.frame
    self.contentViewController = flutterViewController
    self.setFrame(windowFrame, display: true)

    RegisterGeneratedPlugins(registry: flutterViewController)

    let channel = FlutterMethodChannel(
      name: "canvelis/cursor",
      binaryMessenger: flutterViewController.engine.binaryMessenger
    )
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self = self else {
        result(false)
        return
      }
      switch call.method {
      case "resetCursor":
        self.activeCustomCursor = nil
        NSCursor.arrow.set()
        result(nil)
      case "setImageCursor":
        result(self.applyImageCursor(args: call.arguments))
      default:
        result(FlutterMethodNotImplemented)
      }
    }
    self.cursorChannel = channel
    self.velloTextureChannel = VelloTextureChannel(engine: flutterViewController.engine)
    self.speech = Speech(messenger: flutterViewController.engine.binaryMessenger)
    let messenger = flutterViewController.engine.binaryMessenger
    FlutterMethodChannel(name: "canvelis/microphone", binaryMessenger: messenger)
      .setMethodCallHandler { call, result in
        guard call.method == "request" else {
          result(FlutterMethodNotImplemented)
          return
        }
        AVCaptureDevice.requestAccess(for: .audio) { allowed in
          DispatchQueue.main.async { result(allowed) }
        }
      }
    let recorder = FlutterMethodChannel(name: "canvelis/recorder", binaryMessenger: messenger)
    NSWorkspace.shared.notificationCenter.addObserver(
      forName: NSWorkspace.willSleepNotification, object: nil, queue: .main
    ) { _ in recorder.invokeMethod("stop", arguments: nil) }
    DistributedNotificationCenter.default().addObserver(
      forName: Notification.Name("com.apple.screenIsLocked"), object: nil, queue: .main
    ) { _ in recorder.invokeMethod("stop", arguments: nil) }
    FlutterMethodChannel(
      name: "canvelis/web_page",
      binaryMessenger: flutterViewController.engine.binaryMessenger
    ).setMethodCallHandler { [weak flutterViewController] call, result in
      let options = call.arguments as? [String: Any]
      guard let id = ((options?["id"] ?? call.arguments) as? NSNumber)?.int64Value,
            let registry = flutterViewController,
            let page = FWFWebViewFlutterWKWebViewExternalAPI.webView(forIdentifier: id, withPluginRegistry: registry) else {
        result(nil)
        return
      }
      if call.method == "configureBlocking", let options = options {
        WebBlocking.configure(page, options, result)
        return
      }
      guard call.method == "take" else {
        if #available(macOS 12.0, *) {
          page.setAllMediaPlaybackSuspended(call.method == "rest") { result(nil) }
        } else {
          result(nil)
        }
        return
      }
      page.takeSnapshot(with: nil) { image, _ in
        let png = image?.tiffRepresentation
          .flatMap { NSBitmapImageRep(data: $0) }?
          .representation(using: .png, properties: [:])
        result(png.map { FlutterStandardTypedData(bytes: $0) })
      }
    }

    super.awakeFromNib()
  }

  private func applyImageCursor(args: Any?) -> Bool {
    guard let map = args as? [String: Any],
          let bytes = map["bytes"] as? FlutterStandardTypedData,
          let width = (map["width"] as? NSNumber)?.intValue,
          let height = (map["height"] as? NSNumber)?.intValue,
          let hotX = (map["hotX"] as? NSNumber)?.doubleValue,
          let hotY = (map["hotY"] as? NSNumber)?.doubleValue,
          let scale = (map["scale"] as? NSNumber)?.doubleValue else {
      return false
    }
    guard width >= 1, width <= 256, height >= 1, height <= 256,
          bytes.data.count == width * height * 4,
          hotX.isFinite, hotY.isFinite,
          scale.isFinite, scale >= 1.0, scale <= 8.0 else {
      return false
    }
    guard let rep = NSBitmapImageRep(
      bitmapDataPlanes: nil,
      pixelsWide: width,
      pixelsHigh: height,
      bitsPerSample: 8,
      samplesPerPixel: 4,
      hasAlpha: true,
      isPlanar: false,
      colorSpaceName: .deviceRGB,
      bitmapFormat: [],
      bytesPerRow: width * 4,
      bitsPerPixel: 32
    ), let dest = rep.bitmapData else {
      return false
    }

    bytes.data.withUnsafeBytes { rawSrc in
      guard let src = rawSrc.bindMemory(to: UInt8.self).baseAddress else {
        return
      }
      let pixelCount = width * height
      for i in 0..<pixelCount {
        let off = i * 4
        let a = Int(src[off + 3])
        dest[off + 0] = UInt8((Int(src[off + 0]) * a + 127) / 255)
        dest[off + 1] = UInt8((Int(src[off + 1]) * a + 127) / 255)
        dest[off + 2] = UInt8((Int(src[off + 2]) * a + 127) / 255)
        dest[off + 3] = UInt8(a)
      }
    }

    let logicalSize = NSSize(width: Double(width) / scale, height: Double(height) / scale)
    rep.size = logicalSize
    let image = NSImage(size: logicalSize)
    image.addRepresentation(rep)

    let clampedHot = NSPoint(
      x: min(max(hotX, 0.0), logicalSize.width),
      y: min(max(hotY, 0.0), logicalSize.height)
    )
    let cursor = NSCursor(image: image, hotSpot: clampedHot)
    self.activeCustomCursor = cursor
    cursor.set()
    return true
  }
}
