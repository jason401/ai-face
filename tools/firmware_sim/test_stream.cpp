#include "fw.cpp"
uint32_t fakeMillis=0; FakeSerial Usb; FakeSPI SPI; FakeFS LittleFS; FakeWire Wire;
std::string strip(std::string r){while(!r.empty()&&(r.back()=='\n'||r.back()=='\r'))r.pop_back();return r;}
std::string send(const std::string&c){Usb.out.clear();Usb.in=c;while(Usb.available())loop();return strip(Usb.out);}
std::string cmd(const std::string&c){return send(c+"\n");}
void run(uint32_t ms){for(uint32_t t=0;t<ms;t+=20){fakeMillis+=20;loop();}}
int fails=0;
#define CHECK(c) do{if(!(c)){printf("FAIL line %d: %s\n",__LINE__,#c);fails++;}}while(0)
void upload(int slot){
  CHECK(cmd("BEGIN:"+std::to_string(slot)+":1")=="OK BEGIN");
  CHECK(cmd("FRAME:400,800,100,100,0,0,70,0,0,0,0,0,0,0,0,0")=="OK FRAME");
  CHECK(cmd("COMMIT")=="OK COMMIT");
}
std::string header(int x,int y,int w,int h,int enc,const std::string&data){
  return "STREAM:"+std::to_string(x)+":"+std::to_string(y)+":"+std::to_string(w)+":"+std::to_string(h)+":"
    +std::to_string(enc)+":"+std::to_string(data.size())+":"+std::to_string(adler32((const uint8_t*)data.data(),data.size()))+"\n";
}
std::string raw(int n,uint16_t c){std::string s; for(int i=0;i<n;i++){s+=(char)(c&255); s+=(char)(c>>8);} return s;}
// A fake JPEG for the stub decoder (stub.h): one color, 16-row strips (8 with rows8, like
// 4:4:4), padded to n bytes.
std::string jpeg(uint16_t color,size_t n=64,int w=240,int h=240,int fail=255,bool rows8=false){
  std::string s=rows8 ? "\xFF\xD8""E" : "\xFF\xD8S"; for(int v:{w,h,(int)color}){s+=(char)(v&255); s+=(char)(v>>8);} s+=(char)fail;
  while(s.size()<n) s+=(char)(s.size()%3 ? s.size() : '\n');   // newlines inside on purpose
  return s;
}
std::string jhead(int seq,const std::string&d){
  return "STREAM:J:"+std::to_string(seq)+":"+std::to_string(d.size())+":"+std::to_string(adler32((const uint8_t*)d.data(),d.size()))+"\n";
}
std::string frame(int seq,const std::string&d){return send(jhead(seq,d)+d);}
std::vector<unsigned long> stats(){std::vector<unsigned long> v; std::string r=cmd("STREAM:STATS");
  if(r.rfind("OK STREAM:STATS:",0)) return v; for(size_t p=16;p<=r.size();){size_t q=r.find(':',p); if(q==std::string::npos) q=r.size(); v.push_back(strtoul(r.substr(p,q-p).c_str(),0,10)); p=q+1;} return v;}
