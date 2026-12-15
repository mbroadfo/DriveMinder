# Changelog

## 0.8.0 — Quicken backup detection, retention plan and archive (2026-11-19)

- **New "Quicken backups" dashboard section.** The scanner emits every file
  shaped like a Quicken backup (`BackupFiles` in the scan JSON). The page
  groups them into data-file series, links copies of the same backup across
  folders and drives (by content hash, or name + exact size where the
  scanner had no reason to hash), and plans their fate:
  - *active* folders (any folder with a backup in the last 60 days) are
    thinned to a schedule: 14 days / 8 weekly / 24 monthly / yearly forever /
    one pre-update backup per Quicken release, all adjustable on the page;
  - an *archive* keeps one copy of every distinct backup;
  - every other copy is a removable *duplicate*.
  Shown as a timeline per series (row per folder, one mark per backup,
  colored keep / thin / remove / archive, hover for the reason), a
  per-folder table and the full removal list. On the real machine: 1,152
  copies of 789 distinct backups (158 GB) across 11 folders; the plan keeps
  ~30 GB in the two active folders plus a ~118 GB archive and frees ~127 GB
  (C: 82, D: 21, F: 24).
- **`scripts\Archive-QuickenBackups.ps1`** builds the archive at
  `F:\DriveMinder Archive\Quicken`: a dry run by default; copy-only;
  SHA-256 checked while copying and again from the written copy; atomic
  `.partial` → rename; resumable `manifest.csv`.
