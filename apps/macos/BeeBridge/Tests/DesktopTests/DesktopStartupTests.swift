import AppKit
import CoreServices
import Security
import ServiceManagement
import XCTest
@testable import BeeBridgeDesktop

@MainActor
final class DesktopStartupTests: XCTestCase {
    func testMarkedLoginStartsStoreWithoutOpeningAWindow() async throws {
        let event = openApplicationEvent()
        event.setParam(NSAppleEventDescriptor(enumCode: AEKeyword(keyAELaunchedAsLogInItem)), forKeyword: AEKeyword(keyAEPropData))
        let fixture = try StartupFixture(event: event, loginStatus: .notRegistered)
        fixture.finishLaunching()

        XCTAssertTrue(fixture.delegate.store.credentialsPending)
        XCTAssertEqual(fixture.delegate.store.sheet, .credentialMigration)
        XCTAssertEqual(fixture.actions, [.background])
    }

    func testLoginMarkerInAnEventAttributeStartsInTheBackground() async throws {
        let event = openApplicationEvent()
        event.setAttribute(NSAppleEventDescriptor(boolean: true), forKeyword: AEKeyword(keyAELaunchedAsLogInItem))
        let fixture = try StartupFixture(event: event, loginStatus: .notRegistered)
        fixture.finishLaunching()
        XCTAssertEqual(fixture.actions, [.background])
    }

    func testDirectManualLaunchWithoutEventOpensTheCenterWithLoginItemEnabled() async throws {
        let fixture = try StartupFixture(event: nil, loginStatus: .enabled)
        XCTAssertEqual(fixture.loginItem.status, .enabled)
        fixture.finishLaunching()
        XCTAssertTrue(fixture.delegate.store.credentialsPending)
        XCTAssertEqual(fixture.actions, [.open])
    }

    func testFinderLaunchOpensTheCenterWithLoginItemEnabled() async throws {
        let fixture = try StartupFixture(event: openApplicationEvent(), loginStatus: .enabled)
        fixture.finishLaunching()
        XCTAssertEqual(fixture.actions, [.open])
        XCTAssertEqual(fixture.sheetWhenOpened, .credentialMigration)
    }

    func testDirectLaunchWithLoginItemAwaitingApprovalOpensTheCenter() async throws {
        let fixture = try StartupFixture(event: nil, loginStatus: .requiresApproval)
        fixture.finishLaunching()
        XCTAssertEqual(fixture.actions, [.open])
    }

    func testSceneConsumesOnePendingRequestWithoutAMenuLabel() async throws {
        let fixture = try StartupFixture(event: openApplicationEvent(), loginStatus: .notRegistered)
        fixture.finishLaunching(deliverWindowRequest: false)
        XCTAssertTrue(fixture.delegate.store.credentialsPending)
        XCTAssertTrue(fixture.actions.isEmpty)
        let firstRequest = try XCTUnwrap(fixture.delegate.pendingConnectionCenterRequest)
        XCTAssertFalse(fixture.delegate.applicationShouldHandleReopen(.shared, hasVisibleWindows: false))
        XCTAssertEqual(fixture.delegate.pendingConnectionCenterRequest, firstRequest)
        fixture.consumeWindowRequest()
        XCTAssertEqual(fixture.actions, [.open])
        XCTAssertNil(fixture.delegate.pendingConnectionCenterRequest)
        fixture.consumeWindowRequest()
        XCTAssertEqual(fixture.actions, [.open])

        XCTAssertFalse(fixture.delegate.applicationShouldHandleReopen(.shared, hasVisibleWindows: true))
        XCTAssertNotEqual(try XCTUnwrap(fixture.delegate.pendingConnectionCenterRequest), firstRequest)
        fixture.consumeWindowRequest()
        XCTAssertEqual(fixture.actions, [.open, .open])
    }

    func testReopenAfterBackgroundLoginRequestsTheCenterWithoutAMenuLabel() async throws {
        let event = openApplicationEvent()
        event.setAttribute(NSAppleEventDescriptor(boolean: true), forKeyword: AEKeyword(keyAELaunchedAsLogInItem))
        let fixture = try StartupFixture(event: event, loginStatus: .enabled)
        fixture.finishLaunching()
        XCTAssertNil(fixture.delegate.pendingConnectionCenterRequest)
        XCTAssertFalse(fixture.delegate.applicationShouldTerminateAfterLastWindowClosed(.shared))
        XCTAssertFalse(fixture.delegate.applicationShouldHandleReopen(.shared, hasVisibleWindows: false))
        fixture.consumeWindowRequest()
        XCTAssertEqual(fixture.actions, [.background, .open])
    }

