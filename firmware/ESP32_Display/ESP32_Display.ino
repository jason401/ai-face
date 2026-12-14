#include <Adafruit_GFX.h>
#include <Adafruit_GC9A01A.h>
#include <SPI.h>
#include <Preferences.h>
#include <math.h>
#include <LittleFS.h>
#include <Wire.h>
#include <esp_heap_caps.h>
#include <esp_log.h>
#include <esp_lcd_panel_io.h>
#include <freertos/semphr.h>
#include "esp_jpeg_dec.h"
#include "clock_faces.h"
#include "usb_port.h"

// Wiring follows the module's connectors in order (no crossed wires). ESP32-S3 routes SPI and
// I2C to any pin, so the XIAO's printed SDA/SCL/MOSI/SCK names do not matter here.
//   display  BLK CS DC RES SDA SCL  ->  XIAO D0 D1 D2 D3 D4 D5   (VIN -> 3V3, GND -> GND)
//   touch    TP_SCL TP_SDA TP_RST TP_INT  ->  XIAO D10 D9 D8 D7
// D6 (TX) stays free: the boot messages come out on it.
#define TFT_BL 1     // D0 backlight (PWM brightness)
#define TFT_CS 2     // D1
#define TFT_DC 3     // D2
#define TFT_RST 4    // D3
#define TFT_MOSI 5   // D4 (module "SDA")
#define TFT_SCK 6    // D5 (module "SCL")
Adafruit_GC9A01A tft(TFT_CS, TFT_DC, TFT_RST);
// Optional touch panel (CST816S/T/D on I2C, e.g. the 1.28" round touch module). Its interrupt
// (D7) is not needed: the chip is polled. Without one, nothing changes.
#define TP_SCL 9     // D10
#define TP_SDA 8     // D9
#define TP_RST 7     // D8
const uint8_t TP_ADDR=0x15;

// Face area: canvas 200x180 copied to screen (20,30). All drawing below
// uses screen coordinates; the S() helpers subtract the canvas offset.
const int OX=20, OY=30, CW=200, CH=180;
// The face canvas is drawn ~25 times a second: keep it in fast internal RAM. With PSRAM on,
// large allocations would otherwise go to the slower PSRAM (measured ~10% slower frames).
// (A lambda, not a function: Arduino puts function prototypes above the first function.)
GFXcanvas16 &canvas=*[]() {
  heap_caps_malloc_extmem_enable(CW*CH*2+1024);   // allocations this big still stay internal
  GFXcanvas16 *c=new GFXcanvas16(CW,CH);
  heap_caps_malloc_extmem_enable(4096);           // back to the default
  return c;
}();
// Drawing time per frame in microseconds (smoothed), for the PERF diagnostics command.
uint32_t perfFace=0, perfFire=0, perfClock=0, perfSlide=0;
Preferences prefs;
const int CX=120, CY=120;
int clockHour=12, clockMinute=0, clockSecond=0;
int clockStyle=0;          // design from clock_faces.h, chosen in the app (CLOCKSTYLE:n)
int32_t clockDays=-1;      // DATE:<days since 1970> for the day TIME was set; -1 = unknown
uint32_t clockStartMillis=0, lastClockUpdate=0;

// ===== FACE8 = FACE3 frames + owner ring + countdown timer ring + photos + screen saver
// + monochrome style (FACE8) + wave / light bulb / praying hands / salute / facepalm effects (FACE8).
// Frame: 16 integers, data only (no executable code uploaded) =====
// 0 move ms, 1 hold ms, 2 left eye %, 3 right eye %, 4 gaze x, 5 gaze y,
// 6 mouth width, 7 smile, 8 mouth open, 9 brow tilt, 10 brow lift (0=hidden),
// 11 eye shape, 12 mouth tilt, 13 effect bits, 14 color index, 15 shake
enum { F_MOVE, F_HOLD, F_LEFT, F_RIGHT, F_X, F_Y, F_WIDTH, F_SMILE, F_OPEN,
       F_BROW, F_LIFT, F_EYES, F_TILT, F_FX, F_COLOR, F_SHAKE, F_COUNT };
const int32_t LO[F_COUNT]={80,0,0,0,-15,-10,10,-28,0,-10,0,0,-10,0,0,0};
const int32_t HI[F_COUNT]={5000,10000,100,100,15,10,100,28,30,10,12,9,10,32767,7,6};

// Eye shapes
enum { EYE_NORMAL, EYE_HAPPY, EYE_CALM, EYE_CROSS, EYE_HEART, EYE_SPIRAL,
       EYE_STAR, EYE_DOT, EYE_BIG, EYE_SQUEEZE };
// Effect bits
enum { FX_BLUSH=1, FX_TEAR=2, FX_SWEAT=4, FX_ZZZ=8, FX_HEARTS=16, FX_ANGER=32,
       FX_QUESTION=64, FX_EXCLAIM=128, FX_SPARKLE=256, FX_NOTE=512,
       FX_WAVE=1024, FX_BULB=2048, FX_PRAY=4096, FX_SALUTE=8192, FX_PALM=16384 };
// Face colors: white, pink, blue, yellow, red, green, purple, orange
const uint8_t PALETTE[8][3]={{255,255,255},{255,150,190},{120,180,255},{255,225,90},
                             {255,70,60},{130,220,110},{190,140,255},{255,160,60}};

struct Frame { int16_t v[F_COUNT]; };
struct Mode { uint32_t version, count; Frame frames[24]; };
const uint32_t MODE_VERSION=3;
// Slots 0-7 as before; slot 8 (FACE5) is reserved for the "sleeping" idle face.
const int SLOTS=9;
Mode modes[SLOTS], staging;
// active: face slot 0-8, CLOCK_SCREEN (-1), PHOTO_SCREEN (-2), FIRE_SCREEN (-3) or
// STREAM_SCREEN (-4: pictures drawn on the Mac, see "streaming").
const int CLOCK_SCREEN=-1, PHOTO_SCREEN=-2, FIRE_SCREEN=-3, STREAM_SCREEN=-4;
int active=CLOCK_SCREEN, savedActive=-99, uploadSlot=-1, received=0, target=0;

// Continuously interpolated values (frame index for each)
const int CONT[11]={F_LEFT,F_RIGHT,F_X,F_Y,F_WIDTH,F_SMILE,F_OPEN,F_BROW,F_LIFT,F_TILT,F_SHAKE};
enum { P_LEFT, P_RIGHT, P_X, P_Y, P_WIDTH, P_SMILE, P_OPEN, P_BROW, P_LIFT, P_TILT, P_SHAKE };
struct Pose { float v[11]; float rgb[3]; int eyes; int fx; };
struct WeatherDrop { float x,y; };
struct Star { uint8_t x,y; uint16_t age,life; };   // campfire sky (types stay above the first function)
Pose fromPose, pose;
uint32_t frameStart=0, lastDraw=0;

// ===== Owner ring: thin border showing who chose the face =====
// 0 = picked in the Mac app (white), 1 = Claude (Anthropic orange #D97757),
// 2 = GPT (ChatGPT green #10A37F), 3 = any other connected app (sky blue #5AC8FA). "OWNERS" answers
// how many colors this firmware knows, so the Mac sends the 4th only to boards that have it (older
// ones would refuse OWNER:3). The RGB flag adds an optional six-digit color to OWNER.
// A new owner "pours" in clockwise from
// 12 o'clock with a soft blended edge instead of switching at once.
const int OWNER_COLORS=4;
const uint8_t OWNER_RGB[OWNER_COLORS][3]={{255,255,255},{0xD9,0x77,0x57},{0x10,0xA3,0x7F},{0x5A,0xC8,0xFA}};
const int RING_IN=117, RING_OUT=119, RING_SEGS=180;   // a thin 2 px band; 2-degree segments
const float RING_BAND=60.0f;                          // width of the blended edge (degrees)
const uint32_t RING_MS=1200;                          // sweep duration
// A clock hand drawn over a photo. Defined this early on purpose: the Arduino builder puts
// its generated function prototypes near the top (before the RingColorFn typedef below),
// so every type used in a function signature must be declared before that point.
struct Hand { float x0,y0,x1,y1,w; };
// Precomputed corner points of the 2-degree ring segments.
struct RingGeo { int16_t ix[RING_SEGS+1], iy[RING_SEGS+1], ox[RING_SEGS+1], oy[RING_SEGS+1]; };
RingGeo OWNER_RING;   // r 117-119: owner color (faces); the timer uses it on the clock screen
RingGeo TIMER_RING;   // r 104-110: countdown timer just inside the owner ring (faces)
typedef uint16_t (*RingColorFn)(float);
void perfNote(uint32_t &avg,uint32_t start) { uint32_t d=micros()-start; avg=avg ? (avg*7+d)/8 : d; }
int owner=0, ringFrom=0;
uint8_t ownerRgb[3]={255,255,255}, ringFromRgb[3]={255,255,255};
// Monochrome style (STYLE:1): the face is drawn in grays and the owner ring shows who chose
// the face by its pattern instead of its color: app = solid, Claude = short dashes,
// GPT = six long arcs, other apps = 45 dots. Kept across restarts.
bool mono=false;
bool sweeping=false, ringDirty=true;
uint32_t sweepStart=0;
float ringHeadNow=360.0f+RING_BAND, headDrawn=0;
char lineBuffer[192]; int lineLength=0; bool overflow=false;
void drawClockFace();
void drawClock();
void closeStreamDisplay();

uint16_t rgb(int r,int g,int b) { return ((r&0xF8)<<8)|((g&0xFC)<<3)|(b>>3); }
const uint16_t C_BLACK=0;

// ===== Countdown timer (FACE5): TIMER:<seconds left>:<total seconds>:<color 0-7> =====
// The ring empties clockwise from 12 o'clock like a kitchen timer: the elapsed part is
// dimmed, the part still left stays bright. At zero the ring blinks for a few seconds.
enum { T_OFF, T_RUN, T_ALARM };
int cdState=T_OFF, cdColorIdx=2, cdSeg=-1;   // cdSeg = elapsed segments (0-180)
uint32_t cdEnd=0, cdTotal=1, alarmStart=0;
bool cdDirty=false, alarmOn=false;
const uint32_t ALARM_MS=8000, ALARM_BLINK=400;

// ===== Screen saver (FACE7): SAVER:<after s>:<type>:<clock on photos 0/1>:<slide s> =====
// Counted from the last PLAY (a face chosen by the app or an AI). When the face has not
// changed for <after> seconds the saver starts; the next PLAY or a timer alarm ends it.
//   0 sleep: sleepy face (slot 4), then asleep (slot 9) after twice the time
//   1 clock   2 photo (the current one)   3 slideshow (every photo in turn)   4 off
//   5 campfire (pixel-art fire, drawn live)
// Photo savers can draw clock hands on top of the picture.
enum { SV_SLEEP, SV_CLOCK, SV_PHOTO, SV_SLIDES, SV_OFF, SV_FIRE, SV_COUNT };
const int SLEEPY_SLOT=3, SLEEPING_SLOT=8;
int32_t saver[4]={600,SV_SLEEP,0,60};   // after s, type, clock overlay, slide s
int idleStage=0, chosenSlot=-1;
uint32_t idleStart=0, lastIdleCheck=0;
bool idleArmed=false, clockSynced=false;
// Saver notice: during the last 10 s before the saver starts, the inner ring (where the
// timer goes) fills up in soft purple so it is clear the face is about to change.
const int32_t NOTICE_MS=10000;
int noticeSeg=-1, noticeDrawn=-1;   // filled segments (0-180), -1 = not shown

// ===== Photos (FACE7): up to 10 pictures, each 240x240 RGB565 (little-endian, row by
// row) in LittleFS as /p<id>.raw. PHOTO:BEGIN:<id>:<bytes>, then PHOTO:DATA:<n> lines
// each followed by n raw bytes, then PHOTO:END:<checksum> stores and shows it.
// PHOTO:SHOW[:<id>], PHOTO:DEL:<id>, PHOTO:LIST -> OK LIST:<bit mask>:<current id>.
const int MAX_PHOTOS=10;
const uint32_t PHOTO_BYTES=240*240*2, PHOTO_CHUNK=4096;
const char *PHOTO_TMP="/photo.tmp";
bool fsReady=false;
File photoIn; uint32_t photoGot=0, photoSum=0; int photoInId=-1;
uint8_t photoBuf[PHOTO_CHUNK];
int currentPhoto=-1, shownPhoto=-1, lastPhotoMinute=-1;
bool photoOverlay=false, slideshow=false;
uint32_t lastSlide=0;

