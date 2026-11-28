# send.ps1 - Explorer "Send To > iPhone (AirDrop)": queue files for the tray app.
param([Parameter(ValueFromRemainingArguments = $true)][string[]]$Paths)
$AppDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$Outbox = Join-Path $AppDir 'outbox'
New-Item -ItemType Directory -Force $Outbox | Out-Null

$files = @($Paths | Where-Object { $_ -and (Test-Path -LiteralPath $_ -PathType Leaf) } |
           ForEach-Object { (Resolve-Path -LiteralPath $_).ProviderPath })
if ($files.Count -eq 0) { exit }

$id = Get-Date -Format 'yyyyMMdd-HHmmss-fff'
$tmp = Join-Path $Outbox "$id.tmp"
[IO.File]::WriteAllLines($tmp, [string[]]$files, (New-Object Text.UTF8Encoding $false))
Move-Item -LiteralPath $tmp (Join-Path $Outbox "$id.req")

# make sure the tray app is running to pick it up
$running = Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" |
           Where-Object { $_.CommandLine -match 'AirDropTray\.ps1' }
if (-not $running) { Start-Process wscript.exe ('"' + (Join-Path $AppDir 'start.vbs') + '"') }
