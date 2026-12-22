//
//  BestTagsSheet.swift
//  Ant Farm
//

import SwiftUI

/// Find Best Tags: pick the earliest change that isn't on the servers yet, and Ant Farm
/// selects the tags that run what those changes affect and little else.
struct BestTagsSheet: View {
    @Environment(\.dismiss) private var dismiss
    let workspace: Workspace
    /// The window's, so Edit > Undo there puts the old tags back.
    let undoManager: UndoManager?

    private enum Choice: Hashable {
        case uncommitted
        case commit(String)
    }

    private enum Phase {
        case loading
        case choosing
        case finding
        case found(BestTags, switchedPlaybook: Bool)
        case failed(String)
    }

    @State private var phase = Phase.loading
    @State private var hasUncommitted = false
    @State private var commits: [GitCommit] = []
    @State private var choice: Choice?
    @State private var work: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            switch phase {
            case .loading:
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            case .choosing:
                chooser
            case .finding:
                VStack(spacing: 10) {
                    ProgressView()
                    Text("Tracing changes to tasks…").foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .found(let best, let switched):
                BestTagsResultView(best: best, switchedPlaybook: switched)
            case .failed(let error):
                CommandErrorView(title: "Couldn't Find Tags", error: error, monospaced: true) {
                    Task { await load() }
                }
            }
            buttons
        }
        .padding(20)
        .frame(width: 560, height: 520)
        .task {
            // SwiftUI runs this again when the sheet reappears, such as after a tab switch.
            if case .loading = phase { await load() }
        }
    }

    // MARK: Choosing

    private var chooser: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Find Best Tags").font(.headline)
            Text("Choose the earliest change your servers don't have yet. Ant Farm selects tags that run every task it and the later changes affect, and as few other tasks as possible.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            List(selection: $choice) {
                if hasUncommitted {
                    row(title: "Uncommitted Changes", detail: "Changes you haven't committed yet", index: -1)
                        .tag(Choice.uncommitted)
                }
                Section("Recent Commits") {
                    ForEach(Array(commits.enumerated()), id: \.element.id) { index, commit in
                        row(
                            title: commit.subject,
                            detail: "\(commit.shortHash) · \(commit.author) · \(commit.date.formatted(.relative(presentation: .named)))",
                            index: index
                        )
                        .tag(Choice.commit(commit.hash))
                    }
                }
            }
            .listStyle(.bordered)
            .alternatingRowBackgrounds()
            .contextMenu(forSelectionType: Choice.self) { _ in } primaryAction: { selection in
                if let first = selection.first {
                    choice = first
                    find()
                }
            }
        }
    }

    /// A row that shows whether its change is included: the chosen one and every one after it.
    private func row(title: String, detail: String, index: Int) -> some View {
        let included = isIncluded(index)
        // The chosen row is highlighted in the accent color, so its check uses the text color.
        let chosen = index == (commits.firstIndex { .commit($0.hash) == choice } ?? (choice == .uncommitted ? -1 : -2))
        return HStack(spacing: 8) {
            Image(systemName: included ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(chosen ? AnyShapeStyle(.primary) : included ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(Color.secondary.opacity(0.5)))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).lineLimit(1)
                Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
        .accessibilityValue(included ? "Included" : "")
    }

    /// Index -1 is uncommitted changes, then commits newest first.
    private func isIncluded(_ index: Int) -> Bool {
        switch choice {
        case .uncommitted: return index == -1
        case .commit(let hash):
            guard let chosen = commits.firstIndex(where: { $0.hash == hash }) else { return false }
            return index <= chosen
        case nil: return false
        }
    }

    // MARK: Buttons

    @ViewBuilder
    private var buttons: some View {
        HStack {
            Spacer()
            switch phase {
            case .found:
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            case .finding, .loading:
                Button("Cancel") { cancel() }
                    .keyboardShortcut(.cancelAction)
            case .choosing, .failed:
                Button("Cancel") { cancel() }
                    .keyboardShortcut(.cancelAction)
                Button("Find Best Tags") { find() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(choice == nil || isFailed)
            }
        }
    }

    private var isFailed: Bool {
        if case .failed = phase { return true }
        return false
    }

    // MARK: Work

    private func load() async {
        phase = .loading
        do {
            let root = try await GitChanges.root(of: workspace.directory)
            async let uncommitted = GitChanges.hasUncommittedChanges(in: root)
            async let recent = GitChanges.recentCommits(in: root)
            hasUncommitted = try await uncommitted
            commits = try await recent
            if choice == nil {
                choice = hasUncommitted ? .uncommitted : commits.first.map { .commit($0.hash) }
            }
            phase = .choosing
        } catch {
            phase = .failed(error.localizedDescription)
        }
    }

    /// Stops the search, so its answer can't change the tags later. Called from Cancel, not
    /// onDisappear, which SwiftUI also sends when the window becomes a background tab.
    private func cancel() {
        work?.cancel()
        work = nil
        dismiss()
    }

    private func find() {
        guard let choice, let tools = workspace.tools else { return }
        phase = .finding
        let commit: String? = if case .commit(let hash) = choice { hash } else { nil }
        let workspace = workspace
        work = Task {
            do {
                let best = try await BestTags.find(
                    since: commit,
                    directory: workspace.directory,
                    playbooks: workspace.playbooks.map(\.path),
                    currentPlaybook: workspace.selectedPlaybookPath,
                    inventory: workspace.selectedInventory?.paths ?? [],
                    inventories: workspace.inventories.map(\.paths),
                    extraArguments: workspace.extraArgumentList,
                    tools: tools
                )
                guard !Task.isCancelled else { return }
                let switched = workspace.apply(best, undoManager: undoManager)
                phase = .found(best, switchedPlaybook: switched)
            } catch {
                guard !Task.isCancelled else { return }
                phase = .failed(error.localizedDescription)
            }
        }
    }
}

/// What Find Best Tags chose, and why.
struct BestTagsResultView: View {
    let best: BestTags
    let switchedPlaybook: Bool

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                header
                if switchedPlaybook, let playbook = best.playbook {
                    Label("Switched to \(playbook), which has the tasks to run.", systemImage: "arrow.triangle.swap")
                        .foregroundStyle(.orange)
                }
                ForEach(best.notes, id: \.self) { note in
                    Label(note, systemImage: "exclamationmark.triangle")
                        .symbolRenderingMode(.multicolor)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if !best.tasks.isEmpty {
                    section("Tasks to Run") {
                        ForEach(best.tasks) { task($0) }
                    }
                }
                if !best.extra.isEmpty {
                    section("Also Runs") {
                        ForEach(best.extra) { task($0) }
                    }
                }
                section("Changed Files") {
                    ForEach(best.impact.files) { file in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Image(systemName: icon(file.outcome))
                                .foregroundStyle(color(file.outcome))
                                .accessibilityLabel(label(file.outcome))
                            VStack(alignment: .leading, spacing: 2) {
                                Text(file.path).font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                                if !file.detail.isEmpty {
                                    Text(file.detail).font(.caption).foregroundStyle(.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder
    private var header: some View {
        if !best.cover.include.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text("Selected \(best.cover.include.count == 1 ? "1 Tag" : "\(best.cover.include.count) Tags")")
                    .font(.headline)
                FlowLayout {
                    ForEach(best.cover.include, id: \.self) { chip($0, systemImage: "checkmark.circle.fill", color: .accentColor) }
                    ForEach(best.cover.skip, id: \.self) { chip($0, systemImage: "minus.circle.fill", color: .red) }
                }
                Text(summary).foregroundStyle(.secondary)
            }
        } else {
            VStack(alignment: .leading, spacing: 4) {
                let needsChecking = best.impact.files.contains { $0.outcome == .warning }
                let wholePlay = best.impact.wholePlays.contains { $0.playbook == best.playbook }
                // Tasks that need to run but were left out, such as ones tagged never or in a play
                // with no hosts, are in the notes.
                let leftOut = !best.impact.required.isEmpty
                Text(wholePlay ? "Tags Can't Cover These Changes" : leftOut ? "No Tags Can Run These Tasks" : needsChecking ? "Tags Can't Cover These Changes" : "Nothing to Run")
                    .font(.headline)
                Text(leftOut || needsChecking
                     ? "The selection is unchanged. Check the notes below."
                     : "None of the \(best.changedFileCount == 1 ? "changed file" : "\(best.changedFileCount) changed files") change what a task does, so the selection is unchanged.")
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var summary: String {
        let needed = best.tasks.count == 1 ? "1 task needs" : "\(best.tasks.count) tasks need"
        let extra = best.extra.isEmpty ? "Nothing else runs." : (best.extra.count == 1 ? "1 other task runs too." : "\(best.extra.count) other tasks run too.")
        return "\(needed) to run in \(best.playbook ?? "the playbook"). \(extra)"
    }

    private func chip(_ tag: String, systemImage: String, color: Color) -> some View {
        Label(tag, systemImage: systemImage)
            .labelStyle(.titleAndIcon)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(color.opacity(0.12), in: Capsule())
            .foregroundStyle(color == .red ? Color.red : Color.primary)
            .accessibilityLabel(color == .red ? "Skip \(tag)" : tag)
    }

    private func task(_ item: BestTags.Item) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Text(item.name)
                Text(item.play).font(.caption).foregroundStyle(.tertiary)
            }
            if let reason = item.reasons.first {
                Text(item.reasons.count > 1 ? "\(reason), and \(item.reasons.count - 1) more" : reason)
                    .font(.caption).foregroundStyle(.secondary)
                    .help(item.reasons.joined(separator: "\n"))
            }
        }
    }

    private func section(_ title: String, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.subheadline.weight(.semibold))
            content()
        }
    }

    private func icon(_ outcome: ChangeImpact.FileReport.Outcome) -> String {
        switch outcome {
        case .tasks: "checklist"
        case .nothing: "minus.circle"
        case .warning: "exclamationmark.triangle"
        }
    }

    private func color(_ outcome: ChangeImpact.FileReport.Outcome) -> Color {
        switch outcome {
        case .tasks: .accentColor
        case .nothing: .secondary
        case .warning: .orange
        }
    }

    private func label(_ outcome: ChangeImpact.FileReport.Outcome) -> String {
        switch outcome {
        case .tasks: "Tasks to run"
        case .nothing: "Nothing to run"
        case .warning: "Needs checking"
        }
    }
}
