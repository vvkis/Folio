import AppKit

@main
enum FolioApp {
    @MainActor static func main() {
        signal(SIGPIPE, SIG_IGN)
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        let browser = Browser()
        app.delegate = browser
        withExtendedLifetime(browser) { app.run() }
    }
}
