#!/bin/bash
set -euo pipefail

###############################################
# BLUETOOTH SPEAKER HELPER  (PIPEWIRE + KIOSK POPUP)
#
# Adds a "Bluetooth" item to the kiosk Settings menu which opens a
# connection popup: Scan, Connect, Disconnect, Forget. Pairing happens
# from the kiosk screen — no SSH needed.
#
# How it works:
#   Squeezelite is repointed from a fixed ALSA device to the PipeWire
#   default sink ("-o default" via pipewire-alsa). WirePlumber routes
#   "default" to the Bluetooth speaker while it is connected and falls
#   back to the wired card when it isn't — the audio follows the speaker.
#   A local control server (127.0.0.1:8766) drives bluetoothctl for the
#   popup, and a watchdog service re-connects the chosen speaker when it
#   is powered off and on again.
#
# Plays nicely with the Spectrum addon:
#   /etc/squeezelite.conf keeps its name and SQUEEZELITE_OPTS variable,
#   and the systemd unit keeps the name "squeezelite", so Spectrum's
#   "-v" append + restart keeps working, in either install order. The
#   shm visualiser taps squeezelite BEFORE the output stage, so the
#   meters are unaffected by where the sound physically goes.
#
# NOTE: one Bluetooth speaker per kiosk (per-room zones). Two BT
# speakers in earshot on a synced stream will audibly flam — Bluetooth
# buffering delay differs per speaker and cannot be trimmed to match.
###############################################

ADDON_DIR="$HOME/addons"
KIOSK_HTML="$HOME/kiosk-wrapper.html"

# Shared helpers (package installs) from the PiSondra folder.
KIOSK_COMMON="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/kiosk-common.sh"
if [ ! -f "$KIOSK_COMMON" ]; then
  echo "❌ kiosk-common.sh not found next to this script — run it from the PiSondra folder."
  exit 1
fi
. "$KIOSK_COMMON"
CURRENT_USER="$USER"
USER_HOME="$HOME"
KIOSK_UID=$(id -u "$USER")
BT_PORT=8766

mkdir -p "$ADDON_DIR"

echo ""
echo "🔷 Bluetooth Speaker Helper — installer"
echo ""

###############################################
# PRE-FLIGHT — base install must exist
###############################################
if [ ! -f "$KIOSK_HTML" ]; then
  echo "❌ kiosk-wrapper.html not found at $KIOSK_HTML"
  echo "   Run the base kiosk installer first."
  exit 1
fi
if [ ! -f /etc/squeezelite.conf ]; then
  echo "❌ /etc/squeezelite.conf not found."
  echo "   Run the base kiosk installer first (it creates squeezelite)."
  exit 1
fi

###############################################
# DEPENDENCIES
#   pipewire + wireplumber + pipewire-alsa : squeezelite -> "default" sink
#   libspa-0.2-bluetooth                   : PipeWire's Bluetooth audio plugin
#   bluez                                  : bluetoothctl / bluetoothd
###############################################
echo "Installing audio + Bluetooth packages..."
kiosk_apt_install pipewire wireplumber pipewire-alsa libspa-0.2-bluetooth bluez python3

sudo systemctl enable --now bluetooth
command -v rfkill >/dev/null 2>&1 && sudo rfkill unblock bluetooth || true

# Let the kiosk user drive bluetoothctl over D-Bus without sudo.
sudo usermod -aG bluetooth "$CURRENT_USER" || true

# Start the user's PipeWire session at boot (not just at login), so the
# squeezelite service always has a session to connect to.
sudo loginctl enable-linger "$CURRENT_USER" || true

###############################################
# BLUETOOTH DIRECTION: SEND ONLY
#   By default PipeWire also advertises the a2dp_sink role, which lets
#   two-way devices (Echo Dots, phones) connect BACKWARDS and stream
#   into the kiosk (a bluez_input stream, and no speaker sink appears).
#   Restricting to a2dp_source makes the kiosk a sender only, so every
#   connection comes up as a bluez_output sink squeezelite can use.
###############################################
sudo mkdir -p /etc/wireplumber/wireplumber.conf.d
sudo tee /etc/wireplumber/wireplumber.conf.d/80-kiosk-bt-roles.conf >/dev/null <<'EOF'
monitor.bluez.properties = {
  bluez5.roles = [ a2dp_source ]
}
EOF

###############################################
# BLUETOOTH BUFFER SIZE: SWALLOW RADIO JITTER
#   The default A2DP quantum (256/48000, ~5.3ms) is tight — a late
#   wakeup from Wi-Fi/BT radio contention overruns it before the next
#   chunk lands, which is heard as an occasional crackle. Raising the
#   quantum to 1024/48000 (~21ms) gives ~4x the slack and absorbs the
#   jitter. Matches any bluez_output.* sink, so no MAC is hardcoded.
#
#   node.force-quantum PINS the quantum: node.latency alone only REQUESTS
#   a size, and PipeWire runs the graph at the LOWEST latency any node
#   asks for (most-demanding node wins), so a request to go bigger is
#   ignored while something else holds the graph lower. The BT sink is
#   its own driver, so forcing it here hard-sets that graph to 1024
#   without touching the DAC path or Chromium — no global min-quantum.
#
#   Trade-off: ~16ms extra latency. Inaudible for music on headphones/
#   speakers, but noticeable as a/v lag if video is ever run through the
#   kiosk. To trim it, drop BOTH 1024 values to 512 (~11ms) and re-run.
#   Separate key from the roles file above (rules vs properties), so the
#   two drop-ins coexist without collision.
###############################################
sudo tee /etc/wireplumber/wireplumber.conf.d/81-kiosk-bt-quantum.conf >/dev/null <<'EOF'
monitor.bluez.rules = [
  {
    matches = [
      { node.name = "~bluez_output.*" }
    ]
    actions = {
      update-props = {
        node.latency = "1024/48000"
        node.force-quantum = 1024
      }
    }
  }
]
EOF

systemctl --user restart wireplumber pipewire 2>/dev/null || true
echo "✅ Kiosk restricted to Bluetooth audio sender role (a2dp_source only)"
echo "✅ Bluetooth output buffer raised to 1024/48000 (crackle mitigation)"

