<#
.SYNOPSIS
  Prepares the NEW replacement SSD for the D:/E: drive swap: GPT, two NTFS
  volumes, then (after the old drives are physically removed) gives them the
  D: and E: letters.

.DESCRIPTION
  Formatting the wrong disk destroys it, so this script is built to refuse:

    * A disk is only ELIGIBLE if it is empty (RAW, or no partitions), has no
      drive letters, is not the boot/system disk, reports Healthy, is on an
      allowed bus (SATA by default) and is within the expected size range.
      Every disk in the machine is judged by the same rules and shown with its
      verdict, so you can see WHY today's drives are refused.
    * You must pass the disk's own serial number as -ConfirmSerial. It is
      re-read from the disk immediately before any change, so a disk number
      that shifted when hardware was added can't redirect the operation.
    * Nothing changes without -Execute. The default is a dry run.
    * Windows' Get-Disk can omit a failing drive entirely (the Hitachi on this
      PC does), so disk NUMBERS are never trusted on their own.

  During the rescue the old D: and E: are still installed, so the new volumes
  get temporary letters (R: and S:). After you shut down and remove the old
  drives, -Mode Finalize gives them D: and E:.

  This script never copies files and never touches any disk but the one named.

.EXAMPLE
  .\Initialize-RescueDisk.ps1
      Lists every disk with its verdict. Changes nothing.

.EXAMPLE
  .\Initialize-RescueDisk.ps1 -DiskNumber 5
      Dry run for disk 5: shows the exact plan and the serial to confirm with.

.EXAMPLE
  .\Initialize-RescueDisk.ps1 -DiskNumber 5 -ConfirmSerial 1234ABCD -Execute
      Does it (needs an elevated PowerShell).

.EXAMPLE
  .\Initialize-RescueDisk.ps1 -Mode Finalize -Execute
      After the old drives are removed: R: -> D:, S: -> E:.
#>
[CmdletBinding()]
param(
    [ValidateSet('Prepare', 'Finalize')] [string]$Mode = 'Prepare',
    [int]$DiskNumber = -1,
    [string]$ConfirmSerial,
    [switch]$Execute,
    # Allow clearing a disk that already has partitions (still needs no
    # lettered volumes and the serial confirmation).
    [switch]$Wipe,
    # Left unallocated: SSDs wear-level better with some spare area.
    [ValidateRange(0, 30)] [int]$ReservePercent = 5,
    [double]$DSizeGB = 0,
    [double]$ESizeGB = 0,
    [string]$DLabel = 'TERADRIVE',
    [string]$ELabel = 'MOVIES',
    [ValidatePattern('^[A-Za-z]$')] [string]$TempDLetter = 'R',
    [ValidatePattern('^[A-Za-z]$')] [string]$TempELetter = 'S',
    [double]$MinDiskGB = 3500,
    [double]$MaxDiskGB = 4200,
    [string[]]$AllowedBusTypes = @('SATA'),
    # Volumes may not be smaller than this multiple of what the matching old drive holds.
    [double]$HeadroomFactor = 1.10,
    [string]$StatePath
)

$ErrorActionPreference = 'Stop'

# ---------------------------------------------------------------------------
# Pure decision logic (no side effects - unit-tested with fake disks)
# ---------------------------------------------------------------------------
function Test-RescueDiskEligible {
    param(
        [Parameter(Mandatory)] $Disk,
        [double]$MinGB = 3500,
        [double]$MaxGB = 4200,
        [string[]]$AllowedBus = @('SATA'),
        [bool]$AllowWipe = $false
    )
    $reasons = New-Object System.Collections.Generic.List[string]
    $warnings = New-Object System.Collections.Generic.List[string]

    if ($Disk.IsBoot)   { $reasons.Add('boot disk') }
    if ($Disk.IsSystem) { $reasons.Add('system disk') }
    if (@($Disk.Letters).Count -gt 0) { $reasons.Add("has drive letter(s) in use: $(@($Disk.Letters) -join ', ')") }
    if ($Disk.HealthStatus -ne 'Healthy') { $reasons.Add("health is '$($Disk.HealthStatus)', not Healthy") }
    if ($AllowedBus -notcontains [string]$Disk.BusType) { $reasons.Add("bus is $($Disk.BusType), allowed: $($AllowedBus -join '/')") }
    $gb = [double]$Disk.Size / 1e9
    if ($gb -lt $MinGB -or $gb -gt $MaxGB) { $reasons.Add(('size {0:N0} GB is outside the expected {1:N0}-{2:N0} GB' -f $gb, $MinGB, $MaxGB)) }

    $hasPartitions = (@($Disk.Partitions).Count -gt 0) -or ($Disk.PartitionStyle -ne 'RAW')
    if ($hasPartitions) {
        if (-not $AllowWipe) { $reasons.Add('already initialized / has partitions (re-run with -Wipe only if you are certain it is the new, empty disk)') }
        else { $warnings.Add("-Wipe: existing partition table ($($Disk.PartitionStyle), $(@($Disk.Partitions).Count) partition(s)) WILL BE ERASED") }
    }
    if ($Disk.IsOffline)  { $warnings.Add('disk is offline - will be brought online') }
    if ($Disk.IsReadOnly) { $warnings.Add('disk is read-only - will be made writable') }

    [pscustomobject]@{
        Eligible = ($reasons.Count -eq 0)
        Reasons  = @($reasons)
        Warnings = @($warnings)
    }
}

