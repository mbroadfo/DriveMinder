# Parked work

Things that were built, are not on `master`, and are deliberately set aside.
Add an entry here when parking something so it isn't forgotten.

## `feat/tool-dashboard` - WinDirStat-style "tool" layout (parked 2026-12-15)

- **What it is:** one commit, `d133431` (2026-09-28), "Add WinDirStat-style
  tool dashboard layout and folder last-change/attributes". An opt-in
  `-Layout tool` view (`dashboard/template-tool.html`, ~1,240 lines): compact
  top bar, folder tree beside a file-extension list, the treemap as the main
  panel, cleanup cards in a collapsible left rail, and linked selection
  (click a folder or tile and it highlights in the tree and the map; click an
  extension and the folders dominated by that type highlight). The classic
  report stays the default.
- **Scanner changes it carries:** `Directories[]` entries gain `LastChange`
  (newest modification in the folder's whole subtree) and `Attr`
  (R/H/S/A/C/E letters), with the per-folder newest time stored in the folder
  cache as `OwnNewest`. Cache rows written before that field count as misses
  once, so the first scan after merging re-reads every folder.
- **Where it lives:** the branch exists **only locally** - it was never pushed
  to GitHub. It is checked out in the git worktree
  `.claude/worktrees/vigorous-matsumoto-e19d04`. Removing that worktree does
  not delete the branch, but do not delete the branch itself, and do not
  clean up that worktree without checking this note first.
- **Why parked:** the drive replacement (failing D: and E:) took priority.
- **Known trouble when resuming:**
  - It branched from `master` before the Refresh button, scan progress bars
    and Quicken backup work landed, and edits the same files
    (`Scan-Drive.ps1`, `Invoke-DriveCensus.ps1`). Expect merge conflicts in
    both scripts.
  - Its changelog entry is numbered **0.7.0**, the same number the Refresh
    button release used. Renumber when merging.
  - It has not been run since it was parked, and was not re-checked against
    the newer scanner cache format.
- **To resume:** `git switch feat/tool-dashboard`, then rebase onto `master`
  and resolve the two scripts. Decide whether `template-tool.html` replaces or
  sits alongside `template.html` - the branch's design is the latter, reusing
  the classic template's data layer and cleanup rules unchanged.
