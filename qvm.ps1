<#
qvm - minimal QEMU (WHPX) virtual machine manager for Windows.

  qvm list
  qvm new <name> [-Os linux|windows|other] [-Iso path] [-Iso2 path] [-DiskGB n] [-MemoryMB n] [-Cpus n]
                 [-Preallocate] [-Location D:\VMs] [-ImportDisk file.vmdk|vhdx|vdi|qcow2|img]
                                                # -Preallocate reserves the full disk size now (default: grows on demand)
                                                # -Location = folder for this VM (default: the default VM folder)
  qvm import-vmx <file.vmx> [-Name name] [-Location folder] [-Preallocate]   # convert a VMware VM
  qvm move <name> <folder>                      # move a VM (disk + settings) to another folder/drive
  qvm folders                                   # list VM folders (* = default)
  qvm folders add|remove|default <folder>       # remove only unlists; nothing is deleted
  qvm start <name>          qvm console <name>
  qvm stop <name>           (ACPI shutdown)       qvm kill <name>   (power off)
  qvm reset <name>          qvm pause <name>      qvm resume <name>
  qvm iso <name> [path] [-Drive 0|1]            # swap / eject CD while running
  qvm set <name> key=value [key=value ...]      # e.g. qvm set deb12 memoryMB=8192 display=spice
  qvm config <name>         qvm args <name>     # show config / QEMU command line
  qvm logs <name>                               # diagnostics: state, logs, Windows crash/hang reports
  qvm snap <name> [list|create|revert|delete] [tag]
  qvm usb                                       # list host USB devices (vvvv:pppp ids)
  qvm usb <name> [list|add|remove] [vvvv:pppp]  # USB passthrough (needs UsbDk + display=spice; live if running)
  qvm delete <name>         (moves the VM folder to the Recycle Bin)
  qvm gui
#>
param(
    [Parameter(Position = 0)][string]$Command = 'help',
    [Parameter(Position = 1)][string]$Target,
    [Parameter(Position = 2, ValueFromRemainingArguments = $true)][string[]]$Rest,
    [ValidateSet('linux', 'windows', 'other')][string]$Os = 'linux',
    [string]$Iso = '', [string]$Iso2 = '', [int]$DiskGB = 0, [int]$MemoryMB = 0, [int]$Cpus = 0,
    [string]$ImportDisk = '', [string]$Name = '', [int]$Drive = 0,
    [switch]$Preallocate, [string]$Location = ''
)
. (Join-Path $PSScriptRoot 'qvm-core.ps1')

function Need([string]$v) { if (-not $v) { throw "Missing VM name. Try: qvm help" } }

