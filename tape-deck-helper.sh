#!/bin/bash
set -euo pipefail

###############################################
# TAPE DECK HELPER  — interactive edition
#
# Installs:
#   ~/addons/tape-analysis-server.py  — background service
#   /etc/systemd/system/tape-analysis.service
#   ~/addons/tape-config.js           — LMS + service config
#   ~/addons/tape-addon.js            — interactive kiosk tab
#
# The kiosk tab lets you:
#   1. See whatever is loaded in LMS right now
#   2. Pick a tape size (C46 / C60 / C74 / C90 / C100)
#   3. Press FIND PEAK LEVEL — the background service runs
#      ffmpeg on every track and reports back with a progress bar
#   4. See the full VFD-style display showing peak level,
#      VU meter, and Side A / Side B running order
#   5. Press PLAY PEAK LOOP to send the loudest moment to
#      your Squeezelite player on repeat so you can set levels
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
USER_HOME="$HOME"
CURRENT_USER="$USER"
ANALYSIS_PORT=2026

mkdir -p "$ADDON_DIR"

echo ""
echo "📼 Tape Deck Helper — interactive kiosk tab installer"
echo ""

###############################################
# KIOSK HTML CHECK
###############################################
if [ ! -f "$KIOSK_HTML" ]; then
  echo "❌ kiosk-wrapper.html not found at $KIOSK_HTML"
  echo "   Make sure kiosk-wrapper.html is in your home folder, then re-run."
  exit 1
fi

###############################################
# DEPENDENCY CHECK
###############################################
echo "Checking required packages (jq, curl, ffmpeg, python3)..."
MISSING=()
for pkg in jq curl ffmpeg python3; do
  command -v "$pkg" >/dev/null 2>&1 || MISSING+=("$pkg")
done
if [ "${#MISSING[@]}" -gt 0 ]; then
  echo "Installing: ${MISSING[*]}"
  kiosk_apt_update
  sudo apt install -y jq curl ffmpeg python3
else
  echo "All required packages already installed."
fi

echo "Checking for numpy (used for sample-accurate peak detection)..."
if ! python3 -c "import numpy" >/dev/null 2>&1; then
  echo "Installing python3-numpy..."
  kiosk_apt_update
  sudo apt install -y python3-numpy
else
  echo "numpy already installed."
fi

###############################################
# LMS CONNECTION
###############################################
CONFIG_FILE="$ADDON_DIR/tape-lms.conf"
[ -f "$CONFIG_FILE" ] && source "$CONFIG_FILE"

if [ -n "${KIOSK_MENU:-}" ]; then
  # Server was already entered/confirmed in the menu this run — don't ask
  # again; use the saved values.
  LMS_HOST="${LMS_HOST:-localhost}"
  LMS_PORT="${LMS_PORT:-9000}"
else
  echo ""
  read -rp "LMS server address [${LMS_HOST:-localhost}]: " IN
  LMS_HOST="${IN:-${LMS_HOST:-localhost}}"
  LMS_HOST="${LMS_HOST#http://}"
  LMS_HOST="${LMS_HOST#https://}"
  LMS_HOST="${LMS_HOST%/}"

  read -rp "LMS server port [${LMS_PORT:-9000}]: " IN
  LMS_PORT="${IN:-${LMS_PORT:-9000}}"
fi

cat > "$CONFIG_FILE" <<EOF
LMS_HOST="$LMS_HOST"
LMS_PORT="$LMS_PORT"
EOF

echo ""
echo "Testing LMS connection..."
PING=$(curl -s --max-time 5 \
  "http://${LMS_HOST}:${LMS_PORT}/jsonrpc.js" \
  -H "Content-Type: application/json" \
  -d '{"id":1,"method":"slim.request","params":["-",["serverstatus","0","0"]]}' || true)

if [ -z "$PING" ] || ! echo "$PING" | jq -e '.result' >/dev/null 2>&1; then
  echo "❌ Could not reach LMS at http://${LMS_HOST}:${LMS_PORT}"
  echo "   Tried: http://${LMS_HOST}:${LMS_PORT}/jsonrpc.js"
  echo "   Check the IP/port (enter just the IP, no http:// prefix)."
  exit 1
fi
echo "✅ Connected to LMS at ${LMS_HOST}:${LMS_PORT}"

###############################################
# ANALYSIS SERVICE PORT
###############################################
echo ""
PI_IP=$(hostname -I | awk '{print $1}')
echo "Detected Pi network IP: ${PI_IP}"
if [ -n "${KIOSK_NONINTERACTIVE:-}" ]; then
  echo "Analysis service port: ${ANALYSIS_PORT}"
else
  read -rp "Analysis service port [${ANALYSIS_PORT}]: " IN
  ANALYSIS_PORT="${IN:-${ANALYSIS_PORT}}"
fi

###############################################
# WRITE PYTHON ANALYSIS SERVER
###############################################
cat > "$ADDON_DIR/tape-analysis-server.py" <<'PY'
#!/usr/bin/env python3
"""
Tape Deck Analysis Service
Runs as a systemd service, listens on localhost:2026
Provides ffmpeg peak analysis for the kiosk tape tab.
"""
import sys, json, subprocess, urllib.parse, os, threading, argparse
import numpy as np

# ── args ──────────────────────────────────────
ap = argparse.ArgumentParser()
ap.add_argument("--addon-dir", default=os.path.expanduser("~/addons"))
ap.add_argument("--port",      type=int, default=2026)
ap.add_argument("--lms-host",  default="localhost")
ap.add_argument("--lms-port",  type=int, default=9000)
args = ap.parse_args()

LMS_HOST = args.lms_host
LMS_PORT = args.lms_port

CLIP_RAW  = os.path.join(args.addon_dir, "tape-peak-clip.wav")
CLIP_LOOP = os.path.join(args.addon_dir, "tape-peak-loop.wav")

# ── global state ──────────────────────────────
_lock       = threading.Lock()
_job_serial = [0]          # incremented on each new /analyze request
_state = {
    "status":        "idle",   # idle | running | done | error
    "total":         0,
    "current_index": 0,
    "current_track": "",
    "tracks":        [],
    "best_index":    -1,
    "clip_ready":    False,
    "error":         None,
}

# ── helpers ───────────────────────────────────
def resolve(url):
    if url.startswith("file://"):
        return urllib.parse.unquote(url[7:])
    return url

def stream_url(track):
    """Build an HTTP URL to stream this track's audio from LMS.
    Music lives on the server, not on the Pi, so we never touch local files —
    we ask LMS to serve the audio and ffmpeg reads it over the network."""
    tid = track.get("id")
    if tid is None:
        return None
    return f"http://{LMS_HOST}:{LMS_PORT}/music/{tid}/download"

def probe_audio(src):
    """Get native sample rate + channel count without resampling or
    downmixing anything — resampling can itself shift the true peak."""
    cmd = ["ffprobe", "-v", "error", "-select_streams", "a:0",
           "-show_entries", "stream=sample_rate,channels",
           "-of", "json", src]
    r = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                        text=True, timeout=30)
    info = json.loads(r.stdout)
    streams = info.get("streams") or []
    if not streams:
        raise RuntimeError("no audio stream found")
    s = streams[0]
    return int(s["sample_rate"]), int(s["channels"])

