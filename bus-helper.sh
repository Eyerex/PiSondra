#!/bin/bash
set -euo pipefail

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

echo ""
echo "🚌 Installing TfL Bus Arrivals addon (tabs-aware, no scroll, 3-card layout)"
echo ""

mkdir -p "$ADDON_DIR"

if [ ! -f "$KIOSK_HTML" ]; then
  echo "❌ kiosk-wrapper.html not found in $HOME"
  echo "   Make sure kiosk-wrapper.html is in your home folder, then re-run."
  exit 1
fi

# --------------- DEPENDENCY CHECK ---------------
echo ""
echo "Checking required packages (jq, curl)..."

if ! command -v jq >/dev/null 2>&1 || ! command -v curl >/dev/null 2>&1; then
  echo "Some required packages are missing. Installing jq and curl..."
  kiosk_apt_update
  sudo apt install -y jq curl
else
  echo "All required packages already installed."
fi

# --------------- TFL HELPERS ---------------

# Get basic route info, including routeSections with directions & destinations
fetch_route_info() {
  local route="$1"
  curl -s "https://api.tfl.gov.uk/Line/${route}/Route"
}

# Get ordered stop sequence for route + direction
fetch_route_sequence() {
  local route="$1"
  local direction="$2" # inbound or outbound
  curl -s "https://api.tfl.gov.uk/Line/${route}/Route/Sequence/${direction}"
}

# From /Line/{route}/Route, extract inbound/outbound destination names
extract_directions_from_route_info() {
  jq -r '
    .routeSections[]
    | "\(.direction)|\(.originationName)|\(.destinationName)"
  '
}

# From Route/Sequence, extract stop id + name in order
extract_stops_from_sequence() {
  jq -r '
    .stopPointSequences[]
    | .stopPoint[]
    | "\(.id)|\(.name)"
  '
}

# --------------- DIRECTION PICKER ---------------

pick_direction_with_destinations() {
  local route="$1"

  echo ""
  echo "Checking available directions for Route $route…"
  echo ""

  local info
  info=$(fetch_route_info "$route" || true)

  if [ -z "$info" ] || [ "$info" = "null" ]; then
    echo "❌ Could not fetch route info for $route"
    exit 1
  fi

  mapfile -t sections < <(echo "$info" | extract_directions_from_route_info)

  if [ "${#sections[@]}" -eq 0 ]; then
    echo "❌ No routeSections found for $route"
    exit 1
  fi

  local inbound_dest="" outbound_dest=""
  local inbound_orig="" outbound_orig=""

  for s in "${sections[@]}"; do
    dir=$(echo "$s" | cut -d'|' -f1)
    orig=$(echo "$s" | cut -d'|' -f2)
    dest=$(echo "$s" | cut -d'|' -f3)

    if [ "$dir" = "inbound" ] && [ -z "$inbound_dest" ]; then
      inbound_dest="$dest"
      inbound_orig="$orig"
    elif [ "$dir" = "outbound" ] && [ -z "$outbound_dest" ]; then
      outbound_dest="$dest"
      outbound_orig="$orig"
    fi
  done

  echo "Choose direction for Route $route:"
  echo ""

  local has_inbound=0 has_outbound=0

  if [ -n "$inbound_dest" ]; then
    echo "  1) Inbound   — from \"$inbound_orig\" to \"$inbound_dest\""
    has_inbound=1
  fi
  if [ -n "$outbound_dest" ]; then
    echo "  2) Outbound  — from \"$outbound_orig\" to \"$outbound_dest\""
    has_outbound=1
  fi

  echo ""

  local choice direction

  while true; do
    read -rp "Choose 1 or 2: " choice

    case "$choice" in
      1)
        if [ $has_inbound -eq 1 ]; then
          direction="inbound"
          DIR_LABEL="$inbound_dest"
          break
        else
          echo "Inbound not available for this route."
        fi
        ;;
      2)
        if [ $has_outbound -eq 1 ]; then
          direction="outbound"
          DIR_LABEL="$outbound_dest"
          break
        else
          echo "Outbound not available for this route."
        fi
        ;;
      *)
        echo "Invalid choice."
        ;;
    esac
  done

  PICKED_DIRECTION="$direction"
}

