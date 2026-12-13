# Binder Roadmap & Session Handoff

## Completed (Milestones 1–4)

### Milestone 1 — `BinderCore` Foundation
- Plain-file store at `~/Binder/` (local, outside iCloud Drive) under one git repo.
- `project.yaml` schema (`ProjectConfig`), 5-section default template, `decisions(last N)` recipe syntax, and per-operation + `section.<slug>` policies.
- Clip YAML frontmatter (`<YYYY-MM-DD>-<id>.md`), inbox/archive management, 50 MB copy-vs-link file threshold.
- Section `base_version` hashing, optimistic concurrency, search-and-replace edits, `<!-- clip:<id> -->` markers, markdown media link formatting (`![...](../files/...)` / `[...](../files/...)`), and `## YYYY-MM-DD — <title>` log slicing.
- Offline `TokenEstimator` (~3.0 chars/token with EMA tuning) and `ContextPackBuilder` with paragraph-boundary truncation and manifest.
- `GitRepository` with explicit-path staging (`git add -A -- <paths>`), per-project `git log`, and safe `revert`.
- Atomic `.request.json` / `.result.json` `ProposalQueue` and `.binder/app.lock` (`flock`) for running & Quiet Mode detection.

### Milestone 2 — `BinderApp` macOS Capture & Management App
- Menu bar app (`NSStatusItem` with file drag-and-drop) + optional **Show Binder icon in Dock** toggle in Settings.
- Dual global Carbon hotkeys: **Capture Selection** (`⌃⌥B`) and **Open Binder** (`⌃⌥O`), both customizable in Settings.
- 3-step `SelectionReader` (Accessibility API → clipboard snapshot + `⌘C` + restore → clipboard fallback supporting files, images/screenshots, and text) + local secret-pattern detection with "Drop" banner.
- Non-activating floating `CapturePanelView` with default-on **"File straight to"** section picker (toggleable in Settings), inline project creation, and `Enter` / `⌘Enter` / `Esc`.
- Split macOS **Services** (**Add File / Text / Image to Binder**) for Finder, Notes, Preview, and browsers.
- `MainWindowView` with fixed top-left sidebar toggle, Inbox drag-and-drop sorting, Sections tab (Add / Rename / Move Up / Move Down / Delete + block-level markdown preview with inline images), Files gallery, Proposals tab, and per-project History with Revert.
- Single-file visual tokens in `Sources/BinderApp/UI/BinderTheme.swift` for easy restyling.

### Milestone 3 — `binder-mcp` Stdio MCP Server
- Built on `modelcontextprotocol/swift-sdk` (`0.12.1`) with `InitializeResult.instructions` and `clientInfo.name` agent identity.
- Automatic project detection from `cwd` via `project.yaml`'s `repo:` field (with `--project` / `--root` overrides).
- All 9 tools implemented and verified: `list_projects`, `get_context_pack`, `read_section`, `list_inbox`, `read_clip` (untrusted-clip wrapper, PDFKit extraction, MCP image content blocks), `search` (WAL read-only SQLite FTS5 + direct-file fallback), `add_clip`, `propose_changes` (default `wait_seconds: 45`, immediate `pending` when closed/quiet), and `get_proposal`.
- One-click **Settings → Install Helper** symlink to `~/.local/bin/binder-mcp`.

### Milestone 4 — Proposal Watcher, Policy Engine & Review Panel
- `ProposalApplier` with all-or-nothing pre-flight validation, line diffs, `+N / −M` token deltas, 7-day expiration, single git commit per applied proposal, and FTS5 rebuild.
- `ProposalWatcher` (on `DispatchQueue.main`) enforcing `apply` / `ask` / `always_ask`, 20/hr auto-applied `add_clip` burst cap, and 1-hour trust windows for `ask` (never `always_ask`).
- Top-right non-activating floating `ReviewPanel` with stack navigation, rendered green/red diffs, inline **Edit** mode, reviewer notes, **Approve (`⌘↩`)**, **Reject**, **Later** (immediate `deferred` result), **Trust for 1 hour**, and **Approve All** batching for `ask`.
- Menu bar pending badge count + **Proposals** tab in `MainWindowView`.

