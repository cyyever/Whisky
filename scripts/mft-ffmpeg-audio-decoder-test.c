/*
 * Regression test for FFmpeg-backed audio decoder MFTs/DMOs (msauddecmft, wmadmod).
 *
 * Verifies:
 *   1. CLSID_MSAACDecMFT (msauddecmft.dll):
 *      - MFAudioFormat_AAC (12-byte HEAACWAVEINFO + 2-byte AudioSpecificConfig) -> 32-bit float PCM
 *      - MFAudioFormat_RAW_AAC (0-byte offset AudioSpecificConfig) -> 16-bit PCM
 *   2. CLSID_WMADecMediaObject (wmadmod.dll) via IMFTransform:
 *      - MFAudioFormat_WMAudioV8 -> 32-bit float PCM (and invalid-size packet quirk)
 *   3. CLSID_WMADecMediaObject (wmadmod.dll) via IMediaObject (DMO):
 *      - QI IMediaObject + IPropertyBag, decode WMAv2 -> 16-bit PCM, check DMO_OUTPUT_DATA_BUFFERF_INCOMPLETE
 *
 * Build:
 *   vendor/llvm-mingw23/bin/x86_64-w64-mingw32-clang -O2 -Wall \
 *       scripts/mft-ffmpeg-audio-decoder-test.c -o /tmp/mft-ffmpeg-audio-decoder-test.exe \
 *       -lole32 -lmfplat -lmfuuid -lmsdmo -lwmcodecdspuuid -lm
 */

#define COBJMACROS
#include <windows.h>
#include <dmo.h>
#include <dmort.h>
#include <mfapi.h>
#include <mferror.h>
#include <mfidl.h>
#include <mfobjects.h>
#include <mftransform.h>
#include <oaidl.h>
#include <uuids.h>
#include <wmcodecdsp.h>

#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static const GUID MFAudioFormat_RAW_AAC = {
    WAVE_FORMAT_RAW_AAC1, 0x0000, 0x0010, {0x80, 0x00, 0x00, 0xaa, 0x00, 0x38, 0x9b, 0x71}
};

static const BYTE test_aac_codec_data[14] =
{
    0x00, 0x00, 0x29, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x12, 0x08,
};

static const BYTE wma_codec_data[10] = {0, 0x44, 0, 0, 0x17, 0, 0, 0, 0, 0};
static const DWORD wmaenc_block_size = 1487;

static BYTE *read_file_all(const char *path, DWORD *out_len)
{
    FILE *f = fopen(path, "rb");
    long sz;
    BYTE *buf;

    if (!f)
    {
        fprintf(stderr, "FAIL: cannot open %s\n", path);
        return NULL;
    }
    fseek(f, 0, SEEK_END);
    sz = ftell(f);
    fseek(f, 0, SEEK_SET);
    if (sz <= 0)
    {
        fclose(f);
        return NULL;
    }
    buf = malloc((size_t)sz);
    if (!buf || fread(buf, 1, (size_t)sz, f) != (size_t)sz)
    {
        free(buf);
        fclose(f);
        return NULL;
    }
    fclose(f);
    *out_len = (DWORD)sz;
    return buf;
}

static IMFSample *create_mf_sample(const BYTE *data, DWORD len, LONGLONG pts)
{
    IMFSample *sample = NULL;
    IMFMediaBuffer *buf = NULL;
    BYTE *ptr = NULL;

    if (FAILED(MFCreateSample(&sample)))
        return NULL;
    if (FAILED(MFCreateMemoryBuffer(len ? len : 1, &buf)))
    {
        IMFSample_Release(sample);
        return NULL;
    }
    if (data && len)
    {
        if (FAILED(IMFMediaBuffer_Lock(buf, &ptr, NULL, NULL)))
        {
            IMFMediaBuffer_Release(buf);
            IMFSample_Release(sample);
            return NULL;
        }
        memcpy(ptr, data, len);
        IMFMediaBuffer_Unlock(buf);
        IMFMediaBuffer_SetCurrentLength(buf, len);
    }
    IMFSample_AddBuffer(sample, buf);
    IMFMediaBuffer_Release(buf);
    if (pts >= 0)
        IMFSample_SetSampleTime(sample, pts);
    return sample;
}

