# Cross-build x86_64 Wine runtime dependencies into vendor/x86-deps.
# Replaces scripts/build-x86-deps.sh.
#
# Libraries built in dependency order:
#   - GMP 6.3.0 (static, hidden)
#   - Nettle 3.10.2 (static, hidden)
#   - libtasn1 4.21.0 (static, hidden)
#   - GnuTLS 3.8.14 (static, hidden)
#   - FreeType 2.15.0 (static, hidden)
#   - SDL2 from vendor/sdl2 (static, hidden, controller/haptic subsystems only)
#   - Vulkan-Headers + Vulkan-Loader vulkan-sdk-1.4.363.0 (shared loader dylib/so)

include("${CMAKE_CURRENT_LIST_DIR}/Common.cmake")
flagon_clear_cross_env()

set(_prefix "${X86_DEPS}")
set(_work   "${BUILD_ROOT_DIR}/x86-deps")
file(MAKE_DIRECTORY "${DOWNLOADS_DIR}" "${_work}" "${_prefix}")

set(ENV{PKG_CONFIG_LIBDIR} "${_prefix}/lib/pkgconfig")

if(FLAGON_IS_MACOS)
    set(ENV{PATH} "${BREW_PREFIX}/bin:/usr/bin:/bin:/usr/sbin:/sbin")
    flagon_require_clang23_wrappers()
    flagon_link_probe()
    set(_x86_cc  "${CLANG23_BIN}/clang23-macos-x86_64")
    set(_x86_cxx "${CLANG23_BIN}/clangxx23-macos-x86_64")
    if(EXISTS "/Library/Developer/CommandLineTools/usr/bin/make")
        set(_make_bin "/Library/Developer/CommandLineTools/usr/bin/make")
    else()
        find_program(_make_bin NAMES make REQUIRED)
    endif()
    set(_host_triple  "x86_64-apple-darwin")
    set(_build_triple "aarch64-apple-darwin")
    set(_x86_ldflags          "-L${_prefix}/lib -Wl,-headerpad_max_install_names -Wl,-dead_strip -Wl,-dead_strip_dylibs")
    set(_shared_linker_flags  "-Wl,-headerpad_max_install_names -Wl,-dead_strip -Wl,-dead_strip_dylibs")
    set(_cmake_platform_args
        -DCMAKE_OSX_ARCHITECTURES=x86_64
        "-DCMAKE_OSX_DEPLOYMENT_TARGET=${MACOS_DEPLOYMENT_TARGET}"
        "-DCMAKE_INSTALL_NAME_DIR=${_prefix}/lib"
    )
    # macOS uses IOKit HID & VK_EXT_metal_surface; FreeBSD needs libusb/udev-devd & Wayland/XCB WSI.
    set(_sdl_platform_flags -DSDL_LIBUDEV=OFF -DSDL_HIDAPI_LIBUSB=OFF)
    set(_vk_wsi_flags
        -DBUILD_WSI_DIRECTFB_SUPPORT=OFF
        -DBUILD_WSI_XCB_SUPPORT=OFF
        -DBUILD_WSI_XLIB_SUPPORT=OFF
        -DBUILD_WSI_WAYLAND_SUPPORT=OFF
    )
else()
    find_program(_x86_cc   NAMES clang23 clang cc REQUIRED)
    find_program(_x86_cxx  NAMES clang++23 clang++ c++ REQUIRED)
    find_program(_make_bin NAMES gmake make REQUIRED)
    set(_host_triple  "x86_64-unknown-freebsd")
    set(_build_triple "x86_64-unknown-freebsd")
    set(_x86_ldflags         "-L${_prefix}/lib -Wl,--gc-sections")
    set(_shared_linker_flags "-Wl,--gc-sections")
    set(_cmake_platform_args "")
    set(_sdl_platform_flags "")
    set(_vk_wsi_flags -DBUILD_WSI_DIRECTFB_SUPPORT=OFF)
endif()

