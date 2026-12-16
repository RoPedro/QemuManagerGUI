# QEMU VM Manager (qvm)

A lightweight VM manager for **QEMU on Windows**, using the Windows Hypervisor Platform (WHPX) for hardware acceleration.
It's a GUI plus a `qvm` command-line tool, written entirely in Windows PowerShell 5.1, with nothing to compile apart from an optional launcher.
The GUI is WPF with a Windows 11 (Fluent) look: Mica backdrop, your accent color and light/dark mode, with no third-party libraries.

Meant as a simple local alternative to desktop hypervisors like VMware Workstation: create, run, snapshot and move VMs, and import VMware VMs.

## Requirements
- Windows 10/11 (64-bit) with virtualization enabled in the BIOS/UEFI.
- The **Windows Hypervisor Platform** feature turned on (admin PowerShell, then reboot):
  ```powershell
  Enable-WindowsOptionalFeature -Online -FeatureName HypervisorPlatform -All
  ```
- **QEMU for Windows** in `C:\Program Files\qemu` (the Stefan Weil builds), e.g. `choco install qemu` or `winget install SoftwareFreedomConservancy.QEMU`.
- Optional: **virt-viewer** (`winget install RedHat.VirtViewer`) for the SPICE display (shared clipboard, auto-resize).
- Optional: **UsbDk** (`winget install daynix.UsbDk`, needs admin and a reboot) plus virt-viewer for USB passthrough.

## Install
```powershell
git clone https://github.com/RoPedro/QemuManagerGUI.git
cd QemuManagerGUI
powershell -ExecutionPolicy Bypass -File .\install.ps1
```
`install.ps1` builds `QemuManager.exe` (a tiny launcher that opens the GUI without a console window), adds the folder to your user PATH,
creates Start Menu and Desktop shortcuts, and registers the app in **Settings → Apps → Installed apps**.
All of this is per user and needs no admin rights. Use `-NoPath`, `-NoShortcuts` or `-NoRegister` to skip steps.

## Uninstall
Use **Settings → Apps → Installed apps → QEMU VM Manager → Uninstall**, or run:
```powershell
powershell -ExecutionPolicy Bypass -File .\uninstall.ps1   # -Quiet: no prompts, -Force: power off running VMs
```
It removes the Installed apps entry, the shortcuts (Start Menu, Desktop, taskbar pins), the PATH entry, and the built launcher and icon.
Your VMs, `settings.json`, the source files and QEMU itself are kept; delete the folder afterwards to remove everything.

Without installing, you can also run the GUI directly with `powershell -STA -File .\QemuManager.ps1`, or the CLI with `.\qvm.ps1 help`.

## Project layout
| File | Purpose |
|---|---|
| `qvm-core.ps1` | All logic: VM configs, QEMU command line, supervisor, QMP, snapshots, folders |
| `qvm.ps1` / `qvm.cmd` | Command-line interface |
| `QemuManager.ps1` | GUI (dot-sources `qvm-core.ps1`) |
| `install.ps1` | Builds the launcher, creates PATH entries and shortcuts, registers in Installed apps |
| `uninstall.ps1` | Undoes `install.ps1` (keeps VMs and source files) |
| `settings.json` | Created on first run; per-machine VM folder list and GUI text size (not tracked by git) |

