#!/bin/bash
set -euo pipefail

###############################################
# SCREENSAVER HELPER
#
# A full-screen clock, date and weather that comes on when nobody has
# touched the screen for a while (5 minutes unless you pick another time)
# and nothing is playing. The wait starts again when music stops, so
# pausing never brings it on straight away. A tap anywhere brings the
# kiosk back, and that tap doesn't press whatever was underneath.
#
# Installs:
#   ~/addons/screensaver-server.py  — small local service (127.0.0.1:8768):
#                                     how long since the screen, mouse or a
#                                     keyboard was last used, and whether
#                                     this kiosk's player is playing
#   ~/addons/screensaver-config.js  — wait time and night look
#   ~/addons/screensaver-addon.js   — the screensaver itself
#   a "Screensaver" row on the PiSondra page (tap it to see it straight away)
#
# Why a service: taps on the Material side of the screen happen inside
# Material's own page, which the kiosk page can't see. The service reads
# the touchscreen/mouse/keyboard directly (/dev/input), so any touch counts.
#
# Answers (from PiSondra ▸ Addons, or asked here over SSH):
#   SS_WAIT_MIN  minutes without a touch before it comes on (2, 5, 10, 15, 30)
#   SS_NIGHT     y/n — dim grey look between 11pm and 7am
###############################################

ADDON_DIR="$HOME/addons"
KIOSK_HTML="$HOME/kiosk-wrapper.html"
KIOSK_COMMON="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/kiosk-common.sh"
if [ ! -f "$KIOSK_COMMON" ]; then
  echo "❌ kiosk-common.sh not found next to this script — run it from the PiSondra folder."
  exit 1
fi
# shellcheck disable=SC1090
. "$KIOSK_COMMON"
SS_PORT=8768
CURRENT_USER="$(whoami)"
mkdir -p "$ADDON_DIR"

echo ""
echo "▶  Screensaver — clock, date and weather when the kiosk is idle"
echo ""

if [ ! -f "$KIOSK_HTML" ]; then
  echo "❌ $KIOSK_HTML not found — run install-kiosk.sh first."
  exit 1
fi
if ! command -v python3 >/dev/null 2>&1; then
  echo "❌ python3 is needed for the screensaver service. Install it with: sudo apt install python3"
  exit 1
fi

###############################################
# QUESTIONS
###############################################
WAIT_MIN="${SS_WAIT_MIN:-}"
if [ -z "$WAIT_MIN" ]; then
  if [ -n "${KIOSK_NONINTERACTIVE:-}" ]; then
    WAIT_MIN=5
  else
    read -rp "Minutes without a touch before it comes on (2, 5, 10, 15 or 30) [5]: " WAIT_MIN
  fi
fi
case "${WAIT_MIN:-5}" in
  2|5|10|15|30) ;;
  *) WAIT_MIN=5 ;;
esac
echo "Comes on after: $WAIT_MIN minutes"

NIGHT_IN="${SS_NIGHT:-}"
if [ -z "$NIGHT_IN" ]; then
  if [ -n "${KIOSK_NONINTERACTIVE:-}" ]; then
    NIGHT_IN=y
  else
    read -rp "Dim grey look at night, 11pm to 7am? (y/n) [y]: " NIGHT_IN
  fi
fi
NIGHT=true
[[ "${NIGHT_IN:-y}" =~ ^[Nn] ]] && NIGHT=false
echo "Night look: $([ "$NIGHT" = true ] && echo "on (11pm–7am)" || echo off)"

# The kiosk's own player and music server, saved by install-kiosk.sh
SAVED_LMS_HOST=""; SAVED_LMS_PORT=""; SAVED_PLAYER_NAME=""
# shellcheck disable=SC1091
[ -f "$ADDON_DIR/kiosk.conf" ] && . "$ADDON_DIR/kiosk.conf"
LMS_HOST="${SAVED_LMS_HOST:-localhost}"
LMS_PORT="${SAVED_LMS_PORT:-9000}"

