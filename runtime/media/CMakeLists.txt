# Flagon Media Engine — C++26 + RAII FFmpeg transform & decoder library.
# Exports a pure C ABI (flagon_media.h) for winedmo.so and a C++26 PE queue (wm_queue.h)
# for wmvcore.dll (both i386 and x86_64).

set(_out "${CMAKE_CURRENT_SOURCE_DIR}/build")
file(MAKE_DIRECTORY "${_out}")

set(FLAGON_MEDIA_LIB          "${_out}/libflagon_media.a"        PARENT_SCOPE)
set(FLAGON_WMQUEUE_I386_LIB   "${_out}/libflagon_wmqueue-i386.a" PARENT_SCOPE)
set(FLAGON_WMQUEUE_X86_64_LIB "${_out}/libflagon_wmqueue-x86_64.a" PARENT_SCOPE)
set(FLAGON_MEDIA_TEST_BIN     "${_out}/test_media"               PARENT_SCOPE)
set(FLAGON_WMQUEUE_TEST_BIN   "${_out}/test_wm_queue"            PARENT_SCOPE)

set(_cxx26_common -std=c++26 -fno-exceptions -fno-rtti -Wall -Wextra -Werror)
set(_lib_flags ${_cxx26_common} ${FLAGON_C_OPT_FLAGS} -fPIC ${FLAGON_X86_64_ARCH_FLAGS} -fvisibility=hidden -fvisibility-inlines-hidden)
set(_san_flags ${_cxx26_common} -O1 -g -fsanitize=address,undefined -fno-omit-frame-pointer)
set(_pe_i386_flags   ${_cxx26_common} ${FLAGON_C_OPT_FLAGS} ${FLAGON_I386_ARCH_FLAGS} -ftrivial-auto-var-init=zero -ffunction-sections -fdata-sections)
set(_pe_x86_64_flags ${_cxx26_common} ${FLAGON_C_OPT_FLAGS} ${FLAGON_X86_64_ARCH_FLAGS} -ftrivial-auto-var-init=zero -ffunction-sections -fdata-sections)

set(_ffmpeg_inc "-I${FLAGON_FFMPEG_DIR}/include")
set(_ffmpeg_link
    "${FLAGON_FFMPEG_DIR}/lib/libavcodec.a"
    "${FLAGON_FFMPEG_DIR}/lib/libswscale.a"
    "${FLAGON_FFMPEG_DIR}/lib/libswresample.a"
    "${FLAGON_FFMPEG_DIR}/lib/libavutil.a"
    -lz -lm -lpthread
)

# --- Unix x86_64 static library for winedmo.so ---
add_custom_command(
    OUTPUT "${_out}/transform.o"
    COMMAND "${FLAGON_X86_CXX}" ${_lib_flags} "-I${CMAKE_CURRENT_SOURCE_DIR}" "${_ffmpeg_inc}"
            -c "${CMAKE_CURRENT_SOURCE_DIR}/transform.cpp" -o "${_out}/transform.o"
    DEPENDS
        "${CMAKE_CURRENT_SOURCE_DIR}/transform.cpp"
        "${CMAKE_CURRENT_SOURCE_DIR}/flagon_media.h"
        "${CMAKE_CURRENT_SOURCE_DIR}/ffmpeg_raii.hpp"
        "${FLAGON_FFMPEG_STAMP}"
    COMMENT "Compiling runtime/media/transform.cpp (x86_64 C++26)"
    VERBATIM
)

add_custom_command(
    OUTPUT "${_out}/decoder.o"
    COMMAND "${FLAGON_X86_CXX}" ${_lib_flags} "-I${CMAKE_CURRENT_SOURCE_DIR}" "${_ffmpeg_inc}"
            -c "${CMAKE_CURRENT_SOURCE_DIR}/decoder.cpp" -o "${_out}/decoder.o"
    DEPENDS
        "${CMAKE_CURRENT_SOURCE_DIR}/decoder.cpp"
        "${CMAKE_CURRENT_SOURCE_DIR}/flagon_media.h"
        "${CMAKE_CURRENT_SOURCE_DIR}/ffmpeg_raii.hpp"
        "${FLAGON_FFMPEG_STAMP}"
    COMMENT "Compiling runtime/media/decoder.cpp (x86_64 C++26)"
    VERBATIM
)

add_custom_command(
    OUTPUT "${_out}/libflagon_media.a"
    COMMAND "${FLAGON_AR}" rcs "${_out}/libflagon_media.a" "${_out}/transform.o" "${_out}/decoder.o"
    DEPENDS "${_out}/transform.o" "${_out}/decoder.o"
    COMMENT "Archiving libflagon_media.a"
    VERBATIM
)
add_custom_target(flagon-media DEPENDS "${_out}/libflagon_media.a")

# --- Windows PE static libraries (i386 + x86_64) for wmvcore.dll ---
add_custom_command(
    OUTPUT "${_out}/wm_queue-i386.o"
    COMMAND "${FLAGON_LLVM_MINGW_BIN}/i686-w64-mingw32-clang++" ${_pe_i386_flags}
            "-I${CMAKE_CURRENT_SOURCE_DIR}"
            -c "${CMAKE_CURRENT_SOURCE_DIR}/wm_queue.cpp" -o "${_out}/wm_queue-i386.o"
    DEPENDS
        "${CMAKE_CURRENT_SOURCE_DIR}/wm_queue.cpp"
        "${CMAKE_CURRENT_SOURCE_DIR}/wm_queue.h"
    COMMENT "Compiling runtime/media/wm_queue.cpp (i386 PE C++26)"
    VERBATIM
)
add_custom_command(
    OUTPUT "${_out}/libflagon_wmqueue-i386.a"
    COMMAND "${FLAGON_LLVM_MINGW_BIN}/i686-w64-mingw32-ar" rcs "${_out}/libflagon_wmqueue-i386.a" "${_out}/wm_queue-i386.o"
    DEPENDS "${_out}/wm_queue-i386.o"
    VERBATIM
)