- **Generated cleanup script** (button on the page): re-hashes every file
  and moves it only if that hash is in the archive manifest (and the archive
  copy still exists elsewhere) into `<drive>:\DriveMinder Holding\<timestamp>\`
  with a log. Tested in a sandbox: an altered file and the archive's own copy
  were both correctly refused.
- Naming shapes handled, all found on the real drives:
  `<file>-YYYY-MM-DD`, `<file>-YYYY-MM-DD.AMhh.mm` (automatic),
  `<file>-R-<rel>-YYYY-MM-DD` and `<file>-YYYY-MM-DD.PMhh.mm-R-<rel>`
  (pre-update), `<file>-R-<rel>` and undated.

## 0.7.0 — Refresh button in the live view (2026-11-17)

- **The dashboard can now be refreshed from the page.** Previously the
  live view's local server shut down the moment the scan finished, leaving
  a page with nothing to talk to - the only way to see newer numbers was to
  re-run the script. Now `Invoke-DriveCensus.ps1` keeps the server up after
  the scan (until Ctrl+C), and the header has a **Refresh** button plus a
  "Scanned N min ago" stamp. A click POSTs `/refresh`; the script runs
  another scan round (incremental via the existing cache - a refresh of a
  ~900GB drive measured ~5s vs ~12s for the first pass), writes a new
  timestamped report, and the page keeps showing the previous results until
  the new round's numbers arrive.
- The script and server job coordinate through `output\.live\state.json`
  (current run folder, generation, scanning flag) and a `refresh.request`
  flag file. A second click during a scan gets `409` instead of queuing a
  duplicate round. `/refresh` requires POST plus an `X-DriveMinder` header,
  so other websites can't trigger scans cross-origin.
- `-FullRescan` applies to the first round only; refreshes are always
  incremental. `-NoOpen` still scans once and exits.
- A saved report opened from disk shows when the snapshot was taken and to
  re-run the script, instead of a button that can't work.
- **Scanning drives now visibly show progress.** Each scanning drive card
  has an animated progress bar with a phase label, live file/byte counts, the
  folder being read, and a clock ticking from the scan's real start time:
  - *Loading previous scan:* previously completely silent. C:'s ~150MB
    folder cache takes ~4 min to parse in Windows PowerShell, during which
    the drive simply didn't appear on the page. It now reports this phase
    immediately.
  - *Scanning ≈ N%:* bytes found vs. Windows' used figure, capped at 99%.
  - *Checking duplicates:* `n / N` files partial-hashed.
  Animations are phase-synced to wall-clock time so the every-1.5s
  re-render doesn't restart them, and they're disabled under
  `prefers-reduced-motion`.
- **Fixed: incremental runs reported ~0 progress.** Folders reused from cache
  added to the drive total but never to the live `FilesScanned` /
  `BytesScanned` counters or the live treemap, so a refresh (mostly cache
  hits) looked stuck at zero until it finished.

## 0.6.0 — Incremental refresh + hash-verified duplicate detection (2026-09-24)

- **A finished report no longer shows a permanent "Scanning..." badge.**
  `Invoke-DriveCensus.ps1`'s live-view code path sets `Done: true` on a
  finished scan (`Get-LiveDrives`), but the code path that builds the
  *final static report* never did - so every completed report silently
  rendered `scanning = true` forever (`renderAll()` checks `d.scan.Done`),
  showing "Scanning..." and "Bytes scanned so far" on a report that was
  actually 100% done. Caught by actually opening a real generated report in
  a browser rather than only reading the client logic in isolation, where it
  reads correctly. Fixed by setting `Done` on the drive object built for the
  final payload too (`Invoke-DriveCensus.ps1:236`), the same way the live
  server already does.
- **Scans are now incremental.** A full scan of a real ~900GB drive with
  several hundred thousand files took under three minutes - asking "how
  long did that take" surfaced the obvious follow-up: why redo all of it
  every time? `Scan-Drive.ps1` now persists a small
  per-drive cache (`cache/<Letter>_folders.json`, `cache/<Letter>_files.tsv`)
  and, on a later run, trusts a directory's own file listing from cache
  instead of re-reading it from disk whenever that directory's own
  modified-time hasn't changed. A naive version of this - check a folder's
  mtime once, skip its entire subtree on a match - would have been a real
  correctness bug: NTFS only updates a directory's own `LastWriteTime` for
  its *immediate* entries, never for something changed further down inside a
  child. So recursion never stops early on a hit; every directory is still
  visited and mtime-checked every run. What a hit skips is specifically the
  expensive part (`EnumerateFileSystemInfos()` on that one directory), not
  the walk itself. `-FullRescan` is the manual escape hatch for the one
  narrow gap this leaves (a file edited in place without changing its parent
  folder's own timestamp) - empirically confirmed real on this machine (a
  same-size in-place content edit does not bump the parent directory's
  `LastWriteTime`) rather than just assumed.
- **Duplicate detection is now content-hash-verified**, not just a name+size
  guess. Files ≥1MB (`-MinHashBytes`) that share an exact size are hashed in
  stages - free size-bucketing (already known from the walk), a cheap
  first+last-64KB partial hash pre-filter, then a full SHA-256 only for
  partial-hash survivors - and every computed hash is persisted per file,
  keyed to its size and modified-time, so an unchanged file is never
  rehashed on a later run. This is what keeps "hash automatically on every
  scan" cheap after the first run. The old name+size detector stays as a
  fallback for files below the hash floor, not replaced.
- **Real bug found while implementing the cache**: `@(Get-Content $path -Raw
  | ConvertFrom-Json)` - wrapping a `ConvertFrom-Json` *pipeline expression*
  (as opposed to an already-assigned variable) in `@()` - silently collapsed
  a 5-element JSON array into a single-element array containing the whole
  thing, which broke every cache-hit lookup (`dirsReused` stuck at 0 even on
  an immediate rerun with zero filesystem changes). A bare assignment from
  the identical pipeline (`$x = $path | ConvertFrom-Json`) gives the correct
  flat array; only wrapping the live pipeline itself in `@()` triggers this.
  Caught by actually running the scanner twice in a row against a synthetic
  fixture and finding `dirsReused=0/5` on the second run instead of the
  expected `5/5` - not by reading the code, which looked correct.
- **Real design flaw found on the first real-drive run, and fixed**: the
  cache was only written after the hash pass finished. On that same real
  drive the walk took its usual few minutes, then hashing ran for well over
  20 minutes with nothing on disk - so killing or crashing a long first run would have
  thrown away the walk and every hash computed. The folder cache and file
  index are now written as soon as the walk ends, before hashing starts, and
  the hash pass rewrites the file index every `-CheckpointSeconds` (default
  60) so an interrupted run keeps its progress. Writes are atomic
  (`File.Replace` of a `.tmp` file, not delete-then-move, which would leave
  a window with no cache at all).
  Verified by killing a scan mid-hash on a 3,000-file fixture: 490 hashes
  were already on disk, and the rerun reported `dirsReused=1/1` and hashed
  only the remaining 2,510.
- **Second real bug, caught by that same test**: the first version of the
  atomic swap called `File.Replace($tmp, $dest, $null)`. PowerShell coerces
  a plain `$null` to `""` for a .NET string parameter, which `Replace`
  rejects, and the surrounding best-effort `catch` swallowed the error - so
  the cache silently never updated after the first write. Fixed with
  `[NullString]::Value`. Only visible because the test checked what was
  actually on disk mid-run instead of trusting the run to have saved.
- **Validated**: a synthetic fixture (scratchpad, not the repo) with a true
  duplicate pair, a same-size/different-content pair, a unique file, and a
  same-name-and-size pair below the hash floor - run twice back-to-back
  confirmed `TotalBytes`/`TopExtensions`/`Directories`/`HashedFiles` are
  byte-identical between the cold and warm run, `dirsReused` went from
  `0/5` to `5/5`, and `filesHashed` from `2` to `0`. (`TopFiles` is *not*
  identical between runs on this specific tiny fixture - a known, accepted
  gap: `TopFiles` reconstruction on a cache hit only recovers files ≥1MB,
  since that's all the file-index cache stores; on any real multi-hundred-GB
  drive the true top-300-largest files are always far above that floor, but
  this fixture is small enough that its two 2KB files were briefly "in the
  top 300" and dropped out on the cache-hit run.) Separately confirmed:
  renaming a folder between runs correctly drops its stale cache row and
  picks up the new name/path with no leftover entries, and `-FullRescan`
  ignores the cache and correctly re-detects an in-place edit that a normal
  refresh missed.

## 0.5.0 — Nested/cushion treemap layout (2026-09-21)

- **The treemap now subdivides recursively (`buildNestedTiles()`) instead of
  showing one level per click.** Investigated why real drives with deep
  category hierarchies (e.g. `My Big Docs\My Music\iTunes\iTunes Media\Music`)
  still looked like the pre-0.4.0 flat-category treemap on first load: those
  intermediate folders are pure containers that own none of their bytes
  directly, so they never crossed the 15% dominant-extension threshold added
  in 0.4.0 and always fell back to category color, no matter how deep
  `ReportDepth` went. Rather than raising `ReportDepth` (which doesn't touch
  the top-level view at all - only shortens the click path to reach it) or
  duplicating `buildFolderBreakdown()`'s single-level drill logic for the
  treemap specifically, each child's rect is now recursively laid out with
  its own children in the same render, so real file-type color shows through
  container folders wherever real content exists, at whatever depth was
  scanned - matching what "WinDirStat-style" implied but didn't fully
  deliver in 0.4.0's one-level-at-a-time view.
- A tile stops recursing - and falls back to today's click-to-zoom - once it
  runs out of children, its rect is too small on screen to subdivide legibly
  (`MIN_RECURSE_AREA`), or a hard per-render leaf budget is hit
  (`MAX_TREEMAP_LEAVES`, guards against pathological fan-out on a real
  multi-TB drive with tens of thousands of folders).
- Validated with two synthetic fixtures served over a local HTTP server (not
  `file://`, which the harness's browser tooling can't script) and checked in
  the actual browser: a `My Big Docs\My Music\iTunes\iTunes Media\Music`
  chain of pure containers correctly showed its `.mp3`-blue leaf on the very
  first view with the exact full path on hover, and a folder too small to
  auto-recurse (`MIN_RECURSE_AREA` cutoff, confirmed via direct calls to
  `buildNestedTiles()` in the live page) still rendered as one tile, stayed
  clickable, and zoomed into its own child correctly on click.