###############################################
# OUTPUT MODEL: DIRECT DAC AT REST, PIPEWIRE ONLY FOR BLUETOOTH
#
# The DAC is the resting output — squeezelite opens it directly via ALSA
# (-o plughw:...), bit-perfect, with PipeWire OUT of the path, so there
# are no suspend/reopen clicks when Bluetooth isn't in use. PipeWire is
# used ONLY while a Bluetooth speaker is connected.
#
# The "-o" device is NOT stored in squeezelite.conf. Instead it is chosen
# at every start by a pre-start hook, purely from whether ~/addons/
# bluetooth.conf exists (a speaker is selected) or not (rest on the DAC).
# That makes the choice a pure function of the selection: always correct
# after a reboot, crash, or interrupted switch, and connect/disconnect
# never have to edit the audio conf — they only touch bluetooth.conf.
#
# Spectrum's "-v" lives in SQUEEZELITE_OPTS and is untouched; the hook
# only ever injects "-o", so they never collide.
###############################################

# Record the real hardware DAC device. Prefer the "-o" already in the
# conf; if it's missing or was set to "default" by an earlier version of
# this addon, auto-detect the first real ALSA hardware sink instead of
# silently resting on PipeWire.
DAC_FILE="$USER_HOME/.squeezelite-wired-card"
OLD_DEV=$(grep -oE '\-o +[^ "]+' /etc/squeezelite.conf | head -1 | awk '{print $2}' || true)

detect_dac() {
  # First real hw CARD from aplay -L, as plughw:CARD=<id> (rate/format safe).
  local card
  card=$(aplay -L 2>/dev/null | grep -oE '^plughw:CARD=[^,]+' | head -1)
  [ -n "$card" ] && { echo "$card"; return; }
  card=$(aplay -L 2>/dev/null | grep -oE '^hw:CARD=[^,]+' | head -1)
  [ -n "$card" ] && { echo "plughw:${card#hw:}"; return; }
  echo ""   # nothing found
}

if [ -n "$OLD_DEV" ] && [ "$OLD_DEV" != "default" ]; then
  DAC_DEV="$OLD_DEV"                       # trust the pre-existing hw device
elif [ -f "$DAC_FILE" ] && [ "$(cat "$DAC_FILE")" != "default" ] && [ -n "$(cat "$DAC_FILE")" ]; then
  DAC_DEV="$(cat "$DAC_FILE")"             # a prior good record
else
  DAC_DEV="$(detect_dac)"                  # converted to default previously — re-detect
  if [ -z "$DAC_DEV" ]; then
    echo "  Couldn't auto-detect the USB DAC's ALSA device."
    aplay -L 2>/dev/null | grep -E '^(plug)?hw:CARD=' | sed 's/^/     /'
    if [ -n "${KIOSK_NONINTERACTIVE:-}" ]; then
      echo "  Install Bluetooth over SSH instead (bash ~/pisondra/install-addons.sh)"
      echo "  so you can type the device name in."
      exit 1
    fi
    read -rp "  Enter the DAC device (e.g. plughw:CARD=AUDIO,DEV=0): " DAC_DEV
  fi
fi

if [ -z "$DAC_DEV" ] || [ "$DAC_DEV" = "default" ]; then
  echo "❌ No valid hardware DAC device resolved — aborting so we don't rest on PipeWire."
  exit 1
fi
echo "$DAC_DEV" > "$DAC_FILE"
echo "✅ Resting output (direct, bit-perfect): $DAC_DEV"

# Strip any "-o <dev>" from the conf — the hook injects it at start time.
# -n, -m and Spectrum's -v are preserved. Also tidy any leftover double/
# leading space inside the quotes so OPTS stays clean.
sudo sed -i -E 's/ *-o +[^ "]+//g; s/OPTS="[[:space:]]+/OPTS="/; s/[[:space:]]{2,}/ /g' /etc/squeezelite.conf
echo "✅ Removed fixed -o from squeezelite.conf (output now chosen at start)."

# Seed the chosen audio output (first install only): the wired DAC.
OUT_CONF="$ADDON_DIR/audio-output.conf"
if [ ! -f "$OUT_CONF" ]; then
  printf 'OUTPUT_KIND="alsa"\nOUTPUT_DEV="%s"\n' "$DAC_DEV" > "$OUT_CONF"
  echo "✅ Chosen audio output set to the wired device: $DAC_DEV"
else
  echo "✅ Keeping the existing audio output choice."
fi

# Pre-start hook: emit the -o device from the CHOSEN OUTPUT.
#   kind=alsa -> that hardware device, opened directly (bit-perfect, no
#                PipeWire in the path, no suspend clicks)
#   kind=bt   -> "default", i.e. via PipeWire to the Bluetooth sink
# Note this is independent of whether any speaker happens to be linked:
# a speaker can stay connected while the DAC is the chosen output.
sudo tee /usr/local/bin/squeezelite-pick-output >/dev/null <<EOF
#!/bin/bash
OUT_CONF="$USER_HOME/addons/audio-output.conf"
DAC_DEV="\$(cat "$DAC_FILE" 2>/dev/null)"
OUTPUT_KIND=""; OUTPUT_DEV=""
[ -f "\$OUT_CONF" ] && . "\$OUT_CONF" 2>/dev/null
if [ "\$OUTPUT_KIND" = "bt" ]; then
  echo "default"
elif [ -n "\$OUTPUT_DEV" ]; then
  echo "\$OUTPUT_DEV"
else
  echo "\${DAC_DEV:-default}"
fi
EOF
sudo chmod +x /usr/local/bin/squeezelite-pick-output

# Wrapper start: compute -o fresh, then exec squeezelite with it prepended.
sudo tee /usr/local/bin/squeezelite-start >/dev/null <<EOF
#!/bin/bash
OUT="\$(/usr/local/bin/squeezelite-pick-output)"
exec /usr/bin/squeezelite -o "\$OUT" \$SQUEEZELITE_OPTS
EOF
sudo chmod +x /usr/local/bin/squeezelite-start

# Same unit NAME ("squeezelite") and same conf file, so other addons'
# "systemctl restart squeezelite" keeps working. Runs as the kiosk user so
# it can reach the session PipeWire when in Bluetooth mode.
sudo tee /etc/systemd/system/squeezelite.service >/dev/null <<EOF
[Unit]
Description=Squeezelite Player (direct DAC at rest, PipeWire for Bluetooth)
After=sound.target bluetooth.service