### Milestone 5 — Hardening & v1 Polish (Completed)
- **Code Review Hardening**:
  - `GitRepository`: filters untracked nonexistent paths before `git add -A -- <paths>` (fixes immediate capture-and-file commits) and drains stdout/stderr concurrently (no pipe deadlocks).
  - `ProposalApplier`: in-memory multi-op simulation + file-snapshot rollback for true all-or-nothing execution and dependent multi-op proposals (`create_section` → `update_section` → `file_clip`), plus unified contextual diffs with expandable full-diff display in `ReviewPanel`.
  - Pure `ProposalPolicyEngine` in `BinderCore`: project-scoped `(agent, project, op)` 1-hour trust windows and in-request batched `add_clip` burst cap.
  - Security & reliability: random-nonce `<untrusted-clip-...>` tags, strict identifier validation against path traversal, 8-char collision-free IDs, single-instance `AppLock` enforcement + idempotent `release()`, malformed-file resilience, background proposal apply & incremental per-project FTS5 reindexing, cached image thumbnails, improved `⌘C` clipboard restore, CommonMark `<...>` file links, ambiguous-edit rejection, Revert confirmation with touched files, ad-hoc codesigning in `bundle-app.sh`, and GitHub Actions CI (`.github/workflows/ci.yml`).
- **Optional Precise Token Counting (Anthropic API)**:
  - Opt-in toggle + model ID + Keychain-stored API key in Settings, per-project opt-out (`precise_token_counting: false`), support for text, PDFs, and images, SQLite `token_cache` inside `.binder/index.sqlite`, and persisted EMA tuning of the offline `charsPerToken` ratio.
- **External-Edit File Watcher**:
  - `ExternalEditWatcher` detects edits made outside Binder (VS Code / Obsidian) to `sections/` and `project.yaml`, incrementally reindexes FTS5, commits explicit changed paths as `[external]`, and triggers dirty-draft conflict protection in the editor instead of overwriting unsaved text.
- **Project Settings & Polish**:
  - Gear button in `MainWindowView` (and right-click on projects) opens `ProjectSettingsSheet` (edit name, description, `repo:` path, context pack budget/include, per-project token counting, and per-op policies); right-click **Delete Project…** with confirmation.
  - Dismissible error banner surfacing `appState.lastError`, dirty-draft switch confirmation, and automatic 30-day pruning of decided `.binder/proposals/` files.

---

## Next Up: Post-v1 / Later

- **Secrets vault for agents**: Keychain-backed secrets never exposed in notes; agents request scoped command/HTTP execution with Touch ID approval and output redaction.
- **Semantic search**: Local embeddings (Ollama / LM Studio) stored in `index.sqlite` alongside FTS5.
- **Agent-run inbox sorting**: Scheduled agent run proposing inbox filing & consolidation as one reviewable proposal.
- **Browser URL capture (v1.1)**: Automation permission per browser (Safari/Chrome) or browser extension to capture `source_url` alongside selections.
- **Remote agents**: Authenticated HTTP MCP transport for cloud/remote agents (e.g., Windmill).
- **Backup & multi-Mac sync**: Optional private git remote push/pull for `~/Binder/`.
- **MCP resources**: Expose sections as browseable MCP resources.

---

## Developer Notes for Future Sessions

- **Toolchain**: Built for macOS 14+ with Swift 6+ via **Xcode Command Line Tools** (no full `Xcode.app` required). Because CLT omits `XCTest`, `Testing.framework`, and `PreviewsMacros`:
  - `BinderCoreTests` is an executable test runner (`swift run BinderCoreTests`, currently 15/15 passing).
  - Global hotkeys use a zero-dependency Carbon `RegisterEventHotKey` wrapper (`GlobalHotKeyManager.swift`) rather than `KeyboardShortcuts`.
  - Release bundling uses `./scripts/bundle-app.sh` (builds `BinderApp` and `binder-mcp` separately—`swift build` only accepts one `--product` per call).
- **Swift 6 Concurrency**: Any `DispatchSource` callback on a `@MainActor` class (like `ProposalWatcher`) must use `queue: DispatchQueue.main` to avoid Swift 6 executor assertion traps.