try {
    switch ($Command.ToLower()) {
        'list' {
            Get-QvmList | ForEach-Object {
                $st = Get-QvmState $_.name
                [pscustomobject]@{ Name = $_.name; OS = $_.os; Status = $st.Status; CPUs = $_.cpus; MemoryMB = $_.memoryMB; DiskGB = $_.diskGB; Alloc = $(if ($_.preallocate) { 'pre' } else { 'dynamic' }); Display = $_.display; Folder = $_.location }
            } | Format-Table -AutoSize
        }
        'new'        { Need $Target; New-QvmVm -Name $Target -Os $Os -Iso $Iso -Iso2 $Iso2 -DiskGB $DiskGB -MemoryMB $MemoryMB -Cpus $Cpus -ImportDisk $ImportDisk -Location $Location -Overrides @{ preallocate = [bool]$Preallocate } | Format-List }
        'import-vmx' { Need $Target; Import-QvmVmx -VmxPath $Target -Name $Name -Location $Location -Preallocate:$Preallocate | Format-List }
        'move'       { Need $Target; if (-not $Rest) { throw 'Usage: qvm move <name> <folder>' }; Move-QvmVm $Target $Rest[0] }
        'folders' {
            $folderArg = $Rest | Select-Object -First 1
            switch ("$Target".ToLower()) {
                'add'     { "Added $(Add-QvmFolder $folderArg)" }
                'remove'  { Remove-QvmFolder $folderArg; "Removed $folderArg from the list (files untouched)." }
                'default' { Set-QvmDefaultFolder $folderArg; "Default VM folder: $((Get-QvmSettings).defaultVmFolder)" }
                default   {
                    $s = Get-QvmSettings
                    foreach ($f in $s.vmFolders) {
                        $mark = if ($f -eq $s.defaultVmFolder) { '*' } else { ' ' }
                        $free = try { "$(Get-QvmFreeGB $f) GB free" } catch { 'drive not available' }
                        "$mark $f  ($free)"
                    }
                }
            }
        }
        'start'      { Need $Target; Start-QvmVm $Target; "Starting '$Target'..." }
        'run'        { Need $Target; Invoke-QvmSupervisor $Target }   # internal: used by start
        'console'    { Need $Target; $null = Start-QvmViewer $Target }
        'stop'       { Need $Target; Stop-QvmVm $Target; "ACPI shutdown sent to '$Target'." }
        'kill'       { Need $Target; Stop-QvmVm $Target -Force; "'$Target' powered off." }
        'reset'      { Need $Target; Invoke-QvmQmp $Target 'system_reset' | Out-Null }
        'pause'      { Need $Target; Invoke-QvmQmp $Target 'stop' | Out-Null }
        'resume'     { Need $Target; Invoke-QvmQmp $Target 'cont' | Out-Null }
        'iso'        { Need $Target; Set-QvmMedia -Name $Target -Drive $Drive -Iso ($Rest | Select-Object -First 1) }
        'config'     { Need $Target; Get-QvmConfig $Target | Format-List }
        'args'       { Need $Target; "`"$QemuExe`" " + (Get-QvmQemuArgs (Get-QvmConfig $Target)) }
        'logs'       { Need $Target; Get-QvmDiagnostics $Target }
        'set' {
            Need $Target
            $vals = @{}
            $cfg = Get-QvmConfig $Target
            foreach ($pair in $Rest) {
                $k, $v = $pair -split '=', 2
                $cur = $cfg.$k
                if ($null -eq $cur -and -not ($cfg.PSObject.Properties.Name -contains $k)) { throw "Unknown setting '$k'." }
                $vals[$k] = if ($cur -is [bool]) { $v -in 'true', '1', 'yes', 'on' } elseif ($cur -is [int] -or $cur -is [long]) { [int]$v } else { $v }
            }
            Set-QvmConfig $Target $vals
            Get-QvmConfig $Target | Format-List
        }
        'snap' {
            Need $Target
            $action = if ($Rest) { $Rest[0] } else { 'list' }
            $tag = if ($Rest.Count -gt 1) { $Rest[1] } else { '' }
            switch ($action) {
                'list'    { Get-QvmSnapshots $Target | Format-Table -AutoSize }
                'create'  { if (-not $tag) { $tag = Get-Date -Format 'yyyyMMdd-HHmmss' }; New-QvmSnapshot $Target $tag; "Snapshot '$tag' created." }
                'revert'  { Restore-QvmSnapshot $Target $tag; "Reverted to '$tag'." }
                'delete'  { Remove-QvmSnapshot $Target $tag; "Snapshot '$tag' deleted." }
                default   { throw "Unknown snap action '$action'." }
            }
        }
        'usb' {
            if (-not (Test-QvmUsbDk)) { Write-Host 'Note: UsbDk is not installed, so passthrough will not work yet (winget install daynix.UsbDk).' -ForegroundColor Yellow }
            if (-not $Target) { Get-QvmHostUsbDevices | Format-Table Id, Name, Status -AutoSize; break }
            $cfg = Get-QvmConfig $Target
            $cur = @(@($cfg.usbDevices) | Where-Object { $_ })
            $action = if ($Rest) { $Rest[0] } else { 'list' }
            $usbId = if ($Rest.Count -gt 1) { $Rest[1].ToLower() } else { '' }
            switch ($action) {
                'list'   { if ($cur) { $cur | Format-Table id, name -AutoSize } else { "No USB devices passed through to '$Target'." } }
                'add'    {
                    if (-not $usbId) { throw 'Usage: qvm usb <name> add vvvv:pppp' }
                    $hostDev = Get-QvmHostUsbDevices | Where-Object Id -eq $usbId | Select-Object -First 1
                    $devName = if ($hostDev) { $hostDev.Name } else { $usbId }
                    "Passing $usbId ($devName) through to '$Target'."
                    Set-QvmUsbDevices $Target (@($cur) + [pscustomobject]@{ id = $usbId; name = $devName })
                }
                'remove' {
                    if (-not $usbId) { throw 'Usage: qvm usb <name> remove vvvv:pppp' }
                    "Removing $usbId from '$Target'."
                    Set-QvmUsbDevices $Target @($cur | Where-Object { "$($_.id)" -ne $usbId })
                }
                default  { throw "Unknown usb action '$action'." }
            }
        }
        'delete' { Need $Target; Remove-QvmVm $Target; "'$Target' moved to the Recycle Bin." }
        'gui'    { Start-Process powershell.exe -WindowStyle Hidden -ArgumentList "-NoProfile -ExecutionPolicy Bypass -STA -File `"$(Join-Path $PSScriptRoot 'QemuManager.ps1')`"" }
        default  { $lines = Get-Content $PSCommandPath; ($lines[1..([array]::IndexOf($lines, '#>') - 1)]) -join "`n" }
    }
} catch {
    Write-Host "qvm: $($_.Exception.Message)" -ForegroundColor Red
    exit 1
}
