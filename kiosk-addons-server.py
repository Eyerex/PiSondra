#!/usr/bin/env python3
"""kiosk-addons-server — runs the addon installers for Settings ▸ Addons.

Listens on 127.0.0.1 only. Every request must carry the kiosk's secret
token (X-Kiosk-Token), which only the kiosk page can read, so web pages
open in the browser can't use it. It only runs helper scripts named in
addons.list, from this folder (/opt/kiosk, owned by root).

  GET  /addons/list                      addons + installed flags + current job
  GET  /addons/options?kind=...          lists for the popup's pickers:
         football-teams&league=1..4
         bus-directions&route=119
         bus-stops&route=119&direction=inbound|outbound
         lms-players
         current&id=bus|football       the choices an installed addon has now
  POST /addons/install {id, answers}     start installing (one at a time)
  POST /addons/uninstall {id}            start removing it (uninstall-addon.sh)
  GET  /addons/job                       progress: state + latest output lines

Standard library only.
"""
import hmac, json, os, re, subprocess, threading, time, urllib.parse, urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

HERE = os.path.dirname(os.path.abspath(__file__))
HOME = os.path.expanduser("~")
ADDON_DIR = os.path.join(HOME, "addons")
LOG_DIR = os.path.join(ADDON_DIR, "logs")
REGISTRY = os.path.join(HERE, "addons.list")
TOKEN_FILE = os.path.join(ADDON_DIR, ".addons-token")
PORT = int(os.environ.get("KIOSK_ADDONS_PORT", "8767"))
TAB_LIMIT = 5

LEAGUES = {"1": ("eng.1", "Premier League"), "2": ("eng.2", "Championship"),
           "3": ("eng.3", "League One"), "4": ("eng.4", "League Two")}
ROUTE_RE = re.compile(r"^[A-Za-z0-9]{1,6}$")
STOP_ID_RE = re.compile(r"^[A-Za-z0-9]{1,20}$")
ANSI_RE = re.compile(r"\x1b\[[0-9;?]*[A-Za-z]")
UA = {"User-Agent": "kiosk-addons/1.0", "Accept": "application/json"}


# ── helpers ────────────────────────────────────────────────────────────────

def read_conf(path):
    """KEY="value" / KEY=value lines (also reads %q-quoted values simply)."""
    out = {}
    try:
        with open(path, encoding="utf-8") as f:
            for ln in f:
                m = re.match(r'^\s*(\w+)=(.*)$', ln.rstrip("\n"))
                if m:
                    v = m.group(2).strip()
                    if len(v) >= 2 and v[0] == v[-1] == '"':
                        v = v[1:-1]
                    out[m.group(1)] = v.replace("\\", "")
    except OSError:
        pass
    return out


def load_registry():
    addons = []
    with open(REGISTRY, encoding="utf-8") as f:
        for ln in f:
            ln = ln.strip()
            if not ln or ln.startswith("#"):
                continue
            p = ln.split("|")
            if len(p) < 8:
                continue
            addons.append({"id": p[0], "script": p[1], "label": p[2],
                           "needsLms": p[3] == "yes", "marker": p[4],
                           "addsTab": p[5] == "yes", "reboot": p[6] == "yes",
                           "desc": p[7]})
    return addons


def http_json(url, data=None, timeout=10):
    """GET (or POST JSON) and decode. Kept separate so tests can replace it."""
    body = json.dumps(data).encode() if data is not None else None
    headers = dict(UA)
    if body is not None:
        headers["Content-Type"] = "application/json"
    req = urllib.request.Request(url, data=body, headers=headers)
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return json.load(r)


def lms_settings():
    c = read_conf(os.path.join(ADDON_DIR, "tape-lms.conf"))
    return c.get("LMS_HOST", ""), c.get("LMS_PORT", "")


def clean(s, limit=80):
    """One line, no field separators or quotes — safe to hand to a helper."""
    s = str(s or "").replace('"', "'")
    s = re.sub(r"[\r\n|`$\\]", " ", s).strip()
    return s[:limit]


# ── pickers ────────────────────────────────────────────────────────────────

def football_teams(league):
    if league not in LEAGUES:
        raise ValueError("Unknown league")
    slug = LEAGUES[league][0]
    data = http_json(f"https://site.api.espn.com/apis/site/v2/sports/soccer/{slug}/teams?limit=50")
    teams = data.get("sports", [{}])[0].get("leagues", [{}])[0].get("teams", [])
    return sorted({t.get("team", {}).get("displayName", "") for t in teams} - {""})


