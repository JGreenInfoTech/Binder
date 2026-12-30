# Binder

Local-first macOS app and MCP server that collects project context (text clips, images, PDFs, audio/video, and living markdown sections) and shares it safely with coding agents like Claude Code and Antigravity.

Read this for more detailed information on [how agents get context](AGENT_CONTEXT.md) · Also take a look at the [roadmap](ROADMAP.md).

![alt text](image-1.png)
   **Example** 


Easily add files or notes to your Binder via right-click menus, keyboard shortcuts or the application itself. Control when it gets shared with any agent. Know how many tokens each file uses before adding it, set limits on context budgets, and know what context your agents rely on and what they don't. Each time an agent calls Binder for information it is logged; change the priority of high-value items and items that are never used. Set permissions and approve or block agents from modifying context, have Binder request approval for changes or let agents manage context without approval.
## Recovery and context limits

The editor keeps unsaved section drafts as local JSON under `~/Binder/.binder/drafts/` after 300 ms of inactivity. Reopen the same project and section to recover edits. Saving, discarding or reloading from disk removes the recovery copy. Drafts are plaintext and may contain sensitive content. Keep `.binder/` excluded from version control.

Context pack budgets apply to the estimated token count of the complete Markdown response. When space is limited, Binder shortens the manifest or replaces it with a summary. Extremely small budgets may return only a short message or empty output. Model tokenizers can produce different counts.

## Workspace

Use the sidebar or the workspace menu next to the project name. In Sections, drag the dividers to resize the project list, section list and editor. The pencil, split rectangle and eye switch between editing, live split preview and reading. Split preview stacks vertically when the editor is narrower than 640 points.

| Shortcut | Action |
| --- | --- |
| ⌘1 through ⌘5 | Inbox, Sections, Files, Proposals, History |
| ⌃⌘S | Toggle the project sidebar |
| ⌥⌘F | Toggle Focus in Sections |
| ⌘S | Save the edited section |
| ⇧⌘N | Create a project with the sidebar visible |

Inbox filtering matches clip text, notes, filenames, titles and source apps. The editor status bar counts whitespace-separated words and estimates tokens locally.

### Search and organize

Press ⌘K or click the magnifying glass in the toolbar. Type a command, project name, section title or text from a saved document. Use ↑ and ↓ to highlight a result, Return to open it, or Escape to cancel. Content search returns up to 40 matches across projects. Clip results open their Markdown files in Quick Look.

In Inbox, Command-click or Shift-click rows, or filter first and choose Select All. **File into…** appends the selected clips in displayed order and archives them. **Archive** moves them without modifying a section. Each batch creates one Git commit. Changing the filter clears the selection.

Drag the divider in Split mode to resize the editor and preview. Use the eye button on a Files card for Quick Look.

### Agent context

Click **Context**, press ⇧⌘C, or choose **Context Pack Inspector** in ⌘K. Click the dimmed workspace, press Escape or choose Cancel to dismiss the palette.

Drag sections into priority order. For example, for a debugging session put the latest three Decisions above Architecture and Overview. Check the Markdown before copying or exporting. The inspector reads saved files, so save your edits first. The token meter is an estimate. A cut section contains only part of the requested content. When no paragraph fits, Binder tries the next section. Excluding a section leaves its body out of the pack. Its name may still appear in the manifest. Recipes control selection, not access permissions.

- **Set Default** updates the project's normal `get_context_pack` response.
- **Save** stores a named recipe under `context_presets` in `project.yaml` (agents can also propose presets via `propose_changes` `set_preset`). It stores the section order, optional `#Heading` sub-section filters (`section#Heading`), log limits, `"*"` wildcards and budget. Each request reads current content.
- Agents can call `list_projects` to discover the section catalog (`base_version`, token counts, purpose), active `due_items` (`blocking_due_count`), `linked_to_cwd` status and presets, then call `get_context_pack` with arguments such as `{"project":"my-project","preset":"Debugging","budget_tokens":3000}` (or `include_all: true`). Explicit `budget_tokens` and `include` override the selected recipe, due/review cues (`[due: YYYY-MM-DD]`, `<!-- due: YYYY-MM-DD -->`, or `[review: YYYY-MM-DD]`) surface at the top of the pack (and across all project read/write tools once `today >= due_date`), hard `due:` deadlines lock unrelated section writes (`status: "due_items_blocking"`, overrideable only via `allow_overdue_write: true` with `Always Ask` review while keeping `add_clip` inbox capture and `review:` check-ins open), and the manifest distinguishes `not in recipe` vs `over budget` skips. Use `read_section` for single sections, batched reads (`sections`), `#Heading` subtrees or `toc_only` outlines.

