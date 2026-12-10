import Foundation
import XCTest
@testable import BeeBridgeDesktop

final class InstallerClaudeTerminationTests: XCTestCase {
    @MainActor
    func testWaitHandlesClaudeExitingDuringObserverRegistration() async throws {
        let fixture = try InstallerFixture()
        defer { fixture.remove() }
        let application = ClaudeProcesses(count: 1)
        var dependencies = application.dependencies(fixture.dependencies)
        dependencies.observeApplicationTerminations = { handler in
            let stop = application.observe(handler)
            application.terminate()
            return stop
        }
        let installer = DesktopInstaller(dependencies: dependencies)
        let running = await installer.isClaudeDesktopRunning()
        XCTAssertTrue(running)
        try await installer.waitForClaudeDesktopTermination()
        let stillRunning = await installer.isClaudeDesktopRunning()
        XCTAssertFalse(stillRunning)
        XCTAssertEqual(application.removedObservers, 1)
    }

    @MainActor
    func testWaitFiltersBundleAndRequiresAllClaudeDesktopInstancesToExit() async throws {
        let fixture = try InstallerFixture()
        defer { fixture.remove() }
        let application = ClaudeProcesses(count: 2)
        let checked = expectation(description: "running state checked")
        checked.expectedFulfillmentCount = 2
        let completed = expectation(description: "exit observed")
        let installer = DesktopInstaller(dependencies: application.dependencies(fixture.dependencies))
        application.didQuery = { checked.fulfill() }
        let operation = Task {
            try await installer.waitForClaudeDesktopTermination()
            completed.fulfill()
        }
        defer { operation.cancel() }

        application.whenObserving = {
            application.sendTermination("com.anthropic.claude-code")
        }
        await fulfillment(of: [application.observing], timeout: 3)
        application.terminate()
        await fulfillment(of: [checked], timeout: 3)
        XCTAssertEqual(application.removedObservers, 0)
        application.didQuery = nil
        application.terminate()
        application.sendTermination(ClaudeProcesses.bundleID)
        await fulfillment(of: [completed], timeout: 3)
        try await operation.value
        XCTAssertEqual(application.removedObservers, 1)
    }

    @MainActor
    func testCancellingPendingWaitUnsubscribesAndAllowsAnotherWait() async throws {
        let fixture = try InstallerFixture()
        defer { fixture.remove() }
        let application = ClaudeProcesses(count: 1)
        let installer = DesktopInstaller(dependencies: application.dependencies(fixture.dependencies))
        let cancelled = expectation(description: "wait cancelled")
        let operation = Task {
            defer { cancelled.fulfill() }
            try await installer.waitForClaudeDesktopTermination()
        }
        defer { operation.cancel() }
        await fulfillment(of: [application.observing], timeout: 3)
        operation.cancel()
        await fulfillment(of: [cancelled], timeout: 3)
        do {
            try await operation.value
            XCTFail("Cancelled wait returned successfully")
        } catch is CancellationError {}
        XCTAssertEqual(application.removedObservers, 1)
        let running = await installer.isClaudeDesktopRunning()
        XCTAssertTrue(running)

        application.terminate()
        try await installer.waitForClaudeDesktopTermination()
        XCTAssertEqual(application.removedObservers, 2)
    }
}

@MainActor
private final class ClaudeProcesses {
    static let bundleID = "com.anthropic.claudefordesktop"
    let observing = XCTestExpectation(description: "termination observer registered")
    var whenObserving: (() -> Void)?
    var didQuery: (() -> Void)?
    private(set) var removedObservers = 0
    private var count: Int
    private var handler: (@Sendable (String) -> Void)?

    init(count: Int) { self.count = count }

    func dependencies(_ base: InstallerDependencies) -> InstallerDependencies {
        var dependencies = base
        dependencies.isApplicationRunning = { identifier in
            XCTAssertEqual(identifier, Self.bundleID)
            self.didQuery?()
            return self.count > 0
        }
        dependencies.observeApplicationTerminations = { self.observe($0) }
        return dependencies
    }

    func observe(_ callback: @escaping @Sendable (String) -> Void) -> (() -> Void) {
        XCTAssertNil(handler)
        handler = callback
        if removedObservers == 0 {
            whenObserving?()
            observing.fulfill()
        }
        return {
            self.removedObservers += 1
            self.handler = nil
        }
    }

    func terminate() {
        count -= 1
        sendTermination(Self.bundleID)
    }

    func sendTermination(_ bundleID: String) {
        handler?(bundleID)
    }
}
