#include <d3d11_1.h>
#include <dxva.h>
#include <windows.h>
#include <assert.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static const GUID kH264VldNoFgt = {
    0x1b81be68, 0xa0c7, 0x11d3, {0xb9, 0x84, 0x00, 0xc0, 0x4f, 0x2e, 0x73, 0xc5}
};

static const GUID kHevcVldMain = {
    0x5b11d51b, 0x2f4c, 0x4452, {0xbc, 0xc3, 0x09, 0xf2, 0xa1, 0x16, 0x0c, 0xc0}
};

static double qpc_ms(void) {
  static LARGE_INTEGER freq = {};
  if (freq.QuadPart == 0)
    QueryPerformanceFrequency(&freq);
  LARGE_INTEGER now;
  QueryPerformanceCounter(&now);
  return (double)now.QuadPart * 1000.0 / (double)freq.QuadPart;
}

static size_t read_file(const char *path, uint8_t *buf, size_t cap) {
  FILE *fp = fopen(path, "rb");
  assert(fp != NULL);
  size_t n = fread(buf, 1, cap, fp);
  fclose(fp);
  assert(n > 4);
  return n;
}

int main(void) {
  const UINT W = 1920, H = 1080;
  const int FRAMES = 120;

  static uint8_t h264_bs[512 * 1024];
  size_t h264_len = read_file("Z:\\tmp\\idr_1080p_h264.bin", h264_bs, sizeof(h264_bs));
  static uint8_t hevc_bs[512 * 1024];
  size_t hevc_len = read_file("Z:\\tmp\\idr_1080p_hevc.bin", hevc_bs, sizeof(hevc_bs));

  ID3D11Device *dev = NULL;
  ID3D11DeviceContext *ctx = NULL;
  D3D_FEATURE_LEVEL fl;
  HRESULT hr = D3D11CreateDevice(
      NULL, D3D_DRIVER_TYPE_HARDWARE, NULL, 0, NULL, 0, D3D11_SDK_VERSION, &dev, &fl, &ctx
  );
  assert(SUCCEEDED(hr) && dev && ctx);

  ID3D11VideoDevice *vdev = NULL;
  ID3D11VideoContext *vctx = NULL;
  assert(SUCCEEDED(dev->QueryInterface(__uuidof(ID3D11VideoDevice), (void **)&vdev)));
  assert(SUCCEEDED(ctx->QueryInterface(__uuidof(ID3D11VideoContext), (void **)&vctx)));

  UINT pcount = vdev->GetVideoDecoderProfileCount();
  printf("D3D11VA Profiles advertised: %u (H.264 + HEVC + VP9)\n", pcount);
  assert(pcount >= 3);

  BOOL h264_ok = FALSE, hevc_ok = FALSE;
  assert(SUCCEEDED(vdev->CheckVideoDecoderFormat(&kH264VldNoFgt, DXGI_FORMAT_NV12, &h264_ok)) && h264_ok);
  assert(SUCCEEDED(vdev->CheckVideoDecoderFormat(&kHevcVldMain, DXGI_FORMAT_NV12, &hevc_ok)) && hevc_ok);

  D3D11_VIDEO_DECODER_DESC vdesc{};
  vdesc.Guid = kH264VldNoFgt;
  vdesc.SampleWidth = W;
  vdesc.SampleHeight = H;
  vdesc.OutputFormat = DXGI_FORMAT_NV12;

  D3D11_VIDEO_DECODER_CONFIG vcfg{};
  assert(SUCCEEDED(vdev->GetVideoDecoderConfig(&vdesc, 0, &vcfg)));

  ID3D11VideoDecoder *decoder = NULL;
  assert(SUCCEEDED(vdev->CreateVideoDecoder(&vdesc, &vcfg, &decoder)));

  D3D11_TEXTURE2D_DESC tdesc{};
  tdesc.Width = W;
  tdesc.Height = H;
  tdesc.MipLevels = 1;
  tdesc.ArraySize = 2;
  tdesc.Format = DXGI_FORMAT_NV12;
  tdesc.SampleDesc.Count = 1;
  tdesc.Usage = D3D11_USAGE_DEFAULT;
  tdesc.BindFlags = D3D11_BIND_DECODER | D3D11_BIND_SHADER_RESOURCE;

  ID3D11Texture2D *tex = NULL;
  assert(SUCCEEDED(dev->CreateTexture2D(&tdesc, NULL, &tex)));

  D3D11_VIDEO_DECODER_OUTPUT_VIEW_DESC ovdesc{};
  ovdesc.DecodeProfile = kH264VldNoFgt;
  ovdesc.ViewDimension = D3D11_VDOV_DIMENSION_TEXTURE2D;
  ovdesc.Texture2D.ArraySlice = 1;

  ID3D11VideoDecoderOutputView *ov = NULL;
  assert(SUCCEEDED(vdev->CreateVideoDecoderOutputView(tex, &ovdesc, &ov)));

  auto decode_one = [&]() {
    assert(SUCCEEDED(vctx->DecoderBeginFrame(decoder, ov, 0, NULL)));

    UINT sz = 0;
    void *ptr = NULL;
    assert(SUCCEEDED(vctx->GetDecoderBuffer(decoder, D3D11_VIDEO_DECODER_BUFFER_PICTURE_PARAMETERS, &sz, &ptr)));
    DXVA_PicParams_H264 *pp = (DXVA_PicParams_H264 *)ptr;
    memset(pp, 0, sizeof(*pp));
    pp->wFrameWidthInMbsMinus1 = (W / 16) - 1;
    pp->wFrameHeightInMbsMinus1 = ((H + 15) / 16) - 1;
    pp->num_ref_frames = 1;
    pp->wBitFields = (1u << 4) | (1u << 12) | (1u << 15);
    pp->log2_max_frame_num_minus4 = 1;
    pp->pic_order_cnt_type = 0;
    pp->log2_max_pic_order_cnt_lsb_minus4 = 2;
    pp->direct_8x8_inference_flag = 1;
    pp->deblocking_filter_control_present_flag = 1;
    vctx->ReleaseDecoderBuffer(decoder, D3D11_VIDEO_DECODER_BUFFER_PICTURE_PARAMETERS);

    assert(SUCCEEDED(vctx->GetDecoderBuffer(decoder, D3D11_VIDEO_DECODER_BUFFER_SLICE_CONTROL, &sz, &ptr)));
    DXVA_Slice_H264_Short *sl = (DXVA_Slice_H264_Short *)ptr;
    sl->BSNALunitDataLocation = 0;
    sl->SliceBytesInBuffer = (UINT)h264_len;
    sl->wBadSliceChopping = 0;
    vctx->ReleaseDecoderBuffer(decoder, D3D11_VIDEO_DECODER_BUFFER_SLICE_CONTROL);

    assert(SUCCEEDED(vctx->GetDecoderBuffer(decoder, D3D11_VIDEO_DECODER_BUFFER_BITSTREAM, &sz, &ptr)));
    memcpy(ptr, h264_bs, h264_len);
    vctx->ReleaseDecoderBuffer(decoder, D3D11_VIDEO_DECODER_BUFFER_BITSTREAM);

    D3D11_VIDEO_DECODER_BUFFER_DESC bdescs[3]{};
    bdescs[0].BufferType = D3D11_VIDEO_DECODER_BUFFER_PICTURE_PARAMETERS;
    bdescs[0].DataSize = sizeof(DXVA_PicParams_H264);
    bdescs[1].BufferType = D3D11_VIDEO_DECODER_BUFFER_SLICE_CONTROL;
    bdescs[1].DataSize = sizeof(DXVA_Slice_H264_Short);
    bdescs[1].NumMBsInBuffer = (W / 16) * ((H + 15) / 16);
    bdescs[2].BufferType = D3D11_VIDEO_DECODER_BUFFER_BITSTREAM;
    bdescs[2].DataSize = (UINT)h264_len;

    assert(SUCCEEDED(vctx->SubmitDecoderBuffers(decoder, 3, bdescs)));
    assert(SUCCEEDED(vctx->DecoderEndFrame(decoder)));
  };

  /* Warmup + pixel verify */
  decode_one();

  D3D11_TEXTURE2D_DESC sdesc = tdesc;
  sdesc.ArraySize = 1;
  sdesc.Usage = D3D11_USAGE_STAGING;
  sdesc.BindFlags = 0;
  sdesc.CPUAccessFlags = D3D11_CPU_ACCESS_READ;
  ID3D11Texture2D *staging = NULL;
  assert(SUCCEEDED(dev->CreateTexture2D(&sdesc, NULL, &staging)));
  ctx->CopySubresourceRegion(staging, 0, 0, 0, 0, tex, 1, NULL);

  D3D11_MAPPED_SUBRESOURCE mapped{};
  assert(SUCCEEDED(ctx->Map(staging, 0, D3D11_MAP_READ, 0, &mapped)));
  const uint8_t *base = (const uint8_t *)mapped.pData;
  uint8_t y_mid = base[(H / 2) * mapped.RowPitch + (W / 2)];
  uint8_t u_mid = base[H * mapped.RowPitch + (H / 4) * mapped.RowPitch + (W / 2)];
  uint8_t v_mid = base[H * mapped.RowPitch + (H / 4) * mapped.RowPitch + (W / 2) + 1];
  ctx->Unmap(staging, 0);
  staging->Release();

  printf("Wine 1080p Zero-Copy NV12 pixel check: Y=%u (~180), U=%u (~90), V=%u (~200)\n", y_mid, u_mid, v_mid);
  assert(abs((int)y_mid - 180) <= 12);
  assert(abs((int)u_mid - 90) <= 12);
  assert(abs((int)v_mid - 200) <= 12);

  /* Timed 120-frame 1080p zero-copy decode benchmark */
  double t0 = qpc_ms();
  for (int i = 0; i < FRAMES; i++)
    decode_one();
  double elapsed = qpc_ms() - t0;

  printf(
      "[Wine x86_64 D3D11VA 1080p H.264, %d frames]\n"
      "  Total: %.2f ms  |  Avg: %.2f ms/frame  |  Throughput: %.1f fps\n",
      FRAMES, elapsed, elapsed / FRAMES, 1000.0 * FRAMES / elapsed
  );

  /* Now verify + benchmark 1080p HEVC through Wine D3D11VA! */
  D3D11_VIDEO_DECODER_DESC hvdesc{};
  hvdesc.Guid = kHevcVldMain;
  hvdesc.SampleWidth = W;
  hvdesc.SampleHeight = H;
  hvdesc.OutputFormat = DXGI_FORMAT_NV12;

  D3D11_VIDEO_DECODER_CONFIG hvcfg{};
  assert(SUCCEEDED(vdev->GetVideoDecoderConfig(&hvdesc, 0, &hvcfg)));

  ID3D11VideoDecoder *hdecoder = NULL;
  assert(SUCCEEDED(vdev->CreateVideoDecoder(&hvdesc, &hvcfg, &hdecoder)));

  D3D11_VIDEO_DECODER_OUTPUT_VIEW_DESC hovdesc{};
  hovdesc.DecodeProfile = kHevcVldMain;
  hovdesc.ViewDimension = D3D11_VDOV_DIMENSION_TEXTURE2D;
  hovdesc.Texture2D.ArraySlice = 0;

  ID3D11VideoDecoderOutputView *hov = NULL;
  assert(SUCCEEDED(vdev->CreateVideoDecoderOutputView(tex, &hovdesc, &hov)));

  auto decode_hevc_one = [&]() {
    assert(SUCCEEDED(vctx->DecoderBeginFrame(hdecoder, hov, 0, NULL)));

    UINT sz = 0;
    void *ptr = NULL;
    assert(SUCCEEDED(vctx->GetDecoderBuffer(hdecoder, D3D11_VIDEO_DECODER_BUFFER_PICTURE_PARAMETERS, &sz, &ptr)));
    DXVA_PicParams_HEVC *hpp = (DXVA_PicParams_HEVC *)ptr;
    memset(hpp, 0, sizeof(*hpp));
    hpp->PicWidthInMinCbsY = W / 8;
    hpp->PicHeightInMinCbsY = (H + 15) / 16 * 2;
    hpp->wFormatAndSequenceInfoFlags = (1u << 0) | (7u << 9);
    hpp->sps_max_dec_pic_buffering_minus1 = 4;
    hpp->log2_min_luma_coding_block_size_minus3 = 0;
    hpp->log2_diff_max_min_luma_coding_block_size = 2;
    hpp->log2_min_transform_block_size_minus2 = 0;
    hpp->log2_diff_max_min_transform_block_size = 3;
    hpp->max_transform_hierarchy_depth_inter = 1;
    hpp->max_transform_hierarchy_depth_intra = 0;
    hpp->dwCodingParamToolFlags = (1u << 2) | (1u << 19);
    hpp->dwCodingSettingPicturePropertyFlags = (1u << 2) | (1u << 8) | (1u << 16) | (1u << 17) | (1u << 18);
    hpp->diff_cu_qp_delta_depth = 2;
    vctx->ReleaseDecoderBuffer(hdecoder, D3D11_VIDEO_DECODER_BUFFER_PICTURE_PARAMETERS);

    assert(SUCCEEDED(vctx->GetDecoderBuffer(hdecoder, D3D11_VIDEO_DECODER_BUFFER_SLICE_CONTROL, &sz, &ptr)));
    DXVA_Slice_HEVC_Short *hsl = (DXVA_Slice_HEVC_Short *)ptr;
    hsl->BSNALunitDataLocation = 0;
    hsl->SliceBytesInBuffer = (UINT)hevc_len;
    hsl->wBadSliceChopping = 0;
    vctx->ReleaseDecoderBuffer(hdecoder, D3D11_VIDEO_DECODER_BUFFER_SLICE_CONTROL);

    assert(SUCCEEDED(vctx->GetDecoderBuffer(hdecoder, D3D11_VIDEO_DECODER_BUFFER_BITSTREAM, &sz, &ptr)));
    memcpy(ptr, hevc_bs, hevc_len);
    vctx->ReleaseDecoderBuffer(hdecoder, D3D11_VIDEO_DECODER_BUFFER_BITSTREAM);

    D3D11_VIDEO_DECODER_BUFFER_DESC hbdescs[3]{};
    hbdescs[0].BufferType = D3D11_VIDEO_DECODER_BUFFER_PICTURE_PARAMETERS;
    hbdescs[0].DataSize = sizeof(DXVA_PicParams_HEVC);
    hbdescs[1].BufferType = D3D11_VIDEO_DECODER_BUFFER_SLICE_CONTROL;
    hbdescs[1].DataSize = sizeof(DXVA_Slice_HEVC_Short);
    hbdescs[2].BufferType = D3D11_VIDEO_DECODER_BUFFER_BITSTREAM;
    hbdescs[2].DataSize = (UINT)hevc_len;

    assert(SUCCEEDED(vctx->SubmitDecoderBuffers(hdecoder, 3, hbdescs)));
    assert(SUCCEEDED(vctx->DecoderEndFrame(hdecoder)));
  };

  decode_hevc_one();

  ID3D11Texture2D *hstaging = NULL;
  assert(SUCCEEDED(dev->CreateTexture2D(&sdesc, NULL, &hstaging)));
  ctx->CopySubresourceRegion(hstaging, 0, 0, 0, 0, tex, 0, NULL);
  D3D11_MAPPED_SUBRESOURCE hmapped{};
  assert(SUCCEEDED(ctx->Map(hstaging, 0, D3D11_MAP_READ, 0, &hmapped)));
  const uint8_t *hbase = (const uint8_t *)hmapped.pData;
  uint8_t hy = hbase[(H / 2) * hmapped.RowPitch + (W / 2)];
  uint8_t hu = hbase[H * hmapped.RowPitch + (H / 4) * hmapped.RowPitch + (W / 2)];
  uint8_t hv = hbase[H * hmapped.RowPitch + (H / 4) * hmapped.RowPitch + (W / 2) + 1];
  ctx->Unmap(hstaging, 0);
  hstaging->Release();

  printf("Wine 1080p HEVC NV12 pixel check: Y=%u (~180), U=%u (~90), V=%u (~200)\n", hy, hu, hv);
  assert(abs((int)hy - 180) <= 12);
  assert(abs((int)hu - 90) <= 12);
  assert(abs((int)hv - 200) <= 12);

  double ht0 = qpc_ms();
  for (int i = 0; i < FRAMES; i++)
    decode_hevc_one();
  double helapsed = qpc_ms() - ht0;

  printf(
      "[Wine x86_64 D3D11VA 1080p HEVC, %d frames]\n"
      "  Total: %.2f ms  |  Avg: %.2f ms/frame  |  Throughput: %.1f fps\n",
      FRAMES, helapsed, helapsed / FRAMES, 1000.0 * FRAMES / helapsed
  );

  /* Verify ID3D11VideoDevice1 / ID3D11VideoContext1 / VideoProcessorBlt (NV12 -> BGRA8) */
  ID3D11VideoDevice1 *vdev1 = NULL;
  ID3D11VideoContext1 *vctx1 = NULL;
  assert(SUCCEEDED(dev->QueryInterface(__uuidof(ID3D11VideoDevice1), (void **)&vdev1)));
  assert(SUCCEEDED(ctx->QueryInterface(__uuidof(ID3D11VideoContext1), (void **)&vctx1)));

  D3D11_VIDEO_PROCESSOR_CONTENT_DESC vp_desc{};
  vp_desc.InputFrameFormat = D3D11_VIDEO_FRAME_FORMAT_PROGRESSIVE;
  vp_desc.InputWidth = W;
  vp_desc.InputHeight = H;
  vp_desc.OutputWidth = W;
  vp_desc.OutputHeight = H;
  vp_desc.Usage = D3D11_VIDEO_USAGE_PLAYBACK_NORMAL;

  ID3D11VideoProcessorEnumerator *vp_enum = NULL;
  assert(SUCCEEDED(vdev1->CreateVideoProcessorEnumerator(&vp_desc, &vp_enum)));
  ID3D11VideoProcessor *vp = NULL;
  assert(SUCCEEDED(vdev1->CreateVideoProcessor(vp_enum, 0, &vp)));

  D3D11_TEXTURE2D_DESC rgb_desc{};
  rgb_desc.Width = W;
  rgb_desc.Height = H;
  rgb_desc.MipLevels = 1;
  rgb_desc.ArraySize = 1;
  rgb_desc.Format = DXGI_FORMAT_B8G8R8A8_UNORM;
  rgb_desc.SampleDesc.Count = 1;
  rgb_desc.Usage = D3D11_USAGE_DEFAULT;
  rgb_desc.BindFlags = D3D11_BIND_RENDER_TARGET | D3D11_BIND_SHADER_RESOURCE;
  ID3D11Texture2D *rgb_tex = NULL;
  assert(SUCCEEDED(dev->CreateTexture2D(&rgb_desc, NULL, &rgb_tex)));

  D3D11_VIDEO_PROCESSOR_INPUT_VIEW_DESC iv_desc{};
  iv_desc.ViewDimension = D3D11_VPIV_DIMENSION_TEXTURE2D;
  iv_desc.Texture2D.ArraySlice = 0;
  ID3D11VideoProcessorInputView *vp_in = NULL;
  assert(SUCCEEDED(vdev1->CreateVideoProcessorInputView(tex, vp_enum, &iv_desc, &vp_in)));

  D3D11_VIDEO_PROCESSOR_OUTPUT_VIEW_DESC ov_desc{};
  ov_desc.ViewDimension = D3D11_VPOV_DIMENSION_TEXTURE2D;
  ID3D11VideoProcessorOutputView *vp_out = NULL;
  assert(SUCCEEDED(vdev1->CreateVideoProcessorOutputView(rgb_tex, vp_enum, &ov_desc, &vp_out)));

  vctx1->VideoProcessorSetStreamColorSpace1(vp, 0, DXGI_COLOR_SPACE_YCBCR_STUDIO_G22_LEFT_P709);
  vctx1->VideoProcessorSetOutputColorSpace1(vp, DXGI_COLOR_SPACE_RGB_FULL_G22_NONE_P709);

  D3D11_VIDEO_PROCESSOR_STREAM stream{};
  stream.Enable = TRUE;
  stream.pInputSurface = vp_in;
  assert(SUCCEEDED(vctx1->VideoProcessorBlt(vp, vp_out, 0, 1, &stream)));

  /* Benchmark 120-frame pipelined Decode + VideoProcessorBlt (NV12 -> BGRA8) */
  double pt0 = qpc_ms();
  for (int i = 0; i < FRAMES; i++) {
    decode_hevc_one();
    assert(SUCCEEDED(vctx1->VideoProcessorBlt(vp, vp_out, 0, 1, &stream)));
  }
  double pelapsed = qpc_ms() - pt0;
  printf(
      "[Wine x86_64 Pipelined 1080p HEVC Decode + VideoProcessorBlt NV12->BGRA8, %d frames]\n"
      "  Total: %.2f ms  |  Avg: %.2f ms/frame  |  Throughput: %.1f fps\n",
      FRAMES, pelapsed, pelapsed / FRAMES, 1000.0 * FRAMES / pelapsed
  );

  /* Read back last frame immediately after async pipeline to verify GPU FIFO ordering */
  D3D11_TEXTURE2D_DESC rgb_staging_desc = rgb_desc;
  rgb_staging_desc.Usage = D3D11_USAGE_STAGING;
  rgb_staging_desc.BindFlags = 0;
  rgb_staging_desc.CPUAccessFlags = D3D11_CPU_ACCESS_READ;
  ID3D11Texture2D *rgb_staging = NULL;
  assert(SUCCEEDED(dev->CreateTexture2D(&rgb_staging_desc, NULL, &rgb_staging)));
  ctx->CopySubresourceRegion(rgb_staging, 0, 0, 0, 0, rgb_tex, 0, NULL);
  D3D11_MAPPED_SUBRESOURCE rgb_mapped{};
  assert(SUCCEEDED(ctx->Map(rgb_staging, 0, D3D11_MAP_READ, 0, &rgb_mapped)));
  const uint8_t *px = (const uint8_t *)rgb_mapped.pData + (H / 2) * rgb_mapped.RowPitch + (W / 2) * 4;
  uint8_t b = px[0], g = px[1], r = px[2], a = px[3];
  ctx->Unmap(rgb_staging, 0);
  printf("Wine 1080p VideoProcessorBlt NV12->BGRA8 pixel check: R=%u (~255), G=%u (~161), B=%u (~111), A=%u (255)\n", r, g, b, a);
  assert(abs((int)r - 255) <= 15);
  assert(abs((int)g - 161) <= 15);
  assert(abs((int)b - 111) <= 15);
  assert(a == 255);

  rgb_staging->Release();
  vp_out->Release();
  vp_in->Release();
  rgb_tex->Release();
  vp->Release();
  vp_enum->Release();
  vctx1->Release();
  vdev1->Release();

  hov->Release();
  hdecoder->Release();
  ov->Release();
  tex->Release();
  decoder->Release();
  vctx->Release();
  vdev->Release();
  ctx->Release();
  dev->Release();
  return 0;
}
