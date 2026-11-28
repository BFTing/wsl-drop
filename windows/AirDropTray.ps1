# AirDropTray.ps1 - system tray app for wsl-drop: AirDrop between Windows and
# iPhone/Mac through a USB Wi-Fi adapter in WSL2 (usbipd + owly).
# Started hidden by start.vbs (Task Scheduler at logon); keeps WSL alive, keeps
# the adapter attached, shows status, notifies on received files/links, sends.

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
Add-Type -AssemblyName Microsoft.VisualBasic

$AppDir   = Split-Path -Parent $MyInvocation.MyCommand.Path
$Launcher = Join-Path $AppDir 'start.vbs'
$Usbipd   = 'C:\Program Files\usbipd-win\usbipd.exe'

# The user's real Downloads folder (it may have been moved to another drive or
# OneDrive): the Known Folder path from the registry, not just %USERPROFILE%\Downloads.
function Get-DownloadsDir {
    try {
        $v = (Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\User Shell Folders' -ErrorAction Stop).'{374DE290-123F-4565-9164-39C4925E467B}'
        if ($v) { return [Environment]::ExpandEnvironmentVariables($v) }
    } catch {}
    return (Join-Path $env:USERPROFILE 'Downloads')
}

# settings.txt: key=value lines the tray changes (target, paused)
$SettingsFile = Join-Path $AppDir 'settings.txt'
function Get-Setting([string]$key, [string]$default = '') {
    try { foreach ($l in [IO.File]::ReadAllLines($SettingsFile)) { if ($l -like "$key=*") { return $l.Substring($key.Length + 1) } } } catch {}
    return $default
}
function Set-Setting([string]$key, [string]$value) {
    $lines = @()
    try { $lines = @([IO.File]::ReadAllLines($SettingsFile) | Where-Object { $_ -and $_ -notlike "$key=*" }) } catch {}
    $lines += "$key=$value"
    [IO.File]::WriteAllLines($SettingsFile, [string[]]$lines, (New-Object Text.UTF8Encoding $false))
}

# config.txt (written by install.ps1):  distro=…  hwids=vvvv:pppp,…  recvdir=…
$Config = @{
    distro  = 'Ubuntu-24.04'
    hwids   = '2357:011e,2357:0120,2357:011f'   # TP-Link Archer T2U Nano / Plus / T2U (RTL8811AU/8821AU)
    recvdir = (Join-Path (Get-DownloadsDir) 'AirDrop')
}
try {
    foreach ($l in [IO.File]::ReadAllLines((Join-Path $AppDir 'config.txt'))) {
        if ($l -match '^\s*(\w+)\s*=\s*(.+?)\s*$') { $Config[$matches[1].ToLower()] = $matches[2] }
    }
} catch {}
$Distro  = $Config.distro
$RecvDir = $Config.recvdir
# the adapter's busid changes across reboots and USB ports: match it by hardware ID
$HwIdRe  = (($Config.hwids -split '[,\s]+' | Where-Object { $_ } | ForEach-Object { [regex]::Escape($_.ToLower()) }) -join '|')
$script:busId = $null

# Run Linux commands with --exec (no shell), so names/paths are never parsed as
# shell syntax. Join-Args quotes each argument for the Windows command line.
# (no quotes around the distro: wsl.exe keeps them and then can't find the distro)
$WslExec = "-d $Distro -u root --exec"
function Join-Args([string[]]$a) {
    ($a | ForEach-Object { '"' + ($_ -replace '(\\*)"', '$1$1\"' -replace '(\\+)$', '$1$1') + '"' }) -join ' '
}
# Links come from whoever sent them: only open plain http(s) URLs.
function Test-SafeUrl([string]$u) { return [bool]($u -match '^https?://[^\s"<>`]+$') }
# Mark received files as coming from the internet (like a browser download), so
# Windows SmartScreen/Office warn before running or opening them.
function Set-InternetMark([string]$path) {
    try {
        if (-not (Get-Item -LiteralPath $path -Stream Zone.Identifier -ErrorAction SilentlyContinue)) {
            Set-Content -LiteralPath $path -Stream Zone.Identifier -Value "[ZoneTransfer]`r`nZoneId=3`r`nHostUrl=about:internet" -ErrorAction Stop
        }
    } catch {}
}

# ---- single instance -------------------------------------------------------
$created = $false
$mutex = New-Object System.Threading.Mutex($true, 'Local\AirDropTray', [ref]$created)
if (-not $created) { exit }

New-Item -ItemType Directory -Force $RecvDir | Out-Null

# ---- helpers ---------------------------------------------------------------
# NOTE: never kill a wsl.exe client mid-call. WSL's /init aborts when it can't
# write the reply ("Failed to write message ... InteropServer") and takes the
# whole WSL service down. So: no timeouts-with-kill, and no wsl.exe polling.
$StatusFile = Join-Path $AppDir 'status.txt'

function Invoke-Hidden([string]$exe, [string]$cmdArgs) {
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $exe
    $psi.Arguments = $cmdArgs
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = [Text.Encoding]::UTF8
    $p = [Diagnostics.Process]::Start($psi)
    $out = $p.StandardOutput.ReadToEnd()
    $p.WaitForExit()
    return $out
}

function Start-Background([string]$exe, [string]$cmdArgs) {
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $exe
    $psi.Arguments = $cmdArgs
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    return [Diagnostics.Process]::Start($psi)
}

# Fire-and-forget control command (start/stop/restart/setname); status shows the result.
function Send-Ctl([string[]]$CtlArgs) {
    Start-Background 'wsl.exe' ("$WslExec /usr/local/bin/airdrop-ctl " + (Join-Args $CtlArgs)) | Out-Null
}

# Status comes from status.txt, written every 5 s by airdrop-status.service in WSL.
function Get-Status {
    $s = @{}
    try {
        foreach ($line in [IO.File]::ReadAllLines($StatusFile)) {
            if ($line -match '^\s*(\w+)=(.*)$') { $s[$matches[1]] = $matches[2].Trim() }
        }
    } catch {}
    $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    if (-not $s.ContainsKey('time') -or ($now - [long]$s.time) -gt 30) { return @{} }  # stale
    return $s
}

function Get-StatusText($s) {
    if ($script:paused)                     { return '已暫停接收（WSL 已釋放記憶體）' }
    if ($script:nanoState -eq 'missing')    { return '沒插 USB 網卡' }
    if ($script:nanoState -eq 'Not shared') { return '新 USB 孔需要共享：右鍵選「共享網卡（需管理員）」' }
    if (-not $s.ContainsKey('radio'))   { return '後端未回應（WSL 啟動中？）' }
    if ($s.rebuild -eq 'running')       { return '正在重新編譯驅動（約 20 分鐘）…' }
    if ($s.driver -eq 'mismatch' -or $s.driver -eq 'missing') {
        if ($s.rebuild -eq 'failed')    { return '驅動重新編譯失敗：右鍵「開啟記錄」查看' }
        return 'WSL 核心已更新：右鍵選「重新編譯驅動」'
    }
    if ($s.adapter -ne 'yes')           { return '找不到網卡，請拔插 USB 網卡' }
    if ($s.receiver -eq 'inactive')     { return '已暫停接收' }
    if ($s.awdl -ne 'up')               { return '電台啟動中…' }
    if ($s.receiver -ne 'active')       { return '接收端啟動中…' }
    $peers = [int]("0" + $s.peers)
    return "就緒，附近 Apple 裝置：$peers"
}

# ---- background processes: keep WSL alive + keep the Nano attached ---------
$script:keepAlive = $null
$script:attacher  = $null

$script:paused = ((Get-Setting 'paused') -eq '1')

function Start-Backend {
    # paused: nothing keeps WSL running, so it idles out and frees its memory
    if ($script:paused) { return }
    if (-not $script:keepAlive -or $script:keepAlive.HasExited) {
        $script:keepAlive = Start-Background 'wsl.exe' "$WslExec sleep infinity"
    }
    # Follow the Nano: its busid changes across reboots and when it moves to
    # another USB port, and `usbipd attach --auto-attach` only ever waits for
    # the busid it was started with.
    $nano = Get-Nano
    $script:nanoState = if ($nano) { $nano.state } else { 'missing' }
    $running = $script:attacher -and -not $script:attacher.HasExited
    if ($running -and $nano -and $nano.busid -ne $script:busId) {
        Stop-Attacher            # moved to another port: re-attach at the new busid
        $running = $false
    }
    if (-not $running -and $nano -and ($nano.state -like 'Shared*' -or $nano.state -like 'Attached*')) {
        $script:busId = $nano.busid
        $script:attacher = Start-Background $Usbipd "attach --wsl --busid $($nano.busid) --auto-attach"
    }
}

# usbipd's --auto-attach runs a helper loop inside WSL that outlives a killed
# usbipd.exe (orphans pile up and keep re-attaching old busids). End it from the
# Linux side, so its wsl.exe client exits by itself (never kill wsl.exe directly).
function Stop-AttachHelpers {
    Invoke-Hidden 'wsl.exe' "$WslExec pkill -f usbip-auto-attach" | Out-Null
}

# Find the Nano by hardware ID in `usbipd list`: @{ busid='4-8'; state='Shared (forced)' } or $null.
function Get-Nano {
    foreach ($l in (Invoke-Hidden $Usbipd 'list') -split "`n") {
        if ($l -match "^\s*(\d+-\d+)\s+($HwIdRe)\s+.*?\s{2,}(Not shared|Shared.*|Attached.*)\s*$") {
            return @{ busid = $matches[1]; state = $matches[3].Trim() }
        }
    }
    return $null
}
function Get-NanoBusId { $n = Get-Nano; if ($n) { return $n.busid } ; return $null }
$script:nanoState = 'unknown'

function Stop-Attacher {
    if ($script:attacher -and -not $script:attacher.HasExited) {
        try { $script:attacher.Kill() } catch {}
    }
    $script:attacher = $null
    Stop-AttachHelpers
}

# ---- icon (drawn, no external file) ----------------------------------------
function New-TrayIcon([System.Drawing.Color]$color) {
    $bmp = New-Object System.Drawing.Bitmap 32, 32
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.SmoothingMode = 'AntiAlias'
    $g.Clear([System.Drawing.Color]::Transparent)
    $pen = New-Object System.Drawing.Pen $color, 3
    $g.DrawArc($pen, 2, 2, 28, 28, 200, 140)
    $g.DrawArc($pen, 8, 8, 16, 16, 200, 140)
    $brush = New-Object System.Drawing.SolidBrush $color
    $g.FillEllipse($brush, 12, 18, 8, 8)
    $g.Dispose()
    return [System.Drawing.Icon]::FromHandle($bmp.GetHicon())
}
$iconOk   = New-TrayIcon ([System.Drawing.Color]::FromArgb(0, 122, 255))
$iconWait = New-TrayIcon ([System.Drawing.Color]::FromArgb(150, 150, 150))
$iconBad  = New-TrayIcon ([System.Drawing.Color]::FromArgb(230, 80, 60))

# ---- tray + menu -----------------------------------------------------------
$tray = New-Object System.Windows.Forms.NotifyIcon
$tray.Icon = $iconWait
$tray.Text = 'AirDrop：啟動中…'
$tray.Visible = $true

$menu = New-Object System.Windows.Forms.ContextMenuStrip
function Add-Item([string]$text, [scriptblock]$onClick) {
    $item = New-Object System.Windows.Forms.ToolStripMenuItem $text
    if ($onClick) { $item.Add_Click($onClick) }
    [void]$menu.Items.Add($item)
    return $item
}
function Add-Sep { [void]$menu.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator)) }

