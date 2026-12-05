// Flagon HTTP Runtime — C++26 resilient, resumable HTTP Range downloader
// backed by system libcurl (zero third-party dylibs on macOS, native on FreeBSD).

#include "flagon_http.h"

#include <curl/curl.h>

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cerrno>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <fcntl.h>
#include <mutex>
#include <optional>
#include <string>
#include <string_view>
#include <sys/stat.h>
#include <thread>
#include <unistd.h>
#include <vector>

#define FLAGON_HTTP_EXPORT __attribute__((visibility("default")))

namespace {

constexpr int32_t kDefaultWorkers = 4;
constexpr int64_t kDefaultChunkBytes = 1024 * 1024;          // 1 MiB
constexpr int64_t kRangeThresholdBytes = 2 * 1024 * 1024;    // 2 MiB
constexpr int32_t kDefaultMaxRetries = 8;
constexpr int32_t kDefaultConnectTimeoutSec = 20;
constexpr int32_t kDefaultLowSpeedLimitBps = 8192;           // 8 KiB/s
constexpr int32_t kDefaultLowSpeedTimeSec = 20;              // abort stalled socket in 20s
constexpr int32_t kRetryDelaysSec[] = {1, 2, 4, 8, 12, 15, 20, 30};

void ensure_curl_global_init() {
    static std::once_flag once;
    std::call_once(once, [] { curl_global_init(CURL_GLOBAL_DEFAULT); });
}

void set_error(FlagonHttpResult &res, FlagonHttpStatus status, int32_t http_code, std::string_view msg) {
    res.status = status;
    res.http_code = http_code;
    const size_t n = std::min(msg.size(), sizeof(res.error_message) - 1);
    std::memcpy(res.error_message, msg.data(), n);
    res.error_message[n] = '\0';
}

class CurlHandle {
public:
    CurlHandle() : h_(curl_easy_init()) {}
    ~CurlHandle() {
        if (h_) curl_easy_cleanup(h_);
    }
    CurlHandle(const CurlHandle &) = delete;
    CurlHandle &operator=(const CurlHandle &) = delete;
    CURL *get() const { return h_; }
    explicit operator bool() const { return h_ != nullptr; }

private:
    CURL *h_ = nullptr;
};

class FdGuard {
public:
    explicit FdGuard(int fd) : fd_(fd) {}
    ~FdGuard() {
        if (fd_ >= 0) close(fd_);
    }
    FdGuard(const FdGuard &) = delete;
    FdGuard &operator=(const FdGuard &) = delete;
    int get() const { return fd_; }
    explicit operator bool() const { return fd_ >= 0; }

private:
    int fd_ = -1;
};

struct ResolvedOptions {
    int32_t max_workers = kDefaultWorkers;
    int64_t chunk_bytes = kDefaultChunkBytes;
    int32_t max_retries = kDefaultMaxRetries;
    int32_t connect_timeout_sec = kDefaultConnectTimeoutSec;
    int32_t low_speed_limit_bps = kDefaultLowSpeedLimitBps;
    int32_t low_speed_time_sec = kDefaultLowSpeedTimeSec;
    bool resume = true;
    FlagonHttpProgressFn on_progress = nullptr;
    FlagonHttpCancelFn is_cancelled = nullptr;
    void *user_data = nullptr;
};

ResolvedOptions resolve_options(const FlagonHttpDownloadOptions *opt) {
    ResolvedOptions out{};
    if (!opt) return out;
    if (opt->max_workers > 0) out.max_workers = std::min(opt->max_workers, 16);
    if (opt->chunk_bytes > 0) out.chunk_bytes = opt->chunk_bytes;
    if (opt->max_retries > 0) out.max_retries = opt->max_retries;
    if (opt->connect_timeout_sec > 0) out.connect_timeout_sec = opt->connect_timeout_sec;
    if (opt->low_speed_limit_bps > 0) out.low_speed_limit_bps = opt->low_speed_limit_bps;
    if (opt->low_speed_time_sec > 0) out.low_speed_time_sec = opt->low_speed_time_sec;
    out.resume = opt->resume;
    out.on_progress = opt->on_progress;
    out.is_cancelled = opt->is_cancelled;
    out.user_data = opt->user_data;
    return out;
}

bool check_cancelled(const ResolvedOptions &opt, const std::atomic<bool> &abort_flag) {
    if (abort_flag.load(std::memory_order_acquire)) return true;
    if (opt.is_cancelled && opt.is_cancelled(opt.user_data)) return true;
    return false;
}

bool sleep_interruptible(int32_t seconds, const ResolvedOptions &opt, const std::atomic<bool> &abort_flag) {
    const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(seconds);
    while (std::chrono::steady_clock::now() < deadline) {
        if (check_cancelled(opt, abort_flag)) return false;
        std::this_thread::sleep_for(std::chrono::milliseconds(100));
    }
    return !check_cancelled(opt, abort_flag);
}

std::string trim_ascii(std::string_view sv) {
    while (!sv.empty() && (sv.front() == ' ' || sv.front() == '\t' || sv.front() == '\r' || sv.front() == '\n')) {
        sv.remove_prefix(1);
    }
    while (!sv.empty() && (sv.back() == ' ' || sv.back() == '\t' || sv.back() == '\r' || sv.back() == '\n')) {
        sv.remove_suffix(1);
    }
    return std::string(sv);
}

bool iequals(std::string_view a, std::string_view b) {
    if (a.size() != b.size()) return false;
    for (size_t i = 0; i < a.size(); ++i) {
        unsigned char ca = static_cast<unsigned char>(a[i]);
        unsigned char cb = static_cast<unsigned char>(b[i]);
        if (ca >= 'A' && ca <= 'Z') ca = static_cast<unsigned char>(ca - 'A' + 'a');
        if (cb >= 'A' && cb <= 'Z') cb = static_cast<unsigned char>(cb - 'A' + 'a');
        if (ca != cb) return false;
    }
    return true;
}

bool write_all_pwrite(int fd, const uint8_t *data, size_t len, off_t offset) {
    size_t written = 0;
    while (written < len) {
        const ssize_t n = pwrite(fd, data + written, len - written, offset + static_cast<off_t>(written));
        if (n < 0) {
            if (errno == EINTR) continue;
            return false;
        }
        written += static_cast<size_t>(n);
    }
    return true;
}

void configure_common_curl(CURL *h, const ResolvedOptions &opt, bool fresh_connect) {
    curl_easy_setopt(h, CURLOPT_FOLLOWLOCATION, 1L);
    curl_easy_setopt(h, CURLOPT_MAXREDIRS, 10L);
    curl_easy_setopt(h, CURLOPT_NOSIGNAL, 1L);
    curl_easy_setopt(h, CURLOPT_TCP_KEEPALIVE, 1L);
    curl_easy_setopt(h, CURLOPT_TCP_KEEPIDLE, 15L);
    curl_easy_setopt(h, CURLOPT_TCP_KEEPINTVL, 10L);
    curl_easy_setopt(h, CURLOPT_CONNECTTIMEOUT, static_cast<long>(opt.connect_timeout_sec));
    curl_easy_setopt(h, CURLOPT_LOW_SPEED_LIMIT, static_cast<long>(opt.low_speed_limit_bps));
    curl_easy_setopt(h, CURLOPT_LOW_SPEED_TIME, static_cast<long>(opt.low_speed_time_sec));
    // Stay on reliable TCP (HTTP/2 or HTTP/1.1); never upgrade to flaky UDP/QUIC HTTP/3.
    curl_easy_setopt(h, CURLOPT_HTTP_VERSION, static_cast<long>(CURL_HTTP_VERSION_2TLS));
#ifdef CURLSSLOPT_NATIVE_CA
    // Use macOS AppleSecTrust (Security.framework) native Keychain root store.
    curl_easy_setopt(h, CURLOPT_SSL_OPTIONS, static_cast<long>(CURLSSLOPT_NATIVE_CA));
#endif
    curl_easy_setopt(h, CURLOPT_USERAGENT, "Flagon/1.0");
    curl_easy_setopt(h, CURLOPT_FRESH_CONNECT, fresh_connect ? 1L : 0L);
    curl_easy_setopt(h, CURLOPT_FORBID_REUSE, fresh_connect ? 1L : 0L);
}

struct ProbeInfo {
    std::string effective_url;
    int64_t total_bytes = -1;
    bool accepts_ranges = false;
    std::string etag;
    std::string last_modified;
};

struct HeaderCapture {
    bool accepts_ranges = false;
    std::string etag;
    std::string last_modified;
    int64_t content_length = -1;
};

size_t header_callback(char *buf, size_t size, size_t nitems, void *userdata) {
    const size_t total = size * nitems;
    auto *cap = static_cast<HeaderCapture *>(userdata);
    std::string_view line(buf, total);

    // Reset captured headers on each redirect hop so only the final response counts.
    if (line.starts_with("HTTP/")) {
        *cap = HeaderCapture{};
        return total;
    }

    const size_t colon = line.find(':');
    if (colon == std::string_view::npos) return total;
    const std::string_view key = line.substr(0, colon);
    const std::string val = trim_ascii(line.substr(colon + 1));

    if (iequals(key, "Accept-Ranges")) {
        std::string lower = val;
        for (char &c : lower) {
            if (c >= 'A' && c <= 'Z') c = static_cast<char>(c - 'A' + 'a');
        }
        cap->accepts_ranges = (lower.find("bytes") != std::string::npos);
    } else if (iequals(key, "ETag")) {
        cap->etag = val;
    } else if (iequals(key, "Last-Modified")) {
        cap->last_modified = val;
    } else if (iequals(key, "Content-Length")) {
        char *endp = nullptr;
        const long long parsed = std::strtoll(val.c_str(), &endp, 10);
        if (endp && *endp == '\0' && parsed >= 0) {
            cap->content_length = static_cast<int64_t>(parsed);
        }
    }
    return total;
}

std::optional<ProbeInfo> probe_url(
    const char *url,
    const ResolvedOptions &opt,
    const std::atomic<bool> &abort_flag
) {
    for (int32_t attempt = 0; attempt < 3; ++attempt) {
        if (check_cancelled(opt, abort_flag)) return std::nullopt;
        CurlHandle curl;
        if (!curl) return std::nullopt;

        HeaderCapture cap{};
        configure_common_curl(curl.get(), opt, attempt > 0);
        curl_easy_setopt(curl.get(), CURLOPT_URL, url);
        curl_easy_setopt(curl.get(), CURLOPT_NOBODY, 1L);
        curl_easy_setopt(curl.get(), CURLOPT_HEADERFUNCTION, header_callback);
        curl_easy_setopt(curl.get(), CURLOPT_HEADERDATA, &cap);

        const CURLcode rc = curl_easy_perform(curl.get());
        if (rc == CURLE_OK) {
            long code = 0;
            curl_easy_getinfo(curl.get(), CURLINFO_RESPONSE_CODE, &code);
            if (code >= 200 && code < 300) {
                char *eff = nullptr;
                curl_easy_getinfo(curl.get(), CURLINFO_EFFECTIVE_URL, &eff);
                curl_off_t cl = -1;
                curl_easy_getinfo(curl.get(), CURLINFO_CONTENT_LENGTH_DOWNLOAD_T, &cl);
                const int64_t total = (cl >= 0) ? static_cast<int64_t>(cl) : cap.content_length;

                ProbeInfo info{};
                info.effective_url = eff ? std::string(eff) : std::string(url);
                info.total_bytes = total;
                info.accepts_ranges = cap.accepts_ranges && total > 0;
                info.etag = std::move(cap.etag);
                info.last_modified = std::move(cap.last_modified);
                return info;
            }
            return std::nullopt;
        }
        if (attempt + 1 < 3) {
            if (!sleep_interruptible(1 << attempt, opt, abort_flag)) return std::nullopt;
        }
    }
    return std::nullopt;
}

// Simple line-oriented resume manifest stored next to .part as `<dest>.resume`:
//   v1
//   total=<int64>
//   chunk=<int64>
//   etag=<string>
//   lm=<string>
//   bits=<0/1 string of length chunk_count>
bool load_resume_bitmap(
    const std::string &part_path,
    const std::string &resume_path,
    const ProbeInfo &probe,
    int64_t chunk_bytes,
    size_t chunk_count,
    std::vector<uint8_t> &completed
) {
    struct stat st{};
    if (stat(part_path.c_str(), &st) != 0 || st.st_size != static_cast<off_t>(probe.total_bytes)) {
        return false;
    }

    FILE *fp = std::fopen(resume_path.c_str(), "rb");
    if (!fp) return false;
    std::string content;
    char buf[4096];
    size_t n = 0;
    while ((n = std::fread(buf, 1, sizeof(buf), fp)) > 0) {
        content.append(buf, n);
    }
    std::fclose(fp);

    int64_t saved_total = -1;
    int64_t saved_chunk = -1;
    std::string saved_etag;
    std::string saved_lm;
    std::string bits;
    bool saw_v1 = false;

    size_t pos = 0;
    while (pos < content.size()) {
        size_t nl = content.find('\n', pos);
        if (nl == std::string::npos) nl = content.size();
        std::string_view line(content.data() + pos, nl - pos);
        if (!line.empty() && line.back() == '\r') line.remove_suffix(1);
        pos = nl + 1;

        if (line == "v1") {
            saw_v1 = true;
        } else if (line.starts_with("total=")) {
            saved_total = std::strtoll(std::string(line.substr(6)).c_str(), nullptr, 10);
        } else if (line.starts_with("chunk=")) {
            saved_chunk = std::strtoll(std::string(line.substr(6)).c_str(), nullptr, 10);
        } else if (line.starts_with("etag=")) {
            saved_etag = std::string(line.substr(5));
        } else if (line.starts_with("lm=")) {
            saved_lm = std::string(line.substr(3));
        } else if (line.starts_with("bits=")) {
            bits = std::string(line.substr(5));
        }
    }

    if (!saw_v1 || saved_total != probe.total_bytes || saved_chunk != chunk_bytes || bits.size() != chunk_count) {
        return false;
    }
    if (!probe.etag.empty() && !saved_etag.empty() && probe.etag != saved_etag) {
        return false;
    }
    if (probe.etag.empty() && !probe.last_modified.empty() && !saved_lm.empty() && probe.last_modified != saved_lm) {
        return false;
    }

    completed.assign(chunk_count, 0);
    size_t done_count = 0;
    for (size_t i = 0; i < chunk_count; ++i) {
        if (bits[i] == '1') {
            completed[i] = 1;
            ++done_count;
        }
    }
    return done_count > 0;
}

void save_resume_bitmap(
    const std::string &resume_path,
    const ProbeInfo &probe,
    int64_t chunk_bytes,
    const std::vector<uint8_t> &completed
) {
    const std::string tmp_path = resume_path + ".tmp";
    FILE *fp = std::fopen(tmp_path.c_str(), "wb");
    if (!fp) return;

    std::string bits;
    bits.resize(completed.size(), '0');
    for (size_t i = 0; i < completed.size(); ++i) {
        if (completed[i]) bits[i] = '1';
    }
    std::fprintf(
        fp,
        "v1\ntotal=%lld\nchunk=%lld\netag=%s\nlm=%s\nbits=%s\n",
        static_cast<long long>(probe.total_bytes),
        static_cast<long long>(chunk_bytes),
        probe.etag.c_str(),
        probe.last_modified.c_str(),
        bits.c_str()
    );
    std::fclose(fp);
    std::rename(tmp_path.c_str(), resume_path.c_str());
}

struct ChunkWriteContext {
    std::vector<uint8_t> *buf = nullptr;
    size_t max_bytes = 0;
    std::atomic<int64_t> *inflight_bytes = nullptr;
    int64_t prev_reported = 0;
    const ResolvedOptions *opt = nullptr;
    const std::atomic<bool> *abort_flag = nullptr;
    int64_t total_bytes = 0;
    std::mutex *progress_mu = nullptr;
    std::chrono::steady_clock::time_point *last_report = nullptr;
};

size_t chunk_write_cb(char *ptr, size_t size, size_t nmemb, void *userdata) {
    const size_t bytes = size * nmemb;
    auto *ctx = static_cast<ChunkWriteContext *>(userdata);
    if (check_cancelled(*ctx->opt, *ctx->abort_flag)) return 0;
    if (ctx->buf->size() + bytes > ctx->max_bytes) return 0;

    const auto *p = reinterpret_cast<const uint8_t *>(ptr);
    ctx->buf->insert(ctx->buf->end(), p, p + bytes);

    const int64_t now_total = ctx->inflight_bytes->fetch_add(static_cast<int64_t>(bytes), std::memory_order_relaxed)
                              + static_cast<int64_t>(bytes);
    ctx->prev_reported += static_cast<int64_t>(bytes);

    if (ctx->opt->on_progress) {
        const auto now = std::chrono::steady_clock::now();
        std::unique_lock lk(*ctx->progress_mu, std::try_to_lock);
        if (lk.owns_lock() && (now - *ctx->last_report >= std::chrono::milliseconds(200) || now_total >= ctx->total_bytes)) {
            *ctx->last_report = now;
            ctx->opt->on_progress(std::min(now_total, ctx->total_bytes), ctx->total_bytes, ctx->opt->user_data);
        }
    }
    return bytes;
}

int xfer_cancel_cb(void *clientp, curl_off_t, curl_off_t, curl_off_t, curl_off_t) {
    auto *ctx = static_cast<ChunkWriteContext *>(clientp);
    return check_cancelled(*ctx->opt, *ctx->abort_flag) ? 1 : 0;
}

FlagonHttpResult download_ranged(
    const ProbeInfo &probe,
    const char *dest_path,
    const ResolvedOptions &opt
) {
    FlagonHttpResult result{};
    result.total_bytes = probe.total_bytes;

    const std::string dest(dest_path);
    const std::string part_path = dest + ".part";
    const std::string resume_path = dest + ".resume";

    const int64_t chunk_bytes = opt.chunk_bytes;
    const size_t chunk_count = static_cast<size_t>((probe.total_bytes + chunk_bytes - 1) / chunk_bytes);

    std::vector<uint8_t> completed(chunk_count, 0);
    const bool resumed = opt.resume &&
                         load_resume_bitmap(part_path, resume_path, probe, chunk_bytes, chunk_count, completed);

    const int open_flags = resumed ? O_RDWR : (O_CREAT | O_RDWR | O_TRUNC);
    FdGuard fd(open(part_path.c_str(), open_flags, 0644));
    if (!fd) {
        set_error(result, FLAGON_HTTP_ERR_IO, 0, std::string("open .part failed: ") + std::strerror(errno));
        return result;
    }
    if (!resumed) {
        std::remove(resume_path.c_str());
        if (ftruncate(fd.get(), static_cast<off_t>(probe.total_bytes)) != 0) {
            set_error(result, FLAGON_HTTP_ERR_IO, 0, std::string("ftruncate failed: ") + std::strerror(errno));
            std::remove(part_path.c_str());
            return result;
        }
    }

    std::vector<size_t> pending;
    pending.reserve(chunk_count);
    int64_t initial_bytes = 0;
    for (size_t i = 0; i < chunk_count; ++i) {
        const int64_t start = static_cast<int64_t>(i) * chunk_bytes;
        const int64_t end = std::min(start + chunk_bytes - 1, probe.total_bytes - 1);
        if (completed[i]) {
            initial_bytes += (end - start + 1);
        } else {
            pending.push_back(i);
        }
    }

    if (opt.on_progress) {
        opt.on_progress(initial_bytes, probe.total_bytes, opt.user_data);
    }

    std::mutex state_mu;
    std::mutex progress_mu;
    auto last_report = std::chrono::steady_clock::now();
    std::atomic<int64_t> total_downloaded{initial_bytes};
    std::atomic<bool> abort_flag{false};
    size_t pending_cursor = 0;
    size_t completed_since_persist = 0;

    FlagonHttpResult first_error{};
    bool has_error = false;

    const size_t worker_count = std::min<size_t>(
        static_cast<size_t>(opt.max_workers),
        std::max<size_t>(1, pending.size())
    );

    auto worker_fn = [&] {
        CurlHandle curl;
        if (!curl) {
            std::lock_guard lk(state_mu);
            if (!has_error) {
                has_error = true;
                set_error(first_error, FLAGON_HTTP_ERR_NETWORK, 0, "curl_easy_init failed");
            }
            abort_flag.store(true, std::memory_order_release);
            return;
        }

        bool force_fresh = false;
        std::vector<uint8_t> chunk_buf;
        chunk_buf.reserve(static_cast<size_t>(chunk_bytes));

        while (!check_cancelled(opt, abort_flag)) {
            size_t chunk_idx = 0;
            {
                std::lock_guard lk(state_mu);
                if (pending_cursor >= pending.size()) break;
                chunk_idx = pending[pending_cursor++];
            }

            const int64_t start = static_cast<int64_t>(chunk_idx) * chunk_bytes;
            const int64_t end = std::min(start + chunk_bytes - 1, probe.total_bytes - 1);
            const size_t expected_len = static_cast<size_t>(end - start + 1);

            char range_hdr[64];
            std::snprintf(range_hdr, sizeof(range_hdr), "%lld-%lld",
                          static_cast<long long>(start), static_cast<long long>(end));

            bool chunk_ok = false;
            FlagonHttpResult chunk_err{};

            for (int32_t attempt = 0; attempt < opt.max_retries; ++attempt) {
                if (check_cancelled(opt, abort_flag)) {
                    set_error(chunk_err, FLAGON_HTTP_ERR_CANCELLED, 0, "Download cancelled");
                    break;
                }

                chunk_buf.clear();
                ChunkWriteContext wctx{};
                wctx.buf = &chunk_buf;
                wctx.max_bytes = expected_len;
                wctx.inflight_bytes = &total_downloaded;
                wctx.prev_reported = 0;
                wctx.opt = &opt;
                wctx.abort_flag = &abort_flag;
                wctx.total_bytes = probe.total_bytes;
                wctx.progress_mu = &progress_mu;
                wctx.last_report = &last_report;

                curl_easy_reset(curl.get());
                configure_common_curl(curl.get(), opt, force_fresh || attempt > 0);
                curl_easy_setopt(curl.get(), CURLOPT_URL, probe.effective_url.c_str());
                curl_easy_setopt(curl.get(), CURLOPT_RANGE, range_hdr);
                curl_easy_setopt(curl.get(), CURLOPT_WRITEFUNCTION, chunk_write_cb);
                curl_easy_setopt(curl.get(), CURLOPT_WRITEDATA, &wctx);
                curl_easy_setopt(curl.get(), CURLOPT_NOPROGRESS, 0L);
                curl_easy_setopt(curl.get(), CURLOPT_XFERINFOFUNCTION, xfer_cancel_cb);
                curl_easy_setopt(curl.get(), CURLOPT_XFERINFODATA, &wctx);

                const CURLcode rc = curl_easy_perform(curl.get());
                long http_code = 0;
                curl_easy_getinfo(curl.get(), CURLINFO_RESPONSE_CODE, &http_code);

                if (rc == CURLE_OK && (http_code == 206 || http_code == 200) && chunk_buf.size() == expected_len) {
                    force_fresh = false;
                    chunk_ok = true;
                    break;
                }

                // Roll back partial bytes counted for this failed attempt so progress stays accurate.
                if (wctx.prev_reported > 0) {
                    total_downloaded.fetch_sub(wctx.prev_reported, std::memory_order_relaxed);
                }

                if (check_cancelled(opt, abort_flag)) {
                    set_error(chunk_err, FLAGON_HTTP_ERR_CANCELLED, 0, "Download cancelled");
                    break;
                }

                force_fresh = true;
                if (rc != CURLE_OK) {
                    set_error(chunk_err, FLAGON_HTTP_ERR_NETWORK, static_cast<int32_t>(http_code),
                              curl_easy_strerror(rc));
                } else if (http_code != 206 && http_code != 200) {
                    set_error(chunk_err, FLAGON_HTTP_ERR_HTTP_STATUS, static_cast<int32_t>(http_code),
                              "HTTP status " + std::to_string(http_code));
                    if (http_code >= 400 && http_code < 500 && http_code != 408 && http_code != 429) {
                        break;  // Non-retryable 4xx
                    }
                } else {
                    set_error(chunk_err, FLAGON_HTTP_ERR_CORRUPT, static_cast<int32_t>(http_code),
                              "Short range response");
                }

                if (attempt + 1 < opt.max_retries) {
                    const size_t delay_idx = std::min<size_t>(
                        static_cast<size_t>(attempt),
                        (sizeof(kRetryDelaysSec) / sizeof(kRetryDelaysSec[0])) - 1
                    );
                    if (!sleep_interruptible(kRetryDelaysSec[delay_idx], opt, abort_flag)) {
                        set_error(chunk_err, FLAGON_HTTP_ERR_CANCELLED, 0, "Download cancelled");
                        break;
                    }
                }
            }

            if (!chunk_ok) {
                std::lock_guard lk(state_mu);
                if (!has_error) {
                    has_error = true;
                    first_error = chunk_err;
                }
                abort_flag.store(true, std::memory_order_release);
                return;
            }

            if (!write_all_pwrite(fd.get(), chunk_buf.data(), chunk_buf.size(), static_cast<off_t>(start))) {
                std::lock_guard lk(state_mu);
                if (!has_error) {
                    has_error = true;
                    set_error(first_error, FLAGON_HTTP_ERR_IO, 0,
                              std::string("pwrite failed: ") + std::strerror(errno));
                }
                abort_flag.store(true, std::memory_order_release);
                return;
            }

            {
                std::lock_guard lk(state_mu);
                completed[chunk_idx] = 1;
                ++completed_since_persist;
                if (opt.resume && completed_since_persist >= 4) {
                    completed_since_persist = 0;
                    save_resume_bitmap(resume_path, probe, chunk_bytes, completed);
                }
            }
        }
    };

    if (!pending.empty()) {
        std::vector<std::jthread> workers;
        workers.reserve(worker_count);
        for (size_t i = 0; i < worker_count; ++i) {
            workers.emplace_back(worker_fn);
        }
    }

    if (has_error) {
        if (opt.resume) {
            save_resume_bitmap(resume_path, probe, chunk_bytes, completed);
        } else {
            std::remove(part_path.c_str());
            std::remove(resume_path.c_str());
        }
        first_error.total_bytes = probe.total_bytes;
        return first_error;
    }

    if (check_cancelled(opt, abort_flag)) {
        if (opt.resume) {
            save_resume_bitmap(resume_path, probe, chunk_bytes, completed);
        }
        set_error(result, FLAGON_HTTP_ERR_CANCELLED, 0, "Download cancelled");
        return result;
    }

    struct stat st{};
    if (fstat(fd.get(), &st) != 0 || st.st_size != static_cast<off_t>(probe.total_bytes)) {
        std::remove(part_path.c_str());
        std::remove(resume_path.c_str());
        set_error(result, FLAGON_HTTP_ERR_CORRUPT, 0, "Final file size mismatch");
        return result;
    }

    if (opt.on_progress) {
        opt.on_progress(probe.total_bytes, probe.total_bytes, opt.user_data);
    }

    if (std::rename(part_path.c_str(), dest.c_str()) != 0) {
        set_error(result, FLAGON_HTTP_ERR_IO, 0, std::string("rename failed: ") + std::strerror(errno));
        return result;
    }
    std::remove(resume_path.c_str());

    result.status = FLAGON_HTTP_OK;
    result.http_code = 206;
    return result;
}

struct SingleStreamContext {
    int fd = -1;
    int64_t written = 0;
    int64_t expected_total = -1;
    const ResolvedOptions *opt = nullptr;
    const std::atomic<bool> *abort_flag = nullptr;
    std::chrono::steady_clock::time_point last_report{};
};

size_t single_write_cb(char *ptr, size_t size, size_t nmemb, void *userdata) {
    const size_t bytes = size * nmemb;
    auto *ctx = static_cast<SingleStreamContext *>(userdata);
    if (check_cancelled(*ctx->opt, *ctx->abort_flag)) return 0;
    if (!write_all_pwrite(ctx->fd, reinterpret_cast<const uint8_t *>(ptr), bytes, static_cast<off_t>(ctx->written))) {
        return 0;
    }
    ctx->written += static_cast<int64_t>(bytes);
    if (ctx->opt->on_progress) {
        const auto now = std::chrono::steady_clock::now();
        if (now - ctx->last_report >= std::chrono::milliseconds(200)) {
            ctx->last_report = now;
            ctx->opt->on_progress(ctx->written, ctx->expected_total, ctx->opt->user_data);
        }
    }
    return bytes;
}

int single_xfer_cb(void *clientp, curl_off_t dltotal, curl_off_t, curl_off_t, curl_off_t) {
    auto *ctx = static_cast<SingleStreamContext *>(clientp);
    if (dltotal > 0 && ctx->expected_total < 0) {
        ctx->expected_total = static_cast<int64_t>(dltotal);
    }
    return check_cancelled(*ctx->opt, *ctx->abort_flag) ? 1 : 0;
}

FlagonHttpResult download_single(
    const char *url,
    const char *dest_path,
    const ResolvedOptions &opt,
    int64_t known_total
) {
    FlagonHttpResult result{};
    const std::string dest(dest_path);
    const std::string part_path = dest + ".part";
    std::atomic<bool> abort_flag{false};

    for (int32_t attempt = 0; attempt < opt.max_retries; ++attempt) {
        if (check_cancelled(opt, abort_flag)) {
            set_error(result, FLAGON_HTTP_ERR_CANCELLED, 0, "Download cancelled");
            return result;
        }

        CurlHandle curl;
        if (!curl) {
            set_error(result, FLAGON_HTTP_ERR_NETWORK, 0, "curl_easy_init failed");
            return result;
        }

        FdGuard fd(open(part_path.c_str(), O_CREAT | O_RDWR | O_TRUNC, 0644));
        if (!fd) {
            set_error(result, FLAGON_HTTP_ERR_IO, 0, std::string("open .part failed: ") + std::strerror(errno));
            return result;
        }

        SingleStreamContext sctx{};
        sctx.fd = fd.get();
        sctx.written = 0;
        sctx.expected_total = known_total;
        sctx.opt = &opt;
        sctx.abort_flag = &abort_flag;
        sctx.last_report = std::chrono::steady_clock::now();

        configure_common_curl(curl.get(), opt, attempt > 0);
        curl_easy_setopt(curl.get(), CURLOPT_URL, url);
        curl_easy_setopt(curl.get(), CURLOPT_WRITEFUNCTION, single_write_cb);
        curl_easy_setopt(curl.get(), CURLOPT_WRITEDATA, &sctx);
        curl_easy_setopt(curl.get(), CURLOPT_NOPROGRESS, 0L);
        curl_easy_setopt(curl.get(), CURLOPT_XFERINFOFUNCTION, single_xfer_cb);
        curl_easy_setopt(curl.get(), CURLOPT_XFERINFODATA, &sctx);

        const CURLcode rc = curl_easy_perform(curl.get());
        long http_code = 0;
        curl_easy_getinfo(curl.get(), CURLINFO_RESPONSE_CODE, &http_code);

        if (rc == CURLE_OK && http_code >= 200 && http_code < 300) {
            if (sctx.expected_total > 0 && sctx.written != sctx.expected_total) {
                set_error(result, FLAGON_HTTP_ERR_CORRUPT, static_cast<int32_t>(http_code),
                          "Truncated single-stream download");
            } else {
                if (opt.on_progress) {
                    opt.on_progress(sctx.written, sctx.written, opt.user_data);
                }
                if (std::rename(part_path.c_str(), dest.c_str()) != 0) {
                    set_error(result, FLAGON_HTTP_ERR_IO, 0,
                              std::string("rename failed: ") + std::strerror(errno));
                    return result;
                }
                result.status = FLAGON_HTTP_OK;
                result.http_code = static_cast<int32_t>(http_code);
                result.total_bytes = sctx.written;
                return result;
            }
        } else if (check_cancelled(opt, abort_flag)) {
            std::remove(part_path.c_str());
            set_error(result, FLAGON_HTTP_ERR_CANCELLED, 0, "Download cancelled");
            return result;
        } else if (rc != CURLE_OK) {
            set_error(result, FLAGON_HTTP_ERR_NETWORK, static_cast<int32_t>(http_code),
                      curl_easy_strerror(rc));
        } else {
            set_error(result, FLAGON_HTTP_ERR_HTTP_STATUS, static_cast<int32_t>(http_code),
                      "HTTP status " + std::to_string(http_code));
            if (http_code >= 400 && http_code < 500 && http_code != 408 && http_code != 429) {
                std::remove(part_path.c_str());
                return result;
            }
        }

        if (attempt + 1 < opt.max_retries) {
            const size_t delay_idx = std::min<size_t>(
                static_cast<size_t>(attempt),
                (sizeof(kRetryDelaysSec) / sizeof(kRetryDelaysSec[0])) - 1
            );
            if (!sleep_interruptible(kRetryDelaysSec[delay_idx], opt, abort_flag)) {
                std::remove(part_path.c_str());
                set_error(result, FLAGON_HTTP_ERR_CANCELLED, 0, "Download cancelled");
                return result;
            }
        }
    }

    std::remove(part_path.c_str());
    return result;
}

}  // namespace

