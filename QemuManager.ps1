# QemuManager.ps1 - WinForms front-end for qvm (QEMU + WHPX). Run with: powershell -STA -File QemuManager.ps1
Add-Type -AssemblyName System.Windows.Forms, System.Drawing
[Windows.Forms.Application]::EnableVisualStyles()
. (Join-Path $PSScriptRoot 'qvm-core.ps1')

$AppTitle = 'QEMU VM Manager'
$UiFont = New-Object Drawing.Font('Segoe UI', 9)
$TotalMemMB = [int]((Get-CimInstance Win32_ComputerSystem).TotalPhysicalMemory / 1MB)
$LogicalCpus = [Environment]::ProcessorCount
$AppIcon = try { [Drawing.Icon]::ExtractAssociatedIcon($QemuExeW) } catch { $null }

function Show-Err($e) { [void][Windows.Forms.MessageBox]::Show("$e", $AppTitle, 'OK', 'Error') }
function Ask([string]$msg) { [Windows.Forms.MessageBox]::Show($msg, $AppTitle, 'YesNo', 'Question') -eq 'Yes' }

function ConvertTo-PsLiteral($v) {
    if ($v -is [bool]) { if ($v) { '$true' } else { '$false' } }
    elseif ($v -is [int] -or $v -is [long] -or $v -is [decimal]) { "$v" }
    else { "'" + ("$v" -replace "'", "''") + "'" }
}

# Runs a script in a visible PowerShell window (used for long disk conversions so progress is visible).
function Start-ConsoleJob([string]$Body) {
    $core = Join-Path $script:QvmRoot 'qvm-core.ps1'
    $script = "`$Host.UI.RawUI.WindowTitle = 'QEMU VM Manager - preparing disk'; . '$core'; try { $Body; Write-Host 'Done.' -ForegroundColor Green } catch { Write-Host `$_ -ForegroundColor Red }; Read-Host 'Press Enter to close'"
    $enc = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($script))
    Start-Process powershell.exe -ArgumentList "-NoProfile -ExecutionPolicy Bypass -EncodedCommand $enc"
}

function Select-Folder([string]$Description, [string]$Start = '') {
    $d = New-Object Windows.Forms.FolderBrowserDialog
    $d.Description = $Description; $d.ShowNewFolderButton = $true
    if ($Start -and (Test-Path $Start)) { $d.SelectedPath = $Start }
    if ($d.ShowDialog() -eq 'OK') { $d.SelectedPath } else { $null }
}

function Browse-Folder($tb) {
    $b = New-Object Windows.Forms.Button; $b.Text = '...'; $b.Width = 34
    $b.Tag = $tb
    $b.Add_Click({ param($s, $e) $p = Select-Folder 'Folder where the VM (its disk and settings) will be stored' $s.Tag.Text; if ($p) { $s.Tag.Text = $p } })
    $b
}

# ---------------------------------------------------------------- VM folders dialog
function Show-Folders {
    $f = New-Object Windows.Forms.Form
    $f.Text = 'VM folders'; $f.Size = '560,340'; $f.StartPosition = 'CenterParent'; $f.Font = $UiFont
    $f.MinimizeBox = $false; $f.ShowInTaskbar = $false
    if ($AppIcon) { $f.Icon = $AppIcon }
    $note = New-Object Windows.Forms.Label; $note.Dock = 'Top'; $note.AutoSize = $true; $note.Padding = '6,6,6,6'; $note.ForeColor = [Drawing.Color]::DimGray
    $note.Text = "VMs are listed from these folders (each VM is a subfolder). New VMs go to the default folder unless you pick another.`nRemoving a folder only hides its VMs from the list; nothing is deleted."
    $lb = New-Object Windows.Forms.ListBox; $lb.Dock = 'Fill'; $lb.IntegralHeight = $false
    $panel = New-Object Windows.Forms.FlowLayoutPanel; $panel.Dock = 'Bottom'; $panel.AutoSize = $true; $panel.Padding = '6,6,6,6'
    $f.Controls.Add($lb); $f.Controls.Add($panel); $f.Controls.Add($note)
    $reload = {
        $lb.Items.Clear(); $s = Get-QvmSettings
        foreach ($x in $s.vmFolders) {
            $free = try { "$(Get-QvmFreeGB $x) GB free" } catch { 'drive not available' }
            [void]$lb.Items.Add($(if ($x -eq $s.defaultVmFolder) { "$x   [default]   ($free)" } else { "$x   ($free)" }))
        }
    }
    $selPath = { if ($lb.SelectedItem) { ($lb.SelectedItem -split '   ')[0] } }
    $mk = { param($text, $action) $b = New-Object Windows.Forms.Button; $b.Text = $text; $b.AutoSize = $true; $b.Add_Click($action); $panel.Controls.Add($b) }
    & $mk 'Add folder...' { $p = Select-Folder 'Add a folder that contains (or will contain) VMs'; if ($p) { try { $null = Add-QvmFolder $p } catch { Show-Err $_.Exception.Message }; & $reload } }
    & $mk 'Set as default' { $p = & $selPath; if ($p) { try { Set-QvmDefaultFolder $p } catch { Show-Err $_.Exception.Message }; & $reload } }
    & $mk 'Remove from list' { $p = & $selPath; if ($p) { try { Remove-QvmFolder $p } catch { Show-Err $_.Exception.Message }; & $reload } }
    & $mk 'Close' { $f.Close() }
    & $reload
    [void]$f.ShowDialog()
}

