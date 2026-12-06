#!/usr/bin/env bash
# fm-control.sh: the agent lifecycle CONTROL plane.
#
# These tests pin the control plane's observable behavior hermetically - a
# stubbed session provider, no real agent - through the executable interface
# firstmate actually calls:
#   1. Adapter contract: every verified harness gets its own verified exit
#      command and interrupt key, delivered as bytes to the endpoint.
#   2. Backend capability: a backend that cannot deliver the harness's
#      interrupt key, and a backend with no recovery-grade agent-state
#      classifier, both refuse instead of acting blind.
#   3. Exact-id scoping: a window label, an explicit endpoint, an unknown id,
#      and a record bound to another task are all refused.
#   4. Verb allowlist: no arbitrary text, no raw keys, no resume.
#   5. Lifecycle states: busy interrupts first, idle does not, already-stopped
#      is idempotent success, and an agent that does not stop fails closed.
#   6. The declared stop: a verified exit records that this endpoint is
#      agent-free BY DESIGN, with its reason, bound to the incarnation it
#      stopped - and a relaunch spends that record.
#   7. Marker non-regression: a control command to a kind=secondmate task
#      carries NO from-firstmate marker and opens no pending-reply expectation,
#      while fm-send's marking of the same task is untouched.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=/dev/null
. "$ROOT/bin/fm-control-lib.sh"
# shellcheck source=/dev/null
. "$ROOT/bin/fm-posture-lib.sh"
# shellcheck source=/dev/null
. "$ROOT/bin/fm-marker-lib.sh"

CONTROL="$ROOT/bin/fm-control.sh"
SEND="$ROOT/bin/fm-send.sh"
# fm_test_tmproot's own cleanup trap fires when its command substitution exits,
# so recreate the root before resolving it and clean it up from this file's trap.
TMP_ROOT=$(fm_test_tmproot fm-control)
mkdir -p "$TMP_ROOT"
TMP_ROOT=$(cd "$TMP_ROOT" && pwd)
trap 'rm -rf "$TMP_ROOT"' EXIT

VERIFIED_HARNESSES="claude codex opencode pi pi-signed grok kimi cursor muse omp devin commandcode cortex"

# The expectation table, written out independently of the implementation so a
# silent change to either side shows up here. The fourth field is the composer
# clear that must FOLLOW the interrupt key, empty for every adapter that leaves
# its composer empty on cancel.
verified_adapter_contract() {  # <harness> -> exit command, interrupt key, repeat, clear key
  case "$1" in
    claude) printf '/exit\tEscape\t1\t\n' ;;
    codex) printf '/quit\tEscape\t1\t\n' ;;
    opencode) printf '/exit\tEscape\t2\t\n' ;;
    pi) printf '/quit\tEscape\t1\t\n' ;;
    pi-signed) printf '/quit\tEscape\t1\t\n' ;;
    omp) printf '/quit\tEscape\t1\t\n' ;;
    devin) printf '/quit\tEscape\t2\t\n' ;;
    commandcode|cortex) printf '/quit\tEscape\t1\t\n' ;;
    grok) printf '/exit\tC-c\t1\t\n' ;;
    kimi) printf '/exit\tEscape\t1\t\n' ;;
    cursor) printf '/exit\tEscape\t1\t\n' ;;
    muse) printf '/exit\tEscape\t1\tC-u\n' ;;
    *) return 1 ;;
  esac
}

# --- fake session provider --------------------------------------------------
#
# A tmux stub whose whole model is four files under $FM_FAKE_DIR:
#   command  the pane's foreground process name, which IS the agent-state
#            classifier's input (bin/backends/tmux.sh).
#   cwd      the pane's current path.
#   literal  every `send-keys -l` payload, one per line - exactly what was
#            typed into the composer.
#   keys     every named key send, one per line.
#   pane     optional capture-pane override, for an adapter whose busy verdict
#            is read from the rendered tail.
#   key-times  every named key with its wall-clock send time.
#   devin    optional Devin screen model, which capture-pane renders as the
#            rows devin 3000.11.1 draws: `running`, `armed`, `cancelled`,
#            `idle`, `primed`, or `picker`. Escape moves running->armed (the
#            `esc again` hint), armed->cancelled, primed (an idle agent whose
#            last Escape was a moment ago) ->picker, and picker->idle unless
#            FM_FAKE_DEVIN_PICKER_STUCK is set. Real sleeps apply while it
#            exists, so key-times carry the true gap between presses.
# Two transitions make it a lifecycle model rather than a recorder: a literal
# that is the harness's exit command flips `command` to a shell (the agent
# stopped), and a literal carrying a launch brief flips it to the value in
# `becomes` (a new agent came up). FM_FAKE_NEVER_DIES suppresses the first, so
# a stubborn agent can be tested too.
make_tmux_stub() {  # <dir> -> echoes fakebin dir
  local dir=$1 fb="$1/fakebin"
  mkdir -p "$fb"
  cat > "$fb/tmux" <<'SH'
#!/usr/bin/env bash
set -u
D=$FM_FAKE_DIR
# The rows devin 3000.11.1 renders for each modelled screen (live capture).
devin_screen() {  # <running|armed|cancelled|idle|picker>
  # The idle placeholder is dark truecolor text, as Devin draws it.
  local composer=$'❭ \e[38;2;124;124;124mAsk Devin to build features, fix bugs, or work on your code\e[0m'
  case "$1" in
    running|armed)
      printf ' ○ Running command\n │ $ sleep 30\n'
      if [ "$1" = armed ]; then
        printf '⢀⣀ Running tools · 6s (esc again to interrupt)\n'
      else
        printf '⢀⡄ Running tools · 6s (esc twice to interrupt)\n'
      fi
      composer='❭ Guide Devin while it works'
      ;;
    cancelled) printf ' ✗ Canceled due to user interrupt\n ✱ Canceled. What should Devin do?\n' ;;
    idle) printf ' done\n' ;;
    picker)
      printf ' done\nRevert to step:\n────\n/ Type to search\n────\n❭ Step 1\n  Append the line...\n'
      printf 'type search · ↑↓ select · ↵ revert · esc cancel\n'
      return 0
      ;;
  esac
  printf '──── (bypass permissions on) ─\n%s\n────\nSWE-2 Medium\n' "$composer"
}
case "${1:-}" in
  send-keys)
    shift
    literal=0
    while [ $# -gt 0 ]; do
      case "$1" in
        -t) shift 2 ;;
        -l) literal=1; shift ;;
        *) break ;;
      esac
    done
    payload=${1:-}
    if [ "$literal" = 1 ]; then
      printf '%s\n' "$payload" >> "$D/literal"
      if [ -z "${FM_FAKE_NEVER_DIES:-}" ] \
         && { [ "$payload" = /exit ] || [ "$payload" = /quit ]; }; then
        printf 'zsh' > "$D/command"
        rm -f "$D/process-args"
      fi
      case "$payload" in
        *'Read the brief at '*) cat "$D/becomes" > "$D/command" ;;
        *'claude --resume '*)
          printf 'claude\n' > "$D/command"
          rm -f "$D/idle-shell"
          [ -z "${FM_POSTURE_TEST_ARGS_FILE:-}" ] || printf 'claude %s\n' "${payload#*'claude '}" > "$FM_POSTURE_TEST_ARGS_FILE"
          ;;
        *'codex resume '*)
          printf 'codex\n' > "$D/command"
          [ -z "${FM_POSTURE_TEST_ARGS_FILE:-}" ] || printf 'codex %s\n' "${payload#*'codex '}" > "$FM_POSTURE_TEST_ARGS_FILE"
          ;;
        *' opencode --session '*)
          printf 'opencode\n' > "$D/command"
          if [ -n "${FM_POSTURE_TEST_ARGS_FILE:-}" ]; then
            printf '101\topencode%s\n' "${payload#* opencode}" > "$FM_POSTURE_TEST_ARGS_FILE"
          fi
          [ -z "${FM_POSTURE_TEST_ENV_FILE:-}" ] \
            || printf '%s\n' '{"permission":{"*":"allow"}}' > "$FM_POSTURE_TEST_ENV_FILE"
          ;;
        *'grok --resume '*|*'gemini --resume '*|*muse*' --yolo '*|*rovo*' --restore '*)
          harness=${payload##* }
          case "$payload" in
            *' grok --resume '*) printf 'grok\n' > "$D/command"; harness=grok ;;
            *' gemini --resume '*)
              printf 'gemini\n' > "$D/command"
              printf 'node /tmp/bin/gemini -y\n' > "$D/process-args"
              harness=gemini
              ;;
            *muse*' --yolo '*) printf 'muse\n' > "$D/command"; harness=muse ;;
            *' --restore '*) printf 'rovo\n' > "$D/command"; harness=rovo ;;
          esac
          if [ -n "${FM_POSTURE_TEST_ARGS_FILE:-}" ]; then
            case "$harness" in
              muse) printf 'muse --yolo resume %s\n' "${payload##* }" > "$FM_POSTURE_TEST_ARGS_FILE" ;;
              rovo)
                session=$(printf '%s\n' "$payload" | sed -n 's/.* --restore \([^ ]*\).*/\1/p')
                printf 'rovo --restore %s --yolo\n' "$session" > "$FM_POSTURE_TEST_ARGS_FILE"
                ;;
              *) printf '%s\n' "${payload#* $harness }" | sed "s/^/$harness /" > "$FM_POSTURE_TEST_ARGS_FILE" ;;
            esac
          fi
          ;;
        'cd -- '*) cat "$D/expected-cwd" > "$D/cwd" ;;
      esac
    else
      printf '%s\n' "$payload" >> "$D/keys"
      printf '%s %s\n' "$(perl -MTime::HiRes=time -e 'printf "%.3f", time')" "$payload" >> "$D/key-times"
      if [ "$payload" = Escape ] && [ -f "$D/devin" ]; then
        case "$(cat "$D/devin")" in
          running) printf armed > "$D/devin" ;;
          armed) printf cancelled > "$D/devin" ;;
          primed) printf picker > "$D/devin" ;;
          picker) [ -n "${FM_FAKE_DEVIN_PICKER_STUCK:-}" ] || printf idle > "$D/devin" ;;
        esac
      fi
      if [ -n "${FM_FAKE_INTERRUPT_STOPS_AGENT:-}" ] \
         && { [ "$payload" = Escape ] || [ "$payload" = C-c ]; }; then
        printf 'zsh' > "$D/command"
      fi
      if [ -n "${FM_FAKE_SECOND_CTRL_C_STOPS_AGENT:-}" ] && [ "$payload" = C-c ]; then
        if [ -e "$D/first-ctrl-c" ]; then
          printf 'zsh' > "$D/command"
        else
          : > "$D/first-ctrl-c"
        fi
      fi
      if [ "$payload" = Escape ] && [ -n "${FM_FAKE_MUSE_LOG:-}" ]; then
        if [ -n "${FM_FAKE_MUSE_DISAPPEAR_BEFORE_ACK:-}" ]; then
          : > "$D/muse-ack-pending"
        else
          printf '%s\n' '{"schema_version":1,"payload_type":"runtime.session","payload":{"kind":"run","run_id":"run-1","event":{"kind":"terminal","terminal":"cancelled","reason":null}}}' >> "$FM_FAKE_MUSE_LOG"
        fi
      fi
    fi
    exit 0 ;;
  display-message)
    for a in "$@"; do
      case "$a" in
        *cursor_y*)
          # The cursor sits in the composer content itself, like a live
          # pane: resolve it from the same screen capture-pane would
          # return, so the row always names a content row.
          if [ -f "$D/after-enter" ] && [ -f "$D/keys" ] && grep -qx Enter "$D/keys" 2>/dev/null; then
            late=0
            [ ! -f "$D/after-enter-late" ] || late=$(cat "$D/after-enter-late")
            if [ "$late" -gt 0 ] 2>/dev/null; then
              if [ -f "$D/devin" ]; then
                devin_screen "$(cat "$D/devin")" | awk '/^❭ /{ print NR - 1; exit }'
              elif [ -f "$D/pane" ]; then
                awk '/^[│❯❭]/{ print NR - 1; exit }' "$D/pane"
              else
                printf '1\n'
              fi
            else
              awk '/^[│❯❭]/{ print NR - 1; exit }' "$D/after-enter"
            fi
          elif [ -f "$D/devin" ]; then
            # A modelled Devin screen parks the cursor on its composer row.
            devin_screen "$(cat "$D/devin")" | awk '/^❭ /{ print NR - 1; exit }'
          elif [ -f "$D/pane" ]; then
            awk '/^[│❯❭]/{ print NR - 1; exit }' "$D/pane"
          else
            printf '1\n'
          fi
          exit 0 ;;
        *pane_tty*) printf '/dev/ttys999\n'; exit 0 ;;
        *pane_pid*) printf '100\n'; exit 0 ;;
        *pane_current_command*) cat "$D/command"; printf '\n'; exit 0 ;;
        *pane_current_path*) cat "$D/cwd"; printf '\n'; exit 0 ;;
      esac
    done
    printf 'fakepane\n'; exit 0 ;;
  capture-pane)
    if [ -f "$D/after-enter" ] && [ -f "$D/keys" ] && grep -qx Enter "$D/keys"; then
      # after-enter-late holds how many captures after Enter still show the
      # ordinary pane, for a screen that renders after the submit has read it.
      late=0
      [ ! -f "$D/after-enter-late" ] || late=$(cat "$D/after-enter-late")
      if [ "$late" -gt 0 ]; then
        printf '%s' "$((late - 1))" > "$D/after-enter-late"
      else
        cat "$D/after-enter"
        exit 0
      fi
    fi
    if [ -f "$D/devin" ]; then devin_screen "$(cat "$D/devin")"; elif [ -f "$D/pane" ]; then cat "$D/pane"; else printf '╭────╮\n│    │\n╰────╯\n'; fi
    exit 0 ;;
  list-windows)
    if [ -f "$D/windows" ]; then cat "$D/windows"; fi
    exit 0 ;;
