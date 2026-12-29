import AppKit
import SwiftUI

/// The window can stay alive after closing because BeeBridge also has a menu-bar scene.
/// Keep the clock attached to the actual usage view, including when that window is miniaturized.
@MainActor
struct UsageRefreshClock: NSViewRepresentable {
    let connected: Bool
    var initialDelay: Int? = nil
    let refresh: () -> Void

    func makeNSView(context: Context) -> ClockView { ClockView() }

    func updateNSView(_ view: ClockView, context: Context) {
        view.initialDelay = initialDelay
        view.refresh = connected ? refresh : nil
    }

    static func dismantleNSView(_ view: ClockView, coordinator: ()) { view.refresh = nil }

    @MainActor final class ClockView: NSView {
        var refresh: (() -> Void)? { didSet { updateClock() } }
        var initialDelay: Int?
        private var ticks: Task<Void, Never>?

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            NotificationCenter.default.removeObserver(self)
            stop()
            super.viewWillMove(toWindow: newWindow)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window {
                let notes = NotificationCenter.default
                notes.addObserver(self, selector: #selector(stop), name: NSWindow.didMiniaturizeNotification, object: window)
                notes.addObserver(self, selector: #selector(updateClock), name: NSWindow.didDeminiaturizeNotification, object: window)
                notes.addObserver(self, selector: #selector(stop), name: NSWindow.willCloseNotification, object: window)
                notes.addObserver(self, selector: #selector(updateClock), name: NSWindow.didBecomeKeyNotification, object: window)
            }
            updateClock()
        }

        @objc private func updateClock() {
            // SwiftUI can mount this view before AppKit orders the window on screen.
            // Arm on attachment and check visibility when sending the request.
            guard refresh != nil, let window, !window.isMiniaturized else { stop(); return }
            guard ticks == nil else { return }
            let first = initialDelay ?? 60
            ticks = Task { [weak self] in
                var delay = first
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                    delay = 60
                    guard !Task.isCancelled, let self else { return }
                    if let window = self.window, window.isVisible, !window.isMiniaturized, !NSApp.isHidden {
                        self.refresh?()
                    }
                }
            }
        }

        @objc private func stop() { ticks?.cancel(); ticks = nil }
    }
}