# --------------- STOP PICKER ---------------

pick_stop_for_route() {
  local route="$1"

  pick_direction_with_destinations "$route"
  local direction="$PICKED_DIRECTION"

  echo ""
  echo "Retrieving stop list for Route $route (towards $DIR_LABEL)…"
  echo ""

  local json
  json=$(fetch_route_sequence "$route" "$direction" || true)

  if [ -z "$json" ] || [ "$json" = "null" ]; then
    echo "❌ Could not fetch route sequence for $route ($direction)"
    exit 1
  fi

  mapfile -t stops < <(echo "$json" | extract_stops_from_sequence)

  if [ "${#stops[@]}" -eq 0 ]; then
    echo "❌ No stops found for $route ($direction)"
    exit 1
  fi

  echo "Available stops on this route:"
  echo ""

  local i
  for i in "${!stops[@]}"; do
    local name
    name=$(echo "${stops[$i]}" | cut -d'|' -f2)
    printf "%2d) %s\n" "$((i+1))" "$name"
  done

  echo ""
  local choice
  read -rp "Enter the number of your stop: " choice

  if ! [[ "$choice" =~ ^[0-9]+$ ]] || [ "$choice" -lt 1 ] || [ "$choice" -gt "${#stops[@]}" ]; then
    echo "❌ Invalid stop number"
    exit 1
  fi

  local selected="${stops[$((choice-1))]}"
  STOP_ID=$(echo "$selected" | cut -d'|' -f1)
  STOP_LABEL=$(echo "$selected" | cut -d'|' -f2)
  STOP_DIRECTION="$direction"

  echo ""
  echo "✔ Selected stop: $STOP_LABEL ($STOP_ID) — direction: $DIR_LABEL"
}

if [ -n "${BUS_STOPS:-}" ]; then
  # Stops chosen in the Addons popup, one per line: id|route|label|dirLabel|direction
  # (the first line is the main stop). The popup already looked them up on TfL.
  js_esc() { local s="${1//\\/\\\\}"; printf '%s' "${s//\"/\\\"}"; }
  NEARBY_JSON="["
  MAIN_STOP_ID_FINAL=""
  while IFS='|' read -r S_ID S_ROUTE S_LABEL S_DIR_LABEL S_DIRECTION; do
    [ -z "$S_ID" ] && continue
    if [ -z "$MAIN_STOP_ID_FINAL" ]; then
      MAIN_ROUTE="$S_ROUTE"
      MAIN_STOP_ID_FINAL="$S_ID"
      MAIN_STOP_LABEL_FINAL="$(js_esc "$S_LABEL")"
      MAIN_DIR_LABEL_FINAL="$(js_esc "$S_DIR_LABEL")"
      MAIN_DIRECTION_FINAL="$S_DIRECTION"
    else
      [ "$NEARBY_JSON" != "[" ] && NEARBY_JSON+=", "
      NEARBY_JSON+="{ id: \"$S_ID\", route: \"$S_ROUTE\", label: \"$(js_esc "$S_LABEL")\", dirLabel: \"$(js_esc "$S_DIR_LABEL")\" }"
    fi
    echo "✔ Route $S_ROUTE at $S_LABEL (towards $S_DIR_LABEL)"
  done <<< "$BUS_STOPS"
  NEARBY_JSON+="]"
  REFRESH="${BUS_REFRESH:-60}"
  if [ -z "$MAIN_STOP_ID_FINAL" ]; then
    echo "❌ No bus stops were given."
    exit 1
  fi
else

# --------------- FIRST ROUTE ---------------

echo ""
read -rp "Enter the bus route you want to display first (e.g. 50, 109, 468): " MAIN_ROUTE

