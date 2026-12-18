# hh-agent — HogHunter Linux Companion Daemon

One binary, two faces: a headless daemon (`hh-agent serve`) that watches and
cleans a Docker host, and a local CLI (`hh-agent <cmd>`) that drives it from
the server itself — over SSH, by fleet agents, or by scripts.  The HogHunter
Mac app's Devices view and the iOS app talk to the daemon over HTTP; the CLI
talks to it over a local Unix socket and degrades gracefully when the daemon
is down.

A managed node is a **device** — a Linux host running this daemon, a Mac
running HogHunter, or an iPhone reporting its own resources.  The Mac app can
connect to many devices at once (multiple companions, and multiple Macs in
the future); each device is independently addressable, so no primary is
needed — the Devices view aggregates per device.

Status: spec + scaffold on branch `feature/linux-companion`.  Host process
listing, lane scanning, the safety policy, and the Docker-socket client are
implemented.  Prune-apply, kill paths, and cgroup limit-setting are wired
through the safety policy but marked clearly in code.  The auth token store
(pairing-minted `hh1_` tokens, hash-only storage, CLI approval) is
implemented (2026-10-21).

## 1. Goals

- One agent per Docker host, never one per container.  The daemon mounts
  `/var/run/docker.sock` and sees every container on its host through the
  Docker API.
- Disk/storage optimization for Docker hosts: per-container, per-image, and
  per-volume storage reporting; pruning of unused images, dangling volumes,
  stopped containers, and build cache.
- Process monitoring at least as good as the Mac app, better where Linux
  allows: host processes from `/proc`, per-container CPU/RAM/IO from cgroup
  stats via the Docker stats API, top-style views by CPU, RAM, and storage.
- User-initiated stop/kill of containers and host processes, and live
  container resource limits (CPU/memory caps without restart).
- Locally runnable and controllable on the server itself: the CLI is the
  control surface for agents over SSH — no HogHunter UI required.
- Lane drift visibility: report which fleet lane checkouts have changes not
  in GitHub, in the same shape the Mac app reports.
