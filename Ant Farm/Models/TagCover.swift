//
//  TagCover.swift
//  Ant Farm
//

import Foundation

/// Chooses the tags that run every required task and as few others as possible.
///
/// This is the red-blue set cover problem (Carr et al., 2000): each tag selects a set of
/// tasks; the required tasks are blue and every other task is red. Pick tags that cover
/// all blue tasks while covering the fewest red ones, where a red task counts once no
/// matter how many chosen tags select it. That's what makes a tag shared by two plays
/// that both need to run free, while a tag that drags in another play costs its tasks.
///
/// The problem is NP-hard in general, but a playbook has tens of tags, so a branch and
/// bound search finds the best answer: fewest extra tasks, then fewest tags, then the
/// narrowest tags. Skip tags remove extra tasks when a tag selects only tasks that
/// aren't needed.
nonisolated struct TagCover: Equatable, Sendable {
    /// Tags to run (`--tags`).
    var include: [String]
    /// Tags to skip (`--skip-tags`).
    var skip: [String]
    /// Tasks that run but aren't needed.
    var extra: [Int]
    /// Required tasks no tag selects, such as ones tagged only `never`.
    var untaggable: [Int]
    /// Whether the search finished. When it gave up, the answer is the best it found.
    var isOptimal = true

    struct Candidate: Sendable {
        var id: Int
        var tags: Set<String>
        /// Tasks in plays with no hosts don't cost anything.
        var weight: Int
        /// The include that loads it, which must run for it to.
        var includedBy: Int? = nil
    }

    /// How many branches the search tries before settling for the best answer so far.
    static let searchLimit = 400_000

    /// The better of the best answers with and without skip tags, counting skip tags too,
    /// and without skips on a tie, since the command is easier to read.
    static func solve(tasks: [Candidate], required: Set<Int>, allowSkip: Bool = true) -> TagCover {
        let plain = solveOnce(tasks: tasks, required: required, allowSkip: false)
        guard allowSkip else { return plain }
        let skipping = solveOnce(tasks: tasks, required: required, allowSkip: true)
        let score = { (cover: TagCover) in (cover.extra.count, cover.include.count + cover.skip.count, cover.skip.count) }
        return score(skipping) < score(plain) ? skipping : plain
    }

    private static func solveOnce(tasks: [Candidate], required: Set<Int>, allowSkip: Bool) -> TagCover {
        let alwaysRuns: (Candidate) -> Bool = { $0.tags.contains("always") }
        let usable: (Candidate) -> Set<String> = usableTags

        var untaggable: [Int] = []
        var blueTasks: [Candidate] = []
        var needsAlways = false
        for task in tasks where required.contains(task.id) {
            if alwaysRuns(task) {
                needsAlways = true
            } else if usable(task).isEmpty {
                untaggable.append(task.id)
            } else {
                blueTasks.append(task)
            }
        }
        let redTasks = tasks.filter { !required.contains($0.id) && $0.weight > 0 }
        guard !blueTasks.isEmpty else {
            // Tasks tagged always run with any tags, and `--tags always` runs only them.
            let extra = needsAlways ? redTasks.filter(alwaysRuns).map(\.id).sorted() : []
            return TagCover(include: needsAlways ? ["always"] : [], skip: [], extra: extra, untaggable: untaggable.sorted())
        }

        // Each tag's blue and red tasks, as bit sets over those lists. Red tasks tagged always
        // run whatever is chosen, so they cost every answer the same. They're never skipped:
        // authors tag tasks always for what a run depends on, such as facts or a cache refresh.
        var blue: [String: BitSet] = [:]
        var red: [String: BitSet] = [:]
        var skipRed: [String: BitSet] = [:]
        let emptyRed = BitSet(count: redTasks.count)
        var alwaysRed = emptyRed
        var avoid = emptyRed
        for (index, task) in blueTasks.enumerated() {
            for tag in usable(task) { blue[tag, default: BitSet(count: blueTasks.count)].insert(index) }
        }
        for (index, task) in redTasks.enumerated() {
            if alwaysRuns(task) {
                alwaysRed.insert(index)
            } else {
                for tag in usable(task) { red[tag, default: emptyRed].insert(index) }
            }
            if task.tags.contains("never") { avoid.insert(index) }
            if !alwaysRuns(task) {
                for tag in skippableTags(task) { skipRed[tag, default: emptyRed].insert(index) }
            }
        }
        // A never task that a tag every answer needs already runs, so other tags that run it cost nothing more.
        for task in blueTasks where usable(task).count == 1 {
            avoid.subtract(red[usable(task).first!] ?? emptyRed)
        }

        // Tags that select no required task can be skipped to drop the red tasks they select.
        var skippable = emptyRed
        var skipTags: [String] = []
        if allowSkip {
            // Never skip a tag a required task has, even one that always runs.
            // Nor a tag an always task has, since skipping it would drop that task too.
            let needed = Set(tasks.filter { required.contains($0.id) }.flatMap(usable))
                .union(tasks.filter { required.contains($0.id) || alwaysRuns($0) }.flatMap(\.tags))
            for (tag, tasks) in skipRed where !needed.contains(tag) {
                skippable.formUnion(tasks)
                skipTags.append(tag)
            }
        }
        let size: (String) -> Int = { (blue[$0]?.count ?? 0) + (red[$0]?.count ?? 0) }

        // Candidates: tags that select a required task, without ones another tag beats outright.
        var candidates = blue.keys.sorted { (size($0), $0) < (size($1), $1) }
        // Tasks tagged never aren't part of a normal run, so avoid tags that would run one,
        // unless a required task can't run without it.
        let safe = candidates.filter { (red[$0] ?? emptyRed).intersection(avoid).subtracting(skippable).isEmpty }
        var safeBlue = BitSet(count: blueTasks.count)
        safe.forEach { safeBlue.formUnion(blue[$0]!) }
        candidates = candidates.filter { tag in safe.contains(tag) || !blue[tag]!.isSubset(of: safeBlue) }

        let cost: (String) -> BitSet = { (red[$0] ?? emptyRed).subtracting(skippable) }
        candidates = candidates.filter { tag in
            !candidates.contains { other in
                guard other != tag, let otherBlue = blue[other], let tagBlue = blue[tag],
                      tagBlue.isSubset(of: otherBlue), cost(other).isSubset(of: cost(tag)) else { return false }
                // Between tags that do the same, keep the narrowest.
                let same = otherBlue.isSubset(of: tagBlue) && cost(tag).isSubset(of: cost(other))
                return !same || (size(other), other) < (size(tag), tag)
            }
        }

        var search = Search(
            candidates: candidates,
            blue: candidates.map { blue[$0]! },
            cost: candidates.map(cost),
            size: candidates.map(size),
            blueCount: blueTasks.count,
            emptyRed: emptyRed
        )
        search.run()

        let include = search.best.map { candidates[$0] }
        var selectedRed = alwaysRed
        for tag in include { selectedRed.formUnion(red[tag] ?? emptyRed) }

        // Skip tags for the red tasks that can be skipped: greedily, since every choice
        // removes the same tasks and only the number of tags differs.
        var toSkip = selectedRed.intersection(skippable)
        var skip: [String] = []
        while !toSkip.isEmpty {
            guard let tag = skipTags
                .map({ ($0, skipRed[$0]!.intersection(toSkip).count) })
                .filter({ $0.1 > 0 })
                .max(by: { ($0.1, $1.0) < ($1.1, $0.0) })?.0 else { break }
            skip.append(tag)
            toSkip.subtract(skipRed[tag]!)
            selectedRed.subtract(skipRed[tag]!)
        }

        // A task under an include the skip tags leave out doesn't run either.
        let byID = Dictionary(tasks.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        func loaded(_ task: Candidate, depth: Int = 0) -> Bool {
            guard let parent = task.includedBy.flatMap({ byID[$0] }), depth < 64 else { return true }
            return runs(parent.tags, include: include, skip: skip) && loaded(parent, depth: depth + 1)
        }
        return TagCover(
            include: include.sorted(),
            skip: skip.sorted(),
            extra: selectedRed.indices.map { redTasks[$0] }.filter { loaded($0) }.map(\.id).sorted(),
            untaggable: untaggable.sorted(),
            isOptimal: search.finished
        )
    }

    /// Tags that select a task with `--tags`. A task with no tags has Ansible's `untagged`.
    static func usableTags(_ task: Candidate) -> Set<String> {
        task.tags.isEmpty ? ["untagged"] : task.tags.subtracting(ChangeImpact.specialTags)
    }

    /// Tags that leave a task out with `--skip-tags`. Never `always`, which also turns off
    /// fact gathering.
    static func skippableTags(_ task: Candidate) -> Set<String> {
        task.tags.isEmpty ? ["untagged"] : task.tags.subtracting(ChangeImpact.specialTags)
    }

    /// Whether Ansible runs a task with these tags, following `Taggable.evaluate_tags`.
    static func runs(_ tags: Set<String>, include: [String], skip: [String]) -> Bool {
        let tags = tags.isEmpty ? ["untagged"] : tags
        let included = include.isEmpty ? !tags.contains("never")
            : tags.contains("always") || !tags.isDisjoint(with: include)
        return included && tags.isDisjoint(with: skip)
    }
}

/// Branch and bound over tags: branch on the uncovered required task with the fewest
/// tags that select it, trying the cheapest tag first, and drop any branch that already
/// costs as much as the best answer.
private nonisolated struct Search {
    let candidates: [String]
    let blue: [BitSet]
    let cost: [BitSet]
    let size: [Int]
    let blueCount: Int
    let emptyRed: BitSet

    var best: [Int] = []
    var bestScore = (Int.max, Int.max, Int.max)
    var steps = 0
    var finished = true

    /// For each required task, the candidates that select it.
    private var covering: [[Int]] = []

    init(candidates: [String], blue: [BitSet], cost: [BitSet], size: [Int], blueCount: Int, emptyRed: BitSet) {
        self.candidates = candidates
        self.blue = blue
        self.cost = cost
        self.size = size
        self.blueCount = blueCount
        self.emptyRed = emptyRed
        covering = (0..<blueCount).map { task in candidates.indices.filter { blue[$0].contains(task) } }
    }

    mutating func run() {
        greedy()
        var chosen: [Int] = []
        branch(covered: BitSet(count: blueCount), red: emptyRed, chosen: &chosen, width: 0)
    }

    /// A first answer to prune against: the tag with the least new cost per newly covered task.
    private mutating func greedy() {
        var covered = BitSet(count: blueCount)
        var red = emptyRed
        var chosen: [Int] = []
        while covered.count < blueCount {
            let pick = candidates.indices
                .filter { !blue[$0].isSubset(of: covered) }
                .min { a, b in
                    let ga = Double(cost[a].subtracting(red).count) / Double(blue[a].subtracting(covered).count)
                    let gb = Double(cost[b].subtracting(red).count) / Double(blue[b].subtracting(covered).count)
                    return (ga, size[a]) < (gb, size[b])
                }
            guard let pick else { return }
            chosen.append(pick)
            covered.formUnion(blue[pick])
            red.formUnion(cost[pick])
        }
        // Drop tags a later pick made unnecessary.
        for tag in chosen.reversed() {
            let others = chosen.filter { $0 != tag }
            var rest = BitSet(count: blueCount)
            others.forEach { rest.formUnion(blue[$0]) }
            if rest.count == blueCount { chosen = others }
        }
        var finalRed = emptyRed
        chosen.forEach { finalRed.formUnion(cost[$0]) }
        best = chosen
        bestScore = (finalRed.count, chosen.count, chosen.reduce(0) { $0 + size[$1] })
    }

    private mutating func branch(covered: BitSet, red: BitSet, chosen: inout [Int], width: Int) {
        steps += 1
        if steps > TagCover.searchLimit {
            finished = false
            return
        }
        let score = (red.count, chosen.count, width)
        guard score < bestScore else { return }

        var target: Int?
        var fewest = Int.max
        for task in 0..<blueCount where !covered.contains(task) {
            let count = covering[task].count
            if count < fewest {
                fewest = count
                target = task
            }
        }
        guard let target else {
            best = chosen
            bestScore = score
            return
        }
        // Covering the target takes at least one more tag.
        if (red.count, chosen.count + 1) > (bestScore.0, bestScore.1) {
            return
        }
        let options = covering[target].sorted {
            (cost[$0].subtracting(red).count, size[$0], candidates[$0]) < (cost[$1].subtracting(red).count, size[$1], candidates[$1])
        }
        for option in options {
            chosen.append(option)
            branch(covered: covered.union(blue[option]), red: red.union(cost[option]), chosen: &chosen, width: width + size[option])
            chosen.removeLast()
        }
    }
}

/// A fixed-size set of small integers.
nonisolated struct BitSet: Equatable, Sendable {
    private var words: [UInt64]

    init(count: Int) {
        words = Array(repeating: 0, count: max(1, (count + 63) / 64))
    }

    mutating func insert(_ index: Int) { words[index / 64] |= 1 << UInt64(index % 64) }
    func contains(_ index: Int) -> Bool { words[index / 64] & (1 << UInt64(index % 64)) != 0 }

    var count: Int { words.reduce(0) { $0 + $1.nonzeroBitCount } }
    var isEmpty: Bool { words.allSatisfy { $0 == 0 } }

    var indices: [Int] {
        var result: [Int] = []
        for (w, word) in words.enumerated() where word != 0 {
            for bit in 0..<64 where word & (1 << UInt64(bit)) != 0 { result.append(w * 64 + bit) }
        }
        return result
    }

    func union(_ other: BitSet) -> BitSet { BitSet(words: zip(words, other.words).map { $0 | $1 }) }
    func intersection(_ other: BitSet) -> BitSet { BitSet(words: zip(words, other.words).map { $0 & $1 }) }
    func subtracting(_ other: BitSet) -> BitSet { BitSet(words: zip(words, other.words).map { $0 & ~$1 }) }
    func isSubset(of other: BitSet) -> Bool { zip(words, other.words).allSatisfy { $0 & ~$1 == 0 } }
    mutating func formUnion(_ other: BitSet) { self = union(other) }
    mutating func subtract(_ other: BitSet) { self = subtracting(other) }

    private init(words: [UInt64]) { self.words = words }
}
