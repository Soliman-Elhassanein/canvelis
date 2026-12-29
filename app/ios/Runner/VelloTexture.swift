import CoreVideo
import Foundation
import IOSurface
import Metal

#if os(iOS)
import Flutter
#else
import FlutterMacOS
#endif

private typealias AcquireFn = @convention(c) (Int64, UInt32, Int64, UInt64, UnsafeMutableRawPointer) -> Int32
private typealias ReleaseFn = @convention(c) (Int64, UInt32, Int64) -> Int32
private typealias DiscardFn = @convention(c) (Int64, UInt32, Int64) -> Int32

private struct SharedLayout {
  static let size = 32
  static let alignment = 8
  let serial: UInt64
  let memorySize: UInt64
  let width: UInt32
  let height: UInt32
  let surface: UInt

  init(from raw: UnsafeRawPointer) {
    self.serial = raw.load(fromByteOffset: 0, as: UInt64.self)
    self.memorySize = raw.load(fromByteOffset: 8, as: UInt64.self)
    self.width = raw.load(fromByteOffset: 16, as: UInt32.self)
    self.height = raw.load(fromByteOffset: 20, as: UInt32.self)
    self.surface = raw.load(fromByteOffset: 24, as: UInt.self)
  }
}

private struct EntryTable {
  let acquire: AcquireFn
  let release: ReleaseFn
  let discard: DiscardFn

  init?(address: Int64) {
    guard address != 0,
          let base = UnsafeRawPointer(bitPattern: UInt(bitPattern: Int(address))) else {
      return nil
    }
    let stride = MemoryLayout<UnsafeRawPointer>.stride
    let a = base.load(fromByteOffset: 0, as: UnsafeRawPointer.self)
    let r = base.load(fromByteOffset: stride, as: UnsafeRawPointer.self)
    let d = base.load(fromByteOffset: stride * 2, as: UnsafeRawPointer.self)
    self.acquire = unsafeBitCast(a, to: AcquireFn.self)
    self.release = unsafeBitCast(r, to: ReleaseFn.self)
    self.discard = unsafeBitCast(d, to: DiscardFn.self)
  }
}

private struct ImportedImage {
  var serial: UInt64 = 0
  var width: UInt32 = 0
  var height: UInt32 = 0
  var ioSurface: IOSurfaceRef?
  var pixelBuffer: CVPixelBuffer?
}

private struct SlotBinding {
  var generation: Int64 = 0
  var acquired: Bool = false
}

private struct RetireEntry {
  let slot: UInt32
  let generation: Int64
  let after: Int64
}

private struct TargetStats {
  var presented: Int64 = 0
  var acquired: Int64 = 0
  var imported: Int64 = 0
  var released: Int64 = 0
  var discarded: Int64 = 0
}

private final class VelloTarget {
  let id: Int64
  let entry: EntryTable
  let lock = NSLock()
  var bindings: [SlotBinding]
  var imported: [ImportedImage]
  var retiring: [RetireEntry] = []
  var textureIds: [Int64] = []
  var closed = false
  var failure = ""
  var stats = TargetStats()

  init(id: Int64, entry: EntryTable, slots: Int) {
    self.id = id
    self.entry = entry
    self.bindings = Array(repeating: SlotBinding(), count: slots)
    self.imported = Array(repeating: ImportedImage(), count: slots)
  }
}

private final class VelloMetalTexture: NSObject, FlutterTexture {
  private let target: VelloTarget
  private let slot: UInt32
  private let onFail: (Int64, String) -> Void

  init(target: VelloTarget, slot: UInt32, onFail: @escaping (Int64, String) -> Void) {
    self.target = target
    self.slot = slot
    self.onFail = onFail
  }

