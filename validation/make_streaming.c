// Produces a streaming-mode (multi AC histogram set) VarDCT file with the
// libjxl public API: JXL_ENC_FRAME_SETTING_BUFFERING=2 forces the streaming
// encoder for any image with > 8 groups, which writes
// `num_histograms = num_dc_groups` AC histogram sets and per-group histogram
// selectors (the dec_group.cc ctx_offset path).
//
// Build: g++ -O2 -o make_streaming make_streaming.c \
//   -I<libjxl>/lib/include -I<libjxl>/build/lib/include \
//   -L<libjxl>/build/lib -ljxl
#include <jxl/encode.h>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <cmath>
#include <vector>

int main(int argc, char** argv) {
  if (argc < 3) {
    fprintf(stderr, "usage: %s out.jxl [buffering] [effort]\n", argv[0]);
    return 1;
  }
  const char* out_path = argv[1];
  int buffering = argc > 2 ? atoi(argv[2]) : 2;
  int effort = argc > 3 ? atoi(argv[3]) : 7;
  const size_t w = 3000, h = 2200;
  std::vector<uint8_t> pixels(w * h * 3);
  for (size_t y = 0; y < h; y++) {
    for (size_t x = 0; x < w; x++) {
      uint8_t* p = &pixels[(y * w + x) * 3];
      p[0] = (uint8_t)std::min(255.0, 100 + 60 * std::sin(x / 70.0) + 20 * std::sin(y / 13.0));
      p[1] = (uint8_t)std::min(255.0, 120 + 50 * std::cos(y / 33.0));
      p[2] = (uint8_t)std::min(255.0, 90 + 40 * std::sin((x + y) / 100.0));
    }
  }

  JxlEncoder* enc = JxlEncoderCreate(nullptr);
  JxlBasicInfo info;
  JxlEncoderInitBasicInfo(&info);
  info.num_color_channels = 3;
  info.xsize = w;
  info.ysize = h;
  info.bits_per_sample = 8;
  info.uses_original_profile = JXL_FALSE;
  if (JxlEncoderSetBasicInfo(enc, &info) != JXL_ENC_SUCCESS) return 2;
  JxlColorEncoding color;
  JxlColorEncodingSetToSRGB(&color, JXL_FALSE);
  if (JxlEncoderSetColorEncoding(enc, &color) != JXL_ENC_SUCCESS) return 2;

  JxlEncoderFrameSettings* settings = JxlEncoderFrameSettingsCreate(enc, nullptr);
  JxlEncoderFrameSettingsSetOption(settings, JXL_ENC_FRAME_SETTING_EFFORT, effort);
  JxlEncoderFrameSettingsSetOption(settings, JXL_ENC_FRAME_SETTING_BUFFERING, buffering);
  JxlEncoderFrameSettingsSetOption(settings, JXL_ENC_FRAME_SETTING_USE_FULL_IMAGE_HEURISTICS, 0);
  JxlEncoderSetFrameDistance(settings, 1.0f);
  JxlEncoderFrameSettingsSetOption(settings, JXL_ENC_FRAME_SETTING_PATCHES, 0);

  JxlPixelFormat fmt = {3, JXL_TYPE_UINT8, JXL_NATIVE_ENDIAN, 0};
  if (JxlEncoderAddImageFrame(settings, &fmt, pixels.data(), pixels.size()) != JXL_ENC_SUCCESS) {
    fprintf(stderr, "add frame failed\n");
    return 2;
  }
  JxlEncoderCloseInput(enc);
  std::vector<uint8_t> out;
  out.resize(4096);
  uint8_t* next = out.data();
  size_t avail = out.size();
  for (;;) {
    JxlEncoderStatus st = JxlEncoderProcessOutput(enc, &next, &avail);
    if (st == JXL_ENC_ERROR) {
      fprintf(stderr, "process output failed\n");
      return 2;
    }
    if (st == JXL_ENC_SUCCESS) break;
    size_t used = next - out.data();
    out.resize(out.size() * 2);
    next = out.data() + used;
    avail = out.size() - used;
  }
  FILE* f = fopen(out_path, "wb");
  fwrite(out.data(), 1, next - out.data(), f);
  fclose(f);
  JxlEncoderDestroy(enc);
  fprintf(stderr, "wrote %zu bytes\n", (size_t)(next - out.data()));
  return 0;
}
