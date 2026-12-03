# Standalone C++26 x87-to-SSE2 translator library exporting a C API (x87-jit.h).
# Built with -std=c++26 -fno-exceptions -fno-rtti so libx87jit.a links cleanly
# into pure C callers (including Wine DLLs) with zero C++ runtime dependency.

HOST_CXX     ?= clang++
HOST_AR      ?= ar
MINGW_PREFIX ?= ../../vendor/llvm-mingw23/bin/i686-w64-mingw32-
MINGW_CXX    ?= $(MINGW_PREFIX)clang++
MINGW_AR     ?= $(MINGW_PREFIX)ar

OUT ?= build
CXX26_FLAGS := -std=c++26 -O2 -fno-exceptions -fno-rtti -Wall -Wextra -Werror

.PHONY: all host win32 dll clean

all: host win32 dll

host: $(OUT)/libx87jit-host.a

win32: $(OUT)/libx87jit-i386.a

dll: $(OUT)/whisky_x87jit.dll

$(OUT):
	mkdir -p $(OUT)

$(OUT)/decode-host.o: decode.cpp ir.h | $(OUT)
	$(HOST_CXX) $(CXX26_FLAGS) -I. -c decode.cpp -o $@

$(OUT)/block-host.o: block.cpp x87-jit.h | $(OUT)
	$(HOST_CXX) $(CXX26_FLAGS) -I. -c block.cpp -o $@

$(OUT)/scan-host.o: scan.cpp x87-jit.h | $(OUT)
	$(HOST_CXX) $(CXX26_FLAGS) -I. -c scan.cpp -o $@

$(OUT)/libx87jit-host.a: $(OUT)/decode-host.o $(OUT)/block-host.o $(OUT)/scan-host.o
	$(HOST_AR) rcs $@ $^

$(OUT)/decode-i386.o: decode.cpp ir.h | $(OUT)
	$(MINGW_CXX) $(CXX26_FLAGS) -msse2 -mfpmath=sse -I. -c decode.cpp -o $@

$(OUT)/jit-i386.o: jit.cpp ir.h x87-jit.h | $(OUT)
	$(MINGW_CXX) $(CXX26_FLAGS) -msse2 -mfpmath=sse -I. -c jit.cpp -o $@

$(OUT)/block-i386.o: block.cpp x87-jit.h | $(OUT)
	$(MINGW_CXX) $(CXX26_FLAGS) -msse2 -mfpmath=sse -I. -c block.cpp -o $@

$(OUT)/scan-i386.o: scan.cpp x87-jit.h | $(OUT)
	$(MINGW_CXX) $(CXX26_FLAGS) -msse2 -mfpmath=sse -I. -c scan.cpp -o $@

$(OUT)/libx87jit-i386.a: $(OUT)/decode-i386.o $(OUT)/jit-i386.o $(OUT)/block-i386.o $(OUT)/scan-i386.o
	$(MINGW_AR) rcs $@ $^

$(OUT)/whisky_x87jit.dll: $(OUT)/decode-i386.o $(OUT)/jit-i386.o $(OUT)/block-i386.o $(OUT)/scan-i386.o whisky_x87jit.def
	$(MINGW_PREFIX)clang -shared -O2 -Wl,--kill-at -o $@ $(OUT)/decode-i386.o $(OUT)/jit-i386.o $(OUT)/block-i386.o $(OUT)/scan-i386.o whisky_x87jit.def -lkernel32

clean:
	rm -rf $(OUT)
