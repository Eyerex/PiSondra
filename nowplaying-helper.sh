#!/bin/bash
set -euo pipefail

###############################################
# NOW PLAYING HELPER
#
# Installs:
#   ~/addons/lms-proxy.py          — CORS proxy to LMS (its own service, port 2020)
#   ~/addons/nowplaying-config.js  — LMS config (reuses tape-lms.conf if present)
#   ~/addons/nowplaying-addon.js   — kiosk tab: live "Now Playing" display
#
# Fully independent: install this on its own or alongside the tape / spectrum
# addons, in any order. It installs its own CORS proxy (port 2020) and reuses
# tape's (2026) or spectrum's (2027) proxy automatically when they're present.
#
# The Now Playing tab shows:
#   • Current track title, artist, album
#   • Progress bar with elapsed / remaining time
#   • Full playlist with the playing track highlighted
#   • Player transport state (playing / paused / stopped)
#   • Auto-refreshes every 3 seconds; pauses when tab is not visible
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
SHARED_PROXY_PORT=2020            # Now Playing's own LMS proxy (2026=tape, 2027=spectrum are taken)
TAPE_PROXY_PORT=2026              # tape-analysis proxy, reused if present
SPECTRUM_PROXY_PORT=2027         # spectrum-stream proxy, reused if present

mkdir -p "$ADDON_DIR"

echo ""
echo "▶  Now Playing Helper — kiosk tab installer"
echo ""

###############################################
# LMS PROXY — install-if-needed
#
# The browser can't call LMS directly (CORS), so Now Playing needs a small
# CORS proxy. Tape (2026) and Spectrum (2027) each already run one, but
# neither is guaranteed to be installed — so Now Playing installs its own on
# port 2020 and simply reuses tape's or spectrum's when they happen to be up
# (see the discovery logic in the addon JS). Idempotent: safe to re-run.
###############################################
ensure_lms_proxy() {
  local host="${1:-localhost}" port="${2:-9000}"
  local proxy_py="$ADDON_DIR/lms-proxy.py"
  local proxy_conf="$ADDON_DIR/lms-proxy.conf"

  if ! command -v python3 >/dev/null 2>&1; then
    echo "❌ python3 is required for the LMS proxy but was not found."
    echo "   Install it (e.g. sudo apt install python3) and re-run."
    return 1
  fi

  cat > "$proxy_py" <<'PYEOF'
#!/usr/bin/env python3
"""lms-proxy — CORS proxy so the Now Playing kiosk tab can reach LMS/Lyrion
JSON-RPC from the browser. Standard library only, no dependencies."""
import json, os, urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

LMS_HOST = os.environ.get("NP_LMS_HOST", "localhost")
LMS_PORT = int(os.environ.get("NP_LMS_PORT", "9000"))
PORT     = int(os.environ.get("NP_PROXY_PORT", "2020"))
LMS_URL  = f"http://{LMS_HOST}:{LMS_PORT}/jsonrpc.js"

class H(BaseHTTPRequestHandler):
    def _cors(self):
        self.send_header("Access-Control-Allow-Origin", "*")
        self.send_header("Access-Control-Allow-Methods", "GET, POST, OPTIONS")
        self.send_header("Access-Control-Allow-Headers", "Content-Type")

    def do_OPTIONS(self):
        self.send_response(204); self._cors(); self.end_headers()

    def do_GET(self):
        if self.path.rstrip("/") == "/ping":
            body = json.dumps({"status": "ok", "service": "lms-proxy"}).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self._cors(); self.end_headers(); self.wfile.write(body)
        else:
            self.send_response(404); self._cors(); self.end_headers()

    def do_POST(self):
        if self.path.rstrip("/") != "/lms":
            self.send_response(404); self._cors(); self.end_headers(); return
        try:
            n = int(self.headers.get("Content-Length", 0))
            payload = self.rfile.read(n)
            req = urllib.request.Request(
                LMS_URL, data=payload,
                headers={"Content-Type": "application/json"}, method="POST")
            with urllib.request.urlopen(req, timeout=8) as up:
                data = up.read()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self._cors(); self.end_headers(); self.wfile.write(data)
        except Exception as e:
            body = json.dumps({"error": str(e)}).encode()
            self.send_response(502)
            self.send_header("Content-Type", "application/json")
            self._cors(); self.end_headers(); self.wfile.write(body)

    def log_message(self, *a):
        pass

if __name__ == "__main__":
    ThreadingHTTPServer(("127.0.0.1", PORT), H).serve_forever()
PYEOF
  chmod +x "$proxy_py"

  cat > "$proxy_conf" <<EOF
NP_LMS_HOST=$host
NP_LMS_PORT=$port
NP_PROXY_PORT=$SHARED_PROXY_PORT
EOF

  local already=0
  if curl -s --max-time 2 "http://127.0.0.1:${SHARED_PROXY_PORT}/ping" | grep -q "ok"; then
    already=1
  fi

  if command -v systemctl >/dev/null 2>&1; then
    if [ "$already" -eq 1 ]; then
      echo "✅ LMS proxy already installed on port ${SHARED_PROXY_PORT} — refreshing config."
    else
      echo "Installing LMS proxy 'lms-proxy' on port ${SHARED_PROXY_PORT} (may prompt for sudo)…"
    fi
    if sudo tee /etc/systemd/system/lms-proxy.service >/dev/null <<UNIT
[Unit]
Description=LMS CORS proxy for kiosk Now Playing tab
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=$(whoami)
EnvironmentFile=$proxy_conf
ExecStart=/usr/bin/env python3 $proxy_py
Restart=on-failure
RestartSec=2

[Install]
WantedBy=multi-user.target
UNIT
    then
      sudo systemctl daemon-reload || true
      sudo systemctl enable lms-proxy >/dev/null 2>&1 || true
      sudo systemctl restart lms-proxy 2>/dev/null \
        || sudo systemctl start lms-proxy 2>/dev/null || true
    fi
  else
    echo "   systemd unavailable — starting proxy in the background."
    echo "   Note: a background start won't survive a reboot."
    pkill -f "lms-proxy.py" 2>/dev/null || true
    NP_LMS_HOST="$host" NP_LMS_PORT="$port" NP_PROXY_PORT="$SHARED_PROXY_PORT" \
      nohup python3 "$proxy_py" >/tmp/lms-proxy.log 2>&1 &
    disown 2>/dev/null || true
  fi

  sleep 1
  if curl -s --max-time 3 "http://127.0.0.1:${SHARED_PROXY_PORT}/ping" | grep -q "ok"; then
    echo "✅ LMS proxy is running on port ${SHARED_PROXY_PORT}."
    return 0
  fi
  echo "⚠️  Could not confirm the LMS proxy on port ${SHARED_PROXY_PORT}."
  echo "    Check:  sudo systemctl status lms-proxy   (or /tmp/lms-proxy.log)"
  return 1
}

