#!/usr/bin/env bash
# ──────────────────────────────────────────────────────────────────────────
#  games-helper.sh  —  a single "Games" tab for the kiosk addon panel
#
#  Nine games behind one tab:
#     Pong       — mouse paddle vs CPU, first to 11
#     Breakout   — a different brick layout every level + catchable bonus
#                  capsules (S slow F fast W wide C catch M multiball + life
#                  X shrink).  Keeps a HIGH SCORE across reboots.
#     Swarm      — a colourful Galaga/Galaxian homage: diving formations,
#                  a tractor-beam capture you can rescue into a twin ship,
#                  bonus waves, and bosses that scale up.  Mouse moves, click
#                  to fire.  Keeps a HIGH SCORE across reboots.
#     Chess      — full legal rules (castling, en passant, promotion, check,
#                  checkmate, stalemate, fifty-move and dead positions) with a
#                  vector piece set and a real alpha-beta engine.  Five
#                  strengths: NOVICE, CASUAL, CLUB, STRONG, MASTER.  The engine
#                  thinks in slices across frames so the kiosk never freezes.
#     Checkers   — English draughts: compulsory jumps, chained multi-jumps and
#                  crowning, against an iterative-deepening minimax AI.
#                  Four strengths: EASY, MEDIUM, HARD, BRUTAL.
#     Gradius    — horizontal shooter with the real power-meter loop.  Guns are
#                  automatic; red squadrons drop P capsules that step the meter
#                  along, and a click spends it on SPEED / MISSILE / DOUBLE /
#                  LASER / OPTION / FORCE FIELD.  Trailing Option pods, Moai
#                  heads, scrolling terrain and a Big Core boss per stage.
#
#  To return to the menu, click the Games tab again.
#  High scores persist in the browser profile (survive a Pi restart).
#
#  Install on the Pi:
#     bash ~/pisondra/games-helper.sh
#  Then refresh the kiosk page — no reboot needed.
# ──────────────────────────────────────────────────────────────────────────
set -euo pipefail

USER_HOME="${HOME}"
ADDON_DIR="${USER_HOME}/addons"
KIOSK_HTML="${USER_HOME}/kiosk-wrapper.html"
ADDON_JS="${ADDON_DIR}/games-addon.js"

# Shared tab strip: kiosk-common.sh installs addons/kiosk-tabs.js and makes the
# kiosk page load it before any addon (this addon no longer carries its own copy).
KIOSK_COMMON="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/kiosk-common.sh"
if [ ! -f "$KIOSK_COMMON" ]; then
  echo "❌ kiosk-common.sh not found next to this script — run it from the PiSondra folder."
  exit 1
fi
. "$KIOSK_COMMON"

if [ ! -f "$KIOSK_HTML" ]; then
  echo "❌ Could not find the kiosk wrapper at: $KIOSK_HTML"
  echo "   Edit KIOSK_HTML near the top of this script if it lives elsewhere."
  exit 1
fi

mkdir -p "$ADDON_DIR"

REMOVED=""
for old in pong-addon.js breakout-addon.js pop-addon.js; do
  if [ -f "$ADDON_DIR/$old" ]; then rm -f "$ADDON_DIR/$old"; REMOVED="$REMOVED $old"; fi
done
sed -i '/pong-addon\.js/d; /breakout-addon\.js/d; /pop-addon\.js/d' "$KIOSK_HTML"

