# Build host-architecture static libcurl (from vendor/curl submodule) + static
# GnuTLS 3.8.14 TLS stack (GMP + Nettle + libtasn1 + GnuTLS) into vendor/host-curl/
# for runtime/http (libflagon_http.a).
#
# All archives are built static with -fvisibility=hidden; on macOS, curl uses
# AppleSecTrust (Security.framework) for native Keychain CA verification with
# zero external CA bundle and zero third-party dylibs.

include("${CMAKE_CURRENT_LIST_DIR}/Common.cmake")
flagon_clear_cross_env()

set(_prefix "${VENDOR_DIR}/host-curl")
set(_work   "${BUILD_ROOT_DIR}/host-curl")
file(MAKE_DIRECTORY "${DOWNLOADS_DIR}" "${_work}" "${_prefix}")

set(ENV{PKG_CONFIG_LIBDIR} "${_prefix}/lib/pkgconfig")

if(FLAGON_IS_MACOS)
    set(ENV{PATH} "${BREW_PREFIX}/bin:/usr/bin:/bin:/usr/sbin:/sbin")
    flagon_require_clang23_wrappers()
    # Match Flagon.app's Swift deployment target and SDK when MacOSX26.sdk is used for SwiftUI.
    set(_host_deploy_target "${MACOS_DEPLOYMENT_TARGET}")
    set(_host_sdk_flag "")
    if(NOT EXISTS "/Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/libSwiftUIMacros.dylib"
       AND IS_DIRECTORY "/Library/Developer/CommandLineTools/SDKs/MacOSX26.sdk/usr/include")
        set(_host_deploy_target "26.0")
        get_filename_component(_host_sdk_real "/Library/Developer/CommandLineTools/SDKs/MacOSX26.sdk" REALPATH)
        set(_host_sdk_flag "-isysroot ${_host_sdk_real}")
    endif()
    set(_host_cc  "${CLANG23_BIN}/clang23-macos-arm64")
    set(_host_cxx "${CLANG23_BIN}/clangxx23-macos-arm64")
    if(EXISTS "/Library/Developer/CommandLineTools/usr/bin/make")
        set(_make_bin "/Library/Developer/CommandLineTools/usr/bin/make")
    else()
        find_program(_make_bin NAMES make REQUIRED)
    endif()
    set(_host_triple  "aarch64-apple-darwin")
    set(_build_triple "aarch64-apple-darwin")
    set(_host_cflags_extra "-mmacosx-version-min=${_host_deploy_target} ${_host_sdk_flag}")
    set(_host_ldflags "-L${_prefix}/lib -mmacosx-version-min=${_host_deploy_target} ${_host_sdk_flag} -Wl,-dead_strip -Wl,-dead_strip_dylibs")
    set(_cmake_platform_args
        -DCMAKE_OSX_ARCHITECTURES=arm64
        "-DCMAKE_OSX_DEPLOYMENT_TARGET=${_host_deploy_target}"
        -DCURL_CA_NATIVE=ON
        -DCURL_CA_BUNDLE=none
        -DCURL_CA_PATH=none
    )
    if(_host_sdk_real)
        list(APPEND _cmake_platform_args "-DCMAKE_OSX_SYSROOT=${_host_sdk_real}")
    endif()
else()
    find_program(_host_cc  NAMES clang23 clang cc REQUIRED)
    find_program(_host_cxx NAMES clang++23 clang++ c++ REQUIRED)
    find_program(_make_bin NAMES gmake make REQUIRED)
    set(_host_triple  "x86_64-unknown-freebsd")
    set(_build_triple "x86_64-unknown-freebsd")
    set(_host_cflags_extra "-ffunction-sections -fdata-sections")
    set(_host_ldflags "-L${_prefix}/lib -Wl,--gc-sections")
    set(_cmake_platform_args
        -DCURL_CA_BUNDLE=/usr/local/share/certs/ca-root-nss.crt
    )
endif()

flagon_require_tools(cmake ninja pkg-config)

set(GMP_VER      "6.3.0")
set(GMP_SHA      "a3c2b80201b89e68616f4ad30bc66aee4927c3ce50e33929ca819d5c43538898")
set(NETTLE_VER   "3.10.2")
set(NETTLE_SHA   "fe9ff51cb1f2abb5e65a6b8c10a92da0ab5ab6eaf26e7fc2b675c45f1fb519b5")
set(LIBTASN1_VER "4.21.0")
set(LIBTASN1_SHA "1d8a444a223cc5464240777346e125de51d8e6abf0b8bac742ac84609167dc87")
set(GNUTLS_VER   "3.8.14")
set(GNUTLS_SHA   "7e2d258071f5db9620aa7ff34259331d004f7beafa3eb18560cfaf60acfbf02a")

