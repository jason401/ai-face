// Host-side stand-ins for Arduino/Adafruit APIs used by ESP32_Display.ino (compile + logic test only).
#pragma once
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <cmath>
#include <cstdlib>
#include <cstdarg>
#include <string>
#include <map>
#include <vector>
#include <algorithm>
#include <cassert>
using std::min; using std::max;
#define PI 3.14159265358979f
#define DEG_TO_RAD 0.017453292519943295f
#define RAD_TO_DEG 57.29577951308232f
template<class T,class L,class H> T constrain(T x,L lo,H hi){return x<lo?lo:(x>hi?hi:x);}
extern uint32_t fakeMillis;
inline uint32_t millis(){return fakeMillis;}
inline uint32_t micros(){return fakeMillis*1000u;}
inline void delay(uint32_t ms){fakeMillis+=ms;}
// The USB line (firmware/ESP32_Display/usb_port.h on the board).
struct FakeSerial {
  std::string in, out;
  uint32_t rx=0;   // receive buffer size the firmware asked for
  bool begin(uint32_t r,uint32_t){rx=r; return true;}
  int available(){return (int)in.size();}
  char read(){char c=in[0]; in.erase(0,1); return c;}
  void println(const char*s){out+=s; out+="\r\n";}
  size_t readBytes(char*b,size_t n){size_t k=min(n,in.size());memcpy(b,in.data(),k);in.erase(0,k);return k;}
  int printf(const char*f,...){char b[256];va_list a;va_start(a,f);int n=vsnprintf(b,sizeof b,f,a);va_end(a);out+=b;return n;}
  explicit operator bool() const {return true;}
};
extern FakeSerial Usb;
#define OUTPUT 1
#define LOW 0
#define HIGH 1
inline void pinMode(int,int){}
inline int lastDuty=-1;   // backlight level the firmware asked for
inline bool ledcAttach(int,uint32_t,int){return true;}
inline void ledcWrite(int,uint32_t d){lastDuty=(int)d;}
inline void digitalWrite(int,int){}
// A CST816-style touch chip: id at 0xA7, finger count at 0x02, then X and Y (12 bits each).
// id 0 = no chip (every transfer fails).
struct FakeWire {
  uint8_t id=0, reg=0; bool down=false; int x=0, y=0;
  std::vector<uint8_t> tx, rx; size_t pos=0;
  void begin(int,int,uint32_t){}
  void beginTransmission(uint8_t){tx.clear();}
  void write(uint8_t b){tx.push_back(b);}
  uint8_t endTransmission(bool=true){if(!id) return 2; if(!tx.empty()) reg=tx[0]; return 0;}
  uint8_t value(int r){ if(r==0xA7) return id; if(r==2) return down?1:0; if(r==3) return (x>>8)&15;
    if(r==4) return x&255; if(r==5) return (y>>8)&15; if(r==6) return y&255; return 0; }
  int requestFrom(int,int n){if(!id) return 0; rx.clear(); pos=0; for(int i=0;i<n;i++) rx.push_back(value(reg+i)); return n;}
  int read(){return rx[pos++];}
};
extern FakeWire Wire;
struct FakeESP { uint32_t getPsramSize(){return 8u<<20;} uint32_t getFreeHeap(){return 200000;} };
static FakeESP ESP;
inline bool psramFound(){return true;}
inline void heap_caps_malloc_extmem_enable(size_t){}
#define MALLOC_CAP_8BIT 4
#define MALLOC_CAP_SPIRAM 1024
#define MALLOC_CAP_INTERNAL 2048
#define MALLOC_CAP_DMA 4096
inline size_t fakeInternalFree=200000;   // what heap_caps_get_free_size(MALLOC_CAP_INTERNAL) says
inline int lastJpegCaps=0;               // caps of the last 32 KB allocation
inline size_t heap_caps_get_free_size(uint32_t){return fakeInternalFree;}
inline bool fakeNoHeapCaps=false;      // heap_caps_* allocations fail (the JPEG buffers)
inline void *heap_caps_malloc(size_t n,uint32_t caps){if(fakeNoHeapCaps) return nullptr; if(n==32768) lastJpegCaps=caps; return malloc(n);}
inline void *heap_caps_aligned_alloc(size_t a,size_t n,uint32_t){if(fakeNoHeapCaps) return nullptr; return aligned_alloc(a,(n+a-1)/a*a);}
typedef enum { ESP_LOG_NONE, ESP_LOG_ERROR } esp_log_level_t;
inline void esp_log_level_set(const char*,esp_log_level_t){}

