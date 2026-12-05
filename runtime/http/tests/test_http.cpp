// Self-contained ASan+UBSan C++26 unit tests for runtime/http (libflagon_http).
// Spins up a local loopback HTTP/1.1 test server to verify:
//   1. Multi-chunk HTTP 206 Range download + exact byte integrity
//   2. Mid-stream TCP connection reset recovery via fresh-connect retry
//   3. Persistent .part + .resume checkpointing across simulated aborts
//   4. ETag change invalidating stale .part/.resume
//   5. Non-Range HTTP 200 single-stream fallback
//   6. Cooperative cancellation via is_cancelled callback

#include "flagon_http.h"

#include <arpa/inet.h>
#include <netinet/in.h>
#include <sys/socket.h>
#include <unistd.h>

#include <atomic>
#include <cassert>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <string_view>
#include <thread>
#include <vector>

namespace {

struct ServerConfig {
    std::vector<uint8_t> payload;
    std::string etag = "\"v1-test\"";
    bool accept_ranges = true;
    std::atomic<int> drop_first_n_range_requests{0};
    std::atomic<int> range_requests_served{0};
};

class LocalHttpServer {
public:
    explicit LocalHttpServer(ServerConfig &cfg) : cfg_(cfg) {
        listen_fd_ = socket(AF_INET, SOCK_STREAM, 0);
        assert(listen_fd_ >= 0);
        int one = 1;
        setsockopt(listen_fd_, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));

        sockaddr_in addr{};
        addr.sin_family = AF_INET;
        addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
        addr.sin_port = 0;
        assert(bind(listen_fd_, reinterpret_cast<sockaddr *>(&addr), sizeof(addr)) == 0);
        assert(listen(listen_fd_, 16) == 0);

        socklen_t len = sizeof(addr);
        assert(getsockname(listen_fd_, reinterpret_cast<sockaddr *>(&addr), &len) == 0);
        port_ = ntohs(addr.sin_port);

        thread_ = std::thread([this] { serve_loop(); });
    }

    ~LocalHttpServer() {
        stop_.store(true);
        shutdown(listen_fd_, SHUT_RDWR);
        close(listen_fd_);
        if (thread_.joinable()) thread_.join();
    }

    std::string url(std::string_view path = "/installer.msi") const {
        return "http://127.0.0.1:" + std::to_string(port_) + std::string(path);
    }

private:
    static bool send_all(int fd, const void *data, size_t len) {
        const auto *p = static_cast<const uint8_t *>(data);
        size_t sent = 0;
        while (sent < len) {
            ssize_t n = send(fd, p + sent, len - sent, 0);
            if (n <= 0) return false;
            sent += static_cast<size_t>(n);
        }
        return true;
    }

    void handle_client(int fd) {
        char req_buf[4096];
        size_t used = 0;
        while (used < sizeof(req_buf) - 1) {
            ssize_t n = recv(fd, req_buf + used, sizeof(req_buf) - 1 - used, 0);
            if (n <= 0) {
                close(fd);
                return;
            }
            used += static_cast<size_t>(n);
            req_buf[used] = '\0';
            if (std::strstr(req_buf, "\r\n\r\n") != nullptr) break;
        }

        std::string_view req(req_buf, used);
        const bool is_head = req.starts_with("HEAD ");
        int64_t r_start = -1;
        int64_t r_end = -1;
        if (const size_t pos = req.find("Range: bytes="); pos != std::string_view::npos) {
            const char *p = req_buf + pos + 13;
            char *dash = nullptr;
            r_start = std::strtoll(p, &dash, 10);
            if (dash && *dash == '-') {
                r_end = std::strtoll(dash + 1, nullptr, 10);
            }
        }

        const size_t total = cfg_.payload.size();
        std::string hdr;
        if (is_head) {
            hdr = "HTTP/1.1 200 OK\r\n"
                  "Content-Length: " + std::to_string(total) + "\r\n"
                  "ETag: " + cfg_.etag + "\r\n"
                  + (cfg_.accept_ranges ? "Accept-Ranges: bytes\r\n" : "Accept-Ranges: none\r\n")
                  + "Connection: close\r\n\r\n";
            send_all(fd, hdr.data(), hdr.size());
        } else if (cfg_.accept_ranges && r_start >= 0 && r_end >= r_start && static_cast<size_t>(r_end) < total) {
            cfg_.range_requests_served.fetch_add(1);
            const size_t slice_len = static_cast<size_t>(r_end - r_start + 1);
            hdr = "HTTP/1.1 206 Partial Content\r\n"
                  "Content-Length: " + std::to_string(slice_len) + "\r\n"
                  "Content-Range: bytes " + std::to_string(r_start) + "-" + std::to_string(r_end) + "/"
                  + std::to_string(total) + "\r\n"
                  "ETag: " + cfg_.etag + "\r\n"
                  "Accept-Ranges: bytes\r\n"
                  "Connection: close\r\n\r\n";
            send_all(fd, hdr.data(), hdr.size());

            // Simulate a mid-stream connection reset on the first N range requests.
            if (cfg_.drop_first_n_range_requests.fetch_sub(1) > 0) {
                const size_t half = slice_len / 2;
                if (half > 0) send_all(fd, cfg_.payload.data() + r_start, half);
                close(fd);
                return;
            }
            send_all(fd, cfg_.payload.data() + r_start, slice_len);
        } else {
            hdr = "HTTP/1.1 200 OK\r\n"
                  "Content-Length: " + std::to_string(total) + "\r\n"
                  "ETag: " + cfg_.etag + "\r\n"
                  "Connection: close\r\n\r\n";
            send_all(fd, hdr.data(), hdr.size());
            send_all(fd, cfg_.payload.data(), total);
        }
        close(fd);
    }

