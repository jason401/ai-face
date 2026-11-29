// JPEG decode and LCD write benchmark for streaming v3, stage 2 (docs/STREAMING_V3.md).
// Receive path as chosen in stage 1: no HWCDC (Serial is never begun); a task pinned to
// core 0 installs the IDF usb_serial_jtag driver (its interrupt on core 0) and reads the
// commands. Decoding and drawing run in loop() on core 1, like the firmware will.
// Not the AI Face firmware: tools/stream_bench/decode_bench.py uploads it, measures and puts
// firmware/ESP32_Display back.
//
// Commands (one text line each):
//   PING            -> PONG core= heap_int= heap_ps= ...
//   JPEG <n> <adl>  -> GO, then the Mac sends n bytes -> OK JPEG <w>x<h> | ERR DATA | ERR JPEG <e>
//   DEC <reps>      -> lines "S <variant> <us> <us>..." (reps samples each), "C ..." (checks), END
//   LCD <reps>      -> lines "S <variant> <us>...", END (draws the last DEC's picture)
//   DUMP            -> DATA 115200, then the picture as RGB565 big-endian bytes
//   RXDEC <n>       -> GO, then the Mac sends n bytes without pause while core 1 keeps decoding
//                      the current JPEG -> lines "S ..." (only runs during which bytes came),
//                      RESULT bytes= adler= rx_us= kbps=, END
// No command for 120 s: restart (never stay unreachable).
//
// DEC variants (one whole decode each, open + header + process + close):
//   FP  full picture -> PSRAM buffer, RGB565_BE      FI  full picture -> internal RAM, BE
//   FL  full picture -> internal RAM, RGB565_LE      BB  block mode, MCU rows -> internal strip, BE
//   BL  block mode, LE                               BBI BB with the decoder's own memory forced internal
//   BW  BB + each strip written to the LCD right away (writePixels BE): decode + draw in sequence
//   BBp the process() calls of BB only (BB minus open, header and close)
// LCD variants (240×240, 80 MHz SPI, 15 strips of 16 rows from internal RAM unless said):
//   LD  drawRGBBitmap per strip (LE data)       LWL startWrite + setAddrWindow + writePixels LE
//   LWB same, writePixels bigEndian=true (BE)   LF  one writePixels BE of all 57600 pixels
//   LP  LWB with the strips read from the PSRAM picture
#include <Arduino.h>
#include <SPI.h>
#include <Adafruit_GC9A01A.h>
#include "driver/usb_serial_jtag.h"
#include "esp_heap_caps.h"
#include "esp_jpeg_dec.h"
#include "esp_jpeg_version.h"

#define TFT_BL 1     // same wiring as firmware/ESP32_Display
#define TFT_CS 2
#define TFT_DC 3
#define TFT_RST 4
#define TFT_MOSI 5
#define TFT_SCK 6
Adafruit_GC9A01A tft(TFT_CS, TFT_DC, TFT_RST);

static const int W = 240, H = 240, STRIP = 16;
static const size_t FRAME = W * H * 2, IN_MAX = 65536, RX_BUF = 40960;
static const size_t EXTMEM_DEFAULT = CONFIG_SPIRAM_MALLOC_ALWAYSINTERNAL;   // 4096 in core 3.3.12
static const int MAX_SAMPLES = 120;

static uint8_t *inbuf, *full_int, *full_ps, *strip_buf, *chunk;
static size_t in_len = 0;
static bool have_jpeg = false;

// --- results, filled by loop() (core 1), printed by the command task (core 0) -----
struct Series { const char *name; uint32_t v[MAX_SAMPLES]; int n; };
static Series series[12];
static int nseries = 0;
static Series *series_for(const char *name) {
  for (int i = 0; i < nseries; i++) if (!strcmp(series[i].name, name)) return &series[i];
  Series *s = &series[nseries++];
  s->name = name; s->n = 0;
  return s;
}
static void add(const char *name, uint32_t us) {
  Series *s = series_for(name);
  if (s->n < MAX_SAMPLES) s->v[s->n++] = us;
}
static char checks[256];

// --- output (command task only) -------------------------------------------------
static void out(const char *s, size_t n) {
  while (n) {   // pieces smaller than the 4 KB TX ring buffer: a bigger write is refused whole
    int w = usb_serial_jtag_write_bytes(s, n < 1024 ? n : 1024, pdMS_TO_TICKS(1000));
    if (w <= 0) return;
    s += w; n -= w;
  }
}
static void outs(const char *s) { out(s, strlen(s)); }
static void print_series() {
  static char line[MAX_SAMPLES * 8 + 32];
  for (int i = 0; i < nseries; i++) {
    int k = snprintf(line, sizeof line, "S %s", series[i].name);
    for (int j = 0; j < series[i].n && k < (int)sizeof line - 16; j++)
      k += snprintf(line + k, sizeof line - k, " %lu", (unsigned long)series[i].v[j]);
    line[k++] = '\n';
    out(line, k);
  }
  if (checks[0]) { outs(checks); outs("\n"); }
  outs("END\n");
  usb_serial_jtag_wait_tx_done(pdMS_TO_TICKS(1000));
}