- Pairing-based auth, no Infisical: new devices pair over Tailscale with
  approval via `hh-agent pair` on the host.  Infisical deferred entirely
  (Jay's call 2026-10-21) — no enroll flow, no pre-shared secrets.
- Devices, not hosts: the UI concept is a device.  The Devices view lists
  every connected device, each reachable over SSH or the companion HTTP API,
  with per-device settings.
- iOS as a device: the iPhone app optionally reports its own CPU/RAM/storage
  so the Mac's Devices view can show it.
- Everything is toggleable with suggested defaults: every capability —
  process/container monitoring, each prune target, process kill, container
  stop/kill, live limits, lane scanning — can be turned off individually.
  Defaults keep visibility on and destructive actions behind explicit
  opt-ins.

## 2. Non-goals

- No macOS code, no Swift.  The Mac-app side of the lane schema is future
  HogHunter repo work; this spec only defines the shared schema.
- No metrics history database, no alerting pipeline.  One daemon, one host,
  current state — the Mac app's Devices view aggregates the per-device
  lists; the daemon never does.
- No automatic killing.  Every process/container action is
  user-initiated (UI, CLI, or explicit API call) and audit-logged.
  Automatic *disk* cleanup is the one exception, added by Jay's
  2026-11-07 directive after the Coolify host's root disk refilled to
  92% twice in a week: §14's threshold-triggered autoclean, safe
  categories only, opt-in, audit-logged and history-recorded like
  every other destructive action.

## 3. Language: Go

Single static binary (`CGO_ENABLED=0`), so Coolify deploys one image with no
runtime.  The standard library covers the HTTP server, the Unix-socket
listener, and JSON; the official Docker Go SDK speaks to the socket mount;
`/proc` parsing is a solved, tiny problem in Go.  Memory footprint stays in
the low tens of MB, which matters for a daemon that lives on every host.
Cross-compilation is one env var, so the same source builds the amd64 VPS
binary and an arm64 test binary.  Rust would match on binary size and
safety but the first-party Docker SDK and faster iteration win for this.

## 4. Architecture

```
                  Tailscale (HTTP :24241, Bearer token)
  Mac Devices view ───────────────▶  hh-agent serve
  iOS app ────────────────────────▶    ├─ Docker client (/var/run/docker.sock)
                                       ├─ /proc reader
  ssh / local agent ──▶ hh-agent ──▶   ├─ lane scanner (git, read-only)
  (Unix socket                        └─ audit log (JSONL)
   /run/hh-agent.sock)
```

- The daemon alone holds the Docker socket mount.  Nothing else needs it.
- CLI reads that don't need Docker (host `ps`, disk overview) work even
  when the daemon is down, by reading `/proc` and the filesystem directly.
  Container operations report "daemon unavailable" with exit code 3 instead
  of failing silently.
- HTTP API version is `/v1` under a new device path namespace.  It is
  deliberately separate from the Mac companion protocol (`Sources/Companion`
  in this repo): different device class, different capabilities.
- Backward compatibility with the existing Server tab (becoming the Devices
  view): the daemon can also
  emit the legacy `/root/vps-storage-status.json` shape
  (`VPSStatusSnapshot`, snake_case, `generated_at`) that
  `Sources/Storage/VPSStatusStore.swift` already polls over SSH.  The HTTP
  API is the primary surface; the legacy file is a bridge until the Mac app
  migrates.
- Devices view (Mac app, future work in this repo): a settings screen lists
  devices — each with a name, address, and transport: the companion HTTP API
  (preferred) or an SSH command that runs the helper remotely.  Multiple
  companions, and later multiple Macs, are all first-class; the view shows
  one section per device and every action targets the device the user
  picked.  No primary device is needed.

## 5. Security model — read this first

Mounting the Docker socket is **root-equivalent on that host**: any process
that can write to it can start a privileged container and own the machine.
This is not a limitation to work around; it is the design.  Consequences:

- The daemon runs only on Jay's own hosts (Hetzner VPS fleet via Coolify).
  Never on shared or customer infrastructure.
- The HTTP listener binds to the Tailscale IP (and loopback) only — never
  `0.0.0.0` on a public interface.  All callers present a Bearer token.
- Auth, Linux daemon: pairing, not Infisical (deferred per Jay 2026-10-21).
  The daemon starts with no tokens and no secrets at deploy time.  A new
  device sends `POST /v1/pair-request` over Tailscale; someone with shell
  on the host approves via `hh-agent pair`, which mints a per-device
  `hh1_` token (192 bits, same convention as the Mac app).  The daemon
  stores only a SHA-256 hash per token; revoking a token cuts off that
  device only.  The Unix socket (mode 660, `hh-agent` group) is the local
  auth — the CLI itself needs no token.
- Auth, Mac app: unchanged — the existing pairing flow stands (working
  again since the iOS app update, 2026-10-21).  The Infisical-as-an-option
  idea is deferred, not rejected; revisit if pairing ever becomes a
  problem again.
- Pairing approval on headless hosts: there is no GUI popup on a server,
  so pairing requests are approved through the CLI — the headless
  equivalent of the Mac's pairing popup.  A new device (the Mac's Devices
  view, a phone) requests pairing over Tailscale with its device name;
  the daemon holds the request for 15 minutes and every `hh-agent`
  invocation prints a one-line notice while requests are pending.
  `hh-agent pair` lists them and approves/denies interactively
  (`--approve <id>` / `--deny <id>` for scripts).  Approval mints a
  per-device `hh1_` token; the daemon stores only its SHA-256 hash, and
  revoking it cuts off that device only.  There is deliberately no HTTP
  approval route — approval requires shell on the host.
- Destructive routes sit behind explicit opt-ins, off by default, following
  the repo's route-table convention (`AGENTS.md`):