[Service]
Type=simple
User=$CURRENT_USER
EnvironmentFile=/etc/squeezelite.conf
Environment=XDG_RUNTIME_DIR=/run/user/$KIOSK_UID
ExecStartPre=/bin/sleep 5
ExecStart=/usr/local/bin/squeezelite-start
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF

sudo systemctl daemon-reload
sudo systemctl enable squeezelite
sudo systemctl restart squeezelite || true
echo "✅ squeezelite: direct DAC at rest, PipeWire only while Bluetooth is connected."

# bt-control runs as the kiosk user but must restart the SYSTEM squeezelite
# unit when switching outputs. Grant exactly that one command, nothing more.
sudo tee /etc/sudoers.d/kiosk-bt-squeezelite >/dev/null <<EOF
$CURRENT_USER ALL=(root) NOPASSWD: /bin/systemctl restart squeezelite, /usr/bin/systemctl restart squeezelite
EOF
sudo chmod 0440 /etc/sudoers.d/kiosk-bt-squeezelite
# Validate; drop the file rather than leave a broken sudoers fragment.
if ! sudo visudo -cf /etc/sudoers.d/kiosk-bt-squeezelite >/dev/null 2>&1; then
  sudo rm -f /etc/sudoers.d/kiosk-bt-squeezelite
  echo "⚠️  sudoers validation failed — output switching may need a manual rule."
else
  echo "✅ bt-control may restart squeezelite for output switches."
fi

###############################################
# BLUETOOTH CONTROL SERVER  (127.0.0.1:8766)
#   Drives bluetoothctl for the kiosk popup. CORS headers are sent
#   because the kiosk page loads from file:// and must READ responses
#   (the base server's reboot/shutdown never needed that).
###############################################
cat > "$ADDON_DIR/bt-control-server.py" <<'PY'
#!/usr/bin/env python3
"""Bluetooth control server for the kiosk popup.

Endpoints (localhost only):
  GET  /bt/status            adapter + device list (paired/connected flags)
  POST /bt/scan              start a ~12s discovery scan (async)
  POST /bt/connect    {mac}  pair (if needed) + trust + connect
  POST /bt/disconnect {mac}  disconnect and stop auto-reconnect
  POST /bt/forget     {mac}  unpair entirely

A successful connect records the speaker in ~/addons/bluetooth.conf,
which the watchdog reads to auto-reconnect after power cycles.
Disconnect/forget clears it, so a deliberate disconnect STAYS
disconnected (otherwise the watchdog would fight the user).
"""
import argparse, json, os, re, subprocess, threading, time
from http.server import ThreadingHTTPServer, BaseHTTPRequestHandler

ap = argparse.ArgumentParser()
ap.add_argument("--port", type=int, default=8766)
args = ap.parse_args()

CONF = os.path.expanduser("~/addons/bluetooth.conf")
OUT_CONF = os.path.expanduser("~/addons/audio-output.conf")
DAC_FILE = os.path.expanduser("~/.squeezelite-wired-card")
MAC_RE = re.compile(r"^([0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}$")
MACISH_NAME = re.compile(r"^([0-9A-Fa-f]{2}-){5}[0-9A-Fa-f]{2}$")

OP_LOCK = threading.Lock()          # one pair/connect operation at a time
SCAN_UNTIL = [0.0]                  # wall-clock time scanning ends


def btctl(cmd_args, timeout=8):
    """One-shot bluetoothctl command; returns combined output text."""
    try:
        r = subprocess.run(["bluetoothctl"] + cmd_args,
                           capture_output=True, text=True, timeout=timeout)
        return (r.stdout or "") + (r.stderr or "")
    except Exception as e:
        return "ERROR " + str(e)


class BtSession:
    """Interactive bluetoothctl session.

    Pairing needs a live agent to auto-accept just-works requests, and an
    agent only lives as long as its bluetoothctl client — so pair/connect
    run inside one persistent session rather than one-shot commands.
    """

    def __init__(self):
        self.p = subprocess.Popen(["bluetoothctl"], stdin=subprocess.PIPE,
                                  stdout=subprocess.PIPE,
                                  stderr=subprocess.STDOUT,
                                  text=True, bufsize=1)
        self.lines = []
        self.lock = threading.Lock()
        threading.Thread(target=self._reader, daemon=True).start()

    def _reader(self):
        try:
            for line in self.p.stdout:
                with self.lock:
                    self.lines.append(line)
        except Exception:
            pass

    def send(self, cmd):
        try:
            self.p.stdin.write(cmd + "\n")
            self.p.stdin.flush()
        except Exception:
            pass

    def wait_for(self, patterns, timeout):
        """Return the first new output line containing any pattern, or None."""
        end = time.time() + timeout
        seen = 0
        while time.time() < end:
            with self.lock:
                fresh = self.lines[seen:]
                seen = len(self.lines)
            for ln in fresh:
                for pat in patterns:
                    if pat in ln:
                        return ln
            time.sleep(0.2)
        return None

    def close(self):
        try:
            self.send("quit")
            self.p.wait(timeout=3)
        except Exception:
            try:
                self.p.kill()
            except Exception:
                pass


# ── config (the watchdog's target speaker) ──────────────────────────

def read_conf():
    out = {}
    try:
        with open(CONF) as f:
            for ln in f:
                m = re.match(r'^(\w+)="?([^"\n]*)"?', ln.strip())
                if m:
                    out[m.group(1)] = m.group(2)
    except Exception:
        pass
    return out


def write_conf(mac, name):
    with open(CONF, "w") as f:
        f.write('SPEAKER_MAC="%s"\nSPEAKER_NAME="%s"\n' % (mac, name))


def clear_conf():
    try:
        os.remove(CONF)
    except Exception:
        pass


# ── chosen audio output (separate from the Bluetooth link) ──────────
# kind "alsa" -> squeezelite opens that hardware device directly.
# kind "bt"   -> squeezelite plays to "default" (PipeWire -> speaker).

def read_output():
    out = {}
    try:
        with open(OUT_CONF) as f:
            for ln in f:
                m = re.match(r'^(\w+)="?([^"\n]*)"?', ln.strip())
                if m:
                    out[m.group(1)] = m.group(2)
    except Exception:
        pass
    return {"kind": out.get("OUTPUT_KIND", "alsa"),
            "dev": out.get("OUTPUT_DEV", "")}