cat <<'JSEOF' > "$ADDON_JS"
// KioskTabs (the shared tab strip) comes from addons/kiosk-tabs.js, which the
// kiosk page loads before this file.
(function () {
  "use strict";
  if (window.__faGamesLoaded) return;
  window.__faGamesLoaded = true;

  // ── persistent high score (survives restarts via the browser profile) ────
  function hiGet(k) { try { var v = window.localStorage.getItem(k); return v ? (parseInt(v, 10) || 0) : 0; } catch (e) { return 0; } }
  function hiSet(k, v) { try { window.localStorage.setItem(k, String(v)); } catch (e) {} }

  var waitTimer = setInterval(function () {
    if (!window.KioskTabs) return;                     // framework (addons/kiosk-tabs.js) not ready yet
    if (!document.getElementById("weather")) return;   // base panel not in the DOM yet
    clearInterval(waitTimer); graft();
  }, 300);

  var gameView, menuEl, stageEl, canvas, ctx;
  var T = { s: 1, ox: 0, oy: 0 };
  var active = null, running = false, raf = 0, last = 0, now = 0;
  var mouseDown = false;

  function graft() {
    // Join the shared KioskTabs framework instead of hand-wiring our own tab.
    // KioskTabs owns the strip and puts ONE delegated click handler on it; on
    // every tab click it clears .active off every .fa-view and re-activates
    // only the view registered under that name. A bespoke tab with its own
    // click handler loses that race — our handler adds .active first, then the
    // framework's bubbles up, wipes it, and (finding no registered "games"
    // view) activates nothing. Result: the tab lights up but no menu shows.
    // Registering fixes it: now the framework knows "games" -> fa-games-view.
    gameView = window.KioskTabs.register("games", "Games", "fa-games-view");
    if (!gameView) return;

    // Pin the view inside the panel exactly like the tape view (clears the
    // tab strip on the left, 6px margins). width/height auto (!important)
    // cancel the inherited .fa-view height:100% so the bottom margin is honoured.
    gameView.style.position = "absolute";
    gameView.style.setProperty("top", "6px", "important");
    gameView.style.setProperty("left", "42px", "important");
    gameView.style.setProperty("right", "6px", "important");
    gameView.style.setProperty("bottom", "6px", "important");
    gameView.style.setProperty("width", "auto", "important");
    gameView.style.setProperty("height", "auto", "important");
    gameView.style.boxSizing = "border-box";

    injectStyles();

    var built = false, buildErr = null;
    try { buildBoard(gameView); built = true; }
    catch (e) { buildErr = e; }

    // KioskTabs flips .active on our view and fires kiosk:tabshown on each tab
    // click. Show the menu when Games is (re)selected — clicking the Games tab
    // again returns here — and stop the loop when another tab takes over so we
    // don't render off-screen.
    document.addEventListener("kiosk:tabshown", function (ev) {
      if (!ev || !ev.detail) return;
      if (ev.detail.view === "games") {
        if (built) showMenu();
        else showError("setup failed", buildErr);
      } else {
        stop(); active = null;
      }
    });
  }

  function showError(where, e) {
    var msg = (e && (e.stack || e.message)) ? (e.stack || e.message) : String(e);
    if (gameView) gameView.innerHTML =
      '<div style="color:#ffdf6b;background:#1a0f0f;font:13px ui-monospace,Menlo,monospace;' +
      'padding:14px;white-space:pre-wrap;word-break:break-word;border:1px solid #ff3b30;' +
      'border-radius:8px;min-height:120px;box-sizing:border-box;">GAMES ' + where + ':\n' + msg + '</div>';
  }

  function buildBoard(view) {
    view.innerHTML =
      '<div id="fa-games-root">' +
      '  <div id="fa-games-menu">' +
      '    <div class="fa-games-title">SELECT GAME</div>' +
      '    <div class="fa-games-grid">' +
      '      <button class="fa-games-btn" data-game="pong"    style="--acc:#33ff99">PONG</button>' +
      '      <button class="fa-games-btn" data-game="break"   style="--acc:#ffb000">BREAKOUT</button>' +
      '      <button class="fa-games-btn" data-game="swarm"   style="--acc:#ff5cc8">SWARM</button>' +
      '      <button class="fa-games-btn" data-game="missile" style="--acc:#ff3b30">MISSILE CMD</button>' +
      '      <button class="fa-games-btn" data-game="cavern"  style="--acc:#39d6ff">CAVERN</button>' +
      '      <button class="fa-games-btn" data-game="bubbles"  style="--acc:#b98cff">BUBBLES</button>' +
      '      <button class="fa-games-btn" data-game="chess"    style="--acc:#f2ece0">CHESS</button>' +
      '      <button class="fa-games-btn" data-game="checkers" style="--acc:#ff5c5c">CHECKERS</button>' +
      '      <button class="fa-games-btn" data-game="gradius"  style="--acc:#39d6ff">GRADIUS</button>' +
      '    </div>' +
      '    <div class="fa-games-hint">click the Games tab again to return here</div>' +
      '  </div>' +
      '  <div id="fa-games-stage" style="display:none">' +
      '    <canvas id="fa-games-canvas"></canvas>' +
      '  </div>' +
      "</div>";

    menuEl = view.querySelector("#fa-games-menu");
    stageEl = view.querySelector("#fa-games-stage");
    canvas = view.querySelector("#fa-games-canvas");
    ctx = canvas.getContext("2d");

    view.querySelectorAll(".fa-games-btn").forEach(function (b) {
      b.addEventListener("click", function () { launch(b.dataset.game); });
    });

    canvas.addEventListener("mousemove", function (e) {
      if (!active) return;
      var r = canvas.getBoundingClientRect();
      var sx = canvas.width / r.width, sy = canvas.height / r.height;
      active.move(((e.clientX - r.left) * sx - T.ox) / T.s, ((e.clientY - r.top) * sy - T.oy) / T.s);
    });
    canvas.addEventListener("mousedown", function () { mouseDown = true; if (active) active.click(); });
    canvas.addEventListener("mouseup", function () { mouseDown = false; });
    canvas.addEventListener("click", function () { if (active && !active._mousedownFires) active.click(); });
  }

  function showMenu() { stop(); active = null; if (menuEl) menuEl.style.display = ""; if (stageEl) stageEl.style.display = "none"; }

  function launch(name) {
    active = GAMES[name];
    if (!active) return;
    menuEl.style.display = "none";
    stageEl.style.display = "";
    fitCanvas();
    active.reset();
    start();
  }

  function start() { if (running) return; running = true; last = performance.now(); raf = requestAnimationFrame(frame); }
  function stop() { running = false; if (raf) cancelAnimationFrame(raf); raf = 0; }

  function fitCanvas() {
    var w = Math.max(320, stageEl.clientWidth | 0);
    var h = Math.max(240, stageEl.clientHeight | 0);
    if (canvas.width !== w || canvas.height !== h) { canvas.width = w; canvas.height = h; }
    if (active && active.resize) active.resize(canvas.width, canvas.height);
    var g = active || { LW: 800, LH: 480 };
    T.s = Math.min(canvas.width / g.LW, canvas.height / g.LH);
    T.ox = (canvas.width - g.LW * T.s) / 2;
    T.oy = (canvas.height - g.LH * T.s) / 2;
  }

  function frame(ts) {
    if (!gameView || !gameView.classList.contains("active") || !active) { running = false; return; }
    try {
      fitCanvas();
      now = ts;
      var dt = Math.min(0.04, (ts - last) / 1000);
      last = ts;
      active.update(dt, ts);
      ctx.setTransform(1, 0, 0, 1, 0, 0);
      ctx.clearRect(0, 0, canvas.width, canvas.height);
      ctx.fillStyle = "#080c08";
      ctx.fillRect(0, 0, canvas.width, canvas.height);
      ctx.setTransform(T.s, 0, 0, T.s, T.ox, T.oy);
      active.render();
    } catch (e) { running = false; showError("run error", e); return; }
    raf = requestAnimationFrame(frame);
  }

  // ── shared helpers ───────────────────────────────────────────────────────
  var MONO = "ui-monospace, Menlo, Consolas, monospace";
  function mix(a, b, t) { return "rgb(" + Math.round(a[0] + (b[0] - a[0]) * t) + "," + Math.round(a[1] + (b[1] - a[1]) * t) + "," + Math.round(a[2] + (b[2] - a[2]) * t) + ")"; }
  function speedCol(sp, base, max) { var t = (sp - base) / (max - base); t = Math.max(0, Math.min(1, t)); if (t < 0.5) return mix([51, 255, 153], [255, 176, 0], t / 0.5); return mix([255, 176, 0], [255, 59, 48], (t - 0.5) / 0.5); }
  function shade(hex, f) { var n = parseInt(hex.slice(1), 16); return "rgb(" + Math.round(((n >> 16) & 255) * f) + "," + Math.round(((n >> 8) & 255) * f) + "," + Math.round((n & 255) * f) + ")"; }
  function rr(x, y, w, h, r) { ctx.beginPath(); ctx.moveTo(x + r, y); ctx.arcTo(x + w, y, x + w, y + h, r); ctx.arcTo(x + w, y + h, x, y + h, r); ctx.arcTo(x, y + h, x, y, r); ctx.arcTo(x, y, x + w, y, r); ctx.closePath(); }
  function glowText(txt, x, y, col, font) { ctx.font = font; ctx.fillStyle = col; ctx.shadowColor = col; ctx.shadowBlur = 8; ctx.fillText(txt, x, y); ctx.shadowBlur = 0; }

  // ╔══════════════════════════════════════════════════════════════════════╗
  // ║  PONG                                                                  ║
  // ╚══════════════════════════════════════════════════════════════════════╝
  var Pong = (function () {
    var LW = 800, LH = 480, S;
    function reset() { S = { player: { x: 24, y: LH / 2 - 42, w: 12, h: 84 }, cpu: { x: LW - 36, y: LH / 2 - 42, w: 12, h: 84 }, ball: { x: LW / 2, y: LH / 2, r: 8, vx: 0, vy: 0, speed: 0 }, scoreP: 0, scoreC: 0, base: 320, max: 780, cpuMax: 430, phase: "ready", serveAt: 0 }; }
    function clamp(p) { if (p.y < 0) p.y = 0; if (p.y > LH - p.h) p.y = LH - p.h; }
    function serve(dir) { S.ball.x = LW / 2; S.ball.y = LH / 2; S.ball.speed = S.base; var a = (Math.random() * 0.6 - 0.3); S.ball.vx = Math.cos(a) * S.base * dir; S.ball.vy = Math.sin(a) * S.base; S.phase = "play"; }
    function move(lx, ly) { S.player.y = ly - S.player.h / 2; clamp(S.player); }
    function click() { if (S.phase === "over") { S.scoreP = 0; S.scoreC = 0; serve(Math.random() < 0.5 ? -1 : 1); } else if (S.phase === "ready") serve(Math.random() < 0.5 ? -1 : 1); }
    function bounce(p, dir) { var b = S.ball, rel = Math.max(-1, Math.min(1, (b.y - (p.y + p.h / 2)) / (p.h / 2))); b.speed = Math.min(S.max, b.speed + 28); var a = rel * 0.95; b.vx = Math.cos(a) * b.speed * dir; b.vy = Math.sin(a) * b.speed; b.x += dir * (b.r + 2); }
    function point(d) { if (S.scoreP >= 11 || S.scoreC >= 11) { S.phase = "over"; S.ball.speed = 0; } else serve(d); }
    function update(dt) {
      if (S.phase === "ready") { if (S.serveAt === 0) S.serveAt = now + 700; else if (now >= S.serveAt) serve(Math.random() < 0.5 ? -1 : 1); return; }
      if (S.phase !== "play") return;
      var b = S.ball, tg = b.y - S.cpu.h / 2;
      if (Math.abs(S.cpu.y - tg) > 10) { var dc = tg > S.cpu.y ? 1 : -1; S.cpu.y += dc * Math.min(S.cpuMax * dt, Math.abs(tg - S.cpu.y)); }
      clamp(S.cpu); b.x += b.vx * dt; b.y += b.vy * dt;
      if (b.y - b.r < 0) { b.y = b.r; b.vy = Math.abs(b.vy); }
      if (b.y + b.r > LH) { b.y = LH - b.r; b.vy = -Math.abs(b.vy); }
      if (b.vx < 0 && b.x - b.r <= S.player.x + S.player.w && b.x - b.r >= S.player.x - 6 && b.y >= S.player.y && b.y <= S.player.y + S.player.h) bounce(S.player, 1);
      if (b.vx > 0 && b.x + b.r >= S.cpu.x && b.x + b.r <= S.cpu.x + S.cpu.w + 6 && b.y >= S.cpu.y && b.y <= S.cpu.y + S.cpu.h) bounce(S.cpu, -1);
      if (b.x + b.r < 0) { S.scoreC++; point(1); } else if (b.x - b.r > LW) { S.scoreP++; point(-1); }
    }
    function glow(x, y, w, h, c) { ctx.shadowColor = c; ctx.shadowBlur = 10; ctx.fillStyle = c; ctx.fillRect(x, y, w, h); ctx.shadowBlur = 0; }
    function render() {
      ctx.strokeStyle = "rgba(51,255,153,0.25)"; ctx.lineWidth = 3; ctx.setLineDash([10, 14]); ctx.beginPath(); ctx.moveTo(LW / 2, 0); ctx.lineTo(LW / 2, LH); ctx.stroke(); ctx.setLineDash([]);
      ctx.fillStyle = "rgba(51,255,153,0.85)"; ctx.textAlign = "center"; ctx.font = "bold 64px " + MONO;
      ctx.fillText(String(S.scoreP), LW * 0.30, LH * 0.22); ctx.fillText(String(S.scoreC), LW * 0.70, LH * 0.22);
      glow(S.player.x, S.player.y, S.player.w, S.player.h, "#33ff99"); glow(S.cpu.x, S.cpu.y, S.cpu.w, S.cpu.h, "#33ff99");
      var c = speedCol(S.ball.speed, S.base, S.max); ctx.shadowColor = c; ctx.shadowBlur = 14; ctx.fillStyle = c; ctx.beginPath(); ctx.arc(S.ball.x, S.ball.y, S.ball.r, 0, Math.PI * 2); ctx.fill(); ctx.shadowBlur = 0;
      if (S.phase === "over") { var won = S.scoreP > S.scoreC; ctx.fillStyle = won ? "#33ff99" : "#ff3b30"; ctx.font = "bold 46px " + MONO; ctx.fillText(won ? "YOU WIN" : "CPU WINS", LW / 2, LH / 2); ctx.fillStyle = "rgba(51,255,153,0.6)"; ctx.font = "14px " + MONO; ctx.fillText("click for a new game", LW / 2, LH / 2 + 30); }
    }
    return { LW: LW, LH: LH, reset: reset, move: move, click: click, update: update, render: render };
  })();

  // ╔══════════════════════════════════════════════════════════════════════╗
  // ║  BREAKOUT  (layouts + bonus capsules + persistent high score)          ║
  // ╚══════════════════════════════════════════════════════════════════════╝
  var Break = (function () {
    var LW = 800, LH = 520, S, KEY = "fa_hi_breakout";
    var LAYOUTS = [
      ["xxxxxxxxx", "xxxxxxxxx", "xxxxxxxxx", "xxxxxxxxx", "xxxxxxxxx", "xxxxxxxxx"],
      ["....h....", "...xxx...", "..xxxxx..", ".xxxxxxx.", "xxxxxxxxx"],
      ["x.x.x.x.x", "x.x.x.x.x", "x.x.x.x.x", "x.x.x.x.x", "x.x.x.x.x", "x.x.x.x.x"],
      ["x.x.x.x.x", ".x.x.x.x.", "x.x.x.x.x", ".x.x.x.x.", "x.x.x.x.x", ".x.x.x.x."],
      ["hhhhhhhhh", "x.......x", "x.xxxxx.x", "x.x...x.x", "x.xxxxx.x", "xhh...hhx"],
      ["xx.....xx", ".xx...xx.", "..xx.xx..", "...xxx...", "..xx.xx..", ".xx...xx."]
    ];
    var BAND = [{ c: "#ff3b30", p: 50 }, { c: "#ff3b30", p: 50 }, { c: "#ffb000", p: 30 }, { c: "#ffb000", p: 30 }, { c: "#33ff99", p: 10 }, { c: "#33ff99", p: 10 }, { c: "#33ff99", p: 10 }];
    var DROP = 0.20;
    var CAP_TABLE = ["slow", "slow", "wide", "wide", "multi", "life", "catch", "fast", "shrink", "slow", "wide", "multi"];
    var CAP_COL = { slow: "#7aa6ff", fast: "#ff7a3d", wide: "#33ff99", shrink: "#ff3b30", multi: "#39d6ff", life: "#5bff8c", catch: "#b98cff" };
    var CAP_CHAR = { slow: "S", fast: "F", wide: "W", shrink: "X", multi: "M", life: "+", catch: "C" };
    function reset() { S = { paddle: { x: LW / 2 - 60, y: LH - 34, w: 120, baseW: 120, h: 14 }, balls: [], bricks: [], caps: [], score: 0, lives: 3, level: 1, base: 300, max: 760, padScale: 1, sticky: false, slowUntil: 0, fastUntil: 0, phase: "ready", hi: hiGet(KEY) }; buildLevel(); }
    function clearBuffs() { S.padScale = 1; S.sticky = false; S.slowUntil = 0; S.fastUntil = 0; S.paddle.w = S.paddle.baseW; }
    function buildLevel() { buildBricks(LAYOUTS[(S.level - 1) % LAYOUTS.length]); S.caps = []; park(); S.phase = "ready"; }
    function nextLevel() { S.level++; S.base = Math.min(460, S.base + 18); clearBuffs(); buildLevel(); }
    function buildBricks(grid) { S.bricks = []; var rows = grid.length, cols = grid[0].length, pad = 6, top = 64, aw = LW - pad * (cols + 1), bw = aw / cols, bh = 24; for (var r = 0; r < rows; r++) { var band = BAND[Math.min(r, BAND.length - 1)]; for (var c = 0; c < cols; c++) { var ch = grid[r].charAt(c); if (ch === ".") continue; var hard = ch === "h"; S.bricks.push({ x: pad + c * (bw + pad), y: top + r * (bh + pad), w: bw, h: bh, hp: hard ? 2 : 1, maxhp: hard ? 2 : 1, alive: true, col: hard ? "#6fb7d6" : band.c, pts: hard ? 40 : band.p }); } } }
    function park() { S.balls = [{ x: S.paddle.x + S.paddle.w / 2, y: S.paddle.y - 9, vx: 0, vy: 0, r: 8, speed: 0, stuck: true }]; }
    function renorm(b) { var m = Math.hypot(b.vx, b.vy) || 1; b.vx = b.vx / m * b.speed; b.vy = b.vy / m * b.speed; }
    function release() { var l = false; for (var i = 0; i < S.balls.length; i++) { var b = S.balls[i]; if (b.stuck) { b.stuck = false; b.speed = S.base; var a = -Math.PI / 3 + Math.random() * (Math.PI / 3); b.vx = Math.cos(a) * S.base * (Math.random() < 0.5 ? -1 : 1); b.vy = -Math.abs(Math.sin(a) * S.base) - 140; renorm(b); l = true; } } if (l && S.phase === "ready") S.phase = "play"; }
    function clampP() { if (S.paddle.x < 0) S.paddle.x = 0; if (S.paddle.x > LW - S.paddle.w) S.paddle.x = LW - S.paddle.w; }
    function setScale(s) { var cx = S.paddle.x + S.paddle.w / 2; S.padScale = s; S.paddle.w = Math.max(60, Math.min(LW * 0.5, S.paddle.baseW * s)); S.paddle.x = cx - S.paddle.w / 2; clampP(); }
    function move(lx) { S.paddle.x = lx - S.paddle.w / 2; clampP(); }
    function persist() { if (S.score > S.hi) { S.hi = S.score; hiSet(KEY, S.hi); } }
    function click() { if (S.phase === "ready") release(); else if (S.phase === "over") reset(); else if (S.phase === "won") nextLevel(); else if (S.phase === "play") release(); }
    function speedMul() { return now < S.fastUntil ? 1.5 : now < S.slowUntil ? 0.6 : 1; }
    function dropCap(br) { var k = CAP_TABLE[(Math.random() * CAP_TABLE.length) | 0]; S.caps.push({ x: br.x + br.w / 2 - 14, y: br.y, w: 28, h: 18, kind: k }); }
    function applyCap(kind) {
      if (kind === "wide") setScale(1.7); else if (kind === "shrink") setScale(0.6);
      else if (kind === "slow") { S.slowUntil = now + 9000; S.fastUntil = 0; }
      else if (kind === "fast") { S.fastUntil = now + 8000; S.slowUntil = 0; }
      else if (kind === "catch") S.sticky = true;
      else if (kind === "life") { S.lives++; S.score += 50; }
      else if (kind === "multi") { var add = []; for (var i = 0; i < S.balls.length && S.balls.length + add.length < 5; i++) { var b = S.balls[i]; if (b.stuck) continue; for (var n2 = 0; n2 < 2; n2++) { var na = Math.atan2(b.vy, b.vx) + (n2 === 0 ? 0.4 : -0.4); add.push({ x: b.x, y: b.y, r: b.r, speed: b.speed, stuck: false, vx: Math.cos(na) * b.speed, vy: Math.sin(na) * b.speed }); } } S.balls = S.balls.concat(add).slice(0, 5); }
    }
    function update(dt) {
      if (S.score > S.hi) S.hi = S.score;
      if (S.phase === "ready") { for (var q = 0; q < S.balls.length; q++) { var bb = S.balls[q]; if (bb.stuck) { bb.x = S.paddle.x + S.paddle.w / 2; bb.y = S.paddle.y - 9; } } return; }
      if (S.phase !== "play") return;
      var mul = speedMul();
      for (var ci = S.caps.length - 1; ci >= 0; ci--) { var cap = S.caps[ci]; cap.y += 150 * dt; if (cap.y + cap.h >= S.paddle.y && cap.y <= S.paddle.y + S.paddle.h && cap.x + cap.w >= S.paddle.x && cap.x <= S.paddle.x + S.paddle.w) { applyCap(cap.kind); S.caps.splice(ci, 1); } else if (cap.y > LH) S.caps.splice(ci, 1); }
      for (var i = S.balls.length - 1; i >= 0; i--) {
        var b = S.balls[i];
        if (b.stuck) { b.x = S.paddle.x + S.paddle.w / 2; b.y = S.paddle.y - 9; continue; }
        b.speed = Math.min(S.max, b.speed + 5 * dt); renorm(b);
        b.x += b.vx * dt * mul; b.y += b.vy * dt * mul;
        if (b.x - b.r < 0) { b.x = b.r; b.vx = Math.abs(b.vx); }
        if (b.x + b.r > LW) { b.x = LW - b.r; b.vx = -Math.abs(b.vx); }
        if (b.y - b.r < 0) { b.y = b.r; b.vy = Math.abs(b.vy); }
        if (b.vy > 0 && b.y + b.r >= S.paddle.y && b.y + b.r <= S.paddle.y + S.paddle.h + 10 && b.x >= S.paddle.x && b.x <= S.paddle.x + S.paddle.w) {
          if (S.sticky) { b.stuck = true; b.vx = 0; b.vy = 0; }
          else { var rel = Math.max(-1, Math.min(1, (b.x - (S.paddle.x + S.paddle.w / 2)) / (S.paddle.w / 2))), ang = rel * 1.05; b.speed = Math.min(S.max, b.speed + 8); b.vx = Math.sin(ang) * b.speed; b.vy = -Math.abs(Math.cos(ang) * b.speed); b.y = S.paddle.y - b.r - 1; }
        }
        for (var k = 0; k < S.bricks.length; k++) {
          var br = S.bricks[k]; if (!br.alive) continue;
          if (b.x + b.r > br.x && b.x - b.r < br.x + br.w && b.y + b.r > br.y && b.y - b.r < br.y + br.h) {
            br.hp--; if (br.hp <= 0) { br.alive = false; S.score += br.pts; if (Math.random() < DROP) dropCap(br); } else S.score += 5;
            var oL = (b.x + b.r) - br.x, oR = (br.x + br.w) - (b.x - b.r), oT = (b.y + b.r) - br.y, oB = (br.y + br.h) - (b.y - b.r);
            if (Math.min(oL, oR) < Math.min(oT, oB)) b.vx = -b.vx; else b.vy = -b.vy; renorm(b); break;
          }
        }
        if (b.y - b.r > LH) S.balls.splice(i, 1);
      }
      if (S.balls.length === 0) { S.lives--; if (S.lives <= 0) { S.phase = "over"; persist(); } else { clearBuffs(); park(); S.phase = "ready"; } return; }
      var any = false; for (var j = 0; j < S.bricks.length; j++) { if (S.bricks[j].alive) { any = true; break; } }
      if (!any) { S.phase = "won"; persist(); for (var z = 0; z < S.balls.length; z++) S.balls[z].speed = 0; }
    }
    function render() {
      for (var i = 0; i < S.bricks.length; i++) { var br = S.bricks[i]; if (!br.alive) continue; var col = br.col; if (br.maxhp > 1 && br.hp < br.maxhp) col = shade(br.col, 0.6); ctx.shadowColor = col; ctx.shadowBlur = 7; ctx.fillStyle = col; ctx.fillRect(br.x, br.y, br.w, br.h); }
      ctx.shadowBlur = 0;
      for (var c = 0; c < S.caps.length; c++) { var cap = S.caps[c], cc = CAP_COL[cap.kind]; ctx.fillStyle = cc; ctx.shadowColor = cc; ctx.shadowBlur = 8; rr(cap.x, cap.y, cap.w, cap.h, 5); ctx.fill(); ctx.shadowBlur = 0; ctx.fillStyle = "#04150c"; ctx.font = "bold 14px " + MONO; ctx.textAlign = "center"; ctx.fillText(CAP_CHAR[cap.kind], cap.x + cap.w / 2, cap.y + cap.h - 4); }
      ctx.shadowColor = "#33ff99"; ctx.shadowBlur = 10; ctx.fillStyle = S.padScale < 1 ? "#ff8c80" : "#33ff99"; rr(S.paddle.x, S.paddle.y, S.paddle.w, S.paddle.h, 5); ctx.fill(); ctx.shadowBlur = 0;
      for (var bI = 0; bI < S.balls.length; bI++) { var b = S.balls[bI], bc = speedCol(b.speed, S.base, S.max); ctx.shadowColor = bc; ctx.shadowBlur = 14; ctx.fillStyle = bc; ctx.beginPath(); ctx.arc(b.x, b.y, b.r, 0, Math.PI * 2); ctx.fill(); ctx.shadowBlur = 0; }
      ctx.fillStyle = "rgba(51,255,153,0.85)"; ctx.textAlign = "left"; ctx.font = "bold 22px " + MONO; ctx.fillText("SCORE " + S.score, 12, 32);
      ctx.textAlign = "center"; ctx.fillStyle = "rgba(255,176,0,0.9)"; ctx.fillText("HI " + S.hi, LW / 2, 32);
      ctx.textAlign = "right"; ctx.fillStyle = "rgba(51,255,153,0.85)"; ctx.fillText("LVL " + S.level + "   BALLS " + S.lives, LW - 12, 32);
      var buffs = []; if (now < S.fastUntil) buffs.push("FAST"); if (now < S.slowUntil) buffs.push("SLOW"); if (S.sticky) buffs.push("CATCH"); if (S.padScale > 1) buffs.push("WIDE"); if (S.padScale < 1) buffs.push("NARROW");
      if (buffs.length) { ctx.textAlign = "center"; ctx.font = "13px " + MONO; ctx.fillStyle = "rgba(57,214,255,0.8)"; ctx.fillText(buffs.join("  \u00b7  "), LW / 2, 54); }
      ctx.textAlign = "center"; ctx.font = "14px " + MONO;
      if (S.phase === "ready") { ctx.fillStyle = "rgba(51,255,153,0.6)"; ctx.fillText("move to aim \u00b7 click to launch", LW / 2, LH - 16); }
      else if (S.phase === "over") { ctx.fillStyle = "#ff3b30"; ctx.font = "bold 46px " + MONO; ctx.fillText("GAME OVER", LW / 2, LH / 2); ctx.fillStyle = "rgba(51,255,153,0.6)"; ctx.font = "14px " + MONO; ctx.fillText("click to play again", LW / 2, LH / 2 + 32); }
      else if (S.phase === "won") { ctx.fillStyle = "#33ff99"; ctx.font = "bold 38px " + MONO; ctx.fillText("LEVEL CLEAR", LW / 2, LH / 2); ctx.fillStyle = "rgba(51,255,153,0.6)"; ctx.font = "14px " + MONO; ctx.fillText("click for the next level", LW / 2, LH / 2 + 32); }
    }
    return { LW: LW, LH: LH, reset: reset, move: move, click: click, update: update, render: render };
  })();

  // ╔══════════════════════════════════════════════════════════════════════╗
  // ║  SWARM  (Galaga/Galaxian homage: dives, capture, bonus waves, bosses)  ║
  // ╚══════════════════════════════════════════════════════════════════════╝
  var Swarm = (function () {
    var LW = 800, LH = 600, S, KEY = "fa_hi_swarm";
    var COLS = 8;
    var TYPECOL = { grunt: "#39d6ff", wasp: "#ff5cc8", captor: "#ffd23d", boss: "#ff7a3d" };
    var TYPEPTS = { grunt: 50, wasp: 80, captor: 150, boss: 800 };

    function reset() {
      S = {
        player: { x: LW / 2, y: LH - 46, w: 30, h: 20, dead: false, dual: false, respawnAt: 0, invulUntil: 0, cd: 0 },
        bullets: [], ebullets: [], enemies: [], rescue: null, beam: null,
        score: 0, lives: 3, level: 1, hi: hiGet(KEY),
        phase: "play", t: 0, sway: 0, diveTimer: 0, clearedAt: 0, waveType: "normal", msg: "", msgUntil: 0
      };
      buildWave();
    }
    function persist() { if (S.score > S.hi) { S.hi = S.score; hiSet(KEY, S.hi); } }
    function slotX(c) { var sx = 78; return LW / 2 - (COLS - 1) * sx / 2 + c * sx; }
    function mkEnemy(type, hx, hy) {
      return { type: type, hx: hx, hy: hy, x: hx, y: -40 - Math.random() * 220, state: "enter",
        alive: true, hp: type === "boss" ? (16 + S.level * 3) : 1, maxhp: type === "boss" ? (16 + S.level * 3) : 1,
        col: TYPECOL[type], pts: TYPEPTS[type], diveT: 0, baseX: hx, hasCaptive: false, fireCd: 1 + Math.random() * 2, bx: 0 };
    }
    function buildWave() {
      S.enemies = []; S.bullets = []; S.ebullets = []; S.beam = null; S.rescue = null; S.diveTimer = 0;
      var lvl = S.level;
      if (lvl % 5 === 0) { S.waveType = "boss"; buildBoss(); flash("BOSS"); }
      else if (lvl % 3 === 0) { S.waveType = "bonus"; buildBonus(); flash("BONUS WAVE"); }
      else { S.waveType = "normal"; buildFormation(); }
    }
    function buildFormation() {
      var rows = 5;
      for (var r = 0; r < rows; r++) {
        for (var c = 0; c < COLS; c++) {
          var type;
          if (r === 0) { if (c < 2 || c > 5) continue; type = "captor"; }
          else if (r <= 2) type = "wasp";
          else type = "grunt";
          S.enemies.push(mkEnemy(type, slotX(c), 80 + r * 50));
        }
      }
    }
    function buildBoss() {
      var b = mkEnemy("boss", LW / 2, 110); b.w = 90; b.h = 60; b.dir = 1; b.fireCd = 1.4; S.enemies.push(b);
      for (var c = 1; c < COLS - 1; c++) S.enemies.push(mkEnemy("grunt", slotX(c), 210));
    }
    function buildBonus() {
      var n = 14;
      for (var i = 0; i < n; i++) {
        var e = mkEnemy(i % 2 ? "wasp" : "grunt", slotX(i % COLS), 0);
        e.state = "fly"; e.x = -60 - (i * 70); e.y = 90 + (i % 3) * 40; e.flyT = i * 0.18; e.alive = true;
        S.enemies.push(e);
      }
    }
    function flash(m) { S.msg = m; S.msgUntil = now + 1600; }

    function move(lx) { S.player.x = Math.max(S.player.w / 2, Math.min(LW - S.player.w / 2, lx)); }
    function click() {
      if (S.phase === "over") { reset(); return; }
      if (S.phase !== "play" || S.player.dead) return;
      if (now < S.player.cd) return;
      var cap = S.player.dual ? 4 : 2;
      if (S.bullets.length >= cap) return;
      S.player.cd = now + 200;
      if (S.player.dual) { S.bullets.push({ x: S.player.x - 12, y: S.player.y - 12, vy: -640 }); S.bullets.push({ x: S.player.x + 12, y: S.player.y - 12, vy: -640 }); }
      else S.bullets.push({ x: S.player.x, y: S.player.y - 12, vy: -640 });
    }

    function hitPlayer() {
      if (S.player.dead || now < S.player.invulUntil) return;
      if (S.player.dual) { S.player.dual = false; S.player.invulUntil = now + 1200; return; }
      S.lives--; S.player.dead = true; S.player.respawnAt = now + 1200;
      if (S.lives <= 0) { S.phase = "over"; persist(); }
    }

    function update(dt) {
      if (S.score > S.hi) S.hi = S.score;
      if (S.phase === "over") return;
      S.t += dt; S.sway = Math.sin(S.t * 0.9) * 26;

      if (S.phase === "cleared") { if (now >= S.clearedAt) { S.level++; S.phase = "play"; buildWave(); } return; }

      // respawn
      if (S.player.dead && now >= S.player.respawnAt && S.lives > 0) { S.player.dead = false; S.player.invulUntil = now + 1500; }

      // rescue ship descending
      if (S.rescue) { S.rescue.y += 260 * dt; S.rescue.x += (S.player.x - S.rescue.x) * Math.min(1, dt * 4); if (S.rescue.y >= S.player.y - 4) { S.player.dual = true; S.rescue = null; S.score += 1000; } }

      // player bullets
      for (var i = S.bullets.length - 1; i >= 0; i--) { var bl = S.bullets[i]; bl.y += bl.vy * dt; if (bl.y < -10) { S.bullets.splice(i, 1); continue; } }

      // enemy AI
      var diveInterval = Math.max(0.45, 1.5 - S.level * 0.08);
      S.diveTimer += dt;
      var formCount = 0, formList = [];
      for (var a = 0; a < S.enemies.length; a++) { if (S.enemies[a].state === "form") { formCount++; formList.push(S.enemies[a]); } }
      if (S.waveType !== "bonus" && S.diveTimer >= diveInterval && formList.length) {
        S.diveTimer = 0;
        var pick = formList[(Math.random() * formList.length) | 0];
        pick.state = "dive"; pick.diveT = 0; pick.baseX = pick.x;
        pick.beamDive = (pick.type === "captor" && !pick.hasCaptive && !S.player.dual && Math.random() < 0.5);
      }

      for (var e = S.enemies.length - 1; e >= 0; e--) {
        var en = S.enemies[e];
        if (en.type === "boss") updateBoss(en, dt);
        else if (en.state === "enter") { var ty = en.hy; en.y += 320 * dt; en.x += (en.hx + S.sway - en.x) * Math.min(1, dt * 3); if (en.y >= ty) { en.y = ty; en.state = "form"; } }
        else if (en.state === "form") { en.x = en.hx + S.sway; en.y = en.hy; en.fireCd -= dt; if (en.fireCd <= 0) { if (Math.random() < 0.08) fireAtPlayer(en); en.fireCd = 4 + Math.random() * 4; } }
        else if (en.state === "dive") { updateDive(en, dt); }
        else if (en.state === "fly") { updateFly(en, dt); }

        // collide with player bullets
        if (en.alive) {
          for (var bi = S.bullets.length - 1; bi >= 0; bi--) {
            var pb = S.bullets[bi];
            var hw = (en.w || 26) / 2, hh = (en.h || 20) / 2;
            if (Math.abs(pb.x - en.x) < hw && Math.abs(pb.y - en.y) < hh) {
              S.bullets.splice(bi, 1); en.hp--;
              if (en.hp <= 0) { en.alive = false; S.score += en.pts + (S.waveType === "bonus" ? 50 : 0); if (en.hasCaptive) { S.rescue = { x: en.x, y: en.y }; } S.enemies.splice(e, 1); }
              break;
            }
          }
        }
        // body collide with player
        if (en.alive && !S.player.dead && now >= S.player.invulUntil && (en.state === "dive" || en.type === "boss")) {
          if (Math.abs(en.x - S.player.x) < ((en.w || 26) / 2 + S.player.w / 2) && Math.abs(en.y - S.player.y) < ((en.h || 20) / 2 + S.player.h / 2)) {
            if (S.waveType !== "bonus") hitPlayer();
          }
        }
      }

      // capture beam
      if (S.beam) {
        if (now > S.beam.until || !S.beam.owner.alive) S.beam = null;
        else if (!S.player.dead && now >= S.player.invulUntil && Math.abs(S.player.x - S.beam.x) < S.beam.w / 2 + S.player.w / 2) {
          // captured
          S.beam.owner.hasCaptive = true; S.beam = null; S.lives--; S.player.dead = true; S.player.respawnAt = now + 1400;
          if (S.lives <= 0) { S.phase = "over"; persist(); }
        }
      }

      // enemy bullets
      for (var k = S.ebullets.length - 1; k >= 0; k--) {
        var eb = S.ebullets[k]; eb.x += eb.vx * dt; eb.y += eb.vy * dt;
        if (eb.y > LH + 10 || eb.x < -10 || eb.x > LW + 10) { S.ebullets.splice(k, 1); continue; }
        if (!S.player.dead && now >= S.player.invulUntil && Math.abs(eb.x - S.player.x) < S.player.w / 2 && Math.abs(eb.y - S.player.y) < S.player.h / 2) { S.ebullets.splice(k, 1); hitPlayer(); }
      }

      // wave clear
      if (S.enemies.length === 0 && S.phase === "play") { S.phase = "cleared"; S.clearedAt = now + 1400; persist(); flash(S.waveType === "bonus" ? "BONUS COMPLETE" : "WAVE " + S.level + " CLEAR"); }
    }

    function fireAtPlayer(en) { var dx = S.player.x - en.x, dy = S.player.y - en.y, m = Math.hypot(dx, dy) || 1, sp = 170; S.ebullets.push({ x: en.x, y: en.y + 10, vx: dx / m * sp, vy: dy / m * sp }); }
    function updateDive(en, dt) {
      en.diveT += dt;
      if (en.beamDive) {
        var targetY = LH * 0.5;
        if (en.y < targetY && !en.beaming) { en.y += 300 * dt; en.x = en.baseX + Math.sin(en.diveT * 3) * 40; }
        else { en.beaming = true; if (!S.beam) S.beam = { x: en.x, w: 40, until: now + 1500, owner: en }; en.beamHold = (en.beamHold || 0) + dt; if (en.beamHold > 1.6) { en.beamDive = false; en.beaming = false; en.beamHold = 0; en.returning = true; } }
        if (en.returning) { en.y -= 260 * dt; if (en.y <= en.hy) { en.y = en.hy; en.state = "form"; en.returning = false; } }
      } else {
        en.y += 300 * dt; en.x = en.baseX + Math.sin(en.diveT * 4) * 90;
        if (en.fireCd === undefined) en.fireCd = 0; en.fireCd -= dt; if (en.fireCd <= 0) { if (Math.random() < 0.5) fireAtPlayer(en); en.fireCd = 1.4; }
        if (en.y > LH + 30) { en.y = -30; en.state = "enter"; en.fireCd = 1 + Math.random(); }
      }
    }
    function updateFly(en, dt) {
      en.flyT -= dt; if (en.flyT > 0) return;
      en.x += 200 * dt; en.y = 90 + Math.sin(en.x * 0.02) * 80 + (en.type === "wasp" ? 40 : 0);
      if (en.x > LW + 60) { en.alive = false; for (var z = 0; z < S.enemies.length; z++) if (S.enemies[z] === en) { S.enemies.splice(z, 1); break; } }
    }
    function updateBoss(b, dt) {
      if (b.state === "enter") { b.y += 200 * dt; if (b.y >= b.hy) { b.y = b.hy; b.state = "form"; } return; }
      b.x += (b.dir || 1) * 90 * dt; if (b.x < b.w / 2 + 10) { b.x = b.w / 2 + 10; b.dir = 1; } if (b.x > LW - b.w / 2 - 10) { b.x = LW - b.w / 2 - 10; b.dir = -1; }
      b.fireCd -= dt;
      if (b.fireCd <= 0) {
        b.fireCd = Math.max(1.6, 2.6 - S.level * 0.04);
        var shots = 2 + Math.floor(S.level / 10);
        for (var i = 0; i < shots; i++) { var ang = Math.PI / 2 + (i - (shots - 1) / 2) * 0.34; var sp = 160; S.ebullets.push({ x: b.x, y: b.y + b.h / 2, vx: Math.cos(ang) * sp, vy: Math.sin(ang) * sp }); }
      }
    }

    // ── pixel-art sprites (each row is a string; chars map to colours) ──────
    // .=empty  X=main  L=light/accent  D=dark/outline  E=engine glow  W=window
    var SPR = {
      player: ["....X....", "...XXX...", "...XLX...", "..XXXXX..", ".XXXLXXX.", "XX XXX XX".replace(/ /g, "X"), "X.XLXLX.X", "..E.X.E..", "...E.E..."],
      grunt:  [".D.....D.", "DLD...DLD", "DLLDXDLLD", ".DLLLLLD.", "..DXLXD..", ".XLLLLLX.", "X.D.X.D.X", ".X.....X."],
      wasp:   ["..L...L..", ".LLL.LLL.", "LLDLXLDLL", ".LLDXDLL.", "..LXLXL..", ".LLDXDLL.", "L.L.X.L.L", "..L.X.L.."],
      captor: ["...LLL...", "..LDLDL..", ".LLDXDLL.", "LLDXLXDLL", "LDLXLXLDL", ".LDLLLDL.", "..LXLXL..", ".L.D.D.L."]
    };
    var PAL = {
      player: { X: "#33ff99", L: "#b8ffe0", D: "#0c5a38", E: "#fff2a8", W: "#d8fff0" },
      grunt:  { X: "#0b7bb0", L: "#8fe6ff", D: "#063b56" },
      wasp:   { X: "#b0207e", L: "#ff9ad8", D: "#5e0f43" },
      captor: { X: "#caa215", L: "#ffe884", D: "#6e560a" }
    };
    function drawSprite(grid, pal, cx, cy, px, glow, alpha) {
      var rows = grid.length, cols = grid[0].length;
      var ox = cx - (cols * px) / 2, oy = cy - (rows * px) / 2;
      ctx.save();
      if (alpha != null) ctx.globalAlpha = alpha;
      if (glow) { ctx.shadowColor = glow; ctx.shadowBlur = 9; }
      for (var r = 0; r < rows; r++) {
        for (var c = 0; c < cols; c++) {
          var ch = grid[r].charAt(c); if (ch === "." || ch === " ") continue;
          var col = pal[ch]; if (!col) continue;
          ctx.fillStyle = col;
          ctx.fillRect(Math.round(ox + c * px), Math.round(oy + r * px), Math.ceil(px), Math.ceil(px));
        }
      }
      ctx.restore();
    }
    function drawShip(x, y, col, ghost) {
      drawSprite(SPR.player, PAL.player, x, y, 3.4, ghost ? null : "#33ff99", ghost ? 0.4 : 1);
    }
    function drawEnemy(en) {
      var x = en.x, y = en.y;
      if (en.type === "boss") {
        // big detailed flagship
        var g = ctx.createLinearGradient(x, y - en.h / 2, x, y + en.h / 2);
        g.addColorStop(0, "#ffb06a"); g.addColorStop(1, "#c2451a");
        ctx.fillStyle = g; ctx.shadowColor = "#ff7a3d"; ctx.shadowBlur = 18;
        ctx.beginPath();
        ctx.moveTo(x - en.w / 2, y); ctx.lineTo(x - en.w / 2 + 16, y - en.h / 2);
        ctx.lineTo(x + en.w / 2 - 16, y - en.h / 2); ctx.lineTo(x + en.w / 2, y);
        ctx.lineTo(x + en.w / 2 - 22, y + en.h / 2); ctx.lineTo(x - en.w / 2 + 22, y + en.h / 2);
        ctx.closePath(); ctx.fill(); ctx.shadowBlur = 0;
        // armour ridges
        ctx.strokeStyle = "rgba(255,240,200,0.5)"; ctx.lineWidth = 2;
        ctx.beginPath(); ctx.moveTo(x - en.w / 2 + 10, y); ctx.lineTo(x + en.w / 2 - 10, y); ctx.stroke();
        // glowing eyes
        ctx.fillStyle = "#fff2cc"; ctx.shadowColor = "#fff2cc"; ctx.shadowBlur = 10;
        ctx.beginPath(); ctx.arc(x - 20, y - 6, 6, 0, Math.PI * 2); ctx.arc(x + 20, y - 6, 6, 0, Math.PI * 2); ctx.fill(); ctx.shadowBlur = 0;
        ctx.fillStyle = "#7a1a00"; ctx.beginPath(); ctx.arc(x - 20, y - 6, 2.5, 0, Math.PI * 2); ctx.arc(x + 20, y - 6, 2.5, 0, Math.PI * 2); ctx.fill();
        // hp bar
        var fw = en.w * (en.hp / en.maxhp);
        ctx.fillStyle = "#3a0d0d"; ctx.fillRect(x - en.w / 2, y - en.h / 2 - 12, en.w, 6);
        ctx.fillStyle = "#5bff8c"; ctx.fillRect(x - en.w / 2, y - en.h / 2 - 12, Math.max(0, fw), 6);
        return;
      }
      var grid = SPR[en.type] || SPR.grunt, pal = PAL[en.type] || PAL.grunt;
      // gentle wing-flap by nudging sprite scale with time
      var px = 2.8 + Math.sin(S.t * 6 + en.hx) * 0.12;
      drawSprite(grid, pal, x, y, px, en.col, 1);
      if (en.hasCaptive) drawShip(x, y + 24, "#33ff99", true);
    }
    function render() {
      // starfield
      ctx.fillStyle = "rgba(255,255,255,0.5)";
      for (var s = 0; s < 40; s++) { var sy = (s * 53 + (S.t * 40) % LH) % LH; var sx = (s * 197) % LW; ctx.globalAlpha = (s % 5) / 6 + 0.2; ctx.fillRect(sx, sy, 2, 2); }
      ctx.globalAlpha = 1;

      for (var e = 0; e < S.enemies.length; e++) if (S.enemies[e].alive) drawEnemy(S.enemies[e]);

      if (S.beam) { ctx.fillStyle = "rgba(255,210,61,0.18)"; ctx.beginPath(); ctx.moveTo(S.beam.x - 8, S.beam.owner.y); ctx.lineTo(S.beam.x - S.beam.w / 2, LH); ctx.lineTo(S.beam.x + S.beam.w / 2, LH); ctx.lineTo(S.beam.x + 8, S.beam.owner.y); ctx.closePath(); ctx.fill(); }

      ctx.fillStyle = "#9bff5b"; ctx.shadowColor = "#9bff5b"; ctx.shadowBlur = 6;
      for (var b = 0; b < S.bullets.length; b++) ctx.fillRect(S.bullets[b].x - 2, S.bullets[b].y - 8, 4, 12);
      ctx.shadowBlur = 0;
      ctx.fillStyle = "#ff5cc8";
      for (var eb = 0; eb < S.ebullets.length; eb++) { ctx.beginPath(); ctx.arc(S.ebullets[eb].x, S.ebullets[eb].y, 4, 0, Math.PI * 2); ctx.fill(); }

      if (S.rescue) drawShip(S.rescue.x, S.rescue.y, "#33ff99", true);
      if (!S.player.dead) {
        var blink = now < S.player.invulUntil && (((now / 120) | 0) % 2 === 0);
        if (!blink) {
          if (S.player.dual) { drawShip(S.player.x - 16, S.player.y, "#33ff99"); drawShip(S.player.x + 16, S.player.y, "#33ff99"); }
          else drawShip(S.player.x, S.player.y, "#33ff99");
        }
      }

      ctx.textAlign = "left"; ctx.font = "bold 22px " + MONO; ctx.fillStyle = "rgba(51,255,153,0.9)"; ctx.fillText("SCORE " + S.score, 12, 30);
      ctx.textAlign = "center"; ctx.fillStyle = "rgba(255,176,0,0.95)"; ctx.fillText("HI " + S.hi, LW / 2, 30);
      ctx.textAlign = "right"; ctx.fillStyle = "rgba(51,255,153,0.9)"; ctx.fillText("WAVE " + S.level + "   SHIPS " + Math.max(0, S.lives), LW - 12, 30);

      if (now < S.msgUntil) { ctx.textAlign = "center"; glowText(S.msg, LW / 2, LH * 0.4, "#ffd23d", "bold 40px " + MONO); }
      if (S.phase === "over") { ctx.textAlign = "center"; glowText("GAME OVER", LW / 2, LH / 2, "#ff3b30", "bold 48px " + MONO); ctx.fillStyle = "rgba(51,255,153,0.7)"; ctx.font = "15px " + MONO; ctx.fillText("click to play again", LW / 2, LH / 2 + 34); }
    }
    return { LW: LW, LH: LH, reset: reset, move: move, click: click, update: update, render: render, _mousedownFires: true };
  })();

  // ╔══════════════════════════════════════════════════════════════════════╗
  // ║  MISSILE COMMAND  (defend the cities · persistent high score)          ║
  // ║  Aspect-aware: fixed logical height, width tracks the panel.           ║
  // ╚══════════════════════════════════════════════════════════════════════╝
  var Missile = (function () {
    var LH = 600, LW = 900, KEY = "fa_hi_missile", GY = LH - 48;
    var C_ENE = "#ff6b5c", C_CITY = "#39d6ff", C_INT = "#33ff99", S = null;
    var api = { LW: LW, LH: LH };
    function batXs() { return [Math.round(LW * 0.08), Math.round(LW / 2), Math.round(LW * 0.92)]; }
    function cityXs() { var f = [0.18, 0.26, 0.34, 0.66, 0.74, 0.82], xs = []; for (var i = 0; i < f.length; i++) xs.push(Math.round(LW * f[i])); return xs; }
    function mkStars() { S.stars = []; var n = Math.round(LW / 12); for (var s = 0; s < n; s++) S.stars.push({ x: Math.random() * LW, y: Math.random() * (GY - 20), r: Math.random() * 1.4 + 0.3, tw: Math.random() * 6.28 }); }
    function reset() {
      S = { cities: [], bats: [], enemies: [], inters: [], blasts: [], parts: [], stars: [], score: 0, wave: 1, hi: hiGet(KEY), aim: { x: LW / 2, y: LH * 0.4 }, phase: "play", spawnLeft: 0, spawnCd: 0, shake: 0, msgUntil: 0 };
      var cxs = cityXs(); for (var i = 0; i < cxs.length; i++) S.cities.push({ x: cxs[i], alive: true });
      var bxs = batXs(); for (var b = 0; b < bxs.length; b++) S.bats.push({ x: bxs[b], ammo: 10, alive: true });
      mkStars(); startWave();
    }
    function reflow() { if (!S) return; var cxs = cityXs(); for (var i = 0; i < S.cities.length; i++) S.cities[i].x = cxs[i]; var bxs = batXs(); for (var b = 0; b < S.bats.length; b++) S.bats[b].x = bxs[b]; mkStars(); S.aim.x = Math.max(0, Math.min(LW, S.aim.x)); }
    function resize(cw, ch) { var nl = Math.max(480, Math.min(2400, Math.round(LH * cw / ch))); if (nl === LW) return; LW = nl; api.LW = LW; api.LH = LH; reflow(); }
    function startWave() { S.spawnLeft = 6 + S.wave * 2; S.spawnCd = 0.6; S.msgUntil = now + 1500; for (var b = 0; b < S.bats.length; b++) if (S.bats[b].alive) S.bats[b].ammo = 10; }
    function persist() { if (S.score > S.hi) { S.hi = S.score; hiSet(KEY, S.hi); } }
    function move(lx, ly) { S.aim.x = Math.max(0, Math.min(LW, lx)); S.aim.y = Math.max(0, Math.min(GY - 6, ly)); }
    function targets() { var t = []; for (var i = 0; i < S.cities.length; i++) if (S.cities[i].alive) t.push(S.cities[i].x); for (var b = 0; b < S.bats.length; b++) if (S.bats[b].alive) t.push(S.bats[b].x); return t; }
    function spawnEnemy() {
      var tg = targets(); if (!tg.length) return;
      var tx = tg[(Math.random() * tg.length) | 0], sx = 40 + Math.random() * (LW - 80);
      var sp = 40 + S.wave * 5 + Math.random() * 18, dx = tx - sx, dy = GY, m = Math.hypot(dx, dy) || 1;
      S.enemies.push({ x: sx, y: -6, vx: dx / m * sp, vy: dy / m * sp, split: S.wave >= 3 && Math.random() < 0.28, splitY: 140 + Math.random() * 150, trail: [] });
    }
    function launchInter() {
      var best = -1, bd = 1e9;
      for (var b = 0; b < S.bats.length; b++) { var bt = S.bats[b]; if (!bt.alive || bt.ammo <= 0) continue; var d = Math.abs(bt.x - S.aim.x); if (d < bd) { bd = d; best = b; } }
      if (best < 0) return;
      var bt2 = S.bats[best]; bt2.ammo--;
      var sx = bt2.x, sy = GY - 16, dx = S.aim.x - sx, dy = S.aim.y - sy, m = Math.hypot(dx, dy) || 1, sp = 560;
      S.inters.push({ x: sx, y: sy, vx: dx / m * sp, vy: dy / m * sp, tx: S.aim.x, ty: S.aim.y, trail: [] });
    }
    function click() { if (S.phase === "over") { reset(); return; } launchInter(); }
    function boom(x, y, r, col) { S.blasts.push({ x: x, y: y, r: 0, max: r || 60, life: 0, dur: 850 }); for (var i = 0; i < 9; i++) { var a = Math.random() * 6.28, s = 40 + Math.random() * 120; S.parts.push({ x: x, y: y, vx: Math.cos(a) * s, vy: Math.sin(a) * s, life: 0, dur: 350 + Math.random() * 300, col: col || "#ffd23d" }); } }
    function stepBlasts(dt) { for (var i = S.blasts.length - 1; i >= 0; i--) { var B = S.blasts[i]; B.life += dt * 1000; var t = B.life / B.dur; if (t >= 1) { S.blasts.splice(i, 1); continue; } B.r = B.max * Math.sin(Math.min(1, t) * Math.PI); } }
    function stepParts(dt) { for (var i = S.parts.length - 1; i >= 0; i--) { var p = S.parts[i]; p.life += dt * 1000; if (p.life >= p.dur) { S.parts.splice(i, 1); continue; } p.x += p.vx * dt; p.y += p.vy * dt; p.vy += 150 * dt; } }
    function hitGround(x) { var hit = false, c; for (c = 0; c < S.cities.length; c++) { var ci = S.cities[c]; if (ci.alive && Math.abs(ci.x - x) < 28) { ci.alive = false; hit = true; break; } } if (!hit) for (var b = 0; b < S.bats.length; b++) { var bt = S.bats[b]; if (bt.alive && Math.abs(bt.x - x) < 28) { bt.alive = false; hit = true; break; } } boom(x, GY - 10, 56, "#ff6b5c"); S.shake = 1; }
    function update(dt) {
      if (S.score > S.hi) S.hi = S.score;
      if (S.shake > 0) S.shake = Math.max(0, S.shake - dt * 3);
      if (S.phase === "over") { stepParts(dt); stepBlasts(dt); return; }
      if (S.spawnLeft > 0) { S.spawnCd -= dt; if (S.spawnCd <= 0) { S.spawnCd = Math.max(0.32, 1.35 - S.wave * 0.05); spawnEnemy(); S.spawnLeft--; } }
      for (var i = S.inters.length - 1; i >= 0; i--) { var it = S.inters[i]; it.trail.push({ x: it.x, y: it.y }); if (it.trail.length > 18) it.trail.shift(); var dx = it.tx - it.x, dy = it.ty - it.y; if (dx * dx + dy * dy < 90) { boom(it.tx, it.ty, 66, "#eaffd6"); S.inters.splice(i, 1); continue; } it.x += it.vx * dt; it.y += it.vy * dt; }
      for (var e = S.enemies.length - 1; e >= 0; e--) { var en = S.enemies[e]; en.trail.push({ x: en.x, y: en.y }); if (en.trail.length > 30) en.trail.shift(); en.x += en.vx * dt; en.y += en.vy * dt;
        if (en.split && en.y >= en.splitY) { en.split = false; for (var k = 0; k < 2; k++) { var tg = targets(); if (!tg.length) break; var tx = tg[(Math.random() * tg.length) | 0], sp = Math.hypot(en.vx, en.vy), ddx = tx - en.x, ddy = GY - en.y, mm = Math.hypot(ddx, ddy) || 1; S.enemies.push({ x: en.x, y: en.y, vx: ddx / mm * sp, vy: ddy / mm * sp, split: false, trail: [] }); } }
        if (en.y >= GY) { hitGround(en.x); S.enemies.splice(e, 1); } }
      stepBlasts(dt);
      for (var bl = 0; bl < S.blasts.length; bl++) { var Bb = S.blasts[bl]; for (var e2 = S.enemies.length - 1; e2 >= 0; e2--) { var en2 = S.enemies[e2]; if (Math.hypot(en2.x - Bb.x, en2.y - Bb.y) <= Bb.r) { S.score += 25; boom(en2.x, en2.y, 46, "#ffd23d"); S.enemies.splice(e2, 1); } } }
      stepParts(dt);
      if (S.spawnLeft <= 0 && S.enemies.length === 0 && S.inters.length === 0) { var cb = 0, ab = 0, c2, b2; for (c2 = 0; c2 < S.cities.length; c2++) if (S.cities[c2].alive) cb += 100; for (b2 = 0; b2 < S.bats.length; b2++) if (S.bats[b2].alive) ab += S.bats[b2].ammo * 5; S.score += cb + ab; S.wave++; startWave(); }
      var any = false, c3; for (c3 = 0; c3 < S.cities.length; c3++) if (S.cities[c3].alive) any = true;
      if (!any) { S.phase = "over"; persist(); }
    }
    function trail(pts, col, w) { if (pts.length < 2) return; ctx.strokeStyle = col; ctx.lineWidth = w; ctx.lineCap = "round"; ctx.shadowColor = col; ctx.shadowBlur = 8; ctx.beginPath(); ctx.moveTo(pts[0].x, pts[0].y); for (var i = 1; i < pts.length; i++) ctx.lineTo(pts[i].x, pts[i].y); ctx.stroke(); ctx.shadowBlur = 0; }
    function render() {
      var shx = S.shake > 0 ? (Math.random() * 2 - 1) * S.shake * 5 : 0, shy = S.shake > 0 ? (Math.random() * 2 - 1) * S.shake * 5 : 0;
      ctx.save(); ctx.translate(shx, shy);
      var g = ctx.createLinearGradient(0, 0, 0, LH); g.addColorStop(0, "#05121a"); g.addColorStop(1, "#02060a"); ctx.fillStyle = g; ctx.fillRect(-6, -6, LW + 12, LH + 12);
      for (var s = 0; s < S.stars.length; s++) { var st = S.stars[s]; ctx.globalAlpha = 0.4 + 0.5 * (0.5 + 0.5 * Math.sin(now / 600 + st.tw)); ctx.fillStyle = "#bfe9ff"; ctx.fillRect(st.x, st.y, st.r, st.r); } ctx.globalAlpha = 1;
      var gg = ctx.createLinearGradient(0, GY, 0, LH); gg.addColorStop(0, "#0c3d2a"); gg.addColorStop(1, "#041a12"); ctx.fillStyle = gg; ctx.fillRect(0, GY, LW, LH - GY);
      ctx.strokeStyle = "rgba(51,255,153,0.55)"; ctx.lineWidth = 2; ctx.beginPath(); ctx.moveTo(0, GY); ctx.lineTo(LW, GY); ctx.stroke();
      for (var c = 0; c < S.cities.length; c++) { var ci = S.cities[c], x = ci.x; if (ci.alive) { ctx.fillStyle = C_CITY; ctx.shadowColor = C_CITY; ctx.shadowBlur = 10; var hh = [14, 22, 12, 18, 10]; for (var t = 0; t < 5; t++) ctx.fillRect(x - 22 + t * 9, GY - hh[t], 7, hh[t]); ctx.shadowBlur = 0; } else { ctx.fillStyle = "#241a12"; for (var t2 = 0; t2 < 4; t2++) ctx.fillRect(x - 20 + t2 * 10, GY - 5 - (t2 % 2) * 3, 8, 5 + (t2 % 2) * 3); } }
      for (var b = 0; b < S.bats.length; b++) { var bt = S.bats[b], bx = bt.x; if (bt.alive) { ctx.fillStyle = "#2b6b4a"; ctx.beginPath(); ctx.moveTo(bx - 20, GY); ctx.lineTo(bx - 10, GY - 22); ctx.lineTo(bx + 10, GY - 22); ctx.lineTo(bx + 20, GY); ctx.closePath(); ctx.fill(); ctx.fillStyle = bt.ammo > 0 ? C_INT : "#7a2a2a"; ctx.shadowColor = ctx.fillStyle; ctx.shadowBlur = 8; ctx.fillRect(bx - 3, GY - 30, 6, 12); ctx.shadowBlur = 0; ctx.fillStyle = "rgba(51,255,153,0.85)"; ctx.font = "bold 13px " + MONO; ctx.textAlign = "center"; ctx.fillText(String(bt.ammo), bx, GY + 18); } else { ctx.fillStyle = "#3a1616"; ctx.beginPath(); ctx.moveTo(bx - 18, GY); ctx.lineTo(bx, GY - 10); ctx.lineTo(bx + 18, GY); ctx.closePath(); ctx.fill(); } }
      for (var e = 0; e < S.enemies.length; e++) { var en = S.enemies[e]; trail(en.trail, "rgba(255,107,92,0.7)", 2); ctx.fillStyle = "#ffd0c8"; ctx.shadowColor = C_ENE; ctx.shadowBlur = 10; ctx.beginPath(); ctx.arc(en.x, en.y, 3.4, 0, 6.2832); ctx.fill(); ctx.shadowBlur = 0; }
      for (var i = 0; i < S.inters.length; i++) { var it = S.inters[i]; trail(it.trail, "rgba(51,255,153,0.8)", 2); ctx.fillStyle = "#eaffd6"; ctx.beginPath(); ctx.arc(it.x, it.y, 2.6, 0, 6.2832); ctx.fill(); }
      for (var bl = 0; bl < S.blasts.length; bl++) { var B = S.blasts[bl]; var rg = ctx.createRadialGradient(B.x, B.y, 0, B.x, B.y, Math.max(1, B.r)); var f = (now / 60 | 0) % 2 === 0; rg.addColorStop(0, "rgba(255,255,255,0.95)"); rg.addColorStop(0.5, f ? "#ffd23d" : "#ff8a3d"); rg.addColorStop(1, "rgba(255,120,40,0)"); ctx.fillStyle = rg; ctx.beginPath(); ctx.arc(B.x, B.y, Math.max(1, B.r), 0, 6.2832); ctx.fill(); }
      for (var p = 0; p < S.parts.length; p++) { var pp = S.parts[p]; ctx.globalAlpha = Math.max(0, 1 - pp.life / pp.dur); ctx.fillStyle = pp.col; ctx.fillRect(pp.x, pp.y, 2.5, 2.5); } ctx.globalAlpha = 1;
      var a = S.aim; ctx.strokeStyle = "rgba(51,255,153,0.9)"; ctx.lineWidth = 1.6; ctx.beginPath(); ctx.moveTo(a.x - 12, a.y); ctx.lineTo(a.x - 4, a.y); ctx.moveTo(a.x + 4, a.y); ctx.lineTo(a.x + 12, a.y); ctx.moveTo(a.x, a.y - 12); ctx.lineTo(a.x, a.y - 4); ctx.moveTo(a.x, a.y + 4); ctx.lineTo(a.x, a.y + 12); ctx.stroke(); ctx.beginPath(); ctx.arc(a.x, a.y, 4, 0, 6.2832); ctx.stroke();
      ctx.textAlign = "left"; ctx.font = "bold 22px " + MONO; ctx.fillStyle = "rgba(51,255,153,0.9)"; ctx.fillText("SCORE " + S.score, 12, 30);
      ctx.textAlign = "center"; ctx.fillStyle = "rgba(255,176,0,0.95)"; ctx.fillText("HI " + S.hi, LW / 2, 30);
      var alive = 0, cc; for (cc = 0; cc < S.cities.length; cc++) if (S.cities[cc].alive) alive++;
      ctx.textAlign = "right"; ctx.fillStyle = "rgba(51,255,153,0.9)"; ctx.fillText("WAVE " + S.wave + "   CITIES " + alive, LW - 12, 30);
      if (now < S.msgUntil) { ctx.textAlign = "center"; glowText("WAVE " + S.wave, LW / 2, LH * 0.38, "#ffd23d", "bold 40px " + MONO); }
      if (S.phase === "over") { ctx.textAlign = "center"; glowText("GAME OVER", LW / 2, LH / 2, "#ff3b30", "bold 48px " + MONO); ctx.fillStyle = "rgba(51,255,153,0.7)"; ctx.font = "15px " + MONO; ctx.fillText("click to play again", LW / 2, LH / 2 + 34); }
      ctx.restore();
    }
    api.reset = reset; api.move = move; api.click = click; api.update = update; api.render = render; api.resize = resize; api._mousedownFires = true;
    return api;
  })();

  // ╔══════════════════════════════════════════════════════════════════════╗
  // ║  CAVERN  (hold to thrust · endless neon cave · persistent high score)  ║
  // ║  Aspect-aware: width tracks the panel, cave regenerates to fit.        ║
  // ╚══════════════════════════════════════════════════════════════════════╝
  var Cavern = (function () {
    var LH = 600, LW = 900, KEY = "fa_hi_cavern", SEG = 26, SHIPX = LW * 0.28, S = null;
    var api = { LW: LW, LH: LH };
    function gap() { return Math.max(150, 320 - S.dist * 0.02); }
    function speed() { return Math.min(440, 220 + S.dist * 0.03); }
    function rough() { return Math.min(46, 10 + S.dist * 0.004); }
    function newCol() { var g = gap(); S.center += (Math.random() * 2 - 1) * rough(); S.center = Math.max(g / 2 + 22, Math.min(LH - g / 2 - 22, S.center)); return { c: S.center - g / 2, f: S.center + g / 2 }; }
    function targetCols() { return Math.ceil(LW / SEG) + 4; }
    function mkStars() { S.stars = []; var n = Math.round(LW / 11); for (var s = 0; s < n; s++) S.stars.push({ x: Math.random() * LW, y: Math.random() * LH, z: Math.random() * 0.7 + 0.3 }); }
    function reset() {
      S = { y: LH / 2, vy: 0, dist: 0, score: 0, orbScore: 0, hi: hiGet(KEY), off: 0, center: LH / 2, cols: [], orbs: [], parts: [], stars: [], phase: "ready", orbCd: 1.4, shake: 0, t: 0 };
      var n = targetCols(); for (var i = 0; i < n; i++) S.cols.push({ c: LH / 2 - 150, f: LH / 2 + 150 });
      mkStars();
    }
    function reflow() { if (!S) return; var want = targetCols(); while (S.cols.length < want) S.cols.push(newCol()); while (S.cols.length > want) S.cols.pop(); mkStars(); }
    function resize(cw, ch) { var nl = Math.max(480, Math.min(2400, Math.round(LH * cw / ch))); if (nl === LW) return; LW = nl; SHIPX = LW * 0.28; api.LW = LW; api.LH = LH; reflow(); }
    function persist() { if (S.score > S.hi) { S.hi = S.score; hiSet(KEY, S.hi); } }
    function edgesAt(px) { var idx = (px + S.off) / SEG, i0 = Math.floor(idx), fr = idx - i0; i0 = Math.max(0, Math.min(S.cols.length - 2, i0)); var a = S.cols[i0], b = S.cols[i0 + 1]; return { c: a.c + (b.c - a.c) * fr, f: a.f + (b.f - a.f) * fr }; }
    function move() {}
    function click() { if (S.phase === "ready") { S.phase = "play"; } else if (S.phase === "over") { reset(); } }
    function crash() { S.phase = "over"; S.shake = 1; persist(); for (var i = 0; i < 26; i++) { var a = Math.random() * 6.28, sp = 60 + Math.random() * 220; S.parts.push({ x: SHIPX, y: S.y, vx: Math.cos(a) * sp, vy: Math.sin(a) * sp, life: 0, dur: 500 + Math.random() * 500, col: i % 2 ? "#ffd23d" : "#39d6ff" }); } }
    function update(dt) {
      S.t += dt; if (S.shake > 0) S.shake = Math.max(0, S.shake - dt * 2.5);
      for (var i = S.parts.length - 1; i >= 0; i--) { var p = S.parts[i]; p.life += dt * 1000; if (p.life >= p.dur) { S.parts.splice(i, 1); continue; } p.x += p.vx * dt; p.y += p.vy * dt; p.vy += 120 * dt; }
      if (S.phase === "over") return;
      if (S.phase === "ready") { S.y = LH / 2 + Math.sin(S.t * 2) * 8; return; }
      var thrusting = mouseDown; S.vy += (thrusting ? -1180 : 0) * dt + 560 * dt; S.vy = Math.max(-460, Math.min(520, S.vy)); S.y += S.vy * dt;
      if (thrusting && Math.random() < 0.9) S.parts.push({ x: SHIPX - 12, y: S.y + (Math.random() * 6 - 3), vx: -120 - Math.random() * 80, vy: (Math.random() * 60 - 30), life: 0, dur: 260, col: Math.random() < 0.5 ? "#ffd23d" : "#ff8a3d" });
      var sp = speed(); S.dist += sp * dt; S.score = Math.floor(S.dist / 8) + S.orbScore; S.off += sp * dt;
      while (S.off >= SEG) { S.off -= SEG; S.cols.shift(); S.cols.push(newCol()); }
      S.orbCd -= dt; if (S.orbCd <= 0) { S.orbCd = 1.0 + Math.random() * 1.2; var ed = edgesAt(LW + 20); S.orbs.push({ x: LW + 20, y: ed.c + (ed.f - ed.c) * (0.3 + Math.random() * 0.4), got: false }); }
      for (var o = S.orbs.length - 1; o >= 0; o--) { var ob = S.orbs[o]; ob.x -= sp * dt; if (ob.x < -30) { S.orbs.splice(o, 1); continue; } if (Math.hypot(ob.x - SHIPX, ob.y - S.y) < 22) { S.orbScore += 25; for (var q = 0; q < 8; q++) { var aa = Math.random() * 6.28, ss = 40 + Math.random() * 90; S.parts.push({ x: ob.x, y: ob.y, vx: Math.cos(aa) * ss, vy: Math.sin(aa) * ss, life: 0, dur: 360, col: "#33ff99" }); } S.orbs.splice(o, 1); } }
      var ed2 = edgesAt(SHIPX); if (S.y - 9 < ed2.c || S.y + 9 > ed2.f) crash();
    }
    function caveTop() { ctx.beginPath(); ctx.moveTo(-SEG, S.cols[0].c); for (var i = 0; i < S.cols.length; i++) ctx.lineTo(i * SEG - S.off, S.cols[i].c); }
    function render() {
      var shx = S.shake > 0 ? (Math.random() * 2 - 1) * S.shake * 6 : 0, shy = S.shake > 0 ? (Math.random() * 2 - 1) * S.shake * 6 : 0;
      ctx.save(); ctx.translate(shx, shy);
      var g = ctx.createLinearGradient(0, 0, 0, LH); g.addColorStop(0, "#04121a"); g.addColorStop(0.5, "#071019"); g.addColorStop(1, "#04121a"); ctx.fillStyle = g; ctx.fillRect(-8, -8, LW + 16, LH + 16);
      for (var s = 0; s < S.stars.length; s++) { var st = S.stars[s]; var x = st.x - (S.dist * st.z * 0.4) % LW; if (x < 0) x += LW; ctx.globalAlpha = st.z * 0.6; ctx.fillStyle = "#bfe9ff"; ctx.fillRect(x, st.y, 1.6, 1.6); } ctx.globalAlpha = 1;
      ctx.fillStyle = "#0a2230"; caveTop(); ctx.lineTo(LW + SEG, S.cols[S.cols.length - 1].c); ctx.lineTo(LW + SEG, -10); ctx.lineTo(-SEG, -10); ctx.closePath(); ctx.fill();
      ctx.beginPath(); ctx.moveTo(-SEG, S.cols[0].f); for (var i = 0; i < S.cols.length; i++) ctx.lineTo(i * SEG - S.off, S.cols[i].f); ctx.lineTo(LW + SEG, S.cols[S.cols.length - 1].f); ctx.lineTo(LW + SEG, LH + 10); ctx.lineTo(-SEG, LH + 10); ctx.closePath(); ctx.fillStyle = "#0a2230"; ctx.fill();
      ctx.strokeStyle = "#33ff99"; ctx.lineWidth = 2.5; ctx.shadowColor = "#33ff99"; ctx.shadowBlur = 10;
      caveTop(); ctx.stroke();
      ctx.beginPath(); ctx.moveTo(-SEG, S.cols[0].f); for (var i2 = 0; i2 < S.cols.length; i2++) ctx.lineTo(i2 * SEG - S.off, S.cols[i2].f); ctx.stroke(); ctx.shadowBlur = 0;
      for (var o = 0; o < S.orbs.length; o++) { var ob = S.orbs[o]; var pr = 7 + Math.sin(now / 200 + o) * 1.5; ctx.fillStyle = "#33ff99"; ctx.shadowColor = "#33ff99"; ctx.shadowBlur = 14; ctx.beginPath(); ctx.arc(ob.x, ob.y, pr, 0, 6.2832); ctx.fill(); ctx.shadowBlur = 0; ctx.fillStyle = "rgba(255,255,255,0.8)"; ctx.beginPath(); ctx.arc(ob.x - 2, ob.y - 2, 2, 0, 6.2832); ctx.fill(); }
      for (var p = 0; p < S.parts.length; p++) { var pp = S.parts[p]; ctx.globalAlpha = Math.max(0, 1 - pp.life / pp.dur); ctx.fillStyle = pp.col; ctx.fillRect(pp.x, pp.y, 2.6, 2.6); } ctx.globalAlpha = 1;
      if (S.phase !== "over") { ctx.save(); ctx.translate(SHIPX, S.y); var tilt = Math.max(-0.5, Math.min(0.5, S.vy / 600)); ctx.rotate(tilt); ctx.fillStyle = "#33ff99"; ctx.shadowColor = "#33ff99"; ctx.shadowBlur = 12; ctx.beginPath(); ctx.moveTo(15, 0); ctx.lineTo(-11, -9); ctx.lineTo(-6, 0); ctx.lineTo(-11, 9); ctx.closePath(); ctx.fill(); ctx.shadowBlur = 0; ctx.fillStyle = "#d8fff0"; ctx.beginPath(); ctx.arc(2, 0, 3, 0, 6.2832); ctx.fill(); if (mouseDown && S.phase === "play") { ctx.fillStyle = Math.random() < 0.5 ? "#ffd23d" : "#ff8a3d"; ctx.beginPath(); ctx.moveTo(-6, -4); ctx.lineTo(-16 - Math.random() * 8, 0); ctx.lineTo(-6, 4); ctx.closePath(); ctx.fill(); } ctx.restore(); }
      ctx.textAlign = "left"; ctx.font = "bold 22px " + MONO; ctx.fillStyle = "rgba(51,255,153,0.9)"; ctx.fillText("SCORE " + S.score, 12, 30);
      ctx.textAlign = "right"; ctx.fillStyle = "rgba(255,176,0,0.95)"; ctx.fillText("HI " + S.hi, LW - 12, 30);
      if (S.phase === "ready") { ctx.textAlign = "center"; glowText("CAVERN", LW / 2, LH / 2 - 24, "#33ff99", "bold 44px " + MONO); ctx.fillStyle = "rgba(51,255,153,0.75)"; ctx.font = "16px " + MONO; ctx.fillText("hold to thrust up \u00b7 release to fall", LW / 2, LH / 2 + 12); ctx.fillText("click to begin", LW / 2, LH / 2 + 38); }
      if (S.phase === "over") { ctx.textAlign = "center"; glowText("CRASHED", LW / 2, LH / 2, "#ff3b30", "bold 48px " + MONO); ctx.fillStyle = "rgba(51,255,153,0.7)"; ctx.font = "15px " + MONO; ctx.fillText("click to fly again", LW / 2, LH / 2 + 34); }
      ctx.restore();
    }
    api.reset = reset; api.move = move; api.click = click; api.update = update; api.render = render; api.resize = resize; api._mousedownFires = true;
    return api;
  })();

  // ╔══════════════════════════════════════════════════════════════════════╗
  // ║  BUBBLES  (Puzzle Bobble: aim, match 3+, drop clusters · high score)   ║
  // ║  Aspect-aware: column count + walls track the panel width.             ║
  // ╚══════════════════════════════════════════════════════════════════════╝
  var Bubbles = (function () {
    var LH = 640, LW = 760, KEY = "fa_hi_bubbles";
    var R = 25, D = 50, VSTEP = D * 0.866, MAXROWS = 14, TOP = 40;
    var COLS = 12, WALL_L = 40, WALL_R = LW - 40, LAX = LW / 2, LAY = LH - 44, DANGER = LH - 118, S = null;
    var PAL = ["#ff5c5c", "#39d6ff", "#ffd23d", "#33ff99", "#b98cff"];
    var ODDR = [[[1, 0], [0, -1], [-1, -1], [-1, 0], [-1, 1], [0, 1]], [[1, 0], [1, -1], [0, -1], [-1, 0], [0, 1], [1, 1]]];
    var api = { LW: LW, LH: LH };

    function computeGrid() { COLS = Math.max(8, Math.min(26, Math.floor((LW - 40) / D))); var totalW = COLS * D + D / 2; WALL_L = Math.round((LW - totalW) / 2); if (WALL_L < 8) WALL_L = 8; WALL_R = LW - WALL_L; LAX = LW / 2; }
    function resize(cw, ch) { var nl = Math.max(460, Math.min(1700, Math.round(LH * cw / ch))); if (nl === LW) return; LW = nl; api.LW = LW; api.LH = LH; if (S) { var totalW = COLS * D + D / 2; WALL_L = Math.round((LW - totalW) / 2); if (WALL_L < 8) WALL_L = 8; WALL_R = LW - WALL_L; LAX = LW / 2; } }
    function cx(r, c) { return WALL_L + R + (r & 1 ? D / 2 : 0) + c * D; }
    function cy(r) { return TOP + R + r * VSTEP; }
    function get(r, c) { return (S.grid[r] && S.grid[r][c]) || null; }
    function set(r, c, v) { if (!S.grid[r]) S.grid[r] = []; S.grid[r][c] = v; }
    function nbrs(r, c) { var t = ODDR[r & 1], out = []; for (var i = 0; i < 6; i++) { var nr = r + t[i][1], nc = c + t[i][0]; if (nr >= 0 && nr < MAXROWS && nc >= 0 && nc < COLS) out.push([nr, nc]); } return out; }
    function activeCols() { return PAL.slice(0, S.nColors); }
    function present() { var m = {}; for (var r = 0; r < MAXROWS; r++) for (var c = 0; c < COLS; c++) { var g = get(r, c); if (g) m[g] = 1; } return m; }
    function pick() { var pr = present(), keys = []; for (var k in pr) keys.push(k); if (!keys.length) keys = activeCols(); return keys[(Math.random() * keys.length) | 0]; }
    function buildLevel() {
      S.grid = []; var rows = Math.min(4 + S.level, 8);
      for (var r = 0; r < rows; r++) for (var c = 0; c < COLS; c++) { if (r === rows - 1 && Math.random() < 0.3) continue; set(r, c, activeCols()[(Math.random() * S.nColors) | 0]); }
      S.cur = pick(); S.next = pick();
    }
    function reset() { computeGrid(); S = { grid: [], level: 1, nColors: 3, score: 0, hi: hiGet(KEY), shot: null, cur: null, next: null, aim: -Math.PI / 2, pops: [], drops: [], phase: "play", shots: 0 }; buildLevel(); }
    function nextLevel() { S.level++; S.nColors = Math.min(PAL.length, 3 + Math.floor(S.level / 2)); buildLevel(); S.phase = "play"; }
    function persist() { if (S.score > S.hi) { S.hi = S.score; hiSet(KEY, S.hi); } }
    function move(lx, ly) { var a = Math.atan2(ly - LAY, lx - LAX); if (a > -0.16) a = -0.16; if (a < -Math.PI + 0.16) a = -Math.PI + 0.16; S.aim = a; }
    function click() {
      if (S.phase === "over" || S.phase === "won") { if (S.phase === "won") nextLevel(); else reset(); return; }
      if (S.shot) return;
      var sp = 640; S.shot = { x: LAX, y: LAY - 8, vx: Math.cos(S.aim) * sp, vy: Math.sin(S.aim) * sp, col: S.cur };
      S.cur = S.next; S.next = pick(); S.shots++;
    }
    function snap(bx, by) {
      var r = Math.round((by - (TOP + R)) / VSTEP); if (r < 0) r = 0;
      var xoff = (r & 1 ? D / 2 : 0), c = Math.round((bx - (WALL_L + R + xoff)) / D);
      var best = null, bd = 1e9;
      for (var rr = Math.max(0, r - 1); rr <= r + 1 && rr < MAXROWS; rr++) for (var cc = c - 2; cc <= c + 2; cc++) { if (cc < 0 || cc >= COLS) continue; if (get(rr, cc)) continue; var d = Math.hypot(cx(rr, cc) - bx, cy(rr) - by); if (d < bd) { bd = d; best = [rr, cc]; } }
      if (!best) { for (var r2 = 0; r2 < MAXROWS; r2++) for (var c2 = 0; c2 < COLS; c2++) { if (get(r2, c2)) continue; var d2 = Math.hypot(cx(r2, c2) - bx, cy(r2) - by); if (d2 < bd) { bd = d2; best = [r2, c2]; } } }
      return best;
    }
    function floodMatch(r, c, col) { var seen = {}, stack = [[r, c]], res = []; seen[r + ":" + c] = 1; while (stack.length) { var cur = stack.pop(); res.push(cur); var nb = nbrs(cur[0], cur[1]); for (var i = 0; i < nb.length; i++) { var k = nb[i][0] + ":" + nb[i][1]; if (!seen[k] && get(nb[i][0], nb[i][1]) === col) { seen[k] = 1; stack.push(nb[i]); } } } return res; }
    function floaters() { var seen = {}, stack = []; for (var c = 0; c < COLS; c++) if (get(0, c)) { seen["0:" + c] = 1; stack.push([0, c]); } while (stack.length) { var cur = stack.pop(); var nb = nbrs(cur[0], cur[1]); for (var i = 0; i < nb.length; i++) { var k = nb[i][0] + ":" + nb[i][1]; if (!seen[k] && get(nb[i][0], nb[i][1])) { seen[k] = 1; stack.push(nb[i]); } } } var out = []; for (var r = 0; r < MAXROWS; r++) for (var c2 = 0; c2 < COLS; c2++) if (get(r, c2) && !seen[r + ":" + c2]) out.push([r, c2]); return out; }
    function burst(r, c, col) { var x = cx(r, c), y = cy(r); for (var i = 0; i < 7; i++) { var a = Math.random() * 6.28, s = 50 + Math.random() * 120; S.pops.push({ x: x, y: y, vx: Math.cos(a) * s, vy: Math.sin(a) * s, life: 0, dur: 380, col: col }); } }
    function place(bx, by, col) {
      var cell = snap(bx, by); if (!cell) { S.phase = "over"; persist(); return; }
      set(cell[0], cell[1], col);
      var grp = floodMatch(cell[0], cell[1], col);
      if (grp.length >= 3) { for (var i = 0; i < grp.length; i++) { burst(grp[i][0], grp[i][1], col); set(grp[i][0], grp[i][1], null); } S.score += grp.length * 30;
        var fl = floaters(); for (var f = 0; f < fl.length; f++) { var fx = cx(fl[f][0], fl[f][1]), fy = cy(fl[f][0]); S.drops.push({ x: fx, y: fy, vy: 60, col: get(fl[f][0], fl[f][1]) }); set(fl[f][0], fl[f][1], null); } S.score += fl.length * 60; }
      var any = false; for (var r = 0; r < MAXROWS; r++) for (var c2 = 0; c2 < COLS; c2++) if (get(r, c2)) any = true;
      if (!any) { S.phase = "won"; S.score += 500; persist(); return; }
      for (var r2 = 0; r2 < MAXROWS; r2++) for (var c3 = 0; c3 < COLS; c3++) if (get(r2, c3) && cy(r2) + R >= DANGER) { S.phase = "over"; persist(); return; }
    }
    function update(dt) {
      if (S.score > S.hi) S.hi = S.score;
      for (var i = S.pops.length - 1; i >= 0; i--) { var p = S.pops[i]; p.life += dt * 1000; if (p.life >= p.dur) { S.pops.splice(i, 1); continue; } p.x += p.vx * dt; p.y += p.vy * dt; }
      for (var d = S.drops.length - 1; d >= 0; d--) { var dp = S.drops[d]; dp.vy += 900 * dt; dp.y += dp.vy * dt; if (dp.y > LH + 30) S.drops.splice(d, 1); }
      if (!S.shot) return;
      var b = S.shot, steps = 4, ddt = dt / steps;
      for (var st = 0; st < steps; st++) {
        b.x += b.vx * ddt; b.y += b.vy * ddt;
        if (b.x - R < WALL_L) { b.x = WALL_L + R; b.vx = Math.abs(b.vx); }
        if (b.x + R > WALL_R) { b.x = WALL_R - R; b.vx = -Math.abs(b.vx); }
        var hit = b.y - R <= TOP;
        if (!hit) { for (var r = 0; r < MAXROWS && !hit; r++) for (var c = 0; c < COLS; c++) { if (!get(r, c)) continue; if (Math.hypot(cx(r, c) - b.x, cy(r) - b.y) < D - 6) { hit = true; break; } } }
        if (hit) { var col = b.col; S.shot = null; place(b.x, b.y, col); break; }
      }
    }
    function lite(hex, t) { var n = parseInt(hex.slice(1), 16), R2 = (n >> 16) & 255, G2 = (n >> 8) & 255, B2 = n & 255; return "rgb(" + Math.round(R2 + (255 - R2) * t) + "," + Math.round(G2 + (255 - G2) * t) + "," + Math.round(B2 + (255 - B2) * t) + ")"; }
    function drawBubble(x, y, r, col, a) { ctx.save(); if (a != null) ctx.globalAlpha = a; var g = ctx.createRadialGradient(x - r * 0.35, y - r * 0.4, r * 0.1, x, y, r); g.addColorStop(0, lite(col, 0.55)); g.addColorStop(0.55, col); g.addColorStop(1, shade(col, 0.62)); ctx.fillStyle = g; ctx.beginPath(); ctx.arc(x, y, r, 0, 6.2832); ctx.fill(); ctx.strokeStyle = "rgba(255,255,255,0.14)"; ctx.lineWidth = 1.4; ctx.stroke(); ctx.fillStyle = "rgba(255,255,255,0.5)"; ctx.beginPath(); ctx.arc(x - r * 0.32, y - r * 0.36, r * 0.17, 0, 6.2832); ctx.fill(); ctx.restore(); }
    function aimGuide() {
      var x = LAX, y = LAY - 8, vx = Math.cos(S.aim), vy = Math.sin(S.aim), len = 0, bounces = 0;
      ctx.setLineDash([3, 9]); ctx.lineWidth = 2; ctx.strokeStyle = "rgba(255,255,255,0.35)"; ctx.beginPath(); ctx.moveTo(x, y);
      while (len < 1400 && bounces < 3) { var step = 8; x += vx * step; y += vy * step; len += step; if (x - R < WALL_L) { x = WALL_L + R; vx = Math.abs(vx); bounces++; } if (x + R > WALL_R) { x = WALL_R - R; vx = -Math.abs(vx); bounces++; } if (y - R <= TOP) break; var stop = false; for (var r = 0; r < MAXROWS && !stop; r++) for (var c = 0; c < COLS; c++) if (get(r, c) && Math.hypot(cx(r, c) - x, cy(r) - y) < D - 6) { stop = true; break; } if (stop) break; ctx.lineTo(x, y); }
      ctx.stroke(); ctx.setLineDash([]);
    }
    function render() {
      var g = ctx.createLinearGradient(0, 0, 0, LH); g.addColorStop(0, "#0a0f14"); g.addColorStop(1, "#05080b"); ctx.fillStyle = g; ctx.fillRect(0, 0, LW, LH);
      ctx.strokeStyle = "rgba(51,255,153,0.18)"; ctx.lineWidth = 2; ctx.strokeRect(WALL_L - 2, TOP - 2, WALL_R - WALL_L + 4, LH - TOP);
      ctx.strokeStyle = "rgba(255,59,48,0.28)"; ctx.setLineDash([8, 8]); ctx.beginPath(); ctx.moveTo(WALL_L, DANGER); ctx.lineTo(WALL_R, DANGER); ctx.stroke(); ctx.setLineDash([]);
      if (S.phase === "play") aimGuide();
      for (var r = 0; r < MAXROWS; r++) for (var c = 0; c < COLS; c++) { var col = get(r, c); if (col) drawBubble(cx(r, c), cy(r), R - 1, col); }
      for (var d = 0; d < S.drops.length; d++) drawBubble(S.drops[d].x, S.drops[d].y, R - 1, S.drops[d].col, 0.8);
      for (var p = 0; p < S.pops.length; p++) { var pp = S.pops[p]; ctx.globalAlpha = Math.max(0, 1 - pp.life / pp.dur); ctx.fillStyle = pp.col; ctx.beginPath(); ctx.arc(pp.x, pp.y, 3, 0, 6.2832); ctx.fill(); } ctx.globalAlpha = 1;
      ctx.save(); ctx.translate(LAX, LAY); ctx.rotate(S.aim + Math.PI / 2); ctx.fillStyle = "#2b6b4a"; rr(-9, -6, 18, 34, 5); ctx.fill(); ctx.fillStyle = "#3a8a60"; rr(-6, -20, 12, 22, 5); ctx.fill(); ctx.restore();
      ctx.fillStyle = "#123"; ctx.beginPath(); ctx.arc(LAX, LAY, 20, 0, 6.2832); ctx.fill();
      if (S.shot) drawBubble(S.shot.x, S.shot.y, R - 1, S.shot.col); else if (S.cur && S.phase === "play") drawBubble(LAX, LAY - 8, R - 1, S.cur);
      if (S.next) { drawBubble(LAX + 46, LAY + 6, R - 9, S.next); ctx.fillStyle = "rgba(255,255,255,0.4)"; ctx.font = "10px " + MONO; ctx.textAlign = "center"; ctx.fillText("NEXT", LAX + 46, LAY + 30); }
      ctx.textAlign = "left"; ctx.font = "bold 20px " + MONO; ctx.fillStyle = "rgba(51,255,153,0.9)"; ctx.fillText("SCORE " + S.score, 12, 28);
      ctx.textAlign = "center"; ctx.fillStyle = "rgba(255,176,0,0.95)"; ctx.fillText("HI " + S.hi, LW / 2, 28);
      ctx.textAlign = "right"; ctx.fillStyle = "rgba(51,255,153,0.9)"; ctx.fillText("LVL " + S.level, LW - 12, 28);
      if (S.phase === "won") { ctx.textAlign = "center"; glowText("CLEARED", LW / 2, LH / 2, "#33ff99", "bold 44px " + MONO); ctx.fillStyle = "rgba(51,255,153,0.7)"; ctx.font = "15px " + MONO; ctx.fillText("click for the next level", LW / 2, LH / 2 + 32); }
      if (S.phase === "over") { ctx.textAlign = "center"; glowText("GAME OVER", LW / 2, LH / 2, "#ff3b30", "bold 46px " + MONO); ctx.fillStyle = "rgba(51,255,153,0.7)"; ctx.font = "15px " + MONO; ctx.fillText("click to play again", LW / 2, LH / 2 + 32); }
    }
    api.reset = reset; api.move = move; api.click = click; api.update = update; api.render = render; api.resize = resize; api._mousedownFires = true;
    return api;
  })();
  // ╔══════════════════════════════════════════════════════════════════════╗
  // ║  CHESS  (full rules + alpha-beta engine, five difficulty levels)      ║
  // ╚══════════════════════════════════════════════════════════════════════╝
  var Chess = (function () {
    var LH = 560, LW = 900, SQ = 60, BX = 26, BY = 40, S = null;
    var api = { LW: LW, LH: LH };
    var KEY_LV = "fa_chess_level", KEY_SIDE = "fa_chess_side";

    // ── piece codes: type 1..6 = P N B R Q K, bit 8 = black ───────────────
    var EMP = 0, WP = 1, WN = 2, WB = 3, WR = 4, WQ = 5, WK = 6, BLK = 8;
    var WHITE = 0, BLACK = 8;
    function typ(p) { return p & 7; }
    function col(p) { return p & 8; }

    var VAL = [0, 100, 320, 330, 500, 900, 20000];

    var PST_P = [0,0,0,0,0,0,0,0, 50,50,50,50,50,50,50,50, 10,10,20,30,30,20,10,10,
      5,5,10,25,25,10,5,5, 0,0,0,20,20,0,0,0, 5,-5,-10,0,0,-10,-5,5,
      5,10,10,-20,-20,10,10,5, 0,0,0,0,0,0,0,0];
    var PST_N = [-50,-40,-30,-30,-30,-30,-40,-50, -40,-20,0,0,0,0,-20,-40,
      -30,0,10,15,15,10,0,-30, -30,5,15,20,20,15,5,-30, -30,0,15,20,20,15,0,-30,
      -30,5,10,15,15,10,5,-30, -40,-20,0,5,5,0,-20,-40, -50,-40,-30,-30,-30,-30,-40,-50];
    var PST_B = [-20,-10,-10,-10,-10,-10,-10,-20, -10,0,0,0,0,0,0,-10,
      -10,0,5,10,10,5,0,-10, -10,5,5,10,10,5,5,-10, -10,0,10,10,10,10,0,-10,
      -10,10,10,10,10,10,10,-10, -10,5,0,0,0,0,5,-10, -20,-10,-10,-10,-10,-10,-10,-20];
    var PST_R = [0,0,0,0,0,0,0,0, 5,10,10,10,10,10,10,5, -5,0,0,0,0,0,0,-5,
      -5,0,0,0,0,0,0,-5, -5,0,0,0,0,0,0,-5, -5,0,0,0,0,0,0,-5,
      -5,0,0,0,0,0,0,-5, 0,0,0,5,5,0,0,0];
    var PST_Q = [-20,-10,-10,-5,-5,-10,-10,-20, -10,0,0,0,0,0,0,-10,
      -10,0,5,5,5,5,0,-10, -5,0,5,5,5,5,0,-5, 0,0,5,5,5,5,0,-5,
      -10,5,5,5,5,5,0,-10, -10,0,5,0,0,0,0,-10, -20,-10,-10,-5,-5,-10,-10,-20];
    var PST_KM = [-30,-40,-40,-50,-50,-40,-40,-30, -30,-40,-40,-50,-50,-40,-40,-30,
      -30,-40,-40,-50,-50,-40,-40,-30, -30,-40,-40,-50,-50,-40,-40,-30,
      -20,-30,-30,-40,-40,-30,-30,-20, -10,-20,-20,-20,-20,-20,-20,-10,
      20,20,0,0,0,0,20,20, 20,30,10,0,0,10,30,20];
    var PST_KE = [-50,-40,-30,-20,-20,-30,-40,-50, -30,-20,-10,0,0,-10,-20,-30,
      -30,-10,20,30,30,20,-10,-30, -30,-10,30,40,40,30,-10,-30,
      -30,-10,30,40,40,30,-10,-30, -30,-10,20,30,30,20,-10,-30,
      -30,-30,0,0,0,0,-30,-30, -50,-30,-30,-30,-30,-30,-30,-50];
    var PST = [null, PST_P, PST_N, PST_B, PST_R, PST_Q, PST_KM];

    var KN_OFF = [[-2,-1],[-2,1],[-1,-2],[-1,2],[1,-2],[1,2],[2,-1],[2,1]];
    var DIAG = [[-1,-1],[-1,1],[1,-1],[1,1]];
    var ORTH = [[-1,0],[1,0],[0,-1],[0,1]];
    var ALL8 = DIAG.concat(ORTH);

    // ── position ──────────────────────────────────────────────────────────
    // b[0] = a8 ... b[63] = h1.  turn = WHITE|BLACK.  cast bits 1 WK 2 WQ 4 BK 8 BQ.
    var pos = { b: new Int8Array(64), turn: WHITE, cast: 15, ep: -1, half: 0, ply: 0 };
    var undo = [];

    function setStart() {
      var back = [WR, WN, WB, WQ, WK, WB, WN, WR], i;
      for (i = 0; i < 64; i++) pos.b[i] = EMP;
      for (i = 0; i < 8; i++) { pos.b[i] = back[i] | BLK; pos.b[8 + i] = WP | BLK; pos.b[48 + i] = WP; pos.b[56 + i] = back[i]; }
      pos.turn = WHITE; pos.cast = 15; pos.ep = -1; pos.half = 0; pos.ply = 0; undo.length = 0;
    }

    // move packing: from | to<<6 | promo<<12 | flags<<15  (flags 1=ep 2=castle 4=dbl)
    function mk(f, t, pr, fl) { return f | (t << 6) | ((pr || 0) << 12) | ((fl || 0) << 15); }
    function mF(m) { return m & 63; }
    function mT(m) { return (m >> 6) & 63; }
    function mP(m) { return (m >> 12) & 7; }
    function mFl(m) { return (m >> 15) & 7; }

    function onBoard(r, c) { return r >= 0 && r < 8 && c >= 0 && c < 8; }

    function attacked(sq, by) {
      var r = sq >> 3, c = sq & 7, i, d, rr, cc, p;
      // pawns
      var pr = by === WHITE ? r + 1 : r - 1;
      for (i = -1; i <= 1; i += 2) {
        if (onBoard(pr, c + i)) { p = pos.b[pr * 8 + c + i]; if (p && col(p) === by && typ(p) === WP) return true; }
      }
      for (i = 0; i < 8; i++) {
        rr = r + KN_OFF[i][0]; cc = c + KN_OFF[i][1];
        if (onBoard(rr, cc)) { p = pos.b[rr * 8 + cc]; if (p && col(p) === by && typ(p) === WN) return true; }
      }
      for (i = 0; i < 8; i++) {
        rr = r + ALL8[i][0]; cc = c + ALL8[i][1];
        if (onBoard(rr, cc)) { p = pos.b[rr * 8 + cc]; if (p && col(p) === by && typ(p) === WK) return true; }
      }
      for (d = 0; d < 4; d++) {
        rr = r; cc = c;
        for (;;) {
          rr += DIAG[d][0]; cc += DIAG[d][1];
          if (!onBoard(rr, cc)) break;
          p = pos.b[rr * 8 + cc];
          if (p) { if (col(p) === by && (typ(p) === WB || typ(p) === WQ)) return true; break; }
        }
      }
      for (d = 0; d < 4; d++) {
        rr = r; cc = c;
        for (;;) {
          rr += ORTH[d][0]; cc += ORTH[d][1];
          if (!onBoard(rr, cc)) break;
          p = pos.b[rr * 8 + cc];
          if (p) { if (col(p) === by && (typ(p) === WR || typ(p) === WQ)) return true; break; }
        }
      }
      return false;
    }

    function kingSq(side) { for (var i = 0; i < 64; i++) { var p = pos.b[i]; if (p && typ(p) === WK && col(p) === side) return i; } return -1; }
    function inCheck(side) { var k = kingSq(side); return k < 0 ? false : attacked(k, side ^ 8); }

    function genPseudo(out, capsOnly) {
      var me = pos.turn, opp = me ^ 8, i, j, d, r, c, rr, cc, p, q;
      for (i = 0; i < 64; i++) {
        p = pos.b[i];
        if (!p || col(p) !== me) continue;
        r = i >> 3; c = i & 7;
        var t = typ(p);
        if (t === WP) {
          var fwd = me === WHITE ? -1 : 1, last = me === WHITE ? 0 : 7, start = me === WHITE ? 6 : 1;
          rr = r + fwd;
          if (!capsOnly && onBoard(rr, c) && !pos.b[rr * 8 + c]) {
            if (rr === last) { out.push(mk(i, rr * 8 + c, WQ, 0)); out.push(mk(i, rr * 8 + c, WR, 0)); out.push(mk(i, rr * 8 + c, WB, 0)); out.push(mk(i, rr * 8 + c, WN, 0)); }
            else {
              out.push(mk(i, rr * 8 + c, 0, 0));
              if (r === start && !pos.b[(r + fwd * 2) * 8 + c]) out.push(mk(i, (r + fwd * 2) * 8 + c, 0, 4));
            }
          }
          for (j = -1; j <= 1; j += 2) {
            cc = c + j;
            if (!onBoard(rr, cc)) continue;
            q = pos.b[rr * 8 + cc];
            if (q && col(q) === opp) {
              if (rr === last) { out.push(mk(i, rr * 8 + cc, WQ, 0)); out.push(mk(i, rr * 8 + cc, WR, 0)); out.push(mk(i, rr * 8 + cc, WB, 0)); out.push(mk(i, rr * 8 + cc, WN, 0)); }
              else out.push(mk(i, rr * 8 + cc, 0, 0));
            } else if (!q && pos.ep === rr * 8 + cc) out.push(mk(i, rr * 8 + cc, 0, 1));
          }
        } else if (t === WN) {
          for (j = 0; j < 8; j++) {
            rr = r + KN_OFF[j][0]; cc = c + KN_OFF[j][1];
            if (!onBoard(rr, cc)) continue;
            q = pos.b[rr * 8 + cc];
            if (q && col(q) === me) continue;
            if (capsOnly && !q) continue;
            out.push(mk(i, rr * 8 + cc, 0, 0));
          }
        } else if (t === WK) {
          for (j = 0; j < 8; j++) {
            rr = r + ALL8[j][0]; cc = c + ALL8[j][1];
            if (!onBoard(rr, cc)) continue;
            q = pos.b[rr * 8 + cc];
            if (q && col(q) === me) continue;
            if (capsOnly && !q) continue;
            out.push(mk(i, rr * 8 + cc, 0, 0));
          }
          if (!capsOnly) {
            var home = me === WHITE ? 60 : 4, kb = me === WHITE ? 1 : 4, qb = me === WHITE ? 2 : 8;
            if (i === home && !inCheck(me)) {
              if ((pos.cast & kb) && !pos.b[home + 1] && !pos.b[home + 2] && typ(pos.b[home + 3]) === WR &&
                  !attacked(home + 1, opp) && !attacked(home + 2, opp)) out.push(mk(i, home + 2, 0, 2));
              if ((pos.cast & qb) && !pos.b[home - 1] && !pos.b[home - 2] && !pos.b[home - 3] && typ(pos.b[home - 4]) === WR &&
                  !attacked(home - 1, opp) && !attacked(home - 2, opp)) out.push(mk(i, home - 2, 0, 2));
            }
          }
        } else {
          var dirs = t === WB ? DIAG : t === WR ? ORTH : ALL8;
          for (d = 0; d < dirs.length; d++) {
            rr = r; cc = c;
            for (;;) {
              rr += dirs[d][0]; cc += dirs[d][1];
              if (!onBoard(rr, cc)) break;
              q = pos.b[rr * 8 + cc];
              if (q && col(q) === me) break;
              if (!capsOnly || q) out.push(mk(i, rr * 8 + cc, 0, 0));
              if (q) break;
            }
          }
        }
      }
      return out;
    }

    var CAST_MASK = new Int8Array(64);
    (function () { for (var i = 0; i < 64; i++) CAST_MASK[i] = 15; CAST_MASK[60] = 12; CAST_MASK[63] = 14; CAST_MASK[56] = 13; CAST_MASK[4] = 3; CAST_MASK[7] = 11; CAST_MASK[0] = 7; })();

    function make(m) {
      var f = mF(m), t = mT(m), fl = mFl(m), pr = mP(m), p = pos.b[f], capSq = t, cap = pos.b[t];
      if (fl & 1) { capSq = pos.turn === WHITE ? t + 8 : t - 8; cap = pos.b[capSq]; }
      undo.push({ m: m, cap: cap, capSq: capSq, cast: pos.cast, ep: pos.ep, half: pos.half });
      pos.b[capSq] = EMP;
      pos.b[t] = pr ? (pr | col(p)) : p;
      pos.b[f] = EMP;
      if (fl & 2) {
        if (t === f + 2) { pos.b[f + 1] = pos.b[f + 3]; pos.b[f + 3] = EMP; }
        else { pos.b[f - 1] = pos.b[f - 4]; pos.b[f - 4] = EMP; }
      }
      pos.cast &= CAST_MASK[f] & CAST_MASK[t];
      pos.ep = (fl & 4) ? (pos.turn === WHITE ? f - 8 : f + 8) : -1;
      pos.half = (typ(p) === WP || cap) ? 0 : pos.half + 1;
      pos.turn ^= 8; pos.ply++;
    }

    function unmake() {
      var u = undo.pop(); if (!u) return;
      var m = u.m, f = mF(m), t = mT(m), fl = mFl(m), pr = mP(m);
      pos.turn ^= 8; pos.ply--;
      var p = pos.b[t];
      pos.b[f] = pr ? (WP | col(p)) : p;
      pos.b[t] = EMP;
      if (fl & 2) {
        if (t === f + 2) { pos.b[f + 3] = pos.b[f + 1]; pos.b[f + 1] = EMP; }
        else { pos.b[f - 4] = pos.b[f - 1]; pos.b[f - 1] = EMP; }
      }
      if (u.cap) pos.b[u.capSq] = u.cap;
      pos.cast = u.cast; pos.ep = u.ep; pos.half = u.half;
    }

    function genLegal() {
      var ps = genPseudo([], false), out = [], i;
      for (i = 0; i < ps.length; i++) {
        make(ps[i]);
        if (!inCheck(pos.turn ^ 8)) out.push(ps[i]);
        unmake();
      }
      return out;
    }

    // ── evaluation ────────────────────────────────────────────────────────
    function phaseEnd() {
      var n = 0;
      for (var i = 0; i < 64; i++) { var t = typ(pos.b[i]); if (t === WQ) n += 4; else if (t === WR) n += 2; else if (t === WN || t === WB) n += 1; }
      return n <= 6;
    }

    function evaluate() {
      var sc = 0, i, p, t, c, end = phaseEnd(), wb = 0, bb = 0;
      for (i = 0; i < 64; i++) {
        p = pos.b[i]; if (!p) continue;
        t = typ(p); c = col(p);
        var v = VAL[t] + (t === WK ? (end ? PST_KE[c === WHITE ? i : i ^ 56] : PST_KM[c === WHITE ? i : i ^ 56])
                                   : PST[t][c === WHITE ? i : i ^ 56]);
        if (t === WB) { if (c === WHITE) wb++; else bb++; }
        sc += c === WHITE ? v : -v;
      }
      if (wb >= 2) sc += 30;
      if (bb >= 2) sc -= 30;
      return pos.turn === WHITE ? sc : -sc;
    }

    // ── search ────────────────────────────────────────────────────────────
    var nodes = 0, deadline = 0, aborted = false;
    var killers = [], history = null;

    function orderScore(m, pv) {
      if (m === pv) return 1000000;
      var t = mT(m), victim = pos.b[t], attacker = pos.b[mF(m)];
      if (mFl(m) & 1) return 900000 + 5;
      if (victim) return 900000 + VAL[typ(victim)] * 8 - VAL[typ(attacker)];
      if (mP(m)) return 880000 + VAL[mP(m)];
      var d = pos.ply;
      if (killers[d] && killers[d][0] === m) return 870000;
      if (killers[d] && killers[d][1] === m) return 860000;
      return history[mF(m) * 64 + t] | 0;
    }

    function sortMoves(ms, pv) {
      var sc = new Array(ms.length), i, j;
      for (i = 0; i < ms.length; i++) sc[i] = orderScore(ms[i], pv);
      for (i = 1; i < ms.length; i++) {
        var mv = ms[i], s0 = sc[i];
        for (j = i - 1; j >= 0 && sc[j] < s0; j--) { ms[j + 1] = ms[j]; sc[j + 1] = sc[j]; }
        ms[j + 1] = mv; sc[j + 1] = s0;
      }
    }

    function quiesce(alpha, beta) {
      if ((++nodes & 1023) === 0 && performance.now() > deadline) { aborted = true; return alpha; }
      var stand = evaluate();
      if (stand >= beta) return beta;
      if (stand > alpha) alpha = stand;
      var ms = genPseudo([], true);
      sortMoves(ms, 0);
      for (var i = 0; i < ms.length; i++) {
        make(ms[i]);
        if (inCheck(pos.turn ^ 8)) { unmake(); continue; }
        var v = -quiesce(-beta, -alpha);
        unmake();
        if (aborted) return alpha;
        if (v >= beta) return beta;
        if (v > alpha) alpha = v;
      }
      return alpha;
    }

    function negamax(depth, alpha, beta, useQ) {
      if ((++nodes & 1023) === 0 && performance.now() > deadline) { aborted = true; return alpha; }
      if (depth <= 0) return useQ ? quiesce(alpha, beta) : evaluate();
      var ms = genPseudo([], false), any = false, i, best = -1e9;
      sortMoves(ms, 0);
      for (i = 0; i < ms.length; i++) {
        make(ms[i]);
        if (inCheck(pos.turn ^ 8)) { unmake(); continue; }
        any = true;
        var v = -negamax(depth - 1, -beta, -alpha, useQ);
        unmake();
        if (aborted) return best > -1e9 ? best : alpha;
        if (v > best) best = v;
        if (v > alpha) {
          alpha = v;
          if (!pos.b[mT(ms[i])]) history[mF(ms[i]) * 64 + mT(ms[i])] = (history[mF(ms[i]) * 64 + mT(ms[i])] | 0) + depth * depth;
        }
        if (alpha >= beta) {
          if (!pos.b[mT(ms[i])]) {
            var d = pos.ply;
            if (!killers[d]) killers[d] = [0, 0];
            if (killers[d][0] !== ms[i]) { killers[d][1] = killers[d][0]; killers[d][0] = ms[i]; }
          }
          return beta;
        }
      }
      if (!any) return inCheck(pos.turn) ? -30000 + pos.ply : 0;
      if (pos.half >= 100) return 0;
      return best;
    }

    // one root pass at the given depth; returns {move, score} or null if aborted
    function rootSearch(depth, pv, budgetMs, useQ) {
      nodes = 0; aborted = false; deadline = performance.now() + budgetMs;
      if (!history) history = new Int32Array(4096);
      var ms = genLegal();
      if (!ms.length) return null;
      sortMoves(ms, pv);
      var best = ms[0], bestSc = -1e9, i;
      for (i = 0; i < ms.length; i++) {
        make(ms[i]);
        var v = -negamax(depth - 1, -1e9, -bestSc, useQ);
        unmake();
        if (aborted) return i > 0 ? { move: best, score: bestSc, partial: true } : null;
        if (v > bestSc) { bestSc = v; best = ms[i]; }
      }
      return { move: best, score: bestSc, partial: false };
    }

    // ── difficulty ────────────────────────────────────────────────────────
    var LEVELS = [
      { name: "NOVICE",  depth: 1, budget: 120,  rnd: 0.55, q: false, blurb: "makes plenty of mistakes" },
      { name: "CASUAL",  depth: 2, budget: 220,  rnd: 0.22, q: false, blurb: "sees one move ahead" },
      { name: "CLUB",    depth: 3, budget: 500,  rnd: 0.06, q: true,  blurb: "punishes loose pieces" },
      { name: "STRONG",  depth: 4, budget: 1100, rnd: 0,    q: true,  blurb: "plans a few moves deep" },
      { name: "MASTER",  depth: 6, budget: 2600, rnd: 0,    q: true,  blurb: "takes its time, and no prisoners" }
    ];

    // ── SAN ───────────────────────────────────────────────────────────────
    var FILES = "abcdefgh", LET = ["", "", "N", "B", "R", "Q", "K"];
    function sqName(s) { return FILES.charAt(s & 7) + (8 - (s >> 3)); }
    function toSAN(m, legal) {
      var f = mF(m), t = mT(m), p = pos.b[f], ty = typ(p), fl = mFl(m), cap = pos.b[t] || (fl & 1), s;
      if (fl & 2) s = (t > f ? "O-O" : "O-O-O");
      else if (ty === WP) {
        s = cap ? FILES.charAt(f & 7) + "x" + sqName(t) : sqName(t);
        if (mP(m)) s += "=" + LET[mP(m)];
      } else {
        var same = [], i;
        for (i = 0; i < legal.length; i++) {
          var o = legal[i];
          if (o !== m && mT(o) === t && typ(pos.b[mF(o)]) === ty) same.push(mF(o));
        }
        var dis = "";
        if (same.length) {
          var fileClash = false, rankClash = false;
          for (i = 0; i < same.length; i++) { if ((same[i] & 7) === (f & 7)) fileClash = true; if ((same[i] >> 3) === (f >> 3)) rankClash = true; }
          if (!fileClash) dis = FILES.charAt(f & 7);
          else if (!rankClash) dis = String(8 - (f >> 3));
          else dis = sqName(f);
        }
        s = LET[ty] + dis + (cap ? "x" : "") + sqName(t);
      }
      make(m);
      var opp = genLegal();
      if (inCheck(pos.turn)) s += opp.length ? "+" : "#";
      unmake();
      return s;
    }

    // ── game state ────────────────────────────────────────────────────────
    function lvGet() { var v = hiGet(KEY_LV); return (v >= 1 && v <= 5) ? v - 1 : 2; }
    function reset() {
      setStart();
      S = {
        phase: "setup", level: lvGet(), side: hiGet(KEY_SIDE) === 2 ? BLACK : WHITE,
        sel: -1, dests: [], hover: -1, last: -1, lastFrom: -1, promo: null,
        moves: [], caps: [], legal: [], status: "", think: null, flash: 0,
        result: "", hot: [], anim: null
      };
      S.legal = genLegal();
    }

    function newGame(level, side) {
      setStart();
      S.level = level; S.side = side; S.phase = "play";
      S.sel = -1; S.dests = []; S.last = -1; S.lastFrom = -1; S.promo = null;
      S.moves = []; S.caps = []; S.result = ""; S.think = null; S.anim = null;
      S.legal = genLegal();
      hiSet(KEY_LV, level + 1); hiSet(KEY_SIDE, side === BLACK ? 2 : 1);
      if (pos.turn !== S.side) beginThink();
    }

    function beginThink() {
      S.think = { depth: 1, best: 0, score: 0, t0: performance.now(), done: false };
    }

    function applyMove(m) {
      var san = toSAN(m, S.legal), f = mF(m), t = mT(m), fl = mFl(m);
      var capSq = (fl & 1) ? (pos.turn === WHITE ? t + 8 : t - 8) : t;
      var capd = pos.b[capSq];
      make(m);
      S.moves.push({ san: san, cap: capd });
      rebuildCaps();
      S.lastFrom = f; S.last = t; S.sel = -1; S.dests = [];
      S.legal = genLegal();
      checkEnd();
      if (!S.result && pos.turn !== S.side) beginThink();
    }

    function insufficient() {
      var n = 0, minor = 0;
      for (var i = 0; i < 64; i++) { var t = typ(pos.b[i]); if (!t) continue; n++; if (t === WN || t === WB) minor++; if (t === WP || t === WR || t === WQ) return false; }
      return n <= 3 && minor <= 1 || n === 2;
    }

    function checkEnd() {
      if (!S.legal.length) {
        if (inCheck(pos.turn)) S.result = (pos.turn === WHITE ? "BLACK" : "WHITE") + " WINS BY CHECKMATE";
        else S.result = "STALEMATE \u2014 DRAW";
      } else if (pos.half >= 100) S.result = "DRAW \u2014 FIFTY MOVE RULE";
      else if (insufficient()) S.result = "DRAW \u2014 INSUFFICIENT MATERIAL";
      if (S.result) S.think = null;
    }

    function rebuildCaps() {
      S.caps = [];
      for (var i = 0; i < S.moves.length; i++) if (S.moves[i].cap) S.caps.push(S.moves[i].cap);
    }

    function undoPair() {
      if (S.think) return;
      var n = 0;
      while (undo.length && n < 2) { unmake(); S.moves.pop(); n++; if (pos.turn === S.side) break; }
      rebuildCaps();
      S.result = ""; S.sel = -1; S.dests = []; S.last = -1; S.lastFrom = -1; S.promo = null;
      S.legal = genLegal();
    }

    // ── engine turn, sliced across frames ─────────────────────────────────
    function stepThink() {
      var L = LEVELS[S.level], th = S.think;
      if (L.rnd > 0 && th.depth === 1 && Math.random() < L.rnd) {
        var ms = S.legal;
        // prefer a capture half the time so it isn't total nonsense
        var caps = [];
        for (var i = 0; i < ms.length; i++) if (pos.b[mT(ms[i])]) caps.push(ms[i]);
        var pick = (caps.length && Math.random() < 0.5) ? caps[(Math.random() * caps.length) | 0] : ms[(Math.random() * ms.length) | 0];
        S.think = null; applyMove(pick); return;
      }
      var elapsed = performance.now() - th.t0;
      var slice = Math.max(90, Math.min(300, L.budget));
      var r = rootSearch(th.depth, th.best, slice, L.q);
      if (r) { th.best = r.move; th.score = r.score; }
      var doneDepth = r && !r.partial;
      if (!r && !th.best) { // nothing at all — no legal moves
        S.think = null; checkEnd(); return;
      }
      if (!doneDepth || th.depth >= L.depth || elapsed > L.budget) {
        var mv = th.best; S.think = null;
        if (mv) applyMove(mv); else checkEnd();
        return;
      }
      th.depth++;
    }

    // ── input ─────────────────────────────────────────────────────────────
    var mx = 0, my = 0;
    function move(lx, ly) {
      mx = lx; my = ly;
      var c = Math.floor((lx - BX) / SQ), r = Math.floor((ly - BY) / SQ);
      S && (S.hover = (c >= 0 && c < 8 && r >= 0 && r < 8) ? viewToSq(r, c) : -1);
    }
    function viewToSq(r, c) { return S.side === WHITE ? r * 8 + c : (7 - r) * 8 + (7 - c); }
    function sqToView(s) { var r = s >> 3, c = s & 7; return S.side === WHITE ? [r, c] : [7 - r, 7 - c]; }
    function hit(b) { return mx >= b[0] && mx <= b[0] + b[2] && my >= b[1] && my <= b[1] + b[3]; }

    function click() {
      if (!S) return;
      var i;
      for (i = 0; i < S.hot.length; i++) if (hit(S.hot[i].b)) { S.hot[i].f(); return; }
      if (S.phase !== "play" || S.result || S.think) return;
      if (S.promo) return;
      if (pos.turn !== S.side) return;
      var sq = S.hover;
      if (sq < 0) return;
      if (S.sel >= 0) {
        var picked = [];
        for (i = 0; i < S.dests.length; i++) if (mT(S.dests[i]) === sq) picked.push(S.dests[i]);
        if (picked.length === 1) { applyMove(picked[0]); return; }
        if (picked.length > 1) { S.promo = { to: sq, opts: picked }; return; }
      }
      var p = pos.b[sq];
      if (p && col(p) === S.side) {
        S.sel = sq; S.dests = [];
        for (i = 0; i < S.legal.length; i++) if (mF(S.legal[i]) === sq) S.dests.push(S.legal[i]);
      } else { S.sel = -1; S.dests = []; }
    }

    function update(dt) {
      if (!S) return;
      if (S.phase === "play" && S.think && !S.result) stepThink();
    }

    // ── piece artwork (vector, drawn in a 100x100 box) ────────────────────
    var BASE_D = "M28 74 L72 74 L76 84 L83 84 L83 94 L17 94 L17 84 L24 84 Z";
    var ART = {
      1: ["M50 22 a11 11 0 1 1 -0.01 0 z", "M40 40 Q50 47 60 40 L64 50 Q50 57 36 50 Z", "M37 52 Q50 59 63 52 L71 74 L29 74 Z", BASE_D],
      2: ["M22 74 C21 60 28 51 39 47 C33 52 24 54 18 52 C13 50 12 44 15 40 C21 33 29 28 38 24 C42 21 46 18 49 15 L53 4 L64 22 C75 31 82 47 82 64 L82 74 Z",
          "M53 4 L64 22 C75 31 82 47 82 64 L75 56 L78 47 L71 42 L72 34 L64 30 L63 21 Z", BASE_D],
      3: ["M50 6 a5.5 5.5 0 1 1 -0.01 0 z",
          "M50 14 C64 26 71 38 71 48 C71 60 62 67 50 67 C38 67 29 60 29 48 C29 38 36 26 50 14 Z",
          "M31 67 Q50 74 69 67 L72 76 Q50 83 28 76 Z", BASE_D],
      4: ["M27 18 h11 v9 h9 v-9 h6 v9 h9 v-9 h11 v24 h-46 z", "M33 44 L36 64 L64 64 L67 44 Z", "M28 64 h44 v10 h-44 z", BASE_D],
      5: ["M28 46 L22 22 L33 36 L38 16 L46 34 L50 10 L54 34 L62 16 L67 36 L78 22 L72 46 Z",
          "M22 22 a4 4 0 1 1 -0.01 0 z", "M38 16 a4 4 0 1 1 -0.01 0 z", "M50 10 a4.5 4.5 0 1 1 -0.01 0 z",
          "M62 16 a4 4 0 1 1 -0.01 0 z", "M78 22 a4 4 0 1 1 -0.01 0 z",
          "M29 47 h42 v9 h-42 z", "M32 58 Q50 64 68 58 L72 74 L28 74 Z", BASE_D],
      6: ["M46 4 h8 v7 h7 v8 h-7 v9 h-8 v-9 h-7 v-8 h7 z", "M32 50 Q33 30 50 30 Q67 30 68 50 Z",
          "M30 50 h40 v8 h-40 z", "M33 60 Q50 66 67 60 L72 74 L28 74 Z", BASE_D]
    };
    var DETAIL = { 3: ["M55 22 L60 27 L45 47 L40 42 Z"] };
    var PATHS = null;
    function buildPaths() {
      PATHS = {}; 
      for (var k in ART) {
        var a = [], i;
        for (i = 0; i < ART[k].length; i++) a.push(new Path2D(ART[k][i]));
        PATHS[k] = { main: a, det: (DETAIL[k] || []).map(function (d) { return new Path2D(d); }) };
      }
    }

    var C_LIGHT = "#3d6154", C_DARK = "#1d3129";
    function drawPiece(p, x, y, size, alpha) {
      if (!PATHS) buildPaths();
      var t = typ(p), white = col(p) === WHITE, art = PATHS[t];
      if (!art) return;
      var fill = white ? "#f2ece0" : "#1b2320", edge = white ? "#0c1512" : "#7fe3b8";
      ctx.save();
      ctx.globalAlpha = alpha === undefined ? 1 : alpha;
      ctx.translate(x, y);
      ctx.scale(size / 100, size / 100);
      ctx.lineJoin = "round";
      ctx.lineWidth = 3.4;
      if (!white) { ctx.shadowColor = "rgba(127,227,184,0.55)"; ctx.shadowBlur = 8; }
      for (var i = 0; i < art.main.length; i++) {
        ctx.fillStyle = fill; ctx.fill(art.main[i]);
        ctx.strokeStyle = edge; ctx.stroke(art.main[i]);
      }
      ctx.shadowBlur = 0;
      ctx.fillStyle = edge;
      for (var j = 0; j < art.det.length; j++) ctx.fill(art.det[j]);
      if (t === WN) { ctx.beginPath(); ctx.arc(44, 29, 3.4, 0, 6.2832); ctx.fill(); }
      ctx.restore();
    }

    // ── rendering ─────────────────────────────────────────────────────────
    function btn(label, x, y, w, h, colr, fn, small) {
      var on = mx >= x && mx <= x + w && my >= y && my <= y + h;
      ctx.save();
      ctx.fillStyle = on ? "rgba(255,255,255,0.10)" : "rgba(255,255,255,0.03)";
      rr(x, y, w, h, 7); ctx.fill();
      ctx.strokeStyle = colr; ctx.lineWidth = 1.4; ctx.globalAlpha = on ? 1 : 0.75;
      if (on) { ctx.shadowColor = colr; ctx.shadowBlur = 12; }
      rr(x, y, w, h, 7); ctx.stroke();
      ctx.restore();
      ctx.fillStyle = colr; ctx.textAlign = "center"; ctx.textBaseline = "middle";
      ctx.font = "bold " + (small ? 13 : 15) + "px " + MONO;
      ctx.fillText(label, x + w / 2, y + h / 2 + 1);
      ctx.textBaseline = "alphabetic";
      S.hot.push({ b: [x, y, w, h], f: fn });
    }

    function renderSetup() {
      var cx = LW / 2;
      ctx.textAlign = "center";
      glowText("CHESS", cx, 92, "#f2ece0", "bold 52px " + MONO);
      ctx.fillStyle = "rgba(127,227,184,0.55)"; ctx.font = "13px " + MONO;
      ctx.fillText("pick a strength \u00b7 pick a colour \u00b7 tap a piece then tap a square", cx, 118);

      ctx.fillStyle = "rgba(127,227,184,0.75)"; ctx.font = "bold 13px " + MONO;
      ctx.textAlign = "left"; ctx.fillText("DIFFICULTY", cx - 260, 158);

      var i, y = 172, bw = 140, gap = 10, tot = 5 * bw + 4 * gap, x0 = cx - tot / 2;
      for (i = 0; i < 5; i++) {
        (function (n) {
          var c = ["#7fe3b8", "#33ff99", "#39d6ff", "#ffd23d", "#ff7a3d"][n];
          var x = x0 + n * (bw + gap);
          if (n === S.level) { ctx.save(); ctx.fillStyle = c; ctx.globalAlpha = 0.16; rr(x - 3, y - 3, bw + 6, 50, 9); ctx.fill(); ctx.restore(); }
          btn(LEVELS[n].name, x, y, bw, 44, c, function () { S.level = n; });
        })(i);
      }
      ctx.textAlign = "center"; ctx.fillStyle = "rgba(242,236,224,0.6)"; ctx.font = "14px " + MONO;
      ctx.fillText(LEVELS[S.level].blurb, cx, 244);

      ctx.textAlign = "left"; ctx.fillStyle = "rgba(127,227,184,0.75)"; ctx.font = "bold 13px " + MONO;
      ctx.fillText("YOU PLAY", cx - 260, 288);
      var sw = 180;
      if (S.side === WHITE) { ctx.save(); ctx.fillStyle = "#f2ece0"; ctx.globalAlpha = 0.14; rr(cx - 200, 299, sw + 6, 50, 9); ctx.fill(); ctx.restore(); }
      btn("WHITE", cx - 197, 302, sw, 44, "#f2ece0", function () { S.side = WHITE; });
      if (S.side === BLACK) { ctx.save(); ctx.fillStyle = "#7fe3b8"; ctx.globalAlpha = 0.14; rr(cx + 14, 299, sw + 6, 50, 9); ctx.fill(); ctx.restore(); }
      btn("BLACK", cx + 17, 302, sw, 44, "#7fe3b8", function () { S.side = BLACK; });

      btn("START GAME", cx - 110, 380, 220, 52, "#33ff99", function () { newGame(S.level, S.side); });

      ctx.textAlign = "center"; ctx.fillStyle = "rgba(127,227,184,0.35)"; ctx.font = "12px " + MONO;
      ctx.fillText("click the Games tab again to leave", cx, LH - 24);
    }

    function renderBoard() {
      var r, c, i, s, v;
      // frame
      ctx.save();
      ctx.shadowColor = "rgba(0,204,85,0.5)"; ctx.shadowBlur = 18;
      ctx.strokeStyle = "#00cc55"; ctx.lineWidth = 2;
      rr(BX - 7, BY - 7, SQ * 8 + 14, SQ * 8 + 14, 8); ctx.stroke();
      ctx.restore();

      for (r = 0; r < 8; r++) for (c = 0; c < 8; c++) {
        ctx.fillStyle = ((r + c) & 1) ? C_DARK : C_LIGHT;
        ctx.fillRect(BX + c * SQ, BY + r * SQ, SQ, SQ);
      }
      // last move
      if (S.last >= 0) {
        ctx.fillStyle = "rgba(255,210,61,0.22)";
        v = sqToView(S.lastFrom); ctx.fillRect(BX + v[1] * SQ, BY + v[0] * SQ, SQ, SQ);
        v = sqToView(S.last); ctx.fillRect(BX + v[1] * SQ, BY + v[0] * SQ, SQ, SQ);
      }
      // check glow
      if (!S.result || S.result.indexOf("CHECKMATE") >= 0) {
        var side = S.result ? (S.result.indexOf("WHITE WINS") >= 0 ? BLACK : WHITE) : pos.turn;
        if (inCheck(side)) {
          var k = kingSq(side);
          if (k >= 0) {
            v = sqToView(k);
            ctx.save(); ctx.fillStyle = "rgba(255,59,48,0.45)"; ctx.shadowColor = "#ff3b30"; ctx.shadowBlur = 22;
            ctx.fillRect(BX + v[1] * SQ, BY + v[0] * SQ, SQ, SQ); ctx.restore();
          }
        }
      }
      // selection
      if (S.sel >= 0) {
        v = sqToView(S.sel);
        ctx.save(); ctx.strokeStyle = "#33ff99"; ctx.lineWidth = 3; ctx.shadowColor = "#33ff99"; ctx.shadowBlur = 12;
        ctx.strokeRect(BX + v[1] * SQ + 2, BY + v[0] * SQ + 2, SQ - 4, SQ - 4); ctx.restore();
      }
      // hover
      if (S.hover >= 0 && !S.result && pos.turn === S.side && !S.think) {
        v = sqToView(S.hover);
        ctx.save(); ctx.strokeStyle = "rgba(255,255,255,0.35)"; ctx.lineWidth = 2;
        ctx.strokeRect(BX + v[1] * SQ + 1, BY + v[0] * SQ + 1, SQ - 2, SQ - 2); ctx.restore();
      }
      // pieces
      for (i = 0; i < 64; i++) {
        var p = pos.b[i]; if (!p) continue;
        v = sqToView(i);
        drawPiece(p, BX + v[1] * SQ + SQ * 0.07, BY + v[0] * SQ + SQ * 0.07, SQ * 0.86, 1);
      }
      // legal destinations on top
      var seen = {};
      for (i = 0; i < S.dests.length; i++) {
        var t = mT(S.dests[i]); if (seen[t]) continue; seen[t] = 1;
        v = sqToView(t);
        var cxp = BX + v[1] * SQ + SQ / 2, cyp = BY + v[0] * SQ + SQ / 2;
        ctx.save(); ctx.shadowColor = "#33ff99"; ctx.shadowBlur = 10;
        if (pos.b[t] || (mFl(S.dests[i]) & 1)) {
          ctx.strokeStyle = "rgba(51,255,153,0.9)"; ctx.lineWidth = 3.5;
          ctx.beginPath(); ctx.arc(cxp, cyp, SQ * 0.42, 0, 6.2832); ctx.stroke();
        } else {
          ctx.fillStyle = "rgba(51,255,153,0.75)";
          ctx.beginPath(); ctx.arc(cxp, cyp, SQ * 0.15, 0, 6.2832); ctx.fill();
        }
        ctx.restore();
      }
      // coordinates
      ctx.fillStyle = "rgba(127,227,184,0.45)"; ctx.font = "11px " + MONO;
      for (i = 0; i < 8; i++) {
        var fileCh = S.side === WHITE ? FILES.charAt(i) : FILES.charAt(7 - i);
        var rankCh = S.side === WHITE ? String(8 - i) : String(i + 1);
        ctx.textAlign = "center"; ctx.fillText(fileCh, BX + i * SQ + SQ / 2, BY + SQ * 8 + 16);
        ctx.textAlign = "right"; ctx.fillText(rankCh, BX - 10, BY + i * SQ + SQ / 2 + 4);
      }
    }

    function matDiff() {
      var w = 0, b = 0;
      for (var i = 0; i < 64; i++) { var p = pos.b[i]; if (!p || typ(p) === WK) continue; if (col(p) === WHITE) w += VAL[typ(p)]; else b += VAL[typ(p)]; }
      return w - b;
    }

    function renderPanel() {
      var px = BX + SQ * 8 + 26, pw = LW - px - 22;
      if (pw < 150) return;
      ctx.textAlign = "left";

      glowText("CHESS", px, BY + 14, "#f2ece0", "bold 26px " + MONO);
      ctx.fillStyle = ["#7fe3b8", "#33ff99", "#39d6ff", "#ffd23d", "#ff7a3d"][S.level];
      ctx.font = "bold 13px " + MONO;
      ctx.fillText(LEVELS[S.level].name, px, BY + 34);
      ctx.fillStyle = "rgba(127,227,184,0.5)";
      ctx.fillText(S.side === WHITE ? "you: white" : "you: black", px + 90, BY + 34);

      // status
      var y = BY + 62;
      ctx.font = "bold 15px " + MONO;
      if (S.result) { ctx.fillStyle = "#ffd23d"; wrapText(S.result, px, y, pw, 18); }
      else if (S.think) {
        ctx.fillStyle = "#39d6ff";
        var dots = ".".repeat(1 + (((now / 320) | 0) % 3));
        ctx.fillText("THINKING" + dots, px, y);
        ctx.font = "12px " + MONO; ctx.fillStyle = "rgba(57,214,255,0.6)";
        ctx.fillText("depth " + S.think.depth, px, y + 17);
      } else if (pos.turn === S.side) {
        ctx.fillStyle = "#33ff99";
        ctx.fillText(inCheck(pos.turn) ? "YOUR MOVE \u2014 CHECK!" : "YOUR MOVE", px, y);
      } else { ctx.fillStyle = "rgba(127,227,184,0.7)"; ctx.fillText("\u2014", px, y); }

      // captured material
      var cy0 = BY + 96;
      ctx.font = "11px " + MONO; ctx.fillStyle = "rgba(127,227,184,0.5)";
      ctx.fillText("CAPTURED", px, cy0 - 8);
      var i, gotW = 0, gotB = 0;
      for (i = 0; i < S.caps.length; i++) {
        var p = S.caps[i];
        if (col(p) === BLACK) { drawPiece(p, px + gotB * 15, cy0, 26, 0.95); gotB++; }
      }
      for (i = 0; i < S.caps.length; i++) {
        var p2 = S.caps[i];
        if (col(p2) === WHITE) { drawPiece(p2, px + gotW * 15, cy0 + 30, 26, 0.95); gotW++; }
      }
      var md = matDiff();
      if (md !== 0) {
        ctx.font = "bold 12px " + MONO; ctx.fillStyle = md > 0 ? "#f2ece0" : "#7fe3b8";
        ctx.textAlign = "right";
        ctx.fillText((md > 0 ? "+" : "") + (md / 100).toFixed(1), px + pw, cy0 + 18);
        ctx.textAlign = "left";
      }

      // move list
      var my0 = BY + 168, rows = Math.floor((BY + SQ * 8 - 60 - my0) / 15);
      ctx.font = "11px " + MONO; ctx.fillStyle = "rgba(127,227,184,0.5)";
      ctx.fillText("MOVES", px, my0 - 8);
      var pairs = [];
      for (i = 0; i < S.moves.length; i += 2) pairs.push([S.moves[i], S.moves[i + 1]]);
      var startAt = Math.max(0, pairs.length - rows);
      ctx.font = "12px " + MONO;
      for (i = startAt; i < pairs.length; i++) {
        var yy = my0 + (i - startAt) * 15;
        ctx.fillStyle = "rgba(127,227,184,0.35)"; ctx.fillText(String(i + 1) + ".", px, yy);
        ctx.fillStyle = "#f2ece0"; ctx.fillText(pairs[i][0].san, px + 26, yy);
        if (pairs[i][1]) { ctx.fillStyle = "#7fe3b8"; ctx.fillText(pairs[i][1].san, px + 84, yy); }
      }

      // buttons
      var byy = BY + SQ * 8 - 40, bw2 = Math.min(96, (pw - 16) / 3);
      btn("NEW", px, byy, bw2, 34, "#33ff99", function () { S.phase = "setup"; S.think = null; }, true);
      btn("UNDO", px + bw2 + 8, byy, bw2, 34, "#ffd23d", function () { undoPair(); }, true);
      btn("FLIP", px + (bw2 + 8) * 2, byy, bw2, 34, "#39d6ff", function () { S.side ^= 8; }, true);
    }

    function wrapText(txt, x, y, w, lh) {
      var words = txt.split(" "), line = "", i;
      for (i = 0; i < words.length; i++) {
        var test = line ? line + " " + words[i] : words[i];
        if (ctx.measureText(test).width > w && line) { ctx.fillText(line, x, y); y += lh; line = words[i]; }
        else line = test;
      }
      if (line) ctx.fillText(line, x, y);
    }

    function renderPromo() {
      var opts = S.promo.opts, n = opts.length, w = 62, h = 62, tot = n * w + (n - 1) * 8;
      var x0 = BX + SQ * 4 - tot / 2, y0 = BY + SQ * 3.5;
      ctx.save(); ctx.fillStyle = "rgba(0,0,0,0.72)"; ctx.fillRect(BX, BY, SQ * 8, SQ * 8); ctx.restore();
      ctx.textAlign = "center"; ctx.fillStyle = "#33ff99"; ctx.font = "bold 16px " + MONO;
      ctx.fillText("PROMOTE TO", BX + SQ * 4, y0 - 22);
      for (var i = 0; i < n; i++) {
        (function (k) {
          var x = x0 + k * (w + 8);
          var on = mx >= x && mx <= x + w && my >= y0 && my <= y0 + h;
          ctx.save(); ctx.fillStyle = on ? "rgba(51,255,153,0.22)" : "rgba(255,255,255,0.06)";
          rr(x, y0, w, h, 8); ctx.fill();
          ctx.strokeStyle = "#33ff99"; ctx.lineWidth = 1.6; rr(x, y0, w, h, 8); ctx.stroke(); ctx.restore();
          drawPiece(mP(opts[k]) | S.side, x + 5, y0 + 4, w - 10, 1);
          S.hot.push({ b: [x, y0, w, h], f: function () { var m = opts[k]; S.promo = null; applyMove(m); } });
        })(i);
      }
    }

    function render() {
      if (!S) reset();
      S.hot = [];
      if (S.phase === "setup") { renderSetup(); return; }
      renderBoard();
      renderPanel();
      if (S.promo) renderPromo();
      if (S.result) {
        ctx.save();
        ctx.fillStyle = "rgba(8,12,8,0.78)";
        rr(BX + 26, BY + SQ * 3.2, SQ * 8 - 52, 92, 10); ctx.fill();
        ctx.strokeStyle = "#ffd23d"; ctx.lineWidth = 1.6; ctx.shadowColor = "#ffd23d"; ctx.shadowBlur = 16;
        rr(BX + 26, BY + SQ * 3.2, SQ * 8 - 52, 92, 10); ctx.stroke();
        ctx.restore();
        ctx.textAlign = "center"; ctx.fillStyle = "#ffd23d"; ctx.font = "bold 17px " + MONO;
        wrapText(S.result, BX + SQ * 4, BY + SQ * 3.2 + 36, SQ * 8 - 80, 22);
        ctx.fillStyle = "rgba(51,255,153,0.75)"; ctx.font = "13px " + MONO;
        ctx.fillText("NEW starts another game", BX + SQ * 4, BY + SQ * 3.2 + 74);
      }
    }

    function resize(cw, ch) {
      var nl = Math.max(790, Math.min(1400, Math.round(LH * cw / ch)));
      if (nl === LW) return;
      LW = nl; api.LW = LW; api.LH = LH;
    }

    api.reset = reset; api.move = move; api.click = click; api.update = update;
    api.render = render; api.resize = resize; api._mousedownFires = true;
    api._eng = { pos: pos, genLegal: genLegal, genPseudo: genPseudo, make: make, unmake: unmake,
                 setStart: setStart, inCheck: inCheck, mk: mk, mF: mF, mT: mT, mP: mP, mFl: mFl,
                 sqName: sqName, rootSearch: rootSearch, evaluate: evaluate };
    return api;
  })();

  // ╔══════════════════════════════════════════════════════════════════════╗
  // ║  CHECKERS  (English draughts: forced jumps, multi-jumps, crowning)    ║
  // ╚══════════════════════════════════════════════════════════════════════╝
  var Checkers = (function () {
    var LH = 560, LW = 900, SQ = 60, BX = 26, BY = 40, S = null;
    var api = { LW: LW, LH: LH };
    var KEY_LV = "fa_dam_level";

    // 0 empty, 1 you-man, 2 you-king, 3 cpu-man, 4 cpu-king
    var YOU = 1, CPU = 2;
    function side(p) { return p === 0 ? 0 : (p <= 2 ? YOU : CPU); }
    function isKing(p) { return p === 2 || p === 4; }
    function dark(r, c) { return ((r + c) & 1) === 1; }

    var board = new Int8Array(64);

    function setStart() {
      for (var i = 0; i < 64; i++) board[i] = 0;
      for (var r = 0; r < 8; r++) for (var c = 0; c < 8; c++) {
        if (!dark(r, c)) continue;
        if (r < 3) board[r * 8 + c] = 3;
        else if (r > 4) board[r * 8 + c] = 1;
      }
    }

    var DIRS = [[-1, -1], [-1, 1], [1, -1], [1, 1]];
    function fwdOk(p, dr) { return isKing(p) ? true : (side(p) === YOU ? dr === -1 : dr === 1); }

    function jumpsFrom(b, sq, p, caps, path, out) {
      var r = sq >> 3, c = sq & 7, found = false, d;
      for (d = 0; d < 4; d++) {
        var dr = DIRS[d][0], dc = DIRS[d][1];
        if (!fwdOk(p, dr)) continue;
        var mr = r + dr, mc = c + dc, tr = r + dr * 2, tc = c + dc * 2;
        if (tr < 0 || tr > 7 || tc < 0 || tc > 7) continue;
        var mid = mr * 8 + mc, dst = tr * 8 + tc;
        if (b[dst] !== 0) continue;
        var vic = b[mid];
        if (!vic || side(vic) === side(p)) continue;
        if (caps.indexOf(mid) >= 0) continue;
        var crowned = !isKing(p) && ((side(p) === YOU && tr === 0) || (side(p) === CPU && tr === 7));
        b[sq] = 0; var savedVic = b[mid]; b[mid] = 0; b[dst] = crowned ? (isKing(p) ? p : p + 1) : p;
        var nc = caps.concat([mid]), np2 = path.concat([dst]);
        var deeper = false;
        if (!crowned) deeper = jumpsFrom(b, dst, b[dst], nc, np2, out);
        b[dst] = 0; b[mid] = savedVic; b[sq] = p;
        if (!deeper) out.push({ from: path[0], to: dst, path: np2, caps: nc, crown: crowned });
        found = true;
      }
      return found;
    }

    function genMoves(b, who) {
      var jumps = [], plain = [], i, d;
      for (i = 0; i < 64; i++) {
        var p = b[i];
        if (!p || side(p) !== who) continue;
        jumpsFrom(b, i, p, [], [i], jumps);
      }
      if (jumps.length) return jumps;
      for (i = 0; i < 64; i++) {
        var q = b[i];
        if (!q || side(q) !== who) continue;
        var r = i >> 3, c = i & 7;
        for (d = 0; d < 4; d++) {
          var dr = DIRS[d][0], dc = DIRS[d][1];
          if (!fwdOk(q, dr)) continue;
          var tr = r + dr, tc = c + dc;
          if (tr < 0 || tr > 7 || tc < 0 || tc > 7) continue;
          var dst = tr * 8 + tc;
          if (b[dst]) continue;
          var crowned = !isKing(q) && ((who === YOU && tr === 0) || (who === CPU && tr === 7));
          plain.push({ from: i, to: dst, path: [i, dst], caps: [], crown: crowned });
        }
      }
      return plain;
    }

    function doMove(b, m) {
      var p = b[m.from], i;
      b[m.from] = 0;
      var undoCaps = [];
      for (i = 0; i < m.caps.length; i++) { undoCaps.push(b[m.caps[i]]); b[m.caps[i]] = 0; }
      b[m.to] = m.crown ? p + 1 : p;
      return { piece: p, caps: undoCaps };
    }
    function undoMove(b, m, u) {
      b[m.to] = 0;
      for (var i = 0; i < m.caps.length; i++) b[m.caps[i]] = u.caps[i];
      b[m.from] = u.piece;
    }

    // ── evaluation (positive = good for CPU) ──────────────────────────────
    var CENTRE = [0,0,0,0,0,0,0,0, 0,1,1,1,1,1,1,0, 0,1,2,2,2,2,1,0, 0,1,2,3,3,2,1,0,
                  0,1,2,3,3,2,1,0, 0,1,2,2,2,2,1,0, 0,1,1,1,1,1,1,0, 0,0,0,0,0,0,0,0];
    function evaluate(b) {
      var sc = 0, i, nMen = 0;
      for (i = 0; i < 64; i++) {
        var p = b[i]; if (!p) continue;
        var r = i >> 3, k = isKing(p), v = k ? 190 : 100;
        v += CENTRE[i] * 3;
        if (!k) { v += (side(p) === CPU ? r : 7 - r) * 6; nMen++; }
        if (side(p) === CPU) { if (r === 0) v += 8; sc += v; } else { if (r === 7) v += 8; sc -= v; }
      }
      return sc;
    }

    function negamax(b, who, depth, alpha, beta) {
      var ms = genMoves(b, who);
      if (!ms.length) return -30000 - depth;
      if (depth <= 0) {
        var anyCap = ms[0].caps.length > 0;
        if (!anyCap) return who === CPU ? evaluate(b) : -evaluate(b);
        depth = 1; // extend through capture sequences
      }
      var best = -1e9, i;
      // order: longest capture chains first
      ms.sort(function (a, c) { return c.caps.length - a.caps.length; });
      for (i = 0; i < ms.length; i++) {
        var u = doMove(b, ms[i]);
        var v = -negamax(b, who === CPU ? YOU : CPU, depth - 1, -beta, -alpha);
        undoMove(b, ms[i], u);
        if (v > best) best = v;
        if (best > alpha) alpha = best;
        if (alpha >= beta) break;
      }
      return best;
    }

    function pickMove(b, maxDepth, rnd) {
      var ms = genMoves(b, CPU), i, d;
      if (!ms.length) return null;
      if (ms.length === 1) return ms[0];
      if (rnd > 0 && Math.random() < rnd) return ms[(Math.random() * ms.length) | 0];
      ms.sort(function (a, c) { return c.caps.length - a.caps.length; });
      var t0 = performance.now(), budget = 900, best = ms[0], prev = null;
      // iterative deepening: always finish a depth before starting the next one,
      // so running out of time on a slow machine just means a shallower answer.
      for (d = 2; d <= maxDepth; d++) {
        var bd = null, bestSc = -1e9, cut = false;
        if (prev) { var k = ms.indexOf(prev); if (k > 0) { ms.splice(k, 1); ms.unshift(prev); } }
        for (i = 0; i < ms.length; i++) {
          var u = doMove(b, ms[i]);
          var v = -negamax(b, YOU, d - 1, -1e9, 1e9);
          undoMove(b, ms[i], u);
          if (v > bestSc || (v === bestSc && Math.random() < 0.25)) { bestSc = v; bd = ms[i]; }
          if (performance.now() - t0 > budget) { cut = true; break; }
        }
        if (!cut && bd) { best = bd; prev = bd; }
        if (cut || performance.now() - t0 > budget) break;
      }
      return best;
    }

    var LEVELS = [
      { name: "EASY",   depth: 2, rnd: 0.35, blurb: "happy to give pieces away" },
      { name: "MEDIUM", depth: 4, rnd: 0.08, blurb: "spots the obvious traps" },
      { name: "HARD",   depth: 7, rnd: 0,    blurb: "sets up multi-jumps" },
      { name: "BRUTAL", depth: 10, rnd: 0,    blurb: "sees the whole board coming" }
    ];

    // ── game ──────────────────────────────────────────────────────────────
    function lvGet() { var v = hiGet(KEY_LV); return (v >= 1 && v <= 4) ? v - 1 : 1; }

    function reset() {
      setStart();
      S = { phase: "setup", level: lvGet(), turn: YOU, sel: -1, dests: [], hover: -1,
            last: null, hist: [], result: "", hot: [], think: 0, capsYou: 0, capsCpu: 0,
            anim: null, msg: "", lcache: null };
    }

    function newGame(level) {
      setStart();
      S.level = level; S.phase = "play"; S.turn = YOU; S.sel = -1; S.dests = [];
      S.last = null; S.hist = []; S.result = ""; S.think = 0; S.capsYou = 0; S.capsCpu = 0;
      S.anim = null; S.msg = ""; S.lcache = null;
      hiSet(KEY_LV, level + 1);
    }

    // cached: renderBoard() asks for this every frame to draw the must-jump hint
    function legalNow() { if (!S.lcache) S.lcache = genMoves(board, S.turn); return S.lcache; }
    function invalidate() { if (S) S.lcache = null; }

    function endCheck() {
      var ms = legalNow();
      if (!ms.length) S.result = S.turn === YOU ? "NO MOVES LEFT \u2014 CPU WINS" : "CPU IS STUCK \u2014 YOU WIN";
      var you = 0, cpu = 0;
      for (var i = 0; i < 64; i++) { var p = board[i]; if (!p) continue; if (side(p) === YOU) you++; else cpu++; }
      if (!you) S.result = "ALL YOUR PIECES TAKEN \u2014 CPU WINS";
      else if (!cpu) S.result = "YOU CLEARED THE BOARD \u2014 YOU WIN";
    }

    function play(m) {
      S.hist.push({ b: board.slice(0), turn: S.turn, cy: S.capsYou, cc: S.capsCpu });
      if (S.turn === YOU) S.capsYou += m.caps.length; else S.capsCpu += m.caps.length;
      doMove(board, m);
      S.last = m; S.sel = -1; S.dests = [];
      S.msg = m.caps.length > 1 ? (m.caps.length + "-JUMP!") : (m.crown ? "CROWNED" : "");
      S.turn = S.turn === YOU ? CPU : YOU;
      invalidate();
      endCheck();
      if (!S.result && S.turn === CPU) S.think = now + 320;
    }

    function undoPair() {
      if (S.think) return;
      var n = 0;
      while (S.hist.length && n < 2) {
        var h = S.hist.pop();
        board.set(h.b); S.turn = h.turn; S.capsYou = h.cy; S.capsCpu = h.cc;
        n++;
        invalidate();
        if (S.turn === YOU) break;
      }
      S.result = ""; S.sel = -1; S.dests = []; S.last = null; S.msg = "";
    }

    // ── input ─────────────────────────────────────────────────────────────
    var mx = 0, my = 0;
    function move(lx, ly) {
      mx = lx; my = ly;
      var c = Math.floor((lx - BX) / SQ), r = Math.floor((ly - BY) / SQ);
      if (S) S.hover = (c >= 0 && c < 8 && r >= 0 && r < 8) ? r * 8 + c : -1;
    }
    function hit(b) { return mx >= b[0] && mx <= b[0] + b[2] && my >= b[1] && my <= b[1] + b[3]; }

    function click() {
      if (!S) return;
      var i;
      for (i = 0; i < S.hot.length; i++) if (hit(S.hot[i].b)) { S.hot[i].f(); return; }
      if (S.phase !== "play" || S.result || S.turn !== YOU || S.think) return;
      var sq = S.hover; if (sq < 0) return;
      if (S.sel >= 0) {
        var opts = [];
        for (i = 0; i < S.dests.length; i++) if (S.dests[i].to === sq) opts.push(S.dests[i]);
        if (opts.length) {
          var pick = opts[0];
          for (i = 1; i < opts.length; i++) if (opts[i].caps.length > pick.caps.length) pick = opts[i];
          play(pick); return;
        }
      }
      if (side(board[sq]) === YOU) {
        var all = legalNow(), d = [];
        for (i = 0; i < all.length; i++) if (all[i].from === sq) d.push(all[i]);
        if (d.length) { S.sel = sq; S.dests = d; }
        else { S.sel = sq; S.dests = []; }
      } else { S.sel = -1; S.dests = []; }
    }

    function update(dt) {
      if (!S || S.phase !== "play" || S.result) return;
      if (S.think && now >= S.think) {
        S.think = 0;
        var L = LEVELS[S.level];
        var m = pickMove(board, L.depth, L.rnd);
        if (m) play(m); else endCheck();
      }
    }

    // ── rendering ─────────────────────────────────────────────────────────
    var C_LIGHT = "#3d6154", C_DARK = "#1d3129";
    var YOU_A = "#f2ece0", YOU_B = "#b9ae98", CPU_A = "#ff5c5c", CPU_B = "#8f2020";

    function btn(label, x, y, w, h, colr, fn, small) {
      var on = mx >= x && mx <= x + w && my >= y && my <= y + h;
      ctx.save();
      ctx.fillStyle = on ? "rgba(255,255,255,0.10)" : "rgba(255,255,255,0.03)";
      rr(x, y, w, h, 7); ctx.fill();
      ctx.strokeStyle = colr; ctx.lineWidth = 1.4; ctx.globalAlpha = on ? 1 : 0.75;
      if (on) { ctx.shadowColor = colr; ctx.shadowBlur = 12; }
      rr(x, y, w, h, 7); ctx.stroke();
      ctx.restore();
      ctx.fillStyle = colr; ctx.textAlign = "center"; ctx.textBaseline = "middle";
      ctx.font = "bold " + (small ? 13 : 15) + "px " + MONO;
      ctx.fillText(label, x + w / 2, y + h / 2 + 1);
      ctx.textBaseline = "alphabetic";
      S.hot.push({ b: [x, y, w, h], f: fn });
    }

    function disc(cx, cy, r, p, lift) {
      var mine = side(p) === YOU;
      var a = mine ? YOU_A : CPU_A, b = mine ? YOU_B : CPU_B;
      ctx.save();
      ctx.fillStyle = "rgba(0,0,0,0.45)";
      ctx.beginPath(); ctx.ellipse(cx + 2, cy + (lift ? 7 : 4), r * 0.94, r * 0.42, 0, 0, 6.2832); ctx.fill();
      var g = ctx.createRadialGradient(cx - r * 0.35, cy - r * 0.45, r * 0.15, cx, cy, r);
      g.addColorStop(0, a); g.addColorStop(0.55, a); g.addColorStop(1, b);
      ctx.shadowColor = mine ? "rgba(242,236,224,0.5)" : "rgba(255,92,92,0.55)";
      ctx.shadowBlur = 12;
      ctx.fillStyle = g;
      ctx.beginPath(); ctx.arc(cx, cy, r, 0, 6.2832); ctx.fill();
      ctx.shadowBlur = 0;
      ctx.strokeStyle = mine ? "rgba(70,60,45,0.8)" : "rgba(60,10,10,0.85)";
      ctx.lineWidth = 2; ctx.beginPath(); ctx.arc(cx, cy, r, 0, 6.2832); ctx.stroke();
      ctx.strokeStyle = "rgba(0,0,0,0.25)"; ctx.lineWidth = 1.5;
      ctx.beginPath(); ctx.arc(cx, cy, r * 0.72, 0, 6.2832); ctx.stroke();
      ctx.strokeStyle = "rgba(255,255,255,0.35)"; ctx.lineWidth = 2;
      ctx.beginPath(); ctx.arc(cx, cy, r * 0.82, Math.PI * 1.05, Math.PI * 1.55); ctx.stroke();
      if (isKing(p)) {
        ctx.fillStyle = mine ? "#7a6a4a" : "#ffd23d";
        ctx.shadowColor = "#ffd23d"; ctx.shadowBlur = mine ? 0 : 10;
        var s = r * 0.5;
        ctx.beginPath();
        ctx.moveTo(cx - s, cy + s * 0.55);
        ctx.lineTo(cx - s * 1.05, cy - s * 0.6);
        ctx.lineTo(cx - s * 0.4, cy - s * 0.05);
        ctx.lineTo(cx, cy - s * 0.85);
        ctx.lineTo(cx + s * 0.4, cy - s * 0.05);
        ctx.lineTo(cx + s * 1.05, cy - s * 0.6);
        ctx.lineTo(cx + s, cy + s * 0.55);
        ctx.closePath(); ctx.fill();
        ctx.shadowBlur = 0;
      }
      ctx.restore();
    }

    function renderSetup() {
      var cx = LW / 2;
      ctx.textAlign = "center";
      glowText("CHECKERS", cx, 108, "#ff5c5c", "bold 50px " + MONO);
      ctx.fillStyle = "rgba(127,227,184,0.55)"; ctx.font = "13px " + MONO;
      ctx.fillText("jumps are compulsory \u00b7 chain them for a multi-jump \u00b7 reach the far row to crown", cx, 136);
      var i, y = 200, bw = 150, gap = 12, tot = 4 * bw + 3 * gap, x0 = cx - tot / 2;
      for (i = 0; i < 4; i++) {
        (function (n) {
          var c = ["#7fe3b8", "#33ff99", "#ffd23d", "#ff5c5c"][n];
          var x = x0 + n * (bw + gap);
          if (n === S.level) { ctx.save(); ctx.fillStyle = c; ctx.globalAlpha = 0.16; rr(x - 3, y - 3, bw + 6, 50, 9); ctx.fill(); ctx.restore(); }
          btn(LEVELS[n].name, x, y, bw, 44, c, function () { S.level = n; });
        })(i);
      }
      ctx.textAlign = "center"; ctx.fillStyle = "rgba(242,236,224,0.6)"; ctx.font = "14px " + MONO;
      ctx.fillText(LEVELS[S.level].blurb, cx, 274);
      btn("START GAME", cx - 110, 330, 220, 52, "#33ff99", function () { newGame(S.level); });
      ctx.textAlign = "center"; ctx.fillStyle = "rgba(127,227,184,0.35)"; ctx.font = "12px " + MONO;
      ctx.fillText("click the Games tab again to leave", cx, LH - 24);
    }

    function renderBoard() {
      var r, c, i;
      ctx.save();
      ctx.shadowColor = "rgba(0,204,85,0.5)"; ctx.shadowBlur = 18;
      ctx.strokeStyle = "#00cc55"; ctx.lineWidth = 2;
      rr(BX - 7, BY - 7, SQ * 8 + 14, SQ * 8 + 14, 8); ctx.stroke();
      ctx.restore();
      for (r = 0; r < 8; r++) for (c = 0; c < 8; c++) {
        ctx.fillStyle = dark(r, c) ? C_DARK : C_LIGHT;
        ctx.fillRect(BX + c * SQ, BY + r * SQ, SQ, SQ);
      }
      if (S.last) {
        ctx.fillStyle = "rgba(255,210,61,0.20)";
        for (i = 0; i < S.last.path.length; i++) {
          var s = S.last.path[i];
          ctx.fillRect(BX + (s & 7) * SQ, BY + (s >> 3) * SQ, SQ, SQ);
        }
      }
      if (S.sel >= 0) {
        ctx.save(); ctx.strokeStyle = "#33ff99"; ctx.lineWidth = 3; ctx.shadowColor = "#33ff99"; ctx.shadowBlur = 12;
        ctx.strokeRect(BX + (S.sel & 7) * SQ + 2, BY + (S.sel >> 3) * SQ + 2, SQ - 4, SQ - 4); ctx.restore();
      }
      if (S.hover >= 0 && S.turn === YOU && !S.result) {
        ctx.save(); ctx.strokeStyle = "rgba(255,255,255,0.3)"; ctx.lineWidth = 2;
        ctx.strokeRect(BX + (S.hover & 7) * SQ + 1, BY + (S.hover >> 3) * SQ + 1, SQ - 2, SQ - 2); ctx.restore();
      }
      // must-jump hint
      if (S.turn === YOU && !S.result && !S.think) {
        var ms = legalNow();
        if (ms.length && ms[0].caps.length) {
          var seen = {};
          for (i = 0; i < ms.length; i++) {
            if (seen[ms[i].from]) continue; seen[ms[i].from] = 1;
            ctx.save(); ctx.strokeStyle = "rgba(255,210,61,0.75)"; ctx.lineWidth = 2.5;
            ctx.setLineDash([5, 4]);
            ctx.strokeRect(BX + (ms[i].from & 7) * SQ + 4, BY + (ms[i].from >> 3) * SQ + 4, SQ - 8, SQ - 8);
            ctx.restore();
          }
        }
      }
      for (i = 0; i < 64; i++) {
        var p = board[i]; if (!p) continue;
        disc(BX + (i & 7) * SQ + SQ / 2, BY + (i >> 3) * SQ + SQ / 2, SQ * 0.38, p, S.sel === i);
      }
      for (i = 0; i < S.dests.length; i++) {
        var d = S.dests[i], t = d.to;
        var cxp = BX + (t & 7) * SQ + SQ / 2, cyp = BY + (t >> 3) * SQ + SQ / 2;
        ctx.save(); ctx.shadowColor = d.caps.length ? "#ffd23d" : "#33ff99"; ctx.shadowBlur = 12;
        if (d.caps.length) {
          ctx.strokeStyle = "rgba(255,210,61,0.95)"; ctx.lineWidth = 3.5;
          ctx.beginPath(); ctx.arc(cxp, cyp, SQ * 0.34, 0, 6.2832); ctx.stroke();
          ctx.fillStyle = "rgba(255,210,61,0.9)"; ctx.font = "bold 13px " + MONO;
          ctx.textAlign = "center"; ctx.fillText("x" + d.caps.length, cxp, cyp + 5);
        } else {
          ctx.fillStyle = "rgba(51,255,153,0.75)";
          ctx.beginPath(); ctx.arc(cxp, cyp, SQ * 0.14, 0, 6.2832); ctx.fill();
        }
        ctx.restore();
      }
    }

    function counts() {
      var y = 0, cc = 0, yk = 0, ck = 0;
      for (var i = 0; i < 64; i++) {
        var p = board[i]; if (!p) continue;
        if (side(p) === YOU) { y++; if (isKing(p)) yk++; } else { cc++; if (isKing(p)) ck++; }
      }
      return { y: y, c: cc, yk: yk, ck: ck };
    }

    function renderPanel() {
      var px = BX + SQ * 8 + 26, pw = LW - px - 22;
      if (pw < 150) return;
      ctx.textAlign = "left";
      glowText("CHECKERS", px, BY + 14, "#ff5c5c", "bold 22px " + MONO);
      ctx.fillStyle = ["#7fe3b8", "#33ff99", "#ffd23d", "#ff5c5c"][S.level];
      ctx.font = "bold 13px " + MONO; ctx.fillText(LEVELS[S.level].name, px, BY + 34);

      var y = BY + 66;
      ctx.font = "bold 15px " + MONO;
      if (S.result) { ctx.fillStyle = "#ffd23d"; ctx.fillText("GAME OVER", px, y); }
      else if (S.think) { ctx.fillStyle = "#ff5c5c"; ctx.fillText("CPU THINKING" + ".".repeat(1 + (((now / 300) | 0) % 3)), px, y); }
      else { ctx.fillStyle = "#33ff99"; ctx.fillText("YOUR MOVE", px, y); }
      if (S.msg) { ctx.font = "bold 13px " + MONO; ctx.fillStyle = "#ffd23d"; ctx.fillText(S.msg, px, y + 20); }

      var k = counts(), by0 = BY + 116;
      ctx.font = "11px " + MONO; ctx.fillStyle = "rgba(127,227,184,0.5)";
      ctx.fillText("ON THE BOARD", px, by0 - 10);
      var i;
      for (i = 0; i < k.y; i++) disc(px + 12 + (i % 8) * 22, by0 + 12 + ((i / 8) | 0) * 24, 9, i < k.yk ? 2 : 1, false);
      var yOff = by0 + 12 + Math.ceil(Math.max(1, k.y) / 8) * 24 + 12;
      for (i = 0; i < k.c; i++) disc(px + 12 + (i % 8) * 22, yOff + ((i / 8) | 0) * 24, 9, i < k.ck ? 4 : 3, false);

      var sy = BY + 300;
      ctx.font = "11px " + MONO; ctx.fillStyle = "rgba(127,227,184,0.5)";
      ctx.fillText("TAKEN", px, sy);
      ctx.font = "bold 24px " + MONO;
      ctx.fillStyle = "#f2ece0"; ctx.fillText(String(S.capsYou), px, sy + 30);
      ctx.fillStyle = "rgba(127,227,184,0.5)"; ctx.font = "11px " + MONO; ctx.fillText("by you", px + 34, sy + 30);
      ctx.font = "bold 24px " + MONO; ctx.fillStyle = "#ff5c5c"; ctx.fillText(String(S.capsCpu), px, sy + 60);
      ctx.fillStyle = "rgba(127,227,184,0.5)"; ctx.font = "11px " + MONO; ctx.fillText("by cpu", px + 34, sy + 60);

      var byy = BY + SQ * 8 - 40, bw2 = Math.min(140, (pw - 8) / 2);
      btn("NEW", px, byy, bw2, 34, "#33ff99", function () { S.phase = "setup"; }, true);
      btn("UNDO", px + bw2 + 8, byy, bw2, 34, "#ffd23d", function () { undoPair(); }, true);
    }

    function render() {
      if (!S) reset();
      S.hot = [];
      if (S.phase === "setup") { renderSetup(); return; }
      renderBoard();
      renderPanel();
      if (S.result) {
        ctx.save();
        ctx.fillStyle = "rgba(8,12,8,0.8)";
        rr(BX + 20, BY + SQ * 3.3, SQ * 8 - 40, 86, 10); ctx.fill();
        ctx.strokeStyle = "#ffd23d"; ctx.lineWidth = 1.6; ctx.shadowColor = "#ffd23d"; ctx.shadowBlur = 16;
        rr(BX + 20, BY + SQ * 3.3, SQ * 8 - 40, 86, 10); ctx.stroke();
        ctx.restore();
        ctx.textAlign = "center"; ctx.fillStyle = "#ffd23d"; ctx.font = "bold 16px " + MONO;
        ctx.fillText(S.result, BX + SQ * 4, BY + SQ * 3.3 + 38);
        ctx.fillStyle = "rgba(51,255,153,0.75)"; ctx.font = "13px " + MONO;
        ctx.fillText("NEW starts another game", BX + SQ * 4, BY + SQ * 3.3 + 66);
      }
    }

    function resize(cw, ch) {
      var nl = Math.max(790, Math.min(1400, Math.round(LH * cw / ch)));
      if (nl === LW) return;
      LW = nl; api.LW = LW; api.LH = LH;
    }

    api.reset = reset; api.move = move; api.click = click; api.update = update;
    api.render = render; api.resize = resize; api._mousedownFires = true;
    api._eng = { board: board, genMoves: genMoves, doMove: doMove, undoMove: undoMove,
                 setStart: setStart, pickMove: pickMove, evaluate: evaluate, YOU: YOU, CPU: CPU };
    return api;
  })();

  // ╔══════════════════════════════════════════════════════════════════════╗
  // ║  GRADIUS  (power meter, Options, Moai, scrolling terrain, Big Core)   ║
  // ╚══════════════════════════════════════════════════════════════════════╝
  var Gradius = (function () {
    var LH = 600, LW = 960, SEG = 20, KEY = "fa_hi_gradius", S = null;
    var api = { LW: LW, LH: LH };
    var HUD = 54;                                   // bottom band for the power meter
    var SPEEDS = [230, 320, 420, 520, 620, 720];
    var METER = ["SPEED", "MISSILE", "DOUBLE", "LASER", "OPTION", "FORCE"];
    var MCOL = ["#39d6ff", "#ffd23d", "#33ff99", "#ff5cc8", "#ff7a3d", "#b98cff"];

    // ── helpers ───────────────────────────────────────────────────────────
    function rnd(a, b) { return a + Math.random() * (b - a); }
    function clamp(v, a, b) { return v < a ? a : v > b ? b : v; }
    function playY() { return LH - HUD; }

    function boom(x, y, n, col, spd, big) {
      if (S.parts.length > 340) n = Math.min(n, 6);
      for (var i = 0; i < n; i++) {
        var a = Math.random() * 6.2832, s = rnd(spd * 0.25, spd);
        S.parts.push({ x: x, y: y, vx: Math.cos(a) * s, vy: Math.sin(a) * s, t: 0,
                       dur: rnd(0.28, 0.75), col: col, r: big ? rnd(2, 4.5) : rnd(1, 2.6) });
      }
      S.rings.push({ x: x, y: y, t: 0, dur: big ? 0.5 : 0.3, r0: big ? 10 : 4, r1: big ? 90 : 34, col: col });
      if (big) S.shake = Math.min(1, S.shake + 0.7);
      else S.shake = Math.min(1, S.shake + 0.12);
    }

    // ── terrain ───────────────────────────────────────────────────────────
    // Each column is {t: ceiling height, b: floor height}. Scrolls right→left.
    function newCol() {
      var g = S.gen;
      g.i++;
      if (g.left <= 0) pickSection();
      g.left--;
      var t = g.t, b = g.b;
      switch (g.mode) {
        case "open":  t = 0; b = 26 + Math.sin(g.i * 0.14) * 10; break;
        case "hills": t = 0; b = g.bAim + Math.sin(g.i * 0.19) * 26; break;
        case "cave":  t = g.tAim + Math.sin(g.i * 0.16) * 22; b = g.bAim + Math.cos(g.i * 0.13) * 24; break;
        case "spike": t = 0; b = g.bAim + (Math.abs((g.i % 22) - 11) < 4 ? 150 : 0); break;
        case "moai":  t = 0; b = g.bAim; break;
        case "boss":  t = 0; b = 26; break;
      }
      var col = { t: clamp(t, 0, playY() * 0.42), b: clamp(b, 18, playY() * 0.46), deco: 0 };
      // sprinkle hatches / moai on the floor
      if (g.mode === "moai" && g.i % 26 === 0) col.deco = 1;
      else if ((g.mode === "hills" || g.mode === "spike") && g.i % 34 === 0 && Math.random() < 0.7) col.deco = 2;
      return col;
    }

    function pickSection() {
      var g = S.gen, st = S.stage;
      if (g.queue.length === 0) g.queue = ["open", "hills", "cave", "moai", "spike", "cave"];
      g.mode = g.queue.shift();
      g.left = g.mode === "open" ? 40 : 90 + ((st * 7) % 40);
      g.bAim = g.mode === "cave" ? rnd(70, 120) : rnd(40, 130);
      g.tAim = rnd(70, 130);
      if (g.mode === "moai") g.bAim = 96;
    }

    function colAt(px) {
      var idx = (px + S.off) / SEG, i0 = Math.floor(idx), fr = idx - i0;
      i0 = clamp(i0, 0, S.cols.length - 2);
      var a = S.cols[i0], b = S.cols[i0 + 1];
      return { t: a.t + (b.t - a.t) * fr, b: a.b + (b.b - a.b) * fr };
    }
    function hitsTerrain(x, y, r) {
      var c = colAt(x);
      return (y - r < c.t) || (y + r > playY() - c.b);
    }

    // ── spawning ──────────────────────────────────────────────────────────
    function spawnSquadron() {
      var kind = Math.random(), n = 4, i;
      var carrier = Math.random() < 0.55;             // a red squadron drops a capsule
      var baseY = rnd(70, playY() - 140);
      var pat = kind < 0.4 ? "sine" : kind < 0.75 ? "loop" : "dive";
      var sid = ++S.sqid;
      for (i = 0; i < n; i++) {
        S.foes.push({
          type: "fan", x: LW + 40 + i * 42, y: baseY, hp: 1, r: 13, sq: sid, red: carrier,
          pat: pat, t: -i * 0.09, baseY: baseY, spd: rnd(190, 250), fire: rnd(1.2, 3), amp: rnd(40, 90)
        });
      }
      S.sqcount[sid] = n;
      S.sqcarrier[sid] = carrier;
    }

    function spawnDucker() {
      var c = colAt(LW + 20);
      S.foes.push({ type: "walker", x: LW + 20, y: playY() - c.b - 16, hp: 2, r: 15, fire: rnd(0.8, 1.8), t: 0 });
    }
    function spawnTurret(x, y) {
      S.foes.push({ type: "turret", x: x, y: y, hp: 3, r: 17, fire: rnd(0.6, 1.6), t: 0 });
    }
    function spawnMoai(x, y) {
      S.foes.push({ type: "moai", x: x, y: y, hp: 6, r: 26, fire: rnd(1.2, 2.4), t: 0, burst: 0 });
    }
    function spawnCapsule(x, y) {
      S.caps.push({ x: x, y: y, vx: -110, vy: 0, t: 0 });
    }

    function spawnBoss() {
      var b = {
        type: "boss", x: LW + 200, y: playY() / 2, vx: -110, vy: 0, hp: 26 + S.stage * 9,
        maxhp: 26 + S.stage * 9, coreOpen: 0, t: 0, fire: 1.6, phase: "enter", flash: 0,
        segs: [], w: 190, h: 130
      };
      for (var i = 0; i < 6; i++) b.segs.push({ hp: 3, alive: true });
      S.boss = b;
      S.warn = 3.0;
    }

    // ── shooting ──────────────────────────────────────────────────────────
    function shotOrigins() {
      var o = [{ x: S.ship.x + 26, y: S.ship.y }], i;
      for (i = 0; i < S.opts.length; i++) o.push({ x: S.opts[i].x + 8, y: S.opts[i].y });
      return o;
    }

    function fire() {
      var src = shotOrigins(), i;
      if (S.pw.laser) {
        if (S.lasers.length < (1 + S.opts.length)) {
          for (i = 0; i < src.length; i++)
            S.lasers.push({ x: src[i].x, y: src[i].y, len: 0, maxlen: 280, life: 0 });
        }
      } else {
        var cap = 7 + S.opts.length * 3;
        if (S.bul.length < cap) {
          for (i = 0; i < src.length; i++) {
            S.bul.push({ x: src[i].x, y: src[i].y, vx: 780, vy: 0 });
            if (S.pw.dbl) S.bul.push({ x: src[i].x, y: src[i].y, vx: 560, vy: -560 });
          }
        }
      }
      if (S.pw.missile && S.miss.length < 2 + S.opts.length) {
        S.miss.push({ x: S.ship.x + 10, y: S.ship.y + 6, vx: 240, vy: 300, ground: false });
      }
    }

    // ── power meter ───────────────────────────────────────────────────────
    function activate() {
      var k = S.meter;
      if (k <= 0) return;
      var idx = k - 1;
      if (idx === 0) { if (S.pw.speed < 5) { S.pw.speed++; flash("SPEED UP"); } else return; }
      else if (idx === 1) { if (!S.pw.missile) { S.pw.missile = true; flash("MISSILE"); } else return; }
      else if (idx === 2) { if (!S.pw.dbl || S.pw.laser) { S.pw.dbl = true; S.pw.laser = false; flash("DOUBLE"); } else return; }
      else if (idx === 3) { if (!S.pw.laser) { S.pw.laser = true; S.pw.dbl = false; flash("LASER"); } else return; }
      else if (idx === 4) { if (S.opts.length < 4) { S.opts.push({ x: S.ship.x, y: S.ship.y, d: (S.opts.length + 1) * 11 }); flash("OPTION"); } else return; }
      else if (idx === 5) { S.pw.shield = 3; flash("FORCE FIELD"); }
      S.meter = 0;
    }
    function flash(t) { S.msg = t; S.msgT = 1.4; }

    // ── life cycle ────────────────────────────────────────────────────────
    function reset() {
      S = {
        phase: "ready", stage: 1, score: 0, hi: hiGet(KEY), lives: 3,
        ship: { x: LW * 0.22, y: playY() / 2, tx: LW * 0.22, ty: playY() / 2, inv: 0 },
        trail: [], opts: [], bul: [], lasers: [], miss: [], foes: [], ebul: [], caps: [],
        parts: [], rings: [], cols: [], stars: [],
        pw: { speed: 1, missile: false, dbl: false, laser: false, shield: 0 },
        meter: 0, off: 0, dist: 0, shake: 0, msg: "", msgT: 0, fireCd: 0, spawnCd: 1.4,
        gen: { mode: "open", left: 30, i: 0, t: 0, b: 26, bAim: 60, tAim: 90, queue: [] },
        boss: null, warn: 0, sqid: 0, sqcount: {}, sqcarrier: {}, clear: 0, bossAt: 55
      };
      var n = Math.ceil(LW / SEG) + 4;
      for (var i = 0; i < n; i++) S.cols.push({ t: 0, b: 26, deco: 0 });
      mkStars();
    }

    function mkStars() {
      S.stars = [];
      var n = Math.round(LW / 6);
      for (var i = 0; i < n; i++)
        S.stars.push({ x: Math.random() * LW, y: Math.random() * playY(), z: Math.random() * 0.8 + 0.2 });
    }

    function newStage() {
      S.stage++;
      S.boss = null; S.foes = []; S.ebul = []; S.caps = []; S.dist = 0;
      S.gen.queue = []; S.gen.left = 0; S.gen.mode = "open";
      S.clear = 0; S.bossAt = 55 + S.stage * 4;
    }

    function die() {
      if (S.ship.inv > 0 || S.phase !== "play") return;
      boom(S.ship.x, S.ship.y, 46, "#ffd23d", 340, true);
      boom(S.ship.x, S.ship.y, 26, "#39d6ff", 240, false);
      S.lives--;
      S.opts = []; S.lasers = []; S.miss = [];
      S.pw = { speed: Math.max(1, Math.min(2, S.pw.speed)), missile: false, dbl: false, laser: false, shield: 0 };
      S.meter = 0;
      if (S.lives <= 0) { S.phase = "over"; persist(); return; }
      S.ship.x = LW * 0.18; S.ship.y = playY() / 2;
      S.ship.tx = S.ship.x; S.ship.ty = S.ship.y;
      S.ship.inv = 2.2;
      S.ebul = [];
    }
    function persist() { if (S.score > S.hi) { S.hi = S.score; hiSet(KEY, S.hi); } }
    function award(n) { S.score += n; if (S.score > S.hi) S.hi = S.score; }

    // ── input ─────────────────────────────────────────────────────────────
    function move(lx, ly) {
      if (!S) return;
      S.ship.tx = clamp(lx, 16, LW - 16);
      S.ship.ty = clamp(ly, 14, playY() - 14);
    }
    function click() {
      if (!S) return;
      if (S.phase === "ready") { S.phase = "play"; return; }
      if (S.phase === "over") { reset(); S.phase = "play"; return; }
      activate();
    }

    // ── update ────────────────────────────────────────────────────────────
    function update(dt) {
      if (!S) reset();
      var i, j, k;
      S.shake = Math.max(0, S.shake - dt * 2.4);
      if (S.msgT > 0) S.msgT -= dt;

      // starfield always drifts, even on the title screen
      var scroll = S.phase === "play" ? (S.boss ? 40 : 175 + S.stage * 6) : 40;
      for (i = 0; i < S.stars.length; i++) {
        var st = S.stars[i];
        st.x -= (30 + st.z * 190) * dt * (S.phase === "play" ? 1 : 0.4);
        if (st.x < 0) { st.x += LW; st.y = Math.random() * playY(); }
      }

      // terrain scroll
      S.off += scroll * dt;
      while (S.off >= SEG) { S.off -= SEG; S.cols.shift(); S.cols.push(newCol()); S.dist += SEG / 100; }

      if (S.phase !== "play") { decay(dt); return; }

      // ── ship ──
      var sp = SPEEDS[S.pw.speed], sh = S.ship;
      var dx = sh.tx - sh.x, dy = sh.ty - sh.y, d = Math.hypot(dx, dy);
      if (d > 1) { var m = Math.min(d, sp * dt); sh.x += dx / d * m; sh.y += dy / d * m; }
      sh.x = clamp(sh.x, 16, LW - 16); sh.y = clamp(sh.y, 14, playY() - 14);
      if (sh.inv > 0) sh.inv -= dt;

      S.trail.unshift({ x: sh.x, y: sh.y });
      if (S.trail.length > 70) S.trail.pop();
      for (i = 0; i < S.opts.length; i++) {
        var t = S.trail[Math.min(S.trail.length - 1, S.opts[i].d)];
        S.opts[i].x = t.x; S.opts[i].y = t.y;
      }

      // auto-fire
      S.fireCd -= dt;
      if (S.fireCd <= 0) { fire(); S.fireCd = S.pw.laser ? 0.20 : 0.135; }

      // ── player shots ──
      for (i = S.bul.length - 1; i >= 0; i--) {
        var b = S.bul[i];
        b.x += b.vx * dt; b.y += b.vy * dt;
        if (b.x > LW + 20 || b.y < -20 || b.y > playY() + 20 || hitsTerrain(b.x, b.y, 1)) { S.bul.splice(i, 1); continue; }
        if (hitFoes(b.x, b.y, 5, 1)) S.bul.splice(i, 1);
      }
      for (i = S.lasers.length - 1; i >= 0; i--) {
        var L = S.lasers[i];
        L.life += dt;
        L.len = Math.min(L.maxlen, L.len + 1900 * dt);
        L.x += 1020 * dt;
        if (L.x - L.len > LW || L.life > 1.3) { S.lasers.splice(i, 1); continue; }
        L.cd = (L.cd || 0) - dt;
        if (L.cd <= 0) {
          for (j = 0; j < 3; j++) hitFoes(L.x - L.len * j * 0.42, L.y, 8, 2);
          L.cd = 0.05;
        }
      }
      for (i = S.miss.length - 1; i >= 0; i--) {
        var ms = S.miss[i];
        if (!ms.ground) {
          ms.vy += 640 * dt; ms.x += ms.vx * dt; ms.y += ms.vy * dt;
          var c = colAt(ms.x);
          if (ms.y >= playY() - c.b - 5) { ms.ground = true; ms.vx = 340; }
        } else {
          ms.x += ms.vx * dt;
          var c2 = colAt(ms.x);
          ms.y = playY() - c2.b - 5;
        }
        if (ms.x > LW + 10 || ms.y > playY() + 20) { S.miss.splice(i, 1); continue; }
        if (hitFoes(ms.x, ms.y, 9, 1)) { boom(ms.x, ms.y, 10, "#ffd23d", 150, false); S.miss.splice(i, 1); }
      }

      // ── spawning ──
      if (!S.boss && S.dist < S.bossAt) {
        S.spawnCd -= dt;
        if (S.spawnCd <= 0) {
          var r = Math.random();
          if (r < 0.55) spawnSquadron();
          else if (r < 0.8) spawnDucker();
          else spawnTurret(LW + 20, rnd(60, playY() - 120));
          S.spawnCd = Math.max(0.65, 2.3 - S.stage * 0.09 - Math.random() * 0.5);
        }
        // terrain decorations become real enemies as they scroll in
        for (i = 0; i < S.cols.length; i++) {
          var cc = S.cols[i];
          if (!cc.deco) continue;
          var cxp = i * SEG - S.off;
          if (cxp < LW + 30 && cxp > LW - 10) {
            if (cc.deco === 1) spawnMoai(cxp, playY() - cc.b - 26);
            else spawnTurret(cxp, playY() - cc.b - 14);
            cc.deco = 0;
          }
        }
      } else if (!S.boss && S.dist >= S.bossAt && S.clear <= 0) {
        spawnBoss();
      }

      // ── enemies ──
      for (i = S.foes.length - 1; i >= 0; i--) {
        var f = S.foes[i];
        if (!f) continue;
        f.t += dt; f.fire -= dt;
        if (f.type === "fan") {
          f.x -= f.spd * dt;
          if (f.pat === "sine") f.y = f.baseY + Math.sin(f.t * 2.6) * f.amp;
          else if (f.pat === "loop") { f.y = f.baseY + Math.sin(f.t * 3.4) * f.amp; f.x += Math.cos(f.t * 3.4) * 120 * dt; }
          else { var tg = S.ship.y - f.y; f.y += clamp(tg, -170, 170) * dt * 0.9; }
          if (f.fire <= 0 && f.x < LW - 40 && Math.random() < 0.30) { eshot(f.x, f.y, 160 + S.stage * 10); f.fire = rnd(1.9, 3.6); }
        } else if (f.type === "walker") {
          f.x -= (scroll + 30) * dt;
          var cw = colAt(f.x); f.y = playY() - cw.b - 16;
          if (f.fire <= 0) { eshot(f.x, f.y - 8, 155 + S.stage * 9); f.fire = rnd(1.6, 2.9); }
        } else if (f.type === "turret") {
          f.x -= scroll * dt;
          if (f.fire <= 0 && f.x < LW - 20) { eshot(f.x, f.y, 150 + S.stage * 9); f.fire = rnd(1.7, 3.1); }
        } else if (f.type === "moai") {
          f.x -= scroll * dt;
          if (f.fire <= 0 && f.x < LW - 10) {
            f.burst = 3; f.fire = rnd(2.4, 3.6);
          }
          if (f.burst > 0) {
            f.ringCd = (f.ringCd || 0) - dt;
            if (f.ringCd <= 0) { ering(f.x - 16, f.y - 8); f.burst--; f.ringCd = 0.28; }
          }
        }
        if (f.x < -60) { S.foes.splice(i, 1); continue; }
        // collide with the ship
        if (S.ship.inv <= 0 && Math.abs(f.x - S.ship.x) < f.r + 12 && Math.abs(f.y - S.ship.y) < f.r + 9) {
          if (S.pw.shield > 0) { S.pw.shield--; killFoe(i, false); }
          else { die(); if (S.phase !== "play") break; }
        }
      }

      // ── boss ──
      if (S.boss) updateBoss(dt);

      // ── enemy fire ──
      for (i = S.ebul.length - 1; i >= 0; i--) {
        var e = S.ebul[i];
        if (!e) continue;                    // die() empties this list mid-loop
        e.x += e.vx * dt; e.y += e.vy * dt;
        if (e.ring) e.r = Math.min(9, (e.r || 3) + 8 * dt);
        if (e.x < -30 || e.x > LW + 30 || e.y < -30 || e.y > playY() + 30) { S.ebul.splice(i, 1); continue; }
        if (S.ship.inv <= 0 && Math.abs(e.x - S.ship.x) < 11 && Math.abs(e.y - S.ship.y) < 9) {
          S.ebul.splice(i, 1);
          if (S.pw.shield > 0) { S.pw.shield--; boom(S.ship.x + 18, S.ship.y, 8, "#b98cff", 120, false); }
          else { die(); break; }
        }
      }

      // ── capsules ──
      for (i = S.caps.length - 1; i >= 0; i--) {
        var cp = S.caps[i];
        cp.t += dt; cp.x += cp.vx * dt;
        if (cp.x < -30) { S.caps.splice(i, 1); continue; }
        if (Math.abs(cp.x - S.ship.x) < 22 && Math.abs(cp.y - S.ship.y) < 20) {
          S.caps.splice(i, 1);
          S.meter = S.meter >= 6 ? 1 : S.meter + 1;
          award(50);
        }
      }

      // ── ship vs terrain ──
      if (S.ship.inv <= 0 && hitsTerrain(S.ship.x, S.ship.y, 9)) die();

      decay(dt);

      if (S.clear > 0) {
        S.clear -= dt;
        if (S.clear <= 0) newStage();
      }
    }

    function decay(dt) {
      var i;
      for (i = S.parts.length - 1; i >= 0; i--) {
        var p = S.parts[i];
        p.t += dt; p.x += p.vx * dt; p.y += p.vy * dt; p.vx *= 0.965; p.vy *= 0.965;
        if (p.t >= p.dur) S.parts.splice(i, 1);
      }
      for (i = S.rings.length - 1; i >= 0; i--) {
        S.rings[i].t += dt;
        if (S.rings[i].t >= S.rings[i].dur) S.rings.splice(i, 1);
      }
      if (S.warn > 0) S.warn -= dt;
    }

    function eshot(x, y, sp) {
      var dx = S.ship.x - x, dy = S.ship.y - y, d = Math.hypot(dx, dy) || 1;
      S.ebul.push({ x: x, y: y, vx: dx / d * sp, vy: dy / d * sp });
    }
    function ering(x, y) {
      var dx = S.ship.x - x, dy = S.ship.y - y, d = Math.hypot(dx, dy) || 1;
      S.ebul.push({ x: x, y: y, vx: dx / d * 190, vy: dy / d * 190, ring: true, r: 3 });
    }

    function killFoe(i, byShot) {
      var f = S.foes[i];
      if (!f) return;
      boom(f.x, f.y, f.type === "moai" ? 26 : 14, f.red ? "#ff5c5c" : "#ffd23d", f.type === "moai" ? 260 : 190, f.type === "moai");
      award(f.type === "moai" ? 500 : f.type === "turret" ? 200 : f.type === "walker" ? 150 : 100);
      if (f.sq) {
        S.sqcount[f.sq]--;
        if (S.sqcount[f.sq] <= 0) {
          if (S.sqcarrier[f.sq]) { spawnCapsule(f.x, f.y); award(300); }
          delete S.sqcount[f.sq]; delete S.sqcarrier[f.sq];
        }
      }
      if (f.type === "moai" || f.type === "turret") { if (Math.random() < 0.3) spawnCapsule(f.x, f.y); }
      S.foes.splice(i, 1);
    }

    function hitFoes(x, y, r, dmg) {
      var i;
      for (i = S.foes.length - 1; i >= 0; i--) {
        var f = S.foes[i];
        if (Math.abs(f.x - x) < f.r + r && Math.abs(f.y - y) < f.r + r) {
          f.hp -= dmg;
          if (f.hp <= 0) killFoe(i, true);
          else { boom(x, y, 3, "#ffffff", 90, false); S.shake = Math.min(1, S.shake + 0.02); }
          return true;
        }
      }
      var B = S.boss;
      if (B && B.phase !== "enter" && B.phase !== "dead") {
        var bx = B.x, by = B.y;
        if (x > bx - B.w / 2 && x < bx + B.w / 2 && y > by - B.h / 2 && y < by + B.h / 2) {
          var segH = B.h / B.segs.length, si = clamp(Math.floor((y - (by - B.h / 2)) / segH), 0, B.segs.length - 1);
          // the front shield strip: a live segment eats the shot, a dead one lets it through
          if (x < bx - B.w / 2 + 34) {
            if (!B.segs[si].alive) return false;
            B.segs[si].hp -= dmg;
            boom(x, y, 4, "#39d6ff", 110, false);
            if (B.segs[si].hp <= 0) { B.segs[si].alive = false; boom(bx - B.w / 2 + 16, by - B.h / 2 + segH * (si + 0.5), 16, "#39d6ff", 220, false); }
            return true;
          }
          // the core, once the shutter is open
          if (Math.abs(x - bx) < 52 && Math.abs(y - by) < 44) {
            if (B.coreOpen <= 0.3) { boom(x, y, 2, "#7fe3b8", 60, false); return true; }
            B.hp -= dmg; B.flash = 0.12;
            boom(x, y, 5, "#ff5c5c", 130, false);
            award(20);
            if (B.hp <= 0) bossDie();
            return true;
          }
          return false;                       // fly on through the hull towards the core
        }
      }
      return false;
    }

    function bossDie() {
      var B = S.boss;
      B.phase = "dead"; B.t = 0;
      award(5000 + S.stage * 1000);
      persist();
      S.clear = 3.4;
      flash("STAGE " + S.stage + " CLEAR");
    }

    function updateBoss(dt) {
      var B = S.boss;
      B.t += dt;
      if (B.flash > 0) B.flash -= dt;
      if (B.phase === "enter") {
        B.x += B.vx * dt;
        if (B.x <= LW - 150) { B.x = LW - 150; B.phase = "fight"; }
      } else if (B.phase === "fight") {
        B.y += Math.sin(B.t * 0.9) * 44 * dt * 2;
        B.y = clamp(B.y, B.h / 2 + 20, playY() - B.h / 2 - 20);
        B.coreOpen = 0.55 + 0.45 * Math.sin(B.t * 0.95);
        B.fire -= dt;
        if (B.fire <= 0) {
          var n = 3 + (S.stage > 2 ? 2 : 0), i;
          for (i = 0; i < n; i++) {
            var a = Math.atan2(S.ship.y - B.y, S.ship.x - B.x) + (i - (n - 1) / 2) * 0.20;
            S.ebul.push({ x: B.x - B.w / 2, y: B.y, vx: Math.cos(a) * (210 + S.stage * 12), vy: Math.sin(a) * (210 + S.stage * 12), big: true });
          }
          B.fire = Math.max(0.7, 1.7 - S.stage * 0.12);
        }
        if (S.ship.inv <= 0 && Math.abs(S.ship.x - B.x) < B.w / 2 + 8 && Math.abs(S.ship.y - B.y) < B.h / 2 + 6) die();
      } else if (B.phase === "dead") {
        if (B.t < 2.4 && Math.random() < 0.5)
          boom(B.x + rnd(-B.w / 2, B.w / 2), B.y + rnd(-B.h / 2, B.h / 2), 12, Math.random() < 0.5 ? "#ffd23d" : "#ff5c5c", 200, Math.random() < 0.2);
        B.x += 26 * dt;
        if (B.t > 2.6) S.boss = null;
      }
    }

    // ── rendering ─────────────────────────────────────────────────────────
    function render() {
      if (!S) reset();
      var i, PY = playY();
      ctx.save();
      if (S.shake > 0.01) ctx.translate(rnd(-1, 1) * S.shake * 9, rnd(-1, 1) * S.shake * 9);

      drawSpace(PY);
      drawTerrain(PY);
      drawCapsules();
      drawFoes();
      if (S.boss) drawBoss();
      drawShots();
      if (S.phase === "play" || S.phase === "ready") drawShip();
      drawFX();

      ctx.restore();
      drawHud(PY);
      drawOverlays(PY);
    }

    function drawSpace(PY) {
      var g = ctx.createLinearGradient(0, 0, 0, PY);
      g.addColorStop(0, "#060a16"); g.addColorStop(0.55, "#0a0f1e"); g.addColorStop(1, "#0b0a14");
      ctx.fillStyle = g; ctx.fillRect(0, 0, LW, PY);
      // nebula bands
      ctx.save();
      ctx.globalAlpha = 0.16;
      var nb = ctx.createRadialGradient(LW * 0.7, PY * 0.3, 10, LW * 0.7, PY * 0.3, PY * 0.75);
      nb.addColorStop(0, "#3a2a6e"); nb.addColorStop(1, "rgba(0,0,0,0)");
      ctx.fillStyle = nb; ctx.fillRect(0, 0, LW, PY);
      var nb2 = ctx.createRadialGradient(LW * 0.2, PY * 0.75, 10, LW * 0.2, PY * 0.75, PY * 0.6);
      nb2.addColorStop(0, "#0d5a63"); nb2.addColorStop(1, "rgba(0,0,0,0)");
      ctx.fillStyle = nb2; ctx.fillRect(0, 0, LW, PY);
      ctx.restore();
      for (var i = 0; i < S.stars.length; i++) {
        var s = S.stars[i];
        ctx.fillStyle = s.z > 0.75 ? "rgba(210,240,255,0.95)" : s.z > 0.45 ? "rgba(150,190,230,0.7)" : "rgba(90,120,160,0.5)";
        ctx.fillRect(s.x, s.y, s.z > 0.75 ? 2 : 1.4, s.z > 0.75 ? 2 : 1.4);
      }
    }

    function drawTerrain(PY) {
      var i, x, c;
      // ceiling
      ctx.beginPath(); ctx.moveTo(-SEG, 0);
      for (i = 0; i < S.cols.length; i++) { x = i * SEG - S.off; ctx.lineTo(x, S.cols[i].t); }
      ctx.lineTo(LW + SEG, 0); ctx.closePath();
      paintRock(true, PY);
      // floor
      ctx.beginPath(); ctx.moveTo(-SEG, PY);
      for (i = 0; i < S.cols.length; i++) { x = i * SEG - S.off; ctx.lineTo(x, PY - S.cols[i].b); }
      ctx.lineTo(LW + SEG, PY); ctx.closePath();
      paintRock(false, PY);
    }

    function paintRock(top, PY) {
      var g = ctx.createLinearGradient(0, top ? 0 : PY, 0, top ? 180 : PY - 180);
      g.addColorStop(0, "#241a30"); g.addColorStop(1, "#0e1420");
      ctx.save();
      ctx.fillStyle = g; ctx.fill();
      ctx.clip();
      ctx.strokeStyle = "rgba(120,90,190,0.10)"; ctx.lineWidth = 1;
      for (var k = -PY; k < LW; k += 16) { ctx.beginPath(); ctx.moveTo(k, 0); ctx.lineTo(k + PY, PY); ctx.stroke(); }
      ctx.restore();
      ctx.save();
      ctx.strokeStyle = "#39d6ff"; ctx.lineWidth = 2;
      ctx.shadowColor = "#39d6ff"; ctx.shadowBlur = 12;
      ctx.stroke();
      ctx.restore();
    }

    function drawShip() {
      var sh = S.ship, PY = playY();
      if (sh.inv > 0 && ((now / 60) | 0) % 2 === 0) return;
      ctx.save();
      ctx.translate(sh.x, sh.y);
      // engine flame
      var fl = 12 + Math.sin(now / 40) * 5 + S.pw.speed * 2;
      var fg = ctx.createLinearGradient(-14, 0, -14 - fl, 0);
      fg.addColorStop(0, "rgba(255,235,140,0.95)"); fg.addColorStop(0.5, "rgba(255,140,40,0.7)"); fg.addColorStop(1, "rgba(255,60,0,0)");
      ctx.fillStyle = fg;
      ctx.beginPath(); ctx.moveTo(-13, -5); ctx.lineTo(-13 - fl, 0); ctx.lineTo(-13, 5); ctx.closePath(); ctx.fill();
      // hull
      ctx.shadowColor = "#39d6ff"; ctx.shadowBlur = 10;
      ctx.fillStyle = "#dfe9f2";
      ctx.beginPath();
      ctx.moveTo(28, 0); ctx.lineTo(4, -6); ctx.lineTo(-6, -7); ctx.lineTo(-13, -12);
      ctx.lineTo(-16, -4); ctx.lineTo(-16, 4); ctx.lineTo(-13, 12); ctx.lineTo(-6, 7);
      ctx.lineTo(4, 6); ctx.closePath(); ctx.fill();
      ctx.shadowBlur = 0;
      ctx.fillStyle = "#5b8fc4";
      ctx.beginPath(); ctx.moveTo(20, 0); ctx.lineTo(2, -4); ctx.lineTo(-8, -4); ctx.lineTo(-8, 0); ctx.closePath(); ctx.fill();
      ctx.fillStyle = "#39d6ff";
      ctx.beginPath(); ctx.arc(6, 0, 3.2, 0, 6.2832); ctx.fill();
      ctx.restore();
      // options
      for (var i = 0; i < S.opts.length; i++) {
        var o = S.opts[i];
        ctx.save();
        ctx.shadowColor = "#ff7a3d"; ctx.shadowBlur = 14;
        var og = ctx.createRadialGradient(o.x, o.y, 1, o.x, o.y, 9);
        og.addColorStop(0, "#fff3c0"); og.addColorStop(0.45, "#ffb03d"); og.addColorStop(1, "rgba(255,90,20,0.15)");
        ctx.fillStyle = og;
        ctx.beginPath(); ctx.arc(o.x, o.y, 9, 0, 6.2832); ctx.fill();
        ctx.restore();
      }
      // force field
      if (S.pw.shield > 0) {
        ctx.save();
        ctx.strokeStyle = "rgba(185,140,255," + (0.4 + 0.2 * Math.sin(now / 120)) + ")";
        ctx.lineWidth = 3; ctx.shadowColor = "#b98cff"; ctx.shadowBlur = 14;
        ctx.beginPath(); ctx.arc(sh.x + 4, sh.y, 26, -1.15, 1.15); ctx.stroke();
        ctx.lineWidth = 1.5; ctx.globalAlpha = 0.5;
        ctx.beginPath(); ctx.arc(sh.x + 4, sh.y, 21, -1.25, 1.25); ctx.stroke();
        ctx.restore();
      }
    }

    function drawShots() {
      var i;
      ctx.save();
      ctx.fillStyle = "#eaffb0";
      for (i = 0; i < S.bul.length; i++) {
        var b = S.bul[i];
        ctx.fillRect(b.x - 7, b.y - 1.6, 14, 3.2);
      }
      ctx.restore();
      for (i = 0; i < S.lasers.length; i++) {
        var L = S.lasers[i];
        ctx.save();
        ctx.shadowColor = "#ff5cc8"; ctx.shadowBlur = 14;
        var lg = ctx.createLinearGradient(L.x - L.len, 0, L.x, 0);
        lg.addColorStop(0, "rgba(255,92,200,0)"); lg.addColorStop(0.4, "rgba(255,92,200,0.85)"); lg.addColorStop(1, "#ffffff");
        ctx.fillStyle = lg;
        ctx.fillRect(L.x - L.len, L.y - 3, L.len, 6);
        ctx.restore();
      }
      ctx.fillStyle = "#ffd23d";
      for (i = 0; i < S.miss.length; i++) {
        var m = S.miss[i];
        ctx.save(); ctx.shadowColor = "#ff7a3d"; ctx.shadowBlur = 8;
        ctx.fillRect(m.x - 5, m.y - 3, 10, 6);
        ctx.restore();
      }
      // enemy fire
      for (i = 0; i < S.ebul.length; i++) {
        var e = S.ebul[i];
        ctx.save();
        if (e.ring) {
          ctx.strokeStyle = "#ffd23d"; ctx.lineWidth = 2.4;
          ctx.shadowColor = "#ffd23d"; ctx.shadowBlur = 10;
          ctx.beginPath(); ctx.arc(e.x, e.y, e.r || 4, 0, 6.2832); ctx.stroke();
        } else {
          ctx.shadowColor = "#ff5c5c"; ctx.shadowBlur = 8;
          ctx.fillStyle = e.big ? "#ff9a5c" : "#ff5c5c";
          ctx.beginPath(); ctx.arc(e.x, e.y, e.big ? 6 : 4, 0, 6.2832); ctx.fill();
        }
        ctx.restore();
      }
    }

    function drawCapsules() {
      for (var i = 0; i < S.caps.length; i++) {
        var c = S.caps[i], pulse = 0.6 + 0.4 * Math.sin(c.t * 8);
        ctx.save();
        ctx.shadowColor = "#ff5c5c"; ctx.shadowBlur = 16 * pulse;
        ctx.fillStyle = "#ff5c5c";
        rr(c.x - 13, c.y - 9, 26, 18, 5); ctx.fill();
        ctx.fillStyle = "#2a0808"; ctx.font = "bold 13px " + MONO;
        ctx.textAlign = "center"; ctx.fillText("P", c.x, c.y + 5);
        ctx.restore();
      }
    }

    function drawFoes() {
      for (var i = 0; i < S.foes.length; i++) {
        var f = S.foes[i];
        ctx.save();
        ctx.translate(f.x, f.y);
        if (f.type === "fan") {
          var col = f.red ? "#ff5c5c" : "#39d6ff";
          ctx.shadowColor = col; ctx.shadowBlur = 10;
          ctx.fillStyle = col;
          ctx.beginPath();
          ctx.moveTo(-13, 0); ctx.lineTo(4, -10); ctx.lineTo(13, 0); ctx.lineTo(4, 10);
          ctx.closePath(); ctx.fill();
          ctx.shadowBlur = 0;
          ctx.fillStyle = "rgba(255,255,255,0.85)";
          ctx.beginPath(); ctx.arc(0, 0, 3.4, 0, 6.2832); ctx.fill();
        } else if (f.type === "walker") {
          ctx.shadowColor = "#b98cff"; ctx.shadowBlur = 10;
          ctx.fillStyle = "#8f7ad6";
          rr(-14, -12, 28, 18, 5); ctx.fill();
          ctx.shadowBlur = 0;
          ctx.fillStyle = "#3a2f5c";
          ctx.fillRect(-11, 6, 6, 8); ctx.fillRect(5, 6, 6, 8);
          ctx.fillStyle = "#ffd23d";
          ctx.beginPath(); ctx.arc(0, -4, 3.6, 0, 6.2832); ctx.fill();
        } else if (f.type === "turret") {
          ctx.shadowColor = "#33ff99"; ctx.shadowBlur = 10;
          ctx.fillStyle = "#2f7d5c";
          ctx.beginPath(); ctx.arc(0, 0, 15, Math.PI, 0); ctx.closePath(); ctx.fill();
          ctx.fillStyle = "#33ff99";
          ctx.fillRect(-16, -2, 32, 5);
          ctx.shadowBlur = 0;
          ctx.fillStyle = "#0b1f16";
          ctx.beginPath(); ctx.arc(0, -2, 5, 0, 6.2832); ctx.fill();
        } else if (f.type === "moai") {
          ctx.shadowColor = "#c9b48a"; ctx.shadowBlur = 12;
          ctx.fillStyle = "#8a7d62";
          ctx.beginPath();
          ctx.moveTo(-20, 26); ctx.lineTo(-22, -14); ctx.lineTo(-12, -26);
          ctx.lineTo(12, -26); ctx.lineTo(22, -12); ctx.lineTo(20, 26);
          ctx.closePath(); ctx.fill();
          ctx.shadowBlur = 0;
          ctx.fillStyle = "#5d5340";
          ctx.fillRect(-16, -14, 10, 6); ctx.fillRect(4, -14, 10, 6);
          ctx.fillStyle = f.burst > 0 ? "#ffd23d" : "#3a3225";
          rr(-13, 4, 26, 9, 3); ctx.fill();
          ctx.fillStyle = "#6f6349";
          ctx.fillRect(-22, -4, 6, 12); ctx.fillRect(16, -4, 6, 12);
        }
        ctx.restore();
      }
    }

    function drawBoss() {
      var B = S.boss, i;
      ctx.save();
      ctx.translate(B.x, B.y);
      var x0 = -B.w / 2, y0 = -B.h / 2;
      // hull
      ctx.shadowColor = "#39d6ff"; ctx.shadowBlur = 16;
      var hg = ctx.createLinearGradient(x0, y0, x0, y0 + B.h);
      hg.addColorStop(0, "#4a5f7a"); hg.addColorStop(0.5, "#2b3a4d"); hg.addColorStop(1, "#4a5f7a");
      ctx.fillStyle = hg;
      ctx.beginPath();
      ctx.moveTo(x0 + 30, y0); ctx.lineTo(x0 + B.w, y0 + 16);
      ctx.lineTo(x0 + B.w, y0 + B.h - 16); ctx.lineTo(x0 + 30, y0 + B.h);
      ctx.lineTo(x0, y0 + B.h - 26); ctx.lineTo(x0, y0 + 26);
      ctx.closePath(); ctx.fill();
      ctx.shadowBlur = 0;
      // panel lines
      ctx.strokeStyle = "rgba(160,200,240,0.25)"; ctx.lineWidth = 1;
      for (i = 1; i < 5; i++) { ctx.beginPath(); ctx.moveTo(x0 + 34, y0 + i * B.h / 5); ctx.lineTo(x0 + B.w - 8, y0 + i * B.h / 5); ctx.stroke(); }
      // front shield segments
      var segH = B.h / B.segs.length;
      for (i = 0; i < B.segs.length; i++) {
        if (!B.segs[i].alive) continue;
        var sy = y0 + i * segH;
        ctx.save();
        ctx.shadowColor = "#39d6ff"; ctx.shadowBlur = 10;
        ctx.fillStyle = B.segs[i].hp > 2 ? "#39d6ff" : B.segs[i].hp > 1 ? "#2a9ec2" : "#1d6b85";
        rr(x0 + 2, sy + 2, 28, segH - 4, 4); ctx.fill();
        ctx.restore();
      }
      // core
      var open = B.coreOpen, rr2 = 18 + open * 16;
      ctx.save();
      ctx.shadowColor = open > 0.3 ? "#ff5c5c" : "#553b3b";
      ctx.shadowBlur = 10 + open * 22;
      var cg = ctx.createRadialGradient(0, 0, 2, 0, 0, rr2);
      if (open > 0.3) { cg.addColorStop(0, "#ffffff"); cg.addColorStop(0.4, "#ff5c5c"); cg.addColorStop(1, "rgba(120,10,10,0.4)"); }
      else { cg.addColorStop(0, "#8c6a6a"); cg.addColorStop(1, "rgba(40,20,20,0.5)"); }
      ctx.fillStyle = cg;
      ctx.beginPath(); ctx.arc(0, 0, rr2, 0, 6.2832); ctx.fill();
      ctx.strokeStyle = "rgba(200,230,255,0.5)"; ctx.lineWidth = 3;
      ctx.beginPath(); ctx.arc(0, 0, 34, 0, 6.2832); ctx.stroke();
      ctx.restore();
      if (B.flash > 0) { ctx.fillStyle = "rgba(255,255,255,0.35)"; ctx.beginPath(); ctx.arc(0, 0, 40, 0, 6.2832); ctx.fill(); }
      ctx.restore();

      // hp bar
      if (B.phase === "fight") {
        var bw = LW * 0.42, bx = (LW - bw) / 2;
        ctx.fillStyle = "rgba(0,0,0,0.5)"; ctx.fillRect(bx, 14, bw, 10);
        ctx.fillStyle = "#ff5c5c";
        ctx.fillRect(bx, 14, bw * Math.max(0, B.hp / B.maxhp), 10);
        ctx.strokeStyle = "rgba(255,140,140,0.7)"; ctx.lineWidth = 1; ctx.strokeRect(bx, 14, bw, 10);
        ctx.fillStyle = "rgba(255,140,140,0.85)"; ctx.font = "bold 11px " + MONO; ctx.textAlign = "center";
        ctx.fillText("BIG CORE", LW / 2, 38);
      }
    }

    function drawFX() {
      var i;
      for (i = 0; i < S.parts.length; i++) {
        var p = S.parts[i], a = 1 - p.t / p.dur;
        ctx.globalAlpha = a;
        ctx.fillStyle = p.col;
        ctx.fillRect(p.x - p.r, p.y - p.r, p.r * 2, p.r * 2);
      }
      ctx.globalAlpha = 1;
      for (i = 0; i < S.rings.length; i++) {
        var R = S.rings[i], k = R.t / R.dur;
        ctx.save();
        ctx.globalAlpha = 1 - k;
        ctx.strokeStyle = R.col; ctx.lineWidth = 3 * (1 - k) + 1;
        ctx.shadowColor = R.col; ctx.shadowBlur = 14;
        ctx.beginPath(); ctx.arc(R.x, R.y, R.r0 + (R.r1 - R.r0) * k, 0, 6.2832); ctx.stroke();
        ctx.restore();
      }
    }

    function drawHud(PY) {
      // band
      ctx.fillStyle = "rgba(4,8,14,0.92)";
      ctx.fillRect(0, PY, LW, HUD);
      ctx.strokeStyle = "rgba(57,214,255,0.35)"; ctx.lineWidth = 1;
      ctx.beginPath(); ctx.moveTo(0, PY + 0.5); ctx.lineTo(LW, PY + 0.5); ctx.stroke();

      ctx.textAlign = "left"; ctx.font = "bold 17px " + MONO;
      ctx.fillStyle = "#eaffb0"; ctx.fillText(String(S.score).padStart(7, "0"), 12, PY + 24);
      ctx.font = "11px " + MONO; ctx.fillStyle = "rgba(234,255,176,0.5)";
      ctx.fillText("HI " + String(S.hi).padStart(7, "0"), 12, PY + 42);

      // ships remaining
      ctx.fillStyle = "#39d6ff";
      for (var i = 0; i < Math.min(5, Math.max(0, S.lives - 1)); i++) {
        var x = 128 + i * 18, y = PY + 20;
        ctx.beginPath(); ctx.moveTo(x + 8, y); ctx.lineTo(x - 5, y - 4); ctx.lineTo(x - 5, y + 4); ctx.closePath(); ctx.fill();
      }
      ctx.font = "11px " + MONO; ctx.fillStyle = "rgba(57,214,255,0.55)";
      ctx.fillText("STAGE " + S.stage, 128, PY + 42);

      // power meter
      var gap2 = 6, avail = LW - 236, mw = clamp((avail - 5 * gap2) / 6, 48, 100);
      var tot = 6 * mw + 5 * gap2, x0 = LW - tot - 14;
      for (var k = 0; k < 6; k++) {
        var bx = x0 + k * (mw + gap2), on = (S.meter === k + 1);
        var owned = (k === 0 && S.pw.speed > 0) || (k === 1 && S.pw.missile) || (k === 2 && S.pw.dbl) ||
                    (k === 3 && S.pw.laser) || (k === 4 && S.opts.length > 0) || (k === 5 && S.pw.shield > 0);
        ctx.save();
        if (on) {
          ctx.shadowColor = MCOL[k]; ctx.shadowBlur = 16;
          ctx.fillStyle = MCOL[k];
          rr(bx, PY + 12, mw, 28, 5); ctx.fill();
        } else {
          ctx.fillStyle = owned ? "rgba(255,255,255,0.10)" : "rgba(255,255,255,0.03)";
          rr(bx, PY + 12, mw, 28, 5); ctx.fill();
          ctx.strokeStyle = owned ? MCOL[k] : "rgba(255,255,255,0.16)";
          ctx.globalAlpha = owned ? 0.9 : 1; ctx.lineWidth = 1.2;
          rr(bx, PY + 12, mw, 28, 5); ctx.stroke();
        }
        ctx.restore();
        ctx.textAlign = "center"; ctx.font = "bold 11px " + MONO;
        ctx.fillStyle = on ? "#04080e" : owned ? MCOL[k] : "rgba(255,255,255,0.4)";
        var label = METER[k];
        if (k === 0 && S.pw.speed > 0) label = "SPEED " + S.pw.speed;
        if (k === 4 && S.opts.length) label = "OPTION " + S.opts.length;
        if (k === 5 && S.pw.shield > 0) label = "FORCE " + S.pw.shield;
        ctx.fillText(label, bx + mw / 2, PY + 30);
      }
      ctx.textAlign = "left"; ctx.font = "10px " + MONO;
      ctx.fillStyle = "rgba(255,255,255,0.35)";
      ctx.fillText("collect P \u00b7 click to spend", x0, PY + 50);
    }

    function drawOverlays(PY) {
      ctx.textAlign = "center";
      if (S.msgT > 0 && S.msg) {
        ctx.save();
        ctx.globalAlpha = Math.min(1, S.msgT * 2);
        glowText(S.msg, LW / 2, PY * 0.30, "#33ff99", "bold 30px " + MONO);
        ctx.restore();
      }
      if (S.warn > 0) {
        var blink = ((now / 140) | 0) % 2 === 0;
        ctx.save();
        ctx.globalAlpha = 0.9;
        ctx.fillStyle = blink ? "rgba(120,0,0,0.55)" : "rgba(60,0,0,0.35)";
        ctx.fillRect(0, PY * 0.40, LW, 62);
        ctx.strokeStyle = "#ff3b30"; ctx.lineWidth = 2;
        ctx.beginPath(); ctx.moveTo(0, PY * 0.40); ctx.lineTo(LW, PY * 0.40);
        ctx.moveTo(0, PY * 0.40 + 62); ctx.lineTo(LW, PY * 0.40 + 62); ctx.stroke();
        glowText("!!  W A R N I N G  !!", LW / 2, PY * 0.40 + 40, blink ? "#ffffff" : "#ff5c5c", "bold 34px " + MONO);
        ctx.restore();
      }
      if (S.phase === "ready") {
        ctx.save();
        ctx.fillStyle = "rgba(4,6,14,0.6)"; ctx.fillRect(0, 0, LW, PY);
        glowText("G R A D I U S", LW / 2, PY * 0.36, "#39d6ff", "bold 56px " + MONO);
        ctx.fillStyle = "rgba(234,255,176,0.85)"; ctx.font = "15px " + MONO;
        ctx.fillText("move to fly \u00b7 guns are automatic \u00b7 grab a red P capsule", LW / 2, PY * 0.36 + 42);
        ctx.fillText("then CLICK to spend the power meter at the bottom", LW / 2, PY * 0.36 + 66);
        ctx.fillStyle = "#33ff99"; ctx.font = "bold 20px " + MONO;
        ctx.fillText("CLICK TO LAUNCH", LW / 2, PY * 0.36 + 116);
        ctx.restore();
      }
      if (S.phase === "over") {
        ctx.save();
        ctx.fillStyle = "rgba(4,6,14,0.72)"; ctx.fillRect(0, 0, LW, PY);
        glowText("GAME OVER", LW / 2, PY * 0.44, "#ff3b30", "bold 52px " + MONO);
        ctx.fillStyle = "rgba(234,255,176,0.9)"; ctx.font = "16px " + MONO;
        ctx.fillText("SCORE " + S.score + "    BEST " + S.hi, LW / 2, PY * 0.44 + 40);
        ctx.fillStyle = "rgba(51,255,153,0.8)"; ctx.font = "14px " + MONO;
        ctx.fillText("click to fly again", LW / 2, PY * 0.44 + 70);
        ctx.restore();
      }
      // scanlines
      ctx.save();
      ctx.globalAlpha = 0.06; ctx.fillStyle = "#000";
      for (var y = 0; y < PY; y += 3) ctx.fillRect(0, y, LW, 1);
      ctx.restore();
    }

    function resize(cw, ch) {
      var nl = Math.max(620, Math.min(1900, Math.round(LH * cw / ch)));
      if (nl === LW) return;
      LW = nl; api.LW = LW; api.LH = LH;
      if (S) {
        var want = Math.ceil(LW / SEG) + 4;
        while (S.cols.length < want) S.cols.push(newCol());
        while (S.cols.length > want) S.cols.pop();
        mkStars();
      }
    }

    api.reset = reset; api.move = move; api.click = click; api.update = update;
    api.render = render; api.resize = resize; api._mousedownFires = true;
    api._dbg = function () { return S; };
    return api;
  })();

  var GAMES = { pong: Pong, "break": Break, swarm: Swarm, missile: Missile, cavern: Cavern,
                bubbles: Bubbles, chess: Chess, checkers: Checkers, gradius: Gradius };

  function injectStyles() {
    if (document.getElementById("fa-games-style")) return;
    var s = document.createElement("style");
    s.id = "fa-games-style";
    s.textContent = [
      "#fa-games-view{position:absolute;top:6px;left:42px;right:6px;bottom:6px;width:auto;height:auto;box-sizing:border-box;}",
      "#fa-games-root{position:relative;width:100%;height:100%;box-sizing:border-box;",
      "  background:#080c08;border:1px solid #00cc55;border-radius:10px;overflow:hidden;",
      "  box-shadow:inset 0 0 16px rgba(0,255,102,0.12);}",
      "#fa-games-menu{position:absolute;top:0;left:0;right:0;bottom:0;display:flex;flex-direction:column;align-items:center;justify-content:center;padding:14px;box-sizing:border-box;overflow:auto;}",
      ".fa-games-title{color:#33ff99;font:bold 20px " + MONO + ";letter-spacing:3px;text-align:center;text-shadow:0 0 12px rgba(51,255,153,0.6);margin-bottom:14px;}",
      ".fa-games-grid{display:grid;grid-template-columns:repeat(auto-fit,minmax(132px,1fr));gap:11px 12px;width:100%;max-width:560px;}",
      ".fa-games-btn{width:100%;box-sizing:border-box;padding:12px 10px;background:rgba(255,255,255,0.03);color:var(--acc,#33ff99);",
      "  border:1px solid var(--acc,#33ff99);border-radius:9px;font:bold 15px " + MONO + ";letter-spacing:2px;cursor:pointer;opacity:.86;transition:all .12s;}",
      ".fa-games-btn:hover{opacity:1;background:rgba(255,255,255,0.07);box-shadow:0 0 16px var(--acc,#33ff99);transform:translateY(-1px);}",
      ".fa-games-hint{color:rgba(51,255,153,0.45);font:12px " + MONO + ";margin-top:14px;text-align:center;}",
      "#fa-games-stage{position:absolute;top:0;left:0;right:0;bottom:0;}",
      "#fa-games-canvas{display:block;width:100%;height:100%;cursor:none;}"
    ].join("\n");
    document.head.appendChild(s);
  }
})();
JSEOF