| Route | Credential | Opt-in (daemon config) | Peer must be |
|---|---|---|---|
| `GET /v1/*` reads | a device token, or the pairing code | none (reads only) | tailnet |
| `POST /v1/processes/{pid}/kill`, `POST /v1/containers/{id}/stop|kill` | a device's own token | Allow Remote Process Control | tailnet |
| `POST /v1/containers/{id}/limit` | a device's own token | Allow Remote Process Control | tailnet |
| `POST /v1/prune` | a device's own token | Allow Remote Disk Pruning | tailnet |
| `GET /v1/autoclean`, `POST /v1/autoclean`, `GET /v1/autoclean/history` | a device's own token | Allow Remote Disk Pruning (the loop itself additionally requires `HH_AGENT_AUTOCLEAN=1`) | tailnet |
| `POST /v1/pair-request` (new device asks to pair) | none — tailnet only, rate-limited | none | tailnet |
| `GET /v1/pair-requests` (list pending) | any valid device token | none | tailnet |
| `GET /v1/health`, `GET /v1/version` | none — unauthenticated, minimal | none | tailnet or loopback |
| `GET /v1/admin/pair-requests`, `GET /v1/admin/devices`,
  `POST /v1/admin/pair-requests/{id}/approve|deny`,
  `POST /v1/admin/devices/{id}/revoke` | Unix socket only — 403 over HTTP | none | local socket |

  Each device confirms every destructive action in its own UI; the daemon
  re-checks the safety policy (§8) per action.
- The Unix socket is mode 660, group-owned by a dedicated `hh-agent` group;
  fleet agent users are added to that group.  No token needed locally —
  socket file permissions are the auth.
- Every stop/kill/limit/prune is appended to an audit log:
  `/var/log/hh-agent/audit.jsonl`, one JSON object per action with
  timestamp, actor (token id or local user), action, target, and result.

## 6. HTTP API (daemon)

Base: `http://<tailscale-ip>:24241/v1`.  JSON everywhere.  Auth: Bearer
token, except `GET /v1/health` and `GET /v1/version` (unauthenticated,
minimal — see §13) and `POST /v1/pair-request` (unauthenticated,
tailnet-only, rate-limited).

Reads:

- `GET /v1/health` → `{"status": "ok", "version": "0.1.0", "uptime_s": 123}`.
  Unauthenticated by design: tailnet-only bind, no sensitive fields, and
  the handler is cheap — it never touches Docker or git (§13).
- `GET /v1/version` → `{"version": "0.1.0"}` (unauthenticated).
- `GET /v1/snapshot` → host overview: hostname, uptime, loadavg, cpu
  (model, count, usage %), memory, swap, disks (per device: total/used/
  avail), PSI (cpu/memory/io pressure, when the kernel exposes it).
- `GET /v1/processes?sort=cpu|mem|pid&limit=50` → host processes from
  `/proc`: pid, ppid, user, comm, cmdline (truncated), cpu %, rss, state,
  start time.  CPU % is delta-based over a 1s sample window.
- `GET /v1/containers` → every container: id (short), name, image, state,
  cpu %, mem usage/limit, block IO, net IO, pids, writable-layer bytes
  (exact, from the overlay diff dir), OOM-kill count (cgroup
  `memory.events`), and current live limits.
- `GET /v1/storage` → Docker disk usage: images (per image: repo tags,
  size, containers using it, dangling bool), volumes (per volume: size
  where available, containers using it), build cache total, plus
  `docker system df` reclaimable totals.
- `GET /v1/lanes` → lane scan, shared schema (§9).

Writes (all require explicit confirmation semantics; see §8):