# ---------------------------------------------------------------- VM editor dialog
function Show-VmEditor($Cfg) {
    $isNew = -not $Cfg
    $c = if ($isNew) { [pscustomobject](New-QvmDefaultConfig 'new-vm' 'linux') } else { $Cfg }

    $f = New-Object Windows.Forms.Form
    $f.Text = if ($isNew) { 'New virtual machine' } else { "Settings - $($c.name)" }
    $f.StartPosition = 'CenterParent'; $f.FormBorderStyle = 'FixedDialog'
    $f.MaximizeBox = $false; $f.MinimizeBox = $false; $f.ShowInTaskbar = $false
    $f.AutoSize = $true; $f.AutoSizeMode = 'GrowAndShrink'; $f.Font = $UiFont
    if ($AppIcon) { $f.Icon = $AppIcon }

    # outer: [General content | tabs (General, Devices)] above the OK/Cancel row
    $outer = New-Object Windows.Forms.TableLayoutPanel
    $outer.ColumnCount = 1; $outer.AutoSize = $true; $outer.Padding = '6,6,6,6'
    $f.Controls.Add($outer)
    $t = New-Object Windows.Forms.TableLayoutPanel
    $t.ColumnCount = 3; $t.AutoSize = $true; $t.Padding = '10,10,10,10'; $t.Font = $UiFont
    $script:row = 0
    function AddRow([string]$label, $ctrl, $extra = $null) {
        $l = New-Object Windows.Forms.Label
        $l.Text = $label; $l.AutoSize = $true; $l.Anchor = 'Left'; $l.Margin = '3,6,10,3'
        $t.Controls.Add($l, 0, $script:row)
        if ($ctrl.Width -lt 340 -and -not ($ctrl -is [Windows.Forms.CheckBox])) { $ctrl.Width = 340 }
        $t.Controls.Add($ctrl, 1, $script:row)
        if ($extra) { $t.Controls.Add($extra, 2, $script:row) }
        $script:row++
    }
    function Combo($items, $sel) {
        $x = New-Object Windows.Forms.ComboBox; $x.DropDownStyle = 'DropDownList'
        [void]$x.Items.AddRange([object[]]$items); $x.SelectedItem = "$sel"; $x
    }
    function Num([int]$min, [int]$max, [int]$val, [int]$inc = 1) {
        $n = New-Object Windows.Forms.NumericUpDown; $n.Minimum = $min; $n.Maximum = $max
        $n.Increment = $inc; $n.Value = [math]::Min([math]::Max($val, $min), $max); $n
    }
    function Txt($v) { $x = New-Object Windows.Forms.TextBox; $x.Text = "$v"; $x }
    function Browse($tb, [string]$filter) {
        $b = New-Object Windows.Forms.Button; $b.Text = '...'; $b.Width = 34
        $b.Add_Click({
            $d = New-Object Windows.Forms.OpenFileDialog; $d.Filter = $filter
            if ($tb.Text -and (Test-Path (Split-Path $tb.Text -Parent) -ErrorAction SilentlyContinue)) { $d.InitialDirectory = Split-Path $tb.Text -Parent }
            if ($d.ShowDialog() -eq 'OK') { $tb.Text = $d.FileName }
        }.GetNewClosure())
        $b
    }
    $isoFilter  = 'Disc images (*.iso;*.img)|*.iso;*.img|All files (*.*)|*.*'
    $diskFilter = 'Virtual disks (*.vmdk;*.vhdx;*.vhd;*.vdi;*.qcow2;*.img;*.raw)|*.vmdk;*.vhdx;*.vhd;*.vdi;*.qcow2;*.img;*.raw|All files (*.*)|*.*'

    $tbName = Txt $(if ($isNew) { '' } else { $c.name }); $tbName.ReadOnly = -not $isNew
    AddRow 'Name' $tbName
    if ($isNew) {
        $tbLoc = Txt (Get-QvmSettings).defaultVmFolder
        AddRow 'Store VM in folder' $tbLoc (Browse-Folder $tbLoc)
    } else {
        $tbLoc = Txt (Split-Path (Get-QvmDir $c.name) -Parent); $tbLoc.ReadOnly = $true
        AddRow 'Stored in (use Move...)' $tbLoc
    }
    $cbOs = Combo @('linux', 'windows', 'other') $c.os;               AddRow 'Guest type' $cbOs
    $tbIso = Txt $c.iso;                                              AddRow 'Install ISO' $tbIso (Browse $tbIso $isoFilter)
    $tbIso2 = Txt $c.iso2;                                            AddRow 'Second CD (drivers)' $tbIso2 (Browse $tbIso2 $isoFilter)
    if ($isNew) { $tbImport = Txt '';                                 AddRow 'Use existing disk' $tbImport (Browse $tbImport $diskFilter) }
    $nuMem = Num 256 $TotalMemMB ([int]$c.memoryMB) 512;              AddRow 'Memory (MB)' $nuMem
    $nuCpu = Num 1 $LogicalCpus ([int]$c.cpus);                       AddRow "vCPUs (host has $LogicalCpus)" $nuCpu
    $nuDisk = Num $(if ($isNew) { 1 } else { [int]$c.diskGB }) 8192 ([int]$c.diskGB) 8
    AddRow $(if ($isNew) { 'Disk size (GB)' } else { 'Disk size (GB, grow only)' }) $nuDisk
    $allocItems = @('Dynamic - grows as the guest uses space', 'Pre-allocated - reserve the full size on disk now')
    $cbAlloc = Combo $allocItems $allocItems[[int][bool]$c.preallocate]
    $cbAlloc.Enabled = $isNew
    AddRow $(if ($isNew) { 'Disk allocation' } else { 'Disk allocation (fixed)' }) $cbAlloc
    $cbFw = Combo @('uefi', 'bios') $c.firmware;                      AddRow 'Firmware' $cbFw
    $cbBus = Combo @('virtio', 'nvme', 'sata') $c.diskBus;            AddRow 'Disk controller' $cbBus
    $cbNet = Combo @('virtio', 'e1000e', 'e1000', 'none') $c.net;     AddRow 'Network adapter (NAT)' $cbNet
    $tbFwd = Txt $c.portForwards;                                     AddRow 'Port forwards' $tbFwd
    $cbGpu = Combo @('virtio', 'std', 'qxl', 'virtio-gl') $c.gpu;     AddRow 'Graphics' $cbGpu
    $cbDisp = Combo @('gtk', 'sdl', 'spice') $c.display;              AddRow 'Display window' $cbDisp
    $chkAudio = New-Object Windows.Forms.CheckBox; $chkAudio.Text = 'Sound card (Intel HDA)'; $chkAudio.AutoSize = $true; $chkAudio.Checked = [bool]$c.audio
    AddRow 'Audio' $chkAudio
    $chkReboot = New-Object Windows.Forms.CheckBox; $chkReboot.Text = 'Relaunch QEMU on guest reboot (WHPX workaround)'; $chkReboot.AutoSize = $true; $chkReboot.Checked = [bool]$c.rebootWorkaround
    AddRow 'Reboot' $chkReboot
    $tbCpuModel = Txt $c.cpuModel;                                    AddRow 'CPU model' $tbCpuModel
    $tbExtra = Txt $c.extraArgs;                                      AddRow 'Extra QEMU args' $tbExtra

    $hint = New-Object Windows.Forms.Label
    $hint.AutoSize = $true; $hint.MaximumSize = '520,0'; $hint.ForeColor = [Drawing.Color]::DimGray; $hint.Margin = '3,10,3,3'
    $hint.Text = "Port forwards: comma-separated, e.g. tcp::2222-:22,tcp::8080-:80   |   The host is 10.0.2.2 inside the guest.`n" +
                 "Windows guests: NVMe + e1000e + std VGA work without extra drivers. Put virtio-win.iso in 'Second CD' for virtio/qxl drivers and guest tools.`n" +
                 "Display 'spice' opens remote-viewer (clipboard + auto-resize with spice-vdagent / spice-guest-tools in the guest).`n" +
                 "Graphics 'virtio-gl' = experimental 3D for Linux guests (uses the SDL window)."
    $t.Controls.Add($hint, 0, $script:row); $t.SetColumnSpan($hint, 3); $script:row++

    $btns = New-Object Windows.Forms.FlowLayoutPanel; $btns.FlowDirection = 'RightToLeft'; $btns.AutoSize = $true; $btns.Dock = 'Fill'
    $ok = New-Object Windows.Forms.Button; $ok.Text = $(if ($isNew) { 'Create' } else { 'Save' }); $ok.DialogResult = 'OK'
    $cancel = New-Object Windows.Forms.Button; $cancel.Text = 'Cancel'; $cancel.DialogResult = 'Cancel'
    $btns.Controls.AddRange(@($cancel, $ok))
    $f.AcceptButton = $ok; $f.CancelButton = $cancel

    $script:usbDirty = $false
    if ($isNew) {
        $outer.Controls.Add($t, 0, 0)
    } else {
        # ---- Devices tab: USB passthrough (checked = the VM gets the device)
        $tabs = New-Object Windows.Forms.TabControl
        $sz = $t.GetPreferredSize([Drawing.Size]::Empty)
        $tabs.Size = New-Object Drawing.Size(($sz.Width + 20), ($sz.Height + 40))
        $pgGen = New-Object Windows.Forms.TabPage; $pgGen.Text = 'General'; $pgGen.AutoScroll = $true
        $pgDev = New-Object Windows.Forms.TabPage; $pgDev.Text = 'Devices'
        $pgGen.Controls.Add($t)
        [void]$tabs.TabPages.Add($pgGen); [void]$tabs.TabPages.Add($pgDev)
        $outer.Controls.Add($tabs, 0, 0)

        $dp = New-Object Windows.Forms.TableLayoutPanel
        $dp.Dock = 'Fill'; $dp.ColumnCount = 1; $dp.Padding = '10,10,10,10'
        $pgDev.Controls.Add($dp)
        $lblUsb = New-Object Windows.Forms.Label; $lblUsb.AutoSize = $true; $lblUsb.MaximumSize = New-Object Drawing.Size(($sz.Width - 20), 0)
        $lblUsb.Text = "USB devices plugged into this PC. Checked devices are passed through to this VM: the guest gets the device and Windows can't use it until the VM releases it.`n" +
                       "If the VM is running, Apply reopens its viewer window with the new list. Don't pass through the keyboard or mouse you're using."
        [void]$dp.Controls.Add($lblUsb)
        $warnRows = 0
        if ($c.display -ne 'spice') {
            # passthrough goes through the SPICE viewer (remote-viewer + UsbDk)
            $sp = New-Object Windows.Forms.FlowLayoutPanel; $sp.AutoSize = $true; $sp.Margin = '0,8,0,0'
            $ls = New-Object Windows.Forms.Label; $ls.AutoSize = $true; $ls.ForeColor = [Drawing.Color]::DarkRed; $ls.Margin = '3,7,6,3'
            $ls.Text = "USB passthrough needs Display window = spice (it's '$($c.display)')."
            $bs = New-Object Windows.Forms.Button; $bs.Text = 'Use SPICE display'; $bs.AutoSize = $true
            $bs.Add_Click({
                if (-not $t.Enabled) { Show-Err 'Shut the VM down first to change the display.'; return }
                $cbDisp.SelectedItem = 'spice'; $ls.Text = 'Display set to spice. Press Save to keep it.'; $ls.ForeColor = [Drawing.Color]::DarkGreen; $bs.Enabled = $false
            })
            if (-not $script:RemoteViewer) { $ls.Text += ' Also install virt-viewer: winget install RedHat.VirtViewer' }
            $sp.Controls.AddRange(@($ls, $bs)); [void]$dp.Controls.Add($sp); $warnRows++
        }
        if (-not (Test-QvmUsbDk)) {
            $warn = New-Object Windows.Forms.FlowLayoutPanel; $warn.AutoSize = $true; $warn.Margin = '0,8,0,0'
            $lw = New-Object Windows.Forms.Label; $lw.AutoSize = $true; $lw.ForeColor = [Drawing.Color]::DarkRed; $lw.Margin = '3,7,6,3'
            $lw.Text = 'USB passthrough needs the UsbDk driver, which is not installed.'
            $bw = New-Object Windows.Forms.Button; $bw.Text = 'Install UsbDk...'; $bw.AutoSize = $true
            $bw.Add_Click({
                Start-Process powershell.exe -ArgumentList '-NoProfile -Command "winget install --id daynix.UsbDk -e --accept-package-agreements --accept-source-agreements; Write-Host; Read-Host ''Done. Press Enter to close''"'
            })
            $warn.Controls.AddRange(@($lw, $bw)); [void]$dp.Controls.Add($warn); $warnRows++
        }
        $clb = New-Object Windows.Forms.CheckedListBox
        $clb.Dock = 'Fill'; $clb.CheckOnClick = $true; $clb.IntegralHeight = $false; $clb.Margin = '3,8,3,3'
        [void]$dp.Controls.Add($clb)
        [void]$dp.RowStyles.Add((New-Object Windows.Forms.RowStyle 'AutoSize'))
        for ($i = 0; $i -lt $warnRows; $i++) { [void]$dp.RowStyles.Add((New-Object Windows.Forms.RowStyle 'AutoSize')) }
        [void]$dp.RowStyles.Add((New-Object Windows.Forms.RowStyle 'Percent', 100))
        $devBtns = New-Object Windows.Forms.FlowLayoutPanel; $devBtns.AutoSize = $true; $devBtns.Dock = 'Fill'
        $bApply = New-Object Windows.Forms.Button; $bApply.Text = 'Apply'; $bApply.Enabled = $false
        $bRefresh = New-Object Windows.Forms.Button; $bRefresh.Text = 'Refresh'
        $lblDevStatus = New-Object Windows.Forms.Label; $lblDevStatus.AutoSize = $true; $lblDevStatus.Margin = '6,8,3,3'; $lblDevStatus.ForeColor = [Drawing.Color]::DimGray
        $devBtns.Controls.AddRange(@($bApply, $bRefresh, $lblDevStatus))
        [void]$dp.Controls.Add($devBtns)
        [void]$dp.RowStyles.Add((New-Object Windows.Forms.RowStyle 'AutoSize'))

        $script:usbRows = New-Object Collections.ArrayList
        function Update-UsbList {
            $clb.Items.Clear(); $script:usbRows.Clear()
            $saved = @(@((Get-QvmConfig $c.name).usbDevices) | Where-Object { $_ })
            $savedIds = @($saved | ForEach-Object { "$($_.id)".ToLower() })
            $hostDevs = @(Get-QvmHostUsbDevices)
            foreach ($d in $hostDevs) {
                [void]$script:usbRows.Add([pscustomobject]@{ id = $d.Id; name = $d.Name })
                [void]$clb.Items.Add("$($d.Name)   [$($d.Id)]", ($savedIds -contains $d.Id))
            }
            foreach ($s in $saved) {
                $sid = "$($s.id)".ToLower()
                if (@($hostDevs | Where-Object { $_.Id -eq $sid }).Count) { continue }
                [void]$script:usbRows.Add([pscustomobject]@{ id = $sid; name = "$($s.name)" })
                [void]$clb.Items.Add("$($s.name)   [$sid]   (not seen: unplugged or held by the VM)", $true)
            }
            $script:usbDirty = $false; $bApply.Enabled = $false
        }
        function Save-UsbSelection {
            $sel = @(for ($i = 0; $i -lt $clb.Items.Count; $i++) { if ($clb.GetItemChecked($i)) { $script:usbRows[$i] } })
            $lblDevStatus.Text = Set-QvmUsbDevices $c.name $sel
            $script:usbDirty = $false; $bApply.Enabled = $false
        }
        # ItemCheck fires before the check state changes, so enable Apply afterwards
        $clb.Add_ItemCheck({ $script:usbDirty = $true; $bApply.Enabled = $true; $lblDevStatus.Text = '' })
        $bApply.Add_Click({ try { Save-UsbSelection } catch { Show-Err $_.Exception.Message } })
        $bRefresh.Add_Click({ $f.Cursor = 'WaitCursor'; try { Update-UsbList; $lblDevStatus.Text = '' } finally { $f.Cursor = 'Default' } })
        Update-UsbList
        if ((Get-QvmState $c.name).Running) {
            # General settings need the VM shut down; devices can change live
            $t.Enabled = $false; $pgGen.Text = 'General (shut down to edit)'; $tabs.SelectedTab = $pgDev
        }
    }
    $outer.Controls.Add($btns, 0, 1)

    if ($isNew) {
        $cbOs.Add_SelectedIndexChanged({
            $d = New-QvmDefaultConfig 'x' $cbOs.SelectedItem
            $cbFw.SelectedItem = $d.firmware; $cbBus.SelectedItem = $d.diskBus; $cbNet.SelectedItem = $d.net
            $cbGpu.SelectedItem = $d.gpu; $nuMem.Value = [math]::Min($d.memoryMB, $nuMem.Maximum); $nuCpu.Value = [math]::Min($d.cpus, $nuCpu.Maximum)
            $nuDisk.Value = $d.diskGB
        })
    }
    $ok.Add_Click({
        if ($isNew -and -not (Test-QvmName $tbName.Text.Trim())) {
            Show-Err 'Name: letters, digits, . _ - only (no spaces).'; $f.DialogResult = 'None'; return
        }
        if ($isNew -and @(Get-QvmList | Where-Object { $_.name -eq $tbName.Text.Trim() }).Count) { Show-Err 'A VM with that name already exists.'; $f.DialogResult = 'None'; return }
        if ($isNew) {
            try { $loc = Resolve-QvmFolder $tbLoc.Text.Trim(); $free = Get-QvmFreeGB $loc }
            catch { Show-Err "Folder: $($_.Exception.Message)"; $f.DialogResult = 'None'; return }
            if ($cbAlloc.SelectedIndex -eq 1 -and -not $tbImport.Text.Trim() -and $nuDisk.Value -ge $free) {
                Show-Err "Not enough free space to pre-allocate $($nuDisk.Value) GB in $loc ($free GB free)."; $f.DialogResult = 'None'; return
            }
        }
        foreach ($p in $tbIso.Text, $tbIso2.Text) { if ($p.Trim() -and -not (Test-Path $p.Trim())) { Show-Err "File not found: $p"; $f.DialogResult = 'None'; return } }
        if ($tbExtra.Text -match '[;&|`]') { Show-Err 'Extra args may not contain ; & | or backticks.'; $f.DialogResult = 'None'; return }
        if ($script:usbDirty) {
            try { Save-UsbSelection } catch { Show-Err $_.Exception.Message; $f.DialogResult = 'None'; return }
        }
    })

    if ($f.ShowDialog() -ne 'OK') { return $null }
    $v = @{
        os = "$($cbOs.SelectedItem)"; iso = $tbIso.Text.Trim(); iso2 = $tbIso2.Text.Trim()
        memoryMB = [int]$nuMem.Value; cpus = [int]$nuCpu.Value; diskGB = [int]$nuDisk.Value
        firmware = "$($cbFw.SelectedItem)"; diskBus = "$($cbBus.SelectedItem)"; net = "$($cbNet.SelectedItem)"
        portForwards = $tbFwd.Text.Trim(); gpu = "$($cbGpu.SelectedItem)"; display = "$($cbDisp.SelectedItem)"
        audio = $chkAudio.Checked; rebootWorkaround = $chkReboot.Checked
        cpuModel = $(if ($tbCpuModel.Text.Trim()) { $tbCpuModel.Text.Trim() } else { 'host' }); extraArgs = $tbExtra.Text.Trim()
    }
    if ($isNew) { $v.name = $tbName.Text.Trim(); $v.importDisk = $tbImport.Text.Trim(); $v.preallocate = ($cbAlloc.SelectedIndex -eq 1); $v.location = Resolve-QvmFolder $tbLoc.Text.Trim(); return $v }
    # existing VM: return only what changed on the General tab (devices are saved separately, even while running)
    foreach ($k in @($v.Keys)) { if ("$($c.$k)" -eq "$($v[$k])") { $v.Remove($k) } }
    if ($v.Count) { $v } else { $null }
}