bool validFrame(const Frame &f) {
  for(int i=0;i<F_COUNT;i++) if(f.v[i]<LO[i] || f.v[i]>HI[i]) return false;
  return true;
}
bool validMode(const Mode &m) {
  if(m.version!=MODE_VERSION || m.count<1 || m.count>24) return false;
  for(uint32_t i=0;i<m.count;i++) if(!validFrame(m.frames[i])) return false;
  return true;
}
void initRing(RingGeo &r,int rIn,int rOut) {
  for(int i=0;i<=RING_SEGS;i++) {
    float a=i*2.0f*DEG_TO_RAD, s=sinf(a), c=cosf(a);
    r.ix[i]=CX+(int)roundf(rIn*s);  r.iy[i]=CY-(int)roundf(rIn*c);
    r.ox[i]=CX+(int)roundf(rOut*s); r.oy[i]=CY-(int)roundf(rOut*c);
  }
}
bool ringOn(int who,float a) {
  int i=(int)(a/2);
  if(who==1) return i%8<5;     // Claude: 22 short dashes
  if(who==2) return i%30<25;   // GPT: six long arcs
  if(who==3) return i%4<1;     // other apps: 45 dots
  return true;                 // app: solid
}
uint16_t ringColor(float a) {
  // u=1: new owner's color, u=0: previous color; smooth blend inside the band.
  float u=sweeping?constrain((ringHeadNow-a)/RING_BAND,0.0f,1.0f):1.0f;
  if(mono) return ringOn(u>=0.5f?owner:ringFrom,a)?0xFFFF:C_BLACK;
  u=u*u*(3-2*u);
  const uint8_t *n=ownerRgb, *o=ringFromRgb;
  return rgb((int)(o[0]+(n[0]-o[0])*u),(int)(o[1]+(n[1]-o[1])*u),(int)(o[2]+(n[2]-o[2])*u));
}
// Draw ring segments covering angles a0..a1 (degrees clockwise from 12 o'clock)
// onto g, whose origin is screen (ox,oy) and size w x h. Off-target segments are skipped.
void ringArc(Adafruit_GFX &g,int ox,int oy,int w,int h,float a0,float a1,const RingGeo &r,RingColorFn color) {
  int i0=max(0,(int)floorf(a0/2)), i1=min(RING_SEGS,(int)ceilf(a1/2));
  for(int i=i0;i<i1;i++) {
    int x0=r.ix[i],y0=r.iy[i],x1=r.ox[i],y1=r.oy[i],x2=r.ox[i+1],y2=r.oy[i+1],x3=r.ix[i+1],y3=r.iy[i+1];
    int minX=min(min(x0,x1),min(x2,x3)), maxX=max(max(x0,x1),max(x2,x3));
    int minY=min(min(y0,y1),min(y2,y3)), maxY=max(max(y0,y1),max(y2,y3));
    if(maxX<ox || minX>=ox+w || maxY<oy || minY>=oy+h) continue;
    uint16_t c=color(i*2+1.0f);
    g.fillTriangle(x0-ox,y0-oy,x1-ox,y1-oy,x2-ox,y2-oy,c);
    g.fillTriangle(x0-ox,y0-oy,x2-ox,y2-oy,x3-ox,y3-oy,c);
  }
}
// Called every face frame before the canvas is copied: the screen-only parts of the
// ring are drawn straight to the LCD, and only where the colors just changed.
void updateRing(uint32_t now) {
  if(sweeping) {
    float t=constrain((now-sweepStart)/(float)RING_MS,0.0f,1.0f); t=t*t*(3-2*t);
    ringHeadNow=t*(360.0f+RING_BAND);
    float from=headDrawn-RING_BAND;
    if(t>=1.0f) sweeping=false;      // remaining segments are now the final color
    if(!ringDirty) ringArc(tft,0,0,240,240,from,sweeping?ringHeadNow:360.0f,OWNER_RING,ringColor);
    headDrawn=ringHeadNow;
  }
  if(ringDirty) { ringArc(tft,0,0,240,240,0,360,OWNER_RING,ringColor); ringDirty=false; }
}

// ----- countdown timer -----
uint16_t cdColor(float a) {
  if(cdState==T_OFF) return C_BLACK;
  const uint8_t *c=mono?PALETTE[0]:PALETTE[cdColorIdx];
  if(cdState==T_ALARM) return alarmOn?rgb(c[0],c[1],c[2]):C_BLACK;
  return a<cdSeg*2.0f ? rgb(c[0]/6,c[1]/6,c[2]/6) : rgb(c[0],c[1],c[2]);
}
void wakeFromIdle(uint32_t now);
void updateCountdown(uint32_t now) {
  if(cdState==T_RUN) {
    int32_t left=(int32_t)(cdEnd-now);
    if(left<=0) { cdState=T_ALARM; alarmStart=now; alarmOn=true; cdDirty=true; wakeFromIdle(now); return; }
    int seg=constrain(RING_SEGS-(int)((uint64_t)left*RING_SEGS/cdTotal),0,RING_SEGS);
    if(seg!=cdSeg) { cdSeg=seg; cdDirty=true; }
  } else if(cdState==T_ALARM) {
    uint32_t t=now-alarmStart;
    if(t>=ALARM_MS) { cdState=T_OFF; cdDirty=true; return; }
    bool on=(t/ALARM_BLINK)%2==0;
    if(on!=alarmOn) { alarmOn=on; cdDirty=true; }
  }
}
// Screen-only parts of the timer ring, redrawn only when they change.
void flushCountdown(const RingGeo &r) {
  if(cdDirty) { ringArc(tft,0,0,240,240,0,360,r,cdColor); cdDirty=false; }
}
void setOwner(int who,int32_t color) {
  uint8_t next[3];
  if(color<0) memcpy(next,OWNER_RGB[who],sizeof(next));
  else { next[0]=color>>16; next[1]=color>>8; next[2]=color; }
  if(who==owner && !memcmp(ownerRgb,next,sizeof(next))) return;
  if(sweeping) ringDirty=true;       // interrupted sweep: repaint everything consistently
  ringFrom=owner;
  memcpy(ringFromRgb,ownerRgb,sizeof(ringFromRgb));
  memcpy(ownerRgb,next,sizeof(ownerRgb));  // color comes from the Mac, kept only in RAM
  if(who!=owner) { owner=who; prefs.putInt("owner",owner); }
  if(active>=0 && ringFrom!=owner) { sweeping=true; sweepStart=millis(); headDrawn=0; ringHeadNow=0; }
  else { sweeping=false; ringHeadNow=360.0f+RING_BAND; ringDirty=true; }
}

void saveActive(int slot) {
  // Avoid needless flash writes when the same mode is chosen again.
  if(savedActive!=slot) { prefs.putInt("active",slot); savedActive=slot; }
}
int lastFace=-1;   // the last face slot shown, for swiping back from the fire or clock
// A swipe slide ends with the new screen already drawn: entering it then must not clear the
// screen first (that would flash black). Any other change of screen cancels a slide.
bool keepScreen=false, sliding=false;
// A face's first frame, as a still pose (the slide shows the face before it is entered).
Pose previewPose(int slot) {
  Pose p; const Frame &f=modes[slot].frames[0];
  for(int i=0;i<11;i++) p.v[i]=f.v[CONT[i]];
  for(int i=0;i<3;i++) p.rgb[i]=PALETTE[f.v[F_COLOR]][i];
  p.eyes=f.v[F_EYES]; p.fx=f.v[F_FX];
  return p;
}
void activate(int slot) {
  closeStreamDisplay();
  if(slot>=0) lastFace=slot;
  if(active<0 && keepScreen && slot>=0) pose=previewPose(slot);   // continue from the slide
  else if(active<0) {
    const float initial[11]={100,100,0,0,65,0,0,0,0,0,0};
    memcpy(pose.v,initial,sizeof(pose.v));
    for(int i=0;i<3;i++) pose.rgb[i]=255;
    pose.eyes=EYE_NORMAL; pose.fx=0;
  }
  fromPose=pose;
  active=slot; target=0; frameStart=millis();
  sliding=false;
  if(!keepScreen) tft.fillScreen(GC9A01A_BLACK);
  ringDirty=true; cdDirty=true; noticeSeg=noticeDrawn=-1;
}
void enterClock() {
  closeStreamDisplay();
  active=CLOCK_SCREEN; sliding=false;
  if(!keepScreen) tft.fillScreen(GC9A01A_BLACK);
  if(!psramFound()) drawClockFace();   // the canvas-only clock draws its outer ticks once
  drawClock();
  cdDirty=true;
}

// ----- photos -----
void photoPath(char *buf,int id) { snprintf(buf,12,"/p%d.raw",id); }
bool hasPhoto(int id) {
  if(!fsReady || id<0 || id>=MAX_PHOTOS) return false;
  char p[12]; photoPath(p,id); return LittleFS.exists(p);
}
uint32_t photoMask() { uint32_t m=0; for(int i=0;i<MAX_PHOTOS;i++) if(hasPhoto(i)) m|=1u<<i; return m; }
// The next stored photo after <after> (wrapping around), or -1 if there is none.
int nextPhoto(int after) {
  for(int k=1;k<=MAX_PHOTOS;k++) { int id=((after+k)%MAX_PHOTOS+MAX_PHOTOS)%MAX_PHOTOS; if(hasPhoto(id)) return id; }
  return -1;
}
void setCurrentPhoto(int id) { if(id!=currentPhoto) { currentPhoto=id; prefs.putInt("photo",id); } }
void clockNow(int &h,int &m,int &s) {
  unsigned long t=((unsigned long)clockHour*3600UL+clockMinute*60UL+clockSecond+(millis()-clockStartMillis)/1000UL)%86400UL;
  h=t/3600UL; m=(t%3600UL)/60UL; s=t%60UL;
}
// Clock hands drawn over the picture: white with a darkened edge so they read on any photo.
uint16_t shade(uint16_t c) { return (((c>>11)&31)>>2)<<11 | (((c>>5)&63)>>2)<<5 | ((c&31)>>2); }
float handDist(float px,float py,const Hand &h) {
  float dx=h.x1-h.x0, dy=h.y1-h.y0, l=dx*dx+dy*dy;
  float t=l>0?constrain(((px-h.x0)*dx+(py-h.y0)*dy)/l,0.0f,1.0f):0.0f;
  float ex=h.x0+t*dx-px, ey=h.y0+t*dy-py; return sqrtf(ex*ex+ey*ey);
}
void overlayStrip(uint16_t *px,int y0,int rows,const Hand *hd,int n) {
  // hd[n] is the center dot (a zero-length hand). Edges first, then the white bodies.
  for(int pass=0;pass<2;pass++) for(int k=0;k<=n;k++) {
    const Hand &h=hd[k]; float pad=h.w+2.5f;
    int ya=max(y0,(int)floorf(min(h.y0,h.y1)-pad)), yb=min(y0+rows-1,(int)ceilf(max(h.y0,h.y1)+pad));
    int xa=max(0,(int)floorf(min(h.x0,h.x1)-pad)), xb=min(239,(int)ceilf(max(h.x0,h.x1)+pad));
    for(int y=ya;y<=yb;y++) for(int x=xa;x<=xb;x++) {
      float d=handDist(x+0.5f,y+0.5f,h); uint16_t &p=px[(y-y0)*240+x];
      if(pass==0 && d>h.w && d<=h.w+2.0f) p=shade(p);
      if(pass==1 && d<=h.w) p=0xFFFF;
    }
  }
}
// Streams a stored picture to the LCD in strips of 8 rows (no full-frame buffer).
bool drawPhoto(int id) {
  if(!hasPhoto(id)) return false;
  char path[12]; photoPath(path,id);
  File f=LittleFS.open(path,"r");
  if(!f || f.size()!=PHOTO_BYTES) { if(f) f.close(); return false; }
  Hand hd[3]; int n=0;
  if(photoOverlay && clockSynced) {
    int h,m,s; clockNow(h,m,s); lastPhotoMinute=h*60+m;
    float ha=((h%12)+m/60.0f)*30.0f*DEG_TO_RAD, ma=m*6.0f*DEG_TO_RAD;
    hd[0]={(float)CX,(float)CY,CX+55*sinf(ha),CY-55*cosf(ha),3.0f};
    hd[1]={(float)CX,(float)CY,CX+85*sinf(ma),CY-85*cosf(ma),2.0f};
    hd[2]={(float)CX,(float)CY,(float)CX,(float)CY,5.0f};
    n=2;
  }
  const int ROWS=8; uint16_t *strip=(uint16_t*)photoBuf;   // 240*8*2 = 3840 bytes
  for(int y=0;y<240;y+=ROWS) {
    if(f.read(photoBuf,240*ROWS*2)!=240*ROWS*2) break;
    if(n) overlayStrip(strip,y,ROWS,hd,n);
    tft.drawRGBBitmap(0,y,strip,240,ROWS);
  }
  f.close();
  return true;
}
bool showPhotoScreen(int id,bool overlay,bool slides) {
  if(!hasPhoto(id)) return false;
  closeStreamDisplay();
  active=PHOTO_SCREEN; sliding=false; shownPhoto=id; photoOverlay=overlay; slideshow=slides; lastSlide=millis();
  if(!drawPhoto(id)) { enterClock(); return false; }
  if(cdState!=T_OFF) cdDirty=true;
  return true;
}
// Timer on top of a photo uses the outer ring; when it goes away the photo is redrawn.
void flushPhotoCountdown() {
  if(!cdDirty) return;
  if(cdState==T_OFF) drawPhoto(shownPhoto); else ringArc(tft,0,0,240,240,0,360,OWNER_RING,cdColor);
  cdDirty=false;
}
void updatePhotoScreen(uint32_t now) {
  bool redraw=false;
  if(slideshow && now-lastSlide>=(uint32_t)saver[3]*1000UL) {
    lastSlide=now; int nx=nextPhoto(shownPhoto);
    if(nx>=0 && nx!=shownPhoto) { shownPhoto=nx; redraw=true; }
  }
  if(photoOverlay && clockSynced) { int h,m,s; clockNow(h,m,s); if(h*60+m!=lastPhotoMinute) redraw=true; }
  if(redraw) { drawPhoto(shownPhoto); if(cdState!=T_OFF) cdDirty=true; }
  flushPhotoCountdown();
}
// After a failed transfer, throw away whatever is still arriving so the leftover photo
// bytes are not read as commands. Stops once the line has been quiet for 100 ms.
void drainSerial() {
  uint32_t quiet=millis();
  while(millis()-quiet<100) { if(Usb.available()) { Usb.read(); quiet=millis(); } else delay(1); }
}
void photoFail(const char *reply) {
  if(photoIn) photoIn.close();
  LittleFS.remove(PHOTO_TMP);
  drainSerial(); lineLength=0; overflow=false;
  Usb.println(reply);
}
// Shown on purpose (app or AI), like the clock: no saver until the next face arrives.
void showChosenPhoto(int id) {
  if(!showPhotoScreen(id,false,false)) { Usb.println(fsReady?"ERR NOPHOTO":"ERR FS"); return; }
  setCurrentPhoto(id); saveActive(PHOTO_SCREEN); idleArmed=false;
  Usb.println("OK PHOTO");
}
void photoCommand(char *line) {
  unsigned long a; int id, n=0;
  if(sscanf(line,"PHOTO:BEGIN:%d:%lu%n",&id,&a,&n)==2 && !line[n] && id>=0 && id<MAX_PHOTOS && a==PHOTO_BYTES) {
    if(!fsReady) { Usb.println("ERR FS"); return; }
    if(photoIn) photoIn.close();
    LittleFS.remove(PHOTO_TMP);
    if(LittleFS.usedBytes()+PHOTO_BYTES+8192>LittleFS.totalBytes()) { Usb.println("ERR FULL"); return; }
    photoIn=LittleFS.open(PHOTO_TMP,"w"); photoGot=0; photoSum=0; photoInId=id;
    Usb.println(photoIn?"OK PHOTO":"ERR FS"); return;
  }
  n=0;
  if(sscanf(line,"PHOTO:DATA:%lu%n",&a,&n)==1 && !line[n] && a>=1 && a<=PHOTO_CHUNK) {
    // The n raw bytes follow the line right away; always consume them, even on error.
    size_t got=Usb.readBytes((char*)photoBuf,a);
    if(!photoIn || got!=a || photoGot+a>PHOTO_BYTES) { photoFail("ERR DATA"); return; }
    for(uint32_t i=0;i<a;i++) photoSum=photoSum*31u+photoBuf[i];
    if(photoIn.write(photoBuf,a)!=a) { photoFail("ERR FS"); return; }
    photoGot+=a; Usb.println("OK DATA"); return;
  }
  n=0;
  if(sscanf(line,"PHOTO:END:%lu%n",&a,&n)==1 && !line[n]) {
    if(!photoIn) { Usb.println("ERR DATA"); return; }
    photoIn.close();
    if(photoGot!=PHOTO_BYTES || photoSum!=a) { photoFail("ERR DATA"); return; }
    char path[12]; photoPath(path,photoInId);
    LittleFS.remove(path);
    if(!LittleFS.rename(PHOTO_TMP,path)) { Usb.println("ERR FS"); return; }
    showChosenPhoto(photoInId); return;
  }
  if(!strcmp(line,"PHOTO:SHOW")) { showChosenPhoto(hasPhoto(currentPhoto)?currentPhoto:nextPhoto(-1)); return; }
  n=0;
  if(sscanf(line,"PHOTO:SHOW:%d%n",&id,&n)==1 && !line[n]) { showChosenPhoto(id); return; }
  n=0;
  if(sscanf(line,"PHOTO:DEL:%d%n",&id,&n)==1 && !line[n] && id>=0 && id<MAX_PHOTOS) {
    char path[12]; photoPath(path,id);
    if(fsReady) LittleFS.remove(path);
    if(currentPhoto==id) setCurrentPhoto(nextPhoto(id));
    if(active==PHOTO_SCREEN && shownPhoto==id) {
      int nx=nextPhoto(id);
      if(nx<0 || !showPhotoScreen(nx,photoOverlay,slideshow)) { enterClock(); if(savedActive==PHOTO_SCREEN) saveActive(CLOCK_SCREEN); }
    }
    Usb.println("OK PHOTO"); return;
  }
  if(!strcmp(line,"PHOTO:LIST")) {
    Usb.printf("OK LIST:%lu:%d\r\n",(unsigned long)photoMask(),hasPhoto(currentPhoto)?currentPhoto:-1); return;
  }
  Usb.println("ERR COMMAND");
}

