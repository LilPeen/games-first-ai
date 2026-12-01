# games-first-ai pause watch (optional). The GPU guard only looks once a minute, so after a capture/streaming app opens
# the AI could hold the card (and a lot of VRAM) for a minute or more. This loop checks every 2 s and stops the AI as
# soon as one of the PauseApps from guard.json has been open for two checks in a row (a 1-second background updater
# doesn't count). The GPU guard then keeps it paused while the app is open and resumes CalmMinutes after it closes.
# Runs at startup as SYSTEM (scheduled task "GamesFirstAI Pause Watch").
$ErrorActionPreference = 'Continue'
$Dir = $PSScriptRoot
$StateFile = Join-Path $Dir 'guard-state.json'
$Log = Join-Path $Dir 'pause-watch.log'
$cfgFile = Join-Path $Dir 'guard.json'
$Task = 'GamesFirstAI Ollama'; $ExtraTasks = @(); $PauseApps = @(); $BusyMinutes = 2
if (Test-Path $cfgFile) {
    $j = Get-Content $cfgFile -Raw | ConvertFrom-Json
    if ($j.OllamaTask) { $Task = [string]$j.OllamaTask }
    if ($j.ExtraTasks) { $ExtraTasks = @($j.ExtraTasks) }
    if ($j.PauseApps) { $PauseApps = @($j.PauseApps) }
    if ($j.BusyMinutes) { $BusyMinutes = [int]$j.BusyMinutes }
}
if (-not $PauseApps.Count) { "$(Get-Date -Format s) no PauseApps in guard.json, nothing to watch" | Add-Content $Log; exit 0 }

$seen = 0
"$(Get-Date -Format s) watch started: $($PauseApps -join ', ')" | Add-Content $Log
while ($true) {
    try {
        $cap = @(Get-Process -Name $PauseApps -ErrorAction SilentlyContinue)
        if ($cap.Count) { $seen++ } else { $seen = 0 }
        if ($seen -ge 2 -and @(Get-Process -Name 'ollama*', 'llama-server*' -ErrorAction SilentlyContinue).Count) {
            Stop-ScheduledTask -TaskName $Task -ErrorAction SilentlyContinue
            foreach ($t in $ExtraTasks) { Stop-ScheduledTask -TaskName $t -ErrorAction SilentlyContinue }
            Get-Process -Name 'ollama*', 'llama-server*' -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
            @{ busy = $true; hot = $BusyMinutes; calm = 0 } | ConvertTo-Json | Set-Content $StateFile
            "$(Get-Date -Format s) paused AI: $($cap[0].ProcessName) is open" | Add-Content $Log
            if ((Get-Item $Log).Length -gt 1MB) { $l = Get-Content $Log; $l | Select-Object -Last 2000 | Set-Content $Log }
        }
    } catch { }
    Start-Sleep -Seconds 2
}
