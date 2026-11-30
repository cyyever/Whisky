/*
 * Live WASAPI & XAudio2 2.7 acoustic test generator for macOS CoreAudio Process Tap.
 *
 * Driven by tests/audio/coreaudio-acoustic-tap-test.sh, which captures real
 * post-AudioUnit PCM silently (CATapMutedWhenTapped) to verify:
 *   - wasapi-unity         : 440 Hz stereo sine at master=1.0 (zero dropouts, peak ~0.25)
 *   - wasapi-hwvol         : uniform master=0.25 via kHALOutputParam_Volume (peak ~0.0625)
 *   - wasapi-mute          : SetMute(TRUE) -> absolute silence (active_frames == 0)
 *   - wasapi-vdsp-lr       : asymmetric L=0.5 / R=0.0 via Accelerate vDSP_vsmul
 *   - wasapi-prefill-stall : pre-Start GetBuffer() + 4 CPU-burn threads + two 45ms
 *                            producer stalls (verifies post-Start AudioWorkgroup
 *                            PRI 63R join + 60ms HAL/stall headroom with 0 dropouts)
 *   - xaudio2-6ch          : 32-bit xaudio2_7.dll 6ch->2ch SetOutputMatrix streaming
 *                            (exact Ultra Street Fighter IV audio path)
 */
#define COBJMACROS
#include <windows.h>
#include <initguid.h>
#include <mmdeviceapi.h>
#include <audioclient.h>
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static constexpr GUID TEST_SUBTYPE_IEEE_FLOAT = {
    0x00000003, 0x0000, 0x0010, { 0x80, 0x00, 0x00, 0xaa, 0x00, 0x38, 0x9b, 0x71 }
};
static constexpr double kTwoPi = 6.28318530717958647692;
static constexpr double kToneHz = 440.0;

/* Minimal XAudio2 2.7 COM definitions (matches xaudio2_7.dll on Windows & Wine). */
DEFINE_GUID(CLSID_XAudio2_7, 0x5a508685, 0xa254, 0x4fba, 0x9b, 0x82, 0x9a, 0x24, 0xb0, 0x03, 0x06, 0xaf);
DEFINE_GUID(IID_IXAudio2_7,  0x8bcf1f58, 0x9fe7, 0x4583, 0x8a, 0xc6, 0xe2, 0xad, 0xc4, 0x65, 0xc8, 0xbb);

typedef struct {
    UINT32 Flags;
    UINT32 AudioBytes;
    const BYTE *pAudioData;
    UINT32 PlayBegin;
    UINT32 PlayLength;
    UINT32 LoopBegin;
    UINT32 LoopLength;
    UINT32 LoopCount;
    void *pContext;
} XA27_BUFFER;

typedef struct {
    void *pCurrentBufferContext;
    UINT32 BuffersQueued;
    UINT64 SamplesPlayed;
} XA27_VOICE_STATE;

typedef struct IXA27 IXA27;
typedef struct IXA27Voice IXA27Voice;

typedef struct {
    HRESULT (STDMETHODCALLTYPE *QueryInterface)(IXA27 *, REFIID, void **);
    ULONG   (STDMETHODCALLTYPE *AddRef)(IXA27 *);
    ULONG   (STDMETHODCALLTYPE *Release)(IXA27 *);
    HRESULT (STDMETHODCALLTYPE *GetDeviceCount)(IXA27 *, UINT32 *);
    HRESULT (STDMETHODCALLTYPE *GetDeviceDetails)(IXA27 *, UINT32, void *);
    HRESULT (STDMETHODCALLTYPE *Initialize)(IXA27 *, UINT32, UINT32);
    HRESULT (STDMETHODCALLTYPE *RegisterForCallbacks)(IXA27 *, void *);
    void    (STDMETHODCALLTYPE *UnregisterForCallbacks)(IXA27 *, void *);
    HRESULT (STDMETHODCALLTYPE *CreateSourceVoice)(IXA27 *, IXA27Voice **, const WAVEFORMATEX *,
                                                   UINT32, float, void *, const void *, const void *);
    HRESULT (STDMETHODCALLTYPE *CreateSubmixVoice)(IXA27 *, void **, UINT32, UINT32, UINT32, UINT32, const void *, const void *);
    HRESULT (STDMETHODCALLTYPE *CreateMasteringVoice)(IXA27 *, IXA27Voice **, UINT32, UINT32, UINT32, UINT32, const void *);
    HRESULT (STDMETHODCALLTYPE *StartEngine)(IXA27 *);
    void    (STDMETHODCALLTYPE *StopEngine)(IXA27 *);
    HRESULT (STDMETHODCALLTYPE *CommitChanges)(IXA27 *, UINT32);
    void    (STDMETHODCALLTYPE *GetPerformanceData)(IXA27 *, void *);
    void    (STDMETHODCALLTYPE *SetDebugConfiguration)(IXA27 *, const void *, void *);
} IXA27Vtbl;