- `POST /v1/prune` — body `{"targets": ["images","volumes","build-cache",
  "stopped-containers"], "dry_run": true}`.  `dry_run` defaults true; the
  response lists what would be / was reclaimed.  An additional opt-in target
  `"host-temp"` covers host-level temp (`/tmp`, journal logs); it is never
  included unless explicitly requested — Docker-scoped is the default
  (Jay's call 2026-10-21: optionally both).
- `POST /v1/processes/{pid}/kill` — body `{"signal": "TERM"}`; TERM first,
  escalates to KILL after a grace period unless `{"signal":"KILL"}`.
- `POST /v1/containers/{id}/stop` — body `{"timeout": 10}`; then
  `/v1/containers/{id}/kill`.
- `POST /v1/containers/{id}/limit` — body `{"memory": "2g", "cpus": 1.5}`.
  Live-updates cgroup limits via the Docker API; no container restart.
- `POST /v1/pair-request` — body `{"device_name": "Jay's Mac"}`.
  Tailnet-only, no credential, rate-limited.  Creates a 15-minute pending
  pairing request and returns its id.  Approval happens only via the CLI
  (`hh-agent pair`); there is no HTTP approval route.
- `GET /v1/pair-requests` — requires any valid device token; lists
  pending requests (so the Mac UI can show "waiting for approval");
  approval itself is CLI-only.

Every write returns `{"ok": true, ...}` or
`{"ok": false, "error": "<reason>", "refused_by": "safety-policy"|...}`.

## 7. CLI — the local control surface

One binary.  No config file for basic use; sensible defaults
(socket `/run/hh-agent.sock`, HTTP fallback `http://127.0.0.1:24241`).

```
hh-agent status [--json]
  Host overview: uptime, load, cpu/mem/swap, disk usage.  Works without the daemon.

hh-agent ps [--sort cpu|mem|pid] [--limit N] [--json]
  Host processes, top-style.  Works without the daemon (reads /proc directly).

hh-agent top [--json]
  Same as ps --sort cpu; kept as the familiar name.

hh-agent containers [--json]
  All containers with cpu/mem/io/storage/limits/oom-kills.  Needs the daemon.

hh-agent prune [--images] [--volumes] [--cache] [--stopped-containers]
               [--host-temp] [--dry-run] [--yes] [--json]
  Default with no flags: dry-run across the four Docker targets and print
  what would go.  --dry-run is the default; applying requires --yes.  Never
  touches running containers, in-use images, or in-use volumes.  --host-temp
  adds host-level temp and journal logs; it is opt-in only.

hh-agent stop <container|pid> [--timeout 10] [--yes] [--json]
hh-agent kill <container|pid> [--yes] [--json]
  Interactive confirmation when stdin is a TTY; --yes for agents/scripts.
  Refuses protected targets (see §8) with exit code 3.

hh-agent limit <container> [--memory 2g] [--cpus 1.5] [--json]
  Set live CPU/memory caps.  At least one flag required.

hh-agent lanes [--json]
  Lane drift scan per the shared schema (§9).  Works without the daemon.

hh-agent pair [--approve <id>] [--deny <id>] [--json]
  List pending pairing requests: device name, tailnet identity, age.
  Interactive approve/deny; flags for scripts.  Every hh-agent invocation
  prints a one-line notice while requests are pending, so approval is
  never missed.  This is the headless equivalent of the Mac's pairing
  popup — approval mints a per-device token, revokable on its own.

hh-agent serve [--http 127.0.0.1:24241] [--socket /run/hh-agent.sock]
  Run the daemon.
```

Scripting contract:

- `--json` on every read command; JSON goes to stdout, human prose to
  stderr or not at all.
- Exit codes: 0 success · 1 operational error · 2 bad usage/flags ·
  3 refused by safety policy or daemon unavailable.
- No interactive prompts when stdin is not a TTY unless `--yes` is given;
  without `--yes` and without a TTY, destructive commands refuse (exit 3)
  rather than guessing.
- Destructive operations always require an explicit apply signal: `--yes`
  on the CLI, `"dry_run": false` on the API.  There is no "just do it"
  default.

## 8. Safety policy (mandatory)

The policy lives in one place (`internal/safety`) and both the CLI and the
HTTP handlers consult it before any destructive action.  A refusal is a
refusal everywhere, with the reason returned.

Never kill, stop, or limit:

- PID 1, the agent's own PID, or anything in the agent's process tree.
- `dockerd`, `containerd`, `containerd-shim*`, `docker-proxy`.
- `coolify*`, the Coolify agent/realtime processes.
- `tailscaled`, `tailscale` — killing the management plane strands the host.
- `sshd` and its active sessions — killing the shell you came in on is a
  classic foot-gun.
- Kernel threads (no cmdline, ppid 2) — meaningless to kill.

Never prune:

- Running containers, images with running containers, volumes attached to
  any container (running or stopped), volumes carrying a `keep` label.
- Anything when free disk is not actually the problem and `--yes` was not
  given?  No — prune is explicit; the policy only guards targets, not
  motives.

Confirmation ladder:

1. UI/API/CLI without apply flag → dry-run or refusal, never action.
2. Interactive TTY → print the exact target list, require typed `yes`.
3. `--yes` / `"dry_run": false` → act, and append to the audit log.

The audit log is append-only JSONL; log rotation never deletes the current
day's file.

## 9. Lane status — shared schema (Mac app + Linux companion)

Both apps report lanes in this identical shape so the Devices view renders one
table per device.  JSON keys are snake_case, matching the existing
`VPSStatusSnapshot` conventions.

```json
{
  "path": "/workspace/ai-fleet-coordinator",
  "repo": "ai-fleet-coordinator",
  "branch": "muse-assist/lane-policy",
  "upstream": "origin/muse-assist/lane-policy",
  "dirty": true,
  "dirty_file_count": 3,
  "dirty_paths": ["Sources/UI/Foo.swift", "docs/bar.md"],
  "ahead": 2,
  "behind": 0,
  "last_commit_at": "2026-10-21T19:00:00Z",
  "verdict": "unpushed",
  "scanned_at": "2026-10-21T19:44:00Z"
}
```

Fields:

- `path`: absolute lane path.  `repo`: directory basename (the repo name).
- `branch`: current branch, or `DETACHED@<sha>` when detached.
- `upstream`: tracking ref or null.  `ahead`/`behind`: commit counts vs
  upstream (0/0 when no upstream).
- `dirty`: working tree differs from HEAD (staged, unstaged, or untracked).
  `dirty_file_count`: porcelain line count; `dirty_paths`: first 10 paths.
- `last_commit_at`: HEAD commit time, ISO-8601, or null on empty repo.
- `verdict`: `clean` | `dirty` | `unpushed` | `diverged` | `no-upstream`
  | `error`.
  - `clean`: not dirty, ahead == 0, behind == 0.
  - `dirty`: dirty (regardless of ahead/behind — dirt is the headline).
  - `unpushed`: not dirty, ahead > 0, behind == 0.
  - `diverged`: ahead > 0 and behind > 0.
  - `no-upstream`: no tracking ref configured.
  - `error`: the lane could not be read; `error` field carries the reason.
- `scanned_at`: when this lane was read.

Discovery:

- Lane roots are configured (`lane_roots: ["/workspace", ...]` on Linux;
  the Mac app will use its own, e.g. `/Volumes/External/Lanes/*/*`).
- A lane is any directory containing `.git` — a file means git worktree, a
  directory means full clone.  Non-git directories are skipped silently.
- The `git` invocations are read-only, always:
  `git status --porcelain=v1`, `git rev-parse --abbrev-ref HEAD`,
  `git rev-parse @{u}`, `git rev-list --count HEAD..@{u}` /
  `@{u}..HEAD`, `git log -1 --format=%cI`.  Never `fetch`, never anything
  that mutates.  A per-lane timeout (10s) keeps one stuck repo from
  stalling the scan; lanes scan in parallel (bounded worker pool).
- A per-lane failure sets `verdict: "error"` with the reason; the scan as
  a whole still succeeds.
- Rescan triggers: HTTP `GET /v1/lanes?refresh=1`, CLI `hh-agent lanes`,
  and a configurable interval (default 15 min) for the daemon's cached copy.

The Linux companion implements the scanner now (`internal/lanes`).  The
Mac-app-side implementation is future work in this repo — it implements the
same schema and discovery conventions, no new fields without updating this
spec.

## 10. "Better than Mac" — what Linux genuinely enables

Only the real advantages, no marketing:

- **Live resource limits.** `POST /v1/containers/{id}/limit` rewrites
  cgroup CPU/memory caps on a running container via the Docker API — no
  restart.  macOS has no supported per-process RAM cap for arbitrary
  processes; the Mac app can only kill runaways.  Here a runaway gets
  throttled first, killed only if the user says so.
- **Exact attribution instead of sampling.** Container CPU/RAM come from
  cgroup v2 `cpu.stat` / `memory.stat`, not from sampled process tables.
  Per-container numbers add up; on the Mac they are estimates that drift.
- **OOM-kill visibility.** `memory.events` exposes `oom_kill` per
  container — the daemon reports which containers the kernel actually
  killed, with counts.  macOS exposes no equivalent per-process counter.
- **Pressure stall information (PSI).** `/proc/pressure/{cpu,memory,io}`
  shows resource contention *before* anything dies — "memory is 40%
  stalled" is an earlier and better signal than "memory is 90% full".
- **Exact writable-layer sizes.** Overlay diff directories give the true
  per-container disk cost; no estimation, no double-counting shared layers.

## 11. Deployment (Coolify)

- One Docker image, multi-stage build: `golang:1.23-alpine` compiles the
  static binary, final stage is `scratch` + the binary + CA certs.
- Coolify app per VPS host, with mounts:
  - `/var/run/docker.sock` → `/var/run/docker.sock` (rw; the privileged
    one — see §5),
  - `/proc` → `/host/proc` (ro), `/sys` → `/host/sys` (ro),
  - a named volume for `/var/log/hh-agent` (audit log survives restarts).
- The agent's own container gets resource limits in Coolify
  (e.g. 0.5 CPU, 256 MB) so the watchdog cannot become the problem.
- Env: `HH_AGENT_PORT` (default 24241), `HH_AGENT_LANE_ROOTS`
  (comma-separated).  No secrets at deploy time — auth is pairing-based
  (§5); tokens are minted on CLI approval and stored hashed on the named
  volume.
- Tailscale: the Coolify host is already on the tailnet; the daemon binds
  the host's Tailscale IP.  No exposure outside the tailnet.

## 12. Decisions (Jay, 2026-10-21)

1. Auth: pairing as described — Infisical deferred entirely (Jay
   2026-10-21: "no need for infisical, defer that").  New devices request
   pairing over Tailscale; approval via `hh-agent pair` on the host mints
   per-device revocable tokens.  No enroll flow, no pre-shared secrets at
   deploy.  The Mac app keeps its existing pairing flow (working again
   since the iOS app update).
2. Prune scope: Docker objects by default; host-level temp (`/tmp`,
   journals) is an explicit opt-in (`--host-temp` / `"host-temp"`).
3. Devices: the UI concept is Devices, not Hosts.  The Devices view lists
   every connected device with per-device transport (companion HTTP API or
   an SSH command running the helper); multiple companions and future
   multiple Macs are first-class, with no primary device.
4. iOS as a device: the iPhone app optionally reports its own CPU/RAM/
   storage so the Mac's Devices view can show it (iOS app work; spec the
   payload alongside the existing snapshot).