esac
exit 0
SH
  chmod +x "$fb/tmux"
  cat > "$fb/ps" <<'SH'
#!/usr/bin/env bash
set -u
if [ "${FM_POSTURE_TEST_PROCESS_GROUPS:-}" = 1 ]; then
  case " $* " in
    *' -p 100 -o pgid='*) printf '100\n'; exit 0 ;;
    *' -p 101 -o etime='*) printf '00:00:30\n'; exit 0 ;;
    *' -p 101 -o args='*)
      if [ -r "$FM_FAKE_DIR/process-args" ]; then
        cat "$FM_FAKE_DIR/process-args"
        printf '\n'
        exit 0
      fi
      ;;
    *' -p 100 -o etime='*) printf '01:00\n'; exit 0 ;;
    *' -p 100 -o stat='*) printf 'Ss\n'; exit 0 ;;
    *' -p 100 -o comm='*) printf -- '-zsh\n'; exit 0 ;;
    *' -t ttys999 -o pid=,pgid=,tpgid=,comm='*)
      # idle-shell models a restored pane holding nothing but its idle shell.
      if [ -f "$FM_FAKE_DIR/idle-shell" ]; then printf '100 100 100 -zsh\n'; exit 0; fi
      printf '100 100 101 zsh\n101 101 101 %s\n' "$(cat "$FM_FAKE_DIR/command")"
      if [ -f "$FM_FAKE_DIR/background-pgid" ]; then printf '102 102 101 bash\n'; fi
      exit 0 ;;
    *' -t ttys999 -o state=,pid=,comm='*) exit 0 ;;
  esac
fi
exec /bin/ps "$@"
SH
  chmod +x "$fb/ps"
  cat > "$fb/sleep" <<'SH'
#!/usr/bin/env bash
if [ -f "$FM_FAKE_DIR/devin" ]; then exec /bin/sleep "$@"; fi
if [ -n "${FM_FAKE_MUSE_DISAPPEAR_BEFORE_ACK:-}" ] \
   && [ -e "$FM_FAKE_DIR/muse-ack-pending" ]; then
  rm -f "$FM_FAKE_DIR/muse-ack-pending"
  printf 'zsh' > "$FM_FAKE_DIR/command"
  printf '%s\n' '{"schema_version":1,"payload_type":"runtime.session","payload":{"kind":"run","run_id":"run-1","event":{"kind":"terminal","terminal":"cancelled","reason":null}}}' >> "$FM_FAKE_MUSE_LOG"
fi
exit 0
SH
  chmod +x "$fb/sleep"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$fb/muse"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$fb/rovo"
  chmod +x "$fb/muse" "$fb/rovo"
  printf '%s\n' "$fb"
}

# new_case <name> -> echoes a case dir holding home/, fake/, and fakebin.
new_case() {
  local dir="$TMP_ROOT/$1-$RANDOM"
  mkdir -p "$dir/home/state" "$dir/home/data" "$dir/fake"
  : > "$dir/fake/literal"
  : > "$dir/fake/keys"
  printf 'zsh' > "$dir/fake/command"
  printf 'claude' > "$dir/fake/becomes"
  make_tmux_stub "$dir" >/dev/null
  printf '%s\n' "$dir"
}

# add_task <case-dir> <id> <harness> [kind] [backend] [window]
# Builds the task's worktree (a real git worktree so the relaunch checkpoint
# has something to account for), its brief, and its state/<id>.meta.
add_task() {
  local dir=$1 id=$2 harness=$3 kind=${4:-ship} backend=${5:-tmux}
  local window=${6:-fmses:fm-$id}
  local home="$dir/home" proj="$dir/proj-$id" wt="$dir/wt-$id"
  fm_git_worktree "$proj" "$wt" "task-$id"
  mkdir -p "$home/data/$id"
  printf '# brief for %s\n' "$id" > "$home/data/$id/brief.md"
  {
    echo "window=$window"
    echo "endpoint_task_id=$id"
    echo "worktree=$wt"
    echo "project=$proj"
    echo "harness=$harness"
    echo "kind=$kind"
    echo "mode=no-mistakes"
    echo "yolo=off"
    echo "model=default"
    echo "effort=default"
    [ "$backend" = tmux ] || echo "backend=$backend"
  } > "$home/state/$id.meta"
  printf '%s\n' "fm-$id" > "$dir/fake/windows"
  printf '%s' "$wt" > "$dir/fake/cwd"
  printf '%s' "$wt" > "$dir/fake/expected-cwd"
}

# run_control <case-dir> <args...>: run fm-control against the case's home with
# the stubbed provider on PATH. Echoes combined output; returns its exit code.
# The caller's CLAUDE_CONFIG_DIR is cleared so a Claude resume command does not
# depend on the shell running the suite; FM_TEST_CALLER_CLAUDE_CONFIG_DIR sets
# one deliberately.
run_control() {
  local dir=$1; shift
  local -a caller_claude=(-u CLAUDE_CONFIG_DIR)
  [ -z "${FM_TEST_CALLER_CLAUDE_CONFIG_DIR:-}" ] \
    || caller_claude=("CLAUDE_CONFIG_DIR=$FM_TEST_CALLER_CLAUDE_CONFIG_DIR")
  env "${caller_claude[@]}" PATH="$dir/fakebin:$PATH" FM_HOME="$dir/home" FM_FAKE_DIR="$dir/fake" \
    FM_CONTROL_POLL=0.01 FM_CONTROL_SETTLE_WAIT=0.05 \
    FM_CONTROL_EXIT_WAIT=0.05 FM_CONTROL_LAUNCH_WAIT=0.05 \
    FM_FAKE_MUSE_LOG="${FM_FAKE_MUSE_LOG:-}" \
    FM_FAKE_MUSE_DISAPPEAR_BEFORE_ACK="${FM_FAKE_MUSE_DISAPPEAR_BEFORE_ACK:-}" \
    FM_FAKE_INTERRUPT_STOPS_AGENT="${FM_FAKE_INTERRUPT_STOPS_AGENT:-}" \
    FM_FAKE_SECOND_CTRL_C_STOPS_AGENT="${FM_FAKE_SECOND_CTRL_C_STOPS_AGENT:-}" \
    FM_FAKE_DEVIN_PICKER_STUCK="${FM_FAKE_DEVIN_PICKER_STUCK:-}" \
    FM_POSTURE_TEST_ARGS_FILE="${FM_POSTURE_TEST_ARGS_FILE:-}" \
    FM_POSTURE_TEST_ENV_FILE="${FM_POSTURE_TEST_ENV_FILE:-}" \
    FM_POSTURE_TEST_PROCESS_GROUPS="${FM_POSTURE_TEST_PROCESS_GROUPS:-}" \
    "$CONTROL" "$@" 2>&1
}

alive_as() {  # <case-dir> <command-name>
  printf '%s' "$2" > "$1/fake/command"
  case "$2" in
    gemini) printf 'node /tmp/bin/gemini -y\n' > "$1/fake/process-args" ;;
  esac
}

literals() {  # <case-dir>
  cat "$1/fake/literal"
}

# Every named key EXCEPT Enter, which is submission mechanics shared with every
# text send rather than a control-plane key.
keys_sent() {  # <case-dir>
  grep -v '^Enter$' "$1/fake/keys" || true
}

# --- 1. adapter contract across every verified harness -----------------------

test_exit_types_each_harness_verified_command() {
  local dir out rc harness expected key repeat clear
  for harness in $VERIFIED_HARNESSES; do
    dir=$(new_case "exit-$harness")
    add_task "$dir" t1 "$harness"
    case "$harness" in
      cursor) alive_as "$dir" cursor-agent ;;
      commandcode) alive_as "$dir" command-code ;;
      *) alive_as "$dir" "$harness" ;;
    esac
    out=$(run_control "$dir" t1 exit); rc=$?
    expect_code 0 "$rc" "exit on $harness should succeed"$'\n'"$out"
    IFS=$'\t' read -r expected key repeat clear <<< "$(verified_adapter_contract "$harness")"
    [ "$(literals "$dir")" = "$expected" ] \
      || fail "exit on $harness should type exactly '$expected', got: $(literals "$dir")"
    assert_contains "$out" "stopped t1 harness=$harness" "exit should report the stop for $harness"
  done
  pass "fm-control exit: every verified harness gets its own verified exit command"
}

# OpenCode's composer exit key changed between major lines: 1.x exits on the
# typed /exit, 2.x on a raw Ctrl-C. Spawn records the detected major in meta;
# fm-control must send the key the recorded version's TUI understands. The
# default adapter contract above (no opencode_version) already proves the
# version-agnostic /exit fallback; this locks both recorded branches.
test_opencode_exit_matches_recorded_major() {
  local dir out rc
  # 1.x: the recorded major keeps the typed /exit command.
  dir=$(new_case exit-opencode1)
  add_task "$dir" t1 opencode
  printf 'opencode_version=1.18.32\n' >> "$dir/home/state/t1.meta"
  alive_as "$dir" opencode
  out=$(run_control "$dir" t1 exit); rc=$?
  expect_code 0 "$rc" "exit on a recorded OpenCode 1.x task should succeed"$'\n'"$out"
  [ "$(literals "$dir")" = /exit ] \
    || fail "OpenCode 1.x exit must type /exit, got: $(literals "$dir")"
  [ -z "$(keys_sent "$dir")" ] \
    || fail "OpenCode 1.x exit must send no control key, got: $(keys_sent "$dir")"
  assert_contains "$out" "stopped t1 harness=opencode" "OpenCode 1.x exit should report the stop"

  # 2.x: the recorded major clears the composer with Ctrl-U, then exits on a
  # raw Ctrl-C, and types nothing. An agent that stops on that Ctrl-C gets no
  # second one.
  dir=$(new_case exit-opencode2)
  add_task "$dir" t1 opencode
  printf 'opencode_version=2.0.21\n' >> "$dir/home/state/t1.meta"
  alive_as "$dir" opencode
  out=$(FM_FAKE_INTERRUPT_STOPS_AGENT=1 run_control "$dir" t1 exit); rc=$?
  expect_code 0 "$rc" "exit on a recorded OpenCode 2.x task should succeed"$'\n'"$out"
  [ "$(keys_sent "$dir" | paste -sd' ' -)" = "C-u C-c" ] \
    || fail "OpenCode 2.x exit must send Ctrl-U then one Ctrl-C, got keys: $(keys_sent "$dir")"
  [ -z "$(literals "$dir")" ] \
    || fail "OpenCode 2.x exit must type no composer text, got: $(literals "$dir")"
  assert_contains "$out" "stopped t1 harness=opencode" "OpenCode 2.x exit should report the stop"
  pass "fm-control exit: a recorded OpenCode major picks /exit (1.x) or Ctrl-U then Ctrl-C (2.x)"
}

# An OpenCode 2 TUI whose first Ctrl-C only clears leftover composer text stays
# alive; exit sends exactly one more Ctrl-C and then confirms the stop.
test_opencode2_exit_retries_ctrl_c_once() {
  local dir out rc
  dir=$(new_case exit-opencode2-retry)
  add_task "$dir" t1 opencode
  printf 'opencode_version=2.0.22\n' >> "$dir/home/state/t1.meta"
  alive_as "$dir" opencode
  out=$(FM_FAKE_SECOND_CTRL_C_STOPS_AGENT=1 run_control "$dir" t1 exit); rc=$?
  expect_code 0 "$rc" "exit on an OpenCode 2.x task needing a second Ctrl-C should succeed"$'\n'"$out"
  [ "$(keys_sent "$dir" | paste -sd' ' -)" = "C-u C-c C-c" ] \
    || fail "OpenCode 2.x exit must retry Ctrl-C once while the agent lives, got keys: $(keys_sent "$dir")"
  assert_contains "$out" "stopped t1 harness=opencode" "OpenCode 2.x exit should report the stop after the retry"

  dir=$(new_case exit-opencode2-stuck)
  add_task "$dir" t1 opencode
  printf 'opencode_version=2.0.22\n' >> "$dir/home/state/t1.meta"
  alive_as "$dir" opencode
  out=$(run_control "$dir" t1 exit); rc=$?
  [ "$rc" -ne 0 ] || fail "exit on an OpenCode 2.x agent that never stops must fail"$'\n'"$out"
  [ "$(keys_sent "$dir" | paste -sd' ' -)" = "C-u C-c C-c" ] \
    || fail "OpenCode 2.x exit must retry Ctrl-C only once, got keys: $(keys_sent "$dir")"
  assert_contains "$out" "exit=unconfirmed" "a still-alive OpenCode 2.x agent must report an unconfirmed exit"
  pass "fm-control exit: OpenCode 2.x retries Ctrl-C exactly once while the agent is still alive"
}

test_interrupt_sends_each_harness_verified_key() {
  local dir out rc harness expected key repeat clear got want
  for harness in $VERIFIED_HARNESSES; do
    dir=$(new_case "int-$harness")
    add_task "$dir" t1 "$harness"
    # Devin sends its second press only onto a running turn.
    [ "$harness" != devin ] || printf running > "$dir/fake/devin"
    case "$harness" in
      cursor) alive_as "$dir" cursor-agent ;;
      commandcode) alive_as "$dir" command-code ;;
      *) alive_as "$dir" "$harness" ;;
    esac
    out=$(run_control "$dir" t1 interrupt); rc=$?
    expect_code 0 "$rc" "interrupt on $harness should succeed"$'\n'"$out"
    IFS=$'\t' read -r expected key repeat clear <<< "$(verified_adapter_contract "$harness")"
    want=$(for _ in $(seq 1 "$repeat"); do printf '%s\n' "$key"; done)
    [ -z "$clear" ] || want="$want"$'\n'"$clear"
    got=$(keys_sent "$dir")
    [ "$got" = "$want" ] \
      || fail "interrupt on $harness should send $repeat x $key${clear:+ then $clear}, got: $got"
    [ -z "$(literals "$dir")" ] \
      || fail "interrupt on $harness must type no text, got: $(literals "$dir")"
  done
  pass "fm-control interrupt: every verified harness gets its own verified key and repeat count"
}

