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
#   4. scripts/lib/common.sh enforces -ftrivial-auto-var-init=zero and -std=gnu23.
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

echo "=== 2. Check patches/proton-wine/ added lines for typed memset(..., 0, sizeof(...)) ==="
PATCH_HITS="$(grep -rnE '^\+.*memset\([^,]+,[[:space:]]*0[[:space:]]*,[[:space:]]*sizeof\(' \
    "$PROJECT_DIR/patches/proton-wine" --include='*.patch' 2>/dev/null \
    | grep -vE 'YMMH_sig\(' || true)"
if [ -n "$PATCH_HITS" ]; then
    echo "FAIL: found typed zero-init memset in patches/proton-wine/ (use C23 = {} or (T){}):"
    echo "$PATCH_HITS"
    FAILURES=$((FAILURES + 1))
else
    echo "PASS: 0 typed zero-init memset calls in patches/proton-wine/ added lines"
fi

echo "=== 3. Check tests/, scripts/, and patches/proton-wine/ for legacy C99 = {0} ==="
LEGACY_INIT="$(grep -rnE '=[[:space:]]*\{[[:space:]]*0[[:space:]]*\}' \
    "$PROJECT_DIR/tests" "$PROJECT_DIR/scripts" \
    --include='*.c' --include='*.h' --include='*.m' 2>/dev/null || true)"
PATCH_LEGACY_INIT="$(grep -rnE '^\+.*=[[:space:]]*\{[[:space:]]*0[[:space:]]*\}' \
    "$PROJECT_DIR/patches/proton-wine" --include='*.patch' 2>/dev/null || true)"
if [ -n "$LEGACY_INIT" ] || [ -n "$PATCH_LEGACY_INIT" ]; then
    echo "FAIL: found legacy C99 '= {0}' (use C23 '= {}'):"
    [ -n "$LEGACY_INIT" ] && echo "$LEGACY_INIT"
    [ -n "$PATCH_LEGACY_INIT" ] && echo "$PATCH_LEGACY_INIT"
    FAILURES=$((FAILURES + 1))
else
    echo "PASS: 0 legacy C99 '= {0}' initializers in tests/, scripts/, and patches/proton-wine/"
fi

echo "=== 4. Check compiler hardening flags in scripts/lib/common.sh & build-kosmickrisp-x86.sh ==="
COMMON="$PROJECT_DIR/scripts/lib/common.sh"
KK_BUILD="$PROJECT_DIR/scripts/build-kosmickrisp-x86.sh"
if grep -q -- '-ftrivial-auto-var-init=zero' "$COMMON" \
   && grep -q -- 'clang23-macos-x86_64' "$COMMON" \
   && grep -q -- '-std=gnu23' "$COMMON"; then
    echo "PASS: scripts/lib/common.sh enforces -std=gnu23 and -ftrivial-auto-var-init=zero"
else
    echo "FAIL: scripts/lib/common.sh missing -std=gnu23 or -ftrivial-auto-var-init=zero"
    FAILURES=$((FAILURES + 1))
fi
if grep -q -- '-Dc_std=gnu23' "$KK_BUILD" && grep -q -- '-Dcpp_std=c++26' "$KK_BUILD"; then
    echo "PASS: scripts/build-kosmickrisp-x86.sh enforces -Dc_std=gnu23 and -Dcpp_std=c++26"
else
    echo "FAIL: scripts/build-kosmickrisp-x86.sh missing -Dc_std=gnu23 or -Dcpp_std=c++26"
    FAILURES=$((FAILURES + 1))
fi

echo "RESULT: $([ "$FAILURES" -eq 0 ] && echo OK || echo FAIL) (failures=$FAILURES)"
[ "$FAILURES" -eq 0 ]
