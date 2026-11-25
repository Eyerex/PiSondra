#!/bin/bash
set -euo pipefail

###############################################
# FOOTBALL HELPER
#
# Installs:
#   ~/addons/football-config.js  — favourite team + league config
#   ~/addons/football-addon.js   — kiosk tab: TV-style scores display
#   ~/addons/football-proxy.py   — local service, polls ESPN's public
#                                   soccer scoreboard endpoints and
#                                   serves clean JSON over localhost
#                                   (avoids CORS issues + keeps the
#                                   kiosk page itself simple)
#   /etc/systemd/system/football-proxy.service
#
# The Football tab shows:
#   • LEFT  — your favourite team's match, TV-graphic style
#             (score, status, league name)
#   • RIGHT — a continuously scrolling ticker of every match
#             across the Premier League, Championship,
#             League One and League Two
#
# Data source: ESPN's public (unofficial, undocumented) soccer
# scoreboard API. It's free and widely used for hobby projects like
# this, but it isn't an official/supported product, so the format
# could change without notice. If scores stop appearing, check
#   sudo journalctl -u football-proxy -f
# first.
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
FB_PROXY_PORT_PREF=2030   # preferred port; a free one at/above this is chosen below
# Ports other kiosk services always use, so Football never takes them even when
# they happen to be free right now (their service may simply not be running yet):
# 2020 Now Playing, 2026 Tape Deck, 2027 Spectrum, 8765-8767 kiosk controls.
FB_RESERVED_PORTS="2020 2026 2027 8765 8766 8767"

mkdir -p "$ADDON_DIR"

echo ""
echo "⚽ Football Helper — kiosk tab installer"
echo ""

###############################################
# KIOSK HTML CHECK
###############################################
if [ ! -f "$KIOSK_HTML" ]; then
  echo "❌ kiosk-wrapper.html not found at $KIOSK_HTML"
  echo "   Make sure kiosk-wrapper.html is in your home folder, then re-run."
  exit 1
fi

if ! command -v python3 >/dev/null 2>&1; then
  echo "❌ python3 is required but wasn't found. Install it then re-run."
  exit 1
fi
PY_BIN="$(command -v python3)"

###############################################
# PICK A FREE PROXY PORT
#
# 2027 is only a preference. If another service already holds it (the
# cause of "Address already in use" crash-loops), bind-test upward and
# use the first free port. The chosen port is templated into the proxy,
# the addon config, and the ping check together, so they always agree.
###############################################
FB_PROXY_PORT="$("$PY_BIN" - "$FB_PROXY_PORT_PREF" "$FB_RESERVED_PORTS" <<'PYEOF'
import socket, sys
pref = int(sys.argv[1])
chosen = pref
reserved = {int(x) for x in sys.argv[2].split()}
for p in range(pref, pref + 30):
    if p in reserved:
        continue
    s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    try:
        s.bind(("127.0.0.1", p))
        chosen = p
        break
    except OSError:
        continue
    finally:
        s.close()
print(chosen)
PYEOF
)"

if [ "$FB_PROXY_PORT" != "$FB_PROXY_PORT_PREF" ]; then
  echo "ℹ️  Port $FB_PROXY_PORT_PREF was busy — using $FB_PROXY_PORT for the football proxy instead."
fi

###############################################
# FAVOURITE TEAM
###############################################
CONFIG_FILE="$ADDON_DIR/football.conf"

echo ""
echo "Which league is your team in?"
echo "  1) Premier League"
echo "  2) Championship"
echo "  3) League One"
echo "  4) League Two"
if [ -n "${FB_LEAGUE_NUM:-}" ]; then
  LEAGUE_NUM="$FB_LEAGUE_NUM"       # chosen in the Addons popup
  echo "League: $LEAGUE_NUM"
else
  read -rp "Pick a number [1-4]: " LEAGUE_NUM
fi

case "$LEAGUE_NUM" in
  1) TEAM_LEAGUE_SLUG="eng.1"; TEAM_LEAGUE_NAME="Premier League" ;;
  2) TEAM_LEAGUE_SLUG="eng.2"; TEAM_LEAGUE_NAME="Championship" ;;
  3) TEAM_LEAGUE_SLUG="eng.3"; TEAM_LEAGUE_NAME="League One" ;;
  4) TEAM_LEAGUE_SLUG="eng.4"; TEAM_LEAGUE_NAME="League Two" ;;
  *) echo "❌ Invalid choice."; exit 1 ;;
esac

if [ -n "${FB_TEAM:-}" ]; then
  TEAM_CANON="$FB_TEAM"             # chosen in the Addons popup
else
echo ""
echo "Looking up teams in the $TEAM_LEAGUE_NAME (needs internet for this step)..."