function Get-RescuePartitionPlan {
    param(
        [Parameter(Mandatory)] [int64]$DiskBytes,
        [int]$ReservePercent = 5,
        [double]$DSizeGB = 0,
        [double]$ESizeGB = 0
    )
    $mib = 1MB
    $overhead = 64MB   # GPT headers + the 16 MB Microsoft Reserved partition
    $reserve = [int64]([math]::Floor($DiskBytes * $ReservePercent / 100.0))
    $usable = $DiskBytes - $reserve - $overhead
    if ($DSizeGB -gt 0 -and $ESizeGB -gt 0) {
        $d = [int64]($DSizeGB * 1e9); $e = [int64]($ESizeGB * 1e9)
    } elseif ($DSizeGB -gt 0) {
        $d = [int64]($DSizeGB * 1e9); $e = $usable - $d
    } elseif ($ESizeGB -gt 0) {
        $e = [int64]($ESizeGB * 1e9); $d = $usable - $e
    } else {
        $d = [int64]([math]::Floor(($usable / 2) / $mib) * $mib); $e = $d
    }
    $d = [int64]([math]::Floor($d / $mib) * $mib)
    $e = [int64]([math]::Floor($e / $mib) * $mib)
    [pscustomobject]@{
        DBytes = $d; EBytes = $e; ReserveBytes = ($DiskBytes - $d - $e - $overhead)
        Fits = (($d + $e + $overhead) -le $DiskBytes) -and $d -gt 0 -and $e -gt 0
    }
}

# ---------------------------------------------------------------------------
# Read-only inspection
# ---------------------------------------------------------------------------
function Get-RescueDiskDescriptors {
    $phys = @{}
    foreach ($p in @(Get-PhysicalDisk -ErrorAction SilentlyContinue)) { $phys[[string]$p.DeviceId] = $p }
    foreach ($d in @(Get-Disk)) {
        $pd = $phys[[string]$d.Number]
        $parts = @(Get-Partition -DiskNumber $d.Number -ErrorAction SilentlyContinue)
        $letters = @($parts | Where-Object { [int][char]$_.DriveLetter -gt 0 } | ForEach-Object { [string]$_.DriveLetter })
        [pscustomobject]@{
            Number = [int]$d.Number
            Model = [string]$d.FriendlyName
            Serial = ([string]$d.SerialNumber).Trim()
            Size = [int64]$d.Size
            PartitionStyle = [string]$d.PartitionStyle
            IsBoot = [bool]$d.IsBoot
            IsSystem = [bool]$d.IsSystem
            IsOffline = [bool]$d.IsOffline
            IsReadOnly = [bool]$d.IsReadOnly
            BusType = [string]$d.BusType
            HealthStatus = $(if ($pd) { [string]$pd.HealthStatus } else { 'Unknown' })
            Partitions = $parts
            Letters = $letters
        }
    }
}

function Get-VolumeUsedBytes([string]$Letter) {
    $v = Get-Volume -DriveLetter $Letter -ErrorAction SilentlyContinue
    if ($v) { return [int64]($v.Size - $v.SizeRemaining) }
    return [int64]0
}