  func copyPixelBuffer() -> Unmanaged<CVPixelBuffer>? {
    target.lock.lock()
    defer { target.lock.unlock() }
    if target.closed || !target.failure.isEmpty { return nil }
    let idx = Int(slot)
    var binding = target.bindings[idx]
    if binding.generation == 0 { return nil }
    var image = target.imported[idx]
    if !binding.acquired {
      let rawBuf = UnsafeMutableRawPointer.allocate(
        byteCount: SharedLayout.size, alignment: SharedLayout.alignment
      )
      rawBuf.initializeMemory(as: UInt8.self, repeating: 0, count: SharedLayout.size)
      let code = target.entry.acquire(
        target.id, slot, binding.generation, image.serial, rawBuf
      )
      let shared = SharedLayout(from: rawBuf)
      rawBuf.deallocate()
      if code == 2 || code == 3 {
        failLocked("the Metal renderer is gone")
        return nil
      }
      if code != 0 {
        failLocked("the Metal renderer refused the binding")
        return nil
      }
      if shared.surface != 0, let raw = UnsafeMutableRawPointer(bitPattern: shared.surface) {
        let ioSurface = Unmanaged<IOSurfaceRef>.fromOpaque(raw).takeRetainedValue()
        var buffer: Unmanaged<CVPixelBuffer>?
        let attrs: [CFString: Any] = [kCVPixelBufferMetalCompatibilityKey: true]
        let status = CVPixelBufferCreateWithIOSurface(
          kCFAllocatorDefault, ioSurface, attrs as CFDictionary, &buffer
        )
        guard status == kCVReturnSuccess, let pixelBuffer = buffer?.takeRetainedValue() else {
          failLocked("CoreVideo could not wrap the IOSurface")
          return nil
        }
        image = ImportedImage(
          serial: shared.serial,
          width: shared.width,
          height: shared.height,
          ioSurface: ioSurface,
          pixelBuffer: pixelBuffer
        )
        target.imported[idx] = image
        target.stats.imported += 1
      }
      binding.acquired = true
      target.bindings[idx] = binding
      target.stats.acquired += 1
      if !retireThroughLocked(binding.generation) {
        failLocked("Metal could not retire the previous images")
        return nil
      }
    }
    guard let pixelBuffer = target.imported[idx].pixelBuffer else { return nil }
    return Unmanaged.passRetained(pixelBuffer)
  }

  private func retireThroughLocked(_ generation: Int64) -> Bool {
    var later: [RetireEntry] = []
    for retire in target.retiring {
      if retire.after > generation {
        later.append(retire)
        continue
      }
      let idx = Int(retire.slot)
      let binding = target.bindings[idx]
      if binding.generation != retire.generation { continue }
      if binding.acquired {
        if retire.after == generation {
          later.append(retire)
          continue
        }
        if let surface = target.imported[idx].ioSurface, IOSurfaceIsInUse(surface) {
          later.append(retire)
          continue
        }
        if target.entry.release(target.id, retire.slot, retire.generation) != 0 {
          return false
        }
        target.stats.released += 1
      } else {
        if target.entry.discard(target.id, retire.slot, retire.generation) != 0 {
          return false
        }
        target.stats.discarded += 1
      }
      target.bindings[idx] = SlotBinding()
    }
    target.retiring = later
    return true
  }

  private func failLocked(_ reason: String) {
    if target.failure.isEmpty {
      target.failure = reason
      let id = target.id
      let callback = onFail
      DispatchQueue.main.async { callback(id, reason) }
    }
  }
}

#if os(iOS)
extension VelloTexturePlugin: FlutterPlugin {}
#else
typealias VelloTextureChannel = VelloTexturePlugin
#endif

final class VelloTexturePlugin: NSObject {
  private static let maxSlots = 8
  private static let uuidSize = 16

  private let registry: FlutterTextureRegistry
  private let channel: FlutterMethodChannel
  private var targets: [Int64: VelloTarget] = [:]
  private var textures: [Int64: [VelloMetalTexture]] = [:]

  #if os(iOS)
  private init(registry: FlutterTextureRegistry, channel: FlutterMethodChannel) {
    self.registry = registry
    self.channel = channel
  }

  static func register(with registrar: FlutterPluginRegistrar) {
    let channel = FlutterMethodChannel(
      name: "canvelis/vello_texture",
      binaryMessenger: registrar.messenger()
    )
    let instance = VelloTexturePlugin(registry: registrar.textures(), channel: channel)
    registrar.addMethodCallDelegate(instance, channel: channel)
  }
  #else
  init(engine: FlutterEngine) {
    self.registry = engine.registrar(forPlugin: "VelloTextureChannel").textures
    self.channel = FlutterMethodChannel(
      name: "canvelis/vello_texture",
      binaryMessenger: engine.binaryMessenger
    )
    super.init()
    self.channel.setMethodCallHandler { [weak self] call, result in
      self?.handle(call, result: result)
    }
  }