def bus_directions(route):
    if not ROUTE_RE.match(route):
        raise ValueError("That doesn't look like a route number")
    data = http_json(f"https://api.tfl.gov.uk/Line/{urllib.parse.quote(route)}/Route")
    seen, out = set(), []
    for s in data.get("routeSections", []) if isinstance(data, dict) else []:
        d = s.get("direction")
        if d in ("inbound", "outbound") and d not in seen:
            seen.add(d)
            out.append({"direction": d, "from": s.get("originationName", ""),
                        "to": s.get("destinationName", "")})
    if not out:
        raise ValueError(f"No route {route} found on TfL")
    return sorted(out, key=lambda x: x["direction"])


def bus_stops(route, direction):
    if not ROUTE_RE.match(route) or direction not in ("inbound", "outbound"):
        raise ValueError("Bad route or direction")
    data = http_json(f"https://api.tfl.gov.uk/Line/{urllib.parse.quote(route)}/Route/Sequence/{direction}")
    seen, out = set(), []
    for seq in data.get("stopPointSequences", []):
        for sp in seq.get("stopPoint", []):
            sid = sp.get("id", "")
            if sid and sid not in seen and STOP_ID_RE.match(sid):
                seen.add(sid)
                out.append({"id": sid, "name": sp.get("name", sid)})
    if not out:
        raise ValueError("TfL returned no stops for that direction")
    return out


def lms_players():
    host, port = lms_settings()
    if not host:
        raise ValueError("No music server saved yet")
    res = http_json(f"http://{host}:{port}/jsonrpc.js",
                    {"id": 1, "method": "slim.request", "params": ["-", ["players", "0", "50"]]}, 6)
    names = [p.get("name", "") for p in (res.get("result") or {}).get("players_loop", [])]
    saved = read_conf(os.path.join(ADDON_DIR, "kiosk.conf")).get("SAVED_PLAYER_NAME", "")
    try:                                           # if Spectrum is installed, its current player
        with open(os.path.join(ADDON_DIR, "spectrum-config.js"), encoding="utf-8") as f:
            m = re.search(r'mainPlayerName:\s*"((?:[^"\\]|\\.)*)"', f.read())
            if m:
                saved = m.group(1).replace('\\"', '"')
    except OSError:
        pass
    return {"players": [n for n in names if n], "saved": saved}


JS_STR = r'"((?:[^"\\]|\\.)*)"'


def js_unescape(s):
    return s.replace('\\"', '"').replace("\\\\", "\\")


def current_choices(addon_id):
    """What an installed addon is set to now, so Reinstall can start from it."""
    if addon_id == "football":
        c = read_conf(os.path.join(ADDON_DIR, "football.conf"))
        slug = c.get("FB_LEAGUE_SLUG", "")
        league = next((k for k, v in LEAGUES.items() if v[0] == slug), "")
        demo = False
        try:
            with open(os.path.join(ADDON_DIR, "football-config.js"), encoding="utf-8") as f:
                demo = bool(re.search(r"demoMode:\s*true", f.read()))
        except OSError:
            pass
        if not (league and c.get("FB_TEAM")):
            return {}
        return {"league": league, "leagueName": LEAGUES[league][1], "team": c["FB_TEAM"], "demo": demo}
    if addon_id == "bus":
        try:
            with open(os.path.join(ADDON_DIR, "bus-config.js"), encoding="utf-8") as f:
                txt = f.read()
        except OSError:
            return {}
        pat = re.compile(r"id:\s*" + JS_STR + r"\s*,\s*route:\s*" + JS_STR +
                         r"\s*,\s*label:\s*" + JS_STR + r"\s*,\s*dirLabel:\s*" + JS_STR)
        stops = [{"id": js_unescape(m.group(1)), "route": js_unescape(m.group(2)),
                  "label": js_unescape(m.group(3)), "dirLabel": js_unescape(m.group(4)), "direction": ""}
                 for m in pat.finditer(txt)]
        r = re.search(r"refreshSeconds:\s*(\d+)", txt)
        refresh = int(r.group(1)) if r else 60
        return {"stops": stops[:3], "refresh": refresh if refresh in (30, 60, 120) else 60}
    if addon_id == "screensaver":
        try:
            with open(os.path.join(ADDON_DIR, "screensaver-config.js"), encoding="utf-8") as f:
                txt = f.read()
        except OSError:
            return {}
        w = re.search(r"waitMinutes:\s*(\d+)", txt)
        n = re.search(r"night:\s*(true|false)", txt)
        return {"wait": int(w.group(1)) if w else 5, "night": (n.group(1) == "true") if n else True}
    return {}


