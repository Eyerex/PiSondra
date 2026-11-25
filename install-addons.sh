#!/bin/bash
# ---------------------------------------------------------------------------
# install-addons.sh  —  PiSondra addon menu
#
# Lives in the PiSondra folder. After installing PiSondra itself, run over SSH:
#   bash ~/pisondra/install-addons.sh
#
# Pick what you want, answer the server question once (only if a music addon
# is chosen), and reboot once at the end. Pure bash — no extra packages.
# ---------------------------------------------------------------------------
set -uo pipefail   # not -e: survive an addon failing so we can carry on

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ADDON_DIR="$HOME/addons"
KIOSK_HTML="$HOME/kiosk-wrapper.html"
LMS_CONF="$ADDON_DIR/tape-lms.conf"
TAB_LIMIT=5

# --- addon registry: read from addons.list (shared with the Settings popup) ---
REGISTRY="$SCRIPT_DIR/addons.list"
if [ ! -f "$REGISTRY" ]; then
  echo "  addons.list is missing from $SCRIPT_DIR — copy the whole PiSondra folder."
  exit 1
fi
IDS=(); SCRIPTS=(); LABELS=(); NEEDS_LMS=(); MARKERS=(); ADDS_TAB=()
while IFS='|' read -r r_id r_script r_label r_lms r_marker r_tab _r_reboot _r_desc; do
  [[ -z "$r_id" || "$r_id" == \#* ]] && continue
  IDS+=("$r_id"); SCRIPTS+=("$r_script"); LABELS+=("$r_label")
  NEEDS_LMS+=("$r_lms"); MARKERS+=("$r_marker"); ADDS_TAB+=("$r_tab")
done < "$REGISTRY"
COUNT=${#IDS[@]}

is_installed() { [ -f "$ADDON_DIR/${MARKERS[$1]}" ]; }

echo ""
echo "  PiSondra addons"
echo "  ---------------"

# --- precondition: the base kiosk must already be set up ------------------
if [ ! -f "$KIOSK_HTML" ]; then
  echo ""
  echo "  Couldn't find the kiosk page at:"
  echo "      $KIOSK_HTML"
  echo ""
  echo "  These addons attach to your existing kiosk, so the base setup"
  echo "  (with kiosk-wrapper.html in your home folder) needs to be in place"
  echo "  first. Set that up, then run this again."
  echo ""
  exit 1
fi
mkdir -p "$ADDON_DIR"

# Keep the on-screen installer's copy (/opt/kiosk) in step with this folder.
# shellcheck source=kiosk-common.sh
. "$SCRIPT_DIR/kiosk-common.sh"
if [ -d "$KIOSK_OPT" ]; then kiosk_sync_scripts || true; fi

# --- show the menu --------------------------------------------------------
echo ""
echo "  Choose what to install. Anything you already have is marked."
echo ""
for ((i=0; i<COUNT; i++)); do
  tag=""; is_installed "$i" && tag="   [already installed]"
  printf "   %d) %-24s%s\n" "$((i+1))" "${LABELS[$i]}" "$tag"
done
echo ""
echo "  Type the numbers you want, separated by spaces (e.g. 1 3 4), or q to quit."
echo ""
read -rp "  Your choice: " REPLY_LINE

case "$REPLY_LINE" in
  q|Q|"") echo ""; echo "  Nothing selected. Bye."; echo ""; exit 0 ;;
esac

# --- parse + validate -----------------------------------------------------
SELECTED=()
for tok in $REPLY_LINE; do
  if ! [[ "$tok" =~ ^[0-9]+$ ]] || (( tok < 1 || tok > COUNT )); then
    echo ""
    echo "  '$tok' isn't one of the numbers above. Nothing installed — run again."
    exit 1
  fi
  idx=$((tok-1))
  dup=0; for s in "${SELECTED[@]:-}"; do [ "$s" = "$idx" ] && dup=1; done
  [ "$dup" -eq 0 ] && SELECTED+=("$idx")
done

# --- read the selection back so you can see exactly what will happen ------
echo ""
echo "  You chose:"
for i in "${SELECTED[@]}"; do
  note=""; is_installed "$i" && note="  (already installed — will reinstall)"
  echo "    - ${LABELS[$i]}${note}"
done
echo ""
read -rp "  Go ahead with these? (y/n): " PROCEED
case "$PROCEED" in [Yy]*) ;; *) echo "  Okay — nothing installed."; exit 0 ;; esac

# --- friendly tab-space nudge (counts what you'd end up with) -------------
# Only addons that add a tab count toward the strip (Bluetooth lives in
# the settings menu, so it never takes tab space).
planned=0
for ((i=0; i<COUNT; i++)); do
  [ "${ADDS_TAB[$i]}" = "yes" ] || continue
  keep=0; is_installed "$i" && keep=1
  for s in "${SELECTED[@]}"; do [ "$s" = "$i" ] && keep=1; done
  planned=$((planned+keep))