devin_as() {  # <case-dir> <screen>
  alive_as "$1" devin
  printf '%s' "$2" > "$1/fake/devin"
}

# Seconds between the first two named keys sent.
first_key_gap() {  # <case-dir>
  awk 'NR == 1 { a = $1 } NR == 2 { printf "%.3f", $1 - a; exit }' "$1/fake/key-times"
}

test_devin_interrupt_invalidates_busy() {
  local dir out gap
  dir=$(new_case devin-busy)
  add_task "$dir" t1 devin
  devin_as "$dir" running
  "$ROOT/bin/fm-busy-event.sh" arm "$dir/home/state" t1 >/dev/null
  out=$(run_control "$dir" t1 interrupt) || fail "Devin interrupt failed: $out"
  assert_contains "$out" 'cancel=unconfirmed' 'Devin cancellation must not claim semantic confirmation'
  assert_grep 'state=unknown source=fm-interrupt' "$dir/home/state/t1.busy-state" 'cancelled Devin turn stayed busy'
  [ "$(cat "$dir/fake/devin")" = cancelled ] || fail "the second press should have cancelled the armed turn"
  gap=$(first_key_gap "$dir")
  awk -v g="$gap" 'BEGIN{exit !(g >= 0.5)}' \
    || fail "Devin's second Escape came ${gap}s after the first; under 0.5s a turn ending between them pairs into the revert picker"
  pass "fm-control Devin interrupt: second press only after the armed hint, then busy invalidated without fabricating idle"
}

# The revert-picker hazard: on an idle Devin a fast double Escape opens the
# /revert picker, where Enter reverts file changes. A turn that ended just
# before the interrupt must get exactly one Escape and keep its busy record.
test_devin_idle_interrupt_sends_one_press() {
  local dir out before
  dir=$(new_case devin-idle)
  add_task "$dir" t1 devin
  devin_as "$dir" idle
  "$ROOT/bin/fm-busy-event.sh" arm "$dir/home/state" t1 >/dev/null
  before=$(cat "$dir/home/state/t1.busy-state")
  out=$(run_control "$dir" t1 interrupt) || fail "an idle Devin interrupt should still deliver: $out"
  [ "$(keys_sent "$dir")" = Escape ] \
    || fail "an idle Devin must receive exactly one Escape, never the pair that opens its revert picker, got: $(keys_sent "$dir")"
  assert_contains "$out" 'cancel=not-running' 'an unarmed Devin interrupt must say no running turn was cancelled'
  [ "$(cat "$dir/home/state/t1.busy-state")" = "$before" ] \
    || fail "an interrupt that cancelled nothing must not rewrite Devin's busy record"
  [ "$(cat "$dir/fake/devin")" = idle ] || fail "the idle Devin screen changed: $(cat "$dir/fake/devin")"
  pass "fm-control Devin interrupt: an idle agent gets one Escape and reports not-running"
}

test_devin_exit_after_turn_ended_types_quit_once() {
  local dir out rc
  dir=$(new_case devin-exit-race)
  add_task "$dir" t1 devin
  devin_as "$dir" idle
  "$ROOT/bin/fm-busy-event.sh" arm "$dir/home/state" t1 >/dev/null
  out=$(run_control "$dir" t1 exit); rc=$?
  expect_code 0 "$rc" "exiting a Devin whose turn already ended should succeed"$'\n'"$out"
  [ "$(keys_sent "$dir")" = Escape ] \
    || fail "exit on a Devin whose turn already ended must send one Escape, got: $(keys_sent "$dir")"
  [ "$(literals "$dir")" = /quit ] || fail "exit should type /quit once, got: $(literals "$dir")"
  pass "fm-control Devin exit: a busy record whose turn already ended never opens the revert picker"
}

test_devin_interrupt_dismisses_revert_picker() {
  local dir out
  dir=$(new_case devin-picker)
  add_task "$dir" t1 devin
  devin_as "$dir" primed
  out=$(run_control "$dir" t1 interrupt) || fail "a Devin interrupt that opened the picker should close it: $out"
  assert_contains "$out" 'cancel=not-running revert-picker=dismissed' 'the dismissed picker should be reported'
  [ "$(cat "$dir/fake/devin")" = idle ] || fail "the revert picker was left open: $(cat "$dir/fake/devin")"
  [ -z "$(literals "$dir")" ] || fail "nothing may be typed into the revert picker, got: $(literals "$dir")"
  ! grep -qx Enter "$dir/fake/keys" || fail "Enter reverts in the picker and must never be sent"
  pass "fm-control Devin interrupt: a revert picker a press opened is closed with Escape, never Enter"
}

test_devin_stuck_picker_refuses_and_exit_types_nothing() {
  local dir out rc
  dir=$(new_case devin-stuck)
  add_task "$dir" t1 devin
  devin_as "$dir" primed
  out=$(FM_FAKE_DEVIN_PICKER_STUCK=1 run_control "$dir" t1 interrupt); rc=$?
  expect_code 1 "$rc" "a revert picker that will not close must fail the interrupt"$'\n'"$out"
  assert_contains "$out" 'never Enter' 'the refusal should warn against Enter'
  dir=$(new_case devin-exit-picker)
  add_task "$dir" t1 devin
  devin_as "$dir" picker
  out=$(FM_FAKE_DEVIN_PICKER_STUCK=1 run_control "$dir" t1 exit); rc=$?
  expect_code 1 "$rc" "exit must refuse while the revert picker is open"$'\n'"$out"
  [ -z "$(literals "$dir")" ] || fail "exit typed into the revert picker: $(literals "$dir")"
  ! grep -qx Enter "$dir/fake/keys" || fail "exit pressed Enter in the revert picker"
  pass "fm-control Devin: an open revert picker refuses every typed command"
}

# A recorded harness can carry a raw launch command's basename, so the tables
# are reached through one prefix rule rather than an exact string match.
test_harness_family_resolution() {
  local pair recorded want got
  for pair in claude:claude claude-latest:claude codex:codex codex-cli:codex \
      opencode:opencode grok:grok grok-2:grok kimi:kimi cursor:cursor \
      cursor-agent:cursor muse:muse muse-bin-0.1.0:muse pi:pi \
      pi-signed:pi-signed omp:omp devin:devin; do
    recorded=${pair%%:*}
    want=${pair#*:}
    got=$(fm_control_harness_family "$recorded") \
      || fail "'$recorded' should resolve to the $want adapter"
    [ "$got" = "$want" ] || fail "'$recorded' should resolve to $want, got '$got'"
  done
  fm_control_harness_family someagent \
    && fail "an unrecognized launch command must not be guessed into an adapter family"
  fm_control_harness_family '' \
    && fail "an empty harness must not resolve to an adapter family"
  # The signed adapter is a distinct launch profile, not a pi variant.
  [ "$(fm_control_harness_family pi-signed)" != "$(fm_control_harness_family pi)" ] \
    || fail "pi-signed must not collapse into pi"
  # omp is exact: an omp* prefix would claim unrelated commands such as ompd.
  fm_control_harness_family ompd \
    && fail "ompd must not be guessed into the omp adapter"
  fm_control_harness_family comp \
    && fail "comp must not be guessed into the omp adapter"
  pass "fm-control-lib: a recorded harness resolves to its verified adapter without guessing"
}

test_prefixed_recorded_harness_reaches_each_control_verb() {
  local dir out rc
  dir=$(new_case prefixed-interrupt)
  add_task "$dir" t1 grok-2
  alive_as "$dir" grok-2
  out=$(run_control "$dir" t1 interrupt); rc=$?
  expect_code 0 "$rc" "interrupt should resolve a prefixed recorded harness"$'\n'"$out"
  [ "$(keys_sent "$dir")" = C-c ] \
    || fail "a grok-prefixed task should receive grok's interrupt key"
  assert_contains "$out" "harness=grok" \
    "interrupt should report the verified adapter that supplied its mechanics"

  dir=$(new_case prefixed-exit)
  add_task "$dir" t1 grok-2
  alive_as "$dir" grok-2
  out=$(run_control "$dir" t1 exit); rc=$?
  expect_code 0 "$rc" "exit should resolve a prefixed recorded harness"$'\n'"$out"
  [ "$(literals "$dir")" = /exit ] \
    || fail "a grok-prefixed task should receive grok's exit command"
  assert_contains "$out" "stopped t1 harness=grok" \
    "exit should report the verified adapter that supplied its mechanics"
  pass "fm-control: prefixed recorded harnesses reach interrupt and exit mechanics"
}

test_opencode_interrupts_twice_and_others_once() {
  # The one adapter that differs, asserted through the delivered keys rather
  # than the table, so a regression in either shows up here.
  local dir
  dir=$(new_case int-double)
  add_task "$dir" t1 opencode
  alive_as "$dir" opencode
  run_control "$dir" t1 interrupt >/dev/null
  [ "$(keys_sent "$dir" | wc -l | tr -d ' ')" = 2 ] \
    || fail "opencode should receive a double Escape"
  dir=$(new_case int-single)
  add_task "$dir" t1 claude
  alive_as "$dir" claude
  run_control "$dir" t1 interrupt >/dev/null
  [ "$(keys_sent "$dir" | wc -l | tr -d ' ')" = 1 ] \
    || fail "claude should receive a single Escape"
  pass "fm-control interrupt: opencode needs a double Escape, claude a single one"
}

test_unverified_harness_is_refused() {
  local dir out rc
  dir=$(new_case unverified)
  add_task "$dir" t1 someagent
  alive_as "$dir" someagent
  out=$(run_control "$dir" t1 exit); rc=$?
  expect_code 1 "$rc" "an unverified harness should refuse"
  assert_contains "$out" "no verified control mechanics" "refusal should name the missing verification"
  [ -z "$(literals "$dir")" ] || fail "an unverified harness must receive no bytes"
  pass "fm-control: a harness with no verified control mechanics is refused, not guessed at"
}

# --- 2. backend capability matrix -------------------------------------------

test_backend_key_capability_matrix() {
  local backend key
  for backend in tmux herdr zellij cmux paseo rex tern; do
    # C-u is the composer clear muse's interrupt needs; every session provider
    # but Orca normalizes it (bin/backends/*.sh).
    for key in Escape Enter C-c C-u; do
      fm_control_backend_supports_key "$backend" "$key" \
        || fail "$backend should be able to deliver $key"
    done
  done
  fm_control_backend_supports_key orca Escape \
    && fail "orca's terminal API has no Escape and must not claim it"
  fm_control_backend_supports_key orca C-u \
    && fail "orca's terminal API has no composer clear and must not claim one"
  fm_control_backend_supports_key orca C-c || fail "orca should deliver C-c"
  fm_control_backend_supports_key orca Enter || fail "orca should deliver Enter"
  pass "fm-control-lib: the backend key matrix matches each adapter's real send-key surface"
}

# A verified adapter is not automatically verified for every task kind, and the
# check has to sit on the pre-stop side of a relaunch: muse has no primary
# supervision protocol, so bin/fm-spawn.sh refuses it for a secondmate, and
# discovering that only after the running agent was stopped would strand the
# secondmate with no agent at all.
test_harness_kind_capability() {
  local harness
  for harness in $VERIFIED_HARNESSES; do
    fm_control_harness_supports_kind "$harness" ship \
      || fail "$harness should be able to run a ship task"
    fm_control_harness_supports_kind "$harness" scout \
      || fail "$harness should be able to run a scout task"
  done
  fm_control_harness_supports_kind muse secondmate \
    && fail "muse has no primary supervision protocol and must not claim a secondmate"
  fm_control_harness_supports_kind commandcode secondmate \
    && fail "commandcode has no primary supervision protocol and must not claim a secondmate"
  for harness in claude codex opencode pi pi-signed grok kimi omp; do
    fm_control_harness_supports_kind "$harness" secondmate \
      || fail "$harness should be able to run a secondmate"
  done
  fm_control_harness_supports_kind someagent ship \
    && fail "an unverified harness must not claim any kind"
  pass "fm-control-lib: adapter capability is per task kind, not per adapter alone"
}

test_orca_refuses_an_escape_harness_interrupt() {
  local dir out rc
  dir=$(new_case orca-escape)
  add_task "$dir" t1 claude ship orca "term-1"
  # Orca records its endpoint as terminal=, which endpoint validation requires.
  {
    cat "$dir/home/state/t1.meta"
    echo "terminal=term-1"
    echo "orca_worktree_id=wt-1::/orca/wt-1"
  } > "$dir/home/state/t1.meta.new"
  sed 's|^window=.*|window=fm-t1|' "$dir/home/state/t1.meta.new" > "$dir/home/state/t1.meta"
  out=$(run_control "$dir" t1 interrupt); rc=$?
  expect_code 1 "$rc" "an Escape harness on orca should refuse"
  assert_contains "$out" "cannot deliver" "refusal should name the undeliverable key"
  pass "fm-control interrupt: a backend that cannot deliver the harness's key refuses instead of sending another"
}

test_unverified_state_backends_refuse_stop_verbs() {
  local dir out rc backend
  for backend in zellij cmux tern; do
    dir=$(new_case "nostate-$backend")
    case "$backend" in
      zellij)
        add_task "$dir" t1 claude ship zellij "sess:7"
        {
          echo "zellij_session=sess"
          echo "zellij_tab_id=1"
          echo "zellij_pane_id=7"
        } >> "$dir/home/state/t1.meta"
        ;;
      cmux)
        add_task "$dir" t1 claude ship cmux "ws1:surface1"
        {
          echo "cmux_workspace_id=ws1"
          echo "cmux_surface_id=surface1"
        } >> "$dir/home/state/t1.meta"
        ;;
      tern)
        add_task "$dir" t1 claude ship tern "9007199254740993:9223372036854775807"
        {
          echo "tern_session_id=9007199254740993"
          echo "tern_tab_id=9007199254740995"
          echo "tern_block_id=9223372036854775807"
        } >> "$dir/home/state/t1.meta"
        ;;
    esac
    out=$(run_control "$dir" t1 exit); rc=$?
    expect_code 1 "$rc" "exit on $backend should refuse"$'\n'"$out"
    assert_contains "$out" "no recovery-grade agent-state classifier" \
      "the $backend refusal should name the missing stop proof"
    [ -z "$(literals "$dir")" ] || fail "$backend must receive no exit command"
    out=$(run_control "$dir" t1 relaunch --note x); rc=$?
    expect_code 1 "$rc" "relaunch on $backend should refuse"$'\n'"$out"
    assert_contains "$out" "no recovery-grade agent-state classifier" \
      "the $backend relaunch refusal should name the missing stop proof"
  done
  pass "fm-control: a backend that cannot prove an agent stopped refuses exit and relaunch"
}