// ----- streaming: pictures drawn on the Mac, shown as they arrive -----
// STREAM:ON shows a black screen that only takes pictures; STREAM:OFF (or 3 s without
// anything from the Mac) goes back to the screen from before. Nothing is stored in flash.
// One rectangle (v2): STREAM:<x>:<y>:<w>:<h>:<enc>:<n>:<adler32> followed by n raw bytes.
// enc 0 = RGB565 little-endian, enc 1 = runs of <count-1><color lo><color hi>. The Mac waits
// for each "OK STREAM", so the USB line never runs ahead of the board.
// One whole picture (v3): STREAM:J:<seq>:<n>:<adler32> followed by a 240x240 baseline JPEG
// of n bytes. "OK J:<seq>" comes as soon as the bytes are in, before decoding: the Mac sends
// the next picture while this one is drawn, and it waits in the USB receive buffer.
// A picture that does not decode is skipped, counted in STREAM:STATS; the stream goes on.
// STREAM:CAPS says the board takes JPEG. Protocol: docs/STREAMING_V3.md.
// "ERR STREAM": the stream screen is not showing (a swipe, a face or the timeout left it).
const uint32_t STREAM_MAX=16384, STREAM_PIXELS=240*32, STREAM_IDLE_MS=3000;
const uint32_t STREAM_JPEG_MAX=32768, STREAM_RX=40960, STREAM_ROWS=16, STREAM_AVG=32;
const uint32_t STREAM_KEEP=32768;   // internal RAM left free when the JPEG buffer goes there
const uint32_t STREAM_STRIP_BYTES=240*STREAM_ROWS*2;
const spi_host_device_t STREAM_SPI_HOST=SPI2_HOST;   // global Arduino SPI (FSPI) on ESP32-S3
// Allocated on the first STREAM:ON.
uint8_t *streamIn=nullptr, *streamJpeg=nullptr, *streamStrip[2]={}; uint16_t *streamPx=nullptr;
esp_lcd_panel_io_handle_t streamPanel=nullptr;
StaticSemaphore_t streamDoneStorage;
SemaphoreHandle_t streamDone=nullptr;
bool streamPending=false;
int streamBack=CLOCK_SCREEN, streamStage=0;
bool streamIdle=false;
uint32_t streamLast=0, streamStart=0, streamFrames=0;
// JPEG pictures drawn and skipped since STREAM:ON; times of the last 32 drawn ones in µs.
uint32_t jpegFrames=0, jpegDropped=0, jpegRx[STREAM_AVG], jpegDec[STREAM_AVG], jpegLcd[STREAM_AVG];
// zlib's adler32. The sums stay below 2^32 for 5552 bytes, so it reduces once per block.
uint32_t adler32(const uint8_t *p,uint32_t n) {
  uint32_t a=1,b=0;
  while(n) {
    uint32_t k=n<5552 ? n : 5552; n-=k;
    while(k--) { a+=*p++; b+=a; }
    a%=65521u; b%=65521u;
  }
  return (b<<16)|a;
}
// Unpacks n bytes into exactly count pixels; false if they do not match.
bool streamDecode(int enc,const uint8_t *in,uint32_t n,uint16_t *px,uint32_t count) {
  if(enc==0) {
    if(n!=count*2) return false;
    for(uint32_t i=0;i<count;i++) px[i]=in[2*i]|(in[2*i+1]<<8);
    return true;
  }
  if(enc!=1 || n%3) return false;
  uint32_t k=0;
  for(uint32_t i=0;i<n;i+=3) {
    uint32_t run=in[i]+1u; uint16_t c=in[i+1]|(in[i+2]<<8);
    if(k+run>count) return false;
    for(uint32_t j=0;j<run;j++) px[k++]=c;
  }
  return k==count;
}
bool streamColorDone(esp_lcd_panel_io_handle_t, esp_lcd_panel_io_event_data_t *, void *ctx) {
  BaseType_t woken=pdFALSE;
  xSemaphoreGiveFromISR(static_cast<SemaphoreHandle_t>(ctx),&woken);
  if(woken) portYIELD_FROM_ISR();   // the SPI panel IO discards the callback's return value
  return woken==pdTRUE;
}
void waitStreamColor() {
  if(!streamPending) return;
  xSemaphoreTake(streamDone,portMAX_DELAY);
  streamPending=false;
}
void restoreDisplaySPI() {
  ESP_ERROR_CHECK(SPI.begin(TFT_SCK,-1,TFT_MOSI,TFT_CS) ? ESP_OK : ESP_FAIL);
  // IDF owns CS and DC during streaming. Restore Adafruit's software-controlled pins.
  pinMode(TFT_CS,OUTPUT); digitalWrite(TFT_CS,HIGH);
  pinMode(TFT_DC,OUTPUT); digitalWrite(TFT_DC,HIGH);
  tft.setRotation(0);   // the GC9A01A stays initialized across the host handoff
}
bool openStreamDisplay() {
  if(!streamDone) streamDone=xSemaphoreCreateBinaryStatic(&streamDoneStorage);
  spi_bus_config_t bus={};
  bus.mosi_io_num=TFT_MOSI; bus.sclk_io_num=TFT_SCK; bus.miso_io_num=-1;
  bus.quadwp_io_num=bus.quadhd_io_num=-1;
  bus.data4_io_num=bus.data5_io_num=bus.data6_io_num=bus.data7_io_num=-1;
  bus.max_transfer_sz=STREAM_STRIP_BYTES;
  esp_lcd_panel_io_spi_config_t panel={};
  panel.dc_gpio_num=TFT_DC; panel.cs_gpio_num=TFT_CS; panel.pclk_hz=80000000;
  panel.spi_mode=0; panel.lcd_cmd_bits=panel.lcd_param_bits=8;
  panel.trans_queue_depth=2; panel.on_color_trans_done=streamColorDone; panel.user_ctx=streamDone;
  SPI.end();
  if(spi_bus_initialize(STREAM_SPI_HOST,&bus,SPI_DMA_CH_AUTO)==ESP_OK) {
    if(esp_lcd_new_panel_io_spi(STREAM_SPI_HOST,&panel,&streamPanel)==ESP_OK) return true;
    ESP_ERROR_CHECK(spi_bus_free(STREAM_SPI_HOST));
  }
  restoreDisplaySPI();
  return false;
}
void closeStreamDisplay() {
  if(!streamPanel) return;
  waitStreamColor();
  ESP_ERROR_CHECK(esp_lcd_panel_io_del(streamPanel));
  ESP_ERROR_CHECK(spi_bus_free(STREAM_SPI_HOST));
  streamPanel=nullptr;
  restoreDisplaySPI();
}
bool queueStreamRect(int x,int y,int w,int h,const uint8_t *be) {
  uint8_t cols[]={uint8_t(x>>8),uint8_t(x),uint8_t((x+w-1)>>8),uint8_t(x+w-1)};
  uint8_t rows[]={uint8_t(y>>8),uint8_t(y),uint8_t((y+h-1)>>8),uint8_t(y+h-1)};
  // tx_param drains earlier DMA before changing the window. Wait only after decoding the
  // next strip, so the previous color transfer and the decoder run at the same time.
  waitStreamColor();
  streamPending=esp_lcd_panel_io_tx_param(streamPanel,GC9A01A_CASET,cols,sizeof cols)==ESP_OK
    && esp_lcd_panel_io_tx_param(streamPanel,GC9A01A_RASET,rows,sizeof rows)==ESP_OK
    && esp_lcd_panel_io_tx_color(streamPanel,GC9A01A_RAMWR,be,w*h*2)==ESP_OK;
  return streamPending;
}
// Blocking stream tiles (or a black clear if px is null), with the same DMA buffer and byte
// order as JPEG. Split tall rectangles so even a 240x32 tile fits the transfer buffer.
bool drawStreamRect(int x,int y,int w,int h,const uint16_t *px) {
  uint8_t *be=streamStrip[0];
  if(!px) memset(be,0,STREAM_STRIP_BYTES);
  for(int dy=0;dy<h;dy+=STREAM_ROWS) {
    int rows=min((int)STREAM_ROWS,h-dy);
    if(px) for(int i=0;i<w*rows;i++) {
      uint16_t c=px[dy*w+i];
      be[2*i]=c>>8; be[2*i+1]=c;
    }
    if(!queueStreamRect(x,y+dy,w,rows,be)) return false;
    waitStreamColor();
  }
  return true;
}
// Decodes streamJpeg in strips of 16 rows (one 4:2:0 MCU row), alternating between two
// DMA buffers in the LCD's own byte order (RGB565 big-endian). A picture the header
// refuses (not 240x240, not baseline, unsupported sampling) draws nothing. So does one with
// 8-row blocks (4:4:4, 4:2:2, gray): the decoder would draw 1x1 4:4:4 with 3/4 of its chroma
// gone (stage 2). One that breaks partway keeps the old picture below the last strip.
bool streamJpegDraw(uint32_t n,uint32_t &decUs,uint32_t &lcdUs) {
  decUs=lcdUs=0;
  uint32_t t=micros();
  jpeg_dec_config_t cfg=DEFAULT_JPEG_DEC_CONFIG();
  cfg.output_type=JPEG_PIXEL_FORMAT_RGB565_BE; cfg.block_enable=true;
  jpeg_dec_handle_t dec;
  if(jpeg_dec_open(&cfg,&dec)!=JPEG_ERR_OK) return false;
  jpeg_dec_io_t io; memset(&io,0,sizeof io);
  io.inbuf=streamJpeg; io.inbuf_len=n;
  jpeg_dec_header_info_t info;
  int count=0, len=0, y=0;
  bool ok=jpeg_dec_parse_header(dec,&io,&info)==JPEG_ERR_OK && info.width==240 && info.height==240
    && jpeg_dec_get_process_count(dec,&count)==JPEG_ERR_OK && jpeg_dec_get_outbuf_len(dec,&len)==JPEG_ERR_OK
    && count==(int)(240/STREAM_ROWS) && len==(int)(240*STREAM_ROWS*2);
  for(int i=0;ok && i<count;i++) {
    io.outbuf=streamStrip[i%2];
    ok=jpeg_dec_process(dec,&io)==JPEG_ERR_OK && io.out_size==(int)STREAM_STRIP_BYTES;
    uint32_t w=micros(); decUs+=w-t;
    if(!ok) { t=w; break; }
    ok=queueStreamRect(0,y,240,STREAM_ROWS,io.outbuf);
    t=micros(); lcdUs+=t-w;
    y+=STREAM_ROWS;
  }
  jpeg_dec_close(dec);
  uint32_t w=micros(); decUs+=w-t;
  waitStreamColor();   // also drain a partially decoded frame before returning
  lcdUs+=micros()-w;
  return ok && y==240;
}
bool enterStream() {
  if(!streamIn) streamIn=(uint8_t*)malloc(STREAM_MAX);
  if(!streamPx) streamPx=(uint16_t*)malloc(STREAM_PIXELS*2);
  for(auto &strip:streamStrip) if(!strip)
    strip=(uint8_t*)heap_caps_aligned_alloc(16,STREAM_STRIP_BYTES,MALLOC_CAP_DMA|MALLOC_CAP_INTERNAL);
  // The picture is read and decoded from internal RAM when there is room (PSRAM is slower,
  // docs/STREAMING_V3.md stage 2); the strip has to be internal and 16-byte aligned.
  if(!streamJpeg && heap_caps_get_free_size(MALLOC_CAP_INTERNAL)>=STREAM_JPEG_MAX+STREAM_KEEP)
    streamJpeg=(uint8_t*)heap_caps_malloc(STREAM_JPEG_MAX,MALLOC_CAP_INTERNAL|MALLOC_CAP_8BIT);
  if(!streamJpeg) streamJpeg=(uint8_t*)heap_caps_malloc(STREAM_JPEG_MAX,MALLOC_CAP_SPIRAM|MALLOC_CAP_8BIT);
  if(!streamIn || !streamPx || !streamStrip[0]) return false;
  jpegFrames=jpegDropped=0;
  if(active!=STREAM_SCREEN) {
    if(!openStreamDisplay()) return false;
    // The saver waits while the Mac streams; it goes on counting from where it was.
    streamBack=active; streamIdle=idleArmed; streamStage=idleStage; streamStart=millis();
    idleArmed=false;
  }
  active=STREAM_SCREEN; sliding=false; streamFrames=0;
  if(!drawStreamRect(0,0,240,240,nullptr)) { leaveStream(); return false; }
  streamLast=millis();
  return true;
}
// Back to the screen shown before streaming (any other command that changes the screen
// simply replaces the stream screen instead).
void leaveStream() {
  if(active!=STREAM_SCREEN) return;
  uint32_t now=millis();
  int back=streamBack;
  if(back>=0 && validMode(modes[back])) activate(back);
  else if(back==FIRE_SCREEN) enterFire();
  else if(back==PHOTO_SCREEN && showPhotoScreen(hasPhoto(shownPhoto)?shownPhoto:currentPhoto,photoOverlay,slideshow)) {}
  else if(!clockSynced && swipeFace()>=0) activate(swipeFace());   // never show an unset clock
  else enterClock();
  idleArmed=streamIdle; idleStage=streamStage; idleStart+=now-streamStart;
}
void updateStream(uint32_t now) {
  if(now-streamLast<STREAM_IDLE_MS) return;
  leaveStream();   // the Mac went quiet (asleep, app closed, cable out)
  screenEvent(active==FIRE_SCREEN ? "fire" : active==CLOCK_SCREEN ? "clock" : active==PHOTO_SCREEN ? "photo" : "face");
}
// STREAM:J:<seq>:<n>:<adler32> + n bytes. Times: rx from the header line to the last byte.
// No JPEG buffers: ERR STREAM before the first STREAM:ON, ERR MEMORY on a stream screen that
// could not get them (the Mac goes on with tiles).
void streamJpegCommand(char *line) {
  unsigned long seq,n,sum; int used=0;
  if(sscanf(line,"STREAM:J:%lu:%lu:%lu%n",&seq,&n,&sum,&used)!=3 || line[used] || seq>65535) {
    drainSerial(); lineLength=0; overflow=false;   // the bytes after the line are not commands
    Usb.println("ERR COMMAND"); return;
  }
  if(n<1 || n>STREAM_JPEG_MAX || !streamJpeg || !streamStrip[1]) {
    drainSerial(); lineLength=0; overflow=false;
    Usb.println(n<1 || n>STREAM_JPEG_MAX ? "ERR DATA" : active==STREAM_SCREEN ? "ERR MEMORY" : "ERR STREAM"); return;
  }
  uint32_t t=micros();
  uint32_t got=Usb.readBytes((char*)streamJpeg,n);
  uint32_t rx=micros()-t;
  if(got!=n || adler32(streamJpeg,n)!=sum) {
    drainSerial(); lineLength=0; overflow=false;
    Usb.println("ERR DATA"); return;
  }
  if(active!=STREAM_SCREEN) { Usb.println("ERR STREAM"); return; }
  Usb.printf("OK J:%lu\r\n",seq);
  streamLast=millis();
  uint32_t dec,lcd;
  if(!streamJpegDraw(n,dec,lcd)) { jpegDropped++; return; }
  uint32_t i=jpegFrames++%STREAM_AVG;
  jpegRx[i]=rx; jpegDec[i]=dec; jpegLcd[i]=lcd;
  streamLast=millis();
}
void streamCommand(char *line) {
  if(!strcmp(line,"STREAM:ON")) { Usb.println(enterStream() ? "OK STREAM" : "ERR MEMORY"); return; }
  if(!strcmp(line,"STREAM:OFF")) { leaveStream(); Usb.println("OK STREAM"); return; }
  if(!strcmp(line,"STREAM:PING")) {
    if(active==STREAM_SCREEN) streamLast=millis();
    Usb.println(active==STREAM_SCREEN ? "OK STREAM" : "ERR STREAM"); return;
  }
  if(!strcmp(line,"STREAM:CAPS")) { Usb.println("OK STREAM:CAPS:jpeg"); return; }
  if(!strcmp(line,"STREAM:STATS")) {
    uint32_t k=min(jpegFrames,STREAM_AVG), rx=0, dec=0, lcd=0;
    for(uint32_t i=0;i<k;i++) { rx+=jpegRx[i]; dec+=jpegDec[i]; lcd+=jpegLcd[i]; }
    if(k) { rx/=k; dec/=k; lcd/=k; }
    Usb.printf("OK STREAM:STATS:%lu:%lu:%lu:%lu:%lu\r\n",(unsigned long)jpegFrames,(unsigned long)jpegDropped,
               (unsigned long)rx,(unsigned long)dec,(unsigned long)lcd); return;
  }
  if(!strncmp(line,"STREAM:J:",9)) { streamJpegCommand(line); return; }
  int x,y,w,h,enc,used=0; unsigned long n,sum;
  if(sscanf(line,"STREAM:%d:%d:%d:%d:%d:%lu:%lu%n",&x,&y,&w,&h,&enc,&n,&sum,&used)!=7 || line[used]
     || x<0 || y<0 || w<1 || h<1 || x+w>240 || y+h>240 || (uint32_t)(w*h)>STREAM_PIXELS
     || n<1 || n>STREAM_MAX || !streamIn) {
    drainSerial(); lineLength=0; overflow=false;   // the bytes after the line are not commands
    Usb.println("ERR COMMAND"); return;
  }
  uint32_t got=Usb.readBytes((char*)streamIn,n);
  if(got!=n || adler32(streamIn,n)!=sum || !streamDecode(enc,streamIn,n,streamPx,w*h)) {
    drainSerial(); lineLength=0; overflow=false;
    Usb.println("ERR DATA"); return;
  }
  if(active!=STREAM_SCREEN) { Usb.println("ERR STREAM"); return; }
  if(!drawStreamRect(x,y,w,h,streamPx)) { Usb.println("ERR DISPLAY"); return; }
  streamLast=millis(); streamFrames++;
  Usb.println("OK STREAM");
}

