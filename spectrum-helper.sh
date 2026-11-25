#!/bin/bash
set -euo pipefail

###############################################
# SPECTRUM ANALYSER HELPER  (STEREO + MENU + METERS)
#
# One "Vis" tab on the kiosk strip with a little menu behind it:
#     Stereo · Blue      mirrored stereo bars, blue->white
#     Stereo · Fire      same shape, red->orange->yellow heat
#     Stereo · Spectrum  bars coloured by pitch (blue lows -> red highs)
#     LED Meters         stacked L/R bar meters, green/amber/red + peak hold
#     VU Meters          two analogue needles, L and R, classic ballistics
#
# Pick a look from the menu; "< Menu" (or clicking the Vis tab again) returns
# to the menu. Audio keeps running while you switch, so it's instant.
#
# How it works:
#   A local CORS proxy re-serves the LMS track stream to the kiosk; the Vis
#   tab decodes it in a muted <audio> element, splits it L/R into two FFT
#   analysers, and draws the chosen visual. The browser graph outputs silence
#   (gain = 0) — the Pi's real audio path (squeezelite -> ALSA) is separate
#   and never touched. No second Squeezelite, no dummy device.
###############################################

ADDON_DIR="$HOME/addons"
KIOSK_HTML="$HOME/kiosk-wrapper.html"

# Shared tab strip: kiosk-common.sh installs addons/kiosk-tabs.js and makes the
# kiosk page load it before any addon (this addon no longer carries its own copy).
KIOSK_COMMON="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/kiosk-common.sh"
if [ ! -f "$KIOSK_COMMON" ]; then
  echo "❌ kiosk-common.sh not found next to this script — run it from the PiSondra folder."
  exit 1
fi
. "$KIOSK_COMMON"
CURRENT_USER="$USER"
USER_HOME="$HOME"

mkdir -p "$ADDON_DIR"

echo ""
echo "📊 Spectrum Analyser Helper (stereo + menu + meters) — installer"
echo ""

###############################################
# KIOSK HTML CHECK
###############################################
if [ ! -f "$KIOSK_HTML" ]; then
  echo "❌ kiosk-wrapper.html not found at $KIOSK_HTML"
  exit 1
fi

###############################################
# DEPENDENCY CHECK  (jq, curl, python3)
#   This installer uses jq + curl to talk to LMS, and the stream-proxy
#   service runs on python3. If Spectrum is the ONLY addon installed,
#   nothing else guarantees these are present, so install them here.
###############################################
echo ""
echo "Checking required packages (jq, curl, python3)..."
MISSING=""
command -v jq      >/dev/null 2>&1 || MISSING="$MISSING jq"
command -v curl    >/dev/null 2>&1 || MISSING="$MISSING curl"
command -v python3 >/dev/null 2>&1 || MISSING="$MISSING python3"

if [ -n "$MISSING" ]; then
  echo "Installing missing package(s):$MISSING"
  kiosk_apt_update
  sudo apt install -y $MISSING
else
  echo "All required packages already installed."
fi

# Verify they're actually available now. A failed install (e.g. no network)
# would otherwise surface later as a misleading "could not reach LMS" error.
STILL_MISSING=""
command -v jq      >/dev/null 2>&1 || STILL_MISSING="$STILL_MISSING jq"
command -v curl    >/dev/null 2>&1 || STILL_MISSING="$STILL_MISSING curl"
command -v python3 >/dev/null 2>&1 || STILL_MISSING="$STILL_MISSING python3"
if [ -n "$STILL_MISSING" ]; then
  echo "❌ Still missing:$STILL_MISSING"
  echo "   Install manually, then re-run:  sudo apt install -y$STILL_MISSING"
  exit 1
fi

###############################################
# LMS CONNECTION — reuse tape-lms.conf if present
###############################################
CONFIG_FILE="$ADDON_DIR/tape-lms.conf"
[ -f "$CONFIG_FILE" ] && source "$CONFIG_FILE"

# If this is your FIRST addon, tape-lms.conf won't exist yet, so there's no
# saved host to fall back on — the defaults below are just localhost:9000.
# Enter the real IP/port of your LMS box at the prompt if it isn't on this Pi.

if [ -n "${KIOSK_MENU:-}" ]; then
  # Server was already entered/confirmed in the menu this run — don't ask
  # again. Use the saved values and just verify the connection.
  LMS_HOST="${LMS_HOST:-localhost}"
  LMS_PORT="${LMS_PORT:-9000}"
  PING=$(curl -s --max-time 5 \
    "http://${LMS_HOST}:${LMS_PORT}/jsonrpc.js" \
    -H "Content-Type: application/json" \
    -d '{"id":1,"method":"slim.request","params":["-",["serverstatus","0","0"]]}' || true)
  if [ -n "$PING" ] && echo "$PING" | jq -e '.result' >/dev/null 2>&1; then
    echo "✅ Connected to LMS"
  else
    echo "❌ Could not reach LMS at http://${LMS_HOST}:${LMS_PORT}"
    echo "   (using the server you set in the menu — check it and re-run.)"
    exit 1
  fi
else
while true; do
  echo ""
  read -rp "LMS server address [${LMS_HOST:-localhost}]: " IN
  LMS_HOST="${IN:-${LMS_HOST:-localhost}}"
  LMS_HOST="${LMS_HOST#http://}"
  LMS_HOST="${LMS_HOST#https://}"
  LMS_HOST="${LMS_HOST%/}"

  read -rp "LMS server port [${LMS_PORT:-9000}]: " IN
  LMS_PORT="${IN:-${LMS_PORT:-9000}}"

  echo ""
  echo "Testing LMS connection at http://${LMS_HOST}:${LMS_PORT} ..."
  PING=$(curl -s --max-time 5 \
    "http://${LMS_HOST}:${LMS_PORT}/jsonrpc.js" \
    -H "Content-Type: application/json" \
    -d '{"id":1,"method":"slim.request","params":["-",["serverstatus","0","0"]]}' || true)

  if [ -n "$PING" ] && echo "$PING" | jq -e '.result' >/dev/null 2>&1; then
    echo "✅ Connected to LMS"
    break
  fi

  # Distinguish "nothing answered" from "something answered but wasn't LMS".
  if [ -z "$PING" ]; then
    echo "❌ No response from http://${LMS_HOST}:${LMS_PORT}"
    echo "   • Is the address/port correct? (LMS default web port is 9000)"
    echo "   • Is LMS running and reachable from this machine?"
  else
    echo "❌ Got a reply from http://${LMS_HOST}:${LMS_PORT}, but it wasn't valid LMS JSON."
    echo "   Something other than LMS may be listening on that port."
  fi

  echo ""
  read -rp "Try a different address/port? (y/n): " RETRY
  case "$RETRY" in
    [Yy]*) continue ;;
    *) echo "Aborting install."; exit 1 ;;
  esac
done
fi

# Persist the connection only after it succeeds, so we never save a broken
# host/port into tape-lms.conf (which other addons also read).
cat > "$CONFIG_FILE" <<EOF
LMS_HOST="$LMS_HOST"
LMS_PORT="$LMS_PORT"
EOF

###############################################
# MAIN PLAYER NAME
###############################################
echo ""
echo "Fetching players registered with LMS..."
PLAYERS_JSON=$(curl -s --max-time 5 \
  "http://${LMS_HOST}:${LMS_PORT}/jsonrpc.js" \
  -H "Content-Type: application/json" \
  -d '{"id":1,"method":"slim.request","params":["-",["players","0","20"]]}' || true)

PLAYER_NAMES=$(echo "$PLAYERS_JSON" | jq -r '.result.players_loop[].name' 2>/dev/null || true)

if [ -z "$PLAYER_NAMES" ]; then
  echo "⚠️  No players found — make sure Squeezelite is running."
else
  echo ""
  echo "Players currently registered:"
  echo "$PLAYER_NAMES" | nl -w2 -s') '
fi

echo ""
if [ -n "${SPECTRUM_PLAYER:-}" ]; then
  MAIN_PLAYER_NAME="$SPECTRUM_PLAYER"   # chosen in the Addons popup
  echo "Main player: $MAIN_PLAYER_NAME"
else
  read -rp "Enter the name of your MAIN Squeezelite player (the one that plays audio): " MAIN_PLAYER_NAME
fi

STREAM_PORT=2027

###############################################
# WRITE STREAM PROXY SERVICE
###############################################
cat > "$ADDON_DIR/spectrum-stream-proxy.py" <<PY
#!/usr/bin/env python3
"""Spectrum stream proxy — adds CORS headers to the LMS audio stream
so the kiosk browser can run Web Audio API FFT on it."""
import sys, argparse, urllib.request, glob, mmap, os, struct, json, base64, time, threading
from http.server import HTTPServer, BaseHTTPRequestHandler
from socketserver import ThreadingMixIn

ap = argparse.ArgumentParser()
ap.add_argument("--port",     type=int, default=2027)
ap.add_argument("--lms-host", default="localhost")
ap.add_argument("--lms-port", type=int, default=9000)
args = ap.parse_args()

class VisReader:
    """Reads squeezelite's -v shared-memory visualisation export.

    The segment holds (struct vis_t from squeezelite's output_vis.c):
        pthread_rwlock_t rwlock; u32 buf_size; u32 buf_index;
        bool running; u32 rate; time_t updated; s16 buffer[16384];
    The rwlock's size differs per architecture (56 bytes on 64-bit glibc,
    32 on 32-bit), which shifts every field after it — and it's an internal
    struct, not a documented API. So instead of assuming, we SCAN for the
    buf_size field: it always holds 16384, and buf_index right after it is
    always < 16384. Two u32s matching that pattern in the plausible offset
    range pin the layout regardless of architecture or future padding shifts.
    We read without taking the rwlock (can't from Python) — worst case is a
    rare torn frame in one chunk, invisible in a meter. Same trade Jivelite-
    alike readers have made for years.
    """
    VIS_BUF_SAMPLES = 16384

    def __init__(self):
        self.mm = None; self.path = None
        self.off_meta = None; self.off_buf = None; self.time_size = 8
        self.last_index = 0
        self.lock = threading.Lock()

    def _attach(self):
        segs = sorted(glob.glob("/dev/shm/squeezelite-*"))
        if not segs: return False
        path = segs[0]
        try:
            f = os.open(path, os.O_RDONLY)
            size = os.fstat(f).st_size
            mm = mmap.mmap(f, size, prot=mmap.PROT_READ)
            os.close(f)
        except Exception:
            return False
        # Scan for buf_size==16384 immediately followed by buf_index<16384.
        found = None
        for off in range(16, min(128, size - 8), 4):
            bs, bi = struct.unpack_from("<II", mm, off)
            if bs == self.VIS_BUF_SAMPLES and bi < bs:
                found = off; break
        if found is None:
            mm.close(); return False
        # After buf_size/buf_index: bool running (+pad), u32 rate, time_t,
        # then the sample buffer. time_t is 8 or 4 bytes depending on arch;
        # pick whichever leaves exactly the buffer to the end of the segment.
        meta = found
        for tsz in (8, 4):
            hdr = meta + 8            # past buf_size+buf_index
            hdr += 4                  # bool + padding to u32
            hdr += 4                  # rate
            hdr = (hdr + tsz - 1) // tsz * tsz  # align time_t
            buf_off = hdr + tsz
            buf_off = (buf_off + 1) // 2 * 2
            if size - buf_off >= self.VIS_BUF_SAMPLES * 2:
                self.time_size = tsz; self.off_buf = buf_off; break
        else:
            mm.close(); return False
        self.mm = mm; self.path = path; self.off_meta = meta
        self.last_index = 0
        return True

    def read(self):
        """Return dict(running, rate, pcm=bytes of NEW s16le samples) or None."""
        with self.lock:
            if self.mm is None and not self._attach():
                return None
            try:
                mm = self.mm
                bs, bi = struct.unpack_from("<II", mm, self.off_meta)
                if bs != self.VIS_BUF_SAMPLES:      # segment replaced/garbage
                    raise ValueError("layout lost")
                running = mm[self.off_meta + 8] != 0
                rate = struct.unpack_from("<I", mm, self.off_meta + 12)[0]
                if not (8000 <= rate <= 384000): rate = 44100
                # New samples = ring range (last_index .. bi)
                li = self.last_index
                self.last_index = bi
                if bi == li:
                    pcm = b""
                elif bi > li:
                    pcm = mm[self.off_buf + li*2 : self.off_buf + bi*2]
                else:   # wrapped
                    pcm = mm[self.off_buf + li*2 : self.off_buf + bs*2] + \
                          mm[self.off_buf : self.off_buf + bi*2]
                # Safety cap: never ship more than ~0.5s of stereo 48k audio in
                # one chunk (startup / stale-cursor case would dump the ring).
                if len(pcm) > 96000: pcm = pcm[-96000:]
                return {"running": running, "rate": rate, "pcm": pcm}
            except Exception:
                try: self.mm.close()
                except Exception: pass
                self.mm = None
                return None

VIS = VisReader()

class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *a): pass

    def _cors(self):
        self.send_header("Access-Control-Allow-Origin", "*")
        self.send_header("Access-Control-Allow-Headers", "Range, Content-Type")
        self.send_header("Access-Control-Expose-Headers", "Content-Length, Content-Range, Accept-Ranges")

    def _ping(self):
        body = b"ok"
        self.send_response(200)
        self._cors()
        self.send_header("Content-Type", "text/plain")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Connection", "close")
        self.end_headers()
        self.wfile.write(body)

    def _track(self, head_only=False):
        parts = self.path.split("?", 1)[0].split("/")
        if len(parts) < 3 or not parts[2]:
            self.send_response(400); self._cors()
            self.send_header("Content-Length","0"); self.send_header("Connection","close")
            self.end_headers(); return
        track_id = parts[2]
        lms_url = "http://%s:%d/music/%s/download" % (args.lms_host, args.lms_port, track_id)

        req = urllib.request.Request(lms_url)
        rng = self.headers.get("Range")
        if rng: req.add_header("Range", rng)

        try:
            upstream = urllib.request.urlopen(req, timeout=10)
        except Exception as e:
            err = ("upstream error: %s" % e).encode()
            self.send_response(502); self._cors()
            self.send_header("Content-Type","text/plain")
            self.send_header("Content-Length", str(len(err)))
            self.send_header("Connection","close"); self.end_headers()
            if not head_only: self.wfile.write(err)
            return

        first = upstream.read(4) if not head_only else b""
        ctype = "application/octet-stream"
        if   first[:4] == b"fLaC":              ctype = "audio/flac"
        elif first[:3] == b"ID3" or first[:2] == b"\xff\xfb" or first[:2] == b"\xff\xf3" or first[:2] == b"\xff\xfa": ctype = "audio/mpeg"
        elif first[:4] == b"OggS":              ctype = "audio/ogg"
        elif first[:4] == b"RIFF":              ctype = "audio/wav"
        elif first[:4] == b"\x00\x00\x00\x20" or first[:4] == b"\x00\x00\x00\x18": ctype = "audio/mp4"

        status = upstream.status if hasattr(upstream, "status") else 200
        self.send_response(status); self._cors()
        self.send_header("Content-Type", ctype)
        self.send_header("Accept-Ranges", "bytes")
        self.send_header("Cache-Control", "no-store")

        clen = upstream.headers.get("Content-Length")
        crng = upstream.headers.get("Content-Range")
        if crng: self.send_header("Content-Range", crng)
        if clen:
            try:
                self.send_header("Content-Length", str(int(clen)))
            except ValueError:
                self.send_header("Content-Length", clen)
            used_chunked = False
        else:
            self.send_header("Transfer-Encoding", "chunked")
            used_chunked = True
        self.send_header("Connection","close")
        self.end_headers()

        if head_only:
            return

        try:
            if first:
                if used_chunked:
                    self.wfile.write(("%X\r\n" % len(first)).encode())
                    self.wfile.write(first); self.wfile.write(b"\r\n")
                else:
                    self.wfile.write(first)
            while True:
                chunk = upstream.read(65536)
                if not chunk: break
                if used_chunked:
                    self.wfile.write(("%X\r\n" % len(chunk)).encode())
                    self.wfile.write(chunk); self.wfile.write(b"\r\n")
                else:
                    self.wfile.write(chunk)
            if used_chunked:
                self.wfile.write(b"0\r\n\r\n")
        except (BrokenPipeError, ConnectionResetError):
            pass

    def _stream(self, head_only=False):
        q = self.path.split("?", 1)[1] if "?" in self.path else ""
        lms_url = "http://%s:%d/stream.mp3?%s" % (args.lms_host, args.lms_port, q)

        req = urllib.request.Request(lms_url)
        rng = self.headers.get("Range")
        if rng:
            req.add_header("Range", rng)

        try:
            upstream = urllib.request.urlopen(req, timeout=10)
        except Exception as e:
            err = ("upstream error: %s" % e).encode()
            self.send_response(502)
            self._cors()
            self.send_header("Content-Type", "text/plain")
            self.send_header("Content-Length", str(len(err)))
            self.send_header("Connection", "close")
            self.end_headers()
            if not head_only:
                self.wfile.write(err)
            return

        status = upstream.status if hasattr(upstream, "status") else 200
        self.send_response(status)
        self._cors()
        self.send_header("Content-Type", "audio/mpeg")
        self.send_header("Accept-Ranges", "bytes")
        self.send_header("Cache-Control", "no-store")

        for h in ("Content-Range", "Content-Length"):
            v = upstream.headers.get(h)
            if v:
                self.send_header(h, v)

        used_chunked = upstream.headers.get("Content-Length") is None
        if used_chunked:
            self.send_header("Transfer-Encoding", "chunked")
        self.send_header("Connection", "close")
        self.end_headers()

        if head_only:
            return

        try:
            while True:
                chunk = upstream.read(65536)
                if not chunk:
                    break
                if used_chunked:
                    self.wfile.write(("%X\r\n" % len(chunk)).encode())
                    self.wfile.write(chunk)
                    self.wfile.write(b"\r\n")
                else:
                    self.wfile.write(chunk)
            if used_chunked:
                self.wfile.write(b"0\r\n\r\n")
        except (BrokenPipeError, ConnectionResetError):
            pass

    def _lms(self):
        # CORS JSON-RPC proxy to LMS. The Vis tab POSTs slim.request queries
        # here to learn what's playing. Previously another addon had to supply
        # this on port 2026; now Spectrum serves it itself so it works alone.
        length = int(self.headers.get("Content-Length", 0) or 0)
        body = self.rfile.read(length) if length else b""
        lms_url = "http://%s:%d/jsonrpc.js" % (args.lms_host, args.lms_port)
        req = urllib.request.Request(lms_url, data=body,
                                     headers={"Content-Type": "application/json"})
        try:
            upstream = urllib.request.urlopen(req, timeout=10)
            payload = upstream.read()
            status = upstream.status if hasattr(upstream, "status") else 200
        except Exception as e:
            payload = ("{\"error\":\"lms proxy: %s\"}" % str(e).replace('"', "'")).encode()
            status = 502
        self.send_response(status)
        self._cors()
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(payload)))
        self.send_header("Connection", "keep-alive")
        self.end_headers()
        try:
            self.wfile.write(payload)
        except (BrokenPipeError, ConnectionResetError):
            pass

    def _vis(self):
        # Server-Sent Events stream of live PCM from squeezelite's shm export.
        # ~100 chunks/sec of base64 s16le interleaved stereo — cadence is kept
        # this tight because every ms of batching is a ms of visual lag the
        # browser cannot remove. If the segment isn't there (squeezelite not
        # running with -v yet), we say so and keep trying.
        self.send_response(200)
        self._cors()
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Cache-Control", "no-store")
        self.send_header("Connection", "keep-alive")
        self.end_headers()
        try:
            while True:
                d = VIS.read()
                if d is None:
                    msg = {"available": False}
                    self.wfile.write(("data: " + json.dumps(msg) + "\n\n").encode())
                    self.wfile.flush()
                    time.sleep(2.0)
                    continue
                msg = {"available": True, "running": d["running"], "rate": d["rate"],
                       "pcm": base64.b64encode(d["pcm"]).decode("ascii")}
                self.wfile.write(("data: " + json.dumps(msg) + "\n\n").encode())
                self.wfile.flush()
                time.sleep(1.0 / 100)
        except (BrokenPipeError, ConnectionResetError, OSError):
            pass

    def do_GET(self):
        if self.path == "/ping":
            self._ping(); return
        if self.path.startswith("/vis"):
            self._vis(); return
        if self.path.startswith("/track/"):
            self._track(head_only=False); return
        if self.path.startswith("/stream"):
            self._stream(head_only=False); return
        self.send_response(404)
        self._cors()
        self.send_header("Content-Length", "0")
        self.send_header("Connection", "close")
        self.end_headers()

    def do_HEAD(self):
        if self.path.startswith("/track/"):
            self._track(head_only=True); return
        if self.path.startswith("/stream"):
            self._stream(head_only=True); return
        self.send_response(404)
        self._cors()
        self.send_header("Content-Length", "0")
        self.send_header("Connection", "close")
        self.end_headers()

    def do_POST(self):
        if self.path.startswith("/lms"):
            self._lms(); return
        self.send_response(404)
        self._cors()
        self.send_header("Content-Length", "0")
        self.send_header("Connection", "close")
        self.end_headers()

    def do_OPTIONS(self):
        self.send_response(204)
        self._cors()
        self.send_header("Access-Control-Allow-Methods", "GET, HEAD, POST, OPTIONS")
        self.send_header("Content-Length", "0")
        self.send_header("Connection", "close")
        self.end_headers()

class ThreadingHTTPServer(ThreadingMixIn, HTTPServer):
    daemon_threads = True
    allow_reuse_address = True

if __name__ == "__main__":
    srv = ThreadingHTTPServer(("127.0.0.1", args.port), Handler)
    print("Spectrum stream proxy on 127.0.0.1:%d" % args.port, flush=True)
    srv.serve_forever()
PY

echo "✅ Created $ADDON_DIR/spectrum-stream-proxy.py"

###############################################
# PORT 2027 MUST BE FREE FOR SPECTRUM
#   Older Football Scores installs could take 2027 when Football went in
#   first, which left Spectrum's service unable to start ("Waiting for
#   signal") and made the two race for the port at every boot. Move
#   Football to a free port if it holds 2027.
###############################################
FB_CFG="$ADDON_DIR/football-config.js"; FB_PY="$ADDON_DIR/football-proxy.py"
if [ -f "$FB_CFG" ] && grep -qE "proxyPort:[[:space:]]*${STREAM_PORT}[[:space:]]*," "$FB_CFG"; then
  NEW_FB_PORT="$(python3 - <<'PYEOF'
import socket
for p in range(2030, 2060):
    s = socket.socket()
    try:
        s.bind(("127.0.0.1", p)); print(p); break
    except OSError:
        pass
    finally:
        s.close()
