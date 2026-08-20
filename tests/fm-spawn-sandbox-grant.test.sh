#!/usr/bin/env bash
# Behavior tests for fm-spawn.sh's macOS seatbelt status-write grant.
#
# A Meta-packaged harness runs under `sandbox-exec -f <root>/os/mac/profile.sb`,
# whose writable set excludes an ordinary firstmate home, so the crewmate's
# status appends, turn-end touch, and busy-state record are all refused with
# EPERM unless the launch carries a grant. These tests drive fm-spawn with a
# fake tmux pane and a fake sandbox-wrapped harness install, so they pin the
# grant's presence, content, launch flag, and refusal behavior with no real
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

test_wrapped_claude_takes_a_state_scoped_grant() {
  local rec id out status grant launch real
  id=sbx-grant-claude-a1
  rec=$(make_case sbx-claude claude "$id")
  read_case_record "$rec"
  enable_sandbox_exec "$FAKEBIN_DIR"
  install_wrapped_harness "$CASE_DIR" "$FAKEBIN_DIR" claude

  out=$(run_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR")
  status=$?
  expect_code 0 "$status" "a wrapped claude spawn should succeed"

  grant="$HOME_DIR/state/$id.sandbox-grant.json"
  [ -f "$grant" ] || fail "no sandbox grant written at $grant"
  real=$(state_real "$HOME_DIR")
  assert_grep "\"additionalDirectories\":[\"$real\"]" "$grant" \
    "grant must name the resolved state directory"

  launch=$(cat "$LAUNCH_LOG")
  assert_contains "$launch" "--settings '$real/$id.sandbox-grant.json'" \
    "launch must carry the grant as --settings"
  pass "a wrapped claude launch carries a state-scoped sandbox grant"
}

test_grant_is_scoped_to_state_and_not_the_home() {
  local rec id grant home_real state_dir
  id=sbx-grant-scope-a2
  rec=$(make_case sbx-scope claude "$id")
  read_case_record "$rec"
  enable_sandbox_exec "$FAKEBIN_DIR"
  install_wrapped_harness "$CASE_DIR" "$FAKEBIN_DIR" claude

  run_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" >/dev/null
  grant="$HOME_DIR/state/$id.sandbox-grant.json"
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
  launch=$(cat "$LAUNCH_LOG")
  case "$launch" in *--settings*) fail "unwrapped launch must not carry --settings" ;; esac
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
  case "$launch" in *--settings*) fail "codex must not be given claude's flag" ;; esac
  pass "a wrapped harness with no verified route warns instead of going silent"
}

test_unwritable_grant_refuses_the_spawn() {
  local rec id out status
  id=sbx-grant-refuse-a6
  rec=$(make_case sbx-refuse claude "$id")
  read_case_record "$rec"
  enable_sandbox_exec "$FAKEBIN_DIR"
  install_wrapped_harness "$CASE_DIR" "$FAKEBIN_DIR" claude
  # Occupy the grant path with a directory so the grant write cannot succeed.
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
test_grant_is_scoped_to_state_and_not_the_home
test_unwrapped_harness_takes_no_grant
test_wrapped_non_claude_warns_instead_of_going_silent
test_unwritable_grant_refuses_the_spawn
