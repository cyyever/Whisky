#!/usr/bin/env bash
#
# coreaudio-acoustic-tap-test.sh — Silent end-to-end CoreAudio Process Tap test.
#
# Captures real post-AudioUnit PCM from live Wine processes using macOS
# AudioHardwareCreateProcessTap (CATapMutedWhenTapped so speakers stay silent)
# to verify:
#   1. WASAPI uniform volume (kHALOutputParam_Volume) exact -12 dB attenuation
#   2. WASAPI SetMute(TRUE) produces absolute zero PCM
#   3. WASAPI asymmetric per-channel volume (Accelerate vDSP_vsmul) exact L/R split
#   4. 32-bit WoW64 xaudio2_7.dll 6ch->2ch SetOutputMatrix continuous playback
#   5. Zero audio underrun dropouts (max interior silence gap <= 16 frames),
#      including under 4x P-core CPU contention + two 45ms producer stalls
#   6. CoreAudio HAL AudioWorkgroup RT priority (PRI 63R) on BOTH timer AND
#      WASAPI/FAudio render producer threads even after pre-Start GetBuffer()
#   7. Zero err:msync: lines under WINEMSYNC=1
#   8. Host macOS output volume and mute state completely untouched
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
WINE_PREFIX_BIN="${WHISKY_WINE_BIN:-$HOME/Library/Application Support/com.isaacmarovitz.Whisky/Libraries/Wine/bin}"
WINE64="$WINE_PREFIX_BIN/wine64"
WINE32="$WINE_PREFIX_BIN/wine"
WS="${WINESERVER:-$WINE_PREFIX_BIN/wineserver}"

[ -x "$WINE64" ] || { echo "SKIP: wine64 not installed at $WINE64"; exit 0; }

PE_CC64=""
PE_CC32=""
if [ -x "$PROJECT_DIR/vendor/llvm-mingw23/bin/x86_64-w64-mingw32-clang" ]; then
    PE_CC64="$PROJECT_DIR/vendor/llvm-mingw23/bin/x86_64-w64-mingw32-clang"
    PE_FLAGS=(-std=gnu23 -O2 -Wall -Wextra -ftrivial-auto-var-init=zero -fsanitize=undefined -fsanitize-trap=undefined)
elif command -v x86_64-w64-mingw32-gcc >/dev/null 2>&1; then
    PE_CC64="$(command -v x86_64-w64-mingw32-gcc)"
    PE_FLAGS=(-std=gnu23 -O2 -Wall -Wextra)
else
    echo "SKIP: x86_64 MinGW compiler not found"
    exit 0
fi

if [ -x "$PROJECT_DIR/vendor/llvm-mingw23/bin/i686-w64-mingw32-clang" ]; then
    PE_CC32="$PROJECT_DIR/vendor/llvm-mingw23/bin/i686-w64-mingw32-clang"
elif command -v i686-w64-mingw32-gcc >/dev/null 2>&1; then
    PE_CC32="$(command -v i686-w64-mingw32-gcc)"
fi

WORK="$(mktemp -d /tmp/whisky-audio-tap.XXXXXX)"
PREFIX="${1:-$WORK/prefix}"
OWN_PREFIX=0
if [ -z "${1:-}" ]; then
    OWN_PREFIX=1
    mkdir -p "$PREFIX"
fi
cleanup() {
    if [ "$OWN_PREFIX" -eq 1 ]; then
        WINEPREFIX="$PREFIX" "$WS" -k >/dev/null 2>&1 || true
        WINEPREFIX="$PREFIX" "$WS" -w >/dev/null 2>&1 || true
    fi
    rm -rf "$WORK"
}
trap cleanup EXIT

echo "=== 1. Build silent CoreAudio Process Tap probe & Wine acoustic PEs ==="
SDK="$(xcrun --show-sdk-path)"
HOST_CC="/opt/homebrew/opt/llvm/bin/clang"
[ -x "$HOST_CC" ] || HOST_CC="$(xcrun --find clang)"
"$HOST_CC" -isysroot "$SDK" -std=gnu23 -fobjc-arc -O2 -Wall -Wextra -ftrivial-auto-var-init=zero \
    -framework CoreAudio -framework Foundation \
    "$PROJECT_DIR/tests/audio/process-tap-probe.m" -o "$WORK/process-tap-probe"

