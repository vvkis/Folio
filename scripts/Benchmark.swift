import AppKit

@main struct Benchmark {
    @MainActor static func main() async throws {
        let base = FileManager.default.currentDirectoryPath + "/.build/perf/data/"
        let name = CommandLine.arguments[1]
        let path = base + name
        let start = CFAbsoluteTimeGetCurrent()
        if CommandLine.arguments.count == 2 {
            let bytes = try Local.size(Location(path: path), stopped: { false })
            print(name, bytes, CFAbsoluteTimeGetCurrent() - start)
            return
        }
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        app.finishLaunching()
        let browser = Browser()
        browser.testMode = true
        browser.preferences = Preferences(
            paths: Array(repeating: FileManager.default.currentDirectoryPath + "/docs", count: 4))
        browser.preferences.layout = 1
        browser.setup()
        try await Task.sleep(nanoseconds: 500_000_000)
        let p = browser.current
        let t = CFAbsoluteTimeGetCurrent()
        p.navigate(Location(path: path))
        var last = t
        var stall = 0.0
        repeat {
            try await Task.sleep(nanoseconds: 5_000_000)
            let now = CFAbsoluteTimeGetCurrent()
            stall = max(stall, now - last)
            last = now
        } while p.busy
        browser.canvas.layoutSubtreeIfNeeded()
        browser.window.displayIfNeeded()
        print("UI", name, p.visible.count, CFAbsoluteTimeGetCurrent() - t, "gap", stall)
        fflush(stdout)
        exit(0)
    }
}
