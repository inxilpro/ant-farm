//
//  BestTagsTests.swift
//  Ant FarmTests
//

import Foundation
import Testing
@testable import Ant_Farm

struct TagCoverTests {
    private func task(_ id: Int, _ tags: [String], weight: Int = 1) -> TagCover.Candidate {
        .init(id: id, tags: Set(tags), weight: weight)
    }

    /// A play's broad tags reach other plays; its one narrow tag doesn't.
    @Test func prefersTheTagOnlyThisPlayHas() {
        let tasks = [
            task(1, ["web", "nginx", "packages", "nginx-config"]),
            task(2, ["web", "nginx", "packages"]),
            task(3, ["worker", "packages"]),
            task(4, ["db", "packages"]),
        ]
        let cover = TagCover.solve(tasks: tasks, required: [1])
        #expect(cover.include == ["nginx-config"])
        #expect(cover.extra.isEmpty)
    }

    /// One shared tag beats two narrow ones when everything it selects is needed anyway.
    @Test func prefersASharedTagWhenBothPlaysNeedIt() {
        let tasks = [
            task(1, ["env", "web-env"]),
            task(2, ["env", "worker-env"]),
            task(3, ["web-other"]),
        ]
        let cover = TagCover.solve(tasks: tasks, required: [1, 2])
        #expect(cover.include == ["env"])
    }

    /// Fewer extra tasks wins over fewer tags, and an extra task selected by two chosen tags counts once.
    @Test func countsExtraTasksOnceAcrossTags() {
        let tasks = [
            task(1, ["a", "wide"]),
            task(2, ["b", "wide"]),
            task(3, ["a", "b"]),          // extra, shared by a and b
            task(4, ["wide"]),            // extra
            task(5, ["wide"]),            // extra
        ]
        let cover = TagCover.solve(tasks: tasks, required: [1, 2], allowSkip: false)
        #expect(cover.include == ["a", "b"])
        #expect(cover.extra == [3])
    }

    @Test func skipsTagsThatOnlySelectUnneededTasks() {
        let tasks = [
            task(1, ["deploy", "app-config"]),
            task(2, ["deploy", "app-restart"]),
            task(3, ["deploy", "app-warm"]),
            task(4, ["app-config"]),
        ]
        // app-config alone runs task 4; deploy runs task 3, which skipping app-warm removes.
        let cover = TagCover.solve(tasks: tasks, required: [1, 2])
        #expect(cover.include == ["deploy"])
        #expect(cover.skip == ["app-warm"])
        #expect(cover.extra.isEmpty)
        for task in tasks {
            #expect(TagCover.runs(task.tags, include: cover.include, skip: cover.skip) == [1, 2].contains(task.id))
        }
    }

    @Test func neverSkipsATagARequiredTaskHas() {
        let tasks = [
            task(1, ["always", "facts"]),
            task(2, ["deploy"]),
            task(3, ["deploy", "facts"]),
        ]
        let cover = TagCover.solve(tasks: tasks, required: [1, 2])
        #expect(!cover.skip.contains("facts"))
    }

    @Test func handlesAlwaysUntaggedAndHostlessTasks() {
        let tasks = [
            task(1, ["always"]),
            task(2, []),
            task(3, ["x"]),
            task(4, ["x"], weight: 0),   // a play with no hosts
            task(5, ["y"]),
        ]
        let cover = TagCover.solve(tasks: tasks, required: [1, 2, 3])
        #expect(cover.include == ["untagged", "x"])
        #expect(cover.untaggable.isEmpty)
        #expect(cover.extra.isEmpty)
    }

    /// `--tags always` runs only the tasks tagged always.
    @Test func selectsAlwaysWhenOnlyAlwaysTasksAreNeeded() {
        let cover = TagCover.solve(tasks: [task(1, ["always", "facts"]), task(2, ["x"])], required: [1])
        #expect(cover.include == ["always"])
        #expect(!TagCover.runs(["x"], include: cover.include, skip: cover.skip))
    }

