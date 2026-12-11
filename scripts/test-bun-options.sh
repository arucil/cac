#!/usr/bin/env bash
# Regression checks for the BUN_OPTIONS injection in the generated claude wrapper.
# Bun parses BUN_OPTIONS as whitespace-separated argv; the old two-token
# "--preload <path>" form made `bun run build` print usage and exit 0.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/cac-bunopts.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

# Keep an installed cac (shim-bin/, bin/) out of the way: its shims resolve
# against the real ~/.cac and would interfere with the throwaway HOME below.
PATH="$(printf '%s' "$PATH" | tr ':' '\n' | grep -v '/\.cac/' | paste -sd: -)"
export PATH

fail() { echo "FAIL: $*" >&2; exit 1; }

assert_eq() {
    local actual="$1" expected="$2" label="$3"
    if [[ "$actual" != "$expected" ]]; then
        echo "FAIL: $label" >&2
        echo "  expected: $expected" >&2
        echo "  actual:   $actual" >&2
        exit 1
    fi
}

# Build a throwaway HOME whose ~/.cac holds a generated wrapper, both hooks and
# a fake "claude" that just execs its arguments, so the wrapper acts as an env
# runner: `$home/.cac/bin/claude cmd...` runs cmd with the wrapper's env.
make_home() {
    local home="$1"
    mkdir -p "$home/.cac/envs/t" "$home/.cac/versions/0.0.0"
    (
        export HOME="$home" CAC_DIR="$home/.cac"
        # shellcheck source=/dev/null
        source "$ROOT_DIR/src/utils.sh"
        # shellcheck source=/dev/null
        source "$ROOT_DIR/src/templates.sh"
        _write_wrapper
    )
    cp "$ROOT_DIR/src/fingerprint-hook.js" "$home/.cac/fingerprint-hook.js"
    cp "$ROOT_DIR/cac-dns-guard.js" "$home/.cac/cac-dns-guard.js"
    echo t > "$home/.cac/current"
    echo 100000 > "$home/.cac/max_sessions"
    echo 0.0.0 > "$home/.cac/envs/t/version"
    echo cac-probe-host > "$home/.cac/envs/t/hostname"
    printf '#!/usr/bin/env bash\nexec "$@"\n' > "$home/.cac/versions/0.0.0/claude"
    chmod +x "$home/.cac/versions/0.0.0/claude"
}

# Run a command through the wrapper with a clean, deterministic environment.
run_wrapped() {
    local home="$1"; shift
    env -i HOME="$home" PATH="$PATH" BUN_OPTIONS="${INHERITED_BUN_OPTIONS:-}" \
        "$home/.cac/bin/claude" "$@"
}

show_bun_options() { run_wrapped "$1" bash -c 'printf "%s" "$BUN_OPTIONS"'; }

check_home() {
    local home="$1" C="$1/.cac" fp dns
    make_home "$home"
    fp="--require=$C/fingerprint-hook.js"
    dns="--require=$C/cac-dns-guard.js"
    if [[ "$C" == *[[:space:]]* ]]; then fp="\"$fp\""; dns="\"$dns\""; fi
    local expected="$fp  $dns"

    local got
    got="$(show_bun_options "$home")"
    assert_eq "$got" "$expected" "fresh injection uses single-token --require= ($home)"
    [[ "$got" != *--preload* ]] || fail "two-token --preload still injected ($home)"

    got="$(INHERITED_BUN_OPTIONS="$expected" show_bun_options "$home")"
    assert_eq "$got" "$expected" "relaunch does not inject twice ($home)"

    got="$(INHERITED_BUN_OPTIONS="--preload $C/fingerprint-hook.js --smol --preload $C/cac-dns-guard.js" \
        show_bun_options "$home")"
    assert_eq "$got" "$fp --smol $dns" "legacy --preload entries are rewritten in place ($home)"

    got="$(INHERITED_BUN_OPTIONS="--smol" show_bun_options "$home")"
    assert_eq "$got" "$fp --smol $dns" "caller options keep their position ($home)"

    if ! command -v bun >/dev/null 2>&1; then
        echo "  (bun not installed: skipping bun runtime checks)"
        return 0
    fi

    local proj="$home/proj"
    mkdir -p "$proj"
    cat > "$proj/package.json" <<'JSON'
{ "name": "probe", "private": true, "scripts": { "build": "echo BODY-RAN; exit 3" } }
JSON
    cat > "$proj/probe.test.js" <<'JS'
const { test, expect } = require('bun:test');
test('cac hooks active', () => {
  expect(require('os').hostname()).toBe('cac-probe-host');
  expect(require('dns').lookup.name).toBe('cacLookup');
});
JS

    local out rc
    set +e
    out="$(cd "$proj" && run_wrapped "$home" bun run build 2>&1)"; rc=$?
    set -e
    assert_eq "$rc" "3" "bun run propagates the script's non-zero exit ($home)"
    grep -qx BODY-RAN <<<"$out" || fail "bun run did not execute the script body ($home): $out"

    set +e
    out="$(cd "$proj" && run_wrapped "$home" bun test ./probe.test.js 2>&1)"; rc=$?
    set -e
    assert_eq "$rc" "0" "bun test runs with both hooks preloaded ($home): $out"
}

check_home "$WORK/home"
check_home "$WORK/home with space"

echo "✓ BUN_OPTIONS uses --require=<path>, is idempotent, and keeps bun exit codes"
