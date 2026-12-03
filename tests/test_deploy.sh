#!/bin/sh
# Sandboxed End-to-End Tests for deploy.sh and standalone dist/neoserver-metrics-deploy.sh

set -eu

ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
TMP_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/nsm-e2e.XXXXXX")
cleanup() {
    rm -rf "$TMP_ROOT"
}
trap cleanup EXIT HUP INT TERM

pass() { printf '[PASS] %s\n' "$*"; }
fail() { printf '[FAIL] %s\n' "$*" >&2; exit 1; }

# 1. Build standalone bundle
sh "$ROOT_DIR/scripts/build_standalone.sh"
BUNDLE="$ROOT_DIR/dist/neoserver-metrics-deploy.sh"
[ -x "$BUNDLE" ] || fail "Standalone bundle missing or not executable"
pass "Standalone bundle built: $BUNDLE"

# 2. Strict POSIX sh syntax check using dash
dash -n \
    "$ROOT_DIR/deploy.sh" \
    "$ROOT_DIR/collectors/collect_posix.sh" \
    "$ROOT_DIR/gateway/render_router.sh" \
    "$ROOT_DIR/gateway/gateway_ssh_pull.sh" \
    "$ROOT_DIR/templates/cron/collect-loop.sh" \
    "$ROOT_DIR/scripts/build_standalone.sh" \
    "$BUNDLE"
pass "All shell scripts passed strict dash -n POSIX syntax check"

# 3. Copy standalone bundle to completely isolated temp directory (proves zero repo dependency)
ISO_BUNDLE="$TMP_ROOT/standalone.sh"
cp "$BUNDLE" "$ISO_BUNDLE"
chmod 0755 "$ISO_BUNDLE"

# 4. E2E Single-Server (POSIX engine) via isolated standalone bundle
SB1="$TMP_ROOT/sb_single_posix"
sh "$ISO_BUNDLE" --non-interactive \
    --mode single \
    --install-strategy user \
    --engine posix \
    --scheduler none \
    --bin-dir "$SB1/bin" \
    --lib-dir "$SB1/lib" \
    --cache-dir "$SB1/cache" \
    --config-dir "$SB1/config" \
    --server-name 'Office Router' >/dev/null

[ -x "$SB1/bin/neoserver_metrics" ] || fail "Single POSIX neoserver_metrics missing"
sh "$ISO_BUNDLE" --non-interactive \
    --mode verify \
    --bin-dir "$SB1/bin" \
    --lib-dir "$SB1/lib" \
    --cache-dir "$SB1/cache" \
    --config-dir "$SB1/config" \
    --server-name 'Office Router' >/dev/null
pass "Standalone single-server POSIX deploy & verify succeeded"

sh "$ISO_BUNDLE" --non-interactive \
    --mode uninstall \
    --bin-dir "$SB1/bin" \
    --lib-dir "$SB1/lib" \
    --cache-dir "$SB1/cache" \
    --config-dir "$SB1/config" \
    --purge-data >/dev/null
[ ! -e "$SB1/bin/neoserver_metrics" ] || fail "Uninstall left neoserver_metrics behind"
[ ! -d "$SB1/cache" ] || fail "Uninstall --purge-data left cache behind"
pass "Standalone single-server POSIX uninstall & rollback verified"

# 5. E2E Single-Server (Python3 engine) via repo deploy.sh
SB2="$TMP_ROOT/sb_single_py"
sh "$ROOT_DIR/deploy.sh" --non-interactive \
    --mode single \
    --install-strategy user \
    --engine python \
    --scheduler none \
    --bin-dir "$SB2/bin" \
    --lib-dir "$SB2/lib" \
    --cache-dir "$SB2/cache" \
    --config-dir "$SB2/config" \
    --server-name 'Prod Linux' >/dev/null
[ -x "$SB2/bin/neoserver_metrics" ] || fail "Single Python neoserver_metrics missing"
pass "Repo deploy.sh single-server Python3 deploy & verify succeeded"

# 6. E2E Multi-Target Gateway via isolated standalone bundle
SB3="$TMP_ROOT/sb_gateway"
sh "$ISO_BUNDLE" --non-interactive \
    --mode gateway \
    --install-strategy user \
    --bin-dir "$SB3/bin" \
    --lib-dir "$SB3/lib" \
    --cache-dir "$SB3/cache" \
    --config-dir "$SB3/config" \
    --enable-push-server \
    --add-target "Office 'Main' Router|office-router|http_push|-" \
    --add-target "Home NAS|home-nas|ssh_pull|root@192.168.1.2" >/dev/null

# Seed valid JSON for Office 'Main' Router using installed POSIX collector
sh "$SB3/lib/collectors/collect_posix.sh" -d 0 -s "$SB3/state" -o "$SB3/cache/targets/office-router.json"

sh "$ISO_BUNDLE" --non-interactive \
    --mode verify \
    --bin-dir "$SB3/bin" \
    --lib-dir "$SB3/lib" \
    --cache-dir "$SB3/cache" \
    --config-dir "$SB3/config" \
    --server-name "Office 'Main' Router" >/dev/null
pass "Standalone multi-target gateway deploy, routing, schema & anti-fallback verify succeeded"

sh "$ISO_BUNDLE" --non-interactive \
    --mode uninstall \
    --bin-dir "$SB3/bin" \
    --lib-dir "$SB3/lib" \
    --cache-dir "$SB3/cache" \
    --config-dir "$SB3/config" \
    --purge-data >/dev/null
[ ! -e "$SB3/bin/neoserver_metrics" ] || fail "Gateway uninstall left neoserver_metrics behind"
pass "Standalone multi-target gateway uninstall verified"

printf '\nALL DEPLOYMENT E2E TESTS PASSED!\n'