// --- adler32 (zlib) -------------------------------------------------------------
static uint32_t ad_a, ad_b;
static void adler_reset() { ad_a = 1; ad_b = 0; }
static void adler_update(const uint8_t *p, size_t n) {
  while (n) {
    size_t k = n < 5552 ? n : 5552;
    n -= k;
    while (k--) { ad_a += *p++; ad_b += ad_a; }
    ad_a %= 65521; ad_b %= 65521;
  }
}
static uint32_t adler() { return (ad_b << 16) | ad_a; }

// --- decoding -------------------------------------------------------------------
static jpeg_error_t open_jpeg(bool block, jpeg_pixel_format_t fmt, jpeg_dec_handle_t *h,
                              jpeg_dec_io_t *io, jpeg_dec_header_info_t *info) {
  jpeg_dec_config_t cfg = DEFAULT_JPEG_DEC_CONFIG();
  cfg.output_type = fmt;
  cfg.block_enable = block;
  jpeg_error_t e = jpeg_dec_open(&cfg, h);
  if (e != JPEG_ERR_OK) return e;
  memset(io, 0, sizeof *io);
  io->inbuf = inbuf;
  io->inbuf_len = in_len;
  e = jpeg_dec_parse_header(*h, io, info);
  if (e == JPEG_ERR_OK && (info->width != W || info->height != H)) e = JPEG_ERR_UNSUPPORT_FMT;
  if (e != JPEG_ERR_OK) jpeg_dec_close(*h);
  return e;
}

static jpeg_error_t decode_full(uint8_t *dst, jpeg_pixel_format_t fmt) {
  jpeg_dec_handle_t h;
  jpeg_dec_io_t io;
  jpeg_dec_header_info_t info;
  jpeg_error_t e = open_jpeg(false, fmt, &h, &io, &info);
  if (e != JPEG_ERR_OK) return e;
  io.outbuf = dst;
  e = jpeg_dec_process(h, &io);
  jpeg_dec_close(h);
  return e;
}

// Block mode into strip_buf; draw: write each block to the LCD; cmp: compare with full_int
// (BE); process_us: time of the process() calls only. Returns rows per block (> 0) or error.
static int last_blocks = 0, last_rows = 0;
static int decode_blocks(jpeg_pixel_format_t fmt, bool draw, const uint8_t *cmp, uint32_t *process_us,
                         bool *same) {
  jpeg_dec_handle_t h;
  jpeg_dec_io_t io;
  jpeg_dec_header_info_t info;
  jpeg_error_t e = open_jpeg(true, fmt, &h, &io, &info);
  if (e != JPEG_ERR_OK) return e;
  int count = 0, len = 0;
  jpeg_dec_get_process_count(h, &count);
  jpeg_dec_get_outbuf_len(h, &len);
  if (len > W * STRIP * 2 || count <= 0) { jpeg_dec_close(h); return JPEG_ERR_NO_MEM; }
  io.outbuf = strip_buf;
  if (draw) tft.startWrite();
  int y = 0, rows = 0;
  uint32_t p_us = 0;
  if (same) *same = true;
  for (int i = 0; i < count && e == JPEG_ERR_OK; i++) {
    uint32_t t = micros();
    e = jpeg_dec_process(h, &io);
    p_us += micros() - t;
    if (e != JPEG_ERR_OK) break;
    rows = io.out_size / (W * 2);
    if (draw) {
      tft.setAddrWindow(0, y, W, rows);
      tft.writePixels((uint16_t *)strip_buf, W * rows, true, true);
    }
    if (cmp && same && memcmp(strip_buf, cmp + y * W * 2, io.out_size)) *same = false;
    y += rows;
  }
  if (draw) tft.endWrite();
  jpeg_dec_close(h);
  if (process_us) *process_us = p_us;
  last_blocks = count;
  last_rows = rows;
  if (e == JPEG_ERR_OK && y != H) e = JPEG_ERR_FAIL;
  return e == JPEG_ERR_OK ? rows : e;
}