/* Minimal IMediaBuffer for DMO testing */
struct test_media_buffer
{
    IMediaBuffer IMediaBuffer_iface;
    LONG refcount;
    BYTE *data;
    DWORD cap;
    DWORD len;
};

static struct test_media_buffer *buf_from_iface(IMediaBuffer *iface)
{
    return (struct test_media_buffer *)iface;
}

static HRESULT WINAPI test_buf_QueryInterface(IMediaBuffer *iface, REFIID riid, void **out)
{
    if (IsEqualGUID(riid, &IID_IUnknown) || IsEqualGUID(riid, &IID_IMediaBuffer))
    {
        *out = iface;
        IMediaBuffer_AddRef(iface);
        return S_OK;
    }
    *out = NULL;
    return E_NOINTERFACE;
}

static ULONG WINAPI test_buf_AddRef(IMediaBuffer *iface)
{
    return InterlockedIncrement(&buf_from_iface(iface)->refcount);
}

static ULONG WINAPI test_buf_Release(IMediaBuffer *iface)
{
    struct test_media_buffer *b = buf_from_iface(iface);
    ULONG ref = InterlockedDecrement(&b->refcount);
    if (!ref)
    {
        free(b->data);
        free(b);
    }
    return ref;
}

static HRESULT WINAPI test_buf_SetLength(IMediaBuffer *iface, DWORD len)
{
    struct test_media_buffer *b = buf_from_iface(iface);
    if (len > b->cap)
        return E_INVALIDARG;
    b->len = len;
    return S_OK;
}

static HRESULT WINAPI test_buf_GetMaxLength(IMediaBuffer *iface, DWORD *max_len)
{
    *max_len = buf_from_iface(iface)->cap;
    return S_OK;
}

static HRESULT WINAPI test_buf_GetBufferAndLength(IMediaBuffer *iface, BYTE **ppBuffer, DWORD *pcbLength)
{
    struct test_media_buffer *b = buf_from_iface(iface);
    if (ppBuffer) *ppBuffer = b->data;
    if (pcbLength) *pcbLength = b->len;
    return S_OK;
}

static const IMediaBufferVtbl test_buf_vtbl =
{
    test_buf_QueryInterface,
    test_buf_AddRef,
    test_buf_Release,
    test_buf_SetLength,
    test_buf_GetMaxLength,
    test_buf_GetBufferAndLength,
};

static IMediaBuffer *create_dmo_buffer(DWORD cap, const BYTE *init_data, DWORD init_len)
{
    struct test_media_buffer *b = calloc(1, sizeof(*b));
    if (!b) return NULL;
    b->IMediaBuffer_iface.lpVtbl = (IMediaBufferVtbl *)&test_buf_vtbl;
    b->refcount = 1;
    b->data = calloc(1, cap);
    b->cap = cap;
    if (init_data && init_len)
    {
        memcpy(b->data, init_data, init_len);
        b->len = init_len;
    }
    return &b->IMediaBuffer_iface;
}

