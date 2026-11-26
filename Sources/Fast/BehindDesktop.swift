import AppKit

// A test world's windows kept behind the desktop picture (YAB_BEHIND=1 with
// YAB_PROBE): never active, never key, never over anyone's windows, and
// still drawn whole for `screencapture -l`. For checking the look of a
// change on a Mac someone is working at.
@MainActor
enum BehindDesktop {
    nonisolated static let on: Bool = Store.testing && ProcessInfo.processInfo.environment["YAB_BEHIND"] == "1"

    private static var timer: Timer?

    static func start() {
        guard on else { return }
        // Never active: an app that may not be cannot take anyone's keys.
        NSApp.setActivationPolicy(.prohibited)
        sink()
        timer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { _ in
            MainActor.assumeIsolated { sink() }
        }
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                NSApp.deactivate()
                sink()
            }
        }
    }

    private static let level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopWindow)) - 1)

    private static func sink() {
        for window in NSApp.windows where window.level != level {
            window.level = level
            window.ignoresMouseEvents = true
            window.collectionBehavior.insert(.canJoinAllSpaces)
        }
    }
}
