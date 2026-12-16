# qvm-core.ps1 - shared functions for the QEMU VM manager (CLI: qvm.ps1, GUI: QemuManager.ps1)
# Windows PowerShell 5.1 compatible. QEMU uses the Windows Hypervisor Platform (WHPX) accelerator.

$ErrorActionPreference = 'Stop'

# ---------------------------------------------------------------- paths
$script:QvmVersion   = '0.1.0'   # also read by install.ps1 for the Installed apps entry
$script:QvmRoot      = $PSScriptRoot
$script:SettingsFile = Join-Path $QvmRoot 'settings.json'
$script:QemuDir      = 'C:\Program Files\qemu'
$script:QemuExe      = Join-Path $QemuDir 'qemu-system-x86_64.exe'
$script:QemuExeW     = Join-Path $QemuDir 'qemu-system-x86_64w.exe'   # windowless build (no console)
$script:QemuImg      = Join-Path $QemuDir 'qemu-img.exe'
$script:EfiCode      = Join-Path $QemuDir 'share\edk2-x86_64-code.fd'
$script:EfiVarsSize  = 540672   # matches the 4M OVMF build; OVMF formats a blank store on first boot
$script:RemoteViewer = Get-ChildItem 'C:\Program Files\VirtViewer*\bin\remote-viewer.exe' -ErrorAction SilentlyContinue |
                       Sort-Object FullName -Descending | Select-Object -First 1 -ExpandProperty FullName
$script:QvmDataDir   = Join-Path $env:LOCALAPPDATA 'QemuManager'          # per-user generated data (removed by uninstall.ps1)
$script:ViewerCopyDir = Join-Path $QvmDataDir 'viewer'                     # remote-viewer copy with a newer libusb (USB passthrough)

# ---------------------------------------------------------------- VM folders (settings.json)
# A VM is a folder <vm folder>\<name>\ holding vm.json + disk. Any number of "VM folders" (on any drive)
# are scanned; new VMs go to the default folder unless another location is chosen.
function Get-QvmSettings {
    $s = $null
    if (Test-Path $script:SettingsFile) { try { $s = Get-Content $script:SettingsFile -Raw | ConvertFrom-Json } catch { } }
    $def = if ($s -and $s.defaultVmFolder) { [string]$s.defaultVmFolder } else { 'C:\VMs' }
    $folders = New-Object System.Collections.Generic.List[string]
    foreach ($f in @($def) + @(if ($s) { $s.vmFolders })) {
        if ($f -and -not ($folders | Where-Object { $_ -eq $f })) { $folders.Add([string]$f) }
    }
    $o = [pscustomobject]@{ defaultVmFolder = $def; vmFolders = $folders.ToArray() }
    # keep any other keys (e.g. the GUI's fontScale) so they survive a save
    if ($s) { foreach ($p in $s.PSObject.Properties) { if ($p.Name -notin 'defaultVmFolder', 'vmFolders') { $o | Add-Member NoteProperty $p.Name $p.Value } } }
    $o
}

function Save-QvmSettings($S) {
    $o = [ordered]@{ defaultVmFolder = $S.defaultVmFolder; vmFolders = @($S.vmFolders) }
    foreach ($p in $S.PSObject.Properties) { if ($p.Name -notin 'defaultVmFolder', 'vmFolders') { $o[$p.Name] = $p.Value } }
    [pscustomobject]$o | ConvertTo-Json | Set-Content -Path $script:SettingsFile -Encoding UTF8
}