static int test_aac_mft(const BYTE *aac_data, DWORD aac_len, BOOL raw_aac, BOOL float_out)
{
    const char *label = raw_aac ? "msauddecmft/RAW_AAC->PCM16" : "msauddecmft/AAC->F32";
    IMFTransform *mft = NULL;
    IMFMediaType *in_type = NULL, *out_type = NULL;
    MFT_OUTPUT_STREAM_INFO out_info = {0};
    HRESULT hr;
    int rc = 1;
    DWORD offset = 0, frames_fed = 0, total_out_samples = 0;
    double sum_sq = 0.0;
    UINT32 bits = float_out ? 32 : 16;
    UINT32 block_align = bits / 8;

    hr = CoCreateInstance(&CLSID_MSAACDecMFT, NULL, CLSCTX_INPROC_SERVER, &IID_IMFTransform, (void **)&mft);
    if (FAILED(hr))
    {
        fprintf(stderr, "FAIL [%s]: CoCreateInstance hr=0x%08lx\n", label, (unsigned long)hr);
        goto cleanup;
    }

    if (FAILED(hr = MFCreateMediaType(&in_type)) ||
        FAILED(hr = IMFMediaType_SetGUID(in_type, &MF_MT_MAJOR_TYPE, &MFMediaType_Audio)) ||
        FAILED(hr = IMFMediaType_SetGUID(in_type, &MF_MT_SUBTYPE, raw_aac ? &MFAudioFormat_RAW_AAC : &MFAudioFormat_AAC)) ||
        FAILED(hr = IMFMediaType_SetUINT32(in_type, &MF_MT_AUDIO_NUM_CHANNELS, 1)) ||
        FAILED(hr = IMFMediaType_SetUINT32(in_type, &MF_MT_AUDIO_SAMPLES_PER_SECOND, 44100)) ||
        FAILED(hr = IMFMediaType_SetUINT32(in_type, &MF_MT_AUDIO_AVG_BYTES_PER_SECOND, 12000)) ||
        FAILED(hr = IMFMediaType_SetUINT32(in_type, &MF_MT_AAC_PAYLOAD_TYPE, 0)) ||
        FAILED(hr = IMFMediaType_SetBlob(in_type, &MF_MT_USER_DATA,
                raw_aac ? (test_aac_codec_data + 12) : test_aac_codec_data,
                raw_aac ? 2 : sizeof(test_aac_codec_data))))
    {
        fprintf(stderr, "FAIL [%s]: build input type hr=0x%08lx\n", label, (unsigned long)hr);
        goto cleanup;
    }

    if (FAILED(hr = IMFTransform_SetInputType(mft, 0, in_type, 0)))
    {
        fprintf(stderr, "FAIL [%s]: SetInputType hr=0x%08lx\n", label, (unsigned long)hr);
        goto cleanup;
    }

    if (FAILED(hr = MFCreateMediaType(&out_type)) ||
        FAILED(hr = IMFMediaType_SetGUID(out_type, &MF_MT_MAJOR_TYPE, &MFMediaType_Audio)) ||
        FAILED(hr = IMFMediaType_SetGUID(out_type, &MF_MT_SUBTYPE, float_out ? &MFAudioFormat_Float : &MFAudioFormat_PCM)) ||
        FAILED(hr = IMFMediaType_SetUINT32(out_type, &MF_MT_AUDIO_NUM_CHANNELS, 1)) ||
        FAILED(hr = IMFMediaType_SetUINT32(out_type, &MF_MT_AUDIO_SAMPLES_PER_SECOND, 44100)) ||
        FAILED(hr = IMFMediaType_SetUINT32(out_type, &MF_MT_AUDIO_BITS_PER_SAMPLE, bits)) ||
        FAILED(hr = IMFMediaType_SetUINT32(out_type, &MF_MT_AUDIO_BLOCK_ALIGNMENT, block_align)) ||
        FAILED(hr = IMFMediaType_SetUINT32(out_type, &MF_MT_AUDIO_AVG_BYTES_PER_SECOND, 44100 * block_align)))
    {
        fprintf(stderr, "FAIL [%s]: build output type hr=0x%08lx\n", label, (unsigned long)hr);
        goto cleanup;
    }

    if (FAILED(hr = IMFTransform_SetOutputType(mft, 0, out_type, 0)))
    {
        fprintf(stderr, "FAIL [%s]: SetOutputType hr=0x%08lx\n", label, (unsigned long)hr);
        goto cleanup;
    }

    IMFTransform_GetOutputStreamInfo(mft, 0, &out_info);
    if (out_info.cbSize < 16384) out_info.cbSize = 16384;

    /* Feed first 16 length-prefixed AAC frames */
    while (offset + 4 <= aac_len && frames_fed < 16)
    {
        DWORD pkt_len = *(const DWORD *)(aac_data + offset);
        IMFSample *in_sample;
        offset += 4;
        if (offset + pkt_len > aac_len) break;

        in_sample = create_mf_sample(aac_data + offset, pkt_len, (LONGLONG)frames_fed * 232200);
        offset += pkt_len;
        if (!in_sample) goto cleanup;

        hr = IMFTransform_ProcessInput(mft, 0, in_sample, 0);
        IMFSample_Release(in_sample);
        if (FAILED(hr))
        {
            fprintf(stderr, "FAIL [%s]: ProcessInput frame %lu hr=0x%08lx\n", label, (unsigned long)frames_fed, (unsigned long)hr);
            goto cleanup;
        }
        frames_fed++;

        for (;;)
        {
            IMFSample *out_sample = create_mf_sample(NULL, out_info.cbSize, -1);
            MFT_OUTPUT_DATA_BUFFER out_buf = {0, out_sample, 0, NULL};
            DWORD status = 0;

            hr = IMFTransform_ProcessOutput(mft, 0, 1, &out_buf, &status);
            if (hr == MF_E_TRANSFORM_NEED_MORE_INPUT)
            {
                IMFSample_Release(out_sample);
                break;
            }
            if (FAILED(hr))
            {
                fprintf(stderr, "FAIL [%s]: ProcessOutput hr=0x%08lx\n", label, (unsigned long)hr);
                IMFSample_Release(out_sample);
                goto cleanup;
            }

            IMFMediaBuffer *mb = NULL;
            BYTE *ptr = NULL;
            DWORD cur = 0;
            IMFSample_GetBufferByIndex(out_sample, 0, &mb);
            IMFMediaBuffer_Lock(mb, &ptr, NULL, &cur);
            if (float_out)
            {
                const float *f = (const float *)ptr;
                DWORD n = cur / sizeof(float);
                for (DWORD i = 0; i < n; ++i) sum_sq += (double)f[i] * f[i];
                total_out_samples += n;
            }
            else
            {
                const int16_t *s = (const int16_t *)ptr;
                DWORD n = cur / sizeof(int16_t);
                for (DWORD i = 0; i < n; ++i)
                {
                    double v = s[i] / 32768.0;
                    sum_sq += v * v;
                }
                total_out_samples += n;
            }
            IMFMediaBuffer_Unlock(mb);
            IMFMediaBuffer_Release(mb);
            IMFSample_Release(out_sample);
        }
    }

    IMFTransform_ProcessMessage(mft, MFT_MESSAGE_COMMAND_DRAIN, 0);
    for (;;)
    {
        IMFSample *out_sample = create_mf_sample(NULL, out_info.cbSize, -1);
        MFT_OUTPUT_DATA_BUFFER out_buf = {0, out_sample, 0, NULL};
        DWORD status = 0;
        hr = IMFTransform_ProcessOutput(mft, 0, 1, &out_buf, &status);
        IMFSample_Release(out_sample);
        if (hr == MF_E_TRANSFORM_NEED_MORE_INPUT) break;
        if (FAILED(hr)) break;
    }

    {
        double rms = total_out_samples ? sqrt(sum_sq / total_out_samples) : 0.0;
        printf("[%s] fed=%lu frames, decoded=%lu samples, RMS=%.5f\n",
               label, (unsigned long)frames_fed, (unsigned long)total_out_samples, rms);
        if (total_out_samples < 4096 || rms < 0.001)
        {
            fprintf(stderr, "FAIL [%s]: insufficient decoded audio or silence (samples=%lu, rms=%.5f)\n",
                    label, (unsigned long)total_out_samples, rms);
            goto cleanup;
        }
    }

    rc = 0;
cleanup:
    if (out_type) IMFMediaType_Release(out_type);
    if (in_type) IMFMediaType_Release(in_type);
    if (mft) IMFTransform_Release(mft);
    return rc;
}

