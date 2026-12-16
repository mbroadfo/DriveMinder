# Drive rescue toolkit

Tools for replacing two ageing data drives with one new SSD, built so that a source drive
failing halfway through does as little damage as possible. Everything here is **copy-only**:
nothing is ever deleted, moved, mirrored or purged on either side (a test enforces that).

```
scripts/Rescue/
  Initialize-RescueDisk.ps1   format + partition the NEW disk (guarded, dry-run by default)
  New-RescuePlan.ps1          decide what to copy and in what order (reads DriveMinder's cache only)
  Start-Rescue.ps1            run the copy + serve the control dashboard (http://127.0.0.1:8788/)
  RescueLib.ps1               shared helpers
  Test-RescueDisk.ps1         tests for the disk-prep script (fake disks)
  Test-RescueEngine.ps1       tests for the copy engine (fake drives, injected faults)
dashboard/rescue.html         the dashboard
rescue-state/                 plan, state, logs (git-ignored; holds your paths)
```

## The procedure

1. **Install the new disk** on a spare SATA port. Leave the old drives connected.
2. **Look, don't touch** (normal, non-elevated PowerShell):
   ```powershell
   .\scripts\Rescue\Initialize-RescueDisk.ps1
   ```
   Lists every disk with a verdict. Only a blank, healthy, non-boot SATA disk of roughly
   4 TB is eligible; every other disk is refused with a reason.
3. **Dry run for the new disk**, then run it for real from an **elevated** PowerShell using the
   serial number it prints:
   ```powershell
   .\scripts\Rescue\Initialize-RescueDisk.ps1 -DiskNumber <n>
   .\scripts\Rescue\Initialize-RescueDisk.ps1 -DiskNumber <n> -ConfirmSerial <serial> -Execute
   ```
   Creates a GPT disk with two NTFS volumes (temporary letters R: and S: while the old D:/E:
   are still present).
4. **Make the plan** (reads the cache, never the old drives):
   ```powershell
   .\scripts\Rescue\New-RescuePlan.ps1
   ```
   Prints a summary by tier. Tiers are guessed from folder names; open
   `rescue-state\plan.json` and edit any job's `Tier` if a guess is wrong.
5. **Run it:**
   ```powershell
   .\scripts\Rescue\Start-Rescue.ps1
   ```
   A browser tab opens. Press **Start**. You can **Pause**, close the browser, or even stop the
   script; starting it again carries on where it left off.
6. **Verify** (dashboard button): a list-only comparison of every finished job. It reports
   anything missing or different on the new drive and changes nothing.
7. Shut down, remove the old drives, then:
   ```powershell
   .\scripts\Rescue\Initialize-RescueDisk.ps1 -Mode Finalize -Execute
   ```
   which renames the new volumes to D: and E:.

## What it does about a dying drive

| Situation | Behaviour |
|---|---|
| A file can't be read | Retried once, then recorded (dashboard + `rescue-state\failed.csv`) and skipped. "Retry failed" does one gentle second pass later. |
| Source drive disappears | Probed from a separate thread every few seconds. After two misses the copy is paused as **source-lost**, robocopy is killed, and nothing resumes until you press Start. |
| Source drive hangs | Each drive has its own probe, so a hung probe leaves the other drive's status available. If Robocopy stays stuck in the driver after termination, the current supervisor blocks new jobs until it exits. |
| No progress for 3 min | Flagged. After 15 min the supervisor stops Robocopy, parks the copy job as **needs-attention**, and pauses. **Start** advances to the next job. **Retry failed** explicitly requeues the parked copy. |
| Supervisor script killed | The robocopy it started keeps running. A restarted supervisor re-adopts it. A restart with nothing running always comes up **paused** — it never resumes reading a failing disk by itself. |
| New drive fills up | The next job isn't started (needs its expected size + 2% + 5 GB free). |

Tier 1 runs first, with E: personal content before D: because E: reports predictive failure.
My Documents and identified personal content go ahead of catch-all jobs on each drive.
Camera support folders follow the personal jobs on both drives. GoogleDrive stays in tier 1
to cover possible local-only files. The planner then
orders comparably ranked jobs by estimated size. Folders over ~120 GB are split into per-subfolder jobs; each
split also gets a "remainder" job that copies everything else inside it, so files added after the
cache was built are still copied.

One robocopy at a time, one thread, `/COPY:DAT` (data, attributes, timestamps; not ACLs),
`/XJ` (no junctions), skips `System Volume Information`, the recycle bin, pagefile/hiberfil/swapfile.
`-ThrottleMs` adds a pause between blocks if you want to be gentler on the source.

## Not covered

* The plan is only as good as the cache. If the cache is old, sizes are estimates — coverage is
  unaffected, but the progress bar is approximate.
* Cloud backups (Carbonite etc.) can't be inspected by DriveMinder. Don't treat them as
  verified without checking their own restore catalogue.
* Permissions/ACLs aren't copied (new volume defaults apply). Files that need specific
  ownership (rare on a data drive) would need `/COPY:DATSO` and an elevated run.

## Tests

```powershell
.\scripts\Rescue\Test-RescueDisk.ps1      # disk-prep guards, against fake disks (38 checks)
.\scripts\Rescue\Test-RescueEngine.ps1    # copy engine, against fake drives (66 checks, ~2 min)
.\scripts\Rescue\Test-RescueEngine.ps1 -Only unit,locked
```

The engine tests use `subst` to create stand-in drives (letters W–Z only) backed by a scratch
folder, and inject faults: a locked file, a source drive vanishing mid-copy, the supervisor being
killed, a robocopy that never progresses, a deleted copy that Verify must notice. They never touch
a real data drive, and need no elevation. The destructive disk-format path can only be rehearsed
for real on an elevated shell against a spare disk or VHDX.