  deinit {
    dispose()
  }

  func dispose() {
    channel.setMethodCallHandler(nil)
    for id in Array(targets.keys) {
      closeTarget(id)
    }
  }
  #endif

  func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    guard let args = call.arguments as? [String: Any] else {
      result(FlutterError(code: "invalid", message: "arguments must be a map", details: nil))
      return
    }
    switch call.method {
    case "open":
      openTarget(args, result: result)
    case "present":
      present(args, result: result)
    case "dropUnused":
      dropUnused(args, result: result)
    case "close":
      closeTarget(readInt(args, "target", 0))
      result(nil)
    case "stats":
      result(statsOf(readInt(args, "target", 0)))
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func openTarget(_ args: [String: Any], result: @escaping FlutterResult) {
    let id = readInt(args, "target", 0)
    let entryAddr = readInt(args, "entry", 0)
    let slots = Int(readInt(args, "slots", 0))
    guard id > 0, let entry = EntryTable(address: entryAddr),
          slots > 0, slots <= Self.maxSlots,
          targets[id] == nil,
          let deviceData = (args["deviceUuid"] as? FlutterStandardTypedData)?.data,
          let driverData = (args["driverUuid"] as? FlutterStandardTypedData)?.data,
          deviceData.count == Self.uuidSize, driverData.count == Self.uuidSize else {
      result(FlutterError(code: "invalid", message: "bad open arguments", details: nil))
      return
    }
    let expectedRegistryId = deviceData.withUnsafeBytes { raw -> UInt64 in
      raw.load(as: UInt64.self).littleEndian
    }
    #if os(iOS)
    guard let device = MTLCreateSystemDefaultDevice() else {
      result(FlutterError(code: "unsupported", message: "Metal is unavailable", details: nil))
      return
    }
    if expectedRegistryId != 0 && device.registryID != expectedRegistryId {
      result(FlutterError(code: "unsupported", message: "Metal runs on a different GPU than Vello", details: nil))
      return
    }
    #else
    let devices = MTLCopyAllDevices()
    guard let device = (expectedRegistryId != 0
      ? devices.first(where: { $0.registryID == expectedRegistryId })
      : MTLCreateSystemDefaultDevice()) else {
      result(FlutterError(code: "unsupported", message: "Metal GPU matching Vello is unavailable", details: nil))
      return
    }
    if device.isHeadless && MTLCreateSystemDefaultDevice()?.registryID != device.registryID {
      result(FlutterError(code: "unsupported", message: "Vello Metal device is headless", details: nil))
      return
    }
    #endif
    let target = VelloTarget(id: id, entry: entry, slots: slots)
    var slotTextures: [VelloMetalTexture] = []
    var ids: [Int64] = []
    for slot in 0..<slots {
      let texture = VelloMetalTexture(target: target, slot: UInt32(slot)) { [weak self] tid, reason in
        self?.channel.invokeMethod("failed", arguments: ["target": tid, "reason": reason])
      }
      let texId = registry.register(texture)
      if texId < 0 {
        for registered in ids { registry.unregisterTexture(registered) }
        result(FlutterError(code: "unsupported", message: "Flutter could not register Metal textures", details: nil))
        return
      }
      slotTextures.append(texture)
      ids.append(texId)
    }
    target.textureIds = ids
    targets[id] = target
    textures[id] = slotTextures
    result(ids)
  }

  private func present(_ args: [String: Any], result: @escaping FlutterResult) {
    let id = readInt(args, "target", 0)
    let slot = Int(readInt(args, "slot", -1))
    let generation = readInt(args, "generation", 0)
    guard let target = targets[id], generation > 0,
          let retire = readPairs(args, "retire"),
          let drop = readPairs(args, "drop") else {
      result(FlutterError(code: "invalid", message: "bad present arguments", details: nil))
      return
    }
    var texId: Int64 = -1
    target.lock.lock()
    if !target.failure.isEmpty {
      let reason = target.failure
      target.lock.unlock()
      result(FlutterError(code: "failed", message: reason, details: nil))
      return
    }
    if slot < 0 || slot >= target.bindings.count {
      target.lock.unlock()
      result(FlutterError(code: "invalid", message: "no such slot", details: nil))
      return
    }
    var i = 0
    while i + 1 < drop.count {
      let dropSlot = Int(drop[i])
      let dropGen = drop[i + 1]
      if dropSlot >= 0 && dropSlot < target.bindings.count {
        let binding = target.bindings[dropSlot]
        if binding.generation == dropGen && !binding.acquired {
          if target.entry.discard(target.id, UInt32(dropSlot), binding.generation) == 0 {
            target.stats.discarded += 1
          }
          target.bindings[dropSlot] = SlotBinding()
        }
      }
      i += 2
    }
    if target.bindings[slot].generation != 0 {
      target.lock.unlock()
      result(FlutterError(code: "invalid", message: "slot is not free", details: nil))
      return
    }
    target.bindings[slot] = SlotBinding(generation: generation, acquired: false)
    i = 0
    while i + 1 < retire.count {
      let retireSlot = Int(retire[i])
      let retireGen = retire[i + 1]
      if retireSlot >= 0 && retireSlot < target.bindings.count {
        target.retiring.append(RetireEntry(slot: UInt32(retireSlot), generation: retireGen, after: generation))
      }
      i += 2
    }
    target.stats.presented += 1
    texId = target.textureIds[slot]
    target.lock.unlock()
    registry.textureFrameAvailable(texId)
    result(nil)
  }

  private func dropUnused(_ args: [String: Any], result: @escaping FlutterResult) {
    let id = readInt(args, "target", 0)
    let slot = Int(readInt(args, "slot", -1))
    let generation = readInt(args, "generation", 0)
    guard let target = targets[id], slot >= 0, generation > 0 else {
      result(FlutterError(code: "invalid", message: "bad drop arguments", details: nil))
      return
    }
    target.lock.lock()
    defer { target.lock.unlock() }
    if slot >= target.bindings.count {
      result(FlutterError(code: "invalid", message: "no such slot", details: nil))
      return
    }
    let binding = target.bindings[slot]
    if binding.generation != generation || binding.acquired ||
       target.entry.discard(target.id, UInt32(slot), generation) != 0 {
      result(FlutterError(code: "failed", message: "the image could not be dropped unused", details: nil))
      return
    }
    target.bindings[slot] = SlotBinding()
    target.stats.discarded += 1
    result(nil)
  }

  private func closeTarget(_ id: Int64) {
    guard let target = targets.removeValue(forKey: id) else { return }
    target.lock.lock()
    target.closed = true
    for slot in 0..<target.bindings.count {
      let binding = target.bindings[slot]
      if binding.generation != 0 && !binding.acquired {
        _ = target.entry.discard(target.id, UInt32(slot), binding.generation)
      }
      target.imported[slot] = ImportedImage()
    }
    let ids = target.textureIds
    target.lock.unlock()
    for texId in ids {
      registry.unregisterTexture(texId)
    }
    textures.removeValue(forKey: id)
  }

  private func statsOf(_ id: Int64) -> [String: Any] {
    var map: [String: Any] = [
      "retiredImports": Int64(0),
      "collectedImports": Int64(0),
      "pendingImports": Int64(0),
      "activeTargets": Int64(targets.count),
    ]
    guard let target = targets[id] else { return map }
    target.lock.lock()
    map["presented"] = target.stats.presented
    map["acquired"] = target.stats.acquired
    map["imported"] = target.stats.imported
    map["released"] = target.stats.released
    map["discarded"] = target.stats.discarded
    map["failure"] = target.failure
    target.lock.unlock()
    return map
  }

  private func readInt(_ args: [String: Any], _ key: String, _ fallback: Int64) -> Int64 {
    (args[key] as? NSNumber)?.int64Value ?? fallback
  }

  private func readPairs(_ args: [String: Any], _ key: String) -> [Int64]? {
    guard let data = (args[key] as? FlutterStandardTypedData)?.data else { return nil }
    let count = data.count / MemoryLayout<Int64>.size
    guard data.count == count * MemoryLayout<Int64>.size, count % 2 == 0 else { return nil }
    return data.withUnsafeBytes { raw in
      Array(raw.bindMemory(to: Int64.self))
    }
  }
}