function Test-IsElevated {
    ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

# ---------------------------------------------------------------------------
# The ONLY functions allowed to change a disk. Names start with
# Invoke-Destructive so a test can prove nothing else does, and so the
# -Execute guard around every call is auditable.
# ---------------------------------------------------------------------------
function Invoke-DestructivePrepare {
    param($Disk, [int64]$DBytes, [int64]$EBytes, [string]$DLabel, [string]$ELabel, [string]$TempD, [string]$TempE, [string]$ConfirmSerial, [bool]$Wipe)
    $n = $Disk.Number
    # Re-read the serial NOW: the number you gave must still be the disk you confirmed.
    $live = Get-Disk -Number $n
    if (([string]$live.SerialNumber).Trim() -ne $ConfirmSerial.Trim()) {
        throw "Disk $n's serial is now '$(([string]$live.SerialNumber).Trim())', not '$ConfirmSerial'. Disk numbers changed - aborting without touching anything."
    }
    if ($live.IsOffline)  { Set-Disk -Number $n -IsOffline $false }
    if ($live.IsReadOnly) { Set-Disk -Number $n -IsReadOnly $false }
    if ($live.PartitionStyle -ne 'RAW') {
        if (-not $Wipe) { throw "Disk $n is no longer blank and -Wipe was not given. Aborting." }
        Clear-Disk -Number $n -RemoveData -RemoveOEM -Confirm:$false
    }
    Initialize-Disk -Number $n -PartitionStyle GPT
    $dPart = New-Partition -DiskNumber $n -Size $DBytes -DriveLetter $TempD
    Format-Volume -Partition $dPart -FileSystem NTFS -NewFileSystemLabel $DLabel -AllocationUnitSize 4096 -Confirm:$false | Out-Null
    $ePart = New-Partition -DiskNumber $n -Size $EBytes -DriveLetter $TempE
    Format-Volume -Partition $ePart -FileSystem NTFS -NewFileSystemLabel $ELabel -AllocationUnitSize 4096 -Confirm:$false | Out-Null
    [pscustomobject]@{ DPartition = $dPart.PartitionNumber; EPartition = $ePart.PartitionNumber }
}

function Invoke-DestructiveAssignLetter {
    param([int]$DiskNumber, [int]$PartitionNumber, [string]$NewLetter)
    Set-Partition -DiskNumber $DiskNumber -PartitionNumber $PartitionNumber -NewDriveLetter $NewLetter
}

# ---------------------------------------------------------------------------
# Main (skipped when dot-sourced by the test harness)
# ---------------------------------------------------------------------------
if ($MyInvocation.InvocationName -eq '.') { return }

if (-not $StatePath) {
    $here = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Parent $MyInvocation.MyCommand.Path }
    $StatePath = Join-Path (Split-Path -Parent (Split-Path -Parent $here)) 'rescue-state\disk.json'
}

function Write-Verdicts($descs, $verdicts) {
    Write-Host ''
    Write-Host 'Every disk in this PC, judged by the same rules:' -ForegroundColor Cyan
    foreach ($d in $descs) {
        $v = $verdicts[$d.Number]
        $tag = if ($v.Eligible) { 'ELIGIBLE' } else { 'refused ' }
        $color = if ($v.Eligible) { 'Green' } else { 'DarkGray' }
        Write-Host ("  Disk {0}  {1,-26} {2,8:N0} GB  {3,-4} {4,-5} letters:{5,-8} {6}" -f $d.Number, $d.Model, ($d.Size / 1e9), $d.PartitionStyle, $d.BusType, (@($d.Letters) -join ''), $tag) -ForegroundColor $color
        foreach ($r in $v.Reasons) { Write-Host "         - $r" -ForegroundColor DarkGray }
    }
    Write-Host '  (A failing drive that Windows hides from Get-Disk, like this PC''s Hitachi, cannot be targeted at all.)' -ForegroundColor DarkGray
}