## 0.4.0 — WinDirStat-style treemap coloring (2026-09-21)

- **Tiles now color by file type**, not just folder category: audio, video,
  images, documents, archives, programs, game data, app data/logs (see
  `EXT_FAMILIES` in `dashboard/template.html`). `Scan-Drive.ps1` tracks,
  per reported folder, the extension that accounts for the most bytes among
  files directly in that folder (not descendants) - depth-gated to only
  folders that actually get reported, after measuring that tracking it
  unconditionally cost real time on deeply-nested drives for data that was
  then thrown away unused.
- **Cushion shading**: each tile gets a shared diagonal gradient overlay
  (light top-left, dark bottom-right) instead of a flat fill, plus tighter
  gaps and sharp corners instead of rounded ones - closer to WinDirStat's
  dense, glossy mosaic look. Labels get a dark outline so they stay legible
  against any tile color.
- **Real data-quality bug found and fixed during validation**: the first
  version trusted a folder's dominant extension unconditionally, which
  meant folders that are almost entirely subfolders - "My Music" with 346GB
  of subfolders and one stray 4KB `.xls` sitting directly in it - showed up
  colored as Documents instead of Audio, because that stray file was
  technically the "only" thing directly inside it. Caught by pulling real
  scan data and checking dominant-extension folders by hand, not by
  reasoning about the code. Fixed by sending `DominantExtBytes` alongside
  `DominantExt` and only trusting it client-side when it's over 15% of the
  folder's total size; verified on real D: and E: data that container
  folders now correctly show 0% (fall back to category) while real content
  folders (GoPro clip folders, iTunes movie folders) show 95-100%.
