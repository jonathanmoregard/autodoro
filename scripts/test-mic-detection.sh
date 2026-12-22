#!/usr/bin/env bash
# Tests meeting detection and mic_exclude filtering by running the real block
# between the mic-detection markers in autodoro.sh against a stubbed `pactl`.
# A copy of the logic would miss bugs in how the excludes reach python3.

set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

SNIPPET="$TMP/detect.sh"
awk '/# --- BEGIN mic-detection ---/{f=1;next} /# --- END mic-detection ---/{f=0} f' \
    "$REPO_DIR/autodoro.sh" > "$SNIPPET"
[ -s "$SNIPPET" ] || { echo "FAIL: could not extract mic-detection block from autodoro.sh" >&2; exit 1; }

mkdir -p "$TMP/bin"
cat > "$TMP/bin/pactl" <<'STUB'
#!/usr/bin/env bash
cat "$AUTODORO_TEST_FIXTURE"
STUB
chmod +x "$TMP/bin/pactl"
PATH="$TMP/bin:$PATH"

FIXTURE="$TMP/fixture"
export AUTODORO_TEST_FIXTURE="$FIXTURE"

# Emit a pactl-shaped source-output block. Args: name [binary] [node]
sink_block() {
    local n=1
    printf 'Source Output #%s\n\tDriver: PipeWire\n\tProperties:\n' "$n"
    printf '\t\tapplication.name = "%s"\n' "$1"
    [ -n "${2:-}" ] && printf '\t\tapplication.process.binary = "%s"\n' "$2"
    [ -n "${3:-}" ] && printf '\t\tnode.name = "%s"\n' "$3"
    printf '\n'
}

# Run the extracted block with the given excludes; echo MIC_IN_USE.
# AUTODORO_EXCLUDES is not set here: publishing it is part of the code under
# test.
detect() {
    MIC_EXCLUDE_PATTERNS=("$@")
    unset AUTODORO_EXCLUDES
    MIC_IN_USE=""
    # bash <4.4 fails under set -u on an empty "${arr[@]}", and autodoro.sh
    # itself does not run under set -u.
    set +u
    # shellcheck disable=SC1090
    source "$SNIPPET"
    set -u
    printf '%s' "$MIC_IN_USE"
}

assert_eq() {
    local name="$1" actual="$2" expected="$3"
    if [ "$actual" != "$expected" ]; then
        echo "FAIL: $name expected=[$expected] actual=[$actual]" >&2
        exit 1
    fi
    echo "  ok $name=[$actual]"
}

# Cinnamon's volume applet holds a mic source-output indefinitely.
echo "=== Scenario A: excluded app is not a meeting ==="
sink_block "cinnamon" "cinnamon" "cinnamon" > "$FIXTURE"
assert_eq "A.cinnamon_excluded" "$(detect cinnamon)" ""

echo "=== Scenario B: non-excluded app is a meeting ==="
sink_block "ZOOM VoiceEngine" "zoom" "zoom-input" > "$FIXTURE"
assert_eq "B.zoom_detected" "$(detect cinnamon)" "yes|ZOOM VoiceEngine"

echo "=== Scenario C: excluded stream does not mask a real meeting ==="
{ sink_block "cinnamon" "cinnamon" "cinnamon"
  sink_block "ZOOM VoiceEngine" "zoom" "zoom-input"; } > "$FIXTURE"
assert_eq "C.zoom_wins" "$(detect cinnamon)" "yes|ZOOM VoiceEngine"

echo "=== Scenario D: no source-outputs ==="
: > "$FIXTURE"
assert_eq "D.no_streams" "$(detect cinnamon)" ""

echo "=== Scenario E: empty exclude list detects everything ==="
sink_block "cinnamon" "cinnamon" "cinnamon" > "$FIXTURE"
assert_eq "E.no_excludes" "$(detect)" "yes|cinnamon"

echo "=== Scenario F: case-insensitive match ==="
sink_block "Cinnamon" "cinnamon" "cinnamon" > "$FIXTURE"
assert_eq "F.case_insensitive" "$(detect CINNAMON)" ""

echo "=== Scenario G: exclude matches on process binary ==="
sink_block "WhisperWriter" "whisper-writer" "capture-1" > "$FIXTURE"
assert_eq "G.binary_match" "$(detect whisper-writer)" ""

echo "=== Scenario H: exclude matches on node.name ==="
sink_block "SomeApp" "someapp" "alsa_input.monitor-probe" > "$FIXTURE"
assert_eq "H.node_match" "$(detect monitor-probe)" ""

echo "=== Scenario I: multiple exclude patterns ==="
{ sink_block "cinnamon" "cinnamon" "cinnamon"
  sink_block "WhisperWriter" "whisper-writer" "capture-1"; } > "$FIXTURE"
assert_eq "I.multi_exclude" "$(detect cinnamon whisper-writer)" ""

echo "=== ALL PASS ==="
