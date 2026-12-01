# games-first-ai GPU guard. Runs every minute as SYSTEM (scheduled task "GamesFirstAI GPU Guard").
#
# It measures how hard OTHER programs (games, renders) use the GPU, ignoring Ollama and anything listed in
# OwnProcessPaths. Heavy use for BusyMinutes runs in a row -> unload the models and stop Ollama, so the AI never steals
# frames or VRAM. Calm for CalmMinutes runs in a row -> start Ollama again. While Ollama is stopped the router sees the
# PC as down and sends requests to the next GPU.
#
# Capture/streaming apps (PauseApps) mostly use the video engines and lots of VRAM, which the load figure ignores, so
# while one of them is open the AI stays paused regardless of load.
#
# Settings: guard.json next to this script (see guard.example.json). Log: gpu-guard.csv. State: guard-state.json.
$ErrorActionPreference = 'Stop'
$Dir = $PSScriptRoot
$StateFile = Join-Path $Dir 'guard-state.json'
$LogFile = Join-Path $Dir 'gpu-guard.csv'

$cfg = @{
    BusyPercent = 50; CalmPercent = 25; BusyMinutes = 2; CalmMinutes = 5
    OllamaTask = 'GamesFirstAI Ollama'; ExtraTasks = @(); OwnProcessPaths = @(); PauseApps = @()
}
$cfgFile = Join-Path $Dir 'guard.json'
if (Test-Path $cfgFile) {
    $j = Get-Content $cfgFile -Raw | ConvertFrom-Json
    foreach ($p in $j.PSObject.Properties) { $cfg[$p.Name] = $p.Value }
}
$BusyPct = [double]$cfg.BusyPercent; $CalmPct = [double]$cfg.CalmPercent
$BusyMinutes = [int]$cfg.BusyMinutes; $CalmMinutes = [int]$cfg.CalmMinutes
$Task = [string]$cfg.OllamaTask
$ExtraTasks = @($cfg.ExtraTasks | Where-Object { $_ })
$OwnPaths = @($cfg.OwnProcessPaths | Where-Object { $_ })
$PauseApps = @($cfg.PauseApps | Where-Object { $_ })

function Get-OwnPids {
    # Ollama itself (newer versions run models in llama-server.exe) plus our own helper processes: not a game.
    $ids = @(Get-Process -Name 'ollama*', 'llama-server*' -ErrorAction SilentlyContinue | ForEach-Object { $_.Id })
    if ($OwnPaths.Count) {
        foreach ($p in Get-Process -ErrorAction SilentlyContinue) {
            $path = $null
            try { $path = $p.Path } catch { }
            if (-not $path) { continue }
            foreach ($pat in $OwnPaths) { if ($path -like $pat) { $ids += $p.Id; break } }
        }
    }
    return $ids
}

function Get-OtherGpuLoad {
    # Six samples 5 s apart. Per sample: for each process that is not ours, its busiest 3D/compute engine; summed and
    # capped at 100. Video encode/decode and copy engines are ignored (video playback is not a game).
    $own = Get-OwnPids
    $loads = @()
    for ($i = 0; $i -lt 6; $i++) {
        $samples = (Get-Counter '\GPU Engine(*)\Utilization Percentage' -ErrorAction SilentlyContinue).CounterSamples
        $perPid = @{}
        foreach ($s in $samples) {
            if ($s.InstanceName -notmatch '^pid_(\d+)_.*engtype_(.+)$') { continue }
            $procId = [int]$Matches[1]; $eng = $Matches[2]
            if ($own -contains $procId -or $eng -match 'video|copy') { continue }
            if (-not $perPid.ContainsKey($procId) -or $perPid[$procId] -lt $s.CookedValue) { $perPid[$procId] = $s.CookedValue }
        }
        $sum = 0
        if ($perPid.Count) { $sum = ($perPid.Values | Measure-Object -Sum).Sum }
        $loads += [math]::Min(100, $sum)
        if ($i -lt 5) { Start-Sleep -Seconds 5 }
    }
    return [math]::Round(($loads | Measure-Object -Average).Average, 1)
}

