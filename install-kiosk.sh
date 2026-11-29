#!/bin/bash
set -euo pipefail

USER_HOME=$(eval echo "~$USER")
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ADDON_DIR="$USER_HOME/addons"
KIOSK_CONF="$ADDON_DIR/kiosk.conf"
mkdir -p "$ADDON_DIR"

# Shared helpers (the tab strip used by the addons).
if [ ! -f "$SCRIPT_DIR/kiosk-common.sh" ]; then
  echo "❌ kiosk-common.sh not found next to this script — copy the whole PiSondra folder to the Pi."
  exit 1
fi
. "$SCRIPT_DIR/kiosk-common.sh"

###############################################
# SAVED ANSWERS
#   Every answer is saved to ~/addons/kiosk.conf. Run this again and
#   they come back as the defaults, so you can just press Enter.
###############################################
SAVED_PLAYER_NAME=""; SAVED_LMS_HOST=""; SAVED_LMS_PORT=""; SAVED_SERVER_URL=""
SAVED_ZOOM_CHOICE=""; SAVED_WEATHER_API=""; SAVED_CITY_INPUT=""
SAVED_AUDIO_DEVICE=""; SAVED_QUALITY_CHOICE=""
if [ -f "$KIOSK_CONF" ]; then
  . "$KIOSK_CONF"
  echo "ℹ️  Found your settings from last time — press Enter at any question to keep them."
fi

# ask VAR "Question" "default" — Enter keeps the default.
ask() {
  local __var="$1" __q="$2" __def="${3:-}" __in=""
  if [ -n "$__def" ]; then
    read -rp "$__q [$__def]: " __in
  else
    read -rp "$__q: " __in
  fi
  printf -v "$__var" '%s' "${__in:-$__def}"
}

step() { echo ""; echo "━━━━ Step $1 of 5: $2 ━━━━"; }

echo ""
echo "  PiSondra — touchscreen kiosk for LMS on Raspberry Pi"
echo "  ----------------------------------------------------"
echo "  Five short steps: audio, player & music server, screen, weather, then"
echo "  it sets everything up. About 10 minutes, mostly downloading."
echo "  Where you see [something] in brackets, Enter accepts it."
echo ""
echo "Installing the software the kiosk needs..."

# Update and install required packages
kiosk_apt_install squeezelite chromium labwc xwayland alsa-utils python3 curl swayidle wtype

###############################################
# WEATHER ICONS (shipped in the icons folder next to this script)
###############################################
if ls "$SCRIPT_DIR/icons/"*.png >/dev/null 2>&1; then
  mkdir -p "$USER_HOME/openweather-icons"
  cp -f "$SCRIPT_DIR/icons/"*.png "$USER_HOME/openweather-icons/"
  echo "✅ Weather icons installed ($(ls "$SCRIPT_DIR/icons/"*.png | wc -l) icons)."
else
  echo "⚠️  No icons folder next to this script — the weather panel will show a plain fallback icon."
fi

###############################################
# AUDIO DEVICE SELECTION (FRIENDLY LABELS)
###############################################

# Extract ONLY plughw devices
RAW_DEVICES=$(aplay -L | grep '^plughw:' || true)

# Build arrays: FRIENDLY_LABELS[] and REAL_DEVICES[]
FRIENDLY_LABELS=()
REAL_DEVICES=()

while IFS= read -r LINE; do
    REAL="$LINE"

    # Extract CARD name
    CARD=$(echo "$LINE" | sed -n 's/^plughw:CARD=\([^,]*\).*/\1/p')

    # Generate friendly label
    case "$CARD" in
        vc4hdmi0) LABEL="HDMI Output 1" ;;
        vc4hdmi1) LABEL="HDMI Output 2" ;;
        Headphones) LABEL="Headphone Jack" ;;
        AUDIO) LABEL="USB DAC" ;;
        *) LABEL="Audio Device ($CARD)" ;;  # fallback
    esac

    FRIENDLY_LABELS+=("$LABEL")
    REAL_DEVICES+=("$REAL")
done <<< "$RAW_DEVICES"

DEVICE_COUNT=${#REAL_DEVICES[@]}

step 1 "Audio output"
echo "Pick where the music should come out. You'll hear a short test tone."

# On a re-run the player is holding the output, so the tone couldn't play.
# Stop it for the test; it's restarted further down.
if systemctl is-active --quiet squeezelite 2>/dev/null; then
    sudo systemctl stop squeezelite || true
fi

if [ "$DEVICE_COUNT" -eq 0 ]; then
    echo "No audio outputs were found. You can type a device name instead (e.g. plughw:0,0)."
fi

while true; do
    echo ""
    echo "🔊 Audio outputs on this Pi:"

    if [ "$DEVICE_COUNT" -gt 0 ]; then
        for i in "${!FRIENDLY_LABELS[@]}"; do
            INDEX=$((i+1))
            echo " $INDEX. ${FRIENDLY_LABELS[$i]}"
        done
    else
        echo "  (no devices listed)"
    fi

    echo ""
    if [ -n "$SAVED_AUDIO_DEVICE" ]; then
        echo " (Enter tests the one you used last time: $SAVED_AUDIO_DEVICE)"
    fi
    read -p "Which output? Type its number: " DEVICE_INPUT
    [ -z "$DEVICE_INPUT" ] && DEVICE_INPUT="$SAVED_AUDIO_DEVICE"

    if [[ "$DEVICE_INPUT" =~ ^[0-9]+$ ]] && [ "$DEVICE_INPUT" -ge 1 ] && [ "$DEVICE_INPUT" -le "$DEVICE_COUNT" ]; then
        AUDIO_DEVICE="${REAL_DEVICES[$((DEVICE_INPUT-1))]}"
    else
        AUDIO_DEVICE="$DEVICE_INPUT"
    fi

    if [ -z "$AUDIO_DEVICE" ]; then
        echo "❌ That isn't one of the numbers above."
        continue
    fi

    echo "🔊 Playing a test tone on $AUDIO_DEVICE (left, then right)..."
    if speaker-test -t sine -f 440 -c 2 -l 2 -D "$AUDIO_DEVICE" >/dev/null 2>&1; then
        echo "   Tone finished."
    else
        echo "⚠️  That output couldn't play the tone (it may be unplugged or in use)."
    fi

    read -p "Did you hear the tone from both speakers? (y/n): " CONFIRM
    if [[ "$CONFIRM" =~ ^[Yy]$ ]]; then
        break
    fi
    echo "Let's try another output."
done

###############################################
# AUDIO QUALITY MODE
###############################################
# The test above always runs through the safe plughw device so the tone
# plays regardless of the card's native format. Now choose how Squeezelite
# feeds the DAC for actual playback.

TESTED_DEVICE="$AUDIO_DEVICE"

echo ""
echo "🎚️  How should music reach that output?"
echo "  1. Standard — works with anything, including HDMI and the headphone jack."
echo "                Music is converted when the output needs it."
echo "  2. Best     — bit-perfect: every track at its own sample rate, untouched."
echo "                For USB or HAT DACs."
ask QUALITY_CHOICE "Type 1 or 2" "${SAVED_QUALITY_CHOICE:-1}"

# HDMI TVs usually accept just one sample rate, and Best won't convert, so
# tracks at other rates play as silence. Check before going ahead.
if [ "$QUALITY_CHOICE" = "2" ] && [[ "$TESTED_DEVICE" == *hdmi* || "$TESTED_DEVICE" == *HDMI* ]]; then
  echo "⚠️  That's an HDMI output. TVs often accept only one sample rate, so with"
  echo "   Best some tracks would play as silence. Standard is the safe choice here."
  read -rp "Use Standard instead? (y/n) [y]: " USE_STD
  [[ "$USE_STD" =~ ^[Nn] ]] || QUALITY_CHOICE="1"
fi

case "$QUALITY_CHOICE" in
  2)
    # Convert the tested plughw target to its direct hw equivalent.
    AUDIO_DEVICE="${TESTED_DEVICE/plughw:/hw:}"
    # Detect whether this squeezelite build has the SoXR resampler.
    SL_HELP="$(squeezelite -? 2>&1 || true)"
    if echo "$SL_HELP" | grep -qi 'resample'; then
      # -a 80:4::1 : 80ms buffer, 4 periods, best format the DAC supports, mmap on.
      #              With mmap, Squeezelite applies the volume on the way to the DAC
      #              rather than to its own buffer, so the visualiser feed (-v, used
      #              by the Spectrum addon's meters) stays at full level whatever the
      #              volume — the piCorePlayer behaviour. Sound is identical, and at
      #              volume 100 nothing is scaled either way. If a DAC refuses mmap,
      #              Squeezelite quietly falls back to the normal method.
      # -R -u hLE  : SoXR high / linear-phase, ONLY when native rate unsupported (E)
      # -p 45      : real-time priority for the audio thread (kiosk glitch resistance)
      AUDIO_OPTS="-a 80:4::1 -R -u hLE -p 45"
      echo "✅ Best: bit-perfect to $AUDIO_DEVICE. Any track your DAC can't play"
      echo "   at its own rate is converted, rather than skipped."
    else
      # No SoXR in this build: stay pure bit-perfect (unsupported rates are skipped).
      AUDIO_OPTS="-a 80:4::1 -p 45"
      echo "✅ Best: bit-perfect to $AUDIO_DEVICE."
      echo "⚠️  This Squeezelite can't convert, so tracks at rates your DAC can't"
      echo "   play will be skipped."
    fi
    ;;
  *)
    # Standard: keep the safe plughw path, add RT priority for glitch resistance.
    # (Squeezelite uses mmap by default, so the meters read full level here too.)
    AUDIO_DEVICE="$TESTED_DEVICE"
    AUDIO_OPTS="-p 45"
    echo "✅ Standard: playing through $AUDIO_DEVICE."
    ;;
esac

step 2 "Player and music server"
PLAYER_NAME=""
while [ -z "$PLAYER_NAME" ]; do
  ask PLAYER_NAME "Name for this player (as it will appear in LMS)" "$SAVED_PLAYER_NAME"
done
PLAYER_NAME="${PLAYER_NAME//\"/}"
if [[ "$PLAYER_NAME" == *" "* ]]; then
  # systemd splits SQUEEZELITE_OPTS on spaces, so "Living Room" would break start-up.
  echo "ℹ️  The player name can't contain spaces here, so using \"${PLAYER_NAME// /-}\"."
  echo "   (You can give it a friendlier name later in LMS: Settings ▸ Player.)"
  PLAYER_NAME="${PLAYER_NAME// /-}"
fi

###############################################
# FIND THE MUSIC SERVER (LMS)
#   1. LMS on this Pi?         (asks localhost:9000 for its status)
#   2. LMS on the network?     (the same UDP 3483 "who's there?" that
#                               Squeezelite uses to find a server)
#   3. Neither — type it in, and it's checked before carrying on.
###############################################
LMS_TMP="$(mktemp -d)"
trap 'rm -rf "$LMS_TMP"' EXIT

