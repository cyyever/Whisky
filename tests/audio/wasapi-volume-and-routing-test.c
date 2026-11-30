/*
 * Live WASAPI test for winecoreaudio.drv per-stream volume isolation and
 * DefaultOutput routing.
 *
 * Opens the default eRender endpoint in both float32 (mix format) and 16-bit
 * PCM, exercises ISimpleAudioVolume (SetMasterVolume + SetMute),
 * IAudioStreamVolume, IChannelAudioVolume, GetStreamLatency, Start/Stop and
 * render buffer submission.
 *
 * Driven by tests/audio/coreaudio-volume-and-routing-test.sh, which asserts
 * that macOS host system volume and mute state are NEVER altered.
 */
#define COBJMACROS
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <initguid.h>
#include <mmdeviceapi.h>
#include <audioclient.h>
#include <audiopolicy.h>
#include <propsys.h>
#include <math.h>
#include <stdio.h>
#include <string.h>

static int failures = 0;

#define CHECK(cond, fmt, ...) do { \
    if (!(cond)) { \
        printf("FAIL: " fmt "\n", ##__VA_ARGS__); \
        failures++; \
    } else { \
        printf("PASS: " fmt "\n", ##__VA_ARGS__); \
    } \
} while (0)

static void exercise_stream(IMMDevice *dev, const char *label, const WAVEFORMATEX *override_fmt)
{
    IAudioClient *client = NULL;
    IAudioRenderClient *render = NULL;
    ISimpleAudioVolume *simple_vol = NULL;
    IAudioStreamVolume *stream_vol = NULL;
    IChannelAudioVolume *chan_vol = NULL;
    WAVEFORMATEX *mix_fmt = NULL;
    const WAVEFORMATEX *fmt = NULL;
    REFERENCE_TIME latency = 0;
    UINT32 buf_frames = 0, ch_count = 0;
    BYTE *data = NULL;
    float vol = -1.0f;
    BOOL muted = FALSE;
    HRESULT hr;

    hr = IMMDevice_Activate(dev, &IID_IAudioClient, CLSCTX_ALL, NULL, (void **)&client);
    CHECK(SUCCEEDED(hr) && client, "[%s] Activate IAudioClient (hr=0x%08lx)", label, (unsigned long)hr);
    if (FAILED(hr) || !client) return;

    if (override_fmt) {
        fmt = override_fmt;
    } else {
        hr = IAudioClient_GetMixFormat(client, &mix_fmt);
        CHECK(SUCCEEDED(hr) && mix_fmt, "[%s] GetMixFormat (hr=0x%08lx)", label, (unsigned long)hr);
        if (FAILED(hr) || !mix_fmt) goto done;
        fmt = mix_fmt;
    }

    hr = IAudioClient_Initialize(client, AUDCLNT_SHAREMODE_SHARED, 0, 1000000, 0, fmt, NULL);
    CHECK(SUCCEEDED(hr), "[%s] Initialize shared stream (hr=0x%08lx)", label, (unsigned long)hr);
    if (FAILED(hr)) goto done;

    hr = IAudioClient_GetBufferSize(client, &buf_frames);
    CHECK(SUCCEEDED(hr) && buf_frames > 0, "[%s] GetBufferSize=%u (hr=0x%08lx)", label, buf_frames, (unsigned long)hr);

    /* Exercises unix_get_latency() on kAudioUnitSubType_DefaultOutput */
    hr = IAudioClient_GetStreamLatency(client, &latency);
    CHECK(SUCCEEDED(hr) && latency > 0, "[%s] GetStreamLatency=%lld (hr=0x%08lx)",
          label, (long long)latency, (unsigned long)hr);

    hr = IAudioClient_GetService(client, &IID_IAudioRenderClient, (void **)&render);
    CHECK(SUCCEEDED(hr) && render, "[%s] GetService IAudioRenderClient (hr=0x%08lx)", label, (unsigned long)hr);

    hr = IAudioClient_GetService(client, &IID_ISimpleAudioVolume, (void **)&simple_vol);
    CHECK(SUCCEEDED(hr) && simple_vol, "[%s] GetService ISimpleAudioVolume (hr=0x%08lx)", label, (unsigned long)hr);

    hr = IAudioClient_GetService(client, &IID_IAudioStreamVolume, (void **)&stream_vol);
    CHECK(SUCCEEDED(hr) && stream_vol, "[%s] GetService IAudioStreamVolume (hr=0x%08lx)", label, (unsigned long)hr);

    hr = IAudioClient_GetService(client, &IID_IChannelAudioVolume, (void **)&chan_vol);
    CHECK(SUCCEEDED(hr) && chan_vol, "[%s] GetService IChannelAudioVolume (hr=0x%08lx)", label, (unsigned long)hr);

    if (simple_vol) {
        hr = ISimpleAudioVolume_SetMasterVolume(simple_vol, 0.15f, NULL);
        CHECK(SUCCEEDED(hr), "[%s] SetMasterVolume(0.15) (hr=0x%08lx)", label, (unsigned long)hr);
        hr = ISimpleAudioVolume_GetMasterVolume(simple_vol, &vol);
        CHECK(SUCCEEDED(hr) && fabsf(vol - 0.15f) < 0.01f, "[%s] GetMasterVolume=%.2f", label, vol);
    }

    if (stream_vol) {
        hr = IAudioStreamVolume_GetChannelCount(stream_vol, &ch_count);
        CHECK(SUCCEEDED(hr) && ch_count == fmt->nChannels, "[%s] StreamVolume ch=%u", label, ch_count);
        if (ch_count >= 1) {
            hr = IAudioStreamVolume_SetChannelVolume(stream_vol, 0, 0.25f);
            CHECK(SUCCEEDED(hr), "[%s] StreamVolume SetChannelVolume(0, 0.25)", label);
        }
        if (ch_count >= 2) {
            hr = IAudioStreamVolume_SetChannelVolume(stream_vol, 1, 0.05f);
            CHECK(SUCCEEDED(hr), "[%s] StreamVolume SetChannelVolume(1, 0.05)", label);
        }
    }

    if (chan_vol) {
        hr = IChannelAudioVolume_GetChannelCount(chan_vol, &ch_count);
        CHECK(SUCCEEDED(hr) && ch_count == fmt->nChannels, "[%s] ChannelVolume ch=%u", label, ch_count);
        if (ch_count >= 1) {
            hr = IChannelAudioVolume_SetChannelVolume(chan_vol, 0, 0.5f, NULL);
            CHECK(SUCCEEDED(hr), "[%s] ChannelVolume SetChannelVolume(0, 0.5)", label);
        }
    }

    hr = IAudioClient_Start(client);
    CHECK(SUCCEEDED(hr), "[%s] Start (hr=0x%08lx)", label, (unsigned long)hr);

    /* Render silent frames at scaled volume, then mute and render again */
    if (render && buf_frames > 0) {
        UINT32 chunk = buf_frames / 4;
        if (chunk == 0) chunk = 1;
        hr = IAudioRenderClient_GetBuffer(render, chunk, &data);
        CHECK(SUCCEEDED(hr) && data, "[%s] GetBuffer(%u) scaled (hr=0x%08lx)", label, chunk, (unsigned long)hr);
        if (SUCCEEDED(hr) && data) {
            memset(data, 0, chunk * fmt->nBlockAlign);
            hr = IAudioRenderClient_ReleaseBuffer(render, chunk, 0);
            CHECK(SUCCEEDED(hr), "[%s] ReleaseBuffer scaled (hr=0x%08lx)", label, (unsigned long)hr);
        }
        Sleep(40);

        if (simple_vol) {
            hr = ISimpleAudioVolume_SetMute(simple_vol, TRUE, NULL);
            CHECK(SUCCEEDED(hr), "[%s] SetMute(TRUE) (hr=0x%08lx)", label, (unsigned long)hr);
            hr = ISimpleAudioVolume_GetMute(simple_vol, &muted);
            CHECK(SUCCEEDED(hr) && muted, "[%s] GetMute=%d", label, muted);
        }

        hr = IAudioRenderClient_GetBuffer(render, chunk, &data);
        if (SUCCEEDED(hr) && data) {
            memset(data, 0, chunk * fmt->nBlockAlign);
            hr = IAudioRenderClient_ReleaseBuffer(render, chunk, 0);
            CHECK(SUCCEEDED(hr), "[%s] ReleaseBuffer muted (hr=0x%08lx)", label, (unsigned long)hr);
        }
        Sleep(40);
    }

    hr = IAudioClient_Stop(client);
    CHECK(SUCCEEDED(hr), "[%s] Stop (hr=0x%08lx)", label, (unsigned long)hr);

done:
    if (chan_vol) IChannelAudioVolume_Release(chan_vol);
    if (stream_vol) IAudioStreamVolume_Release(stream_vol);
    if (simple_vol) ISimpleAudioVolume_Release(simple_vol);
    if (render) IAudioRenderClient_Release(render);
    if (mix_fmt) CoTaskMemFree(mix_fmt);
    if (client) IAudioClient_Release(client);
}

static void exercise_event_clock_and_rate(IMMDevice *dev)
{
    IAudioClient *client = NULL;
    IAudioRenderClient *render = NULL;
    IAudioClock *clock = NULL;
    IAudioClock2 *clock2 = NULL;
    IAudioClockAdjustment *rate_adj = NULL;
    WAVEFORMATEX *mix_fmt = NULL;
    HANDLE ev = NULL;
    UINT32 buf_frames = 0, pad = 0;
    UINT64 pos1 = 0, pos2 = 0, qpc1 = 0, qpc2 = 0, freq = 0;
    int wakes = 0, i;
    BYTE *data = NULL;
    HRESULT hr;

    hr = IMMDevice_Activate(dev, &IID_IAudioClient, CLSCTX_ALL, NULL, (void **)&client);
    CHECK(SUCCEEDED(hr) && client, "[event-clock-rate] Activate IAudioClient (hr=0x%08lx)", (unsigned long)hr);
    if (FAILED(hr) || !client) return;

    hr = IAudioClient_GetMixFormat(client, &mix_fmt);
    CHECK(SUCCEEDED(hr) && mix_fmt, "[event-clock-rate] GetMixFormat (hr=0x%08lx)", (unsigned long)hr);
    if (FAILED(hr) || !mix_fmt) goto done;

    hr = IAudioClient_Initialize(client, AUDCLNT_SHAREMODE_SHARED,
            AUDCLNT_STREAMFLAGS_EVENTCALLBACK | AUDCLNT_STREAMFLAGS_RATEADJUST,
            1000000, 0, mix_fmt, NULL);
    CHECK(SUCCEEDED(hr), "[event-clock-rate] Initialize EVENTCALLBACK|RATEADJUST (hr=0x%08lx)", (unsigned long)hr);
    if (FAILED(hr)) goto done;

    ev = CreateEventW(NULL, FALSE, FALSE, NULL);
    CHECK(ev != NULL, "[event-clock-rate] CreateEventW");
    hr = IAudioClient_SetEventHandle(client, ev);
    CHECK(SUCCEEDED(hr), "[event-clock-rate] SetEventHandle (hr=0x%08lx)", (unsigned long)hr);

    hr = IAudioClient_GetBufferSize(client, &buf_frames);
    CHECK(SUCCEEDED(hr) && buf_frames > 0, "[event-clock-rate] GetBufferSize=%u", buf_frames);

    hr = IAudioClient_GetService(client, &IID_IAudioRenderClient, (void **)&render);
    CHECK(SUCCEEDED(hr) && render, "[event-clock-rate] GetService IAudioRenderClient");

    hr = IAudioClient_GetService(client, &IID_IAudioClock, (void **)&clock);
    CHECK(SUCCEEDED(hr) && clock, "[event-clock-rate] GetService IAudioClock");

    if (clock) {
        hr = IAudioClock_QueryInterface(clock, &IID_IAudioClock2, (void **)&clock2);
        CHECK(SUCCEEDED(hr) && clock2, "[event-clock-rate] QueryInterface IAudioClock2 (hr=0x%08lx)", (unsigned long)hr);
        hr = IAudioClock_GetFrequency(clock, &freq);
        CHECK(SUCCEEDED(hr) && freq > 0, "[event-clock-rate] GetFrequency=%llu", (unsigned long long)freq);
    }

    hr = IAudioClient_GetService(client, &IID_IAudioClockAdjustment, (void **)&rate_adj);
    CHECK(SUCCEEDED(hr) && rate_adj, "[event-clock-rate] GetService IAudioClockAdjustment (hr=0x%08lx)", (unsigned long)hr);

    /* Validate sample-rate adjustment (valid + invalid rates) */
    if (rate_adj) {
        hr = IAudioClockAdjustment_SetSampleRate(rate_adj, 0.0f);
        CHECK(hr == E_INVALIDARG, "[event-clock-rate] SetSampleRate(0) rejected (hr=0x%08lx)", (unsigned long)hr);
        hr = IAudioClockAdjustment_SetSampleRate(rate_adj, 44100.0f);
        CHECK(SUCCEEDED(hr), "[event-clock-rate] SetSampleRate(44100) (hr=0x%08lx)", (unsigned long)hr);
        hr = IAudioClockAdjustment_SetSampleRate(rate_adj, (float)mix_fmt->nSamplesPerSec);
        CHECK(SUCCEEDED(hr), "[event-clock-rate] SetSampleRate(restore %lu) (hr=0x%08lx)",
              (unsigned long)mix_fmt->nSamplesPerSec, (unsigned long)hr);
    }

    /* Before Start(): event must NOT fire while stopped */
    CHECK(WaitForSingleObject(ev, 50) == WAIT_TIMEOUT, "[event-clock-rate] no spurious event before Start()");

    if (clock2) {
        hr = IAudioClock2_GetDevicePosition(clock2, &pos1, &qpc1);
        CHECK(SUCCEEDED(hr) && pos1 == 0 && qpc1 > 0,
              "[event-clock-rate] GetDevicePosition before Start: pos=%llu qpc=%llu (hr=0x%08lx)",
              (unsigned long long)pos1, (unsigned long long)qpc1, (unsigned long)hr);
    }

    hr = IAudioClient_Start(client);
    CHECK(SUCCEEDED(hr), "[event-clock-rate] Start (hr=0x%08lx)", (unsigned long)hr);

    /* Drive 6 real CoreAudio hardware callback wakeups */
    for (i = 0; i < 6; ++i) {
        DWORD wr = WaitForSingleObject(ev, 250);
        if (wr == WAIT_OBJECT_0) {
            wakes++;
            hr = IAudioClient_GetCurrentPadding(client, &pad);
            if (SUCCEEDED(hr) && buf_frames > pad) {
                UINT32 avail = buf_frames - pad;
                if (avail > buf_frames / 4) avail = buf_frames / 4;
                if (avail > 0 && SUCCEEDED(IAudioRenderClient_GetBuffer(render, avail, &data)) && data) {
                    memset(data, 0, avail * mix_fmt->nBlockAlign);
                    IAudioRenderClient_ReleaseBuffer(render, avail, 0);
                }
            }
        }
    }
    CHECK(wakes == 6, "[event-clock-rate] CoreAudio callback event wakes=%d/6", wakes);

    /* Check live rate adjustment while playing + synchronized IAudioClock::GetFrequency */
    if (rate_adj) {
        UINT64 freq2 = 0;
        hr = IAudioClockAdjustment_SetSampleRate(rate_adj, 44100.0f);
        CHECK(SUCCEEDED(hr), "[event-clock-rate] SetSampleRate(44100) while playing (hr=0x%08lx)", (unsigned long)hr);
        if (clock) {
            hr = IAudioClock_GetFrequency(clock, &freq2);
            CHECK(SUCCEEDED(hr) && freq2 == (UINT64)44100 * mix_fmt->nBlockAlign,
                  "[event-clock-rate] GetFrequency after SetSampleRate(44100)=%llu (expected %llu)",
                  (unsigned long long)freq2, (unsigned long long)44100 * mix_fmt->nBlockAlign);
        }
        Sleep(40);
    }

    if (clock2) {
        hr = IAudioClock2_GetDevicePosition(clock2, &pos2, &qpc2);
        CHECK(SUCCEEDED(hr) && pos2 > pos1 && qpc2 >= qpc1,
              "[event-clock-rate] GetDevicePosition advanced: %llu -> %llu (hr=0x%08lx)",
              (unsigned long long)pos1, (unsigned long long)pos2, (unsigned long)hr);
    }

    hr = IAudioClient_Stop(client);
    CHECK(SUCCEEDED(hr), "[event-clock-rate] Stop (hr=0x%08lx)", (unsigned long)hr);

    /* Windows WASAPI continues delivering periodic buffer events after Stop()/Reset()
     * until Release() even though CoreAudio's RT AudioUnit is stopped. */
    ResetEvent(ev);
    CHECK(WaitForSingleObject(ev, 100) == WAIT_OBJECT_0, "[event-clock-rate] periodic event continues after Stop()");
    hr = IAudioClient_Reset(client);
    CHECK(SUCCEEDED(hr), "[event-clock-rate] Reset (hr=0x%08lx)", (unsigned long)hr);
    ResetEvent(ev);
    CHECK(WaitForSingleObject(ev, 100) == WAIT_OBJECT_0, "[event-clock-rate] periodic event continues after Reset()");

done:
    if (rate_adj) IAudioClockAdjustment_Release(rate_adj);
    if (clock2) IAudioClock2_Release(clock2);
    if (clock) IAudioClock_Release(clock);
    if (render) IAudioRenderClient_Release(render);
    if (mix_fmt) CoTaskMemFree(mix_fmt);
    if (client) IAudioClient_Release(client);
    if (ev) CloseHandle(ev);
}

static void exercise_endpoint_properties(IMMDevice *dev)
{
    static constexpr PROPERTYKEY pkey_form_factor = {
        { 0x1da5d803, 0xd492, 0x4edd, { 0x8c, 0x23, 0xe0, 0xc0, 0xff, 0xee, 0x7f, 0x0e } }, 0
    };
    static constexpr PROPERTYKEY pkey_physical_speakers = {
        { 0x1da5d803, 0xd492, 0x4edd, { 0x8c, 0x23, 0xe0, 0xc0, 0xff, 0xee, 0x7f, 0x0e } }, 3
    };
    IPropertyStore *store = NULL;
    IAudioClient *client = NULL;
    WAVEFORMATEX *mix_fmt = NULL;
    PROPVARIANT pv;
    DWORD expected_mask = 0;
    HRESULT hr;

    hr = IMMDevice_OpenPropertyStore(dev, STGM_READ, &store);
    CHECK(SUCCEEDED(hr) && store, "[propstore] OpenPropertyStore (hr=0x%08lx)", (unsigned long)hr);
    if (FAILED(hr) || !store) return;

    PropVariantInit(&pv);
    hr = IPropertyStore_GetValue(store, &pkey_form_factor, &pv);
    CHECK(SUCCEEDED(hr) && pv.vt == VT_UI4 && pv.ulVal < EndpointFormFactor_enum_count,
          "[propstore] PKEY_AudioEndpoint_FormFactor=%lu (vt=%u hr=0x%08lx)",
          pv.vt == VT_UI4 ? (unsigned long)pv.ulVal : 0UL, pv.vt, (unsigned long)hr);
    PropVariantClear(&pv);

    if (SUCCEEDED(IMMDevice_Activate(dev, &IID_IAudioClient, CLSCTX_ALL, NULL, (void **)&client)) && client) {
        if (SUCCEEDED(IAudioClient_GetMixFormat(client, &mix_fmt)) && mix_fmt) {
            if (mix_fmt->wFormatTag == WAVE_FORMAT_EXTENSIBLE)
                expected_mask = ((WAVEFORMATEXTENSIBLE *)mix_fmt)->dwChannelMask;
            CoTaskMemFree(mix_fmt);
        }
        IAudioClient_Release(client);
    }

    PropVariantInit(&pv);
    hr = IPropertyStore_GetValue(store, &pkey_physical_speakers, &pv);
    CHECK(SUCCEEDED(hr) && pv.vt == VT_UI4 && pv.ulVal != 0 &&
          (!expected_mask || pv.ulVal == expected_mask),
          "[propstore] PKEY_AudioEndpoint_PhysicalSpeakers=0x%lx (expected 0x%lx, vt=%u hr=0x%08lx)",
          pv.vt == VT_UI4 ? (unsigned long)pv.ulVal : 0UL, (unsigned long)expected_mask,
          pv.vt, (unsigned long)hr);
    PropVariantClear(&pv);

    IPropertyStore_Release(store);
}

struct start_stop_ctx {
    IAudioClient *client;
    volatile LONG stop_flag;
};

static DWORD WINAPI start_stop_racer_thread(void *arg)
{
    struct start_stop_ctx *ctx = (struct start_stop_ctx *)arg;
    while (!InterlockedCompareExchange(&ctx->stop_flag, 0, 0)) {
        IAudioClient_Stop(ctx->client);
        Sleep(0);
        IAudioClient_Start(ctx->client);
        Sleep(0);
    }
    return 0;
}

static void exercise_concurrent_start_stop_race(IMMDevice *dev)
{
    IAudioClient *client = NULL;
    IAudioRenderClient *render = NULL;
    WAVEFORMATEX *mix_fmt = NULL;
    WAVEFORMATEXTENSIBLE zero_mask_fmt;
    HANDLE ev = NULL, th = NULL;
    UINT32 buf_frames = 0, pad_before = 0, pad_after = 0;
    BYTE *data = NULL;
    struct start_stop_ctx ctx;
    HRESULT hr;
    int i, wakes = 0;

    hr = IMMDevice_Activate(dev, &IID_IAudioClient, CLSCTX_ALL, NULL, (void **)&client);
    CHECK(SUCCEEDED(hr) && client, "[unit-race] Activate IAudioClient (hr=0x%08lx)", (unsigned long)hr);
    if (FAILED(hr) || !client) return;

    hr = IAudioClient_GetMixFormat(client, &mix_fmt);
    CHECK(SUCCEEDED(hr) && mix_fmt, "[unit-race] GetMixFormat (hr=0x%08lx)", (unsigned long)hr);
    if (FAILED(hr) || !mix_fmt) goto done;

    /* Test WAVE_FORMAT_EXTENSIBLE with dwChannelMask == 0 (permitted in shared mode). */
    if (mix_fmt->wFormatTag == WAVE_FORMAT_EXTENSIBLE && mix_fmt->cbSize >= 22) {
        memcpy(&zero_mask_fmt, mix_fmt, sizeof(zero_mask_fmt));
        zero_mask_fmt.dwChannelMask = 0;
        hr = IAudioClient_Initialize(client, AUDCLNT_SHAREMODE_SHARED,
                AUDCLNT_STREAMFLAGS_EVENTCALLBACK, 1000000, 0, &zero_mask_fmt.Format, NULL);
    } else {
        hr = IAudioClient_Initialize(client, AUDCLNT_SHAREMODE_SHARED,
                AUDCLNT_STREAMFLAGS_EVENTCALLBACK, 1000000, 0, mix_fmt, NULL);
    }
    CHECK(SUCCEEDED(hr), "[unit-race] Initialize EVENTCALLBACK zero-mask (hr=0x%08lx)", (unsigned long)hr);
    if (FAILED(hr)) goto done;

    ev = CreateEventW(NULL, FALSE, FALSE, NULL);
    hr = IAudioClient_SetEventHandle(client, ev);
    CHECK(SUCCEEDED(hr), "[unit-race] SetEventHandle (hr=0x%08lx)", (unsigned long)hr);

    hr = IAudioClient_GetBufferSize(client, &buf_frames);
    hr = IAudioClient_GetService(client, &IID_IAudioRenderClient, (void **)&render);
    CHECK(SUCCEEDED(hr) && render && buf_frames > 0, "[unit-race] GetService render buf=%u", buf_frames);
    if (FAILED(hr) || !render || !buf_frames) goto done;

    /* Hammer Stop/Start concurrently from two threads to catch unlocked
     * unit_started/playing desync (where playing=TRUE while AudioUnit is stopped). */
    IAudioClient_Start(client);
    ctx.client = client;
    ctx.stop_flag = 0;
    th = CreateThread(NULL, 0, start_stop_racer_thread, &ctx, 0, NULL);
    for (i = 0; i < 40; ++i) {
        IAudioClient_Start(client);
        Sleep(1);
        IAudioClient_Stop(client);
        Sleep(1);
    }
    InterlockedExchange(&ctx.stop_flag, 1);
    if (th) {
        WaitForSingleObject(th, 5000);
        CloseHandle(th);
    }

    /* Ensure stream is in Started state WITHOUT calling Stop() first: if a race
     * left playing==TRUE while AudioOutputUnitStop() stopped the unit, Start()
     * returns AUDCLNT_E_NOT_STOPPED and the AudioUnit stays dead (0 drain). */
    hr = IAudioClient_Start(client);
    CHECK(hr == S_OK || hr == AUDCLNT_E_NOT_STOPPED,
          "[unit-race] ensure Started after concurrent race (hr=0x%08lx)", (unsigned long)hr);

    {
        UINT32 write_frames = buf_frames / 2;
        if (SUCCEEDED(IAudioClient_GetCurrentPadding(client, &pad_before)) && buf_frames > pad_before) {
            if (write_frames > buf_frames - pad_before) write_frames = buf_frames - pad_before;
            if (write_frames > 0 && SUCCEEDED(IAudioRenderClient_GetBuffer(render, write_frames, &data)) && data) {
                memset(data, 0, write_frames * mix_fmt->nBlockAlign);
                IAudioRenderClient_ReleaseBuffer(render, write_frames, 0);
            }
        }
        IAudioClient_GetCurrentPadding(client, &pad_before);
    }

    ResetEvent(ev);
    for (i = 0; i < 5; ++i) {
        if (WaitForSingleObject(ev, 250) == WAIT_OBJECT_0)
            wakes++;
    }
    IAudioClient_GetCurrentPadding(client, &pad_after);

    CHECK(wakes == 5, "[unit-race] EVENTCALLBACK alive after Start/Stop race (wakes=%d/5)", wakes);
    CHECK(pad_after < pad_before, "[unit-race] AudioUnit drained buffer after race (pad %u -> %u)",
          pad_before, pad_after);

    IAudioClient_Stop(client);

done:
    if (render) IAudioRenderClient_Release(render);
    if (mix_fmt) CoTaskMemFree(mix_fmt);
    if (client) IAudioClient_Release(client);
    if (ev) CloseHandle(ev);
}

/* Regression test modeling XAudio2/FAudio's exact 30ms shared-mode EVENTCALLBACK
 * cadence (writing 10ms quanta on each wakeup against macOS CoreAudio's 512-frame
 * HAL callbacks): verifies HAL headroom expansion, zero steady-state underruns,
 * and live transitions between uniform kHALOutputParam_Volume and per-channel
 * vDSP_vsmul scaling. */
static void exercise_faudio_cadence_and_headroom(IMMDevice *dev)
{
    const char *label = "faudio-headroom";
    IAudioClient *client = NULL;
    IAudioRenderClient *render = NULL;
    ISimpleAudioVolume *simple_vol = NULL;
    IChannelAudioVolume *chan_vol = NULL;
    WAVEFORMATEX *mix = NULL;
    HANDLE ev = NULL;
    UINT32 buf_frames = 0, quantum_frames = 0, padding = 0;
    UINT32 min_padding = 0xffffffffu, wakes = 0, underruns = 0;
    DWORD start_ms;
    BYTE *data = NULL;
    HRESULT hr;

    hr = IMMDevice_Activate(dev, &IID_IAudioClient, CLSCTX_ALL, NULL, (void **)&client);
    CHECK(SUCCEEDED(hr) && client, "[%s] Activate IAudioClient (hr=0x%08lx)", label, (unsigned long)hr);
    if (FAILED(hr) || !client) goto done;

    hr = IAudioClient_GetMixFormat(client, &mix);
    CHECK(SUCCEEDED(hr) && mix, "[%s] GetMixFormat (hr=0x%08lx)", label, (unsigned long)hr);
    if (FAILED(hr) || !mix) goto done;

    /* 30ms shared-mode stream with EVENTCALLBACK (exact FAudio/XAudio2 pattern). */
    hr = IAudioClient_Initialize(client, AUDCLNT_SHAREMODE_SHARED,
                                 AUDCLNT_STREAMFLAGS_EVENTCALLBACK,
                                 300000, 0, mix, NULL);
    CHECK(SUCCEEDED(hr), "[%s] Initialize 30ms EVENTCALLBACK (hr=0x%08lx)", label, (unsigned long)hr);
    if (FAILED(hr)) goto done;

    ev = CreateEventW(NULL, FALSE, FALSE, NULL);
    CHECK(ev != NULL, "[%s] CreateEventW", label);
    if (!ev) goto done;

    hr = IAudioClient_SetEventHandle(client, ev);
    CHECK(SUCCEEDED(hr), "[%s] SetEventHandle (hr=0x%08lx)", label, (unsigned long)hr);
    if (FAILED(hr)) goto done;

    hr = IAudioClient_GetBufferSize(client, &buf_frames);
    quantum_frames = mix->nSamplesPerSec / 100; /* 10ms quantum (480 @ 48 kHz) */
    CHECK(SUCCEEDED(hr) && buf_frames >= quantum_frames * 8,
          "[%s] GetBufferSize=%u >= 8*quantum(%u) for HAL+stall headroom (hr=0x%08lx)",
          label, buf_frames, quantum_frames * 8, (unsigned long)hr);

    hr = IAudioClient_GetService(client, &IID_IAudioRenderClient, (void **)&render);
    CHECK(SUCCEEDED(hr) && render, "[%s] GetService render (hr=0x%08lx)", label, (unsigned long)hr);
    if (FAILED(hr) || !render) goto done;

    (void)IAudioClient_GetService(client, &IID_ISimpleAudioVolume, (void **)&simple_vol);
    (void)IAudioClient_GetService(client, &IID_IChannelAudioVolume, (void **)&chan_vol);

    /* Pre-fill buffer in 10ms quanta exactly like FAudio_FillAudioClientBuffer. */
    padding = 0;
    while (padding + quantum_frames <= buf_frames) {
        hr = IAudioRenderClient_GetBuffer(render, buf_frames - padding, &data);
        if (FAILED(hr)) break;
        memset(data, 0, quantum_frames * mix->nBlockAlign);
        hr = IAudioRenderClient_ReleaseBuffer(render, quantum_frames, AUDCLNT_BUFFERFLAGS_SILENT);
        if (FAILED(hr)) break;
        padding += quantum_frames;
    }

    hr = IAudioClient_Start(client);
    CHECK(SUCCEEDED(hr), "[%s] Start (hr=0x%08lx)", label, (unsigned long)hr);
    if (FAILED(hr)) goto done;

    start_ms = GetTickCount();
    while (GetTickCount() - start_ms < 400) {
        DWORD w = WaitForSingleObject(ev, 100);
        if (w != WAIT_OBJECT_0) break;
        wakes++;

        hr = IAudioClient_GetCurrentPadding(client, &padding);
        if (FAILED(hr)) break;
        if (padding < min_padding) min_padding = padding;
        if (padding == 0) underruns++;

        /* Exercise uniform (kHALOutputParam_Volume) -> non-uniform (vDSP) -> mute transitions live. */
        if (wakes == 5 && simple_vol)
            (void)ISimpleAudioVolume_SetMasterVolume(simple_vol, 0.5f, NULL);
        else if (wakes == 12 && chan_vol && mix->nChannels >= 2) {
            (void)IChannelAudioVolume_SetChannelVolume(chan_vol, 0, 0.25f, NULL);
            (void)IChannelAudioVolume_SetChannelVolume(chan_vol, 1, 0.75f, NULL);
        } else if (wakes == 20 && simple_vol)
            (void)ISimpleAudioVolume_SetMute(simple_vol, TRUE, NULL);
        else if (wakes == 25 && simple_vol)
            (void)ISimpleAudioVolume_SetMute(simple_vol, FALSE, NULL);

        while (padding + quantum_frames <= buf_frames) {
            hr = IAudioRenderClient_GetBuffer(render, buf_frames - padding, &data);
            if (FAILED(hr)) break;
            memset(data, 0, quantum_frames * mix->nBlockAlign);
            hr = IAudioRenderClient_ReleaseBuffer(render, quantum_frames, AUDCLNT_BUFFERFLAGS_SILENT);
            if (FAILED(hr)) break;
            padding += quantum_frames;
        }
    }

    CHECK(wakes >= 25, "[%s] steady EVENTCALLBACK cadence wakes=%u (>=25 in 400ms)", label, wakes);
    CHECK(underruns == 0, "[%s] zero steady-state underruns (underruns=%u min_padding=%u/%u)",
          label, underruns, min_padding, buf_frames);

    (void)IAudioClient_Stop(client);

done:
    if (ev) CloseHandle(ev);
    if (chan_vol) IChannelAudioVolume_Release(chan_vol);
    if (simple_vol) ISimpleAudioVolume_Release(simple_vol);
    if (render) IAudioRenderClient_Release(render);
    if (mix) CoTaskMemFree(mix);
    if (client) IAudioClient_Release(client);
}

int main(void)
{
    IMMDeviceEnumerator *enumerator = NULL;
    IMMDevice *dev = NULL;
    WAVEFORMATEX pcm16 = {};
    HRESULT hr;

    hr = CoInitializeEx(NULL, COINIT_MULTITHREADED);
    if (FAILED(hr)) {
        printf("FAIL: CoInitializeEx hr=0x%08lx\n", (unsigned long)hr);
        return 1;
    }

    hr = CoCreateInstance(&CLSID_MMDeviceEnumerator, NULL, CLSCTX_ALL,
                          &IID_IMMDeviceEnumerator, (void **)&enumerator);
    CHECK(SUCCEEDED(hr) && enumerator, "CoCreateInstance MMDeviceEnumerator (hr=0x%08lx)", (unsigned long)hr);
    if (FAILED(hr) || !enumerator) goto exit;

    hr = IMMDeviceEnumerator_GetDefaultAudioEndpoint(enumerator, eRender, eConsole, &dev);
    CHECK(SUCCEEDED(hr) && dev, "GetDefaultAudioEndpoint eRender (hr=0x%08lx)", (unsigned long)hr);
    if (FAILED(hr) || !dev) goto exit;

    exercise_stream(dev, "mix-float32", NULL);

    pcm16.wFormatTag = WAVE_FORMAT_PCM;
    pcm16.nChannels = 2;
    pcm16.nSamplesPerSec = 48000;
    pcm16.wBitsPerSample = 16;
    pcm16.nBlockAlign = pcm16.nChannels * (pcm16.wBitsPerSample / 8);
    pcm16.nAvgBytesPerSec = pcm16.nSamplesPerSec * pcm16.nBlockAlign;
    exercise_stream(dev, "pcm16-stereo", &pcm16);

    exercise_event_clock_and_rate(dev);
    exercise_endpoint_properties(dev);
    exercise_concurrent_start_stop_race(dev);
    exercise_faudio_cadence_and_headroom(dev);

exit:
    if (dev) IMMDevice_Release(dev);
    if (enumerator) IMMDeviceEnumerator_Release(enumerator);
    CoUninitialize();

    printf("RESULT: %s (failures=%d)\n", failures ? "FAIL" : "OK", failures);
    return failures ? 1 : 0;
}
