<#
.SYNOPSIS
  Install AirDrop-WSL: AirDrop between Windows and iPhone/Mac through a USB
  Wi-Fi adapter (RTL8811AU/8821AU) passed into WSL2.

.DESCRIPTION
  Run in a normal (non-admin) PowerShell from the repo folder:
      powershell -ExecutionPolicy Bypass -File .\install.ps1
  Windows will ask for admin approval (UAC) where it is needed: installing
  usbipd-win and sharing the USB adapter. Building the Wi-Fi driver for the
  WSL kernel takes 15-30 minutes the first time.
#>
param(
    [string]$InstallDir = (Join-Path $env:USERPROFILE 'AirDropTray'),
    [string]$Distro     = 'Ubuntu-24.04',
    [string]$RecvDir    = (Join-Path $env:USERPROFILE 'Downloads\AirDrop'),
    [string]$HwIds      = '2357:011e,2357:0120,2357:011f',
    [switch]$Rebuild
)
$ErrorActionPreference = 'Stop'
$Repo   = Split-Path -Parent $MyInvocation.MyCommand.Path
$Usbipd = 'C:\Program Files\usbipd-win\usbipd.exe'

function Step($msg) { Write-Host "`n== $msg" -ForegroundColor Cyan }
function Wsl-Root([string]$cmd) {
    # never kill a wsl.exe client mid-call (it can crash WSL's /init); just wait
    & wsl.exe -d $Distro -u root -- bash -c $cmd
    if ($LASTEXITCODE -ne 0) { throw "WSL command failed ($LASTEXITCODE): $cmd" }
}

# ---- 1. WSL + distro -------------------------------------------------------
Step "WSL and $Distro"
$null = & wsl.exe --version 2>$null
if ($LASTEXITCODE -ne 0) {
    throw "WSL is not installed or too old. Run 'wsl --install' (as admin), reboot, then run this again."
}
$distros = (& wsl.exe -l -q) -replace "`0", '' | ForEach-Object { $_.Trim() } | Where-Object { $_ }
if ($distros -notcontains $Distro) {
    Write-Host "Installing $Distro..."
    & wsl.exe --install -d $Distro --no-launch
    if ($LASTEXITCODE -ne 0) { throw "Could not install $Distro" }
}
# (no double quotes inside bash -c strings: PowerShell 5.1 doesn't escape them for native programs)
$systemd = & wsl.exe -d $Distro -u root -- bash -c 'grep -qs ^systemd=true /etc/wsl.conf && echo yes'
if ($systemd -ne 'yes') {
    Write-Host 'Enabling systemd in the distro...'
    Wsl-Root 'echo [boot] >> /etc/wsl.conf; echo systemd=true >> /etc/wsl.conf'
    & wsl.exe --terminate $Distro | Out-Null
}

# ---- 2. usbipd-win ---------------------------------------------------------
Step 'usbipd-win'
if (-not (Test-Path $Usbipd)) {
    Write-Host 'Installing usbipd-win with winget (Windows will ask for approval)...'
    & winget install --exact dorssel.usbipd-win
    if (-not (Test-Path $Usbipd)) { throw 'usbipd-win did not install; install it from https://github.com/dorssel/usbipd-win/releases and run this again.' }
}

# ---- 3. Windows app files --------------------------------------------------
Step "Tray app -> $InstallDir"
New-Item -ItemType Directory -Force $InstallDir, $RecvDir, (Join-Path $InstallDir 'outbox') | Out-Null
foreach ($f in 'AirDropTray.ps1', 'start.vbs', 'send.ps1', 'send.vbs') {
    Copy-Item (Join-Path $Repo "windows\$f") $InstallDir -Force
}
[IO.File]::WriteAllLines((Join-Path $InstallDir 'config.txt'),
    [string[]]@("distro=$Distro", "hwids=$HwIds", "recvdir=$RecvDir"), (New-Object Text.UTF8Encoding $false))