flagon_require_tools(cmake ninja pkg-config)

set(GMP_VER            "6.3.0")
set(GMP_SHA            "a3c2b80201b89e68616f4ad30bc66aee4927c3ce50e33929ca819d5c43538898")
set(NETTLE_VER         "3.10.2")
set(NETTLE_SHA         "fe9ff51cb1f2abb5e65a6b8c10a92da0ab5ab6eaf26e7fc2b675c45f1fb519b5")
set(LIBTASN1_VER       "4.21.0")
set(LIBTASN1_SHA       "1d8a444a223cc5464240777346e125de51d8e6abf0b8bac742ac84609167dc87")
set(GNUTLS_VER         "3.8.14")
set(GNUTLS_SHA         "7e2d258071f5db9620aa7ff34259331d004f7beafa3eb18560cfaf60acfbf02a")
set(FREETYPE_VER       "2.15.0")
set(FREETYPE_SHA       "93cd47eb719c325107f2d3cf087d06299e944c3b48a40b55537302304dea1dd5")
set(VULKAN_VER         "vulkan-sdk-1.4.363.0")
set(VULKAN_HEADERS_SHA "4a078be12bef21cfebc09d878b77a63cff9d68f899254a0b00d0e37ef73e7f7e")
set(VULKAN_LOADER_SHA  "941eff558fc74f248745fb7df367640cf89a8457f216dae498a74ae14b6ba6f7")

set(_cc_cmd  "${_x86_cc} ${X86_64_ARCH_FLAGS}")
set(_cxx_cmd "${_x86_cxx} ${X86_64_ARCH_FLAGS} -std=c++26")
set(_ccache_cmake_args "")
if(USE_CCACHE)
    set(_cc_cmd  "ccache ${_cc_cmd}")
    set(_cxx_cmd "ccache ${_cxx_cmd}")
    set(_ccache_cmake_args
        -DCMAKE_C_COMPILER_LAUNCHER=ccache
        -DCMAKE_CXX_COMPILER_LAUNCHER=ccache
    )
endif()

function(_remove_glob)
    foreach(_pat IN LISTS ARGN)
        file(GLOB _hits "${_pat}")
        if(_hits)
            file(REMOVE ${_hits})
        endif()
    endforeach()
endfunction()

function(_autotools_build src_dir)
    flagon_run(
        COMMAND ./configure
            "--host=${_host_triple}"
            "--build=${_build_triple}"
            "--prefix=${_prefix}"
            --enable-shared --disable-static
            "CC=${_cc_cmd}"
            "CXX=${_cxx_cmd}"
            "CPPFLAGS=-I${_prefix}/include"
            "LDFLAGS=${_x86_ldflags}"
            ${ARGN}
        WORKING_DIRECTORY "${src_dir}"
    )
    flagon_run(COMMAND "${_make_bin}" "-j${BUILD_JOBS}" WORKING_DIRECTORY "${src_dir}")
    flagon_run(COMMAND "${_make_bin}" install WORKING_DIRECTORY "${src_dir}")
endfunction()

function(_cmake_build src_dir build_dir)
    file(REMOVE_RECURSE "${build_dir}")
    flagon_run(
        COMMAND "${CMAKE_COMMAND}"
            -S "${src_dir}" -B "${build_dir}" -G Ninja
            "-DCMAKE_BUILD_TYPE=${CMAKE_SUB_BUILD_TYPE}"
            "-DCMAKE_C_COMPILER=${_x86_cc}"
            "-DCMAKE_CXX_COMPILER=${_x86_cxx}"
            "-DCMAKE_C_FLAGS=${X86_64_ARCH_FLAGS}"
            "-DCMAKE_CXX_FLAGS=${X86_64_ARCH_FLAGS}"
            -DCMAKE_CXX_STANDARD=26
            -DCMAKE_C_VISIBILITY_PRESET=hidden
            -DCMAKE_CXX_VISIBILITY_PRESET=hidden
            -DCMAKE_VISIBILITY_INLINES_HIDDEN=ON
            ${_cmake_platform_args}
            "-DCMAKE_INSTALL_PREFIX=${_prefix}"
            "-DCMAKE_PREFIX_PATH=${_prefix}"
            "-DCMAKE_FIND_ROOT_PATH=${_prefix}"
            "-DCMAKE_SHARED_LINKER_FLAGS=${_shared_linker_flags}"
            ${_ccache_cmake_args}
            ${ARGN}
    )
    flagon_run(COMMAND "${CMAKE_COMMAND}" --build "${build_dir}" --parallel "${BUILD_JOBS}")
    flagon_run(COMMAND "${CMAKE_COMMAND}" --install "${build_dir}")
