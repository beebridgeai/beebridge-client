import CryptoKit
import Foundation
import XCTest
@testable import BeeBridgeDesktop
#if SWIFT_PACKAGE
import CredentialVault
#endif

final class WorkBuddyTests: XCTestCase {
    private let key = "sk-synthetic-fixture-workbuddy-test"

    private final class Fixture {
        let home = "/private/tmp/beebridge-workbuddy-" + UUID().uuidString
        init() throws {
            try FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
        }
        deinit { try? FileManager.default.removeItem(atPath: home) }

        func library(environment: [String: String] = [:], interrupt: RouteCheckpoint? = nil) -> WorkBuddyModelLibrary {
            WorkBuddyModelLibrary(home: home, storage: home + "/records", secrets: .file(FileCredentialVault(home: home)),
                environment: environment, checkpoint: { if $0 == interrupt { throw RouteProblem.interrupted } })
        }

        func read() throws -> RouteFileRead {
            try RouteDirectory.open(home + "/.workbuddy")?.read("models.json") ?? .missing
        }

        func write(_ source: String) throws {
            let directory = try XCTUnwrap(RouteDirectory.open(home + "/.workbuddy", create: true))
            try directory.replace("models.json", with: .init(Data(source.utf8), mode: 0o600), expected: read())
        }
    }

    func testCreateChangeAndRestoreAbsentFile() async throws {
        let fixture = try Fixture()
        let library = fixture.library()
        let first = try await library.apply(models: ["chat"], key: key, tools: [], expecting: library.inspect())
        XCTAssertEqual(first.managed, ["chat"])
        XCTAssertEqual(first.configurationLabel, "已配置 1 个蜂桥模型")
        let second = try await library.apply(models: ["other"], key: key + "2", tools: ["other"], expecting: first)
        let version = try fixture.read().version
        XCTAssertEqual(version.mode, 0o600)
        let data = try XCTUnwrap(version.bytes)
        let models = try XCTUnwrap((JSONSerialization.jsonObject(with: data) as? [String: [[String: Any]]])?["models"])
        XCTAssertEqual(models.count, 1)
        XCTAssertEqual(models.first?["id"] as? String, "other")
        XCTAssertEqual(models.first?["url"] as? String, WorkBuddyModelLibrary.endpoint)
        XCTAssertEqual(models.first?["apiKey"] as? String, key + "2")
        XCTAssertEqual(models.first?["supportsToolCall"] as? Bool, true)
        let journal = try XCTUnwrap(RouteDirectory.open(fixture.home + "/records")?.read("models-v1").version.bytes)
        XCTAssertNil(journal.range(of: Data(key.utf8)))
        let restored = try await fixture.library().restore(expecting: second)
        XCTAssertTrue(restored.managed.isEmpty)
        XCTAssertEqual(restored.configurationLabel, "官方默认")
        XCTAssertEqual(try fixture.read(), .missing)
    }