ensure_kiosk_tabs

VER="$(date +%s)"
sed -i '/games-addon\.js/d' "$KIOSK_HTML"
sed -i "s#</body>#  <script src=\"addons/games-addon.js?v=${VER}\"></script>\n</body>#" "$KIOSK_HTML"

echo ""
echo "🎮 Games launcher installed — nine games:"
echo "   Pong · Breakout · Swarm · Missile Command · Cavern · Bubbles"
echo "   Chess · Checkers · Gradius   (new)"
echo ""
echo "   Addon JS : $ADDON_JS"
echo "   Wrapper  : $KIOSK_HTML  (cache-busted: ?v=${VER})"
if [ -n "$REMOVED" ]; then echo "   Removed old addons:$REMOVED"; fi
echo ""
echo "   Refresh the kiosk page to pick it up — no reboot needed."
echo "   Click the Games tab again to return to the menu."
echo ""
echo "   Breakout & Swarm keep a HIGH SCORE that survives a Pi restart"
echo "   (stored in the browser profile)."
echo ""
echo "   Swarm: mouse moves, click to fire. Diving formations, a yellow"
echo "   captor's beam can steal a ship (shoot it back for a twin ship),"
echo "   bonus waves every 3rd level, and a scaling boss every 5th."
echo ""
echo "   Chess:    five strengths, tap a piece then tap a square. The engine"
echo "             thinks across frames, so the panel stays responsive."
echo "   Checkers: English draughts, jumps compulsory, four strengths."
echo "   Gradius:  move to fly, guns are automatic. Clear a whole red"
echo "             squadron for a P capsule, then CLICK to spend the power"
echo "             meter on Speed/Missile/Double/Laser/Option/Force Field."
echo ""