// ----- campfire -----
// Pixel-art campfire: a 52x52 grid of 4x4-pixel cells in the middle of the screen. The flames
// are a heat field: each cell takes the average of the cells below it, cools a little at
// random and is squeezed toward the middle higher up. Drawn in a small fire palette over
// crossed logs, with a flickering ground glow, rising sparks and twinkling stars.
const int FG=52, FH=40, FCELL=4, FOX=16, FOY=16;    // grid size, fire rows, cell px, origin
// The sky and ground go on FE cells past the grid on every side, so the scene fills the whole
// screen like a photo and the round glass makes the smooth edge (no stepped circle of cells).
const int FE=4, FV=FG+2*FE;                          // extra cells per side, cells across the screen
const int FIRE_MAX=36, FIRE_MS=70;                   // heat range, frame time (~14 fps)
uint8_t fireHeat[FH*FG];
uint16_t fireBack[FG*FG];       // sky, stars, ground (without glow)
uint8_t fireGlowW[FG*FG];       // how much the ground is lit by the fire (0-255)
uint8_t fireLog[FG*FG];         // 0 none, 1 bark edge, 2 bark, 3 cut end, 4 end ring
int8_t fireSpan[FG][2];         // first/last cell inside the circle on each grid row
struct Spark { float x,y; uint8_t life,hot; };
Spark sparks[10];
// Stars fade in and out, each at a new random place in the sky every time.
Star stars[12];
uint32_t fireRng=0x9E3779B9u, lastFire=0;
bool fireReady=false;
// Weather uses the same 4-pixel cells and fire palette. Disabled = original campfire.
bool weatherActive=false;
int weatherKind=0;
float weatherDay=0, weatherCloud=0, weatherIntensity=0, weatherWind=0;
int weatherTarget[4]={0,0,0,0};
WeatherDrop weatherDrops[28];
uint8_t weatherRain[FV*FV];     // whole screen, cell (x,y) at (y+FE)*FV+x+FE
uint32_t weatherFrame=0, weatherRng=0xA341316Cu, weatherReceived=0;
uint32_t weatherRand() { weatherRng^=weatherRng<<13; weatherRng^=weatherRng>>17; weatherRng^=weatherRng<<5; return weatherRng; }
void setFireWeather(int enabled,int kind,int day,int cloud,int intensity,int wind) {
  bool starting=!weatherActive && enabled;
  weatherReceived=millis();
  weatherActive=enabled; weatherKind=kind;
  weatherTarget[0]=day; weatherTarget[1]=cloud; weatherTarget[2]=intensity; weatherTarget[3]=wind;
  if(starting) {
    weatherDay=day; weatherCloud=cloud; weatherIntensity=intensity; weatherWind=wind;
    for(auto &d:weatherDrops) { d.x=(int)(weatherRand()%FV)-FE; d.y=(int)(weatherRand()%FV)-FE; }
  }
}
void stepFireWeather() {
  if(weatherActive && (uint32_t)(millis()-weatherReceived)>7200000u) weatherActive=false;
  if(!weatherActive) return;
  weatherFrame++;
  weatherDay+=(weatherTarget[0]-weatherDay)*0.025f;
  weatherCloud+=(weatherTarget[1]-weatherCloud)*0.025f;
  weatherIntensity+=(weatherTarget[2]-weatherIntensity)*0.025f;
  weatherWind+=(weatherTarget[3]-weatherWind)*0.025f;
  memset(weatherRain,0,sizeof(weatherRain));
  if(weatherKind!=3 && weatherKind!=4) return;
  int count=constrain(5+(int)(weatherIntensity*0.23f),5,28);
  for(int i=0;i<count;i++) {
    auto &d=weatherDrops[i];
    d.x+=weatherWind*0.012f+(weatherKind==4 ? ((int)(weatherRand()%3)-1)*0.12f : 0);
    d.y+=weatherKind==4 ? 0.22f+(i%3)*0.09f : 1.7f+weatherIntensity*0.015f;
    if(d.y>=FG+FE) { d.y=-FE; d.x=(int)(weatherRand()%FV)-FE; }
    if(d.x<-FE) d.x+=FV; if(d.x>=FG+FE) d.x-=FV;
    int x=(int)floorf(d.x)+FE,y=(int)floorf(d.y)+FE;
    if(x<0 || x>=FV || y<0 || y>=FV) continue;
    weatherRain[y*FV+x]=weatherKind==4 ? 190 : 105;
    if(weatherKind==3 && y>0) weatherRain[(y-1)*FV+x]=65;
  }
}
// Three broad, moving pixel clouds; coverage changes their width and opacity.
int fireCloudAt(int x,int y) {
  if(!weatherActive || y>27 || weatherCloud<2) return 0;
  int shift=((int)(weatherFrame/14)*(weatherWind<0?-1:1))%76;
  int width=5+(int)(weatherCloud*0.19f), mask=0;
  for(int i=0;i<3;i++) {
    int center=((i*25+shift+152)%76)-12;
    int dx=x-center, dy=y-(6+i*6);
    if(dx*dx*25+dy*dy*width*width < width*width*25) mask=190;
  }
  // Overcast gets a continuous veil as well as distinct cloud silhouettes.
  return max(mask,(int)max(0.0f,(weatherCloud-60)*4));
}
uint16_t fireWeatherSky(int x,int y,uint16_t original) {
  if(!weatherActive || y>=41) return original;
  int r=(original>>11)<<3,g=((original>>5)&63)<<2,b=(original&31)<<3;
  uint16_t sky=mix565(r,g,b,70+y/2,115+y/2,150+y/3,(int)(weatherDay*2.3f));
  int cloud=fireCloudAt(x,y);
  if(cloud) {
    r=(sky>>11)<<3;g=((sky>>5)&63)<<2;b=(sky&31)<<3;
    int daylight=(int)weatherDay;
    sky=mix565(r,g,b,27+daylight/2,30+daylight/2,40+daylight/2,cloud);
  }
  if(weatherKind==5) {
    r=(sky>>11)<<3;g=((sky>>5)&63)<<2;b=(sky&31)<<3;
    int drift=((x+(int)(weatherFrame/8))%26)-13;
    int haze=65+y*2+(abs(drift)<8?20:0);
    sky=mix565(r,g,b,78,85,92,constrain(haze,0,175));
  }
  return sky;
}

// Dark red -> red -> orange -> yellow -> pale yellow -> white.
const uint8_t FIRE_PAL[9][3]={{110,16,16},{160,28,12},{206,52,12},{238,90,16},{250,130,24},
                              {255,168,40},{255,206,70},{255,236,140},{255,250,214}};