###############################################
# THE SERVICE  (idle time + is anything playing)
###############################################
cat > "$ADDON_DIR/screensaver-server.py" <<'PYEOF'
#!/usr/bin/env python3
"""screensaver-server — tells the kiosk page how long the screen has been
left alone and whether this kiosk's player is playing.

GET  /state    -> {"ok": true, "idle": seconds, "playing": bool, "inputs": n}
POST /settings {"waitMinutes": 2|5|10|15|30, "night": bool}
               -> saves screensaver-config.js (from the Screensaver page)

"idle" is the time since the screen was last touched OR music last played,
whichever is later, so pausing doesn't bring the screensaver on straight away.
Touches come straight from /dev/input (touchscreen, mouse, keyboard), so
taps on the Material side count too. Only real presses, moves and touches
count; the kiosk's own "hide the pointer" key press isn't a /dev/input
device, so it doesn't keep the screensaver away. Listens on 127.0.0.1 only.
"""
import glob, json, os, re, select, struct, threading, time, urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PORT = int(os.environ.get("SS_PORT", "8768"))
LMS_URL = "http://%s:%s/jsonrpc.js" % (os.environ.get("SS_LMS_HOST", "localhost"),
                                       os.environ.get("SS_LMS_PORT", "9000"))
PLAYER_NAME = os.environ.get("SS_PLAYER_NAME", "")
CONFIG = os.environ.get("SS_CONFIG", os.path.expanduser("~/addons/screensaver-config.js"))
WAITS = (2, 5, 10, 15, 30)
SQ_CONF = "/etc/squeezelite.conf"

EVENT = struct.Struct("llHHi")            # struct input_event for this machine
ACTIVITY_TYPES = {1, 2, 3}                # EV_KEY, EV_REL, EV_ABS
STATE = {"last": time.time(), "inputs": 0, "playing": False, "player": ""}
LOCK = threading.Lock()


def watch_inputs():
    fds, buf, last_scan = {}, {}, 0.0
    while True:
        now = time.time()
        if now - last_scan > 10:          # pick up devices plugged in later
            for path in glob.glob("/dev/input/event*"):
                if path not in fds:
                    try:
                        fds[path] = os.open(path, os.O_RDONLY | os.O_NONBLOCK)
                        buf[fds[path]] = b""
                    except OSError:
                        pass
            last_scan = now
            with LOCK:
                STATE["inputs"] = len(fds)
        if not fds:
            time.sleep(2)
            continue
        try:
            ready, _, _ = select.select(list(fds.values()), [], [], 2)
        except OSError:
            ready = []
        for fd in ready:
            try:
                data = buf.get(fd, b"") + os.read(fd, EVENT.size * 64)
            except OSError:               # unplugged
                for p, f in list(fds.items()):
                    if f == fd:
                        del fds[p]
                buf.pop(fd, None)
                try:
                    os.close(fd)
                except OSError:
                    pass
                continue
            whole = len(data) - len(data) % EVENT.size
            for i in range(0, whole, EVENT.size):
                if EVENT.unpack_from(data, i)[2] in ACTIVITY_TYPES:
                    with LOCK:
                        STATE["last"] = time.time()
                    break
            buf[fd] = data[whole:]


