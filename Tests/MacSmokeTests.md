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