struct IXA27 { const IXA27Vtbl *lpVtbl; };

typedef struct {
    void    (STDMETHODCALLTYPE *GetVoiceDetails)(IXA27Voice *, void *);
    HRESULT (STDMETHODCALLTYPE *SetOutputVoices)(IXA27Voice *, const void *);
    HRESULT (STDMETHODCALLTYPE *SetEffectChain)(IXA27Voice *, const void *);
    HRESULT (STDMETHODCALLTYPE *EnableEffect)(IXA27Voice *, UINT32, UINT32);
    HRESULT (STDMETHODCALLTYPE *DisableEffect)(IXA27Voice *, UINT32, UINT32);
    void    (STDMETHODCALLTYPE *GetEffectState)(IXA27Voice *, UINT32, BOOL *);
    HRESULT (STDMETHODCALLTYPE *SetEffectParameters)(IXA27Voice *, UINT32, const void *, UINT32, UINT32);
    HRESULT (STDMETHODCALLTYPE *GetEffectParameters)(IXA27Voice *, UINT32, void *, UINT32);
    HRESULT (STDMETHODCALLTYPE *SetFilterParameters)(IXA27Voice *, const void *, UINT32);
    void    (STDMETHODCALLTYPE *GetFilterParameters)(IXA27Voice *, void *);
    HRESULT (STDMETHODCALLTYPE *SetOutputFilterParameters)(IXA27Voice *, IXA27Voice *, const void *, UINT32);
    void    (STDMETHODCALLTYPE *GetOutputFilterParameters)(IXA27Voice *, IXA27Voice *, void *);
    HRESULT (STDMETHODCALLTYPE *SetVolume)(IXA27Voice *, float, UINT32);
    void    (STDMETHODCALLTYPE *GetVolume)(IXA27Voice *, float *);
    HRESULT (STDMETHODCALLTYPE *SetChannelVolumes)(IXA27Voice *, UINT32, const float *, UINT32);
    void    (STDMETHODCALLTYPE *GetChannelVolumes)(IXA27Voice *, UINT32, float *);
    HRESULT (STDMETHODCALLTYPE *SetOutputMatrix)(IXA27Voice *, IXA27Voice *, UINT32, UINT32, const float *, UINT32);
    void    (STDMETHODCALLTYPE *GetOutputMatrix)(IXA27Voice *, IXA27Voice *, UINT32, UINT32, float *);
    void    (STDMETHODCALLTYPE *DestroyVoice)(IXA27Voice *);
    HRESULT (STDMETHODCALLTYPE *Start)(IXA27Voice *, UINT32, UINT32);
    HRESULT (STDMETHODCALLTYPE *Stop)(IXA27Voice *, UINT32, UINT32);
    HRESULT (STDMETHODCALLTYPE *SubmitSourceBuffer)(IXA27Voice *, const XA27_BUFFER *, const void *);
    HRESULT (STDMETHODCALLTYPE *FlushSourceBuffers)(IXA27Voice *);
    HRESULT (STDMETHODCALLTYPE *Discontinuity)(IXA27Voice *);
    HRESULT (STDMETHODCALLTYPE *ExitLoop)(IXA27Voice *, UINT32);
    void    (STDMETHODCALLTYPE *GetState)(IXA27Voice *, XA27_VOICE_STATE *);
    HRESULT (STDMETHODCALLTYPE *SetFrequencyRatio)(IXA27Voice *, float, UINT32);
    void    (STDMETHODCALLTYPE *GetFrequencyRatio)(IXA27Voice *, float *);
    HRESULT (STDMETHODCALLTYPE *SetSourceSampleRate)(IXA27Voice *, UINT32);
} IXA27VoiceVtbl;

struct IXA27Voice { const IXA27VoiceVtbl *lpVtbl; };