uint16_t *lcd;   // what the LCD shows
bool filled(int y0,int y1,uint16_t c){for(int y=y0;y<y1;y++) for(int x=0;x<240;x++) if(lcd[y*240+x]!=c) return false; return true;}
std::string makeImg(int seed,uint32_t &sum){std::string img;sum=0;for(int i=0;i<115200;i++){uint8_t b=(i*7+seed*13+(i>>9))&0xFF;if(i%5==0)b='\n';img+=(char)b;sum=sum*31u+b;}return img;}
std::string sendPhoto(int id,int seed){
  uint32_t s; std::string img=makeImg(seed,s);
  std::string r=cmd("PHOTO:BEGIN:"+std::to_string(id)+":115200"); if(r!="OK PHOTO") return r;
  for(size_t o=0;o<img.size();o+=4096){size_t n=min<size_t>(4096,img.size()-o); r=send("PHOTO:DATA:"+std::to_string(n)+"\n"+img.substr(o,n)); if(r!="OK DATA") return r;}
  return cmd("PHOTO:END:"+std::to_string(s));
}
std::string runs(std::vector<std::pair<int,uint16_t>> r){std::string s; for(auto&p:r){s+=(char)(p.first-1); s+=(char)(p.second&255); s+=(char)(p.second>>8);} return s;}
int main(){
  static uint16_t screen[240*240]; tft.fb=screen; lcd=screen;
  setup();
  CHECK(Usb.rx>=40960);   // one JPEG waits in the receive buffer while another is drawn
  CHECK(cmd("HELLO")=="OK FACE8"); CHECK(cmd("STREAM:CAPS")=="OK STREAM:CAPS:jpeg");
  upload(0); CHECK(cmd("PLAY:0")=="OK PLAY"); CHECK(active==0 && idleArmed);
  CHECK(cmd("SAVER:60:0:0:60")=="OK SAVER");
  // Not streaming yet: a picture is read (not taken as commands) and refused.
  CHECK(send(header(0,0,2,1,0,raw(2,0x1234))+raw(2,0x1234))=="ERR COMMAND");
  { std::string d=jpeg(0xF800,300); CHECK(frame(1,d)=="ERR STREAM"); CHECK(jpegDecoded==0 && active==0); }
  CHECK(cmd("STREAM:STATS")=="OK STREAM:STATS:0:0:0:0:0");
  CHECK(cmd("STREAM:PING")=="ERR STREAM");
  fakeNoPanel=true;
  CHECK(cmd("STREAM:ON")=="ERR MEMORY"); CHECK(active==0 && SPI.started && !fakeDmaBus);
  fakeNoPanel=false;
  CHECK(cmd("STREAM:ON")=="OK STREAM"); CHECK(active==STREAM_SCREEN && !idleArmed && screen[0]==0);
  CHECK(!SPI.started && fakeDmaBus);
  // Raw rectangle, bytes include newlines on purpose.
  { std::string d=raw(10*3,0x0A0A); CHECK(send(header(5,7,10,3,0,d)+d)=="OK STREAM");
    CHECK(screen[7*240+5]==0x0A0A && screen[9*240+14]==0x0A0A && screen[10*240+5]==0 && screen[7*240+15]==0); }
  // Runs: 4 red then 4 blue in a 4x2 rectangle.
  { std::string d=runs({{4,0xF800},{4,0x001F}}); CHECK(send(header(100,100,4,2,1,d)+d)=="OK STREAM");
    CHECK(screen[100*240+103]==0xF800 && screen[101*240+100]==0x001F); }
  // A long run (256 pixels in one entry).
  { std::string d=runs({{256,0x07E0},{224,0x07E0}}); CHECK(send(header(0,200,240,2,1,d)+d)=="OK STREAM");
    CHECK(screen[201*240+239]==0x07E0); }
  // Tall, odd-width tiles cross the 16-row boundary and leave adjacent pixels alone.
  { std::string d=raw(7*17,0xFAB1); CHECK(send(header(229,220,7,17,0,d)+d)=="OK STREAM");
    CHECK(screen[235*240+229]==0xFAB1 && screen[236*240+235]==0xFAB1 && screen[237*240+229]==0); }
  // Broken: wrong checksum, too few runs, outside the screen, too big. Old picture stays; next one works.
  { std::string d=raw(4,0xFFFF); std::string h=header(0,0,2,2,0,d); h.replace(h.rfind(':')+1,std::string::npos,"1\n");
    CHECK(send(h+d)=="ERR DATA"); CHECK(screen[0]==0); }
  { std::string d=runs({{3,0xFFFF}}); CHECK(send(header(0,0,2,2,1,d)+d)=="ERR DATA"); }
  { std::string d=raw(4,0xFFFF); CHECK(send(header(239,0,2,2,0,d)+d)=="ERR COMMAND"); }
  CHECK(cmd("STREAM:0:0:240:33:0:15840:1")=="ERR COMMAND");
  CHECK(cmd("STREAM:PING")=="OK STREAM"); CHECK(active==STREAM_SCREEN);
  // Keeps going while the Mac talks; a swipe-free saver does not interrupt it.
  for(int i=0;i<40;i++){ run(1000); CHECK(cmd("STREAM:PING")=="OK STREAM"); }
  CHECK(active==STREAM_SCREEN);
  // STREAM:OFF: back to the face, saver armed again.
  CHECK(frame(2,jpeg(0xF81F))=="OK J:2" && filled(0,240,0xF81F));
  CHECK(cmd("STREAM:OFF")=="OK STREAM"); run(100);
  CHECK(active==0 && idleArmed && SPI.started && !fakeDmaBus);
  CHECK(screen[0]==0 && !filled(0,240,0));
  CHECK(cmd("STREAM:OFF")=="OK STREAM"); CHECK(active==0);
  // The Mac goes quiet: back by itself after 3 s, and it says so.
  CHECK(cmd("FIRE")=="OK FIRE"); CHECK(cmd("STREAM:ON")=="OK STREAM");
  CHECK(frame(3,jpeg(0xF81F))=="OK J:3" && filled(0,240,0xF81F));
  Usb.out.clear(); run(2900); CHECK(active==STREAM_SCREEN);
  run(200); CHECK(active==FIRE_SCREEN && SPI.started && !fakeDmaBus);
  CHECK(!filled(0,240,0xF81F) && !filled(0,240,0) && strip(Usb.out)=="EVT SCREEN:fire");
  { std::string d=raw(1,1); CHECK(send(header(0,0,1,1,0,d)+d)=="ERR STREAM"); }
  // Another screen chosen meanwhile replaces the stream screen.
  CHECK(cmd("STREAM:ON")=="OK STREAM"); CHECK(cmd("PLAY:0")=="OK PLAY"); CHECK(active==0);
  CHECK(cmd("STREAM:PING")=="ERR STREAM");
  CHECK(cmd("TIME:12:34:56")=="OK TIME" && cmd("CLOCK")=="OK CLOCK");
  CHECK(cmd("STREAM:ON")=="OK STREAM" && frame(4,jpeg(0xF81F))=="OK J:4");
  CHECK(cmd("STREAM:OFF")=="OK STREAM");
  CHECK(active==CLOCK_SCREEN && SPI.started && !fakeDmaBus);
  CHECK(!filled(0,240,0xF81F) && !filled(0,240,0));
  // A swipe leaves the stream screen (no slide).
  Wire.id=0xB4; setup(); upload(0); CHECK(cmd("PLAY:0")=="OK PLAY"); CHECK(cmd("STREAM:ON")=="OK STREAM");
  Usb.out.clear(); Wire.down=true; for(int i=0;i<=10;i++){Wire.x=200-16*i; Wire.y=120; run(20);} Wire.down=false; run(100);
  CHECK(active==FIRE_SCREEN && !sliding); CHECK(strip(Usb.out)=="EVT SCREEN:fire");
  // ----- JPEG pictures (v3) -----
  CHECK(cmd("STREAM:ON")=="OK STREAM"); CHECK(lastJpegCaps&MALLOC_CAP_INTERNAL);
  { std::string d=jpeg(0x07E0,12000); CHECK(frame(7,d)=="OK J:7"); }
  CHECK(filled(0,240,0x07E0)); CHECK(!streamPending && jpegOpen==0);
  CHECK(streamPanel->previousColor==streamStrip[1] && streamPanel->lastColor==streamStrip[0]);
  { auto v=stats(); CHECK(v.size()==5 && v[0]==1 && v[1]==0); }
  // seq wraps at 65535; the biggest picture (32768 bytes) fits.
  { std::string d=jpeg(0x001F,32768); CHECK(frame(65535,d)=="OK J:65535"); CHECK(filled(0,240,0x001F)); }
  { std::string d=jpeg(0xF800); CHECK(frame(65536,d)=="ERR COMMAND"); CHECK(filled(0,240,0x001F)); }
  // Wrong checksum, too long, empty: drained (bytes are not commands), old picture stays.
  { std::string d=jpeg(0xF800,500); std::string h=jhead(8,d); h.replace(h.rfind(':')+1,std::string::npos,"1\n");
    CHECK(send(h+d)=="ERR DATA"); CHECK(filled(0,240,0x001F)); }
  { std::string d=jpeg(0xF800,32769); CHECK(frame(9,d)=="ERR DATA"); }
  CHECK(cmd("STREAM:J:10:0:1")=="ERR DATA");
  CHECK(cmd("STREAM:J:10:5")=="ERR COMMAND");
  CHECK(active==STREAM_SCREEN); CHECK(cmd("STREAM:PING")=="OK STREAM");
  // A picture that does not decode is taken ("OK J"), skipped and counted; the stream goes on.
  { std::string d(400,'x'); CHECK(frame(11,d)=="OK J:11"); CHECK(filled(0,240,0x001F)); }
  { std::string d=jpeg(0xF800,400,120,120); CHECK(frame(12,d)=="OK J:12"); CHECK(filled(0,240,0x001F)); }
  { std::string d=jpeg(0xF800,400,240,240,3); CHECK(frame(13,d)=="OK J:13");   // breaks after 3 strips
    CHECK(filled(0,48,0xF800) && filled(48,240,0x001F)); CHECK(!streamPending && jpegOpen==0); }
  // 8-row blocks (4:4:4 and the like) would lose their chroma: refused before drawing.
  { int before=jpegDecoded; std::string d=jpeg(0x07E0,400,240,240,255,true); CHECK(frame(18,d)=="OK J:18");
    CHECK(filled(0,48,0xF800) && filled(48,240,0x001F) && jpegDecoded==before && jpegOpen==0); }
  CHECK(active==STREAM_SCREEN);
  { auto v=stats(); CHECK(v.size()==5 && v[0]==2 && v[1]==4); }
  { std::string d=jpeg(0xFFE0); CHECK(frame(14,d)=="OK J:14"); CHECK(filled(0,240,0xFFE0)); }
  // Mixed with v2 rectangles on the same screen.
  { std::string d=raw(4*2,0x1234); CHECK(send(header(10,20,4,2,0,d)+d)=="OK STREAM");
    CHECK(screen[20*240+10]==0x1234 && screen[21*240+13]==0x1234 && screen[22*240+10]==0xFFE0); }
  { std::string d=jpeg(0x0F0F); std::string r=frame(15,d); CHECK(r=="OK J:15"); CHECK(filled(0,240,0x0F0F)); }
  // Two pictures in one go (the second waited in the receive buffer): two replies, both drawn.
  { std::string a=jpeg(0x1111,900), b=jpeg(0x2222,700); CHECK(send(jhead(16,a)+a+jhead(17,b)+b)=="OK J:16\r\nOK J:17");
    CHECK(filled(0,240,0x2222)); }
  // Pictures alone keep the stream screen (no PING needed).
  for(int i=0;i<4;i++){ run(2500); std::string d=jpeg(0x3333+i); CHECK(frame(20+i,d)=="OK J:"+std::to_string(20+i)); }
  CHECK(active==STREAM_SCREEN);
  // More than 32 pictures: averages over the last 32, counts go on.
  for(int i=0;i<40;i++){ std::string d=jpeg(0x4444,100+i); frame(i,d); }
  { auto v=stats(); CHECK(v.size()==5 && v[0]==50 && v[1]==4); }
  // STREAM:ON starts the counts again.
  CHECK(cmd("STREAM:ON")=="OK STREAM"); CHECK(cmd("STREAM:STATS")=="OK STREAM:STATS:0:0:0:0:0");
  // Not on the stream screen: read, refused, nothing drawn; a bad checksum is still ERR DATA.
  CHECK(cmd("STREAM:OFF")=="OK STREAM"); CHECK(active==FIRE_SCREEN);
  { int before=jpegDecoded; std::string d=jpeg(0x5555,2000); CHECK(frame(30,d)=="ERR STREAM"); CHECK(jpegDecoded==before && active==FIRE_SCREEN);
    std::string h=jhead(31,d); h.replace(h.rfind(':')+1,std::string::npos,"1\n"); CHECK(send(h+d)=="ERR DATA"); }
  CHECK(cmd("HELLO")=="OK FACE8");
  // Too little internal RAM: the JPEG buffer goes to PSRAM.
  free(streamJpeg); streamJpeg=nullptr; fakeInternalFree=40000;
  CHECK(cmd("STREAM:ON")=="OK STREAM"); CHECK((lastJpegCaps&MALLOC_CAP_SPIRAM) && !(lastJpegCaps&MALLOC_CAP_INTERNAL));
  { std::string d=jpeg(0x6666); CHECK(frame(32,d)=="OK J:32"); CHECK(filled(0,240,0x6666)); }
  // No room for the JPEG buffers at all: tiles still stream, STREAM:J says ERR MEMORY (drained).
  CHECK(cmd("STREAM:OFF")=="OK STREAM");
  free(streamJpeg); streamJpeg=nullptr; free(streamStrip[1]); streamStrip[1]=nullptr; fakeNoHeapCaps=true;
  CHECK(cmd("STREAM:ON")=="OK STREAM"); CHECK(active==STREAM_SCREEN);
  { std::string d=jpeg(0x6666); CHECK(frame(34,d)=="ERR MEMORY"); CHECK(cmd("HELLO")=="OK FACE8"); }
  { std::string d=raw(4*2,0x4321); CHECK(send(header(0,0,4,2,0,d)+d)=="OK STREAM"); CHECK(screen[0]==0x4321); }
  CHECK(cmd("STREAM:OFF")=="OK STREAM");
  { std::string d=jpeg(0x6666); CHECK(frame(35,d)=="ERR STREAM"); }
  // Room again: the next STREAM:ON gets them.
  fakeNoHeapCaps=false;
  CHECK(cmd("STREAM:ON")=="OK STREAM");
  { std::string d=jpeg(0x6666); CHECK(frame(36,d)=="OK J:36"); CHECK(filled(0,240,0x6666)); }
  // Photo upload still works after streaming (payload read inside the command, newlines in it).
  CHECK(cmd("STREAM:OFF")=="OK STREAM");
  { std::string r=sendPhoto(3,5); if(r!="OK PHOTO") printf("photo: [%s]\n",r.c_str()); CHECK(r=="OK PHOTO"); }
  CHECK(active==PHOTO_SCREEN && shownPhoto==3 && cmd("PHOTO:LIST")=="OK LIST:8:3");
  std::vector<uint16_t> photo(screen,screen+240*240);
  // And streaming again after the photo.
  CHECK(cmd("STREAM:ON")=="OK STREAM");
  { std::string d=jpeg(0x7777); CHECK(frame(33,d)=="OK J:33"); CHECK(filled(0,240,0x7777)); }
  CHECK(cmd("STREAM:OFF")=="OK STREAM");
  CHECK(active==PHOTO_SCREEN && SPI.started && !fakeDmaBus && std::equal(photo.begin(),photo.end(),screen));
  // A photo can also preempt an active stream without STREAM:OFF.
  CHECK(cmd("STREAM:ON")=="OK STREAM" && frame(37,jpeg(0xF81F))=="OK J:37");
  CHECK(cmd("PHOTO:SHOW:3")=="OK PHOTO");
  CHECK(active==PHOTO_SCREEN && SPI.started && !fakeDmaBus && std::equal(photo.begin(),photo.end(),screen));
  printf(fails?"%d FAILED\n":"ALL OK\n",fails); return fails!=0;
}