function Read-State {
    $st = @{ busy = $false; hot = 0; calm = 0 }
    if (Test-Path $StateFile) {
        try { $s = Get-Content $StateFile -Raw | ConvertFrom-Json; $st = @{ busy = [bool]$s.busy; hot = [int]$s.hot; calm = [int]$s.calm } } catch { }
    }
    return $st
}

function Stop-AI {
    try {
        # unload models first so VRAM is free the moment Ollama is gone
        $loaded = (Invoke-RestMethod -Uri 'http://127.0.0.1:11434/api/ps' -TimeoutSec 5).models
        foreach ($m in $loaded) {
            Invoke-RestMethod -Method Post -Uri 'http://127.0.0.1:11434/api/generate' -TimeoutSec 20 -ContentType 'application/json' `
                -Body (@{ model = $m.name; keep_alive = 0 } | ConvertTo-Json) | Out-Null
        }
    } catch { }
    Stop-ScheduledTask -TaskName $Task -ErrorAction SilentlyContinue
    foreach ($t in $ExtraTasks) { Stop-ScheduledTask -TaskName $t -ErrorAction SilentlyContinue }
    Get-Process -Name 'ollama*', 'llama-server*' -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
}

function Start-AI {
    Start-ScheduledTask -TaskName $Task -ErrorAction SilentlyContinue
    foreach ($t in $ExtraTasks) { Start-ScheduledTask -TaskName $t -ErrorAction SilentlyContinue }
}

$state = Read-State
$load = Get-OtherGpuLoad
# pause-watch.ps1 may have paused the AI while we were sampling; keep that pause instead of overwriting it
$now = Read-State
if ($now.busy -and -not $state.busy) { $state.busy = $true; $state.calm = 0 }
# capture apps are checked AFTER sampling for the same reason
$capture = @()
if ($PauseApps.Count) { $capture = @(Get-Process -Name $PauseApps -ErrorAction SilentlyContinue) }
if ($capture.Count) { $load = [math]::Max($load, 100); $state.hot = [math]::Max($state.hot, $BusyMinutes - 1) }

if ($load -ge $BusyPct) { $state.hot++; $state.calm = 0 } elseif ($load -lt $CalmPct) { $state.calm++; $state.hot = 0 } else { $state.hot = 0; $state.calm = 0 }

$action = ''
$ollamaRunning = [bool]@(Get-Process -Name 'ollama*', 'llama-server*' -ErrorAction SilentlyContinue).Count
if (-not $state.busy -and $state.hot -ge $BusyMinutes) {
    Stop-AI
    $state.busy = $true; $action = 'paused (heavy GPU use)'
    # Ollama is stopped now, so its log can be rotated
    try { $ol = Join-Path $Dir 'ollama.log'; if ((Test-Path $ol) -and (Get-Item $ol).Length -gt 200MB) { Move-Item $ol "$ol.old" -Force } } catch { }
} elseif ($state.busy -and $state.calm -ge $CalmMinutes) {
    Start-AI
    $state.busy = $false; $action = 'resumed'
} elseif ($state.busy -and $ollamaRunning) {
    # still paused but Ollama runs (the boot task starts it even when the saved state says paused): stop it again
    Stop-AI
    $action = 'paused again (Ollama was running)'
} elseif (-not $state.busy -and -not $ollamaRunning) {
    # not paused but Ollama is gone (crash, manual stop): bring it back
    Start-AI
    $action = 'restarted'
}

$state | ConvertTo-Json | Set-Content $StateFile
if (-not (Test-Path $LogFile)) { 'time,other_gpu_pct,busy,action' | Set-Content $LogFile }
"$(Get-Date -Format s),$load,$($state.busy),$action" | Add-Content $LogFile
# keep about a month of minutes
if ((Get-Item $LogFile).Length -gt 3MB) { $l = Get-Content $LogFile; (@($l[0]) + @($l | Select-Object -Last 40000)) | Set-Content $LogFile }
