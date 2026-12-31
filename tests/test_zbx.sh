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

printf '\nPassed: %d, Failed: %d\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