# ---------------------------------------------------------------- snapshots dialog
function Show-Snapshots([string]$Name) {
    $f = New-Object Windows.Forms.Form
    $f.Text = "Snapshots - $Name"; $f.Size = '520,380'; $f.StartPosition = 'CenterParent'; $f.Font = $UiFont
    $f.MinimizeBox = $false; $f.ShowInTaskbar = $false
    if ($AppIcon) { $f.Icon = $AppIcon }
    $lvS = New-Object Windows.Forms.ListView
    $lvS.View = 'Details'; $lvS.FullRowSelect = $true; $lvS.MultiSelect = $false; $lvS.HideSelection = $false; $lvS.Dock = 'Fill'
    [void]$lvS.Columns.Add('Snapshot', 220); [void]$lvS.Columns.Add('Taken', 200)
    $panel = New-Object Windows.Forms.FlowLayoutPanel; $panel.Dock = 'Bottom'; $panel.AutoSize = $true; $panel.Padding = '6,6,6,6'
    $note = New-Object Windows.Forms.Label; $note.Dock = 'Top'; $note.Padding = '6,6,6,6'; $note.AutoSize = $true; $note.ForeColor = [Drawing.Color]::DimGray
    $note.Text = 'Disk snapshots (qcow2). The VM must be powered off. Reverting discards changes made since the snapshot.'
    $f.Controls.Add($lvS); $f.Controls.Add($panel); $f.Controls.Add($note)

    $reload = {
        $lvS.Items.Clear()
        try {
            foreach ($s in @(Get-QvmSnapshots $Name)) {
                if (-not $s) { continue }
                $it = New-Object Windows.Forms.ListViewItem($s.Name); [void]$it.SubItems.Add($s.Date.ToString('yyyy-MM-dd HH:mm:ss'))
                [void]$lvS.Items.Add($it)
            }
        } catch { Show-Err $_ }
    }
    $sel = { if ($lvS.SelectedItems.Count) { $lvS.SelectedItems[0].Text } }
    $mk = { param($text, $action) $b = New-Object Windows.Forms.Button; $b.Text = $text; $b.AutoSize = $true; $b.Add_Click($action); $panel.Controls.Add($b) }
    & $mk 'Take snapshot...' {
        $tag = [Microsoft.VisualBasic.Interaction]::InputBox('Snapshot name (letters, digits, . _ -):', 'Take snapshot', (Get-Date -Format 'yyyyMMdd-HHmm'))
        if ($tag) { try { $f.Cursor = 'WaitCursor'; New-QvmSnapshot $Name $tag } catch { Show-Err $_ } finally { $f.Cursor = 'Default' }; & $reload }
    }
    & $mk 'Revert to' {
        $s = & $sel; if (-not $s) { return }
        if (Ask "Revert '$Name' to snapshot '$s'? Current disk changes since then are lost.") {
            try { $f.Cursor = 'WaitCursor'; Restore-QvmSnapshot $Name $s; [void][Windows.Forms.MessageBox]::Show("Reverted to '$s'.", $AppTitle) } catch { Show-Err $_ } finally { $f.Cursor = 'Default' }
        }
    }
    & $mk 'Delete' {
        $s = & $sel; if (-not $s) { return }
        if (Ask "Delete snapshot '$s'?") { try { Remove-QvmSnapshot $Name $s } catch { Show-Err $_ }; & $reload }
    }
    & $mk 'Close' { $f.Close() }
    & $reload
    [void]$f.ShowDialog()
}

