// The USB line to the Mac: the IDF usb_serial_jtag driver behind the Stream calls the sketch
// used on Serial before (available/read/readBytes/print/println/printf).
// Why not Arduino's Serial (HWCDC): it moves every byte through a FreeRTOS queue in its
// interrupt and drops the rest of a packet when the queue is full; it lost 40% of a 1 MB
// burst and slowed the loop by 50% (docs/STREAMING_V3.md, stage 1). The driver fills a ring
// buffer from an interrupt on core 0 while the loop (core 1) decodes and draws: 563 KB/s
// without loss. Serial is a macro of the core (HWCDCSerial), so this object has its own name.
// Serial.begin() is never called: with USB Mode "Hardware CDC" the core leaves the peripheral
// alone and the driver takes it without a re-enumeration (checked on the board, stage 2).
#pragma once
#include <Arduino.h>
#include "driver/usb_serial_jtag.h"

class UsbPort : public Stream {
public:
  // Installs the driver from a short task on core 0 (the interrupt lands on the installing
  // core) and waits for it. rx must hold one whole picture while the board draws another.
  bool begin(uint32_t rx,uint32_t tx) {
    rxSize=rx; txSize=tx;
    done=xSemaphoreCreateBinary();
    if(!done) return false;
    xTaskCreatePinnedToCore(installTask,"usb",4096,this,configMAX_PRIORITIES-1,nullptr,0);
    xSemaphoreTake(done,portMAX_DELAY);
    vSemaphoreDelete(done); done=nullptr;
    return ok;
  }
  int available() override {
    if(pos==len && ok) {
      int r=usb_serial_jtag_read_bytes(buf,sizeof buf,0);
      pos=0; len=r>0 ? r : 0;
      if(len) stalled=false;
    }
    return len-pos;
  }
  int read() override { return available() ? buf[pos++] : -1; }
  int peek() override { return available() ? buf[pos] : -1; }
  // Waits up to the Stream timeout (1 s) for each piece, like Stream::readBytes.
  size_t readBytes(char *out,size_t n) override {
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
    if(!ok || !usb_serial_jtag_is_connected()) return n;
    for(size_t left=n;left;) {
      size_t k=left<txSize/2 ? left : txSize/2;
      int w=usb_serial_jtag_write_bytes(p,k,stalled ? 0 : pdMS_TO_TICKS(100));
      if(w<=0) { stalled=true; break; }
      p+=w; left-=w;
    }
    return n;
  }
  void flush() override { if(ok && !stalled) usb_serial_jtag_wait_tx_done(pdMS_TO_TICKS(100)); }
  explicit operator bool() const { return ok && usb_serial_jtag_is_connected(); }
private:
  static void installTask(void *arg) {
    UsbPort *self=(UsbPort*)arg;
    usb_serial_jtag_driver_config_t cfg=USB_SERIAL_JTAG_DRIVER_CONFIG_DEFAULT();
    cfg.rx_buffer_size=self->rxSize; cfg.tx_buffer_size=self->txSize;
    self->ok=usb_serial_jtag_driver_install(&cfg)==ESP_OK;
    xSemaphoreGive(self->done);
    vTaskDelete(nullptr);
  }
  SemaphoreHandle_t done=nullptr;
  uint8_t buf[256]; int pos=0, len=0;
  uint32_t rxSize=256, txSize=256;
  volatile bool ok=false;
  bool stalled=false;
};
UsbPort Usb;
