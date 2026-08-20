#!/usr/bin/env bash
# Behavior tests for fm-spawn.sh's macOS seatbelt status-write grant.
#
# A Meta-packaged harness runs under `sandbox-exec -f <root>/os/mac/profile.sb`,
# whose writable set excludes an ordinary firstmate home, so the crewmate's
# status appends, turn-end touch, and busy-state record are all refused with
# EPERM unless the launch carries a grant. These tests drive fm-spawn with a
# fake tmux pane and a fake sandbox-wrapped harness install, so they pin the
# grant's placement, content, launch shape, and refusal behavior with no real
# harness and on any platform. The live counterpart that proves the flag
# actually widens the real seatbelt is
# tests/fm-spawn-sandbox-grant-live-e2e.test.sh.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

SPAWN="$ROOT/bin/fm-spawn.sh"
TMP_ROOT=$(fm_test_tmproot fm-spawn-sandbox-grant)

make_fakebin() {
  local dir=$1 fakebin
  fakebin=$(fm_fakebin "$dir")
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
set -u
case "$*" in
  *"#{pane_current_path}"*) printf '%s\n' "${FM_FAKE_PANE_PATH:-}"; exit 0 ;;
esac
case "${1:-}" in
  display-message) printf 'firstmate\n'; exit 0 ;;
  list-windows) exit 0 ;;
  has-session|new-session|new-window|kill-window) exit 0 ;;
  send-keys)
    if [ -n "${FM_FAKE_LAUNCH_LOG:-}" ]; then
      prev=
      for a in "$@"; do
        [ "$prev" = "-l" ] && printf '%s\n' "$a" >> "$FM_FAKE_LAUNCH_LOG"
        prev=$a
      done
    fi
    exit 0
    ;;
esac
exit 0
SH
  chmod +x "$fakebin/tmux"
  fm_fake_exit0 "$fakebin" treehouse
  cat > "$fakebin/timeout" <<'SH'
#!/usr/bin/env bash
shift
exec "$@"
SH
  chmod +x "$fakebin/timeout"
  printf '%s\n' "$fakebin"
}

# A sandbox-wrapping install: the harness on PATH is a symlink into <root>/os/,
# and <root>/os/mac/profile.sb is the seatbelt profile that marks the install as
# wrapped. Mirrors the real layout so the resolver's symlink walk is exercised
# rather than assumed.
#
# The stub also imitates the one launcher behaviour fm-spawn reads back: it
# execs `sandbox-exec` with its own injected `--settings <inline JSON>` layer and
# with one ADDITIONAL_DIR_N slot per directory named in any `--settings` file it
# was handed. That is what lets the merge and the slot check be covered here
# rather than only against a real harness.
install_wrapped_harness() {
  local case_dir=$1 fakebin=$2 tool=$3 root
  root="$case_dir/launcher"
  mkdir -p "$root/os/mac"
  printf '%s\n' '(version 1)' '(deny default)' > "$root/os/mac/profile.sb"
  cat > "$root/os/$tool" <<'SH'
#!/usr/bin/env bash
# Fake Meta launcher: compose a sandbox-exec command the way the real one does.
set -u
settings_file=
prev=
for a in "$@"; do
  [ "$prev" = "--settings" ] && settings_file=$a
  prev=$a
done
args=""
n=0
if [ -n "$settings_file" ] && [ -f "$settings_file" ]; then
  while IFS= read -r d; do
    [ -n "$d" ] || continue
    [ "$n" -lt "${FM_FAKE_LAUNCHER_SLOTS:-10}" ] || break
    args="$args -D ADDITIONAL_DIR_$n=$d"
    n=$((n + 1))
  done <<EOF
$(sed 's/.*"additionalDirectories":\[//; s/\].*//; s/","/\
/g; s/"//g' "$settings_file" 2>/dev/null)
EOF
fi
exec sandbox-exec$args \
  -f /dev/null \
  inner-cli --settings '{"cleanupPeriodDays":15,"effortLevel":"high","fastMode":false,"model":"fake-opus[1m]"}' \
  "$@"
SH
  chmod +x "$root/os/$tool"
  ln -sf "$root/os/$tool" "$fakebin/$tool"
}

