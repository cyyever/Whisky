/*
 * Regression test for FFmpeg-backed video decoder MFTs/DMOs (msmpeg2vdec, wmvdecod).
 *
 * Verifies:
 *   1. CLSID_MSH264DecoderMFT (msmpeg2vdec.dll):
 *      - Decodes vendor/proton-wine/dlls/mf/tests/h264data.bin -> MFVideoFormat_NV12
 *      - Handles MF_E_TRANSFORM_STREAM_CHANGE (1920x1080 -> 96x96 aligned from 82x84)
 *      - Verifies non-zero decoded Y and UV planes
 *   2. CLSID_WMVDecoderMFT (wmvdecod.dll) via IMFTransform:
 *      - Decodes vendor/proton-wine/dlls/mf/tests/wmvencdata.bin (WMV1 96x96) -> MFVideoFormat_NV12
 *      - Verifies non-zero decoded Y and UV planes
 *   3. CLSID_WMVDecoderMFT (wmvdecod.dll) via IMediaObject (DMO):
 *      - QI IMediaObject + IPropertyBag + IPropertyStore
 *      - Decodes wmvencdata.bin (WMV1 96x96) -> MEDIASUBTYPE_RGB32
 *      - Verifies non-zero decoded RGB32 pixels
 *
 * Build:
 *   vendor/llvm-mingw23/bin/x86_64-w64-mingw32-clang -Wall -Wextra -O2 \
 *       scripts/mft-ffmpeg-video-decoder-test.c -o /tmp/mft-ffmpeg-video-decoder-test.exe \
 *       -lole32 -lmfplat -lmfuuid -lmsdmo -lwmcodecdspuuid -lstrmiids -ldmoguids -lm
 */

#define COBJMACROS
#include <windows.h>
#include <dmo.h>
#include <dmort.h>
#include <dshow.h>
#include <mfapi.h>
#include <mferror.h>
#include <mfidl.h>
#include <mfobjects.h>
#include <mftransform.h>
#include <oaidl.h>
#include <propsys.h>
#include <uuids.h>
#include <wmcodecdsp.h>

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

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

static IMFSample *create_mf_sample(const BYTE *data, DWORD len, LONGLONG pts, LONGLONG dur)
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
    if (dur > 0)
        IMFSample_SetSampleDuration(sample, dur);
    return sample;
}

static BOOL check_nv12_nonzero(const BYTE *buf, DWORD len, UINT32 width, UINT32 height)
{
    DWORD y_size = width * height;
    DWORD uv_size = width * (height / 2);
    DWORD i;
    uint64_t y_sum = 0, uv_sum = 0;
    BYTE y_min = 255, y_max = 0;

    if (len < y_size + uv_size)
        return FALSE;

    for (i = 0; i < y_size; ++i)
    {
        y_sum += buf[i];
        if (buf[i] < y_min) y_min = buf[i];
        if (buf[i] > y_max) y_max = buf[i];
    }
    for (i = 0; i < uv_size; ++i)
        uv_sum += buf[y_size + i];

    return y_sum > 0 && uv_sum > 0 && y_max > y_min;
}

