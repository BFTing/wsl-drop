<#
.SYNOPSIS
  Remove wsl-drop. Received files in Downloads\AirDrop are kept.
  The WSL distro, usbipd-win and the adapter's share setting are left alone.
#>
param(
    [string]$InstallDir = (Join-Path $env:USERPROFILE 'AirDropTray'),
    [string]$Distro     = 'Ubuntu-24.04'
)
$Usbipd = 'C:\Program Files\usbipd-win\usbipd.exe'

Write-Host '== stopping the tray app'
Get-CimInstance Win32_Process | Where-Object {
    ($_.Name -eq 'powershell.exe' -and $_.CommandLine -match 'AirDropTray\.ps1') -or
    $_.Name -eq 'ble-adv.exe' -or
    ($_.Name -eq 'usbipd.exe' -and $_.CommandLine -match 'auto-attach')
} | ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }

Write-Host '== autostart and Send To'
Unregister-ScheduledTask -TaskName 'AirDropTray' -Confirm:$false -ErrorAction SilentlyContinue
Remove-Item (Join-Path ([Environment]::GetFolderPath('SendTo')) 'iPhone (AirDrop).lnk') -ErrorAction SilentlyContinue

Write-Host '== WSL services'
# Written to a script file and run with --exec: PowerShell 5.1 mangles double
# quotes in arguments to native programs, so no inline bash -c here.
$sh = @'
pkill -f usbip-auto-attach
pkill -xf 'sleep infinity'
systemctl disable --now airdrop-receive airdrop-radio airdrop-mover airdrop-status airdrop-bluez-shim airdrop-rtw88 2>/dev/null
rm -f /etc/systemd/system/airdrop-*.service /etc/dbus-1/system.d/airdrop-bluez-shim.conf /usr/local/bin/airdrop-ctl
rm -rf /etc/systemd/system/airdrop-receive.service.d /usr/local/lib/airdrop-wsl /opt/airdrop-wsl /etc/airdrop-wsl.conf
# owly config: only remove it if it is still the copy setup.sh installed
rec=$(cat /var/lib/airdrop-wsl/radio.toml.sha256 2>/dev/null)
cur=$(sha256sum /etc/owly/radio.toml 2>/dev/null | cut -d' ' -f1)
if [ -n "$rec" ] && [ "$rec" = "$cur" ]; then rm -f /etc/owly/radio.toml; else echo kept /etc/owly/radio.toml - it was edited; fi
rm -f /etc/owly/radio.toml.wsl-drop-new
rm -rf /var/lib/airdrop-wsl /var/log/airdrop-rebuild.log
systemctl daemon-reload; systemctl reload dbus
rm -rf /var/cache/airdrop-wsl
echo "owly is still installed (apt remove owly to remove it)"
'@
$tmp = Join-Path $env:TEMP "wsl-drop-uninstall-$PID.sh"
[IO.File]::WriteAllText($tmp, ($sh -replace "`r`n", "`n"), (New-Object Text.UTF8Encoding $false))
$tmpWsl = (& wsl.exe -d $Distro --exec wslpath -u ($tmp -replace '\\', '/')).Trim()
& wsl.exe -d $Distro -u root --exec bash $tmpWsl
Remove-Item $tmp -ErrorAction SilentlyContinue

Write-Host "== removing $InstallDir"
Remove-Item -Recurse -Force $InstallDir -ErrorAction SilentlyContinue
Write-Host 'Done.'