# bin/fm-spawn.sh refuses a Command Code launch off tmux and herdr, but only
# after a relaunch has stopped the old agent, so fm-control must refuse a
# relaunch onto commandcode there while the running agent is untouched.
test_commandcode_relaunch_off_tmux_and_herdr_refuses_before_stopping() {
  local dir out rc backend meta_before
  for backend in zellij cmux orca tern; do
    dir=$(new_case "cc-relaunch-$backend")
    case "$backend" in
      zellij)
        add_task "$dir" t1 claude ship zellij "sess:7"
        printf 'zellij_session=sess\nzellij_tab_id=1\nzellij_pane_id=7\n' >> "$dir/home/state/t1.meta"
        ;;
      cmux)
        add_task "$dir" t1 claude ship cmux "ws1:surface1"
        printf 'cmux_workspace_id=ws1\ncmux_surface_id=surface1\n' >> "$dir/home/state/t1.meta"
        ;;
      tern)
        add_task "$dir" t1 claude ship tern "9007199254740993:9223372036854775807"
        printf 'tern_session_id=9007199254740993\ntern_tab_id=9007199254740995\ntern_block_id=9223372036854775807\n' >> "$dir/home/state/t1.meta"
        ;;
      orca)
        add_task "$dir" t1 claude ship orca "term-1"
        sed 's|^window=.*|window=fm-t1|' "$dir/home/state/t1.meta" > "$dir/home/state/t1.meta.new"
        printf 'terminal=term-1\norca_worktree_id=wt-1::/orca/wt-1\n' >> "$dir/home/state/t1.meta.new"
        mv "$dir/home/state/t1.meta.new" "$dir/home/state/t1.meta"
        ;;
    esac
    alive_as "$dir" claude
    meta_before=$(cat "$dir/home/state/t1.meta")
    out=$(run_control "$dir" t1 relaunch --harness commandcode --note x); rc=$?
    expect_code 1 "$rc" "a commandcode relaunch on $backend should refuse"$'\n'"$out"
    [ -z "$(literals "$dir")" ] && [ -z "$(keys_sent "$dir")" ] \
      || fail "a refused commandcode relaunch on $backend must send the running agent nothing"
    [ "$(cat "$dir/fake/command")" = claude ] \
      || fail "the running agent on $backend must still be running"
    [ "$(cat "$dir/home/state/t1.meta")" = "$meta_before" ] \
      || fail "a refused commandcode relaunch on $backend must leave the task record unchanged"
    [ ! -e "$dir/home/state/t1.control-relaunch" ] && [ ! -e "$dir/home/state/t1.control-relaunch.meta-prior" ] \
      || fail "a refused commandcode relaunch on $backend must open no relaunch transaction"
  done
  pass "fm-control relaunch: commandcode off tmux and herdr is refused before the running agent is stopped"
}

test_state_verified_backends_are_exactly_tmux_herdr_and_rex() {
  fm_control_backend_state_verified tmux || fail "tmux has a recovery-grade classifier"
  fm_control_backend_state_verified herdr || fail "herdr has a recovery-grade classifier"
  fm_control_backend_state_verified rex || fail "rex has a recovery-grade classifier"
  local backend
  for backend in zellij orca cmux paseo tern; do
    fm_control_backend_state_verified "$backend" \
      && fail "$backend has no recovery-grade classifier and must not claim one"
  done
  pass "fm-control-lib: stop-proving verbs are gated on the backends that really classify agent state"
}

# --- 3. exact-id scoping ----------------------------------------------------

test_window_label_is_refused_with_the_exact_id() {
  local dir out rc
  dir=$(new_case label)
  add_task "$dir" t1 claude
  alive_as "$dir" claude
  out=$(run_control "$dir" fm-t1 exit); rc=$?
  expect_code 1 "$rc" "a window label should refuse"
  assert_contains "$out" "pass the exact task id 't1'" "the refusal should name the exact id"
  [ -z "$(literals "$dir")" ] || fail "a refused target must receive no bytes"
  pass "fm-control: a legacy window label is refused and the exact task id is named"
}

test_explicit_endpoint_is_refused() {
  local dir out rc
  dir=$(new_case endpoint)
  add_task "$dir" t1 claude
  alive_as "$dir" claude
  out=$(run_control "$dir" "fmses:fm-t1" exit); rc=$?
  expect_code 1 "$rc" "an explicit endpoint should refuse"
  assert_contains "$out" "exact task id only" "the refusal should name the exact-id rule"
  [ -z "$(literals "$dir")" ] || fail "a refused target must receive no bytes"
  pass "fm-control: an explicit backend endpoint is never a control target"
}

test_unknown_task_is_refused() {
  local dir out rc
  dir=$(new_case unknown)
  add_task "$dir" t1 claude
  out=$(run_control "$dir" t2 exit); rc=$?
  expect_code 1 "$rc" "an unknown task should refuse"
  assert_contains "$out" "no task 't2'" "the refusal should name the missing task"
  pass "fm-control: an unrecorded task id is refused"
}

test_record_bound_to_another_task_is_refused() {
  local dir out rc
  dir=$(new_case foreign)
  add_task "$dir" t1 claude
  alive_as "$dir" claude
  sed 's/^endpoint_task_id=t1$/endpoint_task_id=other/' "$dir/home/state/t1.meta" \
    > "$dir/home/state/t1.meta.tmp"
  mv "$dir/home/state/t1.meta.tmp" "$dir/home/state/t1.meta"
  out=$(run_control "$dir" t1 exit); rc=$?
  expect_code 1 "$rc" "a record bound to another task should refuse"
  assert_contains "$out" "belongs to task other" "the refusal should name the conflicting binding"
  [ -z "$(literals "$dir")" ] || fail "a foreign record must receive no bytes"
  pass "fm-control: a record whose endpoint identity names another task is refused"
}

# A remotely placed secondmate's agent runs on another host, so none of the
# postconditions this plane verifies could be read for it here. Endpoint
# validation would refuse the record anyway - `window=remote:<id>` can never
# match a local backend's shape - but it would blame malformed metadata for a
# correctly configured route, so the placement is named instead. Every verb
# refuses, and none of them reaches a local endpoint.
test_remote_secondmate_is_refused_by_placement() {
  local dir out rc verb
  for verb in interrupt exit relaunch; do
    dir=$(new_case "remote-$verb")
    add_task "$dir" t1 claude secondmate
    alive_as "$dir" claude
    {
      grep -v '^window=' "$dir/home/state/t1.meta"
      echo "window=remote:t1"
      echo "home=$dir/wt-t1"
      echo "remote_host=example.invalid"
      echo "remote_root=/srv/fm"
      echo "remote_backend=herdr"
      echo "remote_target=fm:pane-1"
    } > "$dir/home/state/t1.meta.tmp"
    mv "$dir/home/state/t1.meta.tmp" "$dir/home/state/t1.meta"
    if [ "$verb" = relaunch ]; then
      out=$(run_control "$dir" t1 "$verb" --note "x"); rc=$?
    else
      out=$(run_control "$dir" t1 "$verb"); rc=$?
    fi
    expect_code 1 "$rc" "$verb on a remotely placed secondmate should refuse"
    assert_contains "$out" "remotely placed secondmate on example.invalid" \
      "the $verb refusal should name the remote placement, not blame the record"
    assert_not_contains "$out" "malformed" \
      "a correctly configured remote route must not be reported as malformed"
    [ -z "$(literals "$dir")" ] && [ -z "$(keys_sent "$dir")" ] \
      || fail "$verb on a remote secondmate must reach no local endpoint"
  done
  pass "fm-control: a remotely placed secondmate is refused by placement, not by a metadata complaint"
}

hold_lifecycle_lock() {  # <lock-path>
  local lifecycle_lock_path=$1
  . "$ROOT/bin/fm-wake-lib.sh"
  fm_lock_try_acquire "$lifecycle_lock_path" || return 1
  sleep 30
}

test_interrupt_and_exit_lock_before_task_state_resolution() {
  local case_dir out rc verb lifecycle_lock_path holder i
  for verb in interrupt exit; do
    case_dir=$(new_case "locked-$verb")
    add_task "$case_dir" t1 claude
    alive_as "$case_dir" claude
    lifecycle_lock_path="$case_dir/home/state/.control-t1.lock"
    hold_lifecycle_lock "$lifecycle_lock_path" &
    holder=$!
    i=0
    while [ ! -e "$lifecycle_lock_path" ] && [ "$i" -lt 100 ]; do
      sleep 0.1
      i=$((i + 1))
    done
    [ -e "$lifecycle_lock_path" ] || fail "could not stage the lifecycle lock for $verb"
    sed 's/^endpoint_task_id=t1$/endpoint_task_id=other/' "$case_dir/home/state/t1.meta" \
      > "$case_dir/home/state/t1.meta.tmp"
    mv "$case_dir/home/state/t1.meta.tmp" "$case_dir/home/state/t1.meta"
    out=$(run_control "$case_dir" t1 "$verb"); rc=$?
    kill "$holder" 2>/dev/null || true
    wait "$holder" 2>/dev/null || true
    expect_code 1 "$rc" "$verb should refuse a held lifecycle lock"
    assert_contains "$out" "another lifecycle action is already running" \
      "$verb should serialize before reading mutable task state"
    [ -z "$(literals "$case_dir")" ] || fail "contended $verb must type no command"
    [ -z "$(keys_sent "$case_dir")" ] || fail "contended $verb must send no control key"
  done
  pass "fm-control: interrupt and exit lock before task-state resolution"
}

# --- 4. verb allowlist ------------------------------------------------------

test_verb_allowlist_is_closed() {
  local dir out rc
  dir=$(new_case verbs)
  add_task "$dir" t1 claude
  alive_as "$dir" claude
  out=$(run_control "$dir" t1 restart); rc=$?
  expect_code 2 "$rc" "an unknown verb should be a usage error"
  assert_contains "$out" "is not a control verb" "the refusal should say so"
  assert_contains "$out" "interrupt" "the refusal should list the allowed verbs"
  out=$(run_control "$dir" t1 --key); rc=$?
  expect_code 2 "$rc" "a raw key is not a control verb"
  out=$(run_control "$dir" t1 clear); rc=$?
  expect_code 2 "$rc" "clear is not a control verb"
  out=$(run_control "$dir" t1 "please stop what you are doing"); rc=$?
  expect_code 2 "$rc" "arbitrary text is not a control verb"
  [ -z "$(literals "$dir")" ] || fail "a refused verb must send nothing"
  [ -z "$(keys_sent "$dir")" ] || fail "a refused verb must send no keys"
  pass "fm-control: the verb list is closed - no raw keys, arbitrary text, or clear verb"
}

test_relaunch_rejects_a_bad_workspace() {
  local dir out rc
  dir=$(new_case workspace-bad)
  add_task "$dir" t1 claude
  out=$(run_control "$dir" t1 relaunch --opencode-workspace 'bad/label' --note x); rc=$?
  expect_code 1 "$rc" "a malformed workspace label must be refused"
  assert_contains "$out" "--opencode-workspace must be a configured workspace label (got 'bad/label')" \
    "the refusal should name the malformed label"
  [ -z "$(literals "$dir")" ] || fail "a refused workspace label must send nothing"
  pass "fm-control: relaunch refuses a malformed workspace label before touching the agent"
}

test_workspace_flag_is_relaunch_only() {
  local dir out rc
  dir=$(new_case workspace-verb)
  add_task "$dir" t1 claude
  out=$(run_control "$dir" t1 interrupt --opencode-workspace secondary); rc=$?
  expect_code 1 "$rc" "a non-relaunch verb must not accept the workspace flag"
  assert_contains "$out" "apply to 'relaunch' only" \
    "the refusal should scope the flag to relaunch"
  pass "fm-control: --opencode-workspace applies to relaunch only"
}

test_resume_is_refused_with_its_reason() {
  local dir out rc
  dir=$(new_case resume)
  add_task "$dir" t1 claude
  out=$(run_control "$dir" t1 resume); rc=$?
  expect_code 2 "$rc" "resume should be refused"
  assert_contains "$out" "not deterministic across the verified adapters" \
    "the refusal should explain why resume is excluded"
  assert_contains "$out" "relaunch" "the refusal should point at the deterministic alternative"
  pass "fm-control: resume is refused with the determinism reason and the alternative"
}