// esp_new_jpeg stand-in. A fake "JPEG": FF D8 'S' <width lo hi> <height lo hi> <color lo hi>
// <strip that fails, FF = none>; it decodes to one color in 16-row strips ('E' instead of 'S':
// 8-row strips, like 4:4:4). Anything else is refused by the header, like a real decoder.
typedef enum { JPEG_ERR_OK=0, JPEG_ERR_FAIL=-1, JPEG_ERR_BAD_DATA=-5, JPEG_ERR_UNSUPPORT_FMT=-6 } jpeg_error_t;
typedef enum { JPEG_PIXEL_FORMAT_RGB565_LE=1, JPEG_PIXEL_FORMAT_RGB565_BE=2 } jpeg_pixel_format_t;
struct jpeg_resolution_t { uint16_t width, height; };
struct jpeg_dec_config_t { jpeg_pixel_format_t output_type; jpeg_resolution_t scale, clipper; int rotate; bool block_enable; };
#define DEFAULT_JPEG_DEC_CONFIG() jpeg_dec_config_t{JPEG_PIXEL_FORMAT_RGB565_LE,{0,0},{0,0},0,false}
struct jpeg_dec_header_info_t { uint16_t width, height; };
struct jpeg_dec_io_t { uint8_t *inbuf; int inbuf_len, inbuf_remain; uint8_t *outbuf; int out_size; };
struct FakeJpeg { jpeg_dec_config_t cfg; int w=0, h=0, rows=16, strip=0, fail=255; uint16_t color=0; };
typedef FakeJpeg *jpeg_dec_handle_t;
inline int jpegOpen=0, jpegDecoded=0;   // handles open now; pictures decoded to the end
inline jpeg_error_t jpeg_dec_open(jpeg_dec_config_t *c,jpeg_dec_handle_t *h){*h=new FakeJpeg; (*h)->cfg=*c; jpegOpen++; return JPEG_ERR_OK;}
inline jpeg_error_t jpeg_dec_close(jpeg_dec_handle_t h){delete h; jpegOpen--; return JPEG_ERR_OK;}
inline jpeg_error_t jpeg_dec_parse_header(jpeg_dec_handle_t h,jpeg_dec_io_t *io,jpeg_dec_header_info_t *info){
  const uint8_t *p=io->inbuf;
  if(io->inbuf_len<10 || p[0]!=0xFF || p[1]!=0xD8 || (p[2]!='S' && p[2]!='E')) return JPEG_ERR_BAD_DATA;
  h->rows=p[2]=='S' ? 16 : 8;
  h->w=p[3]|p[4]<<8; h->h=p[5]|p[6]<<8; h->color=p[7]|p[8]<<8; h->fail=p[9];
  if(!h->cfg.block_enable || h->cfg.output_type!=JPEG_PIXEL_FORMAT_RGB565_BE || h->h%h->rows) return JPEG_ERR_UNSUPPORT_FMT;
  info->width=h->w; info->height=h->h; return JPEG_ERR_OK;}
inline jpeg_error_t jpeg_dec_get_process_count(jpeg_dec_handle_t h,int *n){*n=h->h/h->rows; return JPEG_ERR_OK;}
inline jpeg_error_t jpeg_dec_get_outbuf_len(jpeg_dec_handle_t h,int *n){*n=h->w*h->rows*2; return JPEG_ERR_OK;}
inline jpeg_error_t jpeg_dec_process(jpeg_dec_handle_t h,jpeg_dec_io_t *io){
  if(((uintptr_t)io->outbuf&15) || h->strip>=h->h/h->rows) return JPEG_ERR_FAIL;
  if(h->strip==h->fail) return JPEG_ERR_BAD_DATA;
  for(int i=0;i<h->w*h->rows;i++){io->outbuf[2*i]=h->color>>8; io->outbuf[2*i+1]=h->color&255;}   // big-endian
  io->out_size=h->w*h->rows*2; if(++h->strip==h->h/h->rows) jpegDecoded++; return JPEG_ERR_OK;}
