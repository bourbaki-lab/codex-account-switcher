import Foundation
import XCTest
@testable import CodexAccountSwitcherCore

@MainActor
final class LocalProjectStateTransferTests: XCTestCase {
    func testNewAccountKeepsProjectsPinsAssignmentsAndRekeysLocalSections() throws {
        let fixture = try fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let before = try ProjectStateFixtures.read(fixture.paths)
        let plan = try XCTUnwrap(fixture.transfer.prepare(sourceAuthentication: ProjectStateFixtures.auth("a"), targetAuthentication: ProjectStateFixtures.auth("b")))
        try fixture.transfer.apply(plan, requireStopped: {})
        let staged = try ProjectStateFixtures.read(fixture.paths)
        XCTAssertEqual(staged["unrelated-global"] as? String, "keep-global")
        XCTAssertTrue(NSDictionary(dictionary: before["electron-persisted-atom-state"] as! [String: Any])
            .isEqual(to: staged["electron-persisted-atom-state"] as! [String: Any]))
        XCTAssertEqual(try AtomicFileWriter().permissions(of: plan.backupDirectory.appending(path: "global-state.before.json")), 0o600)
        try ProjectStateFixtures.select("b", paths: fixture.paths)
        try fixture.transfer.verify(plan)
        let current = try ProjectStateFixtures.read(fixture.paths)
        XCTAssertEqual((current["local-projects"] as? [String: Any])?.count, 2)
        XCTAssertEqual(current["pinned-project-ids"] as? [String], ["p1"])
        let atoms = current[LocalProjectStateTransfer.atomsKey] as! [String: Any]
        XCTAssertNil(atoms["cloud-account-secret"])
        let sections = atoms[LocalProjectStateTransfer.sectionsKey] as! [String: Any]
        let bucket = sections["account-b"] as! [String: Any]
        let rows = bucket["sections"] as! [[String: Any]]
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows[0]["itemKeys"] as? [String], ["codex:thread:t1"])
        XCTAssertNil(sections["account-a"])
    }

    func testExistingTargetKeepsCloudAndOtherAccountSnapshots() throws {
        let fixture = try fixture(existingTarget: true)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let before = try ProjectStateFixtures.read(fixture.paths)
        let oldRenderer = before[LocalProjectStateTransfer.rendererKey] as! [String: Any]
        let oldInactive = oldRenderer["inactive"] as! [String: Any]
        let plan = try XCTUnwrap(fixture.transfer.prepare(sourceAuthentication: ProjectStateFixtures.auth("a"), targetAuthentication: ProjectStateFixtures.auth("b")))
        try fixture.transfer.apply(plan, requireStopped: {})
        let staged = try ProjectStateFixtures.read(fixture.paths)
        let renderer = staged[LocalProjectStateTransfer.rendererKey] as! [String: Any]
        let inactive = renderer["inactive"] as! [String: Any]
        XCTAssertTrue(NSDictionary(dictionary: oldInactive[ProjectStateFixtures.owner("c")] as! [String: Any])
            .isEqual(to: inactive[ProjectStateFixtures.owner("c")] as! [String: Any]))
        try ProjectStateFixtures.select("b", paths: fixture.paths)
        try fixture.transfer.verify(plan)
        let current = try ProjectStateFixtures.read(fixture.paths)
        let atoms = current[LocalProjectStateTransfer.atomsKey] as! [String: Any]
        XCTAssertEqual(atoms["cloud-account-secret"] as? String, "cloud-b")
        XCTAssertEqual(atoms["unified-sidebar-pinned-order-v1"] as? [String], ["codex:thread:t1", "chatgpt:page:target-page"])
        let assignments = current["thread-project-assignments"] as! [String: Any]
        XCTAssertNotNil(assignments["cloud-thread"])
        XCTAssertNil(assignments["stale-local-thread"])
        let mapping = current["app-server-project-id-by-legacy-project-id-by-host"] as! [String: Any]
        XCTAssertNotNil(mapping["remote:target-host"])
        XCTAssertEqual(mapping["local"] as? [String: String], ["p1": "server-p1"])
    }

    func testRoundTripPropagatesUnpinRemovalAndReclassification() throws {
        let fixture = try fixture(existingTarget: true)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        for (from, to) in [("a", "b"), ("b", "c"), ("c", "a")] {
            let plan = try XCTUnwrap(fixture.transfer.prepare(sourceAuthentication: ProjectStateFixtures.auth(from), targetAuthentication: ProjectStateFixtures.auth(to)))
            try fixture.transfer.apply(plan, requireStopped: {})
            try ProjectStateFixtures.select(to, paths: fixture.paths)
            try fixture.transfer.verify(plan)
            if to == "b" {
                var state = try ProjectStateFixtures.read(fixture.paths)
                var projects = state["local-projects"] as! [String: Any]
                projects.removeValue(forKey: "p1")
                state["local-projects"] = projects
                state["pinned-project-ids"] = [String]()
                state["project-order"] = ["p2"]
                state["sidebar-project-thread-orders"] = ["p2": ["t1"]]
                state["thread-project-assignments"] = ["t1": ["projectKind": "local", "projectId": "p2"]]
                var atoms = state[LocalProjectStateTransfer.atomsKey] as! [String: Any]
                atoms["unified-sidebar-pinned-order-v1"] = [String]()
                state[LocalProjectStateTransfer.atomsKey] = atoms
                try ProjectStateFixtures.write(state, paths: fixture.paths)
            }
        }
        let final = try ProjectStateFixtures.read(fixture.paths)
        XCTAssertEqual(Set((final["local-projects"] as! [String: Any]).keys), ["p2"])
        XCTAssertEqual(final["pinned-project-ids"] as? [String], [])
        XCTAssertEqual((final["thread-project-assignments"] as! [String: [String: String]])["t1"]?["projectId"], "p2")
    }

    func testShutdownArchivesSourceAndLatestChangesAreUsed() throws {
        let fixture = try fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        var state = try ProjectStateFixtures.read(fixture.paths)
        state["pinned-project-ids"] = ["p1", "p2"]
        try ProjectStateFixtures.write(state, paths: fixture.paths)
        try ProjectStateFixtures.select(nil, paths: fixture.paths)
        let plan = try XCTUnwrap(fixture.transfer.prepare(sourceAuthentication: ProjectStateFixtures.auth("a"), targetAuthentication: ProjectStateFixtures.auth("b")))
        try fixture.transfer.apply(plan, requireStopped: {})
        try ProjectStateFixtures.select("b", paths: fixture.paths)
        try fixture.transfer.verify(plan)
        XCTAssertEqual(try ProjectStateFixtures.read(fixture.paths)["pinned-project-ids"] as? [String], ["p1", "p2"])
    }

    func testConcurrentWriterOrRunningAppPreventsMutation() throws {
        let fixture = try fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let plan = try XCTUnwrap(fixture.transfer.prepare(sourceAuthentication: ProjectStateFixtures.auth("a"), targetAuthentication: ProjectStateFixtures.auth("b")))
        XCTAssertThrowsError(try fixture.transfer.apply(plan, requireStopped: { throw SwitcherError.officialAppQuitTimedOut }))
        var state = try ProjectStateFixtures.read(fixture.paths)
        state["concurrent-setting"] = true
        try ProjectStateFixtures.write(state, paths: fixture.paths)
        let changed = try Data(contentsOf: fixture.paths.codexHome.appending(path: ".codex-global-state.json"))
        XCTAssertThrowsError(try fixture.transfer.apply(plan, requireStopped: {}))
        XCTAssertEqual(try Data(contentsOf: fixture.paths.codexHome.appending(path: ".codex-global-state.json")), changed)
    }

    func testRollbackBeforeLaunchRestoresExactMainAndFallback() throws {
        let fixture = try fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let backup = fixture.paths.codexHome.appending(path: ".codex-global-state.json.bak")
        try Data("previous fallback".utf8).write(to: backup)
        let plan = try XCTUnwrap(fixture.transfer.prepare(sourceAuthentication: ProjectStateFixtures.auth("a"), targetAuthentication: ProjectStateFixtures.auth("b")))
        try fixture.transfer.apply(plan, requireStopped: {})
        try fixture.transfer.rollback(plan, requireStopped: {})
        XCTAssertEqual(try Data(contentsOf: fixture.paths.codexHome.appending(path: ".codex-global-state.json")), plan.before)
        XCTAssertEqual(try Data(contentsOf: backup), Data("previous fallback".utf8))
    }

    func testRollbackAfterLaunchKeepsUnrelatedNewSettingsAndSource() throws {
        let fixture = try fixture(existingTarget: true)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let plan = try XCTUnwrap(fixture.transfer.prepare(sourceAuthentication: ProjectStateFixtures.auth("a"), targetAuthentication: ProjectStateFixtures.auth("b")))
        try fixture.transfer.apply(plan, requireStopped: {})
        try ProjectStateFixtures.select("b", paths: fixture.paths)
        var state = try ProjectStateFixtures.read(fixture.paths)
        state["new-preference"] = "keep"
        var atoms = state[LocalProjectStateTransfer.atomsKey] as! [String: Any]
        atoms["new-account-setting"] = "keep-too"
        state[LocalProjectStateTransfer.atomsKey] = atoms
        try ProjectStateFixtures.write(state, paths: fixture.paths)
        try fixture.transfer.rollback(plan, requireStopped: {})
        let rolled = try ProjectStateFixtures.read(fixture.paths)
        XCTAssertEqual(rolled["new-preference"] as? String, "keep")
        XCTAssertEqual((rolled[LocalProjectStateTransfer.atomsKey] as! [String: Any])["new-account-setting"] as? String, "keep-too")
        XCTAssertEqual(rolled["pinned-project-ids"] as? [String], ["old-p"])
        try ProjectStateFixtures.select("a", paths: fixture.paths)
        XCTAssertEqual(try ProjectStateFixtures.read(fixture.paths)["pinned-project-ids"] as? [String], ["p1"])
    }

    func testVerifierRejectsWrongOwnerAndLostClassifications() throws {
        let fixture = try fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let plan = try XCTUnwrap(fixture.transfer.prepare(sourceAuthentication: ProjectStateFixtures.auth("a"), targetAuthentication: ProjectStateFixtures.auth("b")))
        try fixture.transfer.apply(plan, requireStopped: {})
        XCTAssertThrowsError(try fixture.transfer.verify(plan))
        try ProjectStateFixtures.select("b", paths: fixture.paths)
        let valid = try ProjectStateFixtures.read(fixture.paths)
        for key in ["local-projects", "pinned-project-ids", "thread-project-assignments"] {
            var broken = valid
            broken.removeValue(forKey: key)
            try ProjectStateFixtures.write(broken, paths: fixture.paths)
            XCTAssertThrowsError(try fixture.transfer.verify(plan), key)
        }
    }

    func testUnknownSchemaIdentityAndMissingSourceFailClosed() throws {
        let fixture = try fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        XCTAssertThrowsError(try fixture.transfer.prepare(sourceAuthentication: ProjectStateFixtures.auth("c"), targetAuthentication: ProjectStateFixtures.auth("b")))
        XCTAssertThrowsError(try fixture.transfer.prepare(sourceAuthentication: ProjectStateFixtures.auth("a"), targetAuthentication: TestFixtures.authentication("invalid")))
        var state = try ProjectStateFixtures.read(fixture.paths)
        state[LocalProjectStateTransfer.rendererKey] = ["owner": NSNull(), "inactive": [:]]
        try ProjectStateFixtures.write(state, paths: fixture.paths)
        XCTAssertThrowsError(try fixture.transfer.prepare(sourceAuthentication: ProjectStateFixtures.auth("a"), targetAuthentication: ProjectStateFixtures.auth("b")))
    }

    func testLegacyAndMissingStateRemainUnmodified() throws {
        let fixture = try fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        try ProjectStateFixtures.write(["local-projects": [:]], paths: fixture.paths)
        XCTAssertNil(try fixture.transfer.prepare(sourceAuthentication: Data(), targetAuthentication: Data()))
        try FileManager.default.removeItem(at: fixture.paths.codexHome.appending(path: ".codex-global-state.json"))
        XCTAssertNil(try fixture.transfer.prepare(sourceAuthentication: Data(), targetAuthentication: Data()))
    }

    /// Opt-in read-only compatibility check uses a copied live settings file. Only
    /// fake credentials are supplied; this test never opens the live CODEX_HOME.
    func testCopiedDesktopStateCompatibilityWhenProvided() throws {
        guard let input = ProcessInfo.processInfo.environment["CAS_PROJECT_STATE_FIXTURE"] else {
            throw XCTSkip("Supply an isolated desktop state fixture for this compatibility check")
        }
        let fixture = try fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let data = try Data(contentsOf: URL(fileURLWithPath: input))
        var copied = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        for key in LocalProjectStateTransfer.hostKeys {
            if let hosts = copied[key] as? [String: Any] {
                copied[key] = Dictionary(uniqueKeysWithValues: hosts.map {
                    ($0.key.hasPrefix("local:") ? "local:\(fixture.paths.codexHome.path)" : $0.key, $0.value)
                })
            }
        }
        try ProjectStateFixtures.write(copied, paths: fixture.paths)
        let plan = try XCTUnwrap(fixture.transfer.prepare(sourceAuthentication: ProjectStateFixtures.auth("a"), targetAuthentication: ProjectStateFixtures.auth("b")))
        try fixture.transfer.apply(plan, requireStopped: {})
        if let output = ProcessInfo.processInfo.environment["CAS_PROJECT_STATE_STAGED_OUTPUT"] {
            try AtomicFileWriter().write(plan.after, to: URL(fileURLWithPath: output))
        }
        try ProjectStateFixtures.select("b", paths: fixture.paths)
        try fixture.transfer.verify(plan)
    }

    private func fixture(existingTarget: Bool = false) throws -> (root: URL, paths: SwitcherPaths, transfer: LocalProjectStateTransfer) {
        let root = try TestFixtures.temporaryDirectory()
        let paths = TestFixtures.paths(root: root)
        try ProjectStateFixtures.write(ProjectStateFixtures.state(existingTarget: existingTarget), paths: paths)
        return (root, paths, LocalProjectStateTransfer(paths: paths))
    }
}

