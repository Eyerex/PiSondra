#!/bin/bash
# ---------------------------------------------------------------------------
# uninstall-addon.sh <id> — remove one kiosk addon cleanly.
#
# Used by the Remove button in Settings ▸ Addons, and works over SSH too:
#     bash ~/pisondra/uninstall-addon.sh bus
# Ids: nowplaying tape spectrum bus games football bluetooth screensaver (see addons.list)
#
# Takes out the addon's tab / menu item, its files in ~/addons and its
# background service, and undoes any change it made to Squeezelite. Your
# other addons and your saved settings are kept. Safe to run twice.
# Packages an addon installed (e.g. PipeWire for Bluetooth) are left in place.
# ---------------------------------------------------------------------------
set -uo pipefail

ID="${1:-}"
HOME_DIR="${KIOSK_HOME:-$HOME}"
ADDON_DIR="$HOME_DIR/addons"
KIOSK_HTML="$HOME_DIR/kiosk-wrapper.html"
ETC="${KIOSK_ETC:-/etc}"                       # (overridable for testing)
LOCAL_BIN="${KIOSK_LOCAL_BIN:-/usr/local/bin}"
SQ_CONF="$ETC/squeezelite.conf"
CHANGED_SERVICES=0

# ── building blocks ────────────────────────────────────────────────────────
drop_files() {            # files inside ~/addons
  local f
  for f in "$@"; do
    if [ -e "$ADDON_DIR/$f" ]; then rm -f "$ADDON_DIR/$f"; echo "  removed ~/addons/$f"; fi
  done
}

drop_page_lines() {       # any kiosk-page line containing one of these texts
  local p
  [ -f "$KIOSK_HTML" ] || return 0
  for p in "$@"; do
    if grep -qF "$p" "$KIOSK_HTML"; then
      grep -vF "$p" "$KIOSK_HTML" > "$KIOSK_HTML.new" && mv "$KIOSK_HTML.new" "$KIOSK_HTML"
      echo "  removed from the kiosk page: $p"
    fi
  done
}

drop_service() {          # stop, disable and delete a systemd service
  local s
  for s in "$@"; do
    if [ -f "$ETC/systemd/system/$s.service" ]; then
      sudo systemctl disable --now "$s" >/dev/null 2>&1 || true
      sudo rm -f "$ETC/systemd/system/$s.service"
      echo "  stopped and removed service: $s"
      CHANGED_SERVICES=1
    fi
  done
}