    func testPreservesUnrelatedEditsAndRejectsStalePreview() async throws {
        let fixture = try Fixture()
        let library = fixture.library()
        let source = #"{"other":{"models":[1,2]},"models": [ {"id":"用户","n":2.7000e+30} ], "x":1}"#
        try fixture.write(source)
        let applied = try await library.apply(models: ["chat"], key: key, tools: [], expecting: library.inspect())
        let saved = String(decoding: try XCTUnwrap(fixture.read().version.bytes), as: UTF8.self)
        try fixture.write(saved.replacingOccurrences(of: #""x":1"#, with: #""x":2"#))
        do {
            _ = try await library.restore(expecting: applied)
            XCTFail("Stale restore")
        } catch is RouteProblem {}
        let current = await library.inspect()
        _ = try await library.restore(expecting: current)
        let expected = source.replacingOccurrences(of: #""x":1"#, with: #""x":2"#)
        XCTAssertEqual(try fixture.read().version.bytes, Data(expected.utf8))
    }

    func testPreservesTopLevelArrayAndRejectsArraysForClaude() async throws {
        let fixture = try Fixture()
        let source = #" [ {"id":"user","extra":[0,1]} ] "#
        try fixture.write(source)
        let library = fixture.library()
        let status = try await library.apply(models: ["chat"], key: key, tools: [], expecting: library.inspect())
        let bytes = try XCTUnwrap(fixture.read().version.bytes)
        let models = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [[String: Any]])
        XCTAssertEqual(models.count, 2)
        _ = try await library.restore(expecting: status)
        XCTAssertEqual(try fixture.read().version.bytes, Data(source.utf8))
        do {
            _ = try RouteValue.parse(bytes, for: .claude)
            XCTFail("Claude settings must remain objects")
        } catch is RouteProblem {}
    }

    func testRefusesCollisionsAndChangedManagedItem() async throws {
        let fixture = try Fixture()
        let library = fixture.library()
        try fixture.write(#"{"models":[{"id":"user"}]}"#)
        let initial = await library.inspect()
        do {
            _ = try await library.apply(models: ["user"], key: key, tools: ["user"], expecting: initial)
            XCTFail("Replaced a user model")
        } catch is RouteProblem {}
        _ = try await library.apply(models: ["chat"], key: key, tools: [], expecting: initial)
        let saved = String(decoding: try XCTUnwrap(fixture.read().version.bytes), as: UTF8.self)
        try fixture.write(saved.replacingOccurrences(of: key, with: key + "-changed"))
        let changed = await library.inspect()
        XCTAssertFalse(changed.canEdit)
        XCTAssertTrue(changed.managed.isEmpty)
        XCTAssertEqual(changed.configurationLabel, "配置待核对")
    }

    func testSelectAllIncludesToolsEvenWhenAllModelsAreAlreadySelected() async throws {
        let fixture = try Fixture()
        try fixture.write(#"{"models":[{"id":"manual","supportsToolCall":false}]}"#)
        let library = fixture.library()
        let initial = await library.inspect()
        let ids = (1...65).map { "chat-\($0)" }
        XCTAssertEqual(initial.configurationLabel, "官方默认")
        let all = WorkBuddySelection.all(ids + ["manual"], excluding: initial.unmanaged)
        XCTAssertEqual(all.models, Set(ids))
        XCTAssertEqual(all.tools, Set(ids))
        var partial = all
        partial.tools.remove("chat-2")
        XCTAssertNotEqual(partial, all)
        let previous = try await library.apply(models: ids, key: key, tools: partial.tools, expecting: initial)
        let updated = try await library.apply(models: ids, key: key, tools: all.tools, expecting: previous)
        XCTAssertEqual(updated.tools, Set(ids))
        XCTAssertEqual(updated.unmanaged, ["manual"])
        XCTAssertEqual(updated.configurationLabel, "已配置 65 个蜂桥模型")
        XCTAssertEqual(WorkBuddySelection.all(["manual"], excluding: initial.unmanaged), WorkBuddySelection())
    }

    func testBatchSwitchRotatesKeyAndPreservesUnrelatedChanges() async throws {
        let fixture = try Fixture()
        let library = fixture.library()
        let source = #"{"models":[{"id":"manual","n":2.50e-1} ],"custom":true}"#
        try fixture.write(source)
        let initial = await library.inspect()
        for invalid in [[], ["a", "a"], ["a", "manual"]] {
            do {
                _ = try await library.apply(models: invalid, key: key, tools: [], expecting: initial)
                XCTFail("Invalid batch")
            } catch is RouteProblem {}
            XCTAssertEqual(try fixture.read().version.bytes, Data(source.utf8))
        }
        let ids = (1...75).map { "chat-\($0)" }
        let first = try await library.apply(models: ids, key: key, tools: ["chat-2"], expecting: initial)
        XCTAssertEqual(first.managed, ids)
        XCTAssertEqual(first.tools, ["chat-2"])
        XCTAssertEqual(first.unmanaged, ["manual"])
        let saved = String(decoding: try XCTUnwrap(fixture.read().version.bytes), as: UTF8.self)
        try fixture.write(saved.replacingOccurrences(of: "2.50e-1", with: "1.2300e+7"))
        let second = try await fixture.library().apply(models: ["chat-2", "new"], key: key + "2", tools: ["new"],
                                                       expecting: library.inspect())
        XCTAssertEqual(second.managed, ["chat-2", "new"])
        XCTAssertEqual(second.tools, ["new"])
        let data = try XCTUnwrap(fixture.read().version.bytes)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let models = try XCTUnwrap(json["models"] as? [[String: Any]])
        XCTAssertEqual(models.compactMap { $0["id"] as? String }, ["manual", "chat-2", "new"])
        for model in models.dropFirst() {
            XCTAssertEqual(model["name"] as? String, "蜂桥")
            XCTAssertEqual(model["apiKey"] as? String, key + "2")
        }
        _ = try await library.restore(expecting: second)
        XCTAssertEqual(try fixture.read().version.bytes, Data(source.replacingOccurrences(of: "2.50e-1", with: "1.2300e+7").utf8))
    }

    func testUpgradesBuild24BindingAndRestoresItsBaseline() async throws {
        struct OldBinding: Encodable {
            let id, fingerprint: String
            let original: RouteFileVersion
            let applied: String
        }
        struct OldRecord: Encodable { let current: OldBinding }
        let fixture = try Fixture()
        let entry = RouteValue.object(["id": .string("legacy"), "name": .string("蜂桥 · legacy"),
            "url": .string(WorkBuddyModelLibrary.endpoint), "apiKey": .string(key), "vendor": .string("Custom"),
            "supportsToolCall": .bool(true), "supportsImages": .bool(false), "supportsReasoning": .bool(false)])
        let bytes = entry.jsonFragment
        try fixture.write(#"{"models":[\#(String(decoding: bytes, as: UTF8.self))]}"#)
        let old = OldBinding(id: "legacy", fingerprint: routeDigest(bytes), original: .init(),
                             applied: try fixture.read().version.digest)
        let scope = "workbuddy-" + routeDigest(Data((fixture.home + "/.workbuddy").utf8))
        let journalKey = SymmetricKey(size: .bits256)
        let secrets = RouteSecrets.file(FileCredentialVault(home: fixture.home))
        try secrets.add(journalKey.withUnsafeBytes { Data($0) }, .journalKey, scope)
        let data = try JSONEncoder().encode(OldRecord(current: old))
        let sealed = try XCTUnwrap(AES.GCM.seal(data, using: journalKey,
            authenticating: RouteJournal.associatedData(scope: scope, name: "models-v1")).combined)
        let directory = try XCTUnwrap(RouteDirectory.open(fixture.home + "/records", create: true))
        try directory.replace("models-v1", with: .init(sealed, mode: 0o600), expected: .missing)
        let library = fixture.library()
        let status = await library.inspect()
        XCTAssertEqual(status.managed, ["legacy"])
        XCTAssertEqual(status.tools, ["legacy"])
        let expanded = try await library.apply(models: ["legacy", "new"], key: key, tools: status.tools, expecting: status)
        XCTAssertEqual(expanded.managed, ["legacy", "new"])
        _ = try await fixture.library().restore(expecting: expanded)
        XCTAssertEqual(try fixture.read(), .missing)
    }

    func testInvalidFilesAndCustomDirectoriesAreReadOnly() async throws {
        let fixture = try Fixture()
        for source in [#"{"models":{} }"#, #"{"models":[],"models":[]}"#, #"{"models":[{"id":"a"},{"id":"a"}]}"#] {
            try fixture.write(source)
            let status = await fixture.library().inspect()
            XCTAssertFalse(status.canEdit)
        }
        try fixture.write(#"{"models":[]}"#)
        for name in ["CODEBUDDY_CONFIG_DIR", "WORKBUDDY_CONFIG_DIR", "WORKBUDDY_DATA_FOLDER_NAME"] {
            let status = await fixture.library(environment: [name: "alternate"]).inspect()
            XCTAssertFalse(status.canEdit)
        }
    }

    func testInterruptedSwitchAndRestoreUsePublishedVersion() async throws {
        for point in [RouteCheckpoint.prepared, .staged, .replaced] {
            let fixture = try Fixture()
            let library = fixture.library()
            let before = try await library.apply(models: ["a"], key: key, tools: [], expecting: library.inspect())
            do {
                _ = try await fixture.library(interrupt: point).apply(models: ["b", "c"], key: key, tools: ["b"], expecting: before)
                XCTFail("Expected interruption")
            } catch is RouteProblem {}
            let recovered = await fixture.library().inspect()
            XCTAssertEqual(recovered.managed, point == .replaced ? ["b", "c"] : ["a"])
            do {
                _ = try await fixture.library(interrupt: point).restore(expecting: recovered)
                XCTFail("Expected interruption")
            } catch is RouteProblem {}
            let restored = await fixture.library().inspect()
            XCTAssertTrue(restored.canEdit)
            XCTAssertEqual(restored.managed, point == .replaced ? [] : ["a"])
        }
    }

    func testChatCatalogRequiresExactProtocolAndKeyAccess() throws {
        let catalog = #"{"data":[{"id":"chat","supported_endpoint_types":["openai"]},{"id":"images","supported_endpoint_types":["openai","image-generation"]},{"id":"responses","supported_endpoint_types":["openai-response"]},{"id":"fallback"}]}"#
        let pricing = AccountProtocolPricing(data: Data(#"{"success":true,"data":[{"model_name":"fallback","supported_endpoint_types":["openai"]},{"model_name":"unlisted","supported_endpoint_types":["openai"]}]}"#.utf8))
        let list = try AccountKeyModelCatalog(data: Data(catalog.utf8), key: key, requireValidMetadata: true)
        XCTAssertEqual(list.workBuddyModels(fallback: pricing), ["chat", "fallback"])
        XCTAssertEqual(list.workBuddyModels(fallback: nil), ["chat"])
        let bad = #"{"supported_endpoint":{"openai":{"method":"POST","path":"/v1/responses"}},"data":[{"id":"chat","supported_endpoint_types":["openai"]}]}"#
        let mismatched = try AccountKeyModelCatalog(data: Data(bad.utf8), key: key)
        XCTAssertTrue(mismatched.workBuddyModels(fallback: nil).isEmpty)
    }

    func testImageHandoffRequiresValidSizeAndSignature() async throws {
        for architecture in InstallerArchitecture.allCases {
            let fixture = try InstallerFixture(architecture, temporaryDirectory: URL(fileURLWithPath: "/private/tmp"))
            defer { fixture.remove() }
            let trace = InstallerTrace<String>()
            var dependencies = fixture.dependencies
            let stages = InstallerTrace<InstallProgress>()
            dependencies.download = { source, destination, progress in
                let size = try XCTUnwrap(source.exactSize)
                progress(.init(receivedBytes: size / 2, totalBytes: size))
                XCTAssertTrue(source.permits(source.url))
                XCTAssertFalse(source.acceptsSize(size - 1))
                try Data().write(to: destination)
                let file = try FileHandle(forWritingTo: destination)
                defer { try? file.close() }
                try file.truncate(atOffset: UInt64(size))
                trace.append("download")
            }
            dependencies.validateDiskImage = { _, identity, arch, _ in
                XCTAssertEqual(identity, .workBuddy)
                XCTAssertEqual(arch, architecture)
                trace.append("verify")
            }
            dependencies.quarantine = { _, origin in
                XCTAssertEqual(origin, InstallerSources.workBuddyPage)
                trace.append("quarantine")
            }
            dependencies.handoff = { handoff, file in
                XCTAssertEqual(handoff, .diskImage)
                XCTAssertEqual(file.lastPathComponent, "WorkBuddy.dmg")
                trace.append("open")
            }
            try await DesktopInstaller(dependencies: dependencies).installWorkBuddy(onProgress: { stages.append($0) })
            let size = try XCTUnwrap(InstallerSources.workBuddyImage(architecture).exactSize)
            XCTAssertEqual(stages.values[1].download, .init(receivedBytes: 0, totalBytes: size))
            XCTAssertEqual(stages.values[2].download, .init(receivedBytes: size / 2, totalBytes: size))
            XCTAssertNil(stages.values[3].download)
            dependencies.validateDiskImage = { _, _, _, _ in throw InstallerError.invalidSignature }
            do {
                try await DesktopInstaller(dependencies: dependencies).installWorkBuddy(onProgress: { _ in })
                XCTFail("Untrusted image")
            } catch InstallerError.invalidSignature {}
            XCTAssertEqual(trace.values, ["download", "verify", "quarantine", "open", "download"])
        }
    }

    func testDesktopImagesAndSignatureAreProductSpecific() {
        for architecture in InstallerArchitecture.allCases {
            let asset = InstallerSources.workBuddyImage(architecture)
            XCTAssertTrue(asset.url.path.contains(architecture == .arm64 ? "darwin-arm64" : "darwin-x64"))
            XCTAssertEqual(asset.url.pathExtension, "dmg")
            XCTAssertTrue(InstallerCodeIdentity.workBuddy.requirement.contains("FN2V63AD2J"))
            XCTAssertEqual(InstallerCodeIdentity.workBuddy.identifiers, ["com.tencent.workbuddy.mac"])
        }
    }
}
