# Shared, side-effect-free helpers for the drive-rescue tools (New-RescuePlan.ps1,
# Start-Rescue.ps1, and the tests). Dot-source this file; it defines functions only.
#
# Safety posture of everything built on this: COPY ONLY. Nothing here, or in the tools
# that use it, deletes, moves, mirrors or purges anything on a source or destination.

# --- quoting ---------------------------------------------------------------------------
# A trailing backslash before the closing quote escapes the quote ("D:\" becomes D:" and
# swallows the next argument - measured: robocopy exits 16, "No Destination Directory
# Specified"). Doubling trailing backslashes is the documented Windows command-line rule.
function ConvertTo-CmdArg([string]$s) {
    '"' + ($s -replace '(\\+)$', '$1$1') + '"'
}

# --- tiers: what to copy first -----------------------------------------------------------
# Heuristic, by folder name only, judged from the DEEPEST path segment up (so
# "My Documents\Downloads" is disposable even though "My Documents" is precious).
# 1 = irreplaceable personal material, 3 = re-downloadable / disposable, 2 = everything else.
# The plan file is plain JSON: edit a job's Tier by hand to override any of this.
$script:RescueTier3 = '(?i)^(steam|steamapps|steamlib|gog|gog games|origin games|epic games|ztemp|temp|tmp|cache|caches|downloads|torrent|\$recycle\.bin|googledrive|windows\.old)$'
$script:RescueTier1 = '(?i)(gopro|insta360|flir|school videos|home videos|pictures|photo|slideshow|voice recorder|dcim|camera|scanner|receipt|genealog|geneolog|quicken|my documents|training|drafting|tax|family)'
function Get-RescuePriority($Job) {
    if ($Job.Tier -ne 1) { return 0 }
    if ($Job.Source -match '(?i)\\(?:thumb|thumbnails|studio|cache)(?:\\|$)') { return 2 }
    if ($Job.Kind -in 'root','remainder') { return 1 }
    return 0
}

function Sort-RescueJobs($Jobs, [string[]]$Sources) {
    $driveOrder = @{}
    for ($i = 0; $i -lt $Sources.Count; $i++) { $driveOrder[$Sources[$i]] = $i }
    $Jobs | Sort-Object Tier, @{Expression={(Get-RescuePriority $_) -eq 2}}, @{Expression={$driveOrder[$_.Drive]}}, @{Expression={Get-RescuePriority $_}},
        @{Expression={if ($_.Source -match '(?i)\\My Documents(?:\\|$)') { 0 } else { 1 }}},
        @{Expression={[int64]$_.BytesExpected}}, Name
}

