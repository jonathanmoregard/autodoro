#!/usr/bin/env bash

# Defaults, overridden by config.defaults, then by ~/.config/autodoro/config.
WORK_TIME=1500
POST_MEETING_TIME=900
WARNING_THRESHOLD=60
CHECK_INTERVAL=5
DELAY_UNLOCK_SECS=3
MAX_DELAYS=2
IDLE_PAUSE_SECS=300
PENALTY_AFTER_SESSIONS=2
MAX_MEETING_PAUSE_SECS=21600
MIC_EXCLUDE_PATTERNS=()

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Load a key=value config file. Repeated keys like mic_exclude are accumulated.
_load_config() {
    local file="$1"
    [[ -f "$file" ]] || return
    while IFS='=' read -r key value; do
        key="${key%%#*}"                              # strip inline comments
        key="${key//[[:space:]]/}"                    # strip whitespace
        [[ -z "$key" ]] && continue
        value="${value%%#*}"                          # strip inline comments
        value="${value#"${value%%[![:space:]]*}"}"    # ltrim
        value="${value%"${value##*[![:space:]]}"}"    # rtrim
        case "$key" in
            work_time)           WORK_TIME="$value" ;;
            post_meeting_time)   POST_MEETING_TIME="$value" ;;
            warning_threshold)   WARNING_THRESHOLD="$value" ;;
            check_interval)      CHECK_INTERVAL="$value" ;;
            delay_unlock_secs)   DELAY_UNLOCK_SECS="$value" ;;
            max_delays)          MAX_DELAYS="$value" ;;
            idle_pause_secs)     IDLE_PAUSE_SECS="$value" ;;
            penalty_after_sessions) PENALTY_AFTER_SESSIONS="$value" ;;
            max_meeting_pause_secs) MAX_MEETING_PAUSE_SECS="$value" ;;
            mic_exclude)         MIC_EXCLUDE_PATTERNS+=("$value") ;;
        esac
    done < "$file"
}
_load_config "$SCRIPT_DIR/config.defaults"
_load_config "${XDG_CONFIG_HOME:-$HOME/.config}/autodoro/config"

# Throttle counters persist across restarts. Delete the file to reset them.
STATE_FILE="${XDG_STATE_HOME:-$HOME/.local/state}/autodoro/state"
STATE_SCHEMA=1                # bump when the on-disk format changes
CONSEC_MAX_SKIP_SESSIONS=0    # consecutive sessions that hit MAX_DELAYS
PENALTY_REMAINING=0           # sessions left with skip disabled

# Anything but a non-negative integer (a torn write, say) becomes 0.
_as_uint() {
    case "$1" in
        ''|*[!0-9]*) echo 0 ;;
        *) echo "$1" ;;
    esac
}

_load_state() {
    mkdir -p "$(dirname "$STATE_FILE")"
    [[ -f "$STATE_FILE" ]] || return
    local schema=""
    while IFS='=' read -r key value; do
        value="${value%$'\r'}" # strip a stray CR
        case "$key" in
            schema)                   schema="$value" ;;
            consec_max_skip_sessions) CONSEC_MAX_SKIP_SESSIONS="$(_as_uint "$value")" ;;
            penalty_remaining)        PENALTY_REMAINING="$(_as_uint "$value")" ;;
        esac
    done < "$STATE_FILE"
    if [ -n "$schema" ] && [ "$schema" != "$STATE_SCHEMA" ]; then
        echo "[$(date +%H:%M)] State schema $schema unknown (expected $STATE_SCHEMA); resetting throttle counters."
        CONSEC_MAX_SKIP_SESSIONS=0
        PENALTY_REMAINING=0
    fi
    # Throttle disabled: drop leftover state, which would otherwise force
    # one no-skip cycle. Otherwise clamp to a lowered penalty_after_sessions.
    if [ "$PENALTY_AFTER_SESSIONS" -le 0 ]; then
        PENALTY_REMAINING=0
        CONSEC_MAX_SKIP_SESSIONS=0
    elif [ "$PENALTY_REMAINING" -gt "$PENALTY_AFTER_SESSIONS" ]; then
        PENALTY_REMAINING=$PENALTY_AFTER_SESSIONS
    fi
}

