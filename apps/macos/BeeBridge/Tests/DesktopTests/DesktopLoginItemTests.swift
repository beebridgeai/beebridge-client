import ServiceManagement
import XCTest
@testable import BeeBridgeDesktop

@MainActor
final class DesktopLoginItemTests: XCTestCase {
    func testRegistrationAndRemovalFollowSystemReadback() async {
        let fixture = LoginItemFixture()
        let item = fixture.makeItem()
        XCTAssertFalse(item.isRegistered)

        item.setRegistered(true)
        XCTAssertEqual(fixture.requests, [true])
        XCTAssertTrue(item.isRegistered)
        XCTAssertEqual(item.status, .enabled)
        XCTAssertNil(item.message)

        item.setRegistered(false)
        XCTAssertEqual(fixture.requests, [true, false])
        XCTAssertFalse(item.isRegistered)
        XCTAssertEqual(item.status, .notRegistered)
    }

    func testApprovalRequiredRemainsRegisteredAndCanBeRemoved() async {
        let fixture = LoginItemFixture()
        fixture.change = { _ in
            fixture.status = .requiresApproval
            throw Failure.denied
        }
        let item = fixture.makeItem()

        item.setRegistered(true)
        XCTAssertEqual(item.status, .requiresApproval)
        XCTAssertTrue(item.isRegistered)
        XCTAssertNil(item.message)

        fixture.change = nil
        item.setRegistered(false)
        XCTAssertEqual(fixture.requests, [true, false])
        XCTAssertEqual(item.status, .notRegistered)
        XCTAssertFalse(item.isRegistered)
    }

    func testForegroundRefreshReflectsExternalApprovalAndRevocation() async {
        let fixture = LoginItemFixture()
        fixture.status = .requiresApproval
        let item = fixture.makeItem()

        fixture.status = .enabled
        item.refresh()
        XCTAssertEqual(item.status, .enabled)

        fixture.status = .requiresApproval
        item.refresh()
        XCTAssertEqual(item.status, .requiresApproval)
        XCTAssertTrue(item.isRegistered)

        fixture.status = .notRegistered
        item.refresh()
        XCTAssertFalse(item.isRegistered)
        XCTAssertTrue(fixture.requests.isEmpty)
    }

    func testFailedChangesKeepTheSystemStateAndReportTheAttempt() async {
        let fixture = LoginItemFixture()
        fixture.change = { _ in throw Failure.denied }
        let item = fixture.makeItem()

        item.setRegistered(true)
        XCTAssertEqual(item.status, .notRegistered)
        XCTAssertFalse(item.isRegistered)
        XCTAssertNotNil(item.message)

        fixture.status = .enabled
        item.refresh()
        XCTAssertNil(item.message)

        item.setRegistered(false)
        XCTAssertEqual(item.status, .enabled)
        XCTAssertTrue(item.isRegistered)
        XCTAssertNotNil(item.message)
    }

    func testUnconfirmedChangeReportsFailureEvenIfTheCallReturns() async {
        let fixture = LoginItemFixture()
        fixture.change = { _ in }
        let item = fixture.makeItem()

        item.setRegistered(true)
        XCTAssertEqual(item.status, .notRegistered)
        XCTAssertNotNil(item.message)
    }

    func testRegistrationUsesCurrentStatusWhenItChangedOutsideSettings() async {
        let fixture = LoginItemFixture()
        let item = fixture.makeItem()
        fixture.status = .enabled

        item.setRegistered(true)
        XCTAssertEqual(item.status, .enabled)
        XCTAssertTrue(fixture.requests.isEmpty)
    }

    private enum Failure: Error { case denied }
}

@MainActor
private final class LoginItemFixture {
    var status: SMAppService.Status = .notRegistered
    var change: ((Bool) throws -> Void)?
    var requests: [Bool] = []

    func makeItem() -> DesktopLoginItem {
        DesktopLoginItem(readStatus: { self.status }, register: { try self.setRegistered(true) },
                         unregister: { try self.setRegistered(false) })
    }

    private func setRegistered(_ registered: Bool) throws {
        requests.append(registered)
        if let change { try change(registered) }
        else { status = registered ? .enabled : .notRegistered }
    }
}
