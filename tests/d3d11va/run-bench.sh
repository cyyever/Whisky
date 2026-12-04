#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
WINE64="${WINE64:-$HOME/Library/Application Support/dev.cyyever.Flagon/Libraries/Wine/bin/wine64}"
BOTTLE="${WINEPREFIX:-$HOME/Library/Containers/com.isaacmarovitz.Whisky/Bottles/0CD14AC6-C7D7-4981-AB34-E7EA14F860F5}"

echo "=== Building host & Wine D3D11VA benchmarks ==="
clang -O2 -ObjC -I"$ROOT" -I"$ROOT/vendor/mullion/src/winemetal" -I"$ROOT/vendor/mullion/include" \
    "$ROOT/tests/d3d11va/bench-host.m" \
    -framework Foundation -framework CoreFoundation -framework CoreMedia -framework CoreVideo -framework VideoToolbox -framework Metal -framework IOSurface \
    -o /tmp/d3d11va-bench-host

"$ROOT/vendor/llvm-mingw23/bin/x86_64-w64-mingw32-clang++" -O2 \
    "$ROOT/tests/d3d11va/d3d11va-wine-bench.cpp" -ld3d11 -ldxgi \
    -o /tmp/d3d11va-wine-bench.exe

echo "=== Running host VideoToolbox Zero-Copy vs CPU Fallback benchmark ==="
/tmp/d3d11va-bench-host

echo "=== Running end-to-end Wine x86_64 D3D11VA 1080p Async Zero-Copy benchmark ==="
WINEPREFIX="$BOTTLE" WINEDEBUG=-all "$WINE64" /tmp/d3d11va-wine-bench.exe

echo "=== Running end-to-end Wine x86_64 D3D11VA 1080p Sync Zero-Copy benchmark (MULLION_VT_SYNC=1) ==="
MULLION_VT_SYNC=1 WINEPREFIX="$BOTTLE" WINEDEBUG=-all "$WINE64" /tmp/d3d11va-wine-bench.exe

echo "=== Running end-to-end Wine x86_64 D3D11VA 1080p CPU-Fallback benchmark (MULLION_VT_NO_ZEROCOPY=1) ==="
MULLION_VT_NO_ZEROCOPY=1 WINEPREFIX="$BOTTLE" WINEDEBUG=-all "$WINE64" /tmp/d3d11va-wine-bench.exe