endfunction()

# Fetch all pinned source tarballs up front (TUNA/USTC mirrors for GNU tarballs).
string(REGEX REPLACE "\\.[^.]+$" "" _gnutls_minor "${GNUTLS_VER}")
flagon_download_verified("gmp-${GMP_VER}.tar.xz" "${GMP_SHA}"
    "https://mirrors.tuna.tsinghua.edu.cn/gnu/gmp/gmp-${GMP_VER}.tar.xz"
    "https://mirrors.ustc.edu.cn/gnu/gmp/gmp-${GMP_VER}.tar.xz")
flagon_download_verified("nettle-${NETTLE_VER}.tar.gz" "${NETTLE_SHA}"
    "https://mirrors.tuna.tsinghua.edu.cn/gnu/nettle/nettle-${NETTLE_VER}.tar.gz"
    "https://mirrors.ustc.edu.cn/gnu/nettle/nettle-${NETTLE_VER}.tar.gz")
flagon_download_verified("libtasn1-${LIBTASN1_VER}.tar.gz" "${LIBTASN1_SHA}"
    "https://mirrors.tuna.tsinghua.edu.cn/gnu/libtasn1/libtasn1-${LIBTASN1_VER}.tar.gz"
    "https://mirrors.ustc.edu.cn/gnu/libtasn1/libtasn1-${LIBTASN1_VER}.tar.gz")
flagon_download_verified("gnutls-${GNUTLS_VER}.tar.xz" "${GNUTLS_SHA}"
    "https://www.gnupg.org/ftp/gcrypt/gnutls/v${_gnutls_minor}/gnutls-${GNUTLS_VER}.tar.xz")
flagon_download_verified("freetype-${FREETYPE_VER}.tar.xz" "${FREETYPE_SHA}"
    "https://downloads.sourceforge.net/project/freetype/freetype2/${FREETYPE_VER}/freetype-${FREETYPE_VER}.tar.xz")
flagon_download_verified("Vulkan-Headers-${VULKAN_VER}.tar.gz" "${VULKAN_HEADERS_SHA}"
    "https://codeload.github.com/KhronosGroup/Vulkan-Headers/tar.gz/refs/tags/${VULKAN_VER}")
flagon_download_verified("Vulkan-Loader-${VULKAN_VER}.tar.gz" "${VULKAN_LOADER_SHA}"
    "https://codeload.github.com/KhronosGroup/Vulkan-Loader/tar.gz/refs/tags/${VULKAN_VER}")

message(STATUS "=== GMP ${GMP_VER} (static, linked into libgnutls + bcrypt.so) ===")
flagon_unpack_strip("gmp-${GMP_VER}.tar.xz" "${_work}/gmp")
_remove_glob("${_prefix}/lib/libgmp*.dylib")
_autotools_build("${_work}/gmp"
    --disable-cxx --enable-static --disable-shared --with-pic
    "CFLAGS=${AUTOTOOLS_OPT_FLAGS} -fPIC -fvisibility=hidden"
)
flagon_fold_pc_private("${_prefix}/lib/pkgconfig/gmp.pc")