cat > "$LMS_TMP/discover.py" <<'PY'
# Broadcast an LMS discovery request and list every server that answers.
# Request: "e" + 4-char tags each with a zero length. Reply: "E" + tag,
# 1-byte length, value. Prints host|name|json-port|version per server.
import socket, sys, time
target = sys.argv[1] if len(sys.argv) > 1 else "255.255.255.255"
pkt = b"e" + b"".join(t + b"\x00" for t in (b"NAME", b"IPAD", b"JSON", b"VERS"))
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
s.setsockopt(socket.SOL_SOCKET, socket.SO_BROADCAST, 1)
s.settimeout(0.3)
found = {}
try:
    s.sendto(pkt, (target, 3483))
    end, resent = time.time() + 3, False
    while time.time() < end:
        if not resent and time.time() > end - 1.5:
            s.sendto(pkt, (target, 3483)); resent = True
        try:
            data, (ip, _) = s.recvfrom(1500)
        except socket.timeout:
            continue
        if not data.startswith(b"E"):
            continue
        info, i = {}, 1
        while i + 5 <= len(data):
            tag, ln = data[i:i + 4], data[i + 4]
            info[tag] = data[i + 5:i + 5 + ln].decode("utf-8", "replace")
            i += 5 + ln
        host = info.get(b"IPAD") or ip
        found[host] = (info.get(b"NAME") or host, info.get(b"JSON") or "9000",
                       info.get(b"VERS", ""))
except OSError:
    pass
for h, (n, p, v) in found.items():
    print(f"{h}|{n.replace('|', '/')}|{p}|{v}")
PY

cat > "$LMS_TMP/check.py" <<'PY'
# Ask an LMS for its status. Prints version|player-count, exits 1 if no answer.
import json, sys, urllib.request
host, port = sys.argv[1], sys.argv[2]
body = json.dumps({"id": 1, "method": "slim.request",
                   "params": ["", ["serverstatus", "0", "0"]]}).encode()
try:
    req = urllib.request.Request(f"http://{host}:{port}/jsonrpc.js", data=body,
                                 headers={"Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=4) as r:
        res = json.load(r).get("result") or {}
    print(f"{res.get('version', '?')}|{res.get('player count', 0)}")
except Exception:
    sys.exit(1)
PY

lms_check() { python3 -I "$LMS_TMP/check.py" "$1" "$2" 2>/dev/null; }

echo ""
echo "🔎 Looking for your music server (LMS)..."
SERVERS=()          # entries: host|name|port|version
HAVE_LOCAL=0
if INFO=$(lms_check localhost 9000); then
  SERVERS+=("localhost|This Pi|9000|${INFO%%|*}")
  HAVE_LOCAL=1
fi
LOCAL_IPS=" $(hostname -I 2>/dev/null || true) "
while IFS='|' read -r h n p v; do
  [ -z "$h" ] && continue
  # LMS on this Pi also answers the broadcast — it's already listed as "This Pi".
  if [ "$HAVE_LOCAL" -eq 1 ] && [[ "$LOCAL_IPS" == *" $h "* ]]; then continue; fi
  SERVERS+=("$h|$n|$p|$v")
done < <(python3 -I "$LMS_TMP/discover.py" 2>/dev/null || true)

LMS_HOST=""; LMS_PORT=""
if [ "${#SERVERS[@]}" -gt 0 ]; then
  echo "Found:"
  DEF=1
  for i in "${!SERVERS[@]}"; do
    IFS='|' read -r h n p v <<< "${SERVERS[$i]}"
    echo "  $((i+1)). $n  ($h:$p${v:+, LMS $v})"
    [ -n "$SAVED_LMS_HOST" ] && [ "$h" = "$SAVED_LMS_HOST" ] && DEF=$((i+1))
  done
  echo "  m. Type in a different address"
  read -rp "Which server? [$DEF]: " PICK
  PICK="${PICK:-$DEF}"
  if [[ "$PICK" =~ ^[0-9]+$ ]] && [ "$PICK" -ge 1 ] && [ "$PICK" -le "${#SERVERS[@]}" ]; then
    IFS='|' read -r LMS_HOST n LMS_PORT v <<< "${SERVERS[$((PICK-1))]}"
    if INFO=$(lms_check "$LMS_HOST" "$LMS_PORT"); then
      echo "✅ Connected to LMS ${INFO%%|*} at $LMS_HOST:$LMS_PORT (${INFO##*|} player(s) known)."
    else
      echo "⚠️  $LMS_HOST answered the search but not on port $LMS_PORT — carrying on anyway."
    fi
  fi
else
  echo "No music server answered automatically (it may be switched off, or on another network)."
fi

while [ -z "$LMS_HOST" ]; do
  ask IN_HOST "LMS server address (IP or name)" "$SAVED_LMS_HOST"
  IN_HOST="${IN_HOST#http://}"; IN_HOST="${IN_HOST#https://}"; IN_HOST="${IN_HOST%%/*}"
  [ -z "$IN_HOST" ] && { echo "Please enter an address."; continue; }
  IN_PORT_DEF="${SAVED_LMS_PORT:-9000}"
  if [[ "$IN_HOST" == *:* ]]; then IN_PORT_DEF="${IN_HOST##*:}"; IN_HOST="${IN_HOST%%:*}"; fi
  ask IN_PORT "LMS web port" "$IN_PORT_DEF"
  if ! [[ "$IN_PORT" =~ ^[0-9]+$ ]]; then echo "The port should be a number (usually 9000)."; continue; fi
  if INFO=$(lms_check "$IN_HOST" "$IN_PORT"); then
    echo "✅ Connected to LMS ${INFO%%|*} at $IN_HOST:$IN_PORT (${INFO##*|} player(s) known)."
    LMS_HOST="$IN_HOST"; LMS_PORT="$IN_PORT"
  else
    echo "⚠️  No LMS answered at $IN_HOST:$IN_PORT."
    read -rp "Try again (t), or use it anyway (u)? [t]: " A
    if [[ "$A" =~ ^[Uu] ]]; then LMS_HOST="$IN_HOST"; LMS_PORT="$IN_PORT"; fi
  fi
done

# The page shown in the kiosk: Material Skin on that server, unless you
# saved something different for this same server last time.
URL_DEF="http://$LMS_HOST:$LMS_PORT/material/"
if [ -n "$SAVED_SERVER_URL" ] && [[ "$SAVED_SERVER_URL" == *"$LMS_HOST"* ]]; then
  URL_DEF="$SAVED_SERVER_URL"
fi
echo ""
ask SERVER_URL "Page to show on the kiosk (normally Material Skin)" "$URL_DEF"

step 3 "Screen"
echo "🖥️  How big should everything look?"
echo "  1. Normal (100%) — touchscreens and monitors"
echo "  2. Larger (125%) — a TV across the room"
echo "  3. Largest (150%) — a big TV, or further away"
ask ZOOM_CHOICE "Type 1, 2 or 3" "${SAVED_ZOOM_CHOICE:-1}"
case "$ZOOM_CHOICE" in
  1) ZOOM_LEVEL="1.0" ;;
  2) ZOOM_LEVEL="1.25" ;;
  3) ZOOM_LEVEL="1.5" ;;
  *) ZOOM_LEVEL="1.0" ;;
esac

step 4 "Weather"
echo "The weather panel uses a free OpenWeather account: sign up at"
echo "openweathermap.org, then copy the key from the \"API keys\" page."
if [ -n "$SAVED_WEATHER_API" ]; then
  read -rp "OpenWeather API key [Enter keeps the saved key ending ${SAVED_WEATHER_API: -4}]: " WEATHER_API
  WEATHER_API="${WEATHER_API:-$SAVED_WEATHER_API}"
else
  read -rp "OpenWeather API key: " WEATHER_API
fi
ask CITY_INPUT "Your town, e.g. Croydon,GB (or an OpenWeather city ID)" "$SAVED_CITY_INPUT"

# Quick check that the key and city work (warns only — never stops the install).
if [[ "$CITY_INPUT" =~ ^[0-9]+$ ]]; then CITY_Q="id=$CITY_INPUT"; else CITY_Q="q=$CITY_INPUT"; fi
WX_CODE=$(curl -s -o /dev/null -w '%{http_code}' --max-time 8 -G \
  "https://api.openweathermap.org/data/2.5/weather" \
  --data-urlencode "$CITY_Q" --data-urlencode "appid=$WEATHER_API" 2>/dev/null || true)
case "$WX_CODE" in
  200) echo "✅ Weather key and city both work." ;;
  401) echo "⚠️  OpenWeather didn't accept that key. New keys can take an hour or two"
       echo "   to switch on — the panel will start working by itself once it does." ;;
  404) echo "⚠️  OpenWeather couldn't find that city. Try \"Croydon,GB\" or the city's ID number."
       echo "   (Re-run this installer to change it — your other answers are kept.)" ;;
  *)   echo "ℹ️  Couldn't reach OpenWeather to check the key (no internet yet?) — carrying on." ;;
esac

###############################################
# SAVE ANSWERS (for re-runs, and for the addons)
###############################################
: > "$KIOSK_CONF"
chmod 600 "$KIOSK_CONF"
for v in PLAYER_NAME LMS_HOST LMS_PORT SERVER_URL ZOOM_CHOICE WEATHER_API CITY_INPUT QUALITY_CHOICE; do
  printf 'SAVED_%s=%q\n' "$v" "${!v}" >> "$KIOSK_CONF"
done
printf 'SAVED_AUDIO_DEVICE=%q\n' "$TESTED_DEVICE" >> "$KIOSK_CONF"
# The music addons and the addon menu read the server from here, so they won't ask again.
printf 'LMS_HOST="%s"\nLMS_PORT="%s"\n' "$LMS_HOST" "$LMS_PORT" > "$ADDON_DIR/tape-lms.conf"
echo "✅ Answers saved."

step 5 "Setting everything up"

ICON_SIZE="45"
SETTINGS_LEFT=130
SETTINGS_TOP=13

MAC_FILE="$USER_HOME/.squeezelite-mac"
if [ -f "$MAC_FILE" ]; then
  RAND_MAC=$(cat "$MAC_FILE")
else
  RAND_MAC=$(printf '02:00:00:%02X:%02X:%02X' $((RANDOM%256)) $((RANDOM%256)) $((RANDOM%256)))
  echo "$RAND_MAC" > "$MAC_FILE"
fi

# On a re-run, keep what addons added: Spectrum's visualiser output (-v).
OLD_OPTS=""
[ -f /etc/squeezelite.conf ] && OLD_OPTS="$(sed -n 's/^SQUEEZELITE_OPTS="\(.*\)"$/\1/p' /etc/squeezelite.conf)"
EXTRA_OPTS=""
if [[ " $OLD_OPTS " == *" -v "* ]]; then
  EXTRA_OPTS=" -v"
  echo "ℹ️  Keeping Spectrum's visualiser output (-v)."
fi