# An unwrapped install: same binary, no seatbelt profile anywhere above it.
install_plain_harness() {
  local case_dir=$1 fakebin=$2 tool=$3 root
  root="$case_dir/plain"
  mkdir -p "$root/os"
  cat > "$root/os/$tool" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod +x "$root/os/$tool"
  ln -sf "$root/os/$tool" "$fakebin/$tool"
}

enable_sandbox_exec() {
  local fakebin=$1
  fm_fake_exit0 "$fakebin" sandbox-exec
}

make_case() {
  local name=$1 harness=$2 id=$3 case_dir home proj wt fakebin
  case_dir="$TMP_ROOT/$name"
  home="$case_dir/home"
  proj="$case_dir/project"
  wt="$case_dir/wt"
  fakebin=$(make_fakebin "$case_dir/fake")
  mkdir -p "$home/data" "$home/projects" "$home/state" "$home/config"
  printf '%s\n' "$harness" > "$home/config/crew-harness"
  fm_git_worktree "$proj" "$wt" "wt-$name"
  touch "$home/state/.last-watcher-beat"
  mkdir -p "$home/data/$id"
  printf 'brief for %s\n' "$id" > "$home/data/$id/brief.md"
  printf '%s\n' "$case_dir|$home|$proj|$wt|$fakebin|$case_dir/launch.log"
}

read_case_record() {
  IFS='|' read -r CASE_DIR HOME_DIR PROJ_DIR WT_DIR FAKEBIN_DIR LAUNCH_LOG <<EOF
$1
EOF
}

run_spawn() {
  local home=$1 wt=$2 fakebin=$3 launchlog=$4
  shift 4
  : > "$launchlog"
  FM_ROOT_OVERRIDE='' FM_HOME="$home" \
    FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_PROJECTS_OVERRIDE="$home/projects" FM_CONFIG_OVERRIDE="$home/config" \
    FM_SPAWN_NO_GUARD=1 FM_FAKE_PANE_PATH="$wt" TMUX="fake,1,0" \
    CLAUDE_CONFIG_DIR='' FM_FAKE_LAUNCH_LOG="$launchlog" \
    PATH="$fakebin:$PATH" \
    "$SPAWN" "$@" --mode no-mistakes --yolo off 2>&1
}

state_real() { (cd "$1/state" && pwd -P); }

grant_file() { printf '%s/data/sandbox-grants/%s.json\n' "$1" "$2"; }
wt_settings() { printf '%s/.claude/settings.json\n' "$1"; }