# ---------------------------------------------------------------- main window
Add-Type -AssemblyName Microsoft.VisualBasic
$form = New-Object Windows.Forms.Form
$form.Text = $AppTitle; $form.Size = '1280,580'; $form.StartPosition = 'CenterScreen'; $form.Font = $UiFont
if ($AppIcon) { $form.Icon = $AppIcon }

$lv = New-Object Windows.Forms.ListView
$lv.View = 'Details'; $lv.FullRowSelect = $true; $lv.MultiSelect = $false; $lv.HideSelection = $false; $lv.Dock = 'Fill'
foreach ($col in @(@('Name', 170), @('Guest', 70), @('Status', 80), @('vCPUs', 55), @('Memory', 80), @('Disk (used / size)', 170), @('Display', 70), @('Graphics', 75), @('Folder', 160), @('CD', 260))) {
    [void]$lv.Columns.Add($col[0], $col[1])
}

$tool = New-Object Windows.Forms.ToolStrip; $tool.GripStyle = 'Hidden'; $tool.Padding = '4,2,4,2'; $tool.ImageScalingSize = '16,16'
$statusStrip = New-Object Windows.Forms.StatusStrip
$statusLbl = New-Object Windows.Forms.ToolStripStatusLabel
function Update-Status { $statusLbl.Text = "New VMs go to $((Get-QvmSettings).defaultVmFolder)  |  closing this window does not stop running VMs" }
Update-Status
[void]$statusStrip.Items.Add($statusLbl)