set(_cc_cmd "${_host_cc} ${_host_cflags_extra}")
set(_ccache_cmake_args "")
if(USE_CCACHE)
    set(_cc_cmd "ccache ${_cc_cmd}")
    set(_ccache_cmake_args -DCMAKE_C_COMPILER_LAUNCHER=ccache)
endif()

function(_autotools_static src_dir)
    flagon_run(
        COMMAND ./configure
            "--host=${_host_triple}"
            "--build=${_build_triple}"
            "--prefix=${_prefix}"
            --enable-static --disable-shared --with-pic
            "CC=${_cc_cmd}"
            "CPPFLAGS=-I${_prefix}/include"
            "LDFLAGS=${_host_ldflags}"
            "CFLAGS=${AUTOTOOLS_OPT_FLAGS} ${_host_cflags_extra} -fPIC -fvisibility=hidden"
            ${ARGN}
        WORKING_DIRECTORY "${src_dir}"
    )
    flagon_run(COMMAND "${_make_bin}" "-j${BUILD_JOBS}" WORKING_DIRECTORY "${src_dir}")
    flagon_run(COMMAND "${_make_bin}" install WORKING_DIRECTORY "${src_dir}")
endfunction()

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

if(NOT EXISTS "${_prefix}/lib/libgmp.a")
    message(STATUS "=== [host-curl] GMP ${GMP_VER} (static) ===")
    flagon_unpack_strip("gmp-${GMP_VER}.tar.xz" "${_work}/gmp")
    _autotools_static("${_work}/gmp" --disable-cxx)
endif()

if(NOT EXISTS "${_prefix}/lib/libnettle.a")
    message(STATUS "=== [host-curl] Nettle ${NETTLE_VER} (static) ===")
    flagon_unpack_strip("nettle-${NETTLE_VER}.tar.gz" "${_work}/nettle")
    _autotools_static("${_work}/nettle"
        --disable-documentation --disable-openssl --disable-tools
        --disable-gcov --disable-mini-gmp
    )
endif()

if(NOT EXISTS "${_prefix}/lib/libtasn1.a")
    message(STATUS "=== [host-curl] libtasn1 ${LIBTASN1_VER} (static) ===")
    flagon_unpack_strip("libtasn1-${LIBTASN1_VER}.tar.gz" "${_work}/libtasn1")
    _autotools_static("${_work}/libtasn1" --disable-doc)
endif()

if(NOT EXISTS "${_prefix}/lib/libgnutls.a")
    message(STATUS "=== [host-curl] GnuTLS ${GNUTLS_VER} (static) ===")
    flagon_unpack_strip("gnutls-${GNUTLS_VER}.tar.xz" "${_work}/gnutls")
    _autotools_static("${_work}/gnutls"
        --with-included-unistring
        --without-p11-kit --without-idn --without-tpm --without-tpm2
        --without-brotli --without-zstd --without-zlib --without-leancrypto
        --disable-nls --disable-doc --disable-manpages --disable-tools
        --disable-tests --disable-cxx --disable-libdane
        --disable-srp-authentication --disable-psk-authentication
        --disable-anon-authentication --disable-dtls-srtp-support
        --disable-heartbeat-support --disable-gost --disable-padlock
        --disable-non-suiteb-curves --disable-tls13-interop
        --disable-ssl3-support --disable-ssl2-support --disable-ktls
        --disable-valgrind-tests --disable-seccomp-tests --disable-code-coverage
        --disable-openssl-compatibility --disable-full-test-suite
    )
    set(_gnutls_pc "${_prefix}/lib/pkgconfig/gnutls.pc")
    if(EXISTS "${_gnutls_pc}")
        file(READ "${_gnutls_pc}" _pc_txt)
        string(REGEX REPLACE "(^|\n)Requires\\.private:" "\\1Requires:" _pc_txt "${_pc_txt}")
        file(WRITE "${_gnutls_pc}" "${_pc_txt}")
    endif()
    flagon_fold_pc_private("${_gnutls_pc}")
endif()