add_custom_command(
    OUTPUT "${_out}/wm_queue-x86_64.o"
    COMMAND "${FLAGON_LLVM_MINGW_BIN}/x86_64-w64-mingw32-clang++" ${_pe_x86_64_flags}
            "-I${CMAKE_CURRENT_SOURCE_DIR}"
            -c "${CMAKE_CURRENT_SOURCE_DIR}/wm_queue.cpp" -o "${_out}/wm_queue-x86_64.o"
    DEPENDS
        "${CMAKE_CURRENT_SOURCE_DIR}/wm_queue.cpp"
        "${CMAKE_CURRENT_SOURCE_DIR}/wm_queue.h"
    COMMENT "Compiling runtime/media/wm_queue.cpp (x86_64 PE C++26)"
    VERBATIM
)
add_custom_command(
    OUTPUT "${_out}/libflagon_wmqueue-x86_64.a"
    COMMAND "${FLAGON_LLVM_MINGW_BIN}/x86_64-w64-mingw32-ar" rcs "${_out}/libflagon_wmqueue-x86_64.a" "${_out}/wm_queue-x86_64.o"
    DEPENDS "${_out}/wm_queue-x86_64.o"
    VERBATIM
)
add_custom_target(flagon-wmqueue
    DEPENDS "${_out}/libflagon_wmqueue-i386.a" "${_out}/libflagon_wmqueue-x86_64.a"
)

# --- ASan + UBSan unit tests ---
add_custom_command(
    OUTPUT "${_out}/transform-san.o"
    COMMAND "${FLAGON_X86_CXX}" ${_san_flags} "-I${CMAKE_CURRENT_SOURCE_DIR}" "${_ffmpeg_inc}"
            -c "${CMAKE_CURRENT_SOURCE_DIR}/transform.cpp" -o "${_out}/transform-san.o"
    DEPENDS
        "${CMAKE_CURRENT_SOURCE_DIR}/transform.cpp"
        "${CMAKE_CURRENT_SOURCE_DIR}/flagon_media.h"
        "${CMAKE_CURRENT_SOURCE_DIR}/ffmpeg_raii.hpp"
        "${FLAGON_FFMPEG_STAMP}"
    VERBATIM
)
add_custom_command(
    OUTPUT "${_out}/decoder-san.o"
    COMMAND "${FLAGON_X86_CXX}" ${_san_flags} "-I${CMAKE_CURRENT_SOURCE_DIR}" "${_ffmpeg_inc}"
            -c "${CMAKE_CURRENT_SOURCE_DIR}/decoder.cpp" -o "${_out}/decoder-san.o"
    DEPENDS
        "${CMAKE_CURRENT_SOURCE_DIR}/decoder.cpp"
        "${CMAKE_CURRENT_SOURCE_DIR}/flagon_media.h"
        "${CMAKE_CURRENT_SOURCE_DIR}/ffmpeg_raii.hpp"
        "${FLAGON_FFMPEG_STAMP}"
    VERBATIM
)
add_custom_command(
    OUTPUT "${_out}/wm_queue-san.o"
    COMMAND "${FLAGON_HOST_CXX}" ${_san_flags} "-I${CMAKE_CURRENT_SOURCE_DIR}"
            -c "${CMAKE_CURRENT_SOURCE_DIR}/wm_queue.cpp" -o "${_out}/wm_queue-san.o"
    DEPENDS
        "${CMAKE_CURRENT_SOURCE_DIR}/wm_queue.cpp"
        "${CMAKE_CURRENT_SOURCE_DIR}/wm_queue.h"
    VERBATIM
)
add_custom_command(
    OUTPUT "${_out}/test_media"
    COMMAND "${FLAGON_X86_CXX}" ${_san_flags} "-I${CMAKE_CURRENT_SOURCE_DIR}"
            "${CMAKE_CURRENT_SOURCE_DIR}/test_media.cpp"
            "${_out}/transform-san.o" "${_out}/decoder-san.o"
            ${_ffmpeg_link} -o "${_out}/test_media"
    DEPENDS
        "${CMAKE_CURRENT_SOURCE_DIR}/test_media.cpp"
        "${CMAKE_CURRENT_SOURCE_DIR}/flagon_media.h"
        "${_out}/transform-san.o"
        "${_out}/decoder-san.o"
    COMMENT "Linking runtime/media/build/test_media (ASan+UBSan)"
    VERBATIM
)
add_custom_command(
    OUTPUT "${_out}/test_wm_queue"
    COMMAND "${FLAGON_HOST_CXX}" ${_san_flags} "-I${CMAKE_CURRENT_SOURCE_DIR}"
            "${CMAKE_CURRENT_SOURCE_DIR}/test_wm_queue.cpp"
            "${_out}/wm_queue-san.o" -o "${_out}/test_wm_queue"
    DEPENDS
        "${CMAKE_CURRENT_SOURCE_DIR}/test_wm_queue.cpp"
        "${CMAKE_CURRENT_SOURCE_DIR}/wm_queue.h"
        "${_out}/wm_queue-san.o"
    COMMENT "Linking runtime/media/build/test_wm_queue (native host ASan+UBSan)"
    VERBATIM
)
add_custom_target(flagon-media-tests
    DEPENDS "${_out}/test_media" "${_out}/test_wm_queue"
)
