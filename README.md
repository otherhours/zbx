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
| `zbx dev [--dirty] [--force-install] [--name <n>] [--dry-run] [-- <args...>]` | Up, sync (keeping deps), conditional install, run dev server |
| `zbx test [--dirty] [-- <args...>]` | Same flow, runs test command |
| `zbx check [--dirty] [-- <paths...>]` | Same flow, runs check/lint command |
| `zbx build [--dirty] [-- <args...>]` | Same flow, runs build command |
| `zbx install [--dirty] [--force]` | Up, sync (keeping deps), force install |
| `zbx sync [--dirty] [--keep-deps] [--preserve <relpath>] [--include-dist]` | Copy repo files into an already running box |
| `zbx pull [--name <n>] [--dir <guest-dir>] <remote-path> [local-path]` | Copy a single built artifact file out of a running box |
| `zbx up [--name <n>] [--image <img>] [-p local[:remote]]... [--network bridge\|none] [--memory 4g] [--cpus 4] [--ro]` | Create or restart a box without syncing or running a command |
| `zbx exec [--dir /work] -- <command...>` | Run one command inside the running box |
| `zbx shell [--dir /work]` | Open an interactive bash shell inside the box |
| `zbx status [--name <n>]` | Show Podman machine status (when using Podman) and `zbx` boxes |
| `zbx down [--name <n>]` | Destroy the box (also clears its container filesystem and cached install hash) |
| `zbx machine start\|stop\|status` | Control the Podman VM (Podman only) |
| `zbx doctor` | Check engine, config path, images dir, VM/daemon, and built images |

Add `--dry-run` to lifecycle, `up`, `sync`, `exec`, `shell`, `down`, or `images build` commands to inspect the exact engine commands before running them.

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

Supported keys: `ENGINE`, `IMAGE`, `MEMORY`, `CPUS`, `NETWORK`, `PORTS`, `READONLY`, `DEST`, `TOOL`, `INSTALL_CMD`, `DEV_CMD`, `TEST_CMD`, `CHECK_CMD`, `BUILD_CMD`, `PRESERVE`.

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
- `PORTS` / `-p`, `--ro`, and `--network none` are rejected until supported without `sudo` (`softnet` isolation requires setuid `softnet`).
- Apple's macOS license limits a Mac host to **2 running macOS VMs** at once.

### Port and profile gotchas

- **No profile means zero forwarded ports.** `PORTS` defaults to empty, so list every port you need in your profile (space-separated, e.g. `PORTS="5173 3000:3001"`), or create the box first with `zbx up -p 5173`.
- **Bind servers to `0.0.0.0` inside the container.** A dev server listening only on `127.0.0.1` inside the container cannot be reached through port forwarding. On the host side, `zbx` always binds to `127.0.0.1:<local>:<remote>`.
- **Profile edits require `zbx down` first.** If a container already exists, `zbx up` and `zbx dev` reuse it and ignore changes to `PORTS`, `MEMORY`, `CPUS`, `NETWORK`, `READONLY`, or `IMAGE` until you recreate it (`zbx down && zbx dev`).
- **Git worktrees change `<name>`.** By default `<name>` is the basename of the git repo root. Inside a worktree with a different folder name, pass `--name <profile-name>` so `zbx` loads the right profile.

## Environment variables

| Variable | Default | Purpose |
|---|---|---|
| `ZBX_ENGINE` | auto (`podman`, then `docker`) | Engine name or full path to binary |
| `ZBX_CONFIG_DIR` | `~/.config/zbx` | Directory holding `repos/<name>.env` (and optional `images/` override) |
| `ZBX_MEMORY` | `4g` | Default container memory limit |
| `ZBX_CPUS` | `4` | Default container CPU limit |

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
