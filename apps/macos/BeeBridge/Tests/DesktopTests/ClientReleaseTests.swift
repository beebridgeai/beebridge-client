import Foundation
import XCTest
@testable import BeeBridgeDesktop

final class ClientReleaseTests: XCTestCase {
    private func item(_ version: String = "0.1.0", _ build: String = "36",
                      tag: String? = nil, draft: Bool = false, prerelease: Bool = false,
                      assetName: String? = nil, digest: String? = nil) -> [String: Any] {
        let asset: [String: Any] = [
            "name": assetName ?? "BeeBridge-\(version)-build\(build)-macos-universal2.dmg",
            "digest": digest ?? "sha256:" + String(repeating: "b", count: 64),
            "size": 123, "state": "uploaded", "browser_download_url": "https://example.invalid"
        ]
        return ["tag_name": tag ?? "macos-v\(version)-build\(build)", "draft": draft,
                "prerelease": prerelease, "body": "更新", "assets": [asset]]
    }

    private func latest(_ items: [[String: Any]]) throws -> ClientRelease? {
        try ClientRelease.latest(in: JSONSerialization.data(withJSONObject: items))
    }

    func testSelectsLatestMacReleaseNumericallyAndConstructsItsOwnURL() throws {
        let release = try XCTUnwrap(latest([
            item("0.1.0", "99"), item("0.1.0", "100"), item("0.2.0", draft: true),
            item("0.3.0", prerelease: true), item("0.5.0", tag: "windows-v1.0.0-preview.1"),
            item("0.6.0", digest: "sha256:bad"), item("0.7.0", assetName: "wrong.dmg")
        ]))
        XCTAssertEqual(release.version.display, "0.1.0 (100)")
        XCTAssertEqual(release.url.absoluteString,
            "https://github.com/beebridgeai/beebridge-client/releases/download/macos-v0.1.0-build100/BeeBridge-0.1.0-build100-macos-universal2.dmg")
        XCTAssertEqual(try latest([item("0.10.0", "1"), item("0.9.9", "99")])?.version.version, "0.10.0")
    }

    func testRejectsInvalidOrAmbiguousAssets() throws {
        var duplicate = item()
        let assets = try XCTUnwrap(duplicate["assets"] as? [[String: Any]])
        duplicate["assets"] = assets + assets
        XCTAssertNil(try latest([duplicate, item("0.1", "1"), item("0.1.0", "-2"),
                                 item("0.1.0", "01"), item(tag: "macos-v0.1.0-build36/elsewhere")]))
        XCTAssertThrowsError(try ClientRelease.latest(in: Data("not json".utf8)))
    }

    func testPollingAndSingleVersionDeferral() {
        let time = Date()
        var schedule = ClientUpdateSchedule(lastAttempt: time, deferredTag: "tag", deferredUntil: time.addingTimeInterval(86400))
        XCTAssertFalse(schedule.due(at: time.addingTimeInterval(59), manual: true))
        XCTAssertTrue(schedule.due(at: time.addingTimeInterval(60), manual: true))
        XCTAssertFalse(schedule.due(at: time.addingTimeInterval(1799), manual: false))
        XCTAssertTrue(schedule.due(at: time.addingTimeInterval(1800), manual: false))
        XCTAssertTrue(schedule.muted("tag", at: time))
        XCTAssertFalse(schedule.muted("other", at: time))
        XCTAssertFalse(schedule.muted("tag", at: time.addingTimeInterval(86400)))
        schedule.retryAfter = time.addingTimeInterval(3600)
        XCTAssertFalse(schedule.due(at: time.addingTimeInterval(2000), manual: true))
    }

    func testOnlyGitHubReleaseAssetRedirectsCanCarrySignedQueries() throws {
        let release = try XCTUnwrap(latest([item()]))
        let allowed = URL(string: "https://release-assets.githubusercontent.com/github-production-release-asset/1?sig=fixture")
        XCTAssertTrue(release.download.permitsRedirect(from: release.url, to: allowed))
        XCTAssertFalse(release.download.permitsRedirect(from: release.url, to: URL(string: "https://example.org/github-production-release-asset/1")))
        XCTAssertFalse(release.download.permitsRedirect(from: release.url, to: URL(string: "https://release-assets.githubusercontent.com/elsewhere")))
        XCTAssertFalse(release.download.permitsRedirect(from: allowed, to: allowed))
    }
}

private final class UpdateFeedProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard request.url == ClientRelease.endpoint, request.value(forHTTPHeaderField: "Authorization") == nil else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let cached = request.value(forHTTPHeaderField: "If-None-Match") == "\"fixture\""
        let response = HTTPURLResponse(url: ClientRelease.endpoint, statusCode: cached ? 304 : 200,
                                       httpVersion: nil, headerFields: ["ETag": "\"fixture\""])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !cached {
            let digest = String(repeating: "c", count: 64)
            let content = """
            [{"draft":false,"prerelease":false,"tag_name":"macos-v0.1.0-build38","assets":[
            {"name":"BeeBridge-0.1.0-build38-macos-universal2.dmg","size":42,"state":"uploaded","digest":"sha256:\(digest)"}]}]
            """
            client?.urlProtocol(self, didLoad: Data(content.utf8))
        }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

extension ClientReleaseTests {
    @MainActor
    func testSuccessfulUpdateWaitsForDismissalBeforeTerminatingOnce() async throws {
        let suite = "BeeBridge.UpdateTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [UpdateFeedProtocol.self]
        let updates = ClientUpdateState(current: ClientVersion("0.1.0", build: "37"),
                                        service: ClientReleaseService(configuration: configuration),
                                        defaults: defaults)
        updates.check(manual: true)
        for _ in 0..<200 where updates.checking { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(updates.showDetails)
        XCTAssertEqual(updates.release?.version.build, 38)

        updates.remindLater()
        updates.detailsDismissed()
        XCTAssertEqual(updates.release?.version.build, 38)
        updates.check(manual: true)
        XCTAssertTrue(updates.showDetails)

        var terminations = 0
        updates.replacementLaunched { terminations += 1 }
        XCTAssertFalse(updates.showDetails)
        updates.check(manual: true)
        XCTAssertFalse(updates.showDetails)
        XCTAssertEqual(terminations, 0)
        updates.detailsDismissed()
        XCTAssertEqual(terminations, 1)
        XCTAssertNil(updates.release)
        XCTAssertFalse(updates.highlighted)
        updates.detailsDismissed()
        XCTAssertEqual(terminations, 1)
    }

    func testNoCredentialsAndConditionalRequest() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [UpdateFeedProtocol.self]
        let service = ClientReleaseService(configuration: configuration)
        let first = try await service.fetch()
        let second = try await service.fetch()
        XCTAssertEqual(first?.version.build, 38)
        XCTAssertEqual(first, second)
    }
}
