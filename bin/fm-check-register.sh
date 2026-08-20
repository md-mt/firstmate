#!/usr/bin/env bash
# Bind an intentional custom watcher check to its current bytes.
# Usage: fm-check-register.sh <id>
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"

# shellcheck source=bin/fm-pr-lib.sh
. "$SCRIPT_DIR/fm-pr-lib.sh"
# shellcheck source=bin/fm-check-lib.sh
. "$SCRIPT_DIR/fm-check-lib.sh"

if [ "$#" -ne 1 ] || ! fm_pr_task_id_valid "$1"; then
  echo "error: invalid custom check registration" >&2
  exit 2
fi

ID=$1
CHECK="$STATE/$ID.check.sh"
[ -d "$STATE" ] && [ ! -L "$STATE" ] || { echo "error: state directory is unavailable" >&2; exit 1; }
# The trust record lives outside state/ because fm-spawn grants a sandbox-wrapped
# crewmate write access to state/ as a whole; bin/fm-check-lib.sh owns why.
TRUST_DIR=$(fm_custom_check_trust_dir "$STATE") || exit 1
umask 077
mkdir -p "$TRUST_DIR" || { echo "error: custom check trust directory is unavailable" >&2; exit 1; }
[ -d "$TRUST_DIR" ] && [ ! -L "$TRUST_DIR" ] \
  || { echo "error: custom check trust directory is unavailable" >&2; exit 1; }
TRUST="$TRUST_DIR/$ID.check-trust"
[ -f "$CHECK" ] && [ ! -L "$CHECK" ] || { echo "error: custom check is unavailable" >&2; exit 1; }
STATE_DEVICE=$(fm_pr_file_device "$STATE") || exit 1
TRUST_DEVICE=$(fm_pr_file_device "$TRUST_DIR") || exit 1
fm_pr_private_file_valid "$CHECK" 700 "$STATE_DEVICE" \
  || { echo "error: custom check is unavailable" >&2; exit 1; }
fm_pr_regular_destination_on_device_or_absent "$TRUST" "$TRUST_DEVICE" \
  || { echo "error: custom check trust path is unavailable" >&2; exit 1; }
HASH=$(fm_custom_check_sha256 "$CHECK") || { echo "error: custom check hash is unavailable" >&2; exit 1; }
TMP=$(mktemp "$TRUST_DIR/.fm-custom-check-trust.XXXXXX") || exit 1
trap '[ -z "$TMP" ] || rm -f -- "$TMP"' EXIT HUP INT TERM
printf '%s\n%s\n' fm-custom-check-v1 "$HASH" > "$TMP" || exit 1
chmod 0600 "$TMP" || exit 1
fm_pr_regular_destination_on_device_or_absent "$TRUST" "$TRUST_DEVICE" || exit 1
mv -f -- "$TMP" "$TRUST" || exit 1
TMP=
fm_custom_check_registered "$STATE" "$ID" || { rm -f -- "$TRUST"; exit 1; }
# Drop any pre-relocation record still sitting beside the script. It is never
# promoted to the live location on purpose: state/ is writable to a
# sandbox-wrapped worker, so a record found there is exactly what this binding
# exists to distrust. Registering afresh is the supported recovery, and this
# keeps the stale copy from outliving it.
rm -f -- "$STATE/$ID.check-trust"
printf 'registered: state/%s.check.sh\n' "$ID"
