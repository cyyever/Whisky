#!/usr/bin/env bash
# Offline x87 pattern translation experiment; never patches a game process.
# Usage: bash tests/rosetta-x87/run.sh /path/to/SSFIV.exe [bottle]
set -euo pipefail
PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
source "$PROJECT_DIR/scripts/lib/common.sh"
source "$PROJECT_DIR/tests/lib/bottles.sh"
if [ "$#" -lt 1 ]; then
    echo "Usage: $0 /path/to/SSFIV.exe [bottle]" >&2
    exit 2
fi
executable="$1"
shift
select_bottles "$@"
src="$PROJECT_DIR/tests/rosetta-x87"
out=$(mktemp -d "${TMPDIR:-/private/tmp}/whisky-x87.XXXXXX")
echo "Artifacts: $out"
python3 -B "$src/test_extract.py"
python3 -B "$src/extract.py" "$executable" "$out"
i686-w64-mingw32-gcc -O2 -Wall -Wextra -Werror -msse2 -mfpmath=sse -I"$out" \
    "$src/filter-test.c" "$src/filter.S" "$src/abi.S" \
    -o "$out/filter-test.exe"
eval "$(bottle_shellenv "${bottles[0]}")"
WINEDEBUG=-all wine "$out/filter-test.exe" | tee "$out/results.log"
