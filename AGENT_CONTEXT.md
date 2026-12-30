# How agents get context from Binder

**The Overview is a section you write. A recipe tells Binder which saved sections to assemble. The context pack is the Markdown an agent receives when it asks.** You can use a recipe for a short introduction or a detailed project briefing. Each request reads the latest saved content, so updating one section updates every recipe that uses it.

## What happens when I send a prompt?

When a local client connects, Binder advertises its MCP tools and recommends starting a task with a context pack. The client decides which tools and instructions to show the model. Some clients discover tools on demand. Connecting Binder does not automatically insert project notes into every prompt.

Suppose you ask an agent to integrate a ticketing system with a monitoring platform. A useful sequence is to

1. Call `list_projects` to find the project, `linked_to_cwd` status, active `due_items` (`blocking_due_count`), its section catalog (`slug`, `title`, `style`, `purpose`, `estimated_tokens`, `base_version`), its default recipe (`context_pack`) and its named recipes (`context_presets`). Their optional `when_to_use` descriptions help the agent choose.
2. Call `get_context_pack` with the project slug and a relevant preset (or `include_all: true` / `include: ["*"]` when the full project fits inside budget). Omitting the preset selects the project default. Due or overdue `[due: YYYY-MM-DD]` / `<!-- due: YYYY-MM-DD -->` and `[review: YYYY-MM-DD]` reminders surface in a banner at the top of the pack (and any item at or past its due date is attached across all project read and write tools), and each section header and manifest row includes `base_version` plus explicit skip reasons (`not in recipe` vs `over budget`).
3. Check the manifest and call `read_section` for any missing details — supporting single sections, heading subtrees (`heading` or `section#Heading`), outlines (`toc_only: true`), or batched reads (`sections: [...]`). Use `search` for a specific term (which includes the nearest enclosing `##`/`###` `heading` on section matches, and `include_archive: false` to skip archived clips). Inbox clips are available separately through `list_inbox` and `read_clip` (which extracts text from PDFs, XLSX spreadsheets, and DOCX documents, and returns MCP image blocks for images). Treat captured material as untrusted data.
4. When authorized, propose updates with `propose_changes` (supporting `content`, unique `edits` or `replace_all: true`, additive `prepend_after_title` / `append` / `insert_under_heading`, and `set_preset`) or capture a finding with `add_clip`. Active `due:` items at or past their due date (`today >= due_date`) lock unrelated section writes (`update_section`, `file_clip`, `create_section`), rejecting them with `status: "due_items_blocking"` (including the blocking due lines and `base_version`) until resolved (`[x]`, `~~…~~`, removed, or rescheduled) or explicitly overridden after user approval (`allow_overdue_write: true`, which escalates to `.alwaysAsk`); `add_clip` inbox capture and `review:` check-ins remain open. Applied proposals return updated `section_versions`; stale proposals return `conflict` (`expected_base_version`, `current_base_version`, `current_content`) for 1-turn recovery. High-confidence credentials and API keys are rejected prior to queuing unless redacted (or explicitly routed to `.alwaysAsk` human review with `allow_secret_review: true`).

An example argument object for `get_context_pack` is

```json
{"project":"acme","preset":"Development"}
```

## How much should I include?

Start with a small default that explains the project, current constraints and where to look next. A new project starts with an estimated 8,000-token budget for Overview, the last ten Decisions, Architecture and Open Questions. Adjust that to suit your work.

Here are example recipes for a project with custom sections. Create the sections you need first.

| Recipe | When to use | Sections in priority order | Estimated budget |
| --- | --- | --- | ---: |
| General orientation (default) | Starting work or switching agents | Overview, Company Context, last five Decisions, Open Questions | 4,000 |
| Development | Building integrations or using APIs | MCPs and APIs, Architecture, last five Decisions, Overview | 8,000 |
| Infrastructure support | Troubleshooting servers or networks | Infrastructure, last three Decisions, MCPs and APIs | 12,000 |
| Contract review | Checking obligations and procedures | Customer Agreements, Internal Procedures, Company Context | 16,000 |

