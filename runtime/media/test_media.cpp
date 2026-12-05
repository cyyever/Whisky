/*
 * Native macOS x86_64 ASan+UBSan unit test suite for Flagon Media Engine.
 * Exercises video converter, audio resampler, H.264, WMV1, AAC, and WMAv2
 * using real test vectors from vendor/proton-wine/dlls/mf/tests/.
 */

#include "flagon_media.h"

#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <memory>
#include <vector>

#ifndef MF_TEST_DIR
#define MF_TEST_DIR "../../vendor/proton-wine/dlls/mf/tests"
#endif

namespace {

int g_failures = 0;

#define CHECK(cond, msg, ...)                                                     \
    do {                                                                          \
        if (!(cond)) {                                                            \
            std::fprintf(stderr, "FAIL [%s:%d]: " msg "\n",                       \
                         __FILE__, __LINE__, ##__VA_ARGS__);                      \
            ++g_failures;                                                         \
            return;                                                               \
        }                                                                         \
    } while (0)

bool read_file(const char *rel_name, std::vector<uint8_t> &out) {
    char path[512];
    std::snprintf(path, sizeof(path), "%s/%s", MF_TEST_DIR, rel_name);
    FILE *f = std::fopen(path, "rb");
    if (!f) {
        std::fprintf(stderr, "Cannot open test vector: %s\n", path);
        return false;
    }
    std::fseek(f, 0, SEEK_END);
    const long sz = std::ftell(f);
    std::fseek(f, 0, SEEK_SET);
    if (sz <= 0) {
        std::fclose(f);
        return false;
    }
    out.resize(static_cast<size_t>(sz));
    const size_t n = std::fread(out.data(), 1, out.size(), f);
    std::fclose(f);
    return n == out.size();
}

/* 1. Video Converter: NV12 -> BGRA (top-down & bottom-up), scaling, YV12, error checks */
void test_video_converter() {
    std::printf("[TEST] video_converter...\n");

    const uint32_t w = 64, h = 48;
    const uint32_t nv12_size = w * h + w * (h / 2);
    std::vector<uint8_t> nv12(nv12_size, 128);
    /* Top half bright (Y=220), bottom half dark (Y=32) so bottom-up flip is distinguishable. */
    for (uint32_t y = 0; y < h; ++y) {
        std::memset(nv12.data() + y * w, y < h / 2 ? 220 : 32, w);
    }

    flagon_video_format in_fmt{};
    in_fmt.pix_fmt = FLAGON_PIX_FMT_NV12;
    in_fmt.width = w;
    in_fmt.height = h;

    flagon_video_format out_top{};
    out_top.pix_fmt = FLAGON_PIX_FMT_BGRA;
    out_top.width = w;
    out_top.height = h;
    out_top.stride = static_cast<int32_t>(w * 4);

    flagon_video_converter_t *conv = nullptr;
    CHECK(flagon_video_converter_create(&in_fmt, &out_top, &conv) == FLAGON_OK && conv != nullptr,
          "create NV12->BGRA top-down failed");

    std::vector<uint8_t> bgra_top(w * h * 4, 0);
    /* Buffer too small check */
    CHECK(flagon_video_converter_convert(conv, nv12.data(), nv12_size, bgra_top.data(), 16) ==
              FLAGON_ERR_BUFFER_TOO_SMALL,
          "expected BUFFER_TOO_SMALL");
    CHECK(flagon_video_converter_convert(conv, nv12.data(), nv12_size, bgra_top.data(),
                                         static_cast<uint32_t>(bgra_top.size())) == FLAGON_OK,
          "convert NV12->BGRA top-down failed");
    flagon_video_converter_destroy(conv);

    /* Bottom-up RGB (negative stride) */
    flagon_video_format out_bot = out_top;
    out_bot.stride = -static_cast<int32_t>(w * 4);
    conv = nullptr;
    CHECK(flagon_video_converter_create(&in_fmt, &out_bot, &conv) == FLAGON_OK && conv != nullptr,
          "create NV12->BGRA bottom-up failed");

    std::vector<uint8_t> bgra_bot(w * h * 4, 0);
    CHECK(flagon_video_converter_convert(conv, nv12.data(), nv12_size, bgra_bot.data(),
                                         static_cast<uint32_t>(bgra_bot.size())) == FLAGON_OK,
          "convert NV12->BGRA bottom-up failed");
    flagon_video_converter_destroy(conv);

    /* Top row of top-down should be bright (>200), bottom row dark (<50).
     * Bottom-up should have the exact opposite: row 0 dark, last row bright. */
    CHECK(bgra_top[0] > 200 && bgra_top[(h - 1) * w * 4] < 50,
          "top-down brightness mismatch: top=%u bot=%u", bgra_top[0], bgra_top[(h - 1) * w * 4]);
    CHECK(bgra_bot[0] < 50 && bgra_bot[(h - 1) * w * 4] > 200,
          "bottom-up brightness mismatch: row0=%u last=%u", bgra_bot[0], bgra_bot[(h - 1) * w * 4]);

    /* Scale down BGRA 64x48 -> YV12 32x24 */
    flagon_video_format out_yv12{};
    out_yv12.pix_fmt = FLAGON_PIX_FMT_YV12;
    out_yv12.width = 32;
    out_yv12.height = 24;
    conv = nullptr;
    CHECK(flagon_video_converter_create(&out_top, &out_yv12, &conv) == FLAGON_OK,
          "create BGRA->YV12 scaled failed");
    std::vector<uint8_t> yv12(32 * 24 * 3 / 2, 0);
    CHECK(flagon_video_converter_convert(conv, bgra_top.data(),
                                         static_cast<uint32_t>(bgra_top.size()),
                                         yv12.data(), static_cast<uint32_t>(yv12.size())) == FLAGON_OK,
          "convert BGRA->YV12 scaled failed");
    flagon_video_converter_destroy(conv);
    CHECK(yv12[0] > 190 && yv12[23 * 32] < 60,
          "YV12 scaled luma mismatch: top=%u bot=%u", yv12[0], yv12[23 * 32]);

    std::printf("  PASS (NV12->BGRA top-down/bottom-up, BGRA->YV12 2x downscale)\n");
}

/* 2. Audio Resampler: 44.1kHz S16 -> 48kHz F32 + drain + RMS + flush + S24 roundtrip */
void test_audio_resampler() {
    std::printf("[TEST] audio_resampler...\n");

    flagon_audio_format in_fmt{FLAGON_SAMPLE_FMT_S16, 2, 44100, 0};
    flagon_audio_format out_fmt{FLAGON_SAMPLE_FMT_F32, 2, 48000, 0};

    flagon_audio_resampler_t *r = nullptr;
    CHECK(flagon_audio_resampler_create(&in_fmt, &out_fmt, &r) == FLAGON_OK && r != nullptr,
          "resampler create failed");

    /* Generate 0.1s of 440Hz stereo sine wave (amplitude 0.5 -> RMS ~0.3535) */
    const uint32_t in_frames = 4410;
    std::vector<int16_t> in_pcm(in_frames * 2);
    for (uint32_t i = 0; i < in_frames; ++i) {
        const double s = 0.5 * std::sin(2.0 * 3.14159265358979323846 * 440.0 * i / 44100.0);
        const auto v = static_cast<int16_t>(s * 32767.0);
        in_pcm[i * 2 + 0] = v;
        in_pcm[i * 2 + 1] = v;
    }

    CHECK(flagon_audio_resampler_push(r, in_pcm.data(),
                                      static_cast<uint32_t>(in_pcm.size() * sizeof(int16_t))) == FLAGON_OK,
          "resampler push failed");
    CHECK(flagon_audio_resampler_drain(r) == FLAGON_OK, "resampler drain failed");

    std::vector<float> out_pcm;
    float chunk[1024];
    for (;;) {
        uint32_t got = 0, rem = 0;
        const flagon_status_t st =
            flagon_audio_resampler_pull(r, chunk, sizeof(chunk), &got, &rem);
        if (st == FLAGON_ERR_NEED_MORE_INPUT) break;
        CHECK(st == FLAGON_OK, "resampler pull failed: %d", st);
        const size_t n = got / sizeof(float);
        out_pcm.insert(out_pcm.end(), chunk, chunk + n);
    }

    const uint32_t out_frames = static_cast<uint32_t>(out_pcm.size() / 2);
    CHECK(out_frames >= 4700 && out_frames <= 4900,
          "unexpected resampled frame count: %u (expected ~4800)", out_frames);

    double sum_sq = 0.0;
    for (float v : out_pcm) sum_sq += static_cast<double>(v) * v;
    const double rms = std::sqrt(sum_sq / static_cast<double>(out_pcm.size()));
    CHECK(rms > 0.30 && rms < 0.40, "unexpected resampled RMS: %.4f (expected ~0.3535)", rms);

    /* Flush should clear buffered state cleanly */
    CHECK(flagon_audio_resampler_push(r, in_pcm.data(), 400) == FLAGON_OK, "push before flush failed");
    CHECK(flagon_audio_resampler_flush(r) == FLAGON_OK, "flush failed");
    uint32_t got = 0, rem = 0;
    CHECK(flagon_audio_resampler_pull(r, chunk, sizeof(chunk), &got, &rem) == FLAGON_ERR_NEED_MORE_INPUT,
          "expected empty FIFO after flush");
    flagon_audio_resampler_destroy(r);

    /* 24-bit packed PCM pass-through */
    flagon_audio_format s24_fmt{FLAGON_SAMPLE_FMT_S24, 1, 48000, 0};
    r = nullptr;
    CHECK(flagon_audio_resampler_create(&s24_fmt, &s24_fmt, &r) == FLAGON_OK, "s24 create failed");
    uint8_t s24_in[3 * 4] = {0x12, 0x34, 0x56, 0x00, 0x00, 0x7f, 0x00, 0x00, 0x80, 0xff, 0xff, 0x7f};
    uint8_t s24_out[3 * 4] = {};
    CHECK(flagon_audio_resampler_push(r, s24_in, sizeof(s24_in)) == FLAGON_OK, "s24 push failed");
    CHECK(flagon_audio_resampler_drain(r) == FLAGON_OK, "s24 drain failed");
    CHECK(flagon_audio_resampler_pull(r, s24_out, sizeof(s24_out), &got, &rem) == FLAGON_OK &&
              got == sizeof(s24_in),
          "s24 pull failed: got=%u", got);
    CHECK(std::memcmp(s24_in, s24_out, sizeof(s24_in)) == 0, "s24 round-trip mismatch");
    flagon_audio_resampler_destroy(r);

    std::printf("  PASS (44.1k->48k frames=%u RMS=%.4f, flush, S24 round-trip)\n", out_frames, rms);
}

/* 3. H.264 decoder + stream change + 16-byte align + edge replication */
void test_h264_decoder() {
    std::printf("[TEST] h264_decoder (h264data.bin + stream change)...\n");

    CHECK(flagon_video_decoder_check(FLAGON_VIDEO_CODEC_H264) == FLAGON_OK,
          "H.264 decoder not available");

    std::vector<uint8_t> data;
    CHECK(read_file("h264data.bin", data), "failed to read h264data.bin");

    flagon_video_decoder_config cfg{};
    cfg.codec = FLAGON_VIDEO_CODEC_H264;
    cfg.width = 32;  /* deliberately smaller to trigger MEDIA_CHANGED */
    cfg.height = 32;
    cfg.flags = FLAGON_VIDEO_DEC_FLAG_LOW_LATENCY |
                FLAGON_VIDEO_DEC_FLAG_ALIGN_16 |
                FLAGON_VIDEO_DEC_FLAG_EDGE_REPLICATE;
    cfg.output.pix_fmt = FLAGON_PIX_FMT_NV12;
    cfg.output.width = 32;
    cfg.output.height = 32;

    flagon_video_decoder_t *dec = nullptr;
    CHECK(flagon_video_decoder_create(&cfg, nullptr, 0, &dec) == FLAGON_OK && dec != nullptr,
          "H.264 create failed");

    flagon_packet pkt{};
    pkt.data = data.data();
    pkt.size = static_cast<uint32_t>(data.size());
    pkt.flags = FLAGON_PKT_FLAG_HAS_PTS;
    pkt.pts = 333667;
    pkt.duration = 333667;

    CHECK(flagon_video_decoder_process_input(dec, &pkt) == FLAGON_OK, "H.264 process_input failed");
    CHECK(flagon_video_decoder_drain(dec) == FLAGON_OK, "H.264 drain failed");

    std::vector<uint8_t> frame_buf(256 * 256 * 2, 0);
    flagon_video_out_info info{};
    flagon_status_t st = flagon_video_decoder_process_output(
        dec, frame_buf.data(), static_cast<uint32_t>(frame_buf.size()), 0, &info);
    CHECK(st == FLAGON_ERR_MEDIA_CHANGED, "expected MEDIA_CHANGED on first frame, got %d", st);
    CHECK(info.width > 32 && info.height > 32,
          "unexpected H.264 dimensions: %ux%u", info.width, info.height);

    const uint32_t dec_w = info.width;
    const uint32_t dec_h = info.height;
    const uint32_t aligned_w = (dec_w + 15u) & ~15u;
    const uint32_t aligned_h = (dec_h + 15u) & ~15u;
    flagon_video_format new_out{};
    new_out.pix_fmt = FLAGON_PIX_FMT_NV12;
    new_out.width = aligned_w;
    new_out.height = aligned_h;
    CHECK(flagon_video_decoder_set_output_format(dec, &new_out) == FLAGON_OK,
          "set_output_format failed");

    int decoded_frames = 0;
    uint64_t luma_sum = 0;
    for (;;) {
        st = flagon_video_decoder_process_output(
            dec, frame_buf.data(), static_cast<uint32_t>(frame_buf.size()), 0, &info);
        if (st == FLAGON_ERR_NEED_MORE_INPUT) break;
        CHECK(st == FLAGON_OK, "H.264 process_output failed: %d", st);
        CHECK(info.size == aligned_w * aligned_h * 3 / 2,
              "unexpected NV12 frame size: %u", info.size);
        if (aligned_w > dec_w) {
            CHECK(frame_buf[aligned_w - 1] == frame_buf[dec_w - 1],
                  "horizontal edge replication mismatch");
        }
        if (aligned_h > dec_h) {
            CHECK(frame_buf[(aligned_h - 1) * aligned_w] == frame_buf[(dec_h - 1) * aligned_w],
                  "vertical edge replication mismatch");
        }
        for (uint32_t i = 0; i < aligned_w * aligned_h; ++i) luma_sum += frame_buf[i];
        ++decoded_frames;
    }

    CHECK(decoded_frames >= 1, "expected >=1 decoded H.264 frames, got %d", decoded_frames);
    CHECK(luma_sum > 0, "decoded H.264 luma is all zero");
    flagon_video_decoder_destroy(dec);

    std::printf("  PASS (frames=%d dims=%ux%u aligned=%ux%u)\n",
                decoded_frames, dec_w, dec_h, aligned_w, aligned_h);
}

/* 4. WMV1 decoder using wmvencdata.bin */
void test_wmv1_decoder() {
    std::printf("[TEST] wmv1_decoder (wmvencdata.bin)...\n");

    CHECK(flagon_video_decoder_check(FLAGON_VIDEO_CODEC_WMV1) == FLAGON_OK,
          "WMV1 decoder not available");

    std::vector<uint8_t> data;
    CHECK(read_file("wmvencdata.bin", data), "failed to read wmvencdata.bin");

    flagon_video_decoder_config cfg{};
    cfg.codec = FLAGON_VIDEO_CODEC_WMV1;
    cfg.codec_tag = 0x31564d57u; /* 'WMV1' */
    cfg.width = 96;
    cfg.height = 96;
    cfg.output.pix_fmt = FLAGON_PIX_FMT_NV12;
    cfg.output.width = 96;
    cfg.output.height = 96;

    flagon_video_decoder_t *dec = nullptr;
    CHECK(flagon_video_decoder_create(&cfg, nullptr, 0, &dec) == FLAGON_OK && dec != nullptr,
          "WMV1 create failed");

    std::vector<uint8_t> frame_buf(96 * 96 * 4, 0);
    int decoded_frames = 0;
    uint64_t luma_sum = 0;
    size_t pos = 0;
    int64_t pts = 0;

    while (pos + 4 <= data.size()) {
        uint32_t pkt_len = 0;
        std::memcpy(&pkt_len, data.data() + pos, 4);
        pos += 4;
        if (pkt_len == 0 || pos + pkt_len > data.size()) break;

        flagon_packet pkt{};
        pkt.data = data.data() + pos;
        pkt.size = pkt_len;
        pkt.flags = FLAGON_PKT_FLAG_HAS_PTS;
        pkt.pts = pts;
        pkt.duration = 333333;
        pts += 333333;
        pos += pkt_len;

        CHECK(flagon_video_decoder_process_input(dec, &pkt) == FLAGON_OK, "WMV1 input failed");

        flagon_video_out_info info{};
        while (flagon_video_decoder_process_output(
                   dec, frame_buf.data(), static_cast<uint32_t>(frame_buf.size()), 0, &info) ==
               FLAGON_OK) {
            CHECK(info.width == 96 && info.height == 96,
                  "unexpected WMV1 dims: %ux%u", info.width, info.height);
            for (uint32_t i = 0; i < 96 * 96; ++i) luma_sum += frame_buf[i];
            ++decoded_frames;
        }
    }

    CHECK(flagon_video_decoder_drain(dec) == FLAGON_OK, "WMV1 drain failed");
    flagon_video_out_info info{};
    while (flagon_video_decoder_process_output(
               dec, frame_buf.data(), static_cast<uint32_t>(frame_buf.size()), 0, &info) ==
           FLAGON_OK) {
        for (uint32_t i = 0; i < 96 * 96; ++i) luma_sum += frame_buf[i];
        ++decoded_frames;
    }

    CHECK(decoded_frames >= 1, "expected >=1 decoded WMV1 frames, got %d", decoded_frames);
    CHECK(luma_sum > 0, "decoded WMV1 luma is all zero");
    flagon_video_decoder_destroy(dec);

    std::printf("  PASS (frames=%d 96x96 NV12)\n", decoded_frames);
}

/* 5. AAC decoder using aacencdata.bin */
void test_aac_decoder() {
    std::printf("[TEST] aac_decoder (aacencdata.bin)...\n");

    CHECK(flagon_audio_decoder_check(FLAGON_AUDIO_CODEC_AAC) == FLAGON_OK,
          "AAC decoder not available");

    std::vector<uint8_t> data;
    CHECK(read_file("aacencdata.bin", data), "failed to read aacencdata.bin");

    /* AudioSpecificConfig from test_aac_codec_data[12..13]: 44100 Hz mono AAC-LC */
    const uint8_t asc[2] = {0x12, 0x08};

    flagon_audio_decoder_config cfg{};
    cfg.codec = FLAGON_AUDIO_CODEC_AAC;
    cfg.channels = 1;
    cfg.sample_rate = 44100;
    cfg.bits_per_sample = 16;
    cfg.avg_bytes_per_sec = 12000;
    cfg.output.sample_fmt = FLAGON_SAMPLE_FMT_S16;
    cfg.output.channels = 1;
    cfg.output.sample_rate = 44100;

    flagon_audio_decoder_t *dec = nullptr;
    CHECK(flagon_audio_decoder_create(&cfg, asc, sizeof(asc), &dec) == FLAGON_OK && dec != nullptr,
          "AAC create failed");

    std::vector<int16_t> pcm;
    int16_t out_buf[2048];
    size_t pos = 0;
    int64_t pts = 0;

    while (pos + 4 <= data.size()) {
        uint32_t pkt_len = 0;
        std::memcpy(&pkt_len, data.data() + pos, 4);
        pos += 4;
        if (pkt_len == 0 || pos + pkt_len > data.size()) break;

        flagon_packet pkt{};
        pkt.data = data.data() + pos;
        pkt.size = pkt_len;
        pkt.flags = FLAGON_PKT_FLAG_HAS_PTS;
        pkt.pts = pts;
        pts += 232200;
        pos += pkt_len;

        CHECK(flagon_audio_decoder_process_input(dec, &pkt) == FLAGON_OK, "AAC input failed");

        flagon_audio_out_info info{};
        while (flagon_audio_decoder_process_output(dec, out_buf, sizeof(out_buf), &info) ==
               FLAGON_OK) {
            pcm.insert(pcm.end(), out_buf, out_buf + info.size / sizeof(int16_t));
        }
    }

    CHECK(flagon_audio_decoder_drain(dec) == FLAGON_OK, "AAC drain failed");
    flagon_audio_out_info info{};
    while (flagon_audio_decoder_process_output(dec, out_buf, sizeof(out_buf), &info) == FLAGON_OK) {
        pcm.insert(pcm.end(), out_buf, out_buf + info.size / sizeof(int16_t));
    }

    CHECK(pcm.size() > 10000, "unexpectedly few AAC decoded samples: %zu", pcm.size());
    double sum_sq = 0.0;
    for (int16_t s : pcm) {
        const double v = static_cast<double>(s) / 32768.0;
        sum_sq += v * v;
    }
    const double rms = std::sqrt(sum_sq / static_cast<double>(pcm.size()));
    CHECK(rms > 0.01, "AAC decoded audio is silent (RMS=%.6f)", rms);
    flagon_audio_decoder_destroy(dec);

    std::printf("  PASS (samples=%zu RMS=%.4f)\n", pcm.size(), rms);
}

/* 6. WMAv2 decoder using wmaencdata.bin */
void test_wma2_decoder() {
    std::printf("[TEST] wma2_decoder (wmaencdata.bin)...\n");

    CHECK(flagon_audio_decoder_check(FLAGON_AUDIO_CODEC_WMAV2) == FLAGON_OK,
          "WMAv2 decoder not available");

    std::vector<uint8_t> data;
    CHECK(read_file("wmaencdata.bin", data), "failed to read wmaencdata.bin");

    const uint8_t wma_extradata[10] = {0, 0x44, 0, 0, 0x17, 0, 0, 0, 0, 0};
    const uint32_t block_size = 1487;
    CHECK(data.size() % block_size == 0, "wmaencdata.bin size %zu not multiple of %u",
          data.size(), block_size);

    flagon_audio_decoder_config cfg{};
    cfg.codec = FLAGON_AUDIO_CODEC_WMAV2;
    cfg.channels = 2;
    cfg.sample_rate = 22050;
    cfg.bits_per_sample = 16;
    cfg.block_align = block_size;
    cfg.avg_bytes_per_sec = 4003;
    cfg.output.sample_fmt = FLAGON_SAMPLE_FMT_S16;
    cfg.output.channels = 2;
    cfg.output.sample_rate = 22050;

    flagon_audio_decoder_t *dec = nullptr;
    CHECK(flagon_audio_decoder_create(&cfg, wma_extradata, sizeof(wma_extradata), &dec) ==
                  FLAGON_OK &&
              dec != nullptr,
          "WMAv2 create failed");

    std::vector<int16_t> pcm;
    int16_t out_buf[4096];
    for (size_t pos = 0; pos + block_size <= data.size(); pos += block_size) {
        flagon_packet pkt{};
        pkt.data = data.data() + pos;
        pkt.size = block_size;
        pkt.flags = FLAGON_PKT_FLAG_HAS_PTS;
        pkt.pts = static_cast<int64_t>((pos / block_size) * 928798);

        CHECK(flagon_audio_decoder_process_input(dec, &pkt) == FLAGON_OK, "WMAv2 input failed");

        flagon_audio_out_info info{};
        while (flagon_audio_decoder_process_output(dec, out_buf, sizeof(out_buf), &info) ==
               FLAGON_OK) {
            pcm.insert(pcm.end(), out_buf, out_buf + info.size / sizeof(int16_t));
        }
    }

    CHECK(flagon_audio_decoder_drain(dec) == FLAGON_OK, "WMAv2 drain failed");
    flagon_audio_out_info info{};
    while (flagon_audio_decoder_process_output(dec, out_buf, sizeof(out_buf), &info) == FLAGON_OK) {
        pcm.insert(pcm.end(), out_buf, out_buf + info.size / sizeof(int16_t));
    }

    CHECK(pcm.size() > 4000, "unexpectedly few WMAv2 decoded samples: %zu", pcm.size());
    double sum_sq = 0.0;
    for (int16_t s : pcm) {
        const double v = static_cast<double>(s) / 32768.0;
        sum_sq += v * v;
    }
    const double rms = std::sqrt(sum_sq / static_cast<double>(pcm.size()));
    CHECK(rms > 0.01, "WMAv2 decoded audio is silent (RMS=%.6f)", rms);
    flagon_audio_decoder_destroy(dec);

    std::printf("  PASS (samples=%zu RMS=%.4f)\n", pcm.size(), rms);
}

/* 7. 6-channel (5.1) audio with unspecified channel_mask=0 -> 5.1 & stereo downmix */
void test_multichannel_audio_downmix() {
    std::printf("[TEST] multichannel_audio_downmix (6ch mask=0 -> 2ch stereo)...\n");

    flagon_audio_format in_fmt{};
    in_fmt.sample_fmt = FLAGON_SAMPLE_FMT_S16;
    in_fmt.channels = 6;
    in_fmt.sample_rate = 48000;
    in_fmt.channel_mask = 0; /* unspecified mask: must resolve via av_channel_layout_default */

    flagon_audio_format out_fmt{};
    out_fmt.sample_fmt = FLAGON_SAMPLE_FMT_S16;
    out_fmt.channels = 2;
    out_fmt.sample_rate = 48000;
    out_fmt.channel_mask = 0x3; /* stereo FL|FR */

    flagon_audio_resampler_t *rs = nullptr;
    CHECK(flagon_audio_resampler_create(&in_fmt, &out_fmt, &rs) == FLAGON_OK && rs != nullptr,
          "6ch->2ch resampler create failed");

    constexpr uint32_t kFrames = 1024;
    std::vector<int16_t> in_pcm(kFrames * 6, 0);
    for (uint32_t i = 0; i < kFrames; ++i) {
        const auto s = static_cast<int16_t>(
            16000.0 * std::sin(2.0 * 3.141592653589793 * 440.0 * i / 48000.0));
        in_pcm[i * 6 + 0] = s; /* FL */
        in_pcm[i * 6 + 1] = s; /* FR */
        in_pcm[i * 6 + 2] = s; /* FC */
    }

    std::vector<int16_t> out_pcm(kFrames * 2 * 2, 0);
    uint32_t out_bytes = 0, remaining = 0;
    CHECK(flagon_audio_resampler_push(
              rs, in_pcm.data(), static_cast<uint32_t>(in_pcm.size() * sizeof(int16_t))) == FLAGON_OK,
          "6ch->2ch resampler push failed");
    CHECK(flagon_audio_resampler_drain(rs) == FLAGON_OK, "6ch->2ch resampler drain failed");
    CHECK(flagon_audio_resampler_pull(
              rs, out_pcm.data(), static_cast<uint32_t>(out_pcm.size() * sizeof(int16_t)),
              &out_bytes, &remaining) == FLAGON_OK,
          "6ch->2ch resampler pull failed");
    CHECK(out_bytes >= kFrames * 2 * sizeof(int16_t) / 2,
          "unexpectedly small downmix output: %u bytes", out_bytes);

    double sum_sq = 0.0;
    const size_t n_samples = out_bytes / sizeof(int16_t);
    for (size_t i = 0; i < n_samples; ++i) {
        const double v = static_cast<double>(out_pcm[i]) / 32768.0;
        sum_sq += v * v;
    }
    const double rms = std::sqrt(sum_sq / static_cast<double>(n_samples));
    CHECK(rms > 0.1, "downmixed 6ch->2ch stereo is silent (RMS=%.6f)", rms);

    flagon_audio_resampler_destroy(rs);
    std::printf("  PASS (out_bytes=%u RMS=%.4f)\n", out_bytes, rms);
}

} /* namespace */

int main() {
    test_video_converter();
    test_audio_resampler();
    test_h264_decoder();
    test_wmv1_decoder();
    test_aac_decoder();
    test_wma2_decoder();
    test_multichannel_audio_downmix();

    if (g_failures > 0) {
        std::fprintf(stderr, "\nFAILED: %d test failure(s)\n", g_failures);
        return 1;
    }
    std::printf("\nALL TESTS PASSED (ASan + UBSan clean)\n");
    return 0;
}