    void serve_loop() {
        while (!stop_.load()) {
            sockaddr_in cli{};
            socklen_t clilen = sizeof(cli);
            int fd = accept(listen_fd_, reinterpret_cast<sockaddr *>(&cli), &clilen);
            if (fd < 0) {
                if (stop_.load()) break;
                continue;
            }
            handle_client(fd);
        }
    }

    ServerConfig &cfg_;
    int listen_fd_ = -1;
    uint16_t port_ = 0;
    std::atomic<bool> stop_{false};
    std::thread thread_;
};

std::vector<uint8_t> make_pattern(size_t n, uint8_t seed) {
    std::vector<uint8_t> out(n);
    for (size_t i = 0; i < n; ++i) {
        out[i] = static_cast<uint8_t>((i * 31u + seed) & 0xFFu);
    }
    return out;
}

std::vector<uint8_t> read_file_bytes(const std::string &path) {
    FILE *fp = std::fopen(path.c_str(), "rb");
    assert(fp != nullptr);
    std::fseek(fp, 0, SEEK_END);
    const long sz = std::ftell(fp);
    assert(sz >= 0);
    std::rewind(fp);
    std::vector<uint8_t> out(static_cast<size_t>(sz));
    if (sz > 0) {
        assert(std::fread(out.data(), 1, out.size(), fp) == out.size());
    }
    std::fclose(fp);
    return out;
}

void cleanup(const std::string &path) {
    std::remove(path.c_str());
    std::remove((path + ".part").c_str());
    std::remove((path + ".resume").c_str());
}

void test_ranged_with_midstream_drops() {
    ServerConfig cfg{};
    cfg.payload = make_pattern(256 * 1024 + 333, 7);  // 256 KiB + tail
    cfg.drop_first_n_range_requests.store(2);         // force 2 mid-stream resets
    LocalHttpServer srv(cfg);

    const std::string dest = "/tmp/flagon_http_test_ranged.bin";
    cleanup(dest);

    FlagonHttpDownloadOptions opts{};
    flagon_http_default_options(&opts);
    opts.chunk_bytes = 64 * 1024;
    opts.max_workers = 4;
    opts.max_retries = 5;

    std::atomic<int64_t> max_seen{0};
    opts.on_progress = [](int64_t done, int64_t total, void *ud) {
        auto *m = static_cast<std::atomic<int64_t> *>(ud);
        assert(done >= 0 && done <= total);
        int64_t prev = m->load();
        while (done > prev && !m->compare_exchange_weak(prev, done)) {}
    };
    opts.user_data = &max_seen;

    const FlagonHttpResult res = flagon_http_download(srv.url().c_str(), dest.c_str(), &opts);
    assert(res.status == FLAGON_HTTP_OK);
    assert(res.total_bytes == static_cast<int64_t>(cfg.payload.size()));
    assert(max_seen.load() == res.total_bytes);
    assert(read_file_bytes(dest) == cfg.payload);
    // 5 chunks + 2 dropped retries = 7 range requests
    assert(cfg.range_requests_served.load() == 7);
    cleanup(dest);
    std::printf("PASS: test_ranged_with_midstream_drops\n");
}