# Temp file in the same directory, then rename: a truncated state file would
# reset the throttle. A SIGKILL before the mv leaks a temp file, which the next
# call sweeps.
_save_state() {
    local dir tmp
    dir="$(dirname "$STATE_FILE")"
    mkdir -p "$dir"
    find "$dir" -maxdepth 1 -name 'state.??????' -type f -mmin +5 -delete 2>/dev/null || true
    tmp="$(mktemp "$dir/state.XXXXXX")"
    cat > "$tmp" <<EOF
schema=$STATE_SCHEMA
consec_max_skip_sessions=$CONSEC_MAX_SKIP_SESSIONS
penalty_remaining=$PENALTY_REMAINING
EOF
    mv -f "$tmp" "$STATE_FILE"
}
_load_state

# Called when an enforced break ends (popup LOCK or the timer-expired failsafe):
# updates the throttle from DELAY_COUNT, then resets it. Lock-then-unlock and
# idle resets do not call it, since no enforced break was taken.
_on_session_end() {
    # Throttle disabled by config: clear leftover penalty state.
    if [ "$PENALTY_AFTER_SESSIONS" -le 0 ]; then
        if [ "$PENALTY_REMAINING" -ne 0 ] || [ "$CONSEC_MAX_SKIP_SESSIONS" -ne 0 ]; then
            PENALTY_REMAINING=0
            CONSEC_MAX_SKIP_SESSIONS=0
            _save_state
        fi
        DELAY_COUNT=0
        return
    fi
    # The popup disables Delay during a penalty, so DELAY_COUNT is 0 and
    # this branch drains the penalty.
    if [ "$PENALTY_REMAINING" -gt 0 ]; then
        PENALTY_REMAINING=$((PENALTY_REMAINING - 1))
        echo "[$(date +%H:%M)] Penalty: $PENALTY_REMAINING sessions of disabled skip remaining."
    elif [ "$DELAY_COUNT" -ge "$MAX_DELAYS" ]; then
        CONSEC_MAX_SKIP_SESSIONS=$((CONSEC_MAX_SKIP_SESSIONS + 1))
        echo "[$(date +%H:%M)] Skip-maxed session streak: $CONSEC_MAX_SKIP_SESSIONS/$PENALTY_AFTER_SESSIONS."
        if [ "$CONSEC_MAX_SKIP_SESSIONS" -ge "$PENALTY_AFTER_SESSIONS" ]; then
            PENALTY_REMAINING=$PENALTY_AFTER_SESSIONS
            CONSEC_MAX_SKIP_SESSIONS=0
            echo "[$(date +%H:%M)] Penalty triggered: skip disabled for $PENALTY_REMAINING sessions."
        fi
    else
        CONSEC_MAX_SKIP_SESSIONS=0
    fi
    DELAY_COUNT=0
    _save_state
}

WAS_IN_MEETING=false
MEETING_START_TS=0      # epoch seconds when the current meeting pause began
MEETING_CAPPED=false    # true once this meeting outran MAX_MEETING_PAUSE_SECS
WAS_LOCKED=false
WAS_IDLE=false
ZENITY_PID=""
POPUP_RESULT_FILE=""
TIMER=$WORK_TIME
DELAY_COUNT=0

echo "[$(date +%H:%M)] Autodoro: Monitoring mic via PipeWire/PulseAudio..."

