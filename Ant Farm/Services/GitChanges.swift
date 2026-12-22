//
//  GitChanges.swift
//  Ant Farm
//

import Foundation

/// A commit in the Find Best Tags list.
nonisolated struct GitCommit: Identifiable, Hashable, Sendable {
    var hash: String
    var shortHash: String
    var subject: String
    var author: String
    var date: Date

    var id: String { hash }
}

/// What changed in one file: the lines that changed in its current version, and the old
/// version to compare variables against.
nonisolated struct FileChange: Equatable, Sendable {
    enum Kind: Equatable, Sendable { case added, modified, deleted }

    /// Relative to the top of the repository.
    var path: String
    var kind: Kind
    /// Lines in the current file that changed. Empty for deleted files and files git
    /// treats as binary, which count as changed throughout.
    var lines: Set<Int> = []
    /// Where a hunk only removed lines: the lines on either side of them. Kept apart from
    /// `lines`, since the removed lines may not have been inert even when their neighbors are.
    var removals: Set<Int> = []
    /// Each hunk that only removed lines: its first and last old line, and its position in
    /// the current file.
    var removedHunks: [[Int]] = []
    /// Every hunk: its old start and line count, then its new start and line count.
    var hunks: [[Int]] = []
    /// Whether the diff showed lines; when false, the whole file counts as changed.
    var hasLineDetail = false
    /// Where the old version was saved, for files that have one.
    var oldCopy: URL?
}