    /// A tag that would also run a task tagged never loses to one that doesn't, even at a higher cost.
    @Test func avoidsTagsThatRunNeverTasks() {
        let tasks = [
            task(1, ["db", "db-config"]),
            task(2, ["db-config"]),
            task(3, ["db", "never", "db-reset"]),
        ]
        let cover = TagCover.solve(tasks: tasks, required: [1], allowSkip: false)
        #expect(cover.include == ["db-config"])
        #expect(cover.extra == [2])
    }

    /// A never task that the only tag for a required task already runs doesn't rule out other tags.
    @Test func ignoresNeverTasksARequiredTagRunsAnyway() {
        let tasks = [
            task(1, ["db"]),
            task(2, ["web", "shared"]),
            task(3, ["db", "shared", "never"]),
            task(4, ["web"]),
            task(5, ["web"]),
        ]
        // db is forced and runs task 3; shared then covers task 2 at no extra cost.
        let cover = TagCover.solve(tasks: tasks, required: [1, 2], allowSkip: false)
        #expect(cover.include == ["db", "shared"])
        #expect(cover.extra == [3])
    }

    /// Tasks under an include that the skip tags leave out don't run, so they aren't extra.
    @Test func leavesOutTasksUnderASkippedInclude() {
        let tasks: [TagCover.Candidate] = [
            .init(id: 1, tags: ["deploy"], weight: 1),
            .init(id: 2, tags: ["deploy", "extras"], weight: 1),
            .init(id: 3, tags: ["deploy", "extras-inner"], weight: 1, includedBy: 2),
        ]
        let cover = TagCover.solve(tasks: tasks, required: [1])
        #expect(cover.include == ["deploy"])
        #expect(cover.skip == ["extras"] || cover.skip == ["extras", "extras-inner"])
        #expect(cover.extra.isEmpty)
    }

    /// Tasks tagged always run whatever is chosen. They're listed as extra but never skipped,
    /// since `--skip-tags always` also turns off fact gathering.
    @Test func neverSkipsAlwaysTasks() {
        let tasks = [task(1, ["deploy"]), task(2, ["always", "facts"]), task(3, ["always"]), task(4, ["deploy", "facts"])]
        let cover = TagCover.solve(tasks: tasks, required: [1])
        #expect(cover.include == ["deploy"])
        #expect(!cover.skip.contains("always"))
        #expect(!cover.skip.contains("facts"))
        #expect(cover.extra == [2, 3, 4])
    }
}

struct ChangeImpactTests {
    private static let root = "/repo"

    /// A playbook shaped like a typical one: shared templates deployed by looping tasks
    /// with the same name, a check task that registers a result, and role defaults.
    private static let map: TaskMap = {
        let json = """
        {
          "playbooks": [{"path": "site.yml", "plays": [
            {"index": 0, "name": "Web", "hosts": ["web1"], "tags": [],
             "header": {"file": "/repo/site.yml", "ranges": [[1, 3]], "inert": [[1, 1]]},
             "variables": {"web_port": [3, 3]}},
            {"index": 1, "name": "Empty", "hosts": [], "tags": [], "header": null, "variables": {}}
          ]}],
          "tasks": [
            \(task(0, name: "Deploy nginx config", line: 1, end: 6, tags: ["nginx", "nginx-config"], reads: ["nginx_confs", "worker_count"], files: ["/repo/roles/nginx/templates/nginx/nginx.conf.j2"])),
            \(task(1, name: "Deploy nginx config", line: 8, end: 13, tags: ["nginx", "nginx-sites"], reads: ["nginx_sites", "site_dir"], files: ["/repo/roles/nginx/templates/nginx/default.j2"])),
            \(task(2, name: "Check release", line: 15, end: 18, tags: ["nginx", "release"], registers: ["release_dir"])),
            \(task(3, name: "Create release", line: 20, end: 24, tags: ["nginx", "release-create"], reads: ["release_dir", "web_port"])),
            \(task(4, name: "Vhost", line: 26, end: 29, tags: ["nginx", "vhost"], patterns: ["^/repo/roles/nginx/templates/vhosts/[^/]*\\.conf\\.j2$"]))
          ],
          "handlers": [],
          "templates": {},
          "variables": {"site_dir": ["conf_dir"], "conf_dir": []},
          "roles": ["/repo/roles/nginx", "/repo/roles/unused_by_tasks"],
          "changedVariables": [
            {"file": "/repo/roles/nginx/defaults/main.yml", "names": ["conf_dir"], "unknown": false}
          ],
          "warnings": []
        }
        """
        return try! JSONDecoder().decode(TaskMap.self, from: Data(json.utf8))
    }()