uint32_t fireRand() { fireRng^=fireRng<<13; fireRng^=fireRng>>17; fireRng^=fireRng<<5; return fireRng; }
uint16_t mix565(int r,int g,int b,int r2,int g2,int b2,int w) {   // w 0-255 toward the second color
  return rgb(r+((r2-r)*w>>8),g+((g2-g)*w>>8),b+((b2-b)*w>>8));
}
void fireLogLine(float x0,float y0,float x1,float y1) {
  // A log 3 cells thick, outlined, with a light cut end at both ends.
  for(int cy=0;cy<FG;cy++) for(int cx=0;cx<FG;cx++) {
    float dx=x1-x0, dy=y1-y0, l=dx*dx+dy*dy, t=constrain(((cx-x0)*dx+(cy-y0)*dy)/l,0.0f,1.0f);
    float ex=x0+t*dx-cx, ey=y0+t*dy-cy, d=sqrtf(ex*ex+ey*ey);
    if(d>1.6f) continue;
    uint8_t v=d>1.0f?1:2;
    if(t<=0.0f || t>=1.0f) v=d<0.6f?4:3;
    if(v>fireLog[cy*FG+cx] || fireLog[cy*FG+cx]==1) fireLog[cy*FG+cx]=v;
  }
}
// Night sky getting lighter toward the horizon, then dark ground (any row, also past the grid).
uint16_t fireBackAt(int cy) {
  return cy<41 ? rgb(max(0,8+cy/3),max(0,10+cy/4),max(0,26+cy/3)) : rgb(max(0,30-(cy-41)),max(0,20-(cy-41)/2),max(0,18-(cy-41)/2));
}
void fireInit() {
  memset(fireHeat,0,sizeof(fireHeat)); memset(fireLog,0,sizeof(fireLog));
  for(int cy=0;cy<FG;cy++) {
    fireSpan[cy][0]=FG; fireSpan[cy][1]=-1;
    for(int cx=0;cx<FG;cx++) {
      float px=FOX+cx*FCELL+2-CX, py=FOY+cy*FCELL+2-CY, r=sqrtf(px*px+py*py);
      if(r<=104) { if(fireSpan[cy][0]==FG) fireSpan[cy][0]=cx; fireSpan[cy][1]=cx; }   // where stars may be
      fireBack[cy*FG+cx]=fireBackAt(cy);
      float gx=(cx-25.5f)/19.0f, gy=(cy-43.0f)/7.0f, g=1.0f-sqrtf(gx*gx+gy*gy);
      fireGlowW[cy*FG+cx]= cy>=41 && g>0 ? (uint8_t)(min(1.0f,g*1.4f)*150) : 0;
    }
  }
  for(auto &st:stars) { placeStar(st); st.age=fireRand()%st.life; }   // already twinkling at different points
  fireLogLine(14,46,34,38); fireLogLine(18,38,38,46);
  for(auto &sp:sparks) sp.life=0;
  fireReady=true;
}
void fireStep() {
  // Fuel row: hottest in the middle, flickering.
  for(int x=0;x<FG;x++) {
    float d=fabsf(x-25.5f)/9.5f;
    int h=d<1 ? (int)(FIRE_MAX*(1.0f-0.35f*d*d)) - (int)(fireRand()%9) + ((fireRand()&15)==0 ? 6 : 0) : 0;
    fireHeat[(FH-1)*FG+x]=constrain(h,0,FIRE_MAX);
  }
  // Heat rises one row with a random sideways drift (this makes the flame tongues) and
  // cools a little at random; blending with the previous frame keeps it from looking grainy.
  // Cooling grows away from the middle (narrower higher up) and near the top (tips).
  for(int y=1;y<FH;y++) for(int x=0;x<FG;x++) {
    int p=fireHeat[y*FG+x];
    uint32_t r=fireRand();
    int bias=weatherActive && (int)(r>>16)%100<(int)fabsf(weatherWind)*0.35f ? (weatherWind>0?1:-1) : 0;
    int nx=constrain(x+(int)(r%3)-1+bias,0,FG-1);
    int half=2+(y*8)/FH, off=abs(nx*2-51)/2;
    int cool=(r>>3)&1;
    if(off>half) cool+=1+((r>>5)&1);
    if(y<13) cool+=((r>>7)%3)==0;
    int h=p>cool ? p-cool : 0;
    uint8_t &d=fireHeat[(y-1)*FG+nx];
    d=(h*3+d)/4;
  }
  // Sparks: born at the fire, float up with a wobble, fade.
  for(auto &sp:sparks) {
    if(sp.life) { sp.y-=0.55f; sp.x+=((int)(fireRand()%3)-1)*0.4f+(weatherActive?weatherWind*0.008f:0); sp.life--; continue; }
    if(fireRand()%24==0) { sp.x=19+fireRand()%14; sp.y=24+fireRand()%8; sp.life=12+fireRand()%18; sp.hot=fireRand()&1; }
  }
  for(auto &st:stars) if(++st.age>=st.life) placeStar(st);
  stepFireWeather();
}
// A new place in the sky: inside the circle, above the flames (clear of their middle), not on
// another star; it then lives 3-10 s (at ~14 fire frames a second).
void placeStar(Star &st) {
  for(int tries=0;tries<20;tries++) {
    int y=1+fireRand()%30, x=fireSpan[y][0]+1+fireRand()%max(1,fireSpan[y][1]-fireSpan[y][0]-1);
    if(y>10 && abs(x*2-51)<26) continue;   // where the flame tips reach
    bool taken=false;
    for(auto &o:stars) if(&o!=&st && abs(o.x-x)<=2 && abs(o.y-y)<=2) taken=true;
    if(taken) continue;
    st.x=x; st.y=y; break;
  }
  st.age=0; st.life=40+fireRand()%100;
}
// Brightness 0-255: fades in, holds, fades out.
int starLight(const Star &st) {
  int a=st.age, l=st.life, edge=l/4;
  return a<edge ? a*255/edge : a>l-edge ? (l-a)*255/edge : 255;
}
uint16_t fireBaseCell(int cx,int cy,int flick) {
  bool grid=cx>=0 && cx<FG && cy>=0 && cy<FG;   // past the grid: only sky / ground (and weather)
  uint8_t lg=grid ? fireLog[cy*FG+cx] : 0;
  if(lg) {   // logs in front of the flames, lit from above
    int lit=cy<41 ? 40 : 0;
    switch(lg) {
      case 1: return rgb(34,18,12);
      case 2: return rgb(96+lit,54+lit/3,28);
      case 3: return rgb(214,160,98);
      default: return rgb(150,96,52);
    }
  }
  if(grid && cy<FH) {
    int h=fireHeat[cy*FG+cx];
    if(h>=5) { const uint8_t *c=FIRE_PAL[min(8,(h-5)*9/(FIRE_MAX-4))]; return rgb(c[0],c[1],c[2]); }
  }
  for(auto &sp:sparks) if(sp.life && (int)sp.x==cx && (int)sp.y==cy) return sp.hot&&sp.life>8 ? rgb(255,220,120) : rgb(240,120,40);
  uint16_t b=fireWeatherSky(cx,cy,grid ? fireBack[cy*FG+cx] : fireBackAt(cy)); uint8_t w=grid ? fireGlowW[cy*FG+cx] : 0;
  if(cy<32) for(auto &st:stars) if(st.x==cx && st.y==cy) {
    int r=(b>>11)<<3, g=((b>>5)&63)<<2, bl=(b&31)<<3;
    int light=starLight(st);
    if(weatherActive) {
      light=(int)(light*(100-weatherDay)/100)*(255-fireCloudAt(cx,cy))/255;
      if(weatherKind==5 || weatherCloud>95) light=0;
    }
    return mix565(r,g,bl,190,200,240,light);
  }
  if(!w) return b;
  int r=(b>>11)<<3, g=((b>>5)&63)<<2, bl=(b&31)<<3;
  return mix565(r,g,bl,150,70,24,(w*flick)>>8);
}
uint16_t fireCell(int cx,int cy,int flick) {
  uint16_t color=fireBaseCell(cx,cy,flick);
  if(!weatherActive) return color;
  int overlay=weatherRain[(cy+FE)*FV+cx+FE];
  if((weatherKind==3 || weatherKind==4) && overlay) {
    int r=(color>>11)<<3,g=((color>>5)&63)<<2,b=(color&31)<<3;
    return weatherKind==4 ? mix565(r,g,b,215,225,235,overlay) : mix565(r,g,b,110,145,180,overlay);
  }
  return color;
}

// The whole screen, one row of cells (240 x 4 px = 1920 bytes) at a time. A running timer is
// drawn into the same rows (r 117-119), so the fire never paints over it and it never flickers.
void drawFire() {
  int flick=170+(int)(fireRand()%60);
  uint16_t *row=(uint16_t*)photoBuf;
  const int W=FV*FCELL;
  bool timer=cdState!=T_OFF;
  for(int cy=-FE;cy<FG+FE;cy++) {
    for(int cx=-FE;cx<FG+FE;cx++) {
      uint16_t c=fireCell(cx,cy,flick);
      for(int k=0;k<FCELL;k++) row[(cx+FE)*FCELL+k]=c;
    }
    for(int k=1;k<FCELL;k++) memcpy(row+k*W,row,W*2);
    int y0=(cy+FE)*FCELL;
    if(timer) for(int k=0;k<FCELL;k++) {
      int dy=y0+k-CY;
      if(abs(dy)>RING_OUT) continue;
      for(int x=0;x<W;x++) {
        int dx=x-CX, d2=dx*dx+dy*dy;
        if(d2<RING_IN*RING_IN || d2>RING_OUT*RING_OUT) continue;
        float a=atan2f((float)dx,(float)-dy)*RAD_TO_DEG; if(a<0) a+=360.0f;
        uint16_t c=cdColor((int)(a/2)*2+1.0f);
        if(c!=C_BLACK) row[k*W+x]=c;   // a blinking alarm shows the sky in its off moments
      }
    }
    tft.drawRGBBitmap(0,y0,row,W,FCELL);
  }
}
void enterFire() {
  closeStreamDisplay();
  if(!fireReady) fireInit();
  active=FIRE_SCREEN; sliding=false;
  if(!keepScreen) tft.fillScreen(GC9A01A_BLACK);
  for(int i=0;i<30;i++) fireStep();   // start with flames already up
  lastFire=0; cdDirty=true;
}
void updateFire(uint32_t now) {
  if(now-lastFire>=FIRE_MS) { lastFire=now; uint32_t t=micros(); fireStep(); drawFire(); perfNote(perfFire,t); }
  cdDirty=false;                      // drawFire draws the timer into the scene
}

// ----- screen saver -----
// A face chosen with PLAY (by the app or an AI) restarts the saver countdown.
void armIdle(int slot,uint32_t now) { chosenSlot=slot; idleStart=now; idleStage=0; idleArmed=true; }
// Back to the chosen face if the saver is showing.
void wakeFromIdle(uint32_t now) {
  if(!idleArmed) return;
  if(idleStage>0 && chosenSlot>=0 && validMode(modes[chosenSlot]) && active!=chosenSlot) activate(chosenSlot);
  idleStage=0; idleStart=now;
}
void startSaver() {
  bool overlay=saver[2]!=0;
  if(saver[1]==SV_CLOCK && clockSynced) { enterClock(); return; }   // never show an unset clock
  if(saver[1]==SV_FIRE) { enterFire(); return; }
  if(saver[1]==SV_PHOTO || saver[1]==SV_SLIDES) {
    int id=hasPhoto(currentPhoto)?currentPhoto:nextPhoto(-1);
    if(id>=0 && showPhotoScreen(id,overlay,saver[1]==SV_SLIDES)) return;
  }
  // Sleep saver, and the fallback when there is no clock time or no photo yet.
  if(validMode(modes[SLEEPY_SLOT]) && active!=SLEEPY_SLOT) activate(SLEEPY_SLOT);
}
// ----- saver notice -----
uint16_t noticeColor(float a) {
  if(noticeSeg<0) return C_BLACK;
  if(mono) return a<noticeSeg*2.0f ? rgb(200,200,200) : rgb(40,40,40);
  return a<noticeSeg*2.0f ? rgb(190,140,255) : rgb(36,28,52);   // filled part bright, rest a dim track
}
void updateNotice(uint32_t now) {
  int seg=-1;
  // Only on a face, only while the countdown runs, and never on top of a running timer.
  if(active>=0 && idleArmed && idleStage==0 && saver[1]!=SV_OFF && saver[0]>0 && cdState==T_OFF) {
    int32_t left=saver[0]*1000-(int32_t)(now-idleStart);
    if(left>0 && left<=NOTICE_MS) seg=constrain(RING_SEGS-(int)((int64_t)left*RING_SEGS/NOTICE_MS),0,RING_SEGS);
  }
  noticeSeg=seg;
}
// Screen-only parts: the whole ring when it appears or goes away, else just the new segments.
void flushNotice() {
  if(noticeSeg==noticeDrawn) return;
  if(noticeSeg<0 || noticeDrawn<0 || noticeSeg<noticeDrawn) {
    ringArc(tft,0,0,240,240,0,360,TIMER_RING,noticeColor);
    if(noticeSeg<0) cdDirty=true;   // gone: let a timer that may have started repaint its ring
  } else {
    ringArc(tft,0,0,240,240,noticeDrawn*2.0f,noticeSeg*2.0f,TIMER_RING,noticeColor);
  }
  noticeDrawn=noticeSeg;
}
void updateIdle(uint32_t now) {
  if(!idleArmed || saver[1]==SV_OFF || saver[0]<=0 || now-lastIdleCheck<500) return;
  lastIdleCheck=now;
  uint32_t secs=(now-idleStart)/1000;
  if(idleStage==0 && secs>=(uint32_t)saver[0]) { idleStage=1; startSaver(); }
  else if(idleStage==1 && active==SLEEPY_SLOT && secs>=2u*(uint32_t)saver[0]) {
    idleStage=2;
    if(validMode(modes[SLEEPING_SLOT])) activate(SLEEPING_SLOT);
  }
}

// Checksum of a stored slot, so the Mac can skip re-sending identical idle faces.
uint32_t modeSum(const Mode &m) {
  if(!validMode(m)) return 0;
  uint32_t s=m.count;
  for(uint32_t i=0;i<m.count;i++) for(int j=0;j<F_COUNT;j++) s=s*31u+(uint32_t)(m.frames[i].v[j]+20000);
  return s;
}