5. Everything toggleable: every capability — monitoring, each prune
   target, kill/stop, live limits, lane scanning — ships with a suggested
   default and can be turned off individually.

Open: legacy `/root/vps-storage-status.json` bridge — keep the SSH-script
path working in parallel, or cut the Devices view to HTTP immediately?

## 13. Muster collector contract (2026-10-21)

Muster (the fleet-admin Mac app) monitors hh-agent hosts the same way it
monitors anything else: it polls one cheap endpoint per device.

- Muster polls `GET /v1/health` over Tailscale for each configured
  hh-agent host and shows running / not-running per device in its fleet
  view.  Each device is independently addressable (per the §12 Devices
  decision — no primary, no aggregation on the daemon).
- Trust posture: health is unauthenticated, exactly like
  `POST /v1/pair-request` — the listener binds the Tailscale IP (and
  loopback) only, the payload is minimal (`status`, `version`,
  `uptime_s`), and the handler is deliberately cheap: no Docker socket,
  no git, no subprocess.  It is safe to poll on Muster's fleet interval.
- Explicitly not this slice: full `GET /v1/snapshot` polling with a
  device token (Muster would need its own paired token per device) —
  a later slice, if wanted.  This one is running/not-running only.

## 14. Automatic root-disk cleanup (2026-11-07)

