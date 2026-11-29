# niri + noctalia collector

Standalone CSV generator (`start,end,kind`) for `rabbit`:
* Stopwatch (`Mod+S`) running → **`work`** (even while the screen is locked).
* Session unlocked with stopwatch stopped → **`slack`**.
* Session locked with stopwatch stopped → **AFK** (not logged).

No browser extensions or per-app rules required.

## Contents
* `noctalia-plugins/stopwatch/` — native Noctalia stopwatch plugin (ported from [timer_public](https://github.com/IvanEvtushenko/timer_public): `Mod+S` to toggle panel, `Space` to start/pause, `Ctrl+Enter` to finish session, `+` to add retroactive intervals).
* `noctalia-plugins/stats/` — native Noctalia visualizer (`rabbit/stats`: bar widget, attached popup panel, and desktop widget) reading local `~/.config/rabbit/csv/*.csv`.
* `tracker.py` + `rabbit-tracker.service` — background daemon merging unlocked session spans (`raw.csv`) and stopwatch spans (`timer_log.csv`) into `start,end,kind`.

## Setup

1. Enable the Noctalia plugins:
   ```sh
   noctalia msg plugins source add rabbit path ~/code/rabbit/examples/niri/noctalia-plugins
   noctalia msg plugins enable rabbit/stopwatch
   noctalia msg plugins enable rabbit/stats
   ```
   Bind `Mod+S` in `niri` (`bind.kdl`):
   ```kdl
   Mod+S repeat=false hotkey-overlay-title="Stopwatch" { spawn "noctalia" "msg" "panel-toggle" "rabbit/stopwatch:panel"; }
   ```
2. Enable 5-minute idle auto-lock in `noctalia` (respects Wayland media/call idle inhibitors):
   ```sh
   noctalia msg config-set idle.behavior.lock.timeout 300
   noctalia msg config-set idle.behavior.lock.enabled true
   ```
3. Start the user service:
   ```sh
   python3 tracker.py --init-config
   mkdir -p ~/.config/systemd/user
   cp rabbit-tracker.service ~/.config/systemd/user/
   systemctl --user daemon-reload
   systemctl --user enable --now rabbit-tracker.service
   ```
