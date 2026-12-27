import WebKit

#if os(iOS)
import Flutter
#else
import FlutterMacOS
#endif

private func receiveRules(_ bytes: UnsafePointer<UInt8>?, _ size: Int, _ context: UnsafeMutableRawPointer?) {
  guard let bytes = bytes, let context = context else { return }
  context.assumingMemoryBound(to: String.self).pointee =
    String(decoding: UnsafeBufferPointer(start: bytes, count: size), as: UTF8.self)
}

enum WebBlocking {
  private static let installed = NSMapTable<WKUserContentController, WKContentRuleList>.weakToStrongObjects()
  private static let scripts = NSMapTable<WKUserContentController, WKUserScript>.weakToStrongObjects()

  private static let prefix = "com.canvelis.canvelis.web-blocking."
  private typealias Completion = (WKContentRuleList?, Error?) -> Void
  private static var pending: [String: [Completion]] = [:]
  private static var latest: String?

  private static func removeOutdatedLists(_ store: WKContentRuleListStore) {
    store.getAvailableContentRuleListIdentifiers { identifiers in
      guard let active = installed.objectEnumerator()?.allObjects as? [WKContentRuleList] else { return }
      let inUse = Set(active.compactMap { $0.identifier })
      for key in identifiers ?? [] where key.hasPrefix(prefix) && key != latest && pending[key] == nil && !inUse.contains(key) {
        store.removeContentRuleList(forIdentifier: key) { _ in }
      }
    }
  }

  private static func loadList(_ key: String, _ mask: UInt8, _ hosts: String, _ completion: @escaping Completion) {
    if pending[key] != nil {
      pending[key]?.append(completion)
      return
    }
    pending[key] = [completion]
    let store = WKContentRuleListStore.default()!
    func finish(_ list: WKContentRuleList?, _ error: Error?) {
      let waiting = pending.removeValue(forKey: key) ?? []
      for callback in waiting { callback(list, error) }
      if list != nil {
        latest = key
        removeOutdatedLists(store)
      }
    }
    store.lookUpContentRuleList(forIdentifier: key) { cached, _ in
      if let cached = cached {
        finish(cached, nil)
        return
      }
      DispatchQueue.global(qos: .userInitiated).async {
        var rules = ""
        withUnsafeMutablePointer(to: &rules) { web_blocking_apple(mask, receiveRules, $0) }
        if hosts != "[]" {
          rules.removeLast()
          rules += #",{"trigger":{"url-filter":".*","if-domain":\#(hosts)},"action":{"type":"ignore-previous-rules"}}]"#
        }
        DispatchQueue.main.async { [rules] in
          store.compileContentRuleList(forIdentifier: key, encodedContentRuleList: rules, completionHandler: finish)
        }
      }
    }
  }

  static func configure(_ page: WKWebView, _ options: [String: Any], _ result: @escaping FlutterResult) {
    guard let mask = options["mask"] as? UInt8, let paused = options["paused"] as? [String],
          let data = try? JSONSerialization.data(withJSONObject: paused.sorted()) else {
      result(FlutterError(code: "invalid_options", message: nil, details: nil))
      return
    }
    let controller = page.configuration.userContentController
    let hosts = String(decoding: data, as: UTF8.self)
    func install(_ list: WKContentRuleList?, _ source: String) {
      if let previous = installed.object(forKey: controller) {
        controller.remove(previous)
        installed.removeObject(forKey: controller)
      }
      if let list = list {
        controller.add(list)
        installed.setObject(list, forKey: controller)
      }
      if let previous = scripts.object(forKey: controller) {
        let retained = controller.userScripts.filter { $0.source != previous.source }
        controller.removeAllUserScripts()
        for script in retained { controller.addUserScript(script) }
        scripts.removeObject(forKey: controller)
      }
      if !source.isEmpty {
        let script = WKUserScript(source: source + "(" + hosts + ")", injectionTime: .atDocumentStart, forMainFrameOnly: false)
        controller.addUserScript(script)
        scripts.setObject(script, forKey: controller)
      }
      result(nil)
    }
    if mask == 0 {
      install(nil, "")
      return
    }
    DispatchQueue.global(qos: .userInitiated).async {
      var script = ""
      if mask & 5 != 0 {
        withUnsafeMutablePointer(to: &script) { web_blocking_script(mask, receiveRules, $0) }
      }
      var digest = ""
      if mask & 3 != 0 {
        withUnsafeMutablePointer(to: &digest) { web_blocking_identifier(mask, hosts, receiveRules, $0) }
      }
      DispatchQueue.main.async { [digest, script] in
        if digest.isEmpty {
          install(nil, script)
          return
        }
        loadList(prefix + digest, mask, hosts) { list, error in
          guard let list = list else {
            result(FlutterError(code: "blocking_failed", message: error?.localizedDescription, details: nil))
            return
          }
          install(list, script)
        }
      }
    }
  }
}