def find_peak(src, duration):
    """Decode to raw float32 PCM and find the exact peak sample with numpy.
    Streamed in bounded chunks rather than loaded all at once — a 4-minute
    song is trivial either way, but a long live side or podcast-length
    track could otherwise pull tens to hundreds of MB into RAM on the Pi.
    Chunking keeps memory flat regardless of track length while still
    being sample-accurate for both the dB level and the timestamp."""
    try:
        sr, ch = probe_audio(src)
    except Exception as e:
        return None, None, f"ffprobe failed: {e}"

    cmd = ["ffmpeg", "-nostats", "-hide_banner", "-loglevel", "error",
           "-i", src, "-map", "0:a:0", "-vn",
           "-f", "f32le", "-acodec", "pcm_f32le",
           "pipe:1"]
    try:
        proc = subprocess.Popen(cmd, stdout=subprocess.PIPE,
                                stderr=subprocess.PIPE)
    except Exception as e:
        return None, None, str(e)

    BYTES_PER_SAMPLE = 4   # f32le
    frame_bytes  = BYTES_PER_SAMPLE * ch
    CHUNK_FRAMES = 1 << 18   # ~2MB per chunk at stereo f32 — flat memory use
    CHUNK_BYTES  = CHUNK_FRAMES * frame_bytes

    # Drain stderr on a side thread so ffmpeg can never block on a full
    # stderr pipe while we're only reading stdout.
    stderr_chunks = []
    def _drain_stderr():
        try:
            stderr_chunks.append(proc.stderr.read())
        except Exception:
            pass
    err_thread = threading.Thread(target=_drain_stderr, daemon=True)
    err_thread.start()

    best_amp       = -1.0
    best_frame_idx = 0
    frames_seen    = 0
    leftover       = b""

    try:
        while True:
            chunk = proc.stdout.read(CHUNK_BYTES)
            if not chunk:
                break
            buf = leftover + chunk
            usable = (len(buf) // frame_bytes) * frame_bytes
            leftover = buf[usable:]
            if usable == 0:
                continue
            samples = np.frombuffer(buf[:usable], dtype="<f4").reshape(-1, ch)
            abs_samples = np.abs(samples)
            flat_idx = int(np.argmax(abs_samples))
            local_frame_idx, _chan_idx = np.unravel_index(flat_idx, abs_samples.shape)
            local_amp = float(abs_samples.flat[flat_idx])
            if local_amp > best_amp:
                best_amp       = local_amp
                best_frame_idx = frames_seen + int(local_frame_idx)
            frames_seen += samples.shape[0]
    finally:
        try:
            proc.stdout.close()
        except Exception:
            pass
        err_thread.join(timeout=5)
        try:
            proc.wait(timeout=300)
        except Exception:
            proc.kill()

    if frames_seen == 0:
        stderr_txt = (stderr_chunks[0] if stderr_chunks else b"").decode(errors="replace")[:300]
        return None, None, f"no audio data decoded: {stderr_txt}" if stderr_txt else "no audio data decoded"

    if best_amp <= 0.0:
        return None, None, "silent track / no peak detected"

    peak_db   = 20.0 * np.log10(best_amp)   # >0 dBFS means an actual digital over
    peak_time = best_frame_idx / sr

    return round(float(peak_db), 2), round(float(peak_time), 3), None

def make_clip(src, peak_time):
    start = max(0.0, float(peak_time) - 1.5)
    # src may be local path or http URL — ffmpeg handles both
    subprocess.run(
        ["ffmpeg", "-y", "-loglevel", "error",
         "-ss", str(start), "-i", src, "-t", "3", CLIP_RAW],
        check=True, timeout=60
    )
    # Write a concat list repeating the 3-second clip 20 times (~60 seconds)
    concat_list = CLIP_RAW + ".txt"
    with open(concat_list, "w") as f:
        for _ in range(20):
            f.write(f"file '{CLIP_RAW}'\n")
    subprocess.run(
        ["ffmpeg", "-y", "-loglevel", "error",
         "-f", "concat", "-safe", "0", "-i", concat_list,
         "-c", "copy", CLIP_LOOP],
        check=True, timeout=60
    )
    os.remove(concat_list)

# ── analysis thread ───────────────────────────
def run_analysis(tracks, job_id):
    results   = []
    best_index = -1
    best_db    = None

    for i, t in enumerate(tracks):
        with _lock:
            if _job_serial[0] != job_id:
                return          # superseded by a newer request
            _state["current_index"] = i
            _state["current_track"] = t["title"]

        # Prefer a local file if it actually exists on this Pi; otherwise
        # stream the audio from LMS over HTTP (music lives on the server).
        local = resolve(t["url"])
        if os.path.isfile(local):
            src = local
        else:
            src = stream_url(t)

        entry = {
            "title":    t["title"],
            "duration": t["duration"],
            "src":      src,
            "peak_db":  None,
            "peak_time": None,
            "error":    None,
        }

        if not src:
            entry["error"] = "no file and no track id to stream"
        else:
            db, t_pos, err = find_peak(src, t["duration"])
            if err:
                entry["error"] = err
            else:
                entry["peak_db"]   = db
                entry["peak_time"] = t_pos
                if best_db is None or db > best_db:
                    best_db    = db
                    best_index = i

        results.append(entry)
        with _lock:
            if _job_serial[0] != job_id:
                return
            _state["tracks"] = results[:]

    # Build the peak loop clip
    clip_ok = False
    if best_index >= 0:
        try:
            bi = results[best_index]
            make_clip(bi["src"], bi["peak_time"])
            clip_ok = True
        except Exception as e:
            print(f"Clip error: {e}", file=sys.stderr)

    with _lock:
        if _job_serial[0] != job_id:
            return
        _state.update({
            "status":     "done",
            "best_index": best_index,
            "tracks":     results,
            "clip_ready": clip_ok,
        })

# ── HTTP handler ──────────────────────────────
from http.server import HTTPServer, BaseHTTPRequestHandler
import json as _json

class Handler(BaseHTTPRequestHandler):
    def log_message(self, *a): pass   # silence access log

    def _cors(self):
        self.send_header("Access-Control-Allow-Origin",  "*")
        self.send_header("Access-Control-Allow-Methods", "GET, POST, OPTIONS")
        self.send_header("Access-Control-Allow-Headers", "Content-Type")

    def send_json(self, code, data):
        body = _json.dumps(data).encode()
        self.send_response(code)
        self._cors()
        self.send_header("Content-Type",   "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_OPTIONS(self):
        self.send_response(200)
        self._cors()
        self.end_headers()

    def do_GET(self):
        if self.path == "/progress":
            with _lock:
                self.send_json(200, dict(_state))

        elif self.path == "/clip.wav":
            if os.path.isfile(CLIP_LOOP):
                with open(CLIP_LOOP, "rb") as f:
                    data = f.read()
                self.send_response(200)
                self._cors()
                self.send_header("Content-Type",   "audio/wav")
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)
            else:
                self.send_json(404, {"error": "no clip yet"})

        elif self.path == "/ping":
            self.send_json(200, {"ok": True})

        else:
            self.send_json(404, {"error": "not found"})

    def _proxy_lms(self, body):
        """Forward a JSON-RPC request to LMS and return the response with CORS headers."""
        import urllib.request as _ur
        try:
            req = _ur.Request(
                f"http://{LMS_HOST}:{LMS_PORT}/jsonrpc.js",
                data=body,
                method="POST",
                headers={
                    "Content-Type":   "application/json",
                    "Content-Length": str(len(body)),
                    "Accept":         "application/json",
                    "Connection":     "close",
                    "User-Agent":     "tape-deck-helper",
                },
            )
            resp = _ur.urlopen(req, timeout=15)
            data = resp.read()
            self.send_response(200)
            self._cors()
            self.send_header("Content-Type",   "application/json")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)
        except Exception as e:
            self.send_json(502, {"error": f"LMS proxy error: {e}"})

    def do_POST(self):
        length = int(self.headers.get("Content-Length", 0))
        body   = self.rfile.read(length)

        if self.path == "/lms":
            self._proxy_lms(body)
            return

        if self.path == "/analyze":
            try:
                data   = _json.loads(body)
                tracks = data.get("tracks", [])
            except Exception:
                self.send_json(400, {"error": "invalid JSON"})
                return

            with _lock:
                _job_serial[0] += 1
                job_id = _job_serial[0]
                _state.update({
                    "status":        "running",
                    "total":         len(tracks),
                    "current_index": 0,
                    "current_track": "",
                    "tracks":        [],
                    "best_index":    -1,
                    "clip_ready":    False,
                    "error":         None,
                })

            t = threading.Thread(
                target=run_analysis, args=(tracks, job_id), daemon=True
            )
            t.start()
            self.send_json(200, {"status": "started", "total": len(tracks)})

        elif self.path == "/reset":
            with _lock:
                _job_serial[0] += 1
                _state.update({
                    "status": "idle", "tracks": [],
                    "best_index": -1, "clip_ready": False, "error": None,
                })
            self.send_json(200, {"status": "reset"})

        else:
            self.send_json(404, {"error": "not found"})

if __name__ == "__main__":
    srv = HTTPServer(("0.0.0.0", args.port), Handler)
    print(f"Tape analysis server on 0.0.0.0:{args.port}", flush=True)
    srv.serve_forever()
PY

echo "✅ Wrote $ADDON_DIR/tape-analysis-server.py"

###############################################
# SYSTEMD SERVICE
###############################################
sudo bash -c "cat > /etc/systemd/system/tape-analysis.service <<EOF
[Unit]
Description=Tape Deck Analysis Service
After=network.target

[Service]
Type=simple
User=${CURRENT_USER}
WorkingDirectory=${USER_HOME}/addons
ExecStart=/usr/bin/python3 ${USER_HOME}/addons/tape-analysis-server.py --addon-dir ${USER_HOME}/addons --port ${ANALYSIS_PORT} --lms-host ${LMS_HOST} --lms-port ${LMS_PORT}
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF"

sudo systemctl daemon-reload
sudo systemctl enable tape-analysis
sudo systemctl restart tape-analysis
sleep 2

if sudo systemctl is-active --quiet tape-analysis; then
  echo "✅ tape-analysis service running on port ${ANALYSIS_PORT}"
else
  echo "⚠️  tape-analysis service failed to start — check: sudo journalctl -u tape-analysis"
fi

###############################################
# WRITE tape-config.js
###############################################
cat > "$ADDON_DIR/tape-config.js" <<EOF
window.TAPE_ADDON = {
  enabled:      true,
  lmsHost:      "${LMS_HOST}",
  lmsPort:      ${LMS_PORT},
  analysisPort: ${ANALYSIS_PORT},
  piIp:         "${PI_IP}"
};
EOF

echo "✅ Created $ADDON_DIR/tape-config.js"

