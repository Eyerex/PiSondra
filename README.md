# PiSondra

**A touchscreen kiosk for Lyrion Music Server (LMS) on Raspberry Pi** — a
Squeezelite player with Material Skin, clock, calendar and a 5-day weather
panel, plus addons (Now Playing, Tape Deck, spectrum and VU meters, TfL buses,
football scores, games, Bluetooth speakers, a screensaver) that you install
and remove right from the screen.

Runs on **Raspberry Pi OS** (not piCorePlayer — the installers use `apt`).

## Screenshots

| | |
|---|---|
| ![Weather tab](screenshots/weather.png) | ![Spectrum visualiser](screenshots/vis.png) |
| **Weather** — clock, weather tile, calendar and 5-day forecast | **Vis** — spectrum analyser and meters that move with the music |
| ![TfL bus arrivals](screenshots/buses.png) | ![Football scores](screenshots/football.png) |
| **Buses** — live TfL arrivals for up to three routes | **Score** — your team plus the other English leagues |
| ![Addons page](screenshots/addons.png) | ![Material Skin fullscreen](screenshots/fullscreen.png) |
| **Addons** — install, reinstall or remove from the screen | **Fullscreen** — Material Skin filling the whole screen |

## 1. Install PiSondra

Over SSH on the Pi, run this one line. It downloads PiSondra into a
`pisondra` folder in your home folder and starts the installer:

```
cd ~ && rm -rf pisondra PiSondra-main && curl -sSL https://github.com/Eyerex/PiSondra/archive/refs/heads/main.tar.gz | tar xz && mv PiSondra-main pisondra && bash pisondra/install-kiosk.sh
```

The same line also **updates** an existing PiSondra: your answers and addons
are kept (they live in `~/addons`, not in the `pisondra` folder).

*Or by hand:* copy this repository's files into a folder called `pisondra` in
your home folder on the Pi (WinSCP is fine), then run:

```
bash ~/pisondra/install-kiosk.sh
```

It will:

- play a test tone so you can pick the right audio output, then ask for
  Standard or Best (bit-perfect) quality,
- **find your music server** — on this Pi or anywhere on your network — and
  check it answers (or let you type the address in),
- install the weather icons and check your OpenWeather key and city work,
- set up auto-login and start the kiosk on boot.

Your answers are saved in `~/addons/kiosk.conf`. Run it again any time and
they come back as defaults — just press Enter to keep each one. Re-running
keeps any addons you've installed (the old page is saved as
`kiosk-wrapper.html.bak`).

## 2. Add addons (optional)

**The PiSondra menu** (Fullscreen, Addons, Reboot, Shutdown) lives inside Material
Skin: open Material's menu and tap **Application settings**. If Material isn't
showing (for example the LMS server is off), hold a finger on the clock for a
second instead. With a page other than Material, there's a Settings button at the
top left.

**On the kiosk screen:** open the PiSondra menu and choose **Addons**, tap Install, and answer
any questions by tapping (team, bus stops, player). It shows progress while it
installs, then reloads the kiosk so the new tab appears. Bluetooth asks to
restart the kiosk instead.

Installed addons also get a **Remove** button. It takes out the addon's tab or
menu item, its files and background service, and undoes any change it made to
Squeezelite (Spectrum's visualiser output, Bluetooth's audio routing). Your
other addons and settings are kept. Over SSH: `bash ~/pisondra/uninstall-addon.sh bus`
(ids: nowplaying tape spectrum bus games football bluetooth).

New Raspberry Pi OS installs (6.2 onwards) ask for a password for admin tasks,
which the screen can't type. `install-kiosk.sh` asks whether to switch that off
so the popup can install; say n to keep the password and use SSH instead.

**Or over SSH:**

```
bash ~/pisondra/install-addons.sh
```

Pick the addons by number (e.g. `1 3 4`). The music server found in step 1 is
already saved, so the music addons won't ask for it again. One reboot at the end.

| file                    | addon                                        |
|-------------------------|----------------------------------------------|
| `nowplaying-helper.sh`  | Now Playing                                  |
| `tape-deck-helper.sh`   | Tape Deck                                    |
| `spectrum-helper.sh`    | Spectrum / Visualiser                        |
| `bus-helper.sh`         | TfL Bus Arrivals                             |
| `games-helper.sh`       | Games                                        |
| `football-helper.sh`    | Football Scores                              |
| `bluetooth-helper.sh`   | Bluetooth Speaker (on the PiSondra page)     |
| `screensaver-helper.sh` | Screensaver: clock, date and weather when idle |

Each addon can also be run on its own, e.g. `bash ~/pisondra/bus-helper.sh`.
Always run them from the `pisondra` folder: they share files that live there.

| shared file        | what it does                                                  |
|--------------------|---------------------------------------------------------------|
| `kiosk-tabs.js`    | the tab strip every tab addon plugs into (one copy for all)   |
| `kiosk-common.sh`  | installs `kiosk-tabs.js` and adds it to the kiosk page        |
| `addons.list`      | the list of addons, used by both the menu and the popup       |
| `addons-manager.js`, `kiosk-addons-server.py` | the Addons page (PiSondra ▸ Addons) and the small local service that runs the installs |

The popup only runs scripts from `/opt/kiosk`, a protected copy of the `pisondra` folder
that `install-kiosk.sh` (and `install-addons.sh`) keep up to date. Each install
is logged to `~/addons/logs/`.

## Notes

- **Tabs**: each addon except Bluetooth adds a tab; the strip fits about five
  comfortably. The menu warns you past that but lets you carry on.
- **Player name**: spaces aren't allowed (they'd break Squeezelite's start-up),
  so `Living Room` becomes `Living-Room`. Rename it in LMS if you like.
- **New OpenWeather keys** can take an hour or two to start working.
- **Mouse pointer**: hides after 5 seconds without movement and comes back when
  you move the mouse or touch the screen (labwc's HideCursor, run by swayidle).

- **Meters at full level**: in Best quality, Squeezelite uses mmap output, so the
  meters read the music at full level whatever the volume (as on piCorePlayer).

Weather icons by Eyerex.