static int test_wma_mft(const BYTE *wma_data, DWORD wma_len)
{
    const char *label = "wmadmod/IMFTransform/WMAv2->F32";
    IMFTransform *mft = NULL;
    IMFMediaType *in_type = NULL, *out_type = NULL;
    MFT_OUTPUT_STREAM_INFO out_info = {0};
    HRESULT hr;
    int rc = 1;
    DWORD offset = 0, packets_fed = 0, total_out_samples = 0;
    double sum_sq = 0.0;

    hr = CoCreateInstance(&CLSID_WMADecMediaObject, NULL, CLSCTX_INPROC_SERVER, &IID_IMFTransform, (void **)&mft);
    if (FAILED(hr))
    {
        fprintf(stderr, "FAIL [%s]: CoCreateInstance hr=0x%08lx\n", label, (unsigned long)hr);
        goto cleanup;
    }

    if (FAILED(hr = MFCreateMediaType(&in_type)) ||
        FAILED(hr = IMFMediaType_SetGUID(in_type, &MF_MT_MAJOR_TYPE, &MFMediaType_Audio)) ||
        FAILED(hr = IMFMediaType_SetGUID(in_type, &MF_MT_SUBTYPE, &MFAudioFormat_WMAudioV8)) ||
        FAILED(hr = IMFMediaType_SetBlob(in_type, &MF_MT_USER_DATA, wma_codec_data, sizeof(wma_codec_data))) ||
        FAILED(hr = IMFMediaType_SetUINT32(in_type, &MF_MT_AUDIO_BLOCK_ALIGNMENT, wmaenc_block_size)) ||
        FAILED(hr = IMFMediaType_SetUINT32(in_type, &MF_MT_AUDIO_SAMPLES_PER_SECOND, 22050)) ||
        FAILED(hr = IMFMediaType_SetUINT32(in_type, &MF_MT_AUDIO_NUM_CHANNELS, 2)) ||
        FAILED(hr = IMFMediaType_SetUINT32(in_type, &MF_MT_AUDIO_AVG_BYTES_PER_SECOND, 4003)) ||
        FAILED(hr = IMFMediaType_SetUINT32(in_type, &MF_MT_AUDIO_BITS_PER_SAMPLE, 16)))
    {
        fprintf(stderr, "FAIL [%s]: build input type hr=0x%08lx\n", label, (unsigned long)hr);
        goto cleanup;
    }

    if (FAILED(hr = IMFTransform_SetInputType(mft, 0, in_type, 0)))
    {
        fprintf(stderr, "FAIL [%s]: SetInputType hr=0x%08lx\n", label, (unsigned long)hr);
        goto cleanup;
    }

    if (FAILED(hr = MFCreateMediaType(&out_type)) ||
        FAILED(hr = IMFMediaType_SetGUID(out_type, &MF_MT_MAJOR_TYPE, &MFMediaType_Audio)) ||
        FAILED(hr = IMFMediaType_SetGUID(out_type, &MF_MT_SUBTYPE, &MFAudioFormat_Float)) ||
        FAILED(hr = IMFMediaType_SetUINT32(out_type, &MF_MT_AUDIO_NUM_CHANNELS, 2)) ||
        FAILED(hr = IMFMediaType_SetUINT32(out_type, &MF_MT_AUDIO_SAMPLES_PER_SECOND, 22050)) ||
        FAILED(hr = IMFMediaType_SetUINT32(out_type, &MF_MT_AUDIO_BITS_PER_SAMPLE, 32)) ||
        FAILED(hr = IMFMediaType_SetUINT32(out_type, &MF_MT_AUDIO_BLOCK_ALIGNMENT, 8)) ||
        FAILED(hr = IMFMediaType_SetUINT32(out_type, &MF_MT_AUDIO_AVG_BYTES_PER_SECOND, 22050 * 8)))
    {
        fprintf(stderr, "FAIL [%s]: build output type hr=0x%08lx\n", label, (unsigned long)hr);
        goto cleanup;
    }

    if (FAILED(hr = IMFTransform_SetOutputType(mft, 0, out_type, 0)))
    {
        fprintf(stderr, "FAIL [%s]: SetOutputType hr=0x%08lx\n", label, (unsigned long)hr);
        goto cleanup;
    }

    IMFTransform_GetOutputStreamInfo(mft, 0, &out_info);
    if (out_info.cbSize < 65536) out_info.cbSize = 65536;

    /* Verify WMA invalid-size packet quirk: non-multiple of cbSize returns S_OK and is ignored */
    {
        IMFSample *bad = create_mf_sample(wma_data, wmaenc_block_size / 2, 0);
        hr = IMFTransform_ProcessInput(mft, 0, bad, 0);
        IMFSample_Release(bad);
        if (hr != S_OK)
        {
            fprintf(stderr, "FAIL [%s]: invalid-size packet quirk hr=0x%08lx\n", label, (unsigned long)hr);
            goto cleanup;
        }
    }

    while (offset + wmaenc_block_size <= wma_len)
    {
        IMFSample *in_sample = create_mf_sample(wma_data + offset, wmaenc_block_size, (LONGLONG)packets_fed * 1000000);
        offset += wmaenc_block_size;
        hr = IMFTransform_ProcessInput(mft, 0, in_sample, 0);
        IMFSample_Release(in_sample);
        if (FAILED(hr))
        {
            fprintf(stderr, "FAIL [%s]: ProcessInput hr=0x%08lx\n", label, (unsigned long)hr);
            goto cleanup;
        }
        packets_fed++;

        for (;;)
        {
            IMFSample *out_sample = create_mf_sample(NULL, out_info.cbSize, -1);
            MFT_OUTPUT_DATA_BUFFER out_buf = {0, out_sample, 0, NULL};
            DWORD status = 0;

            hr = IMFTransform_ProcessOutput(mft, 0, 1, &out_buf, &status);
            if (hr == MF_E_TRANSFORM_NEED_MORE_INPUT)
            {
                IMFSample_Release(out_sample);
                break;
            }
            if (FAILED(hr))
            {
                fprintf(stderr, "FAIL [%s]: ProcessOutput hr=0x%08lx\n", label, (unsigned long)hr);
                IMFSample_Release(out_sample);
                goto cleanup;
            }

            IMFMediaBuffer *mb = NULL;
            BYTE *ptr = NULL;
            DWORD cur = 0;
            IMFSample_GetBufferByIndex(out_sample, 0, &mb);
            IMFMediaBuffer_Lock(mb, &ptr, NULL, &cur);
            {
                const float *f = (const float *)ptr;
                DWORD n = cur / sizeof(float);
                for (DWORD i = 0; i < n; ++i) sum_sq += (double)f[i] * f[i];
                total_out_samples += n;
            }
            IMFMediaBuffer_Unlock(mb);
            IMFMediaBuffer_Release(mb);
            IMFSample_Release(out_sample);
        }
    }

    IMFTransform_ProcessMessage(mft, MFT_MESSAGE_COMMAND_DRAIN, 0);
    for (;;)
    {
        IMFSample *out_sample = create_mf_sample(NULL, out_info.cbSize, -1);
        MFT_OUTPUT_DATA_BUFFER out_buf = {0, out_sample, 0, NULL};
        DWORD status = 0;
        hr = IMFTransform_ProcessOutput(mft, 0, 1, &out_buf, &status);
        IMFSample_Release(out_sample);
        if (hr == MF_E_TRANSFORM_NEED_MORE_INPUT) break;
        if (FAILED(hr)) break;
    }

    {
        double rms = total_out_samples ? sqrt(sum_sq / total_out_samples) : 0.0;
        printf("[%s] fed=%lu packets, decoded=%lu float samples, RMS=%.5f\n",
               label, (unsigned long)packets_fed, (unsigned long)total_out_samples, rms);
        if (total_out_samples < 4096 || rms < 0.001)
        {
            fprintf(stderr, "FAIL [%s]: insufficient decoded audio or silence\n", label);
            goto cleanup;
        }
    }

    rc = 0;
cleanup:
    if (out_type) IMFMediaType_Release(out_type);
    if (in_type) IMFMediaType_Release(in_type);
    if (mft) IMFTransform_Release(mft);
    return rc;
}

