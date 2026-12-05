# Flagon HTTP Runtime — C++26 resilient resumable downloader static library
# statically linked against vendor/curl + static GnuTLS (vendor/host-curl).

set(_out "${CMAKE_CURRENT_SOURCE_DIR}/build")
file(MAKE_DIRECTORY "${_out}")

set(FLAGON_HTTP_INCLUDE_DIR "${CMAKE_CURRENT_SOURCE_DIR}/include" PARENT_SCOPE)
set(FLAGON_HTTP_LIB         "${_out}/libflagon_http.a"            PARENT_SCOPE)
set(FLAGON_HTTP_TEST_BIN    "${_out}/test_http"                   PARENT_SCOPE)

set(_curl_prefix "${FLAGON_HOST_CURL_DIR}")
set(_curl_inc    "-I${_curl_prefix}/include")
set(_curl_lib_dir "${_curl_prefix}/lib")

set(_curl_static_libs
    "${_curl_lib_dir}/libcurl.a"
    "${_curl_lib_dir}/libgnutls.a"
    "${_curl_lib_dir}/libhogweed.a"
    "${_curl_lib_dir}/libnettle.a"
    "${_curl_lib_dir}/libgmp.a"
    "${_curl_lib_dir}/libtasn1.a"
)
if(EXISTS "${_curl_lib_dir}/libnghttp2.a")
    list(APPEND _curl_static_libs "${_curl_lib_dir}/libnghttp2.a")
endif()

if(FLAGON_IS_MACOS)
    set(FLAGON_HTTP_LINK_FLAGS
        "-L${_curl_lib_dir}"
        -Xlinker -hidden-lcurl
        -Xlinker -hidden-lgnutls
        -Xlinker -hidden-lhogweed
        -Xlinker -hidden-lnettle
        -Xlinker -hidden-lgmp
        -Xlinker -hidden-ltasn1
        -framework Security
        -framework CoreFoundation
        -framework SystemConfiguration
        -lz
        -lc++
        PARENT_SCOPE
    )
    if(EXISTS "${_curl_lib_dir}/libnghttp2.a")
        set(FLAGON_HTTP_LINK_FLAGS
            "-L${_curl_lib_dir}"
            -Xlinker -hidden-lcurl
            -Xlinker -hidden-lnghttp2
            -Xlinker -hidden-lgnutls
            -Xlinker -hidden-lhogweed
            -Xlinker -hidden-lnettle
            -Xlinker -hidden-lgmp
            -Xlinker -hidden-ltasn1
            -framework Security
            -framework CoreFoundation
            -framework SystemConfiguration
            -lz
            -lc++
            PARENT_SCOPE
        )
    endif()
    set(_test_link_flags
        ${_curl_static_libs}
        -framework Security
        -framework CoreFoundation
        -framework SystemConfiguration
        -lz
        -lpthread
    )
else()
    set(FLAGON_HTTP_LINK_FLAGS
        ${_curl_static_libs}
        -lz
        -lpthread
        -lc++
        PARENT_SCOPE
    )
    set(_test_link_flags ${_curl_static_libs} -lz -lpthread)
endif()

set(_cxx26_common -std=c++26 -fno-exceptions -fno-rtti -Wall -Wextra -Werror -DCURL_STATICLIB)
set(_host_target_flags "")
if(FLAGON_IS_MACOS)
    set(_host_target_flags "-mmacosx-version-min=${FLAGON_SWIFT_DEPLOYMENT_TARGET}")
endif()

set(_lib_flags
    ${_cxx26_common}
    ${FLAGON_C_OPT_FLAGS}
    ${_host_target_flags}
    -fPIC
    -fvisibility=hidden
    -fvisibility-inlines-hidden
)
set(_san_flags
    ${_cxx26_common}
    -O1 -g
    ${_host_target_flags}
    -fsanitize=address,undefined
    -fno-omit-frame-pointer
)

add_custom_command(
    OUTPUT "${_out}/downloader.o"
    COMMAND "${FLAGON_HOST_CXX}" ${_lib_flags}
            "-I${CMAKE_CURRENT_SOURCE_DIR}/include" "${_curl_inc}"
            -c "${CMAKE_CURRENT_SOURCE_DIR}/src/downloader.cpp"
            -o "${_out}/downloader.o"
    DEPENDS
        "${CMAKE_CURRENT_SOURCE_DIR}/src/downloader.cpp"
        "${CMAKE_CURRENT_SOURCE_DIR}/include/flagon_http.h"
        "${FLAGON_HOST_CURL_STAMP}"
    COMMENT "Compiling runtime/http/src/downloader.cpp (host C++26, static libcurl)"
    VERBATIM
)

add_custom_command(
    OUTPUT "${_out}/libflagon_http.a"
    COMMAND "${FLAGON_AR}" rcs "${_out}/libflagon_http.a" "${_out}/downloader.o"
    DEPENDS "${_out}/downloader.o"
    COMMENT "Archiving libflagon_http.a"
    VERBATIM
)

add_custom_target(flagon-http
    DEPENDS "${_out}/libflagon_http.a"
)

# --- ASan + UBSan unit test ---
add_custom_command(
    OUTPUT "${_out}/downloader-san.o"
    COMMAND "${FLAGON_HOST_CXX}" ${_san_flags}
            "-I${CMAKE_CURRENT_SOURCE_DIR}/include" "${_curl_inc}"
            -c "${CMAKE_CURRENT_SOURCE_DIR}/src/downloader.cpp"
            -o "${_out}/downloader-san.o"
    DEPENDS
        "${CMAKE_CURRENT_SOURCE_DIR}/src/downloader.cpp"
        "${CMAKE_CURRENT_SOURCE_DIR}/include/flagon_http.h"
        "${FLAGON_HOST_CURL_STAMP}"
    VERBATIM
)

add_custom_command(
    OUTPUT "${_out}/test_http"
    COMMAND "${FLAGON_HOST_CXX}" ${_san_flags}
            "-I${CMAKE_CURRENT_SOURCE_DIR}/include"
            "${CMAKE_CURRENT_SOURCE_DIR}/tests/test_http.cpp"
            "${_out}/downloader-san.o"
            ${_test_link_flags}
            -o "${_out}/test_http"
    DEPENDS
        "${CMAKE_CURRENT_SOURCE_DIR}/tests/test_http.cpp"
        "${_out}/downloader-san.o"
        "${CMAKE_CURRENT_SOURCE_DIR}/include/flagon_http.h"
        "${FLAGON_HOST_CURL_STAMP}"
    COMMENT "Linking runtime/http/build/test_http (ASan+UBSan, static libcurl)"
    VERBATIM
)

add_custom_target(flagon-http-tests
    DEPENDS "${_out}/test_http"
)