static int dec_errors = 0;
static uint32_t timed_full(const char *name, uint8_t *dst, jpeg_pixel_format_t fmt) {
  uint32_t t = micros();
  jpeg_error_t e = decode_full(dst, fmt);
  t = micros() - t;
  if (e != JPEG_ERR_OK) { dec_errors++; return 0; }
  add(name, t);
  return t;
}
static void timed_block(const char *name, jpeg_pixel_format_t fmt, bool draw, bool internal) {
  if (internal) heap_caps_malloc_extmem_enable(256 * 1024);
  uint32_t p_us = 0, t = micros();
  int r = decode_blocks(fmt, draw, NULL, &p_us, NULL);
  t = micros() - t;
  if (internal) heap_caps_malloc_extmem_enable(EXTMEM_DEFAULT);
  if (r <= 0) { dec_errors++; return; }
  add(name, t);
  if (!strcmp(name, "BB")) add("BBp", p_us);
}

// heap the decoder takes while open (header parsed), internal and PSRAM
static void decoder_heap(bool internal, int *used_int, int *used_ps) {
  if (internal) heap_caps_malloc_extmem_enable(256 * 1024);
  size_t i0 = heap_caps_get_free_size(MALLOC_CAP_INTERNAL), p0 = heap_caps_get_free_size(MALLOC_CAP_SPIRAM);
  jpeg_dec_handle_t h;
  jpeg_dec_io_t io;
  jpeg_dec_header_info_t info;
  *used_int = *used_ps = -1;
  if (open_jpeg(true, JPEG_PIXEL_FORMAT_RGB565_BE, &h, &io, &info) == JPEG_ERR_OK) {
    *used_int = (int)(i0 - heap_caps_get_free_size(MALLOC_CAP_INTERNAL));
    *used_ps = (int)(p0 - heap_caps_get_free_size(MALLOC_CAP_SPIRAM));
    jpeg_dec_close(h);
  }
  if (internal) heap_caps_malloc_extmem_enable(EXTMEM_DEFAULT);
}

static void run_dec(int reps) {
  dec_errors = 0;
  for (int r = 0; r < reps; r++) {
    timed_full("FP", full_ps, JPEG_PIXEL_FORMAT_RGB565_BE);
    timed_full("FL", full_int, JPEG_PIXEL_FORMAT_RGB565_LE);
    timed_full("FI", full_int, JPEG_PIXEL_FORMAT_RGB565_BE);
    timed_block("BB", JPEG_PIXEL_FORMAT_RGB565_BE, false, false);
    timed_block("BL", JPEG_PIXEL_FORMAT_RGB565_LE, false, false);
    timed_block("BBI", JPEG_PIXEL_FORMAT_RGB565_BE, false, true);
    timed_block("BW", JPEG_PIXEL_FORMAT_RGB565_BE, true, false);
  }
  // checks: block output == full output, PSRAM picture == internal picture, decoder memory
  bool same = false;
  int rows = decode_blocks(JPEG_PIXEL_FORMAT_RGB565_BE, false, full_int, NULL, &same);
  int di, dp, dii, dip;
  decoder_heap(false, &di, &dp);
  decoder_heap(true, &dii, &dip);
  snprintf(checks, sizeof checks,
           "C errors=%d block_same=%d ps_same=%d blocks=%d rows=%d dec_int=%d dec_ps=%d dec_forced_int=%d dec_forced_ps=%d",
           dec_errors, rows > 0 && same, !memcmp(full_int, full_ps, FRAME), last_blocks, last_rows,
           di, dp, dii, dip);
}

// --- LCD ------------------------------------------------------------------------
static void swap_bytes(uint8_t *p, size_t n) {
  for (size_t i = 0; i + 1 < n; i += 2) { uint8_t t = p[i]; p[i] = p[i + 1]; p[i + 1] = t; }
}
static void write_strips(const uint8_t *src, bool big_endian) {
  tft.startWrite();
  for (int y = 0; y < H; y += STRIP) {
    tft.setAddrWindow(0, y, W, STRIP);
    tft.writePixels((uint16_t *)(src + y * W * 2), W * STRIP, true, big_endian);
  }
  tft.endWrite();
}
static void run_lcd(int reps) {
  for (int r = 0; r < reps; r++) {
    uint32_t t = micros();
    write_strips(full_int, true);
    add("LWB", micros() - t);
    t = micros();
    write_strips(full_ps, true);
    add("LP", micros() - t);
    t = micros();
    tft.startWrite();
    tft.setAddrWindow(0, 0, W, H);
    tft.writePixels((uint16_t *)full_int, W * H, true, true);
    tft.endWrite();
    add("LF", micros() - t);
    swap_bytes(full_int, FRAME);   // LE for the next two (untimed)
    t = micros();
    write_strips(full_int, false);
    add("LWL", micros() - t);
    t = micros();
    for (int y = 0; y < H; y += STRIP) tft.drawRGBBitmap(0, y, (uint16_t *)(full_int + y * W * 2), W, STRIP);
    add("LD", micros() - t);
    swap_bytes(full_int, FRAME);
  }
  checks[0] = 0;
}

