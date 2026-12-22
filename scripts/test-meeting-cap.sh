#!/usr/bin/env bash
# Tests the meeting pause state machine and its cap. Runs the real block
# between the meeting-state markers in autodoro.sh with a stubbed clock, so a
# 3h pause takes no wall time; each step() is one iteration of that block.

set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

SNIPPET="$TMP/meeting.sh"
awk '/# --- BEGIN meeting-state ---/{f=1;next} /# --- END meeting-state ---/{f=0} f' \
    "$REPO_DIR/autodoro.sh" > "$SNIPPET"
[ -s "$SNIPPET" ] || { echo "FAIL: could not extract meeting-state block from autodoro.sh" >&2; exit 1; }

# Stub clock: the block uses `date +%s` for timing and `date +%H:%M` in logs.
mkdir -p "$TMP/bin"
cat > "$TMP/bin/date" <<'STUB'
#!/usr/bin/env bash
case "${1:-}" in
    +%s) echo "$AUTODORO_TEST_NOW" ;;
    *)   echo "00:00" ;;
esac
STUB
chmod +x "$TMP/bin/date"
PATH="$TMP/bin:$PATH"
export AUTODORO_TEST_NOW=0

# Loop-body variables the block expects.
WORK_TIME=1500
POST_MEETING_TIME=900
CHECK_INTERVAL=5
# Not the shipped default, which Scenario H checks. reset() sets the value the
# scenarios run with, and C and G are written around it.
MAX_MEETING_PAUSE_SECS=10800
ZENITY_PID=""
POPUP_RESULT_FILE=""
TIMER=$WORK_TIME
WAS_IN_MEETING=false
MEETING_START_TS=0
MEETING_CAPPED=false

sleep() { :; }                   # never actually wait in tests

# One loop iteration: step <mic value> <now, epoch secs>. Sets PAUSED=true if
# the block hit `continue` (timer frozen), false if it fell through.
step() {
    MIC_IN_USE="$1"
    AUTODORO_TEST_NOW="$2"
    PAUSED=true
    # autodoro.sh does not run under set -e/-u, and the block ends in a
    # `continue`, so wrap it in a single-pass loop with those off.
    set +eu
    for _ in 1; do
        # shellcheck disable=SC1090
        source "$SNIPPET"
        PAUSED=false
    done
    set -eu
}

mic()   { echo "yes|ZOOM VoiceEngine"; }
quiet() { echo ""; }

assert_eq() {
    local name="$1" actual="$2" expected="$3"
    if [ "$actual" != "$expected" ]; then
        echo "FAIL: $name expected=[$expected] actual=[$actual]" >&2
        exit 1
    fi
    echo "  ok $name=[$actual]"
}

reset() {
    TIMER=$WORK_TIME
    WAS_IN_MEETING=false
    MEETING_START_TS=0
    MEETING_CAPPED=false
    MAX_MEETING_PAUSE_SECS=10800
}

echo "=== Scenario A: meeting pauses the timer ==="
reset
step "$(mic)" 0        >/dev/null
assert_eq "A.paused"      "$PAUSED"          true
assert_eq "A.in_meeting"  "$WAS_IN_MEETING"  true
assert_eq "A.start_ts"    "$MEETING_START_TS" 0
step "$(mic)" 600      >/dev/null   # 10 min in, well under the cap
assert_eq "A.still_paused" "$PAUSED"         true
assert_eq "A.timer_frozen" "$TIMER"          1500

echo "=== Scenario B: meeting ends under the cap → grace period ==="
step "$(quiet)" 700    >/dev/null
assert_eq "B.fell_through" "$PAUSED"          false
assert_eq "B.grace"        "$TIMER"           900
assert_eq "B.in_meeting"   "$WAS_IN_MEETING"  false
assert_eq "B.not_capped"   "$MEETING_CAPPED"  false

echo "=== Scenario C: pause is capped, timer resumes with mic still held ==="
reset
step "$(mic)" 0        >/dev/null
assert_eq "C.paused_at_start" "$PAUSED" true
step "$(mic)" 10799    >/dev/null   # 1s before the cap
assert_eq "C.paused_just_under" "$PAUSED" true
step "$(mic)" 10800    >/dev/null   # cap reached exactly
assert_eq "C.fell_through_at_cap" "$PAUSED"          false
assert_eq "C.capped"              "$MEETING_CAPPED"  true
assert_eq "C.fresh_cycle"         "$TIMER"           1500
# No grace period on top of the fresh cycle.
assert_eq "C.in_meeting_cleared"  "$WAS_IN_MEETING"  false

echo "=== Scenario D: capped state keeps the timer running ==="
TIMER=42
step "$(mic)" 20000    >/dev/null
assert_eq "D.still_running" "$PAUSED" false
assert_eq "D.timer_untouched" "$TIMER" 42
step "$(mic)" 99999    >/dev/null
assert_eq "D.still_running_2" "$PAUSED" false
assert_eq "D.timer_untouched_2" "$TIMER" 42

echo "=== Scenario E: mic released → cap clears, next meeting pauses ==="
step "$(quiet)" 100000 >/dev/null
assert_eq "E.cap_cleared" "$MEETING_CAPPED" false
# No grace period: the meeting was already written off.
assert_eq "E.no_grace"    "$TIMER"          42
step "$(mic)" 100005   >/dev/null
assert_eq "E.pauses_again" "$PAUSED"           true
assert_eq "E.new_start_ts" "$MEETING_START_TS" 100005

echo "=== Scenario F: max_meeting_pause_secs=0 → unbounded pause ==="
reset
MAX_MEETING_PAUSE_SECS=0
step "$(mic)" 0        >/dev/null
step "$(mic)" 999999   >/dev/null   # ~11 days
assert_eq "F.still_paused" "$PAUSED"          true
assert_eq "F.never_capped" "$MEETING_CAPPED"  false

echo "=== Scenario G: cap window restarts per meeting ==="
reset
step "$(mic)" 1000     >/dev/null
step "$(quiet)" 2000   >/dev/null           # short meeting, ends cleanly
step "$(mic)" 3000     >/dev/null           # new meeting starts here
assert_eq "G.new_start" "$MEETING_START_TS" 3000
step "$(mic)" 13799    >/dev/null           # 10799s into meeting two
assert_eq "G.under_cap" "$PAUSED" true
step "$(mic)" 13800    >/dev/null           # 10800s into meeting two
assert_eq "G.capped"    "$MEETING_CAPPED" true

# The default lives in both autodoro.sh and config.defaults; they must agree.
echo "=== Scenario H: shipped default is 6h and consistent ==="
SHIPPED_CONFIG=$(sed -n 's/^max_meeting_pause_secs=\([0-9]*\).*/\1/p' "$REPO_DIR/config.defaults")
SHIPPED_SCRIPT=$(sed -n 's/^MAX_MEETING_PAUSE_SECS=\([0-9]*\).*/\1/p' "$REPO_DIR/autodoro.sh")
assert_eq "H.config_defaults" "$SHIPPED_CONFIG" 21600
assert_eq "H.script_default"  "$SHIPPED_SCRIPT" 21600

echo "=== ALL PASS ==="