def write_output(kind, dev):
    with open(OUT_CONF, "w") as f:
        f.write('OUTPUT_KIND="%s"\nOUTPUT_DEV="%s"\n' % (kind, dev))


def restart_squeezelite():
    """Re-runs the pre-start hook, so squeezelite reopens on the new output."""
    try:
        subprocess.run(["sudo", "systemctl", "restart", "squeezelite"],
                       timeout=30)
        return True
    except Exception:
        return False


def list_alsa_outputs():
    """Hardware outputs this Pi actually has: USB DAC, HDMI, headphones…"""
    try:
        raw = subprocess.run(["aplay", "-L"], capture_output=True,
                             text=True, timeout=6).stdout
    except Exception:
        return []
    outs, seen, lines = [], set(), raw.splitlines()
    for i, ln in enumerate(lines):
        if not ln.startswith("plughw:CARD="):
            continue
        dev = ln.strip()
        card = dev.split("CARD=")[1].split(",")[0]
        if card in seen:
            continue
        seen.add(card)
        desc = ""
        if i + 1 < len(lines) and lines[i + 1].startswith(" "):
            desc = lines[i + 1].strip().split(",")[0]
        name = desc or card
        # Tidy the noisier Pi names.
        name = name.replace("bcm2835 ", "").strip()
        if "vc4hdmi" in card.lower() or "hdmi" in name.lower():
            name = "HDMI" if name.lower().startswith("vc4") else name
        outs.append({"id": "alsa:" + dev, "name": name,
                     "kind": "alsa", "dev": dev})
    return outs


def do_set_output(out_id):
    """Switch where audio plays. Bit-perfect direct ALSA, or via Bluetooth."""
    cur = read_output()
    if out_id == "bt":
        conf = read_conf()
        if not conf.get("SPEAKER_MAC"):
            return False, "Connect a Bluetooth speaker first"
        write_output("bt", "")
    elif out_id.startswith("alsa:"):
        dev = out_id[len("alsa:"):]
        if not dev or '"' in dev or "\n" in dev:
            return False, "Bad output device"
        write_output("alsa", dev)
    else:
        return False, "Unknown output"
    if not restart_squeezelite():
        write_output(cur["kind"], cur["dev"])       # roll back on failure
        return False, "Couldn't switch output"
    return True, "Audio output switched"


# ── device inventory ────────────────────────────────────────────────

def paired_set():
    out = btctl(["devices", "Paired"])
    if "Invalid" in out or "Unknown" in out or "ERROR" in out:
        out = btctl(["paired-devices"])          # older bluez fallback
    return {m.group(1) for m in
            re.finditer(r"Device ((?:[0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2})", out)}


def known_devices():
    devs = {}
    for m in re.finditer(
            r"Device ((?:[0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}) (.+)",
            btctl(["devices"])):
        devs[m.group(1)] = m.group(2).strip()
    return devs


def status():
    powered = "Powered: yes" in btctl(["show"])
    paired = paired_set()
    devs = known_devices()
    conf = read_conf()
    speaker = conf.get("SPEAKER_MAC", "")
    items = []
    for mac, name in devs.items():
        is_paired = mac in paired
        if not is_paired and MACISH_NAME.match(name):
            continue                              # nameless noise from scans
        connected = False
        if is_paired:                             # info is slow; paired only
            connected = "Connected: yes" in btctl(["info", mac], timeout=4)
        items.append({"mac": mac, "name": name, "paired": is_paired,
                      "connected": connected, "auto": mac == speaker})
    items.sort(key=lambda d: (not d["auto"], not d["connected"],
                              not d["paired"], d["name"].lower()))

    # Where audio can go: this Pi's hardware outputs, plus the Bluetooth
    # speaker when one is linked. Selection is independent of link state.
    cur = read_output()
    outputs = list_alsa_outputs()
    bt_live = any(d["connected"] for d in items)
    if speaker or bt_live:
        bt_name = conf.get("SPEAKER_NAME", "") or next(
            (d["name"] for d in items if d["connected"]), "Bluetooth speaker")
        outputs.append({"id": "bt", "name": bt_name + " (Bluetooth)",
                        "kind": "bt", "dev": "", "ready": bt_live})
    sel = "bt" if cur["kind"] == "bt" else "alsa:" + cur["dev"]
    for o in outputs:
        o["selected"] = (o["id"] == sel)
        o.setdefault("ready", True)

    return {"powered": powered,
            "scanning": time.time() < SCAN_UNTIL[0],
            "devices": items[:15],
            "outputs": outputs,
            "selected_output": sel}


# ── operations ──────────────────────────────────────────────────────

def start_scan():
    if time.time() < SCAN_UNTIL[0]:
        return                                    # already scanning
    SCAN_UNTIL[0] = time.time() + 13
    def run():
        btctl(["power", "on"])
        btctl(["--timeout", "12", "scan", "on"], timeout=20)
    threading.Thread(target=run, daemon=True).start()


def set_default_sink(name):
    """Best-effort: make the speaker the WirePlumber default sink so it
    sticks across reconnects. WirePlumber usually routes there anyway."""
    for _ in range(6):
        try:
            out = subprocess.run(["wpctl", "status"], capture_output=True,
                                 text=True, timeout=5).stdout
        except Exception:
            return
        in_sinks = False
        for ln in out.splitlines():
            if "Sinks:" in ln:
                in_sinks = True
                continue
            if in_sinks and "Sources:" in ln:
                in_sinks = False
                break
            if in_sinks:
                m = re.search(r"(\d+)\.\s+(.*?)\s+\[", ln)
                if m and name.lower() in m.group(2).lower():
                    try:
                        subprocess.run(["wpctl", "set-default", m.group(1)],
                                       timeout=5)
                    except Exception:
                        pass
                    return
        time.sleep(1)


