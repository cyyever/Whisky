#ifndef FLAGON_HTTP_H
#define FLAGON_HTTP_H

#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef enum FlagonHttpStatus {
    FLAGON_HTTP_OK = 0,
    FLAGON_HTTP_ERR_INVALID_ARG = 1,
    FLAGON_HTTP_ERR_NETWORK = 2,
    FLAGON_HTTP_ERR_HTTP_STATUS = 3,
    FLAGON_HTTP_ERR_IO = 4,
    FLAGON_HTTP_ERR_CORRUPT = 5,
    FLAGON_HTTP_ERR_CANCELLED = 6
} FlagonHttpStatus;

typedef void (*FlagonHttpProgressFn)(
    int64_t downloaded_bytes,
    int64_t total_bytes,
    void *user_data
);

typedef bool (*FlagonHttpCancelFn)(void *user_data);

typedef struct FlagonHttpDownloadOptions {
    int32_t max_workers;          /* <= 0 uses default (4) */
    int64_t chunk_bytes;          /* <= 0 uses default (1 MiB) */
    int32_t max_retries;          /* <= 0 uses default (8) */
    int32_t connect_timeout_sec;  /* <= 0 uses default (20) */
    int32_t low_speed_limit_bps;  /* <= 0 uses default (8192) */
    int32_t low_speed_time_sec;   /* <= 0 uses default (20) */
    bool    resume;               /* persist .part + .resume across retries */
    FlagonHttpProgressFn on_progress;
    FlagonHttpCancelFn   is_cancelled;
    void                *user_data;
} FlagonHttpDownloadOptions;

typedef struct FlagonHttpResult {
    FlagonHttpStatus status;
    int32_t          http_code;
    int64_t          total_bytes;
    char             error_message[256];
} FlagonHttpResult;

/* Populate `options` with recommended resilient defaults. */
void flagon_http_default_options(FlagonHttpDownloadOptions *options);

/* Download `url` to `dest_path` using multi-connection TCP HTTP Range requests
 * with stall detection, exponential backoff, fresh-connect retries, and
 * persistent .part/.resume checkpointing. Thread-safe. */
FlagonHttpResult flagon_http_download(
    const char *url,
    const char *dest_path,
    const FlagonHttpDownloadOptions *options
);

#ifdef __cplusplus
}
#endif

#endif /* FLAGON_HTTP_H */