Restart any running MCP client after updating its Binder executable to pick up the new tool schema.

### Identifying a build

Open **About Binder** from the menu bar, Settings or ⌘K. Copy Version Info includes the app version, bundled MCP version, build number, Git revision, branch and UTC build time when available. The app reads these at launch. Quit and reopen after rebuilding. To check the helper your client uses, run `~/.local/bin/binder-mcp --version` or use the executable path from your client configuration.

The bundle script reads `VERSION`. A clean Git checkout is Beta unless HEAD has the exact matching release tag (for example, `v2.0.0`), which marks it Stable. Local changes, including non-ignored untracked files, mark the build Modified. Build numbers count commits reachable from HEAD, so rebuilding the same revision retains its number. Use the commit and timestamp to distinguish builds. Unbundled SwiftPM executables report Development.

## Local history and retries

Binder saves sections to disk and records edits in local Git history under `~/Binder/.git`. No remote push happens on save. Binder serializes its Git writes and briefly retries busy index locks. If a section commit still fails, leave Binder open. The pending path joins the two-minute capture queue. **History → Sync Now** retries the selected project's queued paths immediately. This records the latest saved contents, so several edits during a lock may share one history entry. There is no need to revert or re-add the section.

The queue lives in memory. Binder attempts one last flush on quit. If that fails, the saved files remain on disk but the queue does not survive restart. Sync Now only covers queued changes from this session. For older failures, inspect the working tree with `git -C ~/Binder --no-optional-locks status --short`. Avoid deleting a lock or staging the whole directory.

## Folder and attachment token estimates

In Finder, select a folder and choose **Services → Add File to Binder**. The panel scans nested folders locally and shows an estimated total, the number of files counted and skipped items. Closing the panel cancels the scan. Folder selection never imports files or calls a token API.

- Offline estimates cover UTF-8 text files up to 5 MiB each and OpenXML spreadsheets/documents (`xlsx`, `docx`) up to 25 MB each. Supported text extensions are `md markdown txt json jsonl csv tsv yaml yml toml xml html css js ts tsx jsx mjs cjs swift py rb go rs sh zsh sql log java kt c cpp cc h hpp m mm cs php ini rst`, plus Makefile and Dockerfile.
- The scan excludes hidden entries and package contents. These exclusions do not appear in the skipped count. Symlinks, unreadable entries, unsupported files and excluded directories (`node_modules`, `build`, `dist`, `DerivedData`, `vendor`) count as skipped items. A skipped directory counts once.
- Legacy `.xls`/`.doc` files, PowerPoint, iWork, archives, executables, audio and video have no content estimate. PDF, PNG, JPEG, GIF and WebP can get a precise count after individual capture when Anthropic counting is enabled.
- Inbox shows **Tokens unavailable** for unmeasured attachments, including older captures without a verified content count. Project estimates omit those values and MCP `list_inbox` omits the optional `tokens` field for them.

## Architecture