if [ -x /usr/local/bin/squeezelite-start ]; then
###############################################
# BLUETOOTH ADDON ALREADY INSTALLED
#   It chooses the output (-o) at every start and owns the service file,
#   so only the options and its "wired output" record are updated here.
###############################################
echo "SQUEEZELITE_OPTS=\"-n $PLAYER_NAME -m $RAND_MAC $AUDIO_OPTS$EXTRA_OPTS\"" | sudo tee /etc/squeezelite.conf >/dev/null
echo "$AUDIO_DEVICE" > "$USER_HOME/.squeezelite-wired-card"
OUT_CONF="$ADDON_DIR/audio-output.conf"
if [ ! -f "$OUT_CONF" ] || grep -q '^OUTPUT_KIND="alsa"' "$OUT_CONF"; then
  printf 'OUTPUT_KIND="alsa"\nOUTPUT_DEV="%s"\n' "$AUDIO_DEVICE" > "$OUT_CONF"
fi
echo "ℹ️  Bluetooth addon found — kept its Squeezelite setup, wired output is now $AUDIO_DEVICE."
sudo systemctl restart squeezelite || true
else
echo "SQUEEZELITE_OPTS=\"-n $PLAYER_NAME -m $RAND_MAC -o $AUDIO_DEVICE $AUDIO_OPTS$EXTRA_OPTS\"" | sudo tee /etc/squeezelite.conf >/dev/null
sudo systemctl disable squeezelite 2>/dev/null || true
sudo rm -f /etc/init.d/squeezelite 2>/dev/null || true

sudo bash -c 'cat > /etc/systemd/system/squeezelite.service <<EOF
[Unit]
Description=Squeezelite Player
After=sound.target
[Service]
Type=simple
LimitRTPRIO=99
LimitMEMLOCK=infinity
EnvironmentFile=/etc/squeezelite.conf
ExecStartPre=/bin/sleep 5
ExecStart=/usr/bin/squeezelite \$SQUEEZELITE_OPTS
Restart=on-failure
RestartSec=5
[Install]
WantedBy=multi-user.target
EOF'

sudo systemctl daemon-reexec
sudo systemctl daemon-reload
sudo systemctl enable squeezelite
sudo systemctl restart squeezelite
fi

#
# Option A: Simple sudo bridge via a small local control server
#  - create /usr/local/bin/kiosk-reboot and kiosk-shutdown (call systemctl)
#  - allow the kiosk user to run those scripts via sudo without password
#  - create a small Python HTTP server run as the kiosk user (systemd service) listening on 127.0.0.1:8765
#  - the page will POST to http://127.0.0.1:8765/reboot or /shutdown
#

# Create helper scripts
sudo bash -c "cat > /usr/local/bin/kiosk-reboot <<'SH'
#!/bin/bash
# kiosk-reboot: reboot the system
/sbin/shutdown -r now
SH"
sudo bash -c "cat > /usr/local/bin/kiosk-shutdown <<'SH'
#!/bin/bash
# kiosk-shutdown: power off the system
/sbin/shutdown -h now
SH"
sudo chmod +x /usr/local/bin/kiosk-reboot /usr/local/bin/kiosk-shutdown

# Allow the kiosk user to run these scripts via sudo without password
SUDOERS_FILE="/etc/sudoers.d/kiosk-controls"
sudo bash -c "cat > ${SUDOERS_FILE} <<EOF
$USER ALL=(root) NOPASSWD: /usr/local/bin/kiosk-reboot, /usr/local/bin/kiosk-shutdown
EOF"
sudo chmod 0440 "${SUDOERS_FILE}"

# Create a small Python control server in the user's home
mkdir -p "$USER_HOME/.local/bin"
cat > "$USER_HOME/.local/bin/kiosk-control-server.py" <<'PY'
#!/usr/bin/env python3
# Simple localhost-only control server for kiosk actions.
# Listens on 127.0.0.1:8765 and accepts POST to /reboot and /shutdown.
from http.server import HTTPServer, BaseHTTPRequestHandler
import subprocess
import urllib.parse

HOST = "127.0.0.1"
PORT = 8765

class Handler(BaseHTTPRequestHandler):
    def _ok(self, msg="OK"):
        self.send_response(200)
        self.send_header("Content-Type", "text/plain; charset=utf-8")
        self.send_header("Content-Length", str(len(msg.encode("utf-8"))))
        self.end_headers()
        self.wfile.write(msg.encode("utf-8"))

    def _forbidden(self, msg="Forbidden"):
        self.send_response(403)
        self.send_header("Content-Type", "text/plain; charset=utf-8")
        self.send_header("Content-Length", str(len(msg.encode("utf-8"))))
        self.end_headers()
        self.wfile.write(msg.encode("utf-8"))

    def do_POST(self):
        # Only accept requests from localhost (server bound to localhost already)
        path = urllib.parse.urlparse(self.path).path
        if path == "/reboot":
            # run the allowed sudo script
            try:
                subprocess.run(["sudo", "/usr/local/bin/kiosk-reboot"], check=True)
                self._ok("Rebooting")
            except Exception as e:
                self.send_response(500)
                self.end_headers()
                self.wfile.write(("Error: " + str(e)).encode("utf-8"))
        elif path == "/shutdown":
            try:
                subprocess.run(["sudo", "/usr/local/bin/kiosk-shutdown"], check=True)
                self._ok("Shutting down")
            except Exception as e:
                self.send_response(500)
                self.end_headers()
                self.wfile.write(("Error: " + str(e)).encode("utf-8"))
        else:
            self.send_response(404)
            self.end_headers()
            self.wfile.write(b"Not found")

    def log_message(self, format, *args):
        # suppress default logging to stderr
        return

if __name__ == "__main__":
    server = HTTPServer((HOST, PORT), Handler)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        server.server_close()
PY

chmod +x "$USER_HOME/.local/bin/kiosk-control-server.py"
sudo chown -R "$USER:$USER" "$USER_HOME/.local/bin/kiosk-control-server.py"

# Create a systemd service to run the control server as the kiosk user
sudo bash -c "cat > /etc/systemd/system/kiosk-control.service <<EOF
[Unit]
Description=Kiosk Control Server (local only)
After=network.target

[Service]
Type=simple
User=$USER
ExecStart=/usr/bin/python3 $USER_HOME/.local/bin/kiosk-control-server.py
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF"

sudo systemctl daemon-reload
sudo systemctl enable kiosk-control.service
sudo systemctl start kiosk-control.service

###############################################
# ADDONS FROM THE SCREEN (Settings ▸ Addons)
#   kiosk-addons-server.py runs the addon helpers for the popup. It only
#   runs scripts from /opt/kiosk (a root-owned copy of this folder), only
#   listens on 127.0.0.1, and every request needs a secret token that only
#   the kiosk page can read.
###############################################
kiosk_sync_scripts
echo "✅ Kiosk scripts copied to $KIOSK_OPT for the on-screen installer."

TOKEN_FILE="$ADDON_DIR/.addons-token"
if [ ! -s "$TOKEN_FILE" ]; then
  python3 -c 'import secrets; print(secrets.token_hex(16))' > "$TOKEN_FILE"
fi
chmod 600 "$TOKEN_FILE"
cp -f "$SCRIPT_DIR/addons-manager.js" "$ADDON_DIR/addons-manager.js"
printf 'window.KIOSK_ADDONS = { port: 8767, token: "%s" };\n' "$(cat "$TOKEN_FILE")" > "$ADDON_DIR/addons-manager-config.js"
chmod 600 "$ADDON_DIR/addons-manager-config.js"

sudo bash -c "cat > /etc/systemd/system/kiosk-addons.service <<EOF
[Unit]
Description=PiSondra addons installer for PiSondra ▸ Addons (local only)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=$USER
Environment=HOME=$USER_HOME
Environment=XDG_RUNTIME_DIR=/run/user/$(id -u)
ExecStart=/usr/bin/python3 $KIOSK_OPT/kiosk-addons-server.py
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF"
sudo systemctl daemon-reload
sudo systemctl enable kiosk-addons.service
sudo systemctl restart kiosk-addons.service

# Installing from the screen needs admin rights without typing a password.
# "-k" ignores the password sudo remembers from earlier in this SSH session,
# so this tests what the background service will really get.
SUDOERS_ADDONS="/etc/sudoers.d/kiosk-addons"
if sudo -n -k true 2>/dev/null; then
  echo "✅ PiSondra ▸ Addons ready (installs addons from the kiosk screen)."
else
  echo ""
  echo "🔐 This Pi asks for your password for admin tasks (new Raspberry Pi OS"
  echo "   installs do this). Installing addons from the kiosk screen can't type a"
  echo "   password, so it needs that switched off for user '$USER' — the same as"
  echo "   older Raspberry Pi OS, or the passwordless sudo option in raspi-config."
  echo "   It means anything running as '$USER' can act as admin without asking."
  echo "   Say n to keep the password: addons then install over SSH only"
  echo "   (bash ~/pisondra/install-addons.sh)."
  ALLOW_SCREEN=""
  while [[ ! "$ALLOW_SCREEN" =~ ^[YyNn] ]]; do
    read -rp "Allow installing addons from the kiosk screen? (y/n): " ALLOW_SCREEN
  done
  if [[ "$ALLOW_SCREEN" =~ ^[Yy] ]]; then
    printf '%s ALL=(ALL) NOPASSWD: ALL\n' "$USER" | sudo tee "$SUDOERS_ADDONS" >/dev/null
    sudo chmod 0440 "$SUDOERS_ADDONS"
    if sudo visudo -cf "$SUDOERS_ADDONS" >/dev/null 2>&1; then
      echo "✅ PiSondra ▸ Addons ready (installs addons from the kiosk screen)."
    else
      sudo rm -f "$SUDOERS_ADDONS"
      echo "⚠️  Couldn't set that up — install addons over SSH instead."
    fi
  else
    echo "ℹ️  Kept the password. PiSondra ▸ Addons will explain how to switch it on later."
  fi
fi

###############################################
# KIOSK PAGE
#   Re-running used to wipe the addons out of the page. Now any addon
#   <script> lines and extra Settings items are remembered first and put
#   back afterwards, and the old page is kept as kiosk-wrapper.html.bak.
###############################################
KEEP_SCRIPTS="$(mktemp)"; KEEP_ITEMS="$(mktemp)"
if [ -f "$USER_HOME/kiosk-wrapper.html" ]; then
  cp "$USER_HOME/kiosk-wrapper.html" "$USER_HOME/kiosk-wrapper.html.bak"
  grep -E '<script src="addons/' "$USER_HOME/kiosk-wrapper.html" \
    | grep -v 'addons/addons-manager' > "$KEEP_SCRIPTS" || true
  grep -E 'class="item" id="settings-' "$USER_HOME/kiosk-wrapper.html" \
    | grep -vE 'id="settings-(fullscreen|addons|reboot|shutdown)"' > "$KEEP_ITEMS" || true
fi