def do_connect(mac):
    if not OP_LOCK.acquire(blocking=False):
        return False, "Another Bluetooth operation is in progress"
    try:
        s = BtSession()
        try:
            s.send("agent NoInputNoOutput")
            s.send("default-agent")
            s.send("power on")
            time.sleep(0.5)
            if "Paired: yes" not in btctl(["info", mac], timeout=4):
                s.send("pair " + mac)
                hit = s.wait_for(["Pairing successful", "Failed to pair",
                                  "AlreadyExists", "not available"], 30)
                if hit is None or "Failed" in hit or "not available" in hit:
                    return False, ("Pairing failed — is the speaker in "
                                   "pairing mode and in range?")
            s.send("trust " + mac)
            s.wait_for(["trust succeeded", "Changing"], 5)
            s.send("connect " + mac)
            # Don't rely on catching the fleeting "Connection successful"
            # log line — for an already-trusted device it can fire before
            # the wait begins, or be worded differently, making us miss a
            # genuine success. Poll actual state instead: authoritative
            # and timing-independent.
            s.wait_for(["Connection successful", "Failed to connect"], 12)
            connected = False
            for _ in range(10):
                if "Connected: yes" in btctl(["info", mac], timeout=4):
                    connected = True
                    break
                time.sleep(1)
            if connected:
                name = known_devices().get(mac, mac)
                # This only records the speaker to keep linked (watchdog).
                # It does NOT move the audio — that's an explicit choice
                # in the output list, so a speaker can sit connected and
                # idle while the DAC keeps playing.
                write_conf(mac, name)
                threading.Thread(target=set_default_sink, args=(name,),
                                 daemon=True).start()
                already = read_output()["kind"] == "bt"
                return True, ("Connected" if already else
                              "__OFFER__" + name)
            return False, "Connect failed — speaker off or out of range?"
        finally:
            s.close()
    finally:
        OP_LOCK.release()


def fall_back_to_wired():
    """Bluetooth is going away while it's the chosen output — move audio to
    a wired device so sound doesn't simply stop."""
    dev = ""
    try:
        dev = open(DAC_FILE).read().strip()
    except Exception:
        pass
    if not dev or dev == "default":
        outs = list_alsa_outputs()
        dev = outs[0]["dev"] if outs else ""
    if not dev:
        return False, ""
    write_output("alsa", dev)
    restart_squeezelite()
    return True, dev


def do_disconnect(mac):
    conf = read_conf()
    was_kept = conf.get("SPEAKER_MAC") == mac
    if was_kept:
        clear_conf()                              # stop the watchdog first
    out = btctl(["disconnect", mac], timeout=12)
    # Only touch the audio output if this speaker was the one playing.
    if read_output()["kind"] == "bt":
        ok, _ = fall_back_to_wired()
        if ok:
            return True, "Disconnected — audio back on the wired output"
    if "Successful disconnected" in out or "successful" in out.lower():
        return True, "Disconnected"
    return True, "Disconnect requested"


def do_forget(mac):
    conf = read_conf()
    if conf.get("SPEAKER_MAC") == mac:
        clear_conf()
    btctl(["disconnect", mac], timeout=8)
    btctl(["remove", mac], timeout=8)
    if read_output()["kind"] == "bt":
        fall_back_to_wired()
    return True, "Device forgotten"


# ── HTTP plumbing ───────────────────────────────────────────────────

class Handler(BaseHTTPRequestHandler):

    def _send(self, code, obj):
        body = json.dumps(obj).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Access-Control-Allow-Origin", "*")
        self.end_headers()
        self.wfile.write(body)

    def do_OPTIONS(self):
        self.send_response(204)
        self.send_header("Access-Control-Allow-Origin", "*")
        self.send_header("Access-Control-Allow-Methods", "GET, POST, OPTIONS")
        self.send_header("Access-Control-Allow-Headers", "Content-Type")
        self.end_headers()

    def _body_mac(self):
        try:
            n = int(self.headers.get("Content-Length", 0))
            data = json.loads(self.rfile.read(n) or b"{}")
            mac = str(data.get("mac", "")).strip()
        except Exception:
            return None
        return mac if MAC_RE.match(mac) else None

    def do_GET(self):
        if self.path == "/bt/status":
            self._send(200, status())
        else:
            self._send(404, {"ok": False, "msg": "Not found"})

    def do_POST(self):
        if self.path == "/bt/scan":
            start_scan()
            self._send(200, {"ok": True, "msg": "Scanning…"})
            return
        if self.path == "/bt/output":
            try:
                n = int(self.headers.get("Content-Length", 0))
                out_id = str(json.loads(self.rfile.read(n) or b"{}")
                             .get("id", "")).strip()
            except Exception:
                out_id = ""
            if not out_id:
                self._send(400, {"ok": False, "msg": "No output given"})
                return
            ok, msg = do_set_output(out_id)
            self._send(200, {"ok": ok, "msg": msg})
            return
        if self.path in ("/bt/connect", "/bt/disconnect", "/bt/forget"):
            mac = self._body_mac()
            if not mac:
                self._send(400, {"ok": False, "msg": "Bad device address"})
                return
            fn = {"/bt/connect": do_connect,
                  "/bt/disconnect": do_disconnect,
                  "/bt/forget": do_forget}[self.path]
            ok, msg = fn(mac)
            self._send(200, {"ok": ok, "msg": msg})
            return
        self._send(404, {"ok": False, "msg": "Not found"})

    def log_message(self, fmt, *a):
        return


if __name__ == "__main__":
    ThreadingHTTPServer(("127.0.0.1", args.port), Handler).serve_forever()
PY
chmod +x "$ADDON_DIR/bt-control-server.py"
echo "✅ Created $ADDON_DIR/bt-control-server.py"

sudo tee /etc/systemd/system/bt-control.service >/dev/null <<EOF
[Unit]
Description=Bluetooth Control Server (kiosk, local only)
After=bluetooth.service network.target

[Service]
Type=simple
User=$CURRENT_USER
Environment=XDG_RUNTIME_DIR=/run/user/$KIOSK_UID
ExecStart=/usr/bin/python3 $USER_HOME/addons/bt-control-server.py --port $BT_PORT
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF

