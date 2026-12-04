/*
 * Regression test for FFmpeg-backed MFTs (colorcnv, resampledmo, msvproc).
 *
 * Verifies:
 *   1. CLSID_CColorConvertDMO (colorcnv.dll): NV12 64x64 -> RGB32 64x64 exact pixel check
 *   2. CLSID_CResamplerMediaObject (resampledmo.dll): 44100Hz S16 stereo -> 48000Hz F32 stereo
 *   3. CLSID_VideoProcessorMFT (msvproc.dll): NV12 64x64 -> RGB32 128x128 scale & pixel check
 *
 * Build:
 *   vendor/llvm-mingw23/bin/x86_64-w64-mingw32-clang -O2 -Wall \
 *       scripts/mft-ffmpeg-transform-test.c -o /tmp/mft-ffmpeg-transform-test.exe \
 *       -lole32 -lmfplat -lmfuuid -lwmcodecdspuuid -lm
 */

#define COBJMACROS
#define INITGUID
#include <windows.h>
#include <mfapi.h>
#include <mferror.h>
#include <mfidl.h>
#include <mfobjects.h>
#include <mftransform.h>
#include <wmcodecdsp.h>

#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifndef M_PI
#define M_PI 3.14159265358979323846
#endif

static void fill_two_tone_nv12(uint8_t *buf, UINT32 width, UINT32 height)
{
    uint8_t *y_plane = buf;
    uint8_t *uv_plane = buf + width * height;
    UINT32 y, x;

    /* BT.601 studio-range:
     *   Red   (255,   0,   0): Y=81,  U=90,  V=240
     *   Green (  0, 255,   0): Y=145, U=54,  V=34
     */
    for (y = 0; y < height; ++y)
    {
        uint8_t yv = (y < height / 2) ? 81 : 145;
        memset(y_plane + y * width, yv, width);
    }
    for (y = 0; y < height / 2; ++y)
    {
        uint8_t u = (y < height / 4) ? 90 : 54;
        uint8_t v = (y < height / 4) ? 240 : 34;
        for (x = 0; x < width; x += 2)
        {
            uv_plane[y * width + x] = u;
            uv_plane[y * width + x + 1] = v;
        }
    }
}

static int check_rgb32_two_tone(const char *label, const uint8_t *rgb, UINT32 width, UINT32 height)
{
    /* RGB32 in memory is B, G, R, X */
    const uint8_t *top = rgb + ((height / 4) * width + (width / 4)) * 4;
    const uint8_t *bot = rgb + ((3 * height / 4) * width + (width / 4)) * 4;

    printf("[%s] top pixel (B=%u, G=%u, R=%u, X=%u), bottom pixel (B=%u, G=%u, R=%u, X=%u)\n",
           label, top[0], top[1], top[2], top[3], bot[0], bot[1], bot[2], bot[3]);

    if (top[2] < 240 || top[1] > 15 || top[0] > 15)
    {
        fprintf(stderr, "FAIL [%s]: expected red in top half, got R=%u G=%u B=%u\n",
                label, top[2], top[1], top[0]);
        return 1;
    }
    if (bot[1] < 240 || bot[2] > 15 || bot[0] > 15)
    {
        fprintf(stderr, "FAIL [%s]: expected green in bottom half, got R=%u G=%u B=%u\n",
                label, bot[2], bot[1], bot[0]);
        return 1;
    }
    return 0;
}