    private static func task(
        _ id: Int, name: String, line: Int, end: Int, tags: [String],
        reads: [String] = [], registers: [String] = [], files: [String] = [], patterns: [String] = []
    ) -> String {
        """
        {"id": \(id), "playbook": "site.yml", "play": 0, "name": "\(name)", "action": "template",
         "role": "nginx", "roleDir": "/repo/roles/nginx", "file": "/repo/roles/nginx/tasks/main.yml", "line": \(line),
         "spans": [{"file": "/repo/roles/nginx/tasks/main.yml", "ranges": [[\(line), \(end)]], "inert": [[\(line), \(line)], [\(end), \(end)]]}],
         "tags": \(tags), "reads": \(reads), "conditionReads": [], "registers": \(registers), "sets": [],
         "files": \(files), "patterns": \(patterns), "unresolved": [], "includedBy": null, "notify": [], "factGated": false}
        """
    }

    private func analyze(_ changes: [FileChange]) -> ChangeImpact {
        ChangeImpact.analyze(Self.map, changes: changes, root: Self.root)
    }

    /// Two tasks share a name and template folder; the template decides which one runs.
    @Test func mapsATemplateToTheTaskThatDeploysIt() {
        let impact = analyze([FileChange(path: "roles/nginx/templates/nginx/default.j2", kind: .modified, lines: [1], hasLineDetail: true)])
        #expect(Set(impact.required.keys) == [1])
    }

    @Test func ignoresChangesToOnlyATasksNameOrTags() {
        let impact = analyze([FileChange(path: "roles/nginx/tasks/main.yml", kind: .modified, lines: [8, 13], hasLineDetail: true)])
        #expect(impact.required.isEmpty)
        let changed = analyze([FileChange(path: "roles/nginx/tasks/main.yml", kind: .modified, lines: [10], hasLineDetail: true)])
        #expect(Set(changed.required.keys) == [1])
    }

    /// Removing a `when:` after `tags:` leaves only inert lines around where it was.
    @Test func countsLinesRemovedNextToTagsOrName() {
        let impact = analyze([FileChange(path: "roles/nginx/tasks/main.yml", kind: .modified, removals: [13, 14], hasLineDetail: true)])
        #expect(Set(impact.required.keys) == [1])
    }

    /// Removing a whole task doesn't make the tasks beside it run.
    @Test func ignoresWholeRemovedTasks() {
        var map = Self.map
        map.wholeRemovals = ["/repo/roles/nginx/tasks/main.yml": [13]]
        var change = FileChange(path: "roles/nginx/tasks/main.yml", kind: .modified, removals: [13, 14], hasLineDetail: true)
        change.removedHunks = [[14, 19, 13]]
        #expect(ChangeImpact.analyze(map, changes: [change], root: Self.root).required.isEmpty)
    }

    /// A play setting affects every task in the play, which tags can't select, so it's a warning.
    @Test func warnsWhenAWholePlayIsAffected() {
        let impact = analyze([FileChange(path: "site.yml", kind: .modified, lines: [2], hasLineDetail: true)])
        #expect(impact.required.isEmpty)
        #expect(impact.notes.contains { $0.contains("“Web”") })
        #expect(impact.files.first?.outcome == .warning)
    }

    /// conf_dir changed in defaults; site_dir is defined from it, and task 1 reads site_dir.
    @Test func followsVariablesDefinedFromChangedOnes() {
        let impact = analyze([FileChange(path: "roles/nginx/defaults/main.yml", kind: .modified, lines: [2], hasLineDetail: true)])
        #expect(Set(impact.required.keys) == [1])
    }