    func testOnlyExactOpenURLRequestsOneWindow() async throws {
        let fixture = try StartupFixture(event: nil, loginStatus: .notRegistered)
        for link in ["beebridge-preview://open", "beebridge://open?code=x", "beebridge://open/",
                     "beebridge://open#x", "beebridge://x@open", "beebridge://open:80", "beebridge://other"] {
            fixture.delegate.application(.shared, open: [try XCTUnwrap(URL(string: link))])
            XCTAssertNil(fixture.delegate.pendingConnectionCenterRequest)
        }
        let link = try XCTUnwrap(URL(string: "beebridge://open"))
        fixture.delegate.application(.shared, open: [link])
        let first = try XCTUnwrap(fixture.delegate.pendingConnectionCenterRequest)
        fixture.delegate.application(.shared, open: [link])
        XCTAssertEqual(fixture.delegate.pendingConnectionCenterRequest, first)
        fixture.consumeWindowRequest()
        XCTAssertEqual(fixture.actions, [.open])
    }

    private func openApplicationEvent() -> NSAppleEventDescriptor {
        NSAppleEventDescriptor(eventClass: AEEventClass(kCoreEventClass), eventID: AEEventID(kAEOpenApplication),
                               targetDescriptor: nil, returnID: AEReturnID(kAutoGenerateReturnID),
                               transactionID: AETransactionID(kAnyTransactionID))
    }
}

@MainActor
private final class StartupFixture {
    enum Action { case background, open }

    let account: AccountFixture
    let route: ToolRouteFixture
    let installer: InstallerFixture
    let store: DesktopStore
    let event: NSAppleEventDescriptor?
    let loginItem: DesktopLoginItem
    var actions: [Action] = []
    var sheetWhenOpened: DesktopSheet?

    lazy var delegate = DesktopDelegate(
        store: store, currentLaunchEvent: { [unowned self] in self.event },
        stayInMenuBar: { [unowned self] in self.actions.append(.background) }
    )

    init(event: NSAppleEventDescriptor?, loginStatus: SMAppService.Status) throws {
        self.event = event
        self.loginItem = DesktopLoginItem(readStatus: { loginStatus }, register: {
            XCTFail("Startup must leave the login item untouched.")
        }, unregister: {
            XCTFail("Startup must leave the login item untouched.")
        })
        account = try AccountFixture()
        route = try ToolRouteFixture()
        installer = try InstallerFixture()
        let records = route.storage.appendingPathComponent("Desktop/state.json")
        let snapshot = AccountSnapshotFile(url: records.deletingLastPathComponent().appendingPathComponent("account.json"))
        try snapshot.save(AccountSnapshot(id: 41, name: "Synthetic startup", quota: 100, quotaPerUSD: 10, credentialID: UUID()))
        let legacy = LegacyCredentialStore(operations: .init(copy: { _, _ in
            XCTFail("Startup must defer reading the keychain until consent.")
            return errSecItemNotFound
        }, delete: { _ in
            XCTFail("Startup must defer deleting keychain items until consent.")
            return errSecItemNotFound
        }))
        store = DesktopStore(accounts: account.makeService(snapshotFile: snapshot), routes: route.service(),
                             installer: DesktopInstaller(dependencies: installer.dependencies),
                             stats: DesktopUsageService(cacheDirectory: nil, now: { Date() }) { _, _ in
                                 throw URLError(.notConnectedToInternet)
                             }, recordsURL: records, credentialMigration: CredentialMigration(
                                 home: route.home.path, storage: route.storage.path, environment: [:],
                                 legacy: legacy))
    }

    deinit { installer.remove() }

    func consumeWindowRequest() {
        delegate.openRequestedConnectionCenter {
            self.sheetWhenOpened = self.store.sheet
            self.actions.append(.open)
        }
    }

    func finishLaunching(deliverWindowRequest: Bool = true) {
        delegate.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
        if deliverWindowRequest { consumeWindowRequest() }
        XCTAssertTrue(account.requests.isEmpty)
    }
}
