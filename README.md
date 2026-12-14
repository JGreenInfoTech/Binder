# Binder

Local-first macOS app and MCP server that collects project context (text clips, images, PDFs, audio/video, and living markdown sections) and shares it safely with coding agents like Claude Code and Antigravity.

## Architecture

- **`BinderCore`** (`Sources/BinderCore`): Shared Swift library for the plain-file store (`~/Binder/`), YAML `project.yaml` and clip frontmatter, `base_version` optimistic concurrency, offline + optional Anthropic API token counting (with Keychain storage and SQLite `token_cache`), budgeted context packs, explicit-path git commits/reverts, incremental SQLite FTS5 search (WAL mode + file-scan fallback), PDF/image reading, atomic `.request.json` / `.result.json` proposal IPC, `ProposalPolicyEngine`, and all-or-nothing `ProposalApplier` with contextual diffs and rollback.
- **`BinderApp`** (`Sources/BinderApp`): Native SwiftUI/AppKit macOS menu bar app (single-instance `app.lock`, optional Dock icon in Settings) with global hotkeys (`⌃⌥B` capture, `⌃⌥O` open Binder), non-activating floating capture panel, secret-pattern warnings, macOS Services (**Add File / Text / Image to Binder**), drag-and-drop inbox sorting, markdown editor + preview with dirty-draft protection, section & project management (Project Settings sheet, add/rename/reorder/delete sections, delete projects), Files gallery, per-project git History with Revert confirmation, external-edit file watcher (VS Code/Obsidian), `.binder/proposals/` watcher with project-scoped trust windows and 30-day pruning, top-right floating approval/diff Review Panel, menu bar pending badge, Proposals tab, and one-click `binder-mcp` CLI helper installation.
- **`binder-mcp`** (`Sources/binder-mcp`): Stdio MCP server built on `modelcontextprotocol/swift-sdk` exposing 9 tools (`list_projects`, `get_context_pack`, `read_section`, `list_inbox`, `read_clip`, `search`, `add_clip`, `propose_changes`, `get_proposal`), nonce-tagged untrusted clip isolation, strict path validation, and automatic project detection from `cwd` via `project.yaml`'s `repo:` field.

All 5 v1 milestones are complete—see [ROADMAP.md](ROADMAP.md) for details and post-v1 ideas.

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

Install/symlink `binder-mcp` (for example to `~/.local/bin/binder-mcp`):

```bash
mkdir -p ~/.local/bin
ln -sf "$(pwd)/build/Binder.app/Contents/MacOS/binder-mcp" ~/.local/bin/binder-mcp
```

### Claude Code (global)
```bash
claude mcp add --transport stdio binder -- ~/.local/bin/binder-mcp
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

Set `repo: ~/path/to/your-repo` in a project's `project.yaml` and `binder-mcp` will automatically select that project whenever an agent runs inside that repo (or pass `--project <slug>` to override).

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
