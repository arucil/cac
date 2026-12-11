#!/usr/bin/env bash
# Regression: regenerating ~/.cac/bin/claude (e.g. by the npm postinstall of a
# new cac version) must not modify the file a running wrapper is executing.
# bash reads a script lazily by offset; an in-place rewrite made running
# wrappers hit "syntax error near unexpected token `fi'" once claude exited.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/cac-rewrite.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

# Keep an installed cac (shim-bin/, bin/) out of the way.
PATH="$(printf '%s' "$PATH" | tr ':' '\n' | grep -v '/\.cac/' | paste -sd: -)"
export PATH

fail() { echo "FAIL: $*" >&2; exit 1; }

file_mode() { stat -c '%a %u:%g' "$1" 2>/dev/null || stat -f '%Lp %u:%g' "$1"; }

# Generate the wrapper with the writer under test. $2 = templates.sh to source.
write_wrapper() {
    local home="$1" templates="$2" version="$3"
    (
        export HOME="$home" CAC_DIR="$home/.cac"
        # shellcheck source=/dev/null
        source "$ROOT_DIR/src/utils.sh"
        # shellcheck source=/dev/null
        source "$templates"
        # shellcheck disable=SC2034  # read by _write_wrapper from the sourced templates
        CAC_VERSION="$version"
        _write_wrapper
    ) </dev/null
}

HOME_DIR="$WORK/home"
C="$HOME_DIR/.cac"
mkdir -p "$C/envs/t" "$C/versions/0.0.0"
echo t > "$C/current"
echo 100000 > "$C/max_sessions"
echo 0.0.0 > "$C/envs/t/version"
# fake claude: signal that it started, wait for the go file, exit 0
cat > "$C/versions/0.0.0/claude" <<'SH'
#!/usr/bin/env bash
: > "$HOME/started"
while [[ ! -f "$HOME/go" ]]; do sleep 0.05; done
exit 0
SH
chmod +x "$C/versions/0.0.0/claude"

write_wrapper "$HOME_DIR" "$ROOT_DIR/src/templates.sh" "1.0.0"
chmod 750 "$C/bin/claude"
mode_before="$(file_mode "$C/bin/claude")"

env -i HOME="$HOME_DIR" PATH="$PATH" "$C/bin/claude" >"$WORK/out" 2>"$WORK/err" &
pid=$!
for _ in $(seq 1 200); do [[ -f "$HOME_DIR/started" ]] && break; sleep 0.05; done
[[ -f "$HOME_DIR/started" ]] || fail "fake claude did not start"

# Simulate an upgrade: the new template has extra lines near the top, so any
# in-place rewrite shifts the bytes the running bash will read next.
sed '/^# CAC_WRAPPER_VER=__CAC_VER__$/a\
# simulated upgrade padding: this line shifts every later byte of the wrapper\
# simulated upgrade padding: this line shifts every later byte of the wrapper' \
    "$ROOT_DIR/src/templates.sh" > "$WORK/templates-next.sh"
write_wrapper "$HOME_DIR" "$WORK/templates-next.sh" "2.0.0"

: > "$HOME_DIR/go"
rc=0; wait "$pid" || rc=$?

if [[ "$rc" != 0 ]] || grep -q 'syntax error' "$WORK/err"; then
    echo "running wrapper stderr:" >&2; cat "$WORK/err" >&2
    fail "running wrapper broke after regeneration (rc=$rc)"
fi
grep -q '^# CAC_WRAPPER_VER=2.0.0$' "$C/bin/claude" || fail "wrapper was not regenerated"
grep -q 'simulated upgrade padding' "$C/bin/claude" || fail "new template content missing"
grep -q '__CAC_VER__' "$C/bin/claude" && fail "version placeholder left unsubstituted"
[[ -x "$C/bin/claude" ]] || fail "wrapper not executable"
mode_after="$(file_mode "$C/bin/claude")"
[[ "$mode_after" == "$mode_before" ]] || fail "mode/owner changed: $mode_before -> $mode_after"
leftover="$(find "$C/bin" -name '.claude.*' | head -1)"
[[ -z "$leftover" ]] || fail "temporary file left behind: $leftover"

# Fresh install (no existing wrapper) still produces an executable wrapper.
rm -f "$C/bin/claude"
write_wrapper "$HOME_DIR" "$ROOT_DIR/src/templates.sh" "3.0.0"
[[ -x "$C/bin/claude" ]] || fail "fresh wrapper not executable"
grep -q '^# CAC_WRAPPER_VER=3.0.0$' "$C/bin/claude" || fail "fresh wrapper version wrong"

echo "✓ wrapper regeneration is atomic: running wrappers exit cleanly, mode/owner kept"
