/*
 * DirectShow FFmpeg/winedmo regression test (Stages 4B–4D)
 *
 * Verifies:
 *   1. Instantiation of CLSID_AviSplitter, CLSID_WAVEParser, CLSID_MPEG1Splitter,
 *      CLSID_CMpegAudioCodec, CLSID_CMpegVideoCodec, CLSID_MPEGLayer3Decoder.
 *   2. Decoding an MP3 packet (e.g. vendor/proton-wine/dlls/mf/tests/mp3encdata.bin)
 *      through CLSID_MPEGLayer3Decoder to PCM16 via DirectShow pins.
 *   3. winegstreamer.dll is NEVER loaded (GetModuleHandleA("winegstreamer.dll") == NULL).
 *
 * Compile:
 *   CCACHE_DISABLE=1 vendor/llvm-mingw23/bin/x86_64-w64-mingw32-clang \
 *       -O2 -Wall scripts/dshow-ffmpeg-test.c -o /tmp/dshow-ffmpeg-test.exe \
 *       -lole32 -loleaut32 -lstrmiids -luuid
 */

#define COBJMACROS
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <windows.h>
#include <dshow.h>
#include <mmreg.h>
#include <initguid.h>

DEFINE_GUID(CLSID_WAVEParser, 0xd51bd5a1, 0x7548, 0x11cf, 0xa5, 0x20, 0x00, 0x80, 0xc7, 0x7e, 0xf5, 0x8a);
DEFINE_GUID(CLSID_MPEGLayer3Decoder, 0x38be3000, 0xdbf4, 0x11d0, 0x86, 0x0e, 0x00, 0xa0, 0x24, 0xcf, 0xef, 0x6d);
DEFINE_GUID(MEDIASUBTYPE_MP3, WAVE_FORMAT_MPEGLAYER3, 0x0000, 0x0010, 0x80, 0x00, 0x00, 0xaa, 0x00, 0x38, 0x9b, 0x71);

/* Minimal IMediaSample for pushing input packets */
typedef struct test_sample
{
    IMediaSample IMediaSample_iface;
    LONG ref;
    BYTE *data;
    LONG size;
    LONG actual;
    REFERENCE_TIME start, end;
    BOOL has_time;
    BOOL sync_point;
    BOOL discontinuity;
} test_sample;

static HRESULT WINAPI sample_QI(IMediaSample *iface, REFIID riid, void **out)
{
    if (IsEqualGUID(riid, &IID_IUnknown) || IsEqualGUID(riid, &IID_IMediaSample))
    {
        *out = iface;
        IMediaSample_AddRef(iface);
        return S_OK;
    }
    *out = NULL;
    return E_NOINTERFACE;
}
static ULONG WINAPI sample_AddRef(IMediaSample *iface)
{
    test_sample *s = (test_sample *)iface;
    return InterlockedIncrement(&s->ref);
}
static ULONG WINAPI sample_Release(IMediaSample *iface)
{
    test_sample *s = (test_sample *)iface;
    LONG r = InterlockedDecrement(&s->ref);
    if (!r) { free(s->data); free(s); }
    return r;
}
static HRESULT WINAPI sample_GetPointer(IMediaSample *iface, BYTE **ptr)
{
    *ptr = ((test_sample *)iface)->data;
    return S_OK;
}
static LONG WINAPI sample_GetSize(IMediaSample *iface)
{
    return ((test_sample *)iface)->size;
}
static HRESULT WINAPI sample_GetTime(IMediaSample *iface, REFERENCE_TIME *st, REFERENCE_TIME *en)
{
    test_sample *s = (test_sample *)iface;
    if (!s->has_time) return VFW_E_SAMPLE_TIME_NOT_SET;
    *st = s->start;
    *en = s->end;
    return S_OK;
}
static HRESULT WINAPI sample_SetTime(IMediaSample *iface, REFERENCE_TIME *st, REFERENCE_TIME *en)
{
    test_sample *s = (test_sample *)iface;
    if (!st) { s->has_time = FALSE; return S_OK; }
    s->start = *st;
    s->end = en ? *en : *st;
    s->has_time = TRUE;
    return S_OK;
}
static HRESULT WINAPI sample_IsSyncPoint(IMediaSample *iface)
{
    return ((test_sample *)iface)->sync_point ? S_OK : S_FALSE;
}
static HRESULT WINAPI sample_SetSyncPoint(IMediaSample *iface, BOOL v)
{
    ((test_sample *)iface)->sync_point = v;
    return S_OK;
}
static HRESULT WINAPI sample_IsPreroll(IMediaSample *iface) { return S_FALSE; }
static HRESULT WINAPI sample_SetPreroll(IMediaSample *iface, BOOL v) { return S_OK; }
static LONG WINAPI sample_GetActualDataLength(IMediaSample *iface)
{
    return ((test_sample *)iface)->actual;
}
static HRESULT WINAPI sample_SetActualDataLength(IMediaSample *iface, LONG len)
{
    ((test_sample *)iface)->actual = len;
    return S_OK;
}
static HRESULT WINAPI sample_GetMediaType(IMediaSample *iface, AM_MEDIA_TYPE **mt)
{
    *mt = NULL;
    return S_FALSE;
}
static HRESULT WINAPI sample_SetMediaType(IMediaSample *iface, AM_MEDIA_TYPE *mt) { return S_OK; }
static HRESULT WINAPI sample_IsDiscontinuity(IMediaSample *iface)
{
    return ((test_sample *)iface)->discontinuity ? S_OK : S_FALSE;
}
static HRESULT WINAPI sample_SetDiscontinuity(IMediaSample *iface, BOOL v)
{
    ((test_sample *)iface)->discontinuity = v;
    return S_OK;
}
static HRESULT WINAPI sample_GetMediaTime(IMediaSample *iface, LONGLONG *st, LONGLONG *en)
{
    return VFW_E_MEDIA_TIME_NOT_SET;
}
static HRESULT WINAPI sample_SetMediaTime(IMediaSample *iface, LONGLONG *st, LONGLONG *en) { return S_OK; }

