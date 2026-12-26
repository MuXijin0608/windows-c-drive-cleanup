# cscan.ps1 - read-only C: drive space scanner
# Usage:
#   powershell -NoProfile -ExecutionPolicy Bypass -File cscan.ps1
#   powershell -NoProfile -ExecutionPolicy Bypass -File cscan.ps1 -TopN 20 -OutFile C:\scan.txt
# It only READS. Nothing is deleted or moved.
# ASCII only on purpose: PowerShell 5.1 misparses UTF-8 (no BOM) files that contain non-ASCII chars.

param(
    [int]$TopN = 15,
    [string]$OutFile = '',
    [switch]$SkipWindows
)

$ErrorActionPreference = 'SilentlyContinue'
$RP = [System.IO.FileAttributes]::ReparsePoint
$lines = New-Object System.Collections.ArrayList

function W($t) {
    [void]$lines.Add($t)
    Write-Host $t
}

# Fast recursive size that skips reparse points (junctions/symlinks) so nothing is double counted.
function Get-Sz {
    param([string]$Path)
    $files = [int64]0
    $bytes = [int64]0
    $stack = New-Object System.Collections.Generic.Stack[string]
    $stack.Push($Path)
    while ($stack.Count -gt 0) {
        $d = $stack.Pop()
        try {
            foreach ($s in [System.IO.Directory]::GetDirectories($d)) {
                try { if (([System.IO.File]::GetAttributes($s) -band $RP) -eq 0) { $stack.Push($s) } } catch {}
            }
        } catch {}
        try {
            foreach ($f in [System.IO.Directory]::GetFiles($d)) {
                try { $files++; $bytes += (New-Object System.IO.FileInfo $f).Length } catch {}
            }
        } catch {}
    }
    [pscustomobject]@{ MB = [math]::Round($bytes / 1MB, 1); Files = $files; Bytes = $bytes }
}

function Show-Children {
    param([string]$Root, [string]$Title)
    if (-not (Test-Path -LiteralPath $Root)) { return }
    W ""
    W "### $Title"
    $rows = @()
    foreach ($d in (Get-ChildItem -LiteralPath $Root -Force -Directory -ErrorAction SilentlyContinue)) {
        if (($d.Attributes -band $RP) -ne 0) {
            $rows += [pscustomobject]@{ Name = $d.Name; MB = -1; Files = 0; Lw = ''; Tgt = ($d.Target -join ',') }
            continue
        }
        $s = Get-Sz $d.FullName
        $rows += [pscustomobject]@{ Name = $d.Name; MB = $s.MB; Files = $s.Files; Lw = $d.LastWriteTime.ToString('yyyy-MM-dd'); Tgt = '' }
    }
    $shown = 0
    foreach ($r in ($rows | Sort-Object MB -Descending)) {
        if ($r.MB -lt 0) {
            W ("  {0,-40} [JUNCTION] -> {1}" -f $r.Name, $r.Tgt)
            continue
        }
        if ($r.MB -lt 5) { continue }
        $shown++
        if ($shown -gt $TopN) { continue }
        W ("  {0,-40} {1,9:N1} MB {2,7} files  last={3}" -f $r.Name, $r.MB, $r.Files, $r.Lw)
    }
    $tot = ($rows | Where-Object { $_.MB -gt 0 } | Measure-Object MB -Sum).Sum
    W ("  --- subtotal {0:N1} MB ({1:N2} GB) ---" -f $tot, ($tot / 1024))
}

W "=== CSCAN $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')  user=$env:USERNAME ==="

# ---------- 1. drives ----------
W ""
W "### 1. DRIVES"
Get-PSDrive -PSProvider FileSystem | Where-Object { $_.Used -ne $null } | ForEach-Object {
    $total = $_.Used + $_.Free
    $pct = if ($total -gt 0) { [math]::Round($_.Free / $total * 100, 1) } else { 0 }
    $flag = if ($_.Name -eq 'C' -and $pct -lt 15) { '  <== LOW' } else { '' }
    W ("  {0}: used={1,7:N2} GB  free={2,7:N2} GB  ({3}%){4}" -f $_.Name, ($_.Used/1GB), ($_.Free/1GB), $pct, $flag)
}