# ── install jobs ───────────────────────────────────────────────────────────

JOB = {"id": None, "label": "", "action": "install", "state": "idle", "lines": [],
       "exit": None, "reboot": False, "started": 0, "log": ""}
JOB_LOCK = threading.Lock()


def answers_to_env(addon_id, a):
    """Turn the popup's answers into the variables each helper looks for."""
    env = {}
    if addon_id == "football":
        league = str(a.get("league", ""))
        if league not in LEAGUES:
            raise ValueError("Pick a league")
        team = clean(a.get("team", ""))
        if not team:
            raise ValueError("Pick a team")
        env.update(FB_LEAGUE_NUM=league, FB_TEAM=team, FB_DEMO="y" if a.get("demo") else "n")
    elif addon_id == "bus":
        stops = a.get("stops") or []
        if not 1 <= len(stops) <= 3:
            raise ValueError("Choose one to three stops")
        lines = []
        for s in stops:
            sid, route = str(s.get("id", "")), str(s.get("route", ""))
            direction = str(s.get("direction", ""))
            if not STOP_ID_RE.match(sid) or not ROUTE_RE.match(route) or direction not in ("inbound", "outbound", ""):
                raise ValueError("Bad stop details")
            lines.append("|".join([sid, route, clean(s.get("label")), clean(s.get("dirLabel")), direction]))
        refresh = int(a.get("refresh", 60))
        if refresh not in (30, 60, 120):
            refresh = 60
        env.update(BUS_STOPS="\n".join(lines), BUS_REFRESH=str(refresh))
    elif addon_id == "spectrum":
        player = clean(a.get("player", ""), 60)
        if not player:
            raise ValueError("Pick the player that plays your music")
        env["SPECTRUM_PLAYER"] = player
    elif addon_id == "screensaver":
        wait = int(a.get("wait", 5))
        if wait not in (2, 5, 10, 15, 30):
            wait = 5
        env.update(SS_WAIT_MIN=str(wait), SS_NIGHT="y" if a.get("night", True) else "n")
    return env


def run_job(addon, extra_env, cmd, log_path):
    os.makedirs(LOG_DIR, exist_ok=True)
    env = dict(os.environ)
    env.update(extra_env)
    env.update(KIOSK_MENU="1", KIOSK_NONINTERACTIVE="1", DEBIAN_FRONTEND="noninteractive",
               TERM="dumb", HOME=HOME, PYTHONUNBUFFERED="1")
    env.setdefault("USER", os.environ.get("LOGNAME", "pi"))
    code = 1
    try:
        with open(log_path, "w", encoding="utf-8") as log:
            p = subprocess.Popen(cmd, cwd=HOME, env=env,
                                 stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                                 stderr=subprocess.STDOUT, text=True, errors="replace", bufsize=1)
            for raw in p.stdout:
                line = ANSI_RE.sub("", raw.rstrip("\n")).split("\r")[-1]
                log.write(line + "\n")
                log.flush()
                with JOB_LOCK:
                    JOB["lines"].append(line)
                    del JOB["lines"][:-300]
            code = p.wait()
    except Exception as e:                      # couldn't even start it
        with JOB_LOCK:
            JOB["lines"].append(f"Couldn't run {cmd[1]}: {e}")
    with JOB_LOCK:
        JOB["exit"] = code
        JOB["state"] = "ok" if code == 0 else "failed"


def start_job(addon_id, answers, action="install"):
    reg = {a["id"]: a for a in load_registry()}
    addon = reg.get(addon_id)
    if not addon:
        raise ValueError("Unknown addon")
    if action == "install":
        script, args = addon["script"], []
        if addon["needsLms"] and not lms_settings()[0]:
            raise ValueError("No music server saved — re-run install-kiosk.sh first")
        env = answers_to_env(addon_id, answers or {})
    else:
        script, args, env = "uninstall-addon.sh", [addon_id], {}
    if not os.path.isfile(os.path.join(HERE, script)):
        raise ValueError(f"{script} is missing from {HERE} — re-run install-kiosk.sh")
    log_path = os.path.join(LOG_DIR, f"{addon_id}-{action}.log")
    with JOB_LOCK:
        if JOB["state"] == "running":
            raise RuntimeError(f"{JOB['label']} is still busy — try again when it's finished")
        JOB.update(id=addon_id, label=addon["label"], action=action, state="running", lines=[],
                   exit=None, reboot=addon["reboot"] and action == "install",
                   started=time.time(), log=log_path)
    cmd = ["bash", os.path.join(HERE, script)] + args
    threading.Thread(target=run_job, args=(addon, env, cmd, log_path), daemon=True).start()


