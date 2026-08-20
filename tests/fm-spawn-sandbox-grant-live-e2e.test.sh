#!/usr/bin/env bash
# tests/fm-spawn-sandbox-grant-live-e2e.test.sh - the live seatbelt status-grant
# guard (live-harness-optin family; task fm-crew-status-eperm-b1).
#
# Whether a grant actually widens the macOS seatbelt, and what it costs the
# harness wrapper's own settings layer, are both vendor-rendered verdicts, so per
# .agents/skills/firstmate-coding-guidelines they must be proven against the REAL
# harness: a stub can only confirm the assumption written into the stub. This
# guard builds a scratch firstmate home outside the sandbox's default writable
# set and requires, for every INSTALLED sandbox-wrapped harness firstmate has a
# grant route for:
#   - baseline:  a write to <home>/state/<id>.status is REFUSED without a grant;
#   - granted:   the same write SUCCEEDS with fm-spawn's grant;
#   - narrow:    a write to <home>/data/ stays REFUSED under that same grant;
#   - placement: the grant reaches a real ADDITIONAL_DIR_N slot;
#   - settings:  the settings the agent CLI ends up with still carry the
#                wrapper's own layer, not just the grant.
#
# The write is performed by a Stop hook rather than by the model, so the verdict
# is the sandbox's, not the model's. A wrapped harness firstmate has no verified
# route for is reported explicitly and skipped. A run that verified nothing fails
# rather than passing vacuously.
#
# This guard cannot run from inside a sandbox-wrapped worker: applying a seatbelt
# inside one is refused ("sandbox_apply: Operation not permitted"), so the
# harness never starts. Run it directly from an unwrapped shell.
#
# Run explicitly with FM_SANDBOX_GRANT_LIVE=1. Each checked harness spends two
# short haiku turns. Refresh docs/verification/runtime-backends.md ("Sandbox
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
command -v jq >/dev/null 2>&1 ||
  fail "FM_SANDBOX_GRANT_LIVE=1 but jq is not installed, so the grant cannot carry the wrapper's settings layer"

# The scratch home must sit outside every default writable root, so it cannot
# live under TMPDIR (/var/folders), /tmp, ~/Library, or a ~/.dotdir - all of
# which the profile already grants. A plain directory in $HOME is the only
# placement that reproduces the real ~/firstmate case.
SCRATCH="$HOME/fm-sandbox-grant-live-$$"
case "$SCRATCH" in "$HOME"/.*) fail "scratch home must not be a dotdir" ;; esac
rm -rf "$SCRATCH"
mkdir -p "$SCRATCH/state" "$SCRATCH/data/sandbox-grants" "$SCRATCH/repo" ||
  fail "cannot create the scratch home at $SCRATCH"

# A real crewmate always runs in a git worktree, where the wrapper spends
# ADDITIONAL_DIR_0 on the git common dir and the grant lands in a later slot.
# Reproduce that shape rather than a plain directory, so the guard exercises the
# slot layout production actually uses.
(
  cd "$SCRATCH/repo" &&
  git init -q . &&
  git -c user.email=t@example.com -c user.name=t commit -q --allow-empty -m init &&
  git worktree add -q --detach "$SCRATCH/wt" >/dev/null 2>&1
) || fail "cannot build the scratch git worktree"
[ -d "$SCRATCH/wt" ] || fail "scratch worktree was not created"
mkdir -p "$SCRATCH/wt/.claude"

ID=sbxlive
STATUS_FILE="$SCRATCH/state/$ID.status"
LEAK_FILE="$SCRATCH/data/$ID.leak"
GRANT="$SCRATCH/data/sandbox-grants/$ID.json"
# Written inside the worktree, which every profile grants unconditionally, so it
# records that the hook ran at all. Without it, a turn that dies for an
# unrelated reason (auth, gateway, rate limit) is indistinguishable from a
# sandbox refusal and the guard blames the grant.
RAN_FILE="$SCRATCH/wt/.fm-live-guard-ran"

