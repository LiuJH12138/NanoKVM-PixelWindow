import AppKit

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let controller = Controller()
    app.setActivationPolicy(.regular)
    app.delegate = controller
    withExtendedLifetime(controller) { app.run() }
}