Jay's directive, the night the Coolify host's root disk hit 92% used
(25 GB free) for the second time in a week: HogHunter should do this
cleanup automatically in the future, instead of an agent pruning by
hand each time the guardrail fires.

Design, implemented in `internal/autoclean`:

- **Threshold-triggered, not calendar-driven.**  The daemon checks the
  root filesystem every 15 minutes (configurable).  A cleanup run
  happens only when root is at or over 80% used or under 30 GiB free —
  the fleet guardrail lines.  A 6-hour cooldown separates applied runs,
  so a disk that stays over the line is not pruned on every check.
- **Emergency tier (2026-11-21).**  Above 90% used or under 16 GiB
  free, the cooldown does not apply: runs repeat on every check until
  the disk drops back under the line.  The incident that forced this:
  on 2026-11-21 the root disk lost ~14 GB in 90 minutes (a 21.3 GB
  backup-repair snapshot landing inside a live Docker volume, plus
  deploy build cache) while checks at 87–93% used were skipped for
  the cooldown.  The emergency tier widens only WHEN a run may happen,
  never WHAT it may delete.
- **Opt-in, off by default.**  `HH_AGENT_AUTOCLEAN=1` enables the loop
  in `hh-agent serve`.  This mirrors the Mac app's automatic clean
  regimen (`CleanRegimen.isEnabled`, also off by default): an unattended
  delete is something the owner turns on, not something an upgrade
  grants.  Every category can be disabled individually
  (`HH_AGENT_AUTOCLEAN_DISABLE=<category,...>`).  The daemon-side
  opt-in is also the gate for destructive API calls: a `POST
  /v1/autoclean` that would apply (dry_run=false) is refused with 403
  unless the daemon itself runs with the mode enabled — an
  authenticated device alone cannot delete files.  Dry runs stay
  available to any authenticated device.