static int test_wma_dmo(const BYTE *wma_data, DWORD wma_len)
{
    const char *label = "wmadmod/IMediaObject/WMAv2->PCM16";
    IMediaObject *dmo = NULL;
    IPropertyBag *bag = NULL;
    DMO_MEDIA_TYPE in_mt = {0}, out_mt = {0};
    BYTE wfx_in_buf[sizeof(WAVEFORMATEX) + sizeof(wma_codec_data)];
    WAVEFORMATEX *wfx_in = (WAVEFORMATEX *)wfx_in_buf;
    WAVEFORMATEX wfx_out = {0};
    HRESULT hr;
    int rc = 1;
    DWORD offset = 0, total_out_samples = 0;
    BOOL saw_incomplete = FALSE;
    double sum_sq = 0.0;

    hr = CoCreateInstance(&CLSID_WMADecMediaObject, NULL, CLSCTX_INPROC_SERVER, &IID_IMediaObject, (void **)&dmo);
    if (FAILED(hr))
    {
        fprintf(stderr, "FAIL [%s]: CoCreateInstance(IMediaObject) hr=0x%08lx\n", label, (unsigned long)hr);
        goto cleanup;
    }

    if (FAILED(hr = IMediaObject_QueryInterface(dmo, &IID_IPropertyBag, (void **)&bag)))
    {
        fprintf(stderr, "FAIL [%s]: QI(IPropertyBag) hr=0x%08lx\n", label, (unsigned long)hr);
        goto cleanup;
    }
    IPropertyBag_Release(bag);
    bag = NULL;

    memset(wfx_in_buf, 0, sizeof(wfx_in_buf));
    wfx_in->wFormatTag = WAVE_FORMAT_WMAUDIO2;
    wfx_in->nChannels = 2;
    wfx_in->nSamplesPerSec = 22050;
    wfx_in->nAvgBytesPerSec = 4003;
    wfx_in->nBlockAlign = (WORD)wmaenc_block_size;
    wfx_in->wBitsPerSample = 16;
    wfx_in->cbSize = sizeof(wma_codec_data);
    memcpy(wfx_in_buf + sizeof(WAVEFORMATEX), wma_codec_data, sizeof(wma_codec_data));

    in_mt.majortype = MEDIATYPE_Audio;
    in_mt.subtype = MFAudioFormat_WMAudioV8;
    in_mt.formattype = FORMAT_WaveFormatEx;
    in_mt.cbFormat = sizeof(wfx_in_buf);
    in_mt.pbFormat = wfx_in_buf;

    if (FAILED(hr = IMediaObject_SetInputType(dmo, 0, &in_mt, 0)))
    {
        fprintf(stderr, "FAIL [%s]: SetInputType hr=0x%08lx\n", label, (unsigned long)hr);
        goto cleanup;
    }

    wfx_out.wFormatTag = WAVE_FORMAT_PCM;
    wfx_out.nChannels = 2;
    wfx_out.nSamplesPerSec = 22050;
    wfx_out.wBitsPerSample = 16;
    wfx_out.nBlockAlign = 4;
    wfx_out.nAvgBytesPerSec = 22050 * 4;

    out_mt.majortype = MEDIATYPE_Audio;
    out_mt.subtype = MEDIASUBTYPE_PCM;
    out_mt.formattype = FORMAT_WaveFormatEx;
    out_mt.bFixedSizeSamples = TRUE;
    out_mt.lSampleSize = 4;
    out_mt.cbFormat = sizeof(wfx_out);
    out_mt.pbFormat = (BYTE *)&wfx_out;

    if (FAILED(hr = IMediaObject_SetOutputType(dmo, 0, &out_mt, 0)))
    {
        fprintf(stderr, "FAIL [%s]: SetOutputType hr=0x%08lx\n", label, (unsigned long)hr);
        goto cleanup;
    }

    while (offset + wmaenc_block_size <= wma_len)
    {
        IMediaBuffer *in_buf = create_dmo_buffer(wmaenc_block_size, wma_data + offset, wmaenc_block_size);
        offset += wmaenc_block_size;

        hr = IMediaObject_ProcessInput(dmo, 0, in_buf, DMO_INPUT_DATA_BUFFERF_TIME, 0, 0);
        IMediaBuffer_Release(in_buf);
        if (FAILED(hr))
        {
            fprintf(stderr, "FAIL [%s]: ProcessInput hr=0x%08lx\n", label, (unsigned long)hr);
            goto cleanup;
        }

        /* Use a small 4096-byte output buffer to exercise DMO_OUTPUT_DATA_BUFFERF_INCOMPLETE */
        for (;;)
        {
            IMediaBuffer *out_mb = create_dmo_buffer(4096, NULL, 0);
            DMO_OUTPUT_DATA_BUFFER odb = {out_mb, 0, 0, 0};
            DWORD status = 0;

            hr = IMediaObject_ProcessOutput(dmo, 0, 1, &odb, &status);
            if (hr == S_FALSE)
            {
                IMediaBuffer_Release(out_mb);
                break;
            }
            if (FAILED(hr))
            {
                fprintf(stderr, "FAIL [%s]: ProcessOutput hr=0x%08lx\n", label, (unsigned long)hr);
                IMediaBuffer_Release(out_mb);
                goto cleanup;
            }
            if (odb.dwStatus & DMO_OUTPUT_DATA_BUFFERF_INCOMPLETE)
                saw_incomplete = TRUE;

            BYTE *ptr = NULL;
            DWORD cur = 0;
            IMediaBuffer_GetBufferAndLength(out_mb, &ptr, &cur);
            {
                const int16_t *s = (const int16_t *)ptr;
                DWORD n = cur / sizeof(int16_t);
                for (DWORD i = 0; i < n; ++i)
                {
                    double v = s[i] / 32768.0;
                    sum_sq += v * v;
                }
                total_out_samples += n;
            }
            IMediaBuffer_Release(out_mb);
            if (!(odb.dwStatus & DMO_OUTPUT_DATA_BUFFERF_INCOMPLETE))
                break;
        }
    }

    IMediaObject_Discontinuity(dmo, 0);

    {
        double rms = total_out_samples ? sqrt(sum_sq / total_out_samples) : 0.0;
        printf("[%s] decoded=%lu pcm16 samples, RMS=%.5f, saw_incomplete=%d\n",
               label, (unsigned long)total_out_samples, rms, saw_incomplete ? 1 : 0);
        if (total_out_samples < 4096 || rms < 0.001 || !saw_incomplete)
        {
            fprintf(stderr, "FAIL [%s]: unexpected output (samples=%lu, rms=%.5f, incomplete=%d)\n",
                    label, (unsigned long)total_out_samples, rms, saw_incomplete ? 1 : 0);
            goto cleanup;
        }
    }

    rc = 0;
cleanup:
    if (dmo) IMediaObject_Release(dmo);
    return rc;
}

