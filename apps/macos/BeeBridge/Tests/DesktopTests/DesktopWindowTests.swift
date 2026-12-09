#if !SWIFT_PACKAGE
import AppKit
import XCTest

final class DesktopWindowTests: XCTestCase {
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