PYEOF
)"
  if [ -n "$NEW_FB_PORT" ]; then
    sed -i -E "s/(proxyPort:[[:space:]]*)${STREAM_PORT}([[:space:]]*,)/\1${NEW_FB_PORT}\2/" "$FB_CFG"
    [ -f "$FB_PY" ] && sed -i -E "s/^PORT = ${STREAM_PORT}\$/PORT = ${NEW_FB_PORT}/" "$FB_PY"
    sudo systemctl restart football-proxy 2>/dev/null || true
    echo "ℹ️  Moved Football Scores' service from port ${STREAM_PORT} to ${NEW_FB_PORT} — Spectrum needs ${STREAM_PORT}."
  fi
fi

sudo bash -c "cat > /etc/systemd/system/spectrum-stream.service <<SVC
[Unit]
Description=Spectrum Stream Proxy (CORS audio for kiosk)
After=network.target

[Service]
Type=simple
User=${USER}
ExecStart=/usr/bin/python3 ${ADDON_DIR}/spectrum-stream-proxy.py --port ${STREAM_PORT} --lms-host ${LMS_HOST} --lms-port ${LMS_PORT}
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
SVC"

sudo systemctl daemon-reload
sudo systemctl enable spectrum-stream
sudo systemctl restart spectrum-stream
sleep 2

if sudo systemctl is-active --quiet spectrum-stream; then
  echo "✅ spectrum-stream proxy running on port ${STREAM_PORT}"
else
  echo "⚠️  spectrum-stream failed — check: sudo journalctl -u spectrum-stream"
fi

###############################################
# ENABLE SQUEEZELITE VISUALIZER EXPORT (-v)
###############################################
# With -v, squeezelite writes its decoded PCM into a shared memory segment
# (/dev/shm/squeezelite-<MAC>) as it plays — the same mechanism Jivelite's
# meters use on piCorePlayer. Our proxy reads it and feeds the browser the
# REAL audio, so every source works (local files, Bandcamp, SoundCloud,
# radio) and sync stops being a concept: it's the room's own audio.
if [ -f /etc/squeezelite.conf ]; then
  if grep -q 'SQUEEZELITE_OPTS=' /etc/squeezelite.conf && ! grep -qE 'SQUEEZELITE_OPTS=".*(^| )-v( |")' /etc/squeezelite.conf; then
    sudo sed -i 's/^SQUEEZELITE_OPTS="\(.*\)"$/SQUEEZELITE_OPTS="\1 -v"/' /etc/squeezelite.conf
    sudo systemctl restart squeezelite || true
    echo "✅ Enabled squeezelite visualizer export (-v) and restarted squeezelite"
  else
    echo "✅ Squeezelite visualizer export already enabled (or opts line not found)"
  fi
else
  echo "⚠️  /etc/squeezelite.conf not found — shared-memory visuals need squeezelite"
  echo "    running with -v on this machine. The visualiser will fall back to the"
  echo "    stream-fetch method (local library tracks only)."
fi

###############################################
# WRITE spectrum-config.js
###############################################
cat > "$ADDON_DIR/spectrum-config.js" <<EOF
window.SPECTRUM_ADDON = {
  enabled:        true,
  lmsHost:        "${LMS_HOST}",
  lmsPort:        ${LMS_PORT},
  mainPlayerName: "${MAIN_PLAYER_NAME}",
  analysisPort:   ${STREAM_PORT},   // self-contained: our own proxy serves /lms too (no other addon needed)
  streamPort:     ${STREAM_PORT},
  smoothing:      0.85,   // bar smoothing 0..1 — higher=calmer, lower=snappier/jumpier
  visOffset:      -0.02,  // visual timing trim, seconds. Calibrate with a tap-test
                          //   file: bars late -> more negative, in -0.005 steps
                          //   (floor about -0.02); bars early -> positive.
};
EOF

echo "✅ Created $ADDON_DIR/spectrum-config.js"