    /// Task 3 uses what task 2 registers, so running task 3 needs task 2 too.
    @Test func addsTheTaskThatRegistersWhatARequiredTaskReads() {
        var map = Self.map
        // The helper compares the play's old and new vars: to say which changed.
        map.changedVariables.append(.init(file: "/repo/site.yml", names: ["web_port"], unknown: false))
        let impact = ChangeImpact.analyze(map, changes: [FileChange(path: "site.yml", kind: .modified, lines: [3], hasLineDetail: true)], root: Self.root)
        #expect(Set(impact.required.keys) == [2, 3])
        #expect(impact.required[2]?.first?.contains("release_dir") == true)
    }

    /// Task 3 reads a fact and task 2 is a setup task, as a role such as datadog has. A play
    /// that gathers facts has them anyway, so task 2's tag needn't run.
    @Test func needsNoSetupTaskWhenThePlayGathersFacts() {
        var map = Self.map
        map.tasks[2].registers = []
        map.tasks[2].sets = ["ansible_facts", "ansible_*"]
        map.tasks[3].reads = ["ansible_hostname"]
        let change = FileChange(path: "roles/nginx/tasks/main.yml", kind: .modified, lines: [22], hasLineDetail: true)
        #expect(Set(ChangeImpact.analyze(map, changes: [change], root: Self.root).required.keys) == [2, 3])
        map.playbooks[0].plays[0].gathersFacts = true
        #expect(Set(ChangeImpact.analyze(map, changes: [change], root: Self.root).required.keys) == [3])
        // A setup task after a task that writes local facts refreshes them.
        map.tasks[3].reads = ["ansible_local"]
        #expect(Set(ChangeImpact.analyze(map, changes: [change], root: Self.root).required.keys) == [2, 3])
    }

    @Test func matchesFilesWhoseNamesAreWorkedOutAtRunTime() {
        let impact = analyze([FileChange(path: "roles/nginx/templates/vhosts/web9.conf.j2", kind: .added)])
        #expect(Set(impact.required.keys) == [4])
        let other = analyze([FileChange(path: "roles/nginx/templates/vhosts/nested/web9.conf.j2", kind: .added)])
        #expect(other.required.isEmpty)
    }

    @Test func reportsFilesAnsibleDoesntUse() {
        let impact = analyze([
            FileChange(path: "terraform/main.tf", kind: .modified, lines: [1], hasLineDetail: true),
            FileChange(path: "roles/legacy/tasks/main.yml", kind: .modified, lines: [1], hasLineDetail: true),
            FileChange(path: "roles/nginx/templates/unused.j2", kind: .modified, lines: [1], hasLineDetail: true),
        ])
        #expect(impact.required.isEmpty)
        #expect(impact.files.allSatisfy { $0.outcome == .nothing })
    }

    /// A comment edit in a template changes what the task deploys, even though no task line changed.
    @Test func countsCommentEditsInDeployedFiles() {
        var map = Self.map
        map.sameData = ["/repo/roles/nginx/templates/nginx/default.j2"]
        let impact = ChangeImpact.analyze(map, changes: [FileChange(path: "roles/nginx/templates/nginx/default.j2", kind: .modified, lines: [1], hasLineDetail: true)], root: Self.root)
        #expect(Set(impact.required.keys) == [1])
        // In a task file it changes nothing.
        map.sameData = ["/repo/roles/nginx/tasks/main.yml"]
        let tasks = ChangeImpact.analyze(map, changes: [FileChange(path: "roles/nginx/tasks/main.yml", kind: .modified, lines: [10], hasLineDetail: true)], root: Self.root)
        #expect(tasks.required.isEmpty)
    }

    /// Removing the task that registers release_dir changes what task 3 sees.
    @Test func runsTasksThatReadWhatARemovedTaskSet() {
        var map = Self.map
        map.tasks.removeAll { $0.id == 2 }
        map.wholeRemovals = ["/repo/roles/nginx/tasks/main.yml": [15]]
        map.removedNames = ["/repo/roles/nginx/tasks/main.yml": ["release_dir"]]
        var change = FileChange(path: "roles/nginx/tasks/main.yml", kind: .modified, removals: [15, 16], hasLineDetail: true)
        change.removedHunks = [[15, 19, 15]]
        #expect(Set(ChangeImpact.analyze(map, changes: [change], root: Self.root).required.keys) == [3])
    }