static int test_video_mft(const char *label, REFCLSID clsid,
                          UINT32 in_w, UINT32 in_h, UINT32 out_w, UINT32 out_h)
{
    IMFTransform *mft = NULL;
    IMFMediaType *in_type = NULL, *out_type = NULL;
    IMFSample *in_sample = NULL, *out_sample = NULL;
    IMFMediaBuffer *in_buf = NULL, *out_buf = NULL;
    MFT_OUTPUT_DATA_BUFFER out_data = {0};
    DWORD status = 0, out_len = 0;
    BYTE *ptr = NULL;
    HRESULT hr;
    int rc = 1;
    UINT32 in_bytes = in_w * in_h * 3 / 2;
    UINT32 out_bytes = out_w * out_h * 4;

    hr = CoCreateInstance(clsid, NULL, CLSCTX_INPROC_SERVER, &IID_IMFTransform, (void **)&mft);
    if (FAILED(hr))
    {
        fprintf(stderr, "FAIL [%s]: CoCreateInstance hr=0x%08lx\n", label, (unsigned long)hr);
        goto cleanup;
    }

    if (FAILED(hr = MFCreateMediaType(&in_type)) ||
        FAILED(hr = IMFMediaType_SetGUID(in_type, &MF_MT_MAJOR_TYPE, &MFMediaType_Video)) ||
        FAILED(hr = IMFMediaType_SetGUID(in_type, &MF_MT_SUBTYPE, &MFVideoFormat_NV12)) ||
        FAILED(hr = IMFMediaType_SetUINT64(in_type, &MF_MT_FRAME_SIZE, ((UINT64)in_w << 32) | in_h)) ||
        FAILED(hr = IMFMediaType_SetUINT32(in_type, &MF_MT_DEFAULT_STRIDE, in_w)))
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
        FAILED(hr = IMFMediaType_SetGUID(out_type, &MF_MT_MAJOR_TYPE, &MFMediaType_Video)) ||
        FAILED(hr = IMFMediaType_SetGUID(out_type, &MF_MT_SUBTYPE, &MFVideoFormat_RGB32)) ||
        FAILED(hr = IMFMediaType_SetUINT64(out_type, &MF_MT_FRAME_SIZE, ((UINT64)out_w << 32) | out_h)) ||
        FAILED(hr = IMFMediaType_SetUINT32(out_type, &MF_MT_DEFAULT_STRIDE, out_w * 4)))
    {
        fprintf(stderr, "FAIL [%s]: build output type hr=0x%08lx\n", label, (unsigned long)hr);
        goto cleanup;
    }

    if (FAILED(hr = IMFTransform_SetOutputType(mft, 0, out_type, 0)))
    {
        fprintf(stderr, "FAIL [%s]: SetOutputType hr=0x%08lx\n", label, (unsigned long)hr);
        goto cleanup;
    }

    if (FAILED(hr = MFCreateSample(&in_sample)) ||
        FAILED(hr = MFCreateMemoryBuffer(in_bytes, &in_buf)) ||
        FAILED(hr = IMFMediaBuffer_Lock(in_buf, &ptr, NULL, NULL)))
    {
        fprintf(stderr, "FAIL [%s]: alloc input sample hr=0x%08lx\n", label, (unsigned long)hr);
        goto cleanup;
    }
    fill_two_tone_nv12(ptr, in_w, in_h);
    IMFMediaBuffer_Unlock(in_buf);
    IMFMediaBuffer_SetCurrentLength(in_buf, in_bytes);
    IMFSample_AddBuffer(in_sample, in_buf);

    if (FAILED(hr = MFCreateSample(&out_sample)) ||
        FAILED(hr = MFCreateMemoryBuffer(out_bytes, &out_buf)))
    {
        fprintf(stderr, "FAIL [%s]: alloc output sample hr=0x%08lx\n", label, (unsigned long)hr);
        goto cleanup;
    }
    IMFSample_AddBuffer(out_sample, out_buf);

    if (FAILED(hr = IMFTransform_ProcessInput(mft, 0, in_sample, 0)))
    {
        fprintf(stderr, "FAIL [%s]: ProcessInput hr=0x%08lx\n", label, (unsigned long)hr);
        goto cleanup;
    }

    out_data.dwStreamID = 0;
    out_data.pSample = out_sample;
    if (FAILED(hr = IMFTransform_ProcessOutput(mft, 0, 1, &out_data, &status)))
    {
        fprintf(stderr, "FAIL [%s]: ProcessOutput hr=0x%08lx\n", label, (unsigned long)hr);
        goto cleanup;
    }

    if (FAILED(hr = IMFMediaBuffer_Lock(out_buf, &ptr, NULL, &out_len)))
    {
        fprintf(stderr, "FAIL [%s]: lock output buffer hr=0x%08lx\n", label, (unsigned long)hr);
        goto cleanup;
    }

    if (out_len != out_bytes)
    {
        fprintf(stderr, "FAIL [%s]: expected %u bytes, got %lu\n", label, out_bytes, (unsigned long)out_len);
        IMFMediaBuffer_Unlock(out_buf);
        goto cleanup;
    }

    rc = check_rgb32_two_tone(label, ptr, out_w, out_h);
    IMFMediaBuffer_Unlock(out_buf);

    if (rc == 0)
        printf("PASS [%s]: %ux%u NV12 -> %ux%u RGB32 (%lu bytes)\n",
               label, in_w, in_h, out_w, out_h, (unsigned long)out_len);

cleanup:
    if (out_buf) IMFMediaBuffer_Release(out_buf);
    if (out_sample) IMFSample_Release(out_sample);
    if (in_buf) IMFMediaBuffer_Release(in_buf);
    if (in_sample) IMFSample_Release(in_sample);
    if (out_type) IMFMediaType_Release(out_type);
    if (in_type) IMFMediaType_Release(in_type);
    if (mft) IMFTransform_Release(mft);
    return rc;
}

