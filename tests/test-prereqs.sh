#!/usr/bin/env bash
# shellcheck disable=SC2034  # assert() evals its condition, so its inputs look unused
# tests/test-prereqs.sh — preflight tests for check_prereqs in review.sh.
#
# Covers the 2.2.0 changes:
#   1. The default Codex model is gpt-6.2-sol; CODEX_MODEL overrides it.
#   2. The Codex CLI version gate rejects 0.159.2 and accepts 0.171.0+ with a
#      message that names the installed version, the minimum, and `codex update`.
#   3. CODEX_API_KEY satisfies the auth preflight without a stored login, and
#      the key value is never printed.
#
# check_prereqs and version_ge are extracted from review.sh (same pattern as
# test-verifier.sh). codex / gh / claude are stubs in a directory placed first
# on PATH, ahead of /usr/bin:/bin (which supplies bash, grep, sed, head, jq,
# git). Any real codex/claude/gh outside those two system dirs is shadowed.
#
# Usage:  bash tests/test-prereqs.sh
# Exit:   0 if all assertions pass; 1 otherwise.
# Needs:  jq, git (fully hermetic — no codex/claude/gh/network required).

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
SCRIPTS_DIR="$REPO_ROOT/scripts"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

pass=0
fail=0
fail_messages=()

assert() {
  local cond="$1"; shift
  local msg="$*"
  if eval "$cond"; then
    pass=$((pass + 1))
    printf '  ok  %s\n' "$msg"
  else
    fail=$((fail + 1))
    fail_messages+=("$msg")
    printf '  FAIL %s (cond: %s)\n' "$msg" "$cond"
  fi
}

extract_fn() {
  local name="$1"
  awk -v name="$name" '
    $0 ~ "^"name"\\(\\) \\{" { in_fn=1 }
    in_fn { print }
    in_fn && /^}/ { in_fn=0; exit }
  ' "$SCRIPTS_DIR/review.sh"
}

# ─── Test 1: default Codex model ─────────────────────────────────────────────
echo "Test 1: default Codex model"
model_line=$(grep -E '^MODEL_CODEX=' "$SCRIPTS_DIR/review.sh")
assert "[[ \"\$model_line\" == 'MODEL_CODEX=\"\${CODEX_MODEL:-gpt-6.2-sol}\"' ]]" \
  "review.sh sets MODEL_CODEX to gpt-6.2-sol unless CODEX_MODEL is set"
default_model=$(env -u CODEX_MODEL bash -c "$model_line; printf '%s' \"\$MODEL_CODEX\"")
assert "[[ \"\$default_model\" == 'gpt-6.2-sol' ]]" "default model string is gpt-6.2-sol"
override_model=$(CODEX_MODEL=gpt-6.2-astra bash -c "$model_line; printf '%s' \"\$MODEL_CODEX\"")
assert "[[ \"\$override_model\" == 'gpt-6.2-astra' ]]" "CODEX_MODEL overrides the default"
assert "grep -Fq 'default gpt-6.2-sol' \"$SCRIPTS_DIR/review.sh\"" "usage text names the gpt-6.2-sol default"
assert "! grep -Fq 'gpt-6.1-sol' \"$SCRIPTS_DIR/review.sh\"" "no gpt-6.1-sol left in review.sh"

# ─── Stub environment ────────────────────────────────────────────────────────
BIN="$WORK/bin"; mkdir -p "$BIN"
for real in jq git; do
  path=$(command -v "$real") || { echo "missing $real" >&2; exit 1; }
  ln -s "$path" "$BIN/$real"
done
STUB_PATH="$BIN:/usr/bin:/bin"
cat > "$BIN/codex" <<'STUB'
#!/usr/bin/env bash
case "${1:-}" in
  --version) echo "codex-cli ${FAKE_CODEX_VERSION:-0.0.0}" ;;
  login) [[ "${FAKE_CODEX_LOGGED_IN:-0}" == "1" ]] ;;
  *) exit 0 ;;
esac
STUB
cat > "$BIN/gh" <<'STUB'
#!/usr/bin/env bash
exit 0
STUB
cat > "$BIN/claude" <<'STUB'
#!/usr/bin/env bash
[[ "${1:-}" == "--version" ]] && echo "2.1.335 (Claude Code)"
exit 0
STUB
chmod +x "$BIN/codex" "$BIN/gh" "$BIN/claude"

