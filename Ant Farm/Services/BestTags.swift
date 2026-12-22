//
//  BestTags.swift
//  Ant Farm
//

import Foundation

/// Find Best Tags: the tags that put a set of changes on servers that were up to date
/// before them, running as little else as possible.
nonisolated struct BestTags: Sendable {
    /// The playbook to run; nil when nothing needs to run.
    var playbook: String?
    var cover: TagCover
    var impact: ChangeImpact
    /// Required tasks in the chosen playbook, with why each must run.
    var tasks: [Item]
    /// Tasks that run but aren't needed.
    var extra: [Item]
    var notes: [String]
    var changedFileCount: Int

    struct Item: Identifiable, Sendable {
        var id: Int
        var name: String
        var play: String
        var reasons: [String]
    }

    /// Works out what to run for the changes since `commit` (inclusive), or for uncommitted
    /// changes when `commit` is nil.
    @concurrent
    static func find(
        since commit: String?,
        directory: URL,
        playbooks: [String],
        currentPlaybook: String?,
        inventory: [String],
        inventories: [[String]],
        extraArguments: [String],
        tools: AnsibleTools
    ) async throws -> BestTags {
        let root = try await GitChanges.root(of: directory)
        let scratch = FileManager.default.temporaryDirectory.appending(path: "AntFarm-BestTags-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: scratch) }

        let changes = try await GitChanges.changes(since: commit, in: root, scratch: scratch.appending(path: "old"))
        let map = try await TaskMapper.map(
            directory: directory,
            playbooks: playbooks,
            selected: currentPlaybook,
            inventory: inventory,
            inventories: inventories.flatMap { $0 },
            extraArguments: extraArguments,
            changes: changes.map { (root + "/" + $0.path, $0.oldCopy, $0.removedHunks, $0.hunks) },
            tools: tools,
            scratch: scratch
        )
        let impact = ChangeImpact.analyze(map, changes: changes, root: root)
        return choose(map: map, impact: impact, currentPlaybook: currentPlaybook, changedFileCount: changes.count)
    }

    /// Picks the playbook and its tags.
    static func choose(map: TaskMap, impact: ChangeImpact, currentPlaybook: String?, changedFileCount: Int) -> BestTags {
        var notes = impact.notes + map.warnings
        let byID = Dictionary(uniqueKeysWithValues: map.tasks.map { ($0.id, $0) })
        let required = impact.required.keys.compactMap { byID[$0] }

        // Stay with the selected playbook when it has work to do.
        let counts = Dictionary(grouping: required, by: \.playbook).mapValues(\.count)
        let playbook = counts[currentPlaybook ?? ""] != nil
            ? currentPlaybook
            : counts.max { ($0.value, $1.key) < ($1.value, $0.key) }?.key

        guard let playbook else {
            return BestTags(playbook: nil, cover: TagCover(include: [], skip: [], extra: [], untaggable: []),
                            impact: impact, tasks: [], extra: [], notes: notes, changedFileCount: changedFileCount)
        }

        // Other playbooks with tasks this one doesn't also run.
        let here = Set(required.filter { $0.playbook == playbook }.map { "\($0.file):\($0.line ?? 0)" })
        for other in counts.keys.sorted() where other != playbook {
            if required.contains(where: { $0.playbook == other && !here.contains("\($0.file):\($0.line ?? 0)") }) {
                notes.append("\(other) also has tasks to run for these changes. Run it afterward.")
            }
        }

        let playName: (TaskMap.MappedTask) -> String = { map.play($0.playbook, $0.play)?.name ?? "" }
        let hasHosts: (TaskMap.MappedTask) -> Bool = { !(map.play($0.playbook, $0.play)?.hosts.isEmpty ?? true) }
        let inPlaybook = map.tasks.filter { $0.playbook == playbook }
        var requiredIDs = Set<Int>()
        var hostless = Set<String>()
        var neverRun: [String] = []
        for task in required where task.playbook == playbook {
            if task.tags.contains("never") {
                // A full provision doesn't run it, so the servers don't depend on it.
                neverRun.append("“\(task.name)”")
            } else if hasHosts(task) {
                requiredIDs.insert(task.id)
            } else {
                hostless.insert(playName(task))
            }
        }
        if !neverRun.isEmpty {
            notes.append("\(ChangeImpact.list(neverRun.sorted(), limit: 3)) \(neverRun.count == 1 ? "is" : "are") tagged never, so \(neverRun.count == 1 ? "it's" : "they're") left out. Run \(neverRun.count == 1 ? "it" : "them") by hand if the change needs it.")
        }
        for play in hostless.sorted() {
            notes.append("“\(play)” has no hosts in this inventory, so its tasks are left out.")
        }

        // Every copy of a role reached twice in a play counts: tags can select one copy and not
        // the other, so either may be the one that runs.
        let candidates: [TagCover.Candidate] = inPlaybook.map {
            .init(id: $0.id, tags: Set($0.tags), weight: hasHosts($0) ? 1 : 0, includedBy: $0.includedBy)
        }
        let item: (TaskMap.MappedTask) -> Item = {
            Item(id: $0.id, name: $0.name, play: playName($0), reasons: impact.required[$0.id] ?? [])
        }
        // A role's copies in one play are listed once.
        let tasks = uniqueCopies(requiredIDs.sorted().compactMap { byID[$0] }).map(item)

        // A play that must run in full can't be selected with tags, so the selection stays as
        // it is and the notes say what to run.
        guard !impact.wholePlays.contains(where: { $0.playbook == playbook }) else {
            return BestTags(playbook: playbook, cover: TagCover(include: [], skip: [], extra: [], untaggable: []),
                            impact: impact, tasks: tasks, extra: [], notes: notes, changedFileCount: changedFileCount)
        }
        let cover = TagCover.solve(tasks: candidates, required: requiredIDs)
        for id in cover.untaggable {
            if let task = byID[id] {
                notes.append("No tag runs “\(task.name)”, so it's left out. Run it by hand.")
            }
        }
        let neverExtra = cover.extra.compactMap { byID[$0] }.filter { $0.tags.contains("never") }
        if !neverExtra.isEmpty {
            notes.append("These tags also run \(ChangeImpact.list(neverExtra.map { "“\($0.name)”" }, limit: 3)), which \(neverExtra.count == 1 ? "is" : "are") tagged never. Check \(neverExtra.count == 1 ? "it" : "them") before a live run.")
        }
        if !cover.isOptimal {
            notes.append("This playbook has too many tags to compare every combination, so these may not be the fewest.")
        }
        let gated = requiredIDs.compactMap { byID[$0] }.filter(\.factGated)
        if !gated.isEmpty {
            notes.append("Some hosts may skip \(ChangeImpact.list(gated.map { "“\($0.name)”" }.sorted(), limit: 3)), since \(gated.count == 1 ? "it depends" : "they depend") on facts such as the OS version.")
        }

        return BestTags(
            playbook: playbook,
            cover: cover,
            impact: impact,
            tasks: tasks,
            extra: uniqueCopies(cover.extra.compactMap { byID[$0] }).map(item),
            notes: notes,
            changedFileCount: changedFileCount
        )
    }
}

/// Tasks without the repeats a role reached twice in one play gives.
private nonisolated func uniqueCopies(_ tasks: [TaskMap.MappedTask]) -> [TaskMap.MappedTask] {
    var seen = Set<String>()
    return tasks.filter { seen.insert("\($0.playbook):\($0.play):\($0.file):\($0.line ?? 0)").inserted }
}

/// Runs `Helpers/taskmap.py` with the Python that Ansible uses.
nonisolated enum TaskMapper {
    @concurrent
    static func map(
        directory: URL,
        playbooks: [String],
        selected: String?,
        inventory: [String],
        inventories: [String],
        extraArguments: [String],
        changes: [(path: String, old: URL?, removed: [[Int]], hunks: [[Int]])],
        tools: AnsibleTools,
        scratch: URL
    ) async throws -> TaskMap {
        guard let script = Bundle.main.url(forResource: "taskmap", withExtension: "py") else {
            throw AntFarmError.message("Ant Farm's task mapper is missing from the app.")
        }
        let python = try await interpreter(tools)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        let requestURL = scratch.appending(path: "request.json")
        let outputURL = scratch.appending(path: "taskmap.json")
        let request: [String: Any] = [
            "directory": directory.path,
            "playbooks": playbooks,
            "selected": selected as Any,
            "inventory": inventory,
            // Without the flags that prompt, since nothing can answer.
            "extra": withoutPrompts(extraArguments),
            "inventories": inventories.map { directory.appending(path: $0).path },
            "changedFiles": changes.map { ["path": $0.path, "old": $0.old?.path as Any, "removed": $0.removed, "hunks": $0.hunks] },
        ]
        try JSONSerialization.data(withJSONObject: request).write(to: requestURL)

        var environment = tools.environment
        environment["ANTFARM_TASKMAP_REQUEST"] = requestURL.path
        environment["ANTFARM_TASKMAP_OUTPUT"] = outputURL.path
        environment["PYTHONDONTWRITEBYTECODE"] = "1"
        let result = try await ProcessRunner.run(
            python,
            arguments: ["-W", "ignore", script.path],
            in: directory,
            environment: environment,
            timeout: 300
        )
        guard let data = try? Data(contentsOf: outputURL), !data.isEmpty else {
            throw AntFarmError.message(Discovery.failure("Ant Farm's task mapper", result))
        }
        if let failure = try? JSONDecoder().decode(MapperFailure.self, from: data) {
            throw AntFarmError.message("Couldn't map the playbook's tasks: \(failure.error)")
        }
        return try JSONDecoder().decode(TaskMap.self, from: data)
    }

    /// Extra arguments without the ones that prompt: the prompt flags, and vault IDs read
    /// from a prompt (`--vault-id dev@prompt`).
    static func withoutPrompts(_ arguments: [String]) -> [String] {
        var result: [String] = []
        var index = 0
        while index < arguments.count {
            let argument = arguments[index]
            if argument == "--vault-id", index + 1 < arguments.count, arguments[index + 1].hasSuffix("@prompt") || arguments[index + 1] == "prompt" {
                index += 2
                continue
            }
            if argument.hasPrefix("--vault-id="), argument.hasSuffix("@prompt") || argument == "--vault-id=prompt" {
                index += 1
                continue
            }
            if !AnsibleCommand.promptFlags.contains(argument) { result.append(argument) }
            index += 1
        }
        return result
    }

    private struct MapperFailure: Decodable {
        var error: String
    }

    /// The Python ansible-playbook runs with. ansible-playbook is often a shim (pipx,
    /// Homebrew, pkgx), so its shebang doesn't say; `--version` does.
    static func interpreter(_ tools: AnsibleTools) async throws -> URL {
        let result = try await ProcessRunner.run(tools.playbook, arguments: ["--version"], environment: tools.environment, timeout: 60)
        guard let path = parsePythonPath(result.output) else {
            throw AntFarmError.message("Couldn't tell which Python runs Ansible from ansible-playbook --version.")
        }
        return URL(fileURLWithPath: path)
    }

    /// The interpreter in `python version = 3.13.1 (main, …) [Clang …] (/path/to/python3.13)`.
    static func parsePythonPath(_ output: String) -> String? {
        for line in output.split(separator: "\n") where line.trimmingCharacters(in: .whitespaces).hasPrefix("python version") {
            guard let open = line.lastIndex(of: "("), let close = line.lastIndex(of: ")"), open < close else { continue }
            let path = line[line.index(after: open)..<close].trimmingCharacters(in: .whitespaces)
            if path.hasPrefix("/") { return path }
        }
        return nil
    }
}