static int test_resampler(void)
{
    const char *label = "resampledmo";
    IMFTransform *mft = NULL;
    IMFMediaType *in_type = NULL, *out_type = NULL;
    IMFSample *in_sample = NULL, *out_sample = NULL;
    IMFMediaBuffer *in_buf = NULL, *out_buf = NULL;
    MFT_OUTPUT_DATA_BUFFER out_data = {0};
    DWORD status = 0, out_len = 0;
    BYTE *ptr = NULL;
    HRESULT hr;
    int rc = 1;

    const UINT32 in_rate = 44100, out_rate = 48000, channels = 2;
    const UINT32 in_frames = 4410; /* 100 ms */
    const UINT32 in_bytes = in_frames * channels * 2;
    const UINT32 out_cap = 6000 * channels * 4;
    UINT32 total_out_frames = 0;
    double sum_sq = 0.0;
    UINT32 i;

    hr = CoCreateInstance(&CLSID_CResamplerMediaObject, NULL, CLSCTX_INPROC_SERVER,
                          &IID_IMFTransform, (void **)&mft);
    if (FAILED(hr))
    {
        fprintf(stderr, "FAIL [%s]: CoCreateInstance hr=0x%08lx\n", label, (unsigned long)hr);
        goto cleanup;
    }

    if (FAILED(hr = MFCreateMediaType(&in_type)) ||
        FAILED(hr = IMFMediaType_SetGUID(in_type, &MF_MT_MAJOR_TYPE, &MFMediaType_Audio)) ||
        FAILED(hr = IMFMediaType_SetGUID(in_type, &MF_MT_SUBTYPE, &MFAudioFormat_PCM)) ||
        FAILED(hr = IMFMediaType_SetUINT32(in_type, &MF_MT_AUDIO_NUM_CHANNELS, channels)) ||
        FAILED(hr = IMFMediaType_SetUINT32(in_type, &MF_MT_AUDIO_SAMPLES_PER_SECOND, in_rate)) ||
        FAILED(hr = IMFMediaType_SetUINT32(in_type, &MF_MT_AUDIO_BITS_PER_SAMPLE, 16)) ||
        FAILED(hr = IMFMediaType_SetUINT32(in_type, &MF_MT_AUDIO_BLOCK_ALIGNMENT, channels * 2)) ||
        FAILED(hr = IMFMediaType_SetUINT32(in_type, &MF_MT_AUDIO_AVG_BYTES_PER_SECOND, in_rate * channels * 2)))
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
        FAILED(hr = IMFMediaType_SetUINT32(out_type, &MF_MT_AUDIO_NUM_CHANNELS, channels)) ||
        FAILED(hr = IMFMediaType_SetUINT32(out_type, &MF_MT_AUDIO_SAMPLES_PER_SECOND, out_rate)) ||
        FAILED(hr = IMFMediaType_SetUINT32(out_type, &MF_MT_AUDIO_BITS_PER_SAMPLE, 32)) ||
        FAILED(hr = IMFMediaType_SetUINT32(out_type, &MF_MT_AUDIO_BLOCK_ALIGNMENT, channels * 4)) ||
        FAILED(hr = IMFMediaType_SetUINT32(out_type, &MF_MT_AUDIO_AVG_BYTES_PER_SECOND, out_rate * channels * 4)))
    {
        fprintf(stderr, "FAIL [%s]: build output type hr=0x%08lx\n", label, (unsigned long)hr);
        goto cleanup;
    }

    if (FAILED(hr = IMFTransform_SetOutputType(mft, 0, out_type, 0)))
    {
        fprintf(stderr, "FAIL [%s]: SetOutputType hr=0x%08lx\n", label, (unsigned long)hr);
        goto cleanup;
    }

    if (FAILED(hr = MFCreateSample(&in_sample)) ||
        FAILED(hr = MFCreateMemoryBuffer(in_bytes, &in_buf)) ||
        FAILED(hr = IMFMediaBuffer_Lock(in_buf, &ptr, NULL, NULL)))
    {
        fprintf(stderr, "FAIL [%s]: alloc input sample hr=0x%08lx\n", label, (unsigned long)hr);
        goto cleanup;
    }
    {
        int16_t *pcm = (int16_t *)ptr;
        for (i = 0; i < in_frames; ++i)
        {
            double s = 0.5 * sin(2.0 * M_PI * 1000.0 * (double)i / (double)in_rate);
            int16_t v = (int16_t)(s * 32767.0);
            pcm[i * 2 + 0] = v;
            pcm[i * 2 + 1] = v;
        }
    }
    IMFMediaBuffer_Unlock(in_buf);
    IMFMediaBuffer_SetCurrentLength(in_buf, in_bytes);
    IMFSample_AddBuffer(in_sample, in_buf);

    if (FAILED(hr = MFCreateSample(&out_sample)) ||
        FAILED(hr = MFCreateMemoryBuffer(out_cap, &out_buf)))
    {
        fprintf(stderr, "FAIL [%s]: alloc output sample hr=0x%08lx\n", label, (unsigned long)hr);
        goto cleanup;
    }
    IMFSample_AddBuffer(out_sample, out_buf);

    if (FAILED(hr = IMFTransform_ProcessInput(mft, 0, in_sample, 0)))
    {
        fprintf(stderr, "FAIL [%s]: ProcessInput hr=0x%08lx\n", label, (unsigned long)hr);
        goto cleanup;
    }
    IMFTransform_ProcessMessage(mft, MFT_MESSAGE_COMMAND_DRAIN, 0);

    for (;;)
    {
        out_data.dwStreamID = 0;
        out_data.pSample = out_sample;
        out_data.dwStatus = 0;
        hr = IMFTransform_ProcessOutput(mft, 0, 1, &out_data, &status);
        if (hr == MF_E_TRANSFORM_NEED_MORE_INPUT)
            break;
        if (FAILED(hr))
        {
            fprintf(stderr, "FAIL [%s]: ProcessOutput hr=0x%08lx\n", label, (unsigned long)hr);
            goto cleanup;
        }
        if (FAILED(hr = IMFMediaBuffer_Lock(out_buf, &ptr, NULL, &out_len)))
            goto cleanup;
        {
            const float *flt = (const float *)ptr;
            UINT32 samples = out_len / sizeof(float);
            for (i = 0; i < samples; ++i)
            {
                if (!isfinite(flt[i]) || fabsf(flt[i]) > 1.1f)
                {
                    fprintf(stderr, "FAIL [%s]: invalid float sample %f at %u\n", label, flt[i], i);
                    IMFMediaBuffer_Unlock(out_buf);
                    goto cleanup;
                }
                sum_sq += (double)flt[i] * (double)flt[i];
            }
            total_out_frames += out_len / (channels * sizeof(float));
        }
        IMFMediaBuffer_Unlock(out_buf);
    }

    {
        double rms = total_out_frames ? sqrt(sum_sq / (double)(total_out_frames * channels)) : 0.0;
        printf("[%s] output_frames=%u (expected ~4800), rms=%.4f (expected ~0.3536)\n",
               label, total_out_frames, rms);
        if (total_out_frames < 4700 || total_out_frames > 4900)
        {
            fprintf(stderr, "FAIL [%s]: unexpected frame count %u\n", label, total_out_frames);
            goto cleanup;
        }
        if (rms < 0.25 || rms > 0.45)
        {
            fprintf(stderr, "FAIL [%s]: unexpected RMS energy %.4f\n", label, rms);
            goto cleanup;
        }
        printf("PASS [%s]: 44100Hz S16 stereo -> 48000Hz F32 stereo (%u frames, RMS=%.4f)\n",
               label, total_out_frames, rms);
        rc = 0;
    }