int main(int argc, char **argv)
{
    const char *aac_path = argc > 1 ? argv[1] : "vendor/proton-wine/dlls/mf/tests/aacencdata.bin";
    const char *wma_path = argc > 2 ? argv[2] : "vendor/proton-wine/dlls/mf/tests/wmaencdata.bin";
    BYTE *aac_data = NULL, *wma_data = NULL;
    DWORD aac_len = 0, wma_len = 0;
    int failures = 0;

    CoInitializeEx(NULL, COINIT_MULTITHREADED);
    MFStartup(MF_VERSION, MFSTARTUP_FULL);

    aac_data = read_file_all(aac_path, &aac_len);
    wma_data = read_file_all(wma_path, &wma_len);
    if (!aac_data || !wma_data)
        return 2;

    failures += test_aac_mft(aac_data, aac_len, FALSE, TRUE);
    failures += test_aac_mft(aac_data, aac_len, TRUE, FALSE);
    failures += test_wma_mft(wma_data, wma_len);
    failures += test_wma_dmo(wma_data, wma_len);

    free(aac_data);
    free(wma_data);
    MFShutdown();
    CoUninitialize();

    if (failures)
    {
        fprintf(stderr, "FAILED: %d test(s) failed\n", failures);
        return 1;
    }

    printf("PASS: all FFmpeg audio decoder MFT/DMO tests passed\n");
    return 0;
}
