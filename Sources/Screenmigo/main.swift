import AppKit

if CommandLine.arguments.contains("--benchmark") {
    Benchmark.run()
    exit(0)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
