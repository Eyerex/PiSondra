// ── PiSondra ▸ Addons ─────────────────────────────────────────────────
// Install addons from the kiosk screen. Talks to the local addons server
// (kiosk-addons-server.py, 127.0.0.1:8767) using the secret token from
// addons-manager-config.js. Laid out like Material Skin's settings pages,
// over the Material side of the screen, same as the PiSondra page.
(function () {
  "use strict";
  var CFG = window.KIOSK_ADDONS || {};
  var SVC = "http://127.0.0.1:" + (CFG.port || 8767);
  var CONTROL = "http://127.0.0.1:8765";          // base kiosk reboot/shutdown server
  var S = { data: null, poll: null, reloadTimer: null };

  // ── plumbing ──────────────────────────────────────────────────────────
  function api(path, body) {
    var opt = { headers: { "X-Kiosk-Token": CFG.token || "" } };
    if (body !== undefined) {
      opt.method = "POST";
      opt.headers["Content-Type"] = "application/json";
      opt.body = JSON.stringify(body);
    }
    return fetch(SVC + path, opt).then(function (r) { return r.json(); });
  }

  function el(tag, cls, text) {
    var e = document.createElement(tag);
    if (cls) e.className = cls;
    if (text !== undefined && text !== null) e.textContent = text;
    return e;
  }
  function btn(text, cls, onClick) {
    var b = el("button", "ka-btn" + (cls ? " " + cls : ""), text);
    b.addEventListener("click", function (e) { e.stopPropagation(); onClick(e); });
    return b;
  }
  function body() { return document.getElementById("ka-body"); }
  function foot() { return document.getElementById("ka-foot"); }
  function setTitle(t) { document.getElementById("ka-title").textContent = t; }
  function clear() { body().innerHTML = ""; foot().innerHTML = ""; body().scrollTop = 0; S.back = null; }
  function note(text, cls) { return el("div", "ka-note" + (cls ? " " + cls : ""), text); }
  function loading(text) { clear(); body().appendChild(el("div", "ka-empty", text)); }

  // ── styles ────────────────────────────────────────────────────────────
  function injectStyles() {
    if (document.getElementById("ka-style")) return;
    var s = document.createElement("style");
    s.id = "ka-style";
    s.textContent = [
      "#ka-backdrop{position:fixed;inset:0;z-index:1260;display:none;}",
      "#left-panel > #ka-backdrop{position:absolute;}",
      "#ka-backdrop.open{display:block;}",
      "#ka-panel{position:absolute;inset:0;display:flex;flex-direction:column;overflow:hidden;border-radius:var(--panel-radius,12px);background:var(--msk-page,#27292a);color:var(--msk-text,#edece7);font-family:var(--msk-font,Roboto,sans-serif);font-size:15px;}",
      "#ka-head{flex:0 0 47px;display:flex;align-items:center;background:var(--msk-toolbar,#2b2f30);border-bottom:1px solid var(--msk-line,#3e4243);}",
      "#ka-close{width:48px;height:47px;margin-left:6px;cursor:pointer;background:url(\"data:image/svg+xml,<svg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 24 24'><path fill='%23edece7' d='M20 11H7.83l5.59-5.59L12 4l-8 8 8 8 1.41-1.41L7.83 13H20v-2z'/></svg>\") center/24px no-repeat;-webkit-tap-highlight-color:transparent;}",
      "#ka-title{margin-left:10px;font-size:15px;font-weight:500;white-space:nowrap;overflow:hidden;text-overflow:ellipsis;}",
      "#ka-body{flex:1;overflow-y:auto;padding-bottom:12px;}",
      "#ka-body::-webkit-scrollbar{width:6px;}#ka-body::-webkit-scrollbar-thumb{background:#595d5f;border-radius:3px;}",
      "#ka-foot{display:flex;align-items:center;gap:8px;padding:8px;border-top:1px solid var(--msk-line,#3e4243);}",
      "#ka-foot:empty{display:none;}",
      "#ka-foot .ka-grow{flex:1;padding-left:8px;font-size:13px;color:var(--msk-sub,#b2b2ae);white-space:nowrap;overflow:hidden;text-overflow:ellipsis;}",
      ".ka-sec{padding:20px 16px 6px;color:var(--msk-accent,#5f9bea);font-size:15px;font-weight:500;}",
      ".ka-sec:empty{display:none;}",
      ".ka-row,.ka-chosen{position:relative;display:flex;align-items:center;gap:12px;min-height:74px;padding:0 16px;}",
      ".ka-row + .ka-row::before,.ka-chosen + .ka-chosen::before{content:'';position:absolute;top:0;left:24px;right:24px;border-top:1px solid var(--msk-divider,#3b3c3d);}",
      ".ka-name,.ka-chosen .t{flex:1;min-width:0;}",
      ".ka-name .n{font-size:15px;}",
      ".ka-name .d,.ka-chosen .t small{display:block;margin-top:4px;font-size:13px;color:var(--msk-sub,#b2b2ae);}",
      ".ka-name .ok{color:var(--msk-accent,#5f9bea);}",
      ".ka-btn{min-width:64px;height:36px;padding:0 12px;border:0;border-radius:4px;background:transparent;color:var(--msk-accent,#5f9bea);font:500 14px var(--msk-font,Roboto,sans-serif);text-transform:uppercase;letter-spacing:0.04em;cursor:pointer;white-space:nowrap;-webkit-tap-highlight-color:transparent;}",
      ".ka-btn:active{background:rgba(255,255,255,0.12);}",
      ".ka-btn:disabled{opacity:0.35;cursor:default;background:transparent;}",
      ".ka-btn.danger{color:var(--msk-sub,#b2b2ae);}",
      ".ka-row .ka-btn{min-width:0;padding:0 8px;margin-left:-8px;}",
      ".ka-grid{display:grid;grid-template-columns:repeat(2,1fr);gap:8px;margin:4px 16px;}",
      ".ka-grid.three{grid-template-columns:repeat(3,1fr);}",
      ".ka-grid .ka-btn,.ka-keys .ka-btn{height:auto;min-height:44px;padding:8px 12px;border:1px solid var(--msk-divider,#3b3c3d);color:var(--msk-text,#edece7);text-transform:none;letter-spacing:0;font-weight:400;font-size:15px;white-space:normal;text-align:left;}",
      ".ka-grid .ka-btn.on,.ka-list .ka-btn.on{border-color:var(--msk-accent,#5f9bea);color:var(--msk-accent,#5f9bea);}",
      ".ka-list{margin:0;}",
      ".ka-list .ka-btn{position:relative;display:block;width:100%;height:auto;min-height:56px;padding:10px 16px;border-radius:0;color:var(--msk-text,#edece7);text-transform:none;letter-spacing:0;font-weight:400;font-size:15px;text-align:left;white-space:normal;}",
      ".ka-list .ka-btn + .ka-btn::before{content:'';position:absolute;top:0;left:24px;right:24px;border-top:1px solid var(--msk-divider,#3b3c3d);}",
      ".ka-btn .sub{display:block;margin-top:4px;font-size:13px;color:var(--msk-sub,#b2b2ae);}",
      ".ka-keys{display:grid;grid-template-columns:repeat(5,1fr);gap:8px;margin:12px 16px 0;}",
      ".ka-keys .ka-btn{text-align:center;font-size:18px;padding:8px 0;}",
      ".ka-display{margin:16px 16px 0;padding:8px;min-height:36px;border-bottom:2px solid var(--msk-accent,#5f9bea);font-size:28px;letter-spacing:4px;text-align:center;}",
      ".ka-add{margin:4px 8px;}",
      ".ka-intro{margin:16px 16px 8px;font-size:15px;line-height:1.45;}",
      ".ka-note{margin:8px 16px;font-size:13px;line-height:1.45;color:var(--msk-sub,#b2b2ae);}",
      ".ka-note.warn{color:#ffd27a;}",
      ".ka-note.bad{color:#ff8a8a;}",
      ".ka-status{margin:16px 16px 8px;font-size:15px;}",
      ".ka-log{margin:8px 16px;padding:10px;border-radius:4px;background:rgba(0,0,0,0.3);font:12px/1.45 monospace;color:#bfc7d2;white-space:pre-wrap;word-break:break-word;max-height:60%;overflow-y:auto;}",
      ".ka-spin{display:inline-block;margin-right:8px;color:var(--msk-accent,#5f9bea);animation:ka-pulse 1s ease-in-out infinite alternate;}",
      "@keyframes ka-pulse{from{opacity:.3}to{opacity:1}}",
      ".ka-empty{padding:28px 16px;text-align:center;font-size:15px;color:var(--msk-sub,#b2b2ae);}",
      ".ka-switch{position:relative;flex:0 0 42px;height:24px;border-radius:12px;background:#777;cursor:pointer;transition:background .2s;}",
      ".ka-switch::after{content:'';position:absolute;top:2px;left:2px;width:20px;height:20px;border-radius:50%;background:#e2e1dc url(\"data:image/svg+xml,<svg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 24 24'><path fill='%23555555' d='M19 6.41L17.59 5 12 10.59 6.41 5 5 6.41 10.59 12 5 17.59 6.41 19 12 13.41 17.59 19 19 17.59 13.41 12z'/></svg>\") center/14px no-repeat;transition:left .2s;}",
      ".ka-switch.on{background:var(--msk-accent,#5f9bea);}",
      ".ka-switch.on::after{left:20px;background:#e2eae6 url(\"data:image/svg+xml,<svg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 24 24'><path fill='%235f9bea' d='M9 16.17L4.83 12l-1.42 1.41L9 19 21 7l-1.41-1.41z'/></svg>\") center/14px no-repeat;}"
    ].join("\n");
    document.head.appendChild(s);
  }

  function buildPopup() {
    if (document.getElementById("ka-backdrop")) return;
    injectStyles();
    var bd = el("div"); bd.id = "ka-backdrop";
    var p = el("div"); p.id = "ka-panel";
    var head = el("div"); head.id = "ka-head";
    var t = el("span", null, "Addons"); t.id = "ka-title";
    var x = el("span"); x.id = "ka-close"; x.title = "Back";
    head.appendChild(x); head.appendChild(t);
    var b = el("div"); b.id = "ka-body";
    var f = el("div"); f.id = "ka-foot";
    p.appendChild(head); p.appendChild(b); p.appendChild(f);
    bd.appendChild(p);
    (document.getElementById("left-panel") || document.body).appendChild(bd);
    x.addEventListener("click", function (e) { e.stopPropagation(); goBack(); });
    bd.addEventListener("click", function (e) { if (e.target === bd) close(); });
    p.addEventListener("click", function (e) { e.stopPropagation(); });
  }

  function open() {
    buildPopup();
    document.getElementById("ka-backdrop").classList.add("open");
    showList();
  }

  // The arrow at the top goes back one step; from the list it returns to the PiSondra page.
  function setBack(fn) { S.back = fn; }
  function goBack() {
    if (S.back) { var fn = S.back; S.back = null; fn(); return; }
    close();
    var menu = document.getElementById("settings-menu");
    if (menu) menu.style.display = "block";
  }

  function close() {
    var bd = document.getElementById("ka-backdrop");
    if (bd) bd.classList.remove("open");
    stopPolling();          // the install itself carries on in the background
  }

  // ── list ──────────────────────────────────────────────────────────────
  function showList() {
    setTitle("Addons");
    loading("Checking what's installed…");
    api("/addons/list").then(function (d) {
      S.data = d;
      if (d.job && d.job.state === "running") return showProgress();
      renderList(d);
    }).catch(function () {
      clear();
      body().appendChild(el("div", "ka-empty",
        "The addons server isn't answering. Re-run install-kiosk.sh over SSH to set it up."));
    });
  }

  function renderList(d) {
    clear();
    if (!d.ok) { body().appendChild(note(d.msg || "Not allowed", "bad")); return; }
    if (!d.sudo) {
      body().appendChild(note("Installing from the screen is switched off on this Pi (it asks for a password " +
        "for admin tasks). Tap Install for how to switch it on.", "warn"));
    }
    if (d.job && d.job.state === "failed") {
      body().appendChild(note("The last " + (d.job.action === "uninstall" ? "removal" : "install") + " (" + d.job.label +
        ") didn't finish. Full log: " + d.job.log, "bad"));
    }
    var groups = [["Installed", d.addons.filter(function (a) { return a.installed; })],
                  ["Available", d.addons.filter(function (a) { return !a.installed; })]];
    groups.forEach(function (g) {
      if (!g[1].length) return;
      body().appendChild(el("div", "ka-sec", g[0]));
      g[1].forEach(function (a) {
        var row = el("div", "ka-row");
        var nm = el("div", "ka-name");
        nm.appendChild(el("div", "n", a.label));
        nm.appendChild(el("div", "d", a.desc));
        row.appendChild(nm);
        if (a.installed) {
          row.appendChild(btn("Remove", "danger", function () {
            if (d.sudo) removeStep(a); else sudoHelp(a);
          }));
        }
        row.appendChild(btn(a.installed ? "Reinstall" : "Install", "", function () {
          if (d.sudo) openAddon(a); else sudoHelp(a);
        }));
        body().appendChild(row);
      });
    });
    body().appendChild(el("div", "ka-note",
      (d.lms ? "Music server: " + d.lms + " · " : "") + d.tabs + " tab" + (d.tabs === 1 ? "" : "s") + " in use"));
  }

  // ── when this Pi needs a password for admin tasks ─────────────────────
  function sudoHelp(a) {
    clear(); setTitle(a.label);
    body().appendChild(el("div", "ka-intro",
      "This Pi asks for a password before admin tasks, and the kiosk screen has no way to type one, " +
      "so addons can't be installed from here yet."));
    body().appendChild(el("div", "ka-sec", "To switch it on"));
    body().appendChild(note("Over SSH, run:  bash ~/pisondra/install-kiosk.sh  \u2014 press Enter to keep your " +
      "answers, and answer y to \u201cAllow installing addons from the kiosk screen?\u201d"));
    body().appendChild(el("div", "ka-sec", "Or install this one over SSH"));
    body().appendChild(note("bash ~/pisondra/install-addons.sh"));
    setBack(showList);
  }

  // ── shared confirm step ───────────────────────────────────────────────
  function notesFor(a) {
    var d = S.data || {}, out = [];
    if (a.installed) out.push(["Already installed — installing again updates it and keeps your other addons.", ""]);
    if (a.needsLms) out.push(["Uses your music server: " + (d.lms || "not set"), ""]);
    if (a.id === "spectrum" || a.id === "bluetooth") out.push(["Music stops for a few seconds while the player restarts.", "warn"]);
    if (a.reboot) out.push(["The kiosk needs a restart afterwards to finish.", "warn"]);
    if (a.addsTab && !a.installed && d.tabs >= d.tabLimit) {
      out.push(["You already have " + d.tabs + " tabs — the strip gets cramped past about " + d.tabLimit + ".", "warn"]);
    }
    if (a.id === "screensaver") out.push(["Tip: switch off Material's own screensaver (Material ▸ Interface settings) so only this one comes on.", ""]);
    out.push(["Takes a minute or two — it may download what it needs.", ""]);
    return out;
  }

  function confirmStep(a, answers, summary, back) {
    clear();
    setTitle(a.label);
    body().appendChild(el("div", "ka-intro", a.desc));
    (summary || []).forEach(function (line) { body().appendChild(el("div", "ka-intro", line)); });
    notesFor(a).forEach(function (n) { body().appendChild(note(n[0], n[1])); });
    setBack(back || showList);
    foot().appendChild(el("div", "ka-grow"));
    foot().appendChild(btn(a.installed ? "Reinstall" : "Install", "primary", function () { runJob("/addons/install", a, answers); }));
  }

  // ── remove ────────────────────────────────────────────────────────────
  var REMOVE_NOTES = {
    spectrum:  [["Music stops for a few seconds while the player restarts.", "warn"]],
    bluetooth: [["Sound goes back to the wired output. Music stops for a few seconds while the player restarts.", "warn"],
                ["Paired speakers are remembered, in case you install Bluetooth again.", ""]],
    football:  [["Your team choice is removed too.", ""]],
    bus:       [["Your chosen stops are removed too.", ""]]
  };

  function removeStep(a) {
    clear(); setTitle("Remove " + a.label);
    body().appendChild(el("div", "ka-intro", "Remove " + a.label + " from the kiosk?"));
    body().appendChild(note(a.addsTab
      ? "Its tab, files and background service are removed. Your other addons and settings stay as they are."
      : "Its Settings item, files and background service are removed. Your other addons and settings stay as they are."));
    (REMOVE_NOTES[a.id] || []).forEach(function (n) { body().appendChild(note(n[0], n[1])); });
    body().appendChild(note("You can install it again at any time."));
    setBack(showList);
    foot().appendChild(el("div", "ka-grow"));
    foot().appendChild(btn("Remove", "danger primary", function () { runJob("/addons/uninstall", a, {}); }));
  }

  // Reinstalling starts from what the addon is set to now.
  function current(a) {
    if (!a.installed) return Promise.resolve({});
    return api("/addons/options?kind=current&id=" + a.id)
      .then(function (r) { return (r.ok && r.current) || {}; })
      .catch(function () { return {}; });
  }

  function openAddon(a) {
    if (a.id === "football") {
      loading("Checking your current team…");
      return current(a).then(function (c) {
        if (c.team && c.league) footballDemo(a, [c.league, c.leagueName], c.team, !!c.demo);
        else footballLeague(a);
      });
    }
    if (a.id === "bus") {
      loading("Checking your current stops…");
      return current(a).then(function (c) {
        S.bus = { stops: c.stops || [], refresh: c.refresh || 60 };
        busSummary(a);
      });
    }
    if (a.id === "spectrum") return spectrumPlayer(a);
    if (a.id === "screensaver") {
      loading("Checking your current settings…");
      return current(a).then(function (c) {
        screensaverForm(a, c.wait || 5, c.night !== false);
      });
    }
    confirmStep(a, {});
  }

  // ── Football: league → team → demo ────────────────────────────────────
  var LEAGUES = [["1", "Premier League"], ["2", "Championship"], ["3", "League One"], ["4", "League Two"]];

  function footballLeague(a) {
    clear(); setTitle(a.label);
    body().appendChild(el("div", "ka-sec", "Which league is your team in?"));
    var g = el("div", "ka-grid");
    LEAGUES.forEach(function (L) {
      g.appendChild(btn(L[1], "", function () { footballTeam(a, L); }));
    });
    body().appendChild(g);
    setBack(showList);
  }

  function footballTeam(a, L) {
    loading("Fetching the " + L[1] + " teams…");
    api("/addons/options?kind=football-teams&league=" + L[0]).then(function (r) {
      clear(); setTitle(a.label);
      if (!r.ok || !r.teams.length) {
        body().appendChild(note(r.msg || "No teams came back — try again in a moment.", "bad"));
      } else {
        body().appendChild(el("div", "ka-sec", "Your team"));
        var g = el("div", "ka-grid");
        r.teams.forEach(function (t) {
          g.appendChild(btn(t, "", function () { footballDemo(a, L, t, false); }));
        });
        body().appendChild(g);
      }
      setBack(function () { footballLeague(a); });
    }).catch(function () { loading("The addons server isn't answering."); });
  }

  function footballDemo(a, L, team, demo) {
    confirmStep(a, { league: L[0], team: team, demo: demo },
      ["Team: " + team + " (" + L[1] + ")"],
      function () { footballTeam(a, L); });
    var row = el("div", "ka-row");
    var nm = el("div", "ka-name");
    nm.appendChild(el("div", "n", "Demo scores"));
    nm.appendChild(el("div", "d", "Made-up matches for trying it out. Leave off to see real scores."));
    row.appendChild(nm);
    var sw = el("span", "ka-switch" + (demo ? " on" : ""));
    row.style.cursor = "pointer";
    row.addEventListener("click", function (e) { e.stopPropagation(); footballDemo(a, L, team, !demo); });
    row.appendChild(sw);
    body().insertBefore(row, body().children[2] || null);
  }

  // ── Spectrum: which player plays the music ────────────────────────────
  function spectrumPlayer(a) {
    loading("Asking your music server for its players\u2026");
    api("/addons/options?kind=lms-players").then(function (r) {
      var players = (r.ok && r.players) || [];
      var saved = (r && r.saved) || "";
      if (!players.length && saved) players = [saved];
      spectrumPick(a, players, players.indexOf(saved) >= 0 ? saved : "", r.ok ? "" : r.msg);
    }).catch(function () { loading("The addons server isn't answering."); });
  }

  function spectrumPick(a, players, sel, msg) {
    confirmStep(a, { player: sel }, [], showList);
    var box = el("div");
    box.appendChild(el("div", "ka-sec", "Which player plays your music?"));
    if (!players.length) box.appendChild(note(msg || "No players found \u2014 is Squeezelite running?", "bad"));
    var list = el("div", "ka-list");
    players.forEach(function (p) {
      list.appendChild(btn((p === sel ? "\u2714 " : "") + p, p === sel ? "on" : "", function () {
        spectrumPick(a, players, p, msg);
      }));
    });
    box.appendChild(list);
    body().insertBefore(box, body().children[1] || null);
    foot().lastChild.disabled = !sel;
  }

  // ── Screensaver: wait time and night look ─────────────────────────────
  function screensaverForm(a, wait, night) {
    confirmStep(a, { wait: wait, night: night }, [], showList);
    var box = el("div");
    box.appendChild(el("div", "ka-sec", "Comes on after"));
    var g = el("div", "ka-grid three");
    [2, 5, 10, 15, 30].forEach(function (m) {
      g.appendChild(btn(m + " minutes", m === wait ? "on" : "", function () { screensaverForm(a, m, night); }));
    });
    box.appendChild(g);
    box.appendChild(el("div", "ka-sec", "Night"));
    var row = el("div", "ka-row");
    var nm = el("div", "ka-name");
    nm.appendChild(el("div", "n", "Dim at night"));
    nm.appendChild(el("div", "d", "Grey on black from 11pm to 7am, so it doesn't light up the room."));
    row.appendChild(nm);
    row.appendChild(el("span", "ka-switch" + (night ? " on" : "")));
    row.style.cursor = "pointer";
    row.addEventListener("click", function (e) { e.stopPropagation(); screensaverForm(a, wait, !night); });
    box.appendChild(row);
    body().insertBefore(box, body().children[1] || null);
  }

  // ── Bus: route keypad → direction → stop, up to three ─────────────────
  function busSummary(a) {
    var B = S.bus;
    clear(); setTitle(a.label);
    body().appendChild(el("div", "ka-sec", "Your stops (the first is the main one)"));
    if (!B.stops.length) body().appendChild(el("div", "ka-empty", "No stops yet — add a route below."));
    B.stops.forEach(function (s, i) {
      var row = el("div", "ka-chosen");
      var t = el("div", "t", "Route " + s.route + " → " + s.dirLabel);
      t.appendChild(el("small", null, s.label));
      row.appendChild(t);
      row.appendChild(btn("✕", "", function () { B.stops.splice(i, 1); busSummary(a); }));
      body().appendChild(row);
    });
    var add = btn("+ Add a route", "ka-add", function () { busKeypad(a, ""); });
    add.disabled = B.stops.length >= 3;
    body().appendChild(el("div", "ka-sec", B.stops.length >= 3 ? "That's the maximum of three" : ""));
    body().appendChild(add);
    body().appendChild(el("div", "ka-sec", "Refresh every"));
    var g = el("div", "ka-grid three");
    [30, 60, 120].forEach(function (sec) {
      g.appendChild(btn(sec + " s", B.refresh === sec ? "on" : "", function () { B.refresh = sec; busSummary(a); }));
    });
    body().appendChild(g);
    notesFor(a).forEach(function (n) { body().appendChild(note(n[0], n[1])); });
    setBack(showList);
    foot().appendChild(el("div", "ka-grow"));
    var go = btn(a.installed ? "Reinstall" : "Install", "primary", function () {
      runJob("/addons/install", a, { stops: B.stops, refresh: B.refresh });
    });
    go.disabled = !B.stops.length;
    foot().appendChild(go);
  }

  var KEYS = "1234567890BCDEGHKNPRSUWX".split("");

  function busKeypad(a, typed) {
    clear(); setTitle("Bus route");
    body().appendChild(el("div", "ka-display", typed || " "));
    var keys = el("div", "ka-keys");
    KEYS.forEach(function (k) {
      keys.appendChild(btn(k, "", function () { if (typed.length < 5) busKeypad(a, typed + k); }));
    });
    keys.appendChild(btn("⌫", "", function () { busKeypad(a, typed.slice(0, -1)); }));
    body().appendChild(keys);
    setBack(function () { busSummary(a); });
    foot().appendChild(el("div", "ka-grow"));
    var find = btn("Find route", "primary", function () { busDirection(a, typed); });
    find.disabled = !typed;
    foot().appendChild(find);
  }

  function busDirection(a, route) {
    loading("Looking up route " + route + " on TfL…");
    api("/addons/options?kind=bus-directions&route=" + encodeURIComponent(route)).then(function (r) {
      clear(); setTitle("Route " + route);
      if (!r.ok) {
        body().appendChild(note(r.msg, "bad"));
      } else {
        body().appendChild(el("div", "ka-sec", "Which way?"));
        var list = el("div", "ka-list");
        r.directions.forEach(function (d) {
          var b = btn("Towards " + d.to, "", function () { busStop(a, route, d); });
          b.appendChild(el("span", "sub", "from " + d.from));
          list.appendChild(b);
        });
        body().appendChild(list);
      }
      setBack(function () { busKeypad(a, route); });
    }).catch(function () { loading("The addons server isn't answering."); });
  }

  function busStop(a, route, d) {
    loading("Fetching the stops…");
    api("/addons/options?kind=bus-stops&route=" + encodeURIComponent(route) + "&direction=" + d.direction).then(function (r) {
      clear(); setTitle("Route " + route + " → " + d.to);
      if (!r.ok) {
        body().appendChild(note(r.msg, "bad"));
      } else {
        body().appendChild(el("div", "ka-sec", "Your stop"));
        var list = el("div", "ka-list");
        r.stops.forEach(function (s) {
          list.appendChild(btn(s.name, "", function () {
            S.bus.stops.push({ id: s.id, route: route, label: s.name, dirLabel: d.to, direction: d.direction });
            busSummary(a);
          }));
        });
        body().appendChild(list);
      }
      setBack(function () { busDirection(a, route); });
    }).catch(function () { loading("The addons server isn't answering."); });
  }

  // ── install + progress ────────────────────────────────────────────────
  function runJob(path, a, answers) {
    loading("Starting…");
    api(path, { id: a.id, answers: answers }).then(function (r) {
      if (!r.ok) {
        clear(); setTitle(a.label);
        body().appendChild(note(r.msg || "Couldn't start that.", "bad"));
        setBack(showList);
        return;
      }
      showProgress();
    }).catch(function () { loading("The addons server isn't answering."); });
  }

  function stopPolling() {
    if (S.poll) { clearInterval(S.poll); S.poll = null; }
  }

  function showProgress() {
    stopPolling();
    clear();
    var status = el("div", "ka-status"); status.id = "ka-status";
    var log = el("div", "ka-log"); log.id = "ka-log";
    body().appendChild(status);
    body().appendChild(log);
    var tick = function () {
      api("/addons/job").then(function (r) { renderJob(r.job); })
        .catch(function () { status.textContent = "Lost touch with the addons server…"; });
    };
    tick();
    S.poll = setInterval(tick, 1000);
  }

  function renderJob(j) {
    var status = document.getElementById("ka-status");
    var log = document.getElementById("ka-log");
    if (!status || !log || !j) return;
    setTitle(j.label || "Addons");
    var atBottom = log.scrollTop + log.clientHeight >= log.scrollHeight - 4;
    log.textContent = (j.lines || []).slice(-60).join("\n");
    if (atBottom) log.scrollTop = log.scrollHeight;

    var removing = j.action === "uninstall";
    if (j.state === "running") {
      status.innerHTML = "";
      status.appendChild(el("span", "ka-spin", "●"));
      status.appendChild(document.createTextNode((removing ? "Removing " : "Installing ") + j.label + "…"));
      if (!foot().children.length) foot().appendChild(el("div", "ka-grow", "You can close this — it carries on in the background."));
      return;
    }
    stopPolling();
    foot().innerHTML = "";
    if (j.state === "ok") {
      if (j.reboot) {
        status.textContent = "✔ " + j.label + " installed. Restart the kiosk to finish.";
        foot().appendChild(btn("Later", "", showList));
        foot().appendChild(el("div", "ka-grow"));
        foot().appendChild(btn("Restart now", "primary", function () {
          status.textContent = "Restarting…";
          fetch(CONTROL + "/reboot", { method: "POST" }).catch(function () {
            status.textContent = "Couldn't restart from here — use PiSondra ▸ Reboot.";
          });
        }));
      } else {
        status.textContent = "✔ " + j.label + (removing ? " removed" : " installed") + " — reloading the kiosk…";
        foot().appendChild(btn("Reload now", "primary", reload));
        S.reloadTimer = setTimeout(reload, 2500);
      }
    } else if (j.state === "failed") {
      status.textContent = "✖ " + (removing ? "Removing " : "") + j.label + " didn't finish — the last messages are below.";
      foot().appendChild(el("div", "ka-grow", "Full log: " + (j.log || "~/addons/logs")));
      setBack(showList);
    } else {
      showList();
    }
  }

  function reload() {
    if (S.reloadTimer) { clearTimeout(S.reloadTimer); S.reloadTimer = null; }
    window.location.reload();
  }

  // ── Settings menu item ────────────────────────────────────────────────
  function wire() {
    var item = document.getElementById("settings-addons");
    if (!item || item.dataset.kaWired) return;
    item.dataset.kaWired = "1";
    item.addEventListener("click", function (e) {
      e.stopPropagation();
      var menu = document.getElementById("settings-menu");
      if (menu) menu.style.display = "none";
      open();
    });
  }
  if (document.readyState === "loading") document.addEventListener("DOMContentLoaded", wire);
  else wire();

  window.KioskAddons = { open: open, close: close };
})();
