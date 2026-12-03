import CryptoKit
import Foundation

/// Transfers only the local sidebar projection while the official app is stopped.
/// Account credentials, cloud data, permissions and chat files are never copied.
@MainActor
final class LocalProjectStateTransfer {
    static let rendererKey = "electron-account-renderer-state-v1"
    static let atomsKey = "electron-persisted-atom-state"
    static let sectionsKey = "sidebar-custom-sections-v3"
    private let paths: SwitcherPaths
    private let writer = AtomicFileWriter()

    // These globals describe local Codex projects and shared on-disk chats.
    // Missing keys are transferred as deletions: unpinning must survive a round trip.
    static let localKeys = [
        "local-projects", "pinned-project-ids", "pinned-thread-ids",
        "sidebar-project-thread-orders", "project-order",
        "electron-saved-workspace-roots", "electron-workspace-root-labels",
        "thread-workspace-root-hints", "projectless-thread-ids",
        "thread-projectless-output-directories"
    ]
    static let hostKeys = [
        "app-server-project-id-by-legacy-project-id-by-host",
        "app-server-projects-migration-by-host",
        "app-server-migrated-pinned-thread-ids-by-host"
    ]
    static let orderAtoms = ["unified-sidebar-project-order-v1", "unified-sidebar-pinned-order-v1"]
    static let preferenceAtoms = [
        "sidebar-project-list-expanded-v1", "sidebar-priority-show-pinned-v1",
        "pinned-sidebar-sort-mode-v1", "app-server-pinned-thread-order-v1"
    ]

    struct Plan {
        let before: Data
        let backupBefore: Data?
        let after: Data
        let sourceOwner: String
        let targetOwner: String
        let targetAccount: String
        let oldTarget: [String: Any]
        let newTarget: [String: Any]
        let backupDirectory: URL
    }

    init(paths: SwitcherPaths) { self.paths = paths }

    private var stateFile: URL { paths.codexHome.appending(path: ".codex-global-state.json") }
    private var backupFile: URL { paths.codexHome.appending(path: ".codex-global-state.json.bak") }

    /// JWT claims select a local settings slot, not authentication. The coordinator
    /// separately validates credentials with the server before reaching this code.
    static func identity(_ data: Data) throws -> (owner: String, account: String) {
        let root = try object(data)
        guard let tokens = root["tokens"] as? [String: Any],
              let account = tokens["account_id"] as? String, !account.isEmpty else {
            throw failure("프로젝트 설정의 계정 식별자를 확인할 수 없습니다")
        }
        var users = Set<String>()
        for key in ["id_token", "access_token"] {
            guard let token = tokens[key] as? String else { continue }
            let parts = token.split(separator: ".", omittingEmptySubsequences: false)
            guard parts.count == 3 else { continue }
            var payload = String(parts[1]).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
            payload += String(repeating: "=", count: (4 - payload.count % 4) % 4)
            guard let decoded = Data(base64Encoded: payload),
                  let claims = try? object(decoded),
                  let auth = claims["https://api.openai.com/auth"] as? [String: Any] else { continue }
            if let id = auth["chatgpt_account_id"] as? String, id != account {
                throw failure("프로젝트 설정과 인증의 계정 식별자가 다릅니다")
            }
            if let user = (auth["chatgpt_user_id"] ?? auth["user_id"]) as? String, !user.isEmpty {
                users.insert(user)
            }
        }
        guard users.count == 1, let user = users.first else {
            throw failure("프로젝트 설정의 사용자 식별자를 확인할 수 없습니다")
        }
        let identity = try JSONSerialization.data(withJSONObject: [user, account], options: [.withoutEscapingSlashes])
        return (SHA256.hash(data: identity).map { String(format: "%02x", $0) }.joined(), account)
    }

