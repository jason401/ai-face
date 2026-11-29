// USB receive benchmark for streaming v3, stage 1 (docs/STREAMING_V3.md).
// Measures how fast the board takes bytes from the Mac with no acks, two ways:
//   A: Arduino HWCDC (`Serial`), 40 KB receive queue, chunk reads in loop() (core 1).
//   B: Serial.end(), then the IDF usb_serial_jtag driver (40 KB ring buffer) installed by a
//      task pinned to core 0, so its interrupt runs on core 0 (replies go through it too).
// "busy" runs a ~12 ms dummy computation over and over on core 1 while bytes arrive and
// reports how much longer one run took than with no USB traffic.
// Not the AI Face firmware: tools/stream_bench/usb_bench.py uploads it, measures and puts
// firmware/ESP32_Display back.
//
// Commands (one text line each, replies are one line):
//   PING             -> PONG mode=A|B
//   BENCH <n> <0|1>  -> GO, then the Mac sends n bytes, then
//                       RESULT mode= busy= bytes= adler= rx_us= kbps= base_us= busy_us= runs= lost_wait=
//   MODEB            -> OK MODEB, then the USB device re-enumerates in mode B
//                       (back to A after 60 s without a command, by restarting)
#include <Arduino.h>
#include "driver/usb_serial_jtag.h"
#include "hal/usb_serial_jtag_ll.h"
#include "soc/gpio_struct.h"
#include "esp_system.h"

static const size_t RX_BUF = 40960;
static const uint32_t IDLE_TIMEOUT_US = 3000000;   // no byte for 3 s: give up, report what came

static volatile char mode = 'A';
static uint8_t chunk[4096];

// --- adler32 (zlib) ---------------------------------------------------------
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

// --- dummy work: integer math over an 8 KB table, calibrated to ~12 ms ------
static uint32_t table[2048];
static uint32_t work_loops = 1;
static volatile uint32_t sink;
static void work() {
  uint32_t x = 2463534242u;
  for (uint32_t i = 0; i < work_loops; i++) {
    x ^= x << 13; x ^= x >> 17; x ^= x << 5;
    table[x & 2047] += x;
  }
  sink = x;
}
static uint32_t timed_work() { uint32_t t = micros(); work(); return micros() - t; }
static void calibrate() {
  work_loops = 20000;
  uint32_t t = timed_work();
  work_loops = (uint32_t)((uint64_t)work_loops * 12000 / (t ? t : 1));
}
static uint32_t base_work_us() {   // average of 5 runs with no USB traffic
  uint32_t sum = 0;
  for (int i = 0; i < 5; i++) sum += timed_work();
  return sum / 5;
}

// --- output -----------------------------------------------------------------
static void out(const char *s) {
  if (mode == 'A') {
    Serial.print(s);
    Serial.flush();
  } else {
    usb_serial_jtag_write_bytes(s, strlen(s), pdMS_TO_TICKS(500));
    usb_serial_jtag_wait_tx_done(pdMS_TO_TICKS(500));
  }
}

static void report(int busy, uint32_t n, uint32_t got, uint32_t rx_us, uint32_t base_us,
                   uint64_t busy_sum, uint32_t runs) {
  char line[256];
  uint32_t kbps = rx_us ? (uint32_t)((uint64_t)got * 1000000 / 1024 / rx_us) : 0;
  snprintf(line, sizeof line,
           "RESULT mode=%c busy=%d want=%lu bytes=%lu adler=%08lx rx_us=%lu kbps=%lu base_us=%lu busy_us=%lu runs=%lu\n",
           mode, busy, (unsigned long)n, (unsigned long)got, (unsigned long)((ad_b << 16) | ad_a),
           (unsigned long)rx_us, (unsigned long)kbps, (unsigned long)base_us,
           (unsigned long)(runs ? busy_sum / runs : 0), (unsigned long)runs);
  out(line);
}

// --- mode A: HWCDC, everything in loop() ------------------------------------
static size_t a_line_len = 0;
static char a_line[64];

static void bench_a(uint32_t n, int busy) {
  uint32_t base_us = busy ? base_work_us() : 0;
  adler_reset();
  out("GO\n");
  uint32_t got = 0, t0 = 0, t1 = 0, last = micros(), runs = 0, work_us = 0;
  uint64_t busy_sum = 0;
  while (got < n) {
    if (busy && got) work_us = timed_work();   // like decoding a frame while the next one arrives
    int avail = Serial.available();
    if (avail <= 0) {   // nothing came during this run: it does not count (sender done or stuck)
      work_us = 0;
      if (micros() - last > IDLE_TIMEOUT_US) break;
      continue;
    }
    if (work_us) {
      busy_sum += work_us;
      runs++;
      work_us = 0;
    }
    while (avail > 0 && got < n) {
      size_t want = min((size_t)avail, sizeof chunk);
      want = min(want, (size_t)(n - got));
      size_t r = Serial.read(chunk, want);
      if (!r) break;
      if (!got) t0 = micros();
      adler_update(chunk, r);
      got += r;
      avail -= r;
      last = t1 = micros();
    }
  }
  report(busy, n, got, got ? t1 - t0 : 0, base_us, busy_sum, runs);
}

// --- mode B: IDF driver, reader task on core 0, dummy work in loop() (core 1) --
static volatile bool b_busy_on = false, b_busy_idle = true;
static volatile uint64_t b_busy_sum = 0;
static volatile uint32_t b_busy_runs = 0;
static volatile uint32_t b_last_cmd_ms = 0;
static volatile uint32_t b_last_rx_us = 0;   // when the reader last got bytes (busy runs count only then)