TEAM_LIST_OUTPUT="$("$PY_BIN" - "$TEAM_LEAGUE_SLUG" <<'PYEOF'
import sys, json, urllib.request

slug = sys.argv[1]
url = f"https://site.api.espn.com/apis/site/v2/sports/soccer/{slug}/teams?limit=50"
try:
    req = urllib.request.Request(url, headers={"User-Agent": "kiosk-football-addon/1.0", "Accept": "application/json, text/plain, */*", "Accept-Language": "en-GB,en;q=0.9"})
    with urllib.request.urlopen(req, timeout=10) as r:
        data = json.load(r)
    teams = data.get("sports", [{}])[0].get("leagues", [{}])[0].get("teams", [])
    names = sorted({t.get("team", {}).get("displayName", "") for t in teams} - {""})
    for n in names:
        print(n)
    if not names:
        print("ESPN returned no teams for this league right now.", file=sys.stderr)
except Exception as e:
    # stderr only — stdout must stay clean (it's the team list)
    print(f"team lookup failed: {e}", file=sys.stderr)
PYEOF
)"

if [ -z "$TEAM_LIST_OUTPUT" ]; then
  echo "⚠️  Couldn't fetch the team list (no internet, or ESPN didn't respond)."
  read -rp "Type your team's name manually instead: " TEAM_CANON
  if [ -z "$TEAM_CANON" ]; then
    echo "❌ No team entered."
    exit 1
  fi
else
  mapfile -t TEAM_LIST <<< "$TEAM_LIST_OUTPUT"
  echo ""
  echo "Which team do you support?"
  i=1
  for t in "${TEAM_LIST[@]}"; do
    echo "  $i) $t"
    i=$((i+1))
  done
  read -rp "Pick a number: " TEAM_NUM
  if ! [[ "$TEAM_NUM" =~ ^[0-9]+$ ]] || [ "$TEAM_NUM" -lt 1 ] || [ "$TEAM_NUM" -gt "${#TEAM_LIST[@]}" ]; then
    echo "❌ Invalid choice."
    exit 1
  fi
  TEAM_CANON="${TEAM_LIST[$((TEAM_NUM-1))]}"
fi
fi

echo "✅ Using: $TEAM_CANON ($TEAM_LEAGUE_NAME)"

cat > "$CONFIG_FILE" <<EOF
FB_TEAM="$TEAM_CANON"
FB_LEAGUE_SLUG="$TEAM_LEAGUE_SLUG"
EOF

###############################################
# DEMO MODE
###############################################
echo ""
echo "There's no league football on right now in the off-season, so the"
echo "tab would just show empty panels until fixtures resume."
if [ -n "${FB_DEMO:-}" ]; then
  DEMO_IN="$FB_DEMO"                # chosen in the Addons popup (y/n)
else
  read -rp "Show made-up demo scores in the meantime, so you can see how it looks and runs? (y/n) [y]: " DEMO_IN
fi
DEMO_MODE="true"
[[ "$DEMO_IN" =~ ^[Nn] ]] && DEMO_MODE="false"

###############################################
# WRITE football-config.js
###############################################
ESC_TEAM_CANON="${TEAM_CANON//\"/\\\"}"
cat > "$ADDON_DIR/football-config.js" <<EOF
window.FB_ADDON = {
  enabled:        true,
  proxyPort:      ${FB_PROXY_PORT},
  team:           "${ESC_TEAM_CANON}",
  teamLeagueSlug: "${TEAM_LEAGUE_SLUG}",
  teamLeagueName: "${TEAM_LEAGUE_NAME}",
  demoMode:       ${DEMO_MODE},
};
EOF

echo "✅ Created $ADDON_DIR/football-config.js"

###############################################
# WRITE football-proxy.py
###############################################
cat <<'PYEOF' > "$ADDON_DIR/football-proxy.py"
#!/usr/bin/env python3
"""
Local proxy for the kiosk Football addon.

Polls ESPN's public (unofficial) soccer scoreboard endpoints for the
Premier League, Championship, League One and League Two every
REFRESH_SECONDS, and serves the combined result as JSON over
http://127.0.0.1:PORT/scores — with CORS headers so the kiosk page
can fetch it directly.

This endpoint is undocumented/unsupported by ESPN. It's been stable
for a long time and is widely used in hobby projects, but the shape
could change. If matches stop appearing, check the logs:
    sudo journalctl -u football-proxy -f
"""
import json
import threading
import time
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PORT = __FB_PROXY_PORT__
REFRESH_SECONDS = 20

LEAGUES = [
    ("eng.1", "Premier League"),
    ("eng.2", "Championship"),
    ("eng.3", "League One"),
    ("eng.4", "League Two"),
]

cache = {"ok": False, "leagues": {}, "updated": 0}
cache_lock = threading.Lock()