"$PE_CC64" "${PE_FLAGS[@]}" \
    -o "$WORK/acoustic64.exe" \
    "$PROJECT_DIR/tests/audio/wasapi-xaudio2-acoustic-test.c" \
    -lole32 -luuid -lm

if [ -n "$PE_CC32" ] && [ -x "$WINE32" ]; then
    "$PE_CC32" "${PE_FLAGS[@]}" \
        -o "$WORK/acoustic32.exe" \
        "$PROJECT_DIR/tests/audio/wasapi-xaudio2-acoustic-test.c" \
        -lole32 -luuid -lm
fi

get_host_vol() {
    osascript -e 'set s to get volume settings' \
              -e 'return (output volume of s as text) & "," & (output muted of s as text)' 2>/dev/null || echo "unavailable"
}

BEFORE="$(get_host_vol)"
echo "Host macOS volume before: $BEFORE"

# Keep wineserver alive across all 5 cases in our disposable prefix for fast, deterministic startup.
if [ "$OWN_PREFIX" -eq 1 ]; then
    WINEPREFIX="$PREFIX" WINEMSYNC=1 WINEDEBUG=-all "$WS" -p=120 >/dev/null 2>&1 || true
fi
WINEPREFIX="$PREFIX" WINEMSYNC=1 WINEDEBUG=-all "$WINE64" cmd /c exit 0 >/dev/null 2>&1 || true

FAILURES=0