###############################################
# WRITE spectrum-addon.js  (STEREO + MENU + METERS)
###############################################
cat <<'JSEOF' > "$ADDON_DIR/spectrum-addon.js"
// KioskTabs (the shared tab strip) comes from addons/kiosk-tabs.js, which the
// kiosk page loads before this file.
(function () {
  "use strict";
  if (window.__faSpLoaded) return;
  window.__faSpLoaded = true;

  // ── tweak these to taste ──────────────────────────────────────────
  var CANVAS_BOTTOM = 40;    // px gap between visual and label
  var LABEL_BOTTOM  = 9;     // px from panel base to label text
  // ─────────────────────────────────────────────────────────────────

  function cfg()    { return window.SPECTRUM_ADDON || {}; }
  function svcUrl(p){ return "http://127.0.0.1:" + (cfg().analysisPort || 2026) + p; }

  var BARS = 64;
  // ── Motion / smoothing controls ──────────────────────────────────────
  //  AVG_FRAMES : light frame-averaging for the spectrum bars (1 = off).
  //  METER_ATK  : meter-needle rise speed  (lower = weightier/slower swing).
  //  METER_REL  : meter-needle fall speed  (lower = gentler return).
  //  Defaults give the meters a classic ~300 ms weighted VU swing.
  var AVG_FRAMES = 4;
  var METER_ATK  = 0.20;
  var METER_REL  = 0.10;
  //  METER_GAIN : level-to-deflection gain. LOWER = more headroom, so peaks
  //  touch the top and drop back (like piCorePlayer) instead of pinning at max.
  var METER_GAIN = 2.0;
  // ── silence gate ─────────────────────────────────────────────────────
  //  The <audio> element is our own stream, buffered ahead of the real
  //  speakers, so it can keep decoding for a moment after the music stops.
  //  Rather than trust the decoder, we decide for ourselves when there is
  //  no music and feed the analysers' output as digital silence. The normal
  //  ballistics (METER_REL / AVG_FRAMES) then bring everything down at their
  //  usual graceful pace — no snap to zero, but no phantom movement either.
  //  Is the shm feed alive enough to trust right now?
  function shmAlive(){ return S.shmAvailable && (Date.now()-S.visLastMsg)<1500; }
  function silent() {
    // Squeezelite itself reports whether audio is flowing to the DAC — a
    // measurement, milliseconds fresh. No feed, or a stale one, also reads
    // as silence rather than freezing the last frame.
    return !(shmAlive() && S.visRunning);
  }
  function zeroF(b) { for (var i = 0; i < b.length; i++) b[i] = 0; }    // freq: 0 = nothing
  function zeroT(b) { for (var i = 0; i < b.length; i++) b[i] = 128; }  // time: 128 = midpoint

  // ── reusable scratch buffers (avoid per-frame typed-array allocation) ─
  function fbuf(ch) {
    var n = S.analyserL.frequencyBinCount, k = ch ? "_dR" : "_dL", b = S[k];
    if (!b || b.length !== n) b = S[k] = new Uint8Array(n);
    return b;
  }
  function tbuf(ch, n) {
    var k = ch ? "_tR" : "_tL", b = S[k];
    if (!b || b.length !== n) b = S[k] = new Uint8Array(n);
    return b;
  }
  // ── gradient cache (identical gradients are rebuilt only on resize) ───
  function gcur() {
    var W = canvas.width, H = canvas.height, c = S._gc;
    if (!c || c.W !== W || c.H !== H) c = S._gc = { W: W, H: H, m: {} };
    return c;
  }
  function gget(k) { return gcur().m[k]; }
  function gput(k, g) { gcur().m[k] = g; return g; }

  function freqAvg(an, out, ch) {
    an.getByteFrequencyData(out);
    if (silent()) zeroF(out);
    if (AVG_FRAMES <= 1) return out;
    var key = ch ? "_faR" : "_faL", buf = S[key];
    if (!buf || buf.length !== out.length) {
      buf = S[key] = new Float32Array(out.length);
      for (var i = 0; i < out.length; i++) buf[i] = out[i];
    }
    var a = 1 / AVG_FRAMES;
    for (var j = 0; j < out.length; j++) { buf[j] += (out[j] - buf[j]) * a; out[j] = buf[j]; }
    return out;
  }

  var SPEC_MODES = [
    { key: "blue",    label: "Blue" },
    { key: "fire",    label: "Fire" },
    { key: "sunset",  label: "Sunset" },
    { key: "pulse",   label: "Pulse" },
    { key: "nblue",   label: "Neon Blue" },
    { key: "ngreen",  label: "Neon Green" },
    { key: "nmulti",  label: "Neon Multi" },
    { key: "radial",  label: "Radial" },
    { key: "matrix",  label: "Dot Matrix" },
    { key: "wave",    label: "Waveform" },
    { key: "popout",  label: "Pop-Out 3D" },
    { key: "aurora",  label: "Aurora" },
    { key: "rtanippon", label: "Nippon LED" },
    { key: "rtaesd",    label: "ESD Blue" }
  ];

  var LADDER_MODES = [
    { key: "lled",    label: "LED" },
    { key: "lamber",  label: "Amber" },
    { key: "lneon",   label: "Neon Blue" },
    { key: "lvubar",  label: "VU Bar" },
    { key: "lmirror", label: "Mirror" },
    { key: "ldots",   label: "Dots" }
  ];

  var METER_MODES = [
    { key: "lgauge", label: "Gauge" },
    { key: "lhalo",  label: "Halo" },
    { key: "ltach",  label: "Tach" },
    { key: "lbvu",   label: "Blue VU" },
    { key: "lbvug",  label: "Green VU" },
    { key: "lbvua",  label: "Gold VU" },
    { key: "lbvup",  label: "Violet VU" },
    { key: "ldial",   label: "Studio Dial" },
    { key: "lstudio2", label: "Studio II" },
    { key: "lchrono", label: "Chronometer" },
    { key: "levpulse", label: "EV Pulse" },
    { key: "lppm",    label: "Precision PPM" }
  ];

  var FUN_MODES = [
    { key: "aquarium",  label: "Aquarium" },
    { key: "fireworks", label: "Fireworks" }
  ];

  var ALL_MODES = SPEC_MODES.concat(LADDER_MODES).concat(METER_MODES).concat(FUN_MODES);

  // ── state ─────────────────────────────────────────────────────────
  var S = {
    phase: "init", screen: "menu", mode: null,
    mainPlayerId: null, currentTrackId: null,
    audioCtx: null, analyserL: null, analyserR: null,
    source: null, splitter: null, silentGain: null, audioEl: null,
    pollTimer: null, retryTimer: null,
    playMode: null,            // last mode LMS reported: play/pause/stop
    syncKey: null,             // fingerprint of the sync group; changes => hard resync
    pollFails: 0,              // consecutive failed LMS polls
    correcting: false,         // true while we're actively pulling sync back in
    anchor: null,              // {elapsed, at, good} — last tick-edge time lock
    lastSample: null,          // previous poll sample, for edge detection
    burst: 0,                  // >0 = fast-poll burst in progress (anchor hunt)
    lastMode: null,            // previous poll's mode, to catch pause->play resume
    snapNext: false,           // anchor was just upgraded coarse->precise: hard-snap once
    visMode: "legacy",         // ACTIVE source this moment: "shm" or "legacy"; decided per track
    shmAvailable: false,       // the /vis feed is alive and delivering real PCM
    gunAt: 0,                  // starting-gun instant for the current track (ms epoch)
    gunTimer: null,            // pending hold-fire timer
    visRunning: false,         // shm mode: squeezelite says audio is flowing
    visLastMsg: 0,             // shm mode: when the last feed message arrived
    feedHub: null,             // gain node all audio sources feed into (analysers hang off it)
    playhead: 0,               // shm mode: scheduled position on the audio-context clock
    pkL: null, pkR: null,
    mL: 0, mR: 0, mpL: 0, mpR: 0,
    sigFrames: 0, hasSig: false,
    pulseHue: 0, plasmaT: 0
  };

  var spView, menuEl, stageEl, canvas, ctx2d, label;
  var raf = 0;

  // ── graft onto (or bootstrap) the vertical tab strip ──────────────
  //  Mirrors the way the TfL Bus addon builds tabs. If the shared
  //  #fa-tabs-vertical strip already exists (created by another addon)
  //  we just add our own "Vis" tab + view. If we're the ONLY addon and
  //  no strip exists yet, we build the whole strip from scratch —
  //  wrapping the current weather content into its own "Weather" tab —
  //  so the Vis tab still appears with no other addons installed.
  var waitTimer = setInterval(function () {
    if (!cfg().enabled) { clearInterval(waitTimer); return; }
    var panel = document.getElementById("weather");
    if (!panel) return;                     // panel not in the DOM yet — keep waiting
    if (!window.KioskTabs) return;          // framework not defined yet — keep waiting
    clearInterval(waitTimer);
    setupSpectrumTab(panel);
  }, 500);

  // Register our "Vis" tab + view through the shared framework, then build the
  // board and wire show/hide. Replaces the old bespoke graft()/wireTabs() —
  // KioskTabs owns the strip and switching, so no addon can hijack another.
  function setupSpectrumTab(panel) {
    spView = window.KioskTabs.register("spec", "Vis", "fa-sp-view");
    if (!spView) return;

    // Match the original absolute placement inside the panel.
    spView.style.position = "absolute";
    spView.style.setProperty("top",    "6px",  "important");
    spView.style.setProperty("left",   "42px", "important");
    spView.style.setProperty("right",  "6px",  "important");
    spView.style.setProperty("bottom", "6px",  "important");
    spView.style.setProperty("width",  "auto", "important");
    spView.style.setProperty("height", "auto", "important");
    spView.style.boxSizing = "border-box";

    injectStyles();
    injectTabStripStyles();

    var built = false, buildErr = null;
    try { buildBoard(spView); built = true; } catch (e) { buildErr = e; }

    // Two different events both arrive here as view==="spec":
    //   • arriving on Vis from another tab  -> resume the last visual you picked
    //     (remembered across sessions); only the very first time, with nothing
    //     saved, do we open the menu to choose.
    //   • tapping Vis again while already here -> flip to the selection menu
    //     (and back). We tell them apart with wasShowing: the strip re-fires
    //     tabshown on every tap, so if Vis was already the visible tab this is
    //     a re-tap, otherwise it's a fresh arrival.
    // When another tab is shown: pause the loop so we don't burn frames off-screen.
    var wasShowing = false;
    document.addEventListener("kiosk:tabshown", function (e) {
      if (e.detail.view === "spec") {
        if (!built) { showError("setup failed", buildErr); wasShowing = true; return; }
        if (S.audioCtx && S.audioCtx.state === "suspended") S.audioCtx.resume().catch(function () {});
        if (!wasShowing) resumeOrMenu();   // arrived from elsewhere
        else             toggleVis();      // re-tapped while already on Vis
        wasShowing = true;
      } else {
        stopFrame();
        wasShowing = false;
      }
    });

    // Re-fit the menu if the panel changes size (rotate, window resize).
    var rzT;
    window.addEventListener("resize", function () {
      clearTimeout(rzT);
      rzT = setTimeout(function () { if (S.screen === "menu") fitMenu(); }, 150);
    });
  }

  // Shared strip + view styling. Injected once (id-guarded); identical to the
  // rules the Bus addon ships, so it's harmless if both addons are installed.
  function injectTabStripStyles() {
    if (document.getElementById("fa-tabstrip-style")) return;
    var s = document.createElement("style");
    s.id = "fa-tabstrip-style";
    s.textContent = [
      "#fa-tabs-vertical{position:absolute;top:10px;left:0;width:30px;display:flex;flex-direction:column;gap:8px;z-index:20;padding:4px;}",
      ".fa-tab-vertical{writing-mode:vertical-rl;transform:rotate(180deg);background:rgba(255,255,255,0.08);color:#ddd;padding:10px 6px;border-radius:8px;cursor:pointer;font-size:13px;text-align:center;user-select:none;}",
      ".fa-tab-vertical.active{background:#3373bc;color:#fff;}",
      ".fa-view{display:none;height:100%;}",
      ".fa-view.active{display:flex;}"
    ].join("\n");
    document.head.appendChild(s);
  }

  function showError(where, e) {
    var msg = (e && (e.stack || e.message)) ? (e.stack || e.message) : String(e);
    if (spView) spView.innerHTML =
      '<div style="color:#ffdf6b;background:#1a0f0f;font:13px monospace;padding:14px;' +
      'white-space:pre-wrap;word-break:break-word;border:1px solid #ff3b30;border-radius:8px;">' +
      'VIS ' + where + ':\n' + msg + '</div>';
  }

  // ── 3-column menu ─────────────────────────────────────────────────
  function colHTML(header, modes) {
    var h = '<div class="sp-col"><div class="sp-col-hdr">' + header + '</div><div class="sp-grid">';
    for (var i = 0; i < modes.length; i++)
      h += '<button class="sp-mbtn" data-m="' + modes[i].key + '">' + modes[i].label + '</button>';
    return h + '</div></div>';
  }

  function buildBoard(view) {
    view.innerHTML =
      '<div id="fa-sp-root">' +
      '  <div id="fa-sp-menu">' +
      '    <div id="fa-sp-cols">' +
           colHTML("SPECTRUM", SPEC_MODES) +
           colHTML("LADDERS",  LADDER_MODES) +
           colHTML("METERS",   METER_MODES) +
           colHTML("FUN",      FUN_MODES) +
      '    </div>' +
      '    <div class="sp-hint">tap a mode, or tap Vis to go back</div>' +
      '  </div>' +
      '  <div id="fa-sp-stage" style="display:none">' +
      '    <div id="fa-sp-canvas-wrap"><canvas id="fa-sp-canvas"></canvas></div>' +
      '    <div id="fa-sp-label"></div>' +
      '  </div>' +
      '</div>';

    menuEl  = view.querySelector("#fa-sp-menu");
    stageEl = view.querySelector("#fa-sp-stage");
    canvas  = view.querySelector("#fa-sp-canvas");
    ctx2d   = canvas.getContext("2d");
    label   = view.querySelector("#fa-sp-label");

    view.querySelectorAll(".sp-mbtn").forEach(function (b) {
      b.addEventListener("click", function () { selectMode(b.dataset.m); });
    });
  }

  // ── screen switching ──────────────────────────────────────────────
  function showMenu() {
    S.screen = "menu"; stopFrame();
    if (menuEl)  menuEl.style.display  = "";
    if (stageEl) stageEl.style.display = "none";
    fitMenu();
    markCurrent();
  }

  // Flag the option that's currently running so the menu reads as "switch
  // away from this" at a glance. No-op the first time, when nothing's picked.
  function markCurrent() {
    if (!menuEl) return;
    menuEl.querySelectorAll(".sp-mbtn").forEach(function (b) {
      b.classList.toggle("sp-current", b.dataset.m === S.mode);
    });
  }

  // Guarantee the mode menu always fits on one screen — no scrollbar, ever.
  // The columns first spread to use the panel's width (costs nothing); only
  // when it's genuinely packed does the single --sp-f scale factor drop, so
  // everything shrinks together just enough to fit. Runs on show and resize.
  function fitMenu() {
    if (!menuEl || menuEl.style.display === "none") return;
    if (!menuEl.clientHeight) { requestAnimationFrame(fitMenu); return; }
    menuEl.style.justifyContent = "flex-start";   // top-align so overflow is measurable
    var f = 1, guard = 0;
    menuEl.style.setProperty("--sp-f", "1");
    while (menuEl.scrollHeight > menuEl.clientHeight + 1 && f > 0.5 && guard < 40) {
      f -= 0.04; guard++;
      menuEl.style.setProperty("--sp-f", f.toFixed(3));
    }
    // Re-centre once it fits; only stays top-aligned at an extreme mode count.
    menuEl.style.justifyContent =
      (menuEl.scrollHeight <= menuEl.clientHeight + 1) ? "center" : "flex-start";
  }
  function enterStage() {
    S.screen = "vis"; S.sigFrames = 0;
    if (menuEl)  menuEl.style.display  = "none";
    if (stageEl) stageEl.style.display = "";
    fitCanvas(); startFrame();
  }
  function selectMode(key) {
    S.mode = key;
    saveMode(key);
    if (S.audioCtx && S.audioCtx.state === "suspended") S.audioCtx.resume().catch(function () {});
    enterStage();
    if (S.phase !== "live") boot();
  }

  // ── remember-and-resume ───────────────────────────────────────────
  // Persist the last-picked mode so the tab reopens on it next time. This
  // survives reboots wherever the browser keeps its profile; if storage is
  // unavailable (private/locked-down kiosk) it silently no-ops and we simply
  // fall back to the menu, so nothing ever breaks.
  var LS_KEY = "faSpectrumLastMode";
  function isValidMode(k) {
    for (var i = 0; i < ALL_MODES.length; i++) if (ALL_MODES[i].key === k) return true;
    return false;
  }
  function saveMode(k) { try { window.localStorage.setItem(LS_KEY, k); } catch (e) {} }
  function loadSavedMode() {
    try { var k = window.localStorage.getItem(LS_KEY); return (k && isValidMode(k)) ? k : null; }
    catch (e) { return null; }
  }
  function currentOrSaved() {
    return (S.mode && isValidMode(S.mode)) ? S.mode : loadSavedMode();
  }
  // Arriving on Vis from another tab.
  function resumeOrMenu() {
    var key = currentOrSaved();
    if (key) selectMode(key); else showMenu();
  }
  // Tapping Vis while already on it: visual <-> menu.
  function toggleVis() {
    if (S.screen === "vis") { showMenu(); return; }
    var key = currentOrSaved();
    if (key) selectMode(key); else showMenu();   // nothing saved yet — stay on menu
  }

  // ── canvas sizing ─────────────────────────────────────────────────
  function fitCanvas() {
    if (!canvas) return;
    var w = canvas.clientWidth | 0, h = canvas.clientHeight | 0;
    if (w > 0 && h > 0 && (canvas.width !== w || canvas.height !== h)) {
      canvas.width = w; canvas.height = h;
    }
  }
  function startFrame() { if (!raf) { raf = requestAnimationFrame(frame); } }
  function stopFrame()  { if (raf)  { cancelAnimationFrame(raf); raf = 0; } }

  function frame() {
    raf = requestAnimationFrame(frame);
    if (!spView || !spView.classList.contains("active") || S.screen !== "vis") return;
    try {
      fitCanvas();
      if (!canvas.width || !canvas.height) return;
      if (!S.analyserL) { drawWait("Connecting to LMS\u2026"); return; }
      var m = S.mode;
      if      (m === "lled")           { readLevels(); drawLED();        }
      else if (m === "lgauge")         { readLevels(); drawGauge();      }
      else if (m === "lamber")         { readLevels(); drawAmber();      }
      else if (m === "lneon")          { readLevels(); drawNeonLadder(); }
      else if (m === "lvubar")         { readLevels(); drawVUBar();      }
      else if (m === "lmirror")        { readLevels(); drawMirrorLadder(); }
      else if (m === "ldots")          { readLevels(); drawDotLadder();  }
      else if (m === "lhalo")          { readLevels(); drawHalo();       }
      else if (m === "ltach")          { readLevels(); drawTach();       }
      else if (m === "lbvu")           { readLevels(); drawBVU();        }
      else if (m === "lbvug")          { readLevels(); drawBVUG();       }
      else if (m === "lbvua")          { readLevels(); drawBVUA();       }
      else if (m === "lbvup")          { readLevels(); drawBVUP();       }
      else if (m === "ldial")          { readLevels(); drawDial();       }
      else if (m === "lstudio2")       { readLevels(); drawStudio2();    }
      else if (m === "lchrono")        { readLevels(); drawChrono();     }
      else if (m === "levpulse")       { readLevels(); drawEVPulse();    }
      else if (m === "lppm")           { readLevels(); drawPPM();        }
      else if (m === "aquarium")       { readLevels(); drawAquarium();   }
      else if (m === "fireworks")      { readLevels(); drawFireworks();  }
      else                             { drawBars(m);                    }
      updateLabel();
    } catch (e) { stopFrame(); showError("run error", e); }
  }

  function drawWait(txt) {
    var x = ctx2d, W = canvas.width, H = canvas.height;
    x.clearRect(0, 0, W, H);
    x.fillStyle = "rgba(255,255,255,0.5)"; x.font = "14px sans-serif";
    x.textAlign = "center"; x.textBaseline = "middle";
    x.fillText(txt, W / 2, H / 2);
    x.textAlign = "left"; x.textBaseline = "alphabetic";
  }

  // ══════════════════════════════════════════════════════════════════
  //  SPECTRUM BARS (solid gradient bars + neon block styles)
  // ══════════════════════════════════════════════════════════════════
  var NEON_MODES = { nblue:1, ngreen:1, nmulti:1 };
  var CREATIVE_MODES = { radial:1, matrix:1, wave:1, popout:1, rtanippon:1, rtaesd:1 };

  function drawBars(mode) {
    if (NEON_MODES[mode]) { drawNeonBlocks(mode); return; }
    if (mode === "radial") { drawRadial(); return; }
    if (mode === "matrix") { drawMatrix(); return; }
    if (mode === "wave")   { drawWaveform(); return; }
    if (mode === "popout") { drawPopout(); return; }
    if (mode === "aurora") { drawAurora(); return; }
    if (mode === "rtanippon" || mode === "rtaesd") { drawRTA(mode); return; }
    var x = ctx2d, W = canvas.width, H = canvas.height;
    var dL = fbuf(0);
    var dR = fbuf(1);
    freqAvg(S.analyserL, dL, 0);
    freqAvg(S.analyserR, dR, 1);
    x.clearRect(0, 0, W, H);

    var PB = 1, base = H - PB, usableH = Math.max(1, H - PB - 1);
    var GAP = 2, CG = 2, cx = W / 2;
    var used = Math.min(BARS, dL.length);
    var bw = Math.max(1.5, (cx - CG - GAP * used) / used);
    var hasSig = false;

    S.plasmaT  = (S.plasmaT  || 0) + 0.03;
    S.pulseHue = (S.pulseHue || 0) + 0.8;

    for (var i = 0; i < used; i++) {
      var vL = dL[i] / 255, vR = dR[i] / 255;
      if (vL > 0.01 || vR > 0.01) hasSig = true;

      if (vL >= S.pkL[i]) S.pkL[i] = vL; else S.pkL[i] = Math.max(0, S.pkL[i] - 0.012);
      if (vR >= S.pkR[i]) S.pkR[i] = vR; else S.pkR[i] = Math.max(0, S.pkR[i] - 0.012);

      var hL = Math.max(1, vL * usableH), hR = Math.max(1, vR * usableH);
      var xR = cx + CG + i * (bw + GAP);
      var xL = cx - CG - bw - i * (bw + GAP);

      x.fillStyle = barColour(mode, i, used, vL, base, H);
      rrect(x, xR, base - hR, bw, hR, 2);
      rrect(x, xL, base - hL, bw, hL, 2);

      x.fillStyle = "rgba(255,255,255,0.9)";
      if (S.pkR[i] > 0.03) x.fillRect(xR, base - S.pkR[i] * usableH - 2, bw, 2);
      if (S.pkL[i] > 0.03) x.fillRect(xL, base - S.pkL[i] * usableH - 2, bw, 2);
    }
    S.hasSig = hasSig;
  }
  // ══════════════════════════════════════════════════════════════════
  //  POP-OUT 3D SPECTRUM (forced-perspective bars that burst the glass)
  // ══════════════════════════════════════════════════════════════════
  function drawPopout() {
    var x = ctx2d, W = canvas.width, H = canvas.height;
    var N = 12, TOT = N * 2, t = aqNow() / 1000;
    if (!S.po || S.po.n !== N) S.po = { n: N, bl: new Array(N).fill(0), br: new Array(N).fill(0),
      pl: new Array(N).fill(0), pr: new Array(N).fill(0), flecks: [], beat: 0, lastBeat: 0 };
    var po = S.po, hue0 = (t * 10) % 360;                 // palette drifts over time

    // full-spectrum log bands off the shared hi-res pair (same source as Neon
    // Multi): 12 per channel, gentle HF lift so the treble edges also move.
    var smp = rtaSample(), bL = smp.bL, bR = smp.bR, n = smp.n, binHz = smp.binHz, anySig = false;
    var rawL = new Array(N), rawR = new Array(N);
    for (var b = 0; b < N; b++) {
      var glift = 1 + 0.7 * (b / (N - 1));
      var vl = Math.min(1, rtaBand(bL, NEON_FC[b], binHz, n) / 255 * glift);
      var vr = Math.min(1, rtaBand(bR, NEON_FC[b], binHz, n) / 255 * glift);
      if (vl > 0.01 || vr > 0.01) anySig = true;
      rawL[b] = vl; rawR[b] = vr;
    }
    S.hasSig = anySig;

    var bass = (rawL[0] + rawL[1] + rawR[0] + rawR[1]) / 4;
    if (bass > 0.6 && t - po.lastBeat > 0.18) { po.beat = 1; po.lastBeat = t; } else po.beat *= 0.88;
    for (var i = 0; i < N; i++) {
      po.bl[i] += (rawL[i] - po.bl[i]) * 0.34; po.br[i] += (rawR[i] - po.br[i]) * 0.34;
      if (po.bl[i] > po.pl[i]) po.pl[i] = po.bl[i]; else po.pl[i] -= 0.012;
      if (po.br[i] > po.pr[i]) po.pr[i] = po.br[i]; else po.pr[i] -= 0.012;
    }

    var cx = W / 2, backY = H * 0.24, frontY = H * 0.92, frontHalf = W * 0.47, backHalf = W * 0.16;
    var floorBackY = backY + (frontY - backY) * 0.58;
    function lerp(a, bb, f) { return a + (bb - a) * f; }
    function hsl(h, s2, l, a) { return "hsla(" + (((h % 360) + 360) % 360) + "," + s2 + "%," + l + "%," + (a == null ? 1 : a) + ")"; }
    function hueOf(fx, ch) { return hue0 + fx * 120 + ch * 24; }

    x.clearRect(0, 0, W, H);
    var bgr = gget("po:bg");
    if (!bgr) { bgr = x.createRadialGradient(cx, floorBackY, 20, cx, H * 0.6, H * 0.98);
      bgr.addColorStop(0, "#0c1838"); bgr.addColorStop(0.5, "#070d1f"); bgr.addColorStop(1, "#03050b"); gput("po:bg", bgr); }
    x.fillStyle = bgr; x.fillRect(0, 0, W, H);
    var wg = gget("po:wall");
    if (!wg) { wg = x.createLinearGradient(0, backY, 0, floorBackY); wg.addColorStop(0, "#0a1230"); wg.addColorStop(1, "#0d1c44"); gput("po:wall", wg); }
    x.fillStyle = wg; x.fillRect(cx - backHalf, backY, backHalf * 2, floorBackY - backY);
    var hz = x.createLinearGradient(0, floorBackY - 26, 0, floorBackY);
    hz.addColorStop(0, hsl(hue0, 90, 60, 0)); hz.addColorStop(1, hsl(hue0, 90, 60, 0.22));
    x.fillStyle = hz; x.fillRect(cx - backHalf, floorBackY - 26, backHalf * 2, 26);

    x.save();
    x.beginPath(); x.moveTo(cx - frontHalf, frontY); x.lineTo(cx + frontHalf, frontY);
    x.lineTo(cx + backHalf, floorBackY); x.lineTo(cx - backHalf, floorBackY); x.closePath();
    var fg = gget("po:floor");
    if (!fg) { fg = x.createLinearGradient(0, floorBackY, 0, frontY); fg.addColorStop(0, "#0a1838"); fg.addColorStop(1, "#040810"); gput("po:floor", fg); }
    x.fillStyle = fg; x.fill(); x.clip();
    for (var gi = 1; gi <= 9; gi++) { var fr = gi / 9; fr = fr * fr; var yy = lerp(floorBackY, frontY, fr);
      x.strokeStyle = hsl(hue0, 90, 62, 0.05 + 0.12 * fr); x.lineWidth = 1; x.beginPath(); x.moveTo(0, yy); x.lineTo(W, yy); x.stroke(); }
    for (var gv = 0; gv <= TOT; gv++) { var fr2 = gv / TOT;
      var fxp = cx - frontHalf + frontHalf * 2 * fr2, bxp = cx - backHalf + backHalf * 2 * fr2;
      x.strokeStyle = hsl(hue0, 90, 62, 0.08); x.lineWidth = 1; x.beginPath(); x.moveTo(fxp, frontY); x.lineTo(bxp, floorBackY); x.stroke(); }
    x.strokeStyle = "rgba(180,210,255,0.22)"; x.lineWidth = 1.5;
    x.beginPath(); x.moveTo(cx, frontY); x.lineTo(cx, floorBackY); x.stroke();
    x.restore();

    function geo(fx, v) {
      var popFwd = Math.max(0, v - 0.46) * 2.2, depth = 0.5 + popFwd * 0.7, dep = Math.min(1, depth), over = depth > 1 ? depth - 1 : 0;
      var baseY = lerp(floorBackY, frontY, dep) + over * 90, half = lerp(backHalf, frontHalf, dep);
      var bx = cx + (fx - 0.5) * 2 * half, scale = lerp(0.5, 1, dep) * (1 + over * 0.7);
      var bw = (frontHalf * 2 / TOT) * 0.66 * scale, hgt = v * (frontY - backY) * 1.2 * scale;
      return { bx: bx, baseY: baseY, bw: bw, hgt: hgt, scale: scale, over: over, depth: depth };
    }
    var data = [];
    for (var i2 = 0; i2 < N; i2++) {
      var fxL = 0.5 - ((i2 + 0.5) / N) * 0.46, fxR = 0.5 + ((i2 + 0.5) / N) * 0.46;
      data.push({ fx: fxL, v: po.bl[i2], pk: po.pl[i2], hue: hueOf(i2 / (N - 1), 0) });
      data.push({ fx: fxR, v: po.br[i2], pk: po.pr[i2], hue: hueOf(i2 / (N - 1), 1) });
    }
    data.forEach(function (d) { d.g = geo(d.fx, d.v); });
    data.sort(function (a, b) { return a.g.depth - b.g.depth; });          // back to front

    data.forEach(function (d) { if (d.v > 0.35) { var g = d.g, hue = d.hue;
      var rg = x.createRadialGradient(g.bx, g.baseY, 2, g.bx, g.baseY, g.bw * 1.9);
      rg.addColorStop(0, hsl(hue, 95, 60, 0.30 * Math.min(1, d.v))); rg.addColorStop(1, hsl(hue, 95, 60, 0));
      x.fillStyle = rg; x.beginPath(); x.ellipse(g.bx, g.baseY, g.bw * 1.9, g.bw * 0.7, 0, 0, 6.2832); x.fill(); } });

    data.forEach(function (d) {
      var g = d.g, bx = g.bx, baseY = g.baseY, bw = g.bw, hgt = g.hgt, over = g.over, hue = d.hue, out = g.depth > 1;
      var tilt = over * bw * 1.1, topY = baseY - hgt, dx = bw * 0.24 + over * 4;
      if (out) { x.save(); x.globalAlpha = 0.32; x.fillStyle = "#000";
        x.beginPath(); x.ellipse(bx + dx * 0.6, baseY + 5, bw * 0.8, bw * 0.30, 0, 0, 6.2832); x.fill(); x.restore(); }
      x.fillStyle = hsl(hue + 18, 75, 26, 1);
      x.beginPath(); x.moveTo(bx + bw / 2, topY - tilt); x.lineTo(bx + bw / 2 + dx, topY - tilt - bw * 0.14);
      x.lineTo(bx + bw / 2 + dx, baseY - bw * 0.14); x.lineTo(bx + bw / 2, baseY); x.closePath(); x.fill();
      x.fillStyle = hsl(hue, 95, 82, 1);
      x.beginPath(); x.moveTo(bx - bw / 2, topY - tilt); x.lineTo(bx + bw / 2, topY - tilt);
      x.lineTo(bx + bw / 2 + dx, topY - tilt - bw * 0.14); x.lineTo(bx - bw / 2 + dx, topY - tilt - bw * 0.14); x.closePath(); x.fill();
      var g2 = x.createLinearGradient(0, topY - tilt, 0, baseY);
      g2.addColorStop(0, hsl(hue, 95, 70, 1)); g2.addColorStop(1, hsl(hue + 18, 90, 40, 1));
      x.fillStyle = g2; x.fillRect(bx - bw / 2, topY - tilt, bw, baseY - (topY - tilt));
      if (out) { x.save(); x.shadowColor = hsl(hue, 95, 65, 1); x.shadowBlur = 10 + over * 18;
        x.fillStyle = hsl(hue, 95, 88, 1); x.fillRect(bx - bw / 2, topY - tilt, bw, 3 + over * 3); x.restore();
        x.strokeStyle = hsl(hue, 95, 80, 0.6); x.lineWidth = 1; x.strokeRect(bx - bw / 2, topY - tilt, bw, baseY - (topY - tilt)); }
      else { x.fillStyle = hsl(hue, 95, 86, 0.9); x.fillRect(bx - bw / 2, topY - tilt, bw, 2); }
      if (d.pk > 0.05) { var py = baseY - d.pk * (frontY - backY) * 1.2 * g.scale - tilt;
        x.fillStyle = hsl(hue, 95, 92, 0.85); x.fillRect(bx - bw / 2, py, bw, 2); }
    });

    var sxp = (t * 0.12) % 1.4 - 0.2;
    var sh = x.createLinearGradient((sxp - 0.1) * W, 0, (sxp + 0.1) * W, 0);
    sh.addColorStop(0, "rgba(255,255,255,0)"); sh.addColorStop(0.5, "rgba(255,255,255,0.04)"); sh.addColorStop(1, "rgba(255,255,255,0)");
    x.fillStyle = sh; x.fillRect(0, 0, W, H);

    if (po.beat > 0.5 && po.flecks.length < 70) { for (var fb = 0; fb < 3; fb++) po.flecks.push({ x: cx + (Math.random() - 0.5) * frontHalf * 1.6, y: frontY, vy: 1 + Math.random() * 2.5, life: 1, h: hue0 + Math.random() * 120 }); }
    for (var fi = po.flecks.length - 1; fi >= 0; fi--) { var fl = po.flecks[fi]; fl.y -= fl.vy; fl.life -= 0.012;
      if (fl.life <= 0) { po.flecks.splice(fi, 1); continue; }
      x.fillStyle = hsl(fl.h, 95, 78, fl.life * 0.85); x.beginPath(); x.arc(fl.x, fl.y, 1.7, 0, 6.2832); x.fill(); }

    x.save(); x.fillStyle = "rgba(200,220,255,0.5)"; x.font = "600 12px sans-serif"; x.textAlign = "center";
    x.fillText("L", cx - frontHalf * 0.5, frontY - 8); x.fillText("R", cx + frontHalf * 0.5, frontY - 8); x.restore();

    var vg = x.createRadialGradient(cx, H * 0.55, H * 0.3, cx, H * 0.55, H * 0.85);
    vg.addColorStop(0, "rgba(0,0,0,0)"); vg.addColorStop(1, "rgba(0,0,0,0.55)");
    x.fillStyle = vg; x.fillRect(0, 0, W, H);
  }
  // ══════════════════════════════════════════════════════════════════
  //  AURORA (stereo smooth ribbon — L and R linked at the centre)
  //   One continuous flowing ribbon: the LEFT slope is the L channel's
  //   spectrum envelope, the RIGHT slope is R. At the centre each channel
  //   keeps its own true bass level and a short vertical link line joins
  //   the two, so neither side is averaged away. Glowing crest over a
  //   slowly drifting green->teal->violet gradient. Mirrored like the bar
  //   spectrums, so it keeps the "L <   AURORA   > R" readout label.
  // ══════════════════════════════════════════════════════════════════
  function drawAurora() {
    var x = ctx2d, W = canvas.width, H = canvas.height;
    var dL = fbuf(0), dR = fbuf(1);
    freqAvg(S.analyserL, dL, 0);
    freqAvg(S.analyserR, dR, 1);
    var used = Math.min(BARS, dL.length);
    var base = H - 2, usableH = Math.max(1, H - 6), cx = W / 2, half = W / 2, last = used - 1;
    S.plasmaT = (S.plasmaT || 0) + 0.012;

    var eL = S._auL, eR = S._auR;
    if (!eL || eL.length !== used) eL = S._auL = new Float32Array(used);
    if (!eR || eR.length !== used) eR = S._auR = new Float32Array(used);
    var hasSig = false;
    for (var i = 0; i < used; i++) {
      var vL = dL[i] / 255, vR = dR[i] / 255;
      if (vL > 0.01 || vR > 0.01) hasSig = true;
      eL[i] += (vL - eL[i]) * 0.35;            // temporal smoothing => flowing motion
      eR[i] += (vR - eR[i]) * 0.35;
    }
    S.hasSig = hasSig;

    // Build ONE continuous crest: left screen edge -> centre -> right edge.
    // At the centre we keep each channel's TRUE bass level as its own point
    // (L's, then R's) and let the crest step between them — a short vertical
    // link line joins the two halves without averaging either away.
    function yv(v) { return base - Math.max(1, v * usableH); }
    var pts = S._auPts;
    if (!pts || pts.length !== 2 * last + 2) { pts = S._auPts = []; for (var p = 0; p < 2 * last + 2; p++) pts.push({ x: 0, y: 0 }); }
    var n = 0, j;
    for (j = last; j >= 1; j--) { pts[n].x = cx - (j / last) * half; pts[n].y = yv(eL[j]); n++; }   // L: edge -> centre
    pts[n].x = cx; pts[n].y = yv(eL[0]); n++;                                                        // L true bass at centre
    pts[n].x = cx; pts[n].y = yv(eR[0]); n++;                                                        // R true bass (link line between)
    for (j = 1; j <= last; j++) { pts[n].x = cx + (j / last) * half; pts[n].y = yv(eR[j]); n++; }    // R: centre -> edge

    x.clearRect(0, 0, W, H);
    var hue = (S.plasmaT * 40) % 360;
    var g = x.createLinearGradient(0, 0, 0, base);
    g.addColorStop(0,    "hsla(" + ((hue + 280) % 360) + ",90%,62%,0.95)");
    g.addColorStop(0.45, "hsla(" + ((hue + 180) % 360) + ",85%,50%,0.75)");
    g.addColorStop(1,    "hsla(" + ((hue + 120) % 360) + ",80%,40%,0.12)");
    var crest = "hsla(" + ((hue + 300) % 360) + ",95%,82%,0.95)";

    // filled body under the linked ribbon
    x.beginPath(); x.moveTo(pts[0].x, base); x.lineTo(pts[0].x, pts[0].y);
    for (var k = 1; k < n; k++) { var mx = (pts[k - 1].x + pts[k].x) / 2, my = (pts[k - 1].y + pts[k].y) / 2; x.quadraticCurveTo(pts[k - 1].x, pts[k - 1].y, mx, my); }
    x.lineTo(pts[n - 1].x, pts[n - 1].y); x.lineTo(pts[n - 1].x, base); x.closePath();
    x.fillStyle = g; x.fill();

    // single glowing crest spanning the whole ribbon
    x.save(); x.lineJoin = "round"; x.lineCap = "round"; x.lineWidth = 2; x.shadowColor = crest; x.shadowBlur = 12; x.strokeStyle = crest;
    x.beginPath(); x.moveTo(pts[0].x, pts[0].y);
    for (var m = 1; m < n; m++) { var mx2 = (pts[m - 1].x + pts[m].x) / 2, my2 = (pts[m - 1].y + pts[m].y) / 2; x.quadraticCurveTo(pts[m - 1].x, pts[m - 1].y, mx2, my2); }
    x.lineTo(pts[n - 1].x, pts[n - 1].y);
    x.stroke(); x.restore();
  }

  // ══════════════════════════════════════════════════════════════════
  //  LED RTA  —  30-band · 1/3-octave · stereo · discrete LED matrix
  //
  //    A real-time analyser in the vintage Japanese hi-fi idiom (Pioneer /
  //    Sony ESD): thirty ISO 1/3-octave bands (25 Hz .. 20 kHz) laid out as
  //    ten standard octaves, each column a stack of SEPARATE physical LED
  //    cells with the unlit ladder left faintly visible. Stereo is shown as
  //    two stacked decks — L over R. Two palettes:
  //        rtanippon : classic green -> amber -> red
  //        rtaesd    : kiosk blue -> cyan -> white-hot
  //
  //    The shared L/R analysers run at fftSize 256 (~172 Hz/bin), too coarse
  //    for the bass octaves (everything below ~170 Hz collapses into one
  //    bin). So this mode lazily hangs its OWN 2048-pt stereo pair off the
  //    existing splitter — the same trick the waveform's long window uses.
  //    It's guarded by audio-context identity, so it rebuilds cleanly on a
  //    track change and touches nothing in the shared graph or other modes.
  //    The three Neon block modes borrow the very same pipeline (see
  //    drawNeonBlocks) so they play along with the music the same way.
  // ══════════════════════════════════════════════════════════════════
  var RTA_N  = 30;
  var RTA_FC = [25,31.5,40,50,63,80,100,125,160,200,250,315,400,500,630,
                800,1000,1250,1600,2000,2500,3150,4000,5000,6300,8000,
                10000,12500,16000,20000];               // ISO 1/3-octave centres
  var RTA_OCT = { 1:"31.5",4:"63",7:"125",10:"250",13:"500",
                  16:"1k",19:"2k",22:"4k",25:"8k",28:"16k" };  // octave anchors
  var RTA_H = 9, RTA_G = 3;                              // LED cell height + gap (px)

  // Neon block modes: 12 log-spaced centres, ~40 Hz .. 16 kHz (a coarse
  // one-octave analyser). Same source + ballistics as the RTA, but drawn in
  // the existing 12-band left/right neon look.
  var NEON_N  = 12;
  var NEON_FC = (function(){ var a=[], lo=40, hi=16000, i;
    for (i=0;i<NEON_N;i++) a.push(lo*Math.pow(hi/lo, i/(NEON_N-1)));
    return a; })();

  var RTA_LOOKS = {
    rtanippon: {
      zone: function(f){ return f>0.82 ? "#ff4d4d" : f>0.55 ? "#ffc233" : "#37d67a"; },
      hi:   function(f){ return f>0.82 ? "#ffd0d0" : f>0.55 ? "#ffe9b0" : "#c8f7dd"; },
      glow: function(f){ return f>0.82 ? "#ff5a5a" : f>0.55 ? "#ffcf4d" : "#4ee08c"; },
      cap: "#ffffff", off: "rgba(255,255,255,0.045)", tag: "#5f9bea"
    },
    rtaesd: {
      zone: function(f){ return f>0.80 ? "#eaf6ff" : f>0.46 ? "#4ad8fc" : "#3b74e6"; },
      hi:   function(f){ return f>0.80 ? "#ffffff" : f>0.46 ? "#b9f0ff" : "#a9c4ff"; },
      glow: function(f){ return f>0.80 ? "#eaf6ff" : f>0.46 ? "#4ad8fc" : "#5f9bea"; },
      cap: "#ffffff", off: "rgba(120,170,255,0.05)", tag: "#5f9bea"
    }
  };

  // (Re)build the dedicated high-res stereo pair. Self-contained: reads only
  // the existing splitter + silent sink, adds only S.rta* state. Rebuilds
  // whenever the audio context changes (new track / restart). Shared by the
  // RTA modes and the Neon block modes.
  function rtaAnalysers() {
    if (S.rtaCtx === S.audioCtx && S.rtaL && S.rtaR) return true;
    S.rtaCtx = S.audioCtx; S.rtaL = null; S.rtaR = null;
    var ctx = S.audioCtx;
    if (!ctx || !S.splitter || !S.silentGain) return false;
    try {
      var a = ctx.createAnalyser();
      var b = ctx.createAnalyser();
      // 2048-pt window for real low-end resolution; a snappier smoothing than
      // the meters so it reads lively and classic, not sluggish.
      a.fftSize = 2048; b.fftSize = 2048;
      a.smoothingTimeConstant = 0.72; b.smoothingTimeConstant = 0.72;
      a.minDecibels = -90; a.maxDecibels = -10;
      b.minDecibels = -90; b.maxDecibels = -10;
      S.splitter.connect(a, 0); S.splitter.connect(b, 1);
      a.connect(S.silentGain);  b.connect(S.silentGain);
      S.rtaL = a; S.rtaR = b;
    } catch (e) { S.rtaL = null; S.rtaR = null; return false; }
    return true;
  }

  // Fill bL/bR with the freshest spectrum from the hi-res pair (no frame
  // averaging), honouring the silence gate. Falls back to the coarse shared
  // analysers if the pair can't be built. Returns { bL, bR, n, binHz }.
  function rtaSample() {
    if (rtaAnalysers()) {
      var aL = S.rtaL, aR = S.rtaR, n = aL.frequencyBinCount;
      if (!S.rtaBL || S.rtaBL.length !== n) { S.rtaBL = new Uint8Array(n); S.rtaBR = new Uint8Array(n); }
      aL.getByteFrequencyData(S.rtaBL); aR.getByteFrequencyData(S.rtaBR);
      if (silent()) { zeroF(S.rtaBL); zeroF(S.rtaBR); }
      return { bL:S.rtaBL, bR:S.rtaBR, n:n, binHz:(S.audioCtx?S.audioCtx.sampleRate:44100)/2048 };
    }
    var dL = fbuf(0), dR = fbuf(1);
    freqAvg(S.analyserL, dL, 0); freqAvg(S.analyserR, dR, 1);
    return { bL:dL, bR:dR, n:dL.length, binHz:(S.audioCtx?S.audioCtx.sampleRate:44100)/256 };
  }

  // Average FFT magnitude across the 1/3-octave band centred on fc.
  function rtaBand(bins, fc, binHz, n) {
    var b0 = Math.floor((fc * 0.8909) / binHz);         // fc / 2^(1/6)
    var b1 = Math.floor((fc * 1.1225) / binHz);         // fc * 2^(1/6)
    if (b0 < 1) b0 = 1;                                 // skip DC bin
    if (b1 >= n) b1 = n - 1;
    if (b1 <= b0) {                                      // narrow (low) band: interpolate at fc
      var cpos = fc / binHz;
      var i0 = Math.max(1, Math.min(n - 2, Math.floor(cpos)));
      return bins[i0] + (bins[i0 + 1] - bins[i0]) * (cpos - i0);
    }
    var s = 0, c = 0;                                    // wide (high) band: average whole bins
    for (var k = b0; k <= b1; k++) { s += bins[k]; c++; }
    return c ? s / c : 0;
  }
  // One 30-band deck filling [y0, y0+h]. Returns its top/base for the grid.
  function rtaDeck(x, L, y0, h, vals, pks, padL, cellW, bw, unit) {
    var base = y0 + h;
    var nSeg = Math.max(6, Math.floor((h - 2) / unit));
    for (var b = 0; b < RTA_N; b++) {
      var px  = padL + b * cellW + 2;
      var lit = Math.round(vals[b] * nSeg), pkSeg = Math.round(pks[b] * nSeg);
      var tipY = -1, tipF = 0;
      for (var seg = 0; seg < nSeg; seg++) {
        var f  = nSeg > 1 ? seg / (nSeg - 1) : 0;
        var yy = base - (seg + 1) * unit + RTA_G;
        x.beginPath();
        if (x.roundRect) x.roundRect(px, yy, bw, RTA_H, 2); else x.rect(px, yy, bw, RTA_H);
        if (seg < lit) {
          x.fillStyle = L.zone(f); x.fill();
          x.fillStyle = "rgba(255,255,255,0.16)"; x.fillRect(px + 1, yy + 1, bw - 2, 1.5);
          tipY = yy; tipF = f;
        } else {
          x.fillStyle = L.off; x.fill();
        }
      }
      if (tipY >= 0) {                                  // hot-tip glow (one per column)
        x.save(); x.shadowColor = L.glow(tipF); x.shadowBlur = 12; x.fillStyle = L.hi(tipF);
        x.beginPath();
        if (x.roundRect) x.roundRect(px, tipY, bw, RTA_H, 2); else x.rect(px, tipY, bw, RTA_H);
        x.fill(); x.restore();
      }
      if (pks[b] > 0.03 && pkSeg < nSeg) {              // peak-hold cap
        var py = base - (pkSeg + 1) * unit + RTA_G, ch = Math.max(2, RTA_H - 4);
        x.save(); x.shadowColor = L.cap; x.shadowBlur = 8; x.fillStyle = L.cap;
        x.beginPath();
        if (x.roundRect) x.roundRect(px, py, bw, ch, 1); else x.rect(px, py, bw, ch);
        x.fill(); x.restore();
      }
    }
    return { base: base, top: y0 };
  }

  function rtaGrid(x, geo, padL, cellW) {
    x.save(); x.strokeStyle = "rgba(255,255,255,0.06)"; x.lineWidth = 1;
    for (var k in RTA_OCT) {
      var gx = padL + (+k) * cellW + cellW / 2;
      x.beginPath(); x.moveTo(gx, geo.top); x.lineTo(gx, geo.base); x.stroke();
    }
    x.restore();
  }

  function drawRTA(mode) {
    var x = ctx2d, W = canvas.width, H = canvas.height;
    x.clearRect(0, 0, W, H);
    if (!S.rtaVL) {
      S.rtaVL  = new Float32Array(RTA_N); S.rtaVR  = new Float32Array(RTA_N);
      S.rtaPkL = new Float32Array(RTA_N); S.rtaPkR = new Float32Array(RTA_N);
    }

    var smp = rtaSample(), bL = smp.bL, bR = smp.bR, n = smp.n, binHz = smp.binHz;

    // ── octave-band levels + fast-attack / gentle-release + peak hold ──
    var hasSig = false;
    for (var i = 0; i < RTA_N; i++) {
      var g  = 1 + (i / (RTA_N - 1));                   // mild HF lift (music tilts down up top)
      var tl = Math.min(1, rtaBand(bL, RTA_FC[i], binHz, n) / 255 * g);
      var tr = Math.min(1, rtaBand(bR, RTA_FC[i], binHz, n) / 255 * g);
      if (tl > 0.01 || tr > 0.01) hasSig = true;
      var cl = S.rtaVL[i]; S.rtaVL[i] = cl + (tl - cl) * (tl > cl ? 0.6 : 0.16);
      var cr = S.rtaVR[i]; S.rtaVR[i] = cr + (tr - cr) * (tr > cr ? 0.6 : 0.16);
      if (S.rtaVL[i] >= S.rtaPkL[i]) S.rtaPkL[i] = S.rtaVL[i]; else S.rtaPkL[i] = Math.max(0, S.rtaPkL[i] - 0.010);
      if (S.rtaVR[i] >= S.rtaPkR[i]) S.rtaPkR[i] = S.rtaVR[i]; else S.rtaPkR[i] = Math.max(0, S.rtaPkR[i] - 0.010);
    }
    S.hasSig = hasSig;

    // ── layout: two stacked decks, octave grid, Hz labels, L/R tags ──
    var L = RTA_LOOKS[mode] || RTA_LOOKS.rtanippon;
    var labelH = 16, gap = 10, usable = H - labelH, panelH = (usable - gap) / 2;
    var padL = 24, padR = 6, cellW = (W - padL - padR) / RTA_N;
    var bw = Math.max(3, cellW - 4), unit = RTA_H + RTA_G;

    var gT = rtaDeck(x, L, 2, panelH, S.rtaVL, S.rtaPkL, padL, cellW, bw, unit);
    rtaGrid(x, gT, padL, cellW);
    var gB = rtaDeck(x, L, 2 + panelH + gap, panelH, S.rtaVR, S.rtaPkR, padL, cellW, bw, unit);
    rtaGrid(x, gB, padL, cellW);

    x.save();
    x.fillStyle = "rgba(207,214,228,0.55)"; x.font = "10px sans-serif"; x.textAlign = "center";
    for (var kk in RTA_OCT) {
      var gx = padL + (+kk) * cellW + cellW / 2;
      x.fillText(RTA_OCT[kk], gx, gB.base + 13);
    }
    x.textAlign = "left";
    x.fillStyle = "rgba(207,214,228,0.45)"; x.fillText("Hz", 4, gB.base + 13);
    x.fillStyle = L.tag; x.font = "600 11px sans-serif";
    x.fillText("L", 6, 12); x.fillText("R", 6, 2 + panelH + gap + 10);
    x.restore();
  }

  function rrect(x, px, py, w, h, r) {
    x.beginPath();
    if (x.roundRect) x.roundRect(px, py, w, h, [r, r, 0, 0]);
    else x.rect(px, py, w, h);
    x.fill();
  }

  function barColour(mode, i, used, v, base, H) {
    var g;
    if (mode === "blue") {
      g = gget("bar:blue"); if (g) return g;
      g = ctx2d.createLinearGradient(0, base, 0, 0);
      g.addColorStop(0, "#1a5bbf"); g.addColorStop(0.5, "#266ade");
      g.addColorStop(0.8, "#5ba3ff"); g.addColorStop(1, "#ffffff"); return gput("bar:blue", g);
    }
    if (mode === "fire") {
      g = gget("bar:fire"); if (g) return g;
      g = ctx2d.createLinearGradient(0, base, 0, 0);
      g.addColorStop(0, "#7a1500"); g.addColorStop(0.45, "#e23a00");
      g.addColorStop(0.78, "#ff9d2e"); g.addColorStop(1, "#ffe9a8"); return gput("bar:fire", g);
    }
    if (mode === "prism") { return "hsl(" + (240 - (i / (used - 1)) * 240) + ",92%,56%)"; }
    if (mode === "ice") {
      g = gget("bar:ice"); if (g) return g;
      g = ctx2d.createLinearGradient(0, base, 0, 0);
      g.addColorStop(0, "#003f6b"); g.addColorStop(0.5, "#00aadd");
      g.addColorStop(0.85, "#a8eeff"); g.addColorStop(1, "#ffffff"); return gput("bar:ice", g);
    }
    if (mode === "sunset") {
      g = gget("bar:sunset"); if (g) return g;
      g = ctx2d.createLinearGradient(0, base, 0, 0);
      g.addColorStop(0, "#1a0030"); g.addColorStop(0.4, "#8a1060");
      g.addColorStop(0.75, "#f05020"); g.addColorStop(1, "#ffd040"); return gput("bar:sunset", g);
    }
    if (mode === "pulse") {
      g = ctx2d.createLinearGradient(0, base, 0, 0);
      g.addColorStop(0, "hsl(" + (S.pulseHue % 360) + ",80%,35%)");
      g.addColorStop(1, "hsl(" + ((S.pulseHue + 60) % 360) + ",90%,70%)"); return g;
    }
    if (mode === "plasma") { return "hsl(" + ((i / used * 300 + S.plasmaT * 60) % 360) + ",90%,58%)"; }
    return "#5ba3ff";
  }

  // ── Neon block spectrums ──────────────────────────────────────────
  // The Neon Blue ladder turned upright: wide bars, each a stack of wide
  // rounded segment blocks (wider than tall) filling bottom to top.
  var NBH = 11, NBG = 4, NBR = 4;  // segment height (short), gap, corner radius

  function neonBlockCol(mode, i, used, frac) {
    if (mode === "nblue")  return frac > 0.85 ? "#ff4488" : frac > 0.62 ? "#44ddff" : "#0099ff";
    if (mode === "ngreen") return frac > 0.85 ? "#ffdd00" : frac > 0.62 ? "#00ffaa" : "#00cc55";
    if (mode === "nmulti") return "hsl(" + Math.round(((i / used) * 280 + S.plasmaT * 20) % 360) + ",100%,58%)";
    return "#0099ff";
  }

  function drawNeonCol(bx, bw, v, pk, H, i, used, mode) {
    var unit = NBH + NBG;
    var nSegs = Math.floor((H - 6) / unit);
    var litSegs = Math.round(v * nSegs);
    var pkSeg   = Math.round(pk * nSegs);

    for (var s = 0; s < nSegs; s++) {
      var by   = H - 6 - (s + 1) * unit + NBG;
      var frac = s / nSegs;
      var col  = neonBlockCol(mode, i, used, frac);
      var on   = s < litSegs;

      ctx2d.beginPath();
      if (ctx2d.roundRect) ctx2d.roundRect(bx, by, bw, NBH, NBR);
      else ctx2d.rect(bx, by, bw, NBH);

      if (on) {
        ctx2d.fillStyle = col; ctx2d.fill();
        ctx2d.save();
        ctx2d.globalAlpha = 0.5;
        ctx2d.shadowColor = col; ctx2d.shadowBlur = 10;
        ctx2d.fillStyle = col;
        ctx2d.beginPath();
        if (ctx2d.roundRect) ctx2d.roundRect(bx, by, bw, NBH, NBR);
        else ctx2d.rect(bx, by, bw, NBH);
        ctx2d.fill();
        ctx2d.restore();
      } else {
        ctx2d.fillStyle = "rgba(255,255,255,0.05)"; ctx2d.fill();
      }

      if (s === pkSeg && pk > 0.03) {
        ctx2d.save();
        ctx2d.shadowColor = col; ctx2d.shadowBlur = 16;
        ctx2d.fillStyle = "rgba(255,255,255,0.95)";
        ctx2d.beginPath();
        if (ctx2d.roundRect) ctx2d.roundRect(bx, by, bw, NBH, NBR);
        else ctx2d.rect(bx, by, bw, NBH);
        ctx2d.fill();
        ctx2d.restore();
      }
    }
  }

  function drawNeonBlocks(mode) {
    var x = ctx2d, W = canvas.width, H = canvas.height;
    x.clearRect(0, 0, W, H);
    S.plasmaT = (S.plasmaT || 0) + 0.03;

    // ── data: same lively pipeline as the ESD RTA ──────────────────────
    //   Full-spectrum log bands off the shared hi-res pair, no frame
    //   averaging, fast-attack / gentle-release. The LOOK is unchanged:
    //   12 bands, mirrored L/R, same block geometry + palettes below.
    if (!S.neonVL) {
      S.neonVL  = new Float32Array(NEON_N); S.neonVR  = new Float32Array(NEON_N);
      S.neonPkL = new Float32Array(NEON_N); S.neonPkR = new Float32Array(NEON_N);
    }
    var smp = rtaSample(), bL = smp.bL, bR = smp.bR, n = smp.n, binHz = smp.binHz;

    var GAP = 8, CG = 6, cx = W / 2;
    var used = NEON_N;
    var bw = Math.max(20, (cx - CG - GAP * used) / used);
    var hasSig = false;

    for (var i = 0; i < used; i++) {
      var g  = 1 + (i / (used - 1));                    // mild HF lift, as ESD
      var tl = Math.min(1, rtaBand(bL, NEON_FC[i], binHz, n) / 255 * g);
      var tr = Math.min(1, rtaBand(bR, NEON_FC[i], binHz, n) / 255 * g);
      if (tl > 0.01 || tr > 0.01) hasSig = true;

      var cl = S.neonVL[i]; S.neonVL[i] = cl + (tl - cl) * (tl > cl ? 0.6 : 0.16);
      var cr = S.neonVR[i]; S.neonVR[i] = cr + (tr - cr) * (tr > cr ? 0.6 : 0.16);
      if (S.neonVL[i] >= S.neonPkL[i]) S.neonPkL[i] = S.neonVL[i]; else S.neonPkL[i] = Math.max(0, S.neonPkL[i] - 0.010);
      if (S.neonVR[i] >= S.neonPkR[i]) S.neonPkR[i] = S.neonVR[i]; else S.neonPkR[i] = Math.max(0, S.neonPkR[i] - 0.010);

      var xR = cx + CG + i * (bw + GAP);
      var xL = cx - CG - bw - i * (bw + GAP);

      drawNeonCol(xR, bw, S.neonVR[i], S.neonPkR[i], H, i, used, mode);
      drawNeonCol(xL, bw, S.neonVL[i], S.neonPkL[i], H, i, used, mode);
    }
    S.hasSig = hasSig;
  }

  // ── Radial Burst: spectrum wrapped into a circle ─────────────────
  function drawRadial() {
    var x = ctx2d, W = canvas.width, H = canvas.height;
    var dL = fbuf(0);
    var dR = fbuf(1);
    freqAvg(S.analyserL, dL, 0);
    freqAvg(S.analyserR, dR, 1);
    x.clearRect(0, 0, W, H);
    S.plasmaT = (S.plasmaT || 0) + 0.02;

    var cx = W / 2, cy = H / 2;
    var R = Math.min(W, H) * 0.5;
    var inner = R * 0.24, maxLen = R * 0.72;   // peaks reach ~0.96 of the radius
    var used = Math.min(48, dL.length), hasSig = false;
    x.lineCap = "round";

    for (var i = 0; i < used; i++) {
      // alternate L then R around the circle for a stereo feel
      var v = ((i % 2 === 0) ? dL[i] : dR[i]) / 255;
      if (v > 0.01) hasSig = true;
      v = Math.pow(v, 0.7);   // perceptual boost so normal levels fill the circle
      if (v >= S.pkL[i]) S.pkL[i] = v; else S.pkL[i] = Math.max(0, S.pkL[i] - 0.02);

      var ang = (i / used) * Math.PI * 2 - Math.PI / 2;
      var len = inner + v * maxLen;
      var hue = ((i / used) * 280 + S.plasmaT * 30) % 360;
      var col = "hsl(" + Math.round(hue) + ",100%,58%)";

      x.strokeStyle = col; x.lineWidth = 4;
      x.shadowColor = col; x.shadowBlur = 12;
      x.beginPath();
      x.moveTo(cx + Math.cos(ang) * inner, cy + Math.sin(ang) * inner);
      x.lineTo(cx + Math.cos(ang) * len,   cy + Math.sin(ang) * len);
      x.stroke();

      var pl = inner + S.pkL[i] * maxLen;
      x.shadowBlur = 12; x.fillStyle = "#ffffff";
      x.beginPath();
      x.arc(cx + Math.cos(ang) * pl, cy + Math.sin(ang) * pl, 2.5, 0, Math.PI * 2);
      x.fill();
    }
    x.shadowBlur = 0; x.lineCap = "butt";
    x.strokeStyle = "rgba(255,255,255,0.15)"; x.lineWidth = 1;
    x.beginPath(); x.arc(cx, cy, inner - 3, 0, Math.PI * 2); x.stroke();
    S.hasSig = hasSig;
  }

  // ── Dot Matrix: LED dot-panel, columns light bottom-up ───────────
  function drawMatrix() {
    var x = ctx2d, W = canvas.width, H = canvas.height;
    var dL = fbuf(0);
    var dR = fbuf(1);
    freqAvg(S.analyserL, dL, 0);
    freqAvg(S.analyserR, dR, 1);
    x.clearRect(0, 0, W, H);

    var cols = 40, rows = 14;
    var cw = W / cols, ch = H / rows;
    var dotR = Math.min(cw, ch) * 0.32;
    var used = Math.min(cols, dL.length), hasSig = false;

    for (var c = 0; c < cols; c++) {
      var bin = Math.floor(c / cols * used);
      var v = (dL[bin] + dR[bin]) / 510;
      if (v > 0.01) hasSig = true;
      var lit = Math.round(v * rows);
      for (var r = 0; r < rows; r++) {
        var fromBottom = rows - r;
        var frac = fromBottom / rows;
        var on = fromBottom <= lit;
        var px = c * cw + cw / 2, py = r * ch + ch / 2;
        var col = frac > 0.8 ? "#ff3366" : frac > 0.55 ? "#ffcc00" : "#00e0ff";
        if (on) {
          x.fillStyle = col; x.shadowColor = col; x.shadowBlur = 8;
          x.beginPath(); x.arc(px, py, dotR, 0, Math.PI * 2); x.fill();
        } else {
          x.shadowBlur = 0; x.fillStyle = "rgba(255,255,255,0.05)";
          x.beginPath(); x.arc(px, py, dotR * 0.65, 0, Math.PI * 2); x.fill();
        }
      }
    }
    x.shadowBlur = 0;
    S.hasSig = hasSig;
  }

  // ── Waveform Ribbon: layered oscilloscope trace ──────────────────
  function drawWaveform() {
    var x = ctx2d, W = canvas.width, H = canvas.height;
    var an = S.analyserW || S.analyserL;
    var n = an.fftSize;
    if (!S.waveBuf || S.waveBuf.length !== n) S.waveBuf = new Uint8Array(n);
    var t = S.waveBuf;
    an.getByteTimeDomainData(t);
    if (silent()) zeroT(t);
    x.clearRect(0, 0, W, H);

    var cy = H / 2, hasSig = false, mid = 128;

    // trigger on a rising zero-crossing so the trace holds still instead of scrolling
    var trig = 0, lim = Math.min(n >> 1, n - 2);
    for (var k = 1; k < lim; k++) { if (t[k-1] < mid && t[k] >= mid) { trig = k; break; } }
    var span = n - trig;

    var pts = 480;
    if (!S.waveY || S.waveY.length !== pts) { S.waveY = new Float32Array(pts); for (var z = 0; z < pts; z++) S.waveY[z] = cy; }
    var sm = 0.5; // frame-to-frame smoothing: higher = calmer

    for (var p = 0; p < pts; p++) {
      var idx = trig + ((p * span / pts) | 0);
      if (idx > n - 1) idx = n - 1;
      var s = (t[idx] - 128) / 128;            // -1..1
      if (s > 0.02 || s < -0.02) hasSig = true;
      var ty = cy + s * cy * 0.82;
      S.waveY[p] = S.waveY[p] * sm + ty * (1 - sm);
    }

    for (var pass = 2; pass >= 0; pass--) {
      var alpha = [0.9, 0.5, 0.25][pass], lw = [2.5, 5, 9][pass], amp = 1 - pass * 0.18;
      x.strokeStyle = "rgba(0,210,255," + alpha + ")";
      x.lineWidth = lw; x.lineJoin = "round"; x.lineCap = "round";
      x.shadowColor = "#00d2ff"; x.shadowBlur = pass > 0 ? 14 : 6;
      x.beginPath();
      for (var q = 0; q < pts; q++) {
        var xx = q / (pts - 1) * W;
        var yy = cy + (S.waveY[q] - cy) * amp;
        if (q === 0) x.moveTo(xx, yy); else x.lineTo(xx, yy);
      }
      x.stroke();
    }
    x.shadowBlur = 0;
    S.hasSig = hasSig;
  }

  // ══════════════════════════════════════════════════════════════════
  //  LEVEL READING (time-domain RMS)
  // ══════════════════════════════════════════════════════════════════
  function readLevels() {
    var n = S.analyserL.fftSize;
    var tL = tbuf(0, n), tR = tbuf(1, n);
    S.analyserL.getByteTimeDomainData(tL);
    S.analyserR.getByteTimeDomainData(tR);
    if (silent()) { zeroT(tL); zeroT(tR); }
    var sL = 0, sR = 0, a, b;
    for (var i = 0; i < n; i++) {
      a = (tL[i] - 128) / 128; sL += a * a;
      b = (tR[i] - 128) / 128; sR += b * b;
    }
    var rL = Math.sqrt(sL / n), rR = Math.sqrt(sR / n);
    // rolling average of the last AVG_FRAMES frames (true frame averaging for meters)
    if (AVG_FRAMES > 1) {
      var h = S.lvHist || (S.lvHist = { L: [], R: [] });
      h.L.push(rL); h.R.push(rR);
      while (h.L.length > AVG_FRAMES) h.L.shift();
      while (h.R.length > AVG_FRAMES) h.R.shift();
      var aL = 0, aR = 0, m;
      for (m = 0; m < h.L.length; m++) { aL += h.L[m]; aR += h.R[m]; }
      rL = aL / h.L.length; rR = aR / h.R.length;
    }
    var kA = METER_ATK, kR = METER_REL;
    S.mL += (rL > S.mL ? kA : kR) * (rL - S.mL);
    S.mR += (rR > S.mR ? kA : kR) * (rR - S.mR);
    if (S.mL >= S.mpL) S.mpL = S.mL; else S.mpL = Math.max(0, S.mpL - 0.004);
    if (S.mR >= S.mpR) S.mpR = S.mR; else S.mpR = Math.max(0, S.mpR - 0.004);
    S.hasSig = (rL > 0.004 || rR > 0.004);
  }
  function lvlL() { return Math.min(1, S.mL  * METER_GAIN); }
  function lvlR() { return Math.min(1, S.mR  * METER_GAIN); }
  function pkL()  { return Math.min(1, S.mpL * METER_GAIN); }
  function pkR()  { return Math.min(1, S.mpR * METER_GAIN); }

  // ══════════════════════════════════════════════════════════════════
  //  LADDERS (6 styles)
  // ══════════════════════════════════════════════════════════════════
  function rr2(x, px, py, w, h, r) {
    x.beginPath();
    if (x.roundRect) x.roundRect(px, py, w, h, r);
    else x.rect(px, py, w, h);
  }

  function segRow(x, px, py, w, h, lvl, pk, colFn, glowOn) {
    var SEG = Math.max(16, Math.floor(w / 13)), gap = 3, sw = (w - gap * (SEG - 1)) / SEG;
    for (var i = 0; i < SEG; i++) {
      var frac = (i + 1) / SEG, on = frac <= lvl, col = colFn(frac, on);
      x.fillStyle = on ? col : "rgba(255,255,255,0.05)";
      var sx = px + i * (sw + gap);
      rr2(x, sx, py, sw, h, 2); x.fill();
      if (on && glowOn) {
        x.save(); x.globalAlpha = 0.4; x.shadowColor = col; x.shadowBlur = 8;
        rr2(x, sx, py, sw, h, 2); x.fill(); x.restore();
      }
      if (pk > 0 && Math.abs(frac - pk) < 0.5 / SEG) {
        x.fillStyle = "#ffffff"; rr2(x, sx, py, sw, h, 2); x.fill();
      }
    }
  }

  function ladderPair(colFn, glowOn) {
    var x = ctx2d, W = canvas.width, H = canvas.height;
    x.clearRect(0, 0, W, H);
    var padX = 34, mw = W - padX - 16, rowH = Math.min(30, H * 0.20), gap = 22;
    var yL = H / 2 - gap / 2 - rowH, yR = H / 2 + gap / 2;
    x.fillStyle = "rgba(255,255,255,0.55)"; x.font = "13px sans-serif";
    x.textBaseline = "middle"; x.textAlign = "left";
    x.fillText("L", 10, yL + rowH / 2);
    x.fillText("R", 10, yR + rowH / 2);
    segRow(x, padX, yL, mw, rowH, lvlL(), pkL(), colFn, glowOn);
    segRow(x, padX, yR, mw, rowH, lvlR(), pkR(), colFn, glowOn);
    x.textBaseline = "alphabetic";
  }

  function drawLED()        { ladderPair(function(f){ return f>0.86?"#ff4d4d":f>0.62?"#ffc233":"#36d17a"; }, true); }
  function drawAmber()      { ladderPair(function(f){ return f>0.86?"#ff5a00":f>0.62?"#ffaa00":"#cc7700"; }, true); }
  function drawNeonLadder() { ladderPair(function(f){ return f>0.86?"#ff4488":f>0.62?"#44ddff":"#0099ff"; }, true); }

  function drawGauge() {
    var x = ctx2d, W = canvas.width, H = canvas.height;
    x.clearRect(0, 0, W, H);
    var R = Math.min((W / 2) * 0.32, H * 0.38), cy = H * 0.5;
    function dial(cx, cy, frac, pk, lab) {
      var aS = Math.PI * 0.75, sw = Math.PI * 1.5;
      x.lineCap = "round"; x.lineWidth = Math.max(6, R * 0.16);
      x.strokeStyle = "rgba(255,255,255,0.10)"; x.beginPath(); x.arc(cx, cy, R, aS, aS + sw, false); x.stroke();
      var col = frac > 0.86 ? "#ff4d4d" : frac > 0.62 ? "#ffc233" : "#36d17a";
      x.strokeStyle = col; x.shadowColor = col; x.shadowBlur = 10;
      x.beginPath(); x.arc(cx, cy, R, aS, aS + sw * Math.max(0, Math.min(1, frac)), false); x.stroke(); x.shadowBlur = 0;
      x.lineCap = "butt";
      if (pk > 0) {
        var pa = aS + sw * Math.min(1, pk);
        x.strokeStyle = "#fff"; x.lineWidth = 2;
        x.beginPath(); x.moveTo(cx + Math.cos(pa) * (R - R * 0.16), cy + Math.sin(pa) * (R - R * 0.16));
        x.lineTo(cx + Math.cos(pa) * (R + R * 0.10), cy + Math.sin(pa) * (R + R * 0.10)); x.stroke();
      }
      var na = aS + sw * Math.max(0, Math.min(1, frac));
      x.strokeStyle = "rgba(255,255,255,0.85)"; x.lineWidth = 2;
      x.beginPath(); x.moveTo(cx, cy); x.lineTo(cx + Math.cos(na) * R * 0.74, cy + Math.sin(na) * R * 0.74); x.stroke();
      x.fillStyle = "rgba(255,255,255,0.85)"; x.beginPath(); x.arc(cx, cy, 3.5, 0, Math.PI * 2); x.fill();
      x.fillStyle = "rgba(255,255,255,0.6)"; x.font = "13px sans-serif"; x.textAlign = "center";
      x.fillText(lab, cx, cy + R * 0.52); x.textAlign = "left";
    }
    dial(W * 0.27, cy, lvlL(), pkL(), "L");
    dial(W * 0.73, cy, lvlR(), pkR(), "R");
  }

  function drawVUBar() {
    var x = ctx2d, W = canvas.width, H = canvas.height;
    x.clearRect(0, 0, W, H);
    var padX = 42, mw = W - padX - 16, rowH = Math.min(36, H * 0.24), gap = 28;
    var yL = H / 2 - gap / 2 - rowH, yR = H / 2 + gap / 2;
    function vuBarRow(px, py, w, h, lvl, pk) {
      x.fillStyle = "#111318"; rr2(x, px, py, w, h, 3); x.fill();
      var bw = Math.max(0, lvl * w);
      if (bw > 0) {
        var g = x.createLinearGradient(px, 0, px + w, 0);
        g.addColorStop(0, "#1a6a2a"); g.addColorStop(0.62, "#2ab040");
        g.addColorStop(0.75, "#e0a010"); g.addColorStop(0.86, "#e05010"); g.addColorStop(1, "#cc1010");
        x.fillStyle = g; rr2(x, px, py, bw, h, 3); x.fill();
      }
      var marks = [0.18, 0.45, 0.62, 0.78, 0.92], mLabels = ["-20", "-10", "-5", "0", "+3"];
      x.strokeStyle = "rgba(255,255,255,0.35)"; x.lineWidth = 1;
      for (var mi = 0; mi < marks.length; mi++) {
        var mx = px + marks[mi] * w;
        x.beginPath(); x.moveTo(mx, py); x.lineTo(mx, py + h); x.stroke();
        x.fillStyle = "rgba(255,255,255,0.5)"; x.font = "9px sans-serif";
        x.textAlign = "center"; x.fillText(mLabels[mi], mx, py - 3);
      }
      if (pk > 0) { x.fillStyle = "#ffffff"; x.fillRect(px + Math.min(1, pk) * w - 2, py, 2, h); }
    }
    x.fillStyle = "rgba(255,255,255,0.55)"; x.font = "13px sans-serif"; x.textBaseline = "middle"; x.textAlign = "left";
    x.fillText("L", 12, yL + rowH / 2); x.fillText("R", 12, yR + rowH / 2);
    vuBarRow(padX, yL, mw, rowH, lvlL(), pkL());
    vuBarRow(padX, yR, mw, rowH, lvlR(), pkR());
    x.textBaseline = "alphabetic"; x.textAlign = "left";
  }

  // ── Mirror ladder: segments light from the CENTRE outward to both ──
  //  ends (louder pushes toward the red edges) instead of left-to-right.
  function mirrorRow(x, px, py, w, h, lvl, pk) {
    var HALF = 10, cx = px + w / 2, gap = 3, sw = (w / 2 - gap * HALF) / HALF;
    for (var i = 0; i < HALF; i++) {
      var frac = (i + 1) / HALF, on = frac <= lvl;
      var col = frac > 0.86 ? "#ff4d4d" : frac > 0.62 ? "#ffc233" : "#36d17a";
      var xr = cx + gap / 2 + i * (sw + gap);
      var xl = cx - gap / 2 - sw - i * (sw + gap);
      x.fillStyle = on ? col : "rgba(255,255,255,0.05)";
      rr2(x, xr, py, sw, h, 2); x.fill(); rr2(x, xl, py, sw, h, 2); x.fill();
      if (on) {
        x.save(); x.globalAlpha = 0.4; x.shadowColor = col; x.shadowBlur = 8;
        rr2(x, xr, py, sw, h, 2); x.fill(); rr2(x, xl, py, sw, h, 2); x.fill(); x.restore();
      }
      if (pk > 0 && Math.abs(frac - pk) < 0.5 / HALF) {
        x.fillStyle = "#ffffff"; rr2(x, xr, py, sw, h, 2); x.fill(); rr2(x, xl, py, sw, h, 2); x.fill();
      }
    }
  }
  function drawMirrorLadder() {
    var x = ctx2d, W = canvas.width, H = canvas.height;
    x.clearRect(0, 0, W, H);
    var padX = 34, mw = W - padX - 16, rowH = Math.min(30, H * 0.20), gap = 22;
    var yL = H / 2 - gap / 2 - rowH, yR = H / 2 + gap / 2;
    x.fillStyle = "rgba(255,255,255,0.55)"; x.font = "13px sans-serif";
    x.textBaseline = "middle"; x.textAlign = "left";
    x.fillText("L", 10, yL + rowH / 2); x.fillText("R", 10, yR + rowH / 2);
    mirrorRow(x, padX, yL, mw, rowH, lvlL(), pkL());
    mirrorRow(x, padX, yR, mw, rowH, lvlR(), pkR());
    x.textBaseline = "alphabetic";
  }

  // ── Dots ladder: a row of round LED dots instead of rectangular ──
  //  segments; green/amber/red with a white peak dot.
  function dotRow(x, px, cy, w, lvl, pk) {
    var N = Math.max(14, Math.floor(w / 22)), gap = w / (N - 1), r = Math.min(7, gap * 0.32);
    for (var i = 0; i < N; i++) {
      var frac = (i + 1) / N, on = frac <= lvl;
      var col = frac > 0.86 ? "#ff4d4d" : frac > 0.62 ? "#ffc233" : "#36d17a";
      var dx = px + i * gap;
      x.beginPath(); x.arc(dx, cy, r, 0, 6.2832);
      x.fillStyle = on ? col : "rgba(255,255,255,0.06)"; x.fill();
      if (on) {
        x.save(); x.globalAlpha = 0.5; x.shadowColor = col; x.shadowBlur = 9;
        x.beginPath(); x.arc(dx, cy, r, 0, 6.2832); x.fill(); x.restore();
      }
      if (pk > 0 && Math.abs(frac - pk) < 0.5 / N) {
        x.fillStyle = "#ffffff"; x.beginPath(); x.arc(dx, cy, r, 0, 6.2832); x.fill();
      }
    }
  }
  function drawDotLadder() {
    var x = ctx2d, W = canvas.width, H = canvas.height;
    x.clearRect(0, 0, W, H);
    var padX = 34, mw = W - padX - 16, gap = 22, rowH = Math.min(30, H * 0.20);
    var yL = H / 2 - gap / 2 - rowH, yR = H / 2 + gap / 2;
    x.fillStyle = "rgba(255,255,255,0.55)"; x.font = "13px sans-serif";
    x.textBaseline = "middle"; x.textAlign = "left";
    x.fillText("L", 10, yL + rowH / 2); x.fillText("R", 10, yR + rowH / 2);
    dotRow(x, padX, yL + rowH / 2, mw, lvlL(), pkL());
    dotRow(x, padX, yR + rowH / 2, mw, lvlR(), pkR());
    x.textBaseline = "alphabetic";
  }

  // ══════════════════════════════════════════════════════════════════
  //  PREMIUM LADDERS (Halo · Tach · Blue VU · Studio Dial · Precision PPM)
  // ══════════════════════════════════════════════════════════════════
  function zoneC(f){ return f > 0.86 ? "#ff5a5a" : f > 0.62 ? "#ffbe3d" : "#34d27a"; }

  // ── colour ramps + shared dial helpers (Tach recolour / Studio II / EV Pulse) ──
  function lerpN(a, b, t){ return a + (b - a) * t; }
  function mixC(c1, c2, t){ return [Math.round(lerpN(c1[0],c2[0],t)), Math.round(lerpN(c1[1],c2[1],t)), Math.round(lerpN(c1[2],c2[2],t))]; }
  function rgbC(c){ return "rgb(" + c[0] + "," + c[1] + "," + c[2] + ")"; }
  function rgbaC(c, a){ return "rgba(" + c[0] + "," + c[1] + "," + c[2] + "," + a + ")"; }
  var TACH_LO = [0,255,156], TACH_MID = [0,229,255], TACH_HI = [74,160,255];   // green -> cyan -> blue
  function tealZone(f){ return f < 0.6 ? mixC(TACH_LO, TACH_MID, f/0.6) : mixC(TACH_MID, TACH_HI, (f-0.6)/0.4); }
  var EVC_G = [46,224,106], EVC_A = [255,194,58], EVC_R = [255,59,48];          // green -> amber -> red
  function evCol(f){ return f < 0.5 ? mixC(EVC_G, EVC_A, f/0.5) : mixC(EVC_A, EVC_R, (f-0.5)/0.5); }

  function fullBevel(x, cx, cy, R) {
    var TAU = Math.PI * 2, bz = R * 1.18, lw = R * 0.16;
    x.lineWidth = lw; x.lineCap = "butt";
    x.strokeStyle = "#2c2f35"; x.beginPath(); x.arc(cx, cy, bz, 0, TAU); x.stroke();
    x.strokeStyle = "rgba(150,160,175,0.55)"; x.lineWidth = lw * 0.6;
    x.beginPath(); x.arc(cx, cy, bz, Math.PI * 1.12, Math.PI * 1.88); x.stroke();
    x.strokeStyle = "rgba(0,0,0,0.55)"; x.beginPath(); x.arc(cx, cy, bz, Math.PI * 0.12, Math.PI * 0.88); x.stroke();
    x.lineWidth = 1.2; x.strokeStyle = "rgba(255,255,255,0.14)";
    x.beginPath(); x.arc(cx, cy, bz - lw * 0.5, 0, TAU); x.stroke();
  }
  function faceGlass(x, cx, cy, R) {
    var fg = x.createRadialGradient(cx - R * 0.3, cy - R * 0.3, R * 0.1, cx, cy, R * 1.05);
    fg.addColorStop(0, "#202329"); fg.addColorStop(1, "#0a0b0d");
    x.fillStyle = fg; x.beginPath(); x.arc(cx, cy, R * 1.05, 0, Math.PI * 2); x.fill();
  }
  function sheenGlass(x, cx, cy, R) {
    var TAU = Math.PI * 2;
    x.save(); x.beginPath(); x.arc(cx, cy, R * 1.05, 0, TAU); x.clip();
    var sgr = x.createLinearGradient(cx - R, cy - R, cx, cy);
    sgr.addColorStop(0, "rgba(255,255,255,0.16)"); sgr.addColorStop(1, "rgba(255,255,255,0)");
    x.fillStyle = sgr; x.beginPath(); x.arc(cx, cy - R * 0.3, R * 0.85, Math.PI, TAU); x.fill(); x.restore();
  }
  function hubDot(x, cx, cy) {
    var hg = x.createRadialGradient(cx - 2, cy - 2, 1, cx, cy, 7);
    hg.addColorStop(0, "#dfe6ef"); hg.addColorStop(1, "#6b7079");
    x.fillStyle = hg; x.beginPath(); x.arc(cx, cy, 6, 0, Math.PI * 2); x.fill();
  }
  function readoutBox(x, cx, cy, R, txt, col) {
    rrp3(x, cx - 19, cy + R * 0.42, 38, 15, 3); x.fillStyle = "#060808"; x.fill();
    x.strokeStyle = "rgba(255,255,255,0.12)"; x.lineWidth = 1; x.stroke();
    x.fillStyle = col; x.font = "10px ui-monospace,monospace"; x.textAlign = "center";
    x.fillText(txt, cx, cy + R * 0.42 + 11);
  }
  function rrp3(x, px, py, w, h, r) {
    r = Math.min(r, w / 2, h / 2);
    x.beginPath(); x.moveTo(px + r, py);
    x.arcTo(px + w, py, px + w, py + h, r);
    x.arcTo(px + w, py + h, px, py + h, r);
    x.arcTo(px, py + h, px, py, r);
    x.arcTo(px, py, px + w, py, r); x.closePath();
  }
  function ndl(x, cx, cy, a, len, bw, tail, col) {
    var ux = Math.cos(a), uy = Math.sin(a), wx = -uy, wy = ux;
    x.fillStyle = col; x.beginPath();
    x.moveTo(cx + ux * len, cy + uy * len);
    x.lineTo(cx + wx * bw, cy + wy * bw);
    x.lineTo(cx - ux * tail + wx * bw * 0.6, cy - uy * tail + wy * bw * 0.6);
    x.lineTo(cx - ux * tail - wx * bw * 0.6, cy - uy * tail - wy * bw * 0.6);
    x.lineTo(cx - wx * bw, cy - wy * bw); x.closePath(); x.fill();
  }
  function dbS(f) {
    var d = 20 * Math.log(Math.max(0.0001, f)) / Math.LN10;
    if (d < -60) d = -60;
    return (d > 0 ? "+" : "") + d.toFixed(1);
  }

  function drawHalo() {
    var x = ctx2d, W = canvas.width, H = canvas.height, TAU = Math.PI * 2;
    x.clearRect(0, 0, W, H);
    var R = Math.min((W / 2) * 0.34, H * 0.42), cy = H * 0.5, AS = Math.PI * 0.75, SW = Math.PI * 1.5;
    function d(cx, frac, pk, lab) {
      x.lineCap = "round"; x.lineWidth = Math.max(9, R * 0.24);
      x.strokeStyle = "rgba(255,255,255,0.07)"; x.beginPath(); x.arc(cx, cy, R, AS, AS + SW); x.stroke();
      var c = zoneC(frac); x.strokeStyle = c; x.shadowColor = c; x.shadowBlur = 8 + 14 * frac;
      x.beginPath(); x.arc(cx, cy, R, AS, AS + SW * frac); x.stroke(); x.shadowBlur = 0;
      x.lineWidth = Math.max(2, R * 0.05); x.strokeStyle = "rgba(255,255,255,0.06)";
      x.beginPath(); x.arc(cx, cy, R * 0.78, AS, AS + SW * frac); x.stroke();
      x.lineWidth = 1; x.strokeStyle = "rgba(255,255,255,0.10)";
      x.beginPath(); x.arc(cx, cy, R * 1.20, AS, AS + SW); x.stroke();
      if (pk > 0) {
        var pa = AS + SW * Math.min(1, pk); x.fillStyle = "#fff"; x.shadowColor = "#fff"; x.shadowBlur = 8;
        x.beginPath(); x.arc(cx + Math.cos(pa) * R * 1.20, cy + Math.sin(pa) * R * 1.20, 3, 0, TAU); x.fill(); x.shadowBlur = 0;
      }
      x.lineCap = "butt";
      x.fillStyle = "rgba(255,255,255,0.9)"; x.font = "600 19px sans-serif"; x.textAlign = "center"; x.textBaseline = "middle";
      x.fillText(lab, cx, cy); x.textBaseline = "alphabetic";
    }
    d(W * 0.27, lvlL(), pkL(), "L"); d(W * 0.73, lvlR(), pkR(), "R");
  }

  function drawTach() {
    var x = ctx2d, W = canvas.width, H = canvas.height, TAU = Math.PI * 2;
    x.clearRect(0, 0, W, H);
    var R = Math.min((W / 2) * 0.34, H * 0.40), cy = H * 0.66, aS = Math.PI, sw = Math.PI;
    function d(cx, frac, pk, lab) {
      x.lineCap = "round"; x.lineWidth = Math.max(7, R * 0.18);
      x.strokeStyle = "rgba(0,229,255,0.09)"; x.beginPath(); x.arc(cx, cy, R, aS, aS + sw); x.stroke();
      x.strokeStyle = "rgba(0,255,210,0.28)"; x.beginPath(); x.arc(cx, cy, R, aS + sw * 0.82, aS + sw); x.stroke();
      var c = rgbC(tealZone(frac)); x.strokeStyle = c; x.shadowColor = c; x.shadowBlur = 11;
      x.beginPath(); x.arc(cx, cy, R, aS, aS + sw * frac); x.stroke(); x.shadowBlur = 0; x.lineCap = "butt";
      x.fillStyle = "rgba(220,235,245,0.55)"; x.font = "9px sans-serif"; x.textAlign = "center";
      for (var t = 0; t <= 6; t++) {
        var a = aS + sw * (t / 6);
        x.strokeStyle = "rgba(0,229,255,0.4)"; x.lineWidth = 1.5; x.beginPath();
        x.moveTo(cx + Math.cos(a) * (R + R * 0.10), cy + Math.sin(a) * (R + R * 0.10));
        x.lineTo(cx + Math.cos(a) * (R + R * 0.20), cy + Math.sin(a) * (R + R * 0.20)); x.stroke();
        x.fillText(t, cx + Math.cos(a) * (R + R * 0.34), cy + Math.sin(a) * (R + R * 0.34) + 3);
      }
      var na = aS + sw * Math.max(0, Math.min(1, frac));
      x.strokeStyle = "#00ffd0"; x.shadowColor = "#00ffd0"; x.shadowBlur = 8; x.lineWidth = 2.5; x.lineCap = "round";
      x.beginPath(); x.moveTo(cx - Math.cos(na) * R * 0.14, cy - Math.sin(na) * R * 0.14);
      x.lineTo(cx + Math.cos(na) * R * 0.88, cy + Math.sin(na) * R * 0.88); x.stroke(); x.lineCap = "butt"; x.shadowBlur = 0;
      x.fillStyle = "rgba(235,250,255,0.95)"; x.beginPath(); x.arc(cx, cy, 4.5, 0, TAU); x.fill();
      x.fillStyle = "rgba(220,235,245,0.6)"; x.font = "12px sans-serif"; x.fillText(lab, cx, cy + R * 0.40);
    }
    d(W * 0.27, lvlL(), pkL(), "L"); d(W * 0.73, lvlR(), pkR(), "R");
  }

  function bvuCore(c0, c1, c2) {
    var x = ctx2d, W = canvas.width, H = canvas.height, TAU = Math.PI * 2;
    x.clearRect(0, 0, W, H);
    function face(fx, fw, frac, pk, lab) {
      var availH = H - 30;
      var fh = Math.min(availH, fw * 0.66), fy = 8 + (availH - fh) / 2, cx = fx + fw / 2;
      rrp3(x, fx, fy, fw, fh, 8);
      var bgr = x.createRadialGradient(cx, fy + fh * 0.62, fh * 0.1, cx, fy + fh * 0.62, fh * 0.95);
      bgr.addColorStop(0, c0); bgr.addColorStop(0.55, c1); bgr.addColorStop(1, c2);
      x.fillStyle = bgr; x.fill();
      x.save(); rrp3(x, fx, fy, fw, fh, 8); x.clip();
      var sh = x.createLinearGradient(0, fy, 0, fy + fh * 0.5);
      sh.addColorStop(0, "rgba(255,255,255,0.30)"); sh.addColorStop(1, "rgba(255,255,255,0)");
      x.fillStyle = sh; x.fillRect(fx, fy, fw, fh * 0.5); x.restore();
      x.lineWidth = 1.5; x.strokeStyle = "rgba(220,232,255,0.55)"; rrp3(x, fx, fy, fw, fh, 8); x.stroke();
      var half = 0.30 * Math.PI, pad = 8, sw = half * 2, aS = -Math.PI / 2 - half;
      var Ra = Math.min(fh * 0.78, (fw / 2 - pad) / Math.sin(half));
      var tail = Ra * 0.14;
      var pvx = cx, pvy = fy + fh * 0.94;
      var majors = [[0, "-20"], [0.3, "-10"], [0.55, "-5"], [0.78, "0"], [1, "+3"]];
      x.strokeStyle = "rgba(255,255,255,0.85)"; x.lineWidth = 1.5;
      x.beginPath(); x.arc(pvx, pvy, Ra, aS, aS + sw * 0.78); x.stroke();
      x.strokeStyle = "#ff5a5a"; x.beginPath(); x.arc(pvx, pvy, Ra, aS + sw * 0.78, aS + sw); x.stroke();
      for (var i = 0; i <= 20; i++) {
        var f = i / 20, a = aS + sw * f, r0 = Ra - (i % 5 === 0 ? 7 : 4);
        x.strokeStyle = f >= 0.78 ? "rgba(255,150,150,0.9)" : "rgba(255,255,255,0.6)"; x.lineWidth = 1;
        x.beginPath(); x.moveTo(pvx + Math.cos(a) * r0, pvy + Math.sin(a) * r0);
        x.lineTo(pvx + Math.cos(a) * Ra, pvy + Math.sin(a) * Ra); x.stroke();
      }
      x.font = "8px sans-serif"; x.textAlign = "center";
      for (var j = 0; j < majors.length; j++) {
        var mm = majors[j], a2 = aS + sw * mm[0];
        x.fillStyle = mm[0] >= 0.78 ? "#ffb0b0" : "rgba(255,255,255,0.85)";
        x.fillText(mm[1], pvx + Math.cos(a2) * (Ra - 15), pvy + Math.sin(a2) * (Ra - 15) + 3);
      }
      x.fillStyle = "rgba(255,255,255,0.9)"; x.font = "italic 9px Georgia,serif";
      x.fillText("VU", pvx, pvy - Ra * 0.30);
      var na = aS + sw * Math.max(0, Math.min(1, frac));
      x.shadowColor = "rgba(0,0,0,0.45)"; x.shadowBlur = 4; x.shadowOffsetY = 1;
      ndl(x, pvx, pvy, na, Ra * 0.93, 2.2, tail, "#0b1626");
      x.shadowBlur = 0; x.shadowOffsetY = 0;
      x.fillStyle = "#cfe2ff"; x.beginPath(); x.arc(pvx, pvy, 3, 0, TAU); x.fill();
      x.fillStyle = "rgba(255,255,255,0.55)"; x.font = "12px sans-serif"; x.fillText(lab, cx, Math.min(H - 4, fy + fh + 14));
    }
    face(8, W * 0.5 - 14, lvlL(), pkL(), "L");
    face(W * 0.5 + 6, W * 0.5 - 14, lvlR(), pkR(), "R");
  }
  function drawBVU()  { bvuCore("#3a97ff", "#1357b0", "#0a2750"); }
  function drawBVUG() { bvuCore("#43d98a", "#138a4a", "#06331d"); }
  function drawBVUA() { bvuCore("#ffd45a", "#cf8f16", "#3f2906"); }
  function drawBVUP() { bvuCore("#bb86ff", "#6a34c0", "#220a47"); }

  function drawDial() {
    var x = ctx2d, W = canvas.width, H = canvas.height, TAU = Math.PI * 2;
    x.clearRect(0, 0, W, H);
    var cy = H * 0.50, R = Math.min((W / 2) * 0.34, H * 0.42), aS = Math.PI * 0.75, sw = Math.PI * 1.5;
    function d(cx, frac, pk, lab) {
      var bz = R * 1.18; x.lineWidth = R * 0.14;
      x.strokeStyle = "#3a3d42"; x.beginPath(); x.arc(cx, cy, bz, Math.PI * 0.75, Math.PI * 1.75); x.stroke();
      x.strokeStyle = "#15171a"; x.beginPath(); x.arc(cx, cy, bz, Math.PI * 1.75, Math.PI * 2.75); x.stroke();
      var fg = x.createRadialGradient(cx - R * 0.3, cy - R * 0.3, R * 0.1, cx, cy, R * 1.05);
      fg.addColorStop(0, "#202329"); fg.addColorStop(1, "#0a0b0d");
      x.fillStyle = fg; x.beginPath(); x.arc(cx, cy, R * 1.05, 0, TAU); x.fill();
      for (var i = 0; i <= 50; i++) {
        var f = i / 50, a = aS + sw * f, maj = i % 5 === 0, r0 = R - (maj ? 9 : 5);
        x.strokeStyle = maj ? "rgba(255,255,255,0.6)" : "rgba(255,255,255,0.22)"; x.lineWidth = maj ? 1.3 : 0.8;
        x.beginPath(); x.moveTo(cx + Math.cos(a) * r0, cy + Math.sin(a) * r0);
        x.lineTo(cx + Math.cos(a) * R, cy + Math.sin(a) * R); x.stroke();
      }
      x.lineWidth = R * 0.07; x.lineCap = "round";
      x.strokeStyle = "#ffbe3d"; x.beginPath(); x.arc(cx, cy, R * 0.80, aS + sw * 0.62, aS + sw * 0.86); x.stroke();
      x.strokeStyle = "#ff5a5a"; x.beginPath(); x.arc(cx, cy, R * 0.80, aS + sw * 0.86, aS + sw); x.stroke(); x.lineCap = "butt";
      var na = aS + sw * Math.max(0, Math.min(1, frac));
      x.shadowColor = "rgba(0,0,0,0.55)"; x.shadowBlur = 5; x.shadowOffsetY = 1.5;
      ndl(x, cx, cy, na, R * 0.82, 2.6, R * 0.20, "#e8eef6");
      x.fillStyle = "#ff5a5a"; x.beginPath();
      x.arc(cx + Math.cos(na) * R * 0.82, cy + Math.sin(na) * R * 0.82, 2.4, 0, TAU); x.fill();
      x.shadowBlur = 0; x.shadowOffsetY = 0;
      var hg = x.createRadialGradient(cx - 2, cy - 2, 1, cx, cy, 7);
      hg.addColorStop(0, "#dfe6ef"); hg.addColorStop(1, "#6b7079");
      x.fillStyle = hg; x.beginPath(); x.arc(cx, cy, 6, 0, TAU); x.fill();
      x.save(); x.beginPath(); x.arc(cx, cy, R * 1.05, 0, TAU); x.clip();
      var sgr = x.createLinearGradient(cx - R, cy - R, cx, cy);
      sgr.addColorStop(0, "rgba(255,255,255,0.16)"); sgr.addColorStop(1, "rgba(255,255,255,0)");
      x.fillStyle = sgr; x.beginPath(); x.arc(cx, cy - R * 0.3, R * 0.85, Math.PI, TAU); x.fill(); x.restore();
      rrp3(x, cx - 19, cy + R * 0.42, 38, 15, 3); x.fillStyle = "#060808"; x.fill();
      x.strokeStyle = "rgba(255,255,255,0.12)"; x.lineWidth = 1; x.stroke();
      x.fillStyle = zoneC(frac); x.font = "10px ui-monospace,monospace"; x.textAlign = "center";
      x.fillText(dbS(frac), cx, cy + R * 0.42 + 11);
      x.fillStyle = "rgba(255,255,255,0.55)"; x.font = "12px sans-serif"; x.fillText(lab, cx, cy - R * 0.46);
    }
    d(W * 0.27, lvlL(), pkL(), "L"); d(W * 0.73, lvlR(), pkR(), "R");
  }

  function drawChrono() {
    var x = ctx2d, W = canvas.width, H = canvas.height, TAU = Math.PI * 2;
    x.clearRect(0, 0, W, H);
    var cy = H * 0.50, R = Math.min((W / 2) * 0.34, H * 0.42), aS = Math.PI * 0.75, sw = Math.PI * 1.5;
    function d(cx, frac, pk, lab) {
      var bz = R * 1.18; x.lineWidth = R * 0.14;
      x.strokeStyle = "#3a3d42"; x.beginPath(); x.arc(cx, cy, bz, Math.PI * 0.75, Math.PI * 1.75); x.stroke();
      x.strokeStyle = "#15171a"; x.beginPath(); x.arc(cx, cy, bz, Math.PI * 1.75, Math.PI * 2.75); x.stroke();
      var fg = x.createRadialGradient(cx - R * 0.3, cy - R * 0.3, R * 0.1, cx, cy, R * 1.05);
      fg.addColorStop(0, "#202329"); fg.addColorStop(1, "#0a0b0d");
      x.fillStyle = fg; x.beginPath(); x.arc(cx, cy, R * 1.05, 0, TAU); x.fill();
      for (var i = 0; i <= 60; i++) {
        var f = i / 60, a = aS + sw * f, maj = i % 5 === 0, r0 = R - (maj ? 9 : 5);
        x.strokeStyle = maj ? "rgba(255,255,255,0.55)" : "rgba(255,255,255,0.18)"; x.lineWidth = maj ? 1.2 : 0.7;
        x.beginPath(); x.moveTo(cx + Math.cos(a) * r0, cy + Math.sin(a) * r0);
        x.lineTo(cx + Math.cos(a) * R, cy + Math.sin(a) * R); x.stroke();
      }
      x.lineCap = "round"; x.lineWidth = 2.4; x.strokeStyle = "rgba(220,235,255,0.9)";
      for (var m = 0; m <= 12; m++) {
        var ba = aS + sw * (m / 12);
        x.beginPath(); x.moveTo(cx + Math.cos(ba) * R * 0.86, cy + Math.sin(ba) * R * 0.86);
        x.lineTo(cx + Math.cos(ba) * R * 0.95, cy + Math.sin(ba) * R * 0.95); x.stroke();
      }
      var col = zoneC(frac);
      x.lineWidth = R * 0.09; x.strokeStyle = col; x.shadowColor = col; x.shadowBlur = 10;
      x.beginPath(); x.arc(cx, cy, R * 0.60, aS, aS + sw * Math.max(0, Math.min(1, frac))); x.stroke();
      x.shadowBlur = 0; x.lineCap = "butt";
      if (pk > 0) {
        var pa = aS + sw * Math.min(1, pk); x.strokeStyle = "#fff"; x.lineWidth = 2;
        x.beginPath(); x.moveTo(cx + Math.cos(pa) * (R - 12), cy + Math.sin(pa) * (R - 12));
        x.lineTo(cx + Math.cos(pa) * R, cy + Math.sin(pa) * R); x.stroke();
      }
      var na = aS + sw * Math.max(0, Math.min(1, frac));
      x.shadowColor = "rgba(0,0,0,0.55)"; x.shadowBlur = 5; x.shadowOffsetY = 1.5;
      ndl(x, cx, cy, na, R * 0.78, 2.4, R * 0.18, "#e8eef6");
      x.shadowBlur = 0; x.shadowOffsetY = 0;
      var hg = x.createRadialGradient(cx - 2, cy - 2, 1, cx, cy, 7);
      hg.addColorStop(0, "#dfe6ef"); hg.addColorStop(1, "#6b7079");
      x.fillStyle = hg; x.beginPath(); x.arc(cx, cy, 6, 0, TAU); x.fill();
      x.save(); x.beginPath(); x.arc(cx, cy, R * 1.05, 0, TAU); x.clip();
      var sgr = x.createLinearGradient(cx - R, cy - R, cx, cy);
      sgr.addColorStop(0, "rgba(255,255,255,0.16)"); sgr.addColorStop(1, "rgba(255,255,255,0)");
      x.fillStyle = sgr; x.beginPath(); x.arc(cx, cy - R * 0.3, R * 0.85, Math.PI, TAU); x.fill(); x.restore();
      rrp3(x, cx - 19, cy + R * 0.42, 38, 15, 3); x.fillStyle = "#060808"; x.fill();
      x.strokeStyle = "rgba(255,255,255,0.12)"; x.lineWidth = 1; x.stroke();
      x.fillStyle = col; x.font = "10px ui-monospace,monospace"; x.textAlign = "center";
      x.fillText(dbS(frac), cx, cy + R * 0.42 + 11);
      x.fillStyle = "rgba(255,255,255,0.55)"; x.font = "12px sans-serif"; x.fillText(lab, cx, cy - R * 0.46);
    }
    d(W * 0.27, lvlL(), pkL(), "L"); d(W * 0.73, lvlR(), pkR(), "R");
  }

  function drawStudio2() {
    var x = ctx2d, W = canvas.width, H = canvas.height, TAU = Math.PI * 2;
    x.clearRect(0, 0, W, H);
    var cy = H * 0.50, R = Math.min((W / 2) * 0.34, H * 0.42), aS = Math.PI * 0.75, sw = Math.PI * 1.5;
    function d(cx, frac, pk, lab) {
      fullBevel(x, cx, cy, R);
      faceGlass(x, cx, cy, R);
      for (var i = 0; i <= 50; i++) {
        var f = i / 50, a = aS + sw * f, maj = i % 5 === 0, r0 = R - (maj ? 9 : 5);
        x.strokeStyle = maj ? "rgba(255,255,255,0.6)" : "rgba(255,255,255,0.22)"; x.lineWidth = maj ? 1.3 : 0.8;
        x.beginPath(); x.moveTo(cx + Math.cos(a) * r0, cy + Math.sin(a) * r0);
        x.lineTo(cx + Math.cos(a) * R, cy + Math.sin(a) * R); x.stroke();
      }
      x.lineWidth = R * 0.07; x.lineCap = "round";
      x.strokeStyle = "#ffbe3d"; x.beginPath(); x.arc(cx, cy, R * 0.80, aS + sw * 0.62, aS + sw * 0.86); x.stroke();
      x.strokeStyle = "#ff5a5a"; x.beginPath(); x.arc(cx, cy, R * 0.80, aS + sw * 0.86, aS + sw); x.stroke(); x.lineCap = "butt";
      var na = aS + sw * Math.max(0, Math.min(1, frac));
      var nc = evCol(frac), ncs = rgbC(nc);
      x.shadowColor = ncs; x.shadowBlur = 8; x.shadowOffsetY = 0;
      ndl(x, cx, cy, na, R * 0.82, 2.6, R * 0.20, ncs);
      x.fillStyle = rgbaC(mixC(nc, [255,255,255], 0.4), 0.95); x.beginPath();
      x.arc(cx + Math.cos(na) * R * 0.82, cy + Math.sin(na) * R * 0.82, 2.4, 0, TAU); x.fill();
      x.shadowBlur = 0; x.shadowOffsetY = 0;
      hubDot(x, cx, cy); sheenGlass(x, cx, cy, R);
      readoutBox(x, cx, cy, R, dbS(frac), zoneC(frac));
      x.fillStyle = "rgba(255,255,255,0.55)"; x.font = "12px sans-serif"; x.textAlign = "center";
      x.fillText(lab, cx, cy - R * 0.46);
    }
    d(W * 0.27, lvlL(), pkL(), "L"); d(W * 0.73, lvlR(), pkR(), "R");
  }

  function drawEVPulse() {
    var x = ctx2d, W = canvas.width, H = canvas.height, TAU = Math.PI * 2;
    x.clearRect(0, 0, W, H);
    var cy = H * 0.50, R = Math.min((W / 2) * 0.34, H * 0.42), aS = Math.PI * 0.75, sw = Math.PI * 1.5;
    var tms = (window.performance && performance.now) ? performance.now() : Date.now();
    function d(cx, frac, pk, lab) {
      fullBevel(x, cx, cy, R);
      faceGlass(x, cx, cy, R);
      for (var i = 0; i <= 60; i++) {
        var f = i / 60, a = aS + sw * f, maj = i % 5 === 0, r0 = R - (maj ? 9 : 5);
        x.strokeStyle = maj ? "rgba(255,255,255,0.5)" : "rgba(255,255,255,0.16)"; x.lineWidth = maj ? 1.2 : 0.7;
        x.beginPath(); x.moveTo(cx + Math.cos(a) * r0, cy + Math.sin(a) * r0);
        x.lineTo(cx + Math.cos(a) * R, cy + Math.sin(a) * R); x.stroke();
      }
      var c = evCol(frac), cs = rgbC(c);
      x.lineWidth = R * 0.09; x.lineCap = "round"; x.strokeStyle = cs; x.shadowColor = cs; x.shadowBlur = 10;
      x.beginPath(); x.arc(cx, cy, R * 0.80, aS, aS + sw * Math.max(0, Math.min(1, frac))); x.stroke();
      x.shadowBlur = 0; x.lineCap = "butt";
      if (pk > 0) {
        var pa = aS + sw * Math.min(1, pk); x.strokeStyle = "#fff"; x.lineWidth = 2;
        x.beginPath(); x.moveTo(cx + Math.cos(pa) * (R - 12), cy + Math.sin(pa) * (R - 12));
        x.lineTo(cx + Math.cos(pa) * R, cy + Math.sin(pa) * R); x.stroke();
      }
      var pulse = 0.85 + 0.15 * Math.sin(tms / 260 + cx);
      var gR = R * (0.30 + 0.34 * frac) * pulse;
      x.save();
      var g = x.createRadialGradient(cx, cy, 1, cx, cy, gR);
      g.addColorStop(0, rgbaC(c, 0.95)); g.addColorStop(0.35, rgbaC(c, 0.55)); g.addColorStop(1, rgbaC(c, 0));
      x.shadowColor = cs; x.shadowBlur = 18 + 34 * frac;
      x.fillStyle = g; x.beginPath(); x.arc(cx, cy, gR, 0, TAU); x.fill();
      x.restore();
      x.fillStyle = rgbaC(mixC(c, [255,255,255], 0.4), 0.95);
      x.beginPath(); x.arc(cx, cy, Math.max(3, R * 0.07), 0, TAU); x.fill();
      sheenGlass(x, cx, cy, R);
      readoutBox(x, cx, cy, R, dbS(frac), cs);
      x.fillStyle = "rgba(255,255,255,0.55)"; x.font = "12px sans-serif"; x.textAlign = "center";
      x.fillText(lab, cx, cy - R * 0.46);
    }
    d(W * 0.27, lvlL(), pkL(), "L"); d(W * 0.73, lvlR(), pkR(), "R");
  }

  function drawPPM() {
    var x = ctx2d, W = canvas.width, H = canvas.height;
    x.clearRect(0, 0, W, H);
    var lx = 26, rdW = 58, tx = lx, tw = W - lx - rdW - 10, rowH = Math.min(20, H * 0.20);
    var yL = H * 0.26, yR = H * 0.56;
    var scale = [[0, "-60"], [0.2, "-40"], [0.4, "-20"], [0.58, "-10"], [0.72, "-5"], [0.86, "0"], [1, "+6"]];
    function row(y, frac, pk, lab) {
      rrp3(x, tx, y, tw, rowH, 4);
      var bg = x.createLinearGradient(0, y, 0, y + rowH);
      bg.addColorStop(0, "#0a0b0d"); bg.addColorStop(0.5, "#16181c"); bg.addColorStop(1, "#0c0e11");
      x.fillStyle = bg; x.fill();
      x.save(); rrp3(x, tx, y, tw, rowH, 4); x.clip();
      var fw = frac * tw;
      var fg = x.createLinearGradient(tx, 0, tx + tw, 0);
      fg.addColorStop(0, "#1d8f4a"); fg.addColorStop(0.58, "#34d27a"); fg.addColorStop(0.74, "#ffbe3d");
      fg.addColorStop(0.88, "#ff8a2a"); fg.addColorStop(1, "#ff5a5a");
      x.fillStyle = fg; x.fillRect(tx, y, fw, rowH);
      var sheen = x.createLinearGradient(0, y, 0, y + rowH * 0.6);
      sheen.addColorStop(0, "rgba(255,255,255,0.28)"); sheen.addColorStop(1, "rgba(255,255,255,0)");
      x.fillStyle = sheen; x.fillRect(tx, y, fw, rowH * 0.55);
      x.strokeStyle = "rgba(0,0,0,0.35)"; x.lineWidth = 1;
      for (var sx = tx + 4; sx < tx + tw; sx += 5) { x.beginPath(); x.moveTo(sx, y); x.lineTo(sx, y + rowH); x.stroke(); }
      x.restore();
      var pkx = tx + Math.min(1, pk) * tw; x.fillStyle = "#fff"; x.shadowColor = "#fff"; x.shadowBlur = 6;
      x.fillRect(pkx - 1.5, y - 2, 3, rowH + 4); x.shadowBlur = 0;
      x.strokeStyle = "rgba(255,255,255,0.14)"; x.lineWidth = 1; rrp3(x, tx, y, tw, rowH, 4); x.stroke();
      x.fillStyle = "rgba(255,255,255,0.6)"; x.font = "11px sans-serif"; x.textAlign = "left"; x.textBaseline = "middle";
      x.fillText(lab, 6, y + rowH / 2);
      rrp3(x, W - rdW - 4, y, rdW, rowH, 3); x.fillStyle = "#060809"; x.fill();
      x.strokeStyle = "rgba(255,255,255,0.10)"; x.stroke();
      x.fillStyle = zoneC(frac); x.font = "11px ui-monospace,monospace"; x.textAlign = "right";
      x.fillText(dbS(frac), W - 9, y + rowH / 2 + 0.5); x.textBaseline = "alphabetic";
    }
    row(yL, lvlL(), pkL(), "L"); row(yR, lvlR(), pkR(), "R");
    x.textAlign = "center"; x.font = "8px sans-serif";
    for (var k = 0; k < scale.length; k++) {
      var mm = scale[k], sx = tx + mm[0] * tw;
      x.strokeStyle = "rgba(255,255,255,0.25)"; x.lineWidth = 1;
      x.beginPath(); x.moveTo(sx, yR + rowH + 2); x.lineTo(sx, yR + rowH + 6); x.stroke();
      x.fillStyle = (mm[1] === "0" || mm[1] === "+6") ? "rgba(255,150,150,0.8)" : "rgba(255,255,255,0.45)";
      x.fillText(mm[1], sx, yR + rowH + 15);
    }
  }

  // ══════════════════════════════════════════════════════════════════
  //  LABEL
  // ══════════════════════════════════════════════════════════════════
  var SPEC_KEYS   = SPEC_MODES.map(function(m){return m.key;});
  var NEON_LABELS = { nblue:"NEON BLUE", ngreen:"NEON GREEN", nmulti:"NEON MULTI" };

  function modeName(k) {
    if (NEON_LABELS[k]) return NEON_LABELS[k];
    for (var i = 0; i < ALL_MODES.length; i++) if (ALL_MODES[i].key === k) return ALL_MODES[i].label.toUpperCase();
    return k.toUpperCase();
  }
  // ══════════════════════════════════════════════════════════════════
  //  FUN: Aquarium (idle screensaver that reacts to music)
  // ══════════════════════════════════════════════════════════════════
  var AQ_FISHCOLS = [["#ff8a3d","#ffd27a"],["#3ec0ff","#bfeaff"],["#ff5d8f","#ffc2d6"],
                     ["#9d7bff","#e0d4ff"],["#ffd23d","#fff0a6"],["#4be0a0","#c8ffe6"]];
  function aqNow() { return (window.performance && performance.now) ? performance.now() : Date.now(); }
  function aqInit(W, H) {
    var rng = Math.random, fish = [], i;
    for (i = 0; i < 6; i++) {
      var c = AQ_FISHCOLS[i % AQ_FISHCOLS.length];
      fish.push({ x: rng()*W, y: 30+rng()*(H-80), s: 10+rng()*9, dir: rng()<0.5?-1:1,
        base: 0.25+rng()*0.3, col: c, spd: 0.7+rng()*0.6,
        tx: rng()*W, ty: 24+rng()*(H-60), phase: rng()*6.28, retarget: rng()*90 });
    }
    var plants = [], pn = Math.max(3, (W/95)|0), p;
    for (p = 0; p < pn; p++) plants.push({ x: 18+p*(W-36)/(pn-1)+(-10+rng()*20), h: 30+rng()*45, bl: rng()*6.28, blades: 2+((rng()*2)|0) });
    return { w: W, h: H, fish: fish, bubbles: [], plants: plants,
      diver: { x: W*0.2, dir: 1, bobp: rng()*6.28, blow: 0, state: "walk", timer: 2+rng()*3, watch: null },
      crab: { x: W*0.5, dir: 1, timer: 2+rng()*3 },
      chest: { x: W*0.82, bub: 0 },
      cat: { state: "hidden", x: W*0.5, y: H+140, timer: 3+rng()*5 },
      disp: 0, last: aqNow() };
  }
  function drawAquarium() {
    var x = ctx2d, W = canvas.width, H = canvas.height, rng = Math.random;
    if (!S.aq || S.aq.w !== W || S.aq.h !== H) S.aq = aqInit(W, H);
    var aq = S.aq, now = aqNow(), t = now/1000;
    var dt = (now - aq.last)/1000; if (!(dt > 0) || dt > 0.05) dt = 0.016; aq.last = now;
    var ff = dt*60;
    var Lraw = Math.max(lvlL(), lvlR());
    aq.disp += (Lraw - aq.disp) * 0.18; var L = aq.disp, energetic = L > 0.12;
    S.hasSig = true;

    function aqRR(px, py, w, h, r) { r = Math.min(r, w/2, h/2); x.beginPath(); x.moveTo(px+r, py);
      x.arcTo(px+w, py, px+w, py+h, r); x.arcTo(px+w, py+h, px, py+h, r); x.arcTo(px, py+h, px, py, r); x.arcTo(px, py, px+w, py, r); x.closePath(); }
    function bubble(fx, fy, r) { if (aq.bubbles.length > 150) return;
      aq.bubbles.push({ x: fx, y: fy, r: r || (1+rng()*2.5), v: 0.5+rng()*1.2, wob: rng()*6.28 }); }
    function drawFish(fx, fy, s, dir, col) {
      x.save(); x.translate(fx, fy); x.scale(dir, 1);
      var tail = Math.sin(t*(4.5+L*12)+fx*0.05)*0.5;
      x.fillStyle = col[0]; x.beginPath(); x.moveTo(-s*0.7,0); x.lineTo(-s*1.5,-s*0.6+tail*s); x.lineTo(-s*1.4,0); x.lineTo(-s*1.5,s*0.6+tail*s); x.closePath(); x.fill();
      var bg = x.createLinearGradient(0,-s,0,s); bg.addColorStop(0,col[1]); bg.addColorStop(1,col[0]);
      x.fillStyle = bg; x.beginPath(); x.ellipse(0,0,s,s*0.62,0,0,6.2832); x.fill();
      x.fillStyle = col[0]; x.beginPath(); x.moveTo(-s*0.2,-s*0.55); x.quadraticCurveTo(s*0.1,-s*1.0-Math.abs(tail)*s*0.5,s*0.5,-s*0.45); x.closePath(); x.fill();
      x.fillStyle = "#fff"; x.beginPath(); x.arc(s*0.5,-s*0.1,s*0.16,0,6.2832); x.fill();
      x.fillStyle = "#0a0a0a"; x.beginPath(); x.arc(s*0.55,-s*0.1,s*0.08,0,6.2832); x.fill();
      x.restore();
    }
    function drawCat() {
      var cat = aq.cat, PEEK = H-66;
      cat.timer -= dt;
      if (cat.state === "hidden") { cat.y += ((H+140)-cat.y)*0.1; if (cat.timer <= 0) { cat.state = "peek"; cat.x = W*(0.16+rng()*0.68); cat.timer = 2.8+rng()*3.4; } }
      else if (cat.state === "peek") { cat.y += (PEEK-cat.y)*0.12; if (cat.timer <= 0) cat.state = "leave"; }
      else { cat.y += ((H+140)-cat.y)*0.10; if (cat.y > H+130) { cat.state = "hidden"; cat.timer = 7+rng()*11; } }
      if (cat.y > H+132) return;
      var cx = cat.x, cy = cat.y, SC = 2.5;
      var nf = null, best = 1e9; aq.fish.forEach(function(f){ var dd=(f.x-cx)*(f.x-cx)+(f.y-cy)*(f.y-cy); if(dd<best){best=dd;nf=f;} });
      var gx = 0, gy = -1; if (nf) { var ang = Math.atan2(nf.y-cy, nf.x-cx); gx = Math.cos(ang); gy = Math.sin(ang); }
      x.save();
      x.globalAlpha = 0.78;
      x.translate(cx, cy); x.scale(SC, SC);
      x.fillStyle = "#1b2734";
      x.beginPath(); x.moveTo(-20,-13); x.lineTo(-11,-31); x.lineTo(-2,-15); x.closePath(); x.fill();
      x.beginPath(); x.moveTo(20,-13); x.lineTo(11,-31); x.lineTo(2,-15); x.closePath(); x.fill();
      x.fillStyle = "#4a2c33";
      x.beginPath(); x.moveTo(-15,-15); x.lineTo(-10,-26); x.lineTo(-6,-16); x.closePath(); x.fill();
      x.beginPath(); x.moveTo(15,-15); x.lineTo(10,-26); x.lineTo(6,-16); x.closePath(); x.fill();
      var hg = x.createRadialGradient(-4,-4,3,0,0,26); hg.addColorStop(0,"#2a3744"); hg.addColorStop(1,"#0a1018");
      x.fillStyle = hg; x.beginPath(); x.ellipse(0,0,22,19,0,0,6.2832); x.fill();
      x.fillStyle = "rgba(120,180,210,0.05)"; x.beginPath(); x.ellipse(-9,7,7,5,0,0,6.2832); x.fill(); x.beginPath(); x.ellipse(9,7,7,5,0,0,6.2832); x.fill();
      x.fillStyle = "#d9b23a";
      x.beginPath(); x.ellipse(-8,-1,4.8,6,0,0,6.2832); x.fill(); x.beginPath(); x.ellipse(8,-1,4.8,6,0,0,6.2832); x.fill();
      x.fillStyle = "#0c1208";
      x.beginPath(); x.ellipse(-8+gx*2,-1+gy*2,1.6,5,0,0,6.2832); x.fill(); x.beginPath(); x.ellipse(8+gx*2,-1+gy*2,1.6,5,0,0,6.2832); x.fill();
      x.fillStyle = "#c87888"; x.beginPath(); x.moveTo(0,5); x.lineTo(-3,8); x.lineTo(3,8); x.closePath(); x.fill();
      x.strokeStyle = "rgba(255,255,255,0.18)"; x.lineWidth = 1; x.beginPath(); x.moveTo(0,8); x.lineTo(0,11);
      x.moveTo(0,11); x.quadraticCurveTo(-4,13,-6,11); x.moveTo(0,11); x.quadraticCurveTo(4,13,6,11); x.stroke();
      x.strokeStyle = "rgba(200,225,240,0.4)"; x.lineWidth = 1;
      x.beginPath(); x.moveTo(-6,7); x.lineTo(-24,4); x.moveTo(-6,9); x.lineTo(-24,11); x.stroke();
      x.beginPath(); x.moveTo(6,7); x.lineTo(24,4); x.moveTo(6,9); x.lineTo(24,11); x.stroke();
      x.strokeStyle = "#b53232"; x.lineWidth = 4; x.lineCap = "round";
      x.beginPath(); x.moveTo(-17,15); x.quadraticCurveTo(0,21,17,15); x.stroke();
      x.fillStyle = "#d9a833"; x.beginPath(); x.arc(0,21,6,0,6.2832); x.fill();
      x.strokeStyle = "#8a6510"; x.lineWidth = 1; x.beginPath(); x.arc(0,21,6,0,6.2832); x.stroke();
      x.fillStyle = "#4a3706"; x.font = "bold 3.6px sans-serif"; x.textAlign = "center"; x.textBaseline = "middle";
      x.fillText("Mischief", 0, 21); x.textBaseline = "alphabetic";
      x.restore();
    }
    function drawChest() {
      var ch = aq.chest, cx = ch.x, baseY = H-12, w = 36, h = 16;
      x.save(); x.translate(cx, baseY);
      var gl = x.createRadialGradient(0,-h*0.7,2,0,-h*0.7,22);
      gl.addColorStop(0,"rgba(255,215,120,"+(0.22+0.10*Math.sin(t*2))+")"); gl.addColorStop(1,"rgba(255,215,120,0)");
      x.fillStyle = gl; x.beginPath(); x.arc(0,-h*0.7,22,0,6.2832); x.fill();
      var bw = x.createLinearGradient(0,-h,0,0); bw.addColorStop(0,"#7a4a23"); bw.addColorStop(1,"#532f14");
      x.fillStyle = bw; aqRR(-w/2,-h,w,h,3); x.fill();
      x.fillStyle = "#ffd24d"; for (var i = 0; i < 5; i++) { x.beginPath(); x.arc(-w/2+8+i*5,-h+2.5,2.2,0,6.2832); x.fill(); }
      x.save(); x.translate(-w/2,-h); x.rotate(-0.32);
      var lg = x.createLinearGradient(0,-11,0,0); lg.addColorStop(0,"#92602f"); lg.addColorStop(1,"#6a3f1c");
      x.fillStyle = lg; x.beginPath(); x.moveTo(0,0); x.lineTo(0,-7); x.quadraticCurveTo(w/2,-15,w,-7); x.lineTo(w,0); x.closePath(); x.fill();
      x.strokeStyle = "#e8b53a"; x.lineWidth = 2; x.beginPath(); x.moveTo(w*0.5,-1); x.lineTo(w*0.5,-11); x.stroke();
      x.restore();
      x.strokeStyle = "#e8b53a"; x.lineWidth = 2;
      x.beginPath(); x.moveTo(-w/2+7,-h); x.lineTo(-w/2+7,0); x.stroke(); x.beginPath(); x.moveTo(w/2-7,-h); x.lineTo(w/2-7,0); x.stroke();
      x.fillStyle = "#e8b53a"; x.fillRect(-3,-h*0.55,6,5);
      x.restore();
      ch.bub -= 1; if (ch.bub <= 0 && rng() < 0.4) { bubble(cx-6+rng()*12, baseY-h, 1+rng()*1.5); ch.bub = 20+rng()*40; }
    }
    function drawCrab() {
      var cr = aq.crab;
      cr.timer -= dt; if (cr.timer <= 0) { if (rng() < 0.4) cr.dir *= -1; cr.timer = 1+rng()*3; }
      cr.x += cr.dir*(16+L*30)*dt; if (cr.x > W-18) cr.dir = -1; if (cr.x < 18) cr.dir = 1;
      var cx = cr.x, cy = H-14, lp = t*(7+L*14);
      x.save(); x.translate(cx, cy); x.scale(cr.dir, 1);
      x.strokeStyle = "#b8331d"; x.lineWidth = 2; x.lineCap = "round";
      for (var i = 0; i < 3; i++) { var off = (i-1)*5, sw = Math.sin(lp+i)*2.2;
        x.beginPath(); x.moveTo(off-4,-3); x.lineTo(off-11,4+sw); x.stroke(); x.beginPath(); x.moveTo(off+4,-3); x.lineTo(off+11,4-sw); x.stroke(); }
      var clawSw = Math.sin(lp)*1.5; x.fillStyle = "#e0442a";
      x.beginPath(); x.ellipse(13,-5+clawSw,4.5,3,0.5,0,6.2832); x.fill(); x.beginPath(); x.ellipse(-13,-5-clawSw,4.5,3,-0.5,0,6.2832); x.fill();
      var bg = x.createLinearGradient(0,-9,0,0); bg.addColorStop(0,"#ff6242"); bg.addColorStop(1,"#c0331f");
      x.fillStyle = bg; x.beginPath(); x.ellipse(0,-5,12,7,0,0,6.2832); x.fill();
      x.strokeStyle = "#b8331d"; x.lineWidth = 1.5; x.beginPath(); x.moveTo(-3,-10); x.lineTo(-3,-15); x.stroke(); x.beginPath(); x.moveTo(3,-10); x.lineTo(3,-15); x.stroke();
      x.fillStyle = "#fff"; x.beginPath(); x.arc(-3,-16,2,0,6.2832); x.fill(); x.beginPath(); x.arc(3,-16,2,0,6.2832); x.fill();
      x.fillStyle = "#111"; x.beginPath(); x.arc(-3,-16,1,0,6.2832); x.fill(); x.beginPath(); x.arc(3,-16,1,0,6.2832); x.fill();
      x.restore();
    }
    function drawDiver() {
      var d = aq.diver, floor = H-12; d.timer -= dt;
      if (d.state === "walk") {
        d.x += 0.25*d.dir*(1+L*1.2)*ff; if (d.x > W-26) d.dir = -1; if (d.x < 26) d.dir = 1;
        if (d.timer <= 0) { var nf = null, best = 1e9; aq.fish.forEach(function(f){ var dd = Math.abs(f.x-d.x); if (dd<best){best=dd;nf=f;} });
          if (nf && best < W*0.5 && rng() < 0.7) { d.state = "watch"; d.watch = nf; d.timer = 1.6+rng()*2.6; } else d.timer = 2.5+rng()*3.5; }
      } else { if (d.watch) d.dir = (d.watch.x >= d.x) ? 1 : -1; if (d.timer <= 0) { d.state = "walk"; d.timer = 3+rng()*4; } }
      var watching = d.state === "watch";
      var bob = Math.sin(t*(watching?1.0:1.4)+d.bobp)*3, cx = d.x, cy = floor-20+bob;
      x.save(); x.translate(cx, cy); x.scale(d.dir, 1);
      x.strokeStyle = "rgba(230,180,60,0.5)"; x.lineWidth = 2; x.beginPath(); x.moveTo(-2,-12); x.quadraticCurveTo(-18,-30,-10,-46); x.stroke();
      var step = watching ? 0 : Math.sin(t*3+d.bobp)*3;
      x.strokeStyle = "#b65a2a"; x.lineWidth = 5; x.lineCap = "round";
      x.beginPath(); x.moveTo(-3,12); x.lineTo(-4+step,22); x.stroke(); x.beginPath(); x.moveTo(3,12); x.lineTo(4-step,22); x.stroke();
      x.fillStyle = "#7a3f1c"; x.fillRect(-8+step,21,8,4); x.fillRect(1-step,21,8,4);
      var bg = x.createLinearGradient(0,-8,0,14); bg.addColorStop(0,"#e08a2e"); bg.addColorStop(1,"#b8631f");
      x.fillStyle = bg; x.beginPath(); x.ellipse(0,2,9,12,0,0,6.2832); x.fill();
      var armUp = watching ? -6 : 4+step*0.5;
      x.strokeStyle = "#c46e26"; x.lineWidth = 5; x.beginPath(); x.moveTo(4,-2); x.lineTo(11,armUp); x.stroke();
      var hg = x.createRadialGradient(-2,-16,1,0,-14,9); hg.addColorStop(0,"#ffe39a"); hg.addColorStop(1,"#b8860b");
      x.fillStyle = hg; x.beginPath(); x.arc(0,-14,9,0,6.2832); x.fill();
      x.strokeStyle = "#8a6508"; x.lineWidth = 2; x.beginPath(); x.arc(0,-14,9,0,6.2832); x.stroke();
      x.fillStyle = "#1d3b46"; x.beginPath(); x.arc(2,-14,4.5,0,6.2832); x.fill();
      x.fillStyle = "rgba(180,230,255,0.45)"; x.beginPath(); x.arc(0.5,-15.5,1.6,0,6.2832); x.fill();
      x.fillStyle = "#8a6508"; x.beginPath(); x.arc(0,-22.5,1.4,0,6.2832); x.fill();
      x.restore();
      if (watching) { x.fillStyle = "rgba(255,255,255,0.5)"; x.font = "italic 11px Georgia,serif"; x.textAlign = "center"; x.fillText("\u266a", cx+d.dir*12, cy-26); }
      d.blow -= 1; if (d.blow <= 0 && rng() < 0.5) { bubble(cx+d.dir*7, cy-22, 1+rng()*2); d.blow = 8+rng()*16; }
    }

    // ---- scene ----
    var g = x.createLinearGradient(0, 0, 0, H);
    g.addColorStop(0,"#06304a"); g.addColorStop(0.55,"#063a52"); g.addColorStop(1,"#04222f");
    x.fillStyle = g; x.fillRect(0, 0, W, H);
    x.save(); x.globalAlpha = 0.05 + L*0.10;
    for (var c = 0; c < 3; c++) { var lx = W*(0.2+0.3*c)+Math.sin(t*0.6+c)*30;
      var lg = x.createLinearGradient(lx-40,0,lx+40,H);
      lg.addColorStop(0,"rgba(120,200,255,0)"); lg.addColorStop(0.5,"rgba(140,210,255,1)"); lg.addColorStop(1,"rgba(120,200,255,0)");
      x.fillStyle = lg; x.beginPath(); x.moveTo(lx-30,0); x.lineTo(lx+30,0); x.lineTo(lx+70,H); x.lineTo(lx+10,H); x.closePath(); x.fill(); }
    x.restore();

    drawCat();   // back layer: behind everything in the tank

    x.fillStyle = "#c9b487"; x.beginPath(); x.moveTo(0,H); x.lineTo(0,H-12);
    for (var sx = 0; sx <= W; sx += 20) x.lineTo(sx, H-12+Math.sin(sx*0.15+1)*3);
    x.lineTo(W, H); x.closePath(); x.fill();

    var sway = 0.4 + L*1.8;
    aq.plants.forEach(function(pl){ for (var b = 0; b < pl.blades; b++) {
      var baseX = pl.x+(b-pl.blades/2)*5, topSwing = Math.sin(t*1.3+pl.bl+b)*8*sway;
      x.strokeStyle = b%2 ? "#1f8f5a" : "#2bb673"; x.lineWidth = 4-b; x.lineCap = "round";
      x.beginPath(); x.moveTo(baseX, H-10); x.quadraticCurveTo(baseX+topSwing*0.5, H-10-pl.h*0.6, baseX+topSwing, H-10-pl.h); x.stroke();
    }});

    drawChest();
    drawCrab();
    drawDiver();

    aq.fish.forEach(function(f){
      if (energetic) {
        var speed = f.base*f.spd*(1+L*3.5); f.x += speed*f.dir*60*dt;
        if (f.x < f.s) f.dir = 1; if (f.x > W-f.s) f.dir = -1;
        var bob = Math.sin(t*(1.6+L*4)+f.phase)*(2+L*15), yy = f.y+bob;
        if (rng() < 0.02*(0.3+L)) bubble(f.x+f.dir*f.s, yy-f.s*0.3);
        drawFish(f.x, yy, f.s, f.dir, f.col);
      } else {
        f.retarget -= 1;
        var dx = f.tx-f.x, dy = f.ty-f.y, dist = Math.sqrt(dx*dx+dy*dy)||1;
        if (f.retarget <= 0 || dist < 14) { f.tx = f.s+rng()*(W-2*f.s); f.ty = 18+rng()*(H-52); f.retarget = 40+rng()*110; }
        var sp = (12+rng()*6)*dt*(0.6+0.4*Math.sin(t*0.7+f.phase));
        f.x += dx/dist*sp; f.y += dy/dist*sp; if (Math.abs(dx) > 1) f.dir = dx > 0 ? 1 : -1;
        drawFish(f.x, f.y+Math.sin(t*1.1+f.phase)*2.0, f.s, f.dir, f.col);
      }
    });

    for (var i = aq.bubbles.length-1; i >= 0; i--) { var bb = aq.bubbles[i];
      bb.y -= bb.v*(1+L*1.5); bb.x += Math.sin(t*3+bb.wob)*0.4;
      x.strokeStyle = "rgba(200,235,255,0.5)"; x.lineWidth = 1; x.beginPath(); x.arc(bb.x, bb.y, bb.r, 0, 6.2832); x.stroke();
      if (bb.y < 6) aq.bubbles.splice(i, 1); }
    if (rng() < 0.04+L*0.25) bubble(W*0.5+(-1+rng()*2)*W*0.4, H-14);

    if (L > 0.8) { x.fillStyle = "rgba(255,255,255," + ((L-0.8)*0.25) + ")"; x.fillRect(0, 0, W, H); }
  }

  // ══════════════════════════════════════════════════════════════════
  //  FUN: Fireworks (beat-reactive display over a city skyline)
  //   Rockets auto-launch (louder => more, faster) and on detected bass
  //   onsets; they climb with a glowing trail and burst at apex into one
  //   of four shell types (sphere / ring / golden willow / palm finale).
  //   A translucent wash each frame gives the streaking light-trails.
  //   Particle count is capped and glow is a cheap halo circle rather
  //   than per-spark shadowBlur, to stay smooth on the Pi.
  // ══════════════════════════════════════════════════════════════════
  var FW_TAU = Math.PI * 2;
  var FW_PALETTE = [8, 42, 120, 170, 205, 265, 315];
  function fwCol(h, s, l, a) { return "hsla(" + h + "," + s + "%," + l + "%," + (a == null ? 1 : a) + ")"; }

  function fwInit(W, H) {
    var sky = [], n = Math.max(6, (W / 70) | 0), bw = W / n, i;
    for (i = 0; i < n; i++) sky.push({ x: i * bw, w: bw * (0.72 + Math.random() * 0.28),
      h: 18 + Math.random() * Math.min(96, H * 0.26), win: Math.random() });
    if (ctx2d) ctx2d.clearRect(0, 0, W, H);   // wipe any leftover from the previous mode
    return { rockets: [], sparks: [], sky: sky, W: W, H: H, launchT: 0, bassFast: null, bassSlow: null, beatHold: 0, last: aqNow() };
  }
  var FW_CAP = 300;   // hard particle cap (Pi-friendly); lower this if it ever chugs
  function fwLaunch(fw, W, H, big, loud) {
    if (fw.rockets.length > 8) return;
    fw.rockets.push({ x: W * (0.12 + Math.random() * 0.76), y: H * 0.94, vx: (Math.random() - 0.5) * 0.6,
      vy: -(3.4 + Math.random() * 1.3 + (big ? 0.8 : 0) + loud * 0.9),
      hue: FW_PALETTE[(Math.random() * FW_PALETTE.length) | 0], big: big, pw: loud });
  }
  function fwBurst(fw, x0, y0, hue, big, pw) {
    var types = ["sphere", "ring", "willow", "palm"], type = big ? "palm" : types[(Math.random() * 3) | 0];
    var base = big ? 90 : (30 + Math.random() * 30) | 0;
    var count = Math.round(base * (0.7 + pw * 0.6)), i;   // louder => fuller bursts
    if (fw.sparks.length + count > FW_CAP) count = Math.max(0, FW_CAP - fw.sparks.length);
    var vs = 0.85 + pw * 0.5;                             // louder => faster spread
    for (i = 0; i < count; i++) {
      var ang = Math.random() * FW_TAU, spd, life, grav, drag, size, tw, h = hue;
      if (type === "ring")        { ang = (i / count) * FW_TAU; spd = 2.6 + Math.random() * 0.4; life = 0.95 + Math.random() * 0.4; grav = 0.02;  drag = 0.985; size = 1.8; tw = 0; }
      else if (type === "willow") { spd = Math.random() * 2.3;      life = 1.7 + Math.random() * 0.8; grav = 0.06;  drag = 0.974; size = 2.1; tw = Math.random() < 0.3 ? 1 : 0; h = 42 + Math.random() * 14; }
      else if (type === "palm")   { spd = 1.5 + Math.random() * 3.2; life = 1.2 + Math.random() * 0.9; grav = 0.048; drag = 0.978; size = 2.4; tw = Math.random() < 0.5 ? 1 : 0; h = big ? (Math.random() * 360) : hue; }
      else                        { spd = 0.5 + Math.random() * 2.8; life = 0.9 + Math.random() * 0.7; grav = 0.042; drag = 0.98;  size = 1.9; tw = Math.random() < 0.25 ? 1 : 0; }
      spd *= vs;
      fw.sparks.push({ x: x0, y: y0, vx: Math.cos(ang) * spd, vy: Math.sin(ang) * spd,
        life: life, max: life, hue: h, size: size, grav: grav, drag: drag, tw: tw });
    }
  }
  function fwSky(fw, x, W, H) {
    for (var i = 0; i < fw.sky.length; i++) { var b = fw.sky[i];
      x.fillStyle = "#05070f"; x.fillRect(b.x, H - b.h, b.w - 1, b.h);
      if (b.win > 0.42) { x.fillStyle = "rgba(255,208,120,0.45)";
        for (var w = 0; w < 3; w++) { var wx = b.x + 5 + (w % 2) * 11, wy = H - b.h + 9 + w * 13; if (wy < H - 5) x.fillRect(wx, wy, 3, 4); } }
    }
  }
  function drawFireworks() {
    var x = ctx2d, W = canvas.width, H = canvas.height;
    if (!S.fw || S.fw.W !== W || S.fw.H !== H) S.fw = fwInit(W, H);
    var fw = S.fw, SC = H / 360;
    var now = aqNow(), dt = (now - fw.last) / 1000; if (!(dt > 0) || dt > 0.05) dt = 0.016; fw.last = now;
    var ff = dt * 60;

    // loudness (readLevels already ran this frame) + low-band bass energy
    var loud = Math.min(1, (lvlL() + lvlR()) * 0.5);
    var dL = fbuf(0); freqAvg(S.analyserL, dL, 0);
    var lo = Math.min(8, dL.length), be = 0, bi;
    for (bi = 0; bi < lo; bi++) be += dL[bi];
    be = lo ? be / (lo * 255) : 0;
    // fast/slow bass envelopes: an onset is the fast rising well above the slow
    fw.bassFast = (fw.bassFast == null) ? be : fw.bassFast + (be - fw.bassFast) * 0.45;
    fw.bassSlow = (fw.bassSlow == null) ? be : fw.bassSlow + (be - fw.bassSlow) * 0.06;
    if (fw.beatHold > 0) fw.beatHold -= ff;
    var beat = 0;
    if (fw.bassFast > fw.bassSlow * 1.18 + 0.03 && fw.bassFast > 0.08 && fw.beatHold <= 0) {
      beat = Math.min(1, (fw.bassFast - fw.bassSlow) * 3 + 0.3);
      fw.beatHold = 7;                                   // ~120ms refractory at 60fps
    }
    S.hasSig = true;

    // launches are gated on loudness: near-silence => the sky goes quiet;
    // louder => faster baseline cadence; every detected beat fires a shell.
    fw.launchT -= ff;
    if (loud > 0.05 && fw.launchT <= 0) {
      fwLaunch(fw, W, H, (loud > 0.65 && Math.random() < 0.25), loud);
      fw.launchT = 34 - loud * 27 + Math.random() * 8;   // quiet ~34 frames, loud ~7
    }
    if (beat > 0) {
      fwLaunch(fw, W, H, (beat > 0.55 || loud > 0.7), loud);
      if (loud > 0.55 && Math.random() < 0.4) fwLaunch(fw, W, H, false, loud);
    }

    // light-trail persistence, then a solid skyline on top
    x.fillStyle = "rgba(3,4,10,0.30)"; x.fillRect(0, 0, W, H);
    fwSky(fw, x, W, H);

    for (var r = fw.rockets.length - 1; r >= 0; r--) { var ro = fw.rockets[r];
      ro.vy += 0.06 * ff; ro.x += ro.vx * SC * ff; ro.y += ro.vy * SC * ff;
      x.beginPath(); x.arc(ro.x, ro.y, 4.5, 0, FW_TAU); x.fillStyle = fwCol(ro.hue, 90, 60, 0.16); x.fill();
      x.beginPath(); x.arc(ro.x, ro.y, 2.1, 0, FW_TAU); x.fillStyle = fwCol(ro.hue, 90, 72, 0.95); x.fill();
      if (ro.vy >= -0.4) { fwBurst(fw, ro.x, ro.y, ro.hue, ro.big, ro.pw); fw.rockets.splice(r, 1); }
    }
    // one filled arc per spark (no halo) keeps the particle loop cheap
    for (var s = fw.sparks.length - 1; s >= 0; s--) { var sp = fw.sparks[s];
      sp.vx *= sp.drag; sp.vy = sp.vy * sp.drag + sp.grav; sp.x += sp.vx * SC * ff; sp.y += sp.vy * SC * ff; sp.life -= dt;
      if (sp.life <= 0) { fw.sparks.splice(s, 1); continue; }
      var a = sp.life / sp.max, tw = sp.tw ? (0.35 + 0.65 * Math.abs(Math.sin(sp.life * 42))) : 1;
      x.beginPath(); x.arc(sp.x, sp.y, sp.size, 0, FW_TAU); x.fillStyle = fwCol(sp.hue, 96, 70, a * tw); x.fill();
    }
  }

  function updateLabel() {
    if (!label) return;
    var stereoBar = SPEC_KEYS.indexOf(S.mode) >= 0 && !CREATIVE_MODES[S.mode];
    if (S.hasSig) {
      S.sigFrames++;
      if (stereoBar) label.textContent = S.sigFrames > 12 ? "L \u25c0   " + modeName(S.mode) + "   \u25b6 R" : "";
      else           label.textContent = modeName(S.mode);
    } else {
      S.sigFrames = 0;
      label.textContent = "\u25b6 Waiting for signal\u2026";
    }
  }

  // ══════════════════════════════════════════════════════════════════
  //  AUDIO GRAPH
  // ══════════════════════════════════════════════════════════════════
  function teardownAudio() {
    if (S.source)     { try{S.source.disconnect();}catch(e){} S.source=null; }
    if (S.splitter)   { try{S.splitter.disconnect();}catch(e){} S.splitter=null; }
    if (S.silentGain) { try{S.silentGain.disconnect();}catch(e){} S.silentGain=null; }
    if (S.audioCtx && S.audioCtx.state!=="closed") { try{S.audioCtx.close();}catch(e){} }
    S.audioCtx=null; S.analyserL=null; S.analyserR=null; S.analyserW=null; S.feedHub=null;
  }
  function startVisualiser() {
    teardownAudio();
    var ctx = new (window.AudioContext||window.webkitAudioContext)({ latencyHint: "interactive" });
    function mk(){ var a=ctx.createAnalyser(); a.fftSize=256; var sm=cfg().smoothing; a.smoothingTimeConstant=(typeof sm==="number"?sm:0.85); a.minDecibels=-90; a.maxDecibels=-10; return a; }
    var aL=mk(), aR=mk(), sp=ctx.createChannelSplitter(2), sg=ctx.createGain();
    var aW=ctx.createAnalyser(); aW.fftSize=2048; aW.smoothingTimeConstant=0;  // long mono window for the waveform
    // The hub is the single point the PCM feed schedules into; all the
    // analysers hang off it, so everything downstream is unchanged.
    var hub=ctx.createGain(); hub.gain.value=1;
    sg.gain.value=0;
    hub.connect(sp); sp.connect(aL,0); sp.connect(aR,1); aL.connect(sg); aR.connect(sg);
    hub.connect(aW); aW.connect(sg); sg.connect(ctx.destination);
    S.audioCtx=ctx; S.analyserL=aL; S.analyserR=aR; S.analyserW=aW; S.splitter=sp; S.silentGain=sg; S.feedHub=hub;
    S.pkL=new Float32Array(BARS); S.pkR=new Float32Array(BARS);
    if(ctx.state==="suspended") ctx.resume().catch(function(){});
  }

  // ── shared-memory PCM feed (the real audio) ──────────────────────────
  //  Squeezelite, run with -v, exports its decoded PCM to shared memory —
  //  the same mechanism piCorePlayer's meters use. Our proxy reads it and
  //  streams it here over SSE as base64 s16 stereo. We schedule it into the
  //  feed hub as a chain of AudioBuffers, so the existing analysers see the
  //  ROOM'S OWN AUDIO: every source works (streams included) and there is
  //  nothing to sync, because this is what the speakers are playing.
  //  If the feed isn't available (no -v, old proxy), we fall back to the
  //  legacy fetched-copy path and everything behaves exactly as before.
  function visFeedStart(){
    var es;
    try{ es=new EventSource(svcUrl("/vis")); }
    catch(e){ S.shmAvailable=false; return; }
    es.onmessage=function(ev){
      var m;
      try{ m=JSON.parse(ev.data); }catch(e){ return; }
      if(!m.available){ S.shmAvailable=false; return; }
      if(!S.shmAvailable){
        S.shmAvailable=true;
        console.log("Spectrum: squeezelite shared-memory audio available");
      }
      S.visLastMsg=Date.now();
      S.visRunning=!!m.running;
      if(m.pcm&&m.pcm.length&&S.audioCtx&&S.feedHub) visSchedule(m.pcm,m.rate||44100);
    };
    // es.onerror: EventSource auto-reconnects; staleness checks handle gaps.
  }
  function visSchedule(b64,rate){
    var ctx=S.audioCtx;
    // base64 -> Int16 interleaved stereo -> planar Float32
    var bin=atob(b64);
    var n=bin.length>>1;             // s16 count
    if(n<2) return;
    var frames=n>>1;                 // stereo frames
    var i16=new Int16Array(n);
    for(var i=0;i<n;i++){ i16[i]=(bin.charCodeAt(2*i)|(bin.charCodeAt(2*i+1)<<8))<<16>>16; }
    var buf=ctx.createBuffer(2,frames,rate);
    var L=buf.getChannelData(0),R=buf.getChannelData(1);
    for(var f=0;f<frames;f++){ L[f]=i16[2*f]/32768; R[f]=i16[2*f+1]/32768; }
    // Latency servo. The samples are produced against the DAC's clock and
    // consumed against the browser's audio clock — two different crystals,
    // even on one machine, so open-loop scheduling accumulates backlog (or
    // starves) without bound: meters that start spot-on and slowly drift.
    // Instead we hold the backlog at a constant small target by playing each
    // buffer up to ±0.5% fast/slow — far more than any real crystal mismatch,
    // and utterly invisible in a meter. Hard bounds catch pathological cases.
    // The target folds in visOffset, the by-eye trim: positive delays the
    // visuals, negative pulls them earlier. The floor is 10ms — below that
    // the feed can't reliably outrun its own arrival jitter. A starvation
    // at this aggressiveness costs a one-chunk dip that the 0.85 smoothing
    // and peak-hold swallow whole, which is a fair price for immediacy.
    var vo=(typeof cfg().visOffset==="number"?cfg().visOffset:0);
    var TARGET=Math.max(0.010,Math.min(0.35,0.030+vo));
    var now=ctx.currentTime;
    var backlog=S.playhead-now;
    if(backlog<0.004||backlog>0.45){ // starved or blown out: hard reset to target
      S.playhead=now+TARGET;
      backlog=TARGET;
    }
    var adj=1+Math.max(-0.005,Math.min(0.005,(backlog-TARGET)*0.1));
    var srcN=ctx.createBufferSource();
    srcN.buffer=buf;
    srcN.playbackRate.value=adj;
    srcN.connect(S.feedHub);
    try{ srcN.start(S.playhead); }catch(e){ return; }
    S.playhead+=buf.duration/adj;
    srcN.onended=function(){ try{srcN.disconnect();}catch(e){} };
  }

  //  Boot is tiny now: the visuals analyse the LOCAL player's real audio
  //  from squeezelite's shared-memory export, so there is no player
  //  discovery, no LMS session, no prediction to build and no sync to
  //  manage — squeezelite already aligned the players; we just watch ours.
  function boot(){
    S.phase="live";
    startVisualiser();
    visFeedStart();    // squeezelite shared-memory PCM — the room's own audio
  }

  // ── styles ────────────────────────────────────────────────────────
  function injectStyles() {
    if (document.getElementById("fa-sp-style")) return;
    var s = document.createElement("style");
    s.id = "fa-sp-style";
    s.textContent = [
      "#fa-sp-view{position:absolute;top:6px;left:42px;right:6px;bottom:6px;width:auto;height:auto;box-sizing:border-box;}",
      "#fa-sp-root{position:relative;width:100%;height:100%;box-sizing:border-box;background:#000000;border:1px solid rgba(255,255,255,0.10);border-radius:10px;overflow:hidden;-webkit-user-select:none;user-select:none;-webkit-tap-highlight-color:transparent;}",
      "#fa-sp-menu{position:absolute;top:0;left:0;right:0;bottom:0;display:flex;flex-direction:column;justify-content:center;padding:8px;overflow:hidden;box-sizing:border-box;--sp-f:1;}",
      "#fa-sp-cols{width:100%;column-width:calc(180px*var(--sp-f));column-gap:calc(12px*var(--sp-f));}",
      ".sp-col{display:block;break-inside:avoid;-webkit-column-break-inside:avoid;margin-bottom:calc(10px*var(--sp-f));}",
      ".sp-col-hdr{color:rgba(255,255,255,0.4);font-family:sans-serif;font-size:calc(11px*var(--sp-f));letter-spacing:2px;margin-bottom:calc(5px*var(--sp-f));text-align:center;}",
      ".sp-grid{display:grid;grid-template-columns:repeat(auto-fit,minmax(calc(72px*var(--sp-f)),1fr));gap:calc(6px*var(--sp-f));width:100%;}",
      ".sp-mbtn{margin:0;padding:calc(7px*var(--sp-f)) calc(4px*var(--sp-f));background:rgba(255,255,255,0.07);color:#dfe7f2;border:1px solid rgba(255,255,255,0.15);border-radius:calc(6px*var(--sp-f));font-family:sans-serif;font-size:calc(12px*var(--sp-f));cursor:pointer;text-align:center;white-space:nowrap;overflow:hidden;text-overflow:ellipsis;}",
      ".sp-mbtn:hover{background:#2a5fa0;color:#fff;border-color:#5ba3ff;}",
      ".sp-mbtn.sp-current{background:#1d3a5c;color:#fff;border-color:#5ba3ff;box-shadow:inset 0 0 0 1px #5ba3ff;}",
      ".sp-hint{color:rgba(255,255,255,0.35);font-family:sans-serif;font-size:calc(11px*var(--sp-f));margin-top:calc(10px*var(--sp-f));text-align:center;}",
      "#fa-sp-stage{position:absolute;top:0;left:0;right:0;bottom:0;}",
      "#fa-sp-canvas-wrap{position:absolute;top:10px;left:10px;right:10px;bottom:" + CANVAS_BOTTOM + "px;}",
      "#fa-sp-canvas{display:block;width:100%;height:100%;}",
      "#fa-sp-label{position:absolute;left:0;right:0;bottom:" + LABEL_BOTTOM + "px;height:20px;line-height:20px;font:12px sans-serif;color:rgba(255,255,255,0.45);text-align:center;letter-spacing:1px;}"
    ].join("\n");
    document.head.appendChild(s);
  }
})();
JSEOF

