#!/usr/bin/env python3
"""niri + noctalia collector for rabbit: timer on -> work, unlocked PC with timer off -> slack."""

from __future__ import annotations

import argparse
import csv
from datetime import datetime, timedelta, timezone
import gzip
from http import HTTPStatus
from http.server import BaseHTTPRequestHandler, HTTPServer
import io
import json
import os
from pathlib import Path
import queue
import select
import signal
import socket
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.request

DEFAULT_CONFIG = {
    "raw_csv_path": "~/.config/rabbit/raw.csv",
    "csv_path": "~/.config/rabbit/csv/me.csv",
    "timer_log_path": "~/.config/rabbit/timer_log.csv",
    "timer_state_path": "~/.config/rabbit/timer_state.json",
    "tz_offset_hours": 3,
    "min_seconds": 2,
    "flush_seconds": 30,
    "lock_check_seconds": 10,
    "timer_port": 43119,
    "push": {
        "enabled": False,
        "url": "http://127.0.0.1:8080/api/profiles/me/csv",
        "token": "",
        "interval_seconds": 60,
    },
}

RAW_HEADER = ["start", "end"]
OUT_HEADER = ["start", "end", "kind"]


def parse_ts(raw: str, fallback_tz: timezone) -> float | None:
    s = raw.strip()
    if not s:
        return None
    if s.endswith("Z"):
        s = s[:-1] + "+00:00"
    try:
        dt = datetime.fromisoformat(s)
    except ValueError:
        return None
    if dt.tzinfo is None:
        dt = dt.replace(tzinfo=fallback_tz)
    return dt.timestamp()


def coalesce_spans(spans: list[tuple[float, float]], gap_tol: float = 0.01) -> list[tuple[float, float]]:
    valid = sorted((s, e) for s, e in spans if e > s)
    if not valid:
        return []
    merged = [valid[0]]
    for s, e in valid[1:]:
        ps, pe = merged[-1]
        if s <= pe + gap_tol:
            merged[-1] = (ps, max(pe, e))
        else:
            merged.append((s, e))
    return merged


def load_csv_spans(path: Path, fallback_tz: timezone, max_bytes: int | None = None) -> list[tuple[float, float]]:
    if not path.exists():
        return []
    try:
        raw_bytes = path.read_bytes()
    except OSError:
        return []
    if max_bytes is not None:
        raw_bytes = raw_bytes[:max_bytes]
    reader = csv.reader(io.StringIO(raw_bytes.decode("utf-8-sig", errors="replace")))
    hdr = [c.strip().lower() for c in next(reader, [])]
    si = hdr.index("start") if "start" in hdr else (hdr.index("begin") if "begin" in hdr else 0)
    ei = hdr.index("end") if "end" in hdr else 1
    spans: list[tuple[float, float]] = []
    for row in reader:
        if len(row) <= max(si, ei):
            continue
        s = parse_ts(row[si], fallback_tz)
        e = parse_ts(row[ei], fallback_tz)
        if s is not None and e is not None and e > s:
            spans.append((s, e))
    return coalesce_spans(spans, gap_tol=1.0)


def load_timer_log(
    path: Path,
    fallback_tz: timezone,
) -> tuple[list[tuple[float, float]], list[tuple[float, float]]]:
    """Loads timer_log.csv into (work_spans, slack_spans). Legacy rows without `kind` default to 'work'."""
    if not path.exists():
        return [], []
    try:
        raw_bytes = path.read_bytes()
    except OSError:
        return [], []
    reader = csv.reader(io.StringIO(raw_bytes.decode("utf-8-sig", errors="replace")))
    hdr = [c.strip().lower() for c in next(reader, [])]
    si = hdr.index("start") if "start" in hdr else (hdr.index("begin") if "begin" in hdr else 0)
    ei = hdr.index("end") if "end" in hdr else 1
    ki = hdr.index("kind") if "kind" in hdr else None
    work: list[tuple[float, float]] = []
    slack: list[tuple[float, float]] = []
    for row in reader:
        if len(row) <= max(si, ei):
            continue
        s = parse_ts(row[si], fallback_tz)
        e = parse_ts(row[ei], fallback_tz)
        if s is None or e is None or e <= s:
            continue
        kind = row[ki].strip().lower() if (ki is not None and len(row) > ki) else "work"
        if kind == "slack":
            slack.append((s, e))
        else:
            work.append((s, e))
    return coalesce_spans(work, gap_tol=1.0), coalesce_spans(slack, gap_tol=1.0)