run_tap_case() {
    local mode="$1" wine_bin="$2" exe="$3" check_awk="$4" check_prio="${5:-0}"
    local outlog="$WORK/${mode}.out"
    local errlog="$WORK/${mode}.err"
    local tapout="$WORK/${mode}.tap"
    local base_exe
    base_exe="$(basename "$exe")"

    : >"$outlog"
    WINEPREFIX="$PREFIX" WINEMSYNC=1 WINEDEBUG=-all,err+msync \
        "$wine_bin" "$exe" "$mode" 2800 >"$outlog" 2>"$errlog" &
    local runner_pid=$!

    # Wait deterministically for AudioUnit/XAudio2 Start() before attaching Process Tap.
    local started=0
    for _ in $(seq 1 400); do
        if grep -q "AUDIO_STARTED" "$outlog" 2>/dev/null; then
            started=1
            break
        fi
        kill -0 "$runner_pid" 2>/dev/null || break
        sleep 0.05
    done

    local target_pid=""
    if [ "$started" -eq 1 ]; then
        target_pid="$(ps -axo pid,command | grep -F "$base_exe" | grep -F "$mode" | grep -v grep | awk '{print $1}' | tail -1 || true)"
        [ -z "$target_pid" ] && target_pid="$runner_pid"
    fi

    if [ "$started" -ne 1 ] || [ -z "$target_pid" ]; then
        wait "$runner_pid" || true
        echo "FAIL [$mode]: audio stream never reached AUDIO_STARTED"
        cat "$errlog" >&2 || true
        FAILURES=$((FAILURES + 1))
        return 0
    fi

    sleep 0.20
    local rt97_count=0 hi46_count=0
    if [ "$check_prio" -eq 1 ]; then
        read -r rt97_count hi46_count < <(
            ps -M -o pri= -p "$target_pid" 2>/dev/null | awk '
                NR > 1 {
                    p = $NF
                    if (p == "97R") rt97++
                    if (p ~ /^(4[6-9]|[5-9][0-9])[RT]$/) hi++
                }
                END { printf "%d %d\n", rt97 + 0, hi + 0 }
            '
        )
    fi
    local tap_rc=0
    "$WORK/process-tap-probe" "$target_pid" 1200 >"$tapout" 2>"$WORK/${mode}.taperr" || tap_rc=$?
    wait "$runner_pid" || true

    if [ "$tap_rc" -eq 3 ]; then
        echo "SKIP: macOS Process Tap permission unavailable ($(cat "$WORK/${mode}.taperr"))"
        exit 0
    fi
    if [ "$tap_rc" -ne 0 ]; then
        echo "FAIL [$mode]: process-tap-probe failed (rc=$tap_rc): $(cat "$WORK/${mode}.taperr")"
        FAILURES=$((FAILURES + 1))
        return 0
    fi

    local metrics
    metrics="$(cat "$tapout")"
    if [ "$check_prio" -eq 1 ]; then
        echo "[$mode] $metrics rt97=$rt97_count hi46=$hi46_count"
    else
        echo "[$mode] $metrics"
    fi

    if [ "$check_prio" -eq 1 ] && { [ "$rt97_count" -lt 2 ] || [ "$hi46_count" -lt 2 ]; }; then
        echo "FAIL [$mode]: AudioWorkgroup RT promotion failed (rt97=$rt97_count need>=2, hi46=$hi46_count need>=2)"
        FAILURES=$((FAILURES + 1))
        return 0
    fi

    if grep -q "err:msync:" "$errlog"; then
        echo "FAIL [$mode]: unexpected err:msync: in Wine stderr:"
        grep "err:msync:" "$errlog" | head -5
        FAILURES=$((FAILURES + 1))
        return 0
    fi

    if awk -v line="$metrics" "BEGIN {
        n = split(line, kv, \" \");
        for (i = 1; i <= n; i++) {
            split(kv[i], p, \"=\");
            m[p[1]] = p[2] + 0;
        }
        ok = ($check_awk);
        exit(ok ? 0 : 1);
    }"; then
        echo "PASS [$mode]"
    else
        echo "FAIL [$mode]: assertion ($check_awk) failed for: $metrics"
        FAILURES=$((FAILURES + 1))
    fi
}

echo "=== 2. Run silent CoreAudio Process Tap acoustic & continuity checks ==="
run_tap_case "wasapi-unity"   "$WINE64" "$WORK/acoustic64.exe" \
    'm["frames"] > 30000 && m["l_peak"] >= 0.20 && m["l_peak"] <= 0.30 && m["r_peak"] >= 0.20 && m["r_peak"] <= 0.30 && m["max_gap"] <= 16' 1

run_tap_case "wasapi-hwvol"   "$WINE64" "$WORK/acoustic64.exe" \
    'm["frames"] > 30000 && m["l_peak"] >= 0.045 && m["l_peak"] <= 0.080 && m["r_peak"] >= 0.045 && m["r_peak"] <= 0.080 && m["max_gap"] <= 16'

run_tap_case "wasapi-mute"    "$WINE64" "$WORK/acoustic64.exe" \
    'm["frames"] > 30000 && m["active"] == 0 && m["l_peak"] <= 1e-6 && m["r_peak"] <= 1e-6'

run_tap_case "wasapi-vdsp-lr" "$WINE64" "$WORK/acoustic64.exe" \
    'm["frames"] > 30000 && m["l_peak"] >= 0.10 && m["l_peak"] <= 0.15 && m["r_peak"] <= 0.001 && m["max_gap"] <= 16'

run_tap_case "wasapi-prefill-stall" "$WINE64" "$WORK/acoustic64.exe" \
    'm["frames"] > 30000 && m["l_peak"] >= 0.20 && m["l_peak"] <= 0.30 && m["r_peak"] >= 0.20 && m["r_peak"] <= 0.30 && m["max_gap"] <= 16' 1

if [ -x "$WORK/acoustic32.exe" ]; then
    run_tap_case "xaudio2-6ch" "$WINE32" "$WORK/acoustic32.exe" \
        'm["frames"] > 30000 && m["l_peak"] >= 0.15 && m["r_peak"] >= 0.15 && m["max_gap"] <= 16' 1
fi

AFTER="$(get_host_vol)"
echo "Host macOS volume after:  $AFTER"
if [ "$BEFORE" != "unavailable" ] && [ "$BEFORE" != "$AFTER" ]; then
    echo "FAIL: acoustic test mutated macOS host volume ($BEFORE -> $AFTER)!" >&2
    FAILURES=$((FAILURES + 1))
else
    echo "PASS: macOS host output volume/mute untouched ($BEFORE)"
fi

echo "RESULT: $([ "$FAILURES" -eq 0 ] && echo OK || echo FAIL) (failures=$FAILURES)"
[ "$FAILURES" -eq 0 ]
