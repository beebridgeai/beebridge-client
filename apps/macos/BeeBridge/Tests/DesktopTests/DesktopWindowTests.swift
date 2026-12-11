#if !SWIFT_PACKAGE
import AppKit
import XCTest

final class DesktopWindowTests: XCTestCase {
    @MainActor
    func testReopenRestoresTheMinimizedOrClosedConnectionCenter() async throws {
        let window = try XCTUnwrap(NSApp.windows.first { $0.title == "蜂桥" && $0.isVisible })
        window.miniaturize(nil)
        try await waitForWindow { window.isMiniaturized }
        _ = NSApp.delegate?.applicationShouldHandleReopen?(NSApp, hasVisibleWindows: false)
        try await waitForWindow { window.isVisible && !window.isMiniaturized }

        window.performClose(nil)
        try await waitForWindow { !window.isVisible }
        _ = NSApp.delegate?.applicationShouldHandleReopen?(NSApp, hasVisibleWindows: false)
        _ = NSApp.delegate?.applicationShouldHandleReopen?(NSApp, hasVisibleWindows: true)
        try await waitForWindow {
            NSApp.windows.filter { $0.title == "蜂桥" && $0.isVisible && !$0.isMiniaturized }.count == 1
        }
    }

    @MainActor
    private func waitForWindow(_ ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !ready() && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(ready())
    }

    @MainActor
    func testMainWindowIntegratesToolbarAndUsesDesignAppearance() throws {
        let window = try XCTUnwrap(NSApp.windows.first { $0.title == "蜂桥" })
        XCTAssertEqual(window.titleVisibility, .hidden)
        XCTAssertEqual(window.toolbarStyle, .unifiedCompact)
        XCTAssertEqual(window.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]), .aqua)
        XCTAssertTrue(window.isMovable)
        XCTAssertTrue(window.styleMask.contains(.resizable))
        for type in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            let button = try XCTUnwrap(window.standardWindowButton(type))
            XCTAssertFalse(button.isHiddenOrHasHiddenAncestor)
        }
        let toolbar = try XCTUnwrap(window.toolbar)
        XCTAssertTrue(toolbar.isVisible)
        XCTAssertTrue(toolbar.items.contains { $0.label == "账户与设置" })
    }
}
#endif