message(STATUS "=== nettle ${NETTLE_VER} (static, linked into libgnutls) ===")
flagon_unpack_strip("nettle-${NETTLE_VER}.tar.gz" "${_work}/nettle")
_remove_glob("${_prefix}/lib/libnettle*.dylib" "${_prefix}/lib/libhogweed*.dylib")
_autotools_build("${_work}/nettle"
    --disable-documentation --disable-openssl --disable-tools
    --enable-static --disable-shared --with-pic --disable-gcov --disable-mini-gmp
    "CFLAGS=${AUTOTOOLS_OPT_FLAGS} -fPIC -fvisibility=hidden"
)

message(STATUS "=== libtasn1 ${LIBTASN1_VER} (static, linked into libgnutls) ===")
flagon_unpack_strip("libtasn1-${LIBTASN1_VER}.tar.gz" "${_work}/libtasn1")
_remove_glob("${_prefix}/lib/libtasn1*.dylib")
_autotools_build("${_work}/libtasn1"
    --enable-static --disable-shared --with-pic --disable-doc
    "CFLAGS=${AUTOTOOLS_OPT_FLAGS} -fPIC -fvisibility=hidden"
)

message(STATUS "=== GnuTLS ${GNUTLS_VER} (static, linked into secur32.so + bcrypt.so + crypt32.so) ===")
flagon_unpack_strip("gnutls-${GNUTLS_VER}.tar.xz" "${_work}/gnutls")
_remove_glob("${_prefix}/lib/libgnutls*.dylib")
_autotools_build("${_work}/gnutls"
    --enable-static --disable-shared --with-pic
    "CFLAGS=${AUTOTOOLS_OPT_FLAGS} -fPIC -fvisibility=hidden"
    --with-included-unistring
    --without-p11-kit --without-idn --without-tpm --without-tpm2
    --without-brotli --without-zstd --without-zlib --without-leancrypto
    --disable-nls --disable-doc --disable-manpages --disable-tools
    --disable-tests --disable-cxx --disable-libdane
    --disable-srp-authentication --disable-psk-authentication
    --disable-anon-authentication --disable-dtls-srtp-support
    --disable-heartbeat-support --disable-gost --disable-padlock
    --disable-ocsp --disable-non-suiteb-curves --disable-tls13-interop
    --disable-ssl3-support --disable-ssl2-support --disable-ktls
    --disable-valgrind-tests --disable-seccomp-tests --disable-code-coverage
    --disable-openssl-compatibility --disable-full-test-suite
)
# Fold Requires.private and Libs.private into gnutls.pc so Wine's pkg-config
# call (without --static) gets -lhogweed -lnettle -lgmp -ltasn1 and Security.
set(_gnutls_pc "${_prefix}/lib/pkgconfig/gnutls.pc")
if(EXISTS "${_gnutls_pc}")
    file(READ "${_gnutls_pc}" _pc_txt)
    string(REGEX REPLACE "(^|\n)Requires\\.private:" "\\1Requires:" _pc_txt "${_pc_txt}")
    file(WRITE "${_gnutls_pc}" "${_pc_txt}")
endif()
flagon_fold_pc_private("${_gnutls_pc}")