###############################################
# KIOSK HTML CHECK
###############################################
if [ ! -f "$KIOSK_HTML" ]; then
  echo "❌ kiosk-wrapper.html not found at $KIOSK_HTML"
  echo "   Make sure kiosk-wrapper.html is in your home folder, then re-run."
  exit 1
fi

###############################################
# LMS CONNECTION — reuse tape-lms.conf if present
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

###############################################
# ENSURE AN LMS PROXY EXISTS (install if needed)
###############################################
echo ""
if ! ensure_lms_proxy "$LMS_HOST" "$LMS_PORT"; then
  echo ""
  if [ -n "${KIOSK_NONINTERACTIVE:-}" ]; then
    echo "Carrying on — the Now tab finds the proxy by itself once it's running."
  else
    read -rp "Continue without a confirmed proxy? (y/n): " CONT
    [[ "$CONT" =~ ^[Yy] ]] || exit 1
  fi
fi

###############################################
# WRITE nowplaying-config.js
###############################################
cat > "$ADDON_DIR/nowplaying-config.js" <<EOF
window.NP_ADDON = {
  enabled:       true,
  lmsHost:       "${LMS_HOST}",
  lmsPort:       ${LMS_PORT},
  proxyPort:     ${SHARED_PROXY_PORT},                              // Now Playing's own proxy
  fallbackPorts: [${TAPE_PROXY_PORT}, ${SPECTRUM_PROXY_PORT}],      // reuse tape / spectrum if present
};
EOF