// ----- drawing helpers in screen coordinates -----
void sRect(int x,int y,int w,int h,uint16_t c) { canvas.fillRect(x-OX,y-OY,w,h,c); }
void sRound(int x,int y,int w,int h,int r,uint16_t c) { canvas.fillRoundRect(x-OX,y-OY,w,h,r,c); }
void sCircle(int x,int y,int r,uint16_t c) { canvas.fillCircle(x-OX,y-OY,r,c); }
void sTri(int x0,int y0,int x1,int y1,int x2,int y2,uint16_t c) { canvas.fillTriangle(x0-OX,y0-OY,x1-OX,y1-OY,x2-OX,y2-OY,c); }
void sLine(int x0,int y0,int x1,int y1,uint16_t c) { canvas.drawLine(x0-OX,y0-OY,x1-OX,y1-OY,c); }
void sThick(int x0,int y0,int x1,int y1,int t,uint16_t c) { for(int k=0;k<t;k++) sLine(x0,y0+k,x1,y1+k,c); }
void sText(int x,int y,char ch,uint16_t c) {
  canvas.setTextSize(3); canvas.setTextColor(c); canvas.setCursor(x-OX,y-OY); canvas.print(ch);
}
void heart(int x,int y,float s,uint16_t c) {
  int r=max(2,(int)roundf(6*s)), dx=(int)roundf(5*s), dy=(int)roundf(4*s);
  sCircle(x-dx,y-dy,r,c); sCircle(x+dx,y-dy,r,c);
  sTri(x-(int)roundf(11*s),y-(int)roundf(2*s),x+(int)roundf(11*s),y-(int)roundf(2*s),x,y+(int)roundf(11*s),c);
}
void drop(int x,int y,uint16_t c) { sCircle(x,y,4,c); sTri(x-4,y-1,x+4,y-1,x,y-9,c); }
void star(int x,int y,int len,uint16_t c) {
  sTri(x,y-len,x-2,y,x+2,y,c); sTri(x,y+len,x-2,y,x+2,y,c);
  sTri(x-len,y,x,y-2,x,y+2,c); sTri(x+len,y,x,y-2,x,y+2,c);
}
float phase(uint32_t now,float period,float offset) { return fmodf(now/period+offset,1.0f); }
// A round-ended stroke of radius r (for fingers).
void sStroke(float x0,float y0,float x1,float y1,int r,uint16_t c) {
  float dx=x1-x0, dy=y1-y0; int n=max(1,(int)(sqrtf(dx*dx+dy*dy)/2));
  for(int k=0;k<=n;k++) sCircle((int)roundf(x0+dx*k/n),(int)roundf(y0+dy*k/n),r,c);
}
// Waving hand at the right of the face: palm plus four fingers and a thumb, rocking.
void waveHand(uint32_t now,uint16_t c) {
  float hx=192, hy=166, rock=0.3f*sinf(now/150.0f);
  const float spread[4]={-0.6f,-0.2f,0.2f,0.6f}, len[4]={15,19,19,15};
  for(int k=0;k<4;k++) {
    float a=rock+spread[k];
    sStroke(hx+sinf(a)*11,hy-cosf(a)*11,hx+sinf(a)*(11+len[k]),hy-cosf(a)*(11+len[k]),3,c);
  }
  float ta=rock-1.25f;
  sStroke(hx+sinf(ta)*8,hy-cosf(ta)*8,hx+sinf(ta)*19,hy-cosf(ta)*19,4,c);
  sCircle((int)hx,(int)hy,13,c);
}
// Light bulb above the right eye, its rays pulsing.
void bulb(uint32_t now) {
  int bx=190, by=60;   // inside the face canvas (it starts at y 30)
  uint16_t glass=rgb(255,225,90), base=rgb(170,170,170);
  float pulse=0.5f+0.5f*sinf(now/180.0f);
  for(int k=0;k<5;k++) {
    float a=(-60+k*30)*DEG_TO_RAD, r0=13, r1=17+3*pulse;
    sStroke(bx+sinf(a)*r0,by-cosf(a)*r0,bx+sinf(a)*r1,by-cosf(a)*r1,1,glass);
  }
  sCircle(bx,by,9,glass);
  sRect(bx-5,by+7,10,7,base);
  sRect(bx-5,by+9,10,1,C_BLACK); sRect(bx-5,by+12,10,1,C_BLACK);
}
// Two hands pressed together under the mouth (hoping, praying), bobbing a little.
void prayHands(uint32_t now,uint16_t c) {
  int y=(int)roundf(2*sinf(now/260.0f));
  sStroke(107,198+y,117,166+y,8,c); sStroke(133,198+y,123,166+y,8,c);   // two palms leaning in
  sLine(120,160+y,120,209,C_BLACK);                                    // the gap between them
}
// Salute at the right brow: fingers together as a flat blade, palm and forearm going down.
void saluteHand(uint32_t now,uint16_t c) {
  float y=2*sinf(now/200.0f);
  sStroke(162,60+y,202,70+y,7,c);    // fingers
  sStroke(200,70+y,210,88+y,9,c);    // palm
  sStroke(212,88+y,218,124,6,c);     // forearm
}
// Facepalm: a flat hand over the left eye, fingers together up across the forehead, wrist
// down-left, pressing a little.
void palmHand(uint32_t now,uint16_t c) {
  float hx=84, hy=80+1.5f*sinf(now/400.0f);
  const float a[4]={0.42f,0.62f,0.82f,1.02f}, len[4]={24,30,30,25};
  for(int k=0;k<4;k++) sStroke(hx+sinf(a[k])*14,hy-cosf(a[k])*14,hx+sinf(a[k])*(14+len[k]),hy-cosf(a[k])*(14+len[k]),5,c);
  sStroke(72,hy+14,38,150,9,c);      // wrist and forearm
  sCircle((int)hx,(int)roundf(hy),19,c);
}

void drawEye(int e,float open,int shape,int ex,int ey,uint16_t col,uint32_t now) {
  if(shape!=EYE_NORMAL && open<20) { sRound(ex-11,ey-2,22,4,2,col); return; }
  switch(shape) {
    case EYE_NORMAL: { int h=max(2,(int)roundf(15*open/100)); sRound(ex-10,ey-h,20,h*2,min(9,h),col); break; }
    case EYE_HAPPY: for(int dx=-11;dx<=11;dx++){ float u=dx/11.0f; sRect(ex+dx,ey+3-(int)roundf(9*(1-u*u)),1,4,col);} break;
    case EYE_CALM:  for(int dx=-11;dx<=11;dx++){ float u=dx/11.0f; sRect(ex+dx,ey-5+(int)roundf(9*(1-u*u)),1,4,col);} break;
    case EYE_CROSS: for(int k=-1;k<=1;k++){ sLine(ex-10+k,ey-10,ex+10+k,ey+10,col); sLine(ex+10+k,ey-10,ex-10+k,ey+10,col);} break;
    case EYE_HEART: heart(ex,ey,1.0f,rgb(255,70,120)); break;
    case EYE_SPIRAL: { float rot=now/180.0f; for(float a=0;a<12.5f;a+=0.25f){ float r=a*1.05f;
        sRect(ex+(int)roundf(cosf(a+rot)*r)-1,ey+(int)roundf(sinf(a+rot)*r)-1,2,2,col);} break; }
    case EYE_STAR: star(ex,ey,13,col); sTri(ex-4,ey,ex,ey-4,ex+4,ey,col); sTri(ex-4,ey,ex,ey+4,ex+4,ey,col); break;
    case EYE_DOT: sCircle(ex,ey,4,col); break;
    case EYE_BIG: sCircle(ex,ey,13,col); sCircle(ex+4,ey-5,4,C_BLACK); sCircle(ex-5,ey+5,2,C_BLACK); break;
    case EYE_SQUEEZE: { int d=e==0?1:-1, tip=ex+7*d, back=ex-7*d;
        for(int k=-1;k<=1;k++){ sLine(back,ey-8+k,tip,ey+k,col); sLine(tip,ey+k,back,ey+8+k,col);} break; }
  }
}

void renderFace(const Pose &p,uint32_t now) {
  uint16_t col=rgb((int)p.rgb[0],(int)p.rgb[1],(int)p.rgb[2]);
  int sx=(int)roundf(p.v[P_SHAKE]*sinf(now*0.071f)), sy=(int)roundf(p.v[P_SHAKE]*0.6f*cosf(now*0.093f));
  int ex[2], ey=90+(int)p.v[P_Y]+sy;
  for(int e=0;e<2;e++) ex[e]=80+80*e+(int)p.v[P_X]+sx;
  if(p.fx&FX_BLUSH) for(int e=0;e<2;e++) sRound(ex[e]-13,ey+17,26,8,4,rgb(240,100,140));
  for(int e=0;e<2;e++) drawEye(e,p.v[P_LEFT+e],p.eyes,ex[e],ey,col,now);
  if(p.v[P_LIFT]>=0.5f) {
    float bY=ey-14-p.v[P_LIFT]*1.5f, d=p.v[P_BROW]*0.6f;
    for(int e=0;e<2;e++) {
      int outer=e==0?ex[e]-11:ex[e]+11, inner=e==0?ex[e]+11:ex[e]-11;
      sThick(outer,(int)roundf(bY+d),inner,(int)roundf(bY-d),4,col);
    }
  }
  int w=max(5,(int)p.v[P_WIDTH]/2), mx=120+(int)(p.v[P_X]*0.3f)+sx;
  for(int x=-w;x<=w;x++) {
    float u=(float)x/w, curve=1-u*u;
    int y=142+sy+(int)(p.v[P_SMILE]*curve-p.v[P_TILT]*(u+1)*0.5f);
    int opening=(int)(p.v[P_OPEN]*curve);
    sRect(mx+x,y-opening/2-2,1,opening+5,col);
  }
  uint16_t water=rgb(90,170,255), gold=rgb(255,235,140);
  if(p.fx&FX_TEAR) for(int e=0;e<2;e++) {
    float q=phase(now,1500,e*0.5f); drop(e==0?ex[0]-7:ex[1]+7,ey+12+(int)(q*34),water);
  }
  if(p.fx&FX_SWEAT) drop(186,70+(int)(phase(now,2200,0)*10),water);
  if(p.fx&FX_ZZZ) for(int i=0;i<3;i++) {
    float q=phase(now,2400,i/3.0f); int zx=160+(int)(q*30), zy=88-(int)(q*42), s=5+(int)(q*6);
    sThick(zx-s,zy-s,zx+s,zy-s,2,col); sThick(zx+s,zy-s,zx-s,zy+s,2,col); sThick(zx-s,zy+s,zx+s,zy+s,2,col);
  }
  if(p.fx&FX_HEARTS) for(int i=0;i<2;i++) {
    float q=phase(now,2000,i*0.5f); heart(i?182:58,95-(int)(q*45),0.5f+q*0.3f,rgb(255,90,140));
  }
  if(p.fx&FX_ANGER) {
    float s=1+0.25f*sinf(now/120.0f); int cx=178, cy=52, a=(int)roundf(3*s), b=(int)roundf(9*s);
    uint16_t red=rgb(255,50,50);
    for(int qx=-1;qx<=1;qx+=2) for(int qy=-1;qy<=1;qy+=2) {
      // One bracket per corner: together they form the cartoon "vein" mark.
      int bx=cx+qx*a-(qx>0?0:2), by=cy+qy*a-(qy>0?0:2);
      sRect(bx,min(cy+qy*a,cy+qy*b),2,b-a,red);
      sRect(min(cx+qx*a,cx+qx*b),by,b-a,2,red);
    }
  }
  int bob=(int)roundf(3*sinf(now/300.0f));
  if(p.fx&FX_QUESTION) sText(178,38+bob,'?',col);
  if(p.fx&FX_EXCLAIM) sText(p.fx&FX_QUESTION?156:182,38-bob,'!',rgb(255,215,60));
  if(p.fx&FX_SPARKLE) {
    const int pts[3][2]={{52,58},{192,100},{62,172}};
    for(int i=0;i<3;i++) star(pts[i][0],pts[i][1],3+(int)roundf(4*fabsf(sinf(now/250.0f+i*2))),gold);
  }
  if(p.fx&FX_NOTE) for(int i=0;i<2;i++) {
    float q=phase(now,1800,i*0.5f); int nx=i?184:54, ny=82-(int)(q*30);
    sCircle(nx,ny,4,col); sRect(nx+3,ny-14,2,14,col); sThick(nx+4,ny-14,nx+9,ny-9,2,col);
  }
  if(p.fx&FX_WAVE) waveHand(now,col);
  if(p.fx&FX_BULB) bulb(now);
  if(p.fx&FX_PRAY) prayHands(now,col);
  if(p.fx&FX_SALUTE) saluteHand(now,col);
  if(p.fx&FX_PALM) palmHand(now,col);
}
// Monochrome style: the face canvas in grays (luminance) just before it goes to the LCD.
void toGray(uint16_t *px,int n) {
  for(int i=0;i<n;i++) {
    uint16_t c=px[i]; int r=(c>>11)<<3, g=((c>>5)&63)<<2, b=(c&31)<<3;
    int y=(r*77+g*150+b*29)>>8; px[i]=rgb(y,y,y);
  }
}

void drawFace() {
  uint32_t now=millis();
  if(now-lastDraw<40 || !canvas.getBuffer()) return;
  lastDraw=now;
  uint32_t perfStart=micros();
  Frame &f=modes[active].frames[target];
  uint32_t elapsed=now-frameStart;
  float t=constrain(elapsed/(float)f.v[F_MOVE],0.0f,1.0f); t=t*t*(3-2*t);
  for(int i=0;i<11;i++) pose.v[i]=fromPose.v[i]+(f.v[CONT[i]]-fromPose.v[i])*t;
  for(int i=0;i<3;i++) pose.rgb[i]=fromPose.rgb[i]+(PALETTE[f.v[F_COLOR]][i]-fromPose.rgb[i])*t;
  // Shapes and effects switch halfway through the transition.
  pose.eyes=t<0.5f?fromPose.eyes:f.v[F_EYES];
  pose.fx=t<0.5f?fromPose.fx:f.v[F_FX];
  if(elapsed >= (uint32_t)(f.v[F_MOVE]+f.v[F_HOLD])) {
    fromPose=pose;
    target=(target+1)%modes[active].count; frameStart=now;
  }
  updateRing(now);
  flushNotice();
  flushCountdown(TIMER_RING);
  canvas.fillScreen(C_BLACK);
  renderFace(pose,now);
  // Ring corners that fall inside the face canvas.
  ringArc(canvas,OX,OY,CW,CH,0,360,OWNER_RING,ringColor);
  if(cdState!=T_OFF) ringArc(canvas,OX,OY,CW,CH,0,360,TIMER_RING,cdColor);
  else if(noticeSeg>=0) ringArc(canvas,OX,OY,CW,CH,0,360,TIMER_RING,noticeColor);
  if(mono) toGray(canvas.getBuffer(),CW*CH);
  tft.drawRGBBitmap(OX,OY,canvas.getBuffer(),CW,CH);
  perfNote(perfFace,perfStart);
}