###############################################
# RECONNECT WATCHDOG + FIRST-SEEN VOLUME INIT
#   BlueZ's own auto-reconnect is unreliable when a speaker is power
#   cycled. This re-issues connect for the popup-chosen speaker only —
#   a deliberate Disconnect in the popup clears bluetooth.conf, so the
#   watchdog never fights the user.
#
#   It also initialises any NEVER-BEFORE-SEEN default sink to 100%,
#   exactly once per device: PipeWire starts new sinks at a quiet
#   default (~40%), so without this a freshly connected Bluetooth
#   speaker — or a newly swapped DAC — plays quietly no matter what
#   its own volume is set to. Once-ever means any level you set
#   yourself afterwards is respected forever (WirePlumber persists
#   volume per device across reconnects and reboots).
###############################################
cat > "$ADDON_DIR/bt-watchdog.sh" <<'SH'
#!/bin/bash
CONF="$HOME/addons/bluetooth.conf"
VOLDONE="$HOME/addons/.bt-vol-initialised"
while true; do
  bluetoothctl show 2>/dev/null | grep -q "Powered: yes" || \
    bluetoothctl power on >/dev/null 2>&1
  if [ -f "$CONF" ]; then
    SPEAKER_MAC=""
    . "$CONF" 2>/dev/null
    if [ -n "${SPEAKER_MAC:-}" ]; then
      if ! bluetoothctl info "$SPEAKER_MAC" 2>/dev/null | grep -q "Connected: yes"; then
        bluetoothctl connect "$SPEAKER_MAC" >/dev/null 2>&1 || true
      fi
    fi
  fi
  # First-seen volume init: new sinks (BT speakers, swapped DACs) start
  # at PipeWire's quiet default — bump to 100% once, then never again.
  SINK_NAME=$(wpctl inspect @DEFAULT_AUDIO_SINK@ 2>/dev/null | \
    sed -n 's/.*node\.name = "\([^"]*\)".*/\1/p' | head -1)
  if [ -n "$SINK_NAME" ] && ! grep -qxF "$SINK_NAME" "$VOLDONE" 2>/dev/null; then
    if wpctl set-volume @DEFAULT_AUDIO_SINK@ 1.0 >/dev/null 2>&1; then
      echo "$SINK_NAME" >> "$VOLDONE"
    fi
  fi
  sleep 20
done
SH
chmod +x "$ADDON_DIR/bt-watchdog.sh"
echo "✅ Created $ADDON_DIR/bt-watchdog.sh"

sudo tee /etc/systemd/system/bt-watchdog.service >/dev/null <<EOF
[Unit]
Description=Bluetooth Speaker Reconnect Watchdog (kiosk)
After=bluetooth.service

[Service]
Type=simple
User=$CURRENT_USER
Environment=XDG_RUNTIME_DIR=/run/user/$KIOSK_UID
ExecStart=/bin/bash $USER_HOME/addons/bt-watchdog.sh
Restart=on-failure
RestartSec=10

[Install]
WantedBy=multi-user.target
EOF

sudo systemctl daemon-reload
sudo systemctl enable bt-control bt-watchdog
sudo systemctl restart bt-control bt-watchdog
sleep 2
if sudo systemctl is-active --quiet bt-control; then
  echo "✅ bt-control server running on 127.0.0.1:$BT_PORT"
else
  echo "⚠️  bt-control failed — check: sudo journalctl -u bt-control"
fi

###############################################
# SETTINGS MENU ITEM  (idempotent)
###############################################
if ! grep -q 'settings-bluetooth' "$KIOSK_HTML"; then
  if grep -q 'future items can be added here' "$KIOSK_HTML"; then
    sed -i 's|<!-- future items can be added here -->|<div class="item" id="settings-bluetooth" role="menuitem">Bluetooth</div>\n        <!-- future items can be added here -->|' "$KIOSK_HTML"
  else
    sed -i 's|<div class="item" id="settings-shutdown" role="menuitem">Shutdown</div>|&\n        <div class="item" id="settings-bluetooth" role="menuitem">Bluetooth</div>|' "$KIOSK_HTML"
  fi
  echo "✅ Added Bluetooth item to the Settings menu"
else
  echo "✅ Settings menu already has a Bluetooth item"
fi

