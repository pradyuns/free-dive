import AppKit

var args = Array(CommandLine.arguments.dropFirst())
var seed: UInt64 = 42
if let index = args.firstIndex(of: "--seed"), index + 1 < args.count,
   let number = UInt64(args[index + 1]) {
    seed = number
    args.removeSubrange(index...index + 1)
}
if args == ["--self-test"] {
    checkFixtures()
    exit(0)
}
guard args.isEmpty || args == ["--smoke-check"] else {
    FileHandle.standardError.write(Data("Usage: FreeDiveBench [--seed UINT64] [--self-test | --smoke-check]\n".utf8))
    exit(2)
}

let app = NSApplication.shared
let window = BenchmarkWindow(seed: seed)
if args == ["--smoke-check"] {
    window.smokeCheck()
    exit(0)
}
app.setActivationPolicy(.regular)
window.makeKeyAndOrderFront(nil)
app.activate(ignoringOtherApps: true)
window.emit("start")
app.run()