static IMediaSampleVtbl sample_vtbl =
{
    sample_QI, sample_AddRef, sample_Release,
    sample_GetPointer, sample_GetSize, sample_GetTime, sample_SetTime,
    sample_IsSyncPoint, sample_SetSyncPoint, sample_IsPreroll, sample_SetPreroll,
    sample_GetActualDataLength, sample_SetActualDataLength,
    sample_GetMediaType, sample_SetMediaType,
    sample_IsDiscontinuity, sample_SetDiscontinuity,
    sample_GetMediaTime, sample_SetMediaTime
};

/* Minimal capture sink pin (IPin + IMemInputPin) to receive decoded PCM */
typedef struct test_pin
{
    IPin IPin_iface;
    IMemInputPin IMemInputPin_iface;
    LONG ref;
    PIN_DIRECTION dir;
    IPin *peer;
    AM_MEDIA_TYPE mt;
    DWORD total_bytes;
    DWORD sample_count;
    BOOL got_eos;
} test_pin;

static test_pin *pin_from_mem(IMemInputPin *iface)
{
    return CONTAINING_RECORD(iface, test_pin, IMemInputPin_iface);
}
static HRESULT WINAPI pin_QI(IPin *iface, REFIID riid, void **out)
{
    test_pin *p = (test_pin *)iface;
    if (IsEqualGUID(riid, &IID_IUnknown) || IsEqualGUID(riid, &IID_IPin))
        *out = &p->IPin_iface;
    else if (p->dir == PINDIR_INPUT && IsEqualGUID(riid, &IID_IMemInputPin))
        *out = &p->IMemInputPin_iface;
    else { *out = NULL; return E_NOINTERFACE; }
    IUnknown_AddRef((IUnknown *)*out);
    return S_OK;
}
static ULONG WINAPI pin_AddRef(IPin *iface) { return InterlockedIncrement(&((test_pin *)iface)->ref); }
static ULONG WINAPI pin_Release(IPin *iface)
{
    test_pin *p = (test_pin *)iface;
    LONG r = InterlockedDecrement(&p->ref);
    if (!r) free(p);
    return r;
}
static HRESULT WINAPI pin_Connect(IPin *iface, IPin *recv, const AM_MEDIA_TYPE *mt)
{
    test_pin *p = (test_pin *)iface;
    HRESULT hr = IPin_ReceiveConnection(recv, iface, mt);
    if (SUCCEEDED(hr)) { p->peer = recv; IPin_AddRef(recv); }
    return hr;
}
static HRESULT WINAPI pin_ReceiveConnection(IPin *iface, IPin *conn, const AM_MEDIA_TYPE *mt)
{
    test_pin *p = (test_pin *)iface;
    p->peer = conn;
    IPin_AddRef(conn);
    p->mt = *mt;
    p->mt.pbFormat = NULL;
    p->mt.cbFormat = 0;
    return S_OK;
}
static HRESULT WINAPI pin_Disconnect(IPin *iface)
{
    test_pin *p = (test_pin *)iface;
    if (p->peer) { IPin_Release(p->peer); p->peer = NULL; }
    return S_OK;
}
static HRESULT WINAPI pin_ConnectedTo(IPin *iface, IPin **out)
{
    test_pin *p = (test_pin *)iface;
    *out = p->peer;
    if (p->peer) { IPin_AddRef(p->peer); return S_OK; }
    return VFW_E_NOT_CONNECTED;
}
static HRESULT WINAPI pin_ConnectionMediaType(IPin *iface, AM_MEDIA_TYPE *mt)
{
    memset(mt, 0, sizeof(*mt));
    return S_OK;
}
static HRESULT WINAPI pin_QueryPinInfo(IPin *iface, PIN_INFO *info)
{
    test_pin *p = (test_pin *)iface;
    memset(info, 0, sizeof(*info));
    info->dir = p->dir;
    wcscpy(info->achName, p->dir == PINDIR_OUTPUT ? L"Src" : L"Sink");
    return S_OK;
}
static HRESULT WINAPI pin_QueryDirection(IPin *iface, PIN_DIRECTION *dir)
{
    *dir = ((test_pin *)iface)->dir;
    return S_OK;
}
static HRESULT WINAPI pin_QueryId(IPin *iface, LPWSTR *id)
{
    *id = CoTaskMemAlloc(16);
    wcscpy(*id, L"Test");
    return S_OK;
}
static HRESULT WINAPI pin_QueryAccept(IPin *iface, const AM_MEDIA_TYPE *mt) { return S_OK; }
static HRESULT WINAPI pin_EnumMediaTypes(IPin *iface, IEnumMediaTypes **e) { *e = NULL; return E_NOTIMPL; }
static HRESULT WINAPI pin_QueryInternalConnections(IPin *iface, IPin **p, ULONG *n) { return E_NOTIMPL; }
static HRESULT WINAPI pin_EndOfStream(IPin *iface)
{
    ((test_pin *)iface)->got_eos = TRUE;
    return S_OK;
}
static HRESULT WINAPI pin_BeginFlush(IPin *iface) { return S_OK; }
static HRESULT WINAPI pin_EndFlush(IPin *iface) { return S_OK; }
static HRESULT WINAPI pin_NewSegment(IPin *iface, REFERENCE_TIME s, REFERENCE_TIME e, double r) { return S_OK; }