    /// With a play to run in full, tags would run only part of what's needed, so none are chosen.
    @Test func choosesNoTagsWhenAWholePlayMustRun() {
        let impact = analyze([
            FileChange(path: "site.yml", kind: .modified, lines: [2], hasLineDetail: true),
            FileChange(path: "roles/nginx/templates/nginx/default.j2", kind: .modified),
        ])
        #expect(impact.wholePlays == [.init(playbook: "site.yml", play: "Web")])
        let best = BestTags.choose(map: Self.map, impact: impact, currentPlaybook: "site.yml", changedFileCount: 2)
        #expect(best.cover.include.isEmpty)
        #expect(best.tasks.map(\.id) == [1])
    }

    /// A removal counts where the helper placed it, such as the block a trailing `when:` was
    /// part of, not at the tasks on either side of it.
    @Test func countsRemovalsWhereTheHelperPlacedThem() {
        var map = Self.map
        map.removalPlaces = ["/repo/roles/nginx/tasks/main.yml": ["13": [[20, 1]]]]
        var change = FileChange(path: "roles/nginx/tasks/main.yml", kind: .modified, removals: [13, 14], hasLineDetail: true)
        change.removedHunks = [[14, 14, 13]]
        #expect(Set(ChangeImpact.analyze(map, changes: [change], root: Self.root).required.keys) == [2, 3])
    }

    /// A play to run in full in another playbook doesn't stop tags for this one.
    @Test func choosesTagsWhenTheWholePlayIsInAnotherPlaybook() {
        var impact = analyze([FileChange(path: "roles/nginx/templates/nginx/default.j2", kind: .modified)])
        impact.wholePlays = [.init(playbook: "db.yml", play: "Database")]
        let best = BestTags.choose(map: Self.map, impact: impact, currentPlaybook: "site.yml", changedFileCount: 2)
        #expect(best.cover.include == ["nginx-sites"])
    }

    /// Tags apply to an end_host before a task, so it must run too, or the task runs on hosts a full run stops.
    @Test func runsTheEndHostBeforeARequiredTask() {
        var map = Self.map
        map.tasks[1].gatedBy = [0]
        let impact = ChangeImpact.analyze(map, changes: [FileChange(path: "roles/nginx/templates/nginx/default.j2", kind: .modified)], root: Self.root)
        #expect(Set(impact.required.keys) == [0, 1])
    }

    /// An include that couldn't be worked out matters only for a changed task file it may load,
    /// and that file's row says why.
    @Test func explainsIncludesItCouldNotWorkOutOnTheFileTheyMayLoad() {
        var map = Self.map
        map.tasks[0].unexpanded = true
        map.tasks[0].unexpandedReason = "'os_tasks' is undefined"
        let impact = ChangeImpact.analyze(map, changes: [FileChange(path: "roles/nginx/tasks/other.yml", kind: .modified, lines: [1], hasLineDetail: true)], root: Self.root)
        #expect(Set(impact.required.keys) == [0, 1, 2, 3, 4])
        #expect(impact.files.first?.outcome == .warning)
        #expect(impact.files.first?.detail.contains("'os_tasks' is undefined") == true)
    }

    @Test func leavesOutPlaysWithNoHosts() {
        var map = Self.map
        map.tasks[1].play = 1
        let impact = ChangeImpact.analyze(map, changes: [FileChange(path: "roles/nginx/templates/nginx/default.j2", kind: .modified)], root: Self.root)
        let best = BestTags.choose(map: map, impact: impact, currentPlaybook: "site.yml", changedFileCount: 1)
        #expect(best.cover.include.isEmpty)
        #expect(best.notes.contains { $0.contains("Empty") })
    }
}

