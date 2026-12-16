// swiftc macos/Tests/LiveSafari.swift -o /tmp/LiveSafari
// /tmp/LiveSafari --self-test                 # offline, no AX or applications
// /tmp/LiveSafari [--app "/path/to/Free Dive Local.app"]  # opt-in live test
// Requires existing Accessibility grants for both processes and a Safari profile
// configured to open files in tabs. Close Safari windows and leave the UI idle.
// Exit 77 means preflight skipped. An unverified window is always left alone.
import AppKit
import ApplicationServices

struct Failure: Error {
  let message: String
  init(_ message: String) { self.message = message }
}

func wait<T>(_ message: String, _ check: () -> T?) throws -> T {
  let deadline = ContinuousClock.now + .seconds(10)
  repeat {
    if let result = check() { return result }
    RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.08))
  } while ContinuousClock.now < deadline
  throw Failure(message)
}

func read(_ node: AXUIElement, _ key: String) -> CFTypeRef? {
  var value: CFTypeRef?
  guard AXUIElementCopyAttributeValue(node, key as CFString, &value) == .success else { return nil }
  return value
}

func height(_ element: AXUIElement) -> Double? {
  var size = CGSize.zero
  guard let raw = read(element, "AXSize"), CFGetTypeID(raw) == AXValueGetTypeID(),
        AXValueGetValue(raw as! AXValue, .cgSize, &size), size.height.isFinite,
        size.height > 0 else { return nil }
  return size.height
}
func element(_ node: AXUIElement, _ key: String) -> AXUIElement? {
  guard let value = read(node, key), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
  return (value as! AXUIElement)
}

func children(_ node: AXUIElement) -> [AXUIElement] {
  read(node, "AXChildren") as? [AXUIElement] ?? []
}

func role(_ node: AXUIElement) -> String? { read(node, "AXRole") as? String }

struct Tabs: Equatable {
  let order: [String]
  var index: Int

  init?(_ order: [String], values: [Int], main: String, expected: Set<String>) {
    guard order.count == 3, expected.count == 3, Set(order) == expected,
      values.count == 3, values.sorted() == [0, 0, 1],
      let index = values.firstIndex(of: 1), order[index] == main
    else { return nil }
    self.order = order
    self.index = index
  }

  // Free Dive stops at either end of the strip instead of wrapping.
  var moves: [Int] { index == 0 ? [1, -1] : [-1, 1] }
}

let safariID = "com.apple.Safari"
func safariApps() -> [NSRunningApplication] {
  NSRunningApplication.runningApplications(withBundleIdentifier: safariID)
}

func safeToOpen() -> Bool {
  let apps = safariApps()
  guard let app = apps.first else { return true }
  guard apps.count == 1, app.isFinishedLaunching,
    let windows = read(AXUIElementCreateApplication(app.processIdentifier), "AXWindows")
      as? [AXUIElement]
  else { return false }
  return windows.isEmpty
}

struct Fixture {
  let safari: AXUIElement
  let window: AXUIElement
  let pages: [String: URL]

  func tabs() -> Tabs? {
    guard let windows = read(safari, "AXWindows") as? [AXUIElement], windows.count == 1,
      CFEqual(windows[0], window), let main = element(safari, "AXMainWindow"), CFEqual(main, window),
      let title = read(main, "AXTitle") as? String, let page = pages[title]
    else { return nil }
    if let document = read(main, "AXDocument") as? String, !document.isEmpty {
      guard let url = URL(string: document), url.isFileURL,
        url.resolvingSymlinksInPath() == page.resolvingSymlinksInPath() else { return nil }
    }
    let titles = Set(pages.keys)
    let strips = children(window).filter {
      role($0) == "AXOpaqueProviderGroup" && read($0, "AXSubrole") as? String == "AXOpaqueProviderList"
    }
    guard strips.count == 1 else { return nil }
    let buttons = children(strips[0])
    guard buttons.count == 3 else { return nil }
    var names = [String](), values = [Int]()
    for button in buttons {
      guard role(button) == "AXRadioButton", read(button, "AXSubrole") as? String == "AXTabButton",
        let value = read(button, "AXValue") as? Int,
        let name = ["AXTitle", "AXDescription"].compactMap({ read(button, $0) as? String })
          .first(where: titles.contains)
      else { return nil }
      names.append(name)
      values.append(value)
    }
    return Tabs(names, values: values, main: title, expected: titles)
  }

  func require(_ expected: Tabs) throws {
    guard tabs() == expected else { throw Failure("Safari fixture changed") }
  }

