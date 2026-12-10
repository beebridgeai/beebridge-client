import XCTest
@testable import BeeBridgeDesktop

final class CoreRecordsTests: XCTestCase {
    func testLegacyExplicitAndCurrentFollowBindingsRoundTrip() throws {
        let old = Data(#"{"events":[],"bindings":{"3":{"codex":{"keyID":8,"model":"legacy-model"}},"5":{"codex":{"keyID":9}}}}"#.utf8)
        var records = try JSONDecoder().decode(LocalRecords.self, from: old)
        XCTAssertEqual(records.binding(accountID: 3, tool: .codex), .init(keyID: 8, model: "legacy-model"))
        XCTAssertEqual(records.binding(accountID: 5, tool: .codex), .init(keyID: 9, model: nil))
        records.remember(accountID: 3, tool: .codex, binding: .init(keyID: 8, model: nil))
        let data = try JSONEncoder().encode(records)
        XCTAssertEqual(try JSONDecoder().decode(LocalRecords.self, from: data).binding(accountID: 3, tool: .codex),
                       .init(keyID: 8, model: nil))
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("legacy-model"))
    }

    func testRoundTripAndAccountIsolation() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("state.json")
        var state = try LocalRecords.load(from: url)
        state.remember(accountID: 3, tool: .codex, binding: .init(keyID: 8, model: "model-a"))
        state.remember(accountID: 5, tool: .claude, binding: .init(keyID: 9, model: "model-b"))
        state.record(.init(date: Date(), tool: .codex, from: .official, to: .bee, detail: "配置已写入"))
        try state.save(to: url)
        var loaded = try LocalRecords.load(from: url)
        XCTAssertEqual(loaded.events.map(\.to), [.bee]); XCTAssertNil(loaded.binding(accountID: 5, tool: .codex))
        XCTAssertEqual(loaded.binding(accountID: 3, tool: .codex)?.keyID, 8)
        loaded.forget(accountID: 3)
        XCTAssertNil(loaded.binding(accountID: 3, tool: .codex)); XCTAssertEqual(loaded.binding(accountID: 5, tool: .claude)?.keyID, 9)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber, 0o600)
    }
}