# ── one block per addon (mirrors what each *-helper.sh installs) ───────────
case "$ID" in
  nowplaying)
    echo "Removing Now Playing…"
    drop_page_lines 'src="addons/nowplaying-config.js' 'src="addons/nowplaying-addon.js'
    drop_service lms-proxy
    drop_files nowplaying-addon.js nowplaying-config.js lms-proxy.py lms-proxy.conf
    ;;

  tape)
    echo "Removing Tape Deck…"
    drop_page_lines 'src="addons/tape-config.js' 'src="addons/tape-addon.js'
    drop_service tape-analysis
    drop_files tape-addon.js tape-config.js tape-analysis-server.py
    ;;

  spectrum)
    echo "Removing Spectrum / Visualiser…"
    drop_page_lines 'src="addons/spectrum-config.js' 'src="addons/spectrum-addon.js'
    drop_service spectrum-stream
    drop_files spectrum-addon.js spectrum-config.js spectrum-stream-proxy.py
    # Undo Squeezelite's visualiser output (-v) that Spectrum switched on.
    if [ -f "$SQ_CONF" ] && grep -qE '^SQUEEZELITE_OPTS=".*(^| )-v( |")' "$SQ_CONF"; then
      sudo sed -i -E 's/^(SQUEEZELITE_OPTS=".*) -v( |")/\1\2/' "$SQ_CONF"
      sudo systemctl restart squeezelite || true
      echo "  switched off Squeezelite's visualiser output (-v) and restarted it"
    fi
    ;;

  bus)
    echo "Removing TfL Bus Arrivals…"
    drop_page_lines 'src="addons/bus-config.js' 'src="addons/bus-addon.js'
    drop_files bus-addon.js bus-config.js
    ;;

  games)
    echo "Removing Games…"
    drop_page_lines 'src="addons/games-addon.js'
    drop_files games-addon.js
    ;;

  football)
    echo "Removing Football Scores…"
    drop_page_lines 'src="addons/football-config.js' 'src="addons/football-addon.js'
    drop_service football-proxy
    drop_files football-addon.js football-config.js football-proxy.py football.conf
    ;;

  bluetooth)
    echo "Removing Bluetooth Speaker…"
    drop_page_lines 'src="addons/bluetooth-addon.js' 'id="settings-bluetooth"'
    drop_service bt-control bt-watchdog
    drop_files bluetooth-addon.js bt-control-server.py bt-watchdog.sh bluetooth.conf \
               audio-output.conf .bt-vol-initialised
    sudo rm -f "$ETC/sudoers.d/kiosk-bt-squeezelite" \
               "$ETC/wireplumber/wireplumber.conf.d/80-kiosk-bt-roles.conf" \
               "$ETC/wireplumber/wireplumber.conf.d/81-kiosk-bt-quantum.conf"

    # Put Squeezelite back the way install-kiosk.sh sets it up: straight to the
    # wired DAC with a fixed -o, run by its own service (not via PipeWire).
    if [ -x "$LOCAL_BIN/squeezelite-start" ]; then
      DAC_DEV="$(cat "$HOME_DIR/.squeezelite-wired-card" 2>/dev/null || true)"
      if [ -z "$DAC_DEV" ] || [ "$DAC_DEV" = "default" ]; then
        SAVED_AUDIO_DEVICE=""
        # shellcheck disable=SC1091
        [ -f "$ADDON_DIR/kiosk.conf" ] && . "$ADDON_DIR/kiosk.conf"
        DAC_DEV="$SAVED_AUDIO_DEVICE"
      fi
      if [ -z "$DAC_DEV" ]; then
        DAC_DEV="$(aplay -L 2>/dev/null | grep -oE '^plughw:CARD=[^,]+,DEV=[0-9]+' | head -1)"
      fi
      if [ -z "$DAC_DEV" ]; then
        echo "❌ Couldn't work out which wired output to go back to."
        echo "   Re-run install-kiosk.sh to set up the audio again."
        exit 1
      fi
      if [ -f "$SQ_CONF" ] && ! grep -qE '^SQUEEZELITE_OPTS=".*(^| |")-o ' "$SQ_CONF"; then
        sudo sed -i -E "s|^SQUEEZELITE_OPTS=\"|SQUEEZELITE_OPTS=\"-o $DAC_DEV |" "$SQ_CONF"
      fi
      # Same unit install-kiosk.sh writes.
      sudo tee "$ETC/systemd/system/squeezelite.service" >/dev/null <<'EOF'
[Unit]
Description=Squeezelite Player
After=sound.target
[Service]
Type=simple
LimitRTPRIO=99
LimitMEMLOCK=infinity
EnvironmentFile=/etc/squeezelite.conf
ExecStartPre=/bin/sleep 5
ExecStart=/usr/bin/squeezelite $SQUEEZELITE_OPTS
Restart=on-failure
RestartSec=5
[Install]
WantedBy=multi-user.target
EOF
      sudo rm -f "$LOCAL_BIN/squeezelite-start" "$LOCAL_BIN/squeezelite-pick-output"
      rm -f "$HOME_DIR/.squeezelite-wired-card"
      sudo systemctl daemon-reload
      sudo systemctl restart squeezelite || true
      echo "  Squeezelite is back on the wired output: $DAC_DEV"
    fi
    echo "  (Paired speakers and the Bluetooth/PipeWire packages are left in place.)"
    ;;

  screensaver)
    echo "Removing Screensaver…"
    drop_page_lines 'src="addons/screensaver-config.js' 'src="addons/screensaver-addon.js' 'id="settings-screensaver"'
    drop_service screensaver-server
    drop_files screensaver-addon.js screensaver-config.js screensaver-server.py
    ;;

  ""|-h|--help)
    echo "Usage: bash uninstall-addon.sh <id>"
    echo "Ids: nowplaying tape spectrum bus games football bluetooth screensaver"
    exit 1
    ;;

  *)
    echo "❌ Unknown addon: $ID"
    exit 1
    ;;
esac

[ "$CHANGED_SERVICES" -eq 1 ] && sudo systemctl daemon-reload
echo "✅ Done. Refresh the kiosk page (or it reloads itself from PiSondra ▸ Addons)."
exit 0
