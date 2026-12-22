//
//  TaskMap.swift
//  Ant Farm
//

import Foundation

/// What `Helpers/taskmap.py` reports about a project's tasks: where each is written,
/// its tags, and the variables and files it uses.
nonisolated struct TaskMap: Decodable, Sendable {
    struct Playbook: Decodable, Sendable {
        var path: String
        var plays: [Play]
        /// Its `import_playbook` lines, with the plays each brings in.
        var imports: [Import]?
    }

    struct Import: Decodable, Sendable {
        var span: Span
        var plays: [Int]
    }

    struct Play: Decodable, Sendable {
        var index: Int
        var name: String
        var hosts: [String]
        var tags: [String]
        /// The play's own lines, such as `hosts:` and `become:`, outside its task lists.
        var header: Span?
        /// Lines of each variable in the play's `vars:`.
        var variables: [String: [Int]] = [:]
        /// Variables the play's keywords, such as `environment:`, read.
        var reads: [String]?
        /// Its hosts are a group `group_by` or `add_host` makes at run time.
        var dynamicHosts: Bool?
        /// It gathers facts at its start, which it does whatever tags a run picks.
        var gathersFacts: Bool?
    }

    /// Lines in one file where a change changes a task. Changes only within `inert`
    /// (a task's `name:` and `tags:`) don't change what it does on a host.
    struct Span: Decodable, Sendable {
        var file: String
        var ranges: [[Int]]
        var inert: [[Int]]

        func covers(_ line: Int) -> Bool {
            contains(line) && !inert.contains { $0.count == 2 && $0[0] <= line && line <= $0[1] }
        }

        /// Whether the line is inside, inert or not. Lines were removed next to a removal's
        /// position, so a removed `when:` beside `tags:` still counts.
        func contains(_ line: Int) -> Bool {
            ranges.contains { $0.count == 2 && $0[0] <= line && line <= $0[1] }
        }
    }

    struct MappedTask: Decodable, Sendable {
        var id: Int
        var playbook: String
        var play: Int
        var name: String
        var action: String
        var role: String?
        var roleDir: String?
        var file: String
        var line: Int?
        /// The task itself, then the blocks, imports, and role entries it is under.
        var spans: [Span]
        var tags: [String]
        var reads: [String]
        var conditionReads: [String]
        var registers: [String]
        var sets: [String]
        /// Templates and files it reads; folders end with `/`.
        var files: [String]
        /// Regexes for files it may read, when part of a name couldn't be worked out.
        var patterns: [String]
        var unresolved: [String]
        var includedBy: Int?
        /// The end_play and end_host tasks before it in its play.
        var gatedBy: [Int]?
        var notify: [String]
        var factGated: Bool
        var unexpanded: Bool?
        /// Why its included files couldn't all be worked out.
        var unexpandedReason: String?
        var listen: [String]?
        var handlerName: String?
    }

    struct Template: Decodable, Sendable {
        var reads: [String]
        /// Templates it includes or files it looks up.
        var files: [String]
    }

    struct ChangedVariables: Decodable, Sendable {
        var file: String
        var names: [String]
        /// The file couldn't be read, so which variables changed is unknown.
        var unknown: Bool
        var reason: String?
        var inventory: Bool?
        var addedHosts: [String]?
        /// Hosts that joined groups, with the groups.
        var joinedGroups: [String: [String]]?
        /// Hosts or groups were added, removed, or regrouped.
        var membership: Bool?
        /// Role entries whose only changes are to `names`, so a change on their lines counts
        /// only for the tasks that read those names.
        var quiet: [[Int]]?
    }

    var playbooks: [Playbook]
    var tasks: [MappedTask]
    var handlers: [MappedTask]
    var templates: [String: Template]
    /// Each variable and the variables its definitions read.
    var variables: [String: [String]]
    /// Regexes for files that variables read through lookups, matched against a path's end.
    var variableFiles: [String: [String]]?
    var roles: [String]
    var changedVariables: [ChangedVariables]
    /// Changed YAML files whose data is the same: only comments, blank lines, or layout changed.
    var sameData: [String]?
    /// Where removal hunks took out only whole tasks or role entries, by file.
    var wholeRemovals: [String: [Int]]?
    /// Names the removed tasks registered or set, by file, so the tasks that read them run.
    var removedNames: [String: [String]]?
    /// Where each removal that isn't a whole task belongs, by file and position: `[line, 0]`
    /// counts unless the line is inert, `[line, 1]` always counts.
    var removalPlaces: [String: [String: [[Int]]]]?
    var warnings: [String]

    func play(_ playbook: String, _ index: Int) -> Play? {
        playbooks.first { $0.path == playbook }?.plays.first { $0.index == index }
    }
}