static IPinVtbl pin_vtbl =
{
    pin_QI, pin_AddRef, pin_Release,
    pin_Connect, pin_ReceiveConnection, pin_Disconnect, pin_ConnectedTo,
    pin_ConnectionMediaType, pin_QueryPinInfo, pin_QueryDirection, pin_QueryId,
    pin_QueryAccept, pin_EnumMediaTypes, pin_QueryInternalConnections,
    pin_EndOfStream, pin_BeginFlush, pin_EndFlush, pin_NewSegment
};

static HRESULT WINAPI mem_QI(IMemInputPin *iface, REFIID riid, void **out)
{
    return IPin_QueryInterface(&pin_from_mem(iface)->IPin_iface, riid, out);
}
static ULONG WINAPI mem_AddRef(IMemInputPin *iface) { return IPin_AddRef(&pin_from_mem(iface)->IPin_iface); }
static ULONG WINAPI mem_Release(IMemInputPin *iface) { return IPin_Release(&pin_from_mem(iface)->IPin_iface); }
static HRESULT WINAPI mem_GetAllocator(IMemInputPin *iface, IMemAllocator **a) { *a = NULL; return VFW_E_NO_ALLOCATOR; }
static HRESULT WINAPI mem_NotifyAllocator(IMemInputPin *iface, IMemAllocator *a, BOOL ro) { return S_OK; }
static HRESULT WINAPI mem_GetAllocatorRequirements(IMemInputPin *iface, ALLOCATOR_PROPERTIES *p) { return E_NOTIMPL; }
static HRESULT WINAPI mem_Receive(IMemInputPin *iface, IMediaSample *s)
{
    test_pin *p = pin_from_mem(iface);
    LONG len = IMediaSample_GetActualDataLength(s);
    if (len > 0)
    {
        p->total_bytes += (DWORD)len;
        p->sample_count++;
    }
    return S_OK;
}
static HRESULT WINAPI mem_ReceiveMultiple(IMemInputPin *iface, IMediaSample **s, LONG n, LONG *done)
{
    LONG i;
    for (i = 0; i < n; ++i) mem_Receive(iface, s[i]);
    *done = n;
    return S_OK;
}
static HRESULT WINAPI mem_ReceiveCanBlock(IMemInputPin *iface) { return S_FALSE; }