inline bool fakeDmaBus=false;
struct FakeSPI {
  bool started=false;
  bool begin(int,int,int,int){assert(!fakeDmaBus); return started=true;}
  void end(){started=false;}
};
extern FakeSPI SPI;
struct Adafruit_GFX {
  long pixels=0, tris=0;
  // Only the face canvas really rasterizes (so tests can look at it); the LCD just counts.
  bool raster=false; int W=240, H=240;
  virtual ~Adafruit_GFX(){}
  virtual void px(int,int,uint16_t){}
  void span(int x0,int x1,int y,uint16_t c){ if(x0>x1) std::swap(x0,x1); for(int x=x0;x<=x1;x++) px(x,y,c); }
  void fillTriangle(int x0,int y0,int x1,int y1,int x2,int y2,uint16_t c){tris++; if(!raster) return;
    int a=min(x0,min(x1,x2)), b=max(x0,max(x1,x2)), p=min(y0,min(y1,y2)), q=max(y0,max(y1,y2));
    auto e=[](int ax,int ay,int bx,int by,float x,float y){return (bx-ax)*(y-ay)-(by-ay)*(x-ax);};
    for(int y=p;y<=q;y++) for(int x=a;x<=b;x++){ float fx=x+0.5f, fy=y+0.5f;
      float w0=e(x1,y1,x2,y2,fx,fy), w1=e(x2,y2,x0,y0,fx,fy), w2=e(x0,y0,x1,y1,fx,fy);
      if((w0>=0&&w1>=0&&w2>=0)||(w0<=0&&w1<=0&&w2<=0)) px(x,y,c);} }
  void fillRect(int x,int y,int w,int h,uint16_t c){pixels++; if(!raster) return; for(int j=0;j<h;j++) for(int i=0;i<w;i++) px(x+i,y+j,c);}
  void fillRoundRect(int x,int y,int w,int h,int r,uint16_t c){pixels++; if(!raster) return;
    for(int j=0;j<h;j++) for(int i=0;i<w;i++){ int dx=i<r?r-i:(i>=w-r?i-(w-r-1):0), dy=j<r?r-j:(j>=h-r?j-(h-r-1):0); if(dx*dx+dy*dy<=r*r+r) px(x+i,y+j,c);} }
  void fillCircle(int cx,int cy,int r,uint16_t c){pixels++; if(!raster) return; for(int j=-r;j<=r;j++) for(int i=-r;i<=r;i++) if(i*i+j*j<=r*r+r) px(cx+i,cy+j,c);}
  void drawLine(int x0,int y0,int x1,int y1,uint16_t c){pixels++; if(!raster) return;
    int dx=abs(x1-x0), sx=x0<x1?1:-1, dy=-abs(y1-y0), sy=y0<y1?1:-1, err=dx+dy;
    for(;;){ px(x0,y0,c); if(x0==x1&&y0==y1) break; int e2=2*err; if(e2>=dy){err+=dy;x0+=sx;} if(e2<=dx){err+=dx;y0+=sy;} } }
  void drawCircle(int,int,int,uint16_t){pixels++;}
  void fillScreen(uint16_t c){pixels++; if(raster) for(int j=0;j<H;j++) for(int i=0;i<W;i++) px(i,j,c);}
  void setTextSize(int){} void setTextColor(uint16_t){} void setCursor(int,int){} void print(char){}
  virtual void drawRGBBitmap(int x,int y,uint16_t*b,int w,int h){pixels++; if(raster) for(int j=0;j<h;j++) for(int i=0;i<w;i++) px(x+i,y+j,b[j*w+i]);}
};
struct GFXcanvas16 : Adafruit_GFX { std::vector<uint16_t> buf; GFXcanvas16(int w,int h):buf(w*h){raster=true;W=w;H=h;} uint16_t*getBuffer(){return buf.data();}
  void px(int x,int y,uint16_t c) override { if(x>=0&&y>=0&&x<W&&y<H) buf[y*W+x]=c; } };
struct Adafruit_GC9A01A : Adafruit_GFX {
  Adafruit_GC9A01A(int,int,int){}
  void begin(uint32_t=0){} void setRotation(int){}
  uint16_t *fb=nullptr;   // when set, what the LCD shows (clipped like the real driver)
  void fillScreen(uint16_t c){
    assert(SPI.started && !fakeDmaBus);
    pixels++;
    if(fb) std::fill_n(fb,W*H,c);
  }
  void drawRGBBitmap(int x,int y,uint16_t*b,int w,int h) override {
    assert(SPI.started && !fakeDmaBus);
    pixels++;
    if(fb) for(int j=0;j<h;j++) for(int i=0;i<w;i++)
      if(x+i>=0&&x+i<W&&y+j>=0&&y+j<H) fb[(y+j)*W+x+i]=b[j*w+i];
  }
};
extern Adafruit_GC9A01A tft;
#define GC9A01A_BLACK 0
#define GC9A01A_WHITE 0xFFFF
#define GC9A01A_RED 0xF800
#define GC9A01A_CASET 0x2A
#define GC9A01A_RASET 0x2B
#define GC9A01A_RAMWR 0x2C