# PiSondra's menu inside Material Skin: Material's own appSettings option adds an
# "Application settings" entry to its menu. Tapping it sends a message to this page,
# which opens the PiSondra menu. Only for Material; any other page keeps the gear.
FRAME_URL="$SERVER_URL"
BODY_CLASS=""
if [[ "${SERVER_URL,,}" == *"/material"* ]]; then
  BODY_CLASS="menu-in-material"
  if [[ "$SERVER_URL" != *"appSettings="* ]]; then
    APP_SETTINGS="appSettings=javascript:parent.postMessage('pisondra:settings','*')"
    url_main="${SERVER_URL%%#*}"; url_hash=""
    [[ "$SERVER_URL" == *"#"* ]] && url_hash="#${SERVER_URL#*#}"
    if [[ "$url_main" == *"?"* ]]; then FRAME_URL="${url_main}&${APP_SETTINGS}${url_hash}"
    else FRAME_URL="${url_main}?${APP_SETTINGS}${url_hash}"; fi
  fi
fi

# kiosk-wrapper.html with updated weather layout and floating Settings overlay (Option A gear icon, Settings text visible)
cat <<EOF > "$USER_HOME/kiosk-wrapper.html"
<!DOCTYPE html>
<html>
<head>
<meta charset="utf-8">
<title>PiSondra</title>
<style>
/* ============================
   ROOT VARIABLES
   Global spacing, colors, and small constants
   ============================ */
:root {
  --outer-gap: 5px;
  --column-gap: 10px;
  --inner-gap: 10px;
  --panel-shadow: 0 4px 12px rgba(0,0,0,0.4);
  --panel-radius: 12px;
  --bg-start: #1a1f2b;
  --bg-end: #2b2f3a;
  --forecast-icon-size: ${ICON_SIZE}px;
  --accent-temp: #4ad8fc;
  --accent-contrast: #012028;
  --settings-left: ${SETTINGS_LEFT}px;
  --settings-top: ${SETTINGS_TOP}px;
}

/* ============================
   GLOBAL LAYOUT
   Page-level layout and base styles
   ============================ */
html, body {
  margin: 0;
  width: 100%;
  height: 100%;
  background: linear-gradient(135deg, var(--bg-start) 0%, var(--bg-end) 100%);
  display: flex;
  flex-direction: row;
  padding: 5px 5px 2px 5px; /* top right bottom left */
  gap: var(--column-gap);
  box-sizing: border-box;
  color: #eee;
  font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, "Helvetica Neue", Arial, sans-serif;
}

/* Panels and iframes share common visual treatment */
.panel, iframe {
  border: none;
  border-radius: var(--panel-radius);
  background: #111;
  box-shadow: var(--panel-shadow);
}

/* Left and right column containers */
.left, .right {
  height: calc(100% - 2 * var(--outer-gap));
  align-self: stretch;
  box-sizing: border-box;
}

/* Left column (iframe) sizing */
.left {
  width: 37.5vw;
  flex-shrink: 0;              /* never squeezed by the right-hand column */
  position: relative;
  overflow: visible;
}

/* iframe inside left panel */
.left-iframe {
  width: 100%;
  height: 100%;
  border-radius: var(--panel-radius);
  background: #111;
  box-shadow: var(--panel-shadow);
  border: none;
}

/* Right column layout */
.right {
  flex: 1;
  min-width: 0;                /* a too-wide clock must not push the whole column wider */
  display: flex;
  flex-direction: column;
  gap: var(--inner-gap);
  justify-content: flex-start;
  align-items: stretch;
}

/* ============================
   TOP BAR (CLOCK + CALENDAR)
   Layout and typography for the top area
   ============================ */
.top {
  flex: 0 0 25%;
  display: flex;
  flex-direction: row;
  justify-content: space-between;
  align-items: stretch;
  padding: 6px;
  gap: 6px;                    /* three framed tiles: clock + date | weather | calendar */
  border-radius: var(--panel-radius);
  box-shadow: var(--panel-shadow);
  background: linear-gradient(180deg, rgba(255,255,255,0.03), rgba(255,255,255,0.02));
  box-sizing: border-box;
}

/* CLOCKBOX: container for clock and date */
.clockbox {
  /* Layout */
  display: flex;
  flex-direction: column;
  justify-content: center;
  align-items: flex-start;

  /* Sizing */
  flex: 1;
  min-width: 0;

  /* Spacing */
  padding: 0 10px;
}

/* The three tiles share one frame style */
.top > .clockbox, .top > .wx-tile, .top > .calendar {
  border: 1px solid rgba(255,255,255,0.22);
  border-radius: 8px;
  box-sizing: border-box;
}

/* WEATHER TILE: icon, temperature, one-word condition, today's high / low */
.wx-tile {
  flex: 0 0 74px;
  display: flex;
  flex-direction: column;
  align-items: center;
  justify-content: center;
  gap: 3px;
  text-align: center;
  white-space: nowrap;
  overflow: hidden;
}
.wx-tile > * { visibility: hidden; }          /* until the first reading arrives */
.wx-tile.ready > * { visibility: visible; }
.wx-tile img { width: 44px; height: 44px; object-fit: contain; }
.wx-temp { font-size: 22px; line-height: 1; color: #5f9bea; font-weight: bold; }
.wx-cond { font-size: 13px; color: #dfe4ec; }
/* Rotating extra: a small label over a larger value, fading every 8 s */
.wx-more { align-self: stretch; height: 34px; margin-top: 2px; transition: opacity 0.6s; }
.wx-more-label { font-size: 11px; line-height: 14px; color: #9aa1ad; }
.wx-more-value { font-size: 16px; line-height: 20px; color: #dfe4ec; }

/* CLOCK: large time display */
.clock {
  /* Typography */
  font-size: 64px; /* previously 4em */
  font-weight: bold;
  color: #5f9bea;
  white-space: nowrap;
  font-variant-numeric: tabular-nums;   /* every digit the same width: no jiggle each second */

  /* Spacing */
  margin-bottom: 8px;

  /* Misc */
  letter-spacing: 1px;
}

/* DATE: smaller date line */
.date {
  font-size: 34px; /* previously 2.1em -> rounded */
  font-weight: normal;
  color: #ffffff;
  white-space: nowrap;
  font-variant-numeric: tabular-nums;
}

/* CALENDAR grid on the right of the top bar */
.calendar {
  /* Layout */
  display: grid;
  grid-template-columns: repeat(7, 1fr);
  gap: 3px;

  /* Sizing */
  flex: 0 0 232px;
  padding: 12px 8px;

  /* Typography */
  font-size: 13px; /* previously 0.8em -> rounded */

  /* Alignment */
  text-align: center;
  align-content: start;
}

.calendar div {
  padding: 3px;
  border-radius: 5px;
}

.calendar .header {
  font-weight: bold;
  background: transparent;
}

.calendar .today {
  background: #3373bc;
  color: #ffffff;
  font-weight: bold; /* previously 700 */
}

/* ============================
   WEATHER PANEL
   Left column: today's weather card
   Right column: paragraph-per-day outlook
   ============================ */
#weather {
  /* Layout */
  display: flex;
  gap: 12px;
  overflow: hidden;            /* bounded: never silently scrolls off a fixed screen */
  -ms-overflow-style: none;
  scrollbar-width: none;

  /* Sizing */
  flex: 1 1 auto;
  min-height: 0; /* allow the panel to respect its flex share */
  padding: 12px;
  border-radius: var(--panel-radius);
  box-sizing: border-box;

  /* Visual */
  background: linear-gradient(180deg, rgba(255,255,255,0.03), rgba(255,255,255,0.02));
  box-shadow: var(--panel-shadow);
}
#weather::-webkit-scrollbar { display: none; }

/* TODAY CARD (left column) */
#current {
  /* Layout */
  display: flex;
  flex-direction: column;
  align-items: center;
  justify-content: center;

  /* Sizing */
  flex: 0 0 44%;
  padding: 18px;
  gap: 8px;
  border-radius: 10px;

  /* Visual */
  background: rgba(0,0,0,0.04);
  text-align: center;
}

/* City name */
#city {
  font-size: 30px; /* previously 1.5rem -> 24px */
  font-weight: bold;
  margin: 0;
  color: #fff;
}

/* Weather icon */
#icon {
  width: 160px;
  height: 160px;
  display: block;
  margin: 6px 0;
  filter: drop-shadow(0 8px 22px rgba(0,0,0,0.6));
  object-fit: contain; /* keep non-square icons in proportion */
}

/* Short today summary */
#today-summary {
  font-size: 17px; /* previously 1.05rem -> ~16.8 -> 17px */
  font-weight: bold;
  color: #ddd;
  margin: 0;
  text-transform: capitalize;
}

/* RIGHT COLUMN: paragraph-per-day outlook (text only) */
.weather-right {
  /* Layout */
  display: flex;
  flex-direction: column;
  gap: 8px;

  /* Sizing */
  flex: 1 1 auto;
  min-height: 0; /* allow this column to shrink within the panel */
  overflow: hidden; /* clip anything beyond the panel */
  padding: 2px 4px; /* outer panel padding provides the margin */

  /* Typography */
  font-size: 16px; /* previously 1rem -> 16px */
  line-height: 1.45;
  color: #ddd;

  /* Visual */
  background: transparent; /* inner panel removed - sits directly on the weather panel */
}

/* Forecast container */
#forecast {
  white-space: normal;
  color: #ddd;

  /* Fill the column: each day takes an equal share of the height */
  flex: 1 1 auto;
  min-height: 0;
  display: flex;
  flex-direction: column;
  overflow: hidden;        /* clip rather than scroll if space is tight */
  gap: 0;                  /* dividers provide the separation between days */
}

/* Each day is a row: icon + sentence, sharing the column height equally */
.forecast-row {
  flex: 1 1 0;             /* equal fifths; expands to fill the column */
  min-height: 0;
  overflow: hidden;
  display: flex;
  align-items: center;
  gap: 10px;
  padding: 4px 6px;
  border-bottom: 1px solid rgba(255,255,255,0.07);
}

/* No divider under the final day */
.forecast-row:last-child {
  border-bottom: none;
}

/* Forecast day icon (sized by the reserved --forecast-icon-size knob) */
.forecast-row img {
  width: var(--forecast-icon-size);
  height: var(--forecast-icon-size);
  flex: 0 0 auto;
  object-fit: contain; /* keep non-square icons in proportion */
  filter: drop-shadow(0 3px 6px rgba(0,0,0,0.45)); /* subtle depth, echoes the big icon */
}

/* Sentence is now just the text inside the row */
.forecast-sentence {
  margin: 0;
  font-size: 16px; /* fixed text size */
  line-height: 1.3;
  color: #cfd4de;
}

/* Polish: lift the weekday and put the temperature in the accent colour */
.forecast-sentence .fc-day  { color: #ffffff; font-weight: 600; }
.forecast-sentence .fc-temp { color: var(--accent-temp); font-weight: 600; }

/* ============================
   SETTINGS OVERLAY
   Floating settings button and dropdown
   ============================ */
#settings-overlay {
  position: absolute;
  top: 0;
  left: 0;
  pointer-events: none; /* allow clicks to pass through except for the interactive elements */
  z-index: 1200;
  width: 100%;
  height: 48px; /* match toolbar height */
}