- **Host-native automatic deployment.**  The loop refuses to start
  inside a container (Docker/Podman marker files): the defaults name
  host paths, and in the scratch container image those are the
  container's own filesystems, so the host's disk would never be
  reclaimed.  Automatic deployment is the host-native systemd timer
  in `deploy/` (or a host-native daemon); an explicit CLI run inside
  any environment remains the operator's call.
- **Safe categories only.**  Docker build cache, pruned the way
  `docker builder prune -af` prunes it — all cache not in use by a
  running build, not just dangling records (the dangling-only API
  default reclaimed 0 bytes in every run on 2026-11-21 while 8.9 GB
  of Coolify deploy cache sat on disk; the prune call negotiates its
  API version up from the client's baseline because the `all`
  parameter only exists from API 1.42); dangling Docker images (never
  all-unused, never volumes); unused deploy images beyond the rollback
  window — per image repository the newest 2 generations are kept
  (current + previous), an image any container references is never a
  candidate, deletion is by ID without force so the daemon refuses
  races, and a repository no container references must stay
  unreferenced for 48 hours (tracked across runs) before its older
  generations go, so a mid-deploy window is harmless; superseded local
  backups, keeping exactly the newest complete dump per app (the fleet
  keep-1 rule — B2 holds the off-host replica); agent tool caches
  under the seat's home (npm `_cacache`/`_npx`, deno, pnpm, node —
  contents only, files under an hour old survive so a running install
  is never pulled apart, cache roots are validated and symlinks
  refused); the systemd journal vacuumed to a 200 MiB target with a
  hard 100 MiB retention floor; stale temp files (regular files at
  least 7 days old, not open in any process, never directories or
  symlinks).  Backup roots are validated before scanning:
  `/`, Docker's data root, lane trees, and `.git` paths are refused.
  An in-flight backup dump (no completion sidecar, younger than the
  2-hour grace) is never deleted, and a group with no complete dump
  loses nothing.