def lms(params, player=""):
    body = json.dumps({"id": 1, "method": "slim.request", "params": [player, params]}).encode()
    req = urllib.request.Request(LMS_URL, data=body, headers={"Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=4) as r:
        return json.loads(r.read().decode("utf-8")).get("result") or {}


def my_player():
    """This kiosk's Squeezelite: its MAC from /etc/squeezelite.conf, else by name."""
    try:
        with open(SQ_CONF, encoding="utf-8") as f:
            m = re.search(r"(?:^|[\s\"])-m\s+([0-9A-Fa-f:]{17})", f.read())
            if m:
                return m.group(1).lower()
    except OSError:
        pass
    if PLAYER_NAME:
        res = lms(["players", "0", "100"])
        for p in res.get("players_loop", []):
            if p.get("name") == PLAYER_NAME:
                return p.get("playerid", "")
    return ""


def watch_player():
    last_lookup = 0.0
    while True:
        try:
            if not STATE["player"] or time.time() - last_lookup > 300:
                STATE["player"] = my_player()
                last_lookup = time.time()
            playing = False
            if STATE["player"]:
                playing = lms(["status", "-", "1", "tags:"], STATE["player"]).get("mode") == "play"
            with LOCK:
                STATE["playing"] = playing
                if playing:
                    # Music counts as activity: after it stops (or is paused from a
                    # phone), the full wait starts again from that moment.
                    STATE["last"] = time.time()
        except Exception:
            with LOCK:
                STATE["playing"] = False   # server unreachable: don't hold the screensaver off
        time.sleep(3)


class H(BaseHTTPRequestHandler):
    def _send(self, code, obj):
        body = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Access-Control-Allow-Origin", "*")
        self.send_header("Cache-Control", "no-store")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        if self.path.split("?")[0] != "/state":
            return self._send(404, {"ok": False})
        with LOCK:
            s = dict(STATE)
        self._send(200, {"ok": True, "idle": round(time.time() - s["last"], 1),
                         "playing": s["playing"], "inputs": s["inputs"]})

    def do_OPTIONS(self):
        self.send_response(204)
        self.send_header("Access-Control-Allow-Origin", "*")
        self.send_header("Access-Control-Allow-Methods", "GET, POST, OPTIONS")
        self.send_header("Access-Control-Allow-Headers", "Content-Type")
        self.end_headers()

    def do_POST(self):
        if self.path.split("?")[0] != "/settings":
            return self._send(404, {"ok": False})
        # Only the kiosk page itself (a file:// page: Origin "null", or "file://"
        # in some Chromium setups) may change settings, not a website.
        if self.headers.get("Origin", "null") not in ("null", "file://"):
            return self._send(403, {"ok": False, "msg": "Not allowed"})
        try:
            n = min(int(self.headers.get("Content-Length", "0")), 4096)
            a = json.loads(self.rfile.read(n).decode("utf-8") or "{}")
            wait = int(a.get("waitMinutes", 5))
            if wait not in WAITS:
                raise ValueError
            night = bool(a.get("night", True))
        except (ValueError, TypeError):
            return self._send(400, {"ok": False, "msg": "Bad settings"})
        save_config(wait, night)
        self._send(200, {"ok": True, "waitMinutes": wait, "night": night})

    def log_message(self, *a):
        pass


def save_config(wait, night):
    """Same layout screensaver-helper.sh writes, so a Reinstall reads it back."""
    port, nfrom, nto = PORT, 23, 7
    try:
        with open(CONFIG, encoding="utf-8") as f:
            old = f.read()
        m = re.search(r"nightFrom:\s*(\d+)", old); nfrom = int(m.group(1)) if m else nfrom
        m = re.search(r"nightTo:\s*(\d+)", old); nto = int(m.group(1)) if m else nto
    except OSError:
        pass
    text = ("// Screensaver settings — written by screensaver-helper.sh.\n"
            "// Change them from PiSondra ▸ Screensaver (or Addons ▸ Screensaver ▸ Reinstall).\n"
            "window.PISONDRA_SCREENSAVER = {\n"
            "  waitMinutes: %d,\n"
            "  night: %s,\n"
            "  nightFrom: %d,      // dim look starts at this hour…\n"
            "  nightTo: %d,         // …and ends at this one\n"
            "  port: %d\n"
            "};\n") % (wait, "true" if night else "false", nfrom, nto, port)
    tmp = CONFIG + ".new"
    with open(tmp, "w", encoding="utf-8") as f:
        f.write(text)
    os.replace(tmp, CONFIG)


if __name__ == "__main__":
    threading.Thread(target=watch_inputs, daemon=True).start()
    threading.Thread(target=watch_player, daemon=True).start()
    ThreadingHTTPServer(("127.0.0.1", PORT), H).serve_forever()
PYEOF
chmod +x "$ADDON_DIR/screensaver-server.py"
echo "✅ Created $ADDON_DIR/screensaver-server.py"

# The service reads the touchscreen through the "input" group.
sudo tee /etc/systemd/system/screensaver-server.service >/dev/null <<EOF
[Unit]
Description=PiSondra screensaver helper (local only)
After=network.target

[Service]
Type=simple
User=$CURRENT_USER
SupplementaryGroups=input
Environment=SS_PORT=$SS_PORT
Environment=SS_CONFIG=$ADDON_DIR/screensaver-config.js
Environment=SS_LMS_HOST=$LMS_HOST
Environment=SS_LMS_PORT=$LMS_PORT
Environment="SS_PLAYER_NAME=$SAVED_PLAYER_NAME"
ExecStart=/usr/bin/python3 $ADDON_DIR/screensaver-server.py
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
sudo systemctl daemon-reload
sudo systemctl enable screensaver-server >/dev/null 2>&1
sudo systemctl restart screensaver-server
sleep 2
if sudo systemctl is-active --quiet screensaver-server; then
  echo "✅ Screensaver service running on 127.0.0.1:$SS_PORT"
else
  echo "⚠️  The screensaver service didn't start — check: sudo journalctl -u screensaver-server"
fi

###############################################
# SETTINGS  (read by the page)
###############################################
cat > "$ADDON_DIR/screensaver-config.js" <<EOF
// Screensaver settings — written by screensaver-helper.sh.
// Change them from PiSondra ▸ Screensaver (or Addons ▸ Screensaver ▸ Reinstall).
window.PISONDRA_SCREENSAVER = {
  waitMinutes: $WAIT_MIN,
  night: $NIGHT,
  nightFrom: 23,      // dim look starts at this hour…
  nightTo: 7,         // …and ends at this one
  port: $SS_PORT
};
EOF
echo "✅ Created $ADDON_DIR/screensaver-config.js"

###############################################
# THE SCREENSAVER  (runs in the kiosk page)
###############################################
cat > "$ADDON_DIR/screensaver-addon.js" <<'JSEOF'
// ── PiSondra screensaver ─────────────────────────────────────────────
// Big clock, date and weather over the whole screen when nobody has
// touched it for a while and nothing is playing. A tap wakes it without
// pressing anything underneath. Drifts to a new spot every minute so
// nothing sits in one place, and goes dim grey at night if switched on.
(function () {
  "use strict";
  var C = window.PISONDRA_SCREENSAVER || {};
  var WAIT = (C.waitMinutes || 5) * 60;
  var SVC = "http://127.0.0.1:" + (C.port || 8768);
  var shown = false, shownAt = 0, forced = false, localLast = Date.now();
  var timers = { clock: null, drift: null, hint: null };

  function injectStyles() {
    if (document.getElementById("ss-style")) return;
    var s = document.createElement("style");
    s.id = "ss-style";
    s.textContent = [
      "#ss{position:fixed;inset:0;z-index:5000;display:none;overflow:hidden;cursor:none;background:radial-gradient(ellipse at 50% 40%,#151a24 0%,#07090d 70%);font-family:-apple-system,BlinkMacSystemFont,'Segoe UI',Roboto,'Helvetica Neue',Arial,sans-serif;opacity:0;transition:opacity 0.8s;}",
      "#ss.on{display:block;}",
      "#ss.visible{opacity:1;}",
      "#ss.night{background:#000;}",
      "#ss-block{position:absolute;text-align:center;white-space:nowrap;transition:opacity 1s;}",
      "#ss-block.moving{opacity:0;}",
      "#ss-time{font-size:29vh;line-height:1;font-weight:700;color:#5f9bea;font-variant-numeric:tabular-nums;letter-spacing:-0.012em;}",
      "#ss-date{margin-top:1.7vh;font-size:5.9vh;color:#dfe4ec;}",
      "#ss-wx{display:flex;align-items:center;justify-content:center;gap:3.8vh;margin-top:5.9vh;}",
      "#ss-wx.empty{display:none;}",
      "#ss-icon{width:16vh;height:16vh;object-fit:contain;}",
      "#ss-temp{font-size:10.4vh;font-weight:700;color:#5f9bea;}",
      "#ss-det{text-align:left;}",
      "#ss-cond{font-size:4.5vh;color:#dfe4ec;}",
      "#ss-extra{margin-top:0.7vh;font-size:3.3vh;color:#9aa1ad;}",
      "#ss-hint{position:absolute;left:0;right:0;bottom:3vh;text-align:center;font-size:2.4vh;color:#4a505c;transition:opacity 1.5s;}",
      "#ss-hint.gone{opacity:0;}",
      "#ss.night #ss-time,#ss.night #ss-temp{color:#5b6270;}",
      "#ss.night #ss-date,#ss.night #ss-cond{color:#585e69;}",
      "#ss.night #ss-extra{color:#3e434c;}",
      "#ss.night #ss-icon{opacity:0.45;filter:saturate(0.4);}",
      "#ss.night #ss-hint{display:none;}"
    ].join("\n");
    document.head.appendChild(s);
  }

  function el(tag, id, cls) {
    var e = document.createElement(tag);
    if (id) e.id = id;
    if (cls) e.className = cls;
    return e;
  }

  function build() {
    if (document.getElementById("ss")) return;
    injectStyles();
    var ss = el("div", "ss");
    var block = el("div", "ss-block");
    block.appendChild(el("div", "ss-time"));
    block.appendChild(el("div", "ss-date"));
    var wx = el("div", "ss-wx");
    var icon = el("img", "ss-icon"); icon.alt = "";
    var det = el("div", "ss-det");
    det.appendChild(el("div", "ss-cond"));
    det.appendChild(el("div", "ss-extra"));
    wx.appendChild(icon); wx.appendChild(el("div", "ss-temp")); wx.appendChild(det);
    block.appendChild(wx);
    ss.appendChild(block);
    var hint = el("div", "ss-hint"); hint.textContent = "Tap anywhere to wake";
    ss.appendChild(hint);
    document.body.appendChild(ss);
    // The whole tap lands on the screensaver, so nothing underneath is pressed.
    ["pointerdown", "pointerup", "mousedown", "mouseup", "touchstart", "touchend"].forEach(function (ev) {
      ss.addEventListener(ev, function (e) { e.stopPropagation(); }, { passive: true });
    });
    ss.addEventListener("click", function (e) { e.preventDefault(); e.stopPropagation(); hide(); });
  }

  function isNight() {
    if (!C.night) return false;
    var h = new Date().getHours(), from = C.nightFrom == null ? 23 : C.nightFrom, to = C.nightTo == null ? 7 : C.nightTo;
    return from > to ? (h >= from || h < to) : (h >= from && h < to);
  }

  function text(id, t) { var e = document.getElementById(id); if (e) e.textContent = t; }

  // Weather comes from the kiosk page's own tile, so there's no second download.
  function fillWeather() {
    var icon = document.getElementById("wx-icon");
    var temp = document.getElementById("wx-temp");
    var cond = document.getElementById("wx-cond");
    var tile = document.getElementById("wx-tile");
    var wx = document.getElementById("ss-wx");
    var ok = tile && tile.classList.contains("ready") && temp && temp.textContent;
    wx.className = ok ? "" : "empty";
    if (!ok) return;
    document.getElementById("ss-icon").src = icon ? icon.src : "";
    text("ss-temp", temp.textContent.replace(/C$/, ""));
    text("ss-cond", cond ? cond.textContent : "");
    var parts = [];
    try {
      /* global wxLines */
      var L = typeof wxLines !== "undefined" ? wxLines : {};
      if (L.hilo) {
        var hl = L.hilo[1].split(" / ");
        parts.push(L.hilo[0] === "Tomorrow" ? "Tomorrow " + L.hilo[1] : "High " + hl[0] + " · Low " + (hl[1] || ""));
      }
      if (L.sun) parts.push(L.sun[0] + " " + L.sun[1]);
      if (!parts.length && L.feels) parts.push("Feels like " + L.feels[1]);
    } catch (e) { /* the tile's extras aren't available; leave the line empty */ }
    text("ss-extra", parts.join(" · "));
  }

  function tick() {
    var now = new Date();
    text("ss-time", now.toLocaleTimeString([], { hour: "2-digit", minute: "2-digit" }));
    text("ss-date", now.toLocaleDateString([], { weekday: "long", day: "numeric", month: "long" }));
    document.getElementById("ss").classList.toggle("night", isNight());
  }

  // Move to a new spot, fully on screen, fading out and back in.
  function place(centre) {
    var b = document.getElementById("ss-block");
    var W = window.innerWidth, Hh = window.innerHeight;
    var w = b.offsetWidth, h = b.offsetHeight, m = Math.round(Hh * 0.04);
    var x = centre ? (W - w) / 2 : m + Math.random() * Math.max(0, W - w - 2 * m);
    var y = centre ? (Hh - h) / 2 : m + Math.random() * Math.max(0, Hh - h - 2 * m);
    b.style.left = Math.round(x) + "px";
    b.style.top = Math.round(y) + "px";
  }
  function drift() {
    var b = document.getElementById("ss-block");
    b.classList.add("moving");
    setTimeout(function () { fillWeather(); tick(); place(false); b.classList.remove("moving"); }, 1000);
  }

  function show(byHand) {
    if (shown) return;
    build();
    shown = true; forced = !!byHand; shownAt = Date.now();
    var ss = document.getElementById("ss");
    fillWeather(); tick();
    ss.classList.add("on");
    place(true);
    var hint = document.getElementById("ss-hint");
    hint.classList.remove("gone");
    requestAnimationFrame(function () { ss.classList.add("visible"); });
    timers.clock = setInterval(tick, 1000);
    timers.drift = setInterval(drift, 60000);
    timers.hint = setTimeout(function () { hint.classList.add("gone"); }, 15000);
  }

  function hide() {
    if (!shown) return;
    shown = false; forced = false;
    localLast = Date.now();
    clearInterval(timers.clock); clearInterval(timers.drift); clearTimeout(timers.hint);
    var ss = document.getElementById("ss");
    ss.classList.remove("visible");
    setTimeout(function () { if (!shown) ss.classList.remove("on"); }, 800);
  }

  // Taps on the kiosk page itself (a backup for when the service can't be reached).
  ["pointerdown", "keydown", "wheel"].forEach(function (ev) {
    document.addEventListener(ev, function () { localLast = Date.now(); }, true);
  });

  function check() {
    fetch(SVC + "/state", { cache: "no-store" })
      .then(function (r) { return r.json(); })
      .then(function (st) {
        if (st.playing) localLast = Date.now();     // music counts as activity
        var idle = st.inputs > 0 ? st.idle : (Date.now() - localLast) / 1000;
        if (shown) {
          var sinceShown = (Date.now() - shownAt) / 1000;
          // touched since it came on (e.g. a keyboard), or music started: wake up
          if (sinceShown > 2 && idle < sinceShown - 1) hide();
          else if (st.playing && !forced) hide();
        } else if (idle >= WAIT && !st.playing && !document.hidden) {
          show(false);
        }
      })
      .catch(function () {
        var idle = (Date.now() - localLast) / 1000;
        if (!shown && idle >= WAIT && !document.hidden) show(false);
      });
  }
  setInterval(check, 2000);

  // ── Screensaver page (from the PiSondra page) ───────────────────────
  // Laid out like Material's settings pages; changes save straight away.
  var BACK = "url(\"data:image/svg+xml,<svg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 24 24'><path fill='%23edece7' d='M20 11H7.83l5.59-5.59L12 4l-8 8 8 8 1.41-1.41L7.83 13H20v-2z'/></svg>\")";
  var CROSS = "url(\"data:image/svg+xml,<svg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 24 24'><path fill='%23555555' d='M19 6.41L17.59 5 12 10.59 6.41 5 5 6.41 10.59 12 5 17.59 6.41 19 12 13.41 17.59 19 19 17.59 13.41 12z'/></svg>\")";
  var TICK = "url(\"data:image/svg+xml,<svg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 24 24'><path fill='%235f9bea' d='M9 16.17L4.83 12l-1.42 1.41L9 19 21 7l-1.41-1.41z'/></svg>\")";

  function pageStyles() {
    if (document.getElementById("ssp-style")) return;
    var s = document.createElement("style");
    s.id = "ssp-style";
    s.textContent = [
      "#ssp-backdrop{position:fixed;inset:0;z-index:1260;display:none;}",
      "#left-panel > #ssp-backdrop{position:absolute;}",
      "#ssp-backdrop.open{display:block;}",
      "#ssp-panel{position:absolute;inset:0;display:flex;flex-direction:column;overflow:hidden;border-radius:var(--panel-radius,12px);background:var(--msk-page,#27292a);color:var(--msk-text,#edece7);font-family:var(--msk-font,Roboto,sans-serif);font-size:15px;}",
      "#ssp-head{flex:0 0 47px;display:flex;align-items:center;background:var(--msk-toolbar,#2b2f30);border-bottom:1px solid var(--msk-line,#3e4243);}",
      "#ssp-back{width:48px;height:47px;margin-left:6px;cursor:pointer;background:" + BACK + " center/24px no-repeat;-webkit-tap-highlight-color:transparent;}",
      "#ssp-title{margin-left:10px;font-weight:500;}",
      "#ssp-body{flex:1;overflow-y:auto;padding-bottom:12px;}",
      "#ssp-body::-webkit-scrollbar{width:6px;}#ssp-body::-webkit-scrollbar-thumb{background:#595d5f;border-radius:3px;}",
      "#ssp-foot:empty{display:none;}",
      "#ssp-foot{flex:0 0 auto;min-height:20px;padding:8px 16px 10px;border-top:1px solid var(--msk-line,#3e4243);font-size:13px;color:var(--msk-sub,#b2b2ae);}",
      ".ssp-sec{padding:20px 16px 6px;color:var(--msk-accent,#5f9bea);font-weight:500;}",
      ".ssp-row{position:relative;display:flex;align-items:center;gap:12px;padding:0 16px;cursor:pointer;-webkit-tap-highlight-color:transparent;}",
      ".ssp-row.radio{min-height:48px;}",
      ".ssp-row.big{min-height:74px;}",
      ".ssp-row + .ssp-row::before{content:'';position:absolute;top:0;left:24px;right:24px;border-top:1px solid var(--msk-divider,#3b3c3d);}",
      ".ssp-row:active{background:rgba(255,255,255,0.06);}",
      ".ssp-text{flex:1;min-width:0;}",
      ".ssp-sub{margin-top:4px;font-size:13px;color:var(--msk-sub,#b2b2ae);}",
      ".ssp-radio{flex:0 0 20px;height:20px;box-sizing:border-box;border-radius:50%;border:2px solid var(--msk-sub,#b2b2ae);position:relative;margin-right:8px;}",
      ".ssp-row.sel .ssp-radio{border-color:var(--msk-accent,#5f9bea);}",
      ".ssp-row.sel .ssp-radio::after{content:'';position:absolute;inset:3px;border-radius:50%;background:var(--msk-accent,#5f9bea);}",
      ".ssp-switch{position:relative;flex:0 0 42px;height:24px;border-radius:12px;background:#777;transition:background .2s;}",
      ".ssp-switch::after{content:'';position:absolute;top:2px;left:2px;width:20px;height:20px;border-radius:50%;background:#e2e1dc " + CROSS + " center/14px no-repeat;transition:left .2s;}",
      ".ssp-switch.on{background:var(--msk-accent,#5f9bea);}",
      ".ssp-switch.on::after{left:20px;background:#e2eae6 " + TICK + " center/14px no-repeat;}"
    ].join("\n");
    document.head.appendChild(s);
  }

  function footNote(t) { var f = document.getElementById("ssp-foot"); if (f) f.textContent = t || ""; }

  function rowSub() {
    var sub = document.querySelector("#settings-screensaver .item-sub");
    if (sub) sub.textContent = "Comes on after " + (C.waitMinutes || 5) + " minutes without a touch.";
  }

  function save(wait, night) {
    var before = { waitMinutes: C.waitMinutes, night: C.night };
    C.waitMinutes = wait; C.night = night; WAIT = wait * 60;   // takes effect straight away
    renderPage(); rowSub();
    footNote("Saving…");
    fetch(SVC + "/settings", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ waitMinutes: wait, night: night })
    }).then(function (r) { return r.json(); })
      .then(function (j) {
        if (!j.ok) throw new Error(j.msg || "failed");
        footNote("Saved");
      })
      .catch(function () {
        C.waitMinutes = before.waitMinutes; C.night = before.night; WAIT = (C.waitMinutes || 5) * 60;
        renderPage(); rowSub();
        footNote("Couldn't save — is the screensaver service running?");
      });
  }

  function renderPage() {
    var body = document.getElementById("ssp-body");
    if (!body) return;
    body.innerHTML = "";
    var sec = function (t) { body.appendChild(el("div", null, "ssp-sec")).textContent = t; };
    var row = function (cls, title, sub, onTap) {
      var r = el("div", null, "ssp-row " + cls);
      var t = el("div", null, "ssp-text");
      t.appendChild(document.createTextNode(title));
      if (sub) { var s2 = el("div", null, "ssp-sub"); s2.textContent = sub; t.appendChild(s2); }
      r.appendChild(t);
      r.addEventListener("click", function (e) { e.stopPropagation(); onTap(); });
      body.appendChild(r);
      return r;
    };

    sec("Try it");
    row("big", "Preview", "See the screensaver now. Tap anywhere to wake it.", function () {
      closePage();
      setTimeout(function () { show(true); }, 200);
    });

    sec("Comes on after");
    [2, 5, 10, 15, 30].forEach(function (m) {
      var r = row("radio" + (m === (C.waitMinutes || 5) ? " sel" : ""), m + " minutes", "", function () {
        if (m !== C.waitMinutes) save(m, !!C.night);
      });
      r.insertBefore(el("span", null, "ssp-radio"), r.firstChild);
    });

    sec("Night");
    var n = row("big", "Dim at night", "Grey on black from 11pm to 7am, so it doesn't light up the room.", function () {
      save(C.waitMinutes || 5, !C.night);
    });
    n.appendChild(el("span", null, "ssp-switch" + (C.night ? " on" : "")));

  }

  function buildPage() {
    if (document.getElementById("ssp-backdrop")) return;
    pageStyles();
    var bd = el("div", "ssp-backdrop");
    var p = el("div", "ssp-panel");
    var head = el("div", "ssp-head");
    var back = el("span", "ssp-back"); back.title = "Back";
    var title = el("span", "ssp-title"); title.textContent = "Screensaver";
    head.appendChild(back); head.appendChild(title);
    p.appendChild(head);
    p.appendChild(el("div", "ssp-body"));
    p.appendChild(el("div", "ssp-foot"));
    bd.appendChild(p);
    (document.getElementById("left-panel") || document.body).appendChild(bd);
    p.addEventListener("click", function (e) { e.stopPropagation(); });
    back.addEventListener("click", function (e) {
      e.stopPropagation();
      closePage();
      var menu = document.getElementById("settings-menu");
      if (menu) menu.style.display = "block";
    });
  }

  function openPage() {
    buildPage();
    footNote("");
    renderPage();
    document.getElementById("ssp-backdrop").classList.add("open");
  }
  function closePage() {
    var bd = document.getElementById("ssp-backdrop");
    if (bd) bd.classList.remove("open");
  }

  // "Screensaver" row on the PiSondra page opens the page above.
  var item = document.getElementById("settings-screensaver");
  if (item) {
    rowSub();
    item.addEventListener("click", function (e) {
      e.stopPropagation();
      var menu = document.getElementById("settings-menu");
      if (menu) menu.style.display = "none";
      openPage();
    });
  }

  window.PisondraScreensaver = { show: function () { show(true); }, hide: hide, settings: openPage };
})();
JSEOF
echo "✅ Created $ADDON_DIR/screensaver-addon.js"

