#!/bin/bash
# ---------------------------------------------------------------------------
# kiosk-common.sh — shared helpers for the kiosk installers.
# Not run on its own: install-kiosk.sh and the addon helpers load it with
#   . kiosk-common.sh
# ---------------------------------------------------------------------------

KIOSK_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# ensure_kiosk_tabs
#   Installs the shared tab strip (kiosk-tabs.js) into ~/addons and makes
#   sure the kiosk page loads it BEFORE any addon script. Safe to run any
#   number of times. KIOSK_HOME can point somewhere other than $HOME.
ensure_kiosk_tabs() {
  local home="${KIOSK_HOME:-$HOME}"
  local html="$home/kiosk-wrapper.html" dest="$home/addons/kiosk-tabs.js"

  mkdir -p "$home/addons"
  if [ -f "$KIOSK_DIR/kiosk-tabs.js" ]; then
    cp -f "$KIOSK_DIR/kiosk-tabs.js" "$dest"
  elif [ ! -f "$dest" ]; then
    echo "❌ kiosk-tabs.js is missing — keep it in the PiSondra folder next to this script."
    return 1
  fi

  [ -f "$html" ] || return 0
  if ! grep -q 'addons/kiosk-tabs.js' "$html"; then
    # Insert just before the first addon script (or </body> if there are none).
    awk '!done && (/<script src="addons\// || /<\/body>/) {
           print "  <script src=\"addons/kiosk-tabs.js\"></script>"; done = 1 }
         { print }' "$html" > "$html.new" && mv "$html.new" "$html"
    echo "✅ Shared tab strip (kiosk-tabs.js) added to the kiosk page."
  fi
  return 0
}

# kiosk_apt_update
#   Refreshes the package lists unless that was done in the last hour, so
#   installing several addons in a row doesn't wait for it every time.
KIOSK_APT_STAMP="${KIOSK_APT_STAMP:-/tmp/.kiosk-apt-updated}"
kiosk_apt_update() {
  if [ -n "$(find "$KIOSK_APT_STAMP" -mmin -60 2>/dev/null)" ]; then
    echo "Package lists were refreshed in the last hour — skipping apt update."
    return 0
  fi
  sudo apt update -y && touch "$KIOSK_APT_STAMP"
}

# kiosk_apt_install pkg...
#   Installs only the packages that aren't there yet (and refreshes the
#   package lists only if something is actually missing).
kiosk_apt_install() {
  local missing=() p
  for p in "$@"; do
    dpkg-query -W -f='${Status}' "$p" 2>/dev/null | grep -q 'install ok installed' || missing+=("$p")
  done
  if [ "${#missing[@]}" -eq 0 ]; then
    echo "Already installed: $*"
    return 0
  fi
  kiosk_apt_update
  sudo apt install -y "${missing[@]}"
}

# kiosk_sync_scripts
#   Keeps a root-owned copy of the kiosk scripts in /opt/kiosk. The
#   Settings ▸ Addons popup only ever runs scripts from there, so nothing
#   the kiosk page (or anything else in the browser) sends can change them.
#   Does nothing when already running from /opt/kiosk.
KIOSK_OPT="${KIOSK_OPT:-/opt/kiosk}"
kiosk_sync_scripts() {
  [ "$KIOSK_DIR" = "$KIOSK_OPT" ] && return 0
  sudo mkdir -p "$KIOSK_OPT"
  sudo cp -f "$KIOSK_DIR"/*.sh "$KIOSK_DIR"/*.js "$KIOSK_DIR"/*.py "$KIOSK_DIR"/addons.list "$KIOSK_OPT"/
  sudo chown -R root:root "$KIOSK_OPT"
  sudo chmod 755 "$KIOSK_OPT" "$KIOSK_OPT"/*.sh "$KIOSK_OPT"/*.py
  sudo chmod 644 "$KIOSK_OPT"/*.js "$KIOSK_OPT"/addons.list
}
