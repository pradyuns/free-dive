import AppKit

var args = Array(CommandLine.arguments.dropFirst())
if args == ["--offscreen-partial"] { runPartialRouting(parity: false) }
if args == ["--offscreen-partial-parity"] { runPartialRouting(parity: true) }
if args == ["--offscreen-routing-parity"] { runOffscreenRouting(parityOnly: true) }
if args == ["--offscreen-routing-veto"] { runOffscreenRouting(vetoPair: true) }
if args == ["--offscreen-routing"] { runOffscreenRouting() }
if args == ["--offscreen-targets"] { runOffscreenTargets() }
var seed: UInt64 = 42
if let index = args.firstIndex(of: "--seed"), index + 1 < args.count,
   let number = UInt64(args[index + 1]) {
    seed = number
    args.removeSubrange(index...index + 1)
}
var voice = false
if let index = args.firstIndex(of: "--voice") {
    args.remove(at: index)
    voice = true
}
if args == ["--goals"] {
    var goals = [String: [String: String]]()
    for scenario in Scenario.allCases {
        let trial = FormTrial(scenario, seed: seed)
        goals[scenario.rawValue] = Dictionary(uniqueKeysWithValues: zip(scenario.fields.map { $0.0 }, trial.expected))
    }
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    let data = try encoder.encode(goals)
    print(String(decoding: data, as: UTF8.self))
    exit(0)
}
// Input probes have their own event loop and never launch the regular benchmark.
if args.count == 1, let mode = InputProbeMode(rawValue: args[0]) {
    mode.run(seed: seed)
    exit(0)
}
if args == ["--self-test"] {
    checkFixtures()
    exit(0)
}
let probe = args == ["--capture-check"] || args == ["--capture-live"]
let sessionMode = args.first == "--session"
guard sessionMode || args.isEmpty || args == ["--smoke-check"] || probe else {
    FileHandle.standardError.write(Data("Usage: FreeDiveBench [--seed UINT64] [--voice] [--goals | --self-test | --smoke-check | --capture-check | --capture-live | --session [--adapter PATH [--mic] | --simulate cancel|timeout]]\n".utf8))
    exit(2)
}

let app = NSApplication.shared
let menu = NSMenu()
let application = NSMenu()
menu.addItem(withTitle: "FreeDiveBench", action: nil, keyEquivalent: "").submenu = application
application.addItem(withTitle: "Quit FreeDiveBench", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
let edit = NSMenu(title: "Edit")
menu.addItem(withTitle: "Edit", action: nil, keyEquivalent: "").submenu = edit
for (title, action, key) in [
    ("Undo", Selector(("undo:")), "z"), ("Redo", Selector(("redo:")), "Z"),
    ("Cut", #selector(NSText.cut(_:)), "x"), ("Copy", #selector(NSText.copy(_:)), "c"),
    ("Paste", #selector(NSText.paste(_:)), "v"), ("Select All", #selector(NSText.selectAll(_:)), "a")
] {
    edit.addItem(withTitle: title, action: action, keyEquivalent: key)
}
app.mainMenu = menu
if sessionMode {
    Task { @MainActor in
        do {
            let options = try SessionOptions(Array(args.dropFirst()))
            try await runSession(seed: seed, options: options)
            exit(0)
        } catch {
            FileHandle.standardError.write(Data("Controlled session failed. Check adapter, arguments and permissions.\n".utf8))
            exit(1)
        }
    }
    app.run()
}
if probe {
    let live = args == ["--capture-live"]
    Task { @MainActor in
        do {
            let report = try await CaptureProbe(seed: seed, live: live).run()
            print(String(decoding: try JSONEncoder().encode(report), as: UTF8.self))
            exit(0)
        } catch {
            FileHandle.standardError.write(Data(("Capture probe failed: " + captureDiagnostic(error) + "\n").utf8))
            exit(1)
        }
    }
    app.run()
}
let window = BenchmarkWindow(seed: seed, voice: voice)
if args == ["--smoke-check"] {
    window.smokeCheck()
    exit(0)
}
app.setActivationPolicy(.regular)
window.makeKeyAndOrderFront(nil)
app.activate(ignoringOtherApps: true)
window.emit("start")
app.run()