- **Second performance regression found and fixed during validation**: the
  first working version of per-folder extension tracking added ~20s to a
  real D: scan even beyond the live-tree cost, because it tracked every
  file's extension for every folder regardless of scan depth - including
  files many levels past `ReportDepth` whose data was never reported and
  therefore never used (D:'s iTunes Album Artwork cache alone nests 9+
  levels deep). Fixed by gating the tracking to `Depth <= ReportDepth`,
  which recovered essentially all of the added time.

## 0.3.0 — Live browser view while scanning (2026-09-21)

- **Live scanning view**: `Invoke-DriveCensus.ps1` now starts a small local
  HTTP server (`System.Net.HttpListener`) the moment scanning begins and
  opens the browser immediately, instead of only after everything finishes.
  The page polls a `/live-data` endpoint every ~1.5s and re-renders with the
  exact same `renderAll()`/treemap code the finished report uses - not a
  separate "preview" implementation that could drift out of sync.
  `Scan-Drive.ps1` gained `-LiveTree`, which tracks a running per-folder
  size (not just completed subtrees) so top-level folders visibly fill in
  during the scan instead of staying blank until their whole subtree
  finishes.
- **Treemap state survives live refreshes**: drilling into a folder while
  the view is still polling doesn't reset to the root every ~1.5s - the
  drill path is re-resolved by folder path against each freshly-fetched
  tree (falling back gracefully if a folder genuinely disappears). Validated
  with a standalone Node test covering the refresh-survives, refresh-updates,
  path-vanishes, and partial-survival cases.
- **Real performance regression found and fixed during validation**: the
  first working version of live per-folder tracking - updating every open
  ancestor folder on every single file - measured ~1.9x slower on a real
  887GB/370K-file drive (millions of extra PowerShell-level hashtable
  operations add up; PowerShell's per-operation overhead is much higher than
  compiled .NET). Fixed by moving that work off the per-file hot path
  entirely: bytes accumulate in a plain counter and only get distributed to
  the live tree at each ~1.5s flush instead of on every file. Also made the
  whole live-tree feature opt-in (`-LiveTree`) so headless/`-NoOpen` runs -
  where nothing is watching anyway - pay none of this cost.
- **Real bug found and fixed during validation**: `$liveTreeArg = if (cond)
  { @('-LiveTree') } else { @() }` hit PowerShell's single-element-array
  unrolling gotcha - an array returned from inside an if/else expression
  gets flattened to its bare scalar element on assignment. That silently
  turned `-LiveTree` into a plain string, which broke `@extraArgs` splatting
  and crashed every scan job instantly (caught via diagnostic logging that
  printed the runtime type actually received: `System.String`, not an
  array). Every live-view run failed before this fix; multiple isolated
  reproductions of the "same" logic succeeded because they built the array
  via direct assignment rather than through an if/else expression - the
  isolation was accidentally avoiding the exact construct that broke.

## 0.2.0 — Long-path fix + treemap (2026-09-21)

