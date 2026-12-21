//
//  ChangeImpact.swift
//  Ant Farm
//

import Foundation

/// Which tasks must run to put a set of changes on servers that are otherwise up to date,
/// and why. Works from git's changes and the task map; see `TagCover` for choosing tags.
nonisolated struct ChangeImpact: Sendable {
    /// What one changed file means.
    struct FileReport: Identifiable, Sendable {
        enum Outcome: Sendable {
            /// These tasks must run.
            case tasks
            /// Nothing on the servers depends on it.
            case nothing
            /// Ant Farm couldn't trace it; the note says what to check.
            case warning
        }

        var path: String
        var outcome: Outcome
        var detail: String
        var taskIDs: [Int] = []

        var id: String { path }
    }

    /// Tasks that must run, each with why.
    var required: [Int: [String]] = [:]
    var files: [FileReport] = []
    var notes: [String] = []

    /// Special tags Ansible gives a meaning of its own.
    static let specialTags: Set<String> = ["always", "never", "all", "tagged", "untagged"]
    /// Variables that change when the inventory's hosts or groups do.
    static let membershipVariables = ["groups", "group_names", "hostvars", "play_hosts", "ansible_play_hosts", "ansible_play_hosts_all"]

    static func analyze(_ map: TaskMap, changes: [FileChange], root: String) -> ChangeImpact {
        var impact = ChangeImpact()
        let tasks = map.tasks
        var direct: [Int: [String]] = [:]
        // Changed variable names, and where each changed.
        var changedNames: [String: String] = [:]

        func add(_ ids: [Int], _ reason: String) {
            for id in ids where !(direct[id] ?? []).contains(reason) {
                direct[id, default: []].append(reason)
            }
        }

        for change in changes {
            let path = root + "/" + change.path
            let name = change.path
            var hits: [Int: String] = [:]
            var detail: [String] = []
            var outcome = FileReport.Outcome.nothing
            let wholeFile = !change.hasLineDetail
            let changedLine: (TaskMap.Span) -> Int? = { span in
                guard span.file == path else { return nil }
                if wholeFile { return span.ranges.first?.first }
                return change.lines.sorted().first { span.covers($0) }
            }

            // Lines in a task, or in a block, import, or role entry around it.
            for task in tasks {
                for (index, span) in task.spans.enumerated() {
                    guard let line = changedLine(span) else { continue }
                    hits[task.id] = hits[task.id] ?? (index == 0
                        ? "Changed at line \(line)"
                        : "Changed where it's included, at line \(line)")
                    break
                }
            }
            for handler in map.handlers {
                if handler.spans.contains(where: { changedLine($0) != nil }) {
                    let handlerName = handler.handlerName ?? handler.name
                    let note = "The “\(handlerName)” handler changed. Handlers run only when a task that notifies them makes a change, so it takes effect the next time one does."
                    if !impact.notes.contains(note) { impact.notes.append(note) }
                    if !detail.contains("Changes a handler") { detail.append("Changes a handler") }
                }
            }
            // Play-level lines: hosts:, become:, and the play's vars:.
            for playbook in map.playbooks {
                for play in playbook.plays {
                    guard let header = play.header, header.file == path else { continue }
                    let lines = wholeFile ? Set(header.ranges.flatMap { $0.count == 2 ? Array($0[0]...$0[1]) : [] }) : change.lines
                    var varHit = false
                    for (variable, range) in play.variables where range.count == 2 && lines.contains(where: { range[0] <= $0 && $0 <= range[1] }) {
                        changedNames[variable] = changedNames[variable] ?? name
                        varHit = true
                    }
                    if let line = lines.sorted().first(where: { line in
                        header.covers(line) && !play.variables.values.contains { $0.count == 2 && $0[0] <= line && line <= $0[1] }
                    }) {
                        for task in tasks where task.playbook == playbook.path && task.play == play.index {
                            hits[task.id] = hits[task.id] ?? "The play “\(play.name)” changed at line \(line)"
                        }
                    } else if varHit {
                        detail.append("Changes the play's variables")
                    }
                }
            }
            if !hits.isEmpty {
                for (id, reason) in hits { add([id], reason) }
            }

            // Templates and files a task deploys, directly or through a template that includes them.
            let includers = map.templates.filter { $0.value.files.contains(path) }.map(\.key)
            for task in tasks {
                if task.files.contains(where: { $0 == path || ($0.hasSuffix("/") && path.hasPrefix($0)) }) {
                    hits[task.id] = "Uses \(name)"
                    add([task.id], "Uses \(name)")
                } else if let template = includers.first(where: { task.files.contains($0) }) {
                    let reason = "Uses \(name) through \((template as NSString).lastPathComponent)"
                    hits[task.id] = reason
                    add([task.id], reason)
                } else if task.patterns.contains(where: { matches($0, path) }) {
                    let reason = "May use \(name) (its file name is worked out when it runs)"
                    hits[task.id] = reason
                    add([task.id], reason)
                }
            }

            // Variables.
            if let variables = map.changedVariables.first(where: { $0.file == path }) {
                if variables.unknown {
                    outcome = .warning
                    detail.append("Couldn't read which variables changed\(variables.reason.map { ": \($0)" } ?? ""). Check what uses it by hand.")
                } else {
                    for variable in variables.names {
                        changedNames[variable] = changedNames[variable] ?? name
                    }
                    if !variables.names.isEmpty {
                        detail.append("Changes \(list(variables.names, limit: 6))")
                    }
                    if variables.membership == true {
                        for variable in membershipVariables { changedNames[variable] = changedNames[variable] ?? name }
                        detail.append("Changes which hosts are in which groups")
                    }
                    if let added = variables.addedHosts, !added.isEmpty {
                        outcome = .warning
                        let hosts = list(added, limit: 5)
                        detail.append("Adds \(hosts)")
                        impact.notes.append("New hosts (\(hosts)) aren't provisioned yet. Run the whole playbook on them, limited to just those hosts.")
                    }
                }
            }

            if !hits.isEmpty {
                outcome = .tasks
                if detail.isEmpty {
                    var seen = Set<String>()
                    let names = hits.keys.sorted()
                        .compactMap { id in tasks.first { $0.id == id }?.name }
                        .filter { seen.insert($0).inserted }
                    detail.append("Changes \(list(names.map { "“\($0)”" }, limit: 3))")
                }
            } else if detail.isEmpty {
                let (fallback, explanation, kind) = unmatched(path: path, name: name, change: change, map: map, root: root)
                if !fallback.isEmpty {
                    add(fallback, explanation)
                    hits = Dictionary(uniqueKeysWithValues: fallback.map { ($0, explanation) })
                    outcome = .tasks
                }
                outcome = fallback.isEmpty ? kind : outcome
                detail.append(explanation)
            }
            impact.files.append(FileReport(
                path: name,
                outcome: outcome,
                detail: detail.joined(separator: ". "),
                taskIDs: hits.keys.sorted()
            ))
        }

        // Variables, and the variables defined from them.
        var affected = changedNames
        var grew = true
        while grew {
            grew = false
            for (variable, refs) in map.variables where affected[variable] == nil {
                if let source = refs.first(where: { affected[$0] != nil }) {
                    affected[variable] = affected[source]
                    grew = true
                }
            }
        }
        if !affected.isEmpty {
            for task in tasks {
                let names = task.reads.filter { affected[$0] != nil }
                guard let first = names.first else { continue }
                let reason = changedNames[first] != nil
                    ? "Uses \(first), changed in \(affected[first]!)"
                    : "Uses \(first), which depends on a variable changed in \(affected[first]!)"
                add([task.id], reason)
                for index in impact.files.indices where impact.files[index].path == affected[first] {
                    if !impact.files[index].taskIDs.contains(task.id) { impact.files[index].taskIDs.append(task.id) }
                    impact.files[index].outcome = .tasks
                }
            }
        }

        for index in impact.files.indices where impact.files[index].outcome == .nothing
            && changedNames.values.contains(impact.files[index].path) {
            impact.files[index].detail += ". No task uses them"
        }

        // Results a changed task registers or sets change the tasks after it that use them.
        let byID = Dictionary(uniqueKeysWithValues: tasks.map { ($0.id, $0) })
        var queue = Array(direct.keys)
        while let id = queue.popLast() {
            guard let task = byID[id] else { continue }
            let produced = Set(task.registers + task.sets)
            guard !produced.isEmpty else { continue }
            for later in tasks where later.playbook == task.playbook && later.play == task.play && later.id > task.id && direct[later.id] == nil {
                if let name = later.reads.first(where: produced.contains) {
                    add([later.id], "Uses \(name) from “\(task.name)”, which changed")
                    queue.append(later.id)
                }
            }
        }

        // To run, a task needs the tasks that register what it reads, and the include it's in.
        impact.required = direct
        var support = Array(direct.keys)
        while let id = support.popLast() {
            guard let task = byID[id] else { continue }
            let reads = Set(task.reads)
            for earlier in tasks where earlier.playbook == task.playbook && earlier.play == task.play && earlier.id < task.id {
                guard impact.required[earlier.id] == nil,
                      let name = (earlier.registers + earlier.sets).first(where: reads.contains) else { continue }
                impact.required[earlier.id] = ["Sets \(name), which “\(task.name)” uses"]
                support.append(earlier.id)
            }
            if let include = task.includedBy, impact.required[include] == nil {
                impact.required[include] = ["Includes “\(task.name)”"]
                support.append(include)
            }
        }
        return impact
    }

    /// What a changed file that no task uses means: nothing, unless it's in a role whose
    /// file names couldn't all be worked out, or is code a role runs.
    private static func unmatched(path: String, name: String, change: FileChange, map: TaskMap, root: String) -> ([Int], String, FileReport.Outcome) {
        if change.kind == .deleted {
            return ([], "Deleted", .nothing)
        }
        let isTaskFile = (map.tasks + map.handlers).contains { $0.spans.contains { $0.file == path } }
            || map.playbooks.contains { $0.plays.contains { $0.header?.file == path } }
        if isTaskFile {
            return ([], "Doesn't change what any task does", .nothing)
        }
        if let roleDir = map.roles.first(where: { path.hasPrefix($0 + "/") }) {
            let inRole = map.tasks.filter { $0.roleDir == roleDir }
            let roleName = (roleDir as NSString).lastPathComponent
            let part = path.dropFirst(roleDir.count + 1).split(separator: "/").first.map(String.init) ?? ""
            if ["library", "module_utils"].contains(part) || part.hasSuffix("_plugins") {
                return (inRole.map(\.id), "Code the \(roleName) role runs, so all of its tasks", .tasks)
            }
            if ["templates", "files"].contains(part) || !["tasks", "handlers", "meta", "defaults", "vars"].contains(part) {
                let unsure = inRole.filter { !$0.unresolved.isEmpty || $0.unexpanded == true }
                if !unsure.isEmpty {
                    return (unsure.map(\.id), "Couldn't tell which task uses it, so every task in \(roleName) whose file names are worked out when it runs", .tasks)
                }
            }
            return ([], ["templates", "files"].contains(part) ? "No task uses it" : "Doesn't change what any task does", .nothing)
        }
        let components = name.split(separator: "/").map(String.init)
        if let index = components.firstIndex(of: "roles"), index + 1 < components.count {
            return ([], "The \(components[index + 1]) role isn't used by these playbooks", .nothing)
        }
        let file = (name as NSString).lastPathComponent
        if file == "ansible.cfg" {
            return ([], "Ansible's settings changed. Check whether that changes what tasks do.", .warning)
        }
        if components.contains(where: { ["library", "module_utils"].contains($0) || $0.hasSuffix("_plugins") }) {
            return ([], "Plugin code. Check which tasks use it.", .warning)
        }
        return ([], "Not used by Ansible", .nothing)
    }

    private static func matches(_ pattern: String, _ path: String) -> Bool {
        guard let regex = try? Regex(pattern) else { return false }
        return path.wholeMatch(of: regex) != nil
    }

    static func list(_ names: [String], limit: Int) -> String {
        let shown = names.prefix(limit).joined(separator: ", ")
        return names.count > limit ? "\(shown), and \(names.count - limit) more" : shown
    }
}
