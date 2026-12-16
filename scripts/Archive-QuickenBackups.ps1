<#
.SYNOPSIS
  Builds and maintains a deduplicated archive of every Quicken backup on
  this PC: exactly one verified copy of each distinct backup.

.DESCRIPTION
  Part of DriveMinder's backup strategy (see the "Quicken backups" section
  of the dashboard):
    - active backup folders keep a grandfather-father-son schedule;
    - this archive keeps ONE copy of every backup ever made;
    - every other copy is a duplicate the dashboard's cleanup script can
      move aside - but only once its content is listed in this archive's
      manifest.

  This script only ever COPIES. It never moves or deletes a source file.
  Each copy is hashed (SHA-256) while it's written, then the written copy is
  read back and hashed again; it's only recorded in manifest.csv once both
  match. Copies go to a ".partial" name first and are renamed when verified,
  so an interrupted run never leaves a half-written file that looks complete.
  The manifest is appended after every file, so re-running simply resumes.

  Which files count as backups is the same rule DriveMinder's scanner uses:
    - *.QDF-backup anywhere;
    - legacy .QDF/.QEL/.QPH/.IDX/.QSD sets only inside a folder whose name
      contains "backup" (so live data files are never touched).

.EXAMPLE
  .\Archive-QuickenBackups.ps1
      Dry run: lists source folders, what would be copied and the space
      needed. Hashes nothing, copies nothing.

.EXAMPLE
  .\Archive-QuickenBackups.ps1 -Execute
      Copies and verifies. Safe to stop (Ctrl+C) and re-run at any time.
#>
param(
    [string]$ArchiveRoot = 'F:\DriveMinder Archive\Quicken',
    # Folders to archive from. Default: every folder DriveMinder's last scan
    # found Quicken backups in (read from its cache) - run a scan first.
    [string[]]$SourceFolders,
    [string]$CacheDir = (Join-Path (Split-Path -Parent $PSScriptRoot) 'cache'),
    [switch]$Execute,
    # Keep at least this much free on the archive drive.
    [int64]$ReserveBytes = 20GB
)

$ErrorActionPreference = 'Stop'
$manifestPath = Join-Path $ArchiveRoot 'manifest.csv'