// SPI panel IO stand-in. Transfers update the same LCD as Adafruit and complete immediately.
using esp_err_t=int;
constexpr esp_err_t ESP_OK=0, ESP_FAIL=-1;
#define ESP_ERROR_CHECK(expr) do { if((expr)!=ESP_OK) abort(); } while(0)
using BaseType_t=int;
constexpr int pdFALSE=0, pdTRUE=1, portMAX_DELAY=-1;
struct StaticSemaphore_t { bool ready=false; };
using SemaphoreHandle_t=StaticSemaphore_t*;
inline SemaphoreHandle_t xSemaphoreCreateBinaryStatic(StaticSemaphore_t *sem){return sem;}
inline void xSemaphoreGiveFromISR(SemaphoreHandle_t sem,BaseType_t *){assert(!sem->ready); sem->ready=true;}
inline int xSemaphoreTake(SemaphoreHandle_t sem,int){assert(sem->ready); sem->ready=false; return pdTRUE;}
inline void portYIELD_FROM_ISR(){}

using spi_host_device_t=int;
constexpr int SPI2_HOST=1, SPI_DMA_CH_AUTO=3;
struct spi_bus_config_t {
  int mosi_io_num,miso_io_num,sclk_io_num,quadwp_io_num,quadhd_io_num;
  int data4_io_num,data5_io_num,data6_io_num,data7_io_num,max_transfer_sz;
};
struct FakeLCDIO;
using esp_lcd_panel_io_handle_t=FakeLCDIO*;
struct esp_lcd_panel_io_event_data_t {};
struct esp_lcd_panel_io_spi_config_t {
  int cs_gpio_num,dc_gpio_num,spi_mode,pclk_hz,trans_queue_depth,lcd_cmd_bits,lcd_param_bits;
  bool (*on_color_trans_done)(esp_lcd_panel_io_handle_t,esp_lcd_panel_io_event_data_t*,void*);
  void *user_ctx;
};
struct FakeLCDIO {
  esp_lcd_panel_io_spi_config_t config;
  int x0=0,y0=0,x1=0,y1=0;
  const void *previousColor=nullptr, *lastColor=nullptr;
};
inline bool fakeNoPanel=false;
inline int fakeMaxTransfer=0;
inline esp_err_t spi_bus_initialize(spi_host_device_t host,const spi_bus_config_t *bus,int dma){
  assert(host==SPI2_HOST && dma==SPI_DMA_CH_AUTO && !SPI.started && !fakeDmaBus);
  fakeDmaBus=true;
  fakeMaxTransfer=bus->max_transfer_sz;
  return ESP_OK;
}
inline esp_err_t spi_bus_free(spi_host_device_t host){
  assert(host==SPI2_HOST && fakeDmaBus && !SPI.started);
  fakeDmaBus=false;
  return ESP_OK;
}
inline esp_err_t esp_lcd_new_panel_io_spi(int host,const esp_lcd_panel_io_spi_config_t *c,esp_lcd_panel_io_handle_t *out){
  assert(host==SPI2_HOST && fakeDmaBus && !SPI.started);
  if(fakeNoPanel) return ESP_FAIL;
  *out=new FakeLCDIO{*c};
  return ESP_OK;
}
inline esp_err_t esp_lcd_panel_io_del(esp_lcd_panel_io_handle_t io){assert(fakeDmaBus); delete io; return ESP_OK;}
inline esp_err_t esp_lcd_panel_io_tx_param(esp_lcd_panel_io_handle_t io,int cmd,const void *param,size_t size){
  assert(fakeDmaBus && size==4 && (cmd==GC9A01A_CASET || cmd==GC9A01A_RASET));
  const uint8_t *p=static_cast<const uint8_t*>(param);
  int first=p[0]<<8|p[1], last=p[2]<<8|p[3];
  assert(first<=last && last<240);
  if(cmd==GC9A01A_CASET) { io->x0=first; io->x1=last; }
  else { io->y0=first; io->y1=last; }
  return ESP_OK;
}
inline esp_err_t esp_lcd_panel_io_tx_color(esp_lcd_panel_io_handle_t io,int cmd,const void *color,size_t size){
  assert(fakeDmaBus && cmd==GC9A01A_RAMWR && !(reinterpret_cast<uintptr_t>(color)&15));
  assert(size==(size_t)((io->x1-io->x0+1)*(io->y1-io->y0+1)*2) && size<=(size_t)fakeMaxTransfer);
  const uint8_t *p=static_cast<const uint8_t*>(color);
  for(int y=io->y0;y<=io->y1;y++) for(int x=io->x0;x<=io->x1;x++,p+=2)
    if(tft.fb) tft.fb[y*240+x]=p[0]<<8|p[1];
  io->previousColor=io->lastColor; io->lastColor=color;
  io->config.on_color_trans_done(io,nullptr,io->config.user_ctx);
  return ESP_OK;
}
struct Preferences {
  std::map<std::string,std::vector<uint8_t>> kv;
  long writes=0;
  void begin(const char*,bool){}
  size_t putBytes(const char*k,const void*v,size_t n){writes++;kv[k].assign((const uint8_t*)v,(const uint8_t*)v+n);return n;}
  size_t getBytesLength(const char*k){auto i=kv.find(k);return i==kv.end()?0:i->second.size();}
  size_t getBytes(const char*k,void*v,size_t n){auto i=kv.find(k);if(i==kv.end())return 0;memcpy(v,i->second.data(),min(n,i->second.size()));return n;}
  void putInt(const char*k,int v){putBytes(k,&v,4);}
  int getInt(const char*k,int d){int v=d; if(getBytesLength(k)==4) getBytes(k,&v,4); return v;}
  void putBool(const char*k,bool v){uint8_t b=v;putBytes(k,&b,1);}
  bool getBool(const char*k,bool d){uint8_t b=d; if(getBytesLength(k)==1) getBytes(k,&b,1); return b;}
  void remove(const char*k){kv.erase(k);}
  bool isKey(const char*k){return kv.count(k)>0;}
};
// ESP32 core 3.x global names (esp32-hal-timer.h etc.) so clashes show up here too.
struct hw_timer_t; hw_timer_t* timerBegin(uint32_t); void timerEnd(hw_timer_t*); void timerStart(hw_timer_t*); void timerStop(hw_timer_t*);
void timerRestart(hw_timer_t*); void timerWrite(hw_timer_t*,uint64_t); uint64_t timerRead(hw_timer_t*); uint32_t timerGetFrequency(hw_timer_t*);
void timerAlarm(hw_timer_t*,uint64_t,bool,uint64_t); void timerAttachInterrupt(hw_timer_t*,void(*)()); void timerDetachInterrupt(hw_timer_t*);