struct GitChangesTests {
    @Test func parsesChangedLines() {
        let diff = """
        diff --git a/roles/web/tasks/main.yml b/roles/web/tasks/main.yml
        index 1111111..2222222 100644
        --- a/roles/web/tasks/main.yml
        +++ b/roles/web/tasks/main.yml
        @@ -3 +3,2 @@ name
        -  apt: name=nginx
        +  apt: name=nginx
        +  become: true
        @@ -10,2 +11,0 @@
        --- removed line that looks like a header
        -  tags: [x]
        @@ -20 +19 @@
        -# old comment
        +# new comment
        diff --git a/new.j2 b/new.j2
        new file mode 100644
        index 0000000..3333333
        --- /dev/null
        +++ b/new.j2
        @@ -0,0 +1 @@
        +hello
        diff --git a/gone.yml b/gone.yml
        deleted file mode 100644
        index 4444444..0000000
        --- a/gone.yml
        +++ /dev/null
        @@ -1 +0,0 @@
        -x: 1
        diff --git a/empty.txt b/empty.txt
        new file mode 100644
        index 0000000..e69de29
        """
        let changes = GitChanges.parseDiff(diff)
        #expect(changes.map(\.path) == ["roles/web/tasks/main.yml", "new.j2", "gone.yml", "empty.txt"])
        // Comments count: one may be inside a block of text.
        #expect(changes[0].lines == [3, 4, 19])
        #expect(changes[0].removals == [11, 12])
        #expect(changes[1].kind == .added)
        #expect(changes[2].kind == .deleted)
        #expect(changes[3].kind == .added)
        #expect(!changes[3].hasLineDetail)
    }

    /// git ends a path that has a space with a tab on the ---/+++ lines.
    /// git quotes paths with non-ASCII letters; a rewrite hunk's removed lines count too.
    @Test func readsQuotedPathsAndRewrittenLines() {
        let diff = """
        diff --git "a/group_vars/web/caf\\303\\251.yml" "b/group_vars/web/caf\\303\\251.yml"
        index 1111111..2222222 100644
        --- "a/group_vars/web/caf\\303\\251.yml"
        +++ "b/group_vars/web/caf\\303\\251.yml"
        @@ -5,2 +5 @@
        -      when: x
        -      tags: [a]
        +      tags: [a, b]
        diff --git "a/files/logo caf\\303\\251.bin" "b/files/logo caf\\303\\251.bin"
        index 1111111..2222222 100644
        Binary files "a/files/logo caf\\303\\251.bin" and "b/files/logo caf\\303\\251.bin" differ
        """
        let changes = GitChanges.parseDiff(diff)
        #expect(changes.map(\.path) == ["group_vars/web/café.yml", "files/logo café.bin"])
        #expect(changes[0].removedHunks == [[5, 6, 5, 1]])
    }

    @Test func dropsTheTabAfterPathsWithSpaces() {
        let diff = "diff --git a/my role/a.yml b/my role/a.yml\nindex 1..2 100644\n--- a/my role/a.yml\t\n+++ b/my role/a.yml\t\n@@ -1 +1 @@\n-x\n+y\n"
        #expect(GitChanges.parseDiff(diff).map(\.path) == ["my role/a.yml"])
    }

    @Test func unquotesPaths() {
        #expect(GitChanges.unquote(#""caf\303\251 menu.yml""#) == "café menu.yml")
    }

    @Test func dropsArgumentsThatPrompt() {
        let extra = ["-e", "env=staging", "--vault-id", "dev@prompt", "--vault-id=prod@prompt", "--vault-id", "ci@.vault", "--ask-become-pass"]
        #expect(TaskMapper.withoutPrompts(extra) == ["-e", "env=staging", "--vault-id", "ci@.vault"])
    }

    @Test func findsAnsiblesPython() {
        let output = """
        ansible-playbook [core 2.19.0]
          python version = 3.13.5 (main, Jun 11 2025, 15:36:57) [Clang 17.0.0 (clang-1700.0.13.3)] (/opt/homebrew/Cellar/ansible/12.0.0/libexec/bin/python)
          jinja version = 3.1.6
        """
        #expect(TaskMapper.parsePythonPath(output) == "/opt/homebrew/Cellar/ansible/12.0.0/libexec/bin/python")
    }
}