// ----- touch: swipe left/right to go face -> campfire -> clock -> face -----
// The board switches by itself and tells the Mac ("EVT SCREEN:<face|fire|clock>") so the
// menu bar face can follow; the app ignores lines it does not expect.
uint8_t touchChip=0;              // chip id (0xB4 CST816S, 0xB5 T, 0xB6 D); 0 = no touch panel
bool touching=false;
int touchX0=0, touchY0=0, touchX1=0, touchY1=0;
uint32_t touchStart=0, lastTouchPoll=0;
const int SWIPE_MIN=50;           // px across the 240 px screen
bool tpRead(uint8_t reg,uint8_t *buf,int n) {
  Wire.beginTransmission(TP_ADDR); Wire.write(reg);
  if(Wire.endTransmission(false)!=0) return false;
  if(Wire.requestFrom((int)TP_ADDR,n)!=n) return false;
  for(int i=0;i<n;i++) buf[i]=Wire.read();
  return true;
}
void touchInit() {
  pinMode(TP_RST,OUTPUT); digitalWrite(TP_RST,LOW); delay(10); digitalWrite(TP_RST,HIGH); delay(60);
  Wire.begin(TP_SDA,TP_SCL,400000);
  uint8_t id=0;
  if(!tpRead(0xA7,&id,1) || !id) { touchChip=0; return; }
  touchChip=id;
  Wire.beginTransmission(TP_ADDR); Wire.write(0xFE); Wire.write(1); Wire.endTransmission();   // no auto sleep
}
void screenEvent(const char *name) {
  if(Usb) Usb.printf("EVT SCREEN:%s\r\n",name);
}
// 0 face (or a photo), 1 campfire, 2 clock.
int screenIndex() { return active==FIRE_SCREEN ? 1 : active==CLOCK_SCREEN ? 2 : 0; }
bool showScreen(int s) {
  if(s==1) { enterFire(); saveActive(FIRE_SCREEN); idleArmed=false; screenEvent("fire"); return true; }
  if(s==2) {
    if(!clockSynced) return false;   // never show an unset clock
    enterClock(); saveActive(-1); idleArmed=false; screenEvent("clock"); return true;
  }
  int slot=chosenSlot>=0 && validMode(modes[chosenSlot]) ? chosenSlot : lastFace;
  if(slot<0 || !validMode(modes[slot])) return false;
  activate(slot); armIdle(slot,millis()); saveActive(slot); screenEvent("face");
  return true;
}
void swipe(int dir) {
  for(int k=1;k<3;k++) if(showScreen((screenIndex()+dir*k+3)%3)) return;
}

// ----- swipe slide: the current and the next screen move with the finger, like a phone -----
// Both screens are drawn whole (rings, ticks and all) into two full-screen frames in the
// board's PSRAM and sent side by side, shifted by the finger. Without PSRAM a swipe still
// switches, just without the slide.
// Frames 0 and 1 hold the two screens; frame 2 is what is sent: both, side by side, as one
// picture in one transfer (two transfers showed a seam where the second one was still drawing).
GFXcanvas16 *slideFrame[3]={nullptr,nullptr,nullptr};   // 240 x 240 each, allocated on the first slide
bool slideTouch=false, slideTried=false;
int slideDir=0, slideFrom=0, slideTo=0;
float slideOffset=0, slideAnimFrom=0, slideAnimTo=0;
uint32_t slideAnimStart=0, lastSlideDraw=0;
const uint32_t SLIDE_MS=220;      // finishing (or springing back) after the finger lifts
int swipeFace() {
  int slot=chosenSlot>=0 && validMode(modes[chosenSlot]) ? chosenSlot : lastFace;
  return slot>=0 && validMode(modes[slot]) ? slot : -1;
}
bool screenAvailable(int s) { return s==1 || (s==2 && clockSynced) || (s==0 && swipeFace()>=0); }
// Screen s exactly as it looks now (or, for a face not shown yet, its first frame), into g.
void composeFull(int s,Adafruit_GFX &g,uint32_t now) {
  g.fillScreen(C_BLACK);
  if(s==1) {
    for(int cy=-FE;cy<FG+FE;cy++) for(int cx=-FE;cx<FG+FE;cx++)
      g.fillRect(FOX+cx*FCELL,FOY+cy*FCELL,FCELL,FCELL,fireCell(cx,cy,200));
  } else if(s==2) {
    composeClock(g,0,0);
  } else {
    canvas.fillScreen(C_BLACK);
    renderFace(active>=0 ? pose : previewPose(swipeFace()),now);
    if(mono) toGray(canvas.getBuffer(),CW*CH);
    g.drawRGBBitmap(OX,OY,canvas.getBuffer(),CW,CH);
    ringArc(g,0,0,240,240,0,360,OWNER_RING,ringColor);
    if(cdState!=T_OFF) ringArc(g,0,0,240,240,0,360,TIMER_RING,cdColor);
    else if(noticeSeg>=0) ringArc(g,0,0,240,240,0,360,TIMER_RING,noticeColor);
    return;
  }
  if(cdState!=T_OFF) ringArc(g,0,0,240,240,0,360,OWNER_RING,cdColor);   // the timer on the fire and clock
}
void drawSlide(uint32_t now) {
  uint32_t t=micros();
  int off=(int)lroundf(slideOffset);
  uint16_t *out=slideFrame[2]->getBuffer();
  for(int k=0;k<2;k++) {
    int x0=off+(k ? (slideDir>0 ? 240 : -240) : 0);
    if(x0>=240 || x0<=-240) continue;
    composeFull(k ? slideTo : slideFrom,*slideFrame[k],now);
    int a=max(0,-x0), b=min(240,240-x0);
    uint16_t *src=slideFrame[k]->getBuffer();
    for(int y=0;y<240;y++) memcpy(out+y*240+x0+a,src+y*240+a,(b-a)*2);
  }
  tft.drawRGBBitmap(0,0,out,240,240);
  perfNote(perfSlide,t);
}
bool startSlide(int dir) {
  int from=screenIndex(), to=-1;
  for(int k=1;k<3 && to<0;k++) if(screenAvailable((from+dir*k+3)%3)) to=(from+dir*k+3)%3;
  if(to<0 || !canvas.getBuffer() || !psramFound()) return false;
  for(int k=0;k<3;k++) {
    if(!slideFrame[k]) slideFrame[k]=new GFXcanvas16(240,240);
    if(!slideFrame[k]->getBuffer()) return false;
  }
  if(to==1 && !fireReady) { fireInit(); for(int i=0;i<30;i++) fireStep(); }
  sliding=true; slideTouch=true; slideDir=dir; slideFrom=from; slideTo=to; slideOffset=0; lastSlideDraw=0;
  return true;
}
void endSlide(bool commit) {
  sliding=false;
  if(!commit) return;              // the screen that stayed is already back, whole
  keepScreen=true;
  showScreen(slideTo);             // already on screen: entering it draws nothing new
  keepScreen=false;
}
void updateSlide(uint32_t now) {
  bool done=false;
  if(!slideTouch) {
    float t=constrain((now-slideAnimStart)/(float)SLIDE_MS,0.0f,1.0f), e=1.0f-(1.0f-t)*(1.0f-t)*(1.0f-t);
    slideOffset=slideAnimFrom+(slideAnimTo-slideAnimFrom)*e;
    done=t>=1.0f;
  }
  if((slideFrom==1 || slideTo==1) && now-lastFire>=FIRE_MS) { lastFire=now; fireStep(); }
  if(done || now-lastSlideDraw>=16) { lastSlideDraw=now; drawSlide(now); }
  if(done) endSlide(slideAnimTo!=0);
}
// ----- backlight (BLK on D0): brightness, off while asleep or at night; a touch or an alarm
// lights it again. LIGHT:<percent 10-100>:<off while sleeping 0/1>:<off at night 0/1>:<from h>:<to h>
uint8_t lightPct=100, lightFrom=0, lightTo=7;
bool lightOffSleeping=false, lightNight=false, wakeTouch=false;
float lightNow=-1;                // current level 0-255 (it fades), -1 before the first update
uint32_t wakeUntil=0, lastLight=0;
const uint32_t TOUCH_WAKE_MS=30000;
bool nightNow() {
  if(!lightNight || !clockSynced || lightFrom==lightTo) return false;
  int h,m,s; clockNow(h,m,s);
  return lightFrom<lightTo ? h>=lightFrom && h<lightTo : h>=lightFrom || h<lightTo;
}
bool screenDark(uint32_t now) {
  if(cdState==T_ALARM || (int32_t)(wakeUntil-now)>0) return false;
  return (lightOffSleeping && active==SLEEPING_SLOT) || nightNow();
}
void updateLight(uint32_t now) {
  if(lightNow>=0 && now-lastLight<15) return;
  lastLight=now;
  float target=screenDark(now) ? 0 : lightPct*255/100.0f;
  if(lightNow<0) lightNow=target;
  else lightNow+=constrain(target-lightNow,-13.0f,13.0f);   // about 0.3 s from off to full
  ledcWrite(TFT_BL,(int)lroundf(lightNow));
}
void updateTouch(uint32_t now) {
  if(!touchChip || now-lastTouchPoll<20) return;
  lastTouchPoll=now;
  uint8_t b[5];
  if(!tpRead(0x02,b,5)) return;
  int x=((b[1]&0x0F)<<8)|b[2], y=((b[3]&0x0F)<<8)|b[4];
  if(b[0]&0x0F) {
    if(!touching) {
      touching=true; slideTried=false; touchX0=x; touchY0=y; touchStart=now;
      wakeTouch=screenDark(now);       // a touch on a dark screen only lights it
    }
    wakeUntil=now+TOUCH_WAKE_MS;
    touchX1=x; touchY1=y;
    if(wakeTouch) return;
    int dx=touchX1-touchX0, dy=touchY1-touchY0;
    if(!sliding && !slideTried && abs(dx)>12 && abs(dx)>abs(dy) && active!=PHOTO_SCREEN && active!=STREAM_SCREEN) {
      slideTried=true; startSlide(dx<0 ? 1 : -1);
    }
    if(sliding && slideTouch) slideOffset=slideDir>0 ? constrain((float)dx,-240.0f,0.0f) : constrain((float)dx,0.0f,240.0f);
  } else if(touching) {
    touching=false;
    if(wakeTouch) { wakeTouch=false; return; }
    int dx=touchX1-touchX0, dy=touchY1-touchY0;
    bool flick=abs(dx)>=SWIPE_MIN && abs(dx)*2>abs(dy)*3 && now-touchStart<1500;
    if(sliding && slideTouch) {
      // Far enough, or a quick flick: finish. Otherwise spring back.
      bool go=fabsf(slideOffset)>=70 || (flick && now-touchStart<400);
      slideTouch=false; slideAnimFrom=slideOffset; slideAnimTo=go ? (slideDir>0 ? -240.0f : 240.0f) : 0.0f; slideAnimStart=now;
    } else if(!sliding && flick) swipe(dx<0 ? 1 : -1);   // photo/stream screen or no memory: no slide
  }
}

