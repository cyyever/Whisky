"""Malformed input tests need no game files; no proprietary bytes are stored."""
import struct
import unittest
from extract import extract_code


def pe_image():
    data = bytearray(512 + 115)
    data[:2] = b"MZ"
    struct.pack_into("<I", data, 60, 64)
    data[64:68] = b"PE\0\0"
    struct.pack_into("<HH", data, 68, 0x14C, 1)
    struct.pack_into("<H", data, 84, 96)
    struct.pack_into("<H", data, 88, 0x10B)
    struct.pack_into("<IIII", data, 192, 115, 0x3485D0, 115, 512)
    struct.pack_into("<I", data, 220, 0x60000020)
    data[512:] = b"\x90" * 115
    return data


class ExtractionTests(unittest.TestCase):
    def test_truncation(self):
        data = pe_image()
        for size in (0, 2, 63, 64, 87, 100, 183, 223, 512, len(data) - 1):
            with self.subTest(size=size), self.assertRaises(ValueError):
                extract_code(data[:size])

    def test_wrong_architecture(self):
        data = pe_image()
        struct.pack_into("<H", data, 68, 0x8664)
        with self.assertRaisesRegex(ValueError, "i386"):
            extract_code(data)

    def test_non_executable_section(self):
        data = pe_image()
        struct.pack_into("<I", data, 220, 0x40000040)
        with self.assertRaisesRegex(ValueError, "not executable"):
            extract_code(data)

    def test_unknown_code(self):
        with self.assertRaisesRegex(ValueError, "Unknown filter"):
            extract_code(pe_image())

    def test_section_outside_file(self):
        data = pe_image()
        struct.pack_into("<I", data, 204, 0xFFFFFF00)
        with self.assertRaisesRegex(ValueError, "truncated"):
            extract_code(data)


if __name__ == "__main__":
    unittest.main()