    /// May also run as a read-only preflight. The coordinator prepares a fresh plan
    /// after shutdown, so the final desktop flush, not an earlier snapshot, wins.
    func prepare(sourceAuthentication: Data, targetAuthentication: Data) throws -> Plan? {
        guard FileManager.default.fileExists(atPath: stateFile.path) else { return nil }
        let before = try Data(contentsOf: stateFile)
        var root = try Self.object(before)
        // Older clients have one shared renderer state and need no slot transfer.
        guard root[Self.rendererKey] != nil else { return nil }
        var renderer = try Self.dictionary(root[Self.rendererKey])
        guard renderer["owner"] is NSNull || renderer["owner"] is String else {
            throw Self.failure("알 수 없는 프로젝트 설정 형식입니다")
        }
        var inactive = try Self.dictionary(renderer["inactive"])
        let source = try Self.identity(sourceAuthentication)
        let target = try Self.identity(targetAuthentication)
        let owner = renderer["owner"] as? String
        guard owner == nil || owner == source.owner else {
            throw Self.failure("공식 앱과 저장 인증의 계정이 달라 프로젝트 전환을 중단했습니다")
        }
        let sourceSlot: [String: Any]
        if owner == source.owner {
            sourceSlot = ["globals": root, "atoms": try Self.dictionary(root[Self.atomsKey] ?? [:])]
        } else {
            sourceSlot = try Self.dictionary(inactive[source.owner])
        }
        if source.owner == target.owner { return nil }
        let oldTarget = try Self.dictionary(inactive[target.owner] ?? ["globals": [:], "atoms": [:]])
        let newTarget = try project(source: sourceSlot, destination: oldTarget,
                                    sourceAccount: source.account, targetAccount: target.account)
        inactive[target.owner] = newTarget
        renderer["inactive"] = inactive
        root[Self.rendererKey] = renderer
        return Plan(before: before,
                    backupBefore: FileManager.default.fileExists(atPath: backupFile.path) ? try Data(contentsOf: backupFile) : nil,
                    after: try Self.encode(root), sourceOwner: source.owner, targetOwner: target.owner,
                    targetAccount: target.account, oldTarget: oldTarget, newTarget: newTarget,
                    backupDirectory: paths.applicationSupport.appending(path: "ProjectStateBackups/\(UUID().uuidString)"))
    }

    func apply(_ plan: Plan, requireStopped: () throws -> Void) throws {
        try requireStopped()
        guard try Data(contentsOf: stateFile) == plan.before else {
            throw Self.failure("프로젝트 설정이 동시에 변경되어 전환을 중단했습니다")
        }
        try writer.write(plan.before, to: plan.backupDirectory.appending(path: "global-state.before.json"))
        if let backup = plan.backupBefore {
            try writer.write(backup, to: plan.backupDirectory.appending(path: "global-state.bak.before.json"))
        }
        try writer.write(plan.after, to: plan.backupDirectory.appending(path: "global-state.staged.json"))
        try requireStopped()
        guard try Data(contentsOf: stateFile) == plan.before else {
            throw Self.failure("프로젝트 설정이 동시에 변경되어 전환을 중단했습니다")
        }
        // Keep the desktop's fallback file consistent with the committed state.
        // The caller retains Plan before calling apply, including partial failures.
        try writer.write(plan.after, to: backupFile)
        try writer.write(plan.after, to: stateFile)
    }

    func verify(_ plan: Plan) throws {
        let root = try Self.object(Data(contentsOf: stateFile))
        let renderer = try Self.dictionary(root[Self.rendererKey])
        guard renderer["owner"] as? String == plan.targetOwner else {
            throw Self.failure("공식 앱이 대상 계정의 프로젝트 설정을 아직 불러오지 않았습니다")
        }
        let expected = try Self.dictionary(plan.newTarget["globals"])
        let actualProjects = try Self.dictionary(root["local-projects"] ?? [:])
        let expectedProjects = try Self.dictionary(expected["local-projects"] ?? [:])
        guard Set(actualProjects.keys) == Set(expectedProjects.keys) else {
            throw Self.failure("전환 후 프로젝트 목록이 일치하지 않습니다")
        }
        for (id, value) in expectedProjects {
            let wanted = try Self.dictionary(value)
            let actual = try Self.dictionary(actualProjects[id])
            for key in ["id", "name", "rootPaths"] where !Self.equal(actual[key], wanted[key]) {
                throw Self.failure("전환 후 프로젝트 정보가 일치하지 않습니다")
            }
        }
        for key in ["pinned-project-ids", "pinned-thread-ids", "project-order", "sidebar-project-thread-orders", "projectless-thread-ids"] {
            // The desktop can materialize an absent list as an empty list/map.
            guard Self.equalEmpty(root[key], expected[key]) else {
                throw Self.failure("전환 후 프로젝트 고정·정렬 상태가 일치하지 않습니다")
            }
        }
        let expectedAssignments = try Self.localAssignments(expected["thread-project-assignments"])
        let actualAssignments = try Self.localAssignments(root["thread-project-assignments"])
        guard Self.equal(expectedAssignments, actualAssignments) else {
            throw Self.failure("전환 후 기존 대화의 프로젝트 분류가 일치하지 않습니다")
        }
        let expectedAtoms = try Self.dictionary(plan.newTarget["atoms"])
        let actualAtoms = try Self.dictionary(root[Self.atomsKey] ?? [:])
        for key in Self.orderAtoms {
            guard try Self.localItems(expectedAtoms[key]) == Self.localItems(actualAtoms[key]) else {
                throw Self.failure("전환 후 사이드바 고정·정렬 상태가 일치하지 않습니다")
            }
        }
        let expectedSections = try Self.dictionary(expectedAtoms[Self.sectionsKey] ?? [:])[plan.targetAccount]
        let actualSections = try Self.dictionary(actualAtoms[Self.sectionsKey] ?? [:])[plan.targetAccount]
        guard try Self.localSectionDefinitions(expectedSections) == Self.localSectionDefinitions(actualSections) else {
            throw Self.failure("전환 후 사용자 섹션의 대화 분류가 일치하지 않습니다")
        }
    }