function Resolve-QvmFolder([string]$Path) {
    if (-not $Path) { throw 'Folder path is empty.' }
    $full = [IO.Path]::GetFullPath($Path).TrimEnd('\')
    if ($full -match ',') { throw 'Folder paths may not contain commas (QEMU limitation).' }
    if ($full.Length -le 3) { throw 'Pick a folder, not the root of a drive (e.g. D:\VMs).' }
    $full
}

function Add-QvmFolder([string]$Path) {
    $p = Resolve-QvmFolder $Path
    if (-not (Test-Path $p)) { New-Item -ItemType Directory -Path $p -Force | Out-Null }
    $s = Get-QvmSettings
    if ($s.vmFolders -notcontains $p) { $s.vmFolders = @($s.vmFolders) + $p; Save-QvmSettings $s }
    $p
}

function Remove-QvmFolder([string]$Path) {
    $p = Resolve-QvmFolder $Path
    $s = Get-QvmSettings
    if ($p -eq $s.defaultVmFolder) { throw 'That is the default VM folder; choose another default first.' }
    $s.vmFolders = @($s.vmFolders | Where-Object { $_ -ne $p }); Save-QvmSettings $s   # VMs stay on disk, just unlisted
}

function Set-QvmDefaultFolder([string]$Path) {
    $p = Add-QvmFolder $Path
    $s = Get-QvmSettings; $s.defaultVmFolder = $p; Save-QvmSettings $s
}

function Get-QvmFolders { (Get-QvmSettings).vmFolders }

if (-not (Test-Path $script:SettingsFile)) { Save-QvmSettings (Get-QvmSettings) }
$__def = (Get-QvmSettings).defaultVmFolder
if (-not (Test-Path $__def)) { New-Item -ItemType Directory -Path $__def -Force | Out-Null }

# ---------------------------------------------------------------- config
function Test-QvmName([string]$Name) { $Name -match '^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$' }

function Get-QvmDir([string]$Name) {
    foreach ($f in Get-QvmFolders) {
        $d = Join-Path $f $Name
        if (Test-Path (Join-Path $d 'vm.json')) { return $d }
    }
    Join-Path (Get-QvmSettings).defaultVmFolder $Name
}

function New-QvmDefaultConfig([string]$Name, [string]$Os = 'linux') {
    $c = [ordered]@{
        name             = $Name
        os               = $Os          # linux | windows | other
        firmware         = 'uefi'       # uefi | bios
        memoryMB         = 4096
        cpus             = 4
        cpuModel         = 'host'
        disk             = 'disk.qcow2'
        diskGB           = 64
        diskBus          = 'virtio'     # virtio | nvme | sata
        preallocate      = $false       # $false = dynamic (grows on demand), $true = full size reserved on disk now
        iso              = ''           # boot/install ISO
        iso2             = ''           # second CD (e.g. virtio-win drivers)
        net              = 'virtio'     # virtio | e1000e | e1000 | none
        portForwards     = ''           # e.g. tcp::2222-:22,tcp::8080-:80
        gpu              = 'virtio'     # virtio | std | qxl | virtio-gl
        display          = 'sdl'        # sdl | gtk | spice. Not gtk by default: QEMU's GTK window on Windows can deadlock
                                        # the whole VM when clicked during boot (QMP stops answering too)
        audio            = $true
        rebootWorkaround = $true        # relaunch QEMU on guest reboot (WHPX reset wedge workaround)
        kernelIrqchip    = ''           # '' (default) | on | off
        extraArgs        = ''
        usbDevices       = @()          # USB passthrough: [{ id = 'vvvv:pppp'; name = '...' }] (needs UsbDk on the host)
        qmpPort          = 0
        spicePort        = 0
    }
    switch ($Os) {
        'windows' { $c.diskBus = 'nvme'; $c.net = 'e1000e'; $c.gpu = 'std'; $c.memoryMB = 8192; $c.diskGB = 80 }
        'other'   { $c.firmware = 'bios'; $c.diskBus = 'sata'; $c.net = 'e1000'; $c.gpu = 'std'; $c.memoryMB = 2048; $c.cpus = 2; $c.diskGB = 32 }
    }
    $c
}

function Get-QvmConfig([string]$Name) {
    $p = Join-Path (Get-QvmDir $Name) 'vm.json'
    if (-not (Test-Path $p)) { throw "VM '$Name' not found." }
    $c = Get-Content $p -Raw | ConvertFrom-Json
    $defaults = New-QvmDefaultConfig -Name $Name -Os $c.os
    foreach ($k in $defaults.Keys) {
        if (-not ($c.PSObject.Properties.Name -contains $k)) { $c | Add-Member -NotePropertyName $k -NotePropertyValue $defaults[$k] }
    }
    $c
}

function Save-QvmConfig($Cfg, [string]$Dir = '') {
    if (-not $Dir) { $Dir = Get-QvmDir $Cfg.name }
    $p = Join-Path $Dir 'vm.json'
    ([pscustomobject]$Cfg) | ConvertTo-Json -Depth 5 | Set-Content -Path $p -Encoding UTF8
}

function Get-QvmList {
    $seen = @{}
    foreach ($f in Get-QvmFolders) {
        if (-not (Test-Path $f)) { continue }
        foreach ($d in Get-ChildItem $f -Directory -ErrorAction SilentlyContinue) {
            if ($seen[$d.Name] -or -not (Test-Path (Join-Path $d.FullName 'vm.json'))) { continue }
            $seen[$d.Name] = 1
            try { $c = Get-QvmConfig $d.Name; $c | Add-Member -NotePropertyName location -NotePropertyValue $f -Force; $c } catch { }
        }
    }
}

function Get-QvmFreePorts {
    $used = @{}
    foreach ($v in @(Get-QvmList)) { $used[[int]$v.qmpPort] = 1; $used[[int]$v.spicePort] = 1 }
    for ($i = 0; $i -lt 200; $i++) {
        $q = 47100 + $i * 2; $s = 5930 + $i
        if (-not $used[$q] -and -not $used[$s]) { return @($q, $s) }
    }
    throw 'No free ports left.'
}

# ---------------------------------------------------------------- state
function Get-QvmState([string]$Name) {
    $runFile = Join-Path (Get-QvmDir $Name) 'run.json'
    $st = [pscustomobject]@{ Running = $false; Status = 'Stopped'; SupervisorPid = 0; QemuPid = 0; ViewerPid = 0 }
    if (Test-Path $runFile) {
        try { $r = Get-Content $runFile -Raw | ConvertFrom-Json } catch { return $st }
        $sup = Get-Process -Id $r.supervisorPid -ErrorAction SilentlyContinue
        if ($sup -and $sup.ProcessName -match 'powershell|pwsh') {
            $st.Running = $true; $st.SupervisorPid = $r.supervisorPid; $st.QemuPid = $r.qemuPid; $st.ViewerPid = $r.viewerPid
            $q = if ($r.qemuPid) { Get-Process -Id $r.qemuPid -ErrorAction SilentlyContinue }
            $st.Status = if ($q) { 'Running' } else { 'Starting' }
        }
    }
    $st
}

function Assert-QvmStopped([string]$Name) {
    if ((Get-QvmState $Name).Running) { throw "VM '$Name' is running. Shut it down first." }
}

# ---------------------------------------------------------------- creation
function New-QvmEfiVars([string]$Dir) {
    [IO.File]::WriteAllBytes((Join-Path $Dir 'efivars.fd'), (New-Object byte[] $script:EfiVarsSize))
}

# qemu-img on Windows only knows preallocation=off|metadata and marks new images sparse.
# "Pre-allocated" = metadata preallocation (all qcow2 clusters mapped up front) + clearing the NTFS
# sparse flag, which makes NTFS reserve the whole file on disk (like VMware's "allocate all disk space now").
# On file systems without sparse files (exFAT, FAT32) the file is already fully allocated: nothing to do.
function Set-QvmDiskPreallocated([string]$Path) {
    if (-not ((Get-Item $Path).Attributes -band [IO.FileAttributes]::SparseFile)) { return }
    Write-Host "Reserving disk space for $Path (this can take a few minutes for large disks)..."
    $out = & fsutil.exe sparse setflag $Path 0 2>&1
    if ($LASTEXITCODE -ne 0) { throw "Could not preallocate ${Path}: $out" }
}

function Get-QvmFreeGB([string]$Folder) {
    $root = [IO.Path]::GetPathRoot([IO.Path]::GetFullPath($Folder))
    [math]::Floor((New-Object IO.DriveInfo($root)).AvailableFreeSpace / 1GB)
}

function Invoke-QemuImg {
    & $script:QemuImg @args
    if ($LASTEXITCODE -ne 0) { throw "qemu-img $($args -join ' ') failed (exit $LASTEXITCODE)." }
}

function New-QvmVm {
    param(
        [Parameter(Mandatory)][string]$Name,
        [ValidateSet('linux', 'windows', 'other')][string]$Os = 'linux',
        [string]$Iso = '',
        [string]$Iso2 = '',
        [int]$DiskGB = 0,
        [int]$MemoryMB = 0,
        [int]$Cpus = 0,
        [string]$ImportDisk = '',
        [string]$Location = '',          # folder that will contain the VM folder; default = default VM folder
        [hashtable]$Overrides = @{}
    )
    if (-not (Test-QvmName $Name)) { throw "Invalid name '$Name'. Use letters, digits, '.', '_' or '-' (no spaces)." }
    if (@(Get-QvmList | Where-Object { $_.name -eq $Name }).Count) { throw "A VM named '$Name' already exists." }
    $Location = if ($Location) { Add-QvmFolder $Location } else { Add-QvmFolder (Get-QvmSettings).defaultVmFolder }
    $dir = Join-Path $Location $Name
    if (Test-Path $dir) { throw "Folder already exists: $dir" }
    if ($ImportDisk -and -not (Test-Path $ImportDisk)) { throw "Disk to import not found: $ImportDisk" }

    $cfg = New-QvmDefaultConfig $Name $Os
    if ($MemoryMB) { $cfg.memoryMB = $MemoryMB }
    if ($Cpus)     { $cfg.cpus = $Cpus }
    if ($DiskGB)   { $cfg.diskGB = $DiskGB }
    $cfg.iso = $Iso; $cfg.iso2 = $Iso2
    foreach ($k in $Overrides.Keys) { $cfg[$k] = $Overrides[$k] }
    $ports = Get-QvmFreePorts
    $cfg.qmpPort = $ports[0]; $cfg.spicePort = $ports[1]
    if ($cfg.preallocate -and -not $ImportDisk -and [int]$cfg.diskGB -ge (Get-QvmFreeGB $Location)) {
        throw "Not enough free space on $([IO.Path]::GetPathRoot($Location)) to pre-allocate $($cfg.diskGB) GB ($(Get-QvmFreeGB $Location) GB free)."
    }

    New-Item -ItemType Directory -Path $dir, (Join-Path $dir 'logs'), (Join-Path $dir 'snapshots') | Out-Null
    try {
        $disk = Join-Path $dir $cfg.disk
        if ($ImportDisk) {
            Write-Host "Converting $ImportDisk -> qcow2 (this can take a while)..."
            $pa = if ($cfg.preallocate) { 'metadata' } else { 'off' }
            Invoke-QemuImg convert -p -O qcow2 -o "preallocation=$pa" $ImportDisk $disk
            $virt = [int][math]::Ceiling(((& $script:QemuImg info --output=json $disk | Out-String | ConvertFrom-Json).'virtual-size') / 1GB)
            if ($DiskGB -gt $virt) { Invoke-QemuImg resize "--preallocation=$pa" $disk "${DiskGB}G" } else { $cfg.diskGB = $virt }
        } elseif ($cfg.preallocate) {
            Invoke-QemuImg create -q -f qcow2 -o preallocation=metadata $disk "$($cfg.diskGB)G"
        } else {
            Invoke-QemuImg create -q -f qcow2 $disk "$($cfg.diskGB)G"
        }
        if ($cfg.preallocate) { Set-QvmDiskPreallocated $disk }
        if ($cfg.firmware -eq 'uefi') { New-QvmEfiVars $dir }
        Save-QvmConfig $cfg $dir
    } catch {
        Remove-Item $dir -Recurse -Force -ErrorAction SilentlyContinue
        throw
    }
    Get-QvmConfig $Name
}

function Import-QvmVmx([string]$VmxPath, [string]$Name = '', [string]$Location = '', [switch]$Preallocate) {
    if (-not (Test-Path $VmxPath)) { throw "Not found: $VmxPath" }
    $vmxDir = Split-Path $VmxPath -Parent
    $kv = @{}
    foreach ($line in Get-Content $VmxPath) {
        if ($line -match '^\s*([^=#]+?)\s*=\s*"(.*)"\s*$') { $kv[$matches[1].ToLower()] = $matches[2] }
    }
    if (-not $Name) { $Name = (($kv['displayname'], [IO.Path]::GetFileNameWithoutExtension($VmxPath) | Where-Object { $_ } | Select-Object -First 1) -replace '[^A-Za-z0-9._-]', '-').Trim('-') }
    $guest = "$($kv['guestos'])"
    $os = if ($guest -match 'win') { 'windows' }
          elseif ($guest -match 'linux|ubuntu|debian|fedora|centos|rhel|oracle|suse|sles|mint|alma|rocky|arch|gentoo|coreos|photon') { 'linux' }
          else { 'other' }
    $disk = $null; $bus = $null
    foreach ($k in ($kv.Keys | Sort-Object)) {
        if ($k -match '^(nvme|sata|scsi|ide)\d+:\d+\.filename$' -and $kv[$k] -match '\.vmdk$') {
            $prefix = $k -replace '\.filename$', ''
            if ($kv["$prefix.present"] -eq 'FALSE' -or $kv["$prefix.devicetype"] -match 'cdrom') { continue }
            $disk = $kv[$k]; $bus = $matches[1]; break
        }
    }
    if (-not $disk) { throw 'No virtual disk (.vmdk) found in the .vmx file.' }
    if (-not [IO.Path]::IsPathRooted($disk)) { $disk = Join-Path $vmxDir $disk }
    $ov = @{ firmware = $(if ($kv['firmware'] -eq 'efi') { 'uefi' } else { 'bios' }) }
    $ov.diskBus = switch ($bus) { 'nvme' { 'nvme' } default { 'sata' } }
    $mem  = if ($kv['memsize']) { [int]$kv['memsize'] } else { 0 }
    $cpus = if ($kv['numvcpus']) { [int]$kv['numvcpus'] } else { 0 }
    Write-Host "Importing '$Name' (guestOS=$guest -> $os, firmware=$($ov.firmware), disk bus=$bus -> $($ov.diskBus))"
    $ov.preallocate = [bool]$Preallocate
    New-QvmVm -Name $Name -Os $os -MemoryMB $mem -Cpus $cpus -ImportDisk $disk -Location $Location -Overrides $ov
}

function Set-QvmConfig([string]$Name, [hashtable]$Values) {
    Assert-QvmStopped $Name
    $cfg = Get-QvmConfig $Name
    $dir = Get-QvmDir $Name
    if ($Values.ContainsKey('diskGB') -and [int]$Values.diskGB -gt [int]$cfg.diskGB) {
        $diskPath = Join-Path $dir $cfg.disk
        if ($cfg.preallocate) {
            Invoke-QemuImg resize --preallocation=metadata $diskPath "$($Values.diskGB)G"
            Set-QvmDiskPreallocated $diskPath
        } else {
            Invoke-QemuImg resize $diskPath "$($Values.diskGB)G"
        }
    } elseif ($Values.ContainsKey('diskGB')) { $Values.Remove('diskGB') }
    foreach ($k in $Values.Keys) {
        if ($k -in 'name', 'qmpPort', 'spicePort', 'disk', 'preallocate') { continue }   # fixed at creation
        $cfg.$k = $Values[$k]
    }
    if ($cfg.firmware -eq 'uefi' -and -not (Test-Path (Join-Path $dir 'efivars.fd'))) { New-QvmEfiVars $dir }
    Save-QvmConfig $cfg
}

function Remove-QvmVm([string]$Name) {
    Assert-QvmStopped $Name
    Add-Type -AssemblyName Microsoft.VisualBasic
    [Microsoft.VisualBasic.FileIO.FileSystem]::DeleteDirectory((Get-QvmDir $Name),
        [Microsoft.VisualBasic.FileIO.UIOption]::AllDialogs,   # lets Windows ask before permanently deleting files too big for the bin
        [Microsoft.VisualBasic.FileIO.RecycleOption]::SendToRecycleBin)
}

# Moves a VM folder (disk, settings, snapshots) into another VM folder, e.g. to another drive.
function Move-QvmVm([string]$Name, [string]$Destination) {
    Assert-QvmStopped $Name
    $src = Get-QvmDir $Name
    $destRoot = Resolve-QvmFolder $Destination
    $dst = Join-Path $destRoot $Name
    if ($src.TrimEnd('\') -eq $dst) { throw "'$Name' is already in $destRoot." }
    if (Test-Path $dst) { throw "Folder already exists: $dst" }
    $size = (Get-ChildItem $src -Recurse -File | Measure-Object Length -Sum).Sum
    $freeB = (New-Object IO.DriveInfo([IO.Path]::GetPathRoot($destRoot))).AvailableFreeSpace
    if ([IO.Path]::GetPathRoot($src) -ne [IO.Path]::GetPathRoot($destRoot) -and $size -ge $freeB) {
        throw "Not enough space: '$Name' needs $([math]::Round($size/1GB,1)) GB, $([math]::Round($freeB/1GB,1)) GB free on $([IO.Path]::GetPathRoot($destRoot))."
    }
    $null = Add-QvmFolder $destRoot
    Write-Host "Moving $src -> $dst ($([math]::Round($size/1GB,1)) GB)..."
    & robocopy.exe $src $dst /E /MOVE /NJH /NDL /NFL /R:2 /W:2
    if ($LASTEXITCODE -ge 8) { throw "robocopy failed (exit $LASTEXITCODE); the VM is still in $src." }
    if (Test-Path $src) { Remove-Item $src -Recurse -Force -ErrorAction SilentlyContinue }
    Write-Host "Moved '$Name' to $dst"
}

# ---------------------------------------------------------------- command line
function ConvertTo-QvmArgString([string[]]$Items) {
    ($Items | ForEach-Object {
        if ($_ -match '[\s"]') { '"' + ($_ -replace '"', '\"') + '"' } else { $_ }
    }) -join ' '
}

function Get-QvmQemuArgs($Cfg) {
    $dir = Get-QvmDir $Cfg.name
    $L = New-Object System.Collections.Generic.List[string]
    function add { foreach ($x in $args) { $L.Add([string]$x) } }
    function esc([string]$s) { $s -replace ',', ',,' }   # QEMU option values: escape commas

    add '-name' $Cfg.name
    add '-machine' 'q35'
    $accel = 'whpx'; if ($Cfg.kernelIrqchip) { $accel += ",kernel-irqchip=$($Cfg.kernelIrqchip)" }
    add '-accel' $accel
    add '-cpu' $Cfg.cpuModel
    add '-smp' "$($Cfg.cpus),sockets=1,cores=$($Cfg.cpus),threads=1"
    add '-m' "$($Cfg.memoryMB)"
    add '-nodefaults'

    if ($Cfg.firmware -eq 'uefi') {
        add '-drive' "if=pflash,format=raw,unit=0,readonly=on,file=$(esc $script:EfiCode)"
        add '-drive' "if=pflash,format=raw,unit=1,file=$(esc (Join-Path $dir 'efivars.fd'))"
    }
    if ($Cfg.os -eq 'windows') { add '-rtc' 'base=localtime' }

    # system disk
    add '-drive' "file=$(esc (Join-Path $dir $Cfg.disk)),if=none,id=hd0,format=qcow2,discard=unmap,detect-zeroes=unmap"
    switch ($Cfg.diskBus) {
        'nvme'  { add '-device' 'nvme,drive=hd0,serial=QVM0001,bootindex=1' }
        'sata'  { add '-device' 'ide-hd,drive=hd0,bus=ide.0,bootindex=1' }
        default { add '-device' 'virtio-blk-pci,drive=hd0,bootindex=1' }
    }
    # CD drives (always present so media can be swapped while running)
    $cd1 = 'if=none,id=cd0,media=cdrom,readonly=on'
    if ($Cfg.iso -and (Test-Path $Cfg.iso)) { $cd1 = "file=$(esc $Cfg.iso),$cd1" }
    add '-drive' $cd1; add '-device' 'ide-cd,drive=cd0,bus=ide.2,id=cdrom0,bootindex=2'
    $cd2 = 'if=none,id=cd1,media=cdrom,readonly=on'
    if ($Cfg.iso2 -and (Test-Path $Cfg.iso2)) { $cd2 = "file=$(esc $Cfg.iso2),$cd2" }
    add '-drive' $cd2; add '-device' 'ide-cd,drive=cd1,bus=ide.3,id=cdrom1'

    # network (user-mode NAT; guest sees the host as 10.0.2.2)
    if ($Cfg.net -ne 'none') {
        $nd = 'user,id=n0'
        foreach ($pf in ("$($Cfg.portForwards)" -split '[,;\s]+' | Where-Object { $_ })) { $nd += ",hostfwd=$pf" }
        add '-netdev' $nd
        $model = switch ($Cfg.net) { 'e1000e' { 'e1000e' } 'e1000' { 'e1000' } default { 'virtio-net-pci' } }
        add '-device' "$model,netdev=n0"
    }

    # graphics
    $gl = $Cfg.gpu -eq 'virtio-gl'
    switch ($Cfg.gpu) {
        'std'       { add '-device' 'VGA,vgamem_mb=64' }
        'qxl'       { add '-device' 'qxl-vga,vgamem_mb=64' }
        'virtio-gl' { add '-device' 'virtio-vga-gl' }
        default     { add '-device' 'virtio-vga' }
    }

    # input: USB tablet = absolute pointer, no mouse grabbing needed
    add '-device' 'qemu-xhci,id=xhci'
    add '-device' 'usb-tablet,bus=xhci.0'

    if ($Cfg.audio) {
        $drv = if ($Cfg.display -eq 'spice') { 'spice' } else { 'dsound' }
        add '-audiodev' "$drv,id=snd0"
        add '-device' 'ich9-intel-hda'
        add '-device' 'hda-output,audiodev=snd0'
    }
    if ($Cfg.os -eq 'linux') { add '-device' 'virtio-rng-pci' }

    switch ($Cfg.display) {
        'spice' {
            add '-display' 'none'
            add '-spice' "port=$($Cfg.spicePort),addr=127.0.0.1,disable-ticketing=on"
            # vdagent channel: clipboard sharing + auto-resize (needs spice-vdagent / spice-guest-tools in the guest)
            add '-device' 'virtio-serial-pci'
            add '-chardev' 'spicevmc,id=vdagent,name=vdagent'
            add '-device' 'virtserialport,chardev=vdagent,name=com.redhat.spice.0'
            # USB redirection channels: remote-viewer passes host USB devices through them (see Start-QvmViewer)
            $n = [math]::Max(4, @(Get-QvmUsbIds $Cfg).Count)
            for ($i = 1; $i -le $n; $i++) {
                add '-chardev' "spicevmc,name=usbredir,id=usbredir$i"
                add '-device' "usb-redir,chardev=usbredir$i,id=usbredirdev$i,bus=xhci.0"
            }
        }
        # 3D (virgl) only works through SDL on Windows; GTK's GL path lacks DMABUF support
        'sdl'   { add '-display' ('sdl' + $(if ($gl) { ',gl=on' })); add '-monitor' 'vc' }
        default { if ($gl) { add '-display' 'sdl,gl=on' } else { add '-display' 'gtk' }; add '-monitor' 'vc' }
    }

    add '-qmp' "tcp:127.0.0.1:$($Cfg.qmpPort),server=on,wait=off"        # supervisor
    add '-qmp' "tcp:127.0.0.1:$($Cfg.qmpPort + 1),server=on,wait=off"    # control (GUI/CLI)
    add '-serial' "file:$(Join-Path $dir 'logs\serial.log')"
    if ($Cfg.rebootWorkaround) { add '-no-reboot' }

    $s = ConvertTo-QvmArgString $L.ToArray()
    if ($Cfg.extraArgs) { $s += ' ' + $Cfg.extraArgs }
    $s
}

# ---------------------------------------------------------------- QMP
function Connect-QvmQmp([int]$Port, [int]$TimeoutSec = 30, $Process = $null) {
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    while ((Get-Date) -lt $deadline) {
        if ($Process -and $Process.HasExited) { return $null }
        $c = $null
        try {
            $c = New-Object Net.Sockets.TcpClient
            $c.Connect('127.0.0.1', $Port)
            $s = $c.GetStream(); $s.ReadTimeout = 5000
            $r = New-Object IO.StreamReader($s, [Text.Encoding]::UTF8)
            $w = New-Object IO.StreamWriter($s, (New-Object Text.UTF8Encoding($false)))
            $w.AutoFlush = $true; $w.NewLine = "`n"
            $null = $r.ReadLine()                       # greeting
            $w.WriteLine('{"execute":"qmp_capabilities"}')
            $resp = $r.ReadLine()
            if ($resp -match '"return"') {
                $s.ReadTimeout = -1
                return [pscustomobject]@{ Client = $c; Reader = $r; Writer = $w }
            }
            $c.Close()
        } catch { if ($c) { $c.Close() } }
        Start-Sleep -Milliseconds 500
    }
    $null
}

function Invoke-QvmQmp([string]$Name, [string]$Command, $Arguments = $null) {
    $cfg = Get-QvmConfig $Name
    $conn = Connect-QvmQmp -Port ($cfg.qmpPort + 1) -TimeoutSec 5
    if (-not $conn) { throw "Cannot reach the QEMU monitor of '$Name' (is it running?)." }
    try {
        $msg = @{ execute = $Command }
        if ($Arguments) { $msg.arguments = $Arguments }
        $conn.Writer.WriteLine(($msg | ConvertTo-Json -Compress -Depth 5))
        $conn.Client.GetStream().ReadTimeout = 10000
        while ($true) {
            $line = $conn.Reader.ReadLine()
            if ($null -eq $line) { return $null }
            if ($line -match '^\{"(return|error)"') {
                $r = $line | ConvertFrom-Json
                if ($r.error) { throw "QMP $Command : $($r.error.desc)" }
                return $r.return
            }
        }
    } catch [IO.IOException] { return $null } finally { $conn.Client.Close() }
}

function Wait-QvmQmpShutdown($Conn, $Process) {
    $task = $Conn.Reader.ReadLineAsync()
    while ($true) {
        if ($task.Wait(2000)) {
            try { $line = $task.Result } catch { return $null }
            if ($null -eq $line) { return $null }
            if ($line -match '"event":\s*"SHUTDOWN"') { return ($line | ConvertFrom-Json).data.reason }
            $task = $Conn.Reader.ReadLineAsync()
        } elseif ($Process.HasExited) { return $null }
    }
}

# ---------------------------------------------------------------- lifecycle
function Start-QvmVm([string]$Name) {
    $null = Get-QvmConfig $Name
    if ((Get-QvmState $Name).Running) { throw "VM '$Name' is already running." }
    $cli = Join-Path $script:QvmRoot 'qvm.ps1'
    $psi = New-Object Diagnostics.ProcessStartInfo 'powershell.exe', "-NoProfile -ExecutionPolicy Bypass -File `"$cli`" run `"$Name`""
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $null = [Diagnostics.Process]::Start($psi)
}

function Start-QvmViewer([string]$Name) {
    $cfg = Get-QvmConfig $Name
    if ($cfg.display -ne 'spice') {
        $st = Get-QvmState $Name
        if ($st.QemuPid) {
            $p = Get-Process -Id $st.QemuPid -ErrorAction SilentlyContinue
            if ($p -and $p.MainWindowHandle -ne [IntPtr]::Zero) {
                if (-not ('Qvm.Native' -as [type])) {
                    Add-Type -Namespace Qvm -Name Native -MemberDefinition '[DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h); [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr h, int n);'
                }
                [Qvm.Native]::ShowWindow($p.MainWindowHandle, 9) | Out-Null
                [Qvm.Native]::SetForegroundWindow($p.MainWindowHandle) | Out-Null
            }
        }
        return $null
    }
    if (-not $script:RemoteViewer) { throw 'remote-viewer (virt-viewer) is not installed.' }
    $va = "--title `"$Name`" --auto-resize=always"
    $ids = @(Get-QvmUsbIds $cfg)
    $exe = $script:RemoteViewer
    if ($ids.Count) {
        $exe = Install-QvmViewerCopy
        # spice-gtk filter rules: class,vendor,product,version,allow ; the last rule refuses everything else
        $rules = (@($ids | ForEach-Object { $v, $p = $_ -split ':'; "-1,0x$v,0x$p,-1,1" }) + '-1,-1,-1,-1,0') -join '|'
        $va += " --spice-usbredir-redirect-on-connect=`"$rules`" --spice-usbredir-auto-redirect-filter=`"$rules`""
    }
    Start-Process $exe -ArgumentList "$va spice://127.0.0.1:$($cfg.spicePort)" -PassThru
}

# virt-viewer 11 for Windows ships libusb 1.0.24, which crashes remote-viewer on every USB redirect (UsbDk backend).
# QEMU's libusb (1.0.30) works with the same build, so USB passthrough uses a per-user copy of virt-viewer with
# QEMU's libusb swapped in. Program Files is left untouched (no admin). The copy is rebuilt when virt-viewer or
# QEMU's libusb changes, and skipped when the installed virt-viewer already has a new enough libusb.
# Returns the remote-viewer.exe to use for USB passthrough.
function Install-QvmViewerCopy {
    if (-not $script:RemoteViewer) { throw 'remote-viewer (virt-viewer) is not installed: winget install RedHat.VirtViewer' }
    $binDir = Split-Path $script:RemoteViewer -Parent
    $libVer = { param($p) try { [version](([Diagnostics.FileVersionInfo]::GetVersionInfo($p).FileVersion) -replace '[^0-9.].*$', '') } catch { [version]'0.0' } }
    $sysLib = Join-Path $binDir 'libusb-1.0.dll'
    $qemuLib = Join-Path $script:QemuDir 'libusb-1.0.dll'
    if ((& $libVer $sysLib) -ge [version]'1.0.27' -or -not (Test-Path $qemuLib)) { return $script:RemoteViewer }

    $stamp = Join-Path $script:ViewerCopyDir 'qvm-viewer.json'
    $want = [pscustomobject]@{
        source  = $binDir
        viewer  = (Get-Item $script:RemoteViewer).LastWriteTimeUtc.ToString('o')
        libusb  = "$(& $libVer $qemuLib)"
    }
    $copyExe = Join-Path $script:ViewerCopyDir 'bin\remote-viewer.exe'
    if ((Test-Path $copyExe) -and (Test-Path $stamp)) {
        $have = Get-Content $stamp -Raw | ConvertFrom-Json
        if ($have.source -eq $want.source -and $have.viewer -eq $want.viewer -and $have.libusb -eq $want.libusb) { return $copyExe }
    }
    # copy virt-viewer (minus translations/man pages, ~155 MB), then swap in QEMU's libusb
    $root = Split-Path $binDir -Parent
    if (-not (Test-Path $script:QvmDataDir)) { New-Item -ItemType Directory $script:QvmDataDir | Out-Null }
    & robocopy.exe $root $script:ViewerCopyDir /MIR /XD locale man installed-tests /XF qvm-viewer.json /R:1 /W:1 /NFL /NDL /NJH /NJS /NP | Out-Null
    if ($LASTEXITCODE -ge 8) { throw "Could not copy virt-viewer to $($script:ViewerCopyDir) (robocopy code $LASTEXITCODE)." }
    Copy-Item $qemuLib (Join-Path $script:ViewerCopyDir 'bin\libusb-1.0.dll') -Force
    $want | ConvertTo-Json | Set-Content $stamp -Encoding UTF8
    $copyExe
}

function Stop-QvmVm([string]$Name, [switch]$Force) {
    if ($Force) {
        $st = Get-QvmState $Name
        try { Invoke-QvmQmp $Name 'quit' | Out-Null } catch { }
        Start-Sleep -Milliseconds 800
        foreach ($id in $st.QemuPid, $st.SupervisorPid) {
            if ($id) { Stop-Process -Id $id -Force -ErrorAction SilentlyContinue }
        }
        Remove-Item (Join-Path (Get-QvmDir $Name) 'run.json') -ErrorAction SilentlyContinue
    } else {
        Invoke-QvmQmp $Name 'system_powerdown' | Out-Null    # ACPI power button
    }
}

# ---------------------------------------------------------------- USB passthrough
# Done through SPICE USB redirection: remote-viewer (spice-gtk) takes the device from Windows with the UsbDk
# driver and forwards it to QEMU's usb-redir channels. QEMU's own usb-host is not used: the Windows build's
# libusb only has the WinUSB backend, which needs Zadig-replaced drivers and crashed QEMU on HID devices.
# So passthrough needs display = spice. While a VM holds a device, the host can't use it.
function Test-QvmUsbDk { [bool](Get-Service UsbDk -ErrorAction SilentlyContinue) }

function Get-QvmUsbIds($Cfg) {
    @(@($Cfg.usbDevices) | Where-Object { $_ -and "$($_.id)" -match '^[0-9a-fA-F]{4}:[0-9a-fA-F]{4}$' } | ForEach-Object { "$($_.id)".ToLower() })
}

# Physical USB devices currently plugged into the host (composite parents only, no hubs/interfaces).
function Get-QvmHostUsbDevices {
    $seen = @{}
    foreach ($d in Get-PnpDevice -PresentOnly -ErrorAction SilentlyContinue) {
        if ($d.InstanceId -notmatch '^USB\\VID_([0-9A-F]{4})&PID_([0-9A-F]{4})\\' -or $d.InstanceId -match '&MI_') { continue }
        $id = "$($matches[1]):$($matches[2])".ToLower()
        if ($seen[$id] -or "$($d.Service)" -match 'hub') { continue }
        $seen[$id] = 1
        $desc = (Get-PnpDeviceProperty -InstanceId $d.InstanceId -KeyName 'DEVPKEY_Device_BusReportedDeviceDesc' -ErrorAction SilentlyContinue).Data
        $name = if ($desc) { "$desc" } else { "$($d.FriendlyName)" }
        [pscustomobject]@{ Id = $id; Name = $name; Status = "$($d.Status)" }
    }
}

# Sets the passthrough list and saves it. If the VM is running with the SPICE display, the viewer is reopened
# with the new list so the change is live (the VM keeps running). Returns a short status message.
function Set-QvmUsbDevices([string]$Name, $Devices) {
    $cfg = Get-QvmConfig $Name
    $new = @($Devices | Where-Object { $_ } | ForEach-Object {
        $id = "$($_.id)".ToLower()
        if ($id -notmatch '^[0-9a-f]{4}:[0-9a-f]{4}$') { throw "Invalid USB id '$id' (expected vvvv:pppp)." }
        [pscustomobject]@{ id = $id; name = "$($_.name)" }
    } | Sort-Object id -Unique)
    $cfg.usbDevices = $new
    Save-QvmConfig $cfg
    if ($new.Count -and $cfg.display -ne 'spice') { return "Saved. USB passthrough needs the 'spice' display; change Display window in General." }
    if ($new.Count -and $script:RemoteViewer) { $null = Install-QvmViewerCopy }   # one-time copy, so the VM's start isn't delayed
    if ((Get-QvmState $Name).Status -ne 'Running') { return 'Saved. Used the next time the VM starts.' }
    Restart-QvmViewer $Name
    'Applied: the viewer window was reopened with the new device list.'
}

# Closes the VM's remote-viewer and opens a new one (re-reads the USB list). The VM keeps running.
function Restart-QvmViewer([string]$Name) {
    $runFile = Join-Path (Get-QvmDir $Name) 'run.json'
    $r = Get-Content $runFile -Raw | ConvertFrom-Json
    if ($r.viewerPid) { Stop-Process -Id $r.viewerPid -Force -ErrorAction SilentlyContinue; Start-Sleep -Milliseconds 700 }
    $v = Start-QvmViewer $Name
    $r.viewerPid = if ($v) { $v.Id } else { 0 }
    $r | ConvertTo-Json | Set-Content $runFile -Encoding UTF8
}

function Set-QvmMedia([string]$Name, [int]$Drive = 0, [string]$Iso = '') {
    $id = "cdrom$Drive"
    if ($Iso) {
        Invoke-QvmQmp $Name 'blockdev-change-medium' @{ id = $id; filename = $Iso; format = 'raw'; 'read-only-mode' = 'read-only' } | Out-Null
    } else {
        Invoke-QvmQmp $Name 'eject' @{ id = $id; force = $true } | Out-Null
    }
    $cfg = Get-QvmConfig $Name
    if ($Drive -eq 0) { $cfg.iso = $Iso } else { $cfg.iso2 = $Iso }
    Save-QvmConfig $cfg
}

# The supervisor runs in a hidden PowerShell process for the VM's whole life.
function Invoke-QvmSupervisor([string]$Name) {
    $dir     = Get-QvmDir $Name
    $logs    = Join-Path $dir 'logs'
    $runFile = Join-Path $dir 'run.json'
    if (-not (Test-Path $logs)) { New-Item -ItemType Directory $logs | Out-Null }
    $supLog  = Join-Path $logs 'supervisor.log'
    function log([string]$m) { Add-Content -Path $supLog -Value "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') $m" }

    if ((Get-QvmState $Name).Running) { log 'already running; supervisor exiting'; return }
    $state = [ordered]@{ supervisorPid = $PID; qemuPid = 0; viewerPid = 0 }
    $saveState = { ([pscustomobject]$state) | ConvertTo-Json | Set-Content $runFile -Encoding UTF8 }
    & $saveState

    $viewer = $null
    # the viewer may have been reopened by Restart-QvmViewer, so also close the one recorded in run.json
    $stopViewer = {
        $ids = @(); if ($viewer) { $ids += $viewer.Id }
        try { $ids += [int](Get-Content $runFile -Raw | ConvertFrom-Json).viewerPid } catch { }
        foreach ($i in $ids | Where-Object { $_ } | Select-Object -Unique) {
            $vp = Get-Process -Id $i -ErrorAction SilentlyContinue
            if ($vp -and $vp.ProcessName -eq 'remote-viewer') { Stop-Process -Id $i -Force -ErrorAction SilentlyContinue }
        }
    }
    $wedgeRetries = 0
    try {
        while ($true) {
            $cfg = Get-QvmConfig $Name
            $argStr = Get-QvmQemuArgs $cfg
            $errLog = Join-Path $logs 'qemu-stderr.log'
            if (Test-Path $errLog) { Move-Item $errLog "$errLog.prev" -Force }
            log "starting: qemu-system-x86_64w $argStr"
            $p = Start-Process -FilePath $script:QemuExeW -ArgumentList $argStr -WorkingDirectory $dir -RedirectStandardError $errLog -PassThru
            $state.qemuPid = $p.Id; & $saveState

            $conn = Connect-QvmQmp -Port $cfg.qmpPort -TimeoutSec 30 -Process $p
            if (-not $conn) {
                if ($p.HasExited) { log "qemu exited during startup (code $($p.ExitCode)); see qemu-stderr.log"; break }
                $wedgeRetries++
                log "QMP watchdog: QEMU not responding after 30s, killing (attempt $wedgeRetries)"
                Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue
                if ($wedgeRetries -ge 4) { log 'giving up'; break }
                continue
            }
            $wedgeRetries = 0
            if ($cfg.display -eq 'spice' -and $script:RemoteViewer) {
                Start-Sleep -Milliseconds 300
                $viewer = Start-QvmViewer $Name
                if ($viewer) { $state.viewerPid = $viewer.Id; & $saveState }
            }

            $reason = try { Wait-QvmQmpShutdown $conn $p } catch { 'qemu-exited' }   # QMP stream breaks if QEMU crashes
            log "shutdown event: $reason"
            if (-not $p.WaitForExit(15000)) {
                log 'QEMU still alive 15s after shutdown, killing'
                Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue
            }
            if ($p.HasExited -and $p.ExitCode) { log "qemu exit code $($p.ExitCode)" }
            try { $conn.Client.Close() } catch { }
            & $stopViewer
            $viewer = $null; $state.viewerPid = 0

            if ($cfg.rebootWorkaround -and $reason -in 'guest-reset', 'host-qmp-system-reset') {
                log 'guest reboot -> relaunching QEMU'
                continue
            }
            break
        }
    } catch {
        log "supervisor error: $_"
    } finally {
        & $stopViewer
        Remove-Item $runFile -ErrorAction SilentlyContinue
        log 'supervisor exit'
    }
}

# ---------------------------------------------------------------- diagnostics ("Logs" in the GUI, qvm logs)
# One plain-text report with what's needed to tell a guest problem from a QEMU hang or crash:
# VM state (is QEMU's window responding, does QMP answer), config, command line, the supervisor log
# (start/stop/reboot/watchdog events), QEMU's stderr (this run and the previous one), the guest serial
# console, and Windows' own crash and hang reports for QEMU and remote-viewer.
function Get-QvmLogTail([string]$Path, [int]$Lines = 60, [scriptblock]$Filter = $null) {
    if (-not (Test-Path $Path)) { return '(none)' }
    # QEMU and the supervisor keep their logs open while the VM runs, so open with full sharing
    try {
        $fs = New-Object IO.FileStream($Path, 'Open', 'Read', 'ReadWrite, Delete')
        try { $t = (New-Object IO.StreamReader($fs, [Text.Encoding]::UTF8)).ReadToEnd() } finally { $fs.Dispose() }
    } catch { return "(can't read: $($_.Exception.Message))" }
    # serial output is a terminal stream: drop escape sequences and redraws, keep readable text
    $t = $t -replace '\x1b\[[0-9;?=]*[A-Za-z]', "`n" -replace '\x1b[()][0-9A-Za-z]', '' -replace '[\x00-\x08\x0b\x0c\x0e-\x1f]', ''
    $all = @($t -split "\r?\n" | ForEach-Object { $_.TrimEnd() } | Where-Object { $_.Trim() })
    if ($Filter) { $all = @($all | ForEach-Object $Filter | Where-Object { $_ }) }
    if (-not $all.Count) { return '(empty)' }
    $skip = [math]::Max(0, $all.Count - $Lines)
    $head = if ($skip) { "(... $skip earlier lines)`n" } else { '' }
    $head + (($all | Select-Object -Skip $skip) -join "`n")
}

function Get-QvmDiagnostics([string]$Name, [int]$EventHours = 24) {
    $dir = Get-QvmDir $Name; $logs = Join-Path $dir 'logs'
    $cfg = Get-QvmConfig $Name; $st = Get-QvmState $Name
    $sb = New-Object Text.StringBuilder
    $sec = { param($t) [void]$sb.AppendLine(''); [void]$sb.AppendLine("===== $t =====") }
    $os = Get-CimInstance Win32_OperatingSystem -ErrorAction SilentlyContinue
    $qv = try { (Get-Item $script:QemuExeW).VersionInfo.ProductVersion } catch { '?' }
    [void]$sb.AppendLine("QEMU VM Manager $script:QvmVersion diagnostics for '$Name' - $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')")
    [void]$sb.AppendLine("Windows $($os.Version) ($($os.Caption)), QEMU $qv, UsbDk $(if (Test-QvmUsbDk) { 'installed' } else { 'not installed' }), remote-viewer: $(if ($script:RemoteViewer) { $script:RemoteViewer } else { 'not found' })")

    & $sec 'State'
    [void]$sb.AppendLine("Status: $($st.Status)  supervisor pid $($st.SupervisorPid)  qemu pid $($st.QemuPid)  viewer pid $($st.ViewerPid)")
    if ($st.QemuPid) {
        $p = Get-Process -Id $st.QemuPid -ErrorAction SilentlyContinue
        if ($p) {
            [void]$sb.AppendLine("QEMU process: window responding=$($p.Responding), CPU time $([int]$p.TotalProcessorTime.TotalSeconds)s, threads $($p.Threads.Count), started $($p.StartTime.ToString('HH:mm:ss'))")
            $busy = $p.Threads | Sort-Object TotalProcessorTime -Descending | Select-Object -First 4 |
                ForEach-Object { "$($_.Id):$([int]$_.TotalProcessorTime.TotalSeconds)s/$($_.ThreadState)" }
            [void]$sb.AppendLine("Busiest threads: $($busy -join '  ')")
            $qmp = try { $r = Invoke-QvmQmp $Name 'query-status'; if ($r) { "answers, guest $($r.status)" } else { 'no reply' } } catch { "no answer ($($_.Exception.Message))" }
            [void]$sb.AppendLine("QMP monitor: $qmp")
            if (-not $p.Responding -and $qmp -like 'no*') { [void]$sb.AppendLine('=> QEMU looks hung (window and monitor both unresponsive).') }
        }
    }

    & $sec 'vm.json'
    [void]$sb.AppendLine(($cfg | ConvertTo-Json -Depth 4))
    & $sec 'QEMU command line'
    [void]$sb.AppendLine("`"$script:QemuExeW`" " + (Get-QvmQemuArgs $cfg))
    & $sec 'supervisor.log (starts, shutdown reasons, reboots, watchdog)'
    # full command lines are in the section above; keep only what changed between runs
    [void]$sb.AppendLine((Get-QvmLogTail (Join-Path $logs 'supervisor.log') 40 { if ($_ -match '^(\S+ \S+) starting: (.*)$') { $ts = $Matches[1]; $a = $Matches[2]; $m = @(); foreach ($k in '-accel \S+', '-display \S+', '-audiodev \S+', '-cpu \S+') { if ($a -match $k) { $m += $Matches[0] } }; "$ts starting ($($m -join ' '))" } else { $_ } }))
    & $sec 'qemu-stderr.log (current or last run)'
    [void]$sb.AppendLine((Get-QvmLogTail (Join-Path $logs 'qemu-stderr.log') 40))
    & $sec 'qemu-stderr.log.prev (run before that)'
    [void]$sb.AppendLine((Get-QvmLogTail (Join-Path $logs 'qemu-stderr.log.prev') 20))
    & $sec 'serial.log (guest serial console, escape codes removed)'
    # drop menu frames (box drawing only) and consecutive duplicate lines
    $script:qvmPrevLine = $null
    [void]$sb.AppendLine((Get-QvmLogTail (Join-Path $logs 'serial.log') 30 { if ($_ -match '^[\s\u2500-\u257F]*$' -or $_ -eq $script:qvmPrevLine) { $null } else { $script:qvmPrevLine = $_; $_ } }))

    & $sec "Windows crash and hang reports, last $EventHours h (QEMU, remote-viewer)"
    $ev = @(Get-WinEvent -FilterHashtable @{ LogName = 'Application'; Id = 1000, 1002; StartTime = (Get-Date).AddHours(-$EventHours) } -ErrorAction SilentlyContinue |
        Where-Object { $_.Message -match 'qemu-system|remote-viewer' } | Select-Object -First 15)
    if ($ev.Count) {
        foreach ($e in $ev) {
            $kind = if ($e.Id -eq 1000) { 'CRASH' } else { 'HANG ' }
            $m = if ($e.Id -eq 1002) { ($e.Message -split ' ')[2] + ' (Windows closed it after it stopped responding)' } else {
                ($e.Message -split "`r?`n" | Where-Object { $_ -match 'Faulting (application name|module name)|Exception code' } | ForEach-Object { ($_.Trim() -replace ', time stamp: \S+', '') }) -join ' | ' }
            [void]$sb.AppendLine("$($e.TimeCreated.ToString('yyyy-MM-dd HH:mm:ss')) $kind  $m")
        }
    } else { [void]$sb.AppendLine('(none)') }
    $sb.ToString().TrimEnd()
}

# ---------------------------------------------------------------- snapshots (offline, qcow2 internal)
function Get-QvmSnapshots([string]$Name) {
    $cfg = Get-QvmConfig $Name
    $info = & $script:QemuImg info -U --output=json (Join-Path (Get-QvmDir $Name) $cfg.disk) | Out-String | ConvertFrom-Json
    foreach ($s in @($info.snapshots)) {
        if ($s) { [pscustomobject]@{ Name = $s.name; Date = [DateTimeOffset]::FromUnixTimeSeconds([int64]$s.'date-sec').LocalDateTime } }
    }
}

function New-QvmSnapshot([string]$Name, [string]$Tag) {
    Assert-QvmStopped $Name
    if ($Tag -notmatch '^[A-Za-z0-9._-]+$') { throw 'Snapshot name: letters, digits, . _ - only.' }
    $dir = Get-QvmDir $Name; $cfg = Get-QvmConfig $Name
    Invoke-QemuImg snapshot -c $Tag (Join-Path $dir $cfg.disk)
    $vars = Join-Path $dir 'efivars.fd'
    if (Test-Path $vars) { Copy-Item $vars (Join-Path $dir "snapshots\$Tag.efivars.fd") -Force }
}

function Restore-QvmSnapshot([string]$Name, [string]$Tag) {
    Assert-QvmStopped $Name
    $dir = Get-QvmDir $Name; $cfg = Get-QvmConfig $Name
    Invoke-QemuImg snapshot -a $Tag (Join-Path $dir $cfg.disk)
    $v = Join-Path $dir "snapshots\$Tag.efivars.fd"
    if (Test-Path $v) { Copy-Item $v (Join-Path $dir 'efivars.fd') -Force }
}

function Remove-QvmSnapshot([string]$Name, [string]$Tag) {
    Assert-QvmStopped $Name
    $dir = Get-QvmDir $Name; $cfg = Get-QvmConfig $Name
    Invoke-QemuImg snapshot -d $Tag (Join-Path $dir $cfg.disk)
    Remove-Item (Join-Path $dir "snapshots\$Tag.efivars.fd") -ErrorAction SilentlyContinue
}