$form.Controls.Add($lv); $form.Controls.Add($tool); $form.Controls.Add($statusStrip)

$Buttons = @{}
function AddBtn([string]$key, [string]$text, [scriptblock]$action, [string]$tip = '') {
    $b = New-Object Windows.Forms.ToolStripButton; $b.Text = $text; $b.DisplayStyle = 'Text'; $b.ToolTipText = $tip
    $b.Tag = $action
    $b.Add_Click({ param($s, $e) try { & $s.Tag } catch { Show-Err $_.Exception.Message }; Update-List })
    [void]$tool.Items.Add($b); $Buttons[$key] = $b
}
function AddSep { [void]$tool.Items.Add((New-Object Windows.Forms.ToolStripSeparator)) }
function SelName { if ($lv.SelectedItems.Count) { $lv.SelectedItems[0].Tag } }

function Update-Buttons {
    $n = SelName
    $running = $false
    if ($n) { $running = (Get-QvmState $n).Running }
    foreach ($k in 'start', 'snapshots', 'delete', 'move') { $Buttons[$k].Enabled = $n -and -not $running }
    foreach ($k in 'console', 'stop', 'reset', 'kill', 'pause') { $Buttons[$k].Enabled = $n -and $running }
    foreach ($k in 'iso', 'eject', 'folder', 'args', 'settings') { $Buttons[$k].Enabled = [bool]$n }   # settings: Devices tab works live
}