if ($Mode -eq 'Prepare') {
    $descs = @(Get-RescueDiskDescriptors)
    $verdicts = @{}
    foreach ($d in $descs) { $verdicts[$d.Number] = Test-RescueDiskEligible -Disk $d -MinGB $MinDiskGB -MaxGB $MaxDiskGB -AllowedBus $AllowedBusTypes -AllowWipe ([bool]$Wipe) }
    Write-Verdicts $descs $verdicts

    if ($DiskNumber -lt 0) {
        $elig = @($descs | Where-Object { $verdicts[$_.Number].Eligible })
        Write-Host ''
        if ($elig.Count -eq 0) { Write-Host 'No eligible disk right now - expected until the new SSD is installed. Nothing was changed.' -ForegroundColor Yellow }
        else { Write-Host "Eligible: disk $(($elig | ForEach-Object Number) -join ', '). Re-run with -DiskNumber <n> to see the plan. Nothing was changed." -ForegroundColor Yellow }
        return
    }

    $target = $descs | Where-Object { $_.Number -eq $DiskNumber }
    if (-not $target) { throw "Disk $DiskNumber is not listed by Windows. (Disks Windows hides can't be targeted.)" }
    $v = $verdicts[$target.Number]
    if (-not $v.Eligible) {
        Write-Host ''
        Write-Host "REFUSING disk ${DiskNumber}:" -ForegroundColor Red
        $v.Reasons | ForEach-Object { Write-Host "  - $_" -ForegroundColor Red }
        exit 2
    }

    $dUsed = Get-VolumeUsedBytes 'D'; $eUsed = Get-VolumeUsedBytes 'E'
    $plan = Get-RescuePartitionPlan -DiskBytes $target.Size -ReservePercent $ReservePercent -DSizeGB $DSizeGB -ESizeGB $ESizeGB
    $problems = @()
    if (-not $plan.Fits) { $problems += 'the two volumes do not fit on the disk' }
    if ($plan.DBytes -lt $dUsed * $HeadroomFactor) { $problems += ('D volume {0:N0} GB is under {1}x what old D: holds ({2:N0} GB)' -f ($plan.DBytes / 1e9), $HeadroomFactor, ($dUsed / 1e9)) }
    if ($plan.EBytes -lt $eUsed * $HeadroomFactor) { $problems += ('E volume {0:N0} GB is under {1}x what old E: holds ({2:N0} GB)' -f ($plan.EBytes / 1e9), $HeadroomFactor, ($eUsed / 1e9)) }

    Write-Host ''
    Write-Host "Plan for disk $DiskNumber  ($($target.Model), serial $($target.Serial)):" -ForegroundColor Cyan
    Write-Host "  1. Initialize as GPT$(if ($Wipe -and $target.PartitionStyle -ne 'RAW') { ' after ERASING the existing partition table' })"
    Write-Host ('  2. {0}:  "{1}"  NTFS  {2,8:N0} GB   (old D: holds {3:N0} GB -> {4:N2}x)' -f $TempDLetter.ToUpper(), $DLabel, ($plan.DBytes / 1e9), ($dUsed / 1e9), $(if ($dUsed) { $plan.DBytes / $dUsed } else { 0 }))
    Write-Host ('  3. {0}:  "{1}"  NTFS  {2,8:N0} GB   (old E: holds {3:N0} GB -> {4:N2}x)' -f $TempELetter.ToUpper(), $ELabel, ($plan.EBytes / 1e9), ($eUsed / 1e9), $(if ($eUsed) { $plan.EBytes / $eUsed } else { 0 }))
    Write-Host ('  4. Leave ~{0:N0} GB ({1}%) unallocated as SSD spare area' -f ($plan.ReserveBytes / 1e9), $ReservePercent)
    Write-Host '     (sizes are decimal GB, as drives are sold; Windows Explorer shows smaller binary "GB")' -ForegroundColor DarkGray
    $v.Warnings | ForEach-Object { Write-Host "  ! $_" -ForegroundColor Yellow }
    $problems | ForEach-Object { Write-Host "  X $_" -ForegroundColor Red }

    if ($problems.Count -gt 0) { Write-Host 'Fix the above (-DSizeGB / -ESizeGB / -ReservePercent) and re-run.' -ForegroundColor Red; exit 2 }

    if (-not $Execute) {
        Write-Host ''
        Write-Host 'DRY RUN - nothing was changed. To do it, from an ELEVATED PowerShell:' -ForegroundColor Yellow
        Write-Host "  .\Initialize-RescueDisk.ps1 -DiskNumber $DiskNumber -ConfirmSerial $($target.Serial) -Execute" -ForegroundColor Yellow
        return
    }

    if (-not (Test-IsElevated)) { throw 'Execute needs an elevated (Run as administrator) PowerShell.' }
    if ([string]::IsNullOrWhiteSpace($ConfirmSerial) -or $ConfirmSerial.Trim() -ne $target.Serial) {
        throw "-ConfirmSerial must be exactly the disk's serial number ($($target.Serial)). Nothing was changed."
    }
    foreach ($l in @($TempDLetter, $TempELetter)) {
        if (Get-Volume -DriveLetter $l -ErrorAction SilentlyContinue) { throw "Drive letter ${l}: is already in use. Pick another with -TempDLetter / -TempELetter." }
    }
    if ($TempDLetter -eq $TempELetter) { throw 'Temporary letters must differ.' }

    Write-Host ''
    Write-Host "Preparing disk $DiskNumber ($($target.Serial))..." -ForegroundColor Cyan
    $res = Invoke-DestructivePrepare -Disk $target -DBytes $plan.DBytes -EBytes $plan.EBytes -DLabel $DLabel -ELabel $ELabel -TempD $TempDLetter.ToUpper() -TempE $TempELetter.ToUpper() -ConfirmSerial $ConfirmSerial -Wipe ([bool]$Wipe)

    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $StatePath) | Out-Null
    $state = [ordered]@{
        Serial = $target.Serial; Model = $target.Model; DiskNumber = $DiskNumber
        DPartition = $res.DPartition; EPartition = $res.EPartition
        DLabel = $DLabel; ELabel = $ELabel
        TempDLetter = $TempDLetter.ToUpper(); TempELetter = $TempELetter.ToUpper()
        DBytes = $plan.DBytes; EBytes = $plan.EBytes
        CreatedUtc = (Get-Date).ToUniversalTime().ToString('o')
    }
    [System.IO.File]::WriteAllText($StatePath, ($state | ConvertTo-Json), (New-Object System.Text.UTF8Encoding($false)))

    Write-Host 'Verifying...' -ForegroundColor Cyan
    foreach ($pair in @(@($TempDLetter, $DLabel), @($TempELetter, $ELabel))) {
        $vol = Get-Volume -DriveLetter $pair[0]
        $ok = ($vol.FileSystem -eq 'NTFS' -and $vol.FileSystemLabel -eq $pair[1])
        Write-Host ("  {0}:  {1}  {2}  {3:N0} GB  {4}" -f $pair[0].ToUpper(), $vol.FileSystemLabel, $vol.FileSystem, ($vol.Size / 1e9), $(if ($ok) { 'OK' } else { 'MISMATCH' })) -ForegroundColor $(if ($ok) { 'Green' } else { 'Red' })
        if (-not $ok) { throw "Volume $($pair[0]): did not come out as NTFS/$($pair[1])" }
    }
    Write-Host "Done. State saved to $StatePath. Next: build the rescue plan." -ForegroundColor Green
}
else {
    # ----- Finalize: temp letters -> D: and E: -----
    if (-not (Test-Path $StatePath)) { throw "No $StatePath - nothing to finalize (was Prepare run on this PC?)." }
    $st = Get-Content $StatePath -Raw | ConvertFrom-Json
    $disk = Get-Disk | Where-Object { ([string]$_.SerialNumber).Trim() -eq $st.Serial }
    if (-not $disk) { throw "The new SSD (serial $($st.Serial)) is not visible. Is it connected?" }

    $targets = @(@{ Part = $st.DPartition; Letter = 'D'; Label = $st.DLabel }, @{ Part = $st.EPartition; Letter = 'E'; Label = $st.ELabel })
    Write-Host "Finalize plan for disk $($disk.Number) (serial $($st.Serial)):" -ForegroundColor Cyan
    $blockers = @()
    foreach ($t in $targets) {
        $p = Get-Partition -DiskNumber $disk.Number -PartitionNumber $t.Part -ErrorAction SilentlyContinue
        if (-not $p) { $blockers += "partition $($t.Part) is missing"; continue }
        $current = [string]$p.DriveLetter
        $holder = Get-Partition -DriveLetter $t.Letter -ErrorAction SilentlyContinue
        if ($holder -and $holder.DiskNumber -ne $disk.Number) { $blockers += "$($t.Letter): is still held by disk $($holder.DiskNumber) - power down and remove the old drive first" }
        Write-Host ("  partition {0}  ({1})  {2}: -> {3}:" -f $t.Part, $t.Label, $current, $t.Letter)
    }
    $blockers | ForEach-Object { Write-Host "  X $_" -ForegroundColor Red }
    if ($blockers.Count -gt 0) { exit 2 }
    if (-not $Execute) { Write-Host 'DRY RUN - nothing was changed. Add -Execute (elevated) to apply.' -ForegroundColor Yellow; return }
    if (-not (Test-IsElevated)) { throw 'Execute needs an elevated (Run as administrator) PowerShell.' }
    foreach ($t in $targets) {
        $p = Get-Partition -DiskNumber $disk.Number -PartitionNumber $t.Part
        if ([string]$p.DriveLetter -ne $t.Letter) { Invoke-DestructiveAssignLetter -DiskNumber $disk.Number -PartitionNumber $t.Part -NewLetter $t.Letter }
        $vol = Get-Volume -DriveLetter $t.Letter
        Write-Host ("  {0}:  {1}  {2:N0} GB  OK" -f $t.Letter, $vol.FileSystemLabel, ($vol.Size / 1e9)) -ForegroundColor Green
    }
    Write-Host 'Done.' -ForegroundColor Green
}
