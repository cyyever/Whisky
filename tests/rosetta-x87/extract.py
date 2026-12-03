"""Extract a known, relocation-free filter into an offline test harness.

No executable bytes are shipped with the test. Refuse unknown versions instead
of applying instruction patterns at guessed offsets. Never write the input.
"""

import hashlib
import json
from pathlib import Path
import struct
import sys


def extract_code(data):
    """Validate file-backed i386 code; the digest gates the exact instruction set."""
    if len(data) < 64 or data[:2] != b"MZ":
        raise ValueError("Not a PE executable")
    pe = struct.unpack_from("<I", data, 0x3C)[0]
    if pe < 64 or pe + 24 > len(data) or data[pe : pe + 4] != b"PE\0\0":
        raise ValueError("Truncated or invalid PE header")
    machine, count = struct.unpack_from("<HH", data, pe + 4)
    if machine != 0x14C:
        raise ValueError("Expected an i386 executable")
    optional_size = struct.unpack_from("<H", data, pe + 20)[0]
    table = pe + 24 + optional_size
    if optional_size < 96 or not count or table + count * 40 > len(data):
        raise ValueError("Truncated PE optional header or section table")
    if struct.unpack_from("<H", data, pe + 24)[0] != 0x10B:
        raise ValueError("Expected a PE32 optional header")
    rva, size = 0x3485D0, 115
    code = None
    for index in range(count):
        section = table + index * 40
        _, address, raw_size, raw = struct.unpack_from("<IIII", data, section + 8)
        flags = struct.unpack_from("<I", data, section + 36)[0]
        if address <= rva and rva + size <= address + raw_size:
            if not flags & 0x20000000 or raw + raw_size > len(data):
                raise ValueError("Filter section is not executable or is truncated")
            code = data[raw + rva - address : raw + rva - address + size]
            break
    expected = "5fde553b0b733847b91f09af7b55883d96cb5f5ff20ccb4bcb6327dce67115c5"
    if code is None or hashlib.sha256(code).hexdigest() != expected:
        raise ValueError("Unknown filter bytes; refusing translation")

    return code


def main():
    if len(sys.argv) != 3:
        raise ValueError("Usage: extract.py SSFIV.exe output-directory")
    executable, output = map(Path, sys.argv[1:])
    if executable.resolve() in {
        (output / name).resolve()
        for name in ("original.h", "copy-only.h", "provenance.json")
    }:
        raise ValueError("Output would overwrite the input executable")
    data = executable.read_bytes()
    code = extract_code(data)
    # Two stack-neutral float-copy pairs; this variant measures only movement
    # overhead. The complete arithmetic translation is in filter.S.
    pairs = [
        ("d9 41 78 d9 59 7c", "f3 0f 10 59 78 f3 0f 11 59 7c"),
        ("d9 41 34 d9 59 38", "f3 0f 10 59 34 f3 0f 11 59 38"),
    ]
    copies = code
    for source, target in pairs:
        source, target = bytes.fromhex(source), bytes.fromhex(target)
        if copies.count(source) != 1:
            raise ValueError("Unexpected copy-pattern match count")
        copies = copies.replace(source, target)
    output.mkdir(parents=True, exist_ok=True)
    for filename, name, content in [
        ("original.h", "original_code", code),
        ("copy-only.h", "copy_only_code", copies),
    ]:
        values = ",".join(hex(byte) for byte in content)
        (output / filename).write_text(
            f"static const unsigned char {name}[] = {{{values}}};\n"
        )
    (output / "provenance.json").write_text(
        json.dumps(
            {
                "exe_sha256": hashlib.sha256(data).hexdigest(),
                "rva": "0x3485d0",
                "size": len(code),
                "code_sha256": hashlib.sha256(code).hexdigest(),
            },
            indent=2,
        ) + "\n"
    )


if __name__ == "__main__":
    try:
        main()
    except (ValueError, OSError) as error:
        sys.exit(str(error))