  // Only inspect native layout and numeric scrollbar state. Never enter web content.
  func pageBar(_ expected: Tabs) -> AXUIElement? {
    guard tabs() == expected else { return nil }
    var pending = [window], bars = [AXUIElement]()
    var budget = 180
    while let node = pending.popLast() {
      budget -= 1
      guard budget >= 0, let kind = role(node) else { return nil }
      switch kind {
      case "AXWebArea", "AXToolbar", "AXOpaqueProviderGroup", "AXMenu", "AXTextField",
           "AXButton", "AXStaticText", "AXTextArea", "AXScrollBar": continue
      case "AXSheet", "AXDialog": return nil
      default: break
      }
      let nodes = children(node)
      if kind == "AXScrollArea", nodes.contains(where: { role($0) == "AXWebArea" }) {
        let vertical = nodes.filter {
          role($0) == "AXScrollBar" && read($0, "AXOrientation") as? String == "AXVerticalOrientation"
        }
        guard vertical.count == 1 else { return nil }
        if let bar = element(node, "AXVerticalScrollBar"), !CFEqual(bar, vertical[0]) { return nil }
        bars.append(vertical[0])
      } else {
        pending += nodes
      }
    }
    guard bars.count == 1, let number = read(bars[0], "AXValue") as? NSNumber,
      (0...1).contains(number.doubleValue), tabs() == expected else { return nil }
    return bars[0]
  }

  func position(_ expected: Tabs) -> Double? {
    guard let bar = pageBar(expected), let number = read(bar, "AXValue") as? NSNumber else { return nil }
    return number.doubleValue
  }

  func geometry(_ expected: Tabs) -> (viewport: Double, content: Double)? {
    guard let bar = pageBar(expected), let parent = element(bar, "AXParent"),
          let page = children(parent).first(where: { role($0) == "AXWebArea" }),
          let visible = height(parent), let full = height(page), full > 2 * visible else { return nil }
    return (visible, full)
  }

  func close() throws {
    guard let button = element(window, "AXCloseButton"), tabs() != nil,
      AXUIElementPerformAction(button, "AXPress" as CFString) == .success
    else { throw Failure("Could not safely close Safari fixture") }
    _ = try wait("Fixture window did not close") { () -> Bool? in
      guard let windows = read(safari, "AXWindows") as? [AXUIElement],
        !windows.contains(where: { CFEqual($0, window) }) else { return nil }
      return true
    }
  }
}

func exercise(_ fixture: Fixture, executable: URL) throws {
  let process = Process()
  process.executableURL = executable
  var environment = ProcessInfo.processInfo.environment
  environment["FD_PILOT_UI_TEST"] = "1"
  process.environment = environment
  process.standardOutput = FileHandle.nullDevice
  process.standardError = FileHandle.nullDevice
  try process.run()
  defer {
    if process.isRunning { process.terminate() }
    process.waitUntilExit()
  }
  let app = AXUIElementCreateApplication(process.processIdentifier)
  func find(_ matches: (AXUIElement) -> Bool) -> AXUIElement? {
    guard process.isRunning, let window = element(app, "AXMainWindow") else { return nil }
    var pending = [window]
    while let node = pending.popLast() {
      if matches(node) { return node }
      pending += children(node)
    }
    return nil
  }
  func control(_ label: String, enabled: Bool = false) throws -> AXUIElement {
    try wait("Missing Free Dive control or status: " + label) {
      find { node in
        if enabled {
          guard ["AXButton", "AXRadioButton"].contains(role(node)),
            read(node, "AXEnabled") as? Bool == true else { return false }
        }
        return ["AXTitle", "AXDescription", "AXValue"].contains { read(node, $0) as? String == label }
      }
    }
  }
  func field(_ value: String) throws -> AXUIElement {
    try wait("Command field did not update") {
      find { role($0) == "AXTextField" && read($0, "AXValue") as? String == value }
    }
  }
  _ = try control("Safari", enabled: true)
  var expected = try wait("Fixture no longer selected") { fixture.tabs() }
  func press(_ label: String) throws {
    let button = try control(label, enabled: true)
    try fixture.require(expected)
    guard AXUIElementPerformAction(button, "AXPress" as CFString) == .success else {
      throw Failure("Free Dive press failed: " + label)
    }
  }
  func run(_ command: String) throws {
    _ = try field(command)
    try press("Run")
    _ = try wait("Free Dive did not submit " + command) {
      find { node in
        role(node) == "AXStaticText" && ["AXTitle", "AXDescription", "AXValue"].contains {
          read(node, $0) as? String == command
        }
      }
    }
    _ = try control("Verified 1 of 1 steps.")
  }

  try press("Safari")
  try press("Connect")
  _ = try control("Disconnect")
  for move in expected.moves {
    let command = move < 0 ? "Previous tab" : "Next tab"
    try press(command)
    try run(command)
    expected.index += move
    _ = try wait("Wrong Safari selection after " + command) {
      fixture.tabs() == expected ? true : nil
    }
    print("PASS", command)
  }
  let initial = try wait("No unique Safari page scrollbar") { fixture.position(expected) }
  guard initial < 0.015 else { throw Failure("Fixture did not start at the top") }
  let dimensions = try wait("No visible Safari viewport") { fixture.geometry(expected) }
  for (command, target) in [("Scroll down", 0.8 * dimensions.viewport), ("Scroll up", 0)] {
    try press(command)
    try run(command)
    _ = try wait("Unexpected Safari position after " + command) {
      fixture.position(expected).flatMap {
        let moved = ($0 - initial) * (dimensions.content - dimensions.viewport)
        return abs(moved - target) < 0.03 * dimensions.viewport && moved < dimensions.viewport ? $0 : nil
      }
    }
    print("PASS", command)
  }
}