# ---------- 2. C: top level ----------
W ""
W "### 2. C: TOP LEVEL"
$rows = @()
foreach ($d in (Get-ChildItem 'C:\' -Force -Directory -ErrorAction SilentlyContinue)) {
    if (($d.Attributes -band $RP) -ne 0) {
        $rows += [pscustomobject]@{ Name = $d.Name; MB = -1; Files = 0 }
        continue
    }
    if ($SkipWindows -and $d.Name -eq 'Windows') { continue }
    $s = Get-Sz $d.FullName
    $rows += [pscustomobject]@{ Name = $d.Name; MB = $s.MB; Files = $s.Files }
}
foreach ($r in ($rows | Sort-Object MB -Descending)) {
    if ($r.MB -lt 0) { W ("  {0,-32} [REPARSE]" -f $r.Name) }
    elseif ($r.MB -ge 5) { W ("  {0,-32} {1,9:N1} MB {2,7} files" -f $r.Name, $r.MB, $r.Files) }
}
$tot = ($rows | Where-Object { $_.MB -gt 0 } | Measure-Object MB -Sum).Sum
W ("  --- subtotal {0:N2} GB ---" -f ($tot / 1024))

# ---------- 3. user profile ----------
$U = $env:USERPROFILE
Show-Children "$U\AppData\Local"   "3. AppData\Local"
Show-Children "$U\AppData\Roaming" "4. AppData\Roaming"
Show-Children "$U"                 "5. User profile root"

# ---------- 4. program dirs ----------
Show-Children 'C:\Program Files'      "6. Program Files"
Show-Children 'C:\Program Files (x86)' "7. Program Files (x86)"
Show-Children 'C:\ProgramData'        "8. ProgramData"

# ---------- 5. known cleanup candidates ----------
W ""
W "### 9. CLEANUP CANDIDATES (check the Kind column BEFORE deleting; read SKILL.md rules)"
$cands = @()
foreach ($d in (Get-ChildItem "$U\AppData\Local" -Force -Directory -ErrorAction SilentlyContinue)) {
    if ($d.Name -match '-updater$|^app_shell_cache|Updater$') {
        if (($d.Attributes -band $RP) -eq 0) {
            $s = Get-Sz $d.FullName
            if ($s.MB -ge 10) { $cands += [pscustomobject]@{ Path = $d.FullName; MB = $s.MB; Kind = 'downloaded installer / updater cache' } }
        }
    }
}
foreach ($p in @("$U\AppData\Local\Temp", 'C:\Windows\Temp', 'C:\Windows\SoftwareDistribution\Download',
                 'C:\$WINDOWS.~BT', 'C:\$WINDOWS.~WS', 'C:\Windows\Installer', 'C:\Windows\WinSxS')) {
    if (Test-Path -LiteralPath $p) {
        $s = Get-Sz $p
        $kind = switch -Regex ($p) {
            'SoftwareDistribution' { 'Windows Update download cache' }
            'WINDOWS'              { 'upgrade leftovers (needs admin)' }
            'Installer'            { 'MSI cache (do NOT delete blindly)' }
            'WinSxS'               { 'component store (use DISM, do NOT delete)' }
            default                { 'temp files' }
        }
        $cands += [pscustomobject]@{ Path = $p; MB = $s.MB; Kind = $kind }
    }
}
if (Test-Path 'C:\$Recycle.Bin') {
    $s = Get-Sz 'C:\$Recycle.Bin'
    $cands += [pscustomobject]@{ Path = 'C:\$Recycle.Bin'; MB = $s.MB; Kind = 'recycle bin' }
}
foreach ($c in ($cands | Sort-Object MB -Descending)) {
    if ($c.MB -lt 10) { continue }
    W ("  {0,9:N1} MB  {1,-30} {2}" -f $c.MB, $c.Kind, $c.Path)
}

# ---------- 6. junctions ----------
W ""
W "### 10. EXISTING JUNCTIONS (already relocated - do not touch content)"
$found = $false
foreach ($base in @($U, "$U\AppData\Local", "$U\AppData\Roaming")) {
    foreach ($x in (Get-ChildItem $base -Force -Directory -ErrorAction SilentlyContinue)) {
        if (($x.Attributes -band $RP) -ne 0 -and $x.LinkType -eq 'Junction') {
            $found = $true
            W ("  {0}  ->  {1}" -f $x.FullName, ($x.Target -join ','))
        }
    }
}
if (-not $found) { W "  (none)" }

# ---------- 7. windows update state ----------
W ""
W "### 11. WINDOWS UPDATE STATE"
W ("  WU RebootRequired  = " + (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired'))
W ("  CBS RebootPending  = " + (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending'))
W ("  WinSxS\pending.xml = " + (Test-Path 'C:\Windows\WinSxS\pending.xml'))
$dl = Get-Sz 'C:\Windows\SoftwareDistribution\Download'
if ($dl.MB -gt 300 -and -not (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired')) {
    W "  NOTE: large download cache with no reboot pending -> update is downloaded but not applied."
    W "        Deleting it is safe but Windows will download it again next time."
}

W ""
W "=== SCAN DONE ==="
if ($OutFile) { $lines | Set-Content -LiteralPath $OutFile -Encoding UTF8; Write-Host "saved to $OutFile" }
