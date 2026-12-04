#import <CoreFoundation/CoreFoundation.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <Metal/Metal.h>
#import <VideoToolbox/VideoToolbox.h>
#include <assert.h>
#include <mach/mach_time.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define WMT_STRUCT_PACKING
#include "vendor/mullion/src/winemetal/unix/vt_video.c"

static double now_ms(void) {
  static mach_timebase_info_data_t tb = {0, 0};
  if (tb.denom == 0)
    mach_timebase_info(&tb);
  return (double)mach_absolute_time() * (double)tb.numer / (double)tb.denom / 1e6;
}

struct enc_out {
  uint8_t slice[512 * 1024];
  size_t slice_len;
  int is_hevc;
  int got_frame;
};

static void enc_cb(
    void *outputCallbackRefCon, void *sourceFrameRefCon, OSStatus status, VTEncodeInfoFlags infoFlags,
    CMSampleBufferRef sampleBuffer
) {
  (void)sourceFrameRefCon;
  (void)infoFlags;
  struct enc_out *eo = (struct enc_out *)outputCallbackRefCon;
  if (status != noErr || !sampleBuffer)
    return;
  CMBlockBufferRef bb = CMSampleBufferGetDataBuffer(sampleBuffer);
  if (!bb)
    return;
  size_t total = 0;
  char *ptr = NULL;
  if (CMBlockBufferGetDataPointer(bb, 0, NULL, &total, &ptr) != kCMBlockBufferNoErr)
    return;

  size_t pos = 0;
  while (pos + 4 <= total) {
    uint32_t nlen = ((uint32_t)(uint8_t)ptr[pos] << 24) | ((uint32_t)(uint8_t)ptr[pos + 1] << 16) |
                    ((uint32_t)(uint8_t)ptr[pos + 2] << 8) | (uint32_t)(uint8_t)ptr[pos + 3];
    pos += 4;
    if (pos + nlen > total)
      break;
    int is_idr = 0;
    if (eo->is_hevc) {
      uint8_t ntype = ((uint8_t)ptr[pos] >> 1) & 0x3Fu;
      is_idr = (ntype == 19 || ntype == 20); /* IDR_W_RADL / IDR_N_LP */
    } else {
      uint8_t ntype = (uint8_t)ptr[pos] & 0x1Fu;
      is_idr = (ntype == 5);
    }
    if (is_idr && nlen + 4 <= sizeof(eo->slice)) {
      eo->slice[0] = 0;
      eo->slice[1] = 0;
      eo->slice[2] = 0;
      eo->slice[3] = 1;
      memcpy(eo->slice + 4, ptr + pos, nlen);
      eo->slice_len = nlen + 4;
      eo->got_frame = 1;
      break;
    }
    pos += nlen;
  }
}

static void encode_1080p_idr(int is_hevc, const char *out_path, struct enc_out *eo) {
  const uint32_t W = 1920, H = 1080;
  memset(eo, 0, sizeof(*eo));
  eo->is_hevc = is_hevc;

  VTCompressionSessionRef enc = NULL;
  CMVideoCodecType ctype = is_hevc ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264;
  OSStatus st = VTCompressionSessionCreate(kCFAllocatorDefault, W, H, ctype, NULL, NULL, NULL, enc_cb, eo, &enc);
  assert(st == noErr && enc != NULL);
  if (!is_hevc) {
    VTSessionSetProperty(enc, kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_H264_Baseline_AutoLevel);
  } else {
    VTSessionSetProperty(enc, kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_HEVC_Main_AutoLevel);
  }
  VTSessionSetProperty(enc, kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse);
  VTCompressionSessionPrepareToEncodeFrames(enc);

  CVPixelBufferRef pb = NULL;
  st = CVPixelBufferCreate(kCFAllocatorDefault, W, H, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, NULL, &pb);
  assert(st == noErr);
  CVPixelBufferLockBaseAddress(pb, 0);
  uint8_t *sy = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(pb, 0);
  size_t sy_stride = CVPixelBufferGetBytesPerRowOfPlane(pb, 0);
  for (uint32_t y = 0; y < H; y++)
    memset(sy + y * sy_stride, 180, W);
  uint8_t *suv = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(pb, 1);
  size_t suv_stride = CVPixelBufferGetBytesPerRowOfPlane(pb, 1);
  for (uint32_t y = 0; y < H / 2; y++) {
    for (uint32_t x = 0; x < W; x += 2) {
      suv[y * suv_stride + x] = 90;
      suv[y * suv_stride + x + 1] = 200;
    }
  }
  CVPixelBufferUnlockBaseAddress(pb, 0);

  st = VTCompressionSessionEncodeFrame(enc, pb, CMTimeMake(0, 60), kCMTimeInvalid, NULL, NULL, NULL);
  assert(st == noErr);
  VTCompressionSessionCompleteFrames(enc, kCMTimeInvalid);
  CVPixelBufferRelease(pb);
  VTCompressionSessionInvalidate(enc);
  CFRelease(enc);

  assert(eo->got_frame && eo->slice_len > 4);
  FILE *fp = fopen(out_path, "wb");
  assert(fp != NULL);
  fwrite(eo->slice, 1, eo->slice_len, fp);
  fclose(fp);
}