###############################################
# WRITE addons/bluetooth-addon.js  (the popup)
###############################################
cat <<'JSEOF' > "$ADDON_DIR/bluetooth-addon.js"
// ── Bluetooth connection popup ────────────────────────────────────────
// Opens from Settings ▸ Bluetooth. Talks to the local bt-control server
// (127.0.0.1:8766). Styled to match the settings menu / spectrum addon.
(function () {
  "use strict";
  var SVC = "http://127.0.0.1:8766";
  var polling = null, scanEndsAt = 0, busyMac = null;

  function injectStyles() {
    if (document.getElementById("bt-style")) return;
    var s = document.createElement("style");
    s.id = "bt-style";
    s.textContent = [
      "#bt-backdrop{position:fixed;top:0;left:0;right:0;bottom:0;background:rgba(0,0,0,0.45);z-index:2000;display:none;}",
      "#bt-backdrop.open{display:block;}",
      "#bt-panel{position:absolute;top:12%;left:50%;transform:translateX(-50%);width:min(440px,92vw);max-height:76vh;display:flex;flex-direction:column;background:rgba(17,17,17,0.94);border:1px solid rgba(255,255,255,0.08);border-radius:10px;box-shadow:0 10px 30px rgba(0,0,0,0.55);color:#ddd;font-family:sans-serif;overflow:hidden;}",
      "#bt-head{display:flex;align-items:center;justify-content:space-between;padding:12px 14px 8px 14px;font-size:16px;color:#fff;}",
      "#bt-close{cursor:pointer;color:rgba(255,255,255,0.5);font-size:16px;padding:2px 8px;border-radius:6px;}",
      "#bt-close:hover{background:rgba(255,255,255,0.07);color:#fff;}",
      "#bt-sub{padding:0 14px 8px 14px;font-size:12px;color:rgba(255,255,255,0.45);}",
      "#bt-list{overflow-y:auto;padding:0 10px;flex:1;}",
      ".bt-row{display:flex;align-items:center;gap:10px;padding:9px 6px;border-top:1px solid rgba(255,255,255,0.06);}",
      ".bt-dot{width:9px;height:9px;border-radius:50%;flex:none;background:rgba(255,255,255,0.18);}",
      ".bt-dot.paired{background:transparent;border:2px solid rgba(255,255,255,0.45);width:7px;height:7px;}",
      ".bt-dot.connected{background:#6fdc8c;border:none;width:9px;height:9px;}",
      ".bt-name{flex:1;min-width:0;}",
      ".bt-name .n{font-size:14px;color:#eee;white-space:nowrap;overflow:hidden;text-overflow:ellipsis;}",
      ".bt-name .m{font-size:10px;color:rgba(255,255,255,0.35);letter-spacing:0.5px;}",
      ".bt-tag{font-size:10px;color:#5ba3ff;border:1px solid rgba(91,163,255,0.5);border-radius:4px;padding:1px 5px;flex:none;}",
      ".bt-btn{background:rgba(255,255,255,0.07);color:#dfe7f2;border:1px solid rgba(255,255,255,0.15);border-radius:6px;font-family:sans-serif;font-size:12px;padding:6px 10px;cursor:pointer;white-space:nowrap;}",
      ".bt-btn:hover{background:#2a5fa0;color:#fff;border-color:#5ba3ff;}",
      ".bt-btn:disabled{opacity:0.45;cursor:default;}",
      ".bt-btn.forget{padding:6px 8px;color:rgba(255,255,255,0.5);}",
      ".bt-btn.forget:hover{background:rgba(180,60,60,0.35);border-color:rgba(220,90,90,0.7);color:#fff;}",
      "#bt-foot{display:flex;align-items:center;gap:10px;padding:10px 14px;border-top:1px solid rgba(255,255,255,0.08);}",
      "#bt-scan{flex:none;}",
      "#bt-msg{flex:1;font-size:12px;color:rgba(255,255,255,0.55);white-space:nowrap;overflow:hidden;text-overflow:ellipsis;}",
      "#bt-empty{padding:18px 6px;text-align:center;font-size:13px;color:rgba(255,255,255,0.4);}",
      ".bt-sec{padding:10px 6px 4px 6px;font-size:11px;letter-spacing:1px;text-transform:uppercase;color:rgba(255,255,255,0.35);}",
      ".bt-out{display:flex;align-items:center;gap:10px;padding:9px 6px;border-top:1px solid rgba(255,255,255,0.06);cursor:pointer;}",
      ".bt-out:hover{background:rgba(255,255,255,0.03);}",
      ".bt-out .tick{width:16px;flex:none;color:#6fdc8c;font-size:13px;}",
      ".bt-out .on{font-size:14px;color:#eee;flex:1;min-width:0;white-space:nowrap;overflow:hidden;text-overflow:ellipsis;}",
      ".bt-out.sel .on{color:#fff;}",
      ".bt-out.off{opacity:0.4;cursor:default;}",
      "#bt-offer{padding:10px 12px;margin:8px 6px;border:1px solid rgba(91,163,255,0.5);border-radius:8px;background:rgba(42,95,160,0.18);}",
      "#bt-offer p{margin:0 0 8px 0;font-size:13px;color:#eee;}",
      "#bt-offer .row{display:flex;gap:8px;}"
    ].join("\n");
    document.head.appendChild(s);
  }

  function el(tag, cls, text) {
    var e = document.createElement(tag);
    if (cls) e.className = cls;
    if (text !== undefined) e.textContent = text;
    return e;
  }

  function buildPopup() {
    if (document.getElementById("bt-backdrop")) return;
    injectStyles();
    var bd = el("div"); bd.id = "bt-backdrop";
    var p = el("div"); p.id = "bt-panel";
    var head = el("div"); head.id = "bt-head";
    head.appendChild(el("span", null, "Bluetooth"));
    var x = el("span", null, "\u2715"); x.id = "bt-close";
    head.appendChild(x);
    var sub = el("div"); sub.id = "bt-sub"; sub.textContent = "Checking…";
    var list = el("div"); list.id = "bt-list";
    var foot = el("div"); foot.id = "bt-foot";
    var scan = el("button", "bt-btn", "Scan for devices"); scan.id = "bt-scan";
    var msg = el("div"); msg.id = "bt-msg";
    foot.appendChild(scan); foot.appendChild(msg);
    p.appendChild(head); p.appendChild(sub); p.appendChild(list); p.appendChild(foot);
    bd.appendChild(p);
    document.body.appendChild(bd);

    x.addEventListener("click", close);
    bd.addEventListener("click", function (e) { if (e.target === bd) close(); });
    p.addEventListener("click", function (e) { e.stopPropagation(); });
    scan.addEventListener("click", startScan);
  }

  function setMsg(t) {
    var m = document.getElementById("bt-msg");
    if (m) m.textContent = t || "";
  }

  function open() {
    buildPopup();
    document.getElementById("bt-backdrop").classList.add("open");
    setMsg("");
    refresh();
    polling = setInterval(refresh, 5000);
  }

  function close() {
    var bd = document.getElementById("bt-backdrop");
    if (bd) bd.classList.remove("open");
    if (polling) { clearInterval(polling); polling = null; }
  }

  function startScan() {
    var b = document.getElementById("bt-scan");
    b.disabled = true; b.textContent = "Scanning…";
    setMsg("Put the speaker in pairing mode");
    fetch(SVC + "/bt/scan", { method: "POST" }).catch(function () {});
    scanEndsAt = Date.now() + 14000;
    var t = setInterval(function () {
      refresh();
      if (Date.now() > scanEndsAt) {
        clearInterval(t);
        b.disabled = false; b.textContent = "Scan for devices";
        setMsg("");
      }
    }, 2000);
  }

  function act(path, mac, pending) {
    busyMac = mac;
    setMsg(pending);
    render(lastStatus); // repaint so the row shows its busy state
    fetch(SVC + path, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ mac: mac })
    }).then(function (r) { return r.json(); })
      .then(function (j) {
        var m = j.msg || "";
        // Connected, but audio hasn't moved — ask before switching.
        if (m.indexOf("__OFFER__") === 0) {
          setMsg("Connected");
          offerSwitch(m.slice(9));
        } else {
          setMsg(m);
        }
      })
      .catch(function () { setMsg("Control server not reachable"); })
      .then(function () { busyMac = null; refresh(); });
  }

  var lastStatus = null;

  // After a successful connect, ask whether to move audio to the speaker.
  function offerSwitch(name) {
    var panel = document.getElementById("bt-panel");
    var old = document.getElementById("bt-offer");
    if (old) old.remove();
    var box = el("div"); box.id = "bt-offer";
    var p = el("p", null, "Connected to " + name + ". Play audio through it?");
    var row = el("div", "row");
    var yes = el("button", "bt-btn", "Switch audio here");
    var no = el("button", "bt-btn", "Keep current output");
    row.appendChild(yes); row.appendChild(no);
    box.appendChild(p); box.appendChild(row);
    panel.insertBefore(box, document.getElementById("bt-list"));
    no.addEventListener("click", function () { box.remove(); });
    yes.addEventListener("click", function () {
      box.remove();
      setMsg("Switching output…");
      fetch(SVC + "/bt/output", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ id: "bt" })
      }).then(function (r) { return r.json(); })
        .then(function (j) { setMsg(j.msg || ""); })
        .catch(function () { setMsg("Control server not reachable"); })
        .then(refresh);
    });
  }

  function render(st) {
    var sub = document.getElementById("bt-sub");
    var list = document.getElementById("bt-list");
    if (!sub || !list) return;
    if (!st) { sub.textContent = "Bluetooth control server not reachable"; return; }
    sub.textContent = st.powered
      ? (st.scanning ? "Bluetooth on — scanning…" : "Bluetooth on")
      : "Bluetooth adapter is off";
    list.innerHTML = "";

    // ── where audio plays (independent of what's linked) ──────────────
    list.appendChild(el("div", "bt-sec", "Audio output"));
    (st.outputs || []).forEach(function (o) {
      var usable = o.ready !== false;
      var row = el("div", "bt-out" + (o.selected ? " sel" : "") + (usable ? "" : " off"));
      row.appendChild(el("span", "tick", o.selected ? "\u2714" : ""));
      row.appendChild(el("div", "on", o.name));
      if (usable && !o.selected) {
        row.addEventListener("click", function () {
          setMsg("Switching output…");
          fetch(SVC + "/bt/output", {
            method: "POST",
            headers: { "Content-Type": "application/json" },
            body: JSON.stringify({ id: o.id })
          }).then(function (r) { return r.json(); })
            .then(function (j) { setMsg(j.msg || ""); })
            .catch(function () { setMsg("Control server not reachable"); })
            .then(refresh);
        });
      }
      list.appendChild(row);
    });

    // ── Bluetooth devices (pair / connect / forget) ───────────────────
    list.appendChild(el("div", "bt-sec", "Bluetooth devices"));
    var devs = st.devices || [];
    if (!devs.length) {
      var e = el("div", null, "No devices yet — tap Scan with the speaker in pairing mode.");
      e.id = "bt-empty";
      list.appendChild(e);
      return;
    }
    devs.forEach(function (d) {
      var row = el("div", "bt-row");
      var dot = el("span", "bt-dot" + (d.connected ? " connected" : (d.paired ? " paired" : "")));
      var nm = el("div", "bt-name");
      nm.appendChild(el("div", "n", d.name));
      nm.appendChild(el("div", "m", d.mac));
      row.appendChild(dot); row.appendChild(nm);
      if (d.auto) row.appendChild(el("span", "bt-tag", "stays linked"));
      // This section is purely the radio link. Where sound goes is the
      // "Audio output" list above, so a speaker can stay connected and
      // idle without stealing the audio.
      var busy = busyMac === d.mac;
      var main = el("button", "bt-btn",
        busy ? "Working…" : (d.connected ? "Disconnect" : "Connect"));
      main.disabled = !!busyMac;
      main.addEventListener("click", function () {
        if (d.connected) act("/bt/disconnect", d.mac, "Disconnecting…");
        else act("/bt/connect", d.mac, "Connecting — this can take ~20s…");
      });
      row.appendChild(main);
      if (d.paired) {
        var f = el("button", "bt-btn forget", "\u2715");
        f.title = "Forget this device";
        f.disabled = !!busyMac;
        f.addEventListener("click", function () {
          if (confirm("Forget " + d.name + "?")) act("/bt/forget", d.mac, "Forgetting…");
        });
        row.appendChild(f);
      }
      list.appendChild(row);
    });
  }

  function refresh() {
    fetch(SVC + "/bt/status")
      .then(function (r) { return r.json(); })
      .then(function (j) { lastStatus = j; render(j); })
      .catch(function () { lastStatus = null; render(null); });
  }

  // ── wire up the Settings menu item ──────────────────────────────────
  var item = document.getElementById("settings-bluetooth");
  if (item) {
    item.addEventListener("click", function (e) {
      e.stopPropagation();
      var menu = document.getElementById("settings-menu");
      if (menu) menu.style.display = "none";
      open();
    });
  }
})();
JSEOF
echo "✅ Created $ADDON_DIR/bluetooth-addon.js"

