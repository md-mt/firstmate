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

# A sandbox-wrapping install: the harness on PATH is a symlink into
# <root>/os/, and <root>/os/mac/profile.sb is the seatbelt profile that marks
# the install as wrapped. Mirrors the real layout so the resolver's symlink
# walk is exercised rather than assumed.
install_wrapped_harness() {
  local case_dir=$1 fakebin=$2 tool=$3 root
  root="$case_dir/launcher"
  mkdir -p "$root/os/mac"
  printf '%s\n' '(version 1)' '(deny default)' > "$root/os/mac/profile.sb"
  cat > "$root/os/$tool" <<'SH'
#!/usr/bin/env bash
exit 0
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

wt_settings() { printf '%s/.claude/settings.json\n' "$1"; }

# fm-spawn refreshes a pooled worktree from its base before launching and
# refuses a dirty one, so a settings file only reaches the grant step if it is
# either git-ignored or committed in that base. These two helpers build exactly
# those shapes; anything else would be testing a state a real spawn cannot be in.
seed_ignored_settings() {  # <worktree> <json>
  local wt=$1 json=$2 excl
  mkdir -p "$wt/.claude"
  printf '%s\n' "$json" > "$(wt_settings "$wt")"
  excl=$(git -C "$wt" rev-parse --git-path info/exclude)
  mkdir -p "$(dirname "$excl")"
  printf '%s\n' '.claude/settings.json' >> "$excl"
}

seed_tracked_settings() {  # <repo> <worktree> <json>
  local repo=$1 wt=$2 json=$3 base
  base=$(git -C "$repo" symbolic-ref --short HEAD)
  mkdir -p "$repo/.claude"
  printf '%s\n' "$json" > "$repo/.claude/settings.json"
  git -C "$repo" add .claude/settings.json >/dev/null 2>&1
  git -C "$repo" -c user.email=t@example.com -c user.name=t \
    commit -q -m "track claude settings" >/dev/null 2>&1
  # The base refresh resets the pooled worktree to origin, so the commit has to
  # be there too or it is discarded before the grant step ever sees the file.
  git -C "$repo" push -q origin "$base" >/dev/null 2>&1
  git -C "$wt" merge --ff-only -q "$base" >/dev/null 2>&1
}

test_wrapped_claude_takes_a_state_scoped_grant() {
  local rec id out status settings launch real
  id=sbx-grant-claude-a1
  rec=$(make_case sbx-claude claude "$id")
  read_case_record "$rec"
  enable_sandbox_exec "$FAKEBIN_DIR"
  install_wrapped_harness "$CASE_DIR" "$FAKEBIN_DIR" claude

  out=$(run_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR")
  status=$?
  expect_code 0 "$status" "a wrapped claude spawn should succeed"

  settings=$(wt_settings "$WT_DIR")
  [ -f "$settings" ] || fail "no sandbox grant written at $settings"
  real=$(state_real "$HOME_DIR")
  assert_grep "\"additionalDirectories\":[\"$real\"]" "$settings" \
    "grant must name the resolved state directory"
  assert_grep "\"additionalDirectories\":[\"$real\"]" \
    "$HOME_DIR/state/$id.sandbox-grant.json" "the grant record must name the same directory"
  pass "a wrapped claude spawn grants its state directory through the worktree settings file"
}

test_grant_never_rides_the_launch_command() {
  local rec id launch
  id=sbx-grant-launch-a1b
  rec=$(make_case sbx-launch claude "$id")
  read_case_record "$rec"
  enable_sandbox_exec "$FAKEBIN_DIR"
  install_wrapped_harness "$CASE_DIR" "$FAKEBIN_DIR" claude

  run_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" >/dev/null
  launch=$(cat "$LAUNCH_LOG")
  # The wrapper forwards a --settings argument to the agent CLI, where a second
  # occurrence replaces the first outright and silently drops the wrapper's own
  # effort level and model overrides. The grant must not be that second one.
  assert_not_contains "$launch" "--settings" \
    "the grant must not ride the launch command, which would displace the wrapper settings layer"
  pass "the grant never rides the launch command"
}

test_existing_untracked_settings_are_preserved() {
  local rec id settings real
  id=sbx-grant-merge-a1c
  rec=$(make_case sbx-merge claude "$id")
  read_case_record "$rec"
  enable_sandbox_exec "$FAKEBIN_DIR"
  install_wrapped_harness "$CASE_DIR" "$FAKEBIN_DIR" claude
  command -v jq >/dev/null 2>&1 || { pass "merge case skipped: jq absent"; return 0; }
  seed_ignored_settings "$WT_DIR" \
    '{"permissions":{"additionalDirectories":["/already/here"]},"cleanupPeriodDays":9}'

  run_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" >/dev/null
  settings=$(wt_settings "$WT_DIR")
  real=$(state_real "$HOME_DIR")
  assert_grep "/already/here" "$settings" "an existing granted directory must survive the merge"
  assert_grep "cleanupPeriodDays" "$settings" "unrelated settings keys must survive the merge"
  assert_grep "$real" "$settings" "the state directory must be added by the merge"
  pass "an existing untracked settings file keeps its own entries and keys"
}

test_tracked_settings_fall_back_loudly_and_stay_unmodified() {
  local rec id out launch settings before after
  id=sbx-grant-tracked-a1d
  rec=$(make_case sbx-tracked claude "$id")
  read_case_record "$rec"
  enable_sandbox_exec "$FAKEBIN_DIR"
  install_wrapped_harness "$CASE_DIR" "$FAKEBIN_DIR" claude
  seed_tracked_settings "$PROJ_DIR" "$WT_DIR" '{"hooks":{}}'
  settings=$(wt_settings "$WT_DIR")
  git -C "$WT_DIR" ls-files --error-unmatch .claude/settings.json >/dev/null 2>&1 ||
    fail "fixture did not track .claude/settings.json"
  before=$(cat "$settings")

  out=$(run_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR")
  after=$(cat "$settings")
  [ "$before" = "$after" ] || fail "a tracked settings file must never be modified"
  [ -z "$(git -C "$WT_DIR" status --porcelain .claude/settings.json)" ] ||
    fail "a tracked settings file must not be left dirty in the task copy"
  assert_contains "$out" "tracks .claude/settings.json" \
    "the fallback must name why it could not use the settings file"
  assert_contains "$out" "effort level" \
    "the fallback must name the wrapper settings layer it costs"
  launch=$(cat "$LAUNCH_LOG")
  assert_contains "$launch" "--settings" "the fallback must still deliver the grant"
  pass "a tracked settings file is left alone and the fallback says what it costs"
}

test_tracked_settings_carrying_the_grant_need_no_fallback() {
  local rec id out launch settings real
  id=sbx-grant-tracked-ok-a1e
  rec=$(make_case sbx-tracked-ok claude "$id")
  read_case_record "$rec"
  enable_sandbox_exec "$FAKEBIN_DIR"
  install_wrapped_harness "$CASE_DIR" "$FAKEBIN_DIR" claude
  command -v jq >/dev/null 2>&1 || { pass "tracked-grant case skipped: jq absent"; return 0; }
  real=$(state_real "$HOME_DIR")
  seed_tracked_settings "$PROJ_DIR" "$WT_DIR" \
    "$(printf '{"permissions":{"additionalDirectories":["%s"]}}' "$real")"
  git -C "$WT_DIR" ls-files --error-unmatch .claude/settings.json >/dev/null 2>&1 ||
    fail "fixture did not track .claude/settings.json"

  out=$(run_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR")
  launch=$(cat "$LAUNCH_LOG")
  assert_not_contains "$launch" "--settings" \
    "a tracked file already carrying the grant needs no command-line fallback"
  assert_not_contains "$out" "tracks .claude/settings.json" \
    "no fallback warning belongs on a tracked file that already grants the directory"
  pass "a tracked settings file that already carries the grant is used as is"
}

test_grant_is_scoped_to_state_and_not_the_home() {
  local rec id grant home_real state_dir
  id=sbx-grant-scope-a2
  rec=$(make_case sbx-scope claude "$id")
  read_case_record "$rec"
  enable_sandbox_exec "$FAKEBIN_DIR"
  install_wrapped_harness "$CASE_DIR" "$FAKEBIN_DIR" claude

  run_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" >/dev/null
  grant=$(wt_settings "$WT_DIR")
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
  grant="$HOME_DIR/state/$id.sandbox-grant.json"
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

test_unwrapped_harness_takes_no_grant() {
  local rec id launch
  id=sbx-grant-plain-a3
  rec=$(make_case sbx-plain claude "$id")
  read_case_record "$rec"
  enable_sandbox_exec "$FAKEBIN_DIR"
  install_plain_harness "$CASE_DIR" "$FAKEBIN_DIR" claude

  run_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" >/dev/null
  [ -f "$HOME_DIR/state/$id.sandbox-grant.json" ] &&
    fail "an unwrapped harness must not take a sandbox grant"
  [ -f "$(wt_settings "$WT_DIR")" ] &&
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
  [ -f "$(wt_settings "$WT_DIR")" ] &&
    fail "a harness with no verified route must not have a settings file written for it"
  pass "a wrapped harness with no verified route warns instead of going silent"
}

test_unwritable_grant_refuses_the_spawn() {
  local rec id out status
  id=sbx-grant-refuse-a6
  rec=$(make_case sbx-refuse claude "$id")
  read_case_record "$rec"
  enable_sandbox_exec "$FAKEBIN_DIR"
  install_wrapped_harness "$CASE_DIR" "$FAKEBIN_DIR" claude
  # Occupy the grant record path with a directory so the write cannot succeed.
  mkdir -p "$HOME_DIR/state/$id.sandbox-grant.json"

  out=$(run_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR")
  status=$?
  [ "$status" -eq 0 ] && fail "a spawn that cannot grant the status write must not succeed"
  assert_contains "$out" "refusing to spawn $id" \
    "the refusal must name the task it declined to launch"
  [ -s "$LAUNCH_LOG" ] && fail "no launch may be sent once the grant has failed"
  pass "a grant that cannot be written refuses the spawn instead of launching a silent worker"
}

test_wrapped_claude_takes_a_state_scoped_grant
test_grant_never_rides_the_launch_command
test_grant_is_scoped_to_state_and_not_the_home
test_teardown_removes_the_grant_record
test_existing_untracked_settings_are_preserved
test_tracked_settings_fall_back_loudly_and_stay_unmodified
test_tracked_settings_carrying_the_grant_need_no_fallback
test_custom_check_trust_is_not_forgeable_from_the_granted_directory
test_unwrapped_harness_takes_no_grant
test_wrapped_non_claude_warns_instead_of_going_silent
test_unwritable_grant_refuses_the_spawn