$script:LastSignature = ''
function Update-List([switch]$Force) {
    $vms = @(Get-QvmList)
    $rows = New-Object Collections.ArrayList
    foreach ($c in $vms) {
        $st = Get-QvmState $c.name
        $diskFile = Join-Path (Get-QvmDir $c.name) $c.disk
        $used = [math]::Round(((Get-Item $diskFile -ErrorAction SilentlyContinue).Length / 1GB), 1)
        $cd = if ($c.iso) { Split-Path $c.iso -Leaf } else { '' }
        if ($c.iso2) { $cd += " + $(Split-Path $c.iso2 -Leaf)" }
        [void]$rows.Add(@($c.name, $c.os, $st.Status, "$($c.cpus)", "$($c.memoryMB) MB", ("$used / $($c.diskGB) GB" + $(if ($c.preallocate) { ' (pre-alloc)' })), $c.display, $c.gpu, $c.location, $cd))
    }
    $sig = ($rows | ForEach-Object { $_ -join '|' }) -join "`n"
    if ($Force -or $sig -ne $script:LastSignature) {
        $script:LastSignature = $sig
        $selName = SelName
        $lv.BeginUpdate(); $lv.Items.Clear()
        foreach ($r in $rows) {
            $it = New-Object Windows.Forms.ListViewItem($r[0])
            for ($i = 1; $i -lt $r.Count; $i++) { [void]$it.SubItems.Add($r[$i]) }
            $it.Tag = $r[0]
            $it.UseItemStyleForSubItems = $false
            if ($r[2] -ne 'Stopped') { $it.SubItems[2].ForeColor = [Drawing.Color]::ForestGreen; $it.SubItems[2].Font = New-Object Drawing.Font($UiFont, [Drawing.FontStyle]::Bold) }
            [void]$lv.Items.Add($it)
            if ($r[0] -eq $selName) { $it.Selected = $true }
        }
        if (-not $lv.SelectedItems.Count -and $lv.Items.Count) { $lv.Items[0].Selected = $true }
        $lv.EndUpdate()
    }
    Update-Buttons
}