// --- decoding while USB receives (core 1), runs only count while bytes come ------
static volatile bool rx_on = false;
static volatile uint32_t rx_last_us = 0;
static void run_rx_dec() {
  dec_errors = 0;
  while (rx_on) {
    for (int k = 0; k < 3 && rx_on; k++) {
      uint32_t start = micros(), t = 0;
      jpeg_error_t e = JPEG_ERR_OK;
      int r = 1;
      const char *name = k == 0 ? "BB" : k == 1 ? "FP" : "BW";
      if (k == 1) e = decode_full(full_ps, JPEG_PIXEL_FORMAT_RGB565_BE);
      else r = decode_blocks(JPEG_PIXEL_FORMAT_RGB565_BE, k == 2, NULL, NULL, NULL);
      t = micros() - start;
      if (e != JPEG_ERR_OK || r <= 0) { dec_errors++; continue; }
      if ((int32_t)(rx_last_us - start) >= 0) add(name, t);   // bytes arrived during this run
    }
  }
}

// --- jobs: the command task hands work to loop() and waits ------------------------
enum { JOB_NONE, JOB_DEC, JOB_LCD, JOB_RX };
static volatile int job = JOB_NONE, job_reps = 0;
static SemaphoreHandle_t job_done;
static void run_job(int kind, int reps) {
  nseries = 0;
  checks[0] = 0;
  job_reps = reps;
  job = kind;
  xSemaphoreTake(job_done, portMAX_DELAY);
}

// --- commands (core 0) ------------------------------------------------------------
static bool read_exact(uint8_t *dst, size_t n, uint32_t timeout_ms) {
  size_t got = 0;
  while (got < n) {
    int r = usb_serial_jtag_read_bytes(dst + got, n - got, pdMS_TO_TICKS(timeout_ms));
    if (r <= 0) return false;
    got += r;
  }
  return true;
}

static void cmd_jpeg(unsigned long n, unsigned long want_adler) {
  outs("GO\n");
  have_jpeg = false;
  if (!read_exact(inbuf, n, 3000)) { outs("ERR DATA\n"); return; }
  adler_reset();
  adler_update(inbuf, n);
  if (adler() != want_adler) { outs("ERR DATA\n"); return; }
  in_len = n;
  jpeg_dec_handle_t h;
  jpeg_dec_io_t io;
  jpeg_dec_header_info_t info;
  jpeg_error_t e = open_jpeg(false, JPEG_PIXEL_FORMAT_RGB565_BE, &h, &io, &info);
  char line[48];
  if (e != JPEG_ERR_OK) {
    snprintf(line, sizeof line, "ERR JPEG %d\n", e);
  } else {
    jpeg_dec_close(h);
    have_jpeg = true;
    snprintf(line, sizeof line, "OK JPEG %ux%u\n", info.width, info.height);
  }
  outs(line);
}

static void cmd_rxdec(unsigned long n) {
  outs("GO\n");
  nseries = 0;
  checks[0] = 0;
  adler_reset();
  rx_last_us = micros() - 1000000;
  rx_on = true;
  job = JOB_RX;
  size_t got = 0;
  uint32_t t0 = 0, t1 = 0;
  while (got < n) {
    size_t want = n - got < 4096 ? n - got : 4096;
    int r = usb_serial_jtag_read_bytes(chunk, want, pdMS_TO_TICKS(3000));
    if (r <= 0) break;
    if (!got) t0 = micros();
    adler_update(chunk, r);
    got += r;
    rx_last_us = t1 = micros();
  }
  rx_on = false;
  xSemaphoreTake(job_done, portMAX_DELAY);
  uint32_t rx_us = got ? t1 - t0 : 0;
  snprintf(checks, sizeof checks, "RESULT bytes=%u adler=%08lx rx_us=%lu kbps=%lu errors=%d", (unsigned)got,
           (unsigned long)adler(), (unsigned long)rx_us,
           (unsigned long)(rx_us ? (uint64_t)got * 1000000 / 1024 / rx_us : 0), dec_errors);
  print_series();
}