- **Report-only watchers.**  Two watchers ride along with every run
  (and with cooldown-skipped checks) and never delete anything.  The
  large-new-file watch scans Docker volumes (bounded depth) for files
  over 5 GiB modified in the last 24 hours and surfaces them in the
  run summary, the audit log, and the history record — a file like the
  21.3 GB repair snapshot gets a human decision instead of being
  discovered at 93% used.  A candidate the probes prove is a live
  database does not alert: for candidate files only, the scan reads
  the first 16 bytes for the SQLite magic and checks for live WAL
  sidecars (a -shm with a fresh mtime, or a non-empty -wal with a
  fresh mtime) or an open handle held by any process (host paths
  through /proc/*/fd, so container processes count).  A repair
  snapshot is also a SQLite file, but it has no live sidecars and no
  open handle once the repair exits, so it keeps alerting — the
  header alone never excludes.  Exclusions are recorded in the run
  summary and history (`live_databases`) and audit-logged, never
  silent; they never force a history row on their own, because a
  live database is large and fresh on every run.  Failure modes: a
  copy made together with the live sidecars, or a stray SQLite file
  a human has open in a viewer during the scan, is wrongly excluded
  for that run (it alerts again once closed); a live SQLite database
  in rollback-journal mode with no connection open at the scan
  instant, and any live non-SQLite monolith, keep alerting.
  Ambiguity always resolves to alerting.  The backups-retention line states each
  backup root's total size in every run's output, so the structural
  growth of the local retention copies (52 GB on 2026-11-21) is
  visible instead of silent.
- **Never touched:** live app data, Docker volumes, running containers,
  tagged images, lanes and working trees, user files, the sole local
  backup copy of any app.
- **Accountability.**  Every check and every category outcome goes to
  the audit log.  Every applied run that reclaims something appends one
  record to `cleanup-history.jsonl` — the same append-only JSONL schema
  as the Mac app's `CleanupHistoryStore`, plus per-category results and
  the trigger text — readable via `hh-agent autoclean --history` and
  `GET /v1/autoclean/history`.  Dry runs are audit-logged only, never
  history-recorded, matching the Mac rule that history mirrors
  reclaimed space only — with one extension: an applied run whose
  volume watch raised an alert is recorded even at zero reclaimed, so
  the alert is visible in the history surface.
- **Surfaces.**  The daemon loop (automatic); `POST /v1/autoclean`
  (device token, dry-run by default, `force` bypasses trigger and
  cooldown) and `GET /v1/autoclean` (status: enabled, would-trigger,
  live disk measurement) for the Devices view; `hh-agent autoclean
  [--dry-run] [--yes] [--force]` on the host itself, which runs
  in-process with no daemon needed; and a systemd timer pair under
  `deploy/` for hosts that prefer oneshot runs over the daemon loop.
- **Relationship to the host guardrail scripts.**  The fleet's
  `fleet-disk-guardrail.sh` (alerts) and `fleet-extra-autoprune.sh`
  (fleet-extra volume only) stay as they are.  Autoclean is the
  root-disk counterpart that lives in HogHunter, so the policy, the
  categories, and the history travel with the app instead of with one
  host's cron files.
