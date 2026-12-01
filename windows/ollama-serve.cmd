@echo off
rem games-first-ai: Ollama on the network. The firewall rule from install.ps1 lets only the router in.
rem Edit the settings below to taste; the GPU guard restarts this through the scheduled task.
set OLLAMA_HOST=0.0.0.0:11434
set OLLAMA_MODELS=%~dp0models
set OLLAMA_KEEP_ALIVE=5m
set OLLAMA_MAX_LOADED_MODELS=1
set OLLAMA_NUM_PARALLEL=1
set OLLAMA_FLASH_ATTENTION=1
set OLLAMA_KV_CACHE_TYPE=q8_0
set OLLAMA_CONTEXT_LENGTH=16384
"%~dp0Ollama\ollama.exe" serve >> "%~dp0ollama.log" 2>&1