def read_timer_running(state_path: Path) -> bool:
    try:
        data = json.loads(state_path.read_text(encoding="utf-8"))
        return bool(data.get("running"))
    except (OSError, ValueError):
        return False


def merge_pc_and_timer(
    pc_spans: list[tuple[float, float]],
    timer_spans: list[tuple[float, float]],
    slack_spans: list[tuple[float, float]] | None = None,
) -> list[tuple[float, float, str]]:
    """Timer work -> 'work'; manual slack or unlocked PC with work off -> 'slack'."""
    pc = coalesce_spans(pc_spans)
    tm = coalesce_spans(timer_spans)
    sl = coalesce_spans(slack_spans or [])
    pts_set: set[float] = set()
    for s, e in pc:
        pts_set.add(s)
        pts_set.add(e)
    for s, e in tm:
        pts_set.add(s)
        pts_set.add(e)
    for s, e in sl:
        pts_set.add(s)
        pts_set.add(e)
    pts = sorted(pts_set)
    if len(pts) < 2:
        return []

    out: list[tuple[float, float, str]] = []
    pi = 0
    ti = 0
    si_ = 0
    np_ = len(pc)
    nt = len(tm)
    ns = len(sl)

    for k in range(len(pts) - 1):
        a, b = pts[k], pts[k + 1]
        if b - a < 0.01:
            continue
        while pi < np_ and pc[pi][1] <= a:
            pi += 1
        while ti < nt and tm[ti][1] <= a:
            ti += 1
        while si_ < ns and sl[si_][1] <= a:
            si_ += 1

        pc_on = pi < np_ and pc[pi][0] <= a and pc[pi][1] >= b
        tm_on = ti < nt and tm[ti][0] <= a and tm[ti][1] >= b
        sl_on = si_ < ns and sl[si_][0] <= a and sl[si_][1] >= b

        if not pc_on and not tm_on and not sl_on:
            continue
        kind = "work" if tm_on else "slack"
        if out and abs(out[-1][1] - a) < 0.01 and out[-1][2] == kind:
            out[-1] = (out[-1][0], b, kind)
        else:
            out.append((a, b, kind))
    return out