@MainActor
enum ProjectStateFixtures {
    static func auth(_ label: String) -> Data {
        let payload: [String: Any] = ["https://api.openai.com/auth": ["chatgpt_user_id": "user-\(label)", "chatgpt_account_id": "account-\(label)"]]
        let body = try! JSONSerialization.data(withJSONObject: payload).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        return try! JSONSerialization.data(withJSONObject: ["auth_mode": "chatgpt", "tokens": ["account_id": "account-\(label)", "id_token": "header.\(body).signature", "access_token": "fixture-\(label)", "refresh_token": "refresh-\(label)"]])
    }
    static func owner(_ label: String) -> String { try! LocalProjectStateTransfer.identity(auth(label)).owner }
    static func state(existingTarget: Bool = false) -> [String: Any] {
        let globals: [String: Any] = [
            "local-projects": ["p1": ["id": "p1", "name": "First", "rootPaths": ["/tmp/first"]], "p2": ["id": "p2", "name": "Second", "rootPaths": ["/tmp/second"]]],
            "pinned-project-ids": ["p1"], "pinned-thread-ids": ["t1"], "project-order": ["p1", "p2"],
            "sidebar-project-thread-orders": ["p1": ["t1"]],
            "thread-project-assignments": ["t1": ["projectKind": "local", "projectId": "p1"]],
            "thread-project-membership-host-ids": ["t1": "local"],
            "app-server-project-id-by-legacy-project-id-by-host": ["local": ["p1": "server-p1"]]
        ]
        let atoms: [String: Any] = [
            "cloud-account-secret": "cloud-a", "sidebar-project-expanded-v1-codex:p1": true,
            "unified-sidebar-project-order-v1": ["codex:project:p1", "codex:project:p2", "chatgpt:project:source-cloud"],
            "unified-sidebar-pinned-order-v1": ["codex:thread:t1", "chatgpt:page:source-page"],
            LocalProjectStateTransfer.sectionsKey: ["account-a": ["sections": [["id": "section-1", "name": "Work", "hostSectionIds": ["local": "server-section"], "itemKeys": ["codex:thread:t1", "chatgpt:page:source-page"]]], "collapsedSectionIds": ["section-1"], "sectionOrder": ["pinned", "custom:section-1", "projects", "chats"]]]
        ]
        var inactive: [String: Any] = [owner("c"): ["globals": [:], "atoms": ["cloud-account-secret": "cloud-c"]]]
        if existingTarget {
            inactive[owner("b")] = ["globals": [
                "local-projects": ["old-p": ["id": "old-p", "name": "Old", "rootPaths": ["/tmp/old"]]],
                "pinned-project-ids": ["old-p"],
                "thread-project-assignments": ["stale-local-thread": ["projectKind": "local", "projectId": "old-p"], "cloud-thread": ["projectKind": "cloud", "projectId": "cloud-p"]],
                "app-server-project-id-by-legacy-project-id-by-host": ["remote:target-host": ["legacy": "server-id"]]
            ], "atoms": ["cloud-account-secret": "cloud-b", "unified-sidebar-pinned-order-v1": ["codex:thread:stale-local-thread", "chatgpt:page:target-page"]]]
        }
        return globals.merging([LocalProjectStateTransfer.rendererKey: ["owner": owner("a"), "inactive": inactive], LocalProjectStateTransfer.atomsKey: atoms, "unrelated-global": "keep-global"]) { _, new in new }
    }
    static func read(_ paths: SwitcherPaths) throws -> [String: Any] {
        try JSONSerialization.jsonObject(with: Data(contentsOf: paths.codexHome.appending(path: ".codex-global-state.json"))) as! [String: Any]
    }
    static func write(_ state: [String: Any], paths: SwitcherPaths) throws {
        try AtomicFileWriter().write(JSONSerialization.data(withJSONObject: state, options: [.sortedKeys]), to: paths.codexHome.appending(path: ".codex-global-state.json"))
    }
    /// Desktop lifecycle contract: archive the old owner's globals and atoms,
    /// clear them, then restore the selected account. No switcher merge code here.
    static func select(_ label: String?, paths: SwitcherPaths) throws {
        var state = try read(paths)
        var renderer = state[LocalProjectStateTransfer.rendererKey] as! [String: Any]
        var inactive = renderer["inactive"] as! [String: Any]
        let target = label.map(owner)
        if let old = renderer["owner"] as? String, old == target { return }
        let keys = LocalProjectStateTransfer.localKeys + LocalProjectStateTransfer.hostKeys + ["thread-project-assignments", "thread-project-membership-host-ids"]
        if let old = renderer["owner"] as? String {
            inactive[old] = ["globals": state.filter { keys.contains($0.key) }, "atoms": state[LocalProjectStateTransfer.atomsKey] ?? [:]]
        }
        for key in keys { state.removeValue(forKey: key) }
        let selected = target.flatMap { inactive.removeValue(forKey: $0) as? [String: Any] }
        state.merge(selected?["globals"] as? [String: Any] ?? [:]) { _, new in new }
        state[LocalProjectStateTransfer.atomsKey] = selected?["atoms"] ?? [:]
        renderer["owner"] = target as Any? ?? NSNull()
        renderer["inactive"] = inactive
        state[LocalProjectStateTransfer.rendererKey] = renderer
        try write(state, paths: paths)
    }
}
