![zbx — zero-mount box](assets/social-preview.png)

# zbx

Run any git repo inside a locked-down Linux container (Podman or Docker) **without mounting your host folders**.

Instead of bind-mounting your working tree, `zbx` creates a disposable container named `zbx-<repo>`, copies your repo into `/work`, preserves `node_modules` across syncs, and forwards only the ports you opt into on `127.0.0.1`.

## Requirements

- macOS or Linux with **Podman** (preferred) or **Docker**
- `bash` (works with stock macOS Bash 3.2) and `git`
- No Node, Go, Rust, Python, or third-party packages required on the host
- **Architecture note:** `images/Containerfile.base` and `images/Containerfile.js` currently download `arm64`/`aarch64` tarballs (Apple Silicon / arm64 Linux). `images/Containerfile.vp` detects both `arm64` and `amd64`.

Set `ZBX_ENGINE=docker` or `ZBX_ENGINE=podman` (or a full binary path) if you want to override auto-detection.

## Install

1. Link `bin/zbx` onto your `PATH`:

```sh
chmod +x /path/to/zbx/bin/zbx
mkdir -p ~/.local/bin
ln -sf /path/to/zbx/bin/zbx ~/.local/bin/zbx
```

2. Make sure your container engine is running:
   - **Podman on macOS (first time only):** `podman machine init && podman machine start` (later runs of `zbx` start the VM automatically if it is stopped).
   - **Docker:** Start Docker Desktop or the Docker daemon.

3. Build the container images and verify your setup:

```sh
zbx images build all
zbx doctor
```

| Image | Includes | Used for |
|---|---|---|
| `localhost/dev-base:latest` | Ubuntu 24.04, Node 24, Python 3.12, `mise`, `git`, `ripgrep`, `jq`, `build-essential` | `npm`, `python`, `generic` |
| `localhost/dev-js:latest` | `dev-base` plus Bun and pnpm | `bun`, `pnpm` |
| `localhost/dev-vp:latest` | `dev-base` plus Node 26 and Vite+ (`vp`) | `vp` |

You can also build a single image (`zbx images build base`, `js`, or `vp`).

## Quick start

`cd` into any git repo and preview what `zbx` will do:

```sh
cd /path/to/your-repo
zbx dev --dry-run
zbx dev
```

When you run `zbx dev` (or `test`, `check`, `build`), it does four steps in order:

1. **Starts the container** `zbx-<repo-folder-name>` using your profile (if any) or auto-detected defaults.
2. **Syncs the repo into `/work`** from clean `HEAD` via `git archive` (add `--dirty` to include uncommitted tracked and non-ignored files). Every `node_modules` directory and `PRESERVE` path is kept while deleted source files are removed.
3. **Installs dependencies** only when the lockfile hash differs from `/home/dev/.cache/zbx/<name>.install-hash` (or when `node_modules` is missing / `--force-install` is passed).
4. **Runs the command** inside `/work`.

> **Important:** Saving a file in your host editor does **not** automatically update the container because nothing is mounted. After editing files on the host, push them with `zbx sync --dirty --keep-deps` (or re-run `zbx dev --dirty`).

## Common commands

