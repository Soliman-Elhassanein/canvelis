import Darwin
import Flutter
import Metal
import QuartzCore
import UIKit
import UIKit.UIGestureRecognizerSubclass

final class InkLayer: NSObject, FlutterPlugin {
  private let channel: FlutterMethodChannel
  private var overlay: InkOverlay?
  private var prediction = false
  private var paletteBounds: [Double]?
  private var compactControls: [CGRect] = []
  private var pdfPages: [CGRect] = []

  private init(channel: FlutterMethodChannel) {
    self.channel = channel
  }

  static func register(with registrar: FlutterPluginRegistrar) {
    let channel = FlutterMethodChannel(name: "ink_layer", binaryMessenger: registrar.messenger())
    registrar.addMethodCallDelegate(InkLayer(channel: channel), channel: channel)
  }

  func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "setEnabled":
      guard let enabled = call.arguments as? Bool else {
        result(FlutterError(code: "bad_arguments", message: "Expected a bool", details: nil))
        return
      }
      if enabled && overlay == nil {
        let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
          .flatMap { $0.windows }
        guard let controller = windows.compactMap({ $0.rootViewController as? FlutterViewController }).first else {
          result(FlutterError(code: "unavailable", message: "Flutter view is not attached", details: nil))
          return
        }
        do {
          let view = try InkOverlay(frame: controller.view.bounds, channel: channel)
          view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
          controller.view.addSubview(view)
          view.paletteBounds = paletteBounds
          view.compactControls = compactControls
          view.pdfPages = pdfPages
          overlay = view
        } catch {
          result(FlutterError(code: "unavailable", message: error.localizedDescription, details: nil))
          return
        }
      }
      overlay?.prediction = prediction
      overlay?.setEnabled(enabled)
      result(nil)
    case "setPrediction":
      guard let enabled = call.arguments as? Bool else {
        result(FlutterError(code: "bad_arguments", message: "Expected a bool", details: nil))
        return
      }
      prediction = enabled
      overlay?.prediction = enabled
      result(nil)
    case "setPdfPages", "setCompactControls":
      let values = call.arguments as? [Double] ?? []
      let bounds = stride(from: 0, to: values.count - 3, by: 4).map { i in
        CGRect(x: values[i], y: values[i + 1], width: values[i + 2] - values[i], height: values[i + 3] - values[i + 1])
      }
      if call.method == "setPdfPages" {
        pdfPages = bounds
        overlay?.pdfPages = bounds
      } else {
        compactControls = bounds
        overlay?.compactControls = bounds
      }
      result(nil)
    case "setPaletteBounds":
      paletteBounds = call.arguments as? [Double]
      overlay?.paletteBounds = paletteBounds
      result(nil)
    case "clear":
      overlay?.clearFinished()
      result(nil)
    default:
      result(FlutterMethodNotImplemented)
    }
  }
}

private final class InkTouches: UIGestureRecognizer {
  var receive: ((Set<UITouch>, UIEvent, Int64) -> Void)?

  override func canPrevent(_ preventedGestureRecognizer: UIGestureRecognizer) -> Bool { false }
  override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool { false }

  override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
    receive?(touches, event, Int64(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1_000))
  }

  override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
    receive?(touches, event, Int64(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1_000))
  }

  override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
    receive?(touches, event, Int64(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1_000))
    finishIfNeeded(event)
  }

  override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
    receive?(touches, event, Int64(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1_000))
    finishIfNeeded(event)
  }

  private func finishIfNeeded(_ event: UIEvent) {
    if !(event.allTouches ?? []).contains(where: {
      $0.phase == .began || $0.phase == .moved || $0.phase == .stationary
    }) {
      state = .failed
    }
  }
}

private struct InkPoint {
  let position: CGPoint
  let pressure: CGFloat?
  var width: CGFloat { 3 * (pressure ?? 1) }
}