message(STATUS "=== FreeType ${FREETYPE_VER} (static, linked into win32u.so + dwrite.so) ===")
flagon_unpack_strip("freetype-${FREETYPE_VER}.tar.xz" "${_work}/freetype-src")
_remove_glob("${_prefix}/lib/libfreetype*.dylib")
# Trim ftmodule.h to Windows/macOS font formats only (drop X11 BDF/PCF, PFR,
# Type42, CID, HVF, SDF, and SVG so ld -dead_strip drops those drivers entirely).
file(WRITE "${_work}/freetype-src/include/freetype/config/ftmodule.h"
"FT_USE_MODULE( FT_Module_Class, autofit_module_class )\n"
"FT_USE_MODULE( FT_Driver_ClassRec, tt_driver_class )\n"
"FT_USE_MODULE( FT_Driver_ClassRec, t1_driver_class )\n"
"FT_USE_MODULE( FT_Driver_ClassRec, cff_driver_class )\n"
"FT_USE_MODULE( FT_Driver_ClassRec, winfnt_driver_class )\n"
"FT_USE_MODULE( FT_Module_Class, psaux_module_class )\n"
"FT_USE_MODULE( FT_Module_Class, psnames_module_class )\n"
"FT_USE_MODULE( FT_Module_Class, pshinter_module_class )\n"
"FT_USE_MODULE( FT_Module_Class, sfnt_module_class )\n"
"FT_USE_MODULE( FT_Renderer_Class, ft_smooth_renderer_class )\n"
"FT_USE_MODULE( FT_Renderer_Class, ft_raster1_renderer_class )\n"
)
_cmake_build("${_work}/freetype-src" "${_work}/freetype-build"
    -DBUILD_SHARED_LIBS=OFF -DCMAKE_POSITION_INDEPENDENT_CODE=ON
    -DFT_REQUIRE_ZLIB=ON -DFT_DISABLE_BZIP2=ON -DFT_DISABLE_PNG=ON
    -DFT_DISABLE_HARFBUZZ=ON -DFT_DISABLE_BROTLI=ON -DFT_DISABLE_HVF=ON
)
# System zlib has no .pc in PKG_CONFIG_LIBDIR; inline -lz directly into Libs.
set(_ft_pc "${_prefix}/lib/pkgconfig/freetype2.pc")
if(EXISTS "${_ft_pc}")
    file(READ "${_ft_pc}" _pc_txt)
    string(REGEX REPLACE "(^|\n)Requires:[^\r\n]*" "\\1Requires:" _pc_txt "${_pc_txt}")
    string(REGEX REPLACE "(^|\n)(Libs:[^\r\n]*)" "\\1\\2 -lz" _pc_txt "${_pc_txt}")
    file(WRITE "${_ft_pc}" "${_pc_txt}")
endif()
flagon_fold_pc_private("${_ft_pc}")

message(STATUS "=== SDL2 (vendor/sdl2, static, controller/haptic subsystems only) ===")
if(NOT EXISTS "${VENDOR_DIR}/sdl2/CMakeLists.txt")
    flagon_run(COMMAND git -C "${REPO_ROOT}" submodule update --init --depth 1 vendor/sdl2)
