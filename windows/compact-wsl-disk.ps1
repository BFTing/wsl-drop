<#
.SYNOPSIS
  Shrink a WSL distro's ext4.vhdx after big files were deleted inside it (the
  driver build uses ~15 GB and then deletes it, but the .vhdx never shrinks).

.DESCRIPTION
  Run it as your normal user (NOT elevated): it trims free space inside WSL and
  shuts WSL down as you, then asks Windows for admin approval only for the
  diskpart step. (An elevated wsl.exe doesn't reliably reach your own WSL
  session, so no WSL command runs elevated.)
  Uses the safe route (fstrim + diskpart compact), not WSL's sparse-VHD mode,
  which WSL itself disables because it can corrupt data.
#>
param([string]$Distro = 'Ubuntu-24.04')
$ErrorActionPreference = 'Stop'

$key = Get-ChildItem 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Lxss' |
       ForEach-Object { Get-ItemProperty $_.PSPath } | Where-Object DistributionName -eq $Distro
if (-not $key) { throw "WSL distro $Distro not found" }
$vhdx = Join-Path $key.BasePath 'ext4.vhdx'
if (-not (Test-Path $vhdx)) { throw "$vhdx not found" }
$before = (Get-Item $vhdx).Length

Write-Host "Trimming free space inside $Distro..."
& wsl.exe -d $Distro -u root --exec fstrim -av
Write-Host 'Shutting down WSL...'
& wsl.exe --shutdown
Start-Sleep -Seconds 5

# only this part needs admin
$dp = Join-Path $env:TEMP "compact-wsl-disk-$PID.txt"
@"
select vdisk file="$vhdx"
attach vdisk readonly
compact vdisk
detach vdisk
"@ | Set-Content -Path $dp -Encoding ASCII
Write-Host "Compacting $vhdx (Windows will ask for approval; can take a few minutes)..."
$p = Start-Process diskpart.exe -ArgumentList "/s `"$dp`"" -Verb RunAs -Wait -PassThru -WindowStyle Hidden
Remove-Item $dp -ErrorAction SilentlyContinue
if ($p.ExitCode -ne 0) { throw "diskpart failed (exit $($p.ExitCode))" }

$after = (Get-Item $vhdx).Length
Write-Host ("Done: {0:N1} GB -> {1:N1} GB" -f ($before / 1GB), ($after / 1GB))
