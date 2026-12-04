# Flagon Media Engine — C++26 + RAII FFmpeg transform & decoder library.
# Exports a pure C ABI (flagon_media.h) and links statically into winedmo.so.

ifeq ($(origin CXX),default)
CXX         := ../../build/clang23-macos-bin/clangxx23-macos-x86_64
endif
AR          := ar
FFMPEG_DIR  ?= ../../vendor/ffmpeg-x86
OUT         ?= build

CXX26_FLAGS := -std=c++26 -fno-exceptions -fno-rtti -Wall -Wextra -Werror
LIB_FLAGS   := $(CXX26_FLAGS) -O2 -fPIC -march=x86-64-v3 -mprefer-vector-width=128 -fvisibility=hidden
SAN_FLAGS   := $(CXX26_FLAGS) -O1 -g -fsanitize=address,undefined -fno-omit-frame-pointer

FFMPEG_INC  := -I$(FFMPEG_DIR)/include
FFMPEG_LIBS := -L$(FFMPEG_DIR)/lib -Wl,-rpath,$(abspath $(FFMPEG_DIR)/lib) \
               -lavcodec -lswscale -lswresample -lavutil

LIB_SRCS    := transform.cpp decoder.cpp
LIB_OBJS    := $(OUT)/transform.o $(OUT)/decoder.o
SAN_OBJS    := $(OUT)/transform-san.o $(OUT)/decoder-san.o

.PHONY: all lib test clean

all: lib

lib: $(OUT)/libflagon_media.a

$(OUT):
	mkdir -p $(OUT)

$(OUT)/transform.o: transform.cpp flagon_media.h ffmpeg_raii.hpp | $(OUT)
	$(CXX) $(LIB_FLAGS) -I. $(FFMPEG_INC) -c transform.cpp -o $@

$(OUT)/decoder.o: decoder.cpp flagon_media.h ffmpeg_raii.hpp | $(OUT)
	$(CXX) $(LIB_FLAGS) -I. $(FFMPEG_INC) -c decoder.cpp -o $@

$(OUT)/libflagon_media.a: $(LIB_OBJS)
	$(AR) rcs $@ $^

$(OUT)/transform-san.o: transform.cpp flagon_media.h ffmpeg_raii.hpp | $(OUT)
	$(CXX) $(SAN_FLAGS) -I. $(FFMPEG_INC) -c transform.cpp -o $@

$(OUT)/decoder-san.o: decoder.cpp flagon_media.h ffmpeg_raii.hpp | $(OUT)
	$(CXX) $(SAN_FLAGS) -I. $(FFMPEG_INC) -c decoder.cpp -o $@

$(OUT)/test_media: test_media.cpp $(SAN_OBJS) flagon_media.h | $(OUT)
	$(CXX) $(SAN_FLAGS) -I. test_media.cpp $(SAN_OBJS) $(FFMPEG_LIBS) -o $@

test: $(OUT)/test_media
	arch -x86_64 $(OUT)/test_media

clean:
	rm -rf $(OUT)