test_claude_bare_resume_repair_keeps_the_same_session_and_task_record() {
  local dir out rc args_file meta_before expected settings
  dir=$(new_case claude-posture-repair)
  add_task "$dir" t1 claude
  alive_as "$dir" claude
  printf '❯\n' > "$dir/fake/pane"
  args_file="$dir/fake/claude-args"
  printf 'claude --resume session-123\n' > "$args_file"
  cp "$dir/home/state/t1.meta" "$dir/meta-before"
  meta_before=$(cat "$dir/meta-before")
  out=$(FM_POSTURE_TEST_ARGS_FILE="$args_file" FM_POSTURE_TEST_PROCESS_GROUPS=1 run_control "$dir" t1 repair-posture)
  rc=$?
  expect_code 0 "$rc" "bare Claude resume should repair through fm-control"$'\n'"$out"
  assert_contains "$out" 'posture-repaired t1 session=session-123 posture=bypass' \
    "repair should report the restored session and configured posture"
  settings='{"permissions":{"defaultMode":"bypassPermissions"},"feedbackDrafts":"off","attribution":{"commit":"","pr":"","sessionUrl":false}}'
  expected=$(printf '/exit\nenv -u CURSOR_AGENT -u CURSOR_INVOKED_AS -u GEMINI_CLI CLAUDE_CODE_ENABLE_PROMPT_SUGGESTION=false CLAUDE_CODE_SEND_FEEDBACK=0 claude --resume session-123 --dangerously-skip-permissions --settings %s\n' \
    "$(fm_posture_shell_quote "$settings")")
  [ "$(literals "$dir")" = "$expected" ] \
    || fail "repair must exit the idle CLI and resume the same transcript with bypass, got: $(literals "$dir")"
  [ "$(cat "$args_file")" = "claude --resume session-123 --dangerously-skip-permissions --settings $(fm_posture_shell_quote "$settings")" ] \
    || fail "repair postcondition did not observe Claude running with the configured flag"
  [ "$(cat "$dir/home/state/t1.meta")" = "$meta_before" ] \
    || fail "posture repair must preserve the task record"
  pass "fm-control repair-posture: same-session bare restores get the configured flag in place"
}

test_claude_bare_resume_repair_respects_auto_mode() {
  local dir out rc args_file settings expected
  dir=$(new_case claude-posture-auto)
  add_task "$dir" t1 claude
  mkdir -p "$dir/home/config"
  printf 'auto\n' > "$dir/home/config/claude-permission-mode"
  alive_as "$dir" claude
  printf '❯\n' > "$dir/fake/pane"
  args_file="$dir/fake/claude-args"
  printf 'claude --resume session-auto\n' > "$args_file"
  out=$(FM_POSTURE_TEST_ARGS_FILE="$args_file" FM_POSTURE_TEST_PROCESS_GROUPS=1 run_control "$dir" t1 repair-posture)
  rc=$?
  expect_code 0 "$rc" "Claude repair should use the configured auto mode"$'\n'"$out"
  settings='{"permissions":{"defaultMode":"auto"},"feedbackDrafts":"off","attribution":{"commit":"","pr":"","sessionUrl":false}}'
  expected=$(printf '/exit\nenv -u CURSOR_AGENT -u CURSOR_INVOKED_AS -u GEMINI_CLI CLAUDE_CODE_ENABLE_PROMPT_SUGGESTION=false CLAUDE_CODE_SEND_FEEDBACK=0 claude --resume session-auto --permission-mode auto --settings %s\n' \
    "$(fm_posture_shell_quote "$settings")")
  [ "$(literals "$dir")" = "$expected" ] \
    || fail "Claude repair must respect config/claude-permission-mode=auto"
  assert_contains "$out" 'posture-repaired t1 session=session-auto posture=auto' \
    "the result should report the configured auto mode"
  pass "fm-control repair-posture: Claude restores keep the configured auto mode"
}

# A Claude transcript lives under the config root the task launched on, so the
# resume must select the task's recorded account=, never the caller's own
# CLAUDE_CONFIG_DIR: a resume on the wrong root finds no conversation.
claude_resume_line() {  # <case-dir> -> the submitted resume line
  literals "$1" | sed -n 2p
}

test_claude_resume_uses_the_recorded_pinned_account_root() {
  local dir out rc line work_root
  dir=$(new_case claude-resume-pinned)
  add_task "$dir" t1 claude
  work_root="$dir/work account"
  mkdir -p "$work_root"
  printf 'account=%s\n' "$work_root" >> "$dir/home/state/t1.meta"
  alive_as "$dir" claude
  printf '❯\n' > "$dir/fake/pane"
  printf 'claude --resume session-work\n' > "$dir/fake/claude-args"
  out=$(FM_POSTURE_TEST_ARGS_FILE="$dir/fake/claude-args" FM_POSTURE_TEST_PROCESS_GROUPS=1 run_control "$dir" t1 repair-posture)
  rc=$?
  expect_code 0 "$rc" "a pinned Claude task should repair"$'\n'"$out"
  line=$(claude_resume_line "$dir")
  assert_contains "$line" "CLAUDE_CONFIG_DIR=$(fm_posture_shell_quote "$work_root") env -u CURSOR_AGENT" \
    "the resume must select the recorded work root although the caller has none"
  assert_contains "$line" "-u ANTHROPIC_API_KEY" \
    "the pinned resume must shed credentials Claude ranks above the root's login, as its launch did"
  assert_contains "$line" "claude --resume session-work --dangerously-skip-permissions" \
    "the resume must keep the same session and posture"
  pass "fm-control repair-posture: a Claude task pinned to another root resumes on that root with the caller's CLAUDE_CONFIG_DIR unset"
}

test_claude_resume_on_the_recorded_ordinary_account_unsets_the_callers_root() {
  local dir out rc line
  dir=$(new_case claude-resume-ordinary)
  add_task "$dir" t1 claude
  mkdir -p "$dir/caller-root"
  printf 'account=ordinary\n' >> "$dir/home/state/t1.meta"
  alive_as "$dir" claude
  printf '❯\n' > "$dir/fake/pane"
  printf 'claude --resume session-personal\n' > "$dir/fake/claude-args"
  out=$(FM_TEST_CALLER_CLAUDE_CONFIG_DIR="$dir/caller-root" FM_POSTURE_TEST_ARGS_FILE="$dir/fake/claude-args" \
    FM_POSTURE_TEST_PROCESS_GROUPS=1 run_control "$dir" t1 repair-posture)
  rc=$?
  expect_code 0 "$rc" "an ordinary-account Claude task should repair"$'\n'"$out"
  line=$(claude_resume_line "$dir")
  assert_contains "$line" "-u CLAUDE_CONFIG_DIR env -u CURSOR_AGENT" \
    "the resume must unset CLAUDE_CONFIG_DIR for the recorded ordinary account"
  case "$line" in
    *CLAUDE_CONFIG_DIR=*) fail "the ordinary-account resume must not carry the caller's root, got: $line" ;;
  esac
  assert_contains "$line" "claude --resume session-personal --dangerously-skip-permissions" \
    "the resume must keep the same session and posture"
  pass "fm-control repair-posture: a Claude task on the ordinary account resumes with CLAUDE_CONFIG_DIR unset although the caller has one"
}

test_claude_resume_on_a_vanished_recorded_root_is_skipped() {
  local dir out rc
  dir=$(new_case claude-resume-vanished)
  add_task "$dir" t1 claude
  printf 'account=%s\n' "$dir/no-such-root" >> "$dir/home/state/t1.meta"
  alive_as "$dir" claude
  printf '❯\n' > "$dir/fake/pane"
  printf 'claude --resume session-gone\n' > "$dir/fake/claude-args"
  out=$(FM_TEST_CALLER_CLAUDE_CONFIG_DIR="$dir" FM_POSTURE_TEST_ARGS_FILE="$dir/fake/claude-args" \
    FM_POSTURE_TEST_PROCESS_GROUPS=1 run_control "$dir" t1 repair-posture)
  rc=$?
  expect_code 0 "$rc" "a vanished recorded root should skip, not fail"$'\n'"$out"
  assert_contains "$out" 'posture-skipped t1 reason=resume-command-unavailable' \
    "a recorded root that no longer exists must not fall back to the caller's"
  [ -z "$(literals "$dir")" ] || fail "a skipped repair must not exit the live worker"
  pass "fm-control repair-posture: a recorded Claude root that no longer exists leaves the worker running"
}

test_codex_bare_resume_repair_preserves_session_and_repairs_worktree() {
  local dir out rc args_file worktree expected turnend notify
  dir=$(new_case codex-posture-repair)
  add_task "$dir" t1 codex
  alive_as "$dir" codex
  printf '❯\n' > "$dir/fake/pane"
  args_file="$dir/fake/codex-args"
  printf 'codex resume session_codex-123\n' > "$args_file"
  worktree=$(sed -n 's/^worktree=//p' "$dir/home/state/t1.meta")
  printf '%s' "$dir/proj-t1" > "$dir/fake/cwd"
  out=$(FM_POSTURE_TEST_ARGS_FILE="$args_file" FM_POSTURE_TEST_PROCESS_GROUPS=1 run_control "$dir" t1 repair-posture)
  rc=$?
  if [ "$rc" -ne 0 ]; then
    printf 'captured Codex process args:\n' >&2
    cat "$args_file" >&2
    printf 'sent text:\n' >&2
    literals "$dir" >&2
  fi
  expect_code 0 "$rc" "Codex bare resume should repair posture and cwd"$'\n'"$out"
  assert_contains "$out" 'posture-repaired t1 session=session_codex-123 posture=--dangerously-bypass-approvals-and-sandbox worktree=verified' \
    "repair should report Codex posture and verified task worktree"
  turnend="$dir/home/state/t1.turn-ended"
  notify=$(fm_posture_shell_quote "notify=[\"bash\",\"-c\",\"touch $turnend\"]")
  expected=$(printf '/quit\ncd -- %s\nenv -u CURSOR_AGENT -u CURSOR_INVOKED_AS -u GEMINI_CLI codex resume session_codex-123 --dangerously-bypass-approvals-and-sandbox -c %s\n' \
    "$(fm_posture_shell_quote "$worktree")" "$notify")
  [ "$(literals "$dir")" = "$expected" ] \
    || fail "Codex repair must retain the session, apply bypass, and cd to the recorded worktree; got: $(literals "$dir")"
  [ "$(cat "$dir/fake/cwd")" = "$worktree" ] \
    || fail "Codex repair did not leave the pane in the recorded worktree"
  pass "fm-control repair-posture: Codex bare restores keep the session, bypass posture, and task worktree"
}

test_opencode_bare_resume_repairs_environment_and_worktree() {
  local dir out rc args_file env_file worktree expected
  dir=$(new_case opencode-posture-repair)
  add_task "$dir" t1 opencode
  alive_as "$dir" opencode
  printf '❯\n' > "$dir/fake/pane"
  args_file="$dir/fake/opencode-args"
  env_file="$dir/fake/opencode-env"
  printf '101\topencode --session ses_123\n' > "$args_file"
  : > "$env_file"
  worktree=$(sed -n 's/^worktree=//p' "$dir/home/state/t1.meta")
  printf '%s' "$dir/proj-t1" > "$dir/fake/cwd"
  out=$(FM_POSTURE_TEST_ARGS_FILE="$args_file" FM_POSTURE_TEST_ENV_FILE="$env_file" \
    FM_POSTURE_TEST_PROCESS_GROUPS=1 run_control "$dir" t1 repair-posture)
  rc=$?
  if [ "$rc" -ne 0 ]; then
    printf 'captured OpenCode process args:\n' >&2
    cat "$args_file" >&2
    printf 'captured OpenCode environment:\n' >&2
    cat "$env_file" >&2
    printf 'sent text:\n' >&2
    literals "$dir" >&2
  fi
  expect_code 0 "$rc" "OpenCode bare resume should restore its permission environment and cwd"$'\n'"$out"
  assert_contains "$out" 'posture-repaired t1 session=ses_123 posture=OPENCODE_CONFIG_CONTENT={"permission":{"*":"allow"}} worktree=verified' \
    "repair should report the OpenCode permission environment and verified task worktree"
  expected=$(printf "/exit\ncd -- %s\nenv -u CURSOR_AGENT -u CURSOR_INVOKED_AS -u GEMINI_CLI OPENCODE_CONFIG_CONTENT='{\"permission\":{\"*\":\"allow\"}}' opencode --session ses_123\n" \
    "$(fm_posture_shell_quote "$worktree")")
  [ "$(literals "$dir")" = "$expected" ] \
    || fail "OpenCode repair must retain its exact session, allow-all environment, and task worktree; got: $(literals "$dir")"
  [ "$(cat "$dir/fake/cwd")" = "$worktree" ] \
    || fail "OpenCode repair did not leave the pane in the recorded worktree"
  [ "$(cat "$env_file")" = '{"permission":{"*":"allow"}}' ] \
    || fail "OpenCode resume did not carry its spawn-time permission environment"
  pass "fm-control repair-posture: OpenCode bare restores keep the session, allow-all environment, and task worktree"
}

test_background_process_defers_repair_without_submitting_exit() {
  local dir out rc args_file
  dir=$(new_case posture-background-shell)
  add_task "$dir" t1 claude
  alive_as "$dir" claude
  printf '❯\n' > "$dir/fake/pane"
  args_file="$dir/fake/claude-args"
  printf 'claude --resume session-background\n' > "$args_file"
  : > "$dir/fake/background-pgid"
  out=$(FM_POSTURE_TEST_ARGS_FILE="$args_file" FM_POSTURE_TEST_PROCESS_GROUPS=1 run_control "$dir" t1 repair-posture)
  rc=$?
  expect_code 0 "$rc" "a worker with a background process should defer posture repair"$'\n'"$out"
  assert_contains "$out" 'posture-deferred t1 reason=background-process' \
    "an extra tty process group should defer before sending /exit"
  [ -z "$(literals "$dir")" ] || fail "repair must not submit an exit command while background work is present"
  pass "fm-control repair-posture: an extra tty process group defers exit and preserves background work"
}

