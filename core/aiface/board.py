"""The ESP32 board over USB serial (FACE8 protocol) plus what the face shows when no
board is attached (the menu bar). Python standard library only."""
import datetime
import importlib
import fcntl
import glob
import json
import os
import select
import termios
import threading
import time

from . import flasher
from . import history
from . import paths
from . import stream
from .i18n import T
from . import moods as face_modes


WORKING_LIMIT = 180   # seconds a working mood may stay before the face returns to calm
MANUAL_PRIORITY = 5
REACTION_TIME = 12
RING_REFRESH = 3     # recover the RAM-only color if the board resets without dropping USB


def ports():
    return sorted(set(glob.glob('/dev/cu.usbmodem*') +
                      glob.glob('/dev/cu.usbserial*') + glob.glob('/dev/cu.wchusbserial*') +
                      glob.glob('/dev/cu.SLAB_USBtoUART*')))


class Device:
    def __init__(self, expect_ack=True):
        # FACE8 requires acknowledgments; older firmware must be updated once.
        self.expect_ack = expect_ack
        self.fd = None
        self.port = ''
        self.mode = ''
        self.emotion = ''
        self.face_revision = 0
        self.youngil_activity = None
        self.manual_face = None
        self.expression_at = 0.0  # a swipe resets the saver clock, not this command clock
        self.owner = ''  # user / claude / gpt / other: who chose the current face
        self.app_color_key = None  # the connected app's Mac color preference
        self.owner_colors = 3   # owner ring colors the board knows (OWNERS reply), set in prepare()
        self.owner_rgb = False
        self.ring_sent = None
        self.ring_sent_at = 0
        self.photos = []  # photo ids stored on the board
        self.current_photo = -1
        # What the face should show even with no board (menu bar): the last chosen screen.
        self.screen = 'face'          # face / clock / fire / photo
        self.changed = time.time()    # when the face last changed (screen saver countdown)
        self.message = T('보드 없음 · 표정은 메뉴바 얼굴에 표시돼요. 보드를 꽂으면 자동으로 연결해요.',
                         'No board. The face shows in the menu bar; plug a board in and it connects by itself.')
        self.lock = threading.RLock()
        self.buffer = b''
        self.paused = False   # 'disconnect' until 'connect': no automatic reconnect
        self.flashing = False
        self.weather_scene = {"active": False}
        self.weather_supported = None
        self.touch = 0        # touch chip id reported by the board (0: no touch panel)
        # Streaming (pictures drawn on the Mac): the last picture the board has, when the
        # Mac last sent something, and whether a face arrived meanwhile (shown at the end).
        self.streaming = False
        self.stream_last = None
        self.stream_sent = 0.0
        self.stream_missed = False
        self.face_due = False          # that face, once the board is back on the face screen
        # Who streams: the app's name, its session, and its lease (seconds after its last request).
        self.stream_app, self.stream_session = None, None
        self.stream_lease, self.stream_until = stream.LEASE, 0.0
        self.stream_supported = None   # the firmware's answer to STREAM:ON (None: not asked yet)
        self.stream_jpeg = None        # its answer to STREAM:CAPS after STREAM:ON: takes JPEG pictures
        self.stream_seq = 0            # number of the last JPEG picture (STREAM:J, 0-65535)

    def close(self):
        if self.fd is not None:
            os.close(self.fd)
        self.fd = None
        self.port = ''
        self.mode = ''
        self.streaming = False
        self.stream_supported = None
        self.stream_jpeg = None   # the next board may have other firmware
        self.owner_rgb = False
        self.ring_sent = None

    def exchange(self, command, expected, payload=b'', timeout=3):
        """Send one line and wait up to `timeout` seconds for its reply. An expected value
        ending in ':' is a prefix (e.g. 'OK SUM:'); the full reply line is returned."""
        if self.fd is None:
            raise ValueError(T('먼저 ESP32에 연결해 주세요.', 'Connect the ESP32 first.'))
        packet = (command + '\n').encode('ascii') + payload   # raw bytes follow the line
        deadline = time.monotonic() + timeout
        while packet:
            if time.monotonic() > deadline:
                raise TimeoutError(T('명령 전송 시간이 초과되었습니다.', 'Sending the command timed out.'))
            _, writable, _ = select.select([], [self.fd], [], 0.1)
            if writable:
                packet = packet[os.write(self.fd, packet):]
        if not self.expect_ack:
            return
        while time.monotonic() < deadline:
            while b'\n' in self.buffer:
                line, self.buffer = self.buffer.split(b'\n', 1)
                reply = line.strip().decode('utf-8', 'replace')
                if reply.startswith('EVT '):
                    self.event(reply)
                    continue
                if reply == 'ERR FS':
                    raise ValueError(T('보드 저장공간(LittleFS)을 쓸 수 없습니다. Arduino IDE의 Tools → Partition Scheme을 '
                                       '기본값(8MB with spiffs)으로 두고 펌웨어를 다시 업로드해 주세요.',
                                       'The board storage (LittleFS) is not available. Set Tools → Partition Scheme in '
                                       'Arduino IDE to the default (8MB with spiffs) and upload the firmware again.'))
                if reply == 'ERR FULL':
                    raise ValueError(T('보드 저장공간이 가득 찼습니다. 사진을 몇 장 지우고 다시 올려 주세요.',
                                       'The board storage is full. Delete a few photos and try again.'))
                if reply == 'ERR NOPHOTO':
                    raise ValueError(T('보드에 저장된 사진이 없습니다. 앱에 사진을 먼저 올려 주세요.',
                                       'There are no photos on the board. Add one in the app first.'))
                if reply.startswith('ERR '):
                    raise ValueError(T('보드가 전송을 거부했습니다: ', 'The board refused it: ') + reply)
                if reply.startswith('OK FACE') and reply != expected:
                    raise ValueError(T(f'보드 펌웨어가 이전 버전({reply[3:]})입니다. 설정 → 보드에서 펌웨어 업데이트를 한 번 해 주세요.',
                                       f'The board has older firmware ({reply[3:]}). Update it once in Settings → Board.'))
                if reply == expected or (expected.endswith(':') and reply.startswith(expected)):
                    return reply
            readable, _, _ = select.select([self.fd], [], [], 0.1)
            if readable:
                chunk = os.read(self.fd, 4096)
                if not chunk:
                    raise OSError(T('USB 연결이 끊어졌습니다.', 'The USB connection was lost.'))
                self.buffer = (self.buffer + chunk)[-8192:]
        raise TimeoutError(T(f'얼굴 엔진({face_modes.PROTOCOL}) 응답이 없습니다. 펌웨어를 업데이트하고 Serial Monitor를 닫아 주세요.',
                             f'No answer from the face engine ({face_modes.PROTOCOL}). Update the firmware and close the Serial Monitor.'))

    def event(self, line):
        """A line the board sends by itself: 'EVT SCREEN:<face|fire|clock|photo>' after a swipe
        (or when the stream screen ends by itself)."""
        screen = line[len('EVT SCREEN:'):] if line.startswith('EVT SCREEN:') else ''
        if screen:
            if self.streaming and self.stream_missed and screen == 'face':
                self.face_due = True   # shown by catch_up() (no command can go out from here)
            if self.streaming:
                self.stream_missed = False
            self.streaming = False
        if screen == 'face':
            self.mode, self.screen, self.changed = '', 'face', time.time()   # saver countdown restarts
        elif screen in ('fire', 'clock', 'photo'):
            self.mode, self.screen = screen.upper(), screen

    def poll_events(self):
        """Read what the board sent between commands (swipes), without waiting."""
        if self.fd is None:
            return
        while select.select([self.fd], [], [], 0)[0]:
            chunk = os.read(self.fd, 4096)
            if not chunk:
                raise OSError(T('USB 연결이 끊어졌습니다.', 'The USB connection was lost.'))
            self.buffer = (self.buffer + chunk)[-8192:]
        while b'\n' in self.buffer:
            line, self.buffer = self.buffer.split(b'\n', 1)
            reply = line.strip().decode('utf-8', 'replace')
            if reply.startswith('EVT '):
                self.event(reply)

    def connect(self, port):
        if port not in ports():
            raise ValueError(T('사용 가능한 USB 포트를 선택해 주세요.', 'Choose an available USB port.'))
        self.close()
        fd = os.open(port, os.O_RDWR | os.O_NOCTTY | os.O_NONBLOCK)
        self.fd = fd
        try:
            # Exclusive access avoids two copies of this controller using one port.
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            if hasattr(termios, 'TIOCEXCL'):
                fcntl.ioctl(fd, termios.TIOCEXCL)
            attrs = termios.tcgetattr(fd)
            attrs[0] = attrs[1] = attrs[3] = 0
            attrs[2] = termios.CS8 | termios.CREAD | termios.CLOCAL
            attrs[4] = attrs[5] = termios.B115200
            attrs[6][termios.VMIN] = 0
            attrs[6][termios.VTIME] = 0
            termios.tcsetattr(fd, termios.TCSANOW, attrs)
            time.sleep(1.8)  # USB boards may reboot when the serial port opens.
            termios.tcflush(fd, termios.TCIOFLUSH)
            self.buffer = b''
            self.port = port
            self.exchange('HELLO', 'OK ' + face_modes.PROTOCOL)
            self.prepare()
            self.message = T('보드 연결 완료', 'Board connected')
        except Exception:
            self.close()
            raise

    def flash_firmware(self, port=None):
        """Compile ESP32_Display.ino, upload it and connect again (USB is released meanwhile)."""
        port = port or self.port or (ports()[0] if ports() else None)
        if not port:
            raise ValueError(T('ESP32가 USB로 연결되어 있지 않습니다.', 'No ESP32 is connected over USB.'))
        self.close()
        self.flashing = True
        try:
            importlib.reload(flasher)   # pick up flasher.py fixes without restarting the app
            report = flasher.flash(port, progress=lambda text: setattr(self, 'message', text))
        except flasher.FlashError as exc:
            raise ValueError(str(exc))
        finally:
            self.flashing = False
        # The board restarts after the upload; its port can take a moment to come back.
        deadline = time.monotonic() + 20
        while True:
            try:
                self.connect(port if port in ports() else ports()[0])
                break
            except (OSError, ValueError, TimeoutError, IndexError):
                if time.monotonic() > deadline:
                    self.message = report + T(' 다시 연결은 실패했어요. 다시 연결을 눌러 주세요.', ' Reconnecting failed; press Reconnect.')
                    return self.message
                time.sleep(1)
        self.message = report
        return report

    def sync_time(self, dt=None):
        dt = dt or datetime.datetime.now()
        self.exchange(dt.strftime('TIME:%H:%M:%S'), 'OK TIME')
        try:   # the date, for clock designs that show it (older firmware: no date)
            self.exchange(f'DATE:{(dt.date() - datetime.date(1970, 1, 1)).days}', 'OK DATE')
        except ValueError:
            pass

    def prepare(self):
        """Run on every connect: clock time (the screen saver may show the clock), the
        sleepy/sleeping faces and saver settings, the photo list, and a running timer
        (the board may have restarted when the port opened)."""
        self.sync_time()
        try:
            self.touch = int(self.exchange('TOUCH', 'OK TOUCH:').split(':')[1])
            self.exchange(*face_modes.clock_style_command(face_modes.load_settings()['clock_style']))
            self.exchange(*face_modes.light_command(face_modes.load_settings()['light']))
        except ValueError:
            self.touch = 0   # older firmware: no touch support, one clock design
        self.owner_rgb = False
        self.ring_sent = None
        try:
            owners = self.exchange('OWNERS', 'OK OWNERS:').split(':')
            self.owner_colors = int(owners[1])
            self.owner_rgb = 'RGB' in owners[2:]
        except ValueError:
            self.owner_colors = 3   # older firmware: no 4th ring color (other apps show white)
        self.weather_supported = None
        self.set_weather(self.weather_scene)
        for mood in face_modes.idle_moods():
            reply = self.exchange(f"SUM:{mood['slot']}", 'OK SUM:')
            if reply != f'OK SUM:{face_modes.checksum(mood)}':
                for command, expected in face_modes.commands(mood, play=False):
                    self.exchange(command, expected)
        settings = face_modes.load_settings()
        self.exchange(*face_modes.saver_command(settings['saver']))
        self.exchange(*face_modes.style_command(False))   # monochrome is for the menu bar only
        self.refresh_photos()
        timer = settings['timer']
        if timer:
            left = int(round(timer['end'] - time.time()))
            if 0 < left <= timer['total']:
                self.exchange(*face_modes.timer_command(left, timer['total'], timer['color']))
            else:
                face_modes.save_settings(timer=None)
        self.refresh_owner_ring()

    def start_timer(self, seconds, color='blue'):
        command = face_modes.timer_command(seconds, seconds, color)  # validate first
        if self.fd is not None:       # without a board the timer still shows in the menu bar
            self.exchange(*command)
        face_modes.save_settings(timer=None if seconds == 0 else dict(end=time.time() + seconds, total=seconds, color=color))
        if seconds:
            self.message = T(f'{face_modes.duration_text(seconds)} 타이머 시작', f'{face_modes.duration_text(seconds)} timer started')
        else:
            self.message = T('타이머를 취소했습니다.', 'Timer canceled.')

    def resync(self):
        """Drop replies and bytes left over from a failed transfer."""
        time.sleep(0.4)   # the board discards input until the line is quiet
        termios.tcflush(self.fd, termios.TCIOFLUSH)
        self.buffer = b''

    def stream_start(self, app=None, lease=None):
        """Give the board's screen to `app` (None: AI Face itself, i.e. the user) and show the
        stream screen; pictures follow with stream_frame(). One app streams at a time: another
        app gets StreamBusy, except AI Face itself, which always takes over. The same app
        starting again takes over its own stream (e.g. after it restarted). The stream lives
        `lease` seconds after the owner's last request (see stream_tick)."""
        app = stream.app_name(app)
        lease = stream.lease_seconds(lease)
        if self.fd is None:
            raise ValueError(T('먼저 보드를 USB로 연결해 주세요.', 'Connect the board over USB first.'))
        if app == stream.AVATAR_APP and not self.view()['avatar_allowed']:
            raise stream.StreamBusy(self.stream_app if self.streaming else 'AI Face')
        if (self.streaming and self.stream_app != stream.AVATAR_APP
                and app not in (self.stream_app, stream.USER_APP) and time.monotonic() < self.stream_until):
            raise stream.StreamBusy(self.stream_app)
        try:
            on = False
            if self.streaming:   # still on the stream screen? Then keep it (STREAM:ON clears it to black)
                try:
                    self.exchange('STREAM:PING', 'OK STREAM')
                    on = True
                except ValueError as exc:
                    if 'ERR STREAM' not in str(exc):
                        raise
            if not on:
                self.exchange('STREAM:ON', 'OK STREAM')
                self.stream_jpeg = self._stream_caps()   # asked after each STREAM:ON (ERR MEMORY may have passed)
        except ValueError as exc:
            if 'ERR COMMAND' in str(exc):
                self.stream_supported = False
                raise ValueError(T('보드 펌웨어가 이전 버전이라 스트리밍을 못 해요. 설정 → 보드 → 자세히에서 펌웨어를 업데이트해 주세요.',
                                   'The board firmware is too old for streaming. Update it in Settings → Board → Details.'))
            raise
        if not self.streaming:
            self.stream_missed = False
        self.stream_supported = True
        if app == stream.AVATAR_APP and self.stream_jpeg is False:
            # Raw-only firmware still accepts explicit tile streams. Avoid
            # continuously occupying the link with a full animated character.
            self.exchange('STREAM:OFF', 'OK STREAM')
            self.streaming = False
            raise ValueError(T('영일이는 JPEG 스트리밍이 필요해요.', 'Youngil requires JPEG streaming.'))
        self.streaming, self.stream_last = True, None   # the first picture goes whole
        self.stream_app, self.stream_lease, self.stream_session = app, lease, stream.new_session()
        self.stream_sent = time.monotonic()
        self.stream_until = self.stream_sent + lease
        self.message = (T('스트리밍 중 · 맥에서 그린 그림을 보드에 보내고 있어요.', 'Streaming: the board shows pictures drawn on the Mac.')
                        if app == stream.USER_APP else
                        T(f'스트리밍 중 · {app}', f'Streaming: {app}'))
        return self.stream_info(self.stream_session)

    def _stream_caps(self):
        """Whether the board takes whole JPEG pictures (v3 firmware). Older firmware answers
        ERR COMMAND: it still streams tiles."""
        try:
            reply = self.exchange('STREAM:CAPS', 'OK STREAM:CAPS:')
        except ValueError:
            return False
        return 'jpeg' in reply[len('OK STREAM:CAPS:'):].split(',')

    def stream_info(self, session=None):
        """What an app needs to know before (or while) streaming. Read-only, no lock needed."""
        on = self.streaming and self.fd is not None
        info = dict(api=stream.API, board=self.fd is not None, supported=self.stream_supported,
                    streaming=on, busy_by=self.stream_app if on else None,
                    lease_left=round(max(0.0, self.stream_until - time.monotonic()), 1) if on else 0,
                    size=stream.SIZE, format='rgb565le', shape='circle', frame_bytes=stream.FRAME_BYTES,
                    formats=['rgb565le'] + (['jpeg'] if self.stream_jpeg and self.fd is not None else []),
                    jpeg_max_bytes=stream.JPEG_MAX)
        if session is not None and on and session == self.stream_session:
            info.update(session=session, app=self.stream_app, lease=self.stream_lease)
        return info

    def _stream_owner(self, session):
        """True when `session` holds the running stream (no session: AI Face's own requests),
        False when nothing streams; StreamBusy when another app holds it."""
        if not self.streaming or self.fd is None:
            return False
        mine = session == self.stream_session if session is not None else self.stream_app == stream.USER_APP
        if mine:
            self.stream_until = time.monotonic() + self.stream_lease
            return True
        raise stream.StreamBusy(self.stream_app)

    def stream_frame(self, frame, session=None):
        """Send what changed since the last picture. Returns how much went over USB, and
        streaming=False when the board left the stream screen (swipe, timeout, another screen).
        A picture of the wrong size is refused without ending the stream."""
        if len(frame) != stream.FRAME_BYTES:
            raise ValueError(T('그림 크기가 올바르지 않습니다 (240×240 RGB565, 115200바이트).',
                               'The picture has the wrong size (240×240 RGB565, 115200 bytes).'))
        if not self._stream_owner(session):
            return dict(streaming=False, bytes=0, pieces=0)
        sent = count = 0
        try:
            for x, y, w, h, enc, data in stream.pieces(self.stream_last, frame):
                self.exchange(f'STREAM:{x}:{y}:{w}:{h}:{enc}:{len(data)}:{stream.checksum(data)}', 'OK STREAM', data,
                              stream.REPLY_TIMEOUT)
                sent, count = sent + len(data), count + 1
            if not count and time.monotonic() - self.stream_sent >= stream.PING_EVERY:
                self.exchange('STREAM:PING', 'OK STREAM')   # nothing changed: keep the screen
                self.stream_sent = time.monotonic()
        except (ValueError, TimeoutError) as exc:
            if 'ERR STREAM' in str(exc):
                self.stream_left()
                return dict(streaming=False, bytes=sent, pieces=count)
            if not (isinstance(exc, TimeoutError) or 'ERR DATA' in str(exc)):
                self.streaming = False   # the board answered something unexpected
                raise
            # Bytes lost on the line: the next picture goes whole.
            self.resync()
            self.stream_last = None
            return dict(streaming=True, bytes=sent, pieces=count, lost=True)
        if count:
            self.stream_sent = time.monotonic()
        self.stream_last = frame
        return dict(streaming=True, bytes=sent, pieces=count)

    def stream_jpeg_frame(self, data, session=None):
        """Send one whole JPEG picture as it is (checked by stream.jpeg_info first). The reply
        comes when the board has taken it, before it is drawn. A picture the board cannot draw,
        or a board without JPEG, is refused without ending the stream."""
        if not self._stream_owner(session):   # another app's stream: 409 before any 400
            return dict(streaming=False, bytes=0, format='jpeg')
        if len(data) > stream.JPEG_MAX:
            raise ValueError(T(f'JPEG가 너무 커요 (최대 {stream.JPEG_MAX}바이트). 품질을 낮추거나 raw 그림으로 보내 주세요.',
                               f'The JPEG is too large (at most {stream.JPEG_MAX} bytes). Lower the quality or send a raw picture.'))
        stream.jpeg_info(data)
        if not self.stream_jpeg:
            raise stream.JpegOff(T('이 보드 펌웨어는 JPEG 그림을 못 받아요. raw 그림(RGB565)으로 보내 주세요.',
                               'This board firmware does not take JPEG pictures. Send raw (RGB565) pictures.'))
        self.stream_seq = (self.stream_seq + 1) % 65536
        try:
            self.exchange(f'STREAM:J:{self.stream_seq}:{len(data)}:{stream.checksum(data)}', f'OK J:{self.stream_seq}', data,
                          stream.REPLY_TIMEOUT)
        except (ValueError, TimeoutError) as exc:
            if 'ERR STREAM' in str(exc):
                self.stream_left()
                return dict(streaming=False, bytes=0, format='jpeg')
            if 'ERR MEMORY' in str(exc):   # no room for the JPEG buffers: tiles until the next STREAM:ON
                self.stream_jpeg = False
                raise stream.JpegOff(T('보드에 JPEG를 받을 메모리가 없어요. 이번 스트리밍은 raw 그림(RGB565)으로 보내 주세요.',
                                   'The board has no memory for JPEG pictures. Send raw (RGB565) pictures for this stream.'))
            if not (isinstance(exc, TimeoutError) or 'ERR DATA' in str(exc)):
                self.streaming = False   # the board answered something unexpected
                raise
            self.resync()   # bytes lost on the line: this picture is gone, the next one goes as usual
            self.stream_last = None
            return dict(streaming=True, bytes=0, format='jpeg', lost=True)
        self.stream_last = None   # the next raw picture goes whole and lossless (no JPEG traces)
        self.stream_sent = time.monotonic()
        return dict(streaming=True, bytes=len(data), format='jpeg')

    def stream_stats(self, session=None):
        """Read the board's JPEG counters and recent stage timings for the stream owner."""
        if not self._stream_owner(session):
            raise ValueError(T('스트리밍을 먼저 시작해 주세요.', 'Start streaming first.'))
        prefix = 'OK STREAM:STATS:'
        reply = self.exchange('STREAM:STATS', prefix)
        keys = ('frames', 'dropped', 'rx_us', 'dec_us', 'lcd_us')
        values = reply[len(prefix):].split(':')
        if len(values) != len(keys) or not all(v.isascii() and v.isdecimal() for v in values):
            raise ValueError(T('보드의 스트리밍 통계 응답이 올바르지 않습니다.', 'Invalid streaming stats from the board.'))
        return dict(zip(keys, map(int, values)))

    def stream_keepalive(self, session=None):
        """The owner is still there: renew its lease without sending a picture."""
        return dict(streaming=self._stream_owner(session))

    def stream_stop(self, session=None, force=False):
        """Back to the screen from before streaming, and the face that came meanwhile.
        Only the owner stops a stream (or `force`, e.g. when its lease ran out)."""
        if not force and not self._stream_owner(session):
            return
        avatar = self.stream_app == stream.AVATAR_APP
        was, self.streaming = self.streaming, False
        self.stream_last = None
        if self.fd is None or not was:
            return
        self.exchange('STREAM:OFF', 'OK STREAM')
        self.message = T('스트리밍을 끝냈어요.', 'Streaming stopped.')
        if self.stream_missed and self.screen == 'face':
            self.face_due = True
        self.stream_missed = False
        self.catch_up()
        if avatar and self.screen == 'face':
            self.resume_avatar_saver()

    def resume_avatar_saver(self):
        """STREAM:ON pauses firmware idle time. Restore a due saver without
        turning it into a manually selected screen or changing expression history."""
        if self.screen != 'face' or self.streaming or self.fd is None:
            return
        v = self.view()
        if v['kind'] == 'fire':
            self.exchange('FIRE', 'OK FIRE')
        elif v['kind'] == 'clock':
            self.sync_time()
            self.exchange('CLOCK', 'OK CLOCK')
        elif v['kind'] == 'face' and v['emotion'] == 'sleeping' and not v['resting'] and face_modes.load_settings()['light']['off_sleeping']:
            self.exchange(f'PLAY:{face_modes.SLEEPING_SLOT}', 'OK PLAY')

    def stream_left(self):
        """The board left the stream screen by itself (a swipe, or 3 s without data)."""
        self.streaming = False
        self.stream_last = None
        self.message = T('보드가 스트리밍 화면을 떠났어요.', 'The board left the stream screen.')
        self.catch_up()

    def stream_tick(self, now=None):
        """Called often by the server: keep the stream screen while its owner's lease runs (so
        an app may show one picture and only renew the lease), end it when the lease is over."""
        if not self.streaming or self.fd is None:
            return
        now = time.monotonic() if now is None else now
        if now >= self.stream_until:
            self.stream_stop(force=True)
            self.message = T('스트리밍 앱이 응답하지 않아 스트리밍을 끝냈어요.', 'The streaming app went quiet, so streaming ended.')
            return
        if now - self.stream_sent >= stream.PING_EVERY:
            try:
                self.exchange('STREAM:PING', 'OK STREAM')
                self.stream_sent = now
            except ValueError as exc:
                if 'ERR STREAM' not in str(exc):
                    raise
                self.stream_left()

    def catch_up(self):
        """Show the face that an AI chose while the board was streaming, once the board is
        back on the face screen (the menu bar already shows it)."""
        if not self.face_due or self.fd is None or self.streaming:
            return
        self.face_due = False
        if self.screen != 'face':
            return
        preset = next((m for m in face_modes.emotions() if m['id'] == self.emotion), None)
        if preset:
            self.upload(preset, self.owner or 'user', app_color_key=self.app_color_key)

    def refresh_photos(self):
        self.photos, self.current_photo = face_modes.parse_photo_list(self.exchange('PHOTO:LIST', 'OK LIST:'))

    def upload_photo(self, data, pid=None, attempts=3):
        """Store a new photo in the first free place, or replace photo <pid>."""
        data = face_modes.check_photo(data)
        self.streaming = False   # the photo replaces the stream screen
        self.refresh_photos()
        if pid is None:
            free = [i for i in range(face_modes.MAX_PHOTOS) if i not in self.photos]
            if not free:
                raise ValueError(T(f'사진은 {face_modes.MAX_PHOTOS}장까지 저장돼요. 몇 장 지우고 다시 올려 주세요.',
                                   f'The board holds up to {face_modes.MAX_PHOTOS} photos. Delete a few and try again.'))
            pid = free[0]
        elif type(pid) is not int or not 0 <= pid < face_modes.MAX_PHOTOS:
            raise ValueError('사진 번호가 올바르지 않습니다.')
        for attempt in range(attempts):
            try:
                self.exchange(f'PHOTO:BEGIN:{pid}:{len(data)}', 'OK PHOTO')
                for i in range(0, len(data), face_modes.PHOTO_CHUNK):
                    chunk = data[i:i + face_modes.PHOTO_CHUNK]
                    self.exchange(f'PHOTO:DATA:{len(chunk)}', 'OK DATA', chunk)
                self.exchange(f'PHOTO:END:{face_modes.photo_checksum(data)}', 'OK PHOTO')
                break
            except (ValueError, TimeoutError) as exc:
                # Bytes lost on the USB line are retried; storage errors (ERR FS) are not.
                lost = isinstance(exc, TimeoutError) or 'ERR DATA' in str(exc)
                if not lost:
                    raise
                if attempt == attempts - 1:
                    raise ValueError(T('사진 전송 중 데이터가 깨졌습니다. 다시 올려 주세요. 계속되면 펌웨어를 다시 업로드해 주세요.',
                                       'The photo got corrupted on the way. Try again; if it keeps happening, update the firmware.'))
                self.resync()
        try:
            face_modes.PHOTO_DIR.mkdir(parents=True, exist_ok=True)
            face_modes.photo_copy(pid).write_bytes(data)
        except OSError:
            pass   # thumbnail copy only
        self.refresh_photos()
        self.mode, self.emotion, self.screen = 'PHOTO', '', 'photo'
        self.message = T(f'사진을 띄웠습니다 ({len(self.photos)}/{face_modes.MAX_PHOTOS}장 저장).',
                         f'Photo shown ({len(self.photos)}/{face_modes.MAX_PHOTOS} stored).')

    def show_photo(self, pid=None):
        self.streaming = False
        if pid is None:
            self.exchange('PHOTO:SHOW', 'OK PHOTO')
        else:
            if type(pid) is not int or not 0 <= pid < face_modes.MAX_PHOTOS:
                raise ValueError('사진 번호가 올바르지 않습니다.')
            self.exchange(f'PHOTO:SHOW:{pid}', 'OK PHOTO')
        self.refresh_photos()
        self.mode, self.emotion, self.screen = 'PHOTO', '', 'photo'
        self.message = T('사진을 띄웠습니다.', 'Photo shown.')

    def delete_photo(self, pid):
        if type(pid) is not int or not 0 <= pid < face_modes.MAX_PHOTOS:
            raise ValueError('사진 번호가 올바르지 않습니다.')
        self.exchange(f'PHOTO:DEL:{pid}', 'OK PHOTO')
        try:
            face_modes.photo_copy(pid).unlink()
        except OSError:
            pass
        self.refresh_photos()
        self.message = T('사진을 지웠습니다.', 'Photo deleted.')

    def set_saver(self, saver):
        saver = face_modes.validate_saver(saver)
        if self.fd is not None:       # otherwise sent when a board connects (prepare)
            self.exchange(*face_modes.saver_command(saver))
        face_modes.save_settings(saver=saver)
        self.message = T('대기 화면 설정을 저장했습니다.', 'Screen saver saved.')

    def set_light(self, light):
        light = face_modes.validate_light(light)
        face_modes.save_settings(light=light)
        if self.fd is not None:
            try:
                self.exchange(*face_modes.light_command(light))
            except ValueError:
                raise ValueError(T('보드 펌웨어가 이전 버전이라 화면 밝기를 바꿀 수 없어요. 설정 → 보드에서 펌웨어를 업데이트해 주세요.',
                                   'The board firmware is too old for screen light settings. Update it in Settings → Board.'))
        self.message = T('화면 밝기 설정을 바꿨습니다.', 'Screen light changed.')

    def set_weather(self, scene):
        self.weather_scene = dict(scene)
        if self.fd is None or self.weather_supported is False:
            return
        values = [int(bool(scene.get('active')))] + [int(scene.get(k, 0)) for k in
                  ('kind', 'day', 'cloud', 'intensity', 'wind')]
        try:
            self.exchange('WEATHER:' + ':'.join(map(str, values)), 'OK WEATHER')
            self.weather_supported = True
        except ValueError:  # Old firmware still works; do not misreport its touch capability.
            self.weather_supported = False

    def set_clock_style(self, style):
        command = face_modes.clock_style_command(style)   # validate first
        face_modes.save_settings(clock_style=style)
        if self.fd is not None:
            try:
                self.exchange(*command)
            except ValueError:
                raise ValueError(T('보드 펌웨어가 이전 버전이라 시계 디자인을 바꿀 수 없어요. 설정 → 보드에서 펌웨어를 업데이트해 주세요.',
                                   'The board firmware is too old for clock designs. Update it in Settings → Board.'))
        self.message = T('시계 디자인을 바꿨습니다.', 'Clock design changed.')

    def set_style(self, mono):
        face_modes.style_command(mono)   # validate
        # Monochrome is for the menu bar face only: the board always stays in color.
        face_modes.save_settings(mono=mono)
        self.message = T('흑백 모드를 켰습니다.', 'Monochrome on.') if mono else T('흑백 모드를 껐습니다.', 'Monochrome off.')

    def set_mode(self, mode, manual=None):
        self.streaming = False
        if mode == 'FIRE':
            if self.fd is not None:
                self.exchange('FIRE', 'OK FIRE')
            self.manual_face = None
            self.mode, self.emotion, self.screen = 'FIRE', '', 'fire'
            self.message = T('모닥불을 피웠습니다.', 'Campfire lit.')
            return
        if mode != 'CLOCK':
            raise ValueError(T('알 수 없는 화면입니다.', 'Unknown screen.'))
        try:
            dt = datetime.datetime.strptime(manual, '%H:%M:%S') if manual else datetime.datetime.now()
        except (ValueError, TypeError):
            raise ValueError(T('시간은 00:00:00 ~ 23:59:59로 입력해 주세요.', 'Enter a time from 00:00:00 to 23:59:59.'))
        if self.fd is not None:
            self.sync_time(dt)
            self.exchange('CLOCK', 'OK CLOCK')
        self.mode = 'CLOCK'
        self.manual_face = None
        self.emotion = ''
        self.screen = 'clock'
        self.message = T('시계를 설정했습니다.', 'Clock shown.')

    def owner_ring_command(self, owner, app_color_key):
        command, expected = face_modes.owner_command(owner, self.owner_colors)
        if self.owner_rgb and app_color_key is not None:
            try:
                prefs = json.loads((paths.DATA / 'connected-app-colors.json').read_text())
                rgb = prefs['custom'].get(app_color_key, prefs['defaults'].get(owner))
            except (OSError, ValueError, KeyError, AttributeError, TypeError):
                rgb = None
            if type(rgb) is int and 0 <= rgb <= 0xffffff:
                command += f':{rgb:06X}'
        return command, expected

    def sync_owner_ring(self, owner, app_color_key, force=False):
        command, expected = self.owner_ring_command(owner, app_color_key)
        if force or command != self.ring_sent or time.monotonic() - self.ring_sent_at >= RING_REFRESH:
            self.exchange(command, expected)
            self.ring_sent, self.ring_sent_at = command, time.monotonic()

    def refresh_owner_ring(self):
        # Clock, fire and photos can swipe back to the last face without a new emotion.
        if self.owner_rgb and not self.streaming and self.owner:
            self.sync_owner_ring(self.owner, self.app_color_key)

    def upload(self, mode, owner='user', *, app_color_key=None):
        mode = face_modes.validate(mode)
        face_modes.owner_command(owner, self.owner_colors)  # validate before touching the board
        for command, expected in face_modes.commands(mode):
            self.exchange(command, expected)
        # Sent after PLAY so the new face is already showing while the ring color sweeps in.
        self.sync_owner_ring(owner, app_color_key, force=True)
        self.owner = owner
        self.mode = mode['name']
        self.message = mode['name'] + T(' 재생 중', ' playing')

    def show_emotion(self, preset, owner='user', record=True, *, app_color_key=None, app_name=None):
        """Show a mood: on the board when one is connected, and always in the menu bar."""
        face_modes.owner_command(owner)   # validate
        if self.fd is None and ports():
            try:
                self.connect(ports()[0])
            except (OSError, ValueError, TimeoutError):
                self.close()          # no usable board: menu bar only
        if self.fd is not None and self.streaming:
            self.stream_missed = True   # the stream keeps the board; the face follows at the end
        elif self.fd is not None:
            try:
                self.upload(preset, owner, app_color_key=app_color_key)
            except OSError:
                self.close()
        self.owner, self.app_color_key = owner, app_color_key
        self.emotion, self.screen, self.changed = preset['id'], 'face', time.time()
        self.expression_at = self.changed
        self.face_revision += 1
        if owner == 'user':
            self.manual_face = (self.emotion, self.changed) if record else None
        if record:
            history.record(owner, preset['id'], app=app_color_key, app_name=app_name)
        self.mode = preset['name']
        self.message = preset['name'] + (T(' 재생 중', ' playing') if self.fd is not None
                                          else T(' · 보드 없이 메뉴바에 표시 중', ' · in the menu bar (no board)'))

    def expire_working(self, now=None, limit=WORKING_LIMIT):
        """An AI left a working mood (thinking, processing, ...) on for `limit` seconds: it
        probably forgot its closing set_expression, so go back to calm. Not logged."""
        now = time.time() if now is None else now
        if self.screen != 'face' or self.emotion not in face_modes.WORKING or self.owner == 'user' \
                or now - self.changed < limit:
            return False
        calm = next(m for m in face_modes.emotions() if m['id'] == 'calm')
        changed = self.changed
        self.show_emotion(calm, self.owner, record=False, app_color_key=self.app_color_key)
        self.expression_at = 0.0  # watchdog reset, no new reaction
        self.changed = changed   # the screen saver keeps counting from the AI's last change
        return True

    def set_youngil_activity(self, value):
        """Only the authenticated app poll supplies a sample. Never save it to disk."""
        if value == 'locked':
            idle = float('inf')
        elif value.isascii() and value.isdecimal() and len(value) <= 6:
            idle = int(value)
        else:
            self.youngil_activity = None
            return
        self.youngil_activity = (time.monotonic(), idle)

    def youngil_idle(self):
        # /view, stream_start and resume_avatar_saver must agree, even with the LCD off.
        sample = self.youngil_activity
        if sample is not None and time.monotonic() - sample[0] < 5:
            return sample[1]
        return None

    def avatar_target(self, now):
        # A manual pick gets its first five seconds even if an AI sends a
        # command concurrently. Keep only the latest command behind it.
        manual = self.manual_face
        if manual and self.emotion and 0 <= now - manual[1] < MANUAL_PRIORITY and self.youngil_idle() is not None:
            return dict(revision=self.face_revision, emotion=manual[0], owner='user', app_color_key=None)
        return dict(revision=self.face_revision, emotion=self.emotion,
                    owner=self.owner, app_color_key=self.app_color_key)

    def view(self, now=None, *, youngil=True):
        """What the menu bar face should show now (mirrors the board, screen saver included)."""
        now = time.time() if now is None else now
        settings = face_modes.load_settings()
        saver, timer = settings['saver'], settings['timer']
        names = {m['id']: m['name'] for m in face_modes.emotions()}
        revision = self.face_revision
        kind, emotion = self.screen, self.emotion or 'sleeping'
        resting = not self.emotion
        owner, color = self.owner or 'user', self.app_color_key
        supported = self.stream_supported is not False and self.stream_jpeg is not False
        can_show_avatar = supported and not self.flashing and (not self.streaming or self.stream_app == stream.AVATAR_APP)
        mac_idle = self.youngil_idle() if youngil and can_show_avatar and kind == 'face' else None
        showing_command = False
        if mac_idle is not None:
            # Direct picks stay until another command. Give work the existing
            # watchdog window, and show results (including update happy) briefly.
            target = self.avatar_target(now)
            owner, color = target['owner'] or 'user', target['app_color_key']
            emotion = target['emotion'] or 'calm'
            manual = bool(self.emotion) and owner == 'user' and self.manual_face is not None
            work = emotion in ('thinking', 'focused', 'listening', 'talking', 'on_it', *face_modes.WORKING)
            start = self.expression_at
            if owner != 'user' and self.manual_face and not work:
                start = max(start, self.manual_face[1] + MANUAL_PRIORITY)
            duration = WORKING_LIMIT if work and not manual else REACTION_TIME
            showing_command = bool(self.emotion) and now - start < duration
            if not manual and not showing_command:
                resting, emotion, owner, color = True, 'calm', 'user', None
        photo, clock = -1, False
        if kind == 'photo':
            photo = self.current_photo
        if kind == 'face' and saver['type'] != 'off':
            changed = self.changed
            if timer and timer['end'] <= now:
                changed = max(changed, timer['end'])   # the alarm woke the face, as on the board
            idle, after = now - changed, saver['after'] * 60
            if saver['type'] == 'sleep' and mac_idle is not None:
                idle = 0 if showing_command else mac_idle
                if timer and timer['end'] <= now:
                    idle = min(idle, now - timer['end'])
            if idle >= after:
                resting = False
                # Menu bar: the same saver as the board. Photos come from the Mac copies of
                # the board's pictures; with none, the sleeping face stands in (as on the board).
                stored = self.photo_ids()
                if saver['type'] in ('clock', 'fire'):
                    kind = saver['type']
                elif saver['type'] in ('photo', 'slideshow') and stored:
                    kind, clock = 'photo', saver['clock']
                    if saver['type'] == 'slideshow':
                        photo = stored[int((idle - after) // saver['slide']) % len(stored)]
                    else:
                        photo = self.current_photo if self.current_photo in stored else stored[0]
                else:
                    emotion = 'sleeping' if saver['type'] != 'sleep' or idle >= 2 * after else 'sleepy'
        left = max(0, int(round(timer['end'] - now))) if timer else 0
        if kind == 'photo' and photo not in self.photo_ids():
            kind = 'face'
        kind = kind if kind in ('face', 'clock', 'fire', 'photo') else 'face'
        try:
            photo_v = int(face_modes.photo_copy(photo).stat().st_mtime) if kind == 'photo' else 0
        except OSError:
            photo_v = 0
        # Leave the countdown and its eight-second alarm to the firmware.
        timer_visible = timer and now < timer['end'] + 8.5
        dark = kind == 'face' and not resting and emotion == 'sleeping' and settings['light']['off_sleeping']
        # A timed photo stays on the Mac stream, so slides and their clock do
        # not write PHOTO:SHOW (which persists the selected photo in flash).
        available = (can_show_avatar and self.screen == 'face' and kind in ('face', 'photo')
                     and not timer_visible and not dark)
        return dict(avatar_allowed=available, avatar_supported=supported, resting=resting, revision=revision,
                    kind=kind, photo=photo if kind == 'photo' else -1, photo_v=photo_v, clock=clock, mono=settings['mono'],
                    emotion=emotion if kind == 'face' else '',
                    name={'clock': T('시계', 'Clock'), 'fire': T('모닥불', 'Campfire'), 'photo': T('사진', 'Photo')}.get(kind)
                    or names.get(emotion, emotion),
                    owner=owner, app_color_key=color, board=self.fd is not None,
                    timer=dict(left=left, total=timer['total'], color=timer['color']) if left else None)

    def status(self):
        """Like state(), for the settings window: read-only, so it needs no lock and
        answers even during a firmware upload."""
        available = ports()
        settings = face_modes.load_settings()
        timer = settings['timer']
        left = max(0, int(round(timer['end'] - time.time()))) if timer else 0
        busy = not self.lock.acquire(blocking=False)
        if not busy:
            self.lock.release()
        return dict(ports=available, connected=self.fd is not None and self.port in available,
                    port=self.port, message=self.message, busy=busy, flashing=self.flashing,
                    paused=self.paused, streaming=self.streaming, stream_app=self.stream_app if self.streaming else None, touch=self.touch if self.fd is not None else 0, clock_style=settings['clock_style'], light=settings['light'], saver=settings['saver'], mono=settings['mono'], photos=list(self.photos),
                    current_photo=self.current_photo, owner=self.owner or 'user',
                    timer=dict(left=left, total=timer['total'], color=timer['color']) if left else None)

    def photo_ids(self):
        """Board photos with a copy on this Mac (the board's list when connected)."""
        ids = self.photos if self.fd is not None else range(face_modes.MAX_PHOTOS)
        return [i for i in ids if face_modes.photo_copy(i).is_file()]

    def state(self):
        available = ports()
        if self.fd is not None and self.port not in available:
            self.close()
            self.message = T('USB 연결이 끊어졌습니다 · 표정은 메뉴바 얼굴에 계속 표시돼요.',
                             'USB disconnected. The face keeps showing in the menu bar.')
        settings = face_modes.load_settings()
        timer = settings['timer']
        left = max(0, int(round(timer['end'] - time.time()))) if timer else 0
        return dict(ports=available, connected=self.fd is not None, port=self.port,
                    mode=self.mode, emotion=self.emotion, owner=self.owner, message=self.message,
                    saver=settings['saver'], photos=self.photos, current_photo=self.current_photo,
                    timer=dict(left=left, total=timer['total'], color=timer['color']) if left else None)