/* Settings button (gear + text) */
#settings-button {
  /* Positioning */
  position: absolute;
  top: var(--settings-top);
  left: var(--settings-left);

  /* Interaction */
  pointer-events: auto;
  cursor: pointer;
  user-select: none;

  /* Layout */
  display: flex;
  align-items: center;
  gap: 6px;
  padding: 2px 6px;
  border-radius: 4px;

  /* Visual */
  background: transparent;
  color: #fff;
  box-shadow: none;

  /* Typography */
  font-size: 14px; /* previously 0.88rem -> ~14px */
  font-weight: normal;
}
#settings-button:hover { background: rgba(255,255,255,0.02); }

/* Gear icon inside the button */
#settings-button .gear {
  width: 18px;
  height: 18px;
  display: inline-block;
  background: url('data:image/svg+xml;utf8,<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none" stroke=%22%23ffffff%22 stroke-width=%222%22 stroke-linecap=%22round%22 stroke-linejoin=%22round%22><circle cx=%2212%22 cy=%2212%22 r=%223%22/><path d=%22M19.4 12a7.4 7.4 0 0 0-.1-1l2-1.5-2-3.5-2.3.7a7.4 7.4 0 0 0-1.7-1l-.3-2.4h-4l-.3 2.4a7.4 7.4 0 0 0-1.7 1l-2.3-.7-2 3.5 2 1.5a7.4 7.4 0 0 0 0 2l-2 1.5 2 3.5 2.3-.7a7.4 7.4 0 0 0 1.7 1l.3 2.4h4l.3-2.4a7.4 7.4 0 0 0 1.7-1l2.3.7 2-3.5-2-1.5c.1-.3.1-.7.1-1z%22/></svg>') no-repeat center/contain;
}

/* Keep the "Settings" text visible so it reads as part of the toolbar */
#settings-button span:last-child { display: inline-block; }

/* PiSondra settings page, laid out like Material Skin's own settings pages
   (Interface settings etc.): toolbar with a back arrow, coloured section
   headings, rows with a title and a grey line underneath, and switches. */
:root {
  --msk-page: #27292a;
  --msk-toolbar: #2b2f30;
  --msk-line: #3e4243;
  --msk-divider: #3b3c3d;
  --msk-popup: #303030;
  --msk-border: #111111;
  --msk-text: #edece7;
  --msk-sub: #b2b2ae;
  --msk-accent: #5f9bea;      /* same blue as the clock; Material's own follows the album cover */
  --msk-shadow: 0 1px 6px 1px rgba(0,0,0,0.4);
  --msk-font: Roboto, "Noto Sans", "DejaVu Sans", sans-serif;
}
body.menu-in-material #settings-button { display: none; }
#settings-overlay { height: 100%; }
#settings-menu {
  position: absolute;
  inset: 0;
  z-index: 1250;
  display: none;
  flex-direction: column;
  pointer-events: auto;
  overflow: hidden;
  border-radius: var(--panel-radius);
  background: var(--msk-page);
  color: var(--msk-text);
  font-family: var(--msk-font);
  font-size: 15px;
}
#settings-menu[style*="block"] { display: flex !important; }
#settings-menu .menu-bar {
  flex: 0 0 47px;
  display: flex;
  align-items: center;
  background: var(--msk-toolbar);
  border-bottom: 1px solid var(--msk-line);
}
#settings-menu .menu-back {
  width: 48px;
  height: 47px;
  margin-left: 6px;
  cursor: pointer;
  background: url("data:image/svg+xml,<svg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 24 24'><path fill='%23edece7' d='M20 11H7.83l5.59-5.59L12 4l-8 8 8 8 1.41-1.41L7.83 13H20v-2z'/></svg>") center / 24px no-repeat;
  -webkit-tap-highlight-color: transparent;
}
#settings-menu .menu-heading { margin-left: 10px; font-size: 15px; font-weight: 500; }
#settings-menu .menu-body { flex: 1; overflow-y: auto; padding-bottom: 12px; }
#settings-menu .menu-body::-webkit-scrollbar { width: 6px; }
#settings-menu .menu-body::-webkit-scrollbar-thumb { background: #595d5f; border-radius: 3px; }
#settings-menu .menu-section {
  padding: 20px 16px 6px;
  color: var(--msk-accent);
  font-size: 15px;
  font-weight: 500;
}
#settings-menu .item {
  position: relative;
  display: flex;
  align-items: center;
  gap: 16px;
  min-height: 74px;
  padding: 0 16px;
  cursor: pointer;
  -webkit-tap-highlight-color: transparent;
}
#settings-menu .item + .item::before {        /* the grey line between rows */
  content: '';
  position: absolute;
  top: 0;
  left: 24px;
  right: 24px;
  border-top: 1px solid var(--msk-divider);
}
#settings-menu .item:active { background: rgba(255,255,255,0.06); }
#settings-menu .item-text { flex: 1; min-width: 0; }
#settings-menu .item-sub { margin-top: 4px; font-size: 13px; color: var(--msk-sub); }

/* Material's switch: grey with a cross when off, coloured with a tick when on */
.msk-switch {
  position: relative;
  flex: 0 0 42px;
  height: 24px;
  border-radius: 12px;
  background: #777777;
  transition: background 0.2s;
}
.msk-switch::after {
  content: '';
  position: absolute;
  top: 2px;
  left: 2px;
  width: 20px;
  height: 20px;
  border-radius: 50%;
  background: #e2e1dc url("data:image/svg+xml,<svg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 24 24'><path fill='%23555555' d='M19 6.41L17.59 5 12 10.59 6.41 5 5 6.41 10.59 12 5 17.59 6.41 19 12 13.41 17.59 19 19 17.59 13.41 12z'/></svg>") center / 14px no-repeat;
  transition: left 0.2s;
}
.left.fullscreen #settings-fullscreen .msk-switch { background: var(--msk-accent); }
.left.fullscreen #settings-fullscreen .msk-switch::after {
  left: 20px;
  background: #e2eae6 url("data:image/svg+xml,<svg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 24 24'><path fill='%235f9bea' d='M9 16.17L4.83 12l-1.42 1.41L9 19 21 7l-1.41-1.41z'/></svg>") center / 14px no-repeat;
}

/* Long press on the clock opens the page too, so stop the press selecting text */
.clockbox { user-select: none; -webkit-user-select: none; -webkit-touch-callout: none; }

/* Material-style "are you sure?" box and the short message strip at the bottom */
.msk-scrim {
  position: absolute;
  inset: 0;
  z-index: 1300;
  display: flex;
  align-items: center;
  justify-content: center;
  background: rgba(33,33,33,0.6);
  border-radius: inherit;
}
.msk-dialog {
  min-width: 260px;
  max-width: 80%;
  background: var(--msk-popup);
  border: 1px solid var(--msk-border);
  border-radius: 8px;
  box-shadow: var(--msk-shadow);
  color: var(--msk-text);
  font-family: var(--msk-font);
}
.msk-dialog-text { padding: 24px 24px 12px; font-size: 15px; line-height: 1.4; }
.msk-dialog-btns { display: flex; justify-content: flex-end; gap: 8px; padding: 8px; }
.msk-dialog-btns button {
  min-width: 64px;
  height: 36px;
  padding: 0 12px;
  border: 0;
  border-radius: 4px;
  background: transparent;
  color: var(--msk-accent);
  font: 500 14px var(--msk-font);
  text-transform: uppercase;
  letter-spacing: 0.04em;
  cursor: pointer;
}
.msk-dialog-btns button:active { background: rgba(255,255,255,0.12); }
.msk-toast {
  position: absolute;
  left: 50%;
  bottom: 24px;
  transform: translateX(-50%);
  z-index: 1300;
  padding: 14px 24px;
  border-radius: 8px;
  background: #323232;
  opacity: 0.92;
  color: #fff;
  font: 15px var(--msk-font);
  white-space: nowrap;
  box-shadow: var(--msk-shadow);
}


/* ============================
   FULLSCREEN STATE
   Styles applied when left panel is fullscreen
   ============================ */
.left.fullscreen {
  position: fixed !important;
  top: 0 !important;
  left: 0 !important;
  width: 100% !important;
  height: 100% !important;
  z-index: 2000;
  border-radius: 0 !important;
  box-shadow: none !important;
}
.left.fullscreen .left-iframe {
  width: 100%;
  height: 100%;
  border-radius: 0;
}

/* Hide right panel when left is fullscreen */
.left.fullscreen ~ .right { display: none !important; }

/* ============================
   RESPONSIVE TWEAKS
   Adjustments for smaller screens
   ============================ */
@media (max-width: 900px) {
  .left { width: 45vw; }

  .clock {
    font-size: 30px;
  }
  .clockbox { padding: 0 8px; }
  .date { font-size: 16px; white-space: nowrap; }   /* 34px wrapped onto three lines here */
  .wx-tile { flex-basis: 60px; gap: 2px; }
  .wx-tile img { width: 30px; height: 30px; }
  .wx-temp { font-size: 16px; }
  .wx-cond { font-size: 11px; }
  .wx-more { height: 28px; }
  .wx-more-label { font-size: 10px; line-height: 12px; }
  .wx-more-value { font-size: 13px; line-height: 16px; }
  .calendar { flex-basis: 178px; font-size: 11px; padding: 6px 4px; }

  #icon {
    width: 72px;
    height: 72px;
  }

  /* -------------------------------------- */
  /* Compact forecast for small screens     */
  /* (800×480 falls into this range)        */
  /* -------------------------------------- */
  .forecast-sentence {
    font-size: 14px;
    line-height: 1.25;
  }

  .forecast-row {
    gap: 8px;
    padding: 3px 4px;
  }

  .weather-right {
    padding: 8px;
  }

  #today-summary {
    font-size: 15px;
  }
}

@media (max-width: 600px) {
  html, body {
    flex-direction: column;
    gap: var(--inner-gap);
    padding: var(--outer-gap);
  }

  .left {
    width: 100%;
    height: 40vh;
  }

  .right { width: 100%; }

  .top { flex: 0 0 auto; }

  #weather { flex-direction: column; }

  #current {
    flex: 0 0 auto;
    width: 100%;
    text-align: center;
    align-items: center;
  }

  .weather-right { width: 100%; }

  :root { --forecast-icon-size: 28px; }
}
</style>