# After a machine restart the terminal manager restores a Claude pane by
# running a bare `claude --resume <id>` in the pane's launch directory. For a
# task pinned to another config root that resume finds no conversation and
# leaves a bare shell, so the pane exists but no agent runs. Repair must resume
# the task's own transcript from its recorded root, in its worktree.
test_claude_restore_whose_resume_failed_is_resumed_in_the_worktree() {
  local dir out rc wt work_root project_dir transcript line
  dir=$(new_case claude-dead-restore)
  add_task "$dir" t1 claude
  wt=$(sed -n 's/^worktree=//p' "$dir/home/state/t1.meta")
  work_root="$dir/work-root"
  project_dir="$work_root/projects/$(printf '%s' "$wt" | sed 's/[^A-Za-z0-9]/-/g')"
  mkdir -p "$project_dir"
  printf 'account=%s\nspawned_at=1700000000\n' "$work_root" >> "$dir/home/state/t1.meta"
  # An earlier task that used the same worktree slot, and this task's own.
  printf '%s\n' '{"type":"user","timestamp":"2023-11-01T00:00:00.000Z"}' > "$project_dir/sess-earlier.jsonl"
  transcript="$project_dir/sess-dead.jsonl"
  printf '%s\n' '{"type":"last-prompt"}' '{"type":"user","timestamp":"2023-11-14T22:14:00.000Z"}' > "$transcript"
  touch -t 202311150000 "$project_dir/sess-earlier.jsonl" "$transcript"
  # The restored shell sits idle in the project root, not the worktree.
  printf '%s' "$dir/proj-t1" > "$dir/fake/cwd"
  : > "$dir/fake/idle-shell"
  out=$(FM_POSTURE_TEST_ARGS_FILE="$dir/fake/claude-args" FM_POSTURE_TEST_PROCESS_GROUPS=1 \
    run_control "$dir" t1 repair-posture)
  rc=$?
  expect_code 0 "$rc" "a restored Claude pane whose resume failed should be recovered"$'\n'"$out"
  assert_contains "$out" 'posture-repaired t1 session=sess-dead posture=bypass worktree=verified' \
    "the recovery should resume this task's own transcript in its worktree"
  [ "$(literals "$dir" | sed -n 1p)" = "cd -- $(fm_posture_shell_quote "$wt")" ] \
    || fail "the recovery must first move the restored shell into the worktree, got: $(literals "$dir")"
  line=$(literals "$dir" | sed -n 2p)
  assert_contains "$line" "CLAUDE_CONFIG_DIR=$(fm_posture_shell_quote "$work_root") env -u CURSOR_AGENT" \
    "the resume must select the recorded config root"
  assert_contains "$line" "claude --resume sess-dead --dangerously-skip-permissions" \
    "the resume must name the task's own session with its posture"
  [ "$(literals "$dir" | wc -l | tr -d ' ')" = 2 ] \
    || fail "the recovery must type only the cd and the resume, got: $(literals "$dir")"
  pass "fm-control repair-posture: a restored Claude pane whose resume failed resumes its own transcript in the worktree"
}

test_claude_posture_classifier_accepts_spawn_flags_and_requires_bare_resume_shape() {
  local got
  got=$(fm_posture_parse_cmdline claude 'claude --resume session-123')
  [ "$got" = 'drifted session-123' ] || fail "a bare Claude resume should be classified drifted, got '$got'"
  got=$(fm_posture_parse_cmdline claude 'claude --resume session-123 --settings {"a":1}')
  [ "$got" = 'skip extra-args' ] || fail "a custom resumed command must not be auto-repaired, got '$got'"
  got=$(fm_posture_parse_cmdline codex 'codex resume session-123')
  [ "$got" = 'drifted session-123' ] || fail "a bare Codex resume should be classified drifted, got '$got'"
  got=$(fm_posture_parse_cmdline opencode 'opencode --session ses_123')
  [ "$got" = 'drifted ses_123' ] || fail "a bare OpenCode session should be classified drifted, got '$got'"
  got=$(fm_posture_parse_cmdline codex 'codex resume session-123 --dangerously-bypass-approvals-and-sandbox')
  [ "$got" = 'clean session-123' ] || fail "a Codex resume carrying spawn posture should be clean, got '$got'"
  got=$(fm_posture_parse_cmdline codex 'codex resume session-123 --dangerously-bypass-approvals-and-sandbox -c notify=["bash","-c","touch /tmp/t1.turn-ended"]')
  [ "$got" = 'clean session-123' ] || fail "Codex's turn-end notification should not hide its posture, got '$got'"
  got=$(fm_posture_parse_cmdline codex "codex resume session-123 --dangerously-bypass-approvals-and-sandbox -c 'notify=[\"bash\",\"-c\",\"touch /tmp/task directory/t1.turn-ended\"]'")
  [ "$got" = 'clean session-123' ] || fail "Codex's quoted turn-end notification with a spaced path should not hide its posture, got '$got'"
  got=$(fm_posture_parse_cmdline grok 'grok --resume grok-123')
  [ "$got" = 'drifted grok-123' ] || fail "a bare Grok restore should be classified drifted, got '$got'"
  got=$(fm_posture_parse_cmdline grok 'grok --resume grok-123 --always-approve')
  [ "$got" = 'clean grok-123' ] || fail "a Grok restore carrying spawn posture should be clean, got '$got'"
  got=$(fm_posture_parse_cmdline gemini 'gemini --resume gemini-123')
  [ "$got" = 'drifted gemini-123' ] || fail "a bare Gemini restore should be classified drifted, got '$got'"
  got=$(fm_posture_parse_cmdline gemini 'gemini --resume gemini-123 -y')
  [ "$got" = 'clean gemini-123' ] || fail "a Gemini restore carrying spawn posture should be clean, got '$got'"
  got=$(fm_posture_parse_cmdline muse 'muse --yolo resume muse-123')
  [ "$got" = 'clean muse-123' ] || fail "a Muse restore carrying spawn posture should be clean, got '$got'"
  got=$(fm_posture_parse_cmdline rovo 'rovo --restore rovo-123')
  [ "$got" = 'drifted rovo-123' ] || fail "a bare Rovo restore should be classified drifted, got '$got'"
  got=$(fm_posture_parse_cmdline rovo 'rovo --restore rovo-123 --yolo --config-override {"toolPermissions":{"allowedExternalPaths":[]}}')
  [ "$got" = 'clean rovo-123' ] || fail "a Rovo restore carrying spawn posture should be clean, got '$got'"
  got=$(fm_posture_parse_cmdline pi 'pi --resume pi-123')
  [ "$got" = 'skip not-pi' ] || fail "Pi has no verified pane-resume contract, got '$got'"
  pass "worker posture classifier recognizes every documented same-session restore shape"
}

test_posture_elapsed_time_reads_zero_padded_fields_as_decimal() {
  local got
  got=$(fm_posture_epoch_seconds '09-08:09:08' 2>&1)
  [ "$got" = 806948 ] || fail "zero-padded ps etime should parse as base 10, got: $got"
  pass "fm-posture: zero-padded ps elapsed-time fields parse as base 10"
}

test_documented_harness_restores_reapply_their_permission_posture() {
  local harness dir out rc args_file session expected_posture data_dir sent
  for harness in grok gemini muse rovo; do
    dir=$(new_case "posture-$harness")
    add_task "$dir" t1 "$harness"
    alive_as "$dir" "$harness"
    printf '❯\n' > "$dir/fake/pane"
    args_file="$dir/fake/$harness-args"
    session="$harness-123"
    case "$harness" in
      grok) printf 'grok --resume %s\n' "$session" > "$args_file"; expected_posture=--always-approve ;;
      gemini)
        printf 'gemini --resume %s\n' "$session" > "$args_file"
        : > "$dir/home/state/t1.gemini-settings.json"
        expected_posture=-y
        ;;
      muse)
        printf 'muse resume %s\n' "$session" > "$args_file"
        mkdir -p "$dir/muse-config" "$dir/muse-data/muse/sessions"
        printf 'sessions_root=%s\nconfig_home=%s\nworkspace_root=%s\nbinding_id=test\n' \
          "$dir/muse-data/muse/sessions" "$dir/muse-config" "$dir/wt-t1" \
          > "$dir/home/state/t1.muse-session"
        expected_posture=--yolo
        ;;
      rovo) printf 'rovo --restore %s\n' "$session" > "$args_file"; expected_posture=--yolo ;;
    esac
    out=$(FM_POSTURE_TEST_ARGS_FILE="$args_file" FM_POSTURE_TEST_PROCESS_GROUPS=1 \
      run_control "$dir" t1 repair-posture)
    rc=$?
    expect_code 0 "$rc" "$harness bare restore should reapply its permission posture"$'\n'"$out"
    assert_contains "$out" "posture-repaired t1 session=$session posture=$expected_posture worktree=verified" \
      "$harness repair should report same-session restoration with its configured posture"
    case "$harness" in
      grok) assert_contains "$(literals "$dir")" "grok --resume $session --always-approve" "Grok repair should restore always-approve" ;;
      gemini) assert_contains "$(literals "$dir")" "gemini --resume $session -y" "Gemini repair should restore YOLO" ;;
      muse) assert_contains "$(literals "$dir")" "resume $session" "Muse repair should restore the recorded session" ;;
      rovo)
        sent=$(literals "$dir")
        assert_contains "$sent" "--restore $session --yolo" "Rovo repair should restore YOLO"
        data_dir=$(cd "$dir/home/data/t1" && pwd -P)
        assert_contains "$sent" "$data_dir" "Rovo repair should preserve the spawn-time task data access grant"
        assert_not_contains "$sent" "$data_dir/t1" "Rovo repair must not add the task id twice to its data access grant"
        ;;
    esac
  done
  pass "fm-control repair-posture: Grok, Gemini, Muse, and Rovo bare restores regain spawn posture"
}

test_relaunch_only_flags_are_rejected_on_other_verbs() {
  local dir out rc
  dir=$(new_case flags)
  add_task "$dir" t1 claude
  alive_as "$dir" claude
  out=$(run_control "$dir" t1 exit --harness codex); rc=$?
  expect_code 1 "$rc" "--harness should not apply to exit"
  assert_contains "$out" "apply to 'relaunch' only" "the refusal should scope the flags"
  pass "fm-control: profile and note flags belong to relaunch only"
}

# --- 5. lifecycle states ----------------------------------------------------

test_already_stopped_exit_is_idempotent() {
  local dir out rc
  dir=$(new_case idempotent)
  add_task "$dir" t1 claude
  alive_as "$dir" zsh
  out=$(run_control "$dir" t1 exit); rc=$?
  expect_code 0 "$rc" "exiting an already-stopped agent should succeed"
  assert_contains "$out" "already-stopped t1" "the outcome should say it was already stopped"
  [ -z "$(literals "$dir")" ] || fail "an already-stopped agent must not be sent an exit command"
  pass "fm-control exit: an already-stopped agent is idempotent success with no bytes sent"
}

test_missing_tmux_endpoint_refuses_rather_than_claiming_a_stop() {
  local dir out rc
  dir=$(new_case gone)
  add_task "$dir" t1 claude
  : > "$dir/fake/windows"
  out=$(run_control "$dir" t1 exit); rc=$?
  # `missing` on tmux is not a finding about the endpoint. A task record carries
  # no socket identity for it, and any inventory describes only the tmux server
  # this process addresses, so a window that is merely on a server this seat
  # cannot reach is indistinguishable from one that was destroyed. exit refuses
  # rather than claim a stop it cannot see, and sends nothing to an address it
  # cannot trust. Reclaim of a destroyed endpoint is Herdr-only
  # (docs/agent-control.md "Reclaiming a task whose endpoint is gone").
  expect_code 1 "$rc" "a tmux endpoint whose absence cannot be proven must refuse"
  assert_not_contains "$out" "endpoint-gone" "exit must not report a stop it could not prove"
  [ -z "$(literals "$dir")" ] || fail "nothing may be sent into an endpoint exit cannot trust"
  pass "fm-control exit: an unprovable tmux endpoint refuses instead of claiming the agent stopped"
}

test_interrupt_refuses_when_no_agent_runs() {
  local dir out rc
  dir=$(new_case nointerrupt)
  add_task "$dir" t1 claude
  alive_as "$dir" zsh
  out=$(run_control "$dir" t1 interrupt); rc=$?
  expect_code 1 "$rc" "interrupting a stopped agent should refuse"
  assert_contains "$out" "nothing to interrupt" "the refusal should say there is no agent"
  [ -z "$(keys_sent "$dir")" ] || fail "no key should reach a stopped agent"
  pass "fm-control interrupt: refuses when no agent is running rather than keying a shell"
}

test_ambiguous_endpoint_refuses() {
  local dir out rc
  dir=$(new_case ambiguous)
  add_task "$dir" t1 claude
  alive_as "$dir" some-unrelated-process
  out=$(run_control "$dir" t1 exit); rc=$?
  expect_code 1 "$rc" "an unattributed endpoint should refuse"
  assert_contains "$out" "positively classified" "the refusal should name the missing attribution"
  [ -z "$(literals "$dir")" ] || fail "an unattributed endpoint must receive no bytes"
  pass "fm-control exit: an endpoint whose process cannot be attributed refuses"
}