function Get-RescueTier([string]$RelativePath) {
    $segs = @($RelativePath.Trim('\') -split '\\' | Where-Object { $_ })
    for ($i = $segs.Count - 1; $i -ge 0; $i--) {
        if ($segs[$i] -eq 'GoogleDrive') { return 1 }
        if ($segs[$i] -match $script:RescueTier3) { return 3 }
        if ($segs[$i] -match $script:RescueTier1) { return 1 }
    }
    return 2
}

# --- robocopy command line ---------------------------------------------------------------
# Single-threaded on purpose (a failing disk wants one sequential reader). No /MIR, /PURGE,
# /MOV or /MOVE, ever. /COPY:DAT = data+attributes+timestamps (not ACLs: the new volume's
# default permissions are what you want for personal data and avoid owner/ACL failures).
# Mode 'verify' adds /L (list only): it copies nothing and reports what WOULD be copied.
function New-RobocopyArgString {
    param(
        [Parameter(Mandatory)] $Job,
        [Parameter(Mandatory)] [string]$LogPath,
        [string]$Mode = 'copy',
        [int]$Retries = 1, [int]$WaitSec = 2, [int]$ThrottleMs = 0,
        [string[]]$ExcludeDirs = @('System Volume Information', '$RECYCLE.BIN', 'RECYCLER'),
        [string[]]$ExcludeFiles = @('pagefile.sys', 'hiberfil.sys', 'swapfile.sys')
    )
    $a = New-Object System.Collections.Generic.List[string]
    $a.Add((ConvertTo-CmdArg $Job.Source)); $a.Add((ConvertTo-CmdArg $Job.Dest))
    foreach ($f in '/E', '/COPY:DAT', '/DCOPY:DAT', "/R:$Retries", "/W:$WaitSec", '/XJ', '/NP', '/FP', '/BYTES', '/NDL', '/NJH') { $a.Add($f) }
    if ($Mode -eq 'verify') { $a.Add('/L') }
    elseif ($ThrottleMs -gt 0) { $a.Add("/IPG:$ThrottleMs") }
    $xd = @($ExcludeDirs) + @($Job.XD | Where-Object { $_ })
    if ($xd.Count) { $a.Add('/XD'); foreach ($d in $xd) { $a.Add((ConvertTo-CmdArg $d)) } }
    if (@($ExcludeFiles).Count) { $a.Add('/XF'); foreach ($f in $ExcludeFiles) { $a.Add((ConvertTo-CmdArg $f)) } }
    $a.Add('/UNILOG:' + (ConvertTo-CmdArg $LogPath))
    $a -join ' '
}

# Robocopy's exit code is a bit mask: 1 copied, 2 extras, 4 mismatches, 8 some FAILED, 16 fatal.
function Get-RobocopyExit([int]$Code) {
    [pscustomobject]@{
        Fatal = (($Code -band 16) -ne 0)
        SomeFailed = (($Code -band 8) -ne 0)
        Copied = (($Code -band 1) -ne 0)
    }
}

# --- incremental log reading -------------------------------------------------------------
# Robocopy writes the /UNILOG as UTF-16LE with a BOM. We tail it from a byte offset, only
# ever consuming whole UTF-16 code units, and carry a partial last line to the next read.
function Read-LogDelta {
    param([string]$Path, [hashtable]$Cursor)   # Cursor: Offset (int64), Carry (string)
    if (-not (Test-Path -LiteralPath $Path)) { return @() }
    $fs = $null
    try {
        $fs = [System.IO.File]::Open($Path, 'Open', 'Read', 'ReadWrite')
        if ($fs.Length -le $Cursor.Offset) { return @() }
        if ($Cursor.Offset -eq 0 -and $fs.Length -ge 2) {
            $bom = New-Object byte[] 2; [void]$fs.Read($bom, 0, 2)
            $Cursor.Offset = if ($bom[0] -eq 0xFF -and $bom[1] -eq 0xFE) { 2 } else { 0 }
        }
        $fs.Seek($Cursor.Offset, 'Begin') | Out-Null
        $want = [int][math]::Min($fs.Length - $Cursor.Offset, 4MB)
        $want = $want - ($want % 2)
        if ($want -le 0) { return @() }
        $buf = New-Object byte[] $want
        $got = $fs.Read($buf, 0, $want); $got = $got - ($got % 2)
        $Cursor.Offset += $got
        $text = $Cursor.Carry + [System.Text.Encoding]::Unicode.GetString($buf, 0, $got)
        $parts = $text -split "`r?`n"
        $Cursor.Carry = $parts[-1]
        if ($parts.Count -le 1) { return @() }
        return @($parts[0..($parts.Count - 2)])
    } catch { return @() }
    finally { if ($fs) { $fs.Dispose() } }
}

# --- log parsing -------------------------------------------------------------------------
function New-RunStats {
    @{ CurrentPath = $null; CurrentSize = [int64]0; CurrentFailed = $false
       BytesDone = [int64]0; FilesDone = 0; FilesFailed = 0; BytesFailed = [int64]0
       Errors = 0; Failed = (New-Object System.Collections.Generic.List[object])
       LastError = $null; AwaitMsg = $false
       WouldCopyFiles = 0; WouldCopyBytes = [int64]0; WouldCopySample = (New-Object System.Collections.Generic.List[string])
       SummaryFiles = $null; Ended = $false }
}

function Complete-CurrentFile($S, [string]$Mode) {
    if (-not $S.CurrentPath) { return }
    if ($Mode -eq 'verify') {
        $S.WouldCopyFiles++; $S.WouldCopyBytes += $S.CurrentSize
        if ($S.WouldCopySample.Count -lt 200) { $S.WouldCopySample.Add($S.CurrentPath) }
    } elseif ($S.CurrentFailed) { $S.FilesFailed++; $S.BytesFailed += $S.CurrentSize }
    else { $S.FilesDone++; $S.BytesDone += $S.CurrentSize }
    $S.CurrentPath = $null; $S.CurrentFailed = $false
}

# Robocopy prints a file's "New File" line BEFORE copying it, and prints it AGAIN on every
# retry - so a file only counts once the NEXT file starts (or the run ends), and a repeated
# line for the same path is a retry, not a new file.
function Update-RunStats {
    param([hashtable]$S, [string]$Line, [string]$Mode = 'copy')
    if ($S.AwaitMsg -and $Line.Trim() -and $Line -notmatch '^\s*(New File|Newer|Older|Changed|Modified|Tweaked)\s' -and $Line -notmatch '^(Waiting|ERROR:|-----)') {
        if ($S.LastError) { $S.LastError.Message = $Line.Trim() }
        $S.AwaitMsg = $false
        return
    }
    if ($Line -match '^\s*(New File|Newer|Older|Changed|Modified|Tweaked)\s+(\d+)\t(.+)$') {
        $path = $Matches[3]
        if ($S.CurrentPath -ne $path) {
            Complete-CurrentFile $S $Mode
            $S.CurrentPath = $path; $S.CurrentSize = [int64]$Matches[2]; $S.CurrentFailed = $false
        }
    }
    elseif ($Line -match '^\d{4}/\d\d/\d\d \d\d:\d\d:\d\d ERROR (\d+) \(0x[0-9A-Fa-f]+\) (.*?) ([A-Za-z]:\\.*|\\\\.*)$') {
        $S.Errors++
        $S.LastError = @{ Code = [int]$Matches[1]; What = $Matches[2]; Path = $Matches[3]; Message = '' }
        $S.AwaitMsg = $true
    }
    elseif ($Line -match '^ERROR: RETRY LIMIT EXCEEDED') {
        if ($S.CurrentPath) { $S.CurrentFailed = $true }
        if ($S.LastError) { $S.Failed.Add([pscustomobject]@{ Path = $S.LastError.Path; Code = $S.LastError.Code; What = $S.LastError.What; Message = $S.LastError.Message }) }
        $S.AwaitMsg = $false
    }
    elseif ($Line -match '^\s*Files :\s+(\d+)\s+(\d+)\s+(\d+)\s+(\d+)\s+(\d+)\s+(\d+)') {
        $S.SummaryFiles = @{ Total = [int]$Matches[1]; Copied = [int]$Matches[2]; Skipped = [int]$Matches[3]; Mismatch = [int]$Matches[4]; Failed = [int]$Matches[5]; Extras = [int]$Matches[6] }
    }
    elseif ($Line -match '^\s*Ended :') { $S.Ended = $true }
}

function Close-RunStats($S, [string]$Mode = 'copy') { Complete-CurrentFile $S $Mode }

# --- small IO helpers --------------------------------------------------------------------
# Write-then-rename so a crash mid-write can never leave a half-written state file.
function Write-JsonAtomic([string]$Path, $Object, [int]$Depth = 8) {
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    $tmp = "$Path.tmp"
    [System.IO.File]::WriteAllText($tmp, ($Object | ConvertTo-Json -Depth $Depth -Compress), (New-Object System.Text.UTF8Encoding($false)))
    # [NullString]::Value, not $null: PowerShell turns $null into "" for a string parameter, and Replace() rejects "" as a backup name.
    if (Test-Path -LiteralPath $Path) { [System.IO.File]::Replace($tmp, $Path, [NullString]::Value) } else { [System.IO.File]::Move($tmp, $Path) }
}
function Read-JsonFile([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    try { Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json } catch { $null }
}
