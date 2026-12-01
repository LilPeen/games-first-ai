# games-first-ai

Use the gaming PCs in the house as a local AI cluster, without ever costing anyone a frame.

- Every gaming PC runs [Ollama](https://ollama.com) in the background, plus a **GPU guard** that stops Ollama the
  moment a game uses the card and starts it again once the game is over.
- A small **router** on an always-on Linux box speaks the Ollama API. Apps talk only to the router; it sends each
  request to the strongest GPU that is free right now and fails over to the next one.
- A busy PC needs no special signal: its Ollama is simply gone, so the router stops sending it work.

```
  apps (Open WebUI, bots, scripts, ...)
              |
              |  Ollama API   http://<router>:11440   (background lane :11441)
              v
   +---------------------+   GET /api/tags every 15 s, strongest free node first
   |  router (Linux box) |-----------------------------------------------+
   +---------------------+                     |                         |
       |                                       |                         |
       v                                       v                         v
  +-----------------+                 +-----------------+       +-----------------+
  | gaming PC 1     |                 | gaming PC 2     |       | server          |
  | 32 GB GPU       |                 | 16 GB GPU       |       | small GPU       |
  | Ollama :11434   |                 | Ollama :11434   |       | Ollama :11434   |
  | GPU guard       |                 | GPU guard       |       | always on,      |
  | (game? -> stop) |                 | (game? -> stop) |       | last resort     |
  +-----------------+                 +-----------------+       +-----------------+
   firewall on each PC: :11434 open to the router's IP only
```

## What the router does

- Speaks enough Ollama API that apps can't tell: `/`, `/api/version`, `/api/tags` (merged list), `/api/ps`,
  `/v1/models`, and every POST with a `model` field (`/api/chat`, `/api/generate`, `/api/embed`, `/api/show`,
  `/v1/chat/completions`, ...). Streaming responses are passed through as they arrive.
- **Order**: nodes are sorted by `priority` (higher first), then `vram_gb`. A request goes to the first node that is up
  and has the model; if it fails before answering (or answers 5xx) the next node is tried.
- **Virtual models**: `local-text = ["qwen3:32b", "qwen3:14b", "qwen3:8b"]` lets an app ask for `local-text` and get
  the biggest of those that the chosen card has. Keep model tags identical across PCs.
- **Sick / stuck nodes**: a node that fails a real request is benched for `sick_minutes` (a card can answer the health
  check and still be wedged). A node holding a request unanswered for `stuck_seconds` gets no new ones. Benched nodes
  are still tried as a last resort.
- **Background lane**: port `batch_port` (or header `X-Router-Lane: batch`) uses `batch_priority` instead, so overnight
  jobs can prefer a box nobody games on and leave the biggest card for live chat.
- **Wake-on-LAN (optional)**: when no node that is up has the model, nodes with `wake_on_demand = true` and a
  `wol_mac` get a magic packet, and the request waits up to `wake.wait_seconds` (default 120: a cold boot plus Ollama
  start takes a while; don't judge by ping, the router polls Ollama itself).
- Each response carries `X-Router-Node: <node> <model>`. `GET /router/status` shows nodes, models, order and counters.

Plain Python 3.11+, standard library only.

## Install the router (Linux box)

```sh
git clone <this repo> games-first-ai && cd games-first-ai
cp router/config.example.toml router/config.toml
$EDITOR router/config.toml        # list your PCs
```

Docker:

```sh
docker compose -f deploy/docker-compose.yml up -d
curl -s http://localhost:11440/router/status | python3 -m json.tool
```

The compose file uses host networking so Wake-on-LAN broadcasts reach the LAN. Without WoL you can switch to bridge
networking and publish 11440/11441.

systemd (no Docker):

```sh
sudo mkdir -p /opt/games-first-ai
sudo cp router/router.py router/config.toml /opt/games-first-ai/
sudo cp deploy/games-first-ai-router.service /etc/systemd/system/
sudo systemctl daemon-reload && sudo systemctl enable --now games-first-ai-router
journalctl -u games-first-ai-router -f
```

Then point your apps at `http://<router>:11440` as if it were Ollama (OpenAI-style clients:
`http://<router>:11440/v1`). Config changes need a restart of the router.

## Install on each gaming PC (Windows 10/11, NVIDIA or AMD)

Copy the `windows` folder to the PC and, from an **admin** PowerShell in that folder:

```powershell
# optional: copy guard.example.json to guard.json and edit it first
powershell -ExecutionPolicy Bypass -File .\install.ps1 -RouterAddress <router LAN IP>
```

It installs Ollama silently into `C:\ProgramData\GamesFirstAI`, registers three hidden SYSTEM tasks and a firewall
rule, then prints the PC name and GPU to add to `config.toml`:

| Task | When | What |
| --- | --- | --- |
| `GamesFirstAI Ollama` | at boot | `ollama-serve.cmd`: Ollama on `0.0.0.0:11434`, models in the install folder |
| `GamesFirstAI GPU Guard` | every minute | `gpu-guard.ps1`: pause/resume Ollama around games |
| `GamesFirstAI Pause Watch` | at boot, loops | `pause-watch.ps1`: stops the AI within ~4 s when a capture app opens (skip with `-NoPauseWatch`) |

Options: `-AllowAddress` (more IPs/CIDRs allowed in, e.g. the box you pull models from), `-InstallDir`,
`-SkipOllamaDownload`, `-Hide` (hide the folder and Ollama's Apps & Features entry). Re-running updates scripts and
tasks and keeps `guard.json` and the models. `uninstall.ps1 [-KeepModels]` removes everything.

Pull models on the PC (`& "C:\ProgramData\GamesFirstAI\Ollama\ollama.exe" pull qwen3:8b` in an admin shell) or from the
router box: `curl http://<pc>:11434/api/pull -d '{"model":"qwen3:8b"}'`. Ollama settings (parallel requests, context
length, keep-alive) live in `ollama-serve.cmd`.

### Firewall

The only way into Ollama is the rule `GamesFirstAI Ollama (router only)`: TCP 11434 from `-RouterAddress` (and
`-AllowAddress`). The installer also deletes the allow-all rules Ollama's own installer creates for `ollama.exe`. Use
IP addresses (not names) for `-RouterAddress`, and give the router box a fixed address. Apps never talk to the PCs
directly: everything goes through the router.

### Wake-on-LAN

For `wake_on_demand` the PC needs WoL enabled in the BIOS (often "Power On By PCI-E", with ErP off) and on the network
adapter, and Windows Fast Startup **off**: a Fast Startup "shut down" is really hibernation, and most boards won't
wake from it on a magic packet. Sleep (S3) and a real shutdown (S5) wake fine.

## How "a game is running" is decided

The guard runs once a minute as SYSTEM and takes six samples of the Windows performance counter
`\GPU Engine(*)\Utilization Percentage` five seconds apart:

1. Counter instances are per process and per engine. Engines of type `video` (encode/decode) and `copy` are ignored,
   so watching a video or streaming doesn't count.
2. Processes that are ours are ignored: Ollama (`ollama*`, `llama-server*`) and anything whose path matches
   `OwnProcessPaths`.
3. For each remaining process take its busiest engine, sum over processes, cap at 100. The run's figure is the average
   of the six samples.
4. `>= BusyPercent` (50) is a hot minute, `< CalmPercent` (25) a calm one, anything in between resets both counters.
5. `BusyMinutes` (2) hot minutes in a row: unload the loaded models (`keep_alive: 0`), stop the Ollama task and kill
   the process. `CalmMinutes` (5) calm minutes in a row: start it again.
6. While any process from `PauseApps` (OBS, capture-card software, ...) is open the minute counts as hot, because
   capture apps use the video engines and lots of VRAM that the load figure doesn't see.

Self-correcting bits: if Ollama is running while the state says paused (the boot task started it), it is stopped
again; if it is gone while not paused (crash), it is started. Every run appends a line to `gpu-guard.csv`
(`time,other_gpu_pct,busy,action`); state lives in `guard-state.json`.

Why GPU load and not "is a fullscreen window open": the guard runs as SYSTEM in session 0 and can't see the user's
windows, games in borderless mode aren't "fullscreen", and a desktop app idling fullscreen shouldn't evict the AI.
Load is what actually costs frames. If you want a specific app to always win, add it to `PauseApps`.

## Config reference

### Router: `router/config.toml`

| Key | Default | Meaning |
| --- | --- | --- |
| `listen` | `0.0.0.0` | bind address |
| `port` | `11440` | main (live) Ollama port |
| `batch_port` | `0` | background-lane port; 0 = off (header `X-Router-Lane: batch` still works) |
| `check_every` | `15` | seconds between `/api/tags` checks of every node |
| `sick_minutes` | `15` | bench time after a node fails a real request |
| `stuck_seconds` | `300` | a node with a request unanswered this long gets no new ones |
| `request_timeout` | `600` | seconds to wait for a node to start answering |
| `[wake] wait_seconds` | `120` | how long a request waits for a woken node |
| `[wake] min_interval_seconds` | `600` | minimum gap between magic packets to one node |
| `[wake] broadcast` | `255.255.255.255` | default broadcast address |
| `[virtual]` | | `name = [real models, best first]` |

Per `[[nodes]]` entry:

| Key | Required | Meaning |
| --- | --- | --- |
| `name` | no (defaults to host) | label in logs, status and `X-Router-Node` |
| `url` | yes | `http://host:11434` |
| `vram_gb` | no | tie-breaker after priority |
| `priority` | no (0) | higher is tried first |
| `batch_priority` | no (= priority) | order for the background lane |
| `group` | no (= host:port) | entries with the same group are one machine (e.g. cable + Wi-Fi); only the first up is used |
| `enabled` | no (true) | `false` keeps the entry but ignores it |
| `wol_mac` | no | NIC MAC for Wake-on-LAN |
| `wol_broadcast` | no | per-node broadcast address |
| `wake_on_demand` | no (false) | wake this node when nothing that is up has the model |

### Gaming PC: `guard.json` (install folder)

| Key | Default | Meaning |
| --- | --- | --- |
| `BusyPercent` | 50 | other programs' GPU load that counts as heavy |
| `CalmPercent` | 25 | below this counts as calm |
| `BusyMinutes` | 2 | heavy runs in a row before pausing |
| `CalmMinutes` | 5 | calm runs in a row before resuming |
| `OllamaTask` | `GamesFirstAI Ollama` | task that runs Ollama |
| `ExtraTasks` | `[]` | your own GPU tasks to stop/start together with Ollama |
| `OwnProcessPaths` | `[]` | wildcard paths (`C:\MyWorker\*`) of your own GPU programs, not counted as games |
| `PauseApps` | capture apps | process names (no `.exe`) that pause the AI while open |

Changes to `guard.json` apply on the next minute (the pause watch reads it at start; restart its task).

## Tips

- Give every PC the same model tags, and use virtual names in apps.
- A PC that is also the place you stream games from: add the streaming host's process path to `OwnProcessPaths` only
  if you *want* the AI to keep running during streams; by default a stream is a game.
- Laptops work too; consider a higher `BusyPercent` or leaving them out of the live lane.

## License

MIT, see [LICENSE](LICENSE).