// Minimal in-memory LittleFS.
struct FakeFS; extern FakeFS LittleFS;
struct File {
  std::string path; bool w=false, ok=false; size_t pos=0;
  explicit operator bool() const {return ok;}
  size_t size();
  size_t read(uint8_t*b,size_t n);
  size_t write(const uint8_t*b,size_t n);
  void close(){ok=false;}
};
struct FakeFS {
  std::map<std::string,std::string> files; bool mounted=true;
  bool begin(bool){return mounted;}
  size_t total=1500000; size_t totalBytes(){return total;} size_t usedBytes(){size_t u=0;for(auto&f:files)u+=f.second.size()+4096;return u;}
  bool exists(const char*p){return files.count(p);}
  File open(const char*p,const char*mode){File f;f.path=p;f.w=mode[0]=='w';
    if(f.w){files[p]="";f.ok=true;} else f.ok=files.count(p)>0; return f;}
  bool remove(const char*p){return files.erase(p)>0;}
  bool rename(const char*a,const char*b){if(!files.count(a))return false;files[b]=files[a];files.erase(a);return true;}
};
inline size_t File::size(){return LittleFS.files[path].size();}
inline size_t File::read(uint8_t*b,size_t n){auto&d=LittleFS.files[path];size_t k=min(n,d.size()-pos);memcpy(b,d.data()+pos,k);pos+=k;return k;}
inline size_t File::write(const uint8_t*b,size_t n){LittleFS.files[path].append((const char*)b,n);return n;}
