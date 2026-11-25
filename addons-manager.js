// ── Settings ▸ Addons ─────────────────────────────────────────────────
// Install addons from the kiosk screen. Talks to the local addons server
// (kiosk-addons-server.py, 127.0.0.1:8767) using the secret token from
// addons-manager-config.js. Styled to match the Bluetooth popup.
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
  function clear() { body().innerHTML = ""; foot().innerHTML = ""; body().scrollTop = 0; }
  function note(text, cls) { return el("div", "ka-note" + (cls ? " " + cls : ""), text); }
  function loading(text) { clear(); body().appendChild(el("div", "ka-empty", text)); }

  // ── styles ────────────────────────────────────────────────────────────
  function injectStyles() {
    if (document.getElementById("ka-style")) return;
    var s = document.createElement("style");
    s.id = "ka-style";
    s.textContent = [
      "#ka-backdrop{position:fixed;top:0;left:0;right:0;bottom:0;background:rgba(0,0,0,0.45);z-index:2000;display:none;}",
      "#ka-backdrop.open{display:block;}",
      "#ka-panel{position:absolute;top:8%;left:50%;transform:translateX(-50%);width:min(480px,94vw);max-height:84vh;display:flex;flex-direction:column;background:rgba(17,17,17,0.95);border:1px solid rgba(255,255,255,0.08);border-radius:10px;box-shadow:0 10px 30px rgba(0,0,0,0.55);color:#ddd;font-family:sans-serif;overflow:hidden;}",
      "#ka-head{display:flex;align-items:center;justify-content:space-between;padding:12px 14px 8px 14px;font-size:16px;color:#fff;}",
      "#ka-close{cursor:pointer;color:rgba(255,255,255,0.5);font-size:16px;padding:2px 8px;border-radius:6px;}",
      "#ka-close:hover{background:rgba(255,255,255,0.07);color:#fff;}",
      "#ka-body{overflow-y:auto;padding:0 12px 8px 12px;flex:1;}",
      "#ka-foot{display:flex;align-items:center;gap:8px;padding:10px 14px;border-top:1px solid rgba(255,255,255,0.08);}",
      "#ka-foot .ka-grow{flex:1;font-size:12px;color:rgba(255,255,255,0.5);white-space:nowrap;overflow:hidden;text-overflow:ellipsis;}",
      ".ka-row{display:flex;align-items:center;gap:10px;padding:10px 4px;border-top:1px solid rgba(255,255,255,0.06);}",
      ".ka-row:first-child{border-top:none;}",
      ".ka-name{flex:1;min-width:0;}",
      ".ka-name .n{font-size:14px;color:#eee;}",
      ".ka-name .d{font-size:11px;color:rgba(255,255,255,0.45);margin-top:2px;}",
      ".ka-tag{font-size:10px;color:#6fdc8c;border:1px solid rgba(111,220,140,0.5);border-radius:4px;padding:1px 5px;flex:none;}",
      ".ka-btn{background:rgba(255,255,255,0.07);color:#dfe7f2;border:1px solid rgba(255,255,255,0.15);border-radius:6px;font-family:sans-serif;font-size:13px;padding:8px 12px;cursor:pointer;white-space:nowrap;}",
      ".ka-btn:hover{background:#2a5fa0;color:#fff;border-color:#5ba3ff;}",
      ".ka-btn:disabled{opacity:0.4;cursor:default;background:rgba(255,255,255,0.07);border-color:rgba(255,255,255,0.15);}",
      ".ka-btn.primary{background:#2a5fa0;border-color:#5ba3ff;color:#fff;}",
      ".ka-btn.on{background:#3373bc;border-color:#5ba3ff;color:#fff;}",
      ".ka-btn.danger{color:rgba(255,255,255,0.75);}",
      ".ka-btn.danger:hover,.ka-btn.danger.primary{background:rgba(180,60,60,0.45);border-color:rgba(220,90,90,0.8);color:#fff;}",
      ".ka-name .ok{color:#6fdc8c;}",
      ".ka-sec{padding:10px 2px 6px 2px;font-size:11px;letter-spacing:1px;text-transform:uppercase;color:rgba(255,255,255,0.4);}",
      ".ka-intro{font-size:13px;color:#eee;margin:4px 2px 8px 2px;line-height:1.4;}",
      ".ka-note{font-size:12px;color:rgba(255,255,255,0.6);margin:6px 2px;line-height:1.4;}",
      ".ka-note.warn{color:#ffd27a;}",
      ".ka-note.bad{color:#ff8a8a;}",
      ".ka-grid{display:grid;grid-template-columns:repeat(2,1fr);gap:6px;}",
      ".ka-grid.three{grid-template-columns:repeat(3,1fr);}",
      ".ka-grid .ka-btn{white-space:normal;text-align:left;}",
      ".ka-list .ka-btn{display:block;width:100%;text-align:left;margin-bottom:5px;white-space:normal;}",
      ".ka-btn .sub{display:block;font-size:11px;color:rgba(255,255,255,0.5);margin-top:2px;}",
      ".ka-keys{display:grid;grid-template-columns:repeat(5,1fr);gap:6px;margin-top:8px;}",
      ".ka-keys .ka-btn{text-align:center;font-size:16px;padding:10px 0;}",
      ".ka-display{font-size:26px;letter-spacing:3px;color:#fff;text-align:center;padding:8px;border:1px solid rgba(255,255,255,0.15);border-radius:8px;min-height:34px;}",
      ".ka-chosen{display:flex;align-items:center;gap:8px;padding:8px 4px;border-top:1px solid rgba(255,255,255,0.06);font-size:13px;}",
      ".ka-chosen .t{flex:1;min-width:0;}",
      ".ka-chosen .t small{display:block;font-size:11px;color:rgba(255,255,255,0.45);}",
      ".ka-log{background:rgba(0,0,0,0.35);border-radius:6px;padding:8px;font:11px/1.45 monospace;color:#bfc7d2;white-space:pre-wrap;word-break:break-word;max-height:38vh;overflow-y:auto;margin-top:6px;}",
      ".ka-status{font-size:14px;color:#fff;margin:8px 2px;}",
      ".ka-spin{display:inline-block;animation:ka-pulse 1s ease-in-out infinite alternate;margin-right:6px;}",
      "@keyframes ka-pulse{from{opacity:.3}to{opacity:1}}",
      ".ka-empty{padding:22px 6px;text-align:center;font-size:13px;color:rgba(255,255,255,0.5);}"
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
    var x = el("span", null, "✕"); x.id = "ka-close";
    head.appendChild(t); head.appendChild(x);
    var b = el("div"); b.id = "ka-body";
    var f = el("div"); f.id = "ka-foot";
    p.appendChild(head); p.appendChild(b); p.appendChild(f);
    bd.appendChild(p);
    document.body.appendChild(bd);
    x.addEventListener("click", close);
    bd.addEventListener("click", function (e) { if (e.target === bd) close(); });
    p.addEventListener("click", function (e) { e.stopPropagation(); });
  }

  function open() {
    buildPopup();
    document.getElementById("ka-backdrop").classList.add("open");
    showList();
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
    d.addons.forEach(function (a) {
      var row = el("div", "ka-row");
      var nm = el("div", "ka-name");
      nm.appendChild(el("div", "n", a.label));
      var desc = el("div", "d");
      if (a.installed) desc.appendChild(el("span", "ok", "✔ Installed · "));
      desc.appendChild(document.createTextNode(a.desc));
      nm.appendChild(desc);
      row.appendChild(nm);
      if (a.installed) {
        row.appendChild(btn("Remove", "danger", function () {
          if (d.sudo) removeStep(a); else sudoHelp(a);
        }));
      }
      row.appendChild(btn(a.installed ? "Reinstall" : "Install", a.installed ? "" : "primary", function () {
        if (d.sudo) openAddon(a); else sudoHelp(a);
      }));
      body().appendChild(row);
    });
    var info = el("div", "ka-grow",
      (d.lms ? "Music server: " + d.lms + " · " : "") + d.tabs + " tab" + (d.tabs === 1 ? "" : "s") + " in use");
    foot().appendChild(info);
    foot().appendChild(btn("Close", "", close));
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
    foot().appendChild(btn("Back", "", showList));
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
    out.push(["Takes a minute or two — it may download what it needs.", ""]);
    return out;
  }

  function confirmStep(a, answers, summary, back) {
    clear();
    setTitle(a.label);
    body().appendChild(el("div", "ka-intro", a.desc));
    (summary || []).forEach(function (line) { body().appendChild(el("div", "ka-intro", line)); });
    notesFor(a).forEach(function (n) { body().appendChild(note(n[0], n[1])); });
    foot().appendChild(btn("Back", "", back || showList));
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
    foot().appendChild(btn("Back", "", showList));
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
    foot().appendChild(btn("Back", "", showList));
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
      foot().appendChild(btn("Back", "", function () { footballLeague(a); }));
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
    row.appendChild(btn(demo ? "On" : "Off", demo ? "on" : "", function () { footballDemo(a, L, team, !demo); }));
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
    var add = btn("+ Add a route", "", function () { busKeypad(a, ""); });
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
    foot().appendChild(btn("Back", "", showList));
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
    foot().appendChild(btn("Back", "", function () { busSummary(a); }));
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
      foot().appendChild(btn("Back", "", function () { busKeypad(a, route); }));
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
      foot().appendChild(btn("Back", "", function () { busDirection(a, route); }));
    }).catch(function () { loading("The addons server isn't answering."); });
  }

  // ── install + progress ────────────────────────────────────────────────
  function runJob(path, a, answers) {
    loading("Starting…");
    api(path, { id: a.id, answers: answers }).then(function (r) {
      if (!r.ok) {
        clear(); setTitle(a.label);
        body().appendChild(note(r.msg || "Couldn't start that.", "bad"));
        foot().appendChild(btn("Back", "", showList));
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
            status.textContent = "Couldn't restart from here — use Settings ▸ Reboot.";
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
      foot().appendChild(btn("Back", "", showList));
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