void test_resume_skips_completed_chunks_and_etag_invalidates() {
    ServerConfig cfg{};
    cfg.payload = make_pattern(256 * 1024, 19);  // 4 chunks of 64 KiB
    cfg.etag = "\"etag-A\"";
    LocalHttpServer srv(cfg);

    const std::string dest = "/tmp/flagon_http_test_resume.bin";
    cleanup(dest);

    // Pre-populate .part with chunks 0 and 2 completed, plus matching .resume manifest.
    {
        FILE *fp = std::fopen((dest + ".part").c_str(), "wb");
        assert(fp != nullptr);
        std::vector<uint8_t> zeros(cfg.payload.size(), 0);
        std::memcpy(zeros.data(), cfg.payload.data(), 64 * 1024);
        std::memcpy(zeros.data() + 128 * 1024, cfg.payload.data() + 128 * 1024, 64 * 1024);
        assert(std::fwrite(zeros.data(), 1, zeros.size(), fp) == zeros.size());
        std::fclose(fp);

        FILE *rfp = std::fopen((dest + ".resume").c_str(), "wb");
        assert(rfp != nullptr);
        std::fprintf(rfp, "v1\ntotal=%zu\nchunk=%d\netag=%s\nlm=\nbits=1010\n",
                     cfg.payload.size(), 64 * 1024, cfg.etag.c_str());
        std::fclose(rfp);
    }

    FlagonHttpDownloadOptions opts{};
    flagon_http_default_options(&opts);
    opts.chunk_bytes = 64 * 1024;
    opts.max_workers = 2;

    const FlagonHttpResult res = flagon_http_download(srv.url().c_str(), dest.c_str(), &opts);
    assert(res.status == FLAGON_HTTP_OK);
    assert(read_file_bytes(dest) == cfg.payload);
    // Only the 2 missing chunks (1 and 3) should have been fetched!
    assert(cfg.range_requests_served.load() == 2);

    // Now test ETag invalidation: plant stale .part/.resume with old ETag -> must fetch all 4 chunks.
    cleanup(dest);
    cfg.range_requests_served.store(0);
    {
        FILE *fp = std::fopen((dest + ".part").c_str(), "wb");
        std::vector<uint8_t> junk(cfg.payload.size(), 0xAA);
        assert(std::fwrite(junk.data(), 1, junk.size(), fp) == junk.size());
        std::fclose(fp);

        FILE *rfp = std::fopen((dest + ".resume").c_str(), "wb");
        std::fprintf(rfp, "v1\ntotal=%zu\nchunk=%d\netag=\"etag-OLD\"\nlm=\nbits=1110\n",
                     cfg.payload.size(), 64 * 1024);
        std::fclose(rfp);
    }

    const FlagonHttpResult res2 = flagon_http_download(srv.url().c_str(), dest.c_str(), &opts);
    assert(res2.status == FLAGON_HTTP_OK);
    assert(read_file_bytes(dest) == cfg.payload);
    assert(cfg.range_requests_served.load() == 4);
    cleanup(dest);
    std::printf("PASS: test_resume_skips_completed_chunks_and_etag_invalidates\n");
}

void test_single_stream_fallback_and_cancel() {
    ServerConfig cfg{};
    cfg.payload = make_pattern(96 * 1024 + 17, 42);
    cfg.accept_ranges = false;
    LocalHttpServer srv(cfg);

    const std::string dest = "/tmp/flagon_http_test_single.bin";
    cleanup(dest);

    FlagonHttpDownloadOptions opts{};
    flagon_http_default_options(&opts);
    const FlagonHttpResult res = flagon_http_download(srv.url().c_str(), dest.c_str(), &opts);
    assert(res.status == FLAGON_HTTP_OK);
    assert(read_file_bytes(dest) == cfg.payload);

    // Cooperative cancel check
    cleanup(dest);
    std::atomic<bool> cancelled{true};
    opts.is_cancelled = [](void *ud) -> bool {
        return static_cast<std::atomic<bool> *>(ud)->load();
    };
    opts.user_data = &cancelled;
    const FlagonHttpResult cres = flagon_http_download(srv.url().c_str(), dest.c_str(), &opts);
    assert(cres.status == FLAGON_HTTP_ERR_CANCELLED);
    cleanup(dest);
    std::printf("PASS: test_single_stream_fallback_and_cancel\n");
}

}  // namespace

int main() {
    test_ranged_with_midstream_drops();
    test_resume_skips_completed_chunks_and_etag_invalidates();
    test_single_stream_fallback_and_cancel();
    std::printf("ALL runtime/http unit tests PASSED\n");
    return 0;
}