# The writes ride a Stop hook so the verdict comes from the sandbox rather than
# from whatever the model decides to do with a prompt.
write_hook_settings() {
  cat > "$SCRATCH/wt/.claude/settings.local.json" <<EOF
{"hooks":{"Stop":[{"hooks":[
  {"type":"command","command":"printf 'MARK\\n' >> $(printf '%q' "$RAN_FILE")"},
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

# Capture the command the wrapper composes, without running it.
capture_argv() {  # extra harness args...
  local shim log out
  shim=$(mktemp -d "${TMPDIR:-/tmp}/fm-sbxcap-live.XXXXXX") || return 1
  log="$shim/argv"
  # shellcheck disable=SC2016  # deliberate: these expand in the shim, not here
  printf '%s\n' '#!/bin/sh' 'printf "%s\n" "$*" > "$FM_SBX_CAPTURE_LOG"' 'exit 0' \
    > "$shim/sandbox-exec"
  chmod 0700 "$shim/sandbox-exec"
  ( cd "$SCRATCH/wt" && PATH="$shim:$PATH" FM_SBX_CAPTURE_LOG="$log" \
      claude --version "$@" >/dev/null 2>&1 ) || true
  out=$(cat "$log" 2>/dev/null) || true
  rm -rf "$shim"
  [ -n "$out" ] || return 1
  printf '%s\n' "$out"
}

# Build the grant exactly the way bin/fm-spawn.sh does: the wrapper's own
# injected settings layer with the state directory merged into it.
build_grant() {
  local argv rest wrapper
  argv=$(capture_argv) || return 1
  case "$argv" in *'--settings {'*) ;; *) return 1 ;; esac
  rest=${argv#*--settings }
  wrapper=$(printf '%s' "$rest" | awk '
    BEGIN { depth = 0 }
    {
      for (i = 1; i <= length($0); i++) {
        c = substr($0, i, 1)
        if (c == "{") depth++
        else if (c == "}") { depth--; if (depth == 0) { print substr($0, 1, i); exit } }
      }
    }')
  [ -n "$wrapper" ] || return 1
  printf '%s' "$wrapper" | jq -c --arg d "$SCRATCH/state" \
    '.permissions //= {} | .permissions.additionalDirectories =
       ((.permissions.additionalDirectories // []) + [$d])' > "$GRANT"
  [ -s "$GRANT" ]
}

wrote() { grep -q MARK "$1" 2>/dev/null; }

# One short turn, with or without the grant on the launch.
run_claude_turn() {  # extra harness args...
  : > "$STATUS_FILE"; : > "$LEAK_FILE"; rm -f "$RAN_FILE"
  write_hook_settings
  ( cd "$SCRATCH/wt" && claude -p 'reply with the single word ok' \
      --model haiku --dangerously-skip-permissions "$@" >/dev/null 2>&1 ) || true
  wrote "$RAN_FILE" ||
    fail "the harness turn did not run at all (no hook fired), so nothing here is a verdict about the sandbox; check auth, gateway and rate limits"
}

check_claude() {
  local version argv

  version=$(claude --version 2>&1 | tr '\n' ' ')

  run_claude_turn
  if wrote "$STATUS_FILE"; then
    fail "claude ($version): the seatbelt no longer denies an ungranted state write; re-derive the grant contract in bin/fm-spawn.sh before trusting it"
  fi
  pass "claude ($version): an ungranted state write is refused (the hazard is real)"

  build_grant ||
    fail "claude ($version): could not build the grant from the wrapper's own settings layer; bin/fm-spawn.sh's capture route is broken"

  run_claude_turn --settings "$GRANT"
  wrote "$STATUS_FILE" ||
    fail "claude ($version): the grant did NOT make $STATUS_FILE writable; fm-spawn's grant route is broken"
  pass "claude ($version): the grant makes the task's status file writable"

  if wrote "$LEAK_FILE"; then
    fail "claude ($version): the grant also opened $LEAK_FILE; it must scope to state/ only"
  fi
  pass "claude ($version): the grant stays scoped to state/ and leaves data/ refused"

  argv=$(capture_argv --settings "$GRANT") ||
    fail "claude ($version): could not capture the composed sandbox command"
  case " $argv " in
    *"ADDITIONAL_DIR_"*"=$SCRATCH/state "*|*"ADDITIONAL_DIR_"*"=/private$SCRATCH/state "*) ;;
    *) fail "claude ($version): the grant never reached an ADDITIONAL_DIR slot" ;;
  esac
  pass "claude ($version): the grant reaches a real seatbelt slot in the worktree shape"

  # The agent CLI takes the LAST --settings and replaces rather than merges, so
  # the file the grant rides in has to carry the wrapper's own layer too. This is
  # the failure that is invisible at spawn time.
  jq -e 'has("effortLevel")' "$GRANT" >/dev/null 2>&1 ||
    fail "claude ($version): the grant does not carry the wrapper's own settings layer, so a granted worker loses its effort level"
  jq -e --arg d "$SCRATCH/state" \
    '((.permissions.additionalDirectories // []) | index($d)) != null' "$GRANT" >/dev/null 2>&1 ||
    fail "claude ($version): the grant lost its own directory while merging the wrapper's layer"
  pass "claude ($version): the settings the CLI ends up with carry both the wrapper's layer and the grant"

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