int main(void) {
  const uint32_t W = 1920, H = 1080;
  const int FRAMES = 120;

  struct enc_out h264_idr;
  encode_1080p_idr(0, "/tmp/idr_1080p_h264.bin", &h264_idr);
  printf("Generated 1080p H.264 IDR: %zu bytes\n", h264_idr.slice_len);

  struct enc_out hevc_idr;
  encode_1080p_idr(1, "/tmp/idr_1080p_hevc.bin", &hevc_idr);
  printf("Generated 1080p HEVC  IDR: %zu bytes\n", hevc_idr.slice_len);

  @autoreleasepool {
    id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
    assert(dev != nil);

    MTLTextureDescriptor *yDesc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR8Unorm
                                                                                     width:W
                                                                                    height:H
                                                                                 mipmapped:NO];
    yDesc.textureType = MTLTextureType2DArray;
    yDesc.arrayLength = 2;
    yDesc.storageMode = MTLStorageModePrivate;
    yDesc.usage = MTLTextureUsageShaderRead;
    id<MTLTexture> dstY = [dev newTextureWithDescriptor:yDesc];

    MTLTextureDescriptor *uvDesc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRG8Unorm
                                                                                      width:W / 2
                                                                                     height:H / 2
                                                                                  mipmapped:NO];
    uvDesc.textureType = MTLTextureType2DArray;
    uvDesc.arrayLength = 2;
    uvDesc.storageMode = MTLStorageModePrivate;
    uvDesc.usage = MTLTextureUsageShaderRead;
    id<MTLTexture> dstUV = [dev newTextureWithDescriptor:uvDesc];

    obj_handle_t dec = wmt_vt_video_decoder_create((obj_handle_t)(uintptr_t)dev, W, H, 0);
    assert(dec != 0);

    struct wmt_dxva_pic_params_h264 pp;
    memset(&pp, 0, sizeof(pp));
    pp.wFrameWidthInMbsMinus1 = (W / 16) - 1;
    pp.wFrameHeightInMbsMinus1 = ((H + 15) / 16) - 1;
    pp.num_ref_frames = 1;
    pp.wBitFields = (1u << 4) | (1u << 12) | (1u << 15);
    pp.log2_max_frame_num_minus4 = 1;
    pp.pic_order_cnt_type = 0;
    pp.log2_max_pic_order_cnt_lsb_minus4 = 2;
    pp.direct_8x8_inference_flag = 1;
    pp.deblocking_filter_control_present_flag = 1;

    struct wmt_dxva_slice_short sl = {0, (uint32_t)h264_idr.slice_len, 0};
    uint8_t *cpu_nv12 = (uint8_t *)malloc((size_t)W * H * 3 / 2);
    assert(cpu_nv12 != NULL);

    /* Warmup */
    struct unixcall_wmtvideodecoder_decode req = {0};
    req.decoder = dec;
    req.pic_params.ptr = &pp;
    req.pic_params_size = sizeof(pp);
    req.slices.ptr = &sl;
    req.slice_count = 1;
    req.slice_stride = sizeof(sl);
    req.bitstream.ptr = h264_idr.slice;
    req.bitstream_size = (uint32_t)h264_idr.slice_len;
    req.dst_y_texture = (obj_handle_t)(uintptr_t)dstY;
    req.dst_uv_texture = (obj_handle_t)(uintptr_t)dstUV;
    req.dst_slice = 1;
    req.out_width = W;
    req.out_height = H;
    req.out_stride = W;
    assert(wmt_vt_video_decoder_decode(&req) == 0);

    /* Benchmark 1: Zero-copy IOSurface -> MTLTexture GPU Blit */
    double t0 = now_ms();
    for (int i = 0; i < FRAMES; i++) {
      assert(wmt_vt_video_decoder_decode(&req) == 0);
    }
    double zc_ms = now_ms() - t0;

    /* Benchmark 2: CPU Readback fallback */
    req.dst_y_texture = 0;
    req.dst_uv_texture = 0;
    req.out_nv12.ptr = cpu_nv12;
    assert(wmt_vt_video_decoder_decode(&req) == 0);

    t0 = now_ms();
    for (int i = 0; i < FRAMES; i++) {
      assert(wmt_vt_video_decoder_decode(&req) == 0);
    }
    double cpu_ms = now_ms() - t0;

    printf(
        "\n[Host 1080p H.264, %d frames]\n"
        "  Zero-Copy IOSurface -> Metal GPU Blit : %.2f ms/frame (%.1f fps)\n"
        "  CPU Lock + memcpy Fallback            : %.2f ms/frame (%.1f fps)\n"
        "  Zero-Copy Speedup                     : %.2fx\n",
        FRAMES, zc_ms / FRAMES, 1000.0 * FRAMES / zc_ms, cpu_ms / FRAMES, 1000.0 * FRAMES / cpu_ms, cpu_ms / zc_ms
    );

    free(cpu_nv12);
    wmt_vt_video_decoder_destroy(dec);

    /* Now benchmark & verify 1080p HEVC Zero-Copy! */
    obj_handle_t hdec = wmt_vt_video_decoder_create((obj_handle_t)(uintptr_t)dev, W, H, 1);
    assert(hdec != 0);

    struct wmt_dxva_pic_params_hevc hpp;
    memset(&hpp, 0, sizeof(hpp));
    hpp.PicWidthInMinCbsY = W / 8;
    hpp.PicHeightInMinCbsY = (H + 15) / 16 * 2; /* 1088 / 8 = 136 */
    /* chroma_format_idc=1, log2_max_poc_lsb_minus4=7 (Apple VT HEVC encoder default) */
    hpp.wFormatAndSequenceInfoFlags = (1u << 0) | (7u << 9);
    hpp.sps_max_dec_pic_buffering_minus1 = 4;
    hpp.log2_min_luma_coding_block_size_minus3 = 0; /* 8x8 */
    hpp.log2_diff_max_min_luma_coding_block_size = 2; /* 32x32 CTU */
    hpp.log2_min_transform_block_size_minus2 = 0; /* 4x4 */
    hpp.log2_diff_max_min_transform_block_size = 3; /* 32x32 */
    hpp.max_transform_hierarchy_depth_inter = 1;
    hpp.max_transform_hierarchy_depth_intra = 0;
    /* sao=1, temporal_mvp=0, strong_intra_smoothing=1 */
    hpp.dwCodingParamToolFlags = (1u << 2) | (1u << 19);
    /* cu_qp_delta=1, entropy_coding_sync=1, IrapPicFlag=1, IdrPicFlag=1, IntraPicFlag=1 */
    hpp.dwCodingSettingPicturePropertyFlags = (1u << 2) | (1u << 8) | (1u << 16) | (1u << 17) | (1u << 18);
    hpp.diff_cu_qp_delta_depth = 2;

    struct wmt_dxva_slice_short hsl = {0, (uint32_t)hevc_idr.slice_len, 0};
    struct unixcall_wmtvideodecoder_decode hreq = {0};
    hreq.decoder = hdec;
    hreq.pic_params.ptr = &hpp;
    hreq.pic_params_size = sizeof(hpp);
    hreq.slices.ptr = &hsl;
    hreq.slice_count = 1;
    hreq.slice_stride = sizeof(hsl);
    hreq.bitstream.ptr = hevc_idr.slice;
    hreq.bitstream_size = (uint32_t)hevc_idr.slice_len;
    hreq.dst_y_texture = (obj_handle_t)(uintptr_t)dstY;
    hreq.dst_uv_texture = (obj_handle_t)(uintptr_t)dstUV;
    hreq.dst_slice = 0;
    hreq.out_width = W;
    hreq.out_height = H;
    hreq.out_stride = W;

    int32_t hrc = wmt_vt_video_decoder_decode(&hreq);
    assert(hrc == 0);
    double ht0 = now_ms();
    for (int i = 0; i < FRAMES; i++)
      assert(wmt_vt_video_decoder_decode(&hreq) == 0);
    double hzc_ms = now_ms() - ht0;
    printf(
        "\n[Host 1080p HEVC, %d frames]\n"
        "  Zero-Copy IOSurface -> Metal GPU Blit : %.2f ms/frame (%.1f fps)\n",
        FRAMES, hzc_ms / FRAMES, 1000.0 * FRAMES / hzc_ms
    );
    wmt_vt_video_decoder_destroy(hdec);

    [dstY release];
    [dstUV release];
  }
  return 0;
}
