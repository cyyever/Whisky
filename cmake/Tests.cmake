# CTest & automated verification targets.

include(CTest)

if(FLAGON_IS_MACOS)
    add_test(
        NAME flagon_media_unit
        COMMAND /usr/bin/arch -x86_64 "${FLAGON_MEDIA_TEST_BIN}"
    )
else()
    add_test(
        NAME flagon_media_unit
        COMMAND "${FLAGON_MEDIA_TEST_BIN}"
    )
endif()
add_test(
    NAME flagon_wm_queue_unit
    COMMAND "${FLAGON_WMQUEUE_TEST_BIN}"
)
add_test(
    NAME flagon_http_unit
    COMMAND "${FLAGON_HTTP_TEST_BIN}"
)
if(FLAGON_IS_MACOS)
    add_test(
        NAME mullion_host_sanitizers
        COMMAND /bin/bash "${CMAKE_SOURCE_DIR}/tests/mullion-host-sanitizers.sh"
        WORKING_DIRECTORY "${CMAKE_SOURCE_DIR}"
    )
endif()

add_custom_target(check
    COMMAND "${CMAKE_SOURCE_DIR}/tests/run-all.sh"
    DEPENDS flagon-media-tests
    WORKING_DIRECTORY "${CMAKE_SOURCE_DIR}"
    COMMENT "Running full Flagon automated regression suite"
    USES_TERMINAL
)

add_custom_target(fuzz
    COMMAND "${CMAKE_SOURCE_DIR}/tests/fuzz/run-fuzz.sh" 30 0
    WORKING_DIRECTORY "${CMAKE_SOURCE_DIR}"
    COMMENT "Running libFuzzer targets (30s each under ASan+UBSan+LSan)"
    USES_TERMINAL
)