private final class InkOverlay: UIView {
  override class var layerClass: AnyClass { CAMetalLayer.self }
  private var metalLayer: CAMetalLayer { layer as! CAMetalLayer }
  private let device: MTLDevice
  private let queue: MTLCommandQueue
  private let pipeline: MTLRenderPipelineState
  private let channel: FlutterMethodChannel
  private let touches = InkTouches(target: nil, action: nil)
  private var displayLink: CADisplayLink?
  private var enabled = false
  private var activeTouch: UITouch?
  private var pointer = 0
  private var lastTime: TimeInterval = -1
  private var points: [InkPoint] = []
  private var finished: [[InkPoint]] = []
  private var predicted: [InkPoint] = []
  private var pending: [[String: Any]] = []
  private var inFlight: [Int: [[String: Any]]] = [:]
  private var nextBatch = 0

  var paletteBounds: [Double]?
  var compactControls: [CGRect] = []
  var pdfPages: [CGRect] = []

  var prediction = false {
    didSet {
      if !prediction && !predicted.isEmpty {
        predicted.removeAll(keepingCapacity: true)
        drawInk()
      }
    }
  }

  init(frame: CGRect, channel: FlutterMethodChannel) throws {
    guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else {
      throw NSError(domain: "ink_layer", code: 1,
        userInfo: [NSLocalizedDescriptionKey: "Metal is unavailable"])
    }
    let library = try device.makeLibrary(source: """
      #include <metal_stdlib>
      using namespace metal;
      vertex float4 ink_vertex(const device float2 *points [[buffer(0)]], uint id [[vertex_id]]) {
        return float4(points[id], 0, 1);
      }
      fragment float4 ink_fragment() { return float4(float3(32.0 / 255.0), 1); }
      """, options: nil)
    let descriptor = MTLRenderPipelineDescriptor()
    descriptor.vertexFunction = library.makeFunction(name: "ink_vertex")
    descriptor.fragmentFunction = library.makeFunction(name: "ink_fragment")
    descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
    self.device = device
    self.queue = queue
    self.pipeline = try device.makeRenderPipelineState(descriptor: descriptor)
    self.channel = channel
    super.init(frame: frame)
    isUserInteractionEnabled = false
    isOpaque = false
    isHidden = true
    metalLayer.device = device
    metalLayer.pixelFormat = .bgra8Unorm
    metalLayer.maximumDrawableCount = 2
    metalLayer.isOpaque = false
    metalLayer.presentsWithTransaction = false
    touches.cancelsTouchesInView = false
    touches.delaysTouchesBegan = false
    touches.delaysTouchesEnded = false
    touches.receive = { [weak self] touches, event, arrival in
      self?.receive(touches, event: event, arrival: arrival)
    }
    NotificationCenter.default.addObserver(self, selector: #selector(suspend),
      name: UIApplication.willResignActiveNotification, object: nil)
    NotificationCenter.default.addObserver(self, selector: #selector(resume),
      name: UIApplication.didBecomeActiveNotification, object: nil)
  }

  required init?(coder: NSCoder) { fatalError("Use init(frame:channel:)") }

  deinit {
    displayLink?.invalidate()
    NotificationCenter.default.removeObserver(self)
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    metalLayer.contentsScale = window?.screen.scale ?? contentScaleFactor
    metalLayer.drawableSize = CGSize(width: bounds.width * metalLayer.contentsScale,
      height: bounds.height * metalLayer.contentsScale)
    if enabled && !isHidden { drawInk() }
  }

