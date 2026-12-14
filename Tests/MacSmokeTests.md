# Binder v2 macOS smoke tests

Use two disposable projects with an Overview section. Run the bundled app with any older instance closed.

1. Edit Overview in the first project. Select the second project and choose Keep Editing. Check that the first project, text and Unsaved label remain.
2. Repeat and choose Save. Switch back and verify the edit persisted. Try Command-S on another edit.
3. Make a new edit. Open Project Settings from the second project's context menu and choose Discard Changes. Check that settings belong to the second project and the discarded text is absent when returning.
4. Edit a section, then modify its Markdown file externally. Try switching projects and saving. Verify the stale write fails, navigation stops, and the draft remains available.
5. Attach a disposable file in quick capture, enter a note, then move the source file away before submitting. Verify the panel stays open with an error and the note intact. Restore the file and resubmit. Check for exactly one clip.
6. In quick capture select a section, then move its Markdown file aside before filing a text clip. Verify a warning appears and the inbox contains one clip. Restore the section file before filing from the inbox.
7. Edit a non-default section, pause for a second, then quit without saving. Relaunch and reopen that section. Verify the recovered text is marked unsaved and the Markdown file is unchanged. Discard the draft by switching sections. Reopen it and confirm the draft is gone.
8. Repeat the recovery check after modifying the Markdown file externally while Binder is closed. Verify the conflict banner appears before saving and Reload from Disk clears the recovery copy.
9. Open History, switch quickly between two projects and verify each list belongs to the current project. Save a section and revisit History to verify the new commit appears.
