#!/usr/bin/env bash
#
# tests/c23-zero-init-lint.sh — Static guard enforcing C23 zero-initialization
# and automatic stack-variable zero-init hardening across Whisky.
#
# Checks:
#   1. Zero typed memset(..., 0, sizeof(...)) in tests/ and scripts/.
#   2. Zero typed memset(..., 0, sizeof(...)) in added lines of patches/proton-wine/
#      (explicitly permitting raw void * register buffers such as YMMH_sig(...)).
#   3. Zero legacy C99 `= {0}` / `= { 0 }` initializers in tests/, scripts/, and
#      added lines of patches/proton-wine/*.patch (use C23 `= {}`).
#   4. cmake/scripts/BuildProton.cmake and cmake/scripts/BuildKosmicKrisp.cmake
#      enforce -ftrivial-auto-var-init=zero, -std=gnu23, and -Dcpp_std=c++26.
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
FAILURES=0

echo "=== 1. Check tests/ & scripts/ for typed memset(..., 0, sizeof(...)) ==="
HITS="$(grep -rnE 'memset\([^,]+,[[:space:]]*0[[:space:]]*,[[:space:]]*sizeof\(' \
    "$PROJECT_DIR/tests" "$PROJECT_DIR/scripts" \
    --include='*.c' --include='*.h' --include='*.m' 2>/dev/null || true)"
if [ -n "$HITS" ]; then
    echo "FAIL: found typed zero-init memset in tests/ or scripts/ (use C23 = {} or (T){}):"
    echo "$HITS"
    FAILURES=$((FAILURES + 1))
else
    echo "PASS: 0 typed zero-init memset calls in tests/ and scripts/"
fi

WINE_BASE="a47c73f52fd7b2efafc1c560710f3a5099ae51e0"
WINE_DIFF="$(git -C "$PROJECT_DIR/vendor/proton-wine" diff "$WINE_BASE"..HEAD 2>/dev/null || true)"

echo "=== 2. Check vendor/proton-wine added lines for typed memset(..., 0, sizeof(...)) ==="
PATCH_HITS="$(printf '%s\n' "$WINE_DIFF" \
    | grep -nE '^\+.*memset\([^,]+,[[:space:]]*0[[:space:]]*,[[:space:]]*sizeof\(' \
    | grep -vE 'YMMH_sig\(' || true)"
if [ -n "$PATCH_HITS" ]; then
    echo "FAIL: found typed zero-init memset in vendor/proton-wine (use C23 = {} or (T){}):"
    echo "$PATCH_HITS"
    FAILURES=$((FAILURES + 1))
else
    echo "PASS: 0 typed zero-init memset calls in vendor/proton-wine added lines"
fi

echo "=== 3. Check tests/, scripts/, and vendor/proton-wine for legacy C99 = {0} ==="
LEGACY_INIT="$(grep -rnE '=[[:space:]]*\{[[:space:]]*0[[:space:]]*\}' \
    "$PROJECT_DIR/tests" "$PROJECT_DIR/scripts" \
    --include='*.c' --include='*.h' --include='*.m' 2>/dev/null || true)"
PATCH_LEGACY_INIT="$(printf '%s\n' "$WINE_DIFF" \
    | grep -nE '^\+.*=[[:space:]]*\{[[:space:]]*0[[:space:]]*\}' || true)"
if [ -n "$LEGACY_INIT" ] || [ -n "$PATCH_LEGACY_INIT" ]; then
    echo "FAIL: found legacy C99 '= {0}' (use C23 '= {}'):"
    [ -n "$LEGACY_INIT" ] && echo "$LEGACY_INIT"
    [ -n "$PATCH_LEGACY_INIT" ] && echo "$PATCH_LEGACY_INIT"
    FAILURES=$((FAILURES + 1))
else
    echo "PASS: 0 legacy C99 '= {0}' initializers in tests/, scripts/, and vendor/proton-wine"
fi

echo "=== 4. Check compiler hardening flags in BuildProton.cmake & BuildKosmicKrisp.cmake ==="
PROTON_BUILD="$PROJECT_DIR/cmake/scripts/BuildProton.cmake"
KK_BUILD="$PROJECT_DIR/cmake/scripts/BuildKosmicKrisp.cmake"
if grep -q -- '-ftrivial-auto-var-init=zero' "$PROTON_BUILD" \
   && grep -q -- 'clang23-macos-x86_64' "$PROTON_BUILD" \
   && grep -q -- '-std=gnu23' "$PROTON_BUILD"; then
    echo "PASS: cmake/scripts/BuildProton.cmake enforces -std=gnu23 and -ftrivial-auto-var-init=zero"
else
    echo "FAIL: cmake/scripts/BuildProton.cmake missing -std=gnu23 or -ftrivial-auto-var-init=zero"
    FAILURES=$((FAILURES + 1))
fi
if grep -q -- '-Dc_std=gnu23' "$KK_BUILD" && grep -q -- '-Dcpp_std=c++26' "$KK_BUILD"; then
    echo "PASS: cmake/scripts/BuildKosmicKrisp.cmake enforces -Dc_std=gnu23 and -Dcpp_std=c++26"
else
    echo "FAIL: cmake/scripts/BuildKosmicKrisp.cmake missing -Dc_std=gnu23 or -Dcpp_std=c++26"
    FAILURES=$((FAILURES + 1))
fi

echo "RESULT: $([ "$FAILURES" -eq 0 ] && echo OK || echo FAIL) (failures=$FAILURES)"
[ "$FAILURES" -eq 0 ]