function Test-QuickenBackupPath([string]$p) {
    if ($p -match '(?i)\\DriveMinder Holding\\') { return $false }
    if ($p -match '(?i)\.qdf-backup$') { return $true }
    return ($p -match '(?i)quicken' -and $p -match '(?i)\\[^\\]*backup[^\\]*\\[^\\]+\.(qdf|qel|qph|idx|qsd)$')
}
function Test-UnderArchive([string]$p) { $p.StartsWith($ArchiveRoot.TrimEnd('\') + '\', [System.StringComparison]::OrdinalIgnoreCase) }

# Same naming rules as the dashboard: strip the "-R-<release>" marker and the
# "-YYYY-MM-DD[.AMhh.mm]" stamp to get the data file's name (the series).
function Get-BackupSeries([string]$name) {
    $stem = $name -replace '(?i)\.qdf-backup$', ''
    $stem = $stem -replace '(?i)-R-\d+\.\d+', ''
    $stem = $stem -replace '(?i)-\d{4}-\d{2}-\d{2}(\.(AM|PM)\d{2}\.\d{2})?$', ''
    $stem = ($stem -replace '[\\/:*?"<>|]', '_').Trim()
    if (-not $stem) { $stem = 'Unnamed' }
    return $stem
}

# ---- 1. source folders ----
if (-not $SourceFolders) {
    $tsvs = Get-ChildItem -LiteralPath $CacheDir -Filter '*_files.tsv' -ErrorAction SilentlyContinue
    if (-not $tsvs) { throw "No DriveMinder cache found in $CacheDir - run Invoke-DriveCensus.ps1 first, or pass -SourceFolders." }
    $set = @{}
    foreach ($t in $tsvs) {
        foreach ($line in [System.IO.File]::ReadLines($t.FullName)) {
            $p = $line.Split("`t")[0]
            if ((Test-QuickenBackupPath $p) -and -not (Test-UnderArchive $p)) {
                $set[[System.IO.Path]::GetDirectoryName($p).ToLower()] = [System.IO.Path]::GetDirectoryName($p)
            }
        }
    }
    $SourceFolders = $set.Values | Sort-Object
}

# ---- 2. enumerate backups on disk (live, every size - not from the cache) ----
$units = New-Object System.Collections.Generic.List[object]
foreach ($folder in $SourceFolders) {
    if (-not (Test-Path -LiteralPath $folder)) { Write-Warning "Source folder not found, skipping: $folder"; continue }
    $files = Get-ChildItem -LiteralPath $folder -File | Where-Object { Test-QuickenBackupPath $_.FullName }
    $legacy = @{}
    foreach ($f in $files) {
        if ($f.Name -match '(?i)\.qdf-backup$') {
            $units.Add([pscustomobject]@{ Folder = $folder; Kind = 'qdf'; Files = @($f); DestDir = Join-Path $ArchiveRoot (Get-BackupSeries $f.Name) })
        } else {
            $stem = [System.IO.Path]::GetFileNameWithoutExtension($f.Name)
            if (-not $legacy.ContainsKey($stem)) { $legacy[$stem] = New-Object System.Collections.Generic.List[object] }
            $legacy[$stem].Add($f)
        }
    }
    foreach ($stem in $legacy.Keys) {
        $set = $legacy[$stem]
        if (-not ($set | Where-Object { $_.Extension -ieq '.qdf' })) { continue } # no data file = not a restorable backup
        $date = ($set | Sort-Object LastWriteTime -Descending | Select-Object -First 1).LastWriteTime.ToString('yyyy-MM-dd')
        # .ToArray(), not @($set): Windows PowerShell 5.1 throws "Argument
        # types do not match" building a [pscustomobject] from @(List[object]).
        $destDir = Join-Path $ArchiveRoot ("Older format\$stem ($date)")
        $units.Add([pscustomobject]@{ Folder = $folder; Kind = 'legacy'; Files = $set.ToArray(); DestDir = $destDir })
    }
}

# ---- 3. existing archive state ----
$byHash = @{}   # sha256 -> archive path
$sizes = @{}    # bytes -> $true, for "could this already be archived?" without hashing
if (Test-Path -LiteralPath $manifestPath) {
    foreach ($m in (Import-Csv -LiteralPath $manifestPath)) {
        if (Test-Path -LiteralPath $m.ArchivePath) { $byHash[$m.Sha256] = $m.ArchivePath; $sizes[[int64]$m.Bytes] = $true }
    }
}

# ---- dry run: estimate (name+size identity, no hashing) ----
$allFiles = $units | ForEach-Object { $_.Files }
$seen = @{}; $estBytes = [int64]0; $estCount = 0
foreach ($f in $allFiles) {
    $k = $f.Name.ToLower() + '|' + $f.Length
    if ($seen.ContainsKey($k)) { continue }
    $seen[$k] = $true
    if ($byHash.Count -and $sizes.ContainsKey([int64]$f.Length)) { continue } # probably archived already
    $estBytes += $f.Length; $estCount++
}
$archDrive = $ArchiveRoot.Substring(0, 1)
$vol = Get-Volume -DriveLetter $archDrive -ErrorAction SilentlyContinue
$free = if ($vol) { [int64]$vol.SizeRemaining } else { 0 }

Write-Host "Quicken backup archive: $ArchiveRoot" -ForegroundColor Cyan
Write-Host ("  Archive now holds {0} verified file(s)." -f $byHash.Count)
Write-Host "  Source folders:"
foreach ($g in ($units | Group-Object Folder)) {
    $b = ($g.Group | ForEach-Object { $_.Files } | Measure-Object -Property Length -Sum).Sum
    Write-Host ("    {0,5} backup(s) {1,9:N1} GB  {2}" -f $g.Count, ($b / 1GB), $g.Name)
}
Write-Host ("  To copy (estimate, duplicates collapsed by name+size): {0} file(s), {1:N1} GB" -f $estCount, ($estBytes / 1GB))
Write-Host ("  {0}: free {1:N1} GB (keeping {2:N0} GB in reserve)" -f $archDrive, ($free / 1GB), ($ReserveBytes / 1GB))
if ($estBytes -gt ($free - $ReserveBytes)) { throw "Not enough space on $archDrive`: for the archive." }

if (-not $Execute) {
    Write-Host "`nDry run - nothing copied. Re-run with -Execute to build the archive." -ForegroundColor Cyan
    return
}

# ---- 4. copy + verify ----
New-Item -ItemType Directory -Force -Path $ArchiveRoot | Out-Null
if (-not (Test-Path -LiteralPath $manifestPath)) {
    'Sha256,Bytes,ArchivePath,SourcePath,ArchivedAt' | Set-Content -LiteralPath $manifestPath -Encoding UTF8
}

function Get-Sha256([string]$path) { (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash.ToLower() }

# Stream-copy computing SHA-256 of what was read, in one pass over the source.
function Copy-WithHash([string]$src, [string]$dst) {
    $sha = [System.Security.Cryptography.SHA256]::Create()
    $in = [System.IO.File]::Open($src, 'Open', 'Read', 'Read')
    $out = [System.IO.File]::Open($dst, 'CreateNew', 'Write', 'None')
    try {
        $buf = New-Object byte[] (4MB)
        while (($n = $in.Read($buf, 0, $buf.Length)) -gt 0) {
            [void]$sha.TransformBlock($buf, 0, $n, $null, 0)
            $out.Write($buf, 0, $n)
        }
        [void]$sha.TransformFinalBlock($buf, 0, 0)
        return ([System.BitConverter]::ToString($sha.Hash) -replace '-', '').ToLower()
    } finally { $in.Dispose(); $out.Dispose(); $sha.Dispose() }
}

function Add-ManifestRow($hash, $bytes, $archivePath, $sourcePath) {
    $row = [pscustomobject]@{ Sha256 = $hash; Bytes = $bytes; ArchivePath = $archivePath; SourcePath = $sourcePath; ArchivedAt = (Get-Date).ToString('o') }
    ($row | ConvertTo-Csv -NoTypeInformation)[1] | Add-Content -LiteralPath $manifestPath -Encoding UTF8
}

$copied = 0; $copiedBytes = [int64]0; $already = 0; $failed = 0
$sw = [System.Diagnostics.Stopwatch]::StartNew()
foreach ($u in $units) {
    foreach ($f in $u.Files) {
        $src = $f.FullName
        # Only hash first when an archived file of the same size exists -
        # a size never seen before cannot be a duplicate.
        if ($sizes.ContainsKey([int64]$f.Length)) {
            $h = Get-Sha256 $src
            if ($byHash.ContainsKey($h)) { $already++; continue }
        }
        New-Item -ItemType Directory -Force -Path $u.DestDir | Out-Null
        $dest = Join-Path $u.DestDir $f.Name
        $i = 2
        while (Test-Path -LiteralPath $dest) {   # same name, different content
            $dest = Join-Path $u.DestDir ("{0} ({1}){2}" -f [System.IO.Path]::GetFileNameWithoutExtension($f.Name), $i, $f.Extension); $i++
        }
        $partial = "$dest.partial"
        Remove-Item -LiteralPath $partial -ErrorAction SilentlyContinue
        try {
            $hSrc = Copy-WithHash $src $partial
            $hDst = Get-Sha256 $partial
            if ($hSrc -ne $hDst) { throw "verify failed (source $hSrc, copy $hDst)" }
            if ($byHash.ContainsKey($hSrc)) {  # identical content already archived under another size-check path
                Remove-Item -LiteralPath $partial; $already++; continue
            }
            Move-Item -LiteralPath $partial -Destination $dest
            [System.IO.File]::SetLastWriteTime($dest, $f.LastWriteTime)
            Add-ManifestRow $hSrc $f.Length $dest $src
            $byHash[$hSrc] = $dest; $sizes[[int64]$f.Length] = $true
            $copied++; $copiedBytes += $f.Length
            Write-Host ("  [{0,5:N0}s] {1,5} copied {2,7:N1} GB  {3}" -f $sw.Elapsed.TotalSeconds, $copied, ($copiedBytes / 1GB), $f.Name) -ForegroundColor DarkGray
        } catch {
            Remove-Item -LiteralPath $partial -ErrorAction SilentlyContinue
            Write-Warning "FAILED $src : $($_.Exception.Message)"
            $failed++
        }
    }
}

Write-Host ("`nDone in {0:N0}s: copied {1} file(s) ({2:N1} GB), {3} already archived, {4} failed." -f $sw.Elapsed.TotalSeconds, $copied, ($copiedBytes / 1GB), $already, $failed) -ForegroundColor Cyan
Write-Host "Manifest: $manifestPath"
Write-Host "Next: re-run Invoke-DriveCensus.ps1 so the dashboard sees the archive, then use its cleanup script."
