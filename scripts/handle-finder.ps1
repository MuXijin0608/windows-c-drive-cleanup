# handle-finder.ps1
# Find which processes hold open handles on files under a directory.
# Usage: powershell -NoProfile -ExecutionPolicy Bypass -File handle-finder.ps1 -Path "C:\path\to\dir"
# ASCII only on purpose: PS 5.1 misparses UTF-8 (no BOM) .ps1 files with non-ASCII chars.
param(
    [string]$Path = '',
    [int]$MaxFiles = 2000
)
$ErrorActionPreference = 'SilentlyContinue'

if (-not $Path -or -not (Test-Path -LiteralPath $Path)) {
    Write-Host "usage: handle-finder.ps1 -Path <directory> [-MaxFiles N]"
    exit 1
}

$code = @'
using System;
using System.Runtime.InteropServices;
public static class RmFinder {
  [StructLayout(LayoutKind.Sequential)]
  public struct RM_UNIQUE_PROCESS { public int dwProcessId; public System.Runtime.InteropServices.ComTypes.FILETIME ProcessStartTime; }
  [StructLayout(LayoutKind.Sequential, CharSet=CharSet.Unicode)]
  public struct RM_PROCESS_INFO {
    public RM_UNIQUE_PROCESS Process;
    [MarshalAs(UnmanagedType.ByValTStr, SizeConst=256)] public string strAppName;
    [MarshalAs(UnmanagedType.ByValTStr, SizeConst=64)] public string strServiceShortName;
    public int ApplicationType; public uint AppStatus; public uint TSSessionId;
    [MarshalAs(UnmanagedType.Bool)] public bool bRestartable;
  }
  [DllImport("rstrtmgr.dll", CharSet=CharSet.Unicode)]
  public static extern int RmStartSession(out uint pSessionHandle, int dwSessionFlags, string strSessionKey);
  [DllImport("rstrtmgr.dll")]
  public static extern int RmEndSession(uint pSessionHandle);
  [DllImport("rstrtmgr.dll", CharSet=CharSet.Unicode)]
  public static extern int RmRegisterResources(uint pSessionHandle, uint nFiles, string[] rgsFilenames,
      uint nApplications, RM_UNIQUE_PROCESS[] rgApplications, uint nServices, string[] rgsServiceNames);
  [DllImport("rstrtmgr.dll")]
  public static extern int RmGetList(uint dwSessionHandle, out uint pnProcInfoNeeded, ref uint pnProcInfo,
      [In, Out] RM_PROCESS_INFO[] rgAffectedApps, ref uint lpdwRebootReasons);
}
'@
Add-Type -TypeDefinition $code -Language CSharp | Out-Null

$files = @(Get-ChildItem -LiteralPath $Path -Recurse -File -Force -ErrorAction SilentlyContinue |
           Select-Object -First $MaxFiles | ForEach-Object { $_.FullName })

Write-Host ("scanning {0} files under {1}" -f $files.Count, $Path)
if ($files.Count -eq 0) { exit 0 }

$key = [Guid]::NewGuid().ToString()
$h = [uint32]0
if ([RmFinder]::RmStartSession([ref]$h, 0, $key) -ne 0) { Write-Host "RmStartSession failed"; exit 1 }

# Register in chunks: Restart Manager can reject very large arrays.
$chunk = 250
$holders = @{}
for ($i = 0; $i -lt $files.Count; $i += $chunk) {
    $slice = $files[$i..([Math]::Min($i + $chunk - 1, $files.Count - 1))]
    [RmFinder]::RmRegisterResources($h, [uint32]$slice.Count, $slice, 0, $null, 0, $null) | Out-Null
}

$need = [uint32]0; $count = [uint32]0; $reason = [uint32]0
$rc = [RmFinder]::RmGetList($h, [ref]$need, [ref]$count, $null, [ref]$reason)
if ($need -gt 0) {
    $arr = New-Object 'RmFinder+RM_PROCESS_INFO[]' $need
    $count = $need
    [RmFinder]::RmGetList($h, [ref]$need, [ref]$count, $arr, [ref]$reason) | Out-Null
    for ($j = 0; $j -lt $count; $j++) {
        $p = $arr[$j]
        if (-not $holders.ContainsKey($p.Process.dwProcessId)) {
            $holders[$p.Process.dwProcessId] = $p.strAppName
        }
    }
}
[RmFinder]::RmEndSession($h) | Out-Null

if ($holders.Count -eq 0) {
    Write-Host "no holders found (files may be unlocked, or handles exist on files beyond -MaxFiles)"
} else {
    Write-Host "HOLDERS:"
    foreach ($k in $holders.Keys) {
        $pr = Get-Process -Id $k -ErrorAction SilentlyContinue
        $nm = if ($pr) { $pr.ProcessName } else { $holders[$k] }
        $pp = if ($pr) { $pr.Path } else { '' }
        Write-Host ("  pid={0,-7} name={1,-28} path={2}" -f $k, $nm, $pp)
    }
    Write-Host "tip: Stop-Process -Id <pid> -Force to release the lock"
}
