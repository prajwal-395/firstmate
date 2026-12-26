#!/usr/bin/env bash
# Scan local task records for a restored Claude, Codex, OpenCode, Grok, Gemini,
# Muse, or Rovo session missing its configured permission posture or running
# outside its worktree, and a restored Claude pane whose resume failed.
# Usage: FM_HOME=<home> fm-posture-sweep.sh [--budget <seconds>]
# Prints completed repairs and actionable failures; clean and deferred workers
# stay silent. The startup bootstrap and watcher own its cadence.
#
# Without --budget every eligible worker is checked in one run. With
# --budget the run stops starting new checks once <seconds> have elapsed,
# always checks at least one worker, and resumes on the next run after the
# last worker it checked (recorded in state/.posture-sweep-cursor), wrapping
# around. A per-poll caller therefore spends a bounded time per poll however
# many workers are live, and every eligible worker is still checked within N
# budgeted runs for N eligible workers.
set -u

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
BUDGET=
case "${1:-}" in
  '') ;;
  --budget)
    BUDGET=${2:-}
    case "$BUDGET" in
      ''|*[!0-9]*|0) echo "error: --budget needs a positive whole number of seconds" >&2; exit 1 ;;
    esac
    [ "$#" -eq 2 ] || { echo "error: unexpected arguments after --budget <seconds>" >&2; exit 1; }
    ;;
  *) echo "usage: FM_HOME=<home> fm-posture-sweep.sh [--budget <seconds>]" >&2; exit 1 ;;
esac
if [ -z "${FM_HOME:-}" ] || [ ! -d "$FM_HOME" ]; then
  echo "error: FM_HOME must name a readable Firstmate home" >&2
  exit 1
fi
STATE=${FM_STATE_OVERRIDE:-$FM_HOME/state}
[ -d "$STATE" ] || exit 0
CURSOR="$STATE/.posture-sweep-cursor"

# shellcheck source=bin/fm-control-lib.sh
. "$SCRIPT_DIR/fm-control-lib.sh"
# shellcheck source=bin/fm-posture-lib.sh
. "$SCRIPT_DIR/fm-posture-lib.sh"
# shellcheck source=bin/fm-backend.sh
. "$SCRIPT_DIR/fm-backend.sh"

ids=()
for meta in "$STATE"/*.meta; do
  [ -f "$meta" ] || continue
  [ -z "$(fm_meta_get "$meta" remote_host)" ] || continue
  harness=$(fm_meta_get "$meta" harness)
  family=$(fm_control_harness_family "$harness") || continue
  fm_posture_harness_supported "$family" || continue
  id=$(basename "$meta" .meta)
  fm_backend_validate_task_endpoint "$meta" "$id" >/dev/null 2>&1 || continue
  ids+=("$id")
done
count=${#ids[@]}
[ "$count" -gt 0 ] || exit 0

# Rotation start: the worker after the cursor, or the first worker that sorts
# after a cursor whose worker has since gone, wrapping to the first worker.
start=0
if [ -n "$BUDGET" ] && [ -f "$CURSOR" ]; then
  last=$(cat "$CURSOR" 2>/dev/null || true)
  if [ -n "$last" ]; then
    i=0
    while [ "$i" -lt "$count" ]; do
      if [ "${ids[$i]}" = "$last" ]; then
        start=$(((i + 1) % count))
        break
      fi
      if [[ "${ids[$i]}" > "$last" ]]; then
        start=$i
        break
      fi
      i=$((i + 1))
    done
  fi
fi

failed=0
started=$SECONDS
n=0
while [ "$n" -lt "$count" ]; do
  id=${ids[$(((start + n) % count))]}
  output=$(FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" \
    "$SCRIPT_DIR/fm-control.sh" "$id" repair-posture 2>&1)
  case "$output" in
    posture-repaired\ *) printf '%s\n' "$output" ;;
    posture-clean\ *|posture-skipped\ *|posture-deferred\ *) ;;
    *)
      # A worker cleaned up mid-sweep has nothing left to repair.
      if [ ! -e "$STATE/$id.meta" ]; then
        printf 'posture-sweep: %s was cleaned up during the sweep: %s\n' "$id" "$output"
      else
        printf 'POSTURE_REPAIR_FAILED: %s: %s\n' "$id" "${output:-fm-control returned no result}"
        failed=1
      fi
      ;;
  esac
  n=$((n + 1))
  if [ -n "$BUDGET" ] && [ $((SECONDS - started)) -ge "$BUDGET" ]; then
    break
  fi
done
if [ -n "$BUDGET" ]; then
  if ! { printf '%s\n' "$id" > "$CURSOR.tmp.$$" && mv -f "$CURSOR.tmp.$$" "$CURSOR"; } 2>/dev/null; then
    rm -f "$CURSOR.tmp.$$" 2>/dev/null
    echo "posture-sweep: could not record the rotation cursor at $CURSOR"
  fi
fi
exit "$failed"