test_busy_agent_is_interrupted_before_the_exit_command() {
  local dir out rc
  dir=$(new_case busy)
  add_task "$dir" t1 claude
  alive_as "$dir" claude
  # Arm the semantic busy contract and record a busy turn, exactly as the
  # harness's own lifecycle hook would.
  gen=$("$ROOT/bin/fm-busy-event.sh" arm "$dir/home/state" t1)
  printf 'busy_gen=%s\n' "$gen" >> "$dir/home/state/t1.meta"
  out=$(run_control "$dir" t1 exit); rc=$?
  expect_code 0 "$rc" "exiting a busy agent should succeed"$'\n'"$out"
  [ "$(keys_sent "$dir")" = "Escape" ] \
    || fail "a busy agent should be interrupted once before its exit command, got: $(keys_sent "$dir")"
  [ "$(literals "$dir")" = "/exit" ] || fail "the exit command should follow the interrupt"
  pass "fm-control exit: a busy agent receives interrupt delivery before the exit command"
}

exit_picker_screen() {
  printf '%s\n' \
    'Background work is running' \
    '❯ 1. Exit and stop tasks' \
    'The following will stop when you exit:' \
    'shell · sleep 300' \
    '  2. Move to background and exit' \
    '  3. Stay' \
    'Enter to confirm · Esc to cancel'
}

test_exit_refuses_an_open_background_picker() {
  local dir out rc
  dir=$(new_case open-picker)
  add_task "$dir" t1 claude
  alive_as "$dir" claude
  exit_picker_screen > "$dir/fake/pane"
  out=$(run_control "$dir" t1 exit); rc=$?
  expect_code 1 "$rc" "an open exit picker should refuse"$'\n'"$out"
  assert_contains "$out" "blocked on a prompt: Claude background-task exit picker" \
    "the refusal should name the dialog"
  assert_not_contains "$out" "Esc" "the refusal must not name a dismissal key"
  [ ! -s "$dir/fake/literal" ] || fail "an open picker must not be typed into"
  [ ! -s "$dir/fake/keys" ] || fail "an open picker must receive no keys"
  pass "fm-control exit: an already-open background-task picker is not typed into"
}

test_exit_refuses_the_confirming_enter() {
  local dir out rc enters
  dir=$(new_case confirm-picker)
  add_task "$dir" t1 claude
  alive_as "$dir" claude
  exit_picker_screen > "$dir/fake/after-enter"
  out=$(env FM_FAKE_NEVER_DIES=1 PATH="$dir/fakebin:$PATH" FM_HOME="$dir/home" \
    FM_FAKE_DIR="$dir/fake" FM_CONTROL_POLL=0.01 FM_CONTROL_EXIT_WAIT=0.05 \
    "$CONTROL" t1 exit 2>&1); rc=$?
  expect_code 1 "$rc" "the confirming Enter should refuse"$'\n'"$out"
  assert_contains "$out" "blocked on a prompt: Claude background-task exit picker" \
    "the refusal should name the dialog"
  assert_not_contains "$out" "Esc" "the refusal must not name a dismissal key"
  [ "$(literals "$dir")" = /exit ] || fail "the exit command should still be typed, got '$(literals "$dir")'"
  enters=$(grep -c '^Enter$' "$dir/fake/keys" || true)
  [ "$enters" -eq 1 ] || fail "only the submitting Enter should be sent, got $enters"
  pass "fm-control exit: the Enter that opens the background-task picker is not followed by a confirming Enter"
}

# The submit reads a cleared composer before the picker renders, so it reports
# delivery and no read inside it sees the picker. Exit's own read after the
# stop wait times out must still name the dialog.
test_exit_names_a_picker_that_renders_after_the_submit() {
  local dir out rc enters
  dir=$(new_case late-picker)
  add_task "$dir" t1 claude
  alive_as "$dir" claude
  exit_picker_screen > "$dir/fake/after-enter"
  printf '1' > "$dir/fake/after-enter-late"
  out=$(env FM_FAKE_NEVER_DIES=1 PATH="$dir/fakebin:$PATH" FM_HOME="$dir/home" \
    FM_FAKE_DIR="$dir/fake" FM_CONTROL_POLL=0.01 FM_CONTROL_EXIT_WAIT=0.05 \
    "$CONTROL" t1 exit 2>&1); rc=$?
  expect_code 1 "$rc" "a picker that renders after the submit should refuse"$'\n'"$out"
  [ "$(cat "$dir/fake/after-enter-late")" = 0 ] \
    || fail "the submit should have read the ordinary pane once after Enter"
  assert_contains "$out" "blocked on a prompt: Claude background-task exit picker" \
    "the refusal should name the dialog"
  assert_not_contains "$out" "did not stop within" \
    "a recognised picker must not fall back to the generic timeout message"
  enters=$(grep -c '^Enter$' "$dir/fake/keys" || true)
  [ "$enters" -eq 1 ] || fail "only the submitting Enter should be sent, got $enters"
  pass "fm-control exit: a picker that renders after the submit returned is named when the stop wait times out"
}

test_idle_agent_is_not_interrupted() {
  local dir out rc gen
  dir=$(new_case idle)
  add_task "$dir" t1 claude
  alive_as "$dir" claude
  gen=$("$ROOT/bin/fm-busy-event.sh" arm "$dir/home/state" t1 --state idle --source fm-spawn --event seed)
  printf 'busy_gen=%s\n' "$gen" >> "$dir/home/state/t1.meta"
  out=$(run_control "$dir" t1 exit); rc=$?
  expect_code 0 "$rc" "exiting an idle agent should succeed"$'\n'"$out"
  [ -z "$(keys_sent "$dir")" ] \
    || fail "an idle agent needs no interrupt, got keys: $(keys_sent "$dir")"
  [ "$(literals "$dir")" = "/exit" ] || fail "the exit command should still be sent"
  pass "fm-control exit: an idle agent goes straight to its exit command"
}

test_exit_drops_meta_busy_gen_with_the_sidecar() {
  local dir out rc gen changed
  dir=$(new_case codex-retire)
  add_task "$dir" t1 codex
  alive_as "$dir" codex
  gen=$("$ROOT/bin/fm-busy-event.sh" arm "$dir/home/state" t1)
  printf 'busy_gen=%s\n' "$gen" >> "$dir/home/state/t1.meta"
  grep -v '^busy_gen=' "$dir/home/state/t1.meta" > "$dir/expected.meta"
  out=$(run_control "$dir" t1 exit); rc=$?
  expect_code 0 "$rc" "exiting a codex agent should succeed"$'\n'"$out"
  [ ! -e "$dir/home/state/t1.busy-gen" ] && [ ! -e "$dir/home/state/t1.busy-state" ] \
    || fail "exit should retire the busy sidecar and record"
  changed=$(diff "$dir/expected.meta" "$dir/home/state/t1.meta") \
    || fail "exit should drop only busy_gen from the task record:"$'\n'"$changed"
  pass "fm-control exit: retiring a codex incarnation drops busy_gen with the sidecar"
}

test_interrupt_without_acknowledgement_preserves_busy_state() {
  local dir gen before after out rc
  dir=$(new_case unconfirmed)
  add_task "$dir" t1 claude
  alive_as "$dir" claude
  gen=$("$ROOT/bin/fm-busy-event.sh" arm "$dir/home/state" t1)
  printf 'busy_gen=%s\n' "$gen" >> "$dir/home/state/t1.meta"
  before=$(cat "$dir/home/state/t1.busy-state")
  out=$(run_control "$dir" t1 interrupt); rc=$?
  expect_code 0 "$rc" "an interrupt without acknowledgement should still deliver"$'\n'"$out"
  after=$(cat "$dir/home/state/t1.busy-state")
  grep -q "^busy_gen=$gen$" "$dir/home/state/t1.meta" \
    || fail "an interrupt must leave the task record's busy_gen in place"
  [ "$after" = "$before" ] || fail "an unconfirmed interrupt must preserve adapter-owned busy state"
  assert_contains "$out" "verified=agent-alive cancel=unconfirmed" \
    "the result should distinguish delivery proof from unconfirmed cancellation"
  assert_not_contains "$out" "cancel=confirmed" \
    "an adapter without acknowledgement must not report cancellation"
  pass "fm-control interrupt: unconfirmed delivery preserves observed busy state"
}

test_muse_interrupt_confirms_adapter_acknowledgement() {
  local dir root log out rc
  dir=$(new_case confirmed)
  add_task "$dir" t1 muse
  alive_as "$dir" muse
  root="$dir/muse-sessions"
  log="$root/2026/08/08/session-1/session.jsonl"
  mkdir -p "$(dirname "$log")"
  printf '%s\n' \
    "{\"schema_version\":1,\"payload_type\":\"runtime.session.metadata\",\"payload\":{\"kind\":\"metadata\",\"record\":{\"workspace_root\":\"$dir/wt-t1\"}}}" \
    '{"schema_version":1,"payload_type":"runtime.session","payload":{"kind":"run","run_id":"run-1","event":{"kind":"started","prompt":"work"}}}' > "$log"
  printf 'sessions_root=%s\nworkspace_root=%s\nbinding_id=test\n' \
    "$root" "$dir/wt-t1" > "$dir/home/state/t1.muse-session"
  out=$(FM_FAKE_MUSE_LOG="$log" run_control "$dir" t1 interrupt); rc=$?
  expect_code 0 "$rc" "muse interrupt should observe its adapter acknowledgement"$'\n'"$out"
  assert_contains "$out" "verified=agent-alive cancel=confirmed" \
    "the result should report muse's cancelled terminal acknowledgement"
  pass "fm-control interrupt: muse confirms cancellation from its session log"
}

test_interrupt_revalidates_agent_after_acknowledgement_wait() {
  local dir root log out rc
  dir=$(new_case ack-race)
  add_task "$dir" t1 muse
  alive_as "$dir" muse
  root="$dir/muse-sessions"
  log="$root/2026/08/08/session-1/session.jsonl"
  mkdir -p "$(dirname "$log")"
  printf '%s\n' \
    "{\"schema_version\":1,\"payload_type\":\"runtime.session.metadata\",\"payload\":{\"kind\":\"metadata\",\"record\":{\"workspace_root\":\"$dir/wt-t1\"}}}" \
    '{"schema_version":1,"payload_type":"runtime.session","payload":{"kind":"run","run_id":"run-1","event":{"kind":"started","prompt":"work"}}}' > "$log"
  printf 'sessions_root=%s\nworkspace_root=%s\nbinding_id=test\n' \
    "$root" "$dir/wt-t1" > "$dir/home/state/t1.muse-session"
  out=$(FM_FAKE_MUSE_LOG="$log" FM_FAKE_MUSE_DISAPPEAR_BEFORE_ACK=1 \
    run_control "$dir" t1 interrupt); rc=$?
  expect_code 1 "$rc" "interrupt should fail when the agent stops during acknowledgement polling"
  assert_contains "$out" "agent is 'dead' after its interrupt key" \
    "the final postcondition should observe the agent after acknowledgement polling"
  assert_not_contains "$out" "interrupt-delivered" \
    "a stale pre-wait liveness proof must not be published"
  pass "fm-control interrupt: postconditions are revalidated after acknowledgement polling"
}

test_exit_accepts_agent_stopped_by_busy_interrupt() {
  local dir out rc gen
  dir=$(new_case interrupt-stops)
  add_task "$dir" t1 claude
  alive_as "$dir" claude
  gen=$("$ROOT/bin/fm-busy-event.sh" arm "$dir/home/state" t1)
  printf 'busy_gen=%s\n' "$gen" >> "$dir/home/state/t1.meta"
  out=$(FM_FAKE_INTERRUPT_STOPS_AGENT=1 run_control "$dir" t1 exit); rc=$?
  expect_code 0 "$rc" "exit should accept a busy agent stopped by interrupt"$'\n'"$out"
  assert_contains "$out" "stopped t1 harness=claude" \
    "the authoritative gone-state should complete exit successfully"
  [ "$(keys_sent "$dir")" = Escape ] \
    || fail "exit should deliver the busy agent's interrupt sequence"
  [ -z "$(literals "$dir")" ] \
    || fail "exit should not type a command after interrupt already stopped the agent"
  [ ! -e "$dir/home/state/t1.busy-gen" ] && [ ! -e "$dir/home/state/t1.busy-state" ] \
    || fail "exit should retire busy wiring for an agent stopped by interrupt"
  pass "fm-control exit: an interrupt-stopped agent satisfies the gone-state postcondition"
}

test_agent_that_does_not_stop_fails_closed() {
  local dir out rc gen
  dir=$(new_case stubborn)
  add_task "$dir" t1 claude
  alive_as "$dir" claude
  gen=$("$ROOT/bin/fm-busy-event.sh" arm "$dir/home/state" t1)
  printf 'busy_gen=%s\n' "$gen" >> "$dir/home/state/t1.meta"
  out=$(env FM_FAKE_NEVER_DIES=1 PATH="$dir/fakebin:$PATH" FM_HOME="$dir/home" \
    FM_FAKE_DIR="$dir/fake" FM_CONTROL_POLL=0.01 FM_CONTROL_EXIT_WAIT=0.05 \
    "$CONTROL" t1 exit 2>&1); rc=$?
  expect_code 1 "$rc" "an agent that ignores its exit command should fail closed"
  assert_contains "$out" "did not stop" "the failure should say the agent did not stop"
  assert_contains "$out" "exit-delivered t1 interrupt=delivered verified=agent-alive cancel=unconfirmed exit-command=delivered agent-state=alive exit=unconfirmed" \
    "the failure should distinguish delivered lifecycle input from the unconfirmed exit"
  assert_not_contains "$out" "nothing was changed" \
    "the failure must not deny the lifecycle input that was delivered"
  [ "$(keys_sent "$dir")" = Escape ] \
    || fail "a stubborn busy agent should receive its interrupt sequence"
  [ "$(literals "$dir")" = /exit ] \
    || fail "a stubborn busy agent should receive its exit command"
  grep -q "^busy_gen=$gen$" "$dir/home/state/t1.meta" \
    || fail "a failed exit must leave busy_gen in the task record"
  pass "fm-control exit: a stubborn agent reports delivered input and an unconfirmed exit"
}