###############################################
# KIOSK PAGE: PiSondra row + script tags
###############################################
SUB="Comes on after $WAIT_MIN minutes without a touch."
sed -i '/id="settings-screensaver"/d' "$KIOSK_HTML"
ROW="<div class=\"item\" id=\"settings-screensaver\" role=\"menuitem\"><div class=\"item-text\"><div class=\"item-title\">Screensaver</div><div class=\"item-sub\">$SUB</div></div></div>"
if grep -q 'future items can be added here' "$KIOSK_HTML"; then
  sed -i "s|<!-- future items can be added here -->|$ROW\n        <!-- future items can be added here -->|" "$KIOSK_HTML"
  echo "✅ Added Screensaver to the PiSondra page"
else
  echo "ℹ️  No place for a Screensaver row on this kiosk page (older page) — re-run install-kiosk.sh to update it."
fi

STAMP=$(date +%s)
sed -i '/addons\/screensaver-config\.js/d; /addons\/screensaver-addon\.js/d' "$KIOSK_HTML"
sed -i "0,/<\/body>/s|</body>|  <script src=\"addons/screensaver-config.js?v=${STAMP}\"></script>\n  <script src=\"addons/screensaver-addon.js?v=${STAMP}\"></script>\n</body>|" "$KIOSK_HTML"
echo "✅ Added the screensaver to kiosk-wrapper.html"

echo ""
echo "✅ Screensaver installed."
echo "   Comes on after $WAIT_MIN minutes without a touch, when nothing is playing."
echo "   Settings and a preview: PiSondra page ▸ Screensaver."
echo "   Tip: switch off Material's own screensaver (Material ▸ Interface settings),"
echo "   so only this one comes on."
