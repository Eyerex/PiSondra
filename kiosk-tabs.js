// ── KioskTabs: the shared tab strip for every kiosk addon ─────────────
// Loaded by kiosk-wrapper.html BEFORE any addon script, so every addon can
// call KioskTabs.register(...) straight away. This is the ONE copy — the
// addons no longer carry their own.
//
//   KioskTabs.register(viewKey, label[, viewId]) -> empty view element to fill
//   KioskTabs.show(viewKey)                      -> switch to that tab
//   document "kiosk:tabshown" event              -> { detail: { view } }
//
// The first register() call moves the weather panel's own content into a
// "Weather" tab, so with no tab addons installed the panel is untouched.
window.KioskTabs = window.KioskTabs || (function () {
  "use strict";
  var PANEL_ID = "weather";
  var VIEWS = { weather: "fa-weather-view" };   // view key -> view element id

  function panel() { return document.getElementById(PANEL_ID); }

  function injectStyles() {
    if (document.getElementById("fa-tabs-style")) return;
    var s = document.createElement("style");
    s.id = "fa-tabs-style";
    s.textContent =
      "#fa-tabs-vertical{position:absolute;top:10px;left:0;width:30px;display:flex;" +
      "flex-direction:column;gap:8px;z-index:20;padding:4px;}" +
      ".fa-tab-vertical{writing-mode:vertical-rl;transform:rotate(180deg);" +
      "background:rgba(255,255,255,0.08);color:#ddd;padding:10px 6px;border-radius:8px;" +
      "cursor:pointer;font-size:13px;text-align:center;user-select:none;}" +
      ".fa-tab-vertical.active{background:#3373bc;color:#fff;}" +
      ".fa-view{display:none;height:100%;}" +
      ".fa-view.active{display:flex;}";
    document.head.appendChild(s);
  }

  function addTab(view, label, active) {
    var strip = document.getElementById("fa-tabs-vertical");
    if (!strip) return;
    var dup = false;
    strip.querySelectorAll(".fa-tab-vertical").forEach(function (t) {
      if (t.dataset.view === view) dup = true;
    });
    if (dup) return;
    var tab = document.createElement("div");
    tab.className = "fa-tab-vertical" + (active ? " active" : "");
    tab.dataset.view = view;
    tab.textContent = label;
    strip.appendChild(tab);
  }

  function show(view) {
    var p = panel(); if (!p) return null;
    var strip = document.getElementById("fa-tabs-vertical");
    if (strip) strip.querySelectorAll(".fa-tab-vertical").forEach(function (t) {
      t.classList.toggle("active", t.dataset.view === view);
    });
    p.querySelectorAll(".fa-view").forEach(function (v) { v.classList.remove("active"); });
    var el = VIEWS[view] ? document.getElementById(VIEWS[view]) : null;
    if (el) el.classList.add("active");
    document.dispatchEvent(new CustomEvent("kiosk:tabshown", { detail: { view: view } }));
    return el;
  }

  function wireOnce(strip) {
    if (strip.dataset.kioskWired === "1") return;
    strip.dataset.kioskWired = "1";
    strip.addEventListener("click", function (e) {
      var tab = e.target.closest(".fa-tab-vertical");
      if (!tab || !strip.contains(tab)) return;
      show(tab.dataset.view);
    });
  }

  function ensureStrip() {
    var p = panel(); if (!p) return null;
    var strip = document.getElementById("fa-tabs-vertical");
    if (!strip) {
      strip = document.createElement("div");
      strip.id = "fa-tabs-vertical";
      p.appendChild(strip);

      // Sweep the panel's original content into a Weather view.
      if (!document.getElementById("fa-weather-view")) {
        var wv = document.createElement("div");
        wv.id = "fa-weather-view";
        wv.className = "fa-view active";
        [].slice.call(p.children).forEach(function (el) {
          if (el !== strip && !(el.id && el.id.indexOf("fa-") === 0)) wv.appendChild(el);
        });
        p.appendChild(wv);
      }
      addTab("weather", "Weather", true);

      p.style.position = "relative";
      p.style.paddingLeft = "40px";
      p.classList.add("fa-tabs-applied");
    }
    wireOnce(strip);
    injectStyles();
    return strip;
  }

  // register(viewKey, label[, viewId]) -> the (empty) view element to fill.
  function register(view, label, viewId) {
    var p = panel(); if (!p) return null;
    ensureStrip();
    viewId = viewId || ("fa-" + view + "-view");
    VIEWS[view] = viewId;
    addTab(view, label, false);
    var el = document.getElementById(viewId);
    if (!el) {
      el = document.createElement("div");
      el.id = viewId;
      el.className = "fa-view";
      p.appendChild(el);
    }
    return el;
  }

  return { register: register, show: show, ensureStrip: ensureStrip };
})();