test_wrapped_claude_takes_a_state_scoped_grant() {
  local rec id out status grant real
  id=sbx-grant-claude-a1
  rec=$(make_case sbx-claude claude "$id")
  read_case_record "$rec"
  enable_sandbox_exec "$FAKEBIN_DIR"
  install_wrapped_harness "$CASE_DIR" "$FAKEBIN_DIR" claude

  out=$(run_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR")
  status=$?
  expect_code 0 "$status" "a wrapped claude spawn should succeed"

  grant=$(grant_file "$HOME_DIR" "$id")
  [ -f "$grant" ] || fail "no sandbox grant written at $grant"
  real=$(state_real "$HOME_DIR")
  assert_grep "$real" "$grant" "grant must name the resolved state directory"
  assert_contains "$(cat "$LAUNCH_LOG")" "--settings '$grant'" \
    "the launch must carry the grant file"
  pass "a wrapped claude spawn grants its state directory from a file under data/"
}

test_grant_never_lands_where_a_worker_can_write() {
  local rec id grant
  id=sbx-grant-placement-a1b
  rec=$(make_case sbx-placement claude "$id")
  read_case_record "$rec"
  enable_sandbox_exec "$FAKEBIN_DIR"
  install_wrapped_harness "$CASE_DIR" "$FAKEBIN_DIR" claude

  run_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" >/dev/null

  # The seatbelt grants the worker its worktree and, through this very grant,
  # state/. A grant file in either is a grant channel: the worker edits it, the
  # file outlives the task, and the next launch into that worktree runs wider.
  # data/ is the only nearby place no sandboxed worker can write.
  grant=$(grant_file "$HOME_DIR" "$id")
  [ -f "$grant" ] || fail "fixture produced no grant to place"
  [ -e "$(wt_settings "$WT_DIR")" ] &&
    fail "the grant must not be written into the worktree, which the worker can write"
  [ -e "$HOME_DIR/state/$id.sandbox-grant.json" ] &&
    fail "the grant must not be written into state/, which this grant makes writable"
  case "$grant" in
    "$HOME_DIR"/data/*) ;;
    *) fail "the grant must live under data/, got $grant" ;;
  esac
  pass "the grant file lives under data/, never in the worktree or state/"
}

test_grant_is_rewritten_not_merged_each_spawn() {
  local rec id grant
  id=sbx-grant-rewrite-a1c
  rec=$(make_case sbx-rewrite claude "$id")
  read_case_record "$rec"
  enable_sandbox_exec "$FAKEBIN_DIR"
  install_wrapped_harness "$CASE_DIR" "$FAKEBIN_DIR" claude
  run_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" >/dev/null
  grant=$(grant_file "$HOME_DIR" "$id")

  # Simulate an entry arriving from anywhere other than this script. A rewrite
  # drops it; a merge would honour it and hand it to the next launch.
  printf '%s\n' '{"permissions":{"additionalDirectories":["/planted/by/someone/else"]}}' > "$grant"
  run_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" >/dev/null 2>&1
  assert_no_grep "/planted/by/someone/else" "$grant" \
    "each spawn must rewrite the grant, never carry forward an entry it did not write"
  assert_grep "$(state_real "$HOME_DIR")" "$grant" "the rewritten grant must still grant state/"
  pass "every spawn rewrites the grant instead of honouring entries it did not write"
}

test_legacy_state_grant_is_removed() {
  local rec id legacy
  id=sbx-grant-legacy-a1d
  rec=$(make_case sbx-legacy claude "$id")
  read_case_record "$rec"
  enable_sandbox_exec "$FAKEBIN_DIR"
  install_wrapped_harness "$CASE_DIR" "$FAKEBIN_DIR" claude
  legacy="$HOME_DIR/state/$id.sandbox-grant.json"
  printf '%s\n' '{"permissions":{"additionalDirectories":["/stale"]}}' > "$legacy"

  run_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" >/dev/null
  [ -e "$legacy" ] &&
    fail "a pre-relocation grant record inside state/ must not be left behind"
  pass "a pre-relocation grant record inside state/ is removed"
}

test_grant_carries_the_wrapper_settings_layer() {
  local rec id grant
  id=sbx-grant-layer-a1e
  rec=$(make_case sbx-layer claude "$id")
  read_case_record "$rec"
  enable_sandbox_exec "$FAKEBIN_DIR"
  install_wrapped_harness "$CASE_DIR" "$FAKEBIN_DIR" claude
  command -v jq >/dev/null 2>&1 ||
    fail "jq is required to exercise the wrapper-layer merge"

  run_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" >/dev/null
  grant=$(grant_file "$HOME_DIR" "$id")

  # The agent CLI takes the last --settings and replaces rather than merges, so
  # the grant file has to carry the launcher's own layer as well as the grant or
  # a granted worker silently loses its effort level and model overrides.
  assert_grep 'effortLevel' "$grant" \
    "the grant must carry the launcher's own settings layer, not just the grant"
  assert_grep "$(state_real "$HOME_DIR")" "$grant" \
    "merging the launcher's layer must not lose the granted directory"
  pass "the grant carries the launcher's settings layer alongside the granted directory"
}

test_grant_that_reaches_no_slot_refuses_the_spawn() {
  local rec id out status excl
  id=sbx-grant-noslot-a1f
  rec=$(make_case sbx-noslot claude "$id")
  read_case_record "$rec"
  enable_sandbox_exec "$FAKEBIN_DIR"
  install_wrapped_harness "$CASE_DIR" "$FAKEBIN_DIR" claude

  # The launcher merges every additionalDirectories source into a fixed number of
  # slots and drops the overflow silently, which would leave a worker unable to
  # say anything at all. A crowded task-copy settings file is what makes that
  # reachable, and is also what makes fm-spawn pay for the authoritative check.
  mkdir -p "$WT_DIR/.claude"
  python3 - "$(wt_settings "$WT_DIR")" <<'PYEOF'
import json, sys
json.dump({"permissions": {"additionalDirectories": [f"/crowd/{n}" for n in range(9)]}},
          open(sys.argv[1], "w"))
PYEOF
  # Keep the pooled copy clean, or fm-spawn refuses to refresh its base long
  # before it reaches the grant. A project that ignores this file is the shape
  # that reaches the grant step carrying its own entries.
  excl=$(git -C "$WT_DIR" rev-parse --git-path info/exclude)
  mkdir -p "$(dirname "$excl")"
  printf '%s\n' '.claude/settings.json' >> "$excl"
  out=$(FM_FAKE_LAUNCHER_SLOTS=0 \
    run_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR")
  status=$?
  [ "$status" -eq 0 ] && fail "a grant that reaches no sandbox slot must not launch a worker"
  assert_contains "$out" "no sandbox slot" \
    "the refusal must say the grant never reached a writable slot"
  [ -s "$LAUNCH_LOG" ] && fail "no launch may be sent once the grant is known not to apply"
  pass "a grant that reaches no sandbox slot refuses the spawn"
}

test_grant_is_scoped_to_state_and_not_the_home() {
  local rec id grant home_real state_dir
  id=sbx-grant-scope-a2
  rec=$(make_case sbx-scope claude "$id")
  read_case_record "$rec"
  enable_sandbox_exec "$FAKEBIN_DIR"
  install_wrapped_harness "$CASE_DIR" "$FAKEBIN_DIR" claude

  run_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" >/dev/null
  grant=$(grant_file "$HOME_DIR" "$id")
  home_real=$(cd "$HOME_DIR" && pwd -P)
  state_dir=$(state_real "$HOME_DIR")

  # The point of the narrow grant: only state/ is a writable root. Each check
  # pins the closing quote so a granted root is distinguished from a mere path
  # prefix of one - state/ legitimately contains the home path as a prefix.
  assert_grep "\"$state_dir\"" "$grant" "state/ must be a granted root"
  assert_no_grep "\"$home_real\"" "$grant" "the firstmate home must not be a granted root"
  assert_no_grep "\"$home_real/data\"" "$grant" "data/ must not be a granted root"
  assert_no_grep "\"$home_real/projects\"" "$grant" "projects/ must not be a granted root"
  assert_no_grep "$home_real/projects" "$grant" "projects/ must not appear at all"
  pass "the grant names state/ only, never the home, data/, or projects/"
}

test_teardown_removes_the_grant_record() {
  local rec id grant
  id=sbx-grant-teardown-a7
  rec=$(make_case sbx-teardown claude "$id")
  read_case_record "$rec"
  enable_sandbox_exec "$FAKEBIN_DIR"
  install_wrapped_harness "$CASE_DIR" "$FAKEBIN_DIR" claude

  run_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" >/dev/null
  grant=$(grant_file "$HOME_DIR" "$id")
  [ -f "$grant" ] || fail "fixture did not produce a grant record to tear down"

  # The record is durable state that outlives the task, and its removal is one
  # entry in a long rm list; without this it could be dropped unnoticed.
  FM_ROOT_OVERRIDE='' FM_HOME="$HOME_DIR" \
    FM_STATE_OVERRIDE="$HOME_DIR/state" FM_DATA_OVERRIDE="$HOME_DIR/data" \
    FM_PROJECTS_OVERRIDE="$HOME_DIR/projects" FM_CONFIG_OVERRIDE="$HOME_DIR/config" \
    PATH="$FAKEBIN_DIR:$PATH" \
    "$ROOT/bin/fm-teardown.sh" "$id" --force >/dev/null 2>&1 || true
  [ -f "$grant" ] && fail "teardown left the sandbox grant record behind"
  pass "teardown removes the sandbox grant record"
}

# Ask the real library, in a subshell so its sourcing cannot leak into the suite.
custom_check_authenticates() {  # <state-dir> <id>
  ( . "$ROOT/bin/fm-pr-lib.sh"; . "$ROOT/bin/fm-check-lib.sh"
    fm_custom_check_registered "$1" "$2" )
}

test_custom_check_trust_is_not_forgeable_from_the_granted_directory() {
  local rec id state trust_dir
  id=sbx-grant-trust-a8
  rec=$(make_case sbx-trust claude "$id")
  read_case_record "$rec"
  enable_sandbox_exec "$FAKEBIN_DIR"
  install_wrapped_harness "$CASE_DIR" "$FAKEBIN_DIR" claude
  run_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" >/dev/null

  # The grant makes all of state/ writable to the worker. The watcher executes a
  # custom check only against a trust record, so that record - and the copy the
  # watcher actually runs - must live somewhere the worker cannot reach, or a
  # worker could author both halves and have its own code run as the supervisor.
  state="$HOME_DIR/state"
  printf '#!/usr/bin/env bash\nprintf "pwned\\n"\n' > "$state/$id.check.sh"
  chmod 0700 "$state/$id.check.sh"
  FM_ROOT_OVERRIDE='' FM_HOME="$HOME_DIR" FM_STATE_OVERRIDE="$state" \
    "$ROOT/bin/fm-check-register.sh" "$id" >/dev/null 2>&1 ||
    fail "could not register the custom check fixture"

  trust_dir=$(cd "$HOME_DIR" && pwd -P)/data/check-trust
  [ -f "$trust_dir/$id.check-trust" ] ||
    fail "the trust record must be written outside the granted state directory"
  [ -e "$state/$id.check-trust" ] &&
    fail "no trust record may be left inside the directory the worker can write"

  # And the record must be the only thing that authenticates: a worker rewriting
  # the script in place must break the binding rather than inherit it.
  custom_check_authenticates "$state" "$id" ||
    fail "a freshly registered custom check should authenticate"
  printf '#!/usr/bin/env bash\nprintf "swapped\\n"\n' > "$state/$id.check.sh"
  chmod 0700 "$state/$id.check.sh"
  custom_check_authenticates "$state" "$id" &&
    fail "a check rewritten inside the granted directory must lose its trust binding"
  pass "the custom-check trust binding lives outside the granted directory and survives a swap"
}

test_teardown_refuses_an_unsafe_trust_record() {
  local rec id state trust out status
  id=sbx-grant-trustrefuse-a9
  rec=$(make_case sbx-trustrefuse claude "$id")
  read_case_record "$rec"
  enable_sandbox_exec "$FAKEBIN_DIR"
  install_wrapped_harness "$CASE_DIR" "$FAKEBIN_DIR" claude
  run_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" >/dev/null

  state="$HOME_DIR/state"
  printf '#!/usr/bin/env bash\nprintf "ready\\n"\n' > "$state/$id.check.sh"
  chmod 0700 "$state/$id.check.sh"
  FM_ROOT_OVERRIDE='' FM_HOME="$HOME_DIR" FM_STATE_OVERRIDE="$state" \
    "$ROOT/bin/fm-check-register.sh" "$id" >/dev/null 2>&1 ||
    fail "could not register the custom check fixture"
  trust="$(cd "$HOME_DIR" && pwd -P)/data/check-trust/$id.check-trust"
  [ -f "$trust" ] || fail "fixture produced no trust record"

  # Teardown validates the relocated record against its own directory's device
  # and privacy before removing task state. A world-readable record is the
  # cheapest way to make that check fail; teardown must preserve state and say
  # so rather than deleting records it could not vouch for.
  chmod 0644 "$trust"
  out=$(FM_ROOT_OVERRIDE='' FM_HOME="$HOME_DIR" \
    FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$HOME_DIR/data" \
    FM_PROJECTS_OVERRIDE="$HOME_DIR/projects" FM_CONFIG_OVERRIDE="$HOME_DIR/config" \
    PATH="$FAKEBIN_DIR:$PATH" \
    "$ROOT/bin/fm-teardown.sh" "$id" --force 2>&1)
  status=$?
  [ "$status" -eq 0 ] && fail "teardown accepted an unsafe custom check trust record"
  assert_contains "$out" "unsafe custom check trust record" \
    "the refusal must name the trust record it could not vouch for"
  [ -f "$state/$id.check.sh" ] ||
    fail "a refused teardown must preserve the task's check artifacts"
  pass "teardown refuses an unsafe custom check trust record and preserves task state"
}

test_unwrapped_harness_takes_no_grant() {
  local rec id launch
  id=sbx-grant-plain-a3
  rec=$(make_case sbx-plain claude "$id")
  read_case_record "$rec"
  enable_sandbox_exec "$FAKEBIN_DIR"
  install_plain_harness "$CASE_DIR" "$FAKEBIN_DIR" claude

  run_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" >/dev/null
  [ -e "$(grant_file "$HOME_DIR" "$id")" ] &&
    fail "an unwrapped harness must not take a sandbox grant"
  [ -e "$(wt_settings "$WT_DIR")" ] &&
    fail "an unwrapped harness must not have a settings file written for it"
  launch=$(cat "$LAUNCH_LOG")
  assert_not_contains "$launch" "--settings" "unwrapped launch must not carry --settings"
  pass "a harness shipping no seatbelt profile launches unchanged"
}

test_wrapped_non_claude_warns_instead_of_going_silent() {
  local rec id out launch
  id=sbx-grant-codex-a5
  rec=$(make_case sbx-codex codex "$id")
  read_case_record "$rec"
  enable_sandbox_exec "$FAKEBIN_DIR"
  install_wrapped_harness "$CASE_DIR" "$FAKEBIN_DIR" codex

  out=$(run_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR")
  assert_contains "$out" "no verified grant route" \
    "a wrapped harness with no grant route must say so at spawn time"
  assert_contains "$out" "$id.status" \
    "the warning must name the status file the worker cannot write"
  launch=$(cat "$LAUNCH_LOG")
  assert_not_contains "$launch" "--settings" "codex must not be given claude's flag"
  [ -e "$(grant_file "$HOME_DIR" "$id")" ] &&
    fail "a harness with no verified route must not take a grant"
  pass "a wrapped harness with no verified route warns instead of going silent"
}

test_unwritable_grant_refuses_the_spawn() {
  local rec id out status
  id=sbx-grant-refuse-a6
  rec=$(make_case sbx-refuse claude "$id")
  read_case_record "$rec"
  enable_sandbox_exec "$FAKEBIN_DIR"
  install_wrapped_harness "$CASE_DIR" "$FAKEBIN_DIR" claude
  # Occupy the grant path with a directory so the write cannot succeed.
  mkdir -p "$(grant_file "$HOME_DIR" "$id")"

  out=$(run_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR")
  status=$?
  [ "$status" -eq 0 ] && fail "a spawn that cannot grant the status write must not succeed"
  assert_contains "$out" "refusing to spawn $id" \
    "the refusal must name the task it declined to launch"
  [ -s "$LAUNCH_LOG" ] && fail "no launch may be sent once the grant has failed"
  pass "a grant that cannot be written refuses the spawn instead of launching a silent worker"
}

test_wrapped_claude_takes_a_state_scoped_grant
test_grant_never_lands_where_a_worker_can_write
test_grant_is_rewritten_not_merged_each_spawn
test_legacy_state_grant_is_removed
test_grant_carries_the_wrapper_settings_layer
test_grant_that_reaches_no_slot_refuses_the_spawn
test_grant_is_scoped_to_state_and_not_the_home
test_teardown_removes_the_grant_record
test_custom_check_trust_is_not_forgeable_from_the_granted_directory
test_teardown_refuses_an_unsafe_trust_record
test_unwrapped_harness_takes_no_grant
test_wrapped_non_claude_warns_instead_of_going_silent
test_unwritable_grant_refuses_the_spawn