    /// Restore only the fields we changed. A launched desktop may have persisted
    /// unrelated settings meanwhile; never replace that state with an old file.
    func rollback(_ plan: Plan, requireStopped: () throws -> Void) throws {
        try requireStopped()
        let data = try Data(contentsOf: stateFile)
        if data == plan.after || data == plan.before {
            try writer.write(plan.before, to: stateFile)
            if let backup = plan.backupBefore { try writer.write(backup, to: backupFile) }
            else if FileManager.default.fileExists(atPath: backupFile.path) { try FileManager.default.removeItem(at: backupFile) }
            return
        }
        var root = try Self.object(data)
        var renderer = try Self.dictionary(root[Self.rendererKey])
        var inactive = try Self.dictionary(renderer["inactive"])
        let activeTarget = renderer["owner"] as? String == plan.targetOwner
        var slot: [String: Any] = activeTarget
            ? ["globals": root, "atoms": try Self.dictionary(root[Self.atomsKey] ?? [:])]
            : try Self.dictionary(inactive[plan.targetOwner] ?? ["globals": [:], "atoms": [:]])
        for kind in ["globals", "atoms"] {
            var current = try Self.dictionary(slot[kind])
            let old = try Self.dictionary(plan.oldTarget[kind])
            let staged = try Self.dictionary(plan.newTarget[kind])
            for key in Set(old.keys).union(staged.keys)
                where !Self.equal(old[key], staged[key]) && Self.equal(current[key], staged[key]) {
                current[key] = old[key]
            }
            slot[kind] = current
        }
        if activeTarget {
            root = try Self.dictionary(slot["globals"])
            root[Self.atomsKey] = slot["atoms"]
        } else {
            inactive[plan.targetOwner] = slot
            renderer["inactive"] = inactive
            root[Self.rendererKey] = renderer
        }
        try requireStopped()
        guard try Data(contentsOf: stateFile) == data else { throw Self.failure("프로젝트 롤백 중 설정이 변경되었습니다") }
        let restored = try Self.encode(root)
        try writer.write(restored, to: backupFile)
        try writer.write(restored, to: stateFile)
    }