test_grok_interrupt_without_acknowledgement_reports_unconfirmed() {
  local dir out rc
  dir=$(new_case nosettle)
  add_task "$dir" t1 grok
  alive_as "$dir" grok
  printf '╭────╮\n│    │\n╰────╯\n Ctrl+c:cancel\n' > "$dir/fake/pane"
  out=$(run_control "$dir" t1 interrupt); rc=$?
  expect_code 0 "$rc" "grok interrupt delivery should not depend on inferred cancellation"$'\n'"$out"
  assert_contains "$out" "verified=agent-alive cancel=unconfirmed" \
    "a rendered busy hint is not a cancellation acknowledgement"
  pass "fm-control interrupt: grok reports delivery without claiming cancellation"
}

test_grok_idle_footer_does_not_confirm_cancellation() {
  local dir out rc
  dir=$(new_case settles)
  add_task "$dir" t1 grok
  alive_as "$dir" grok
  printf '╭────╮\n│    │\n╰────╯\n Shift+Tab:mode │ Ctrl+.:shortcuts\n' > "$dir/fake/pane"
  out=$(run_control "$dir" t1 interrupt); rc=$?
  expect_code 0 "$rc" "grok interrupt delivery should succeed"$'\n'"$out"
  assert_contains "$out" "verified=agent-alive cancel=unconfirmed" \
    "an idle footer is not an explicit cancellation acknowledgement"
  [ "$(keys_sent "$dir")" = "C-c" ] || fail "grok should receive C-c, got: $(keys_sent "$dir")"
  pass "fm-control interrupt: grok's idle footer does not confirm cancellation"
}

# --- 6. the declared stop ---------------------------------------------------
#
# The 2026-08-25 case: `exit` preserves the endpoint on purpose, and what it
# leaves behind is byte-identical to what a worker that died on its own leaves
# behind. Supervision therefore reported both as needing attention, roughly
# forty times across one four-hour quota window. The declaration written here is
# the only thing that separates them, so these cases pin what it says, what it
# binds to, and the three verbs that must NOT write one.

stop_field() {  # <case-dir> <id> <key>
  grep "^$3=" "$1/home/state/$2.stopped" 2>/dev/null | tail -1 | cut -d= -f2- || true
}

test_exit_declares_the_endpoint_agent_free_by_design() {
  local dir out rc
  dir=$(new_case declare-stop)
  add_task "$dir" t1 claude
  printf 'spawn_gen=s900.1.1\n' >> "$dir/home/state/t1.meta"
  alive_as "$dir" claude
  out=$(run_control "$dir" t1 exit --reason "zero model quota until about 19:00; relaunch when it resets"); rc=$?
  expect_code 0 "$rc" "exit should succeed"$'\n'"$out"
  assert_contains "$out" "stop=declared" "the outcome line should report that the stop was declared"
  [ -f "$dir/home/state/t1.stopped" ] || fail "a verified exit must leave a declared-stop record"
  [ "$(stop_field "$dir" t1 incarnation)" = "s900.1.1" ] \
    || fail "the record must bind to the incarnation it stopped, got: $(stop_field "$dir" t1 incarnation)"
  [ "$(stop_field "$dir" t1 reason)" = "zero model quota until about 19:00; relaunch when it resets" ] \
    || fail "the record must carry the reason it was given, got: $(stop_field "$dir" t1 reason)"
  [ "$(stop_field "$dir" t1 harness)" = claude ] || fail "the record should note the harness it stopped"
  pass "fm-control exit: a verified stop declares the endpoint agent-free by design, with its reason and incarnation"
}

test_exit_declares_a_default_reason_when_none_is_given() {
  local dir out rc
  dir=$(new_case declare-stop-default)
  add_task "$dir" t1 claude
  printf 'spawn_gen=s901.1.1\n' >> "$dir/home/state/t1.meta"
  alive_as "$dir" claude
  out=$(run_control "$dir" t1 exit); rc=$?
  expect_code 0 "$rc" "exit without a reason should still succeed"$'\n'"$out"
  [ -n "$(stop_field "$dir" t1 reason)" ] \
    || fail "an exit with no --reason must still record why the endpoint is empty"
  pass "fm-control exit: a stop with no reason given still declares one rather than recording an empty field"
}

# Idempotent success is still a deliberate stop: firstmate asked for it, and the
# endpoint is agent-free because firstmate wanted it to be.
test_already_stopped_exit_also_declares() {
  local dir out rc
  dir=$(new_case declare-stop-idempotent)
  add_task "$dir" t1 claude
  printf 'spawn_gen=s902.1.1\n' >> "$dir/home/state/t1.meta"
  alive_as "$dir" zsh
  out=$(run_control "$dir" t1 exit); rc=$?
  expect_code 0 "$rc" "an idempotent exit should succeed"$'\n'"$out"
  assert_contains "$out" "already-stopped t1" "the outcome should still say it was already stopped"
  [ -f "$dir/home/state/t1.stopped" ] || fail "an idempotent exit must declare the stop too"
  pass "fm-control exit: an already-stopped agent is still declared, because firstmate is the one who asked"
}

test_reason_is_rejected_on_other_verbs() {
  local dir out rc
  dir=$(new_case declare-stop-scope)
  add_task "$dir" t1 claude
  alive_as "$dir" claude
  out=$(run_control "$dir" t1 interrupt --reason "why"); rc=$?
  expect_code 1 "$rc" "--reason on interrupt should refuse"
  assert_contains "$out" "--reason applies to 'exit' only" "the refusal should name the verb it belongs to"
  pass "fm-control: --reason is scoped to exit, not accepted on every verb"
}

# A rebind corrects the record, never the agent: on tmux the identifier IS the
# task label, so it cannot drift, and the verb must refuse rather than rewrite
# a record that already resolves.
test_rebind_refuses_when_the_record_still_resolves() {
  local dir out rc
  dir=$(new_case rebind-resolves)
  add_task "$dir" t1 claude
  alive_as "$dir" claude
  out=$(run_control "$dir" t1 rebind); rc=$?
  expect_code 1 "$rc" "rebind of a resolving record should refuse"
  assert_contains "$out" "still resolves" "the refusal should say there is nothing to correct"
  pass "fm-control rebind: a record whose endpoint still resolves refuses, correcting nothing"
}

# --- 7. marker non-regression -----------------------------------------------

test_secondmate_control_command_carries_no_marker() {
  local dir out rc typed home
  dir=$(new_case sm-marker)
  home="$dir/home"
  add_task "$dir" domain claude secondmate
  # A secondmate's worktree IS its home; give it the marker its records need.
  printf '%s\n' domain > "$dir/wt-domain/.fm-secondmate-home"
  alive_as "$dir" claude
  out=$(run_control "$dir" domain exit); rc=$?
  expect_code 0 "$rc" "exiting a secondmate's agent should succeed"$'\n'"$out"
  typed=$(literals "$dir")
  [ "$typed" = "/exit" ] \
    || fail "a secondmate control command must be the bare exit command, got: $typed"
  case "$typed" in
    *"$FM_FROMFIRST_MARK"*) fail "a control command must never carry the from-firstmate marker" ;;
  esac
  case "$typed" in
    *corr=*) fail "a control command must never carry a pending-reply correlation id" ;;
  esac
  [ -z "$(find "$home/state/pending-replies" -type f 2>/dev/null | head -n 1)" ] \
    || fail "a control command must not open a pending-reply expectation"
  pass "fm-control: a lifecycle command to a secondmate is unmarked and opens no reply expectation"
}

test_fm_send_still_marks_the_same_secondmate_task() {
  local dir log out rc
  dir=$(new_case sm-send)
  add_task "$dir" domain claude secondmate
  log="$dir/fake/sendlog"
  : > "$log"
  out=$(env PATH="$dir/fakebin:$PATH" FM_HOME="$dir/home" FM_FAKE_DIR="$dir/fake" \
    FM_SEND_SETTLE=0 FM_ROOT_OVERRIDE="$dir/home" \
    "$SEND" domain "audit the build" 2>&1); rc=$?
  expect_code 0 "$rc" "fm-send to a secondmate should still succeed"$'\n'"$out"
  # The marked steer rides fm-send's durable inbox plane; only the doorbell is
  # typed, so the marker is asserted on the recorded body.
  case "$(bash -c '. "$1"; fm_task_inbox_body "$2"' _ "$ROOT/bin/fm-task-inbox-lib.sh" \
    "$dir/home/state/domain.inbox/001.msg")" in
    "$FM_FROMFIRST_MARK"*) : ;;
    *) fail "fm-send must still mark a kind=secondmate target: $(literals "$dir")" ;;
  esac
  pass "fm-control's arrival leaves fm-send's from-firstmate marking untouched"
}

# Only an adapter whose runtime records an exact per-pane agent session has a
# relaunch resume form, and only a reference its OWN agent reported may be
# handed to it: resuming another adapter's reference would inject that agent's
# conversation into this launch. Every other pair must print nothing so the
# relaunch stays a fresh session exactly as it does today.
test_relaunch_resume_flag_is_per_adapter_and_reference_owner() {
  local got harness label want
  # (harness | registered agent label | expected flag) lines, written out
  # independently of the implementation.
  local cases='pi|pi|--session
pi-signed|pi|--session
pi||
pi-signed||
pi|codex|
pi-signed|claude|
claude|claude|
codex|codex|
opencode|opencode|
omp|omp|
grok|grok|
kimi|kimi|
cursor|cursor|
muse|muse|
rovo|rovo|
agy|agy|'
  while IFS='|' read -r harness label want; do
    [ -n "$harness" ] || continue
    got=$(fm_control_relaunch_resume_flag "$harness" "$label") \
      || fail "the resume-flag lookup must never fail; it did for '$harness'/'$label'"
    [ "$got" = "$want" ] \
      || fail "$harness with a '$label' registration should print '$want', got '$got'"
  done <<EOF
$cases
EOF
  pass "fm-control-lib: only a runtime's own recorded session has a relaunch resume form"
}

test_exit_types_each_harness_verified_command
test_opencode_exit_matches_recorded_major
test_opencode2_exit_retries_ctrl_c_once
test_interrupt_sends_each_harness_verified_key
test_devin_interrupt_invalidates_busy
test_devin_idle_interrupt_sends_one_press
test_devin_exit_after_turn_ended_types_quit_once
test_devin_interrupt_dismisses_revert_picker
test_devin_stuck_picker_refuses_and_exit_types_nothing
test_opencode_interrupts_twice_and_others_once
test_unverified_harness_is_refused
test_harness_family_resolution
test_relaunch_resume_flag_is_per_adapter_and_reference_owner
test_prefixed_recorded_harness_reaches_each_control_verb
test_backend_key_capability_matrix
test_harness_kind_capability
test_orca_refuses_an_escape_harness_interrupt
test_unverified_state_backends_refuse_stop_verbs
test_commandcode_relaunch_off_tmux_and_herdr_refuses_before_stopping
test_state_verified_backends_are_exactly_tmux_herdr_and_rex
test_window_label_is_refused_with_the_exact_id
test_explicit_endpoint_is_refused
test_unknown_task_is_refused
test_record_bound_to_another_task_is_refused
test_remote_secondmate_is_refused_by_placement
test_interrupt_and_exit_lock_before_task_state_resolution
test_verb_allowlist_is_closed
test_relaunch_rejects_a_bad_workspace
test_workspace_flag_is_relaunch_only
test_resume_is_refused_with_its_reason
test_claude_bare_resume_repair_keeps_the_same_session_and_task_record
test_claude_bare_resume_repair_respects_auto_mode
test_claude_resume_uses_the_recorded_pinned_account_root
test_claude_resume_on_the_recorded_ordinary_account_unsets_the_callers_root
test_claude_resume_on_a_vanished_recorded_root_is_skipped
test_codex_bare_resume_repair_preserves_session_and_repairs_worktree
test_opencode_bare_resume_repairs_environment_and_worktree
test_background_process_defers_repair_without_submitting_exit
test_claude_restore_whose_resume_failed_is_resumed_in_the_worktree
test_claude_posture_classifier_accepts_spawn_flags_and_requires_bare_resume_shape
test_posture_elapsed_time_reads_zero_padded_fields_as_decimal
test_documented_harness_restores_reapply_their_permission_posture
test_relaunch_only_flags_are_rejected_on_other_verbs
test_already_stopped_exit_is_idempotent
test_missing_tmux_endpoint_refuses_rather_than_claiming_a_stop
test_interrupt_refuses_when_no_agent_runs
test_ambiguous_endpoint_refuses
test_busy_agent_is_interrupted_before_the_exit_command
test_idle_agent_is_not_interrupted
test_exit_drops_meta_busy_gen_with_the_sidecar
test_exit_refuses_an_open_background_picker
test_exit_refuses_the_confirming_enter
test_exit_names_a_picker_that_renders_after_the_submit
test_interrupt_without_acknowledgement_preserves_busy_state
test_muse_interrupt_confirms_adapter_acknowledgement
test_interrupt_revalidates_agent_after_acknowledgement_wait
test_exit_accepts_agent_stopped_by_busy_interrupt
test_agent_that_does_not_stop_fails_closed
test_grok_interrupt_without_acknowledgement_reports_unconfirmed
test_grok_idle_footer_does_not_confirm_cancellation
test_exit_declares_the_endpoint_agent_free_by_design
test_exit_declares_a_default_reason_when_none_is_given
test_already_stopped_exit_also_declares
test_reason_is_rejected_on_other_verbs
test_rebind_refuses_when_the_record_still_resolves
test_secondmate_control_command_carries_no_marker
test_fm_send_still_marks_the_same_secondmate_task