- **`BinderCore`** (`Sources/BinderCore`): Shared Swift library for the plain-file store (`~/Binder/`), YAML `project.yaml` and clip frontmatter, `base_version` optimistic concurrency (with 1-turn stale `conflict` payloads and opt-in `allow_rebase`), surgical + additive section operations (`prepend_after_title`, `append`, `insert_under_heading`), sub-section `#Heading` & TOC extraction, due/review reminder scanning + strict `due_items_blocking` deadline enforcement (with `DueNotificationPlanner`), pre-commit `SecretScanner` credential detection, offline + optional Anthropic API token counting (with Keychain storage and SQLite `token_cache`), budgeted context packs, explicit-path git commits/reverts, incremental SQLite FTS5 search (WAL mode + heading attribution + file-scan fallback), PDF/XLSX/DOCX/image reading, atomic `.request.json` / `.result.json` proposal IPC, `ProposalPolicyEngine`, and all-or-nothing `ProposalApplier` with contextual diffs and rollback.
- **`BinderApp`** (`Sources/BinderApp`): Native SwiftUI/AppKit macOS menu bar app (single-instance `app.lock`, optional Dock icon in Settings) with global hotkeys (`⌃⌥B` capture, `⌃⌥O` open Binder), non-activating floating capture panel, secret-pattern warnings, macOS Services (**Add File / Text / Image to Binder**), drag-and-drop inbox sorting, markdown editor + split preview with dirty-draft recovery, `⌘K` command palette, Context Pack Inspector (with `#Heading` slices and named presets), section & project management (Project Settings sheet, active 1-hour trust revocation, add/rename/reorder/delete sections, delete projects), Files gallery, per-project git History with Revert confirmation, external-edit file watcher (VS Code/Obsidian), serialized `.binder/proposals/` watcher with project-scoped trust windows and 30-day pruning, top-right floating approval/diff Review Panel (with secret and `allow_overdue_write` override banners), menu bar pending & due/overdue warning indicators, persistent `MainWindowView` deadline banner with one-click section jump, Quiet-Mode-aware macOS due notifications, Proposals tab, and one-click `binder-mcp` CLI helper installation.
- **`binder-mcp`** (`Sources/binder-mcp`): Stdio MCP server built on `modelcontextprotocol/swift-sdk` exposing 9 tools (`list_projects`, `get_context_pack`, `read_section`, `list_inbox`, `read_clip`, `search`, `add_clip`, `propose_changes`, `get_proposal`), discriminated `oneOf` proposal schemas, project-wide due/overdue alert propagation and `due_items_blocking` write gating, pre-commit secret guardrails, nonce-tagged untrusted clip isolation, strict path validation, and automatic project detection from `cwd` via `project.yaml`'s `repo:` field (matching local paths or Git remote URLs).

See [ROADMAP.md](ROADMAP.md) for completed v1–v2.1 milestones and future ideas.

## Requirements

- macOS 14+
- Swift 6+ (Xcode Command Line Tools is sufficient—full Xcode is not required)

## Build, Test & Run

```bash
# Build all targets
swift build

# Run BinderCore test suite
swift run BinderCoreTests

# Bundle release Binder.app (includes Binder + binder-mcp)
./scripts/bundle-app.sh
open build/Binder.app
```

## Connecting Agents

Binder uses local stdio. The client starts the helper as a subprocess. Open **Settings → Command-Line MCP Helper → Install Helper**, then verify with `~/.local/bin/binder-mcp --version`. Restart your client after updating the helper. See [How agents get context](AGENT_CONTEXT.md) for instructions, recipes and activity verification.

For a manual link from a bundled checkout, run

```bash
mkdir -p ~/.local/bin
ln -sf "$(pwd)/build/Binder.app/Contents/MacOS/binder-mcp" ~/.local/bin/binder-mcp
```

### Codex CLI

```bash
codex mcp add binder -- "$HOME/.local/bin/binder-mcp"
```

### Claude Code (user scope)
```bash
claude mcp add --transport stdio --scope user binder -- "$HOME/.local/bin/binder-mcp"
```

### Antigravity (`~/.gemini/config/mcp_config.json`)
```json
{
  "mcpServers": {
    "binder": {
      "command": "/Users/<you>/.local/bin/binder-mcp"
    }
  }
}
```

Set **Linked repo path** in Project Settings (a local repository path or Git remote URL) for automatic matching when the helper starts inside the repository. If the client starts it elsewhere, pass the project slug explicitly.