static void handle(char *cmd) {
  unsigned long n = 0, a = 0;
  char line[160];
  if (!strcmp(cmd, "PING")) {
    snprintf(line, sizeof line, "PONG core=%d heap_int=%u largest_int=%u heap_ps=%u cpu_mhz=%lu jpeg=%s\n",
             xPortGetCoreID(), (unsigned)heap_caps_get_free_size(MALLOC_CAP_INTERNAL),
             (unsigned)heap_caps_get_largest_free_block(MALLOC_CAP_INTERNAL),
             (unsigned)heap_caps_get_free_size(MALLOC_CAP_SPIRAM), (unsigned long)getCpuFrequencyMhz(),
             ESP_JPEG_VERION);
    outs(line);
  } else if (sscanf(cmd, "JPEG %lu %lx", &n, &a) == 2 && n > 0 && n <= IN_MAX) {
    cmd_jpeg(n, a);
  } else if (sscanf(cmd, "DEC %lu", &n) == 1 && have_jpeg && n > 0 && n * 2 <= MAX_SAMPLES) {
    run_job(JOB_DEC, n);
    print_series();
  } else if (sscanf(cmd, "LCD %lu", &n) == 1 && have_jpeg && n > 0 && n <= MAX_SAMPLES) {
    run_job(JOB_LCD, n);
    print_series();
  } else if (!strcmp(cmd, "DUMP") && have_jpeg) {
    outs("DATA 115200\n");
    out((const char *)full_int, FRAME);
    usb_serial_jtag_wait_tx_done(pdMS_TO_TICKS(3000));
  } else if (sscanf(cmd, "RXDEC %lu", &n) == 1 && have_jpeg && n > 0) {
    cmd_rxdec(n);
  } else {
    outs("ERR COMMAND\n");
  }
}

static void cmd_task(void *) {
  usb_serial_jtag_driver_config_t cfg = USB_SERIAL_JTAG_DRIVER_CONFIG_DEFAULT();
  cfg.rx_buffer_size = RX_BUF;
  cfg.tx_buffer_size = 4096;
  if (usb_serial_jtag_driver_install(&cfg) != ESP_OK) esp_restart();
  uint32_t last_cmd = millis();
  char line[64];
  size_t len = 0;
  for (;;) {
    uint8_t c;
    if (usb_serial_jtag_read_bytes(&c, 1, pdMS_TO_TICKS(1000)) <= 0) {
      if (millis() - last_cmd > 120000) esp_restart();
      continue;
    }
    if (c == '\n' || c == '\r') {
      if (!len) continue;
      line[len] = 0;
      len = 0;
      handle(line);
      last_cmd = millis();
    } else if (len < sizeof line - 1) {
      line[len++] = c;
    }
  }
}

void setup() {
  // no Serial.begin(): with USB Mode "Hardware CDC" the core leaves the Serial/JTAG
  // peripheral to us, and the IDF driver takes it without a re-enumeration
  SPI.begin(TFT_SCK, -1, TFT_MOSI, TFT_CS);
  pinMode(TFT_BL, OUTPUT);
  digitalWrite(TFT_BL, HIGH);
  tft.begin(80000000);   // 80 MHz like the firmware
  tft.setRotation(0);
  tft.fillScreen(GC9A01A_BLACK);
  inbuf = (uint8_t *)heap_caps_malloc(IN_MAX, MALLOC_CAP_INTERNAL | MALLOC_CAP_8BIT);
  full_int = (uint8_t *)heap_caps_aligned_alloc(16, FRAME, MALLOC_CAP_INTERNAL | MALLOC_CAP_8BIT);
  full_ps = (uint8_t *)heap_caps_aligned_alloc(16, FRAME, MALLOC_CAP_SPIRAM | MALLOC_CAP_8BIT);
  strip_buf = (uint8_t *)heap_caps_aligned_alloc(16, W * STRIP * 2, MALLOC_CAP_INTERNAL | MALLOC_CAP_8BIT);
  chunk = (uint8_t *)heap_caps_malloc(4096, MALLOC_CAP_INTERNAL | MALLOC_CAP_8BIT);
  if (!inbuf || !full_int || !full_ps || !strip_buf || !chunk) {
    tft.fillScreen(GC9A01A_RED);   // out of memory: visible, and no command task
    return;
  }
  job_done = xSemaphoreCreateBinary();
  xTaskCreatePinnedToCore(cmd_task, "cmd", 8192, NULL, 5, NULL, 0);
}

void loop() {
  int kind = job;
  if (kind == JOB_NONE) { delay(1); return; }
  if (kind == JOB_DEC) run_dec(job_reps);
  else if (kind == JOB_LCD) run_lcd(job_reps);
  else if (kind == JOB_RX) run_rx_dec();
  job = JOB_NONE;
  xSemaphoreGive(job_done);
}
