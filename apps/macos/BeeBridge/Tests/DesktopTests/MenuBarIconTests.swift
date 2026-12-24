import AppKit
import XCTest
@testable import BeeBridgeDesktop

@MainActor
final class MenuBarIconTests: XCTestCase {
    func testWorkBuddyMarkIsBundledWithoutAnInstalledApp() throws {
        let image = try XCTUnwrap(DesktopMark.workBuddyImage)
        XCTAssertFalse(image.isTemplate)
        XCTAssertTrue(try representation(of: image, pixels: 128).hasAlpha)
    }

    func testMenuBarBrandUsesTemplateAtStandardAndRetinaScales() throws {
        let image = try XCTUnwrap(DesktopMark.menuBarImage)
        let pointSize = NSSize(width: 16, height: 16)
        XCTAssertTrue(image.isTemplate)
        XCTAssertEqual(image.size, pointSize)

        for pixels in [16, 32] {
            let rep = try representation(of: image, pixels: pixels)
            XCTAssertEqual(rep.size, pointSize)
            XCTAssertTrue(rep.hasAlpha)
        }
    }

    func testMenuBarBrandPreservesOfficialBAndItsNegativeSpace() throws {
        let image = try XCTUnwrap(DesktopMark.menuBarImage)

        for scale in [1, 2] {
            let rep = try representation(of: image, pixels: 16 * scale)

            // The colored AppIcon has an opaque background. The menu bar mask preserves the
            // clear exterior, upper hexagon, and lower opening through the bridge arch.
            for (x, y) in [(0, 0), (15, 15), (7, 4), (7, 11), (7, 14)] {
                let pixel = try XCTUnwrap(rep.colorAt(x: x * scale, y: y * scale))
                XCTAssertEqual(pixel.alphaComponent, 0, "Expected a cutout at (\(x), \(y)) at \(scale)×")
            }
            for (x, y) in [(2, 4), (2, 12), (7, 8), (12, 4), (13, 12)] {
                let pixel = try XCTUnwrap(rep.colorAt(x: x * scale, y: y * scale))
                XCTAssertGreaterThan(pixel.alphaComponent, 0.75, "Expected B ink at (\(x), \(y)) at \(scale)×")
            }
        }
    }

    private func representation(of image: NSImage, pixels: Int) throws -> NSBitmapImageRep {
        try XCTUnwrap(image.representations.compactMap { $0 as? NSBitmapImageRep }.first {
            $0.pixelsWide == pixels && $0.pixelsHigh == pixels
        })
    }
}