echo "✅ Created $ADDON_DIR/spectrum-addon.js"

ensure_kiosk_tabs

###############################################
# INJECT INTO kiosk-wrapper.html  (cache-busted)
###############################################
STAMP=$(date +%s)
# Remove any previous spectrum script tags (with or without ?v=...)
sed -i '/addons\/spectrum-config\.js/d; /addons\/spectrum-addon\.js/d' "$KIOSK_HTML"
# Re-add fresh, version-stamped tags so the kiosk always fetches the new file
sed -i "0,/<\/body>/s|</body>|  <script src=\"addons/spectrum-config.js?v=${STAMP}\"></script>\n  <script src=\"addons/spectrum-addon.js?v=${STAMP}\"></script>\n</body>|" "$KIOSK_HTML"
echo "✅ Injected spectrum scripts into kiosk-wrapper.html (cache-busted v=${STAMP})"

###############################################
# DONE
###############################################
echo ""
echo "Installed successfully:"
echo ""
echo "   Config  : ~/addons/spectrum-config.js"
echo "   Tab JS  : ~/addons/spectrum-addon.js  (stereo + menu + meters)"
echo "   Service : spectrum-stream (CORS audio proxy, port ${STREAM_PORT})"
echo ""
echo "   On the kiosk a single Vis tab appears."
echo "   (If no other addon is present, the vertical tab strip and a"
echo "    Weather tab are created automatically, so Vis still shows.)"
echo "   Tap it for a menu: Blue / Fire / Spectrum / LED Meters / VU Meters."
echo "   Pick one to watch it; '< Menu' (or tapping Vis again) goes back."
echo "   Your main player audio output is completely unaffected."
echo ""
if [ -n "${KIOSK_MENU:-}" ]; then
  echo "Spectrum addon installed. (The menu will handle the reboot once everything is done.)"
else
  read -rp "Reboot now? (y/n): " REBOOT_CHOICE
  case "$REBOOT_CHOICE" in
    [Yy]*)
      echo "Rebooting…"
      sudo reboot
      ;;
    *)
      echo "Reboot skipped."
      echo "Run: sudo systemctl restart squeezelite-vis"
      echo "Then refresh the kiosk page (the cache-bust forces a fresh load)."
      ;;
  esac
fi