func live(_ bundle: URL) throws {
  guard AXIsProcessTrusted() else { throw Failure("Runner needs Accessibility") }
  guard safeToOpen() else { throw Failure("SKIP Safari windows present or unavailable") }
  let executable = bundle.appendingPathComponent("Contents/MacOS/FreeDiveLocal")
  let files = FileManager.default
  guard files.isExecutableFile(atPath: executable.path) else { throw Failure("Missing Free Dive Local") }
  let id = UUID().uuidString
  let directory = files.temporaryDirectory.appendingPathComponent("LiveSafari-" + id)
  try files.createDirectory(at: directory, withIntermediateDirectories: false)
  defer {
    do { try files.removeItem(at: directory) }
    catch { print("Temporary fixture cleanup failed") }
  }
  var pages = [String: URL]()
  for letter in ["A", "B", "C"] {
    // Safari can use the filename stem instead of the page title on a tab.
    let title = "FreeDive-\(id.prefix(12))-\(letter)"
    let url = directory.appendingPathComponent(title + ".html")
    try "<!doctype html><title>\(title)</title><body style='height:10000px'>\(letter)"
      .write(to: url, atomically: true, encoding: .utf8)
    pages[title] = url
  }
  let opener = Process()
  opener.executableURL = URL(fileURLWithPath: "/usr/bin/open")
  opener.arguments = ["-b", safariID] + pages.values.map(\.absoluteString).sorted()
  opener.standardError = FileHandle.nullDevice
  guard safeToOpen() else { throw Failure("SKIP Safari windows present or unavailable") }
  try opener.run()
  opener.waitUntilExit()
  guard opener.terminationStatus == 0 else { throw Failure("Cannot open fixtures") }
  let fixture: Fixture = try wait("No single verified three-tab Safari window") {
    let apps = safariApps()
    guard apps.count == 1 else { return nil }
    let safari = AXUIElementCreateApplication(apps[0].processIdentifier)
    guard let main = element(safari, "AXMainWindow") else { return nil }
    let candidate = Fixture(safari: safari, window: main, pages: pages)
    return candidate.tabs() == nil ? nil : candidate
  }
  do {
    try exercise(fixture, executable: executable)
  } catch {
    do { try fixture.close() } catch { print("Safari cleanup could not be confirmed") }
    throw error
  }
  try fixture.close()
  print("PASS Safari round trip")
}

func selfTest() throws {
  let names = ["C", "A", "B"], titles = Set(names)
  for i in names.indices {
    let values = names.indices.map { $0 == i ? 1 : 0 }
    guard var tabs = Tabs(names, values: values, main: names[i], expected: titles) else {
      throw Failure("Valid fixture rejected")
    }
    for move in tabs.moves {
      tabs.index += move
      guard names.indices.contains(tabs.index) else { throw Failure("Boundary crossed") }
    }
    guard tabs.index == i else { throw Failure("Round trip failed") }
  }
  for (order, values, title) in [
    (names + ["X"], [1, 0, 0, 0], "C"), (["C", "A", "X"], [1, 0, 0], "C"),
    (["C", "A", "A"], [1, 0, 0], "C"), (names, [1, 1, 0], "C"),
    (names, [0, 0, 0], "C"), (names, [1, 0, 0], "B")
  ] {
    guard Tabs(order, values: values, main: title, expected: titles) == nil else {
      throw Failure("Invalid fixture accepted")
    }
  }
  print("PASS offline fixture checks")
}

do {
  let args = Array(CommandLine.arguments.dropFirst())
  if args == ["--self-test"] {
    try selfTest()
  } else if args.isEmpty {
    try live(FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications/Free Dive Local.app"))
  } else if args.count == 2 && args[0] == "--app" {
    try live(URL(fileURLWithPath: args[1]))
  } else {
    throw Failure("Usage: LiveSafari [--self-test | --app PATH]")
  }
} catch let error as Failure {
  print(error.message)
  exit(error.message.hasPrefix("SKIP") ? 77 : 1)
} catch {
  print("Fixture file or process operation failed")
  exit(1)
}