def fetch_league(slug):
    url = f"https://site.api.espn.com/apis/site/v2/sports/soccer/{slug}/scoreboard"
    req = urllib.request.Request(url, headers={"User-Agent": "kiosk-football-addon/1.0", "Accept": "application/json, text/plain, */*", "Accept-Language": "en-GB,en;q=0.9"})
    with urllib.request.urlopen(req, timeout=8) as r:
        data = json.load(r)

    matches = []
    for ev in data.get("events", []):
        try:
            comp = ev["competitions"][0]
            competitors = comp.get("competitors", [])
            home = next((c for c in competitors if c.get("homeAway") == "home"), {})
            away = next((c for c in competitors if c.get("homeAway") == "away"), {})
            status = ev.get("status", {}).get("type", {})
            matches.append({
                "home":       home.get("team", {}).get("displayName", "?"),
                "homeScore":  home.get("score", ""),
                "away":       away.get("team", {}).get("displayName", "?"),
                "awayScore":  away.get("score", ""),
                "state":      status.get("state", "pre"),  # pre | in | post
                "statusText": status.get("shortDetail", ""),
                "date":       ev.get("date", ""),
            })
        except Exception:
            continue
    return matches


def refresh_loop():
    while True:
        result = {}
        ok_any = False
        for slug, name in LEAGUES:
            try:
                result[slug] = {"name": name, "matches": fetch_league(slug)}
                ok_any = True
            except Exception as e:
                # keep last-known matches if a single league fetch fails
                prev = cache.get("leagues", {}).get(slug, {})
                result[slug] = {"name": name, "matches": prev.get("matches", []), "error": str(e)}
        with cache_lock:
            cache["ok"] = ok_any
            cache["leagues"] = result
            cache["updated"] = time.time()
        time.sleep(REFRESH_SECONDS)


class Handler(BaseHTTPRequestHandler):
    def _send(self, code, payload):
        body = json.dumps(payload).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Access-Control-Allow-Origin", "*")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        if self.path.startswith("/ping"):
            self._send(200, {"ok": True})
        elif self.path.startswith("/scores"):
            with cache_lock:
                self._send(200, dict(cache))
        else:
            self._send(404, {"error": "not found"})

    def log_message(self, fmt, *args):
        pass  # keep journalctl quiet


if __name__ == "__main__":
    threading.Thread(target=refresh_loop, daemon=True).start()
    ThreadingHTTPServer(("127.0.0.1", PORT), Handler).serve_forever()
PYEOF

sed -i "s/__FB_PROXY_PORT__/${FB_PROXY_PORT}/" "$ADDON_DIR/football-proxy.py"
chmod +x "$ADDON_DIR/football-proxy.py"

echo "✅ Created $ADDON_DIR/football-proxy.py"

###############################################
# SYSTEMD SERVICE
###############################################
SERVICE_USER="$(whoami)"

echo ""
echo "Installing football-proxy as a systemd service (needs sudo)..."

sudo tee /etc/systemd/system/football-proxy.service > /dev/null <<EOF
[Unit]
Description=Football scores proxy for kiosk addon
After=network-online.target
Wants=network-online.target

[Service]
ExecStart=${PY_BIN} ${ADDON_DIR}/football-proxy.py
Restart=always
RestartSec=5
User=${SERVICE_USER}

[Install]
WantedBy=multi-user.target
EOF

sudo systemctl daemon-reload
sudo systemctl reset-failed football-proxy.service 2>/dev/null || true
sudo systemctl enable football-proxy.service
# restart (not just start) so a reinstall actually reloads the new code/port
# rather than leaving an already-running old copy in place.
sudo systemctl restart football-proxy.service

echo "Waiting for the proxy to come up..."
sleep 2
PING=$(curl -s --max-time 3 "http://127.0.0.1:${FB_PROXY_PORT}/ping" || true)
if echo "$PING" | grep -q '"ok"'; then
  echo "✅ football-proxy service is running."
else
  echo "⚠️  No response yet from football-proxy — that's normal on first start"
  echo "   while it fetches data from ESPN. Check status with:"
  echo "     sudo systemctl status football-proxy"
fi