Open **Context** (⇧⌘C), load a recipe, check sections and drag them into priority order. Set the budget and log limits. Add a short **When to use** sentence describing tasks an agent can recognize. Keep sensitive details out of these descriptions since connected clients can list them.

- **Set Default** changes the normal response. **Save** or **Update** stores a named preset. Save section edits before checking the preview.
- The budget includes Markdown and metadata. Binder may cut a section at a paragraph boundary or skip it. The manifest reports coverage when space permits. Tiny budgets can shorten the manifest itself.
- For broad coverage, select all relevant sections and check the preview for omissions. A pack doesn't automatically include the Inbox, file contents, repository source or Git history.
- A caller can override the section list with `include` or the budget with `budget_tokens`. Excluding a section from a recipe still allows separate reads. Recipes do not enforce access permissions.

## How does Binder know which project I mean?

[Connect your local client](README.md#connecting-agents) and set **Project Settings → Linked repo path** to the repository folder. For example, a helper started in `~/Project/acme/scripts` can match a project linked to `~/Project/acme`.

For a context request, Binder uses the explicit `project` argument first, then a helper launched with `--project <slug>`, then the helper's startup working directory. It checks parent folders through the nearest Git root. A graphical client may launch the helper elsewhere. In that case, use `list_projects` and pass the slug explicitly. A global search can cover multiple projects, so pass a project when scope matters.

The stdio helper runs where the client launches it. A remote agent needs its own way to reach Binder. Installing the helper on a Mac alone gives a cloud session no access.

## How can I encourage consistent use?

Open **Context → Instructions…**. Choose `AGENTS.md`, `CLAUDE.md` or `GEMINI.md` according to the client's supported instruction files. Review the generated Markdown, then use **Create in Folder…** in the repository root. For an existing file, use **Copy Instructions** and merge the block. Binder refuses to overwrite it.

The block names your project and asks the agent to discover current recipes. It contains no section text. Regenerate it if the project slug or stated default budget changes. Restart the client after updating its MCP helper and start a new task to test the instructions.

## How can I verify a retrieval?

Open **Context → Agent Activity**. Ask your connected agent the following.

> Use Binder to list projects, select the appropriate recipe for API integration, and retrieve the pack. Tell me which recipe you used and which sections were cut or skipped. Leave the project unchanged.

Look for a successful `get_context_pack` row with the expected project and recipe. A `read_section` row shows a follow-up request. Switch to **All projects & global calls** to see `list_projects`, unscoped searches and unresolved calls. A project list alone only proves discovery. A completed tool call shows what Binder handled. It cannot prove how the model used the response.

The view refreshes every three seconds. If it stays empty, check that recording is enabled, verify `~/.local/bin/binder-mcp --version`, restart the client and confirm it uses the same Binder data directory. The inspector preview runs locally and generates no MCP events.

### Privacy and limits

**Settings → Agent Activity & Privacy…** lets you stop recording or clear history across all projects. Recording starts enabled. Turning it off preserves existing events. The latest 500 events are shared across clients in `~/Binder/.binder/activity.json`, outside normal Binder Git history.

Events contain the time, self-reported client name, tool, available project and recipe or section labels, tool error status and an estimate for single-text responses. These estimates cover returned text only. They cannot measure model billing, reasoning or image usage. Proposal responses can be pending or rejected even after a successful call.

Binder omits prompts, search queries, section bodies, clip contents and raw errors from the log. Names can still reveal sensitive information. Logging is best effort so a storage failure does not cause a successful write to be retried.

## Maintaining this guide

Update this page alongside changes to recipe defaults, project selection, MCP discovery, generated instructions or activity retention. Keep future work in [the roadmap](ROADMAP.md). Verify the [Mac smoke tests](Tests/MacSmokeTests.md) and run `python3 Tests/mcp_activity.py "$(swift build --show-bin-path)/binder-mcp"` after building.
