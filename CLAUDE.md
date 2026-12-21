# Ant Farm

A native macOS app (SwiftUI) for running Ansible playbooks. It is a GUI
version of [ansible-interactive](https://github.com/glhd/ansible-interactive)
and follows that CLI's discovery rules and history file format.

## Layout

- `Ant Farm/Ant_FarmApp.swift`: the scenes (a `WindowGroup(for: URL.self)`,
  one window per folder), the menu bar (`AppCommands`, which acts on the key
  window through `@FocusedValue(WindowSession.self)`), and `AppDelegate`,
  which owns `AppState`, confirms quitting during a run, and answers run
  notifications.
- `Ant Farm/Models`: `AppState` (located tools, recent folders, the open
  windows, and which window a folder opens in), `WindowSession` (one
  window's workspace, terminal, monitor, and run), `Workspace` (discovery
  results, selections, and the run plan for one folder), `AnsibleCommand`
  (argv building and parsing), `Selection` (include/exclude), `RunPlan`
  (parses `--list-hosts --list-tasks`), `RunReport` (builds a run's plays,
  tasks, and host results from events), `DeepLink` (parses and builds
  `antfarm://open` links and finds the folder they mean), `TaskMap` (what
  `taskmap.py` reports), `ChangeImpact` (traces changed files to the tasks
  that must run), `TagCover` (picks tags with an exact red-blue set cover
  search).
- `Ant Farm/Services`: `Discovery` (inventories, playbooks, tags),
  `AnsibleTools` and `LoginShell` (find Ansible through the login shell's
  PATH), `ProcessRunner`, `RunHistory`, `UpdaterController` (Sparkle),
  `RunMonitor` (sets up the callback plugin and reads its events),
  `RunNotifier` (the run-finished notification), `GitRepository` (a folder's
  repository root and remotes, read from `.git/config` without running git),
  `GitChanges` (recent commits and the lines changed since one), `BestTags`
  (Find Best Tags: runs the task mapper, then `ChangeImpact` and `TagCover`).
- `Ant Farm/Callback/antfarm.py`: the callback plugin added to every run. It
  writes JSON lines to `$ANTFARM_EVENTS`. Standard library only, and it must
  work on old and new ansible-core (2.19 renamed `_result`/`_host`/`_task`).
- `Ant Farm/Helpers/taskmap.py`: run with Ansible's own Python for Find Best
  Tags. Loads the playbooks through Ansible's API and reports each task's
  lines, tags, variables, and templates (loops worked out per host), plus
  which variable names changed in changed files. Lookups that aren't
  read-only are blocked while templating. Must work on ansible-core 2.15 and
  later; check changes on 2.16 and the latest.
- `Ant Farm/Terminal/TerminalController.swift`: the only code that touches
  SwiftTerm. Keep it that way so the engine can be swapped for libghostty.
- `Ant Farm/Views`: `RootView` (one window: welcome screen or workspace),
  the three-pane `WorkspaceView` (a sidebar with the folder, group tree, then
  playbook and inventory; then tags and run side by side in the detail
  column), `WelcomeView`, `SettingsView`. The toolbar holds only actions and
  spans the tags and run panes, with Reload at its leading edge and Run last. `TerminalPane` shows
  `PlanView` before a run, then `RunReportView`, with the terminal a click
  away.

## Conventions

- The app target uses `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor`. Pure logic
  types are marked `nonisolated` so tests and background work can use them;
  work that blocks (processes, file scans) is `@concurrent`.
- The app is **not sandboxed**: it spawns `ansible-playbook` and reads any
  folder. Hardened runtime stays on.
- Unit tests use Swift Testing (`Ant FarmTests`). CI runs them on every push
  to `main`; the build can't run on Linux.
- UI tests use XCUITest (`Ant FarmUITests`), and CI doesn't run them. Each test
  writes a project to a temporary folder (`Fixture`) and runs it with the fake
  Ansible in `Ant FarmUITests/FakeAnsible`, which prints canned output and
  replays `events.jsonl` as the callback plugin would. The test runner is
  sandboxed, so scripts it writes are quarantined and won't run; keep the fake
  Ansible in the bundle. `ANTFARM_UI_TESTING=1` gives the app a settings store
  of its own (`AppDefaults.store`), emptied at launch unless
  `ANTFARM_UI_TESTING_KEEP_SETTINGS=1`, and skips the login shell, the
  system's recent items, and Sparkle. Read and write settings through
  `AppDefaults.store`, never `UserDefaults.standard`.
- Before opening a PR, fetch the target branch and merge it in (or rebase a
  branch only you use), so the PR opens with no conflicts and CI tests the
  code as it will land.
- UI work follows the `mac-assed-mac-app` skill (`.claude/skills/`). The last
  review against it is `Documentation/MAC-REVIEW.md`.
- Per-window state lives in `WindowSession`, never in `AppState`. Close
  handling uses `NSWindow.willCloseNotification`, not `onDisappear`, which
  SwiftUI also sends when a window becomes a background tab.
- Releases: push a `vX.Y.Z` tag; see `Documentation/RELEASING.md`.
- Future work: `Documentation/ROADMAP.md`.