<script>
  let calendarDay = null;
  function updateClock() {
    const now = new Date();
    if (now.getDate() !== calendarDay && document.getElementById('calendar')) {
      calendarDay = now.getDate();
      buildCalendar();          // a new day: move the highlight (and the month)
      const dateNow = document.getElementById('date');
      if (dateNow) dateNow.textContent = now.toLocaleDateString([], {weekday:'short', year:'numeric', month:'short', day:'numeric'});
      fitClockAndDate();        // a new date can be a little wider ("Wed", "Sept")
    }
    const clockEl = document.getElementById('clock');
    const dateEl = document.getElementById('date');
    if (clockEl) clockEl.textContent = now.toLocaleTimeString([], {hour:'2-digit', minute:'2-digit', second:'2-digit'});
    if (dateEl) dateEl.textContent = now.toLocaleDateString([], {weekday:'short', year:'numeric', month:'short', day:'numeric'});
  }

  // Shrink the clock and date just enough to fit their tile. Fonts differ
  // between Pis, and a wider one would otherwise spill out of the tile.
  // Runs at start-up, when fonts finish loading, on a new day and on resize
  // (not every second: with equal-width digits the time never changes width).
  function fitOne(el) {
    if (!el || !el.parentElement) return;
    el.style.fontSize = '';                       // back to the stylesheet size
    const box = el.parentElement, cs = getComputedStyle(box);
    const room = box.clientWidth - parseFloat(cs.paddingLeft) - parseFloat(cs.paddingRight);
    let size = parseFloat(getComputedStyle(el).fontSize);
    while (room > 0 && el.scrollWidth > room && size > 12) {
      size -= 1;
      el.style.fontSize = size + 'px';
    }
  }
  function fitClockAndDate() {
    fitOne(document.getElementById('clock'));
    fitOne(document.getElementById('date'));
  }
  window.addEventListener('resize', fitClockAndDate);
  setInterval(updateClock, 1000);

  function buildCalendar() {
    const now = new Date();
    const year = now.getFullYear();
    const month = now.getMonth();
    const firstDay = new Date(year, month, 1).getDay();
    const daysInMonth = new Date(year, month + 1, 0).getDate();
    const calendar = document.getElementById('calendar');
    const weekdays = ['Sun','Mon','Tue','Wed','Thu','Fri','Sat'];
    if (!calendar) return;
    while (calendar.firstChild) calendar.removeChild(calendar.firstChild);
    weekdays.forEach(d => {
      const cell = document.createElement('div');
      cell.textContent = d;
      cell.className = 'header';
      calendar.appendChild(cell);
    });
    for (let i = 0; i < firstDay; i++) calendar.appendChild(document.createElement('div'));
    for (let d = 1; d <= daysInMonth; d++) {
      const cell = document.createElement('div');
      cell.textContent = d;
      if (d === now.getDate()) cell.classList.add('today');
      calendar.appendChild(cell);
    }
  }

  const apiKey = "${WEATHER_API}";
  const cityInput = "${CITY_INPUT}";
  const svgFallback = 'data:image/svg+xml;utf8,' + encodeURIComponent(
    '<svg xmlns="http://www.w3.org/2000/svg" width="64" height="64" viewBox="0 0 24 24" fill="none" stroke="%23ffffff" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round">' +
    '<circle cx="12" cy="12" r="4"/><path d="M12 2v2M12 20v2M4.93 4.93l1.41 1.41M17.66 17.66l1.41 1.41M2 12h2M20 12h2M4.93 19.07l1.41-1.41M17.66 6.34l1.41-1.41"/></svg>'
  );

  function setImgWithFallback(imgEl, url) {
    if (!imgEl) return;
    imgEl.src = url || svgFallback;
    imgEl.onerror = function() { this.onerror = null; this.src = svgFallback; };
  }

  // OpenWeather shows a tornado (weather id 781) with the mist icon,
  // so pick our own tornado.png for it; everything else uses its icon code.
  function iconName(w) {
    if (!w) return null;
    if (w.id === 781) return 'tornado';
    return w.icon || null;
  }

  // Weather tile bottom line: these take turns, every 8 s, fading between them.
  // Any that aren't available (yet) are skipped.
  const wxLines = { hilo: null, rain: null, feels: null, wind: null, sun: null };   // each [label, value]
  const WX_ORDER = ['hilo', 'rain', 'feels', 'wind', 'sun'];
  let wxIdx = -1;
  function rotateWx(immediate) {
    const el = document.getElementById('wx-more');
    const lab = document.getElementById('wx-more-label'), val = document.getElementById('wx-more-value');
    if (!el || !lab || !val) return;
    let next = -1;
    for (let k = 1; k <= WX_ORDER.length; k++) {
      const j = (wxIdx + k) % WX_ORDER.length;
      if (wxLines[WX_ORDER[j]]) { next = j; break; }
    }
    if (next < 0) { lab.textContent = ''; val.textContent = ''; return; }
    wxIdx = next;
    const put = function () {
      const item = wxLines[WX_ORDER[wxIdx]];
      lab.textContent = item[0]; val.textContent = item[1];
      fitOne(lab); fitOne(val);
      el.style.opacity = 1;
    };
    if (immediate) { put(); return; }
    el.style.opacity = 0;
    setTimeout(put, 600);
  }
  function hhmm(unixSeconds) {
    return new Date(unixSeconds * 1000).toLocaleTimeString([], { hour: '2-digit', minute: '2-digit' });
  }

  // One short word for the top-bar tile, from OpenWeather's condition id.
  function conditionWord(w) {
    const id = w && w.id;
    if (!id) return '';
    if (id === 781) return 'Tornado';
    if (id >= 200 && id < 300) return 'Storm';
    if (id >= 300 && id < 400) return 'Drizzle';
    if (id === 511) return 'Sleet';
    if (id >= 500 && id < 600) return 'Rain';
    if (id >= 611 && id <= 616) return 'Sleet';
    if (id >= 600 && id < 700) return 'Snow';
    if (id === 741) return 'Fog';
    if (id === 721) return 'Haze';
    if (id === 771) return 'Squalls';
    if (id >= 700 && id < 800) return 'Mist';
    if (id === 800) return 'Clear';
    if (id === 801 || id === 802) return 'Fair';
    return 'Cloudy';
  }

  function safeText(id, text) {
    const el = document.getElementById(id);
    if (el) el.textContent = text ?? '';
  }

  async function fetchJson(url) {
    const res = await fetch(url);
    if (!res.ok) throw new Error('Fetch failed ' + res.status + ' ' + url);
    return res.json();
  }

  async function loadWeather() {
    try {
      const urlCurrent = cityInput.match(/^\\d+$/) ?
        'https://api.openweathermap.org/data/2.5/weather?id=' + cityInput + '&units=metric&appid=' + apiKey :
        'https://api.openweathermap.org/data/2.5/weather?q=' + encodeURIComponent(cityInput) + '&units=metric&appid=' + apiKey;

      const data = await fetch(urlCurrent).then(r => { if (!r.ok) throw new Error(r.status); return r.json(); });

      // Populate only city, icon, and a concise today summary (weekday + short description)
      safeText('city', data.name || '');
const ICON_BASE = "file://$USER_HOME/openweather-icons/";

setImgWithFallback(
  document.getElementById('icon'),
  iconName(data.weather && data.weather[0])
    ? ICON_BASE + iconName(data.weather[0]) + '.png'
    : null
);



      // Top-bar weather tile: icon, temperature and condition (high/low below).
      try {
        const w0 = data.weather && data.weather[0];
        setImgWithFallback(document.getElementById('wx-icon'), iconName(w0) ? ICON_BASE + iconName(w0) + '.png' : null);
        safeText('wx-temp', data.main && typeof data.main.temp === 'number' ? Math.round(data.main.temp) + '°C' : '');
        safeText('wx-cond', conditionWord(w0));
        const m = data.main || {}, wind = data.wind || {}, sys = data.sys || {};
        wxLines.feels = typeof m.feels_like === 'number' ? ['Feels like', Math.round(m.feels_like) + '°'] : null;
        wxLines.wind = typeof wind.speed === 'number' ? ['Wind', Math.round(wind.speed * 2.23694) + ' mph'] : null;  // m/s to mph
        if (typeof sys.sunrise === 'number' && typeof sys.sunset === 'number') {
          const nowS = Date.now() / 1000;
          if (nowS < sys.sunrise) wxLines.sun = ['Sunrise', hhmm(sys.sunrise)];
          else if (nowS < sys.sunset) wxLines.sun = ['Sunset', hhmm(sys.sunset)];
          else wxLines.sun = ['Sunrise', hhmm(sys.sunrise + 86400)];   // tomorrow's, near enough
        } else {
          wxLines.sun = null;
        }
        const tile = document.getElementById('wx-tile');
        if (tile) tile.classList.add('ready');
      } catch (e) { /* the main panel still shows the weather */ }

      try {
        const now = new Date();
        const weekday = now.toLocaleDateString(undefined,{weekday:'short'});
        const descNow = data.weather && data.weather[0] ? data.weather[0].description : '';
        const shortDesc = descNow.replace(/light /i, '').replace(/moderate /i, '');
        safeText('today-summary', weekday + ' will be around ' + (data.main && typeof data.main.temp === 'number' ? Math.round(data.main.temp) + '°C' : '-') + ' with ' + shortDesc);
      } catch (e) {
        safeText('today-summary', '');
      }

      // Forecast (paragraph per day) - skip today's entry and start from tomorrow
      const urlForecast = cityInput.match(/^\\d+$/) ?
        'https://api.openweathermap.org/data/2.5/forecast?id=' + cityInput + '&units=metric&appid=' + apiKey :
        'https://api.openweathermap.org/data/2.5/forecast?q=' + encodeURIComponent(cityInput) + '&units=metric&appid=' + apiKey;

      const forecast = await fetch(urlForecast).then(r => { if (!r.ok) throw new Error(r.status); return r.json(); });

      // Top-bar tile: today's high / low from the rest of today's forecast plus
      // the current reading (OpenWeather's own "max/min" is a spread across
      // nearby stations right now, not the day's range). From early evening,
      // when fewer than two forecast slots are left for today, show tomorrow's.
      try {
        const dayKey = d => d.getFullYear() + '-' + (d.getMonth() + 1) + '-' + d.getDate();
        const nowD = new Date();
        const todayK = dayKey(nowD);
        const tomorrowK = dayKey(new Date(nowD.getFullYear(), nowD.getMonth(), nowD.getDate() + 1));
        const temps = k => (forecast.list || [])
          .filter(it => typeof it.dt === 'number' && dayKey(new Date(it.dt * 1000)) === k)
          .map(it => (it.main && typeof it.main.temp === 'number') ? it.main.temp : null)
          .filter(t => t !== null);
        let t = temps(todayK), hilo = null;
        const range = a => Math.round(Math.max.apply(null, a)) + '° / ' + Math.round(Math.min.apply(null, a)) + '°';
        if (t.length >= 2) {                     // enough of today left for a real range
          if (data.main && typeof data.main.temp === 'number') t.push(data.main.temp);
          hilo = ['High / low', range(t)];
        } else {
          t = temps(tomorrowK);
          if (t.length) hilo = ['Tomorrow', range(t)];
        }
        wxLines.hilo = hilo;
        const next3h = (forecast.list || [])[0];
        wxLines.rain = next3h && typeof next3h.pop === 'number' ? ['Rain chance', Math.round(next3h.pop * 100) + '%'] : null;
        if (wxIdx < 0) rotateWx(true);           // first reading: show a line straight away
      } catch (e) { wxLines.hilo = null; wxLines.rain = null; }

      const forecastDiv = document.getElementById('forecast');
      if (forecastDiv) {
        forecastDiv.innerHTML = '';

        // One representative slot per day: the one nearest 1pm, so future
        // days show daytime icons/temps rather than their ~midnight slot
        // (which carries a night icon). This matters now we draw an icon.
        // Group by LOCAL day using each slot's timestamp (dt, in seconds), so
        // day names stay right in British Summer Time and just after midnight
        // (dt_txt is UTC, which used to put slots on the wrong day).
        const localKey = d => d.getFullYear() + '-' + String(d.getMonth() + 1).padStart(2, '0') +
                              '-' + String(d.getDate()).padStart(2, '0');
        const daily = {};
        (forecast.list || []).forEach(item => {
          if (typeof item.dt !== 'number') return;
          const when = new Date(item.dt * 1000);
          const dayKey = localKey(when);
          const dist = Math.abs(when.getHours() - 13);
          if (!daily[dayKey] || dist < daily[dayKey]._dist) {
            daily[dayKey] = item;
            daily[dayKey]._dist = dist;
          }
        });

        // Future days only (skip today); 4 on small screens, 5 otherwise.
        const todayStr = localKey(new Date());
        const isSmallScreen = window.innerWidth <= 900;
        const count = isSmallScreen ? 4 : 5;
        const days = Object.keys(daily)
          .filter(dk => dk > todayStr)
          .sort()
          .slice(0, count)
          .map(dk => daily[dk]);

        if (days.length > 0) {
          days.forEach(day => {
            const d = new Date(day.dt * 1000);
            const weekday = d.toLocaleDateString(undefined,{weekday:'short'});
            const temp = day.main ? Math.round(day.main.temp) + '°C' : '-';
            const desc = day.weather && day.weather[0] ? day.weather[0].description : '';
            const shortDesc = desc.replace(/light /i, '').replace(/moderate /i, '');
            const dcode = iconName(day.weather && day.weather[0]);

            const row = document.createElement('div');
            row.className = 'forecast-row';

            const img = document.createElement('img');
            setImgWithFallback(img, dcode ? ICON_BASE + dcode + '.png' : null);
            row.appendChild(img);

            // Build the sentence with the weekday and temperature in their own
            // spans (polish) while keeping the description as plain text.
            const p = document.createElement('p');
            p.className = 'forecast-sentence';

            const daySpan = document.createElement('span');
            daySpan.className = 'fc-day';
            daySpan.textContent = weekday;

            const tempSpan = document.createElement('span');
            tempSpan.className = 'fc-temp';
            tempSpan.textContent = temp;

            p.appendChild(daySpan);
            p.appendChild(document.createTextNode(' will be around '));
            p.appendChild(tempSpan);
            p.appendChild(document.createTextNode(' with ' + shortDesc + '.'));

            row.appendChild(p);
            forecastDiv.appendChild(row);
          });
        } else {
          const p = document.createElement('p');
          p.className = 'forecast-sentence';
          p.textContent = 'Forecast unavailable.';
          forecastDiv.appendChild(p);
        }
      }

    } catch (err) {
      console.error('loadWeather error', err);
      safeText('city', 'Weather unavailable');
      safeText('today-summary', '');
      const tileErr = document.getElementById('wx-tile');
      if (tileErr) tileErr.classList.remove('ready');
      const forecastDiv = document.getElementById('forecast');
      if (forecastDiv) forecastDiv.innerHTML = '';
    }
  }

  // Settings overlay behavior and fullscreen toggle (menu item text toggles)
  function initSettingsOverlay() {
    const btn = document.getElementById('settings-button');
    const menu = document.getElementById('settings-menu');
    const leftPanel = document.getElementById('left-panel');

    if (!btn || !menu || !leftPanel) return;

    const fsItem = document.getElementById('settings-fullscreen');
    const rebootItem = document.getElementById('settings-reboot');
    const shutdownItem = document.getElementById('settings-shutdown');

    // The Fullscreen switch follows the panel's class through CSS; nothing to update here
    function updateFsText() {}

    // Rows added by addons are plain text: give them the same title/subtitle layout
    // keyed without the settings- prefix so addon installers' checks for their own row aren't fooled
    const ADDON_SUBS = { bluetooth: 'Connect a speaker or headphones.' };
    menu.querySelectorAll('.item').forEach(function (it) {
      if (it.querySelector('.item-title')) return;
      const text = document.createElement('div'); text.className = 'item-text';
      const title = document.createElement('div'); title.className = 'item-title';
      title.textContent = it.textContent.trim();
      text.appendChild(title);
      const subText = ADDON_SUBS[it.id.replace('settings-', '')];
      if (subText) { const sub = document.createElement('div'); sub.className = 'item-sub'; sub.textContent = subText; text.appendChild(sub); }
      it.textContent = '';
      it.appendChild(text);
    });

    // Taps inside the page don't close it; the back arrow does
    menu.addEventListener('click', function (e) { e.stopPropagation(); });
    const backBtn = document.getElementById('settings-back');
    if (backBtn) backBtn.addEventListener('click', function () { menu.style.display = 'none'; });

    // Toggle menu
    btn.addEventListener('click', function(e) {
      e.stopPropagation();
      menu.style.display = (menu.style.display === 'block') ? 'none' : 'block';
    });

    // Click outside to close
    document.addEventListener('click', function() {
      menu.style.display = 'none';
    });

    // Fullscreen item behavior
    if (fsItem) {
      fsItem.addEventListener('click', function(e) {
        e.stopPropagation();          // a switch: the page stays open so you see it flip
        if (leftPanel.classList.contains('fullscreen')) {
          leftPanel.classList.remove('fullscreen');
        } else {
          leftPanel.classList.add('fullscreen');
        }
        updateFsText();
      });
    }

    // Material-style "are you sure?" box. Resolves true when the second button is tapped.
    function mskConfirm(text, okLabel) {
      return new Promise(function (resolve) {
        const scrim = document.createElement('div');
        scrim.className = 'msk-scrim';
        const box = document.createElement('div');
        box.className = 'msk-dialog';
        const msg = document.createElement('div');
        msg.className = 'msk-dialog-text';
        msg.textContent = text;
        const btns = document.createElement('div');
        btns.className = 'msk-dialog-btns';
        const cancel = document.createElement('button');
        cancel.textContent = 'Cancel';
        const ok = document.createElement('button');
        ok.textContent = okLabel;
        btns.appendChild(cancel); btns.appendChild(ok);
        box.appendChild(msg); box.appendChild(btns); scrim.appendChild(box);
        const done = function (answer) { scrim.remove(); resolve(answer); };
        scrim.addEventListener('click', function (e) { e.stopPropagation(); if (e.target === scrim) done(false); });
        cancel.addEventListener('click', function () { done(false); });
        ok.addEventListener('click', function () { done(true); });
        leftPanel.appendChild(scrim);
      });
    }

    // Short message strip at the bottom, like Material's
    let toastTimer = null;
    function mskToast(text) {
      let t = document.getElementById('msk-toast');
      if (!t) { t = document.createElement('div'); t.id = 'msk-toast'; t.className = 'msk-toast'; leftPanel.appendChild(t); }
      t.textContent = text;
      t.style.display = 'block';
      clearTimeout(toastTimer);
      toastTimer = setTimeout(function () { t.style.display = 'none'; }, 4000);
    }

    function powerAction(item, question, okLabel, path, sentText) {
      if (!item) return;
      item.addEventListener('click', function (e) {
        e.stopPropagation();
        menu.style.display = 'none';
        mskConfirm(question, okLabel).then(function (yes) {
          if (!yes) return;
          fetch('http://127.0.0.1:8765/' + path, { method: 'POST', mode: 'cors' })
            .then(function (resp) {
              if (!resp.ok) throw new Error('Request failed');
              mskToast(sentText);
            })
            .catch(function (err) {
              console.error(path + ' error', err);
              mskToast("Couldn't send that to the Pi");
            });
        });
      });
    }
    powerAction(rebootItem, 'Reboot the Pi now?', 'Reboot', 'reboot', 'Rebooting…');
    powerAction(shutdownItem, 'Shut down the Pi now?', 'Shut down', 'shutdown', 'Shutting down…');

    function openMenu() {
      updateFsText();
      menu.style.display = 'block';
    }

    // Material's "Application settings" entry sends this message
    const frame = document.getElementById('left-iframe');
    window.addEventListener('message', function (e) {
      if (frame && e.source === frame.contentWindow && e.data === 'pisondra:settings') openMenu();
    });

    // Backup way in: hold a finger on the clock for about a second.
    // Works even when the LMS server or Material isn't showing.
    const clockBox = document.querySelector('.clockbox');
    if (clockBox) {
      let holdTimer = null, held = false;
      const cancel = function () { clearTimeout(holdTimer); holdTimer = null; };
      clockBox.addEventListener('pointerdown', function () {
        held = false; cancel();
        holdTimer = setTimeout(function () { held = true; openMenu(); }, 900);
      });
      ['pointerup', 'pointerleave', 'pointercancel'].forEach(function (ev) { clockBox.addEventListener(ev, cancel); });
      // the tap that ends a long press mustn't close the menu straight away
      clockBox.addEventListener('click', function (e) { if (held) { e.stopPropagation(); held = false; } });
      clockBox.addEventListener('contextmenu', function (e) { e.preventDefault(); });
    }

    // Also update text if something else toggles fullscreen class externally
    const observer = new MutationObserver(() => updateFsText());
    observer.observe(leftPanel, { attributes: true, attributeFilter: ['class'] });
  }

