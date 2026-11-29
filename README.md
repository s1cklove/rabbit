# rabbit

<p align="center">
  <img src="static/rabbit.png" alt="rabbit" width="160" style="border-radius: 16px" />
</p>

Minimalist web visualizer for personal time tracking (`Work` / `Slack` / `Total`), built to run on a tiny VPS. Pure Python 3 standard library + SQLite (~15 MB RAM, zero external dependencies).

* **Day view** — hourly histogram (`00..23`).
* **Period view** — daily trend lines over any custom range with daily averages.
* **Public profiles** — each user pushes their own CSV with their own token; the server hashes days and recomputes only days that actually changed.

---

## CSV Contract

```csv
start,end,kind
2026-11-29T19:00:00+03:00,2026-11-29T20:15:00+03:00,work
2026-11-29T20:15:00+03:00,2026-11-29T21:00:00+03:00,slack
```

* `start` (or `begin`) and `end` — ISO-8601 timestamps with timezone offset.
* `kind` — `work` or `slack` (if omitted, intervals default to `work`).

### Syncing CSVs
1. Drop or update files directly on the server in `~/.config/rabbit/csv/<profile>.csv` (polled every **30 seconds** by `mtime`/`size`).
2. Or upload via the web UI button / HTTP `PUT` (plain text or `Content-Encoding: gzip`):
   ```sh
   curl -X PUT \
     -H "Authorization: Bearer <TOKEN>" \
     --data-binary @activity.csv \
     https://your-vps.example/api/profiles/<profile>/csv
   ```

On the first upload of a new `<profile>`, the provided token is bound to that profile. To generate or rotate a token manually on the server:
```sh
python3 server.py token <profile>
```

---

## Running

Locally:
```sh
python3 server.py serve --host 127.0.0.1 --port 8080 --dir ~/.config/rabbit
```

On an Ubuntu VPS: see [`systemd/rabbit-server.service`](./systemd/rabbit-server.service) (place behind Caddy or Nginx with HTTPS).

A standalone collector for `niri` + native `noctalia` stopwatch & stats plugins (bar widget, popup panel, and desktop widget) live in [`examples/niri/`](./examples/niri/).