done
if (( planned > TAB_LIMIT )); then
  echo ""
  echo "  Heads up: that would leave you with $planned tabs, and the strip only"
  echo "  fits about $TAB_LIMIT comfortably. It'll still work, just gets cramped."
  read -rp "  Continue anyway? (y/n): " GO
  case "$GO" in [Yy]*) ;; *) echo "  Okay — nothing installed."; exit 0 ;; esac
fi

# --- music server: ask once, or confirm what's on file --------------------
server_used=""
need_lms=0
for i in "${SELECTED[@]}"; do [ "${NEEDS_LMS[$i]}" = "yes" ] && need_lms=1; done

if [ "$need_lms" -eq 1 ]; then
  echo ""
  if [ -f "$LMS_CONF" ]; then
    # Something's on file from a previous run — show it and confirm once.
    LMS_HOST=""; LMS_PORT=""; source "$LMS_CONF" 2>/dev/null
    saved_host="${LMS_HOST:-localhost}"; saved_port="${LMS_PORT:-9000}"
    echo "  Your music server is already saved as: ${saved_host}:${saved_port}"
    read -rp "  Still using this one? Press Enter to keep it, or type a new address: " IN_HOST
    if [ -z "$IN_HOST" ]; then
      LMS_HOST="$saved_host"; LMS_PORT="$saved_port"
      echo "  Keeping ${LMS_HOST}:${LMS_PORT}."
    else
      LMS_HOST="${IN_HOST#http://}"; LMS_HOST="${LMS_HOST#https://}"; LMS_HOST="${LMS_HOST%/}"
      read -rp "  Port [${saved_port}]: " IN_PORT
      LMS_PORT="${IN_PORT:-$saved_port}"
      printf 'LMS_HOST="%s"\nLMS_PORT="%s"\n' "$LMS_HOST" "$LMS_PORT" > "$LMS_CONF"
      echo "  Updated to ${LMS_HOST}:${LMS_PORT}."
    fi
  else
    # First time — nothing saved yet.
    echo "  One of your picks needs your music server (LMS)."
    echo "  Enter it once here and the music addons won't ask again."
    echo ""
    read -rp "  LMS server address [localhost]: " IN_HOST
    read -rp "  LMS server port    [9000]: " IN_PORT
    LMS_HOST="${IN_HOST:-localhost}"
    LMS_HOST="${LMS_HOST#http://}"; LMS_HOST="${LMS_HOST#https://}"; LMS_HOST="${LMS_HOST%/}"
    LMS_PORT="${IN_PORT:-9000}"
    printf 'LMS_HOST="%s"\nLMS_PORT="%s"\n' "$LMS_HOST" "$LMS_PORT" > "$LMS_CONF"
    echo "  Saved ${LMS_HOST}:${LMS_PORT}."
  fi
  server_used="${LMS_HOST}:${LMS_PORT}"
fi

# --- run each chosen addon ------------------------------------------------
# KIOSK_MENU tells each addon: the menu already handled the shared server and
# will handle the reboot, so stay quiet about both.
export KIOSK_MENU=1
total=${#SELECTED[@]}
n=0
DONE_OK=(); DONE_FAIL=()

for i in "${SELECTED[@]}"; do
  n=$((n+1))
  script="$SCRIPT_DIR/${SCRIPTS[$i]}"
  echo ""
  echo "  ==============================================="
  echo "   Installing ${n} of ${total}:  ${LABELS[$i]}"
  echo "  ==============================================="
  if [ ! -f "$script" ]; then
    echo "  Missing script: ${SCRIPTS[$i]} — skipping."
    DONE_FAIL+=("${LABELS[$i]}")
    continue
  fi
  if bash "$script"; then
    DONE_OK+=("${LABELS[$i]}")
  else
    echo ""
    echo "  ${LABELS[$i]} didn't finish cleanly (see messages above)."
    DONE_FAIL+=("${LABELS[$i]}")
    read -rp "  Carry on with the rest? (y/n): " CONT
    case "$CONT" in [Yy]*) ;; *) break ;; esac
  fi
done

# --- plain summary of what happened ---------------------------------------
echo ""
echo "  ==============================================="
echo "   Summary"
echo "  ==============================================="
if [ "${#DONE_OK[@]}" -gt 0 ]; then
  echo "   Installed:  $(IFS=,; echo "${DONE_OK[*]}" | sed 's/,/, /g')"
fi
if [ "${#DONE_FAIL[@]}" -gt 0 ]; then
  echo "   Had trouble: $(IFS=,; echo "${DONE_FAIL[*]}" | sed 's/,/, /g')"
fi
[ -n "$server_used" ] && echo "   Music server used: $server_used"
echo ""

# --- one reboot at the end ------------------------------------------------
echo "  A reboot brings the new addons up cleanly on the kiosk."
read -rp "  Reboot now? (y/n): " DO_REBOOT
case "$DO_REBOOT" in
  [Yy]*) echo "  Rebooting…"; sudo reboot ;;
  *)     echo "  Skipped. Reboot (or refresh the kiosk page) whenever you're ready." ;;
esac
echo ""