static BOOL check_rgb32_nonzero(const BYTE *buf, DWORD len, UINT32 width, UINT32 height)
{
    DWORD expected = width * height * 4;
    DWORD i, nonzero = 0;

    if (len < expected)
        return FALSE;

    for (i = 0; i < expected; i += 4)
    {
        if (buf[i] || buf[i + 1] || buf[i + 2])
            nonzero++;
    }
    return nonzero > (width * height) / 16;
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

static inline struct test_media_buffer *buf_from_iface(IMediaBuffer *iface)
{
    return (struct test_media_buffer *)iface;
}

static HRESULT WINAPI tbuf_QueryInterface(IMediaBuffer *iface, REFIID riid, void **out)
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

static ULONG WINAPI tbuf_AddRef(IMediaBuffer *iface)
{
    return (ULONG)InterlockedIncrement(&buf_from_iface(iface)->refcount);
}

static ULONG WINAPI tbuf_Release(IMediaBuffer *iface)
{
    struct test_media_buffer *b = buf_from_iface(iface);
    ULONG r = (ULONG)InterlockedDecrement(&b->refcount);
    if (!r)
    {
        free(b->data);
        free(b);
    }
    return r;
}

static HRESULT WINAPI tbuf_SetLength(IMediaBuffer *iface, DWORD len)
{
    struct test_media_buffer *b = buf_from_iface(iface);
    if (len > b->cap) return E_INVALIDARG;
    b->len = len;
    return S_OK;
}

static HRESULT WINAPI tbuf_GetMaxLength(IMediaBuffer *iface, DWORD *max_len)
{
    *max_len = buf_from_iface(iface)->cap;
    return S_OK;
}

static HRESULT WINAPI tbuf_GetBufferAndLength(IMediaBuffer *iface, BYTE **buf, DWORD *len)
{
    struct test_media_buffer *b = buf_from_iface(iface);
    if (buf) *buf = b->data;
    if (len) *len = b->len;
    return S_OK;
}

static IMediaBufferVtbl tbuf_vtbl =
{
    tbuf_QueryInterface,
    tbuf_AddRef,
    tbuf_Release,
    tbuf_SetLength,
    tbuf_GetMaxLength,
    tbuf_GetBufferAndLength,
};

static IMediaBuffer *create_test_dmo_buffer(const BYTE *data, DWORD len, DWORD cap)
{
    struct test_media_buffer *b = calloc(1, sizeof(*b));
    if (!b) return NULL;
    b->IMediaBuffer_iface.lpVtbl = &tbuf_vtbl;
    b->refcount = 1;
    b->cap = cap < len ? len : cap;
    b->len = len;
    b->data = calloc(1, b->cap ? b->cap : 1);
    if (!b->data)
    {
        free(b);
        return NULL;
    }
    if (data && len)
        memcpy(b->data, data, len);
    return &b->IMediaBuffer_iface;
}

static int test_h264_mft(const char *path)
{
    IMFTransform *mft = NULL;
    IMFAttributes *attrs = NULL;
    IMFMediaType *in_type = NULL, *out_type = NULL;
    BYTE *file_data = NULL;
    DWORD file_len = 0, offset = 0;
    UINT32 out_w = 1920, out_h = 1080;
    int decoded_frames = 0, valid_frames = 0, stream_changes = 0;
    HRESULT hr;

    printf("=== Test 1: CLSID_MSH264DecoderMFT (H.264 -> NV12) ===\n");

    if (!(file_data = read_file_all(path, &file_len)))
        return 1;

    hr = CoCreateInstance(&CLSID_MSH264DecoderMFT, NULL, CLSCTX_INPROC_SERVER,
                          &IID_IMFTransform, (void **)&mft);
    if (FAILED(hr))
    {
        fprintf(stderr, "FAIL: CoCreateInstance(CLSID_MSH264DecoderMFT) hr=%#lx\n", hr);
        free(file_data);
        return 1;
    }

    if (SUCCEEDED(IMFTransform_GetAttributes(mft, &attrs)))
    {
        IMFAttributes_SetUINT32(attrs, &MF_LOW_LATENCY, 1);
        IMFAttributes_Release(attrs);
    }

    hr = MFCreateMediaType(&in_type);
    if (SUCCEEDED(hr)) hr = IMFMediaType_SetGUID(in_type, &MF_MT_MAJOR_TYPE, &MFMediaType_Video);
    if (SUCCEEDED(hr)) hr = IMFMediaType_SetGUID(in_type, &MF_MT_SUBTYPE, &MFVideoFormat_H264);
    if (SUCCEEDED(hr)) hr = IMFMediaType_SetUINT64(in_type, &MF_MT_FRAME_SIZE, ((UINT64)out_w << 32) | out_h);
    if (SUCCEEDED(hr)) hr = IMFTransform_SetInputType(mft, 0, in_type, 0);
    if (FAILED(hr))
    {
        fprintf(stderr, "FAIL: H264 SetInputType hr=%#lx\n", hr);
        goto fail;
    }

    hr = IMFTransform_GetOutputAvailableType(mft, 0, 0, &out_type);
    if (FAILED(hr))
    {
        fprintf(stderr, "FAIL: H264 GetOutputAvailableType hr=%#lx\n", hr);
        goto fail;
    }
    hr = IMFTransform_SetOutputType(mft, 0, out_type, 0);
    IMFMediaType_Release(out_type);
    out_type = NULL;
    if (FAILED(hr))
    {
        fprintf(stderr, "FAIL: H264 SetOutputType hr=%#lx\n", hr);
        goto fail;
    }

    IMFTransform_ProcessMessage(mft, MFT_MESSAGE_NOTIFY_START_OF_STREAM, 0);

    while (offset + 4 <= file_len)
    {
        DWORD start = offset;
        DWORD end;
        IMFSample *in_sample;

        if (!(file_data[offset] == 0 && file_data[offset + 1] == 0 &&
              file_data[offset + 2] == 0 && file_data[offset + 3] == 1))
        {
            offset++;
            continue;
        }
        end = offset + 4;
        while (end + 4 <= file_len)
        {
            if (file_data[end] == 0 && file_data[end + 1] == 0 &&
                file_data[end + 2] == 0 && file_data[end + 3] == 1)
                break;
            end++;
        }
        if (end + 4 > file_len)
            end = file_len;
        offset = end;

        in_sample = create_mf_sample(file_data + start, end - start, decoded_frames * 333667LL, 333667LL);
        if (!in_sample) goto fail;

        hr = IMFTransform_ProcessInput(mft, 0, in_sample, 0);
        IMFSample_Release(in_sample);
        if (FAILED(hr))
        {
            fprintf(stderr, "FAIL: H264 ProcessInput hr=%#lx\n", hr);
            goto fail;
        }

        for (;;)
        {
            DWORD out_buf_size = out_w * out_h * 3 / 2;
            IMFSample *out_sample = create_mf_sample(NULL, out_buf_size, -1, 0);
            MFT_OUTPUT_DATA_BUFFER odb = {0};
            DWORD status = 0;

            odb.pSample = out_sample;
            hr = IMFTransform_ProcessOutput(mft, 0, 1, &odb, &status);
            if (hr == MF_E_TRANSFORM_NEED_MORE_INPUT)
            {
                IMFSample_Release(out_sample);
                break;
            }
            if (hr == MF_E_TRANSFORM_STREAM_CHANGE)
            {
                UINT64 new_size = 0;
                IMFMediaType *new_type = NULL;

                IMFSample_Release(out_sample);
                stream_changes++;

                hr = IMFTransform_GetOutputAvailableType(mft, 0, 0, &new_type);
                if (FAILED(hr))
                {
                    fprintf(stderr, "FAIL: H264 GetOutputAvailableType after STREAM_CHANGE hr=%#lx\n", hr);
                    goto fail;
                }
                IMFMediaType_GetUINT64(new_type, &MF_MT_FRAME_SIZE, &new_size);
                out_w = (UINT32)(new_size >> 32);
                out_h = (UINT32)new_size;
                printf("  H264 stream change -> %ux%u\n", out_w, out_h);

                hr = IMFTransform_SetOutputType(mft, 0, new_type, 0);
                IMFMediaType_Release(new_type);
                if (FAILED(hr))
                {
                    fprintf(stderr, "FAIL: H264 SetOutputType after STREAM_CHANGE hr=%#lx\n", hr);
                    goto fail;
                }
                continue;
            }
            if (FAILED(hr))
            {
                fprintf(stderr, "FAIL: H264 ProcessOutput hr=%#lx\n", hr);
                IMFSample_Release(out_sample);
                goto fail;
            }

            {
                IMFMediaBuffer *buf = NULL;
                BYTE *ptr = NULL;
                DWORD cur_len = 0;
                IMFSample_GetBufferByIndex(out_sample, 0, &buf);
                IMFMediaBuffer_Lock(buf, &ptr, NULL, &cur_len);
                decoded_frames++;
                if (check_nv12_nonzero(ptr, cur_len, out_w, out_h))
                    valid_frames++;
                IMFMediaBuffer_Unlock(buf);
                IMFMediaBuffer_Release(buf);
            }
            IMFSample_Release(out_sample);
        }
    }

    IMFTransform_ProcessMessage(mft, MFT_MESSAGE_COMMAND_DRAIN, 0);
    for (;;)
    {
        DWORD out_buf_size = out_w * out_h * 3 / 2;
        IMFSample *out_sample = create_mf_sample(NULL, out_buf_size, -1, 0);
        MFT_OUTPUT_DATA_BUFFER odb = {0};
        DWORD status = 0;

        odb.pSample = out_sample;
        hr = IMFTransform_ProcessOutput(mft, 0, 1, &odb, &status);
        if (hr == MF_E_TRANSFORM_NEED_MORE_INPUT)
        {
            IMFSample_Release(out_sample);
            break;
        }
        if (FAILED(hr))
        {
            IMFSample_Release(out_sample);
            break;
        }
        {
            IMFMediaBuffer *buf = NULL;
            BYTE *ptr = NULL;
            DWORD cur_len = 0;
            IMFSample_GetBufferByIndex(out_sample, 0, &buf);
            IMFMediaBuffer_Lock(buf, &ptr, NULL, &cur_len);
            decoded_frames++;
            if (check_nv12_nonzero(ptr, cur_len, out_w, out_h))
                valid_frames++;
            IMFMediaBuffer_Unlock(buf);
            IMFMediaBuffer_Release(buf);
        }
        IMFSample_Release(out_sample);
    }

    printf("  H264 decoded_frames=%d valid_frames=%d stream_changes=%d final_size=%ux%u\n",
           decoded_frames, valid_frames, stream_changes, out_w, out_h);

    IMFMediaType_Release(in_type);
    IMFTransform_Release(mft);
    free(file_data);

    if (decoded_frames < 1 || valid_frames < 1 || out_w != 96 || out_h != 96)
    {
        fprintf(stderr, "FAIL: H264 validation failed\n");
        return 1;
    }
    printf("PASS: H264 MFT\n");
    return 0;

fail:
    if (in_type) IMFMediaType_Release(in_type);
    if (out_type) IMFMediaType_Release(out_type);
    if (mft) IMFTransform_Release(mft);
    free(file_data);
    return 1;
}

static int test_wmv_mft(const char *path)
{
    IMFTransform *mft = NULL;
    IMFMediaType *in_type = NULL, *out_type = NULL;
    BYTE *file_data = NULL;
    DWORD file_len = 0, offset = 0;
    const UINT32 w = 96, h = 96;
    int decoded_frames = 0, valid_frames = 0;
    HRESULT hr;

    printf("=== Test 2: CLSID_WMVDecoderMFT via IMFTransform (WMV1 -> NV12) ===\n");

    if (!(file_data = read_file_all(path, &file_len)))
        return 1;

    hr = CoCreateInstance(&CLSID_WMVDecoderMFT, NULL, CLSCTX_INPROC_SERVER,
                          &IID_IMFTransform, (void **)&mft);
    if (FAILED(hr))
    {
        fprintf(stderr, "FAIL: CoCreateInstance(CLSID_WMVDecoderMFT) hr=%#lx\n", hr);
        free(file_data);
        return 1;
    }

    hr = MFCreateMediaType(&in_type);
    if (SUCCEEDED(hr)) hr = IMFMediaType_SetGUID(in_type, &MF_MT_MAJOR_TYPE, &MFMediaType_Video);
    if (SUCCEEDED(hr)) hr = IMFMediaType_SetGUID(in_type, &MF_MT_SUBTYPE, &MFVideoFormat_WMV1);
    if (SUCCEEDED(hr)) hr = IMFMediaType_SetUINT64(in_type, &MF_MT_FRAME_SIZE, ((UINT64)w << 32) | h);
    if (SUCCEEDED(hr)) hr = IMFTransform_SetInputType(mft, 0, in_type, 0);
    if (FAILED(hr))
    {
        fprintf(stderr, "FAIL: WMV MFT SetInputType hr=%#lx\n", hr);
        goto fail;
    }

    hr = MFCreateMediaType(&out_type);
    if (SUCCEEDED(hr)) hr = IMFMediaType_SetGUID(out_type, &MF_MT_MAJOR_TYPE, &MFMediaType_Video);
    if (SUCCEEDED(hr)) hr = IMFMediaType_SetGUID(out_type, &MF_MT_SUBTYPE, &MFVideoFormat_NV12);
    if (SUCCEEDED(hr)) hr = IMFMediaType_SetUINT64(out_type, &MF_MT_FRAME_SIZE, ((UINT64)w << 32) | h);
    if (SUCCEEDED(hr)) hr = IMFTransform_SetOutputType(mft, 0, out_type, 0);
    if (FAILED(hr))
    {
        fprintf(stderr, "FAIL: WMV MFT SetOutputType hr=%#lx\n", hr);
        goto fail;
    }

    while (offset + sizeof(DWORD) <= file_len)
    {
        DWORD pkt_len = *(const DWORD *)(file_data + offset);
        IMFSample *in_sample;

        offset += sizeof(DWORD);
        if (offset + pkt_len > file_len) break;

        in_sample = create_mf_sample(file_data + offset, pkt_len, decoded_frames * 333333LL, 333333LL);
        offset += pkt_len;
        if (!in_sample) goto fail;

        hr = IMFTransform_ProcessInput(mft, 0, in_sample, 0);
        IMFSample_Release(in_sample);
        if (FAILED(hr))
        {
            fprintf(stderr, "FAIL: WMV MFT ProcessInput hr=%#lx\n", hr);
            goto fail;
        }

        for (;;)
        {
            IMFSample *out_sample = create_mf_sample(NULL, w * h * 3 / 2, -1, 0);
            MFT_OUTPUT_DATA_BUFFER odb = {0};
            DWORD status = 0;

            odb.pSample = out_sample;
            hr = IMFTransform_ProcessOutput(mft, 0, 1, &odb, &status);
            if (hr == MF_E_TRANSFORM_NEED_MORE_INPUT)
            {
                IMFSample_Release(out_sample);
                break;
            }
            if (FAILED(hr))
            {
                fprintf(stderr, "FAIL: WMV MFT ProcessOutput hr=%#lx\n", hr);
                IMFSample_Release(out_sample);
                goto fail;
            }

            {
                IMFMediaBuffer *buf = NULL;
                BYTE *ptr = NULL;
                DWORD cur_len = 0;
                IMFSample_GetBufferByIndex(out_sample, 0, &buf);
                IMFMediaBuffer_Lock(buf, &ptr, NULL, &cur_len);
                decoded_frames++;
                if (check_nv12_nonzero(ptr, cur_len, w, h))
                    valid_frames++;
                IMFMediaBuffer_Unlock(buf);
                IMFMediaBuffer_Release(buf);
            }
            IMFSample_Release(out_sample);
        }
    }

    printf("  WMV MFT decoded_frames=%d valid_frames=%d\n", decoded_frames, valid_frames);

    IMFMediaType_Release(in_type);
    IMFMediaType_Release(out_type);
    IMFTransform_Release(mft);
    free(file_data);

    if (decoded_frames < 1 || valid_frames < 1)
    {
        fprintf(stderr, "FAIL: WMV MFT validation failed\n");
        return 1;
    }
    printf("PASS: WMV MFT (NV12)\n");
    return 0;

fail:
    if (in_type) IMFMediaType_Release(in_type);
    if (out_type) IMFMediaType_Release(out_type);
    if (mft) IMFTransform_Release(mft);
    free(file_data);
    return 1;
}

static int test_wmv_dmo(const char *path)
{
    IMediaObject *dmo = NULL;
    IPropertyBag *pbag = NULL;
    IPropertyStore *pstore = NULL;
    DMO_MEDIA_TYPE in_mt = {0}, out_mt = {0};
    VIDEOINFOHEADER in_vih = {0}, out_vih = {0};
    BYTE *file_data = NULL;
    DWORD file_len = 0, offset = 0;
    const UINT32 w = 96, h = 96;
    int decoded_frames = 0, valid_frames = 0;
    HRESULT hr;

    printf("=== Test 3: CLSID_WMVDecoderMFT via IMediaObject (WMV1 -> RGB32) ===\n");

    if (!(file_data = read_file_all(path, &file_len)))
        return 1;

    hr = CoCreateInstance(&CLSID_WMVDecoderMFT, NULL, CLSCTX_INPROC_SERVER,
                          &IID_IMediaObject, (void **)&dmo);
    if (FAILED(hr))
    {
        fprintf(stderr, "FAIL: CoCreateInstance(IID_IMediaObject) hr=%#lx\n", hr);
        free(file_data);
        return 1;
    }

    if (FAILED(IMediaObject_QueryInterface(dmo, &IID_IPropertyBag, (void **)&pbag)))
    {
        fprintf(stderr, "FAIL: QI IPropertyBag failed\n");
        goto fail;
    }
    IPropertyBag_Release(pbag);

    static const GUID test_IID_IPropertyStore =
        {0x886d8eeb, 0x8cf2, 0x4446, {0x8d, 0x02, 0xcd, 0xba, 0x1d, 0xbd, 0xcf, 0x99}};

    if (FAILED(IMediaObject_QueryInterface(dmo, &test_IID_IPropertyStore, (void **)&pstore)))
    {
        fprintf(stderr, "FAIL: QI IPropertyStore failed\n");
        goto fail;
    }
    IPropertyStore_Release(pstore);

    in_vih.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
    in_vih.bmiHeader.biWidth = (LONG)w;
    in_vih.bmiHeader.biHeight = (LONG)h;
    in_vih.bmiHeader.biPlanes = 1;
    in_vih.bmiHeader.biBitCount = 24;
    in_vih.bmiHeader.biCompression = MAKEFOURCC('W','M','V','1');
    in_mt.majortype = MEDIATYPE_Video;
    in_mt.subtype = MFVideoFormat_WMV1;
    in_mt.formattype = FORMAT_VideoInfo;
    in_mt.cbFormat = sizeof(in_vih);
    in_mt.pbFormat = (BYTE *)&in_vih;

    hr = IMediaObject_SetInputType(dmo, 0, &in_mt, 0);
    if (FAILED(hr))
    {
        fprintf(stderr, "FAIL: WMV DMO SetInputType hr=%#lx\n", hr);
        goto fail;
    }

    out_vih.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
    out_vih.bmiHeader.biWidth = (LONG)w;
    out_vih.bmiHeader.biHeight = (LONG)h;
    out_vih.bmiHeader.biPlanes = 1;
    out_vih.bmiHeader.biBitCount = 32;
    out_vih.bmiHeader.biCompression = BI_RGB;
    out_vih.bmiHeader.biSizeImage = w * h * 4;
    out_mt.majortype = MEDIATYPE_Video;
    out_mt.subtype = MEDIASUBTYPE_RGB32;
    out_mt.bFixedSizeSamples = TRUE;
    out_mt.lSampleSize = w * h * 4;
    out_mt.formattype = FORMAT_VideoInfo;
    out_mt.cbFormat = sizeof(out_vih);
    out_mt.pbFormat = (BYTE *)&out_vih;

    hr = IMediaObject_SetOutputType(dmo, 0, &out_mt, 0);
    if (FAILED(hr))
    {
        fprintf(stderr, "FAIL: WMV DMO SetOutputType hr=%#lx\n", hr);
        goto fail;
    }

    while (offset + sizeof(DWORD) <= file_len)
    {
        DWORD pkt_len = *(const DWORD *)(file_data + offset);
        IMediaBuffer *in_buf;

        offset += sizeof(DWORD);
        if (offset + pkt_len > file_len) break;

        in_buf = create_test_dmo_buffer(file_data + offset, pkt_len, pkt_len);
        offset += pkt_len;
        if (!in_buf) goto fail;

        hr = IMediaObject_ProcessInput(dmo, 0, in_buf, DMO_INPUT_DATA_BUFFERF_TIME,
                                       decoded_frames * 333333LL, 333333LL);
        IMediaBuffer_Release(in_buf);
        if (FAILED(hr))
        {
            fprintf(stderr, "FAIL: WMV DMO ProcessInput hr=%#lx\n", hr);
            goto fail;
        }

        for (;;)
        {
            IMediaBuffer *out_buf = create_test_dmo_buffer(NULL, 0, w * h * 4);
            DMO_OUTPUT_DATA_BUFFER odb = {0};
            DWORD status = 0;

            odb.pBuffer = out_buf;
            hr = IMediaObject_ProcessOutput(dmo, 0, 1, &odb, &status);
            if (hr == S_FALSE)
            {
                IMediaBuffer_Release(out_buf);
                break;
            }
            if (FAILED(hr))
            {
                fprintf(stderr, "FAIL: WMV DMO ProcessOutput hr=%#lx\n", hr);
                IMediaBuffer_Release(out_buf);
                goto fail;
            }

            {
                BYTE *ptr = NULL;
                DWORD cur_len = 0;
                IMediaBuffer_GetBufferAndLength(out_buf, &ptr, &cur_len);
                decoded_frames++;
                if (check_rgb32_nonzero(ptr, cur_len, w, h))
                    valid_frames++;
            }
            IMediaBuffer_Release(out_buf);
        }
    }

    printf("  WMV DMO decoded_frames=%d valid_frames=%d\n", decoded_frames, valid_frames);

    IMediaObject_Release(dmo);
    free(file_data);

    if (decoded_frames < 1 || valid_frames < 1)
    {
        fprintf(stderr, "FAIL: WMV DMO validation failed\n");
        return 1;
    }
    printf("PASS: WMV DMO (RGB32)\n");
    return 0;

fail:
    if (dmo) IMediaObject_Release(dmo);
    free(file_data);
    return 1;
}

int main(int argc, char **argv)
{
    const char *h264_path = argc > 1 ? argv[1] : "vendor/proton-wine/dlls/mf/tests/h264data.bin";
    const char *wmv_path  = argc > 2 ? argv[2] : "vendor/proton-wine/dlls/mf/tests/wmvencdata.bin";
    int rc = 0;

    if (FAILED(CoInitializeEx(NULL, COINIT_MULTITHREADED)))
    {
        fprintf(stderr, "FAIL: CoInitializeEx\n");
        return 1;
    }
    if (FAILED(MFStartup(MF_VERSION, MFSTARTUP_NOSOCKET)))
    {
        fprintf(stderr, "FAIL: MFStartup\n");
        CoUninitialize();
        return 1;
    }

    rc |= test_h264_mft(h264_path);
    rc |= test_wmv_mft(wmv_path);
    rc |= test_wmv_dmo(wmv_path);

    MFShutdown();
    CoUninitialize();

    if (rc == 0)
        printf("\nALL VIDEO DECODER TESTS PASSED!\n");
    else
        fprintf(stderr, "\nSOME VIDEO DECODER TESTS FAILED!\n");
    return rc;
}
