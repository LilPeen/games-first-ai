# Removes games-first-ai from this PC: scheduled tasks, firewall rule, Ollama and (unless -KeepModels) the models.
# Run from an ADMIN PowerShell:  powershell -ExecutionPolicy Bypass -File .\uninstall.ps1
param(
    [string] $InstallDir = 'C:\ProgramData\GamesFirstAI',
    [switch] $KeepModels
)
$ErrorActionPreference = 'SilentlyContinue'
Get-ScheduledTask | Where-Object { $_.TaskName -like 'GamesFirstAI*' } | ForEach-Object {
    Stop-ScheduledTask -TaskName $_.TaskName
    Unregister-ScheduledTask -TaskName $_.TaskName -Confirm:$false
}
Get-Process -Name 'ollama*', 'llama-server*' | Stop-Process -Force
Get-NetFirewallRule -DisplayName 'GamesFirstAI*' | Remove-NetFirewallRule
$un = Get-ChildItem (Join-Path $InstallDir 'Ollama\unins*.exe') | Select-Object -First 1
if ($un) { $p = Start-Process $un.FullName -ArgumentList '/VERYSILENT /SUPPRESSMSGBOXES /NORESTART' -PassThru; $p.WaitForExit() }
Start-Sleep -Seconds 3
if ($KeepModels) {
    Get-ChildItem $InstallDir -Force | Where-Object { $_.Name -ne 'models' } | Remove-Item -Recurse -Force
    Write-Host "games-first-ai removed; models kept in $InstallDir\models" -ForegroundColor Green
} else {
    Remove-Item $InstallDir -Recurse -Force
    Write-Host 'games-first-ai removed.' -ForegroundColor Green
}