  func setEnabled(_ value: Bool) {
    guard enabled != value else { return }
    enabled = value
    if value {
      superview?.addGestureRecognizer(touches)
      let link = CADisplayLink(target: self, selector: #selector(nextFrame))
      link.isPaused = true
      link.add(to: .main, forMode: .common)
      displayLink = link
      resume()
    } else {
      touches.view?.removeGestureRecognizer(touches)
      suspend()
      displayLink?.invalidate()
      displayLink = nil
    }
  }

  func clearFinished() {
    finished.removeAll(keepingCapacity: true)
    if activeTouch == nil { points.removeAll(keepingCapacity: true) }
    drawInk()
  }

  @objc private func suspend() {
    isHidden = true
    touches.isEnabled = false
    activeTouch = nil
    points.removeAll(keepingCapacity: true)
    finished.removeAll(keepingCapacity: true)
    predicted.removeAll(keepingCapacity: true)
    report(pending, presentedUs: nil)
    pending.removeAll(keepingCapacity: true)
    for batch in inFlight.values { report(batch, presentedUs: nil) }
    inFlight.removeAll(keepingCapacity: true)
    displayLink?.isPaused = true
  }

  @objc private func resume() {
    guard enabled && UIApplication.shared.applicationState == .active else { return }
    touches.isEnabled = true
    isHidden = false
    setNeedsLayout()
    drawInk()
  }

  private func point(_ touch: UITouch) -> InkPoint {
    let hasPressure = touch.type == .pencil || traitCollection.forceTouchCapability == .available
    let pressure: CGFloat? = hasPressure && touch.maximumPossibleForce > 0
      ? min(1, max(0, touch.force / touch.maximumPossibleForce)) : nil
    return InkPoint(position: touch.location(in: self), pressure: pressure)
  }

  private func receive(_ changed: Set<UITouch>, event: UIEvent, arrival: Int64) {
    guard enabled && !isHidden else { return }
    let live = (event.allTouches ?? []).filter {
      $0.phase == .began || $0.phase == .moved || $0.phase == .stationary
    }
    if live.filter({ $0.type == .direct }).count > 1 && activeTouch?.type != .pencil {
      if !points.isEmpty { finished.append(points) }
      points.removeAll(keepingCapacity: true)
      predicted.removeAll(keepingCapacity: true)
      activeTouch = nil
      drawInk()
      return
    }
    for touch in changed {
      if touch.phase == .began && activeTouch == nil {
        if touch.type != .direct && touch.type != .pencil {
          guard #available(iOS 13.4, *), touch.type == .indirectPointer else { continue }
        }
        if compactControls.contains(where: { $0.contains(touch.location(in: self)) }) { continue }
        if pdfPages.contains(where: { $0.contains(touch.location(in: self)) }) { continue }
        if let bounds = paletteBounds, bounds.count == 4 {
          let point = touch.location(in: self)
          let dx = max(0, abs((Double(point.x) - bounds[0]) / bounds[2]) - 0.7)
          let dy = max(0, abs((Double(point.y) - bounds[1]) / bounds[3]) - 0.7)
          if dx * dx + dy * dy <= 0.3 * 0.3 { continue }
        }
        activeTouch = touch
        pointer += 1
        lastTime = -1
        points.removeAll(keepingCapacity: true)
      }
      guard touch === activeTouch else { continue }
      predicted.removeAll(keepingCapacity: true)
      let samples = event.coalescedTouches(for: touch) ?? [touch]
      for (index, sample) in samples.enumerated() {
        let terminal = index == samples.count - 1 && (touch.phase == .ended || touch.phase == .cancelled)
        guard sample.timestamp > lastTime || terminal else { continue }
        let p = point(sample)
        let phase: String
        if touch.phase == .cancelled { phase = "cancel" }
        else if touch.phase == .ended && index == samples.count - 1 { phase = "up" }
        else if points.isEmpty { phase = "down" }
        else { phase = "move" }
        let pressure: Any
        if let force = p.pressure { pressure = Double(force) } else { pressure = NSNull() }
        pending.append(["pointer": pointer, "phase": phase,
          "x": Double(p.position.x), "y": Double(p.position.y),
          "pressure": pressure,
          "time_us": Int64(sample.timestamp * 1_000_000), "arrival_us": arrival])
        if touch.phase != .cancelled && sample.timestamp > lastTime { points.append(p) }
        lastTime = sample.timestamp
      }
      if touch.phase == .ended || touch.phase == .cancelled {
        finished.append(points)
        points.removeAll(keepingCapacity: true)
        activeTouch = nil
      } else if prediction {
        predicted = (event.predictedTouches(for: touch) ?? []).map(point)
      }
    }
    drawInk()
  }

  @objc private func nextFrame() {
    predicted.removeAll(keepingCapacity: true)
    drawInk()
  }

  private func drawInk() {
    guard enabled && !isHidden else { return }
    displayLink?.isPaused = false
    guard bounds.width > 0 && bounds.height > 0,
      metalLayer.drawableSize.width > 0 && metalLayer.drawableSize.height > 0,
      let drawable = metalLayer.nextDrawable(), let command = queue.makeCommandBuffer() else { return }
    var vertices: [SIMD2<Float>] = []
    func vertex(_ p: CGPoint) -> SIMD2<Float> {
      SIMD2(Float(p.x / bounds.width * 2 - 1), Float(1 - p.y / bounds.height * 2))
    }
    func segment(_ a: InkPoint, _ b: InkPoint) {
      let dx = b.position.x - a.position.x
      let dy = b.position.y - a.position.y
      let length = hypot(dx, dy)
      let nx = length > 0 ? -dy / length : 0
      let ny = length > 0 ? dx / length : 1
      let a0 = vertex(CGPoint(x: a.position.x - nx * a.width / 2, y: a.position.y - ny * a.width / 2))
      let a1 = vertex(CGPoint(x: a.position.x + nx * a.width / 2, y: a.position.y + ny * a.width / 2))
      let b0 = vertex(CGPoint(x: b.position.x - nx * b.width / 2, y: b.position.y - ny * b.width / 2))
      let b1 = vertex(CGPoint(x: b.position.x + nx * b.width / 2, y: b.position.y + ny * b.width / 2))
      vertices.append(contentsOf: [a0, a1, b0, a1, b1, b0])
    }
    for stroke in finished + [points + predicted] {
      if stroke.count == 1, let p = stroke.first {
        segment(InkPoint(position: CGPoint(x: p.position.x - p.width / 2, y: p.position.y), pressure: p.pressure),
          InkPoint(position: CGPoint(x: p.position.x + p.width / 2, y: p.position.y), pressure: p.pressure))
      }
      for (a, b) in zip(stroke, stroke.dropFirst()) { segment(a, b) }
    }
    let pass = MTLRenderPassDescriptor()
    pass.colorAttachments[0].texture = drawable.texture
    pass.colorAttachments[0].loadAction = .clear
    pass.colorAttachments[0].storeAction = .store
    pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0)
    let buffer = vertices.withUnsafeBufferPointer { values -> MTLBuffer? in
      guard let base = values.baseAddress, !values.isEmpty else { return nil }
      return device.makeBuffer(bytes: base, length: values.count * MemoryLayout<SIMD2<Float>>.stride,
        options: .storageModeShared)
    }
    guard vertices.isEmpty || buffer != nil,
      let encoder = command.makeRenderCommandEncoder(descriptor: pass) else { return }
    if let buffer = buffer {
      encoder.setRenderPipelineState(pipeline)
      encoder.setVertexBuffer(buffer, offset: 0, index: 0)
      encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: vertices.count)
    }
    encoder.endEncoding()
    let batch = pending
    pending.removeAll(keepingCapacity: true)
    if !batch.isEmpty {
      let id = nextBatch
      nextBatch += 1
      inFlight[id] = batch
      drawable.addPresentedHandler { [weak self] presented in
        let time = presented.presentedTime > 0 ? Int64(presented.presentedTime * 1_000_000) : nil
        DispatchQueue.main.async { self?.resolve(id, presentedUs: time) }
      }
      command.addCompletedHandler { [weak self] completed in
        if completed.status == .error {
          DispatchQueue.main.async { self?.resolve(id, presentedUs: nil) }
        }
      }
    }
    command.present(drawable)
    command.commit()
    displayLink?.isPaused = predicted.isEmpty
  }

  private func resolve(_ id: Int, presentedUs: Int64?) {
    guard let batch = inFlight.removeValue(forKey: id) else { return }
    report(batch, presentedUs: presentedUs)
  }

  private func report(_ batch: [[String: Any]], presentedUs: Int64?) {
    guard !batch.isEmpty else { return }
    channel.invokeMethod("samples", arguments: batch.map { sample -> [String: Any] in
      var sample = sample
      if let time = presentedUs { sample["commit_us"] = time }
      else { sample["commit_us"] = NSNull() }
      return sample
    })
  }
}