def job_snapshot(tail=200):
    with JOB_LOCK:
        j = dict(JOB)
        j["lines"] = JOB["lines"][-tail:]
    return j


def list_addons():
    addons = load_registry()
    for a in addons:
        a["installed"] = os.path.isfile(os.path.join(ADDON_DIR, a["marker"]))
        del a["script"], a["marker"]
    try:
        sudo_ok = subprocess.run(["sudo", "-n", "true"], capture_output=True, timeout=5).returncode == 0
    except Exception:
        sudo_ok = False
    host, port = lms_settings()
    return {"addons": addons, "job": job_snapshot(40), "sudo": sudo_ok,
            "lms": f"{host}:{port}" if host else "",
            "tabs": sum(1 for a in addons if a["installed"] and a["addsTab"]),
            "tabLimit": TAB_LIMIT}


# ── HTTP ───────────────────────────────────────────────────────────────────

def load_token():
    try:
        with open(TOKEN_FILE, encoding="utf-8") as f:
            return f.read().strip()
    except OSError:
        return ""


class Handler(BaseHTTPRequestHandler):
    def _cors(self):
        self.send_header("Access-Control-Allow-Origin", "*")
        self.send_header("Access-Control-Allow-Methods", "GET, POST, OPTIONS")
        self.send_header("Access-Control-Allow-Headers", "Content-Type, X-Kiosk-Token")
        self.send_header("Access-Control-Allow-Private-Network", "true")

    def _send(self, code, obj):
        body = json.dumps(obj).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self._cors()
        self.end_headers()
        self.wfile.write(body)

    def _allowed(self):
        origin = self.headers.get("Origin")
        if origin not in (None, "null"):          # only the file:// kiosk page
            return False
        token = load_token()
        return bool(token) and hmac.compare_digest(self.headers.get("X-Kiosk-Token", ""), token)

    def do_OPTIONS(self):
        self.send_response(204)
        self._cors()
        self.end_headers()

    def do_GET(self):
        if not self._allowed():
            return self._send(403, {"ok": False, "msg": "Not allowed"})
        u = urllib.parse.urlparse(self.path)
        q = {k: v[0] for k, v in urllib.parse.parse_qs(u.query).items()}
        try:
            if u.path == "/addons/list":
                return self._send(200, {"ok": True, **list_addons()})
            if u.path == "/addons/job":
                return self._send(200, {"ok": True, "job": job_snapshot()})
            if u.path == "/addons/options":
                kind = q.get("kind", "")
                if kind == "football-teams":
                    return self._send(200, {"ok": True, "teams": football_teams(q.get("league", ""))})
                if kind == "bus-directions":
                    return self._send(200, {"ok": True, "directions": bus_directions(q.get("route", "").upper())})
                if kind == "bus-stops":
                    return self._send(200, {"ok": True, "stops": bus_stops(q.get("route", "").upper(), q.get("direction", ""))})
                if kind == "lms-players":
                    return self._send(200, {"ok": True, **lms_players()})
                if kind == "current":
                    return self._send(200, {"ok": True, "current": current_choices(q.get("id", ""))})
                return self._send(400, {"ok": False, "msg": "Unknown list"})
        except ValueError as e:
            return self._send(200, {"ok": False, "msg": str(e)})
        except Exception as e:
            return self._send(200, {"ok": False, "msg": f"Couldn't fetch that list ({e.__class__.__name__}) — is the internet up?"})
        self._send(404, {"ok": False, "msg": "Not found"})

    def do_POST(self):
        if not self._allowed():
            return self._send(403, {"ok": False, "msg": "Not allowed"})
        actions = {"/addons/install": "install", "/addons/uninstall": "uninstall"}
        if self.path not in actions:
            return self._send(404, {"ok": False, "msg": "Not found"})
        try:
            n = min(int(self.headers.get("Content-Length", 0)), 20000)
            data = json.loads(self.rfile.read(n) or b"{}")
            start_job(str(data.get("id", "")), data.get("answers") or {}, actions[self.path])
            return self._send(200, {"ok": True})
        except (ValueError, RuntimeError) as e:
            return self._send(200, {"ok": False, "msg": str(e)})

    def log_message(self, *a):
        pass


def main():
    ThreadingHTTPServer(("127.0.0.1", PORT), Handler).serve_forever()


if __name__ == "__main__":
    main()