    private func project(source: [String: Any], destination: [String: Any], sourceAccount: String, targetAccount: String) throws -> [String: Any] {
        let globals = try Self.dictionary(source["globals"])
        var target = try Self.dictionary(destination["globals"])
        let sourceProjects = try Self.dictionary(globals["local-projects"] ?? [:])
        for key in ["pinned-project-ids", "pinned-thread-ids", "project-order", "projectless-thread-ids", "electron-saved-workspace-roots"] {
            _ = try Self.strings(globals[key])
        }
        for key in ["sidebar-project-thread-orders", "electron-workspace-root-labels", "thread-workspace-root-hints", "thread-projectless-output-directories"] {
            _ = try Self.dictionary(globals[key] ?? [:])
        }
        for (id, value) in sourceProjects {
            let project = try Self.dictionary(value)
            guard project["id"] as? String == id, project["name"] is String,
                  project["rootPaths"] is [String] else { throw Self.failure("알 수 없는 로컬 프로젝트 형식입니다") }
        }
        for key in Self.localKeys { target[key] = globals[key] }
        let localHost = "local:\(paths.codexHome.path)"
        for key in Self.hostKeys {
            var map = try Self.dictionary(target[key] ?? [:])
            let from = try Self.dictionary(globals[key] ?? [:])
            for host in ["local", localHost] { map[host] = from[host] }
            target[key] = map.isEmpty ? nil : map
        }
        let sourceAssignments = try Self.localAssignments(globals["thread-project-assignments"])
        let oldLocalAssignments = try Self.localAssignments(target["thread-project-assignments"])
        var assignments = try Self.dictionary(target["thread-project-assignments"] ?? [:])
        for key in oldLocalAssignments.keys { assignments.removeValue(forKey: key) }
        assignments.merge(sourceAssignments) { _, new in new }
        target["thread-project-assignments"] = assignments.isEmpty ? nil : assignments
        var hosts = try Self.dictionary(target["thread-project-membership-host-ids"] ?? [:])
        let sourceHosts = try Self.dictionary(globals["thread-project-membership-host-ids"] ?? [:])
        for thread in Set(oldLocalAssignments.keys).union(sourceAssignments.keys) { hosts[thread] = sourceHosts[thread] }
        target["thread-project-membership-host-ids"] = hosts.isEmpty ? nil : hosts

        let atoms = try Self.dictionary(source["atoms"])
        var targetAtoms = try Self.dictionary(destination["atoms"])
        for key in Set(atoms.keys).union(targetAtoms.keys)
            where key.hasPrefix("sidebar-project-expanded-v1-codex:") || Self.preferenceAtoms.contains(key) {
            targetAtoms[key] = atoms[key]
        }
        for key in Self.orderAtoms {
            let local = try Self.localItems(atoms[key])
            let other = try Self.strings(targetAtoms[key]).filter { !Self.isLocalItem($0) }
            targetAtoms[key] = local + other
        }
        let sourceSections = try Self.dictionary(atoms[Self.sectionsKey] ?? [:])
        var targetSections = try Self.dictionary(targetAtoms[Self.sectionsKey] ?? [:])
        if sourceSections[sourceAccount] != nil || targetSections[targetAccount] != nil {
            targetSections[targetAccount] = try Self.mergeSections(sourceSections[sourceAccount], targetSections[targetAccount])
            targetAtoms[Self.sectionsKey] = targetSections
        }
        var result = destination
        result["globals"] = target
        result["atoms"] = targetAtoms
        return result
    }

    private static func mergeSections(_ source: Any?, _ destination: Any?) throws -> [String: Any] {
        let from = try dictionary(source ?? [:])
        var to = try dictionary(destination ?? [:])
        let sourceSections = try sections(from)
        let targetSections = try sections(to)
        // Local sections can contain account-specific pages as well. Copy only
        // local items and the local host's shared section ID.
        var local: [[String: Any]] = []
        for var section in sourceSections {
            let items = try localItems(section["itemKeys"])
            let hostIDs = try dictionary(section["hostSectionIds"] ?? [:])
            guard !items.isEmpty || hostIDs["local"] != nil else { continue }
            section["itemKeys"] = items
            section["hostSectionIds"] = hostIDs["local"].map { ["local": $0] } ?? [:]
            section.removeValue(forKey: "pendingDeletionHostIdsByItemKey")
            local.append(section)
        }
        let localIDs = Set(local.compactMap { $0["id"] as? String })
        var others: [[String: Any]] = []
        for var section in targetSections {
            let otherItems = try strings(section["itemKeys"]).filter { !isLocalItem($0) }
            var hosts = try dictionary(section["hostSectionIds"] ?? [:])
            hosts.removeValue(forKey: "local")
            if let index = local.firstIndex(where: { equal($0["id"], section["id"]) }) {
                local[index]["itemKeys"] = try strings(local[index]["itemKeys"]) + otherItems
                hosts.merge(try dictionary(local[index]["hostSectionIds"])) { _, local in local }
                local[index]["hostSectionIds"] = hosts
            } else if !otherItems.isEmpty || !hosts.isEmpty {
                section["itemKeys"] = otherItems
                section["hostSectionIds"] = hosts
                others.append(section)
            }
        }
        to["sections"] = local + others
        let otherIDs = Set(others.compactMap { $0["id"] as? String })
        to["collapsedSectionIds"] = try strings(from["collapsedSectionIds"]).filter { localIDs.contains($0) }
            + strings(to["collapsedSectionIds"]).filter { otherIDs.contains($0) }
        let sourceOrder = try strings(from["sectionOrder"])
        to["sectionOrder"] = try sourceOrder.filter { !$0.hasPrefix("custom:") || localIDs.contains(String($0.dropFirst(7))) }
            + strings(to["sectionOrder"]).filter { $0.hasPrefix("custom:") && otherIDs.contains(String($0.dropFirst(7))) }
        // Server section IDs are shared on this local host; preserve migration
        // markers so the desktop does not recreate or duplicate sections.
        let localServerIDs = Set(try local.flatMap { try dictionary($0["hostSectionIds"]).filter { $0.key == "local" }.values.compactMap { $0 as? String } })
        to["appServerLegacySectionIds"] = Array(NSOrderedSet(array:
            try strings(from["appServerLegacySectionIds"]).filter { localIDs.contains($0) || localServerIDs.contains($0) }
            + strings(to["appServerLegacySectionIds"])))
        to["appServerMigratedHostIds"] = Array(NSOrderedSet(array:
            try strings(from["appServerMigratedHostIds"]).filter { $0 == "local" }
            + strings(to["appServerMigratedHostIds"])))
        return to
    }