set(_curl_src "${VENDOR_DIR}/curl")
if(NOT EXISTS "${_curl_src}/CMakeLists.txt")
    message(FATAL_ERROR "curl submodule missing at ${_curl_src}; run 'git submodule update --init vendor/curl'.")
endif()

# Keep curl self-contained with zero Homebrew static archive dependency
# (HTTP/1.1 over 4 independent TCP workers avoids HTTP/2 single-connection HOL blocking).
set(_nghttp2_args -DUSE_NGHTTP2=OFF)

message(STATUS "=== [host-curl] curl (vendor/curl, static, HTTP/HTTPS + GnuTLS + AppleSecTrust) ===")
file(REMOVE_RECURSE "${_work}/curl-build")
flagon_run(
    COMMAND "${CMAKE_COMMAND}"
        -S "${_curl_src}" -B "${_work}/curl-build" -G Ninja
        "-DCMAKE_BUILD_TYPE=${CMAKE_SUB_BUILD_TYPE}"
        "-DCMAKE_C_COMPILER=${_host_cc}"
        "-DCMAKE_C_FLAGS=${_host_cflags_extra}"
        -DCMAKE_C_VISIBILITY_PRESET=hidden
        -DCMAKE_POSITION_INDEPENDENT_CODE=ON
        "-DCMAKE_INSTALL_PREFIX=${_prefix}"
        "-DCMAKE_PREFIX_PATH=${_prefix}"
        ${_cmake_platform_args}
        ${_ccache_cmake_args}
        ${_nghttp2_args}
        -DBUILD_SHARED_LIBS=OFF
        -DBUILD_STATIC_LIBS=ON
        -DBUILD_CURL_EXE=OFF
        -DBUILD_TESTING=OFF
        -DBUILD_EXAMPLES=OFF
        -DBUILD_LIBCURL_DOCS=OFF
        -DBUILD_MISC_DOCS=OFF
        -DENABLE_CURL_MANUAL=OFF
        -DCURL_USE_OPENSSL=OFF
        -DCURL_USE_GNUTLS=ON
        -DCURL_ZLIB=ON
        -DCURL_BROTLI=OFF
        -DCURL_ZSTD=OFF
        -DCURL_USE_LIBPSL=OFF
        -DCURL_USE_LIBSSH2=OFF
        -DCURL_USE_LIBSSH=OFF
        -DCURL_USE_GSASL=OFF
        -DCURL_USE_GSSAPI=OFF
        -DUSE_LIBIDN2=OFF
        -DUSE_APPLE_IDN=OFF
        -DCURL_DISABLE_FTP=ON
        -DCURL_DISABLE_FILE=ON
        -DCURL_DISABLE_LDAP=ON
        -DCURL_DISABLE_LDAPS=ON
        -DCURL_DISABLE_RTSP=ON
        -DCURL_DISABLE_DICT=ON
        -DCURL_DISABLE_TELNET=ON
        -DCURL_DISABLE_TFTP=ON
        -DCURL_DISABLE_POP3=ON
        -DCURL_DISABLE_IMAP=ON
        -DCURL_DISABLE_SMTP=ON
        -DCURL_DISABLE_GOPHER=ON
        -DCURL_DISABLE_MQTT=ON
        -DCURL_DISABLE_WEBSOCKETS=ON
        -DCURL_DISABLE_KERBEROS_AUTH=ON
        -DCURL_DISABLE_NEGOTIATE_AUTH=ON
        -DCURL_DISABLE_ALTSVC=ON
        -DCURL_DISABLE_HSTS=OFF
)
flagon_run(COMMAND "${CMAKE_COMMAND}" --build "${_work}/curl-build" --parallel "${BUILD_JOBS}")
flagon_run(COMMAND "${CMAKE_COMMAND}" --install "${_work}/curl-build")

file(REMOVE_RECURSE "${_work}" "${_prefix}/bin" "${_prefix}/share")
file(GLOB _la_files "${_prefix}/lib/*.la")
if(_la_files)
    file(REMOVE ${_la_files})
endif()
file(TOUCH "${_prefix}/.built")
message(STATUS "=== Done: ${_prefix} ===")
foreach(_lib libcurl.a libgnutls.a libhogweed.a libnettle.a libgmp.a libtasn1.a libnghttp2.a)
    if(EXISTS "${_prefix}/lib/${_lib}")
        execute_process(COMMAND file "${_prefix}/lib/${_lib}")
    endif()
endforeach()