while true; do
    # Screen locked (Cinnamon): the timer stands still and no popup opens.
    if cinnamon-screensaver-command -q 2>/dev/null | grep -q "is active"; then
        WAS_LOCKED=true
        sleep $CHECK_INTERVAL
        continue
    fi

    if [ "$WAS_LOCKED" = true ]; then
        echo "[$(date +%H:%M)] Screen unlocked. Resetting timer."
        TIMER=$WORK_TIME
        WAS_LOCKED=false
        [[ -n $ZENITY_PID ]] && kill $ZENITY_PID 2>/dev/null; ZENITY_PID=""
        [[ -n $POPUP_RESULT_FILE ]] && rm -f "$POPUP_RESULT_FILE"; POPUP_RESULT_FILE=""
        BLOCKER_PID=$(cat /tmp/autodoro_blocker.pid 2>/dev/null)
        [[ -n $BLOCKER_PID ]] && kill $BLOCKER_PID 2>/dev/null
        rm -f /tmp/autodoro_blocker.pid
        pactl set-sink-mute @DEFAULT_SINK@ 0
        # MEETING_CAPPED stays set: unlocks are frequent, and each would give a stuck
        # mic stream a fresh cap window. Only releasing the stream clears it.
    fi

    # A meeting is any named recording stream (source-output), including one that records
    # a sink monitor, where none of application.name, process binary and node.name
    # contains a mic_exclude pattern (case-insensitive substring).
    # --- BEGIN mic-detection ---
    # Extracted verbatim by scripts/test-mic-detection.sh. Keep the markers
    # and keep the block self-contained: inputs MIC_EXCLUDE_PATTERNS and
    # `pactl`, output MIC_IN_USE. The export must be standalone: a
    # `VAR=... pactl | python3` prefix binds VAR to pactl only.
    AUTODORO_EXCLUDES=$(printf '%s\n' "${MIC_EXCLUDE_PATTERNS[@]}")
    export AUTODORO_EXCLUDES
    MIC_IN_USE=$(pactl list source-outputs 2>/dev/null | python3 -c "
import sys, os
excludes = [p.lower() for p in os.environ.get('AUTODORO_EXCLUDES', '').splitlines() if p]
text = sys.stdin.read()
for block in text.split('\n\n'):
    name = binary = node = None
    for line in block.split('\n'):
        s = line.strip()
        if s.startswith('application.name = '):
            name = s.split('= ', 1)[1].strip('\"')
        elif s.startswith('application.process.binary = '):
            binary = s.split('= ', 1)[1].strip('\"')
        elif s.startswith('node.name = '):
            node = s.split('= ', 1)[1].strip('\"')
    if not name:
        continue
    fields = [f.lower() for f in (name, binary, node) if f]
    if any(pat in f for pat in excludes for f in fields):
        continue
    print('yes|' + name); break
" 2>/dev/null)
    # --- END mic-detection ---
    # --- BEGIN meeting-state ---
    # Extracted verbatim by scripts/test-meeting-cap.sh. Inputs:
    # MIC_IN_USE, MAX_MEETING_PAUSE_SECS and the three meeting state
    # vars; outputs: TIMER plus those state vars.
    if [[ "$MIC_IN_USE" == yes\|* ]]; then
        if [ "$MEETING_CAPPED" = false ]; then
            if [ "$WAS_IN_MEETING" = false ]; then
                echo "[$(date +%H:%M)] Meeting detected (${MIC_IN_USE#yes|}). Timer paused."
                WAS_IN_MEETING=true
                MEETING_START_TS=$(date +%s)
                [[ -n $ZENITY_PID ]] && kill $ZENITY_PID 2>/dev/null; ZENITY_PID=""
                [[ -n $POPUP_RESULT_FILE ]] && rm -f "$POPUP_RESULT_FILE"; POPUP_RESULT_FILE=""
            fi
            # Cap the pause so a mic stream nobody releases cannot freeze the
            # timer forever: past the cap, breaks are enforced mic or no mic.
            if [ "$MAX_MEETING_PAUSE_SECS" -gt 0 ] &&
               [ $(( $(date +%s) - MEETING_START_TS )) -ge "$MAX_MEETING_PAUSE_SECS" ]; then
                echo "[$(date +%H:%M)] Meeting pause hit the ${MAX_MEETING_PAUSE_SECS}s cap; mic still active but timer resuming."
                MEETING_CAPPED=true
                # Cleared so the post-meeting branch adds no grace period here.
                WAS_IN_MEETING=false
                TIMER=$WORK_TIME
            else
                sleep $CHECK_INTERVAL
                continue # timer frozen
            fi
        fi
        # Capped: fall through and run the timer as if no mic were held.
    elif [ "$MEETING_CAPPED" = true ]; then
        echo "[$(date +%H:%M)] Mic released after a capped meeting. Pause re-armed."
        MEETING_CAPPED=false
    fi

    if [ "$WAS_IN_MEETING" = true ]; then
        echo "[$(date +%H:%M)] Meeting ended. 15m grace period applied."
        TIMER=$POST_MEETING_TIME
        WAS_IN_MEETING=false
    fi
    # --- END meeting-state ---

    if [ $TIMER -le $WARNING_THRESHOLD ] && [ -z "$ZENITY_PID" ]; then
        if [ "$PENALTY_REMAINING" -gt 0 ]; then
            echo "[$(date +%H:%M)] Penalty active ($PENALTY_REMAINING sessions left). Forced break popup (no delay)."
            UNLOCK_SECS_ARG=-1
        elif [ $DELAY_COUNT -ge $MAX_DELAYS ]; then
            echo "[$(date +%H:%M)] Delay limit reached ($DELAY_COUNT/$MAX_DELAYS). Forced break popup (no delay)."
            UNLOCK_SECS_ARG=-1
        else
            echo "[$(date +%H:%M)] Triggering warning (Time remaining: ${TIMER}s)."
            UNLOCK_SECS_ARG=$DELAY_UNLOCK_SECS
        fi
        POPUP_RESULT_FILE=$(mktemp)
        CAPTURED_TIMER=$TIMER

        (
            python3 "$SCRIPT_DIR/autodoro_popup.py" "$CAPTURED_TIMER" "$UNLOCK_SECS_ARG"
            if [ $? -eq 0 ]; then
                echo "DELAY" > "$POPUP_RESULT_FILE"
            else
                echo "LOCK"  > "$POPUP_RESULT_FILE"
            fi
        ) &

        ZENITY_PID=$!
    fi

    if [ -n "$ZENITY_PID" ]; then
        if ! ps -p $ZENITY_PID > /dev/null; then
            wait $ZENITY_PID
            RESULT=$(cat "$POPUP_RESULT_FILE" 2>/dev/null)
            rm -f "$POPUP_RESULT_FILE"
            POPUP_RESULT_FILE=""

            if [ "$RESULT" = "DELAY" ]; then
                DELAY_COUNT=$((DELAY_COUNT + 1))
                echo "[$(date +%H:%M)] User clicked Delay ($DELAY_COUNT/$MAX_DELAYS)."
                TIMER=900  # 15 min
            else
                # Timeout, Manual Lock, or Window Closed
                echo "[$(date +%H:%M)] Blocking screen for break."
                python3 "$SCRIPT_DIR/autodoro_blocker.py"
                _on_session_end
                TIMER=$WORK_TIME
            fi
            ZENITY_PID=""
        elif [ $TIMER -le 0 ]; then
            # Timer hit zero with the popup still open.
            echo "[$(date +%H:%M)] Time expired. Blocking screen for break."
            kill $ZENITY_PID 2>/dev/null
            rm -f "$POPUP_RESULT_FILE"
            POPUP_RESULT_FILE=""
            python3 "$SCRIPT_DIR/autodoro_blocker.py"
            _on_session_end
            TIMER=$WORK_TIME
            ZENITY_PID=""
        fi
    fi

    sleep $CHECK_INTERVAL
    # Coming back from a long idle gives a fresh work cycle.
    IDLE_MS=$(xprintidle 2>/dev/null || echo 0)
    if [ "$IDLE_MS" -ge $((IDLE_PAUSE_SECS * 1000)) ]; then
        if [ "$WAS_IDLE" != true ]; then
            echo "[$(date +%H:%M)] Idle ${IDLE_PAUSE_SECS}s+. Resetting timer."
            WAS_IDLE=true
        fi
        TIMER=$WORK_TIME
        DELAY_COUNT=0
        if [ -n "$ZENITY_PID" ]; then
            kill $ZENITY_PID 2>/dev/null
            ZENITY_PID=""
            [[ -n $POPUP_RESULT_FILE ]] && rm -f "$POPUP_RESULT_FILE"
            POPUP_RESULT_FILE=""
        fi
    else
        WAS_IDLE=false
        TIMER=$((TIMER - CHECK_INTERVAL))
    fi

    if [ $TIMER -lt 0 ]; then TIMER=0; fi
done
