<#
install.ps1 - sets up QEMU VM Manager from a clone of this repository.

  - builds QemuManager.exe (tiny launcher that starts QemuManager.ps1 without a console window)
  - extracts the QEMU icon to qemu.ico
  - adds this folder to the user PATH (for the `qvm` command)
  - creates Start Menu and Desktop shortcuts
  - registers the app in Settings > Apps > Installed apps (per user, no admin), with uninstall.ps1 as uninstaller

Run from the repo folder:  powershell -ExecutionPolicy Bypass -File .\install.ps1 [-NoShortcuts] [-NoPath] [-NoRegister]
Requires QEMU for Windows installed in C:\Program Files\qemu (e.g. `choco install qemu`).
Undo everything with uninstall.ps1.
#>
param([switch]$NoShortcuts, [switch]$NoPath, [switch]$NoRegister)
$ErrorActionPreference = 'Stop'
$root = $PSScriptRoot
$qemuW = 'C:\Program Files\qemu\qemu-system-x86_64w.exe'

if (-not (Test-Path $qemuW)) { Write-Warning "QEMU not found at $qemuW. Install it first (choco install qemu)." }

# icon
Add-Type -AssemblyName System.Drawing
$ico = Join-Path $root 'qemu.ico'
if (Test-Path $qemuW) {
    $icon = [Drawing.Icon]::ExtractAssociatedIcon($qemuW)
    $fs = [IO.File]::Create($ico); $icon.Save($fs); $fs.Close()
}

# launcher exe
$src = @'
using System; using System.Diagnostics; using System.IO;
public static class QemuManagerLauncher {
  [STAThread] public static void Main() {
    string dir = AppDomain.CurrentDomain.BaseDirectory;
    var psi = new ProcessStartInfo("powershell.exe", "-NoProfile -ExecutionPolicy Bypass -STA -File \"" + Path.Combine(dir, "QemuManager.ps1") + "\"");
    psi.UseShellExecute = false; psi.CreateNoWindow = true; psi.WorkingDirectory = dir;
    Process.Start(psi);
  }
}
'@
$exe = Join-Path $root 'QemuManager.exe'
$cp = New-Object CodeDom.Compiler.CompilerParameters
$cp.GenerateExecutable = $true; $cp.OutputAssembly = $exe
$cp.CompilerOptions = '/target:winexe' + $(if (Test-Path $ico) { " /win32icon:`"$ico`"" })
[void]$cp.ReferencedAssemblies.Add('System.dll')
$r = (New-Object Microsoft.CSharp.CSharpCodeProvider).CompileAssemblyFromSource($cp, $src)
if ($r.Errors.HasErrors) { $r.Errors | ForEach-Object { Write-Error $_.ToString() } }
Write-Host "Built $exe"

# PATH
if (-not $NoPath) {
    $p = [Environment]::GetEnvironmentVariable('Path', 'User')
    $parts = @($p -split ';' | Where-Object { $_ })
    foreach ($add in $root, (Split-Path $qemuW -Parent)) { if ($parts -notcontains $add) { $parts += $add } }
    [Environment]::SetEnvironmentVariable('Path', ($parts -join ';'), 'User')
    Write-Host "User PATH updated (open a new terminal to use 'qvm')."
}

# shortcuts
if (-not $NoShortcuts) {
    $ws = New-Object -ComObject WScript.Shell
    foreach ($dir in [Environment]::GetFolderPath('Programs'), [Environment]::GetFolderPath('Desktop')) {
        $lnk = $ws.CreateShortcut((Join-Path $dir 'QEMU VM Manager.lnk'))
        $lnk.TargetPath = $exe; $lnk.WorkingDirectory = $root
        if (Test-Path $ico) { $lnk.IconLocation = $ico }
        $lnk.Save()
    }
    Write-Host 'Start Menu and Desktop shortcuts created.'
}

# Installed apps entry (HKCU = current user only, no admin needed)
if (-not $NoRegister) {
    $version = '0.0.0'
    $m = Select-String -Path (Join-Path $root 'qvm-core.ps1') -Pattern "QvmVersion\s*=\s*'([^']+)'" | Select-Object -First 1
    if ($m) { $version = $m.Matches[0].Groups[1].Value }
    $ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $uninst = Join-Path $root 'uninstall.ps1'
    $sizeKB = [int]((Get-ChildItem $root -Recurse -File -Force | Where-Object { $_.FullName -notmatch '\\\.git\\' } | Measure-Object Length -Sum).Sum / 1KB)
    $key = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\QemuManagerGUI'
    if (-not (Test-Path $key)) { New-Item -Path $key -Force | Out-Null }
    $values = [ordered]@{
        DisplayName          = 'QEMU VM Manager'
        DisplayVersion       = $version
        Publisher            = 'RoPedro'
        DisplayIcon          = $(if (Test-Path $ico) { $ico } else { $exe })
        InstallLocation      = $root
        InstallDate          = (Get-Date -Format 'yyyyMMdd')
        URLInfoAbout         = 'https://github.com/RoPedro/QemuManagerGUI'
        HelpLink             = 'https://github.com/RoPedro/QemuManagerGUI'
        UninstallString      = "`"$ps`" -NoProfile -ExecutionPolicy Bypass -File `"$uninst`""
        QuietUninstallString = "`"$ps`" -NoProfile -ExecutionPolicy Bypass -File `"$uninst`" -Quiet"
    }
    foreach ($k in $values.Keys) { Set-ItemProperty -Path $key -Name $k -Value $values[$k] -Type String }
    foreach ($k in 'NoModify', 'NoRepair') { Set-ItemProperty -Path $key -Name $k -Value 1 -Type DWord }
    Set-ItemProperty -Path $key -Name EstimatedSize -Value $sizeKB -Type DWord
    Write-Host "Registered in Installed apps (version $version)."
}