static volatile LONG g_stop_burn = 0;

static DWORD WINAPI cpu_burn_worker(void *arg)
{
    (void)arg;
    volatile uint64_t acc = 0x123456789abcdef0ULL;
    while (!InterlockedCompareExchange(&g_stop_burn, 0, 0)) {
        for (int i = 0; i < 4096; ++i)
            acc = acc * 6364136223846793005ULL + 1442695040888963407ULL;
    }
    return (DWORD)acc;
}

static int run_wasapi_mode(const char *mode, DWORD duration_ms)
{
    IMMDeviceEnumerator *en = NULL;
    IMMDevice *dev = NULL;
    IAudioClient *cl = NULL;
    IAudioRenderClient *rc = NULL;
    ISimpleAudioVolume *sv = NULL;
    IChannelAudioVolume *cv = NULL;
    WAVEFORMATEX *mix = NULL;
    HANDLE ev = NULL;
    HANDLE burn_threads[4] = {};
    UINT32 burn_count = 0;
    bool inject_stalls = false;
    bool stall1_done = false, stall2_done = false;
    UINT32 buf = 0, quantum = 0, pad = 0;
    double phase = 0.0;
    HRESULT hr;
    int ret = 1;

    hr = CoCreateInstance(&CLSID_MMDeviceEnumerator, NULL, CLSCTX_ALL,
                          &IID_IMMDeviceEnumerator, (void **)&en);
    if (FAILED(hr) || !en) goto done;

    hr = IMMDeviceEnumerator_GetDefaultAudioEndpoint(en, eRender, eConsole, &dev);
    if (FAILED(hr) || !dev) goto done;

    hr = IMMDevice_Activate(dev, &IID_IAudioClient, CLSCTX_ALL, NULL, (void **)&cl);
    if (FAILED(hr) || !cl) goto done;

    hr = IAudioClient_GetMixFormat(cl, &mix);
    if (FAILED(hr) || !mix) goto done;

    /* 30ms EVENTCALLBACK shared stream: exercises HAL headroom + AudioWorkgroup. */
    hr = IAudioClient_Initialize(cl, AUDCLNT_SHAREMODE_SHARED,
                                 AUDCLNT_STREAMFLAGS_EVENTCALLBACK,
                                 300000, 0, mix, NULL);
    if (FAILED(hr)) goto done;

    ev = CreateEventW(NULL, FALSE, FALSE, NULL);
    if (!ev) goto done;
    hr = IAudioClient_SetEventHandle(cl, ev);
    if (FAILED(hr)) goto done;

    hr = IAudioClient_GetBufferSize(cl, &buf);
    if (FAILED(hr) || !buf) goto done;
    quantum = mix->nSamplesPerSec / 100;

    hr = IAudioClient_GetService(cl, &IID_IAudioRenderClient, (void **)&rc);
    if (FAILED(hr) || !rc) goto done;
    (void)IAudioClient_GetService(cl, &IID_ISimpleAudioVolume, (void **)&sv);
    (void)IAudioClient_GetService(cl, &IID_IChannelAudioVolume, (void **)&cv);

    if (strcmp(mode, "wasapi-unity") == 0) {
        if (sv) ISimpleAudioVolume_SetMasterVolume(sv, 1.0f, NULL);
    } else if (strcmp(mode, "wasapi-hwvol") == 0) {
        if (sv) ISimpleAudioVolume_SetMasterVolume(sv, 0.25f, NULL);
    } else if (strcmp(mode, "wasapi-mute") == 0) {
        if (sv) {
            ISimpleAudioVolume_SetMasterVolume(sv, 1.0f, NULL);
            ISimpleAudioVolume_SetMute(sv, TRUE, NULL);
        }
    } else if (strcmp(mode, "wasapi-vdsp-lr") == 0) {
        if (sv) ISimpleAudioVolume_SetMasterVolume(sv, 1.0f, NULL);
        if (cv && mix->nChannels >= 2) {
            IChannelAudioVolume_SetChannelVolume(cv, 0, 0.5f, NULL);
            IChannelAudioVolume_SetChannelVolume(cv, 1, 0.0f, NULL);
        }
    } else if (strcmp(mode, "wasapi-prefill-stall") == 0) {
        if (sv) ISimpleAudioVolume_SetMasterVolume(sv, 1.0f, NULL);
        inject_stalls = true;
    } else {
        fprintf(stderr, "Unknown WASAPI mode: %s\n", mode);
        goto done;
    }

    /* Pre-fill buffer in 10ms quanta before Start(). */
    pad = 0;
    while (pad + quantum <= buf) {
        BYTE *p = NULL;
        hr = IAudioRenderClient_GetBuffer(rc, buf - pad, &p);
        if (FAILED(hr)) goto done;
        float *f = (float *)p;
        for (UINT32 i = 0; i < quantum; ++i) {
            float s = 0.25f * sinf((float)phase);
            phase += kTwoPi * kToneHz / (double)mix->nSamplesPerSec;
            for (UINT32 c = 0; c < mix->nChannels; ++c)
                f[i * mix->nChannels + c] = s;
        }
        hr = IAudioRenderClient_ReleaseBuffer(rc, quantum, 0);
        if (FAILED(hr)) goto done;
        pad += quantum;
    }

    hr = IAudioClient_Start(cl);
    if (FAILED(hr)) goto done;
    if (inject_stalls) {
        InterlockedExchange(&g_stop_burn, 0);
        for (UINT32 t = 0; t < 4; ++t) {
            HANDLE h = CreateThread(NULL, 0, cpu_burn_worker, NULL, 0, NULL);
            if (h) burn_threads[burn_count++] = h;
        }
    }
    printf("AUDIO_STARTED\n");
    fflush(stdout);

    DWORD t0 = GetTickCount();
    while (GetTickCount() - t0 < duration_ms) {
        if (WaitForSingleObject(ev, 100) != WAIT_OBJECT_0)
            continue;
        if (inject_stalls) {
            DWORD elapsed = GetTickCount() - t0;
            if (!stall1_done && elapsed >= 450) {
                stall1_done = true;
                Sleep(45);
            } else if (!stall2_done && elapsed >= 950) {
                stall2_done = true;
                Sleep(45);
            }
        }
        if (FAILED(IAudioClient_GetCurrentPadding(cl, &pad)))
            break;
        while (pad + quantum <= buf) {
            BYTE *p = NULL;
            if (FAILED(IAudioRenderClient_GetBuffer(rc, buf - pad, &p)))
                break;
            float *f = (float *)p;
            for (UINT32 i = 0; i < quantum; ++i) {
                float s = 0.25f * sinf((float)phase);
                phase += kTwoPi * kToneHz / (double)mix->nSamplesPerSec;
                for (UINT32 c = 0; c < mix->nChannels; ++c)
                    f[i * mix->nChannels + c] = s;
            }
            if (FAILED(IAudioRenderClient_ReleaseBuffer(rc, quantum, 0)))
                break;
            pad += quantum;
        }
    }

    (void)IAudioClient_Stop(cl);
    ret = 0;

done:
    if (burn_count) {
        InterlockedExchange(&g_stop_burn, 1);
        WaitForMultipleObjects(burn_count, burn_threads, TRUE, 2000);
        for (UINT32 t = 0; t < burn_count; ++t)
            CloseHandle(burn_threads[t]);
    }
    if (ev) CloseHandle(ev);
    if (cv) IChannelAudioVolume_Release(cv);
    if (sv) ISimpleAudioVolume_Release(sv);
    if (rc) IAudioRenderClient_Release(rc);
    if (mix) CoTaskMemFree(mix);
    if (cl) IAudioClient_Release(cl);
    if (dev) IMMDevice_Release(dev);
    if (en) IMMDeviceEnumerator_Release(en);
    return ret;
}