###############################################
# INJECT INTO kiosk-wrapper.html  (cache-busted)
###############################################
STAMP=$(date +%s)
sed -i '/addons\/bluetooth-addon\.js/d' "$KIOSK_HTML"
sed -i "0,/<\/body>/s|</body>|  <script src=\"addons/bluetooth-addon.js?v=${STAMP}\"></script>\n</body>|" "$KIOSK_HTML"
echo "✅ Injected bluetooth-addon.js into kiosk-wrapper.html (cache-busted v=${STAMP})"

###############################################
# DONE
###############################################
echo ""
echo "Installed successfully:"
echo ""
echo "   Popup    : Settings ▸ Bluetooth on the kiosk (scan / connect / forget)"
echo "   Server   : bt-control  (127.0.0.1:$BT_PORT, drives bluetoothctl)"
echo "   Watchdog : bt-watchdog (auto-reconnects the chosen speaker, and"
echo "              sets any never-seen sink to 100% once — new speakers"
echo "              and swapped DACs won't arrive quiet; levels you set"
echo "              yourself afterwards are kept)"
echo "   Audio    : squeezelite -> PipeWire default sink; follows the"
echo "              Bluetooth speaker when connected, falls back to the"
echo "              wired output when it isn't. Spectrum meters unaffected."
echo ""
echo "   One speaker per kiosk. A deliberate Disconnect in the popup also"
echo "   stops the auto-reconnect until you Connect again."
echo ""
if [ -n "${KIOSK_MENU:-}" ]; then
  echo "Bluetooth addon installed. (The menu will handle the reboot once everything is done.)"
else
  read -rp "Reboot now? (recommended — activates PipeWire + group changes) (y/n): " REBOOT_CHOICE
  case "$REBOOT_CHOICE" in
    [Yy]*)
      echo "Rebooting…"
      sudo reboot
      ;;
    *)
      echo "Reboot skipped. Things may not fully work until the next reboot"
      echo "(user session PipeWire + bluetooth group membership)."
      ;;
  esac
fi