AddBtn 'new' 'New VM' {
    $v = Show-VmEditor $null
    if (-not $v) { return }
    $name = $v.name; $imp = $v.importDisk
    $ov = @{}; foreach ($k in $v.Keys) { if ($k -notin 'name', 'importDisk', 'os', 'iso', 'iso2', 'memoryMB', 'cpus', 'diskGB', 'location') { $ov[$k] = $v[$k] } }
    if ($imp -or $v.preallocate) {
        # disk conversion / space reservation can take minutes: run it in a visible console
        $ovLit = '@{' + (($ov.GetEnumerator() | ForEach-Object { "'$($_.Key)'=" + (ConvertTo-PsLiteral $_.Value) }) -join ';') + '}'
        Start-ConsoleJob "New-QvmVm -Name $(ConvertTo-PsLiteral $name) -Os $(ConvertTo-PsLiteral $v.os) -Iso $(ConvertTo-PsLiteral $v.iso) -Iso2 $(ConvertTo-PsLiteral $v.iso2) -MemoryMB $($v.memoryMB) -Cpus $($v.cpus) -DiskGB $($v.diskGB) -ImportDisk $(ConvertTo-PsLiteral $imp) -Location $(ConvertTo-PsLiteral $v.location) -Overrides $ovLit | Out-Null"
        $statusLbl.Text = "Preparing the disk for '$name' in a console window; the VM appears here when done."
    } else {
        $form.Cursor = 'WaitCursor'
        try { New-QvmVm -Name $name -Os $v.os -Iso $v.iso -Iso2 $v.iso2 -MemoryMB $v.memoryMB -Cpus $v.cpus -DiskGB $v.diskGB -Location $v.location -Overrides $ov | Out-Null }
        finally { $form.Cursor = 'Default' }
        if ($v.iso -and (Ask "VM '$name' created. Start it now to install the OS?")) { Start-QvmVm $name }
    }
} 'Create a new virtual machine'
AddBtn 'importvmx' 'Import VMware...' {
    $d = New-Object Windows.Forms.OpenFileDialog; $d.Filter = 'VMware VM (*.vmx)|*.vmx'
    if ($d.ShowDialog() -ne 'OK') { return }
    $loc = Select-Folder 'Where should the converted VM be stored?' (Get-QvmSettings).defaultVmFolder
    if (-not $loc) { return }
    $loc = Resolve-QvmFolder $loc
    Start-ConsoleJob "Import-QvmVmx -VmxPath $(ConvertTo-PsLiteral $d.FileName) -Location $(ConvertTo-PsLiteral $loc) | Out-Null"
    $statusLbl.Text = 'Importing VMware VM in a console window; it appears here when done.'
} 'Convert a VMware Workstation VM (.vmx + .vmdk) into a QEMU VM'
AddSep
AddBtn 'start' 'Start' { Start-QvmVm (SelName); $statusLbl.Text = "Starting '$(SelName)'..." }
AddBtn 'console' 'Console' { $null = Start-QvmViewer (SelName) } 'Bring the VM window to front / open the SPICE viewer'
AddBtn 'stop' 'Shut down' { Stop-QvmVm (SelName) } 'ACPI power button (guest shuts down cleanly)'
AddBtn 'reset' 'Reset' { if (Ask "Hard reset '$(SelName)'?") { Invoke-QvmQmp (SelName) 'system_reset' | Out-Null } }
AddBtn 'kill' 'Power off' { if (Ask "Power off '$(SelName)' immediately? Unsaved guest data is lost.") { Stop-QvmVm (SelName) -Force } }
AddBtn 'pause' 'Pause/Resume' {
    $n = SelName; $s = Invoke-QvmQmp $n 'query-status'
    if ($s.status -eq 'paused') { Invoke-QvmQmp $n 'cont' | Out-Null; $statusLbl.Text = "'$n' resumed" } else { Invoke-QvmQmp $n 'stop' | Out-Null; $statusLbl.Text = "'$n' paused" }
}
AddSep
AddBtn 'iso' 'Insert ISO...' {
    $n = SelName
    $d = New-Object Windows.Forms.OpenFileDialog; $d.Filter = 'Disc images (*.iso;*.img)|*.iso;*.img|All files (*.*)|*.*'
    if ($d.ShowDialog() -ne 'OK') { return }
    if ((Get-QvmState $n).Running) { Set-QvmMedia -Name $n -Drive 0 -Iso $d.FileName } else { Set-QvmConfig $n @{ iso = $d.FileName } }
} 'Put an ISO in the first CD drive (works while running)'
AddBtn 'eject' 'Eject' {
    $n = SelName
    if ((Get-QvmState $n).Running) { Set-QvmMedia -Name $n -Drive 0 -Iso ''; Set-QvmMedia -Name $n -Drive 1 -Iso '' } else { Set-QvmConfig $n @{ iso = ''; iso2 = '' } }
} 'Eject both CD drives'
AddBtn 'settings' 'Settings...' {
    $n = SelName; $v = Show-VmEditor (Get-QvmConfig $n)
    if ($v -and (Get-QvmState $n).Running) { throw "General settings can only be changed while '$n' is shut down (device changes were applied)." }
    if ($v) { $form.Cursor = 'WaitCursor'; try { Set-QvmConfig $n $v } finally { $form.Cursor = 'Default' } }
}
AddBtn 'snapshots' 'Snapshots...' { Show-Snapshots (SelName) }
AddSep
AddBtn 'move' 'Move...' {
    $n = SelName
    $dest = Select-Folder "Move '$n' (disk, settings, snapshots) into this folder:" (Split-Path (Get-QvmDir $n) -Parent)
    if (-not $dest) { return }
    $dest = Resolve-QvmFolder $dest
    Assert-QvmStopped $n
    Start-ConsoleJob "Move-QvmVm $(ConvertTo-PsLiteral $n) $(ConvertTo-PsLiteral $dest)"
    $statusLbl.Text = "Moving '$n' to $dest in a console window..."
} 'Move the VM to another folder or drive'
AddBtn 'folder' 'Open folder' { Start-Process explorer.exe (Get-QvmDir (SelName)) }
AddBtn 'args' 'Command line' {
    $n = SelName; $line = "`"$QemuExe`" " + (Get-QvmQemuArgs (Get-QvmConfig $n))
    [Windows.Forms.Clipboard]::SetText($line)
    [void][Windows.Forms.MessageBox]::Show("Copied to clipboard:`n`n$line", $AppTitle)
} 'Show / copy the QEMU command line for this VM'
AddBtn 'delete' 'Delete' {
    $n = SelName
    if (Ask "Delete VM '$n'? Its folder (disk, settings, snapshots) goes to the Recycle Bin.") { Remove-QvmVm $n }
}
AddSep
AddBtn 'folders' 'VM folders...' { Show-Folders; Update-Status; Update-List -Force } 'Default location for new VMs and extra folders to list VMs from'
AddBtn 'refresh' 'Refresh' { Update-List -Force }

$lv.Add_SelectedIndexChanged({ Update-Buttons })
$lv.Add_DoubleClick({
    $n = SelName; if (-not $n) { return }
    try { if ((Get-QvmState $n).Running) { $null = Start-QvmViewer $n } else { Start-QvmVm $n } } catch { Show-Err $_.Exception.Message }
    Update-List
})

$timer = New-Object Windows.Forms.Timer; $timer.Interval = 2500
$timer.Add_Tick({ try { Update-List } catch { } })
$form.Add_Shown({ Update-List -Force; $timer.Start() })
$form.Add_FormClosed({ $timer.Stop() })

[void]$form.ShowDialog()