| Command | What it does |
|---|---|
| `zbx dev [--dirty] [--force-install] [--recreate] [--name <n>] [--notify] [--dry-run] [-- <args...>]` | Up, sync (keeping deps), conditional install, run dev server |
| `zbx test [--dirty] [--recreate] [--notify] [-- <args...>]` | Same flow, runs test command |
| `zbx check [--dirty] [--recreate] [--notify] [-- <paths...>]` | Same flow, runs check/lint command |
| `zbx build [--dirty] [--recreate] [--notify] [-- <args...>]` | Same flow, runs build command |
| `zbx install [--dirty] [--force] [--recreate] [--notify]` | Up, sync (keeping deps), force install |
| `zbx sync [--dirty] [--keep-deps] [--preserve <relpath>] [--include-dist]` | Copy repo files into an already running box |
| `zbx diff [--name <n>] [--repo <path>] [--dest <guest-dir>] [--stat] [--out <file>] [--include-dist]` | Diff guest workspace changes against host `HEAD` (pipeable to `git apply --check`) |
| `zbx pull [--name <n>] [--dir <guest-dir>] <remote-path> [local-path]` | Copy a single built artifact file out of a running box |
| `zbx egress [--name <n>] [--blocked-only\|--all] [--tail <n>] [--clear]` | Inspect or clear blocked egress requests logged by the box's proxy sidecar |
| `zbx up [--name <n>] [--image <img>] [-p local[:remote]]... [--network bridge\|none] [--memory 4g] [--cpus 4] [--ro] [--recreate] [--notify]` | Create, restart, or safely recreate a box without syncing or running a command |
| `zbx exec [--dir /work] -- <command...>` | Run one command inside the running box |
| `zbx shell [--dir /work]` | Open an interactive bash shell inside the box |
| `zbx status [--name <n>]` | Show Podman machine status (when using Podman) and `zbx` boxes (plus proxy sidecars) |
| `zbx down [--name <n>]` | Destroy the box, its egress proxy sidecar, its internal network, and cached state |
| `zbx machine start\|stop\|status` | Control the Podman VM (Podman only) |
| `zbx doctor` | Check engine, config path, images dir, VM/daemon, and built images |

Add `--dry-run` to lifecycle, `up`, `sync`, `diff`, `pull`, `egress`, `exec`, `shell`, `down`, or `images build` commands to inspect the exact engine commands before running them.

## Auto-detected toolchains

Without a profile, `zbx` inspects repo files (read-only, without executing repo code):

| Detected when | `TOOL` | Default image | Install | Dev / Test / Check / Build |
|---|---|---|---|---|
| `package.json` references `vite-plus` or `vp ` | `vp` | `localhost/dev-vp:latest` | `CI=true vp i` | `vp run dev` / `vp test run` / `vp run check` / `vp run build` |
| `bun.lock` or `bun.lockb` exists | `bun` | `localhost/dev-js:latest` | `bun install --frozen-lockfile` | `bun run dev` / `bun test` / `bun run check` / `bun run build` |
| `pnpm-lock.yaml` exists | `pnpm` | `localhost/dev-js:latest` | `pnpm install --frozen-lockfile` | `pnpm dev` / `pnpm test` / `pnpm check` / `pnpm build` |
| `package-lock.json` or `package.json` exists | `npm` | `localhost/dev-base:latest` | `npm ci` | `npm run dev` / `npm test` / `npm run check` / `npm run build` |
| `pyproject.toml` or `requirements.txt` exists | `python` | `localhost/dev-base:latest` | *(none)* | *(none)* / `pytest` / *(none)* / *(none)* |
| Fallback | `generic` | `localhost/dev-base:latest` | *(none)* | *(none)* |

## Profiles and ports

Profiles live strictly on the host at `~/.config/zbx/repos/<name>.env` (or `$ZBX_CONFIG_DIR/repos/<name>.env`). They are never read from inside an untrusted repo, and they are parsed as strict allowlisted `KEY=VALUE` lines (never sourced as shell).

Copy the bundled example to get started:

```sh
mkdir -p ~/.config/zbx/repos
cp examples/aide.env ~/.config/zbx/repos/aide.env
```

`examples/aide.env`:

```sh
IMAGE="localhost/dev-vp:latest"
MEMORY="6g"
CPUS="4"
NETWORK="bridge"
PORTS="5733 13773"
PRESERVE=".t3"
INSTALL_CMD="CI=true vp i"
DEV_CMD="T3CODE_DEV_WEB_HOST=0.0.0.0 vp run dev"
TEST_CMD="vp test run"
CHECK_CMD="vp run check"
BUILD_CMD="vp run build"
```

Supported keys: `ENGINE`, `IMAGE`, `MEMORY`, `CPUS`, `NETWORK`, `PORTS`, `READONLY`, `DEST`, `TOOL`, `INSTALL_CMD`, `DEV_CMD`, `TEST_CMD`, `CHECK_CMD`, `BUILD_CMD`, `PRESERVE`, `ALLOW_HOSTS`, `SECRET_HEADERS`.

