//
//  Workspace.swift
//  Ant Farm
//

import Foundation
import Observation

/// One folder of Ansible content: its inventories, playbooks, tags, and the current selections.
@Observable
final class Workspace {
    let directory: URL
    var tools: AnsibleTools?

    var name: String { directory.lastPathComponent }

    // Discovery
    private(set) var inventories: [InventorySource] = []
    private(set) var playbooks: [Playbook] = []
    private(set) var isDiscovering = false

    var selectedInventoryID: String? {
        didSet {
            guard selectedInventoryID != oldValue else { return }
            whatRunsChanged()
            save()
            if !suppressLoads {
                Task {
                    await loadInventoryContents()
                    await loadTags()
                }
                schedulePlan()
            }
        }
    }

    var selectedPlaybookPath: String? {
        didSet {
            guard selectedPlaybookPath != oldValue else { return }
            whatRunsChanged()
            save()
            if !suppressLoads {
                Task { await loadTags() }
                schedulePlan()
            }
        }
    }

    // Inventory contents
    private(set) var contents: InventoryContents = .empty
    private(set) var isLoadingInventory = false
    private(set) var inventoryError: String?

    // Tags
    private(set) var tags: [String] = []
    private(set) var isLoadingTags = false
    private(set) var tagsError: String?
    /// Tags Find Best Tags chose that `--list-tags` may not show, such as ones only on
    /// tasks a dynamic include loads.
    /// Tags Find Best Tags chose for each playbook that `--list-tags` may not print, such as
    /// ones only in dynamically included files. Kept per playbook, so Undo and Redo of a
    /// playbook switch find them again.
    @ObservationIgnored private var foundTags: [String: Set<String>] = [:]
    /// The playbook whose tags were last loaded. Until the first load, the selection is the
    /// one saved with this folder, which may hold tags only Find Best Tags found.
    @ObservationIgnored private var tagsLoadedFor: String?

    // Plan
    private(set) var plan: RunPlan?
    private(set) var isLoadingPlan = false
    private(set) var planError: String?
    @ObservationIgnored private var planTask: Task<Void, Never>?

    /// Callback plugin folders from ansible.cfg, kept when Ant Farm adds its own.
    private(set) var callbackPluginPaths = AnsibleConfig.defaultCallbackPluginPaths

    // Selections
    var limit = Selection() { didSet { selectionChanged(limit != oldValue) } }
    var tagSelection = Selection() { didSet { selectionChanged(tagSelection != oldValue) } }
    var extraArguments = "" { didSet { selectionChanged(extraArguments != oldValue) } }
    /// `--forks`; changing it doesn't change what runs, so it neither reloads the plan nor leaves Live mode.
    var forks: Int? { didSet { if forks != oldValue { save() } } }
    var mode: RunMode = .check
    /// Set when a live run starts, so the next change to what runs goes back to Check mode.
    @ObservationIgnored var returnsToCheck = false

    private(set) var history: [[String]] = []

    private var restoring = false
    private var suppressLoads = false

    var selectedInventory: InventorySource? {
        inventories.first { $0.id == selectedInventoryID }
    }

    var selectedPlaybook: Playbook? {
        playbooks.first { $0.path == selectedPlaybookPath }
    }

    init(directory: URL, tools: AnsibleTools?) {
        self.directory = directory.standardizedFileURL
        self.tools = tools
    }

    // MARK: Loading

    func reload() async {
        isDiscovering = true
        defer { isDiscovering = false }

        let directory = directory
        async let found = Discovery.inventories(in: directory)
        async let foundPlaybooks = Discovery.playbooks(in: directory)
        var config = AnsibleConfig()
        if let tools {
            config = await Discovery.config(in: directory, tools: tools)
        }
        callbackPluginPaths = config.callbackPluginPaths
        let configured = config.inventory

        var sources = await found
        if let configured {
            sources.insert(configured, at: 0)
        } else if sources.isEmpty {
            // Nothing found on disk; let Ansible fall back to its own default.
            sources = [InventorySource(paths: [], label: "Ansible default", hint: "/etc/ansible/hosts")]
        }
        inventories = sources
        playbooks = await foundPlaybooks
        history = RunHistory.load(from: directory)

        restore()
        schedulePlan()
        await loadInventoryContents()
        await loadTags()
    }