class Config:
    def __init__(self, path: Path):
        self.path = path
        self.mtime_ns = -1
        self.data: dict = {}
        self.reload(force=True)

    def ensure_exists(self) -> None:
        if not self.path.exists():
            self.path.parent.mkdir(parents=True, exist_ok=True)
            self.path.write_text(json.dumps(DEFAULT_CONFIG, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")

    def reload(self, force: bool = False) -> bool:
        try:
            st = self.path.stat()
        except FileNotFoundError:
            if force:
                self._compile(dict(DEFAULT_CONFIG))
            return False
        if not force and st.st_mtime_ns == self.mtime_ns:
            return False
        was_loaded = self.mtime_ns != -1
        try:
            loaded = json.loads(self.path.read_text(encoding="utf-8"))
        except Exception as exc:
            print(f"[rabbit] failed to parse {self.path}: {exc}", file=sys.stderr)
            if force:
                self._compile(dict(DEFAULT_CONFIG))
            return False
        merged = dict(DEFAULT_CONFIG)
        merged.update(loaded)
        merged["push"] = {**DEFAULT_CONFIG["push"], **loaded.get("push", {})}
        # Compat with earlier `extension_port` key
        if "timer_port" not in loaded and "extension_port" in loaded:
            merged["timer_port"] = loaded["extension_port"]
        self.mtime_ns = st.st_mtime_ns
        self._compile(merged)
        return was_loaded and not force

    def _compile(self, cfg: dict) -> None:
        self.data = cfg
        self.tz = timezone(timedelta(hours=float(cfg.get("tz_offset_hours", 3))))
        self.raw_csv_path = Path(cfg.get("raw_csv_path", "~/.config/rabbit/raw.csv")).expanduser()
        self.csv_path = Path(cfg["csv_path"]).expanduser()
        self.timer_log_path = Path(cfg.get("timer_log_path", "~/.config/rabbit/timer_log.csv")).expanduser()
        self.timer_state_path = Path(cfg.get("timer_state_path", "~/.config/rabbit/timer_state.json")).expanduser()
        self.min_seconds = float(cfg.get("min_seconds", 2))
        self.flush_seconds = float(cfg.get("flush_seconds", 30))
        self.lock_check_seconds = float(cfg.get("lock_check_seconds", 10))
        self.timer_port = int(cfg.get("timer_port", 43119))


class CsvSessionWriter:
    """Maintains raw.csv (unlocked PC spans) and activity.csv (start,end,kind)."""

    def __init__(self, cfg: Config):
        self.cfg = cfg
        self.active_state: tuple[bool, bool] | None = None  # (pc_unlocked, timer_running)
        self.active_start: float = 0.0
        self._raw_offset: int | None = None
        self._act_offset: int | None = None
        self._dirty_for_push: bool = False
        self._last_flush_mono: float = time.monotonic()
        self._last_push_mono: float = time.monotonic()

    def _fmt_ts(self, ts: float) -> str:
        return datetime.fromtimestamp(ts, tz=self.cfg.tz).isoformat(timespec="seconds")

    @staticmethod
    def _csv_line(values: list[str]) -> bytes:
        buf = io.StringIO()
        csv.writer(buf, lineterminator="\n").writerow(values)
        return buf.getvalue().encode("utf-8")

    @staticmethod
    def _ensure_csv_file(path: Path, header: list[str]) -> bool:
        path.parent.mkdir(parents=True, exist_ok=True)
        if not path.exists() or path.stat().st_size == 0:
            path.write_bytes(CsvSessionWriter._csv_line(header))
            return True
        return False

    @staticmethod
    def _write_at_offset(path: Path, offset: int | None, line_bytes: bytes, finalize: bool) -> int | None:
        with open(path, "r+b") as f:
            if offset is None:
                f.seek(0, os.SEEK_END)
                end_pos = f.tell()
                if end_pos > 0:
                    f.seek(end_pos - 1)
                    if f.read(1) != b"\n":
                        f.seek(0, os.SEEK_END)
                        f.write(b"\n")
                offset = f.tell()
            else:
                f.seek(offset)
            f.write(line_bytes)
            f.truncate()
            return None if finalize else offset

    def _write_active(self, end_ts: float, finalize: bool) -> None:
        if self.active_state is None:
            return
        pc_unlocked, tm_running = self.active_state
        if not pc_unlocked and not tm_running:
            return
        if end_ts - self.active_start < self.cfg.min_seconds:
            if finalize:
                for path, off_attr in ((self.cfg.raw_csv_path, "_raw_offset"), (self.cfg.csv_path, "_act_offset")):
                    off = getattr(self, off_attr)
                    if off is not None and path.exists():
                        with open(path, "r+b") as f:
                            f.seek(off)
                            f.truncate()
                        setattr(self, off_attr, None)
            return

        s_str, e_str = self._fmt_ts(self.active_start), self._fmt_ts(end_ts)
        if pc_unlocked:
            if self._ensure_csv_file(self.cfg.raw_csv_path, RAW_HEADER):
                self._raw_offset = None
            raw_line = self._csv_line([s_str, e_str])
            self._raw_offset = self._write_at_offset(self.cfg.raw_csv_path, self._raw_offset, raw_line, finalize)

        kind = "work" if tm_running else "slack"
        if self._ensure_csv_file(self.cfg.csv_path, OUT_HEADER):
            self._act_offset = None
        act_line = self._csv_line([s_str, e_str, kind])
        self._act_offset = self._write_at_offset(self.cfg.csv_path, self._act_offset, act_line, finalize)
        self._dirty_for_push = True
        self._last_flush_mono = time.monotonic()

    def rebuild_activity_csv(self, now: float | None = None) -> int:
        """Rebuilds activity.csv (start,end,kind) from raw.csv + timer_log.csv."""
        pc_spans = load_csv_spans(self.cfg.raw_csv_path, self.cfg.tz, max_bytes=self._raw_offset)
        work_spans, slack_spans = load_timer_log(self.cfg.timer_log_path, self.cfg.tz)
        merged = merge_pc_and_timer(pc_spans, work_spans, slack_spans)

        # Normalize raw.csv to clean 2-column format if migrated from older multi-column raw.csv
        if pc_spans and self._raw_offset is None:
            raw_buf = io.StringIO()
            rw = csv.writer(raw_buf, lineterminator="\n")
            rw.writerow(RAW_HEADER)
            for s, e in pc_spans:
                rw.writerow([self._fmt_ts(s), self._fmt_ts(e)])
            tmp_raw = self.cfg.raw_csv_path.with_suffix(".tmp")
            tmp_raw.write_text(raw_buf.getvalue(), encoding="utf-8")
            os.replace(tmp_raw, self.cfg.raw_csv_path)

        out_buf = io.StringIO()
        writer = csv.writer(out_buf, lineterminator="\n")
        writer.writerow(OUT_HEADER)
        for s, e, kind in merged:
            writer.writerow([self._fmt_ts(s), self._fmt_ts(e), kind])

        self.cfg.csv_path.parent.mkdir(parents=True, exist_ok=True)
        tmp = self.cfg.csv_path.with_suffix(".tmp")
        tmp.write_text(out_buf.getvalue(), encoding="utf-8")
        os.replace(tmp, self.cfg.csv_path)
        self._act_offset = None
        self._dirty_for_push = True

        if self.active_state is not None and now is not None and (now - self.active_start) >= self.cfg.min_seconds:
            self._write_active(now, finalize=False)
        return len(merged)

    def transition(self, new_state: tuple[bool, bool] | None, now: float) -> None:
        if new_state is not None and not new_state[0] and not new_state[1]:
            new_state = None
        if new_state == self.active_state:
            return
        if self.active_state is not None:
            self._write_active(now, finalize=True)
        self.active_state = new_state
        self.active_start = now

    def tick(self, now: float) -> None:
        mono = time.monotonic()
        if self.active_state is not None and (mono - self._last_flush_mono) >= self.cfg.flush_seconds:
            if now - self.active_start >= self.cfg.min_seconds:
                self._write_active(now, finalize=False)

        push_cfg = self.cfg.data.get("push", {})
        if push_cfg.get("enabled") and self._dirty_for_push:
            if (mono - self._last_push_mono) >= float(push_cfg.get("interval_seconds", 60)):
                self.push_csv()

    def close(self, now: float) -> None:
        self._write_active(now, finalize=True)
        self.active_state = None
        if self.cfg.data.get("push", {}).get("enabled") and self._dirty_for_push:
            self.push_csv()

    def push_csv(self) -> bool:
        push_cfg = self.cfg.data.get("push", {})
        url = push_cfg.get("url", "").strip()
        if not url or not self.cfg.csv_path.exists():
            return False
        self._last_push_mono = time.monotonic()
        try:
            raw = self.cfg.csv_path.read_bytes()
            payload = gzip.compress(raw, compresslevel=6)
            headers = {
                "Content-Type": "text/csv; charset=utf-8",
                "Content-Encoding": "gzip",
            }
            token = push_cfg.get("token", "").strip()
            if token:
                headers["Authorization"] = f"Bearer {token}"
            req = urllib.request.Request(url, data=payload, headers=headers, method="PUT")
            with urllib.request.urlopen(req, timeout=10) as resp:
                if 200 <= resp.status < 300:
                    self._dirty_for_push = False
                    return True
        except (urllib.error.URLError, OSError) as exc:
            print(f"[rabbit] push failed: {exc}", file=sys.stderr)
        return False


def find_niri_socket() -> str | None:
    env_sock = os.environ.get("NIRI_SOCKET")
    if env_sock and os.path.exists(env_sock):
        return env_sock
    runtime = os.environ.get("XDG_RUNTIME_DIR") or f"/run/user/{os.getuid()}"
    candidates = sorted(Path(runtime).glob("niri.*.sock"), key=lambda p: p.stat().st_mtime, reverse=True)
    return str(candidates[0]) if candidates else None


def is_session_locked() -> bool:
    try:
        res = subprocess.run(
            ["noctalia", "msg", "status"],
            capture_output=True,
            text=True,
            timeout=1.5,
            check=False,
        )
        if res.returncode == 0 and res.stdout:
            if json.loads(res.stdout).get("locked") is True:
                return True
    except (FileNotFoundError, subprocess.TimeoutExpired, ValueError, OSError):
        pass

    session_id = os.environ.get("XDG_SESSION_ID", "")
    cmd = ["loginctl", "show-session", "-P", "LockedHint"]
    if session_id:
        cmd.insert(2, session_id)
    try:
        res = subprocess.run(cmd, capture_output=True, text=True, timeout=1.5, check=False)
        if res.returncode == 0 and res.stdout.strip().lower() == "yes":
            return True
    except (FileNotFoundError, subprocess.TimeoutExpired, OSError):
        pass
    return False


def start_timer_server(
    port: int,
    timer_queue: queue.SimpleQueue[tuple[bool, float]],
    wake_w: int,
) -> HTTPServer | None:
    if port <= 0:
        return None

    class TimerHandler(BaseHTTPRequestHandler):
        def log_message(self, _fmt: str, *_args: object) -> None:
            pass

        def do_POST(self) -> None:
            if self.path != "/timer" or self.headers.get("X-Rabbit-Ext") != "1":
                self.send_response(HTTPStatus.FORBIDDEN)
                self.end_headers()
                return
            length = int(self.headers.get("Content-Length") or 0)
            if length <= 0 or length > 4096:
                self.send_response(HTTPStatus.BAD_REQUEST)
                self.end_headers()
                return
            try:
                payload = json.loads(self.rfile.read(length).decode("utf-8"))
                running = bool(payload.get("running"))
            except Exception:
                self.send_response(HTTPStatus.BAD_REQUEST)
                self.end_headers()
                return

            timer_queue.put((running, time.time()))
            try:
                os.write(wake_w, b"\x01")
            except OSError:
                pass
            self.send_response(HTTPStatus.NO_CONTENT)
            self.end_headers()

    HTTPServer.allow_reuse_address = True
    srv = HTTPServer(("127.0.0.1", port), TimerHandler)
    threading.Thread(target=srv.serve_forever, name="rabbit-timer-http", daemon=True).start()
    return srv


class NiriTracker:
    def __init__(self, cfg: Config):
        self.cfg = cfg
        self.writer = CsvSessionWriter(cfg)
        self.locked: bool = is_session_locked()
        self.timer_running: bool = read_timer_running(cfg.timer_state_path)
        self._running = True
        self._last_lock_check_mono = time.monotonic()
        self._last_wall = time.time()
        self._last_mono = time.monotonic()
        self._timer_log_mtime_ns = self._stat_mtime(cfg.timer_log_path)
        self._timer_state_mtime_ns = self._stat_mtime(cfg.timer_state_path)
        self._timer_queue: queue.SimpleQueue[tuple[bool, float]] = queue.SimpleQueue()
        self._wake_r, self._wake_w = os.pipe()
        os.set_blocking(self._wake_r, False)
        os.set_blocking(self._wake_w, False)

    @staticmethod
    def _stat_mtime(path: Path) -> int:
        try:
            return path.stat().st_mtime_ns
        except FileNotFoundError:
            return -1

    def stop(self, *_args: object) -> None:
        self._running = False
        try:
            os.write(self._wake_w, b"\x00")
        except OSError:
            pass

    def _current_state(self) -> tuple[bool, bool] | None:
        pc_unlocked = not self.locked
        if not pc_unlocked and not self.timer_running:
            return None
        return (pc_unlocked, self.timer_running)

    def _sync_external_files(self, now: float) -> None:
        state_mtime = self._stat_mtime(self.cfg.timer_state_path)
        if state_mtime != self._timer_state_mtime_ns:
            self._timer_state_mtime_ns = state_mtime
            new_run = read_timer_running(self.cfg.timer_state_path)
            if new_run != self.timer_running:
                self.timer_running = new_run
                self.writer.transition(self._current_state(), now)

        log_mtime = self._stat_mtime(self.cfg.timer_log_path)
        log_changed = log_mtime != self._timer_log_mtime_ns
        if log_changed:
            self._timer_log_mtime_ns = log_mtime

        if self.cfg.reload() or log_changed:
            self.writer.rebuild_activity_csv(now)

    def _handle_sleep_jump(self, now: float, mono: float) -> None:
        wall_delta = now - self._last_wall
        mono_delta = mono - self._last_mono
        if wall_delta > 60 and (wall_delta - mono_delta > 30 or mono_delta > 60):
            # Cap pre-sleep session at last pre-sleep wall clock
            self.writer.transition(None, self._last_wall)
            self._refresh_lock_state(now, force=True)
            self.writer.transition(self._current_state(), now)
        self._last_wall = now
        self._last_mono = mono

    def _refresh_lock_state(self, now: float, force: bool = False) -> None:
        mono = time.monotonic()
        if not force and (mono - self._last_lock_check_mono) < self.cfg.lock_check_seconds:
            return
        self._last_lock_check_mono = mono
        new_locked = is_session_locked()
        if new_locked != self.locked:
            self.locked = new_locked
            self.writer.transition(self._current_state(), now)

    def _drain_timer_pings(self) -> None:
        try:
            while os.read(self._wake_r, 1024):
                pass
        except BlockingIOError:
            pass
        while not self._timer_queue.empty():
            new_run, ts = self._timer_queue.get()
            if new_run != self.timer_running:
                self.timer_running = new_run
                self.writer.transition(self._current_state(), ts)
            self._sync_external_files(ts)

    def run(self) -> None:
        signal.signal(signal.SIGINT, self.stop)
        signal.signal(signal.SIGTERM, self.stop)
        self.cfg.ensure_exists()
        if self.cfg.raw_csv_path.exists() or self.cfg.timer_log_path.exists():
            self.writer.rebuild_activity_csv()
        timer_srv = start_timer_server(self.cfg.timer_port, self._timer_queue, self._wake_w)

        try:
            while self._running:
                sock_path = find_niri_socket()
                if not sock_path:
                    time.sleep(2.0)
                    continue
                try:
                    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as sock:
                        sock.connect(sock_path)
                        sock.sendall(b'"EventStream"\n')
                        sock.setblocking(False)
                        now = time.time()
                        self._refresh_lock_state(now, force=True)
                        self.writer.transition(self._current_state(), now)
                        buf = b""
                        while self._running:
                            readable, _, _ = select.select([sock, self._wake_r], [], [], 2.0)
                            if self._wake_r in readable:
                                self._drain_timer_pings()
                            if sock in readable:
                                try:
                                    chunk = sock.recv(65536)
                                except BlockingIOError:
                                    pass
                                else:
                                    if not chunk:
                                        break
                                    buf += chunk
                                    while b"\n" in buf:
                                        raw_line, buf = buf.split(b"\n", 1)
                                        line = raw_line.decode("utf-8", errors="replace").strip()
                                        if not line:
                                            continue
                                        msg = json.loads(line)
                                        if "WindowFocusChanged" in msg:
                                            now = time.time()
                                            self._handle_sleep_jump(now, time.monotonic())
                                            self._refresh_lock_state(now, force=True)

                            now = time.time()
                            self._handle_sleep_jump(now, time.monotonic())
                            self._sync_external_files(now)
                            self._refresh_lock_state(now)
                            self.writer.tick(now)
                except OSError as exc:
                    if self._running:
                        print(f"[rabbit] niri socket error ({exc}), retrying...", file=sys.stderr)
                        time.sleep(2.0)
        finally:
            if timer_srv is not None:
                timer_srv.shutdown()
                timer_srv.server_close()
            os.close(self._wake_r)
            os.close(self._wake_w)
            self.writer.close(time.time())


def main() -> int:
    parser = argparse.ArgumentParser(description="niri + noctalia collector for rabbit")
    parser.add_argument("--config", default="~/.config/rabbit/tracker.json", help="Path to tracker config JSON")
    parser.add_argument("--init-config", action="store_true", help="Create default config if missing and exit")
    parser.add_argument("--status", action="store_true", help="Print current lock and timer state and exit")
    parser.add_argument("--rebuild", action="store_true", help="Rebuild activity CSV from raw.csv + timer_log.csv")
    parser.add_argument("--push-now", action="store_true", help="Push CSV once using config and exit")
    args = parser.parse_args()

    cfg = Config(Path(args.config).expanduser())
    if args.init_config:
        cfg.ensure_exists()
        print(f"Config ready at {cfg.path}")
        return 0
    if args.status:
        locked = is_session_locked()
        tm = read_timer_running(cfg.timer_state_path)
        kind = "work" if tm else ("AFK" if locked else "slack")
        print(f"locked={locked} timer_running={tm} -> {kind}")
        return 0
    if args.rebuild:
        n = CsvSessionWriter(cfg).rebuild_activity_csv()
        print(f"Rebuilt {n} rows -> {cfg.csv_path}")
        return 0
    if args.push_now:
        ok = CsvSessionWriter(cfg).push_csv()
        return 0 if ok else 1

    NiriTracker(cfg).run()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
