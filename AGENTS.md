# AGENTS.md

Guidance for AI coding agents (and humans) working on this repository.

## What this is
A QEMU VM manager for Windows, using WHPX acceleration. It's pure **Windows PowerShell 5.1** plus WPF from .NET Framework 4.8.
There is no build system. The only compiled artifact is `QemuManager.exe`, a tiny launcher that `install.ps1` generates locally and that isn't committed.

## Architecture
- `qvm-core.ps1`: the single source of truth for all logic. The CLI and GUI dot-source it. Don't duplicate logic in the front-ends.
  - Config: one `vm.json` per VM folder. `New-QvmDefaultConfig` defines every key and its default.
    `Get-QvmConfig` back-fills missing keys, so adding a key there is backward compatible.
  - VM folders: `settings.json` next to the scripts (`defaultVmFolder`, `vmFolders`). `Get-QvmDir` finds a VM by name across all folders.
  - `Get-QvmQemuArgs` builds the QEMU command line. Escape commas in option values (`,` -> `,,`).
  - Supervisor (`Invoke-QvmSupervisor`, started hidden via `qvm.ps1 run <name>`) owns the QEMU process. It holds QMP on `qmpPort`.
    The GUI and CLI use the second QMP socket on `qmpPort + 1` (QEMU allows one client per QMP socket).
    It writes `run.json` while running, relaunches QEMU on guest reboot (`-no-reboot` workaround), and retries a wedged startup.
  - USB passthrough: `usbDevices` in `vm.json` (`vvvv:pppp` ids). It works only with `display = spice`: QEMU gets `usb-redir`
    channels and `Start-QvmViewer` passes the ids to remote-viewer as `--spice-usbredir-redirect-on-connect` filters.
    remote-viewer's libusb grabs devices through the UsbDk driver (`Test-QvmUsbDk`). Don't use QEMU's `usb-host`:
    the Windows QEMU build's libusb has no UsbDk switch, falls back to WinUSB and crashed on HID devices.
    `Set-QvmUsbDevices` saves the list and, if the VM runs, `Restart-QvmViewer` reopens the viewer with it.
    virt-viewer 11's libusb 1.0.24 crashes remote-viewer on any redirect, so `Install-QvmViewerCopy` keeps a per-user copy
    of virt-viewer in `%LOCALAPPDATA%\QemuManager\viewer` with QEMU's libusb (1.0.30) swapped in, used only for VMs with USB devices.
  - Diagnostics: `Get-QvmDiagnostics` builds the report behind the GUI's Logs button and `qvm logs`. Read logs with sharing
    (QEMU keeps them open). Add anything new you needed to diagnose a problem there, so users can send it.
- `qvm.ps1`: CLI dispatcher (`switch` on the command). `qvm.cmd` is a shim for PATH use.
- `QemuManager.ps1`: GUI only (WPF, built from XAML strings at run time). Event handlers call core functions; long-running disk work goes through `Start-ConsoleJob` (a visible console window).
  - Windows 11 look without third-party libraries: a hand-written Fluent theme (`ResourceDictionary` in `$ThemeXaml`) with WinUI 3
    color tokens for dark and light mode, the system accent color (`AccentPalette` in the registry), Segoe UI Variable and Segoe Fluent Icons.
  - Mica, the dark title bar and the modern folder picker need a few Win32/COM calls. That C# (`Qvm.Dwm`, `Qvm.FolderPicker`) is compiled
    with `Add-Type` on first run and cached as `%LOCALAPPDATA%\QemuManager\qvm-native-<hash>.dll`. Set `QVM_NO_MICA=1` for a solid background.
  - Text size: `fontScale` in `settings.json` (default 1.25; 1.0 is 12 px body text). Every size and window dimension derives from `FontBody`.
  - Event handlers: no `.GetNewClosure()` (it hides script functions); wrap work in try/catch (`Invoke-UiAction`), an unhandled exception kills the dispatcher.
  - `QVM_GUI_NO_RUN=1` dot-sources the GUI without showing it, so a test script can drive `$UI` buttons and render windows with `RenderTargetBitmap`.
- `install.ps1`: builds the launcher, extracts the icon, sets PATH and shortcuts, and writes the Installed apps entry
  (`HKCU\Software\Microsoft\Windows\CurrentVersion\Uninstall\QemuManagerGUI`, per user, no admin).
  `DisplayVersion` is read from `$script:QvmVersion` in `qvm-core.ps1`; bump it there when releasing.
- `uninstall.ps1`: reverses `install.ps1`. It must never delete VMs, `settings.json` or the source files.
  Anything new that `install.ps1` creates needs a matching removal here.

## Conventions
- Target **Windows PowerShell 5.1** (`powershell.exe`), not PowerShell 7-only syntax: no `??`, `?.`, ternary, `&&`/`||`, or `-AsHashtable`.
- Keep the scripts free of external module or DLL dependencies.
- Functions use the `Verb-Qvm*` naming. User-facing errors are `throw "message"`; the CLI and GUI catch and display them.
- QEMU lives in `C:\Program Files\qemu` (`$script:QemuDir` in the core). The windowless `qemu-system-x86_64w.exe` is used for VMs.
- qemu-img on Windows supports only `preallocation=off|metadata`. Pre-allocation is completed by clearing the NTFS sparse flag (`Set-QvmDiskPreallocated`).
- Don't commit VM data, `settings.json`, logs, or the built exe/icon (see `.gitignore`).

## Checking changes
There is no automated test suite. At minimum:
```powershell
# syntax check
foreach ($f in Get-ChildItem *.ps1) { $e = $null; [void][Management.Automation.Language.Parser]::ParseFile($f.FullName, [ref]$null, [ref]$e); "$($f.Name): $($e.Count) errors" }
# smoke test (creates and removes a throwaway VM)
.\qvm.ps1 new smoke -DiskGB 2 -MemoryMB 512 -Cpus 1 -Location $env:TEMP\qvm-smoke
.\qvm.ps1 args smoke
.\qvm.ps1 start smoke; Start-Sleep 8; .\qvm.ps1 list; .\qvm.ps1 kill smoke
.\qvm.ps1 folders remove $env:TEMP\qvm-smoke
```
The GUI must be launched with `-STA`. A VM with no OS just sits in the UEFI shell, which is enough to test lifecycle, QMP and snapshots.