    func loadInventoryContents() async {
        guard let source = selectedInventory, let tools else {
            contents = .empty
            inventoryError = tools == nil ? nil : "Choose an inventory."
            return
        }
        isLoadingInventory = true
        inventoryError = nil
        defer { isLoadingInventory = false }
        do {
            let loaded = try await Discovery.contents(of: source, in: directory, tools: tools)
            guard source.id == selectedInventoryID else { return }
            contents = loaded
            limit.keep(only: Set(loaded.hosts + loaded.groups.map(\.name)))
        } catch {
            guard source.id == selectedInventoryID else { return }
            contents = .empty
            inventoryError = error.localizedDescription
        }
    }

    func loadTags() async {
        guard let playbook = selectedPlaybook, let tools else {
            tags = []
            tagsError = nil
            return
        }
        isLoadingTags = true
        tagsError = nil
        defer { isLoadingTags = false }
        do {
            let loaded = try await Discovery.tags(for: playbook, inventory: selectedInventory, in: directory, tools: tools)
            guard playbook.path == selectedPlaybookPath else { return }
            // --list-tags doesn't print Ansible's special tags, such as untagged, or tags only in
            // dynamically included files, which Find Best Tags may have chosen. They stay
            // selected while the playbook stays the same.
            let selected = tagSelection.included + tagSelection.excluded
            let samePlaybook = tagsLoadedFor == nil || tagsLoadedFor == playbook.path
            let kept = selected.filter { samePlaybook || ChangeImpact.specialTags.contains($0) }
            tagsLoadedFor = playbook.path
            tags = Array(Set(loaded + (foundTags[playbook.path] ?? []) + kept)).sorted(by: InventoryContents.order)
            tagSelection.keep(only: Set(tags))
        } catch {
            guard playbook.path == selectedPlaybookPath else { return }
            tags = []
            tagsError = error.localizedDescription
        }
    }

    // MARK: Plan

    private func selectionChanged(_ changed: Bool) {
        if changed {
            whatRunsChanged()
        }
        save()
        if changed && !suppressLoads {
            schedulePlan()
        }
    }

    /// After a live run, a change to what the next run covers makes it a check run again.
    private func whatRunsChanged() {
        guard returnsToCheck, !restoring else { return }
        returnsToCheck = false
        mode = .check
    }

