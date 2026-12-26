#!/usr/bin/env bash
# A live watcher must not read as quiet while it is starting or partway through
# a slow pass, and a hung one must still read as quiet.
#
# Expensive by necessity (several seconds): both false alarms live in the real
# watcher's startup and poll loop, which only a running watcher exercises.
set -u

# shellcheck source=tests/wake-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/wake-helpers.sh"

TMP_ROOT=$(fm_test_tmproot fm-watch-beacon-progress)

beat_mtime() { stat -c %Y "$1" 2>/dev/null || stat -f %m "$1" 2>/dev/null; }
beat_age() {  # <state>
  local m
  m=$(beat_mtime "$1/.last-watcher-beat") || { echo 999999; return; }
  echo $(( $(date +%s) - m ))
}
reap() { kill "$1" 2>/dev/null || true; wait "$1" 2>/dev/null || true; }

# A fixture home with three crew windows whose pane capture logs the beacon
# mtime it saw, then takes a second, or never returns for FM_FAKE_HANG_WINDOW.
make_fleet() {  # <name>
  local dir id
  dir=$(make_case "$1")
  mv "$dir/fakebin/tmux" "$dir/fakebin/tmux.real"
  cat > "$dir/fakebin/tmux" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = capture-pane ]; then
  case " $* " in
    *"${FM_FAKE_HANG_WINDOW:-no-such-window} "*) echo hung >> "$FM_FAKE_CAPTURE_LOG"; exec sleep 60 ;;
  esac
  beat=$(stat -c %Y "$FM_STATE_OVERRIDE/.last-watcher-beat" 2>/dev/null \
    || stat -f %m "$FM_STATE_OVERRIDE/.last-watcher-beat" 2>/dev/null || echo none)
  echo "$beat" >> "$FM_FAKE_CAPTURE_LOG"
  sleep 1.1
fi
exec "${0%/*}/tmux.real" "$@"
SH
  chmod +x "$dir/fakebin/tmux"
  mkdir -p "$dir/home/config"
  for id in w1 w2 w3; do
    printf 'window=fmtest:fm-%s\n' "$id" > "$dir/state/$id.meta"
  done
  printf '%s\n' "$dir"
}

start_watcher() {  # <dir> [env assignment...]
  local dir=$1
  shift
  env PATH="$dir/fakebin:$PATH" FM_FAKE_TMUX_WINDOWS=$'fm-w1\nfm-w2\nfm-w3' \
    FM_FAKE_CAPTURE_LOG="$dir/captures.log" FM_HOME="$dir/home" \
    FM_STATE_OVERRIDE="$dir/state" FM_CONFIG_OVERRIDE="$dir/home/config" \
    FM_CREW_STATE_BIN="$dir/fakebin/fm-crew-state.sh" FM_POLL=1 FM_SIGNAL_GRACE=0 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$@" \
    "$ROOT/bin/fm-watch.sh" > "$dir/out" 2>&1 &
  WATCHER=$!
}

# Startup window: held right after the singleton claim, with the predecessor's
# long-dead beacon on disk. The claim must leave a fresh beacon, not none.
dir=$(make_fleet startup)
touch -t 200001010000 "$dir/state/.last-watcher-beat"
start_watcher "$dir" FM_TEST_WATCHER_PRE_IDENTITY_DELAY=4
wait_for_watcher_lock "$WATCHER" "$dir/state" || fail "watcher never claimed its lock: $(cat "$dir/out")"
sleep 1
age=$(beat_age "$dir/state")
alive=0
is_live_non_zombie "$WATCHER" && alive=1
reap "$WATCHER"
[ "$alive" = 1 ] || fail "watcher exited during its startup window: $(cat "$dir/out")"
[ "$age" -lt 4 ] || fail "a starting watcher had no fresh beacon (age ${age}s)"
pass "a starting watcher keeps a fresh beacon through its startup window"

# Slow pass: consecutive slow windows in one pass must each see a newer beacon.
dir=$(make_fleet slow)
start_watcher "$dir"
i=0
while [ "$i" -lt 600 ] && [ "$(wc -l 2>/dev/null < "$dir/captures.log" || echo 0)" -lt 3 ]; do
  is_live_non_zombie "$WATCHER" || break
  sleep 0.1
  i=$((i + 1))
done
reap "$WATCHER"
seen=$(head -3 "$dir/captures.log" 2>/dev/null)
[ "$(printf '%s\n' "$seen" | grep -cv none)" -eq 3 ] \
  || fail "slow pass did not reach all three windows: $seen $(cat "$dir/out")"
[ "$(printf '%s\n' "$seen" | sort -u | wc -l | tr -d ' ')" -eq 3 ] \
  || fail "the beacon did not advance as a slow pass made progress: $seen"
pass "a slow pass refreshes the beacon as each task is scanned"

# Hung step: nothing may keep the beacon fresh, so the parent still reports it.
dir=$(make_fleet hung)
start_watcher "$dir" FM_FAKE_HANG_WINDOW=fmtest:fm-w2
i=0
while [ "$i" -lt 600 ] && ! grep -q hung "$dir/captures.log" 2>/dev/null; do
  is_live_non_zombie "$WATCHER" || break
  sleep 0.1
  i=$((i + 1))
done
grep -q hung "$dir/captures.log" || { reap "$WATCHER"; fail "watcher never reached the hung capture: $(cat "$dir/out")"; }
sleep 4
age=$(beat_age "$dir/state")
verdict=$(FM_STATE_OVERRIDE="$dir/state" bash -c '
  . "$1/bin/fm-wake-lib.sh"
  fm_mate_watcher_health "$2/state" "$1/bin/fm-watch.sh" 3 "$2/home" "$1" persistent
  echo "$FM_MATE_WATCHER_DOWN"' _ "$ROOT" "$dir")
is_live_non_zombie "$WATCHER" || fail "the hung watcher exited: $(cat "$dir/out")"
# TERM lands once the hung foreground capture is reaped, so end the fixture's
# own sleep child first.
for child in $(pgrep -P "$WATCHER"); do
  for grandchild in $(pgrep -P "$child"); do kill "$grandchild" 2>/dev/null || true; done
  kill "$child" 2>/dev/null || true
done
reap "$WATCHER"
[ "$age" -ge 3 ] || fail "something kept a hung watcher's beacon fresh (age ${age}s)"
[ "$verdict" = true ] || fail "a hung watcher was not reported quiet (down=$verdict)"
pass "a hung watcher is still reported quiet"