window.onload = () => {
  updateClock();
  fitClockAndDate();
  if (document.fonts && document.fonts.ready) document.fonts.ready.then(fitClockAndDate);
  buildCalendar();
  loadWeather();
  initSettingsOverlay();

  // Weather tile: the bottom line takes turns every 8 seconds.
  setInterval(function () { rotateWx(false); }, 8000);

  // Rebuild calendar shortly after load to catch timezone sync
  setTimeout(buildCalendar, 5000);
};

  setInterval(loadWeather, 300000);
</script>
</head>
<body class="$BODY_CLASS">
  <div class="panel left" id="left-panel">
    <iframe id="left-iframe" class="left-iframe" src="$FRAME_URL" sandbox="allow-same-origin allow-scripts allow-forms allow-popups"></iframe>

    <!-- Floating Settings overlay (appears to be part of Material Skin) -->
    <div id="settings-overlay" aria-hidden="false">
      <div id="settings-button" role="button" aria-haspopup="true" aria-expanded="false" title="Settings">
        <span class="gear" aria-hidden="true"></span>
        <span>Settings</span>
      </div>
      <div id="settings-menu" role="menu" aria-label="PiSondra settings">
        <div class="menu-bar">
          <div class="menu-back" id="settings-back" role="button" title="Back"></div>
          <div class="menu-heading">PiSondra</div>
        </div>
        <div class="menu-body">
          <div class="menu-section">Screen</div>
        <div class="item" id="settings-fullscreen" role="menuitem"><div class="item-text"><div class="item-title">Fullscreen</div><div class="item-sub">Let Material fill the whole screen.</div></div><span class="msk-switch"></span></div>
          <div class="menu-section">Addons</div>
        <div class="item" id="settings-addons" role="menuitem"><div class="item-text"><div class="item-title">Addons</div><div class="item-sub">Install, reinstall or remove addons.</div></div></div>
        <!-- future items can be added here -->
          <div class="menu-section">Power</div>
        <div class="item" id="settings-reboot" role="menuitem"><div class="item-text"><div class="item-title">Reboot</div><div class="item-sub">Restart the Pi.</div></div></div>
        <div class="item" id="settings-shutdown" role="menuitem"><div class="item-text"><div class="item-title">Shutdown</div><div class="item-sub">Turn the Pi off safely.</div></div></div>
        </div>
      </div>
    </div>
  </div>

  <div class="right">
    <div class="top panel">
      <div class="clockbox">
        <div id="clock" class="clock"></div>
        <div id="date" class="date"></div>
      </div>
      <div id="wx-tile" class="wx-tile">
        <img id="wx-icon" alt="">
        <div id="wx-temp" class="wx-temp"></div>
        <div id="wx-cond" class="wx-cond"></div>
        <div id="wx-more" class="wx-more">
          <div id="wx-more-label" class="wx-more-label"></div>
          <div id="wx-more-value" class="wx-more-value"></div>
        </div>
      </div>
      <div id="calendar" class="calendar"></div>
    </div>
    <div id="weather" class="panel">
      <div id="current">
        <div id="city">Loading...</div>
        <img id="icon" alt="weather icon" src="">
        <div id="today-summary">Loading...</div>
      </div>
      <div class="weather-right">
        <div id="forecast" class="forecast-sentence">Loading outlook...</div>
      </div>
    </div>
  </div>
  <script src="addons/addons-manager-config.js"></script>
  <script src="addons/addons-manager.js"></script>
