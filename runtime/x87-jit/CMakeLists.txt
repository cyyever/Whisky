# Standalone C++26 x87-to-SSE2 translator library exporting a C API (x87-jit.h).
# Built with -std=c++26 -fno-exceptions -fno-rtti so both the static archive and
# whisky_x87jit.dll link with zero C++ runtime dependency.

set(_out "${CMAKE_CURRENT_BINARY_DIR}")
set(FLAGON_X87JIT_HOST_LIB "${_out}/libx87jit-host.a"  PARENT_SCOPE)
set(FLAGON_X87JIT_I386_LIB "${_out}/libx87jit-i386.a"  PARENT_SCOPE)
set(FLAGON_X87JIT_DLL      "${_out}/whisky_x87jit.dll" PARENT_SCOPE)

set(_cxx26_host -std=c++26 ${FLAGON_C_OPT_FLAGS} -fno-exceptions -fno-rtti -fvisibility=hidden -fvisibility-inlines-hidden -Wall -Wextra -Werror)
set(_cxx26_i386 ${_cxx26_host} ${FLAGON_I386_ARCH_FLAGS} -ftrivial-auto-var-init=zero -ffunction-sections -fdata-sections)

# --- Host static library (for native tests/fuzzers) ---
foreach(_src decode block scan)
    add_custom_command(
        OUTPUT "${_out}/${_src}-host.o"
        COMMAND "${FLAGON_HOST_CXX}" ${_cxx26_host} "-I${CMAKE_CURRENT_SOURCE_DIR}"
                -c "${CMAKE_CURRENT_SOURCE_DIR}/${_src}.cpp" -o "${_out}/${_src}-host.o"
        DEPENDS
            "${CMAKE_CURRENT_SOURCE_DIR}/${_src}.cpp"
            "${CMAKE_CURRENT_SOURCE_DIR}/ir.h"
            "${CMAKE_CURRENT_SOURCE_DIR}/x87-jit.h"
        VERBATIM
    )
endforeach()

add_custom_command(
    OUTPUT "${_out}/libx87jit-host.a"
    COMMAND "${FLAGON_AR}" rcs "${_out}/libx87jit-host.a"
            "${_out}/decode-host.o" "${_out}/block-host.o" "${_out}/scan-host.o"
    DEPENDS "${_out}/decode-host.o" "${_out}/block-host.o" "${_out}/scan-host.o"
    VERBATIM
)

# --- 32-bit Windows PE (i686 llvm-mingw23) archive & DLL ---
set(_i386_objs "")
foreach(_src decode jit block scan)
    set(_obj "${_out}/${_src}-i386.o")
    list(APPEND _i386_objs "${_obj}")
    add_custom_command(
        OUTPUT "${_obj}"
        COMMAND "${FLAGON_LLVM_MINGW_BIN}/i686-w64-mingw32-clang++" ${_cxx26_i386}
                "-I${CMAKE_CURRENT_SOURCE_DIR}"
                -c "${CMAKE_CURRENT_SOURCE_DIR}/${_src}.cpp" -o "${_obj}"
        DEPENDS
            "${CMAKE_CURRENT_SOURCE_DIR}/${_src}.cpp"
            "${CMAKE_CURRENT_SOURCE_DIR}/ir.h"
            "${CMAKE_CURRENT_SOURCE_DIR}/x87-jit.h"
        VERBATIM
    )
endforeach()

add_custom_command(
    OUTPUT "${_out}/libx87jit-i386.a"
    COMMAND "${FLAGON_LLVM_MINGW_BIN}/i686-w64-mingw32-ar" rcs "${_out}/libx87jit-i386.a" ${_i386_objs}
    DEPENDS ${_i386_objs}
    VERBATIM
)

set(_x87_strip_cmd "")
if(FLAGON_STRIP_BINARIES)
    set(_x87_strip_cmd COMMAND "${FLAGON_LLVM_MINGW_BIN}/llvm-strip" --strip-unneeded "${_out}/whisky_x87jit.dll")
endif()

add_custom_command(
    OUTPUT "${_out}/whisky_x87jit.dll"
    COMMAND "${FLAGON_LLVM_MINGW_BIN}/i686-w64-mingw32-clang"
            -shared ${FLAGON_C_OPT_FLAGS} -Wl,--kill-at -Wl,--gc-sections
            -o "${_out}/whisky_x87jit.dll"
            ${_i386_objs}
            "${CMAKE_CURRENT_SOURCE_DIR}/whisky_x87jit.def"
            -lkernel32
    ${_x87_strip_cmd}
    DEPENDS ${_i386_objs} "${CMAKE_CURRENT_SOURCE_DIR}/whisky_x87jit.def"
    COMMENT "Linking whisky_x87jit.dll (i386 PE C++26, ${CMAKE_BUILD_TYPE})"
    VERBATIM
)

add_custom_target(x87-jit
    DEPENDS "${_out}/libx87jit-host.a" "${_out}/libx87jit-i386.a" "${_out}/whisky_x87jit.dll"
)
