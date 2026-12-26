# cmigrate.ps1 - move a data folder to another drive and leave a junction behind
#
# Usage:
#   powershell -NoProfile -ExecutionPolicy Bypass -File cmigrate.ps1 -Path "$env:USERPROFILE\AppData\Local\SomeApp" -TargetRoot "D:\AppData"
#   powershell -NoProfile -ExecutionPolicy Bypass -File cmigrate.ps1 -Path "C:\...\SomeApp" -Name "SomeApp"
#   (if -TargetRoot is omitted, the non-system fixed drive with the most free space is picked: <drive>:\AppData)
#   ... -DryRun     only copy + verify, do not delete the source
#
# What it does:
#   1. copy source -> <TargetRoot>\<Name>  (robocopy /E)
#   2. verify file count AND byte count against the REAL target path
#   3. try to rename the whole source folder into %TEMP% (instant, same volume), then delete there fast
#      if the rename is refused (a file inside is open), harvest subfolders level by level into %TEMP%
#   4. create a junction at the original path and verify it reads back the full file count
#
# Safety:
#   - never deletes anything unless step 2 passed
#   - refuses to touch a path that is already a junction
#   - refuses to move onto the SAME drive as the source (that would free 0 bytes)
#   - deletes inside %TEMP% only (fast path; non-Temp deletion is throttled by real-time AV scanning)
#   - if any file stays locked it stops BEFORE creating the junction, so you never get a half-moved folder
#
# ASCII only on purpose: PowerShell 5.1 misparses UTF-8 (no BOM) files containing non-ASCII chars.

param(
    [Parameter(Mandatory = $true)][string]$Path,
    [string]$TargetRoot = '',
    [string]$Name = '',
    [switch]$DryRun,
    [string]$LogFile = ''
)

$ErrorActionPreference = 'SilentlyContinue'
$RP = [System.IO.FileAttributes]::ReparsePoint
$src = (Resolve-Path -LiteralPath $Path -ErrorAction SilentlyContinue).Path
if (-not $src) { Write-Host "ERROR: source not found: $Path"; exit 1 }

