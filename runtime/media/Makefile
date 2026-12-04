# Flagon Media Engine — C++26 + RAII FFmpeg transform & decoder library.
# Exports a pure C ABI (flagon_media.h) and links statically into winedmo.so.

ifeq ($(origin CXX),default)
CXX         := ../../build/clang23-macos-bin/clangxx23-macos-x86_64
endif
AR          := ar
MINGW_DIR   ?= ../../vendor/llvm-mingw23/bin
MINGW_I386_CXX   ?= $(MINGW_DIR)/i686-w64-mingw32-clang++
MINGW_I386_AR    ?= $(MINGW_DIR)/i686-w64-mingw32-ar
MINGW_X86_64_CXX ?= $(MINGW_DIR)/x86_64-w64-mingw32-clang++
MINGW_X86_64_AR  ?= $(MINGW_DIR)/x86_64-w64-mingw32-ar
FFMPEG_DIR  ?= ../../vendor/ffmpeg-x86
OUT         ?= build

CXX26_FLAGS := -std=c++26 -fno-exceptions -fno-rtti -Wall -Wextra -Werror
LIB_FLAGS   := $(CXX26_FLAGS) -O2 -fPIC -march=x86-64-v3 -mprefer-vector-width=128 -fvisibility=hidden
PE_I386_FLAGS   := $(CXX26_FLAGS) -O2 -msse2 -mfpmath=sse
PE_X86_64_FLAGS := $(CXX26_FLAGS) -O2
SAN_FLAGS   := $(CXX26_FLAGS) -O1 -g -fsanitize=address,undefined -fno-omit-frame-pointer

FFMPEG_INC  := -I$(FFMPEG_DIR)/include
FFMPEG_LIBS := -L$(FFMPEG_DIR)/lib -Wl,-rpath,$(abspath $(FFMPEG_DIR)/lib) \
               -lavcodec -lswscale -lswresample -lavutil

LIB_SRCS    := transform.cpp decoder.cpp
LIB_OBJS    := $(OUT)/transform.o $(OUT)/decoder.o
SAN_OBJS    := $(OUT)/transform-san.o $(OUT)/decoder-san.o

.PHONY: all lib wmqueue test clean

all: lib

lib: $(OUT)/libflagon_media.a

wmqueue: $(OUT)/libflagon_wmqueue-i386.a $(OUT)/libflagon_wmqueue-x86_64.a

$(OUT):
	mkdir -p $(OUT)

$(OUT)/transform.o: transform.cpp flagon_media.h ffmpeg_raii.hpp | $(OUT)
	$(CXX) $(LIB_FLAGS) -I. $(FFMPEG_INC) -c transform.cpp -o $@

$(OUT)/decoder.o: decoder.cpp flagon_media.h ffmpeg_raii.hpp | $(OUT)
	$(CXX) $(LIB_FLAGS) -I. $(FFMPEG_INC) -c decoder.cpp -o $@

$(OUT)/libflagon_media.a: $(LIB_OBJS)
	$(AR) rcs $@ $^

$(OUT)/wm_queue-i386.o: wm_queue.cpp wm_queue.h | $(OUT)
	$(MINGW_I386_CXX) $(PE_I386_FLAGS) -I. -c wm_queue.cpp -o $@

$(OUT)/libflagon_wmqueue-i386.a: $(OUT)/wm_queue-i386.o
	$(MINGW_I386_AR) rcs $@ $^

$(OUT)/wm_queue-x86_64.o: wm_queue.cpp wm_queue.h | $(OUT)
	$(MINGW_X86_64_CXX) $(PE_X86_64_FLAGS) -I. -c wm_queue.cpp -o $@

$(OUT)/libflagon_wmqueue-x86_64.a: $(OUT)/wm_queue-x86_64.o
	$(MINGW_X86_64_AR) rcs $@ $^

$(OUT)/transform-san.o: transform.cpp flagon_media.h ffmpeg_raii.hpp | $(OUT)
	$(CXX) $(SAN_FLAGS) -I. $(FFMPEG_INC) -c transform.cpp -o $@

$(OUT)/decoder-san.o: decoder.cpp flagon_media.h ffmpeg_raii.hpp | $(OUT)
	$(CXX) $(SAN_FLAGS) -I. $(FFMPEG_INC) -c decoder.cpp -o $@

$(OUT)/wm_queue-san.o: wm_queue.cpp wm_queue.h | $(OUT)
	$(CXX) $(SAN_FLAGS) -I. -c wm_queue.cpp -o $@

$(OUT)/test_media: test_media.cpp $(SAN_OBJS) flagon_media.h | $(OUT)
	$(CXX) $(SAN_FLAGS) -I. test_media.cpp $(SAN_OBJS) $(FFMPEG_LIBS) -o $@

$(OUT)/test_wm_queue: test_wm_queue.cpp $(OUT)/wm_queue-san.o wm_queue.h | $(OUT)
	$(CXX) $(SAN_FLAGS) -I. test_wm_queue.cpp $(OUT)/wm_queue-san.o -o $@

test: $(OUT)/test_media $(OUT)/test_wm_queue
	arch -x86_64 $(OUT)/test_media
	arch -x86_64 $(OUT)/test_wm_queue

clean:
	rm -rf $(OUT)
