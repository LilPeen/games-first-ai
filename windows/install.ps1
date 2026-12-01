# games-first-ai: turn this gaming PC's GPU into a node for the router. Games always win.
# Run once from an ADMIN PowerShell in this folder:
#   powershell -ExecutionPolicy Bypass -File .\install.ps1 -RouterAddress <router LAN IP>
#
# What it does:
#  - installs Ollama silently into $InstallDir (no tray icon, no per-user autostart)
#  - scheduled task "GamesFirstAI Ollama": runs ollama-serve.cmd as SYSTEM at boot, so it works with nobody signed in
#  - scheduled task "GamesFirstAI GPU Guard": every minute; stops Ollama while a game uses the GPU, restarts it after
#  - scheduled task "GamesFirstAI Pause Watch" (unless -NoPauseWatch): stops the AI within seconds when a capture app opens
#  - firewall: port 11434 only from -RouterAddress (plus -AllowAddress), and drops Ollama's own allow-all rules
#  - locks the folder to SYSTEM + Administrators
# Re-running is safe (it updates scripts and tasks, keeps your guard.json and models). Undo with uninstall.ps1.
param(
    [Parameter(Mandatory = $true)] [string[]] $RouterAddress,   # IPs or CIDR ranges allowed to reach Ollama
    [string[]] $AllowAddress = @(),                              # extra addresses, e.g. a box you pull models from
    [string] $InstallDir = 'C:\ProgramData\GamesFirstAI',
    [switch] $SkipOllamaDownload,                                # Ollama already in $InstallDir\Ollama
    [switch] $NoPauseWatch,
    [switch] $Hide                                               # hide the folder and the Ollama uninstall entry
)
$ErrorActionPreference = 'Stop'
$me = [Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
if (-not $me.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Write-Host 'Run this from an ADMIN PowerShell (right-click PowerShell > Run as administrator).' -ForegroundColor Red
    exit 1
}
$Src = $PSScriptRoot
$App = Join-Path $InstallDir 'Ollama'
New-Item -ItemType Directory -Force -Path $InstallDir, (Join-Path $InstallDir 'models') | Out-Null

# ---- Ollama
if (-not $SkipOllamaDownload) {
    Write-Host 'Downloading Ollama (about 1 GB)...'
    $setup = Join-Path $env:TEMP 'OllamaSetup.exe'
    $ProgressPreference = 'SilentlyContinue'
    Invoke-WebRequest -Uri 'https://ollama.com/download/OllamaSetup.exe' -OutFile $setup -UseBasicParsing
    Write-Host 'Installing silently...'
    # Wait for the installer process only: Start-Process -Wait would also wait for the tray app it launches at the end.
    $p = Start-Process -FilePath $setup -ArgumentList "/VERYSILENT /SUPPRESSMSGBOXES /NORESTART /DIR=`"$App`"" -PassThru
    $p.WaitForExit()
    Remove-Item $setup -Force -ErrorAction SilentlyContinue
}
if (-not (Test-Path (Join-Path $App 'ollama.exe'))) { Write-Host "Ollama not found at $App\ollama.exe" -ForegroundColor Red; exit 1 }

# The installer starts the tray app and adds it to the user's startup; the SYSTEM task replaces both.
Get-Process -Name 'ollama app', 'ollama' -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
Get-ChildItem 'C:\Users\*\AppData\Roaming\Microsoft\Windows\Start Menu\Programs\Startup\Ollama.lnk' -ErrorAction SilentlyContinue | Remove-Item -Force
if ($Hide) {
    foreach ($root in 'HKCU:', 'HKLM:') {
        Get-ChildItem "$root\Software\Microsoft\Windows\CurrentVersion\Uninstall" -ErrorAction SilentlyContinue |
            Where-Object { (Get-ItemProperty $_.PSPath).DisplayName -like 'Ollama*' } |
            ForEach-Object { Set-ItemProperty $_.PSPath -Name SystemComponent -Value 1 -Type DWord }
    }
}

# ---- scripts
foreach ($f in 'gpu-guard.ps1', 'pause-watch.ps1', 'ollama-serve.cmd') { Copy-Item (Join-Path $Src $f) (Join-Path $InstallDir $f) -Force }
$guardCfg = Join-Path $InstallDir 'guard.json'
if (-not (Test-Path $guardCfg)) {
    $from = Join-Path $Src 'guard.json'
    if (-not (Test-Path $from)) { $from = Join-Path $Src 'guard.example.json' }
    Copy-Item $from $guardCfg
}

# ---- scheduled tasks (SYSTEM, hidden)
$sys = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
$set = New-ScheduledTaskSettingsSet -Hidden -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit ([TimeSpan]::Zero) -MultipleInstances IgnoreNew
Register-ScheduledTask -TaskName 'GamesFirstAI Ollama' -Force -Principal $sys -Settings $set -Trigger (New-ScheduledTaskTrigger -AtStartup) `
    -Action (New-ScheduledTaskAction -Execute 'cmd.exe' -Argument "/c `"$InstallDir\ollama-serve.cmd`"") | Out-Null

$every = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) -RepetitionInterval (New-TimeSpan -Minutes 1) -RepetitionDuration (New-TimeSpan -Days 3650)
Register-ScheduledTask -TaskName 'GamesFirstAI GPU Guard' -Force -Principal $sys -Settings $set -Trigger $every `
    -Action (New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$InstallDir\gpu-guard.ps1`"") | Out-Null

if ($NoPauseWatch) {
    Unregister-ScheduledTask -TaskName 'GamesFirstAI Pause Watch' -Confirm:$false -ErrorAction SilentlyContinue
} else {
    $wset = New-ScheduledTaskSettingsSet -Hidden -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -ExecutionTimeLimit ([TimeSpan]::Zero) `
        -RestartCount 999 -RestartInterval (New-TimeSpan -Minutes 1) -MultipleInstances IgnoreNew
    Register-ScheduledTask -TaskName 'GamesFirstAI Pause Watch' -Force -Principal $sys -Settings $wset -Trigger (New-ScheduledTaskTrigger -AtStartup) `
        -Action (New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$InstallDir\pause-watch.ps1`"") | Out-Null
}

# ---- firewall: only the router (and -AllowAddress) may reach Ollama
Get-NetFirewallRule -DisplayName 'GamesFirstAI*' -ErrorAction SilentlyContinue | Remove-NetFirewallRule
New-NetFirewallRule -DisplayName 'GamesFirstAI Ollama (router only)' -Direction Inbound -Protocol TCP -LocalPort 11434 `
    -RemoteAddress (@($RouterAddress) + @($AllowAddress)) -Action Allow -Profile Any | Out-Null
# Ollama's installer may add allow-all rules for ollama.exe; remove them so the rule above is the only way in.
Get-NetFirewallApplicationFilter -ErrorAction SilentlyContinue | Where-Object { $_.Program -like '*ollama*' } |
    Get-NetFirewallRule -ErrorAction SilentlyContinue | Where-Object { $_.DisplayName -notlike 'GamesFirstAI*' } | Remove-NetFirewallRule

# ---- lock the folder: SYSTEM and Administrators only
icacls $InstallDir /inheritance:r /grant:r 'SYSTEM:(OI)(CI)F' 'Administrators:(OI)(CI)F' | Out-Null
if ($Hide) { $item = Get-Item $InstallDir -Force; $item.Attributes = $item.Attributes -bor [IO.FileAttributes]::Hidden }

# ---- start and check
Start-ScheduledTask -TaskName 'GamesFirstAI Ollama'
if (-not $NoPauseWatch) { Start-ScheduledTask -TaskName 'GamesFirstAI Pause Watch' }
Start-Sleep -Seconds 8
$ok = $false; $v = ''
try { $v = (Invoke-RestMethod -Uri "http://127.0.0.1:11434/api/version" -TimeoutSec 5).version; $ok = $true } catch { }
$gpu = (Get-CimInstance Win32_VideoController | Select-Object -First 1).Name
Write-Host ''
if ($ok) { Write-Host "DONE. Ollama $v is running as SYSTEM on port 11434." -ForegroundColor Green } else { Write-Host 'Installed, but Ollama did not answer yet. Reboot, then check ollama.log in the install folder.' -ForegroundColor Yellow }
Write-Host "Add this PC to the router's config.toml:  $env:COMPUTERNAME  ($gpu)"
Write-Host "Pull models from an admin shell here:  & `"$App\ollama.exe`" pull qwen3:8b"