REPO="$WORK/repo"; mkdir -p "$REPO"
git -C "$REPO" init -q

helpers="$WORK/helpers.sh"
{
  echo '#!/usr/bin/env bash'
  echo 'set -uo pipefail'
  grep -E '^(MODEL_CODEX|CLAUDE_MIN_VERSION|CODEX_MIN_VERSION)=' "$SCRIPTS_DIR/review.sh"
  extract_fn "version_ge"
  extract_fn "check_prereqs"
} > "$helpers"
assert "grep -q '^CODEX_MIN_VERSION=\"0.171.0\"' \"$helpers\"" "CODEX_MIN_VERSION is 0.171.0"

# run_preflight <codex-version> <logged-in 0|1> <api-key or empty>
# Prints the exit code; stderr goes to $WORK/stderr.log.
run_preflight() {
  local ver="$1" logged_in="$2" key="$3"
  (
    cd "$REPO" || exit 99
    export PATH="$STUB_PATH"
    export FAKE_CODEX_VERSION="$ver" FAKE_CODEX_LOGGED_IN="$logged_in"
    if [[ -n "$key" ]]; then export CODEX_API_KEY="$key"; else unset CODEX_API_KEY; fi
    # shellcheck disable=SC1090
    source "$helpers"
    check_prereqs
  ) 2> "$WORK/stderr.log" >/dev/null
  echo $?
}

# ─── Test 2: Codex CLI version gate ──────────────────────────────────────────
echo "Test 2: Codex CLI version gate"
rc=$(run_preflight 0.159.2 1 "")
assert "[[ \$rc -eq 1 ]]" "codex 0.159.2 (logged in) is rejected with exit 1"
assert "grep -q 'Codex CLI 0.159.2 is older than the minimum 0.171.0' \"$WORK/stderr.log\"" \
  "message names the installed and required versions"
assert "grep -q 'codex update' \"$WORK/stderr.log\"" "message suggests codex update"

rc=$(run_preflight 0.171.0 1 "")
assert "[[ \$rc -eq 0 ]]" "codex 0.171.0 (logged in) is accepted"
rc=$(run_preflight 0.173.0 1 "")
assert "[[ \$rc -eq 0 ]]" "codex 0.173.0 (logged in) is accepted"
rc=$(run_preflight 1.0.0 1 "")
assert "[[ \$rc -eq 0 ]]" "codex 1.0.0 (logged in) is accepted (major bump)"

# ─── Test 3: auth preflight ──────────────────────────────────────────────────
echo "Test 3: auth preflight"
rc=$(run_preflight 0.173.0 0 "")
assert "[[ \$rc -eq 1 ]]" "no stored login and no CODEX_API_KEY exits 1"
assert "grep -q 'codex CLI is not authenticated' \"$WORK/stderr.log\"" "message says codex is not authenticated"
assert "grep -q 'CODEX_API_KEY' \"$WORK/stderr.log\"" "message offers CODEX_API_KEY as an option"

secret="sk-test-do-not-print-7f3a9c"
rc=$(run_preflight 0.173.0 0 "$secret")
assert "[[ \$rc -eq 0 ]]" "CODEX_API_KEY satisfies the auth preflight without a stored login"
assert "grep -q 'Using CODEX_API_KEY' \"$WORK/stderr.log\"" "stderr notes the API-key path"
assert "! grep -Fq \"$secret\" \"$WORK/stderr.log\"" "the key value is never printed"

rc=$(run_preflight 0.159.2 0 "$secret")
assert "[[ \$rc -eq 1 ]]" "version gate still applies with CODEX_API_KEY set"
assert "grep -q 'older than the minimum' \"$WORK/stderr.log\"" "old version is the reported cause"
assert "! grep -Fq \"$secret\" \"$WORK/stderr.log\"" "the key value is never printed on the version-gate path either"

# ─── Summary ─────────────────────────────────────────────────────────────────
echo
echo "test-prereqs: $pass passed, $fail failed"
if [[ $fail -gt 0 ]]; then
  for m in "${fail_messages[@]}"; do echo "  - $m"; done
  exit 1
fi
exit 0