cleanup:
    if (out_buf) IMFMediaBuffer_Release(out_buf);
    if (out_sample) IMFSample_Release(out_sample);
    if (in_buf) IMFMediaBuffer_Release(in_buf);
    if (in_sample) IMFSample_Release(in_sample);
    if (out_type) IMFMediaType_Release(out_type);
    if (in_type) IMFMediaType_Release(in_type);
    if (mft) IMFTransform_Release(mft);
    return rc;
}

int main(void)
{
    int failures = 0;
    HRESULT hr;

    if (FAILED(hr = CoInitializeEx(NULL, COINIT_MULTITHREADED)))
    {
        fprintf(stderr, "CoInitializeEx failed: 0x%08lx\n", (unsigned long)hr);
        return 1;
    }
    if (FAILED(hr = MFStartup(MF_VERSION, MFSTARTUP_FULL)))
    {
        fprintf(stderr, "MFStartup failed: 0x%08lx\n", (unsigned long)hr);
        CoUninitialize();
        return 1;
    }

    failures += test_video_mft("colorcnv", &CLSID_CColorConvertDMO, 64, 64, 64, 64);
    failures += test_resampler();
    failures += test_video_mft("msvproc", &CLSID_VideoProcessorMFT, 64, 64, 128, 128);

    MFShutdown();
    CoUninitialize();

    if (failures)
    {
        fprintf(stderr, "FAILED: %d test(s) failed\n", failures);
        return 1;
    }
    printf("ALL 3 MFT TESTS PASSED\n");
    return 0;
}