if [ -z "$MAIN_ROUTE" ]; then
  echo "❌ Route cannot be empty"
  exit 1
fi

pick_stop_for_route "$MAIN_ROUTE"

MAIN_STOP_ID_FINAL="$STOP_ID"
MAIN_STOP_LABEL_FINAL="$STOP_LABEL"
MAIN_DIRECTION_FINAL="$STOP_DIRECTION"
MAIN_DIR_LABEL_FINAL="$DIR_LABEL"

# --------------- ADDITIONAL ROUTES ---------------

NEARBY_JSON="[]"
echo ""
read -rp "Would you like to add another bus route? (y/n): " ADD_NEARBY

if [[ "$ADD_NEARBY" =~ ^[Yy]$ ]]; then
  NEARBY_JSON="["
  FIRST=1

  while true; do
    echo ""
    read -rp "Enter another route number, or press Enter to finish: " EXTRA_ROUTE
    if [ -z "$EXTRA_ROUTE" ]; then
      break
    fi

    pick_stop_for_route "$EXTRA_ROUTE"

    SAFE_LABEL=${STOP_LABEL//\"/\\\"}
    SAFE_DIR_LABEL=${DIR_LABEL//\"/\\\"}

    if [ $FIRST -eq 0 ]; then
      NEARBY_JSON+=", "
    fi
    FIRST=0

    NEARBY_JSON+="{ id: \"$STOP_ID\", route: \"$EXTRA_ROUTE\", label: \"$SAFE_LABEL\", dirLabel: \"$SAFE_DIR_LABEL\" }"
  done

  NEARBY_JSON+="]"
fi

# --------------- REFRESH INTERVAL ---------------

echo ""
read -rp "Refresh interval in seconds (default 60): " REFRESH
if [ -z "${REFRESH:-}" ]; then
  REFRESH=60
fi

fi   # end of: answers from the popup / asked here

# --------------- CONFIG FILE ---------------

cat <<EOF > "$ADDON_DIR/bus-config.js"
window.BUS_ADDON = {
  enabled: true,
  refreshSeconds: $REFRESH,
  mainStop: {
    id: "$MAIN_STOP_ID_FINAL",
    route: "$MAIN_ROUTE",
    label: "$MAIN_STOP_LABEL_FINAL",
    dirLabel: "$MAIN_DIR_LABEL_FINAL"
  },
  nearbyStops: $NEARBY_JSON
};
EOF

echo "✅ Created $ADDON_DIR/bus-config.js"

# --------------- ADDON SCRIPT (BUS12 VERSION, UPDATED HEADER LOGIC) ---------------

cat <<'EOF' > "$ADDON_DIR/bus-addon.js"
(function () {
  const TFL_BASE = "https://api.tfl.gov.uk";
  const routeMetaCache = {};
  const routeStatusCache = {};

  // KioskTabs (the shared tab strip) comes from addons/kiosk-tabs.js, which the
  // kiosk page loads before this file.

  function init() {
    const panel = document.getElementById("weather");
    if (!panel) return;
    if (!window.BUS_ADDON || !window.BUS_ADDON.enabled) return;
    if (!window.KioskTabs) return;                 // tab framework not ready yet
    if (document.getElementById("fa-bus-addon-root")) return;

    const cfg = window.BUS_ADDON;
    const refreshMs = (cfg.refreshSeconds || 60) * 1000;

    // Root marker (also guards against double-init)
    const rootMarker = document.createElement("div");
    rootMarker.id = "fa-bus-addon-root";
    rootMarker.style.display = "none";
    panel.appendChild(rootMarker);

    // Register our own "Buses" tab + view through the shared KioskTabs
    // framework. KioskTabs owns the strip and the show/hide switching, so the
    // bus view is resolved exactly like every other addon's view.
    const busView = window.KioskTabs.register("bus", "Buses", "fa-bus-view");
    if (!busView) return;

    busView.innerHTML = `
      <div id="fa-bus-columns" class="fa-columns">
        <!-- Columns injected here -->
      </div>
    `;

    injectBusStylesIfNeeded();
    buildColumns();

    loadCycle();
    setInterval(loadCycle, refreshMs);
  }

  // (Tab/view wiring is handled entirely by the shared KioskTabs in addons/kiosk-tabs.js.)

  function injectBusStylesIfNeeded() {
    if (document.getElementById("fa-bus-addon-style")) return;
    const style = document.createElement("style");
    style.id = "fa-bus-addon-style";
    style.textContent = `
      #fa-tabs-vertical {
        position: absolute;
        top: 10px;
        left: 0;
        width: 30px;
        display: flex;
        flex-direction: column;
        gap: 8px;
        z-index: 20;
        padding: 4px;
      }

   /* Fix arrow alignment in the header */
       .fa-title .fa-arrow {
         position: relative;
         top: -3px;
      }

      .fa-tab-vertical {
        writing-mode: vertical-rl;
        transform: rotate(180deg);
        background: rgba(255,255,255,0.08);
        color: #ddd;
        padding: 10px 6px;
        border-radius: 8px;
        cursor: pointer;
        font-size: 13px;
        text-align: center;
        user-select: none;
      }

      .fa-tab-vertical.active {
        background: #3373bc;
        color: #fff;
      }

      .fa-view {
        display: none;
        height: 100%;
      }

      .fa-view.active {
        display: flex;
      }

      .fa-columns {
        display: flex;
        gap: 12px;
        width: 100%;
        height: 100%;
      }

      .fa-col {
        flex: 1;
        background: rgba(0,0,0,0.03);
        border-radius: 10px;
        padding: 10px;
        overflow: visible;
        scrollbar-width: none;
      }

      .fa-col::-webkit-scrollbar {
        display: none;
      }

      .fa-static {
        margin-bottom: 4px;
      }

      .fa-next-label {
        font-size: 11px;
        color: rgba(255,255,255,0.6);
        margin: 0 0 4px 0;
      }

      .fa-scrollbox {
        overflow: visible;
        height: auto;
      }

      .fa-title {
        font-weight: bold;
        margin-bottom: 6px;
      }

      .fa-card {
        padding: 6px 8px;
        border-radius: 6px;
        margin-bottom: 2px;
        background: rgba(255,255,255,0.06);
        font-size: 13px;
      }

      .fa-line {
        margin-bottom: 2px;
      }

      .fa-line-status {
        font-size: 12px;
        opacity: 0.85;
      }

      .fa-updated {
        margin-top: 4px;
        font-size: 11px;
        opacity: 0.7;
      }

      /* New stop-name / arrival / status styles */
      .fa-stop-name {
        font-weight: 700;
        background: #266ade;
        color: #fff;
        padding: 3px 8px;
        border-radius: 6px;
        display: inline-block;
        margin-bottom: 4px;
     }

      .fa-arrival {
        margin-bottom: 2px;
        font-size: 14px; 
      }

      .fa-status {
        font-size: 12px;
        opacity: 0.85;
      }
    `;
    document.head.appendChild(style);
  }

  // --------------- STOP LIST + COLUMNS ---------------
  function buildStopList(cfg) {
    const main = cfg.mainStop && cfg.mainStop.id ? [cfg.mainStop] : [];
    const nearby = Array.isArray(cfg.nearbyStops) ? cfg.nearbyStops : [];
    return [...main, ...nearby];
  }

  function buildColumns() {
    const cfg = window.BUS_ADDON;
    const stops = buildStopList(cfg);
    const container = document.getElementById("fa-bus-columns");
    if (!container) return;

    container.innerHTML = "";

    const count = stops.length || 1;
    const width = 100 / count;

    stops.forEach((stop, index) => {
      // Use stop.label as the initial visible text while loading cards
      const label = (stop && stop.label) ? stop.label : "Loading…";

      const col = document.createElement("div");
      col.className = "fa-col";
      col.style.width = width + "%";
      col.innerHTML = `
        <div class="fa-title" id="fa-col-title-${index}">
          ${label}
        </div>
        <div class="fa-static" id="fa-static-${index}">
          <!-- Pinned first arrival goes here -->
        </div>
        <div class="fa-next-label" id="fa-next-label-${index}">
          <!-- Next buses label (when applicable) -->
        </div>
        <div class="fa-scrollbox" id="fa-scroll-${index}">
          <div class="fa-list" id="fa-list-${index}">
            <div class="fa-card">Loading arrivals…</div>
          </div>
        </div>
        <div class="fa-updated" id="fa-updated-${index}"></div>
      `;
      container.appendChild(col);
    });
  }

  // --------------- LOAD CYCLE ---------------
  async function loadCycle() {
    const cfg = window.BUS_ADDON;
    if (!cfg || !cfg.mainStop || !cfg.mainStop.id) {
      renderDummy();
      return;
    }

    const stops = buildStopList(cfg);

    try {
      await Promise.all(
        stops.map((stop, index) => loadStopIntoColumn(stop, index))
      );
    } catch (e) {
      console.error("Bus addon error:", e);
      stops.forEach((_, index) => {
        renderError(`fa-list-${index}`, "Error loading arrivals");
      });
    }
  }

  async function loadStopIntoColumn(stop, index) {
    const listEl = document.getElementById(`fa-list-${index}`);
    if (!listEl || !stop || !stop.id) return;

    // Temporary message while fetching
    if (!listEl.dataset.initialized) {
      listEl.innerHTML = `<div class="fa-card">Loading arrivals…</div>`;
    }

    let arrivals = [];
    try {
      arrivals = await fetchArrivals(stop.id);
      arrivals.sort((a, b) => a.timeToStation - b.timeToStation);
    } catch (e) {
      console.error("Error loading stop", stop.id, e);
      listEl.innerHTML = `<div class="fa-card">Error loading arrivals</div>`;
      return;
    }

    // Filter by route (one route per column)
    if (stop.route && stop.route.trim().length > 0) {
      arrivals = arrivals.filter(a => (a.lineName || "").toString() === stop.route.toString());
    }

    // Cap to next 3 arrivals (1 static + next 2)
    arrivals = arrivals.slice(0, 3);

    const routeIds = [...new Set(arrivals.map(a => a.lineId || a.lineName))];
    await Promise.all(routeIds.map(id => ensureRouteMeta(id)));
    await Promise.all(routeIds.map(id => ensureRouteStatus(id)));

    updateStopLabel(index, stop, arrivals);
    renderStaticAndNext(stop, arrivals, index);

    listEl.dataset.initialized = "1";
  }

  // --------------- FETCH HELPERS ---------------
  async function fetchArrivals(stopId) {
    const url = `${TFL_BASE}/StopPoint/${encodeURIComponent(stopId)}/Arrivals`;
    const res = await fetch(url, { cache: "no-store" });
    if (!res.ok) throw new Error(`TfL arrivals error ${res.status}`);
    const json = await res.json();
    if (!Array.isArray(json)) return [];

    return json.map(item => ({
      lineId: item.lineId,
      lineName: item.lineName,
      destinationName: item.destinationName,
      timeToStation: item.timeToStation || 0,
      currentLocation: item.currentLocation,
      stationName: item.stationName,
      platformName: item.platformName,
      towards: item.towards
    }));
  }

  async function ensureRouteMeta(routeId) {
    if (!routeId) return;
    if (routeMetaCache[routeId]) return;

    try {
      const url = `${TFL_BASE}/Line/${encodeURIComponent(routeId)}/Route`;
      const res = await fetch(url, { cache: "force-cache" });
      if (!res.ok) throw new Error(`TfL route error ${res.status}`);
      const json = await res.json();
      const routeObj = Array.isArray(json) ? json[0] : json;
      const sections = routeObj && routeObj.routeSections;
      const first = sections && sections[0];

      if (first) {
        routeMetaCache[routeId] = {
          origin: first.originationName || "Origin",
          destination: first.destinationName || "Destination"
        };
      } else {
        routeMetaCache[routeId] = {
          origin: "Origin",
          destination: "Destination"
        };
      }
    } catch (e) {
      console.error("Error fetching route meta", routeId, e);
      routeMetaCache[routeId] = {
        origin: "Origin",
        destination: "Destination"
      };
    }
  }

  async function ensureRouteStatus(routeId) {
    if (!routeId) return;
    if (routeStatusCache[routeId]) return;

    try {
      const url = `${TFL_BASE}/Line/${encodeURIComponent(routeId)}/Status`;
      const res = await fetch(url, { cache: "no-store" });
      if (!res.ok) throw new Error(`TfL status error ${res.status}`);
      const json = await res.json();
      const lineObj = Array.isArray(json) ? json[0] : json;
      const statuses = lineObj && lineObj.lineStatuses;
      const first = statuses && statuses[0];

      let summary = "Service status unknown";

      if (first && first.statusSeverityDescription) {
        const desc = first.statusSeverityDescription;
        if (desc.toLowerCase() === "good service") {
          summary = "Service running normally";
        } else {
          summary = desc.charAt(0).toUpperCase() + desc.slice(1);
        }
      }

      routeStatusCache[routeId] = {
        summary
      };
    } catch (e) {
      console.error("Error fetching route status", routeId, e);
      routeStatusCache[routeId] = {
        summary: "Service status unknown"
      };
    }
  }

  // --------------- LABEL + RENDERERS ---------------
  function updateStopLabel(index, stop, arrivals) {
    const titleEl = document.getElementById(`fa-col-title-${index}`);
    if (!titleEl) return;

    // Build header as: Route <number> → <final destination>
    // Prefer the installer-provided dirLabel (clean destination name)
    const route = stop && stop.route ? stop.route : (arrivals[0] && arrivals[0].lineName) || "Route";
    const dest = (stop && stop.dirLabel) ? stop.dirLabel : (arrivals[0] && arrivals[0].destinationName) || "Destination";

    titleEl.innerHTML = `
      Route <span class="fa-route">${route}</span>
      <span class="fa-arrow">→</span>
      <span class="fa-dest">${dest}</span>
    `;
  }

  function buildCardHTML(arr) {
    const mins = Math.round(arr.timeToStation / 60);
    const etaLabel = mins <= 0 ? "Due" : `${mins} min`;

    const stationName = arr.stationName || "Unknown stop";
    const status = routeStatusCache[arr.lineId || arr.lineName];
    const statusText = status && status.summary ? status.summary : "Service status unknown";

    return `
      <div class="fa-stop-name">
        ${stationName}
      </div>
      <div class="fa-arrival">
        Arrival in ${etaLabel}
      </div>
      <div class="fa-status">
        ${statusText}
      </div>
    `;
  }

  function renderStaticAndNext(stop, arrivals, index) {
    const staticEl = document.getElementById(`fa-static-${index}`);
    const labelEl = document.getElementById(`fa-next-label-${index}`);
    const listEl = document.getElementById(`fa-list-${index}`);
    if (!staticEl || !labelEl || !listEl) return;

    staticEl.innerHTML = "";
    labelEl.textContent = "";
    listEl.innerHTML = "";

    if (!arrivals.length) {
      const routeText = stop && stop.route ? ` for Route ${stop.route}` : "";
      staticEl.innerHTML = `
        <div class="fa-card">
          Stop temporarily closed or no live data${routeText}
        </div>
      `;
      return;
    }

    const first = arrivals[0];
    const rest = arrivals.slice(1); // up to 2 because we sliced to 3 earlier

    // Pinned first arrival
    const staticCard = document.createElement("div");
    staticCard.className = "fa-card";
    staticCard.innerHTML = buildCardHTML(first);
    staticEl.appendChild(staticCard);

    if (rest.length > 0) {
      rest.forEach(arr => {
        const card = document.createElement("div");
        card.className = "fa-card";
        card.innerHTML = buildCardHTML(arr);
        listEl.appendChild(card);
      });
    }
  }

  function renderError(id, msg) {
    const el = document.getElementById(id);
    if (el) el.innerHTML = `<div class="fa-card">${msg}</div>`;
  }

  // --------------- DUMMY MODE ---------------
  function renderDummy() {
    const container = document.getElementById("fa-bus-columns");
    if (!container) return;

    container.innerHTML = `
      <div class="fa-col" style="width: 100%;">
        <div class="fa-title">Route 109 → Brixton</div>
        <div class="fa-static">
          <div class="fa-card">
            <div class="fa-stop-name">Croydon Town Centre</div>
            <div class="fa-arrival">Arrival in 3 min</div>
            <div class="fa-status">Service running normally</div>
          </div>
        </div>
        <div class="fa-scrollbox">
          <div class="fa-list">
            <div class="fa-card">
              <div class="fa-stop-name">Croydon Town Centre</div>
              <div class="fa-arrival">Arrival in 12 min</div>
              <div class="fa-status">Service running normally</div>
            </div>
          </div>
        </div>
      </div>
    `;
  }

  // --------------- UTIL ---------------
  function formatTime(date) {
    const h = date.getHours().toString().padStart(2, "0");
    const m = date.getMinutes().toString().padStart(2, "0");
    return `${h}:${m}`;
  }

  // --------------- BOOT ---------------
  // Retry until the #weather panel and the KioskTabs framework are both
  // present, then stop. init() is idempotent (guarded by fa-bus-addon-root),
  // so this is safe regardless of addon script load order.
  function boot() {
    init();
    if (document.getElementById("fa-bus-addon-root")) return;
    var t = setInterval(function () {
      init();
      if (document.getElementById("fa-bus-addon-root")) clearInterval(t);
    }, 500);
  }
  if (document.readyState === "loading") {
    document.addEventListener("DOMContentLoaded", boot);
  } else {
    boot();
  }

  window.__busAddon = {
    routeMetaCache,
    routeStatusCache
  };
})();
EOF

echo "✅ Created $ADDON_DIR/bus-addon.js"

ensure_kiosk_tabs

# --------------- SCRIPT TAG INJECTION ---------------

if grep -q 'bus-addon.js' "$KIOSK_HTML"; then
  echo "ℹ️ bus-addon.js already referenced in kiosk-wrapper.html – not adding again."
else
  sed -i '0,/<\/body>/s//  <script src="addons\/bus-config.js"><\/script>\n  <script src="addons\/bus-addon.js"><\/script>\n<\/body>/' "$KIOSK_HTML"
  echo "✅ Injected bus-config.js and bus-addon.js script tags into kiosk-wrapper.html"
fi

echo ""
echo "🎉 TfL Bus Arrivals addon installed (tabs-aware, no scroll, 3-card layout)."
echo "   Main stop:   ${MAIN_STOP_LABEL_FINAL:-auto-label} ($MAIN_STOP_ID_FINAL, Route $MAIN_ROUTE, $MAIN_DIRECTION_FINAL, ${MAIN_DIR_LABEL_FINAL:-auto})"
echo "   Extra stops: configured via $ADDON_DIR/bus-config.js"
echo ""
echo "You can tweak:"
echo "  - refreshSeconds in bus-config.js"
echo "  - labels for stops in bus-config.js (label = stop name; dirLabel = final destination)"
echo "  - route per stop (one route per column, up to 3 arrivals each)"
echo ""

# --- REBOOT ---
if [ -n "${KIOSK_MENU:-}" ]; then
  echo "Bus addon installed. (The menu will handle the reboot once everything is done.)"
else
  read -rp "Reboot now? (y/n): " REBOOT_CHOICE
  case "$REBOOT_CHOICE" in
    [Yy]*)
      echo "Rebooting…"
      sudo reboot
      ;;
    *)
      echo "Reboot skipped."
      ;;
  esac
fi