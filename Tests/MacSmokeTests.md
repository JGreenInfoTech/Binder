# Binder v2 macOS smoke tests

Use two disposable projects with an Overview section. Run the bundled app with any older instance closed.

1. Edit Overview in the first project. Select the second project and choose Keep Editing. Check that the first project, text and Unsaved label remain.
2. Repeat and choose Save. Switch back and verify the edit persisted. Try Command-S on another edit.
3. Make a new edit. Open Project Settings from the second project's context menu and choose Discard Changes. Check that settings belong to the second project and the discarded text is absent when returning.
4. Edit a section, then modify its Markdown file externally. Try switching projects. Verify Save is disabled once the conflict is detected. Choose Keep Editing and check the draft remains available.
5. Attach a disposable file in quick capture, enter a note, then move the source file away before submitting. Verify the panel stays open with an error and the note intact. Restore the file and resubmit. Check for exactly one clip.
6. In quick capture select a section, then move its Markdown file aside before filing a text clip. Verify a warning appears and the inbox contains one clip. Restore the section file before filing from the inbox.
7. Edit a non-default section, pause for a second, then quit without saving. Relaunch and reopen that section. Verify the recovered text is marked unsaved and the Markdown file is unchanged. Discard the draft by switching sections. Reopen it and confirm the draft is gone.
8. Repeat the recovery check after modifying the Markdown file externally while Binder is closed. Verify the conflict banner appears before saving and Reload from Disk clears the recovery copy.
9. Open History, switch quickly between two projects and verify each list belongs to the current project. Save a section and revisit History to verify the new commit appears.

## Workspace

1. Use Command-1 through Command-5 to visit Inbox, Sections, Files, Proposals and History. Toggle the sidebar with Control-Command-S. Confirm the workspace menu still changes views with the sidebar hidden.
2. Filter projects, sections and clips by a partial name. Try a clip note, source app and filename. Clear each filter with its clear button. Filtering out the current section should leave the editor and unsaved text intact.
3. Open Sections and drag both dividers. Select Split, type a Markdown heading, and verify the preview and counts update after a short pause. Narrow the editor below 640 points to check the stacked layout. Check both light and dark appearance.
4. Use Option-Command-F to enter and leave Focus. Check that a draft stays intact, Save works, and the previous sidebar visibility returns. Confirm switching views in Focus exits Focus.
5. Create an external edit conflict. Confirm Save is disabled, then use Keep Mine and save. Confirm the status changes to Saved. Repeat with Reload from Disk.
6. Quit and reopen after resizing the window. Confirm it fits the display and retains its size.

## Productivity

1. Open ⌘K. Search for a phrase in another project's section and open it with Return. Repeat with a dirty draft and choose Keep Editing. Verify the original project and text remain selected.
2. Try an archived clip result and the eye button on a Files card. Check Quick Look opens the expected document and Escape dismisses it.
3. Filter a disposable inbox, select all matches and change the filter. Verify selection clears. Select two clips and file them. Check their order in the section, verify unrelated clips remain, and look for one History entry.
4. Select two other clips and cancel Archive, then confirm it. Verify no section text changed.
5. Drag the Split divider in both wide and narrow windows. Check that resizing preserves draft content.

## Palette and agent context

1. Open ⌘K with an unsaved draft. Click on another project behind the palette. Verify the palette closes, the project stays selected and the draft survives. Repeat with Escape and Cancel. Search a project name and verify its title ranks above commands matching only the slug.
2. Save the section and press ⇧⌘C. Drag a section above Overview, toggle a section off, adjust a log limit and reduce the budget. Verify the meter, status labels and Markdown reflect those choices. Compare the clipboard and exported file with the preview.
3. Save a preset called Debugging. Reopen the inspector and load it. Check that the default remains unchanged until Set Default is used.
4. Restart the MCP client. Verify list_projects lists Debugging. Request it with get_context_pack, edit and save a section, then request it again. Confirm the new content appears. The build timestamp may differ from the preview.

## Version information

Open About Binder from the menu bar, Settings and ⌘K. Verify that each opens the same window. Copy Version Info and compare it with `build/Binder.app/Contents/MacOS/binder-mcp --version` and `git rev-parse HEAD`. Check the GitHub link opens the matching commit. Rebundle while running and confirm the original timestamp remains until relaunch.

## Folder estimates and local history

- In Finder, use Add File to Binder on a folder containing nested Markdown, a spreadsheet and a hidden file. Verify the count includes Markdown only. Close the panel and confirm Inbox and Files are unchanged.
- Capture the spreadsheet separately. Check that the panel and Inbox show unavailable. Capture a CSV and compare its preview and Inbox estimates.
- Capture a new clip and open History before the two-minute flush. Click Sync Now. Check that the queue clears and the new commit appears. Switch projects to verify isolation.

## Agent context

- Open Context (⇧⌘C), set **When to use** for a named preset and save. Change the default hint separately in Project Settings. Reopen and verify both hints and the original section ordering.
- In Instructions, choose each target filename. Check the preview and clipboard. Create a file in a disposable directory, edit it and repeat creation. Verify the file stays unchanged.
- Install the bundled helper and restart the client. Follow the [agent verification example](../AGENT_CONTEXT.md#how-can-i-verify-a-retrieval). Verify the client, project, preset, timestamp and estimated response tokens. Global discovery should only appear in the all-project view.
- With disposable data, disable recording in Settings, repeat the request and confirm no row appears. Re-enable, test the clear confirmation and verify that Git history is unaffected.
