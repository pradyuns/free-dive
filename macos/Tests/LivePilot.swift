import AppKit
import ApplicationServices

struct CheckError: Error {
  let reason: String
  init(_ r: String) { reason = r }
}
func read(_ node: AXUIElement, _ key: String) -> CFTypeRef? {
  var item: CFTypeRef?
  guard AXUIElementCopyAttributeValue(node, key as CFString, &item) == .success else { return nil }
  return item
}
func height(_ element: AXUIElement) -> Double? {
  var size = CGSize.zero
  guard let raw = read(element, "AXSize"), CFGetTypeID(raw) == AXValueGetTypeID(),
        AXValueGetValue(raw as! AXValue, .cgSize, &size), size.height.isFinite,
        size.height > 0 else { return nil }
  return size.height
}
func tree(_ node: AXUIElement, _ depth: Int = 0) -> [AXUIElement] {
  guard depth < 14 else { return [] }
  return [node]
    + ((read(node, "AXChildren") as? [AXUIElement]) ?? []).flatMap { tree($0, depth + 1) }
}
func label(_ node: AXUIElement) -> String {
  for key in ["AXTitle", "AXDescription", "AXValue"] {
    if let s = read(node, key) as? String, !s.isEmpty { return s }
  }
  return ""
}
func check() throws {
  guard AXIsProcessTrusted() else { throw CheckError("Runner needs Accessibility") }
  let process = Process()
  var arguments = Array(CommandLine.arguments.dropFirst())
  let speech = arguments.first == "--speech-fixture"
  let tag = UUID().uuidString
  if speech {
    arguments.removeFirst()
    guard arguments.count == 2 else { throw CheckError("Speech fixture requires an explicit test bundle") }
    process.arguments = ["pilot-fixture", "speech", tag]
  }
  let bundle: URL
  if arguments.isEmpty {
    bundle = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications/Free Dive Local.app")
  } else if arguments.count == 2, arguments[0] == "--app" {
    bundle = URL(fileURLWithPath: arguments[1])
  } else { throw CheckError("Usage: LivePilot [--speech-fixture] [--app PATH]") }
  process.executableURL = bundle.appendingPathComponent("Contents/MacOS/FreeDiveLocal")
  var environment = ProcessInfo.processInfo.environment
  environment["FD_PILOT_UI_TEST"] = "1"
  process.environment = environment
  try process.run()
  defer {
    if process.isRunning { process.terminate() }
    process.waitUntilExit()
  }
  let app = AXUIElementCreateApplication(process.processIdentifier)
  func nodes() -> [AXUIElement] {
    guard process.isRunning, let windows = read(app, "AXWindows") as? [AXUIElement],
      let window = windows.first(where: { label($0).contains("Free Dive") })
    else { return [] }
    return tree(window)
  }
  func find(_ title: String) throws -> AXUIElement {
    let end = ContinuousClock.now + .seconds(5)
    repeat {
      if let n = nodes().first(where: { label($0) == title }) { return n }
      Thread.sleep(forTimeInterval: 0.05)
    } while ContinuousClock.now < end
    throw CheckError("Missing " + title)
  }
  func press(_ title: String) throws {
    let end = ContinuousClock.now + .seconds(5)
    repeat {
      if let n = nodes().first(where: {
        let role = read($0, "AXRole") as? String
        return (role == "AXButton" || role == "AXRadioButton")
          && label($0) == title && read($0, "AXEnabled") as? Bool == true
      }) {
        let result = AXUIElementPerformAction(n, "AXPress" as CFString)
        guard result == .success else { throw CheckError("Press failed \(title) \(result.rawValue)") }
        break
      }
      Thread.sleep(forTimeInterval: 0.03)
      guard ContinuousClock.now < end else { throw CheckError("Missing enabled button " + title) }
    } while true
    Thread.sleep(forTimeInterval: 0.08)
  }
  let url = FileManager.default.temporaryDirectory.appendingPathComponent(
    "FreeDive-\(tag).txt")
  let contents = String(repeating: "Free Dive scroll test\n", count: 300)
  try contents.write(to: url, atomically: true, encoding: .utf8)
  let opener = Process()
  opener.executableURL = URL(fileURLWithPath: "/usr/bin/open")
  opener.arguments = ["-b", "com.apple.TextEdit", url.path]
  try opener.run()
  opener.waitUntilExit()
  guard opener.terminationStatus == 0 else { throw CheckError("Cannot open fixture") }
  Thread.sleep(forTimeInterval: 0.8)
  guard
    let owner = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.TextEdit")
      .first
  else { throw CheckError("No TextEdit") }
  let editor = AXUIElementCreateApplication(owner.processIdentifier)
  func target() -> AXUIElement? {
    guard let raw = read(editor, "AXMainWindow"), CFGetTypeID(raw) == AXUIElementGetTypeID() else {
      return nil
    }
    let w = raw as! AXUIElement
    guard let path = read(w, "AXDocument") as? String, let doc = URL(string: path),
      doc.resolvingSymlinksInPath() == url.resolvingSymlinksInPath()
    else { return nil }
    return w
  }
  let start = ContinuousClock.now
  while target() == nil && start.duration(to: .now) < .seconds(4) {
    Thread.sleep(forTimeInterval: 0.1)
  }
  guard let w = target() else { throw CheckError("Fixture not active") }
  defer {
    if let current = target(), CFEqual(w, current), let close = read(w, "AXCloseButton"),
      CFGetTypeID(close) == AXUIElementGetTypeID(),
      (try? String(contentsOf: url, encoding: .utf8)) == contents
    {
      if AXUIElementPerformAction(close as! AXUIElement, "AXPress" as CFString) == .success {
        Thread.sleep(forTimeInterval: 0.25)
        if target() == nil { try? FileManager.default.removeItem(at: url) }
      }
    }
  }
  func scrollbar() throws -> AXUIElement {
    guard let current = target(), CFEqual(w, current),
      let bar = tree(w).first(where: {
        read($0, "AXRole") as? String == "AXScrollBar"
          && read($0, "AXOrientation") as? String == "AXVerticalOrientation"
      })
    else { throw CheckError("No fixture scrollbar") }
    return bar
  }
  func position() throws -> Double {
    guard let value = read(try scrollbar(), "AXValue") as? NSNumber else { throw CheckError("No scroll value") }
    return value.doubleValue
  }
  _ = NSRunningApplication(processIdentifier: process.processIdentifier)?.activate()
  Thread.sleep(forTimeInterval: 0.4)

  if speech {
    // This control exists only on a separately compiled synthetic-audio bundle.
    // Never press Speak or request microphone access in a live test.
    _ = try find("Play test voice")
  } else {
    try press("Sample")
    try press("Send to Ben")
    try press("Run")
    _ = try find("Simulate send to Ben")
    try press("Cancel")
    guard !nodes().contains(where: { label($0) == "Simulate send to Ben" }) else {
      throw CheckError("Sample approval survived cancel")
    }
    print("Sample pending approval cancellation passed")
    try press("Notes")
    try press("Create a note saying pick up coffee")
    try press("Run")
    _ = try find("Create note")
    _ = try find("pick up coffee")
    try press("Discard")
    guard !nodes().contains(where: { label($0) == "Create note" }) else {
      throw CheckError("Discard failed")
    }
    print("Notes preview and discard passed")
    try press("TextEdit")
    try press("Draft text hello world")
    try press("Run")
    _ = try find("Create document")
    try press("Stop")
    guard !nodes().contains(where: { label($0) == "Create document" }) else {
      throw CheckError("Stop failed")
    }
    print("TextEdit preview and Stop passed")
  }
  let initial = try position()
  guard initial == 0 else { throw CheckError("Initial scroll position must be zero") }
  guard let node = read(try scrollbar(), "AXParent"), CFGetTypeID(node) == AXUIElementGetTypeID(),
        let viewport = height(node as! AXUIElement), let field = tree(w).first(where: {
          read($0, "AXRole") as? String == "AXTextArea"
        }), let fullHeight = height(field), fullHeight > viewport * 2 else {
    throw CheckError("Need a tall TextEdit fixture")
  }
  let range = fullHeight - viewport
  let intended = min(0.8 * viewport, range)
  try press("Connect existing window")
  _ = try find("Disconnect")
  for action in ["Scroll down", "Scroll up"] {
    let before = try position()
    if speech {
      try press("Play test voice")
    } else {
      try press(action)
      _ = try position()
      try press("Run")
    }
    let limit = ContinuousClock.now + .seconds(8)
    while try abs(position() - before) < 0.001, ContinuousClock.now < limit {
      Thread.sleep(forTimeInterval: 0.02)
    }
    _ = try find("Verified 1 of 1 steps.")
    let actual = try position()
    print(action, before, actual)
    let moved = (actual - before) * range * (action == "Scroll down" ? 1 : -1)
    guard abs(moved - intended) < 0.03 * viewport, moved < viewport else {
      throw CheckError("Independent scroll mismatch")
    }
  }
  if !speech {
    guard AXUIElementSetAttributeValue(try scrollbar(), "AXValue" as CFString, NSNumber(value: 0.42)) == .success,
          abs(try position() - 0.42) < 0.01 else { throw CheckError("Manual change did not take") }
    try press("Scroll up")
    _ = try position()
    try press("Run")
    _ = try find("Verified 1 of 1 steps.")
    guard abs((try position()) * range - max(0, 0.42 * range - intended)) < 0.03 * viewport else { throw CheckError("Manual scroll broke the next command") }
    print("Manual scroll followed by a fresh command passed")
  }
  print(speech ? "Paced synthetic speech to live TextEdit passed" : "Live TextEdit round trip passed")
}
do { try check() } catch {
  print(error)
  exit(1)
}