# ---- 4. BLE helper (wakes the iPhone for sending) --------------------------
Step 'BLE helper (ble-adv.exe)'
$bleExe = Join-Path $InstallDir 'ble\ble-adv.exe'
if ($Rebuild -or -not (Test-Path $bleExe)) {
    if (-not (Get-Command dotnet -ErrorAction SilentlyContinue) -or -not (& dotnet --list-sdks)) {
        Write-Host 'Installing the .NET SDK with winget (needed once, to build ble-adv.exe)...'
        & winget install --exact Microsoft.DotNet.SDK.9
        $env:PATH = [Environment]::GetEnvironmentVariable('PATH', 'Machine') + ';' + [Environment]::GetEnvironmentVariable('PATH', 'User')
    }
    & dotnet publish (Join-Path $Repo 'windows\ble-adv\ble-adv.csproj') -c Release -r win-x64 --self-contained `
        -p:PublishSingleFile=true -o (Join-Path $InstallDir 'ble') --nologo
    if ($LASTEXITCODE -ne 0 -or -not (Test-Path $bleExe)) { throw 'Building ble-adv.exe failed' }
}

# ---- 5. WSL side: owly, patched rtw88 driver, services ---------------------
Step 'WSL side (driver build takes 15-30 min the first time)'
$wslRepo = (& wsl.exe -d $Distro -u root -- wslpath -u ($Repo -replace '\\', '/')).Trim()
$stage = '/tmp/airdrop-wsl-setup'
# copy out of /mnt/c and strip CR, in case the checkout has Windows line endings
Wsl-Root "rm -rf $stage && cp -r '$wslRepo/wsl' $stage && find $stage -type f -exec sed -i 's/\r`$//' {} + && chmod +x $stage/*.sh"
$rb = if ($Rebuild) { ' --rebuild' } else { '' }
Wsl-Root "$stage/setup.sh --win-app-dir '$InstallDir' --recv-dir '$RecvDir'$rb"

# ---- 6. share the USB adapter with WSL (admin, once per device) ------------
Step 'USB adapter'
$re = (($HwIds -split '[,\s]+' | Where-Object { $_ } | ForEach-Object { [regex]::Escape($_.ToLower()) }) -join '|')
$line = & $Usbipd list 2>$null | Where-Object { $_ -match "^\s*\d+-\d+\s+($re)\s" } | Select-Object -First 1
if (-not $line) {
    Write-Warning "No supported adapter ($HwIds) is plugged in. Plug it in, then use the tray menu item 共享網卡（需管理員）."
} elseif ($line -match 'Not shared') {
    $busid = ($line -split '\s+' | Where-Object { $_ })[0]
    Write-Host "Sharing adapter $busid with WSL (Windows will ask for approval)..."
    # plain bind first; --force is needed when another USB filter (e.g. UsbDk) is installed
    $cmd = "& '$Usbipd' bind --busid $busid; if (`$LASTEXITCODE -ne 0 -or (& '$Usbipd' list | Select-String '^\s*$busid\s.*Not shared')) { & '$Usbipd' bind --force --busid $busid }"
    Start-Process powershell.exe -Verb RunAs -Wait -WindowStyle Hidden -ArgumentList '-NoProfile', '-Command', $cmd
    Write-Host 'If the tray stays red after this, unplug and replug the adapter once.'
} else {
    Write-Host "Adapter already shared: $line"
}

# ---- 7. autostart (Task Scheduler) + Explorer "Send to" --------------------
Step 'Autostart and Send To'
$user = "$env:USERDOMAIN\$env:USERNAME"
$trigger = New-ScheduledTaskTrigger -AtLogOn -User $user
$trigger.Delay = 'PT20S'
Register-ScheduledTask -TaskName 'AirDropTray' -Description 'Start the AirDrop-WSL tray app at logon' -Force `
    -Action (New-ScheduledTaskAction -Execute "$env:WINDIR\System32\wscript.exe" -Argument ('"' + (Join-Path $InstallDir 'start.vbs') + '"')) `
    -Trigger $trigger `
    -Principal (New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Limited) `
    -Settings (New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit ([TimeSpan]::Zero) -MultipleInstances IgnoreNew) | Out-Null
$lnk = Join-Path ([Environment]::GetFolderPath('SendTo')) 'iPhone (AirDrop).lnk'
$s = (New-Object -ComObject WScript.Shell).CreateShortcut($lnk)
$s.TargetPath = "$env:WINDIR\System32\wscript.exe"
$s.Arguments = '"' + (Join-Path $InstallDir 'send.vbs') + '"'
$s.IconLocation = "$env:WINDIR\System32\shell32.dll,138"
$s.Description = 'Send with AirDrop'
$s.Save()

# ---- 8. start ----------------------------------------------------------------
Step 'Starting the tray app'
Start-ScheduledTask -TaskName 'AirDropTray'
Write-Host @"

Done. In about a minute the AirDrop icon in the notification area turns blue.
 - Receive: on the iPhone set AirDrop to "Everyone for 10 Minutes", share, pick this PC.
   Files land in $RecvDir
 - Send: right-click a file > Send to > iPhone (AirDrop), or use the tray menu.
   Windows Bluetooth must be on; the iPhone must be unlocked.
"@ -ForegroundColor Green
