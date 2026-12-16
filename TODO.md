# TODO

## Chocolatey package (`qemu-vm-manager`)
Goal: make the app installable and fully managed by the Chocolatey CLI (`choco install / upgrade / uninstall / list`).

**Decisions (agreed):** package ID `qemu-vm-manager`; build and test locally first, then submit to the community repository;
MIT license; no Installed apps entry for Chocolatey installs (Chocolatey tracks the package itself); no package icon for now;
one git tag per release (`v0.1.0`, ...).

**Package (`choco/` folder):**
- [ ] `qemu-vm-manager.nuspec`: id, version, title, authors, projectUrl, packageSourceUrl, licenseUrl, tags, description,
      dependency on the `qemu` package.
- [ ] `tools/chocolateyinstall.ps1`: build `QemuManager.exe` (same CodeDom launcher as `install.ps1`), create a Start Menu
      shortcut and an optional Desktop shortcut, and make `qvm` available on PATH.
- [ ] `tools/chocolateyuninstall.ps1`: remove shortcuts and PATH entries. Chocolatey deletes the package files itself.
      Never touch VMs or user settings.
- [ ] `tools/chocolateybeforemodify.ps1`: close the GUI before upgrade/uninstall; warn about (or refuse with) running VMs.
- [ ] Package parameters: `/NoDesktopShortcut`, `/VMFolder:<path>` (sets the default VM folder).
- [ ] `build-package.ps1`: copy the app scripts into `choco/tools`, run `choco pack`, and test with
      `choco install qemu-vm-manager -s .\choco`.

**App changes needed first:**
- [ ] Move `settings.json` to `%APPDATA%\QemuManager\settings.json`, because the Chocolatey lib folder isn't writable by normal users.
      Migrate an existing `settings.json` from the app folder.
- [ ] `qvm` on PATH: Chocolatey shims only `.exe` files, so either build a tiny `qvm.exe` launcher or add the package folder
      to PATH (and remove it on uninstall).
- [ ] Make the GUI launcher a GUI shim (`QemuManager.exe.gui`) or exclude it from shimming (`.ignore`).
- [ ] Keep `install.ps1` / `uninstall.ps1` working for non-Chocolatey installs.

**Release / publishing:**
- [ ] Add a `LICENSE` (MIT).
- [ ] Tag `v0.1.0` and create a GitHub Release.
- [ ] Submit to community.chocolatey.org. The maintainer sets the API key with `choco apikey`; the package goes through
      automated validation and human moderation.
- [ ] Later: a GitHub Actions workflow that packs (and optionally pushes) on new tags.

## Devices
- [x] USB passthrough via SPICE redirection: verified with a drawing tablet and game controllers.
- [ ] USB passthrough without SPICE (gtk/sdl displays): run `usbredirect --device vid:pid --to 127.0.0.1:port` per device
      (UsbDk-capable Windows build, e.g. from MSYS2's usbredir) against `usb-redir` chardev sockets, managed by the supervisor.
- [ ] Chocolatey: depend on the `virt-viewer` package; `Install-QvmViewerCopy` already handles the libusb fix per user.
      If a future virt-viewer ships libusb >= 1.0.27, the copy is skipped automatically.
- [ ] Bundle UsbDk: the installer (`install.ps1` and the Chocolatey package) offers to install it. There's no `usbdk`
      package on the Chocolatey community repository, so either publish one (official MSI, Apache-2.0, redistributable) and
      depend on it, or have the package's install script run the MSI. virt-viewer does have a package (`virt-viewer`).
- [ ] More passthrough types in the Devices tab (e.g. host folders via virtio-fs, serial ports). Not possible with WHPX: PCI/GPU passthrough.

## GUI
- [x] Windows 11 Fluent redesign: WPF with a hand-made theme (Mica backdrop, system accent color, light/dark,
      Segoe UI Variable + Segoe Fluent Icons), still a single `QemuManager.ps1` with no external DLLs. Text at 125% (`fontScale`).
- [ ] Follow the theme live: re-read light/dark mode and the accent color when Windows changes them (today it's read at startup).
- [ ] A text size control in the GUI (today it's `fontScale` in `settings.json`).
