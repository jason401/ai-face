// The USB line to the Mac: the IDF usb_serial_jtag driver behind the Stream calls the sketch
// used on Serial before (available/read/readBytes/print/println/printf).
// Why not Arduino's Serial (HWCDC): it moves every byte through a FreeRTOS queue in its
// interrupt and drops the rest of a packet when the queue is full; it lost 40% of a 1 MB
// burst and slowed the loop by 50% (docs/STREAMING_V3.md, stage 1). The driver fills a ring
// buffer from an interrupt on core 0 while the loop (core 1) decodes and draws: 563 KB/s
// without loss. Serial is a macro of the core (HWCDCSerial), so this object has its own name.
// Serial.begin() is called only if the driver fails (begin below): with USB Mode "Hardware
// CDC" the core leaves the peripheral alone and the driver takes it without a re-enumeration
// (checked on the board, stage 2).
#pragma once
#include <Arduino.h>
#include "driver/usb_serial_jtag.h"

class UsbPort : public Stream {
public:
  // Installs the driver from a short task on core 0 (the interrupt lands on the installing
  // core) and waits for it. rx must hold one whole picture while the board draws another.
  // No task: installed from here (core 1, slower but working). No driver: Arduino's HWCDC
  // with the same buffers, so HELLO and every command still answer (more slowly).
  // True when the driver carries the line.
  bool begin(uint32_t rx,uint32_t tx) {
    rxSize=rx; txSize=tx;
    done=xSemaphoreCreateBinary();
    if(done && xTaskCreatePinnedToCore(installTask,"usb",4096,this,configMAX_PRIORITIES-1,nullptr,0)==pdPASS)
      xSemaphoreTake(done,portMAX_DELAY);
    else install();
    if(done) { vSemaphoreDelete(done); done=nullptr; }
    if(ok) return true;
    hw=true; Serial.setRxBufferSize(rx); Serial.setTxBufferSize(tx); Serial.begin();
    return false;
  }
  int available() override {
    if(hw) return Serial.available();
    if(pos==len && ok) {
      int r=usb_serial_jtag_read_bytes(buf,sizeof buf,0);
      pos=0; len=r>0 ? r : 0;
      if(len) stalled=false;
    }
    return len-pos;
  }
  int read() override { if(hw) return Serial.read(); return available() ? buf[pos++] : -1; }
  int peek() override { if(hw) return Serial.peek(); return available() ? buf[pos] : -1; }
  // Waits up to the Stream timeout (1 s) for each piece, like Stream::readBytes.
  size_t readBytes(char *out,size_t n) override {
    if(hw) { Serial.setTimeout(getTimeout()); return Serial.readBytes(out,n); }
    size_t got=0;
    while(got<n && pos<len) out[got++]=buf[pos++];
    while(got<n && ok) {
      int r=usb_serial_jtag_read_bytes(out+got,n-got,pdMS_TO_TICKS(getTimeout()));
      if(r<=0) break;
      got+=r; stalled=false;
    }
    return got;
  }
  size_t write(uint8_t c) override { return write(&c,1); }
  // In pieces smaller than the TX ring (a bigger write is refused whole). When the Mac stops
  // reading, one write waits 100 ms; later ones drop their bytes until the Mac sends again.
  size_t write(const uint8_t *p,size_t n) override {
    if(hw) return Serial.write(p,n);
    if(!ok || !usb_serial_jtag_is_connected()) return n;
    for(size_t left=n;left;) {
      size_t k=left<txSize/2 ? left : txSize/2;
      int w=usb_serial_jtag_write_bytes(p,k,stalled ? 0 : pdMS_TO_TICKS(100));
      if(w<=0) { stalled=true; break; }
      p+=w; left-=w;
    }
    return n;
  }
  void flush() override { if(hw) Serial.flush(); else if(ok && !stalled) usb_serial_jtag_wait_tx_done(pdMS_TO_TICKS(100)); }
  explicit operator bool() const { return hw ? (bool)Serial : ok && usb_serial_jtag_is_connected(); }
private:
  void install() {
    usb_serial_jtag_driver_config_t cfg=USB_SERIAL_JTAG_DRIVER_CONFIG_DEFAULT();
    cfg.rx_buffer_size=rxSize; cfg.tx_buffer_size=txSize;
    ok=usb_serial_jtag_driver_install(&cfg)==ESP_OK;
  }
  static void installTask(void *arg) {
    UsbPort *self=(UsbPort*)arg;
    self->install();
    xSemaphoreGive(self->done);
    vTaskDelete(nullptr);
  }
  SemaphoreHandle_t done=nullptr;
  uint8_t buf[256]; int pos=0, len=0;
  uint32_t rxSize=256, txSize=256;
  volatile bool ok=false;
  bool hw=false, stalled=false;   // hw: the driver failed, Arduino's HWCDC carries the line
};
UsbPort Usb;