- **Long-path scanning fix**: every path now goes through the `\\?\`
  extended-length prefix instead of requiring the machine-wide
  `LongPathsEnabled` registry setting. Validated directly against a real
  263-character path that failed before the fix (`Could not find a part of
  the path`) and succeeds after it. On a real rescan of the 3.7TB backup
  drive used during development, unreadable items dropped from 8 to 3 - the
  remaining 3 are genuine `Access is denied` permission errors, now reported
  with the actual exception instead of a generic failure, so path-length and
  permission problems are no longer indistinguishable.
- **Treemap visualization**: `dashboard/template.html` now builds a real
  parent/child folder tree from the scan data and lays it out with the
  squarified-treemap algorithm (Bruls/Huizing/van Wijk). Click a tile to
  drill into its subfolders, breadcrumb to go back up. Validated two ways:
  a standalone Node.js test of the tree-building and layout math (area
  conservation, in-bounds rects, correct parent/child nesting, overflow
  bucketing) against synthetic fixtures, and again against a real 927GB
  drive's scan output (confirmed `My Movies` and `Insta360\Camera01` appear
  with correct byte counts and drill correctly).
- **Critical bug fix - the report was never actually loading real data.**
  `Invoke-DriveCensus.ps1` did `$template.Replace('/*__DRIVEMINDER_DATA__*/', $payloadJson)`,
  which only swaps the comment token and leaves the template's fallback
  sample object (`{"generatedAt":null,"machine":"(sample)","drives":[]}`)
  sitting immediately after it. Every report generated before this fix -
  including the one in the 0.1.0 commit - rendered
  `const PAYLOAD = {realData...}{"generatedAt":null,...};`: two adjacent
  object literals with no operator between them, a JavaScript syntax error
  that would have made the dashboard fail to load in a real browser. Never
  caught earlier because nothing had actually opened a generated report in
  a browser yet. Fixed by switching to start/end marker splicing (plain
  string concatenation, not `[regex]::Replace` with the payload as the
  replacement string - `.NET` treats `$` specially there, and real folder
  names in this data legitimately contain `$`, e.g. `$Windows.~WS`).
  Validated by extracting the `<script>` block from a real generated report
  and running `node --check` on it: fails on the pre-fix report, passes
  after the fix.
- **Live progress while scanning**: `Scan-Drive.ps1` now flushes a small
  progress snapshot (files scanned, bytes scanned, current folder) to disk
  on a timer, and `Invoke-DriveCensus.ps1` polls it every 2s while waiting
  on the background jobs. Not WinDirStat's live animated treemap (that
  needs a browser-side live view, tracked as a future item) but no longer
  silent for the several minutes a big drive takes. Validated by polling
  the progress file directly mid-scan and confirming files/bytes climb and
  the current-folder path changes between reads.
- **Bug fixes found while validating**:
  - `Invoke-DriveCensus.ps1 -DriveLetters C,D` (comma-joined, no spaces)
    silently became a single malformed drive token when invoked via
    `powershell -File`, which then made `Get-Volume` return multiple
    volumes and crash on an array-to-int64 cast. Fixed by normalizing/
    splitting drive-letter input and hardening the volume lookup.
  - `Out-File -Encoding utf8` in Windows PowerShell 5.1 writes a UTF-8 BOM,
    which breaks strict JSON parsers (caught via Node's `JSON.parse`).
    Both the scan JSON and the rendered report now write BOM-less UTF-8
    via `System.Text.UTF8Encoding($false)`.

## 0.1.0 — Initial prototype (2026-09-21)

- `scripts/Scan-Drive.ps1`: single-pass recursive drive scanner (folder sizes
  by depth, top extensions, top files), built to handle multi-terabyte drives
  in a reasonable time.
- `scripts/Invoke-DriveCensus.ps1`: orchestrator that discovers local drives,
  scans them in parallel, and renders the HTML report.
- `dashboard/template.html`: self-contained report with drive capacity view,
  generic rule-based categorization, and a first set of cleanup-opportunity
  detectors (low space, Windows upgrade leftovers, stale large files,
  name+size duplicate signal, backup-heavy drives, oversized Downloads).
- Proven against a real 5-drive, ~6TB Windows machine during development
  (one system drive, two ~1TB internal drives, one secondary internal drive,
  one 3.7TB external backup drive).