###############################################
# WRITE football-addon.js
###############################################
cat <<'JSEOF' > "$ADDON_DIR/football-addon.js"
(function () {
  "use strict";

  function cfg()    { return window.FB_ADDON || {}; }
  function svcUrl(p){ return `http://127.0.0.1:${cfg().proxyPort || 2027}${p}`; }

  const S = { data: null, pollTimer: null, leagueRowsHTML: "", pendingLeagueRows: null, cycleRowsHTML: "", pendingCycleRows: null };

  // ── demo data — used while demoMode is on (e.g. off-season), so the
  // tab has something to show. Opponent names are deliberately fake so
  // it never reads as a real result; only the supported team's own
  // name (from config) is real. The clock ticks forward each poll and
  // loops once it reaches full time, for a "live" feel while testing.
  const DEMO = { minute: 38, ended: false, restartAt: 0 };

  function tickDemoClock() {
    if (!DEMO.ended) {
      DEMO.minute += 1;
      if (DEMO.minute >= 90) {
        DEMO.minute = 90;
        DEMO.ended = true;
        DEMO.restartAt = Date.now() + 90 * 1000;
      }
    } else if (Date.now() >= DEMO.restartAt) {
      DEMO.minute = 1;
      DEMO.ended = false;
    }
  }

  function demoMatch(home, away, homeScore, awayScore, state, statusText) {
    return { home, away, homeScore: String(homeScore), awayScore: String(awayScore), state, statusText, date: "" };
  }

  function buildDemoData(c) {
    tickDemoClock();
    const featuredState  = DEMO.ended ? "post" : "in";
    const featuredStatus = DEMO.ended ? "FT" : DEMO.minute + "'";
    const slug = c.teamLeagueSlug || "eng.1";

    const leagues = {
      "eng.1": { name: "Premier League", matches: [] },
      "eng.2": { name: "Championship",   matches: [] },
      "eng.3": { name: "League One",     matches: [] },
      "eng.4": { name: "League Two",     matches: [] },
    };

    leagues[slug].matches.push(
      demoMatch(c.team || "Your Team", "Demo Rovers", 2, 1, featuredState, featuredStatus)
    );

    const filler = {
      "eng.1": [["Sample Town", "Placeholder FC", 1, 1, "post", "FT"], ["Mock City", "Example United", 0, 2, "post", "FT"], ["Concept Rovers", "Draft Albion", 1, 0, "pre", "17:30"]],
      "eng.2": [["Trial Wanderers", "Preview Albion", 0, 0, "in", "61'"], ["Demo Athletic", "Test Rangers", 3, 2, "post", "FT"], ["Sample Harbour", "Mock Vale", 0, 1, "pre", "15:00"]],
      "eng.3": [["Sandbox FC", "Concept Town", 1, 0, "pre", "15:00"], ["Filler United", "Stand-in City", 2, 1, "post", "FT"]],
      "eng.4": [["Draft County", "Stub Villa", 2, 2, "post", "FT"]],
    };
    Object.keys(filler).forEach(s => {
      filler[s].forEach(([h, a, hs, as_, state, status]) => {
        leagues[s].matches.push(demoMatch(h, a, hs, as_, state, status));
      });
    });

    return { ok: true, leagues, updated: Date.now() / 1000 };
  }

  async function fetchScores() {
    if (cfg().demoMode) return buildDemoData(cfg());
    const r = await fetch(svcUrl("/scores"));
    if (!r.ok) throw new Error("proxy HTTP " + r.status);
    return r.json();
  }

  function fbView()   { return document.getElementById("fa-fb-view"); }
  function setHTML(h) { const v = fbView(); if (v) v.innerHTML = h; }
  function esc(s) {
    return String(s || "")
      .replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;");
  }

  function findTeamMatch(leagues, leagueSlug, teamName) {
    const lg = leagues[leagueSlug];
    if (!lg) return null;
    const needle = teamName.toLowerCase();
    return lg.matches.find(m =>
      m.home.toLowerCase().includes(needle) || m.away.toLowerCase().includes(needle)
    ) || null;
  }

  function statusBadge(m) {
    if (m.state === "in")   return `<span class="fb-live-dot"></span>${esc(m.statusText || "LIVE")}`;
    if (m.state === "post") return "FT";
    return esc(m.statusText || "");
  }

  function renderFeature(match, leagueName, teamName) {
    if (!match) {
      return `
        <div class="fb-feature-card fb-feature-empty">
          <div class="fb-feature-league">${esc(leagueName)}</div>
          <div class="fb-feature-empty-msg">No match today for<br>${esc(teamName)}</div>
        </div>`;
    }
    return `
      <div class="fb-feature-card">
        <div class="fb-feature-league">${esc(leagueName)}</div>
        <div class="fb-feature-row">
          <div class="fb-feature-team">${esc(match.home)}</div>
          <div class="fb-feature-score">${esc(match.homeScore || "-")}</div>
        </div>
        <div class="fb-feature-row">
          <div class="fb-feature-team">${esc(match.away)}</div>
          <div class="fb-feature-score">${esc(match.awayScore || "-")}</div>
        </div>
        <div class="fb-feature-status">${statusBadge(match)}</div>
      </div>`;
  }

  function isTeamRow(m, teamName) {
    const n = teamName.toLowerCase();
    return m.home.toLowerCase().includes(n) || m.away.toLowerCase().includes(n);
  }

  function buildTickRow(m, opts) {
    const mine = opts.highlight && isTeamRow(m, opts.teamName);
    return `
      <div class="fb-tick-row${mine ? " fb-tick-row--mine" : ""}">
        <span class="fb-tick-team fb-tick-home">${esc(m.home)}</span>
        <span class="fb-tick-mid">
          <span class="fb-tick-score">${esc(m.homeScore || "-")}-${esc(m.awayScore || "-")}</span>
          <span class="fb-tick-status">${statusBadge(m)}</span>
        </span>
        <span class="fb-tick-team fb-tick-away">${esc(m.away)}</span>
      </div>`;
  }

  function renderLeagueRows(leagues, leagueSlug, teamName) {
    const lg = leagues[leagueSlug];
    if (!lg) return [];
    return lg.matches.map(m =>
      buildTickRow(m, { highlight: true, teamName })
    );
  }

  function scrollTrackHTML(rowsHTML) {
    return `
      <div class="fb-scroll-track">
        <div class="fb-tick-rows">${rowsHTML}</div>
        <div class="fb-tick-rows" aria-hidden="true">${rowsHTML}</div>
      </div>`;
  }

  // live matches first, then finished (already informative), then upcoming
  function sortForCycle(matches) {
    const order = { in: 0, post: 1, pre: 2 };
    return matches.slice().sort((a, b) => (order[a.state] ?? 3) - (order[b.state] ?? 3));
  }

  function otherLeaguesList(leagues, excludeSlug) {
    const order = ["eng.1", "eng.2", "eng.3", "eng.4"].filter(s => s !== excludeSlug);
    return order
      .map(slug => ({ slug, name: (leagues[slug] || {}).name || slug, matches: (leagues[slug] || {}).matches || [] }))
      .filter(l => l.matches.length > 0);
  }

  // Builds the page once. Called the first time data arrives, or after
  // an error/loading state — never on routine updates, so the league
  // ticker's scroll animation is only ever touched when it has to be.
  function buildSkeleton() {
    setHTML(`
      <div class="fb-feature-col">
        <div id="fb-feature-card-wrap"></div>
        <div class="fb-league-ticker" id="fb-league-ticker"></div>
      </div>
      <div class="fb-cycle-col" id="fb-cycle-col"></div>`);
  }

  // Swaps fresh rows into an already-scrolling track only when the CSS
  // animation completes a loop — at that instant the visible content is
  // at the seam between the two duplicated copies, so replacing it is
  // invisible. If a score changes mid-scroll, it appears on the next
  // pass rather than yanking the scroll back to the top.
  function attachLoopSwap(track, getPendingHTML, onSwap) {
    track.addEventListener("animationiteration", () => {
      const pending = getPendingHTML();
      if (pending === null) return;
      track.querySelectorAll(".fb-tick-rows").forEach(el => { el.innerHTML = pending; });
      onSwap();
      sizeScrollTracks();
    });
  }

  function updateLeagueTicker(leagues, c) {
    const ticker = document.getElementById("fb-league-ticker");
    if (!ticker) return;
    const leagueName = (leagues[c.teamLeagueSlug] || {}).name || c.teamLeagueName || "";
    const rows = renderLeagueRows(leagues, c.teamLeagueSlug, c.team);
    const rowsHTML = rows.join("");

    if (rows.length === 0) {
      ticker.innerHTML = `<div class="fb-center"><div class="fb-msg">No other ${esc(leagueName)}<br>matches today</div></div>`;
      S.leagueRowsHTML = "";
      S.pendingLeagueRows = null;
      return;
    }

    const existingTrack = ticker.querySelector(".fb-scroll-track");
    if (!existingTrack) {
      ticker.innerHTML = scrollTrackHTML(rowsHTML);
      S.leagueRowsHTML = rowsHTML;
      S.pendingLeagueRows = null;
      const track = ticker.querySelector(".fb-scroll-track");
      attachLoopSwap(track, () => S.pendingLeagueRows, () => {
        S.leagueRowsHTML = S.pendingLeagueRows;
        S.pendingLeagueRows = null;
      });
      sizeScrollTracks();
    } else if (rowsHTML !== S.leagueRowsHTML) {
      S.pendingLeagueRows = rowsHTML; // applied at the next loop boundary
    }
  }

  // Every "other" league joined into ONE continuous marquee, with an
  // inline divider before each league's rows. Reuses the same seam trick
  // as the left ticker: content is duplicated and scrolled to -50%, so
  // the wrap is invisible and there's no per-league swap to jump. Fresh
  // data is applied only at the loop seam (via attachLoopSwap), so a
  // score change never yanks the scroll back to the top.
  function buildCycleRowsHTML(leagues, c) {
    const others = otherLeaguesList(leagues, c.teamLeagueSlug);
    if (others.length === 0) return "";
    return others.map(l => {
      const rows = sortForCycle(l.matches)
        .map(m => buildTickRow(m, { highlight: false })).join("");
      return `<div class="fb-cycle-div">${esc(l.name)}</div>${rows}`;
    }).join("");
  }

  function wrapCycleScroll(body, rowsHTML) {
    body.innerHTML = scrollTrackHTML(rowsHTML);
    const track = body.querySelector(".fb-scroll-track");
    attachLoopSwap(track, () => S.pendingCycleRows, () => {
      S.cycleRowsHTML = S.pendingCycleRows;
      S.pendingCycleRows = null;
    });
    sizeScrollTracks();
  }

  // Renders the combined rows; scrolls only if they overflow the card,
  // otherwise sits static (a short list shouldn't crawl). Safe to call on
  // every data refresh — while scrolling it defers to the seam.
  function updateCycleColumn(leagues, c) {
    const col = document.getElementById("fb-cycle-col");
    if (!col) return;
    const rowsHTML = buildCycleRowsHTML(leagues, c);

    if (!rowsHTML) {
      col.innerHTML = `<div class="fb-center"><div class="fb-msg">No other matches<br>scheduled today</div></div>`;
      S.cycleRowsHTML = ""; S.pendingCycleRows = null;
      return;
    }

    let body = document.getElementById("fb-cycle-body");
    if (!body) {
      col.innerHTML =
        `<div class="fb-cycle-league">Other Leagues</div>
         <div class="fb-cycle-body" id="fb-cycle-body"></div>`;
      body = document.getElementById("fb-cycle-body");
    }

    const scrolling = !!body.querySelector(".fb-scroll-track");

    if (scrolling) {
      // motion in progress — hand the new rows to the seam swapper
      if (rowsHTML !== S.cycleRowsHTML) S.pendingCycleRows = rowsHTML;
      return;
    }

    if (rowsHTML === S.cycleRowsHTML && body.firstElementChild) return;

    // (re)render static, then upgrade to a scroll only if it overflows
    body.innerHTML = `<div class="fb-tick-rows" id="fb-cycle-rows">${rowsHTML}</div>`;
    S.cycleRowsHTML = rowsHTML; S.pendingCycleRows = null;
    const rowsEl = document.getElementById("fb-cycle-rows");
    if (rowsEl.scrollHeight > body.clientHeight + 1) {
      wrapCycleScroll(body, rowsHTML);
    }
  }

  function render() {
    const c = cfg();
    if (!S.data || !S.data.leagues) {
      setHTML(`<div class="fb-center"><div class="fb-msg">Loading scores…</div></div>`);
      return;
    }
    const leagues = S.data.leagues;

    if (!document.getElementById("fb-feature-card-wrap")) {
      buildSkeleton();
    }

    const match      = findTeamMatch(leagues, c.teamLeagueSlug, c.team);
    const leagueName = (leagues[c.teamLeagueSlug] || {}).name || c.teamLeagueName || "";
    const wrap = document.getElementById("fb-feature-card-wrap");
    if (wrap) wrap.innerHTML = renderFeature(match, leagueName, c.team);

    updateLeagueTicker(leagues, c);
    updateCycleColumn(leagues, c);
  }

  function sizeScrollTracks() {
    const view = fbView();
    if (!view) return;
    view.querySelectorAll(".fb-scroll-track").forEach(track => {
      // divided by 2 because the track duplicates its content for the seam
      const count = track.querySelectorAll(".fb-tick-row, .fb-cycle-div").length / 2;
      const duration = Math.max(15, count * 3);
      track.style.animationDuration = duration + "s";
    });
  }

  async function poll() {
    try {
      S.data = await fetchScores();
      render();
    } catch (e) {
      setHTML(`
        <div class="fb-center">
          <div class="fb-msg">Can't reach the football proxy.<br>
          Check the football-proxy service is running.</div>
        </div>`);
    }
  }

  function startPolling() {
    poll();
    if (S.pollTimer) clearInterval(S.pollTimer);
    S.pollTimer = setInterval(poll, 15000);
  }

  // Pause polling when another tab is on screen, so the addon doesn't
  // keep hammering the proxy (or ticking the demo clock) while hidden.
  // Resumed by kiosk:tabshown when the Score tab is shown again. The
  // loop itself is CSS-driven, so it simply carries on where it left off.
  function stopPolling() {
    if (S.pollTimer) { clearInterval(S.pollTimer); S.pollTimer = null; }
  }

  // ── tab integration via the shared KioskTabs framework ───────────
  // Register a "Score" tab + view through KioskTabs (the same way the
  // spectrum / bus / tape addons do). KioskTabs owns the strip and all
  // tab switching, so the view MUST be registered with it — otherwise
  // its delegated click handler can't find the view and blanks the
  // panel. Then we react to kiosk:tabshown to poll only while visible.
  function setupFootballTab() {
    const view = window.KioskTabs.register("football", "Score", "fa-fb-view");
    if (!view) return;

    // Fill the panel the same way the other addons place their views.
    view.style.position = "absolute";
    view.style.setProperty("top",    "6px",  "important");
    view.style.setProperty("left",   "42px", "important");
    view.style.setProperty("right",  "6px",  "important");
    view.style.setProperty("bottom", "6px",  "important");
    view.style.setProperty("width",  "auto", "important");
    view.style.setProperty("height", "auto", "important");
    view.style.boxSizing = "border-box";

    injectStyles();

    document.addEventListener("kiosk:tabshown", (e) => {
      if (e.detail && e.detail.view === "football") {
        startPolling();
      } else {
        stopPolling();
      }
    });
  }

  function injectStyles() {
    if (document.getElementById("fa-fb-addon-style")) return;
    const s = document.createElement("style");
    s.id = "fa-fb-addon-style";
    s.textContent = `
      /* NB: the #fa-tabs-vertical strip and .fa-tab-vertical/.fa-view
         rules are owned by KioskTabs — we only style our own view. */
      #fa-fb-view {
        position: absolute;
        top: 6px; left: 42px; right: 6px; bottom: 6px;
        height: auto;
        flex-direction: row;
        gap: 10px;
        overflow: hidden;
        box-sizing: border-box;
        color: #fff;
        font-family: inherit;
      }
      #fa-fb-view * { min-width: 0; }

      .fb-center { display: flex; align-items: center; justify-content: center; flex: 1; }
      .fb-msg { font-size: 14px; color: rgba(255,255,255,0.75); text-align: center; line-height: 1.5; }

      .fb-feature-col { flex: 0 0 42%; display: flex; flex-direction: column; gap: 8px; }
      .fb-feature-card {
        flex: 0 0 auto;
        background: rgba(255,255,255,0.07);
        border-radius: 10px;
        padding: 8px 10px;
        display: flex; flex-direction: column; gap: 5px;
      }
      .fb-feature-league {
        font-size: 9px; letter-spacing: 2px; text-transform: uppercase;
        color: rgba(255,255,255,0.6);
      }
      .fb-feature-row { display: flex; align-items: center; justify-content: space-between; gap: 8px; }
      .fb-feature-team {
        font-size: 14px; font-weight: 700; color: #fff;
        overflow: hidden; text-overflow: ellipsis; white-space: nowrap;
      }
      .fb-feature-score {
        font-size: 16px; font-weight: 800; color: #fff;
        background: #266ade; border-radius: 5px;
        padding: 1px 9px; min-width: 14px; text-align: center;
        flex-shrink: 0;
      }
      .fb-feature-status {
        margin-top: 2px; font-size: 11px; color: rgba(255,255,255,0.75);
        display: flex; align-items: center; gap: 5px;
      }
      .fb-feature-empty { justify-content: center; align-items: center; text-align: center; padding: 10px; }
      .fb-feature-empty-msg { font-size: 12px; color: rgba(255,255,255,0.7); line-height: 1.5; }

      .fb-live-dot {
        width: 6px; height: 6px; border-radius: 50%;
        background: #ff4d4f; display: inline-block;
        animation: fb-blink 1.2s ease-in-out infinite;
      }
      #fa-fb-view .fb-tick-status .fb-live-dot { width: 5px; height: 5px; }
      @keyframes fb-blink { 0%, 100% { opacity: 1 } 50% { opacity: .3 } }

      .fb-league-ticker {
        flex: 1; overflow: hidden; position: relative;
        background: rgba(255,255,255,0.04);
        border-radius: 10px;
      }

      .fb-cycle-col {
        flex: 1; display: flex; flex-direction: column;
        background: rgba(255,255,255,0.04);
        border-radius: 10px;
        overflow: hidden;
      }
      .fb-cycle-league {
        flex: 0 0 auto;
        font-size: 10px; letter-spacing: 2px; text-transform: uppercase;
        color: rgba(255,255,255,0.6);
        padding: 8px 10px 4px;
      }
      .fb-cycle-body { flex: 1; overflow: hidden; position: relative; }

      /* inline league heading within the continuous loop */
      .fb-cycle-div {
        font-size: 11px; letter-spacing: 2px; text-transform: uppercase;
        color: #4ad8fc;
        padding: 11px 10px 6px;
        border-bottom: 1px solid rgba(255,255,255,0.06);
        background: rgba(74,216,252,0.05);
      }

      .fb-scroll-track {
        position: absolute; top: 0; left: 0; right: 0;
        display: flex; flex-direction: column;
        animation-name: fb-ticker-scroll;
        animation-timing-function: linear;
        animation-iteration-count: infinite;
      }
      @keyframes fb-ticker-scroll {
        from { transform: translateY(0); }
        to   { transform: translateY(-50%); }
      }
      .fb-tick-rows { display: flex; flex-direction: column; }
      .fb-tick-row {
        display: flex; align-items: center; gap: 8px;
        font-size: 14px; padding: 8px 9px;
        border-bottom: 1px solid rgba(255,255,255,0.06);
        white-space: nowrap;
      }
      .fb-tick-row--mine {
        background: rgba(38,106,222,0.22);
        border-radius: 6px;
        font-weight: 700;
      }
      .fb-tick-team {
        flex: 1; overflow: hidden; text-overflow: ellipsis;
        color: rgba(255,255,255,0.85);
      }
      .fb-tick-home { text-align: right; }
      .fb-tick-away { text-align: left; }
      .fb-tick-row--mine .fb-tick-team { color: #fff; }
      #fa-fb-view .fb-tick-mid {
        flex-shrink: 0; min-width: 40px;
        display: flex; flex-direction: column; align-items: center;
        line-height: 1.15;
      }
      #fa-fb-view .fb-tick-score {
        font-weight: 700; color: #fff; text-align: center;
      }
      #fa-fb-view .fb-tick-status {
        font-size: 11px; color: rgba(255,255,255,0.55);
        display: flex; align-items: center; gap: 3px; margin-top: 1px;
      }
    `;
    document.head.appendChild(s);
  }

  // ── mount ─────────────────────────────────────────────────────────
  // Wait for BOTH the weather panel and the KioskTabs framework to exist
  // (either may be created after this script runs), then register our
  // tab. This mirrors the spectrum / bus / tape addons exactly, so all
  // tab switching is owned by the one shared framework — no collisions.
  var mounted = false;
  var waitTimer = setInterval(function () {
    if (!window.FB_ADDON || !window.FB_ADDON.enabled) { clearInterval(waitTimer); return; }
    if (!document.getElementById("weather")) return;   // panel not in the DOM yet
    if (!window.KioskTabs)                     return;   // framework not defined yet
    clearInterval(waitTimer);
    if (mounted) return;
    mounted = true;
    console.info("[football-addon] registering Score tab via KioskTabs");
    setupFootballTab();
  }, 400);

  // Safety net: if after ~16s KioskTabs still isn't present, say why.
  setTimeout(function () {
    if (!mounted && window.FB_ADDON && window.FB_ADDON.enabled) {
      console.warn(
        "[football-addon] KioskTabs framework or #weather panel not found. " +
        "The Score tab needs addons/kiosk-tabs.js loaded by the kiosk page; " +
        "re-run football-helper.sh from the PiSondra folder to add it."
      );
    }
  }, 16000);

})();

