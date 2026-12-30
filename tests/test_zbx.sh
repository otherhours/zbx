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
CLEAN_CMD="$(bash -c "
  source <(sed '\$d' '$ZBX')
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

printf '\nPassed: %d, Failed: %d\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