endif()
_remove_glob("${_prefix}/lib/libSDL2*.dylib")
_cmake_build("${VENDOR_DIR}/sdl2" "${_work}/sdl2-build"
    -DSDL_SHARED=OFF -DSDL_STATIC=ON -DSDL_STATIC_PIC=ON -DSDL2_DISABLE_SDL2MAIN=ON
    # Disable SDL_DYNAMIC_API jump table in static builds so ld -dead_strip
    # prunes all unused audio/video/render/blit code from winebus.so.
    # DYNAPI_NEEDS_DLOPEN + !HAVE_DLOPEN trips SDL_dynapi.h's official
    # SDL_DYNAMIC_API=0 branch cleanly without patching vendor/sdl2.
    # Also disable HAVE_PTHREAD_SETNAME_NP because SDL_systhread.c only uses
    # the 1-arg macOS pthread_setname_np via dlopen and falls back to Linux's
    # 2-arg signature when HAVE_DLOPEN is unset.
    "-DCMAKE_C_FLAGS=${X86_64_ARCH_FLAGS} -DDYNAPI_NEEDS_DLOPEN=1"
    "-DCMAKE_OBJC_FLAGS=${X86_64_ARCH_FLAGS} -DDYNAPI_NEEDS_DLOPEN=1"
    -DHAVE_DLOPEN_IN_LIBC=FALSE -DHAVE_DLOPEN_IN_LIBDL=FALSE
    -DHAVE_PTHREAD_SETNAME_NP=FALSE
    -DSDL_TEST=OFF -DSDL_TESTS=OFF -DSDL_INSTALL_TESTS=OFF
    -DSDL_AUDIO=OFF -DSDL_VIDEO=OFF -DSDL_RENDER=OFF
    -DSDL_DISKAUDIO=OFF -DSDL_DUMMYAUDIO=OFF -DSDL_LIBSAMPLERATE=OFF
    -DSDL_ALSA=OFF -DSDL_JACK=OFF -DSDL_ESD=OFF -DSDL_PIPEWIRE=OFF
    -DSDL_PULSEAUDIO=OFF -DSDL_ARTS=OFF -DSDL_NAS=OFF -DSDL_SNDIO=OFF
    -DSDL_X11=OFF -DSDL_WAYLAND=OFF -DSDL_RPI=OFF -DSDL_VIVANTE=OFF
    -DSDL_KMSDRM=OFF -DSDL_DIRECTFB=OFF -DSDL_DBUS=OFF -DSDL_IBUS=OFF
    -DSDL_SYSTEM_ICONV=OFF -DSDL_LIBICONV=OFF
    -DSDL_POWER=OFF -DSDL_SENSOR=OFF -DSDL_LOCALE=OFF -DSDL_MISC=OFF
    -DSDL_LOADSO=OFF -DSDL_FILESYSTEM=OFF -DSDL_CPUINFO=OFF
    -DSDL_OPENGL=OFF -DSDL_OPENGLES=OFF -DSDL_METAL=OFF -DSDL_RENDER_METAL=OFF
    -DSDL_VULKAN=OFF -DSDL_COCOA=OFF -DSDL_DUMMYVIDEO=OFF -DSDL_OFFSCREEN=OFF
    -DSDL_VIRTUAL_JOYSTICK=OFF
    ${_sdl_platform_flags}
)
flagon_fold_pc_private("${_prefix}/lib/pkgconfig/sdl2.pc")

message(STATUS "=== Vulkan headers + loader (${VULKAN_VER}) ===")
flagon_unpack_strip("Vulkan-Headers-${VULKAN_VER}.tar.gz" "${_work}/vulkan-headers-src")
_cmake_build("${_work}/vulkan-headers-src" "${_work}/vulkan-headers-build")
flagon_unpack_strip("Vulkan-Loader-${VULKAN_VER}.tar.gz" "${_work}/vulkan-loader-src")
_cmake_build("${_work}/vulkan-loader-src" "${_work}/vulkan-loader-build"
    "-DVULKAN_HEADERS_INSTALL_DIR=${_prefix}" -DBUILD_TESTS=OFF -DENABLE_WERROR=OFF
    ${_vk_wsi_flags}
)

# Clean up unused x86_64 CLI tools, duplicate Vulkan framework, docs/spec XMLs, and static test libs.
file(REMOVE_RECURSE
    "${_prefix}/bin"
    "${_prefix}/loader"
    "${_prefix}/share/info"
    "${_prefix}/share/doc"
    "${_prefix}/share/man"
    "${_prefix}/share/vulkan"
    "${_prefix}/share/aclocal"
    "${_prefix}/share/licenses"
)
_remove_glob(
    "${_prefix}/lib/libSPIRV-Tools*"
    "${_prefix}/lib/pkgconfig/SPIRV-Tools*"
    "${_prefix}/lib/libSDL2_test.a"
    "${_prefix}/lib/libSDL2main.a"
    "${_prefix}/lib/*.la"
)

file(REMOVE_RECURSE "${_work}")
file(TOUCH "${_prefix}/.built")
message(STATUS "=== Done: ${_prefix} ===")
if(FLAGON_IS_MACOS)
    set(_vk_lib "libvulkan.1.dylib")
else()
    set(_vk_lib "libvulkan.so.1")
endif()
foreach(_lib ${_vk_lib} libgnutls.a libtasn1.a libgmp.a libnettle.a libhogweed.a libfreetype.a libSDL2.a)
    if(EXISTS "${_prefix}/lib/${_lib}")
        execute_process(COMMAND file "${_prefix}/lib/${_lib}")
    endif()
endforeach()