###############################################
# WRITE tape-addon.js
###############################################
cat <<'JSEOF' > "$ADDON_DIR/tape-addon.js"
// KioskTabs (the shared tab strip) comes from addons/kiosk-tabs.js, which the
// kiosk page loads before this file.
(function () {
  // ── state ────────────────────────────────────────────────────────
  const S = {
    phase:        "init",
    players:      [],
    playerId:     null,
    playerName:   null,
    tracks:       [],
    album:        "",
    artist:       "",
    sideLen:      2700,
    tapeLabel:    "C90",
    allowReorder: false,
    analysis:     null,
    plan:         null,
    loopPlaying:  false,
    errorMsg:     "",
  };

  let pollTimer = null;

  // ── config (from tape-config.js) ─────────────────────────────────
  function cfg()  { return window.TAPE_ADDON || {}; }
  // All LMS calls go via our local analysis service which adds CORS headers.
  // Direct calls to LMS from the browser fail because LMS does not send
  // Access-Control-Allow-Origin headers on its JSON-RPC endpoint.
  function svcUrl(p)   { return `http://127.0.0.1:${cfg().analysisPort || 2026}${p}`; }

  // ── LMS helpers ──────────────────────────────────────────────────
  async function lms(params) {
    const r = await fetch(svcUrl("/lms"), {
      method:  "POST",
      headers: { "Content-Type": "application/json" },
      body:    JSON.stringify({ id: 1, method: "slim.request", params }),
    });
    if (!r.ok) throw new Error(`LMS proxy HTTP ${r.status}`);
    const j = await r.json();
    return j.result;
  }

  async function fetchPlayers() {
    const r = await lms(["-", ["players", "0", "20"]]);
    return (r && r.players_loop) ? r.players_loop : [];
  }

  async function fetchPlaylist(pid) {
    const r = await lms([pid, ["status", "0", "999", "tags:tdulaK"]]);
    if (!r) return { tracks: [], album: "", artist: "" };
    const loop = r.playlist_loop || [];
    const tracks = loop.map((t, i) => ({
      _idx:     i,
      id:       t.id       || null,
      title:    t.title    || "Unknown",
      duration: parseFloat(t.duration) || 0,
      url:      t.url      || "",
      album:    t.album    || "",
      artist:   t.artist   || "",
    }));
    const album  = (tracks[0] && tracks[0].album)  || r.current_title || "";
    const artist = (tracks[0] && tracks[0].artist) || "";
    return { tracks, album, artist };
  }

  async function lmsPlay(pid, fileUrl) {
    await lms([pid, ["playlist", "play", fileUrl]]);
    await lms([pid, ["playlist", "repeat", "1"]]);
  }

  async function lmsStop(pid) {
    await lms([pid, ["playlist", "repeat", "0"]]);
    await lms([pid, ["stop"]]);
  }

  // ── analysis service helpers ──────────────────────────────────────
  async function svcPing() {
    const r = await fetch(svcUrl("/ping"), { method: "GET" });
    return r.ok;
  }

  async function svcAnalyze(tracks) {
    const r = await fetch(svcUrl("/analyze"), {
      method:  "POST",
      headers: { "Content-Type": "application/json" },
      body:    JSON.stringify({ tracks }),
    });
    if (!r.ok) throw new Error(`Analysis service error ${r.status}`);
    return r.json();
  }

  async function svcProgress() {
    const r = await fetch(svcUrl("/progress"));
    if (!r.ok) throw new Error("progress fetch failed");
    return r.json();
  }

  // ── tape side planning ────────────────────────────────────────────

  // Keep album running order, find best flip point
  function bestSplit(tracks, sideLen) {
    const dur = tracks.map(t => t.duration);
    let best = null;
    for (let i = 1; i < tracks.length; i++) {
      const a = dur.slice(0, i).reduce((s, d) => s + d, 0);
      const b = dur.slice(i).reduce((s, d) => s + d, 0);
      if (a <= sideLen && b <= sideLen) {
        const gap     = (sideLen - a) + (sideLen - b);
        const balance = Math.abs(a - b);
        if (best === null || gap < best.gap ||
            (gap === best.gap && balance < best.balance)) {
          best = { gap, balance, split: i, aUsed: a, bUsed: b };
        }
      }
    }
    if (!best) return null;
    return {
      sideA:     tracks.slice(0, best.split),
      sideB:     tracks.slice(best.split),
      aUsed:     best.aUsed,
      bUsed:     best.bUsed,
      aSpare:    sideLen - best.aUsed,
      bSpare:    sideLen - best.bUsed,
      reordered: false,
    };
  }

  // Reorder tracks for best fit using subset-sum DP
  function bestFit(tracks, sideLen) {
    const durs = tracks.map(t => Math.round(t.duration));
    // achievable[total_seconds] = [track indices on side A]
    const achievable = new Map([[0, []]]);
    for (let i = 0; i < tracks.length; i++) {
      const d = durs[i];
      for (const [s, idxs] of [...achievable.entries()]) {
        const ns = s + d;
        if (ns <= sideLen && !achievable.has(ns)) {
          achievable.set(ns, [...idxs, i]);
        }
      }
    }
    const bestSum   = Math.max(...achievable.keys());
    const sideAIdx  = new Set(achievable.get(bestSum));
    const sideA     = tracks.filter((_, i) => sideAIdx.has(i));
    const sideB     = tracks.filter((_, i) => !sideAIdx.has(i));
    const aUsed     = sideA.reduce((s, t) => s + t.duration, 0);
    const bUsed     = sideB.reduce((s, t) => s + t.duration, 0);
    if (bUsed > sideLen) return null;
    return { sideA, sideB, aUsed, bUsed,
             aSpare: sideLen - aUsed, bSpare: sideLen - bUsed,
             reordered: true };
  }

  // ── formatting ────────────────────────────────────────────────────
  function fmtT(s) {
    s = Math.round(s);
    return Math.floor(s / 60) + ":" + String(s % 60).padStart(2, "0");
  }

  function esc(s) {
    return String(s || "")
      .replace(/&/g, "&amp;").replace(/</g, "&lt;")
      .replace(/>/g, "&gt;").replace(/"/g, "&quot;");
  }

  // ── UI helpers ────────────────────────────────────────────────────
  function view() { return document.getElementById("fa-tape-view"); }

  function setHTML(html) {
    // Any screen change stops the ready-view auto-scroll so timers never stack.
    if (typeof stopReadyAutoScroll === "function") stopReadyAutoScroll();
    const v = view();
    if (v) v.innerHTML = html;
  }

  // ── phase renderers ───────────────────────────────────────────────

  function renderLoading(msg) {
    setHTML(`
      <div class="td-center">
        <div class="td-spinner-glyph">◈</div>
        <div class="td-loading-msg">${esc(msg)}</div>
      </div>`);
  }

  function renderError(msg) {
    setHTML(`
      <div class="td-center">
        <div class="td-err-glyph">✕</div>
        <div class="td-err-msg">${esc(msg)}</div>
        <button class="td-btn td-btn-retry" id="td-retry-btn">↺ RETRY</button>
      </div>`);
    const btn = document.getElementById("td-retry-btn");
    if (btn) btn.addEventListener("click", boot);
  }

  function renderPlayerSelect() {
    const btns = S.players.map(p =>
      `<div class="td-player-btn" data-id="${esc(p.playerid)}">${esc(p.name)}</div>`
    ).join("");
    setHTML(`
      <div class="td-phase-label">SELECT PLAYER</div>
      <div class="td-player-grid">${btns}</div>`);

    view().querySelectorAll(".td-player-btn").forEach(btn => {
      btn.addEventListener("click", async () => {
        S.playerId   = btn.dataset.id;
        S.playerName = btn.textContent;
        S.phase      = "loading";
        renderLoading("Reading playlist…");
        await loadPlaylist();
      });
    });
  }

  function renderReady() {
    const totalDur = S.tracks.reduce((s, t) => s + t.duration, 0);

    // Does the album fit on the selected tape (two sides)?
    // Quick check: total must fit two sides, and the single longest track
    // must fit one side (you can't split a track across the flip).
    function fitStatus(total, sideLen) {
      const cap = sideLen * 2;
      const longest = S.tracks.reduce((m, t) => Math.max(m, t.duration), 0);
      if (longest > sideLen) {
        return { cls: "td-fit-no",
                 msg: `✕ One track (${fmtT(longest)}) is longer than a ${fmtT(sideLen)} side` };
      }
      if (total > cap) {
        return { cls: "td-fit-no",
                 msg: `✕ Too long by ${fmtT(total - cap)} — needs a bigger tape` };
      }
      const spare = cap - total;
      if (spare < 120) {
        return { cls: "td-fit-tight",
                 msg: `▲ Fits, but tight — only ${fmtT(spare)} spare across both sides` };
      }
      return { cls: "td-fit-ok",
               msg: `✓ Fits with ${fmtT(spare)} to spare across both sides` };
    }
    const fit = fitStatus(totalDur, S.sideLen);

    // Suggest the smallest tape that fits comfortably, for the hint
    const tapeSizes = [
      { label: "C46",  len: 1380 },
      { label: "C60",  len: 1800 },
      { label: "C74",  len: 2220 },
      { label: "C90",  len: 2700 },
      { label: "C100", len: 3000 },
    ];
    const tapeBtns = tapeSizes.map(t =>
      `<div class="td-tape-btn${S.sideLen === t.len ? " active" : ""}" data-len="${t.len}">${t.label}</div>`
    ).join("");

    const trackRows = S.tracks.map((t, i) =>
      `<div class="td-rtrack">
        <span class="td-rtrack-num">${i + 1}</span>
        <span class="td-rtrack-name">${esc(t.title)}</span>
        <span class="td-rtrack-dur">${fmtT(t.duration)}</span>
       </div>`
    ).join("");

    setHTML(`
      <div class="td-ready-header">
        <div class="td-ready-album">${esc(S.album || "Unknown Album")}${S.artist ? " — " + esc(S.artist) : ""}</div>
        <div class="td-ready-meta">${S.tracks.length} tracks &nbsp;·&nbsp; ${fmtT(totalDur)}</div>
      </div>

      <div class="td-tape-row">
        <span class="td-tape-row-label">TAPE</span>
        <div class="td-tape-btns">${tapeBtns}</div>
        <span class="td-tape-side-note">per side: ${fmtT(S.sideLen)}</span>
      </div>

      <div class="td-fit ${fit.cls}" id="td-fit-line">${fit.msg}</div>

      <div class="td-tape-row">
        <span class="td-tape-row-label">ORDER</span>
        <div class="td-tape-btns">
          <div class="td-tape-btn${!S.allowReorder ? " active" : ""}" data-reorder="0">Album order</div>
          <div class="td-tape-btn${S.allowReorder ? " active" : ""}" data-reorder="1">Best fit</div>
        </div>
        <span class="td-tape-side-note">${S.allowReorder ? "tracks reordered for best fit" : "tracks in album running order"}</span>
      </div>

      <div class="td-rtrack-list">${trackRows}</div>

      <div class="td-ready-footer">
        <button class="td-btn td-btn-analyse" id="td-analyse-btn">⊛ FIND PEAK LEVEL</button>
        <button class="td-btn td-btn-refresh" id="td-refresh-btn">↺ REFRESH</button>
      </div>`);

    // Tape size buttons
    view().querySelectorAll(".td-tape-btn[data-len]").forEach(btn => {
      btn.addEventListener("click", () => {
        S.sideLen   = parseInt(btn.dataset.len, 10);
        S.tapeLabel = btn.textContent;
        view().querySelectorAll(".td-tape-btn[data-len]").forEach(b => b.classList.remove("active"));
        btn.classList.add("active");
        const note = view().querySelector(".td-tape-side-note");
        if (note) note.textContent = "per side: " + fmtT(S.sideLen);
        // Refresh the fit status line for the new tape size
        const fitLine = document.getElementById("td-fit-line");
        if (fitLine) {
          const f = fitStatus(totalDur, S.sideLen);
          fitLine.className = "td-fit " + f.cls;
          fitLine.textContent = f.msg;
        }
      });
    });

    // Order buttons
    view().querySelectorAll(".td-tape-btn[data-reorder]").forEach(btn => {
      btn.addEventListener("click", () => {
        S.allowReorder = btn.dataset.reorder === "1";
        view().querySelectorAll(".td-tape-btn[data-reorder]").forEach(b => b.classList.remove("active"));
        btn.classList.add("active");
      });
    });

    const aBtn = document.getElementById("td-analyse-btn");
    if (aBtn) aBtn.addEventListener("click", startAnalysis);

    const rBtn = document.getElementById("td-refresh-btn");
    if (rBtn) rBtn.addEventListener("click", async () => {
      S.phase = "loading";
      renderLoading("Refreshing playlist…");
      await loadPlaylist();
    });

    // Gently auto-scroll the track list if the album is too long to fit
    startReadyAutoScroll();
  }

  // ── ready-view auto-scroll ──────────────────────────────────────
  // If the loaded album has more tracks than fit, slowly drift the list
  // down so you can read them all, pause at the bottom, ease back to the
  // top, and repeat. Cancelled whenever the view changes.
  let _readyScrollTimer = null;
  let _readyScrollRAF   = null;

  function stopReadyAutoScroll() {
    if (_readyScrollTimer) { clearTimeout(_readyScrollTimer); _readyScrollTimer = null; }
    if (_readyScrollRAF)   { cancelAnimationFrame(_readyScrollRAF); _readyScrollRAF = null; }
  }

  function startReadyAutoScroll() {
    stopReadyAutoScroll();
    const list = view() && view().querySelector(".td-rtrack-list");
    if (!list) return;

    // Wait a moment for layout, then only run if it actually overflows
    _readyScrollTimer = setTimeout(function begin() {
      const max = list.scrollHeight - list.clientHeight;
      if (max <= 4) return;   // everything fits — no scroll needed

      const PAUSE = 2500;     // ms to dwell at top and bottom
      const SPEED = 0.35;     // px per frame — slow, readable drift

      function glide(toBottom) {
        function step() {
          // Bail if the list has gone (view changed)
          if (!document.body.contains(list)) { stopReadyAutoScroll(); return; }
          const cur = list.scrollTop;
          if (toBottom) {
            if (cur >= max - 1) {
              _readyScrollTimer = setTimeout(() => glide(false), PAUSE);
              return;
            }
            list.scrollTop = Math.min(max, cur + SPEED * 2);
          } else {
            if (cur <= 1) {
              _readyScrollTimer = setTimeout(() => glide(true), PAUSE);
              return;
            }
            list.scrollTop = Math.max(0, cur - SPEED * 2);
          }
          _readyScrollRAF = requestAnimationFrame(step);
        }
        step();
      }

      _readyScrollTimer = setTimeout(() => glide(true), PAUSE);
    }, 600);
  }

  let _analStartTime = null;
  let _lastDone = -1;        // completed-track count at last full render
  let _lastActive = -1;      // active row index at last scroll

  function renderAnalysing(prog) {
    if (!_analStartTime) _analStartTime = Date.now();
    const elapsed  = Math.floor((Date.now() - _analStartTime) / 1000);
    const elapsedS = Math.floor(elapsed % 60);
    const elapsedM = Math.floor(elapsed / 60);
    const elapsedStr = elapsedM > 0
      ? `${elapsedM}m ${elapsedS}s` : `${elapsedS}s`;
    const done = prog.tracks ? prog.tracks.length : 0;
    const pct = prog.total > 0
      ? Math.round((done / prog.total) * 100) : 0;

    // If nothing has actually progressed since the last render, just refresh
    // the elapsed-time readout in place. This avoids rebuilding the whole list
    // and re-triggering the scroll on every poll, which made a single
    // in-progress track look like it was being scanned repeatedly.
    if (done === _lastDone && document.querySelector(".td-ascan-list")) {
      const meta = document.querySelector(".td-ascan-meta");
      if (meta) meta.innerHTML = `${done} / ${prog.total} &nbsp;·&nbsp; ${elapsedStr}`;
      return;
    }
    _lastDone = done;

    // Track which one has the loudest peak so far, to highlight it live
    let bestSoFar = -1, bestDb = null;
    if (prog.tracks) {
      prog.tracks.forEach((t, i) => {
        if (t.peak_db !== null && (bestDb === null || t.peak_db > bestDb)) {
          bestDb = t.peak_db; bestSoFar = i;
        }
      });
    }

    // Build a row for every track in S.tracks, showing live state
    const rows = S.tracks.map((t, i) => {
      const result = prog.tracks && prog.tracks[i] ? prog.tracks[i] : null;
      let stateCls, glyph, info;

      if (result) {
        // completed
        if (result.error) {
          stateCls = "td-ascan-err";
          glyph    = "✕";
          info     = "error";
        } else {
          stateCls = (i === bestSoFar) ? "td-ascan-best" : "td-ascan-done";
          glyph    = (i === bestSoFar) ? "★" : "✓";
          info     = (result.peak_db !== null ? result.peak_db + " dB" : "");
        }
      } else if (i === done) {
        // currently scanning
        stateCls = "td-ascan-now";
        glyph    = "◈";
        info     = "scanning…";
      } else {
        // pending
        stateCls = "td-ascan-wait";
        glyph    = "·";
        info     = "";
      }

      const rowId = (i === done) ? ' id="td-ascan-active"' : "";
      return `
        <div class="td-ascan-row ${stateCls}"${rowId}>
          <span class="td-ascan-glyph">${glyph}</span>
          <span class="td-ascan-name">${esc(t.title)}</span>
          <span class="td-ascan-info">${info}</span>
        </div>`;
    }).join("");

    setHTML(`
      <div class="td-ascan-header">
        <div class="td-ascan-title">⊛ FINDING PEAK LEVEL</div>
        <div class="td-ascan-meta">${done} / ${prog.total} &nbsp;·&nbsp; ${elapsedStr}</div>
      </div>
      <div class="td-anal-bar-wrap">
        <div class="td-anal-bar" style="width:${pct}%"></div>
      </div>
      <div class="td-ascan-list">${rows}</div>
      <div class="td-ascan-note">Streaming each track from LMS and scanning with ffmpeg — please wait.</div>
    `);

    // Only scroll when the active row has actually moved to a new track
    if (done !== _lastActive) {
      _lastActive = done;
      const active = document.getElementById("td-ascan-active");
      if (active && active.scrollIntoView) {
        active.scrollIntoView({ block: "center", behavior: "smooth" });
      }
    }
  }

  function renderResults() {
    const an   = S.analysis;
    const plan = S.plan;
    if (!an || !plan) { renderReady(); return; }

    const best = an.best_index >= 0 ? an.tracks[an.best_index] : null;
    const peakDb   = best ? best.peak_db   : null;
    const peakTime = best ? best.peak_time : null;
    const peakTrack = best ? best.title    : "—";

    // VU bar: map -60→0 dB to 0→100%
    const vuPct = peakDb !== null
      ? Math.max(0, Math.min(100, ((peakDb + 60) / 60) * 100)) : 0;

    // Track squares — colour by which side each original track landed on
    const sideASet = new Set(plan.sideA.map(t => t._idx));
    const squares = S.tracks.map((t, i) => {
      const side = sideASet.has(i) ? "a" : "b";
      return `<div class="td-sq td-sq-${side}" title="${esc(t.title)}">${i + 1}</div>`;
    }).join("");

    const aFill = Math.min(100, (plan.aUsed / S.sideLen) * 100);
    const bFill = Math.min(100, (plan.bUsed / S.sideLen) * 100);

    const sideATracks = plan.sideA;
    const sideBTracks = plan.sideB;

    function trackList(tracks) {
      if (!tracks.length) return `<div class="td-strack" style="opacity:.4">— empty —</div>`;
      return tracks.map(t =>
        `<div class="td-strack">
          <span class="td-strack-name">${esc(t.title)}</span>
          <span class="td-strack-dur">${fmtT(t.duration)}</span>
         </div>`
      ).join("");
    }

    setHTML(`

      <div class="td-res-header">
        <div class="td-res-album">${esc(S.album || "Unknown Album")}${S.artist ? " — " + esc(S.artist) : ""}</div>
        <div class="td-tape-badge">${esc(S.tapeLabel)}</div>
      </div>

      <div class="td-peak">
        <div class="td-peak-label">⊛ PEAK LEVEL</div>
        <div class="td-peak-track">${esc(peakTrack)} &nbsp; @ &nbsp; ${fmtT(peakTime || 0)}</div>
        <div class="td-vu-row">
          <div class="td-vu-wrap"><div class="td-vu-bar" style="width:${vuPct.toFixed(1)}%"></div></div>
          <div class="td-vu-db">${peakDb !== null ? peakDb + " dB" : "—"}</div>
        </div>
      </div>

      <div class="td-squares">
        ${squares}
        <div class="td-sq-legend">
          <span class="td-sq-leg-a">◀ SIDE A</span>
          <span class="td-sq-leg-b">SIDE B ▶</span>
        </div>
      </div>

      <div class="td-sides">

        <div class="td-side td-side-a">
          <div class="td-side-hdr">
            <span class="td-side-lbl">◀ SIDE A</span>
            <span class="td-side-time">${fmtT(plan.aUsed)}</span>
          </div>
          <div class="td-strack-list">${trackList(sideATracks)}</div>
          <div class="td-fill-wrap"><div class="td-fill-bar td-fill-a" style="width:${aFill.toFixed(1)}%"></div></div>
          <div class="td-spare">${fmtT(plan.aSpare)} remaining</div>
        </div>

        <div class="td-side td-side-b">
          <div class="td-side-hdr">
            <span class="td-side-lbl">SIDE B ▶</span>
            <span class="td-side-time">${fmtT(plan.bUsed)}</span>
          </div>
          <div class="td-strack-list">${trackList(sideBTracks)}</div>
          <div class="td-fill-wrap"><div class="td-fill-bar td-fill-b" style="width:${bFill.toFixed(1)}%"></div></div>
          <div class="td-spare">${fmtT(plan.bSpare)} remaining</div>
        </div>

      </div>

      <div class="td-controls">
        <button class="td-btn td-btn-play" id="td-play-btn">▶ PLAY PEAK LOOP</button>
        <button class="td-btn td-btn-stop" id="td-stop-btn" style="display:none">⏹ STOP</button>
        <button class="td-btn td-btn-load" id="td-load-btn">⏺ RECORD SIDE A</button>
        <button class="td-btn td-btn-replan" id="td-replan-btn">↺ RE-PLAN</button>
      </div>`);

    // Play peak loop
    const playBtn = document.getElementById("td-play-btn");
    const stopBtn = document.getElementById("td-stop-btn");
    const loadBtn = document.getElementById("td-load-btn");
    const replanBtn = document.getElementById("td-replan-btn");

    if (playBtn) {
      playBtn.addEventListener("click", async () => {
        if (!an.clip_ready) {
          alert("Peak clip not ready yet — wait for analysis to fully complete then try again.");
          return;
        }
        try {
          // Use the Pi's real network IP so LMS (on another machine) can fetch the clip
          const clipUrl = `http://${cfg().piIp}:${cfg().analysisPort}/clip.wav`;
          await lms([S.playerId, ["playlist", "play", clipUrl]]);
          await lms([S.playerId, ["playlist", "repeat", "1"]]);
          S.loopPlaying = true;
          playBtn.style.display = "none";
          if (stopBtn) stopBtn.style.display = "";
        } catch (e) {
          alert("Could not start playback: " + e.message);
        }
      });
    }

    if (stopBtn) {
      stopBtn.addEventListener("click", async () => {
        try {
          await lmsStop(S.playerId);
          S.loopPlaying = false;
          stopBtn.style.display = "none";
          if (playBtn) playBtn.style.display = "";
        } catch (e) { console.error(e); }
      });
    }

    if (loadBtn) {
      loadBtn.addEventListener("click", async () => {
        const sideAIds = plan.sideA.map(t => t.id).filter(id => id != null);
        if (!sideAIds.length) {
          alert("No track IDs available to load — try Refresh and analyse again.");
          return;
        }
        // Stop the peak loop if it's still playing
        if (S.loopPlaying) {
          try { await lmsStop(S.playerId); } catch (e) {}
          S.loopPlaying = false;
        }
        // Hand off to the guided record flow, starting with Side A
        recordSide("A");
      });
    }

    if (replanBtn) {
      replanBtn.addEventListener("click", () => {
        S.phase = "ready";
        renderReady();
      });
    }
  }

  // ── guided record flow (Side A → flip → Side B) ───────────────────

  // Load one side's tracks into the player and start playing for recording.
  async function loadSide(which) {
    const plan = S.plan;
    const tracks = which === "A" ? plan.sideA : plan.sideB;
    const ids = tracks.map(t => t.id).filter(id => id != null);
    await lms([S.playerId, ["playlist", "clear"]]);
    for (const id of ids) {
      await lms([S.playerId, ["playlistcontrol", "cmd:add", "track_id:" + id]]);
    }
    await lms([S.playerId, ["playlist", "repeat", "0"]]);
    await lms([S.playerId, ["play"]]);
  }

  let _sideWatch = null;

  // Poll the player and call onDone() when the side finishes playing.
  // LMS resets playlist_cur_index back to 0 when a playlist ends, so we
  // can't rely on the track index. Instead we wait until we've actually
  // seen the player PLAYING (confirming recording started), then fire the
  // moment it returns to "stop" on its own.
  function watchSideFinish(onDone) {
    if (_sideWatch) clearInterval(_sideWatch);
    let sawPlaying = false;
    let graceTicks = 0;   // allow a few polls for playback to get going
    _sideWatch = setInterval(async () => {
      try {
        const r = await lms([S.playerId, ["status", "-", "0", "tags:"]]);
        if (!r) return;
        const mode = r.mode;   // play | pause | stop

        if (mode === "play") {
          sawPlaying = true;
          graceTicks = 0;
          return;
        }
        if (mode === "pause") {
          // user paused mid-side — just keep waiting, don't treat as finished
          return;
        }
        // mode === "stop"
        if (!sawPlaying) {
          // hasn't started yet — give it a few polls before giving up
          graceTicks++;
          if (graceTicks > 8) {   // ~16s with no playback — stop watching quietly
            clearInterval(_sideWatch);
            _sideWatch = null;
          }
          return;
        }
        // We saw it playing and now it's stopped → the side has finished
        clearInterval(_sideWatch);
        _sideWatch = null;
        onDone();
      } catch (e) {
        // transient network hiccup — keep watching
      }
    }, 2000);
  }

  async function recordSide(which) {
    S.phase = "recording";
    renderRecording(which);
    try {
      await loadSide(which);
    } catch (e) {
      renderError("Could not start Side " + which + ": " + e.message);
      return;
    }
    // Give LMS a moment to actually start playing before we start watching
    // for the stop that signals the side has finished.
    const onFinish = (which === "A")
      ? () => { S.phase = "flip"; renderFlipPrompt(); }
      : () => { S.phase = "done-recording"; renderRecordDone(); };
    setTimeout(() => watchSideFinish(onFinish), 3000);
  }

  function sideSummary(which) {
    const plan = S.plan;
    const tracks = which === "A" ? plan.sideA : plan.sideB;
    const used   = which === "A" ? plan.aUsed : plan.bUsed;
    const rows = tracks.map((t, i) =>
      `<div class="td-rec-track">
        <span class="td-rec-num">${i + 1}</span>
        <span class="td-rec-name">${esc(t.title)}</span>
        <span class="td-rec-dur">${fmtT(t.duration)}</span>
       </div>`
    ).join("");
    return { rows, used, count: tracks.length };
  }

  function renderRecording(which) {
    const s = sideSummary(which);
    const sideCls = which === "A" ? "td-rec-a" : "td-rec-b";
    setHTML(`
      <div class="td-rec ${sideCls}">
        <div class="td-rec-header">
          <div class="td-rec-big">⏺ RECORDING SIDE ${which}</div>
          <div class="td-rec-meta">${s.count} tracks &nbsp;·&nbsp; ${fmtT(s.used)}</div>
        </div>
        <div class="td-rec-list">${s.rows}</div>
        <div class="td-rec-note">
          Playing Side ${which} into your tape deck.
          ${which === "A"
            ? "When it finishes, you'll be prompted to flip the tape."
            : "When it finishes, your tape is complete."}
        </div>
        <div class="td-controls">
          <button class="td-btn td-btn-stop" id="td-rec-stop">⏹ STOP</button>
        </div>
      </div>`);
    const stopBtn = document.getElementById("td-rec-stop");
    if (stopBtn) stopBtn.addEventListener("click", async () => {
      if (_sideWatch) { clearInterval(_sideWatch); _sideWatch = null; }
      try { await lmsStop(S.playerId); } catch (e) {}
      S.phase = "results";
      renderResults();
    });
  }

  function renderFlipPrompt() {
    const s = sideSummary("B");
    setHTML(`
      <div class="td-flip">
        <div class="td-flip-glyph">⟳</div>
        <div class="td-flip-title">FLIP THE TAPE</div>
        <div class="td-flip-sub">Side A is done. Turn the cassette over to Side B,
          re-arm your tape deck for recording, then press play below.</div>
        <div class="td-flip-side">Side B — ${s.count} tracks · ${fmtT(s.used)}</div>
        <button class="td-btn td-btn-flipgo" id="td-flip-go">▶ RECORD SIDE B</button>
        <button class="td-btn td-btn-replan" id="td-flip-cancel">✕ CANCEL</button>
      </div>`);
    const go = document.getElementById("td-flip-go");
    if (go) go.addEventListener("click", () => recordSide("B"));
    const cancel = document.getElementById("td-flip-cancel");
    if (cancel) cancel.addEventListener("click", () => {
      S.phase = "results";
      renderResults();
    });
  }

  function renderRecordDone() {
    setHTML(`
      <div class="td-center">
        <div class="td-done-glyph">✓</div>
        <div class="td-done-title">TAPE COMPLETE</div>
        <div class="td-done-sub">Both sides recorded. Enjoy your tape!</div>
        <button class="td-btn td-btn-replan" id="td-done-back">↺ BACK</button>
      </div>`);
    const back = document.getElementById("td-done-back");
    if (back) back.addEventListener("click", () => {
      S.phase = "results";
      renderResults();
    });
  }

  // ── actions ───────────────────────────────────────────────────────

  async function loadPlaylist() {
    try {
      const { tracks, album, artist } = await fetchPlaylist(S.playerId);
      if (!tracks.length) {
        S.phase = "ready";
        S.tracks = [];
        S.album  = "";
        S.artist = "";
        renderReady();
        // Show "nothing loaded" message inside the track list
        const list = view() && view().querySelector(".td-rtrack-list");
        if (list) list.innerHTML = `<div class="td-empty">Nothing loaded in LMS — load an album first, then press Refresh.</div>`;
        return;
      }
      S.tracks = tracks;
      S.album  = album;
      S.artist = artist;
      S.phase  = "ready";
      renderReady();
    } catch (e) {
      S.phase = "error";
      S.errorMsg = "Could not read LMS playlist: " + e.message;
      renderError(S.errorMsg);
    }
  }

  async function startAnalysis() {
    // Check service is alive
    try {
      await svcPing();
    } catch (e) {
      alert("Analysis service not responding on port " +
        (cfg().analysisPort || 2026) +
        ".\nCheck: sudo systemctl status tape-analysis");
      return;
    }

    S.phase = "analysing";
    _analStartTime = null;
    _lastDone = -1;
    _lastActive = -1;
    renderAnalysing({ total: S.tracks.length, current_index: 0, current_track: "" });

    try {
      await svcAnalyze(S.tracks);
    } catch (e) {
      S.phase = "error";
      renderError("Analysis failed: " + e.message);
      return;
    }

    // Poll for progress
    if (pollTimer) clearInterval(pollTimer);
    pollTimer = setInterval(async () => {
      try {
        const prog = await svcProgress();
        if (prog.status === "running") {
          renderAnalysing(prog);
        } else if (prog.status === "done") {
          clearInterval(pollTimer);
          pollTimer = null;
          S.analysis = prog;
          // Plan the sides
          S.plan = S.allowReorder
            ? bestFit(S.tracks, S.sideLen)
            : bestSplit(S.tracks, S.sideLen);
          if (!S.plan) {
            const total = S.tracks.reduce((s, t) => s + t.duration, 0);
            renderError(
              `This album (${fmtT(total)}) doesn't fit on two ${fmtT(S.sideLen)} sides.\n` +
              "Try a longer tape — press ↺ RE-PLAN to go back."
            );
            // Add replan button
            const v = view();
            if (v) {
              const btn = document.createElement("button");
              btn.className = "td-btn td-btn-replan";
              btn.textContent = "↺ RE-PLAN";
              btn.addEventListener("click", () => { S.phase = "ready"; renderReady(); });
              v.appendChild(btn);
            }
            return;
          }
          S.phase = "results";
          renderResults();
        } else if (prog.status === "error") {
          clearInterval(pollTimer);
          pollTimer = null;
          renderError("Analysis error: " + (prog.error || "unknown"));
        }
      } catch (e) {
        clearInterval(pollTimer);
        pollTimer = null;
        renderError("Lost contact with analysis service: " + e.message);
      }
    }, 1200);
  }

  // ── styles ────────────────────────────────────────────────────────
  function injectStyles() {
    if (document.getElementById("fa-tape-addon-style")) return;
    const s = document.createElement("style");
    s.id = "fa-tape-addon-style";
    s.textContent = `

      /* ── shared tab strip ── */
      #fa-tabs-vertical {
        position: absolute; top: 6px; left: 6px;
        width: 30px; display: flex; flex-direction: column;
        gap: 8px; z-index: 20; padding: 4px;
      }
      .fa-tab-vertical {
        writing-mode: vertical-rl; transform: rotate(180deg);
        background: rgba(255,255,255,0.08); color: #ddd;
        padding: 10px 6px; border-radius: 8px; cursor: pointer;
        font-size: 13px; text-align: center; user-select: none;
      }
      .fa-tab-vertical.active { background: #3373bc; color: #fff; }
      .fa-view { display: none; }
      .fa-view.active { display: flex; }

      /* ── tape view shell ── */
      /* Absolutely positioned to fill the panel at a FIXED size so long
         album/track names can never resize it or squeeze the left iframe.
         Offset 38px on the left clears the vertical tab strip. */
      #fa-tape-view {
        position: absolute !important;
        top: 6px !important; left: 42px !important; right: 6px !important; bottom: 6px !important;
        width: auto !important; height: auto !important;
        min-width: 0 !important; min-height: 0 !important;
        flex-direction: column;
        background: #080c08;
        border-radius: 10px;
        padding: 8px 10px;
        gap: 6px;
        overflow: hidden;
        box-sizing: border-box;
        font-family: 'Courier New', Courier, monospace;
        color: #00cc55;
      }
      /* Flexbox overflow guard: stop long names forcing the panel wider.
         Every flex child defaults to min-width:auto which lets it expand
         past its parent — forcing min-width:0 makes ellipsis truncation work. */
      #fa-tape-view * { min-width: 0; }

      /* ── centred states (loading / error) ── */
      .td-center {
        display: flex; flex-direction: column;
        align-items: center; justify-content: center;
        flex: 1; gap: 10px; text-align: center;
      }
      .td-spinner-glyph {
        font-size: 32px; color: #00cc55;
        text-shadow: 0 0 12px #00ff66;
        animation: td-pulse 1.2s ease-in-out infinite alternate;
      }
      .td-err-glyph { font-size: 32px; color: #ff4444; }
      .td-loading-msg, .td-err-msg { font-size: 12px; opacity: .8; max-width: 90%; }
      @keyframes td-pulse { from { opacity:.4 } to { opacity:1 } }

      /* ── player select ── */
      .td-phase-label {
        font-size: 10px; letter-spacing: 3px; color: #558855;
        text-transform: uppercase; margin-bottom: 6px;
      }
      .td-player-grid { display: flex; gap: 8px; flex-wrap: wrap; }
      .td-player-btn {
        background: #0d1a0d; border: 1px solid #00aa44;
        color: #00cc55; border-radius: 5px;
        padding: 8px 14px; cursor: pointer; font-size: 13px;
        font-family: inherit;
        text-shadow: 0 0 4px #00ff66;
      }
      .td-player-btn:hover { background: #1a3a1a; }

      /* ── ready phase ── */
      .td-ready-header { border-bottom: 1px solid #1a3a1a; padding-bottom: 5px; }
      .td-ready-album {
        color: #00e060; font-size: 15px; font-weight: bold;
        text-shadow: 0 0 5px #00ff66;
        white-space: nowrap; overflow: hidden; text-overflow: ellipsis;
      }
      .td-ready-meta { font-size: 12px; color: #558855; margin-top: 2px; }

      .td-fit {
        font-size: 11px; padding: 3px 8px; border-radius: 4px;
        flex-shrink: 0; letter-spacing: 0.5px;
      }
      .td-fit-ok {
        color: #00e060; background: #0d2a0d;
        border: 1px solid #1a5a1a; text-shadow: 0 0 4px #00ff66;
      }
      .td-fit-tight {
        color: #ffcc33; background: #2a2400;
        border: 1px solid #5a4a1a; text-shadow: 0 0 4px #ffcc33;
      }
      .td-fit-no {
        color: #ff5544; background: #2a0d0d;
        border: 1px solid #5a1a1a; text-shadow: 0 0 4px #ff5544;
      }

      .td-tape-row {
        display: flex; align-items: center; gap: 6px; flex-shrink: 0;
      }
      .td-tape-row-label {
        font-size: 10px; letter-spacing: 2px; color: #558855;
        text-transform: uppercase; white-space: nowrap;
      }
      .td-tape-btns { display: flex; gap: 4px; }
      .td-tape-btn {
        background: #0d1a0d; border: 1px solid #2a5a2a;
        color: #558855; border-radius: 4px;
        padding: 3px 7px; cursor: pointer; font-size: 12px;
        font-family: inherit; transition: all .15s;
      }
      .td-tape-btn:hover { border-color: #00aa44; color: #00cc55; }
      .td-tape-btn.active {
        border-color: #00e060; color: #00e060;
        text-shadow: 0 0 4px #00ff66; background: #102a10;
      }
      .td-tape-side-note { font-size: 10px; color: #3a6a3a; }

      .td-rtrack-list {
        flex: 1; overflow-y: auto;
        scrollbar-width: none; -ms-overflow-style: none;
      }
      .td-rtrack-list::-webkit-scrollbar { display: none; }
      .td-rtrack {
        display: flex; gap: 6px; font-size: 13px;
        padding: 2px 0; border-bottom: 1px solid #0d1a0d;
        color: #00aa44;
      }
      .td-rtrack-num { color: #3a6a3a; min-width: 20px; }
      .td-rtrack-name {
        flex: 1; overflow: hidden;
        text-overflow: ellipsis; white-space: nowrap;
      }
      .td-rtrack-dur { color: #3a6a3a; min-width: 40px; text-align: right; }
      .td-empty { font-size: 11px; color: #3a6a3a; padding: 8px 0; }

      .td-ready-footer { display: flex; gap: 8px; flex-shrink: 0; }

      /* ── analysing phase (live tracklist scan) ── */
      .td-anal-bar-wrap {
        width: 100%; height: 8px; flex-shrink: 0;
        background: #0d1a0d; border: 1px solid #1a3a1a; border-radius: 4px; overflow: hidden;
      }
      .td-anal-bar {
        height: 100%;
        background: linear-gradient(to right, #006633, #00ee66);
        border-radius: 4px; transition: width .4s;
      }
      .td-ascan-header {
        display: flex; justify-content: space-between;
        align-items: baseline; flex-shrink: 0;
        border-bottom: 1px solid #1a3a1a; padding-bottom: 4px;
      }
      .td-ascan-title {
        font-size: 11px; letter-spacing: 3px;
        color: #00e060; text-transform: uppercase; text-shadow: 0 0 4px #00ff66;
      }
      .td-ascan-meta { font-size: 11px; color: #558855; }
      .td-ascan-list {
        flex: 1; overflow-y: auto; margin-top: 2px;
        display: flex; flex-direction: column; gap: 1px;
        scrollbar-width: none;            /* Firefox */
        -ms-overflow-style: none;         /* old Edge */
      }
      .td-ascan-list::-webkit-scrollbar { display: none; }  /* Chromium/kiosk */
      .td-ascan-row {
        display: flex; align-items: center; gap: 8px;
        font-size: 12px; padding: 2px 4px; border-radius: 3px;
      }
      .td-ascan-glyph { width: 16px; text-align: center; flex-shrink: 0; }
      .td-ascan-name {
        flex: 1; overflow: hidden;
        text-overflow: ellipsis; white-space: nowrap;
      }
      .td-ascan-info { font-size: 10px; flex-shrink: 0; min-width: 54px; text-align: right; }

      /* row states */
      .td-ascan-wait { color: #2a4a2a; }
      .td-ascan-wait .td-ascan-glyph { color: #1a3a1a; }

      .td-ascan-now {
        color: #00e060; background: #0d2a0d;
        text-shadow: 0 0 4px #00ff66;
      }
      .td-ascan-now .td-ascan-glyph {
        color: #00e060;
        animation: td-pulse 1s ease-in-out infinite alternate;
      }
      .td-ascan-now .td-ascan-info { color: #00aa44; }

      .td-ascan-done { color: #2a8a4a; }
      .td-ascan-done .td-ascan-glyph { color: #00aa44; }
      .td-ascan-done .td-ascan-info { color: #2a8a4a; }

      .td-ascan-best {
        color: #00ff66; background: #102a10;
        text-shadow: 0 0 5px #00ff66;
      }
      .td-ascan-best .td-ascan-glyph { color: #ffdd00; text-shadow: 0 0 5px #ffdd00; }
      .td-ascan-best .td-ascan-info { color: #00ff66; }

      .td-ascan-err { color: #aa4444; }
      .td-ascan-err .td-ascan-glyph { color: #ff4444; }
      .td-ascan-err .td-ascan-info { color: #aa4444; }

      .td-ascan-note {
        font-size: 10px; color: #3a6a3a;
        text-align: center; flex-shrink: 0; padding-top: 3px;
      }

      /* ── results: header ── */
      .td-res-header {
        display: flex; justify-content: space-between;
        align-items: center; border-bottom: 1px solid #1a3a1a;
        padding-bottom: 4px; flex-shrink: 0;
      }
      .td-res-album {
        color: #00e060; font-size: 12px; font-weight: bold;
        text-shadow: 0 0 5px #00ff66;
        overflow: hidden; text-overflow: ellipsis; white-space: nowrap;
        max-width: 78%;
      }
      .td-tape-badge {
        background: #1a3a1a; color: #00e060;
        border: 1px solid #00e060; border-radius: 3px;
        padding: 1px 6px; font-size: 12px; font-weight: bold;
        text-shadow: 0 0 4px #00ff66; letter-spacing: 1px;
        flex-shrink: 0;
      }

      /* ── peak section ── */
      .td-peak {
        background: #0b180b; border-radius: 5px;
        padding: 5px 7px; flex-shrink: 0;
      }
      .td-peak-label {
        font-size: 9px; letter-spacing: 2px;
        color: #3a6a3a; text-transform: uppercase; margin-bottom: 2px;
      }
      .td-peak-track {
        font-size: 11px; color: #00e060;
        text-shadow: 0 0 4px #00ff66; margin-bottom: 4px;
        overflow: hidden; text-overflow: ellipsis; white-space: nowrap;
      }
      .td-vu-row { display: flex; align-items: center; gap: 6px; }
      .td-vu-wrap {
        flex: 1; height: 9px;
        background: #0a0a0a; border: 1px solid #1a3a1a; border-radius: 3px; overflow: hidden;
      }
      .td-vu-bar {
        height: 100%;
        background: linear-gradient(to right, #006633 0%, #00ee55 60%, #ffdd00 80%, #ff3300 100%);
        border-radius: 3px;
      }
      .td-vu-db {
        font-size: 11px; color: #00e060;
        text-shadow: 0 0 3px #00ff66; min-width: 52px; text-align: right;
      }

      /* ── track squares (CDP-style programme indicators) ── */
      .td-squares { display: flex; flex-wrap: wrap; gap: 3px; align-items: center; flex-shrink: 0; }
      .td-sq {
        width: 20px; height: 20px;
        display: flex; align-items: center; justify-content: center;
        font-size: 9px; border-radius: 3px; font-weight: bold;
      }
      .td-sq-a {
        background: #0d2a0d; border: 1px solid #00aa44; color: #00e060;
        text-shadow: 0 0 4px #00ff66; box-shadow: inset 0 0 4px #003a00;
      }
      .td-sq-b {
        background: #2a1a00; border: 1px solid #cc7700; color: #ffaa00;
        text-shadow: 0 0 4px #ffaa00; box-shadow: inset 0 0 4px #3a1a00;
      }
      .td-sq-legend {
        display: flex; width: 100%; justify-content: space-between;
        font-size: 9px; letter-spacing: 1px; margin-top: 1px;
      }
      .td-sq-leg-a { color: #00aa44; }
      .td-sq-leg-b { color: #cc7700; }

      /* ── sides ── */
      .td-sides { display: flex; gap: 6px; flex: 1; min-height: 0; }
      .td-side {
        flex: 1; display: flex; flex-direction: column;
        background: #0b180b; border-radius: 5px;
        padding: 5px 6px; overflow: hidden;
      }
      .td-side-hdr {
        display: flex; justify-content: space-between;
        align-items: baseline; margin-bottom: 3px; flex-shrink: 0;
      }
      .td-side-lbl { font-size: 10px; letter-spacing: 2px; font-weight: bold; }
      .td-side-time { font-size: 14px; font-weight: bold; }
      .td-side-a .td-side-lbl, .td-side-a .td-side-time {
        color: #00e060; text-shadow: 0 0 4px #00ff66;
      }
      .td-side-b .td-side-lbl, .td-side-b .td-side-time {
        color: #ffaa00; text-shadow: 0 0 4px #ffaa00;
      }
      .td-strack-list {
        flex: 1; overflow-y: auto;
        scrollbar-width: none; -ms-overflow-style: none;
      }
      .td-strack-list::-webkit-scrollbar { display: none; }
      .td-strack {
        display: flex; justify-content: space-between;
        font-size: 12px; padding: 2px 0; border-bottom: 1px solid #0d1a0d;
      }
      .td-strack-name {
        overflow: hidden; text-overflow: ellipsis; white-space: nowrap;
        max-width: 76%;
      }
      .td-strack-dur { min-width: 32px; text-align: right; opacity: .7; }
      .td-side-a .td-strack { color: #00aa44; }
      .td-side-b .td-strack { color: #ee9900; }
      .td-fill-wrap {
        height: 5px; background: #0a0a0a;
        border: 1px solid #1a3a1a; border-radius: 3px; overflow: hidden;
        margin-top: 4px; flex-shrink: 0;
      }
      .td-fill-bar { height: 100%; border-radius: 3px; }
      .td-fill-a { background: linear-gradient(to right, #005522, #00ee66); }
      .td-fill-b { background: linear-gradient(to right, #774400, #ffbb00); }
      .td-spare {
        font-size: 9px; text-align: right;
        margin-top: 2px; letter-spacing: 1px; flex-shrink: 0;
      }
      .td-side-a .td-spare { color: #3a8a3a; }
      .td-side-b .td-spare { color: #886600; }

      /* ── controls ── */
      .td-controls {
        display: flex; gap: 6px; flex-shrink: 0;
        border-top: 1px solid #1a3a1a; padding-top: 5px;
      }

      /* ── shared button ── */
      .td-btn {
        font-family: 'Courier New', Courier, monospace;
        font-size: 11px; letter-spacing: 1px;
        border: 1px solid; border-radius: 4px;
        padding: 4px 10px; cursor: pointer;
        text-transform: uppercase;
      }
      .td-btn-analyse {
        background: #0d2a0d; border-color: #00aa44; color: #00e060;
        text-shadow: 0 0 4px #00ff66; flex: 1;
      }
      .td-btn-analyse:hover { background: #1a4a1a; }
      .td-btn-refresh, .td-btn-replan {
        background: #1a1a0d; border-color: #887700; color: #ccaa00;
      }
      .td-btn-refresh:hover, .td-btn-replan:hover { background: #2a2a0d; }
      .td-btn-play {
        background: #0d2a0d; border-color: #00aa44; color: #00e060;
        text-shadow: 0 0 4px #00ff66; flex: 1;
      }
      .td-btn-play:hover { background: #1a4a1a; }
      .td-btn-stop {
        background: #2a0d0d; border-color: #aa2200; color: #ff4400;
      }
      .td-btn-stop:hover { background: #3a1a1a; }
      .td-btn-load {
        background: #0d1a2a; border-color: #2277cc; color: #44aaff;
        text-shadow: 0 0 4px #44aaff; flex: 1;
      }
      .td-btn-load:hover { background: #1a2a4a; }
      .td-btn-load:disabled { opacity: .7; cursor: default; }

      /* ── recording / flip / done screens ── */
      .td-rec {
        flex: 1; display: flex; flex-direction: column; gap: 6px;
        min-height: 0;
      }
      .td-rec-header {
        display: flex; justify-content: space-between; align-items: baseline;
        border-bottom: 1px solid #1a3a1a; padding-bottom: 4px; flex-shrink: 0;
      }
      .td-rec-big {
        font-size: 14px; font-weight: bold; letter-spacing: 2px;
      }
      .td-rec-a .td-rec-big { color: #00e060; text-shadow: 0 0 6px #00ff66; }
      .td-rec-b .td-rec-big { color: #ffaa00; text-shadow: 0 0 6px #ffaa00; }
      .td-rec-big { animation: td-recblink 1.4s steps(2) infinite; }
      @keyframes td-recblink { 50% { opacity: .55; } }
      .td-rec-meta { font-size: 10px; color: #558855; }
      .td-rec-list {
        flex: 1; overflow-y: auto;
        scrollbar-width: none; -ms-overflow-style: none;
      }
      .td-rec-list::-webkit-scrollbar { display: none; }
      .td-rec-track {
        display: flex; gap: 6px; font-size: 12px;
        padding: 2px 0; border-bottom: 1px solid #0d1a0d;
      }
      .td-rec-a .td-rec-track { color: #00aa44; }
      .td-rec-b .td-rec-track { color: #ee9900; }
      .td-rec-num { width: 18px; color: #3a6a3a; flex-shrink: 0; }
      .td-rec-name { flex: 1; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
      .td-rec-dur { min-width: 36px; text-align: right; opacity: .7; flex-shrink: 0; }
      .td-rec-note {
        font-size: 10px; color: #3a6a3a; flex-shrink: 0;
        text-align: center; line-height: 1.4;
      }

      .td-flip {
        flex: 1; display: flex; flex-direction: column;
        align-items: center; justify-content: center;
        gap: 12px; text-align: center; padding: 0 12px;
      }
      .td-flip-glyph {
        font-size: 48px; color: #ffaa00; text-shadow: 0 0 16px #ffaa00;
        animation: td-spin 3s linear infinite;
      }
      @keyframes td-spin { to { transform: rotate(360deg); } }
      .td-flip-title {
        font-size: 20px; font-weight: bold; letter-spacing: 4px;
        color: #ffcc33; text-shadow: 0 0 10px #ffaa00;
      }
      .td-flip-sub { font-size: 12px; color: #aa8844; line-height: 1.5; max-width: 90%; }
      .td-flip-side {
        font-size: 12px; color: #ffaa00; letter-spacing: 1px;
        border: 1px solid #5a4a1a; background: #2a2400;
        border-radius: 4px; padding: 4px 10px;
      }
      .td-btn-flipgo {
        background: #2a2400; border-color: #ffaa00; color: #ffcc33;
        text-shadow: 0 0 5px #ffaa00; font-size: 14px;
        padding: 8px 20px; letter-spacing: 2px;
      }
      .td-btn-flipgo:hover { background: #3a3210; }

      .td-done-glyph {
        font-size: 48px; color: #00ff66; text-shadow: 0 0 16px #00ff66;
      }
      .td-done-title {
        font-size: 20px; font-weight: bold; letter-spacing: 4px;
        color: #00e060; text-shadow: 0 0 10px #00ff66;
      }
      .td-done-sub { font-size: 12px; color: #2a8a4a; }
      .td-btn-retry {
        background: #0d2a0d; border-color: #00aa44; color: #00e060;
        font-family: 'Courier New', Courier, monospace; font-size: 11px;
        letter-spacing: 1px; border-radius: 4px;
        padding: 4px 14px; cursor: pointer; text-transform: uppercase;
      }
    `;
    document.head.appendChild(s);
  }

  // ── boot ──────────────────────────────────────────────────────────
  async function boot() {
    S.phase = "loading";
    renderLoading("Reading LMS player list…");

    try {
      const players = await fetchPlayers();
      S.players = players;

      if (!players.length) {
        renderError("No players found on LMS — is Squeezelite running?");
        return;
      }

      if (players.length === 1) {
        S.playerId   = players[0].playerid;
        S.playerName = players[0].name;
        renderLoading(`Reading playlist from ${players[0].name}…`);
        await loadPlaylist();
      } else {
        S.phase = "player-select";
        renderPlayerSelect();
      }
    } catch (e) {
      renderError(
        "Could not connect to LMS.\n" +
        "Check tape-config.js has the right IP and port.\n" +
        "(" + e.message + ")"
      );
    }
  }

  // ── init: set up tab, don't boot until tab is opened ─────────────
  function init() {
    const panel = document.getElementById("weather");
    if (!panel) return;
    if (!window.TAPE_ADDON || !window.TAPE_ADDON.enabled) return;
    if (document.getElementById("fa-tape-addon-root")) return;

    const root = document.createElement("div");
    root.id = "fa-tape-addon-root";
    root.style.display = "none";
    panel.appendChild(root);

    const view = window.KioskTabs.register("tape", "Tape", "fa-tape-view");
    if (!view) return;
    injectStyles();

    // Boot the tape UI the first time our tab is shown.
    document.addEventListener("kiosk:tabshown", function (e) {
      if (e.detail.view === "tape" && S.phase === "init") boot();
    });
  }

  if (document.readyState === "loading") {
    document.addEventListener("DOMContentLoaded", init);
  } else {
    init();
  }

})();
JSEOF

echo "✅ Created $ADDON_DIR/tape-addon.js"

ensure_kiosk_tabs

###############################################
# INJECT INTO kiosk-wrapper.html
###############################################
if grep -q 'tape-addon.js' "$KIOSK_HTML"; then
  echo "ℹ️  tape-addon.js already in kiosk-wrapper.html — config updated, no re-injection needed."
else
  sed -i '0,/<\/body>/s|</body>|  <script src="addons/tape-config.js"></script>\n  <script src="addons/tape-addon.js"></script>\n</body>|' "$KIOSK_HTML"
  echo "✅ Injected tape-config.js and tape-addon.js into kiosk-wrapper.html"
fi

###############################################
# DONE
###############################################
echo ""
echo "🎉 All done! Here is what was installed:"
echo ""
echo "   Service : tape-analysis  (runs at boot, port ${ANALYSIS_PORT})"
echo "   Config  : ~/addons/tape-config.js"
echo "   Tab JS  : ~/addons/tape-addon.js"
echo ""
echo "   On the kiosk, switch to the 'Tape' tab. It will:"
echo "    1. Read whatever is currently loaded in LMS"
echo "    2. Let you pick C46 / C60 / C74 / C90 / C100"
echo "    3. Run FIND PEAK LEVEL — shows progress while ffmpeg"
echo "       analyses each track on the Pi"
echo "    4. Display the Sony VFD-style readout with peak level"
echo "       meter and Side A / Side B running order"
echo "    5. Let you play the peak loop to set your tape deck level"
echo "    6. RECORD SIDE A, prompt you to flip, then RECORD SIDE B"
echo ""

if [ -n "${KIOSK_MENU:-}" ]; then
  echo "Tape Deck addon installed. (The menu will handle the reboot once everything is done.)"
else
  read -rp "Reboot now? (y/n): " REBOOT_CHOICE
  case "$REBOOT_CHOICE" in
    [Yy]*)
      echo "Rebooting…"
      sudo reboot
      ;;
    *)
      echo "Reboot skipped. Run 'sudo systemctl restart tape-analysis' if the service"
      echo "doesn't appear active, then refresh the kiosk page."
      ;;
  esac
fi