$miStatus = Add-Item '狀態：啟動中…' $null
$miStatus.Enabled = $false
Add-Sep

$null = Add-Item '查看狀態' {
    $s = Get-Status
    $msg = "狀態：$(Get-StatusText $s)`n`n" +
           "裝置名稱：$($s.name)`n" +
           "USB 網卡：$($s.adapter)`n" +
           "電台 owly-radio：$($s.radio)`n" +
           "AWDL 介面：$($s.awdl)`n" +
           "接收端 owly-receive：$($s.receiver)`n" +
           "自動搬移：$($s.mover)`n" +
           "附近 Apple 裝置：$($s.peers)`n`n" +
           "接收資料夾：$RecvDir"
    [System.Windows.Forms.MessageBox]::Show($msg, 'AirDrop 狀態') | Out-Null
}
$null = Add-Item '開啟接收資料夾' { Start-Process explorer.exe $RecvDir }
Add-Sep
$null = Add-Item '傳送檔案到 iPhone…' {
    $dlg = New-Object System.Windows.Forms.OpenFileDialog
    $dlg.Title = '選擇要用 AirDrop 傳送的檔案'
    $dlg.Multiselect = $true
    $dlg.InitialDirectory = [Environment]::GetFolderPath('MyPictures')
    if ($dlg.ShowDialog() -eq 'OK') { New-SendRequest -Paths $dlg.FileNames }
}
$null = Add-Item '傳送連結到 iPhone…' {
    $clip = ''
    try { $clip = [System.Windows.Forms.Clipboard]::GetText() } catch {}
    if ($clip -notmatch '^https?://\S+$') { $clip = 'https://' }
    $u = [Microsoft.VisualBasic.Interaction]::InputBox('要傳送到 iPhone 的網址：', '傳送連結', $clip)
    if (Test-SafeUrl $u) { New-SendRequest -Url $u }
}
$miTarget = Add-Item '選擇傳送對象…' {
    if ($script:outboxBusy) { return }
    $script:outboxBusy = $true
    try { $null = Select-Target -Force } finally { $script:outboxBusy = $false }
}
$null = Add-Item '開啟記錄' {
    $f = Join-Path $env:TEMP 'AirDropTray-log.txt'
    [IO.File]::WriteAllText($f, (Invoke-Hidden 'wsl.exe' "$WslExec /usr/local/bin/airdrop-ctl logs"), (New-Object Text.UTF8Encoding $true))
    Start-Process notepad.exe $f
}
$null = Add-Item '複製診斷資訊' {
    $s = Get-Status
    $usb = Invoke-Hidden $Usbipd 'list'
    $txt = "AirDropTray diagnostics $(Get-Date -Format s)`n" +
           (($s.GetEnumerator() | Sort-Object Name | ForEach-Object { "$($_.Name)=$($_.Value)" }) -join "`n") +
           "`n`n--- usbipd list ---`n$usb"
    [System.Windows.Forms.Clipboard]::SetText($txt)
    $tray.Notify(3000, 'AirDrop', '診斷資訊已複製到剪貼簿', 'Info')
}
Add-Sep
$null = Add-Item '變更裝置名稱…' {
    $cur = (Get-Status).name
    $new = [Microsoft.VisualBasic.Interaction]::InputBox('iPhone 的 AirDrop 清單裡顯示的名稱：', '變更裝置名稱', $cur)
    if ($new -and $new -ne $cur) {
        $safe = ($new -replace '["\\$`]', '')
        Send-Ctl @('setname', $safe)
        $tray.Notify(3000, 'AirDrop', "裝置名稱已改為：$safe", 'Info')
    }
}
$miPause = Add-Item '暫停接收' {
    if (-not $script:paused) {
        # stop receiving, then let go of WSL: no keep-alive, no attacher, so the
        # WSL VM idles out and frees its ~1.5 GB of memory
        $script:paused = $true
        Set-Setting 'paused' '1'
        Invoke-Hidden 'wsl.exe' "$WslExec /usr/local/bin/airdrop-ctl stop" | Out-Null
        Stop-Attacher
        Invoke-Hidden 'wsl.exe' "$WslExec pkill -xf `"sleep infinity`"" | Out-Null
        $miPause.Text = '繼續接收'
        $tray.Notify(5000, 'AirDrop', '已暫停接收。WSL 閒置後會自動關閉，釋放記憶體。', 'Info')
    } else {
        $script:paused = $false
        Set-Setting 'paused' '0'
        Start-Backend                 # boots WSL; the services start by themselves
        Send-Ctl 'start'
        $miPause.Text = '暫停接收'
        $tray.Notify(5000, 'AirDrop', '繼續接收，約 30 秒後就緒', 'Info')
    }
    Update-Status
}
$null = Add-Item '壓縮 WSL 磁碟（需管理員）' {
    $r = [System.Windows.Forms.MessageBox]::Show(
        "WSL 的磁碟檔（ext4.vhdx）只會變大不會縮小，編譯驅動後可能佔 30 GB 以上。`n`n壓縮時會關閉整個 WSL（包括其他發行版和 Docker），約 1–5 分鐘，期間 AirDrop 暫停。要繼續嗎？",
        '壓縮 WSL 磁碟', 'OKCancel', 'Question')
    if ($r -ne 'OK') { return }
    Stop-Attacher
    # runs as the user (it asks for admin only for diskpart); the tray waits, so
    # nothing restarts WSL while the disk is being compacted
    $p = Start-Process powershell.exe -Wait -PassThru -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass',
        '-File', "`"$(Join-Path $AppDir 'compact-wsl-disk.ps1')`"", '-Distro', $Distro)
    if ($p.ExitCode -eq 0) { $tray.Notify(6000, 'AirDrop', 'WSL 磁碟已壓縮，AirDrop 約 30 秒後恢復。', 'Info') }
    else { $tray.Notify(6000, 'AirDrop', '沒有完成壓縮 WSL 磁碟（取消或失敗）', 'Info') }
    $script:keepAlive = $null
    Start-Backend
}
$null = Add-Item '重新編譯驅動（WSL 核心更新後）' {
    $r = [System.Windows.Forms.MessageBox]::Show(
        "要為目前的 WSL 核心重新編譯網卡驅動嗎？`n`n大約需要 15–30 分鐘，期間會下載約 2 GB 的核心原始碼（完成後自動刪除）。可以繼續使用電腦。",
        '重新編譯驅動', 'OKCancel', 'Question')
    if ($r -eq 'OK') {
        Start-Backend
        Send-Ctl 'rebuild'
        $tray.Notify(6000, 'AirDrop', '開始重新編譯驅動，完成後會自動啟動。', 'Info')
    }
}
$null = Add-Item '重新連接網卡' {
    Stop-Attacher
    $bid = Get-NanoBusId
    if ($bid) { Invoke-Hidden $Usbipd "detach --busid $bid" | Out-Null }
    Start-Sleep -Seconds 2
    Start-Backend
    $tray.Notify(3000, 'AirDrop', '正在重新連接網卡，約 30 秒後就緒', 'Info')
}
$null = Add-Item '共享網卡（需管理員）' {
    # usbipd bind needs admin: Windows shows its own UAC prompt for the user to approve.
    $bid = Get-NanoBusId
    if (-not $bid) { $tray.Notify(5000, 'AirDrop', '找不到 USB 網卡，請先插上', 'Info'); return }
    try {
        Start-Process -FilePath $Usbipd -ArgumentList "bind --force --busid $bid" -Verb RunAs -WindowStyle Hidden -Wait -ErrorAction Stop
        $tray.Notify(6000, 'AirDrop', "已共享網卡（$bid）。如果還沒就緒，請拔插一次網卡。", 'Info')
    } catch {
        $tray.Notify(5000, 'AirDrop', '已取消共享網卡', 'Info')
    }
    Start-Backend
}
$null = Add-Item '重新啟動後端' {
    Start-Backend
    Send-Ctl 'restart'
    $tray.Notify(3000, 'AirDrop', '後端已重新啟動，約 30 秒後就緒', 'Info')
}
Add-Sep
# Autostart = the "AirDropTray" logon task in Task Scheduler (Windows skipped the
# Run-key entry for wscript at logon, so the Run key is not used).
function Get-AutoStart {
    $t = Get-ScheduledTask -TaskName 'AirDropTray' -ErrorAction SilentlyContinue
    return [bool]($t -and $t.State -ne 'Disabled')
}
$miAuto = Add-Item '開機時自動啟動' {
    try {
        if (Get-AutoStart) {
            Disable-ScheduledTask -TaskName 'AirDropTray' -ErrorAction Stop | Out-Null
        } elseif (Get-ScheduledTask -TaskName 'AirDropTray' -ErrorAction SilentlyContinue) {
            Enable-ScheduledTask -TaskName 'AirDropTray' -ErrorAction Stop | Out-Null
        } else {
            $user = "$env:USERDOMAIN\$env:USERNAME"
            $trigger = New-ScheduledTaskTrigger -AtLogOn -User $user
            $trigger.Delay = 'PT20S'
            Register-ScheduledTask -TaskName 'AirDropTray' -Description 'Start the AirDrop tray app at logon' `
                -Action (New-ScheduledTaskAction -Execute "$env:WINDIR\System32\wscript.exe" -Argument ('"' + $Launcher + '"')) `
                -Trigger $trigger `
                -Principal (New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Limited) `
                -Settings (New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit ([TimeSpan]::Zero) -MultipleInstances IgnoreNew) `
                -ErrorAction Stop | Out-Null
        }
    } catch {
        $tray.Notify(7000, 'AirDrop', "無法變更開機啟動：$($_.Exception.Message)", 'Info')
    }
    $miAuto.Checked = Get-AutoStart
}
$miAuto.Checked = Get-AutoStart
Add-Sep
$null = Add-Item '結束' {
    $timer.Stop()
    $bleTimer.Stop()
    Stop-Ble
    Stop-Attacher
    # end the keep-alive from inside Linux so its wsl.exe client exits normally
    Invoke-Hidden 'wsl.exe' "$WslExec pkill -xf `"sleep infinity`"" | Out-Null
    $tray.Visible = $false
    $tray.Dispose()
    [System.Windows.Forms.Application]::Exit()
}

$tray.ContextMenuStrip = $menu

# ---- own popup (works even with Windows notifications turned off) ----------
$script:popup = $null
$tray | Add-Member -MemberType ScriptMethod -Name Notify -Value {
    param([int]$ms, [string]$title, [string]$text, [string]$icon)
    if ($script:popup -and -not $script:popup.IsDisposed) { $script:popup.Close() }
    $target = $null
    if ($title -like '收到*') { $target = $script:clickTarget }

    $f = New-Object System.Windows.Forms.Form
    $f.FormBorderStyle = 'None'
    $f.ShowInTaskbar = $false
    $f.TopMost = $true
    $f.StartPosition = 'Manual'
    $f.BackColor = [System.Drawing.Color]::FromArgb(32, 32, 36)
    $f.Size = New-Object System.Drawing.Size 360, 84
    $wa = [System.Windows.Forms.Screen]::PrimaryScreen.WorkingArea
    $f.Location = New-Object System.Drawing.Point ($wa.Right - 372), ($wa.Bottom - 96)
    $f.Tag = $target

    $bar = New-Object System.Windows.Forms.Panel
    $bar.BackColor = [System.Drawing.Color]::FromArgb(0, 122, 255)
    $bar.SetBounds(0, 0, 5, 84)
    $t1 = New-Object System.Windows.Forms.Label
    $t1.Text = $title
    $t1.ForeColor = [System.Drawing.Color]::White
    $t1.Font = New-Object System.Drawing.Font 'Microsoft JhengHei UI', 10.5, ([System.Drawing.FontStyle]::Bold)
    $t1.SetBounds(16, 12, 336, 24)
    $t2 = New-Object System.Windows.Forms.Label
    $t2.Text = $text
    $t2.ForeColor = [System.Drawing.Color]::FromArgb(210, 210, 215)
    $t2.Font = New-Object System.Drawing.Font 'Microsoft JhengHei UI', 9.5
    $t2.AutoEllipsis = $true
    $t2.SetBounds(16, 40, 336, 36)
    $f.Controls.AddRange(@($bar, $t1, $t2))

    $onClick = {
        $frm = $this.FindForm(); if (-not $frm) { $frm = $this }
        $tg = $frm.Tag
        $frm.Close()
        if ($tg -and $tg.kind -eq 'file' -and (Test-Path $tg.value)) {
            Start-Process explorer.exe "/select,`"$($tg.value)`""
        } elseif ($tg -and $tg.kind -eq 'url' -and (Test-SafeUrl $tg.value)) {
            Start-Process $tg.value
        }
    }
    foreach ($c in @($f, $bar, $t1, $t2)) { $c.Cursor = 'Hand'; $c.Add_Click($onClick) }

    $close = New-Object System.Windows.Forms.Timer
    $close.Interval = [Math]::Max($ms, 7000)
    $close.Add_Tick({ $this.Stop(); if ($script:popup -and -not $script:popup.IsDisposed) { $script:popup.Close() } })
    $f.Add_FormClosed({ $close.Stop(); $close.Dispose() }.GetNewClosure())
    $script:popup = $f
    $f.Show()
    $close.Start()
}
$tray.Add_MouseDoubleClick({ Start-Process explorer.exe $RecvDir })

# ---- notify when a file or link arrives (polled on the status timer) -------
# (a FileSystemWatcher here dropped its events: PowerShell event handlers and
#  WinForms threading don't mix well, so we just compare the folder each tick)
$script:clickTarget = $null      # @{ kind='file'|'url'; value=... }
$script:known = @{}
# mark a received file, or every file inside a received folder
function Set-InternetMarkTree($item) {
    if ($item.PSIsContainer) {
        Get-ChildItem -LiteralPath $item.FullName -File -Recurse -ErrorAction SilentlyContinue | ForEach-Object { Set-InternetMark $_.FullName }
    } else { Set-InternetMark $item.FullName }
}
# items that arrived while the tray wasn't running still get the internet mark
Get-ChildItem -LiteralPath $RecvDir -ErrorAction SilentlyContinue | ForEach-Object { $script:known[$_.Name] = $true; Set-InternetMarkTree $_ }
$script:lastUrl = $null          # set on the first status read, so old links don't notify

function Check-NewItems($s) {
    foreach ($f in Get-ChildItem -LiteralPath $RecvDir -ErrorAction SilentlyContinue) {
        if (-not $script:known.ContainsKey($f.Name)) {
            $script:known[$f.Name] = $true
            Set-InternetMarkTree $f
            $script:clickTarget = @{ kind = 'file'; value = $f.FullName }
            if ($f.PSIsContainer) {
                $n = @(Get-ChildItem -LiteralPath $f.FullName -File -Recurse -ErrorAction SilentlyContinue).Count
                $tray.Notify(5000, '收到 AirDrop 資料夾', "$($f.Name)（$n 個檔案，點這裡顯示）", 'Info')
            } else {
                $tray.Notify(5000, '收到 AirDrop 檔案', "$($f.Name)（點這裡顯示）", 'Info')
            }
        }
    }
    if ($s.ContainsKey('lasturl')) {
        if ($null -eq $script:lastUrl) { $script:lastUrl = $s.lasturl }
        elseif ($s.lasturl -and $s.lasturl -ne $script:lastUrl -and (Test-SafeUrl $s.lasturl)) {
            $script:lastUrl = $s.lasturl
            $script:clickTarget = @{ kind = 'url'; value = $s.lasturl }
            $tray.Notify(5000, '收到 AirDrop 連結（點這裡開啟）', $s.lasturl, 'Info')
        }
    }
}

$tray.Add_BalloonTipClicked({
    $t = $script:clickTarget
    if (-not $t) { return }
    if ($t.kind -eq 'file' -and (Test-Path $t.value)) {
        Start-Process explorer.exe "/select,`"$($t.value)`""
    } elseif ($t.kind -eq 'url' -and (Test-SafeUrl $t.value)) {
        Start-Process $t.value
    }
})

# ---- sending: BLE wake relay ----------------------------------------------
# owly (in WSL) registers its AirDrop wake advert with airdrop-bluez-shim, which
# writes it to ble.txt; we broadcast it with Windows' Bluetooth via ble-adv.exe.
$BleFile = Join-Path $AppDir 'ble.txt'
$BleExe  = Join-Path $AppDir 'ble\ble-adv.exe'
$script:ble = $null
$script:bleIn = $null
$script:bleLast = ''

function Start-Ble {
    if ($script:ble -and -not $script:ble.HasExited) { return }
    $psi = New-Object System.Diagnostics.ProcessStartInfo $BleExe
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardInput = $true
    $script:ble = [Diagnostics.Process]::Start($psi)
    $script:bleIn = New-Object System.IO.StreamWriter($script:ble.StandardInput.BaseStream, (New-Object Text.UTF8Encoding $false))
    $script:bleIn.AutoFlush = $true
    $script:bleLast = ''   # re-send current state to the new process
}

function Stop-Ble {
    if ($script:bleIn) { try { $script:bleIn.WriteLine('STOP'); $script:bleIn.Close() } catch {} }
    $script:bleIn = $null
}

function Sync-Ble {
    $line = ''
    try { $line = ([IO.File]::ReadAllText($BleFile)).Trim() } catch { return }
    if (-not $line -or $line -eq $script:bleLast) { return }
    Start-Ble
    $p = $line -split ' '
    try {
        if ($p[0] -eq 'ADV' -and $p.Count -ge 3) { $script:bleIn.WriteLine("ADV $($p[1]) $($p[2])") }
        else { $script:bleIn.WriteLine('STOP') }
        $script:bleLast = $line
    } catch { $script:ble = $null }
}

$bleTimer = New-Object System.Windows.Forms.Timer
$bleTimer.Interval = 300
$bleTimer.Add_Tick({ Sync-Ble })

# ---- sending: target, requests, queue --------------------------------------
$Outbox       = Join-Path $AppDir 'outbox'
New-Item -ItemType Directory -Force $Outbox | Out-Null
$Utf8NoBom = New-Object Text.UTF8Encoding $false

function ConvertTo-WslPath([string]$p) {
    $full = [IO.Path]::GetFullPath($p)
    return '/mnt/' + $full.Substring(0, 1).ToLower() + ($full.Substring(2) -replace '\\', '/')
}

function Get-Target { return (Get-Setting 'target') }
function Set-Target([string]$name) {
    Set-Setting 'target' $name
    $miTarget.Text = "選擇傳送對象…（目前：$name）"
}

# Browse nearby receivers (≈15 s) and let the user pick one. Returns the name or ''.
function Select-Target([switch]$Force) {
    $cur = Get-Target
    if ($cur -and -not $Force) { return $cur }
    $out = Join-Path $Outbox 'browse.txt'
    Remove-Item $out -ErrorAction SilentlyContinue
    $tray.Notify(25000, 'AirDrop', '正在搜尋附近的 iPhone（約 25 秒）…請保持 iPhone 解鎖，AirDrop 設為「所有人」', 'Info')
    Start-Background 'wsl.exe' ("$WslExec /usr/local/bin/airdrop-ctl " + (Join-Args @('browse', (ConvertTo-WslPath $out)))) | Out-Null
    $deadline = (Get-Date).AddSeconds(50)
    while (-not (Test-Path $out) -and (Get-Date) -lt $deadline) {
        [System.Windows.Forms.Application]::DoEvents(); Start-Sleep -Milliseconds 100
    }
    $names = @()
    if (Test-Path $out) { $names = @([IO.File]::ReadAllLines($out) | Where-Object { $_ }) ; Remove-Item $out -ErrorAction SilentlyContinue }
    if ($names.Count -eq 0) {
        $tray.Notify(9000, 'AirDrop：找不到 iPhone，已取消', '請解鎖 iPhone，把 AirDrop 設為「所有人（10 分鐘）」後再傳一次。', 'Info')
        return ''
    }
    $f = New-Object System.Windows.Forms.Form
    $f.Text = '選擇傳送對象'
    $f.FormBorderStyle = 'FixedDialog'; $f.MaximizeBox = $false; $f.MinimizeBox = $false
    $f.StartPosition = 'CenterScreen'; $f.TopMost = $true
    $f.ClientSize = New-Object System.Drawing.Size 300, 210
    $lb = New-Object System.Windows.Forms.ListBox
    $lb.SetBounds(12, 12, 276, 150)
    $lb.Font = New-Object System.Drawing.Font 'Microsoft JhengHei UI', 11
    $names | ForEach-Object { [void]$lb.Items.Add($_) }
    $lb.SelectedIndex = [Math]::Max(0, [Array]::IndexOf($names, $cur))
    $ok = New-Object System.Windows.Forms.Button
    $ok.Text = '確定'; $ok.DialogResult = 'OK'; $ok.SetBounds(126, 172, 78, 28)
    $cancel = New-Object System.Windows.Forms.Button
    $cancel.Text = '取消'; $cancel.DialogResult = 'Cancel'; $cancel.SetBounds(210, 172, 78, 28)
    $lb.Add_DoubleClick({ $f.DialogResult = 'OK'; $f.Close() })
    $f.Controls.AddRange(@($lb, $ok, $cancel))
    $f.AcceptButton = $ok; $f.CancelButton = $cancel
    if ($f.ShowDialog() -ne 'OK' -or $lb.SelectedItem -eq $null) { return '' }
    $name = [string]$lb.SelectedItem
    Set-Target $name
    return $name
}

# Queue a send. Paths are Windows paths; Send To (send.ps1) writes the same format.
function New-SendRequest([string[]]$Paths = @(), [string]$Url = '') {
    $lines = @()
    if ($Url) { $lines += "URL:$Url" } else { $lines += $Paths }
    $id = Get-Date -Format 'yyyyMMdd-HHmmss-fff'
    $tmp = Join-Path $Outbox "$id.tmp"
    [IO.File]::WriteAllLines($tmp, [string[]]$lines, $Utf8NoBom)
    Move-Item $tmp (Join-Path $Outbox "$id.req")
}

$script:sending = $null    # @{ req=...; result=...; to=...; what=...; started=... }

$script:outboxBusy = $false
function Process-Outbox {
    if ($script:outboxBusy) { return }      # Select-Target pumps messages; don't re-enter
    $script:outboxBusy = $true
    try { Process-OutboxCore } finally { $script:outboxBusy = $false }
}

$StallMinutes = 3   # give up only when a send makes no progress for this long

function Process-OutboxCore {
    if ($script:sending) {
        $s = $script:sending
        # progress written by airdrop-ctl send: "stage=sending sent=N total=M"
        $p = ''
        try { $p = ([IO.File]::ReadAllText($s.progress)).Trim() } catch {}
        if ($p -and $p -ne $s.lastProgress) { $s.lastProgress = $p; $s.lastChange = Get-Date }
        if ($p -match 'stage=(\w+) sent=(\d+) total=(\d+)') {
            $stage = $matches[1]; $sent = [double]$matches[2]; $total = [double]$matches[3]
            $script:sendStatus = switch ($stage) {
                'searching'  { "正在尋找 $($s.to)…" }
                'connecting' { "已找到 $($s.to)，等待接受…" }
                default      { if ($total -gt 0) { "傳送中 {0:0}%（{1}）" -f (100 * $sent / $total), $s.what } else { "傳送中…（$($s.what)）" } }
            }
        }
        if (-not (Test-Path $s.result) -and ((Get-Date) - $s.lastChange).TotalMinutes -gt $StallMinutes) {
            # never kill the wsl.exe client; just stop waiting for it
            Remove-Item $s.req, $s.progress -ErrorAction SilentlyContinue
            $script:sending = $null; $script:sendStatus = $null
            $tray.Notify(9000, 'AirDrop 傳送逾時', "$($s.what) → $($s.to)：$StallMinutes 分鐘沒有進度", 'Info')
            return
        }
        if (Test-Path $s.result) {
            $txt = [IO.File]::ReadAllText($s.result, [Text.Encoding]::UTF8)
            Remove-Item $s.req, $s.result, $s.progress -ErrorAction SilentlyContinue
            $script:sending = $null; $script:sendStatus = $null
            if ($txt -match '(?m)^rc=0' -and $txt -match '(?m)^delivered') {
                $tray.Notify(6000, 'AirDrop 已送達', "$($s.what) → $($s.to)", 'Info')
            } elseif ($txt -match '(?m)declined|rejected') {
                $tray.Notify(7000, 'AirDrop 被拒絕', "$($s.to) 拒絕了 $($s.what)", 'Info')
            } elseif ($txt -notmatch '(?m)^sending to ') {
                # never got as far as connecting: phone asleep/locked, not in
                # Everyone mode, or renamed since it was picked
                $tray.Notify(10000, "AirDrop：找不到「$($s.to)」",
                    'iPhone 要解鎖、AirDrop 設為「所有人（10 分鐘）」。如果 iPhone 改過名稱，請用「選擇傳送對象」重新選。', 'Info')
            } else {
                $last = ($txt -split "`n" | Where-Object { $_.Trim() } | Select-Object -Last 1)
                $tray.Notify(9000, 'AirDrop 傳送失敗', "$($s.what)：$last", 'Info')
            }
        }
        return
    }
    $next = Get-ChildItem -File (Join-Path $Outbox '*.req') -ErrorAction SilentlyContinue | Sort-Object Name | Select-Object -First 1
    if (-not $next) { return }
    # Only start once the AWDL radio is up (e.g. right after 繼續接收 / boot WSL
    # takes ~30-60 s); until then the request just waits in the queue.
    if ($script:paused) { $script:sendStatus = '已暫停：按「繼續接收」後才會傳送'; return }
    $st = Get-Status
    if ($st.awdl -ne 'up' -or $st.radio -ne 'active') { $script:sendStatus = '等待 AirDrop 就緒後傳送…'; return }
    $lines = @([IO.File]::ReadAllLines($next.FullName, [Text.Encoding]::UTF8) | Where-Object { $_ })
    if (-not ($lines | Where-Object { $_ -like 'TO:*' })) {
        $to = Select-Target
        if (-not $to) { Remove-Item $next.FullName -ErrorAction SilentlyContinue; return }
        $lines = @("TO:$to") + $lines
        [IO.File]::WriteAllLines($next.FullName, [string[]]$lines, $Utf8NoBom)
    }
    $to   = (($lines | Where-Object { $_ -like 'TO:*' } | Select-Object -First 1) -replace '^TO:', '')
    $url  = (($lines | Where-Object { $_ -like 'URL:*' } | Select-Object -First 1) -replace '^URL:', '')
    $files = @($lines | Where-Object { $_ -notlike 'TO:*' -and $_ -notlike 'URL:*' })
    if ($url) { $what = $url }
    elseif ($files.Count -eq 1) { $what = [IO.Path]::GetFileName($files[0]) }
    else { $what = "$($files.Count) 個檔案" }
    $script:sending = @{
        req = $next.FullName; result = [IO.Path]::ChangeExtension($next.FullName, '.result')
        progress = [IO.Path]::ChangeExtension($next.FullName, '.progress')
        to = $to; what = $what; started = Get-Date; lastChange = Get-Date; lastProgress = ''
    }
    $script:sendStatus = "正在尋找 $to…"
    $tray.Notify(6000, 'AirDrop 傳送中…', "$what → $to（請在 iPhone 上接受）", 'Info')
    Start-Background 'wsl.exe' ("$WslExec /usr/local/bin/airdrop-ctl " + (Join-Args @('send', (ConvertTo-WslPath $next.FullName)))) | Out-Null
}

# ---- periodic status -------------------------------------------------------
function Update-Status {
    $s = Get-Status
    $t = Get-StatusText $s
    $miStatus.Text = "狀態：$t"
    $tip = "AirDrop：$t"
    if ($tip.Length -gt 63) { $tip = $tip.Substring(0, 63) }
    $tray.Text = $tip
    if ($t -like '就緒*')                          { $tray.Icon = $iconOk }
    elseif ($t -like '找不到*' -or $t -like '後端*' -or $t -like '沒插*' -or $t -like '新 USB*' -or
            $t -like 'WSL 核心*' -or $t -like '驅動重新編譯失敗*') { $tray.Icon = $iconBad }
    else                                           { $tray.Icon = $iconWait }
    if ($script:paused) { $miPause.Text = '繼續接收' } else { $miPause.Text = '暫停接收' }
    if ($script:sendStatus) {   # show send progress in the tooltip
        $tip = "AirDrop：$script:sendStatus"
        if ($tip.Length -gt 63) { $tip = $tip.Substring(0, 63) }
        $tray.Text = $tip
    }
    Check-NewItems $s
}

$timer = New-Object System.Windows.Forms.Timer
$timer.Interval = 5000
$ErrLog = Join-Path $AppDir 'tray-error.log'
function Write-ErrLog([string]$msg) {
    try {
        if ((Test-Path $ErrLog) -and (Get-Item $ErrLog).Length -gt 256KB) { Move-Item $ErrLog "$ErrLog.old" -Force }
        Add-Content -Path $ErrLog -Encoding UTF8 -Value "$(Get-Date -Format s) $msg"
    } catch {}
}
$script:lastTick = Get-Date
$timer.Add_Tick({
    try {
        # a gap much longer than the 5 s interval means the PC was asleep: the
        # usbip link to WSL often doesn't survive that, so re-attach from scratch
        $gap = ((Get-Date) - $script:lastTick).TotalSeconds
        $script:lastTick = Get-Date
        if ($gap -gt 60 -and -not $script:paused) {
            Write-ErrLog "resume after $([int]$gap) s: re-attaching the adapter"
            Stop-Attacher
        }
        Start-Backend; Update-Status; Process-Outbox
    }
    catch { Write-ErrLog "$($_.Exception.Message) @ $($_.InvocationInfo.PositionMessage)" }
})

$t0 = Get-Target
if ($t0) { $miTarget.Text = "選擇傳送對象…（目前：$t0）" }
Start-Ble
$bleTimer.Start()
# leftovers from an earlier tray instance (not when paused: calling into WSL
# would boot it just to idle out again)
if (-not $script:paused) { Stop-AttachHelpers }
Start-Backend
$timer.Start()
Update-Status
[System.Windows.Forms.Application]::Run()
$mutex.ReleaseMutex()