    private static func localSectionDefinitions(_ value: Any?) throws -> Data {
        let root = try dictionary(value ?? [:])
        var result: [[String: Any]] = []
        for section in try sections(root) {
            let items = try localItems(section["itemKeys"])
            let hosts = try dictionary(section["hostSectionIds"] ?? [:])
            if !items.isEmpty || hosts["local"] != nil {
                result.append(["id": section["id"] ?? NSNull(), "name": section["name"] ?? NSNull(), "itemKeys": items])
            }
        }
        return try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys])
    }

    private static func sections(_ object: [String: Any]) throws -> [[String: Any]] {
        guard let raw = object["sections"] else { return [] }
        guard let sections = raw as? [[String: Any]], sections.allSatisfy({ $0["id"] is String && $0["name"] is String }) else {
            throw failure("알 수 없는 사용자 섹션 형식입니다")
        }
        return sections
    }

    private static func localAssignments(_ value: Any?) throws -> [String: Any] {
        let assignments = try dictionary(value ?? [:])
        var local: [String: Any] = [:]
        for (id, value) in assignments {
            let assignment = try dictionary(value)
            guard let kind = assignment["projectKind"] as? String else { throw failure("알 수 없는 대화 분류 형식입니다") }
            if kind == "local" { local[id] = assignment }
        }
        return local
    }

    private static func isLocalItem(_ item: String) -> Bool {
        item.hasPrefix("codex:project:") || item.hasPrefix("codex:thread:")
    }
    private static func localItems(_ value: Any?) throws -> [String] { try strings(value).filter(isLocalItem) }
    private static func strings(_ value: Any?) throws -> [String] {
        guard let value else { return [] }
        guard let strings = value as? [String] else { throw failure("알 수 없는 사이드바 목록 형식입니다") }
        return strings
    }
    private static func object(_ data: Data) throws -> [String: Any] {
        try dictionary(JSONSerialization.jsonObject(with: data))
    }
    private static func dictionary(_ value: Any?) throws -> [String: Any] {
        guard let object = value as? [String: Any] else { throw failure("알 수 없는 프로젝트 설정 형식입니다") }
        return object
    }
    private static func encode(_ object: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
    }
    private static func equal(_ lhs: Any?, _ rhs: Any?) -> Bool {
        guard let lhs else { return rhs == nil }
        guard let rhs else { return false }
        return NSDictionary(dictionary: ["v": lhs]).isEqual(to: ["v": rhs])
    }
    private static func equalEmpty(_ lhs: Any?, _ rhs: Any?) -> Bool {
        func normalized(_ value: Any?) -> Any? {
            if let array = value as? [Any], array.isEmpty { return nil }
            if let map = value as? [String: Any], map.isEmpty { return nil }
            return value
        }
        return equal(normalized(lhs), normalized(rhs))
    }
    private static func failure(_ message: String) -> SwitcherError { .fileOperation(message) }
}
