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
    /// Plays whose settings changed, which must run in full; tags can't do that.
    var wholePlays: [WholePlay] = []

    struct WholePlay: Hashable, Comparable, Sendable {
        var playbook: String
        var play: String

        static func < (a: WholePlay, b: WholePlay) -> Bool { (a.playbook, a.play) < (b.playbook, b.play) }
    }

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

        // Plays a change affects as a whole, with why. Tags can't select a whole play.
        var wholePlays: [WholePlay: String] = [:]

        // Reasons that say a task reads a vars file whose changed names are known. What such a
        // task sets is traced by name, so the names it didn't change don't pass on.
        var varFileReasons = Set<String>()

        for change in changes {
            let path = root + "/" + change.path
            let name = change.path
            // Only comments or layout changed: no task's lines did, but a task that deploys the
            // file, or a lookup that reads it, still sees the change.
            let sameData = map.sameData?.contains(path) == true
            let removedNames = map.removedNames?[path] ?? []
            for variable in removedNames {
                changedNames[variable] = changedNames[variable] ?? name
            }
            // Lines removed with a whole task or role entry don't change the ones beside them.
            // Other removals count where the helper placed them in the old file's structure:
            // `placed` lines count unless inert; `removals` count even when inert.
            let whole = Set(map.wholeRemovals?[path] ?? [])
            let places = map.removalPlaces?[path] ?? [:]
            var removals = change.removedHunks.isEmpty ? change.removals : []
            var placed = Set<Int>()
            for hunk in change.removedHunks where hunk.count >= 3 && !whole.contains(hunk[2]) {
                if let lines = places[String(hunk[2])] {
                    for place in lines where place.count == 2 {
                        if place[1] == 1 { removals.insert(place[0]) } else { placed.insert(place[0]) }
                    }
                } else {
                    // The lines on either side: after `start` for a removal, around the new lines for a rewrite.
                    let added = hunk.count > 3 ? hunk[3] : 0
                    removals.formUnion(added == 0 ? [max(hunk[2], 1), hunk[2] + 1] : [max(hunk[2] - 1, 1), hunk[2] + added])
                }
            }
            let edited = change.lines.union(placed)
            var hits: [Int: String] = [:]
            var detail: [String] = []
            var outcome = FileReport.Outcome.nothing
            if !removedNames.isEmpty {
                detail.append("Removes a task that set \(list(removedNames, limit: 6))")
            }
            let wholeFile = !change.hasLineDetail
            let quiet = map.changedVariables.first { $0.file == path }?.quiet ?? []
            let loud: (Int) -> Bool = { line in !quiet.contains { $0.count == 2 && $0[0] <= line && line <= $0[1] } }
            let changedLine: (TaskMap.Span) -> Int? = { span in
                guard !sameData, span.file == path else { return nil }
                if wholeFile { return span.ranges.first?.first }
                return edited.sorted().first { loud($0) && span.covers($0) }
                    ?? removals.sorted().first { loud($0) && span.contains($0) }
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
            // Handlers, through their lines or the templates and files they use.
            for handler in map.handlers {
                if handler.spans.contains(where: { changedLine($0) != nil }) || (!sameData && handler.files.contains(path)) {
                    impact.noteHandler(handler)
                    if !detail.contains("Changes a handler") { detail.append("Changes a handler") }
                }
            }
            // Play-level lines: hosts:, become:, and the play's vars:. Which variables changed
            // comes from the helper, which compares the old and new values.
            for playbook in map.playbooks {
                for play in playbook.plays {
                    guard !sameData, let header = play.header, header.file == path else { continue }
                    let isVariable: (Int) -> Bool = { line in play.variables.values.contains { $0.count == 2 && $0[0] <= line && line <= $0[1] } }
                    let all = wholeFile ? Set(header.ranges.flatMap { $0.count == 2 && $0[0] <= $0[1] ? Array($0[0]...$0[1]) : [] }) : edited.union(removals)
                    let varHit = all.contains(where: isVariable)
                    let line = wholeFile ? all.min()
                        : edited.sorted().first { header.covers($0) && !isVariable($0) }
                            ?? removals.sorted().first { header.contains($0) && !isVariable($0) }
                    if let line {
                        let key = WholePlay(playbook: playbook.path, play: play.name)
                        wholePlays[key] = wholePlays[key] ?? "its settings changed at line \(line) of \(name)"
                        outcome = .warning
                        detail.append("Changes the “\(play.name)” play's settings")
                    } else if varHit {
                        detail.append("Changes the play's variables")
                    }
                }
                // An import_playbook line, other than its vars:, changes every play it brings in.
                for item in playbook.imports ?? [] {
                    guard let line = changedLine(item.span) else { continue }
                    for index in item.plays {
                        guard let play = playbook.plays.first(where: { $0.index == index }) else { continue }
                        let key = WholePlay(playbook: playbook.path, play: play.name)
                        wholePlays[key] = wholePlays[key] ?? "the import_playbook that brings it in changed at line \(line) of \(name)"
                    }
                    outcome = .warning
                    if !detail.contains("Changes an imported playbook") { detail.append("Changes an imported playbook") }
                }
            }
            // A removed end_play or end_host lets every task after it in its play run.
            for gate in places["gates"] ?? [] where gate.count == 2 {
                // The tasks after it in the file, or when it was the last, the ones after the
                // file's last task before it, such as in the playbook that imports the file.
                let inFile = tasks.filter { $0.file == path }
                let after = inFile.filter { ($0.line ?? 0) > gate[0] }
                let before = inFile.filter { ($0.line ?? 0) <= gate[0] }
                let starts = !after.isEmpty ? after.map { ($0, true) } : before.map { ($0, false) }
                for (first, inclusive) in starts {
                    for task in tasks where task.playbook == first.playbook && task.play == first.play
                        && (inclusive ? task.id >= first.id : task.id > first.id) {
                        hits[task.id] = hits[task.id] ?? "An end_play or end_host before it was removed at line \(gate[0])"
                    }
                }
                if inFile.isEmpty {
                    outcome = .warning
                    detail.append("Removes an end_play or end_host, so the tasks after it may now run. Run the play in full")
                }
            }
            if !hits.isEmpty {
                for (id, reason) in hits { add([id], reason) }
            }

            // Templates and files a task deploys, directly or through a template that includes them.
            // Templates that include the file, however deep: a.j2 includes b.j2 includes c.j2.
            var includers: [String] = []
            var frontier: Set<String> = [path]
            while !frontier.isEmpty {
                let next = map.templates.filter { !includers.contains($0.key) && $0.value.files.contains(where: frontier.contains) }.map(\.key)
                includers += next
                frontier = Set(next)
            }
            if map.changedVariables.contains(where: { $0.file == path && !$0.unknown }) {
                varFileReasons.insert("Uses \(name)")
            }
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

            // Variables whose values read the file, such as with lookup('file', ...).
            let readBy = (map.variableFiles ?? [:]).filter { $0.value.contains { endMatches($0, path) } }.keys.sorted()
            if !readBy.isEmpty {
                for variable in readBy { changedNames[variable] = changedNames[variable] ?? name }
                detail.append("Read by \(list(readBy, limit: 6))")
            }

            // Variables.
            if let variables = map.changedVariables.first(where: { $0.file == path }) {
                if variables.unknown {
                    outcome = .warning
                    let reason = variables.reason.map { ": \($0)" } ?? ""
                    if variables.names.isEmpty {
                        // Nothing says what it holds, so nothing is safe to leave out.
                        add(tasks.map(\.id), "Couldn't read \(name)")
                        hits = Dictionary(uniqueKeysWithValues: tasks.map { ($0.id, "Couldn't read \(name)") })
                        detail.append("Couldn't read it\(reason), so every task runs")
                    } else {
                        for variable in variables.names { changedNames[variable] = changedNames[variable] ?? name }
                        detail.append("Couldn't compare it\(reason), so everything it defines counts as changed: \(list(variables.names, limit: 6))")
                    }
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
                    let addresses = variables.names.filter { ["ansible_host", "ansible_ssh_host"].contains($0) }
                    if !addresses.isEmpty {
                        outcome = .warning
                        impact.notes.append("A host's address changed in \(name). If it's a new machine, run the whole playbook on it, limited to that host.")
                    }
                    if let added = variables.addedHosts, !added.isEmpty {
                        outcome = .warning
                        let hosts = list(added, limit: 5)
                        detail.append("Adds \(hosts)")
                        impact.notes.append("New hosts (\(hosts)) aren't provisioned yet. Run the whole playbook on them, limited to just those hosts.")
                    }
                    for (host, groups) in (variables.joinedGroups ?? [:]).sorted(by: { $0.key < $1.key }) {
                        outcome = .warning
                        detail.append("Adds \(host) to \(list(groups, limit: 4))")
                        impact.notes.append("\(host) joined \(list(groups, limit: 4)), so it hasn't run the plays for \(groups.count == 1 ? "that group" : "those groups"). Run them in full, limited to \(host).")
                    }
                }
            }

            if !hits.isEmpty {
                if outcome != .warning { outcome = .tasks }
                if detail.isEmpty {
                    var seen = Set<String>()
                    let names = hits.keys.sorted()
                        .compactMap { id in tasks.first { $0.id == id }?.name }
                        .filter { seen.insert($0).inserted }
                    detail.append("Changes \(list(names.map { "“\($0)”" }, limit: 3))")
                }
            } else if detail.isEmpty {
                var (fallback, explanation, kind) = unmatched(path: path, name: name, change: change, map: map, root: root)
                // Comments in a file an include may load as tasks change nothing; in a data file a
                // task may deploy, they do.
                if sameData && (fallback.isEmpty || kind == .warning) {
                    (fallback, explanation, kind) = ([], "Only comments or layout changed", .nothing)
                }
                if !fallback.isEmpty {
                    add(fallback, explanation)
                    hits = Dictionary(uniqueKeysWithValues: fallback.map { ($0, explanation) })
                    outcome = kind == .warning ? .warning : .tasks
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
            for handler in map.handlers where handler.reads.contains(where: { affected[$0] != nil }) {
                impact.noteHandler(handler)
            }
            for task in tasks {
                let names = task.reads.filter { affected[$0] != nil }
                guard let first = names.first else { continue }
                let reason = changedNames[first] != nil
                    ? "Uses \(first), changed in \(affected[first]!)"
                    : "Uses \(first), which depends on a variable changed in \(affected[first]!)"
                add([task.id], reason)
                for index in impact.files.indices where impact.files[index].path == affected[first] {
                    if !impact.files[index].taskIDs.contains(task.id) { impact.files[index].taskIDs.append(task.id) }
                    if impact.files[index].outcome != .warning { impact.files[index].outcome = .tasks }
                }
            }
        }

        for playbook in map.playbooks {
            for play in playbook.plays {
                guard let read = (play.reads ?? []).first(where: { affected[$0] != nil }) else { continue }
                let key = WholePlay(playbook: playbook.path, play: play.name)
                wholePlays[key] = wholePlays[key] ?? "its settings use \(read), changed in \(affected[read]!)"
                for index in impact.files.indices where impact.files[index].path == affected[read] {
                    impact.files[index].outcome = .warning
                }
            }
        }
        impact.wholePlays = wholePlays.keys.sorted()
        for play in impact.wholePlays {
            let other = map.playbooks.count > 1 ? " in \(play.playbook)" : ""
            impact.notes.append("Every task in the “\(play.play)” play\(other) is affected, since \(wholePlays[play]!). Tags can't select a whole play, so run it in full: clear the tags and limit the run to its hosts.")
        }

        for index in impact.files.indices where impact.files[index].outcome == .nothing
            && changedNames.values.contains(impact.files[index].path) {
            impact.files[index].detail += ". No task uses them"
        }

        // Results a changed task registers or sets change the tasks after it that use them,
        // in later plays too, since they stay with the host.
        let byID = Dictionary(uniqueKeysWithValues: tasks.map { ($0.id, $0) })
        // A name and everything its definition reads, such as release_dir defined from a
        // registered build.stdout.
        var usesCache: [String: Set<String>] = [:]
        func uses(_ name: String) -> Set<String> {
            if let cached = usesCache[name] { return cached }
            var found: Set<String> = [name]
            var queue = [name]
            while let next = queue.popLast() {
                for read in map.variables[next] ?? [] where found.insert(read).inserted { queue.append(read) }
            }
            usesCache[name] = found
            return found
        }
        // What a task registers or sets stays with its hosts, so it reaches a later play only
        // when that play runs on some of the same hosts.
        let sharesHosts: (TaskMap.MappedTask, TaskMap.MappedTask) -> Bool = { a, b in
            a.play == b.play || !Set(map.play(a.playbook, a.play)?.hosts ?? [])
                .isDisjoint(with: map.play(b.playbook, b.play)?.hosts ?? [])
        }
        var queue = Array(direct.keys)
        while let id = queue.popLast() {
            guard let task = byID[id], !(direct[id] ?? []).allSatisfy(varFileReasons.contains) else { continue }
            let produced = task.registers + task.sets
            guard !produced.isEmpty else { continue }
            for later in tasks where later.playbook == task.playbook && later.id > task.id && direct[later.id] == nil
                && sharesHosts(task, later) {
                // Exact names only: a facts task or an include_vars that changed passes on what
                // it sets, and what a vars file changed is already traced by name.
                if let name = later.reads.first(where: { !uses($0).isDisjoint(with: produced) }) {
                    add([later.id], "Uses \(name) from “\(task.name)”, which changed")
                    queue.append(later.id)
                }
            }
        }

        // To run, a task needs the tasks before it that set what it reads (the nearest play
        // that sets each one), and the include it's in.
        impact.required = direct
        var support = Array(direct.keys)
        while let id = support.popLast() {
            guard let task = byID[id] else { continue }
            let earlier = tasks.filter { $0.playbook == task.playbook && $0.id < task.id && sharesHosts($0, task) }
            let gathers = map.play(task.playbook, task.play)?.gathersFacts == true
            for read in Set(task.reads) {
                let names = uses(read)
                // A play that gathers facts has them whatever tags run, so a setup task before
                // it isn't needed for them, unless it refreshes local facts a task wrote.
                let factsGathered = gathers && !names.contains("ansible_local")
                func produced(_ setter: TaskMap.MappedTask) -> [String] {
                    guard factsGathered, setter.sets.contains("ansible_*") else { return setter.registers + setter.sets }
                    return setter.registers + setter.sets.filter { !["ansible_*", "ansible_facts"].contains($0) }
                }
                let setters = earlier.filter { setter in produced(setter).contains { set in names.contains { provides(set, $0) } } }
                let samePlay = setters.filter { $0.play == task.play }
                let nearest = samePlay.isEmpty ? setters.filter { $0.play == setters.map(\.play).max() } : samePlay
                for setter in nearest where impact.required[setter.id] == nil {
                    impact.required[setter.id] = ["Sets \(read), which “\(task.name)” uses"]
                    support.append(setter.id)
                }
            }
            // A play on a group made at run time needs the group_by or add_host tasks that make it.
            if map.play(task.playbook, task.play)?.dynamicHosts == true {
                for grouping in tasks where grouping.playbook == task.playbook && grouping.play < task.play
                    && ["group_by", "add_host"].contains(grouping.action.split(separator: ".").last.map(String.init) ?? "")
                    && impact.required[grouping.id] == nil {
                    impact.required[grouping.id] = ["Makes the group “\(task.name)” runs on"]
                    support.append(grouping.id)
                }
            }
            // An end_play or end_host before it must run too: tags apply to it, and without it
            // the task runs on hosts a full run stops.
            for gate in task.gatedBy ?? [] where impact.required[gate] == nil {
                impact.required[gate] = ["Ends the play early where a full run does, before “\(task.name)”"]
                support.append(gate)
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
            || map.playbooks.contains { $0.plays.contains { $0.header?.file == path } || ($0.imports ?? []).contains { $0.span.file == path } }
        if isTaskFile {
            return ([], "Doesn't change what any task does", .nothing)
        }
        let file = (name as NSString).lastPathComponent
        if ["requirements.yml", "requirements.yaml"].contains(file) {
            let outside = Set(map.tasks.compactMap(\.roleDir).filter { !$0.hasPrefix(root + "/") })
                .map { ($0 as NSString).lastPathComponent }.sorted()
            return ([], "Galaxy role or collection versions changed. Install them, then check what changed in "
                + (outside.isEmpty ? "the roles and collections it lists" : list(outside, limit: 6)), .warning)
        }
        // A git submodule changes as a whole: every task with its lines, files, or role in it.
        var isFolder: ObjCBool = false
        if FileManager.default.fileExists(atPath: path, isDirectory: &isFolder), isFolder.boolValue {
            let inside: (String) -> Bool = { $0.hasPrefix(path + "/") }
            let users = map.tasks.filter { task in
                inside(task.file) || task.spans.contains { inside($0.file) } || task.files.contains(where: inside) || task.roleDir.map { $0 == path || inside($0) } == true
            }
            if !users.isEmpty {
                return (users.map(\.id), "\(name) changed as a whole, so every task that uses what's in it", .tasks)
            }
        }
        // A role that's a git submodule changes as a whole.
        if let roleDir = map.roles.first(where: { $0 == path }) {
            let roleName = (roleDir as NSString).lastPathComponent
            return (map.tasks.filter { $0.roleDir == roleDir }.map(\.id), "The \(roleName) role changed, so all of its tasks", .tasks)
        }
        if let roleDir = map.roles.first(where: { path.hasPrefix($0 + "/") }) {
            let inRole = map.tasks.filter { $0.roleDir == roleDir }
            let roleName = (roleDir as NSString).lastPathComponent
            let part = path.dropFirst(roleDir.count + 1).split(separator: "/").first.map(String.init) ?? ""
            if ["library", "module_utils"].contains(part) || part.hasSuffix("_plugins") {
                return (inRole.map(\.id), "Code the \(roleName) role runs, so all of its tasks", .tasks)
            }
            // A tasks file no task came from may be one an include couldn't work out.
            if part == "tasks", let include = inRole.first(where: { $0.unexpanded == true }) {
                return (inRole.map(\.id), "An include in \(roleName) may load it, so all of the role's tasks. \(couldNotExpand(include))", .warning)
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
        let unexpanded = map.tasks.filter { $0.unexpanded == true && $0.roleDir == nil }
        if let include = unexpanded.first, file.hasSuffix(".yml") || file.hasSuffix(".yaml") {
            return (unexpanded.map(\.id), "An include may load it, so the includes Ant Farm couldn't work out. \(couldNotExpand(include))", .warning)
        }
        if let index = components.firstIndex(of: "roles"), index + 1 < components.count {
            // An include_role whose name couldn't be worked out may use it.
            let includes = map.tasks.filter { $0.unexpanded == true && $0.action.hasSuffix("include_role") }
            if let include = includes.first {
                return (includes.map(\.id), "An include_role Ant Farm couldn't work out may use the \(components[index + 1]) role, so those includes. \(couldNotExpand(include))", .warning)
            }
            return ([], "The \(components[index + 1]) role isn't used by these playbooks", .nothing)
        }
        if file == "ansible.cfg" {
            return ([], "Ansible's settings changed. Check whether that changes what tasks do.", .warning)
        }
        // A module in a collection in the repository runs as the tasks whose action names it.
        if let index = components.firstIndex(of: "ansible_collections"), index + 4 < components.count,
           components[index + 3] == "plugins" {
            let namespace = components[index + 1], collection = components[index + 2]
            let module = ((file as NSString).deletingPathExtension as NSString).lastPathComponent
            if components[index + 4] == "modules" || components[index + 4] == "action" {
                let users = map.tasks.filter { $0.action == "\(namespace).\(collection).\(module)" || $0.action == module }
                if !users.isEmpty {
                    return (users.map(\.id), "The \(namespace).\(collection).\(module) module changed, so the tasks that run it", .tasks)
                }
            }
            return ([], "Code in the \(namespace).\(collection) collection. Check which tasks use it.", .warning)
        }
        if components.contains(where: { ["library", "module_utils"].contains($0) || $0.hasSuffix("_plugins") }) {
            // A module in library/ runs as the tasks whose action is its name.
            let module = ((file as NSString).deletingPathExtension as NSString).lastPathComponent
            let users = components.contains("library") ? map.tasks.filter { $0.action.split(separator: ".").last.map(String.init) == module } : []
            if !users.isEmpty {
                return (users.map(\.id), "The \(module) module changed, so the tasks that run it", .tasks)
            }
            return ([], "Plugin code. Check which tasks use it.", .warning)
        }
        return ([], "Not used by Ansible", .nothing)
    }

    /// Whether a name a task sets gives a variable it reads. `*` is an include_vars whose
    /// file couldn't be read; `ansible_*` is the facts setup and gather_facts gather.
    private static func provides(_ produced: String, _ read: String) -> Bool {
        produced == read || produced == "*" || (produced == "ansible_*" && read.hasPrefix("ansible_"))
    }

    private static func endMatches(_ pattern: String, _ path: String) -> Bool {
        guard let regex = try? Regex(pattern) else { return true }
        return path.firstMatch(of: regex) != nil
    }

    /// A pattern Swift can't read may match, so it counts.
    private static func matches(_ pattern: String, _ path: String) -> Bool {
        guard let regex = try? Regex(pattern) else { return true }
        return path.wholeMatch(of: regex) != nil
    }

    private mutating func noteHandler(_ handler: TaskMap.MappedTask) {
        let note = "The “\(handler.handlerName ?? handler.name)” handler changed. Handlers run only when a task that notifies them makes a change, so it takes effect the next time one does."
        if !notes.contains(note) { notes.append(note) }
    }

    /// Which include couldn't be worked out, and why.
    private static func couldNotExpand(_ include: TaskMap.MappedTask) -> String {
        let reason = include.unexpandedReason.map { ": \($0)" } ?? ""
        return "Couldn't work out what “\(include.name)” includes\(reason)"
    }

    static func list(_ names: [String], limit: Int) -> String {
        let shown = names.prefix(limit).joined(separator: ", ")
        return names.count > limit ? "\(shown), and \(names.count - limit) more" : shown
    }
}