JSEOF

echo "✅ Created $ADDON_DIR/football-addon.js"

ensure_kiosk_tabs

###############################################
# INJECT INTO kiosk-wrapper.html
###############################################
if grep -q 'football-addon.js' "$KIOSK_HTML"; then
  echo "ℹ️  football-addon.js already in kiosk-wrapper.html — config updated, no re-injection needed."
else
  sed -i '0,/<\/body>/s|</body>|  <script src="addons/football-config.js"></script>\n  <script src="addons/football-addon.js"></script>\n</body>|' "$KIOSK_HTML"
  echo "✅ Injected football-config.js and football-addon.js into kiosk-wrapper.html"
fi

###############################################
# DONE
###############################################
echo ""
echo "🎉 Done! Here is what was installed:"
echo ""
echo "   Config  : ~/addons/football-config.js"
echo "   Tab JS  : ~/addons/football-addon.js"
echo "   Proxy   : ~/addons/football-proxy.py (running as football-proxy.service)"
echo "   Port    : ${FB_PROXY_PORT}  (localhost only)"
echo ""
echo "   Team    : $TEAM_CANON"
echo "   League  : $TEAM_LEAGUE_NAME"
echo ""
echo "   On the kiosk a 'Score' tab will appear alongside your other tabs."
echo "   Refresh the kiosk page to pick up the new tab."
echo ""
if [ "$DEMO_MODE" = "true" ]; then
  echo "   Demo mode is ON — you'll see made-up scores so you can check the"
  echo "   look and the live behaviour. Once real fixtures are back, turn it"
  echo "   off by editing ~/addons/football-config.js and setting"
  echo "   demoMode to false, then refresh the kiosk page."
  echo ""
fi
