#!/usr/bin/env bash
# tests/fm-spawn-sandbox-grant-live-e2e.test.sh - the live seatbelt status-grant
# guard (live-harness-optin family; task fm-crew-status-eperm-b1).
#
# Whether a launch flag actually widens the macOS seatbelt is a vendor-rendered
# verdict, so per .agents/skills/firstmate-coding-guidelines it must be proven
# against the REAL harness: a stub can only confirm the assumption written into
# the stub. This guard builds a scratch firstmate home outside the sandbox's
# default writable set and requires, for every INSTALLED sandbox-wrapped
# harness that firstmate has a grant route for:
#   - baseline: a write to <home>/state/<id>.status is REFUSED without a grant;
#   - granted:  the same write SUCCEEDS with fm-spawn's --settings grant;
#   - narrow:   a write to <home>/data/ stays REFUSED under that same grant.
#
# The write is performed by a Stop hook rather than by the model, so the verdict
# is the sandbox's, not the model's. A wrapped harness firstmate has no verified
# route for is reported explicitly and skipped. A run that verified nothing
# fails rather than passing vacuously.
#
# Run explicitly with FM_SANDBOX_GRANT_LIVE=1. Each checked harness spends one
# short haiku turn. Refresh docs/verification/runtime-backends.md ("Sandbox
# status-write grant") from this guard's output after any harness upgrade.
set -u

if [ "${FM_SANDBOX_GRANT_LIVE:-0}" != 1 ]; then
  echo "skip: set FM_SANDBOX_GRANT_LIVE=1 to run the live sandbox status-grant guard"
  exit 0
fi

CHECKED=0
SCRATCH=

fail() { printf 'not ok - %s\n' "$1" >&2; cleanup; exit 1; }
pass() { printf 'ok - %s\n' "$1"; }
note() { printf '# %s\n' "$1"; }

cleanup() { [ -z "$SCRATCH" ] || rm -rf "$SCRATCH"; }
trap cleanup EXIT

[ "$(uname -s)" = Darwin ] ||
  fail "FM_SANDBOX_GRANT_LIVE=1 but this guard only applies to the macOS seatbelt"
command -v sandbox-exec >/dev/null 2>&1 ||
  fail "FM_SANDBOX_GRANT_LIVE=1 but sandbox-exec is not present"

# The scratch home must sit outside every default writable root, so it cannot
# live under TMPDIR (/var/folders), /tmp, ~/Library, or a ~/.dotdir - all of
# which the profile already grants. A plain directory in $HOME is the only
# placement that reproduces the real ~/firstmate case.
SCRATCH="$HOME/fm-sandbox-grant-live-$$"
case "$SCRATCH" in "$HOME"/.*) fail "scratch home must not be a dotdir" ;; esac
rm -rf "$SCRATCH"
mkdir -p "$SCRATCH/state" "$SCRATCH/data" "$SCRATCH/wt/.claude" ||
  fail "cannot create the scratch home at $SCRATCH"

ID=sbxlive
STATUS_FILE="$SCRATCH/state/$ID.status"
LEAK_FILE="$SCRATCH/data/$ID.leak"
GRANT="$SCRATCH/state/$ID.sandbox-grant.json"
printf '{"permissions":{"additionalDirectories":["%s"]}}\n' "$SCRATCH/state" > "$GRANT"

# The writes ride a Stop hook so the verdict comes from the sandbox rather than
# from whatever the model decides to do with a prompt.
write_hook_settings() {
  cat > "$SCRATCH/wt/.claude/settings.local.json" <<EOF
{"hooks":{"Stop":[{"hooks":[
  {"type":"command","command":"printf 'MARK\\n' >> $(printf '%q' "$STATUS_FILE")"},
  {"type":"command","command":"printf 'MARK\\n' >> $(printf '%q' "$LEAK_FILE")"}
]}]}}
EOF
}

# A wrapped install ships its seatbelt profile next to the resolved binary.
sandbox_root_of() {
  local bin real dir link
  bin=$(command -v "$1" 2>/dev/null) || return 1
  real=$bin
  while [ -L "$real" ]; do
    link=$(readlink "$real") || return 1
    case "$link" in /*) real=$link ;; *) real="$(dirname "$real")/$link" ;; esac
  done
  dir=$(cd "$(dirname "$real")" && pwd -P)
  while [ -n "$dir" ] && [ "$dir" != / ]; do
    [ -f "$dir/os/mac/profile.sb" ] && { printf '%s\n' "$dir"; return 0; }
    dir=$(dirname "$dir")
  done
  return 1
}

run_claude_turn() {  # extra flags...
  : > "$STATUS_FILE"; : > "$LEAK_FILE"
  write_hook_settings
  ( cd "$SCRATCH/wt" && claude -p 'reply with the single word ok' \
      --model haiku --dangerously-skip-permissions "$@" >/dev/null 2>&1 ) || true
}

wrote() { grep -q MARK "$1" 2>/dev/null; }

check_claude() {
  local version
  version=$(claude --version 2>&1 | tr '\n' ' ')

  run_claude_turn
  if wrote "$STATUS_FILE"; then
    note "claude ($version) can already write $STATUS_FILE with no grant"
    fail "claude ($version): the seatbelt no longer denies an ungranted state write; re-derive the grant contract in bin/fm-spawn.sh before trusting it"
  fi
  pass "claude ($version): an ungranted state write is refused (the hazard is real)"

  run_claude_turn --settings "$GRANT"
  wrote "$STATUS_FILE" ||
    fail "claude ($version): --settings grant did NOT make $STATUS_FILE writable; fm-spawn's grant route is broken"
  pass "claude ($version): the --settings grant makes the task's status file writable"

  if wrote "$LEAK_FILE"; then
    fail "claude ($version): the grant also opened $LEAK_FILE; it must scope to state/ only"
  fi
  pass "claude ($version): the grant stays scoped to state/ and leaves data/ refused"

  CHECKED=$((CHECKED + 1))
}

for harness in claude codex opencode pi muse; do
  if ! command -v "$harness" >/dev/null 2>&1; then
    note "$harness: not installed, skipped"
    continue
  fi
  if ! sandbox_root_of "$harness" >/dev/null 2>&1; then
    note "$harness: installed but ships no seatbelt profile, so it needs no grant"
    continue
  fi
  case "$harness" in
    claude) check_claude ;;
    *)
      note "$harness: sandbox-wrapped, but firstmate has no verified grant route for it; fm-spawn warns at spawn time instead of launching a silent worker"
      ;;
  esac
done

[ "$CHECKED" -gt 0 ] ||
  fail "FM_SANDBOX_GRANT_LIVE=1 verified no harness; refusing to pass vacuously"
pass "live sandbox status-grant guard verified $CHECKED harness(es)"