static void handle(char *cmd);

static volatile bool b_base_runs = false;   // true while bench_b() takes the 5 runs with no traffic
static bool bench_rx_seen(uint32_t start) {
  return b_base_runs || (int32_t)(b_last_rx_us - start) >= 0;
}

static void bench_b(uint32_t n, int busy) {
  uint32_t base_us = 0;
  if (busy) {   // base measured on core 1 too, so both numbers come from the same core
    b_busy_sum = 0; b_busy_runs = 0;
    b_base_runs = true;
    b_busy_on = true;   // 5 runs with no USB traffic yet
    while (b_busy_runs < 5) vTaskDelay(1);
    b_busy_on = false;
    while (!b_busy_idle) vTaskDelay(1);
    b_base_runs = false;
    base_us = b_busy_sum / b_busy_runs;
    b_busy_sum = 0; b_busy_runs = 0;
  }
  adler_reset();
  out("GO\n");
  uint32_t got = 0, t0 = 0, t1 = 0;
  while (got < n) {
    size_t want = min(sizeof chunk, (size_t)(n - got));
    int r = usb_serial_jtag_read_bytes(chunk, want, pdMS_TO_TICKS(IDLE_TIMEOUT_US / 1000));
    if (r <= 0) break;
    if (!got) {
      t0 = micros();
      if (busy) b_busy_on = true;
    }
    adler_update(chunk, r);
    got += r;
    b_last_rx_us = t1 = micros();
  }
  b_busy_on = false;
  while (!b_busy_idle) vTaskDelay(1);
  report(busy, n, got, got ? t1 - t0 : 0, base_us, b_busy_sum, b_busy_runs);
}

static void task_b(void *) {
  usb_serial_jtag_driver_config_t cfg = USB_SERIAL_JTAG_DRIVER_CONFIG_DEFAULT();
  cfg.rx_buffer_size = RX_BUF;
  cfg.tx_buffer_size = 1024;
  esp_err_t err = usb_serial_jtag_driver_install(&cfg);
  if (err != ESP_OK) esp_restart();
  b_last_cmd_ms = millis();
  char line[64];
  size_t len = 0;
  for (;;) {
    uint8_t c;
    int r = usb_serial_jtag_read_bytes(&c, 1, pdMS_TO_TICKS(1000));
    if (r <= 0) {
      if (millis() - b_last_cmd_ms > 60000) esp_restart();   // never stay unreachable
      continue;
    }
    if (c == '\n' || c == '\r') {
      if (!len) continue;
      line[len] = 0;
      len = 0;
      b_last_cmd_ms = millis();
      handle(line);
      b_last_cmd_ms = millis();
    } else if (len < sizeof line - 1) {
      line[len++] = c;
    }
  }
}

static void switch_to_b() {
  out("OK MODEB\n");
  delay(50);
  mode = 'B';
  Serial.end();
  // Serial.end() turns D-/D+ into GPIOs driven low (the host sees a disconnect) and switches
  // the USB pads off. Give the pins back to the USB PHY the way HWCDC::begin() sets it up.
  GPIO.enable_w1tc = (1UL << USB_INT_PHY0_DM_GPIO_NUM) | (1UL << USB_INT_PHY0_DP_GPIO_NUM);
  USB_SERIAL_JTAG.conf0.phy_sel = 0;
  USB_SERIAL_JTAG.conf0.pad_pull_override = 0;
  USB_SERIAL_JTAG.conf0.dp_pullup = 1;
  USB_SERIAL_JTAG.conf0.usb_pad_enable = 1;
  xTaskCreatePinnedToCore(task_b, "usb_rx_b", 8192, NULL, 5, NULL, 0);
}

// --- commands -----------------------------------------------------------------
static void handle(char *cmd) {
  unsigned long n = 0;
  int busy = 0;
  if (!strcmp(cmd, "PING")) {
    char line[48];
    snprintf(line, sizeof line, "PONG mode=%c core=%d loops=%lu\n", mode, xPortGetCoreID(),
             (unsigned long)work_loops);
    out(line);
  } else if (sscanf(cmd, "BENCH %lu %d", &n, &busy) == 2 && n > 0 && n <= 16UL * 1024 * 1024) {
    if (mode == 'A') bench_a(n, busy); else bench_b(n, busy);
  } else if (!strcmp(cmd, "MODEB") && mode == 'A') {
    switch_to_b();
  } else {
    out("ERR COMMAND\n");
  }
}

void setup() {
  Serial.setRxBufferSize(RX_BUF);
  Serial.begin(115200);
  calibrate();
}

void loop() {
  if (mode == 'A') {
    while (Serial.available()) {
      int c = Serial.read();
      if (c == '\n' || c == '\r') {
        if (!a_line_len) continue;
        a_line[a_line_len] = 0;
        a_line_len = 0;
        handle(a_line);
        if (mode == 'B') return;
      } else if (a_line_len < sizeof a_line - 1) {
        a_line[a_line_len++] = (char)c;
      }
    }
    return;
  }
  // mode B: core 1 only runs the dummy work when asked
  if (b_busy_on) {
    b_busy_idle = false;
    while (b_busy_on) {
      uint32_t start = micros();
      uint32_t us = timed_work();
      // like mode A: a run during which no byte came (sender done or stuck, or the 5 base
      // runs before GO) is left out of the receive numbers
      if (bench_rx_seen(start)) {
        b_busy_sum += us;
        b_busy_runs++;
      }
    }
    b_busy_idle = true;
  }
  delay(1);
}
