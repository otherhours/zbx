![zbx — zero-mount box](assets/social-preview.png)

# zbx

Zero-mount box for running repos in containers (Podman or Docker).

Run `zbx dev` inside any git repo to stand up a hardened Linux container, sync the repo without wiping `node_modules`, install dependencies only when the lockfile hash changes, and launch the dev server with loopback-only port forwarding.

Unlike typical sandboxes that bind-mount your working tree, `zbx` never mounts host directories into the container.

## Isolation invariants

- Never mounts `$HOME`, `~/.ssh`, `~/.config`, credentials, sockets, or writable repo directories (`-v` / `--mount`).
- Never forwards `SSH_AUTH_SOCK` or host secrets.
- Enforces `--cap-drop=ALL`, `--security-opt=no-new-privileges`, `--pids-limit=512`, non-root user `dev`, and `127.0.0.1` loopback-only port bindings.
- Parses optional repo profiles strictly from `~/.config/zbx/repos/<name>.env` as allowlisted `KEY=VALUE` pairs (never sourced as shell, never read from inside an untrusted repo).

## Install

```sh
chmod +x /path/to/zbx/bin/zbx
ln -sf /path/to/zbx/bin/zbx ~/.local/bin/zbx
zbx images build all
```

Requirements: macOS or Linux with **Podman** (preferred) or **Docker**, plus `bash` (compatible with stock macOS Bash 3.2). No Node, Go, Rust, Python, or third-party packages are needed on the host.

Set `ZBX_ENGINE=docker` or `ZBX_ENGINE=podman` (or a full binary path) to override auto-detection.

## Usage

```sh
zbx dev [--dirty] [--force-install] [--dry-run] [-- <args...>]
zbx test [--dirty] [-- <args...>]
zbx check [--dirty] [-- <paths...>]
zbx build [--dirty]
zbx install [--dirty] [--force]
zbx sync [--dirty] [--keep-deps] [--preserve .t3]
zbx exec [--dir /work] -- <command...>
zbx shell
zbx status
zbx down
zbx doctor
```

## Profiles

Copy an example profile into `~/.config/zbx/repos/<repo-name>.env`:

```sh
mkdir -p ~/.config/zbx/repos
cp examples/aide.env ~/.config/zbx/repos/aide.env
```

Supported keys: `IMAGE`, `MEMORY`, `CPUS`, `NETWORK`, `PORTS`, `READONLY`, `DEST`, `TOOL`, `INSTALL_CMD`, `DEV_CMD`, `TEST_CMD`, `CHECK_CMD`, `BUILD_CMD`, `PRESERVE`.

## Notes on sync and `node_modules`

- By default, `zbx dev` syncs clean `HEAD` via `git archive`. Pass `--dirty` to include uncommitted tracked and non-ignored edits.
- With `--keep-deps` (enabled automatically for `dev`, `test`, `check`, `build`, and `install`), every `node_modules` directory and every `PRESERVE` path survives sync while deleted source files are removed.
- The install hash lives inside the container at `/home/dev/.cache/zbx/<name>.install-hash`, so destroying the container automatically forces a fresh install on the next run.

## Limitations

- Because there are no host mounts, saving files in a host editor does not live-reload inside the container; run `zbx sync --dirty --keep-deps` to push edits.
- Windowed desktop apps (Electron), native mobile builds (Xcode / Android SDK), and Tailscale `--share` stay host-only.
- If `zbx images build vp` fails because `vite-plus` requires its postinstall binary step, remove `--ignore-scripts` for that global CLI install line in `images/Containerfile.vp`.