/// Reads a repository's recent commits and what changed since one of them, with `git`.
nonisolated enum GitChanges {
    static let git = URL(fileURLWithPath: "/usr/bin/git")

    /// The top of the working tree, as git reports it (with symlinks resolved, like Python's realpath).
    @concurrent
    static func root(of directory: URL) async throws -> String {
        let output = try await run(["rev-parse", "--show-toplevel"], in: directory)
        return output.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    @concurrent
    static func hasUncommittedChanges(in root: String) async throws -> Bool {
        let output = try await run(["status", "--porcelain", "--untracked-files=normal"], in: URL(fileURLWithPath: root))
        return !output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    @concurrent
    static func recentCommits(in root: String, count: Int = 10) async throws -> [GitCommit] {
        // A repository with no commits yet has nothing to list.
        guard try await hasHead(in: URL(fileURLWithPath: root)) else { return [] }
        let output = try await run(
            ["log", "-n", "\(count)", "--format=%H%x1f%h%x1f%s%x1f%an%x1f%aI%x1e"],
            in: URL(fileURLWithPath: root)
        )
        return parseLog(output)
    }

    static func parseLog(_ output: String) -> [GitCommit] {
        let formatter = ISO8601DateFormatter()
        return output.split(separator: "\u{1e}").compactMap { record in
            let fields = record.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "\u{1f}", omittingEmptySubsequences: false)
            guard fields.count == 5 else { return nil }
            return GitCommit(
                hash: String(fields[0]),
                shortHash: String(fields[1]),
                subject: String(fields[2]),
                author: String(fields[3]),
                date: formatter.date(from: String(fields[4])) ?? .distantPast
            )
        }
    }

    /// Everything that changed after `commit`'s parent, through uncommitted and untracked
    /// files; with no commit, just what isn't committed. Old versions are saved in `scratch`.
    @concurrent
    static func changes(since commit: String?, in root: String, scratch: URL) async throws -> [FileChange] {
        let directory = URL(fileURLWithPath: root)
        let base: String
        if let commit {
            let parents = try await run(["rev-list", "--parents", "-n", "1", commit], in: directory)
                .split(separator: " ").dropFirst()
            if let parent = parents.first {
                base = String(parent).trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                // The first commit: compare with an empty tree, whichever hash format the repository uses.
                base = try await run(["hash-object", "-t", "tree", "/dev/null"], in: directory)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
        } else if try await hasHead(in: directory) {
            base = "HEAD"
        } else {
            base = try await run(["hash-object", "-t", "tree", "/dev/null"], in: directory)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }

        // Fixed prefixes, whatever diff.mnemonicPrefix or diff.noprefix say.
        let diff = try await run([
            // A submodule shows as one changed path, whatever diff.submodule or ignore settings say.
            "diff", "--no-renames", "--no-color", "--no-ext-diff", "--no-textconv", "--submodule=short", "--ignore-submodules=none",
            "--src-prefix=a/", "--dst-prefix=b/", "-U0", base, "--",
        ], in: directory)
        var changes = parseDiff(diff)
        let untracked = try await run(["ls-files", "--others", "--exclude-standard", "-z"], in: directory)
        for path in untracked.split(separator: "\0") where !path.isEmpty {
            changes.append(FileChange(path: String(path), kind: .added))
        }

        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        for index in changes.indices where changes[index].kind != .added {
            // Keep the file name, since Ansible picks inventory plugins by extension.
            let path = changes[index].path
            let copy = scratch.appending(path: "\(index)").appending(path: (path as NSString).lastPathComponent)
            guard let data = try? await ProcessRunner.run(git, arguments: ["show", "\(base):\(path)"], in: directory),
                  data.status == 0 else { continue }
            try FileManager.default.createDirectory(at: copy.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.stdout.write(to: copy)
            changes[index].oldCopy = copy
        }
        return changes
    }

    /// Parses `git diff -U0` output into the lines that changed in each file. Every hunk
    /// counts, even one that only changes a comment, which may be inside a block of text.
    static func parseDiff(_ output: String) -> [FileChange] {
        var changes: [FileChange] = []
        var inHeader = false
        var hunk: (start: Int, count: Int, oldStart: Int, oldCount: Int)?

        func finishHunk() {
            guard let current = hunk, !changes.isEmpty else { return }
            hunk = nil
            let index = changes.count - 1
            changes[index].hunks.append([current.oldStart, current.oldCount, current.start, current.count])
            if current.count == 0 {
                // Only removed lines: they were between `start` and the line after it.
                changes[index].removals.formUnion([max(current.start, 1), current.start + 1])
            } else {
                changes[index].lines.formUnion(current.start..<(current.start + current.count))
            }
            // Removed lines count on their own: a hunk that removes a `when:` and rewrites the
            // `tags:` beside it isn't only a tags change.
            if current.oldCount > 0 {
                changes[index].removedHunks.append([current.oldStart, current.oldStart + current.oldCount - 1, current.start, current.count])
            }
        }

        for line in output.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix("diff --git ") {
                finishHunk()
                // `diff --git a/path b/path`; the paths are the same without renames.
                let rest = line.dropFirst("diff --git ".count)
                var path = String(rest)
                if rest.hasSuffix("\""), let range = rest.range(of: " \"b/", options: .backwards) {
                    // `diff --git "a/caf\303\251" "b/caf\303\251"`: git quotes paths it escapes.
                    path = String(unquote(String(rest[rest.index(after: range.lowerBound)...])).dropFirst(2))
                } else if let range = rest.range(of: " b/", options: .backwards) {
                    path = String(rest[range.upperBound...])
                }
                changes.append(FileChange(path: path, kind: .modified))
                inHeader = true
                continue
            }
            guard !changes.isEmpty else { continue }
            let index = changes.count - 1
            if inHeader {
                if line.hasPrefix("new file mode") {
                    changes[index].kind = .added
                } else if line.hasPrefix("deleted file mode") {
                    changes[index].kind = .deleted
                } else if line.hasPrefix("+++ ") {
                    // git ends a path that has a space in it with a tab.
                    let target = unquote(String(line.dropFirst(4).trimmingSuffix("\t")))
                    if target != "/dev/null" {
                        changes[index].path = target.hasPrefix("b/") ? String(target.dropFirst(2)) : target
                    }
                } else if line.hasPrefix("--- ") {
                    let source = unquote(String(line.dropFirst(4).trimmingSuffix("\t")))
                    if source != "/dev/null", changes[index].kind == .deleted {
                        changes[index].path = source.hasPrefix("a/") ? String(source.dropFirst(2)) : source
                    }
                }
            }
            if line.hasPrefix("@@") {
                finishHunk()
                inHeader = false
                changes[index].hasLineDetail = true
                if let match = line.firstMatch(of: /^@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@/) {
                    hunk = (Int(match.3) ?? 0, match.4.flatMap { Int($0) } ?? 1, Int(match.1) ?? 0, match.2.flatMap { Int($0) } ?? 1)
                }
            }
        }
        finishHunk()
        return changes
    }

    /// git quotes paths with unusual characters, like `"caf\303\251.yml"`.
    static func unquote(_ path: String) -> String {
        guard path.hasPrefix("\""), path.hasSuffix("\""), path.count >= 2 else { return path }
        var bytes: [UInt8] = []
        var iterator = Array(path.dropFirst().dropLast().utf8).makeIterator()
        while let byte = iterator.next() {
            guard byte == UInt8(ascii: "\\"), let next = iterator.next() else {
                bytes.append(byte)
                continue
            }
            switch next {
            case UInt8(ascii: "n"): bytes.append(10)
            case UInt8(ascii: "t"): bytes.append(9)
            case UInt8(ascii: "0")...UInt8(ascii: "7"):
                var value = Int(next - UInt8(ascii: "0"))
                for _ in 0..<2 {
                    if let digit = iterator.next() { value = value * 8 + Int(digit - UInt8(ascii: "0")) }
                }
                bytes.append(UInt8(truncatingIfNeeded: value))
            default: bytes.append(next)
            }
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    private static func hasHead(in directory: URL) async throws -> Bool {
        let result = try await ProcessRunner.run(git, arguments: ["rev-parse", "--verify", "-q", "HEAD"], in: directory)
        return result.status == 0
    }

    private static func run(_ arguments: [String], in directory: URL) async throws -> String {
        let result = try await ProcessRunner.run(git, arguments: ["-c", "core.quotePath=true"] + arguments, in: directory)
        guard result.status == 0 else {
            throw AntFarmError.message(Discovery.failure("git \(arguments.first ?? "")", result))
        }
        return result.output
    }
}

private nonisolated extension Substring {
    func trimmingSuffix(_ suffix: String) -> Substring {
        hasSuffix(suffix) ? dropLast(suffix.count) : self
    }
}