</body>
</html>
EOF

# Put the remembered addon lines back.
if [ -s "$KEEP_SCRIPTS" ] || [ -s "$KEEP_ITEMS" ]; then
  awk -v items="$KEEP_ITEMS" -v scripts="$KEEP_SCRIPTS" '
    /future items can be added here/ { while ((getline l < items) > 0) print l }
    /<\/body>/ && !done { while ((getline l < scripts) > 0) print l; done = 1 }
    { print }' "$USER_HOME/kiosk-wrapper.html" > "$USER_HOME/kiosk-wrapper.html.new"
  mv "$USER_HOME/kiosk-wrapper.html.new" "$USER_HOME/kiosk-wrapper.html"
  echo "✅ Kept $(wc -l < "$KEEP_SCRIPTS") addon script line(s) and $(wc -l < "$KEEP_ITEMS") extra Settings item(s) in the kiosk page."
fi
rm -f "$KEEP_SCRIPTS" "$KEEP_ITEMS"

# Shared tab strip, loaded before any addon (does nothing until an addon adds a tab).
KIOSK_HOME="$USER_HOME" ensure_kiosk_tabs

# start-kiosk script
cat <<'EOF' > "$USER_HOME/start-kiosk.sh"
#!/bin/bash
sleep 5
# Browser profile in the home folder, so it survives restarts (Games high
# scores and anything else the page remembers). /tmp is emptied at boot.
PROFILE="$HOME/.config/kiosk-profile"
mkdir -p "$PROFILE"
# After a power cut Chromium thinks it crashed and can offer to "restore
# pages". Mark the last exit as clean so the kiosk always opens normally.
PREFS="$PROFILE/Default/Preferences"
if [ -f "$PREFS" ]; then
  sed -i 's/"exited_cleanly":false/"exited_cleanly":true/; s/"exit_type":"[^"]*"/"exit_type":"Normal"/' "$PREFS"
fi
chromium \
  --noerrdialogs \
  --disable-infobars \
  --kiosk "file://$HOME/kiosk-wrapper.html" \
  --force-device-scale-factor=1.0 \
  --ozone-platform=wayland \
  --user-data-dir="$PROFILE" \
  --disk-cache-size=52428800 \
  --no-first-run \
  --no-default-browser-check \
  --disable-session-crashed-bubble \
  --disable-features=AutofillServerCommunication,TranslateUI \
  --password-store=basic \
  --enable-gpu-rasterization \
  --use-gl=egl \
  --ignore-gpu-blocklist \
  --enable-features=VaapiVideoDecoder \
  --disable-audio-output \
  --autoplay-policy=no-user-gesture-required
EOF
# --disable-audio-output: the browser never plays sound out loud here
# (Squeezelite does), but the Vis meters run the music feed through the
# browser's audio engine to measure it. Without this, that engine plays into
# PipeWire's default output, which is often the same USB DAC Squeezelite holds
# exclusively, so it stalls and the meters sit on "Waiting for signal". With
# it, Chromium uses its built-in silent output, which always keeps time.

sed -i "s/--force-device-scale-factor=1.0/--force-device-scale-factor=$ZOOM_LEVEL/" "$USER_HOME/start-kiosk.sh"
chmod +x "$USER_HOME/start-kiosk.sh"

mkdir -p "$USER_HOME/.config/labwc"
AUTOSTART_FILE="$USER_HOME/.config/labwc/autostart"
touch "$AUTOSTART_FILE"
grep -qxF "$USER_HOME/start-kiosk.sh &" "$AUTOSTART_FILE" || echo "$USER_HOME/start-kiosk.sh &" >> "$AUTOSTART_FILE"

###############################################
# HIDE THE POINTER AFTER 5 SECONDS OF NO MOVEMENT
#   labwc's HideCursor action hides the pointer until the mouse next moves
#   (or the screen is touched), but labwc only runs it from a keyboard
#   shortcut. So: add an Alt+Super+H shortcut for it, and have swayidle
#   "press" that shortcut with wtype after 5 s of no input. Done by labwc,
#   so it works over the Material Skin panel too.
###############################################
RC_FILE="$USER_HOME/.config/labwc/rc.xml"
if [ ! -f "$RC_FILE" ]; then
  if [ -f /etc/xdg/labwc/rc.xml ]; then
    cp /etc/xdg/labwc/rc.xml "$RC_FILE"        # start from the system settings
  else
    printf '<?xml version="1.0"?>\n<labwc_config>\n</labwc_config>\n' > "$RC_FILE"
  fi
fi
python3 - "$RC_FILE" <<'PYEOF'
import re, sys
p = sys.argv[1]; s = open(p, encoding="utf-8").read()
if "HideCursor" in s:
    sys.exit(0)                                   # already set up
bind = ('\n    <keybind key="A-W-h">\n      <action name="HideCursor" />\n'
        '      <action name="WarpCursor" x="-1" y="-1" />\n    </keybind>')
m = re.search(r"<keyboard\b[^>]*>", s)
if m:
    # Defining any shortcut makes labwc drop its built-in ones unless
    # <default /> is present, so keep those.
    extra = "" if "<keybind" in s or "<default" in s else "\n    <default />"
    s = s[:m.end()] + extra + bind + s[m.end():]
else:
    root = re.search(r"</(labwc_config|openbox_config)>\s*$", s)
    if not root:
        print("⚠️  Couldn't add the pointer shortcut to labwc's rc.xml (unexpected layout).")
        sys.exit(0)
    s = s[:root.start()] + "  <keyboard>\n    <default />" + bind + "\n  </keyboard>\n" + s[root.start():]
open(p, "w", encoding="utf-8").write(s)
PYEOF
HIDE_LINE="swayidle -w timeout 5 'wtype -M alt -M logo h -m logo -m alt' &"
grep -qxF "$HIDE_LINE" "$AUTOSTART_FILE" || echo "$HIDE_LINE" >> "$AUTOSTART_FILE"
# Leftovers from hide-pointer-test.sh: its change is now the permanent one.
rm -f "$USER_HOME/.config/labwc/rc.xml.before-pointer-test" "$USER_HOME/.config/labwc/.no-rc-before-pointer-test"
echo "✅ The pointer hides after 5 seconds without movement."

sudo bash -c 'cat > /usr/share/xsessions/labwc.desktop <<EOF
[Desktop Entry]
Name=Labwc
Exec=labwc
Type=Application
EOF'

sudo mkdir -p /etc/systemd/system/getty@tty1.service.d
sudo bash -c "cat > /etc/systemd/system/getty@tty1.service.d/autologin.conf <<EOF
[Service]
ExecStart=
ExecStart=-/sbin/agetty --autologin $USER --noclear %I \$TERM
EOF"

BASH_PROFILE="$USER_HOME/.bash_profile"
if ! grep -qxF '[[ -z $DISPLAY && $XDG_VTNR -eq 1 ]] && exec labwc' "$BASH_PROFILE" 2>/dev/null; then
  echo '[[ -z $DISPLAY && $XDG_VTNR -eq 1 ]] && exec labwc' >> "$BASH_PROFILE"
fi

sudo chown -R "$USER:$USER" \
  "$USER_HOME/.config" \
  "$USER_HOME/start-kiosk.sh" \
  "$BASH_PROFILE" \
  "$USER_HOME/kiosk-wrapper.html" \
  "$USER_HOME/.local/bin/kiosk-control-server.py"

if [ "$QUALITY_CHOICE" = "2" ]; then QUALITY_NAME="Best (bit-perfect)"; else QUALITY_NAME="Standard"; fi
echo ""
echo "✅ PiSondra is set up."
echo "   Player:         $PLAYER_NAME, on $AUDIO_DEVICE — $QUALITY_NAME"
echo "   Music server:   $LMS_HOST:$LMS_PORT"
echo "   Kiosk shows:    $SERVER_URL"
echo "   At power-on:    logs in as '$USER' and opens the kiosk by itself"
if [ -n "$BODY_CLASS" ]; then
  echo "   PiSondra menu:  Material's menu ▸ Application settings (or hold a finger on the clock)"
else
  echo "   PiSondra menu:  the Settings button at the top left (or hold a finger on the clock)"
fi
echo "   Addons:         PiSondra menu ▸ Addons, or bash ~/pisondra/install-addons.sh"
echo "   Your answers:   saved — run this again to change any of them"
echo "   (Squeezelite options: $AUDIO_OPTS · MAC $RAND_MAC)"
echo ""
echo "   Weather icons by Eyerex. Script by Eyerex, with a lot of help from Microsoft Copilot."
echo ""

read -p "Restart now to start the kiosk? (y/n): " REBOOT
if [[ "$REBOOT" =~ ^[Yy]$ ]]; then
  sudo reboot
else
  echo "The kiosk starts at the next restart (sudo reboot) whenever you're ready."
fi