$srcRoot = [System.IO.Path]::GetPathRoot($src)
if (-not $TargetRoot) {
    $best = Get-PSDrive -PSProvider FileSystem |
        Where-Object { $_.Root -and ($_.Root -ne $srcRoot) -and $_.Used -ne $null } |
        Sort-Object Free -Descending | Select-Object -First 1
    if (-not $best) {
        Write-Host "ERROR: no second drive found. Pass -TargetRoot explicitly (must not be on $srcRoot)."
        exit 1
    }
    $TargetRoot = Join-Path $best.Root 'AppData'
    Write-Host "TargetRoot not specified -> auto-selected: $TargetRoot"
}
$TargetRoot = $TargetRoot.TrimEnd('\')
if ([System.IO.Path]::GetPathRoot($TargetRoot) -eq $srcRoot) {
    Write-Host "ERROR: TargetRoot ($TargetRoot) is on the same drive as source ($srcRoot). Moving within one drive frees nothing."
    exit 1
}
if (-not $Name) { $Name = Split-Path $src -Leaf }
$dst = Join-Path $TargetRoot $Name

# Staging MUST sit on the same volume as the source: Directory.Move is only instant within one volume.
# %TEMP% is ideal (AV filters whitelist it) but it is often redirected to another drive - so probe first.
function Test-Writable([string]$p) {
    try {
        New-Item -ItemType Directory -Path $p -Force -ErrorAction Stop | Out-Null
        $probe = Join-Path $p ('_w' + [Guid]::NewGuid().ToString('N').Substring(0, 8))
        [System.IO.File]::WriteAllText($probe, 'x')
        [System.IO.File]::Delete($probe)
        return $true
    } catch { return $false }
}

$srcQual = [System.IO.Path]::GetPathRoot($src)
$cands = @()
if ($env:LOCALAPPDATA) { $cands += (Join-Path $env:LOCALAPPDATA 'Temp') }
$cands += (Join-Path $srcQual 'Windows\Temp')
$cands += (Join-Path $srcQual '__migrate_stage')

$stageRoot = ''
foreach ($c in $cands) {
    if ([System.IO.Path]::GetPathRoot($c) -ne $srcQual) { continue }
    if (Test-Writable $c) { $stageRoot = $c; break }
}
if (-not $stageRoot) { $stageRoot = Join-Path $srcQual '__migrate_stage'; New-Item -ItemType Directory -Path $stageRoot -Force | Out-Null }
$stage = Join-Path $stageRoot ('_migrate_' + $Name)

if (-not $LogFile) { $LogFile = Join-Path $PSScriptRoot ("migrate_" + $Name + ".log") }
function Log($t) { Add-Content -LiteralPath $LogFile -Value $t -Encoding UTF8; Write-Host $t }

function Get-Sz {
    param([string]$P)
    $files = [int64]0; $bytes = [int64]0
    $stack = New-Object System.Collections.Generic.Stack[string]
    $stack.Push($P)
    while ($stack.Count -gt 0) {
        $d = $stack.Pop()
        try { foreach ($s in [System.IO.Directory]::GetDirectories($d)) {
                try { if (([System.IO.File]::GetAttributes($s) -band $RP) -eq 0) { $stack.Push($s) } } catch {}
              } } catch {}
        try { foreach ($f in [System.IO.Directory]::GetFiles($d)) {
                try { $files++; $bytes += (New-Object System.IO.FileInfo $f).Length } catch {}
              } } catch {}
    }
    [pscustomobject]@{ MB = [math]::Round($bytes / 1MB, 1); Files = $files; Bytes = $bytes }
}

Log "=== CMIGRATE $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') ==="
Log "  source : $src"
Log "  target : $dst"
Log "  stage  : $stage"

# ---------- guards ----------
if ((Get-Item -LiteralPath $src -Force).Attributes -band $RP) {
    Log "  [SKIP] source is already a junction/symlink. Nothing to do."
    exit 0
}
if (-not $DryRun -and $src.StartsWith($TargetRoot, 'OrdinalIgnoreCase')) {
    Log "  [ABORT] source is already inside the target root."
    exit 1
}

$s0 = Get-Sz $src
Log ("  source size: {0:N1} MB / {1} files" -f $s0.MB, $s0.Files)
if ($s0.Files -eq 0) { Log "  [ABORT] source has no files"; exit 1 }

# ---------- 1. copy ----------
Log "  [1/4] copying ..."
New-Item -ItemType Directory -Path $dst -Force | Out-Null
$t0 = Get-Date
robocopy $src $dst /E /COPY:DAT /R:2 /W:1 /MT:32 /NFL /NDL /NJH /NJS /NP | Out-Null
$rc = $LASTEXITCODE
Log ("        robocopy rc=$rc  ({0}s)" -f [math]::Round(((Get-Date) - $t0).TotalSeconds, 1))
if ($rc -ge 8) { Log "  [ABORT] robocopy failed. Source kept."; exit 1 }

# ---------- 2. verify against REAL target path ----------
$d0 = Get-Sz $dst
Log ("  [2/4] target: {0:N1} MB / {1} files" -f $d0.MB, $d0.Files)
if ($d0.Files -lt $s0.Files -or $d0.Bytes -lt ($s0.Bytes * 0.999)) {
    Log "  [ABORT] target copy incomplete. Source kept."
    exit 1
}
Log "        verify OK"
if ($DryRun) { Log "  [DryRun] stopping before delete."; Log "=== done ==="; exit 0 }

# ---------- 3. clear the source ----------
$deleted = $false

# 3a. whole-folder rename into %TEMP% (instant, same volume)
New-Item -ItemType Directory -Path $stage -Force | Out-Null
$holder = Join-Path $stage 'whole'
try {
    [System.IO.Directory]::Move($src, $holder)
    Log "  [3/4] renamed whole folder into TEMP"
    [System.IO.Directory]::Delete($holder, $true)
    $deleted = $true
} catch {
    $msg = $_.Exception.Message
    Log ("  [3/4] whole-folder rename refused: " + $msg)
    if ($msg -match 'same root|same volume|between volumes') {
        Log "        -> staging dir is on another volume (should not happen); harvesting instead"
    } else {
        Log "        -> a file inside is open by another process; harvesting subfolders instead"
    }
}

# 3b. harvest: try to move each subfolder into %TEMP%; if refused, descend into it
if (-not $deleted) {
    $uid = 0
    $queue = New-Object System.Collections.Generic.Queue[string]
    $queue.Enqueue($src)
    $movedDirs = 0; $movedFiles = 0
    while ($queue.Count -gt 0) {
        $cur = $queue.Dequeue()
        foreach ($c in (Get-ChildItem -LiteralPath $cur -Force -Directory -ErrorAction SilentlyContinue)) {
            if (($c.Attributes -band $RP) -ne 0) { continue }
            $uid++; $t = Join-Path $stage ('d' + $uid)
            try { [System.IO.Directory]::Move($c.FullName, $t); $movedDirs++ } catch { $queue.Enqueue($c.FullName) }
        }
        foreach ($f in (Get-ChildItem -LiteralPath $cur -Force -File -ErrorAction SilentlyContinue)) {
            $uid++; $t = Join-Path $stage ('f' + $uid)
            try { [System.IO.File]::Move($f.FullName, $t); $movedFiles++ } catch {}
        }
    }
    Log ("        harvested dirs=$movedDirs files=$movedFiles")
    if (Test-Path -LiteralPath $stage) { [System.IO.Directory]::Delete($stage, $true) }
}

# 3c. residue check
$left = Get-Sz $src
Log ("  [3/4] source now: {0:N1} MB / {1} files" -f $left.MB, $left.Files)
if ($left.Files -gt 0) {
    Log "  [STOP] some files are still locked. Junction NOT created (your data is safe on target)."
    Log "         Run handle-finder.ps1 -Path ""$src"" to see which process holds them,"
    Log "         close/kill it, then run this script again (it resumes: copy already verified)."
    foreach ($f in (Get-ChildItem -LiteralPath $src -Recurse -File -Force -ErrorAction SilentlyContinue | Select-Object -First 20)) {
        Log ("           " + $f.FullName.Substring($src.Length))
    }
    Log "=== done (incomplete) ==="
    exit 2
}

# ---------- 4. junction ----------
if (Test-Path -LiteralPath $src) { cmd /c rd /s /q "$src" | Out-Null }
if (Test-Path -LiteralPath $src) { Log "  [ABORT] cannot remove empty source folder"; exit 1 }

New-Item -ItemType Junction -Path $src -Target $dst | Out-Null
$link = Get-Item -LiteralPath $src -Force
$ls = Get-Sz $src
Log ("  [4/4] junction: {0} -> {1}" -f $link.LinkType, ($link.Target -join ','))
Log ("        readback: {0:N1} MB / {1} files (target {2})" -f $ls.MB, $ls.Files, $d0.Files)
if ($link.LinkType -eq 'Junction' -and $ls.Files -eq $d0.Files) {
    Log "  RESULT: OK"
} else {
    Log "  RESULT: CHECK FAILED - inspect manually"
    exit 3
}
$srcDrive = (Get-PSDrive -Name $srcRoot.Substring(0,1))
Log ("  {0} free = {1:N2} GB" -f $srcRoot, ($srcDrive.Free / 1GB))
Log "  (Tip: if target folder disappeared but disk free barely grew, check the Recycle Bin - some environments route deletes there.)"
Log "=== done ==="