### Spec-hash drift detection and `--recreate`

When creating a Podman or Docker container, `zbx` computes a canonical SHA-256 hash (`zbx.spec-hash`) over `IMAGE`, `MEMORY`, `CPUS`, `NETWORK`, `READONLY`, normalized/sorted `PORTS`, and non-secret egress rules (`ALLOW_HOSTS` and `SECRET_HEADERS` descriptors), and stores it in container labels alongside non-secret `zbx.spec.*` fields. (Tart stores equivalent non-secret metadata on the host at `${ZBX_CACHE_DIR:-~/.cache/zbx}/tart-spec/<vm>.spec`.)

- Reusing an existing box whose profile or CLI flags changed prints a warning naming the exact drifted field(s) (for example `memory (4g -> 6g), ports (none -> 5733:5733)`).
- Pass `--recreate` to `up`, `dev`, `test`, `check`, `build`, or `install` to validate the target image, ports, and secrets first, then cleanly destroy and rebuild the box (including any proxy sidecar and internal network).
- Enabling `ALLOW_HOSTS` on a box that was previously created without an egress proxy sidecar fails closed and requires `--recreate`.

### Worktree profile lookup and optional completion alerts

- **Worktree fallback:** Box names stay unique per checkout (`zbx-<worktree-folder>`), so two worktrees never collide. Profile lookup follows strict precedence: **explicit `--name` > checkout basename > verified main repo basename** (via `git rev-parse --git-common-dir` with bidirectional worktree ownership verification so an untrusted repo with a forged `.git` file cannot hijack another repo's profile). Fallback notices go strictly to `stderr`.
- **Completion alerts (`--notify` / `ZBX_NOTIFY=1`):** Opt-in (off by default). Pass `--notify` to `up`, `dev`, `test`, `check`, `build`, or `install` (or set `ZBX_NOTIFY=1`) to send a macOS desktop notification via `osascript` when `build`, `install`, or Tart VM boot finishes or fails. Arguments are passed via `osascript`'s `on run argv` handler, and missing/failing `osascript` falls back silently.

### Round-trip `zbx diff` and patch export

Inspect or export edits made inside a running box without mounting host folders:

```sh
zbx diff | git apply --check
zbx diff --stat
zbx diff --out ./changes.patch
```

- Works identically whether the box workspace contains `.git` or came from `zbx sync` (where `.git` is excluded).
- Streams a `tar` snapshot from the guest, validates every tar entry on the host before extraction (rejecting absolute paths, `..`, `.git`, devices/FIFOs, escaping symlinks, and unsafe hardlinks), and diffs against host `HEAD` in an isolated temp git repository with host hooks, `fsmonitor`, `diff.external`, and `textconv` disabled.
- Excludes `.git`, `node_modules` (root and nested), `dist` (unless `--include-dist`), `.DS_Store`, and profile `PRESERVE` paths on both sides.
- `--out <file>` rejects path traversal (`..`, symlinks, directories, `-*`) and writes atomically via `mktemp` + `mv`; `stdout` stays pure unified diff (or `--stat`).

### Allowlisted egress proxy (`ALLOW_HOSTS`), `SECRET_HEADERS`, and `zbx egress`

Lock down outbound internet access on Podman/Docker using a zero-host-dependency sidecar proxy (`zbx-proxy-<name>`) built on Python 3 stdlib already inside `localhost/dev-base:latest` (`images/zbx-egress-proxy.py`):

```sh
# ~/.config/zbx/repos/aide.env
ALLOW_HOSTS="github.com *.npmjs.org api.anthropic.com"
SECRET_HEADERS="api.anthropic.com|x-api-key|env:ANTHROPIC_API_KEY api.github.com|Authorization|bearer:file:~/.config/zbx/secrets/github.token|GITHUB_TOKEN"
```

- **Topology:** `zbx` creates an `--internal` network (`zbx-net-<name>`) with no direct internet route, places `zbx-<name>` only on `zbx-net-<name>` with `HTTP_PROXY`/`HTTPS_PROXY`/`NO_PROXY`, and attaches the locked-down read-only sidecar `zbx-proxy-<name>` (`--cap-drop=ALL`, `--security-opt=no-new-privileges`, `--pids-limit=512`, `--read-only`, zero host mounts) to both `bridge` and `zbx-net-<name>`. `zbx down` and `--recreate` remove the workload, proxy sidecar, and internal network together.
- **Allowlist rules (`ALLOW_HOSTS`):** Exact hostnames (`github.com`) or `*.domain.tld` wildcards (at least two labels after `*.`, literal dot boundary so `evilgithub.com` never matches `github.com`, raw IPv4 literals rejected). The proxy resolves DNS once, blocks all non-global IPs (loopback, RFC1918, CGNAT/Tailscale, link-local, cloud metadata `169.254.169.254` / `fd00:ec2::254`, ULA, and IPv4-embedded IPv6 transition prefixes), and connects directly to the validated IP.
- **TLS & secret-injection threat model (`SECRET_HEADERS`):**
  - **Port `8080` (`HTTP_PROXY` / `HTTPS_PROXY`):** Strict default-deny hostname allowlisting for HTTP and blind TCP `CONNECT` tunneling for HTTPS. End-to-end TLS stays intact (**no MITM CA injection**), so headers are **never** inspected or injected on raw `CONNECT` tunnels or cleartext upstream HTTP requests.
  - **Port `8081` (`ZBX_SECRET_GATEWAY=http://zbx-proxy-<name>:8081`):** Proxy-terminated HTTP-to-HTTPS secret gateway reachable only over `zbx-net-<name>`. Send requests to `http://zbx-proxy-<name>:8081/<exact-host>/<path>` (for example `ANTHROPIC_BASE_URL="$ZBX_SECRET_GATEWAY/api.anthropic.com"`). The proxy verifies `<exact-host>` is in both `ALLOW_HOSTS` and `SECRET_HEADERS` (wildcards are forbidden for secrets), strips client copies of declared secret headers, injects the real credential headers in memory, forwards upstream over verified HTTPS (`ssl.create_default_context()`), and never auto-follows HTTP `3xx` redirects.
  - **Secret hygiene:** Profiles reference host env var names (`env:VAR`, `bearer:env:VAR`) or host files (`file:~/.config/zbx/secrets/...`, `bearer:file:...`), never literal tokens. The workload container receives only dummy `zbx-proxy-placeholder` env vars. Secrets are delivered into the sidecar via `exec -i` stdin (built with Bash builtins only so secrets never appear in host `ps` argv, `inspect`, labels, or logs) into RAM tmpfs `/run/zbx/config.json` (`umask 077`) and unlinked immediately on proxy startup before sockets bind.
- **Blocked-host workflow (`zbx egress`):** Every blocked request is logged to `/run/zbx/egress.log` (host/port/method/reason only, never headers or queries). Run `zbx egress [--all] [--tail N] [--clear]` to see blocked hosts and copy-paste the validated `ALLOW_HOSTS` update.
- **Engine limits:** `ALLOW_HOSTS` and `SECRET_HEADERS` fail fast on **Tart** (until supported cleanly without `sudo` softnet) and cannot be combined with `--network none`. On **Docker**, combining `ALLOW_HOSTS` (`--internal` network) with `-p`/`PORTS` emits a warning because Docker may block host port forwarding to containers attached only to `--internal` networks.

### Using Tart for macOS VM builds

`zbx` can also drive [Tart](https://tart.run) macOS VMs on Apple Silicon (`ENGINE="tart"` or `ZBX_ENGINE=tart`). It clones your explicit macOS VM base image, runs headless with `--no-graphics --no-audio --no-usb-accessories --no-clipboard` and zero `--dir` host mounts, syncs into `~/work` over `tart exec -i`, and lets you copy outputs back with `zbx pull`:

```sh
# ~/.config/zbx/repos/aide-mac.env
ENGINE="tart"
IMAGE="aide-macos-base"
MEMORY="8g"
CPUS="4"
BUILD_CMD="vp run dist:desktop:artifact --platform mac --target dmg --arch arm64"
```

Current Tart backend limits:
- `IMAGE` is required (container defaults like `localhost/dev-*` are rejected) and the base image must include `tart-guest-agent`.
- `PORTS` / `-p`, `--ro`, `--network none`, `ALLOW_HOSTS`, and `SECRET_HEADERS` are rejected until supported cleanly without `sudo` (`softnet` isolation requires setuid `softnet`).
- Apple's macOS license limits a Mac host to **2 running macOS VMs** at once.

### Port and profile gotchas

- **No profile means zero forwarded ports.** `PORTS` defaults to empty, so list every port you need in your profile (space-separated, e.g. `PORTS="5173 3000:3001"`), or create the box first with `zbx up -p 5173`.
- **Bind servers to `0.0.0.0` inside the container.** A dev server listening only on `127.0.0.1` inside the container cannot be reached through port forwarding. On the host side, `zbx` always binds to `127.0.0.1:<local>:<remote>`.
- **Profile edits require `--recreate` (or `zbx down` first).** Reusing an existing container emits a drift warning naming changed fields; pass `--recreate` (e.g. `zbx dev --recreate`) to rebuild it safely.
- **Git worktrees keep separate boxes and inherit the main repo profile.** Linked worktrees automatically get `zbx-<worktree-folder>` while falling back to the main repo profile when no worktree-specific profile exists. Pass `--name <profile-name>` only when you want to override both box name and profile lookup explicitly.

## Environment variables

| Variable | Default | Purpose |
|---|---|---|
| `ZBX_ENGINE` | auto (`podman`, then `docker`) | Engine name or full path to binary |
| `ZBX_CONFIG_DIR` | `~/.config/zbx` | Directory holding `repos/<name>.env` (and optional `images/` override) |
| `ZBX_CACHE_DIR` | `~/.cache/zbx` | Cache directory for host-side Tart spec metadata |
| `ZBX_MEMORY` | `4g` | Default container memory limit |
| `ZBX_CPUS` | `4` | Default container CPU limit |
| `ZBX_PROXY_IMAGE` | `localhost/dev-base:latest` | Sidecar image used for `ALLOW_HOSTS` egress proxy |
| `ZBX_TART_BOOT_TIMEOUT` | `120` | Seconds to wait for Tart guest agent on boot |
| `ZBX_NOTIFY` | off (`0`) | Set `1` or `true` to enable macOS desktop notifications on `build`, `install`, and Tart VM boot |

## Isolation invariants

- Never mounts `$HOME`, `~/.ssh`, `~/.config`, credentials, sockets, or writable repo directories (`-v` / `--mount`).
- Never forwards `SSH_AUTH_SOCK` or host secrets.
- Enforces `--cap-drop=ALL`, `--security-opt=no-new-privileges`, `--pids-limit=512`, non-root user `dev`, and `127.0.0.1` loopback-only port bindings.
- Parses optional repo profiles strictly from `~/.config/zbx/repos/<name>.env` as allowlisted `KEY=VALUE` pairs.

## Limitations & troubleshooting

- **No live-reload from host edits:** Run `zbx sync --dirty --keep-deps` after editing files on the host.
- **Host-only workflows:** Windowed desktop apps (Electron), native mobile builds (Xcode / Android SDK), and Tailscale `--share` stay on the host.
- **`zbx images build vp` fails on `vite-plus`:** If `vite-plus` needs its postinstall binary step, remove `--ignore-scripts` from the `npm install -g` line in `images/Containerfile.vp`.
- **Running `zbx` via symlink:** Fixed in `bin/zbx` so `zbx images build` and `zbx doctor` resolve `images/` from the real repo path even when invoked via `~/.local/bin/zbx`.
- **Memory headroom on macOS Podman:** If your Podman VM has 8 GiB RAM, keep container `MEMORY` at `6g` or less to leave headroom for the VM.