echo "✅ Created $ADDON_DIR/nowplaying-config.js"

###############################################
# WRITE nowplaying-addon.js
###############################################
cat <<'JSEOF' > "$ADDON_DIR/nowplaying-addon.js"
// KioskTabs (the shared tab strip) comes from addons/kiosk-tabs.js, which the
// kiosk page loads before this file.
(function () {
  "use strict";

  // ── config + proxy discovery ──────────────────────────────────────
  function cfg() { return window.NP_ADDON || {}; }

  // Which proxy port are we actually talking to? Discovered at boot.
  let ACTIVE_PORT = null;

  function candidatePorts() {
    const c = cfg();
    const list = [];
    if (c.proxyPort)    list.push(c.proxyPort);
    (c.fallbackPorts || []).forEach(p => list.push(p));
    if (c.analysisPort) list.push(c.analysisPort);   // backward-compat
    if (!list.length)   list.push(2020, 2026, 2027);
    return [...new Set(list)];
  }

  function svcUrl(p) {
    const port = ACTIVE_PORT || candidatePorts()[0];
    return `http://127.0.0.1:${port}${p}`;
  }

  // Ping each candidate and latch onto the first that answers. The kiosk's
  // three proxies reply differently — lms-proxy: {"status":"ok"},
  // tape: {"ok":true}, spectrum: plain "ok" — so we just check for a 200
  // whose body contains "ok" rather than a specific JSON shape.
  async function discoverProxy() {
    for (const port of candidatePorts()) {
      try {
        const r = await fetch(`http://127.0.0.1:${port}/ping`, { method: "GET" });
        if (!r.ok) continue;
        const t = (await r.text()).toLowerCase();
        if (t.includes("ok")) { ACTIVE_PORT = port; return port; }
      } catch (_) { /* try next candidate */ }
    }
    return null;
  }

  // ── state ─────────────────────────────────────────────────────────
  const S = {
    phase:       "init",
    players:     [],
    playerId:    null,
    playerName:  null,
    playlist:    [],
    pollTimer:   null,
    tickTimer:   null,
    tickBase:    null,
    // track what was last rendered so we avoid needless full re-renders
    lastTrackId: null,   // playlist_cur_index + title key
    lastTotal:   null,
  };

  // ── LMS JSON-RPC via analysis-service proxy ───────────────────────
  async function lms(params) {
    const r = await fetch(svcUrl("/lms"), {
      method:  "POST",
      headers: { "Content-Type": "application/json" },
      body:    JSON.stringify({ id: 1, method: "slim.request", params }),
    });
    if (!r.ok) throw new Error(`LMS proxy HTTP ${r.status}`);
    return (await r.json()).result;
  }

  async function fetchPlayers() {
    const r = await lms(["-", ["players", "0", "20"]]);
    return (r && r.players_loop) ? r.players_loop : [];
  }

  async function fetchStatus(pid) {
    return lms([pid, ["status", "0", "999", "tags:tdualK"]]);
  }

  // ── helpers ───────────────────────────────────────────────────────
  function fmtT(s) {
    if (s === null || s === undefined || isNaN(s)) return "-:--";
    s = Math.max(0, Math.round(s));
    return Math.floor(s / 60) + ":" + String(s % 60).padStart(2, "0");
  }

  function esc(s) {
    return String(s || "")
      .replace(/&/g, "&amp;").replace(/</g, "&lt;")
      .replace(/>/g, "&gt;").replace(/"/g, "&quot;");
  }

  function npView()   { return document.getElementById("fa-np-view"); }
  function setHTML(h) { const v = npView(); if (v) v.innerHTML = h; }

  // ── renderers ─────────────────────────────────────────────────────
  function renderLoading(msg) {
    S.lastTrackId = null; S.lastTotal = null;
    setHTML(`
      <div class="np-center">
        <div class="np-spinner">◈</div>
        <div class="np-msg">${esc(msg)}</div>
      </div>`);
  }

  function renderError(msg) {
    S.lastTrackId = null; S.lastTotal = null;
    setHTML(`
      <div class="np-center">
        <div class="np-err-glyph">✕</div>
        <div class="np-msg">${esc(msg)}</div>
      </div>`);
  }

  function renderPlayerSelect() {
    S.lastTrackId = null; S.lastTotal = null;
    const btns = S.players.map(p =>
      `<div class="np-player-btn" data-id="${esc(p.playerid)}">${esc(p.name)}</div>`
    ).join("");
    setHTML(`
      <div class="np-phase-label">SELECT PLAYER</div>
      <div class="np-player-grid">${btns}</div>`);
    npView().querySelectorAll(".np-player-btn").forEach(btn => {
      btn.addEventListener("click", () => {
        S.playerId   = btn.dataset.id;
        S.playerName = btn.textContent;
        startPolling();
      });
    });
  }

  // Full structural render — only called when track or playlist changes
  function renderLiveFull(st, cur, total, title, artist, album, modeGlyph, modeCls, elapsed, dur, pct) {
    const rows = S.playlist.map((t, i) => {
      const active = (i === cur);
      return `<div class="np-pl-row${active ? " np-pl-active" : ""}"${active ? ' id="np-pl-cur"' : ""}>
        <span class="np-pl-num">${i + 1}</span>
        <span class="np-pl-name">${esc(t.title || "Unknown")}</span>
        <span class="np-pl-dur">${fmtT(parseFloat(t.duration) || 0)}</span>
      </div>`;
    }).join("");

    setHTML(`
      <div class="np-now-card">
        <div class="np-now-header">
          <span class="np-transport ${modeCls}" id="np-transport">${modeGlyph}</span>
          <div class="np-now-meta">
            <div class="np-now-title">${esc(title)}</div>
            <div class="np-now-sub">${esc(artist)}${artist && album ? " \u2014 " : ""}${esc(album)}</div>
          </div>
          <div class="np-track-badge">${cur >= 0 ? cur + 1 : "\u2014"}&nbsp;/&nbsp;${total}</div>
        </div>
        <div class="np-prog-wrap">
          <div class="np-prog-bar" id="np-prog-bar" style="width:${pct.toFixed(1)}%"></div>
        </div>
        <div class="np-time-row">
          <span id="np-elapsed">${fmtT(elapsed)}</span>
          <span id="np-remain">${dur > 0 ? "\u2212" + fmtT(dur - elapsed) : ""}</span>
        </div>
      </div>
      <div class="np-pl-divider">
        <span class="np-pl-label">PLAYLIST</span>
      </div>
      <div class="np-pl-list" id="np-pl-list">${rows}</div>`);

    requestAnimationFrame(() => {
      const el = document.getElementById("np-pl-cur");
      if (el) el.scrollIntoView({ block: "center", behavior: "smooth" });
    });
  }

  // Lightweight in-place update — only touches the elements that change each poll
  function updateLiveInPlace(cur, modeGlyph, modeCls, elapsed, dur, pct) {
    const tEl = document.getElementById("np-transport");
    const pEl = document.getElementById("np-prog-bar");
    const eEl = document.getElementById("np-elapsed");
    const rEl = document.getElementById("np-remain");
    if (tEl) { tEl.textContent = modeGlyph; tEl.className = "np-transport " + modeCls; }
    if (pEl) pEl.style.width = pct.toFixed(1) + "%";
    if (eEl) eEl.textContent = fmtT(elapsed);
    if (rEl) rEl.textContent = dur > 0 ? "\u2212" + fmtT(dur - elapsed) : "";

    // Update active row highlight without rebuilding the list
    const list = document.getElementById("np-pl-list");
    if (list) {
      list.querySelectorAll(".np-pl-row").forEach((row, i) => {
        const shouldBeActive = (i === cur);
        const isActive = row.classList.contains("np-pl-active");
        if (shouldBeActive && !isActive) {
          row.classList.add("np-pl-active");
          row.id = "np-pl-cur";
          row.scrollIntoView({ block: "nearest", behavior: "smooth" });
        } else if (!shouldBeActive && isActive) {
          row.classList.remove("np-pl-active");
          row.removeAttribute("id");
        }
      });
    }
  }

  function renderLive(st) {
    const mode    = st.mode;
    const cur     = parseInt(st.playlist_cur_index ?? -1, 10);
    const total   = parseInt(st.playlist_tracks ?? 0, 10);
    const dur     = parseFloat(st.duration ?? 0);
    const elapsed = S.tickBase ? S.tickBase.elapsed : parseFloat(st.time ?? 0);
    const pct     = dur > 0 ? Math.min(100, (elapsed / dur) * 100) : 0;

    const curTrack = (st.playlist_loop || [])[cur] || {};
    const title  = curTrack.title  || st.current_title || "\u2014";
    const artist = curTrack.artist || "";
    const album  = curTrack.album  || "";

    const modeGlyph = mode === "play" ? "\u25b6" : mode === "pause" ? "\u23f8" : "\u23f9";
    const modeCls   = mode === "play" ? "np-play" : mode === "pause" ? "np-pause" : "np-stop";

    // Key that changes whenever the actual track or playlist length changes
    const trackId = `${cur}:${title}:${total}`;

    if (trackId !== S.lastTrackId || total !== S.lastTotal) {
      // Track or playlist changed — full re-render needed
      S.lastTrackId = trackId;
      S.lastTotal   = total;
      renderLiveFull(st, cur, total, title, artist, album, modeGlyph, modeCls, elapsed, dur, pct);
    } else {
      // Same track, just update the dynamic bits in place — no DOM rebuild, no scroll jump
      updateLiveInPlace(cur, modeGlyph, modeCls, elapsed, dur, pct);
    }
  }

  // ── elapsed-time tick (1 s interpolation between LMS polls) ──────
  function tickElapsed() {
    if (!S.tickBase || S.tickBase.mode !== "play") return;
    const age = (Date.now() - S.tickBase.serverTime) / 1000;
    const el  = Math.min(S.tickBase.elapsed + age, S.tickBase.dur || Infinity);
    const dur = S.tickBase.dur;
    const pct = dur > 0 ? Math.min(100, (el / dur) * 100) : 0;
    const eEl = document.getElementById("np-elapsed");
    const rEl = document.getElementById("np-remain");
    const pEl = document.getElementById("np-prog-bar");
    if (eEl) eEl.textContent = fmtT(el);
    if (rEl) rEl.textContent = dur > 0 ? "\u2212" + fmtT(dur - el) : "";
    if (pEl) pEl.style.width = pct.toFixed(1) + "%";
  }

  // ── poll logic ────────────────────────────────────────────────────
  async function pollNow() {
    // Self-cancel if the user has switched to another tab
    const v = document.getElementById("fa-np-view");
    if (v && !v.classList.contains("active")) { stopPolling(); return; }
    try {
      const st = await fetchStatus(S.playerId);
      if (!st) { renderError("No response from LMS."); return; }
      const elapsed = parseFloat(st.time ?? 0);
      const dur     = parseFloat(st.duration ?? 0);
      S.tickBase = { serverTime: Date.now(), elapsed, dur, mode: st.mode };
      S.playlist = (st.playlist_loop || []).map(t => ({
        title:    t.title    || "Unknown",
        duration: parseFloat(t.duration) || 0,
        artist:   t.artist   || "",
        album:    t.album    || "",
      }));
      S.phase = "live";
      renderLive(st);
    } catch (e) {
      renderError("Lost contact with LMS: " + e.message);
      stopPolling();
    }
  }

  function startPolling() {
    stopPolling();
    renderLoading("Connecting to player\u2026");
    pollNow();
    S.pollTimer = setInterval(pollNow, 3000);
    S.tickTimer = setInterval(tickElapsed, 1000);
  }

  function stopPolling() {
    if (S.pollTimer) { clearInterval(S.pollTimer); S.pollTimer = null; }
    if (S.tickTimer) { clearInterval(S.tickTimer); S.tickTimer = null; }
  }

  // ── boot ──────────────────────────────────────────────────────────
  async function boot() {
    stopPolling();
    S.phase = "loading";
    renderLoading("Locating LMS proxy\u2026");

    // Find a working proxy (our own on 2020, or tape/spectrum if present).
    const port = await discoverProxy();
    if (!port) {
      renderError("No LMS proxy is reachable.\nStart it with:\nsudo systemctl start lms-proxy");
      return;
    }

    renderLoading("Reading LMS player list\u2026");
    try {
      const players = await fetchPlayers();
      S.players = players;
      if (!players.length) { renderError("No players found on LMS \u2014 is Squeezelite running?"); return; }
      if (players.length === 1) {
        S.playerId   = players[0].playerid;
        S.playerName = players[0].name;
        startPolling();
      } else {
        S.phase = "player-select";
        renderPlayerSelect();
      }
    } catch (e) {
      renderError("Could not connect to LMS.\nCheck nowplaying-config.js.\n(" + e.message + ")");
    }
  }

  // ── styles ────────────────────────────────────────────────────────
  function injectStyles() {
    if (document.getElementById("fa-np-addon-style")) return;
    const s = document.createElement("style");
    s.id = "fa-np-addon-style";
    s.textContent = `

      /* ── shared tab strip (no-op if tape/bus already defined these) ── */
      #fa-tabs-vertical {
        position: absolute; top: 10px; left: 0;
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
      .fa-view { display: none; height: 100%; }
      .fa-view.active { display: flex; }

      /* ── Now Playing view shell ── */
      #fa-np-view {
        position: absolute;
        top: 6px; left: 42px; right: 6px; bottom: 6px;
        flex-direction: column;
        background: transparent;
        border-radius: 10px;
        padding: 8px 10px;
        gap: 6px;
        overflow: hidden;
        box-sizing: border-box;
        font-family: inherit;
        color: #fff;
      }
      #fa-np-view * { min-width: 0; }

      /* ── loading / error ── */
      .np-center {
        display: flex; flex-direction: column;
        align-items: center; justify-content: center;
        flex: 1; gap: 10px; text-align: center;
      }
      .np-spinner {
        font-size: 30px; color: rgba(255,255,255,0.75);
        animation: np-pulse 1.2s ease-in-out infinite alternate;
      }
      @keyframes np-pulse { from { opacity:.3 } to { opacity:1 } }
      .np-err-glyph { font-size: 30px; opacity: 0.6; }
      .np-msg { font-size: 14px; color: rgba(255,255,255,0.75); max-width: 90%; white-space: pre-line; }

      /* ── player select ── */
      .np-phase-label {
        font-size: 11px; letter-spacing: 3px; color: rgba(255,255,255,0.65);
        text-transform: uppercase; margin-bottom: 6px; flex-shrink: 0;
      }
      .np-player-grid { display: flex; gap: 8px; flex-wrap: wrap; }
      .np-player-btn {
        background: rgba(255,255,255,0.08); border: none; border-radius: 6px;
        color: #fff; padding: 8px 14px; cursor: pointer;
        font-size: 14px; font-family: inherit;
      }
      .np-player-btn:hover { background: rgba(255,255,255,0.14); }

      /* ── now-playing card ── */
      .np-now-card {
        flex-shrink: 0;
        background: rgba(255,255,255,0.07);
        border-radius: 8px; padding: 9px 11px;
        display: flex; flex-direction: column; gap: 7px;
      }
      .np-now-header { display: flex; align-items: flex-start; gap: 9px; }
      .np-transport  { font-size: 16px; flex-shrink: 0; margin-top: 2px; }
      .np-play  { color: #fff; }
      .np-pause { color: rgba(255,255,255,0.55); }
      .np-stop  { color: rgba(255,255,255,0.35); }

      .np-now-meta { flex: 1; overflow: hidden; }
      .np-now-title {
        font-size: 16px; font-weight: 700; color: #fff;
        white-space: nowrap; overflow: hidden; text-overflow: ellipsis;
      }
      .np-now-sub {
        font-size: 13px; color: rgba(255,255,255,0.75); margin-top: 3px;
        white-space: nowrap; overflow: hidden; text-overflow: ellipsis;
      }
      .np-track-badge {
        font-size: 12px; font-weight: 700;
        background: #266ade; color: #fff;
        border-radius: 5px; padding: 3px 8px;
        flex-shrink: 0; white-space: nowrap;
      }

      /* ── progress bar ── */
      .np-prog-wrap {
        width: 100%; height: 5px;
        background: rgba(255,255,255,0.15);
        border-radius: 3px; overflow: hidden;
      }
      .np-prog-bar {
        height: 100%; background: #266ade;
        border-radius: 3px; transition: width .9s linear;
      }
      .np-time-row {
        display: flex; justify-content: space-between;
        font-size: 12px; color: rgba(255,255,255,0.65);
      }
      #np-elapsed { color: #fff; }

      /* ── playlist ── */
      .np-pl-divider {
        display: flex; align-items: center; flex-shrink: 0; padding: 2px 0;
      }
      .np-pl-label {
        font-size: 10px; letter-spacing: 3px;
        color: rgba(255,255,255,0.5); text-transform: uppercase;
      }
      .np-pl-list {
        flex: 1; overflow-y: auto;
        display: flex; flex-direction: column;
        scrollbar-width: none; -ms-overflow-style: none;
      }
      .np-pl-list::-webkit-scrollbar { display: none; }
      .np-pl-row {
        display: flex; gap: 6px; align-items: center;
        font-size: 13px; padding: 5px 7px; border-radius: 5px;
        color: rgba(255,255,255,0.7); margin-bottom: 1px;
      }
      .np-pl-active {
        background: #266ade; color: #fff; font-weight: 700;
      }
      .np-pl-num {
        width: 22px; flex-shrink: 0; text-align: right;
        font-size: 12px; color: rgba(255,255,255,0.55);
      }
      .np-pl-active .np-pl-num { color: rgba(255,255,255,0.9); }
      .np-pl-name {
        flex: 1; overflow: hidden;
        text-overflow: ellipsis; white-space: nowrap;
      }
      .np-pl-dur {
        min-width: 38px; text-align: right;
        font-size: 12px; color: rgba(255,255,255,0.65); flex-shrink: 0;
      }
    `;
    document.head.appendChild(s);
  }

  // ── init ──────────────────────────────────────────────────────────
  function init() {
    const panel = document.getElementById("weather");
    if (!panel) return;
    if (!window.NP_ADDON || !window.NP_ADDON.enabled) return;
    if (document.getElementById("fa-np-addon-root")) return;

    const root = document.createElement("div");
    root.id = "fa-np-addon-root";
    root.style.display = "none";
    panel.appendChild(root);

    const view = window.KioskTabs.register("now", "Now", "fa-np-view");
    if (!view) return;
    injectStyles();

    // Start when our tab is shown; pause polling when another tab is shown.
    document.addEventListener("kiosk:tabshown", function (e) {
      if (e.detail.view === "now") {
        if (S.phase === "init") boot();
        else if (S.phase === "live" && !S.pollTimer) startPolling();
      } else {
        stopPolling();
      }
    });
  }

  if (document.readyState === "loading") {
    document.addEventListener("DOMContentLoaded", init);
  } else {
    init();
  }

})();
JSEOF

echo "✅ Created $ADDON_DIR/nowplaying-addon.js"

ensure_kiosk_tabs

###############################################
# INJECT INTO kiosk-wrapper.html
###############################################
if grep -q 'nowplaying-addon.js' "$KIOSK_HTML"; then
  echo "ℹ️  nowplaying-addon.js already in kiosk-wrapper.html — config updated, no re-injection needed."
else
  sed -i '0,/<\/body>/s|</body>|  <script src="addons/nowplaying-config.js"></script>\n  <script src="addons/nowplaying-addon.js"></script>\n</body>|' "$KIOSK_HTML"
  echo "✅ Injected nowplaying-config.js and nowplaying-addon.js into kiosk-wrapper.html"
fi

###############################################
# DONE
###############################################
echo ""
echo "🎉 Done! Here is what was installed:"
echo ""
echo "   Proxy  : ~/addons/lms-proxy.py   (service: lms-proxy, port ${SHARED_PROXY_PORT})"
echo "   Config : ~/addons/nowplaying-config.js"
echo "   Tab JS : ~/addons/nowplaying-addon.js"
echo ""
echo "   Now Playing no longer needs tape-deck-helper.sh. Install it on its own or"
echo "   alongside the tape / spectrum addons, in any order — it uses its own proxy"
echo "   (port ${SHARED_PROXY_PORT}) and reuses tape's (${TAPE_PROXY_PORT}) or spectrum's (${SPECTRUM_PROXY_PORT}) if they're up."
echo ""
echo "   On the kiosk a 'Now' tab will appear alongside your other tabs."
echo "   Refresh the kiosk page to pick up the new tab."
echo ""
