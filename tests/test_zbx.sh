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

printf '\nPassed: %d, Failed: %d\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
