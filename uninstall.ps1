<#
uninstall.ps1 - removes what install.ps1 set up for the current user (no admin needed).

  - Installed apps entry (HKCU)
  - Start Menu, Desktop and taskbar shortcuts that point to this app
  - this folder from the user PATH
  - the built launcher (QemuManager.exe) and qemu.ico
  - per-user data in %LOCALAPPDATA%\QemuManager: the remote-viewer copy made for USB passthrough (viewer\)
    and the GUI's cached native helper (qvm-native-*.dll)
  - closes the manager window if open; refuses while VMs are running (use -Force to power them off)

Kept: your VMs and their folders, settings.json, the source files in this folder, QEMU itself
(and its PATH entry, since other tools may use it). Delete this folder yourself to remove the rest.

Usage: powershell -ExecutionPolicy Bypass -File .\uninstall.ps1 [-Quiet] [-Force]
  -Quiet  no prompts (used by Settings / winget "quiet uninstall")
  -Force  power off running VMs instead of stopping
#>
param([switch]$Quiet, [switch]$Force)
$ErrorActionPreference = 'Stop'
$root = $PSScriptRoot
$exe = Join-Path $root 'QemuManager.exe'

function Done([int]$code) { if (-not $Quiet) { Read-Host 'Press Enter to close' | Out-Null }; exit $code }

Write-Host 'Uninstalling QEMU VM Manager...' -ForegroundColor Cyan

# 1. running VMs: their supervisors are hidden powershell processes running "qvm.ps1 run <name>"
$escRoot = [regex]::Escape($root)
$procs = @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe' OR Name='pwsh.exe'" |
    Where-Object { $_.CommandLine -match $escRoot -and $_.ProcessId -ne $PID })
$supervisors = @($procs | Where-Object { $_.CommandLine -match 'qvm\.ps1"?\s+run\s' })
if ($supervisors.Count) {
    $names = ($supervisors | ForEach-Object { if ($_.CommandLine -match 'run\s+"?([^"\s]+)') { $matches[1] } }) -join ', '
    if (-not $Force) {
        Write-Host "These VMs are running: $names. Shut them down first, or run uninstall.ps1 -Force to power them off." -ForegroundColor Yellow
        Done 1
    }
    Write-Host "Powering off running VMs: $names"
    foreach ($s in $supervisors) {
        Get-CimInstance Win32_Process -Filter "ParentProcessId=$($s.ProcessId)" | ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
        Stop-Process -Id $s.ProcessId -Force -ErrorAction SilentlyContinue
    }
}

# 2. close the manager window (GUI)
$procs | Where-Object { $_.CommandLine -match 'QemuManager\.ps1' } | ForEach-Object {
    Write-Host 'Closing QEMU VM Manager window.'
    Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue
}
Start-Sleep -Milliseconds 500

# 3. Installed apps entry
$key = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\QemuManagerGUI'
if (Test-Path $key) { Remove-Item $key -Recurse -Force; Write-Host 'Removed from Installed apps.' }

# 4. shortcuts pointing at this app (Start Menu, Desktop, taskbar pins)
$ws = New-Object -ComObject WScript.Shell
$places = @(
    [Environment]::GetFolderPath('Programs'),
    [Environment]::GetFolderPath('Desktop'),
    (Join-Path $env:APPDATA 'Microsoft\Internet Explorer\Quick Launch\User Pinned\TaskBar')
) | Where-Object { $_ -and (Test-Path $_) }
foreach ($place in $places) {
    foreach ($lnk in Get-ChildItem $place -Filter *.lnk -Recurse -ErrorAction SilentlyContinue) {
        $target = try { $ws.CreateShortcut($lnk.FullName).TargetPath } catch { '' }
        if ($lnk.Name -eq 'QEMU VM Manager.lnk' -or ($target -and $target.StartsWith($root, [StringComparison]::OrdinalIgnoreCase))) {
            Remove-Item $lnk.FullName -Force
            Write-Host "Removed shortcut $($lnk.FullName)"
        }
    }
}

# 5. user PATH (only this folder; QEMU's entry is left alone)
$p = [Environment]::GetEnvironmentVariable('Path', 'User')
$parts = @($p -split ';' | Where-Object { $_ })
$kept = @($parts | Where-Object { $_.TrimEnd('\') -ne $root.TrimEnd('\') })
if ($kept.Count -ne $parts.Count) {
    [Environment]::SetEnvironmentVariable('Path', ($kept -join ';'), 'User')
    Write-Host 'Removed this folder from the user PATH.'
}

# 6. generated files
foreach ($f in $exe, (Join-Path $root 'qemu.ico')) {
    if (Test-Path $f) { Remove-Item $f -Force -ErrorAction SilentlyContinue; if (-not (Test-Path $f)) { Write-Host "Deleted $f" } }
}
# per-user data: the remote-viewer copy made for USB passthrough and the GUI's native helper DLL (both rebuilt automatically when needed)
$data = Join-Path $env:LOCALAPPDATA 'QemuManager'
$viewerCopy = Join-Path $data 'viewer'
if (Test-Path $viewerCopy) { Remove-Item $viewerCopy -Recurse -Force -ErrorAction SilentlyContinue; Write-Host "Deleted $viewerCopy" }
Get-ChildItem $data -Filter 'qvm-native-*.dll' -ErrorAction SilentlyContinue | ForEach-Object {
    Remove-Item $_.FullName -Force -ErrorAction SilentlyContinue   # fails only while the GUI has it loaded (closed above)
    if (-not (Test-Path $_.FullName)) { Write-Host "Deleted $($_.FullName)" }
}
if ((Test-Path $data) -and -not (Get-ChildItem $data -Force)) { Remove-Item $data -Force }

Write-Host ''
Write-Host 'QEMU VM Manager is uninstalled.' -ForegroundColor Green
Write-Host "Kept: your VMs, settings.json and the files in $root (delete that folder to remove them). QEMU backend is still installed."
Done 0