void command(char *line) {
  if(!strcmp(line,"HELLO")) { Usb.println("OK FACE8"); return; }
  int we=0,wk=0,wd=0,wc=0,wi=0,ww=0,wn=0;
  if(sscanf(line,"WEATHER:%d:%d:%d:%d:%d:%d%n",&we,&wk,&wd,&wc,&wi,&ww,&wn)==6 && !line[wn]
     && we>=0 && we<=1 && wk>=0 && wk<=5 && wd>=0 && wd<=100 && wc>=0 && wc<=100
     && wi>=0 && wi<=100 && ww>=-100 && ww<=100) {
    setFireWeather(we,wk,wd,wc,wi,ww); Usb.println("OK WEATHER"); return;
  }
  if(!strcmp(line,"OWNERS")) { Usb.printf("OK OWNERS:%d:RGB\r\n",OWNER_COLORS); return; }
  if(!strcmp(line,"TOUCH")) { Usb.printf("OK TOUCH:%d\r\n",touchChip); return; }
  int style=0, days=0, used=0;
  if(sscanf(line,"CLOCKSTYLE:%d%n",&style,&used)==1 && !line[used] && style>=0 && style<CLOCK_STYLES) {
    if(style!=clockStyle) { clockStyle=style; prefs.putInt("clockstyle",style); }
    if(active==CLOCK_SCREEN) drawClock();
    Usb.println("OK CLOCKSTYLE"); return;
  }
  used=0;
  if(sscanf(line,"DATE:%d%n",&days,&used)==1 && !line[used] && days>0) {
    clockDays=days; Usb.println("OK DATE"); return;
  }
  int lp=0, lsl=0, lni=0, lf=0, lt=0; used=0;
  if(sscanf(line,"LIGHT:%d:%d:%d:%d:%d%n",&lp,&lsl,&lni,&lf,&lt,&used)==5 && !line[used] && lp>=10 && lp<=100
     && lsl>=0 && lsl<=1 && lni>=0 && lni<=1 && lf>=0 && lf<24 && lt>=0 && lt<24) {
    uint8_t v[5]={(uint8_t)lp,(uint8_t)lsl,(uint8_t)lni,(uint8_t)lf,(uint8_t)lt}, old[5]={lightPct,lightOffSleeping,lightNight,lightFrom,lightTo};
    lightPct=lp; lightOffSleeping=lsl; lightNight=lni; lightFrom=lf; lightTo=lt;
    if(memcmp(v,old,5)) prefs.putBytes("light",v,5);
    Usb.println("OK LIGHT"); return;
  }
  if(!strcmp(line,"PERF")) {   // diagnostics: drawing time per frame (us): face, fire, clock, slide
    Usb.printf("OK PERF:%lu:%lu:%lu:%lu\r\n",(unsigned long)perfFace,(unsigned long)perfFire,(unsigned long)perfClock,(unsigned long)perfSlide); return;
  }
  if(!strcmp(line,"MEM")) {   // diagnostics: extra memory (PSRAM) size, free internal heap
    Usb.printf("OK MEM:%lu:%lu\r\n",(unsigned long)ESP.getPsramSize(),(unsigned long)ESP.getFreeHeap()); return;
  }
  if(!strncmp(line,"PHOTO:",6)) { photoCommand(line); return; }
  if(!strncmp(line,"STREAM:",7)) { streamCommand(line); return; }
  if(!strcmp(line,"FIRE")) {
    // Chosen on purpose, like the clock: no saver until the next face arrives.
    enterFire(); saveActive(FIRE_SCREEN); idleArmed=false;
    Usb.println("OK FIRE"); return;
  }
  if(!strcmp(line,"CLOCK")) {
    // Chosen on purpose, so idling stops here (the clock is already the last stage).
    enterClock(); saveActive(-1); idleArmed=false;
    Usb.println("OK CLOCK"); return;
  }
  int h,m,s,n=0;
  if(sscanf(line,"TIME:%d:%d:%d%n",&h,&m,&s,&n)==3 && !line[n] && h>=0 && h<24 && m>=0 && m<60 && s>=0 && s<60) {
    clockHour=h;clockMinute=m;clockSecond=s;clockStartMillis=millis();clockSynced=true;Usb.println("OK TIME");return;
  }
  n=0;
  if(sscanf(line,"TIMER:%d:%d:%d%n",&h,&m,&s,&n)==3 && !line[n] && h>=0 && m>=h && m<=86400 && s>=0 && s<8) {
    if(h==0) { if(cdState!=T_OFF) { cdState=T_OFF; cdDirty=true; } }
    else {
      cdState=T_RUN; cdTotal=(uint32_t)m*1000UL; cdEnd=millis()+(uint32_t)h*1000UL;
      cdColorIdx=s; cdSeg=-1; cdDirty=true;
    }
    Usb.println("OK TIMER"); return;
  }
  n=0;
  int t,o,sl; n=0;
  if(sscanf(line,"SAVER:%d:%d:%d:%d%n",&h,&t,&o,&sl,&n)==4 && !line[n] && h>=0 && h<=86400 && t>=0 && t<SV_COUNT
     && o>=0 && o<=1 && sl>=5 && sl<=86400) {
    int32_t next[4]={h,t,o,sl};
    if(memcmp(next,saver,sizeof(next))) { memcpy(saver,next,sizeof(next)); prefs.putBytes("saver",saver,sizeof(saver)); }
    Usb.println("OK SAVER"); return;
  }
  int slot,count; n=0;
  if(sscanf(line,"SUM:%d%n",&slot,&n)==1 && !line[n] && slot>=0 && slot<SLOTS) {
    Usb.printf("OK SUM:%lu\r\n",(unsigned long)modeSum(modes[slot])); return;
  }
  n=0;
  if(sscanf(line,"BEGIN:%d:%d%n",&slot,&count,&n)==2 && !line[n] && slot>=0 && slot<SLOTS && count>=1 && count<=24) {
    memset(&staging,0,sizeof(staging));staging.version=MODE_VERSION;staging.count=count;
    uploadSlot=slot;received=0;Usb.println("OK BEGIN");return;
  }
  if(!strncmp(line,"FRAME:",6)) {
    Frame f; char *cursor=line+6; bool valid=true;
    for(int i=0;i<F_COUNT;i++) {
      char *end; long value=strtol(cursor,&end,10);
      if(end==cursor || value < -32768 || value > 32767 || (i<F_COUNT-1 ? *end!=',' : *end!='\0')) { valid=false;break; }
      f.v[i]=(int16_t)value;cursor=end+1;
    }
    if(uploadSlot<0 || !valid || !validFrame(f) || received>=(int)staging.count) {
      uploadSlot=-1;Usb.println("ERR FRAME");return;
    }
    staging.frames[received++]=f;Usb.println("OK FRAME");return;
  }
  if(!strcmp(line,"COMMIT")) {
    if(uploadSlot<0 || received!=(int)staging.count || !validMode(staging)) {Usb.println("ERR INCOMPLETE");return;}
    // Skip the flash write when the slot already holds identical data.
    if(memcmp(&modes[uploadSlot],&staging,sizeof(staging))!=0) {
      char key[16];snprintf(key,sizeof(key),"mode%d",uploadSlot);
      if(prefs.putBytes(key,&staging,sizeof(staging))!=sizeof(staging)) {Usb.println("ERR SAVE");return;}
      modes[uploadSlot]=staging;
      if(active==uploadSlot) activate(uploadSlot);
    }
    uploadSlot=-1;Usb.println("OK COMMIT");return;
  }
  n=0;
  if(sscanf(line,"STYLE:%d%n",&slot,&n)==1 && !line[n] && slot>=0 && slot<=1) {
    bool next=slot==1;
    if(next!=mono) {
      mono=next; prefs.putBool("mono",mono);
      ringDirty=true; cdDirty=true; noticeDrawn=-1;
      if(active==FIRE_SCREEN || active==PHOTO_SCREEN || active==CLOCK_SCREEN) cdDirty=true;
    }
    Usb.println("OK STYLE"); return;
  }
  n=0;
  if(sscanf(line,"OWNER:%d%n",&slot,&n)==1 && !line[n] && slot>=0 && slot<OWNER_COLORS) {
    setOwner(slot,-1); Usb.println("OK OWNER"); return;
  }
  n=0;
  if(sscanf(line,"OWNER:%d:%n",&slot,&n)==1 && n>0 && slot>=0 && slot<OWNER_COLORS
     && strlen(line+n)==6 && strspn(line+n,"0123456789abcdefABCDEF")==6) {
    setOwner(slot,strtoul(line+n,nullptr,16)); Usb.println("OK OWNER"); return;
  }
  n=0;
  if(sscanf(line,"PLAY:%d%n",&slot,&n)==1 && !line[n] && slot>=0 && slot<SLOTS && validMode(modes[slot])) {
    if(active!=slot || sliding) activate(slot);   // a slide in progress is cancelled
    armIdle(slot,millis());
    saveActive(slot);Usb.println("OK PLAY");return;
  }
  Usb.println("ERR COMMAND");
}
void setup() {
  // USB has no flow control, so the receive buffer holds a whole photo chunk or one waiting
  // stream picture (STREAM_RX) while the loop draws. Installed once here, never switched
  // (if the driver cannot be installed, usb_port.h carries on with Arduino's HWCDC).
  Usb.begin(STREAM_RX,4096);SPI.begin(TFT_SCK,-1,TFT_MOSI,TFT_CS);
  esp_log_level_set("JPEG_DEC",ESP_LOG_NONE);   // its error lines would land between replies
  ledcAttach(TFT_BL,5000,8);   // backlight PWM (updateLight sets the level)
  tft.begin(80000000);tft.setRotation(0);tft.fillScreen(GC9A01A_BLACK);   // 80 MHz SPI (library default 40)
  prefs.begin("face-engine",false);
  if(prefs.getBytesLength("light")==5) {
    uint8_t v[5]; prefs.getBytes("light",v,5);
    if(v[0]>=10 && v[0]<=100 && v[1]<=1 && v[2]<=1 && v[3]<24 && v[4]<24) {
      lightPct=v[0]; lightOffSleeping=v[1]; lightNight=v[2]; lightFrom=v[3]; lightTo=v[4];
    }
  }
  // Uses the "spiffs" data partition of the default partition scheme (formatted on first use).
  fsReady=LittleFS.begin(true);
  touchInit();
  initRing(OWNER_RING,RING_IN,RING_OUT);
  initRing(TIMER_RING,104,110);
  owner=constrain(prefs.getInt("owner",0),0,OWNER_COLORS-1); ringFrom=owner;
  memcpy(ownerRgb,OWNER_RGB[owner],sizeof(ownerRgb));
  memcpy(ringFromRgb,ownerRgb,sizeof(ringFromRgb));
  mono=prefs.getBool("mono",false);
  clockStyle=constrain(prefs.getInt("clockstyle",0),0,CLOCK_STYLES-1);
  if(prefs.getBytesLength("saver")==sizeof(saver)) {
    int32_t v[4]; prefs.getBytes("saver",v,sizeof(v));
    if(v[0]>=0 && v[0]<=86400 && v[1]>=0 && v[1]<SV_COUNT && v[2]>=0 && v[2]<=1 && v[3]>=5 && v[3]<=86400) memcpy(saver,v,sizeof(v));
  }
  if(prefs.isKey("idle")) prefs.remove("idle");   // FACE5/6 idle stages, replaced by the saver
  // FACE6 kept a single /photo.raw; it becomes photo 0.
  if(fsReady && LittleFS.exists("/photo.raw") && !LittleFS.exists("/p0.raw")) LittleFS.rename("/photo.raw","/p0.raw");
  currentPhoto=prefs.getInt("photo",-1);
  if(!hasPhoto(currentPhoto)) currentPhoto=nextPhoto(-1);
  for(int i=0;i<SLOTS;i++) {
    char key[16];snprintf(key,sizeof(key),"mode%d",i);
    size_t length=prefs.getBytesLength(key);
    if(length==sizeof(Mode)) prefs.getBytes(key,&modes[i],sizeof(Mode));
    if(!validMode(modes[i])) {
      memset(&modes[i],0,sizeof(Mode));
      if(length) prefs.remove(key);  // free space held by old FACE2 data
    }
  }
  int saved=prefs.getInt("active",-1); savedActive=saved;
  if(saved>=0 && saved<SLOTS && validMode(modes[saved])) { activate(saved); armIdle(saved,millis()); }
  else if(saved==PHOTO_SCREEN && showPhotoScreen(currentPhoto,false,false)) {}
  else if(saved==FIRE_SCREEN) enterFire();
  else drawClockFace();
}
void loop() {
  for(int budget=0;budget<192 && Usb.available();budget++) {
    char c=Usb.read();
    if(c=='\n') {
      if(overflow) Usb.println("ERR LENGTH");
      else if(lineLength) {lineBuffer[lineLength]=0;command(lineBuffer);}
      lineLength=0;overflow=false;
    } else if(c!='\r') {
      if(lineLength<(int)sizeof(lineBuffer)-1) lineBuffer[lineLength++]=c;else overflow=true;
    }
  }
  uint32_t now=millis();
  updateTouch(now);
  updateLight(now);
  if(sliding) { updateSlide(now); return; }
  updateCountdown(now);
  updateIdle(now);
  updateNotice(now);
  if(active>=0) drawFace();
  else if(active==PHOTO_SCREEN) updatePhotoScreen(now);
  else if(active==FIRE_SCREEN) updateFire(now);
  else if(active==STREAM_SCREEN) updateStream(now);
  else {
    flushCountdown(OWNER_RING);   // no owner ring on the clock, so the timer uses that space
    if(now-lastClockUpdate>=100) {lastClockUpdate=now;drawClock();}
  }
}

void drawClockFace() {

  // Outer circle
  tft.drawCircle(
    CX,
    CY,
    110,
    GC9A01A_WHITE
  );


  // Tick marks
  for (int i = 0; i < 60; i++) {

    float angle =
      i * 2.0 * PI / 60.0
      - PI / 2.0;


    int innerRadius;

    if (i % 5 == 0) {
      innerRadius = 94;
    }
    else {
      innerRadius = 102;
    }


    int x1 =
      CX + cos(angle) * innerRadius;

    int y1 =
      CY + sin(angle) * innerRadius;


    int x2 =
      CX + cos(angle) * 108;

    int y2 =
      CY + sin(angle) * 108;


    tft.drawLine(
      x1,
      y1,
      x2,
      y2,
      GC9A01A_WHITE
    );
  }
}


// Hands (and the circle and ticks the canvas covers) are drawn into the face canvas and sent in one
// piece. Erasing and redrawing them on the screen itself made them flicker every update.
// g's (0,0) is screen (ox,oy).
// Now, for the designs: time from TIME, the date from DATE (it rolls over at midnight).
ClockTime clockTime() {
  ClockTime t; clockNow(t.h,t.m,t.s);
  unsigned long ms=millis()-clockStartMillis;
  t.frac=(ms%1000UL)/1000.0f;
  t.date=clockDays>=0;
  if(t.date) {
    long z=clockDays+(long)((clockHour*3600UL+clockMinute*60UL+clockSecond+ms/1000UL)/86400UL);
    t.wday=(int)((z+4)%7);                       // 1970-01-01 was a Thursday
    z+=719468; long era=z/146097, doe=z-era*146097, yoe=(doe-doe/1460+doe/36524-doe/146096)/365;
    long doy=doe-(365*yoe+yoe/4-yoe/100), mp=(5*doy+2)/153;
    t.day=(int)(doy-(153*mp+2)/5+1); t.month=(int)(mp<10 ? mp+3 : mp-9);
  } else { t.day=1; t.month=1; t.wday=0; }
  return t;
}
void composeClock(Adafruit_GFX &g,int ox,int oy) {
  if(!ox && !oy) { drawClockStyle(g,clockStyle,clockTime()); return; }   // whole screen
  // Without PSRAM: the classic design only, in the face canvas.
  g.drawCircle(CX-ox,CY-oy,110,GC9A01A_WHITE);   // the outer circle crosses the canvas corners
  for(int i=0;i<60;i++) {
    float a=i*2.0f*PI/60.0f-PI/2.0f;
    int r=i%5==0 ? 94 : 102;
    g.drawLine(CX+cosf(a)*r-ox,CY+sinf(a)*r-oy,CX+cosf(a)*108-ox,CY+sinf(a)*108-oy,GC9A01A_WHITE);
  }
  int h,m,s; clockNow(h,m,s);
  float frac=((millis()-clockStartMillis)%1000UL)/1000.0f;   // smooth second hand
  float ha=((h%12)+m/60.0f+s/3600.0f)*2.0f*PI/12.0f-PI/2.0f;
  float ma=(m+s/60.0f)*2.0f*PI/60.0f-PI/2.0f;
  float sa=(s+frac)*2.0f*PI/60.0f-PI/2.0f;
  g.drawLine(CX-ox,CY-oy,CX+cosf(ha)*50-ox,CY+sinf(ha)*50-oy,GC9A01A_WHITE);
  g.drawLine(CX-ox,CY-oy,CX+cosf(ma)*72-ox,CY+sinf(ma)*72-oy,GC9A01A_WHITE);
  g.drawLine(CX-ox,CY-oy,CX+cosf(sa)*90-ox,CY+sinf(sa)*90-oy,GC9A01A_RED);
  g.fillCircle(CX-ox,CY-oy,4,GC9A01A_RED);
}
GFXcanvas16 *clockFrame=nullptr;   // whole screen, in PSRAM
void drawClock() {
  uint32_t t=micros();
  if(psramFound()) {
    if(!clockFrame) clockFrame=new GFXcanvas16(240,240);
    if(clockFrame->getBuffer()) {
      composeFull(2,*clockFrame,millis());
      tft.drawRGBBitmap(0,0,clockFrame->getBuffer(),240,240);
      perfNote(perfClock,t);
      return;
    }
  }
  if(!canvas.getBuffer()) return;
  canvas.fillScreen(C_BLACK);
  composeClock(canvas,OX,OY);
  tft.drawRGBBitmap(OX,OY,canvas.getBuffer(),CW,CH);
  perfNote(perfClock,t);
}