static IMemInputPinVtbl mem_vtbl =
{
    mem_QI, mem_AddRef, mem_Release,
    mem_GetAllocator, mem_NotifyAllocator, mem_GetAllocatorRequirements,
    mem_Receive, mem_ReceiveMultiple, mem_ReceiveCanBlock
};

static test_pin *create_test_pin(PIN_DIRECTION dir)
{
    test_pin *p = calloc(1, sizeof(*p));
    p->IPin_iface.lpVtbl = &pin_vtbl;
    p->IMemInputPin_iface.lpVtbl = &mem_vtbl;
    p->ref = 1;
    p->dir = dir;
    return p;
}

static int check_filter(const char *name, REFCLSID clsid)
{
    IBaseFilter *filter = NULL;
    HRESULT hr = CoCreateInstance(clsid, NULL, CLSCTX_INPROC_SERVER, &IID_IBaseFilter, (void **)&filter);
    if (FAILED(hr) || !filter)
    {
        printf("FAIL: CoCreateInstance(%s) -> hr=0x%08lx\n", name, (unsigned long)hr);
        return 1;
    }
    printf("PASS: CoCreateInstance(%s) -> %p\n", name, (void *)filter);
    IBaseFilter_Release(filter);
    return 0;
}

static int test_mp3_decode(const char *mp3_path)
{
    IBaseFilter *dec = NULL;
    IPin *in_pin = NULL, *out_pin = NULL;
    IMemInputPin *mem_in = NULL;
    test_pin *src_pin = NULL, *sink_pin = NULL;
    MPEGLAYER3WAVEFORMAT mp3_wfx;
    AM_MEDIA_TYPE in_mt;
    FILE *fp;
    long fsize;
    BYTE *file_buf;
    test_sample *sample;
    HRESULT hr;
    int rc = 1;

    fp = fopen(mp3_path, "rb");
    if (!fp)
    {
        printf("SKIP: Could not open MP3 test file %s\n", mp3_path);
        return 0;
    }
    fseek(fp, 0, SEEK_END);
    fsize = ftell(fp);
    fseek(fp, 0, SEEK_SET);
    file_buf = malloc((size_t)fsize);
    if (!file_buf || fread(file_buf, 1, (size_t)fsize, fp) != (size_t)fsize)
    {
        fclose(fp);
        free(file_buf);
        printf("FAIL: Failed to read %s\n", mp3_path);
        return 1;
    }
    fclose(fp);

    hr = CoCreateInstance(&CLSID_MPEGLayer3Decoder, NULL, CLSCTX_INPROC_SERVER,
            &IID_IBaseFilter, (void **)&dec);
    if (FAILED(hr))
    {
        printf("FAIL: CoCreateInstance(CLSID_MPEGLayer3Decoder) hr=0x%08lx\n", (unsigned long)hr);
        free(file_buf);
        return 1;
    }

    if (FAILED(IBaseFilter_FindPin(dec, L"XForm In", &in_pin)) ||
        FAILED(IBaseFilter_FindPin(dec, L"XForm Out", &out_pin)))
    {
        printf("FAIL: FindPin on CLSID_MPEGLayer3Decoder failed\n");
        goto cleanup;
    }

    memset(&mp3_wfx, 0, sizeof(mp3_wfx));
    mp3_wfx.wfx.wFormatTag = WAVE_FORMAT_MPEGLAYER3;
    mp3_wfx.wfx.nChannels = 2;
    mp3_wfx.wfx.nSamplesPerSec = 44100;
    mp3_wfx.wfx.nAvgBytesPerSec = 16000;
    mp3_wfx.wfx.nBlockAlign = 1;
    mp3_wfx.wfx.cbSize = MPEGLAYER3_WFX_EXTRA_BYTES;
    mp3_wfx.wID = MPEGLAYER3_ID_MPEG;
    mp3_wfx.fdwFlags = MPEGLAYER3_FLAG_PADDING_ON;
    mp3_wfx.nFramesPerBlock = 1;
    mp3_wfx.nCodecDelay = 1393;

    memset(&in_mt, 0, sizeof(in_mt));
    in_mt.majortype = MEDIATYPE_Audio;
    in_mt.subtype = MEDIASUBTYPE_MP3;
    in_mt.formattype = FORMAT_WaveFormatEx;
    in_mt.cbFormat = sizeof(mp3_wfx);
    in_mt.pbFormat = (BYTE *)&mp3_wfx;

    src_pin = create_test_pin(PINDIR_OUTPUT);
    sink_pin = create_test_pin(PINDIR_INPUT);

    hr = IPin_Connect(&src_pin->IPin_iface, in_pin, &in_mt);
    if (FAILED(hr))
    {
        printf("FAIL: Connect(src -> XForm In) hr=0x%08lx\n", (unsigned long)hr);
        goto cleanup;
    }

    hr = IPin_Connect(out_pin, &sink_pin->IPin_iface, NULL);
    if (FAILED(hr))
    {
        printf("FAIL: Connect(XForm Out -> sink) hr=0x%08lx\n", (unsigned long)hr);
        goto cleanup;
    }

    hr = IPin_QueryInterface(in_pin, &IID_IMemInputPin, (void **)&mem_in);
    if (FAILED(hr))
    {
        printf("FAIL: QueryInterface(IMemInputPin) hr=0x%08lx\n", (unsigned long)hr);
        goto cleanup;
    }

    if (FAILED(hr = IBaseFilter_Run(dec, 0)))
    {
        printf("FAIL: IBaseFilter::Run hr=0x%08lx\n", (unsigned long)hr);
        goto cleanup;
    }

    sample = calloc(1, sizeof(*sample));
    sample->IMediaSample_iface.lpVtbl = &sample_vtbl;
    sample->ref = 1;
    sample->data = file_buf;
    file_buf = NULL;
    sample->size = (LONG)fsize;
    sample->actual = (LONG)fsize;
    sample->start = 0;
    sample->end = 10000000;
    sample->has_time = TRUE;
    sample->sync_point = TRUE;

    hr = IMemInputPin_Receive(mem_in, &sample->IMediaSample_iface);
    IMediaSample_Release(&sample->IMediaSample_iface);
    if (FAILED(hr))
    {
        printf("FAIL: IMemInputPin::Receive hr=0x%08lx\n", (unsigned long)hr);
        goto cleanup;
    }

    IPin_EndOfStream(in_pin);
    IBaseFilter_Stop(dec);

    if (sink_pin->total_bytes > 0 && sink_pin->got_eos)
    {
        printf("PASS: MP3 decode produced %lu bytes in %lu samples (EOS=%d)\n",
                (unsigned long)sink_pin->total_bytes, (unsigned long)sink_pin->sample_count,
                sink_pin->got_eos);
        rc = 0;
    }
    else
    {
        printf("FAIL: MP3 decode produced %lu bytes (EOS=%d)\n",
                (unsigned long)sink_pin->total_bytes, sink_pin->got_eos);
    }

cleanup:
    if (mem_in) IMemInputPin_Release(mem_in);
    if (out_pin) { IPin_Disconnect(out_pin); IPin_Release(out_pin); }
    if (in_pin) { IPin_Disconnect(in_pin); IPin_Release(in_pin); }
    if (src_pin) IPin_Release(&src_pin->IPin_iface);
    if (sink_pin) IPin_Release(&sink_pin->IPin_iface);
    if (dec) IBaseFilter_Release(dec);
    free(file_buf);
    return rc;
}

int main(int argc, char **argv)
{
    int failures = 0;

    CoInitializeEx(NULL, COINIT_MULTITHREADED);

    failures += check_filter("CLSID_AviSplitter", &CLSID_AviSplitter);
    failures += check_filter("CLSID_WAVEParser", &CLSID_WAVEParser);
    failures += check_filter("CLSID_MPEG1Splitter", &CLSID_MPEG1Splitter);
    failures += check_filter("CLSID_CMpegAudioCodec", &CLSID_CMpegAudioCodec);
    failures += check_filter("CLSID_CMpegVideoCodec", &CLSID_CMpegVideoCodec);
    failures += check_filter("CLSID_MPEGLayer3Decoder", &CLSID_MPEGLayer3Decoder);

    if (argc > 1)
        failures += test_mp3_decode(argv[1]);

    if (GetModuleHandleA("winegstreamer.dll") != NULL)
    {
        printf("FAIL: winegstreamer.dll WAS LOADED!\n");
        failures++;
    }
    else
    {
        printf("PASS: winegstreamer.dll was NOT loaded\n");
    }

    CoUninitialize();
    printf("%s (%d failures)\n", failures ? "FAILED" : "ALL PASSED", failures);
    return failures ? 1 : 0;
}