extern "C" {

FLAGON_HTTP_EXPORT void flagon_http_default_options(FlagonHttpDownloadOptions *options) {
    if (!options) return;
    options->max_workers = kDefaultWorkers;
    options->chunk_bytes = kDefaultChunkBytes;
    options->max_retries = kDefaultMaxRetries;
    options->connect_timeout_sec = kDefaultConnectTimeoutSec;
    options->low_speed_limit_bps = kDefaultLowSpeedLimitBps;
    options->low_speed_time_sec = kDefaultLowSpeedTimeSec;
    options->resume = true;
    options->on_progress = nullptr;
    options->is_cancelled = nullptr;
    options->user_data = nullptr;
}

FLAGON_HTTP_EXPORT FlagonHttpResult flagon_http_download(
    const char *url,
    const char *dest_path,
    const FlagonHttpDownloadOptions *options
) {
    FlagonHttpResult res{};
    if (!url || url[0] == '\0' || !dest_path || dest_path[0] == '\0') {
        set_error(res, FLAGON_HTTP_ERR_INVALID_ARG, 0, "url and dest_path must be non-empty");
        return res;
    }

    ensure_curl_global_init();
    const ResolvedOptions opt = resolve_options(options);
    std::atomic<bool> abort_flag{false};

    const auto probe = probe_url(url, opt, abort_flag);
    if (probe && probe->accepts_ranges && probe->total_bytes >= std::min(kRangeThresholdBytes, opt.chunk_bytes * 2)) {
        return download_ranged(*probe, dest_path, opt);
    }
    return download_single(
        probe ? probe->effective_url.c_str() : url,
        dest_path,
        opt,
        probe ? probe->total_bytes : -1
    );
}

}  // extern "C"