## Where VMs are stored
- Each VM is a folder `<VM folder>\<name>\` holding `vm.json`, `disk.qcow2`, `efivars.fd`, `logs\` and `snapshots\`.
- **Default folder:** `C:\VMs`. Change it with **VM folders... -> Set as default**, or `qvm folders default D:\VMs`.
- **Per VM:** the New VM dialog has a **Store VM in folder** field (`-Location` on the CLI).
- **Move an existing VM:** **Move...** (or `qvm move <name> <folder>`) moves its disk, settings and snapshots to another folder or drive.
- The manager lists VMs from every folder in **VM folders...** (`qvm folders`). Removing a folder from the list doesn't delete anything.

## Text size
The GUI uses 15 px text (125% of the Windows default for classic apps). To change it, add `fontScale` to `settings.json`,
for example `"fontScale": 1.0` for 12 px or `1.5` for 18 px, and reopen the manager. Windows display scaling applies on top of this.

## Disk allocation
- **Dynamic** (default): the qcow2 file grows as the guest writes data.
- **Pre-allocated**: the full size is reserved on the drive when the VM is created.
  Under the hood: qcow2 `preallocation=metadata`, and the NTFS sparse flag is cleared, because qemu-img on Windows can't do `full` or `falloc`.
  Creating it takes a few seconds per GB. Growing a pre-allocated disk later keeps it pre-allocated.

## Quick start
1. **New VM** -> pick guest type (linux / windows / other), ISO, RAM, CPUs, disk size -> **Create** -> **Start**.
2. With UEFI, if the disk is empty it boots from the CD. Windows ISOs show "Press any key to boot from CD": click into the window and press a key.
3. After installing, use **Eject** so the ISO isn't attached any more.

CLI equivalent:
```powershell
qvm new deb12 -Os linux -Iso D:\isos\debian-12.iso -DiskGB 40 -MemoryMB 4096 -Cpus 4 -Location D:\VMs -Preallocate
qvm start deb12
qvm set deb12 display=spice portForwards=tcp::2222-:22
qvm snap deb12 create before-upgrade
qvm help
```

## Guest type defaults
| | linux | windows | other (BSD, old OSes) |
|---|---|---|---|
| Firmware | UEFI | UEFI | BIOS |
| Disk | virtio | NVMe (no driver needed) | SATA |
| NIC | virtio | e1000e (no driver needed) | e1000 |
| Graphics | virtio-vga | std VGA | std VGA |

All of these can be changed later in Settings.

## Display options
- **sdl** (default): plain QEMU window. Ctrl+Alt+G releases the mouse/keyboard, Ctrl+Alt+F toggles fullscreen. It's also what "virtio-gl" uses.
- **gtk**: QEMU window with menus. Not recommended: clicking it while a Linux guest boots can freeze the whole VM
  (QEMU stops responding and Windows offers to close it). Seen with QEMU 11.2 on Windows 11; SDL isn't affected.
- **spice**: opens remote-viewer (virt-viewer). Gives **shared clipboard + auto-resize** once the guest has
  `spice-vdagent` (Linux) or **virtio-win-guest-tools / spice-guest-tools** (Windows).
- Graphics **virtio-gl**: experimental VirGL 3D for Linux guests (SDL window).

## USB passthrough
Give a USB device (drawing tablet, game controller, security key...) directly to a VM.
- Install the **UsbDk** driver once: `winget install daynix.UsbDk` (or the **Install UsbDk...** button in the Devices tab).
  It lets the SPICE viewer take a device from Windows without replacing its driver.
- virt-viewer 11's own libusb crashes on USB redirection, so the first time a VM gets a USB device the app makes a private copy
  of virt-viewer with QEMU's newer libusb in `%LOCALAPPDATA%\QemuManager\viewer` (about 155 MB, ~10 s, no admin).
  It's rebuilt automatically when virt-viewer changes and removed by `uninstall.ps1`. Program Files isn't modified.
- The VM must use **Display window = spice** (with virt-viewer installed). Passthrough runs through the SPICE viewer's USB redirection:
  QEMU's own `usb-host` isn't used, because the Windows build of QEMU only talks to WinUSB and crashed on HID devices.
- GUI: **Settings... → Devices**, tick the devices for this VM and press **Apply**. With the VM running, the viewer window is reopened with the new list (the VM keeps running); otherwise it applies at the next start.
- CLI: `qvm usb` lists host devices; `qvm usb <name> add 056a:0374` / `remove` / `list` manage a VM's list.
- Devices are matched by vendor:product id, so they work on any port and attach whenever they're plugged in while the VM runs.
- While the VM holds a device, Windows can't use it. Don't pass through the keyboard or mouse you're controlling the host with.
- Drawing tablets: install the tablet's driver inside the guest for pressure and buttons.

## Windows guests
- Windows 10/11 install with NVMe + e1000e + std VGA and no extra drivers.
- **Windows 11 needs a TPM, and QEMU on Windows has no TPM emulation.** At the first setup screen press Shift+F10 and run:
  ```
  reg add HKLM\SYSTEM\Setup\LabConfig /v BypassTPMCheck /t REG_DWORD /d 1
  reg add HKLM\SYSTEM\Setup\LabConfig /v BypassSecureBootCheck /t REG_DWORD /d 1
  ```
  Then close the window and click the back arrow. You can also make the install media with Rufus and its "remove TPM requirement" option.
- Drivers and tools: download `virtio-win.iso` (https://fedorapeople.org/groups/virt/virtio-win/direct-downloads/stable-virtio/),
  set it as **Second CD**, and run `virtio-win-guest-tools.exe` inside the guest. Then you can switch to virtio devices and the spice display.

## Importing from VMware Workstation
**Import VMware...** (GUI) or `qvm import-vmx path\vm.vmx` converts the .vmdk into qcow2 and copies RAM, CPUs and firmware type.
Uninstall VMware Tools in the guest afterwards. If a Windows guest blue-screens with INACCESSIBLE_BOOT_DEVICE, switch the disk controller (nvme <-> sata) in Settings.

| Feature | Status |
|---|---|
| NAT networking | Yes (user-mode). The host is `10.0.2.2` from the guest. Use port forwards for inbound connections. |
| Bridged / host-only networks | Not built in (would need a TAP adapter). |
| Snapshots | Disk snapshots while the VM is **powered off**. No live/suspend snapshots (WHPX can't save the CPU state). |
| Shared folders | Share a folder in Windows and open `\\10.0.2.2\ShareName` from the guest. |
| Shared clipboard / auto-resize | Display = spice + guest agent. |
| 3D acceleration | Linux guests only, experimental (virtio-gl). |
| USB passthrough | Per device, through the SPICE viewer + UsbDk driver (Settings → Devices). |

## Troubleshooting
- **Logs** button / `qvm logs <name>` copies a diagnostics report: whether QEMU's window and monitor respond, the settings, the command line,
  recent supervisor events (starts, shutdown reasons, reboots), QEMU's stderr, the guest serial console and Windows' crash or hang reports for QEMU.
- Log files: `<VM folder>\<name>\logs\qemu-stderr.log`, `supervisor.log`, `serial.log`. The lines `WHPX: Failed to set register 00002095` and `Ignoring request for interrupt vector 0` are harmless.
- **Command line** button / `qvm args <name>` shows the full QEMU command line.
- **Reboot workaround** (on by default): upstream WHPX can hang when a guest reboots, so QEMU exits on reboot and the supervisor relaunches it
  (the window closes and reopens). It can be turned off per VM in Settings.
- If QEMU hangs at start, the supervisor kills and retries it (up to 4 times).
- If QEMU freezes (Windows says it stopped responding) and the VM uses the gtk display, switch it to sdl.
- If a guest misbehaves, try CPU model `qemu64` or `max` in Settings, or `qvm set <name> kernelIrqchip=off`.

## Credits
The WHPX reboot and startup-hang workarounds were inspired by [omacom/try-omarchy-windows](https://github.com/omacom/try-omarchy-windows).