static int run_xaudio2_6ch(DWORD duration_ms)
{
    IXA27 *xa = NULL;
    IXA27Voice *master = NULL, *src = NULL;
    WAVEFORMATEXTENSIBLE fmt = {};
    /* Exact 6->2 downmix matrix used by Ultra Street Fighter IV. */
    static constexpr float matrix[12] = {
        1.0f, 0.0f, 0.7071068f, 0.0f, 0.7071068f, 0.0f,
        0.0f, 1.0f, 0.7071068f, 0.0f, 0.0f,       0.7071068f,
    };
    static constexpr UINT32 NUM_BUFS = 8;
    static constexpr UINT32 BUF_FRAMES = 512;
    static constexpr UINT32 CH = 6;
    float *pcm[NUM_BUFS] = {};
    UINT32 next_buf = 0;
    double phase = 0.0;
    HRESULT hr;
    int ret = 1;

    hr = CoCreateInstance(&CLSID_XAudio2_7, NULL, CLSCTX_INPROC_SERVER,
                          &IID_IXAudio2_7, (void **)&xa);
    if (FAILED(hr) || !xa) {
        fprintf(stderr, "CoCreateInstance(XAudio2_7) failed hr=0x%08lx\n", (unsigned long)hr);
        goto done;
    }

    hr = xa->lpVtbl->Initialize(xa, 0, 0xffffffffu);
    if (FAILED(hr)) goto done;

    hr = xa->lpVtbl->CreateMasteringVoice(xa, &master, 0, 48000, 0, 0, NULL);
    if (FAILED(hr) || !master) goto done;

    fmt.Format.wFormatTag = WAVE_FORMAT_EXTENSIBLE;
    fmt.Format.nChannels = CH;
    fmt.Format.nSamplesPerSec = 48000;
    fmt.Format.wBitsPerSample = 32;
    fmt.Format.nBlockAlign = CH * 4;
    fmt.Format.nAvgBytesPerSec = 48000 * fmt.Format.nBlockAlign;
    fmt.Format.cbSize = 22;
    fmt.Samples.wValidBitsPerSample = 32;
    fmt.dwChannelMask = 0x3f;
    fmt.SubFormat = TEST_SUBTYPE_IEEE_FLOAT;

    hr = xa->lpVtbl->CreateSourceVoice(xa, &src, &fmt.Format, 0, 2.0f, NULL, NULL, NULL);
    if (FAILED(hr) || !src) goto done;

    hr = src->lpVtbl->SetOutputMatrix(src, master, 6, 2, matrix, 0);
    if (FAILED(hr)) goto done;

    for (UINT32 b = 0; b < NUM_BUFS; ++b) {
        pcm[b] = (float *)calloc(BUF_FRAMES * CH, sizeof(float));
        if (!pcm[b]) goto done;
    }

    hr = src->lpVtbl->Start(src, 0, 0);
    if (FAILED(hr)) goto done;
    printf("AUDIO_STARTED\n");
    fflush(stdout);

    DWORD t0 = GetTickCount();
    while (GetTickCount() - t0 < duration_ms) {
        XA27_VOICE_STATE st = {};
        src->lpVtbl->GetState(src, &st);
        while (st.BuffersQueued < NUM_BUFS - 1) {
            float *out = pcm[next_buf];
            for (UINT32 i = 0; i < BUF_FRAMES; ++i) {
                float s = 0.25f * sinf((float)phase);
                phase += kTwoPi * kToneHz / 48000.0;
                out[i * CH + 0] = s; /* FL */
                out[i * CH + 1] = s; /* FR */
                out[i * CH + 2] = 0.0f;
                out[i * CH + 3] = 0.0f;
                out[i * CH + 4] = 0.0f;
                out[i * CH + 5] = 0.0f;
            }
            XA27_BUFFER xb = {};
            xb.AudioBytes = BUF_FRAMES * CH * sizeof(float);
            xb.pAudioData = (const BYTE *)out;
            if (FAILED(src->lpVtbl->SubmitSourceBuffer(src, &xb, NULL)))
                goto stop;
            next_buf = (next_buf + 1) % NUM_BUFS;
            st.BuffersQueued++;
        }
        Sleep(4);
    }

stop:
    src->lpVtbl->Stop(src, 0, 0);
    ret = 0;

done:
    if (src) src->lpVtbl->DestroyVoice(src);
    if (master) master->lpVtbl->DestroyVoice(master);
    if (xa) xa->lpVtbl->Release(xa);
    for (UINT32 b = 0; b < NUM_BUFS; ++b) free(pcm[b]);
    return ret;
}

int main(int argc, char **argv)
{
    const char *mode = argc > 1 ? argv[1] : "wasapi-unity";
    DWORD duration_ms = argc > 2 ? (DWORD)atoi(argv[2]) : 2200;

    if (FAILED(CoInitializeEx(NULL, COINIT_MULTITHREADED)))
        return 1;

    int rc = (strcmp(mode, "xaudio2-6ch") == 0)
        ? run_xaudio2_6ch(duration_ms)
        : run_wasapi_mode(mode, duration_ms);

    CoUninitialize();
    return rc;
}