    /// Reloads the plan shortly after the selections stop changing.
    func schedulePlan() {
        planTask?.cancel()
        guard let command = command(), let tools else {
            planTask = nil
            plan = nil
            planError = nil
            isLoadingPlan = false
            return
        }

        isLoadingPlan = true
        let directory = directory
        planTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled else { return }
            let result: Result<RunPlan, Error>
            do {
                result = .success(try await Discovery.plan(for: command, in: directory, tools: tools))
            } catch {
                result = .failure(error)
            }
            guard !Task.isCancelled, let self else { return }
            switch result {
            case .success(let plan):
                self.plan = plan
                self.planError = nil
            case .failure(let error):
                self.plan = nil
                self.planError = error.localizedDescription
            }
            self.isLoadingPlan = false
        }
    }

    // MARK: Commands

    var extraArgumentList: [String] {
        ShellQuoting.split(extraArguments)
    }

    /// The command the current selections describe, or nil until a playbook is chosen.
    func command(mode: RunMode? = nil, diff: Bool = true) -> AnsibleCommand? {
        guard let playbook = selectedPlaybook else { return nil }
        return AnsibleCommand(
            inventory: selectedInventory?.paths ?? [],
            playbook: playbook.path,
            limit: limit.limitPatterns,
            tags: tagSelection.included,
            skipTags: tagSelection.excluded,
            mode: mode ?? self.mode,
            diff: diff,
            forks: forks,
            extra: extraArgumentList
        )
    }

    func recordRun(_ argv: [String]) {
        if let saved = try? RunHistory.save(argv, in: directory) {
            history = saved
        } else {
            history = [argv] + history.filter { $0 != argv }
        }
    }

    /// Restores the selections a past command used, as far as they still apply.
    func apply(_ command: AnsibleCommand) {
        restoring = true
        defer {
            restoring = false
            save()
        }
        if let source = inventories.first(where: { $0.paths == command.inventory }) {
            selectedInventoryID = source.id
        }
        if playbooks.contains(where: { $0.path == command.playbook }) {
            selectedPlaybookPath = command.playbook
        }
        limit = Selection(limitPatterns: command.limit)
        tagSelection = Selection(included: command.tags, excluded: command.skipTags)
        extraArguments = ShellQuoting.format(command.extra)
        forks = command.forks
        mode = command.mode
    }

    // MARK: Links

    /// Makes the selections a link describes. Returns what in it doesn't apply to this folder.
    func apply(_ link: DeepLink) async -> [String] {
        var problems: [String] = []

        restoring = true
        suppressLoads = true
        if let wanted = link.inventory {
            if let source = inventories.first(where: { $0.paths.map(DeepLink.normalize) == wanted }) {
                selectedInventoryID = source.id
            } else {
                problems.append("There’s no inventory “\(wanted.joined(separator: ", "))” in this folder.")
            }
        }
        if let wanted = link.playbook {
            if let playbook = playbooks.first(where: { DeepLink.normalize($0.path) == wanted }) {
                selectedPlaybookPath = playbook.path
            } else {
                problems.append("There’s no playbook “\(wanted)” in this folder.")
            }
        }
        limit = Selection()
        tagSelection = Selection()
        extraArguments = link.extraArguments
        forks = link.forks
        mode = link.mode
        returnsToCheck = false
        restoring = false
        suppressLoads = false

        // Hosts and tags can only be checked against the inventory and playbook just chosen.
        await loadInventoryContents()
        await loadTags()

        let hostNames = Set(contents.hosts + contents.groups.map(\.name))
        var hosts = Selection(limitPatterns: link.limit.filter { $0 != "all" })
        if inventoryError == nil {
            let missing = (hosts.included + hosts.excluded).filter { !hostNames.contains($0) }
            if !missing.isEmpty {
                problems.append("Not in the inventory, so left out: \(missing.joined(separator: ", ")).")
            }
            hosts.keep(only: hostNames)
        }
        var tags = Selection(included: link.tags, excluded: link.skipTags)
        if tagsError == nil {
            let missing = (tags.included + tags.excluded).filter { !self.tags.contains($0) }
            if !missing.isEmpty {
                problems.append("Not tags in the playbook, so left out: \(missing.joined(separator: ", ")).")
            }
            tags.keep(only: Set(self.tags))
        }
        limit = hosts
        tagSelection = tags
        save()
        schedulePlan()
        return problems
    }

    /// A link that opens this folder with the current selections, on any Mac with a clone of its repository.
    var link: DeepLink {
        let location: DeepLink.Location
        if let repository = GitRepository(containing: directory), let remote = repository.preferredRemote {
            location = .repository(GitRemote.shortName(remote), folder: repository.relativePath(of: directory))
        } else {
            location = .path(directory.path.abbreviatingHome)
        }
        return DeepLink(
            location: location,
            inventory: selectedInventory.flatMap { $0.isDefault ? nil : $0.paths },
            playbook: selectedPlaybookPath,
            limit: limit.limitPatterns,
            tags: tagSelection.included,
            skipTags: tagSelection.excluded,
            mode: mode,
            forks: forks,
            extraArguments: extraArguments
        )
    }

    // MARK: Find Best Tags

    /// Selects the playbook and tags Find Best Tags chose, replacing the tag selection.
    /// Returns whether it switched to another playbook.
    @discardableResult
    func apply(_ best: BestTags, undoManager: UndoManager?) -> Bool {
        guard let playbook = best.playbook, !best.cover.include.isEmpty else { return false }
        let switched = playbook != selectedPlaybookPath
        if switched {
            registerPlaybookUndo(selectedPlaybookPath, undoManager: undoManager)
            selectedPlaybookPath = playbook
        }
        let found = Set(best.cover.include + best.cover.skip)
        foundTags[playbook, default: []].formUnion(found)
        let missing = found.filter { !tags.contains($0) }
        if !missing.isEmpty && !isLoadingTags {
            tags = (tags + missing).sorted(by: InventoryContents.order)
        }
        changeSelections("Find Best Tags", undoManager: undoManager) {
            $0.tagSelection = Selection(included: best.cover.include, excluded: best.cover.skip)
        }
        return switched
    }

    /// Lets Edit > Undo put back the playbook Find Best Tags switched from. Registered in the
    /// same event as the tag change, so one Undo reverses both.
    private func registerPlaybookUndo(_ path: String?, undoManager: UndoManager?) {
        guard let undoManager else { return }
        undoManager.registerUndo(withTarget: self) { workspace in
            MainActor.assumeIsolated {
                // Registering the reverse from inside an undo makes it the redo.
                workspace.registerPlaybookUndo(workspace.selectedPlaybookPath, undoManager: undoManager)
                workspace.selectedPlaybookPath = path
            }
        }
    }

    // MARK: Undo

    /// Changes the host and tag selections so Edit > Undo can put them back.
    func changeSelections(_ actionName: String, undoManager: UndoManager?, _ change: (Workspace) -> Void) {
        let before = (limit, tagSelection)
        change(self)
        guard before != (limit, tagSelection) else { return }
        registerUndo(restoring: before, actionName: actionName, undoManager: undoManager)
    }

    private func registerUndo(restoring selections: (Selection, Selection), actionName: String, undoManager: UndoManager?) {
        guard let undoManager else { return }
        let current = (limit, tagSelection)
        undoManager.registerUndo(withTarget: self) { workspace in
            MainActor.assumeIsolated {
                workspace.limit = selections.0
                workspace.tagSelection = selections.1
                // Registering the reverse from inside an undo makes it the redo.
                workspace.registerUndo(restoring: current, actionName: actionName, undoManager: undoManager)
            }
        }
        undoManager.setActionName(actionName)
    }

    // MARK: Persistence

    private var defaultsKey: String { SettingsKey.selectionsPrefix + directory.path }

    private func restore() {
        restoring = true
        suppressLoads = true
        defer {
            restoring = false
            suppressLoads = false
        }

        var saved = SavedSelections()
        if let data = AppDefaults.store.data(forKey: defaultsKey),
           let decoded = try? JSONDecoder().decode(SavedSelections.self, from: data) {
            saved = decoded
        }

        selectedInventoryID = inventories.first { $0.id == saved.inventoryID }?.id ?? inventories.first?.id
        selectedPlaybookPath = playbooks.first { $0.path == saved.playbook }?.path ?? playbooks.first?.path
        limit = saved.limit
        tagSelection = saved.tags
        extraArguments = saved.extraArguments
        forks = saved.forks
    }

    private func save() {
        guard !restoring else { return }
        let saved = SavedSelections(
            inventoryID: selectedInventoryID,
            playbook: selectedPlaybookPath,
            limit: limit,
            tags: tagSelection,
            extraArguments: extraArguments,
            forks: forks
        )
        if let data = try? JSONEncoder().encode(saved) {
            AppDefaults.store.set(data, forKey: defaultsKey)
        }
    }
}
