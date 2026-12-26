#!/usr/bin/env bash
# A slow worker permission-posture sweep must not hold one watcher poll, and so
# its liveness beacon, for the whole fleet: on a loaded host with ~20 Claude
# workers one unbounded sweep outlasted the 300-second beacon grace and raised
# false "watcher quiet" alerts. With a one-second budget and workers that each
# take a second to check, consecutive checks must land in different polls (a
# fresh beacon between them) while every worker is still checked.
#
# Expensive by necessity (several seconds): the defect lives in the real
# watcher's poll loop, which only a running watcher exercises.
set -u

# shellcheck source=tests/wake-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/wake-helpers.sh"

TMP_ROOT=$(fm_test_tmproot fm-watch-posture-sweep-budget)
dir=$(make_case budget)
code="$dir/code"
home="$dir/home"
state="$dir/state"
mkdir -p "$home/config" "$dir/proj"
cp -R "$ROOT/bin" "$code"

# A worker cleaned up mid-sweep must not come back as a repair failure, which
# the watcher turns into a wake.
cat > "$code/fm-control.sh" <<'SH'
#!/usr/bin/env bash
rm -f "$FM_STATE_OVERRIDE/$1.meta"
echo "error: no task $1"
exit 1
SH
chmod +x "$code/fm-control.sh"
printf 'harness=claude\nwindow=fmtest:fm-gone\nworktree=%s\nproject=%s\nendpoint_task_id=gone\n' \
  "$dir/wt-gone" "$dir/proj" > "$state/gone.meta"
out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$state" "$code/fm-posture-sweep.sh" 2>&1) \
  || fail "a vanished worker failed the sweep: $out"
assert_contains "$out" "gone was cleaned up during the sweep" "the sweep did not log the vanished worker"
assert_not_contains "$out" POSTURE_REPAIR_FAILED "a vanished worker was reported as a failed repair"
pass "a worker cleaned up during the sweep is logged, not reported as a failure"

# Stand-in for the per-worker repair: record which worker was checked and the
# beacon mtime at that moment, then take a second like a slow real check.
cat > "$code/fm-control.sh" <<'SH'
#!/usr/bin/env bash
beat=$(stat -c %Y "$FM_STATE_OVERRIDE/.last-watcher-beat" 2>/dev/null \
  || stat -f %m "$FM_STATE_OVERRIDE/.last-watcher-beat" 2>/dev/null || echo none)
printf '%s %s\n' "$1" "$beat" >> "$FM_STATE_OVERRIDE/../posture-calls.log"
sleep 1
printf 'posture-clean %s\n' "$1"
SH
chmod +x "$code/fm-control.sh"

windows=
for id in w1 w2; do
  printf 'harness=claude\nwindow=fmtest:fm-%s\nworktree=%s\nproject=%s\nendpoint_task_id=%s\n' \
    "$id" "$dir/wt-$id" "$dir/proj" "$id" > "$state/$id.meta"
  windows="${windows:+$windows
}fm-$id"
done

calls="$dir/posture-calls.log"
PATH="$dir/fakebin:$PATH" FM_FAKE_TMUX_WINDOWS="$windows" FM_HOME="$home" \
  FM_STATE_OVERRIDE="$state" FM_CONFIG_OVERRIDE="$home/config" \
  FM_CREW_STATE_BIN="$dir/fakebin/fm-crew-state.sh" FM_POSTURE_SWEEP_BUDGET=1 \
  FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
  "$code/fm-watch.sh" > "$dir/out" 2>&1 &
pid=$!
reap() { kill "$1" 2>/dev/null || true; wait "$1" 2>/dev/null || true; }

i=0
while [ "$i" -lt 1200 ] && [ "$(cat "$calls" 2>/dev/null | wc -l | tr -d ' ')" -lt 2 ]; do
  kill -0 "$pid" 2>/dev/null || { reap "$pid"; fail "watcher exited before checking both workers: $(cat "$dir/out")"; }
  sleep 0.1
  i=$((i + 1))
done
reap "$pid"

[ "$(wc -l < "$calls" | tr -d ' ')" -ge 2 ] \
  || fail "watcher did not check both workers in time: $(cat "$calls" 2>/dev/null)"
first=$(sed -n 1p "$calls")
second=$(sed -n 2p "$calls")
[ "${first%% *}" != "${second%% *}" ] \
  || fail "the rotation re-checked ${first%% *} before reaching the other worker: $(cat "$calls")"
[ "${first#* }" != none ] && [ "${first#* }" != "${second#* }" ] \
  || fail "both slow checks ran in one poll with no fresh beacon between them: $(cat "$calls")"

pass "a slow posture sweep is spread across polls and the beacon stays fresh between checks"
