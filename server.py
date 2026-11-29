#!/usr/bin/env python3
"""rabbit server: ultra-lightweight VPS visualizer backend (work / slack / total)."""

from __future__ import annotations

import argparse
import csv
from datetime import datetime, timedelta, timezone
import gzip
import hashlib
from http import HTTPStatus
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import io
import json
import os
from pathlib import Path
import re
import secrets
import sqlite3
import sys
import threading
import time
import urllib.parse

PROFILE_RE = re.compile(r"^[a-zA-Z0-9_-]{1,40}$")
DEFAULT_TZ = timezone(timedelta(hours=3))
MAX_UPLOAD_BYTES = 64 * 1024 * 1024
SCHEMA_VERSION = 2

SLACK_VALUES = {"slack", "off", "0", "false", "waste", "unproductive", "chill", "rest"}


def parse_iso_dt(raw: str, fallback_tz: timezone = DEFAULT_TZ) -> datetime:
    s = raw.strip()
    if s.endswith("Z"):
        s = s[:-1] + "+00:00"
    dt = datetime.fromisoformat(s)
    if dt.tzinfo is None:
        dt = dt.replace(tzinfo=fallback_tz)
    return dt


def find_csv_indices(cols: list[str]) -> tuple[int, int, int | None]:
    lower_map = {c.lower(): idx for idx, c in enumerate(cols)}
    s_idx = lower_map.get("start", lower_map.get("begin"))
    e_idx = lower_map.get("end")
    if s_idx is None or e_idx is None:
        raise ValueError("CSV must contain 'start' (or 'begin') and 'end' columns")
    k_idx: int | None = None
    for candidate in ("kind", "type", "state", "status", "mode", "timer"):
        if candidate in lower_map and lower_map[candidate] not in (s_idx, e_idx):
            k_idx = lower_map[candidate]
            break
    if k_idx is None and len(cols) == 3:
        for idx in range(3):
            if idx not in (s_idx, e_idx):
                k_idx = idx
                break
    return s_idx, e_idx, k_idx


def classify_kind(row: list[str], k_idx: int | None) -> str:
    if k_idx is None or k_idx >= len(row):
        return "work"
    val = row[k_idx].strip().lower()
    return "slack" if val in SLACK_VALUES else "work"


def split_interval(start_dt: datetime, end_dt: datetime):
    """Yields (day_str, hour, duration_sec) in start_dt's timezone."""
    if end_dt <= start_dt:
        return
    tz = start_dt.tzinfo or DEFAULT_TZ
    cur = start_dt.astimezone(tz)
    end_local = end_dt.astimezone(tz)
    if (end_local - cur).total_seconds() > 7 * 86400:
        end_local = cur + timedelta(days=7)

    while cur < end_local:
        next_hour = cur.replace(minute=0, second=0, second_frac=0) if False else (
            cur.replace(minute=0, second=0, microsecond=0) + timedelta(hours=1)
        )
        seg_end = end_local if end_local < next_hour else next_hour
        dur = (seg_end - cur).total_seconds()
        if dur > 0:
            yield (cur.strftime("%Y-%m-%d"), cur.hour, round(dur, 2))
        cur = seg_end


def hash_token(token: str) -> str:
    return hashlib.sha256(token.encode("utf-8")).hexdigest()


class Storage:
    def __init__(self, base_dir: Path):
        self.base_dir = base_dir
        self.csv_dir = base_dir / "csv"
        self.tokens_path = base_dir / "tokens.json"
        self.db_path = base_dir / "cache.sqlite3"
        self.csv_dir.mkdir(parents=True, exist_ok=True)
        self._lock = threading.Lock()
        self._init_db()

    def _connect(self) -> sqlite3.Connection:
        conn = sqlite3.connect(self.db_path, timeout=30)
        conn.execute("PRAGMA journal_mode=WAL")
        conn.execute("PRAGMA synchronous=NORMAL")
        return conn

    def _init_db(self) -> None:
        with self._connect() as conn:
            ver = conn.execute("PRAGMA user_version").fetchone()[0]
            if ver != SCHEMA_VERSION:
                conn.executescript(
                    """
                    DROP TABLE IF EXISTS tracked_files;
                    DROP TABLE IF EXISTS day_hashes;
                    DROP TABLE IF EXISTS hourly_buckets;
                    DROP TABLE IF EXISTS day_segments;
                    DROP TABLE IF EXISTS hourly_stats;
                    """
                )
                conn.execute(f"PRAGMA user_version = {SCHEMA_VERSION}")
            conn.executescript(
                """
                CREATE TABLE IF NOT EXISTS tracked_files (
                    profile TEXT PRIMARY KEY,
                    mtime_ns INTEGER NOT NULL,
                    size INTEGER NOT NULL,
                    updated_at INTEGER NOT NULL
                );
                CREATE TABLE IF NOT EXISTS day_hashes (
                    profile TEXT NOT NULL,
                    day TEXT NOT NULL,
                    hash TEXT NOT NULL,
                    PRIMARY KEY (profile, day)
                );
                CREATE TABLE IF NOT EXISTS hourly_stats (
                    profile TEXT NOT NULL,
                    day TEXT NOT NULL,
                    hour INTEGER NOT NULL,
                    work_sec REAL NOT NULL,
                    slack_sec REAL NOT NULL,
                    PRIMARY KEY (profile, day, hour)
                );
                """
            )

    def _load_tokens(self) -> dict[str, str]:
        if not self.tokens_path.exists():
            return {}
        try:
            return json.loads(self.tokens_path.read_text(encoding="utf-8"))
        except Exception:
            return {}

    def _save_tokens(self, tokens: dict[str, str]) -> None:
        tmp = self.tokens_path.with_suffix(".tmp")
        tmp.write_text(json.dumps(tokens, indent=2, sort_keys=True) + "\n", encoding="utf-8")
        os.chmod(tmp, 0o600)
        os.replace(tmp, self.tokens_path)

    def set_token(self, profile: str, raw_token: str) -> None:
        with self._lock:
            tokens = self._load_tokens()
            tokens[profile] = hash_token(raw_token)
            self._save_tokens(tokens)

    def verify_or_claim_token(self, profile: str, provided_token: str, allow_claim: bool = True) -> tuple[bool, str]:
        with self._lock:
            tokens = self._load_tokens()
            existing = tokens.get(profile)
            if existing is None:
                csv_exists = (self.csv_dir / f"{profile}.csv").exists()
                if not csv_exists and allow_claim:
                    if not provided_token:
                        return False, "Token required to claim a new profile"
                    tokens[profile] = hash_token(provided_token)
                    self._save_tokens(tokens)
                    return True, "claimed"
                return False, "Profile has no token configured on server (run: server.py token <profile>)"

            if not provided_token:
                return False, "Missing token"
            if secrets.compare_digest(existing, hash_token(provided_token)):
                return True, "ok"
            return False, "Invalid token"

    def sync_all_files(self) -> dict[str, dict]:
        results: dict[str, dict] = {}
        csv_files = {p.stem: p for p in self.csv_dir.glob("*.csv") if PROFILE_RE.match(p.stem)}

        with self._connect() as conn:
            tracked = {
                row[0]: (row[1], row[2])
                for row in conn.execute("SELECT profile, mtime_ns, size FROM tracked_files")
            }

        removed_profiles = set(tracked) - set(csv_files)
        if removed_profiles:
            with self._lock, self._connect() as conn:
                for prof in removed_profiles:
                    for tbl in ("tracked_files", "day_hashes", "hourly_stats"):
                        conn.execute(f"DELETE FROM {tbl} WHERE profile = ?", (prof,))
                    results[prof] = {"deleted_profile": True}

        for prof, path in sorted(csv_files.items()):
            try:
                st = path.stat()
            except FileNotFoundError:
                continue
            if tracked.get(prof) == (st.st_mtime_ns, st.st_size):
                continue
            try:
                results[prof] = self.sync_csv_file(prof, path, st.st_mtime_ns, st.st_size)
            except Exception as exc:
                print(f"[rabbit-server] failed to sync {path}: {exc}", file=sys.stderr)
                results[prof] = {"error": str(exc)}
        return results

    def sync_csv_file(self, profile: str, path: Path, mtime_ns: int | None = None, size: int | None = None) -> dict:
        if mtime_ns is None or size is None:
            st = path.stat()
            mtime_ns, size = st.st_mtime_ns, st.st_size

        # Pass 1: order-independent per-day digest
        day_row_digests: dict[str, list[bytes]] = {}
        s_idx, e_idx, k_idx = 0, 1, None
        with open(path, "r", encoding="utf-8-sig", newline="") as f:
            reader = csv.reader(f)
            raw_header = next(reader, None)
            if raw_header:
                cols = [c.strip() for c in raw_header]
                s_idx, e_idx, k_idx = find_csv_indices(cols)
                for row in reader:
                    if len(row) <= max(s_idx, e_idx):
                        continue
                    try:
                        s_dt = parse_iso_dt(row[s_idx])
                        e_dt = parse_iso_dt(row[e_idx])
                    except ValueError:
                        continue
                    if e_dt <= s_dt:
                        continue
                    kind = classify_kind(row, k_idx)
                    for day, hour, dur in split_interval(s_dt, e_dt):
                        rec = f"{hour}:{dur}:{kind}".encode("utf-8")
                        day_row_digests.setdefault(day, []).append(hashlib.blake2s(rec, digest_size=8).digest())

        new_hashes: dict[str, str] = {}
        for day, digests in day_row_digests.items():
            digests.sort()
            h = hashlib.sha256()
            for d in digests:
                h.update(d)
            new_hashes[day] = h.hexdigest()
        day_row_digests.clear()

        with self._lock, self._connect() as conn:
            old_hashes = {
                row[0]: row[1]
                for row in conn.execute("SELECT day, hash FROM day_hashes WHERE profile = ?", (profile,))
            }
            removed_days = set(old_hashes) - set(new_hashes)
            changed_days = {d for d, h in new_hashes.items() if old_hashes.get(d) != h}
            unchanged_days = set(new_hashes) - changed_days

            # Pass 2: aggregate work_sec / slack_sec ONLY for changed_days
            hourly_acc: dict[tuple[str, int], list[float]] = {}
            if changed_days:
                with open(path, "r", encoding="utf-8-sig", newline="") as f:
                    reader = csv.reader(f)
                    next(reader, None)
                    for row in reader:
                        if len(row) <= max(s_idx, e_idx):
                            continue
                        try:
                            s_dt = parse_iso_dt(row[s_idx])
                            e_dt = parse_iso_dt(row[e_idx])
                        except ValueError:
                            continue
                        if e_dt <= s_dt:
                            continue
                        is_work = classify_kind(row, k_idx) == "work"
                        for day, hour, dur in split_interval(s_dt, e_dt):
                            if day not in changed_days:
                                continue
                            pair = hourly_acc.setdefault((day, hour), [0.0, 0.0])
                            if is_work:
                                pair[0] += dur
                            else:
                                pair[1] += dur

            for day in removed_days | changed_days:
                conn.execute("DELETE FROM hourly_stats WHERE profile = ? AND day = ?", (profile, day))
                conn.execute("DELETE FROM day_hashes WHERE profile = ? AND day = ?", (profile, day))

            if hourly_acc:
                conn.executemany(
                    "INSERT INTO hourly_stats (profile, day, hour, work_sec, slack_sec) VALUES (?, ?, ?, ?, ?)",
                    [(profile, d, hr, round(w, 2), round(s, 2)) for (d, hr), (w, s) in hourly_acc.items()],
                )
            if changed_days:
                conn.executemany(
                    "INSERT INTO day_hashes (profile, day, hash) VALUES (?, ?, ?)",
                    [(profile, d, new_hashes[d]) for d in changed_days],
                )

            conn.execute(
                """
                INSERT INTO tracked_files (profile, mtime_ns, size, updated_at)
                VALUES (?, ?, ?, ?)
                ON CONFLICT(profile) DO UPDATE SET
                    mtime_ns = excluded.mtime_ns,
                    size = excluded.size,
                    updated_at = excluded.updated_at
                """,
                (profile, mtime_ns, size, int(time.time())),
            )

        return {
            "changed_days": len(changed_days),
            "unchanged_days": len(unchanged_days),
            "removed_days": len(removed_days),
        }

    def list_profiles(self) -> list[dict]:
        tokens = self._load_tokens()
        with self._connect() as conn:
            rows = conn.execute(
                """
                SELECT tf.profile, tf.updated_at,
                       MIN(dh.day) AS min_day, MAX(dh.day) AS max_day, COUNT(dh.day) AS days_count
                FROM tracked_files tf
                LEFT JOIN day_hashes dh ON dh.profile = tf.profile
                GROUP BY tf.profile
                ORDER BY tf.profile
                """
            ).fetchall()
        return [
            {
                "name": r[0],
                "updated_at": r[1],
                "min_day": r[2],
                "max_day": r[3],
                "days_count": r[4],
                "has_token": r[0] in tokens,
            }
            for r in rows
        ]

    def get_profile_meta(self, profile: str) -> dict | None:
        with self._connect() as conn:
            row = conn.execute(
                """
                SELECT tf.updated_at, MIN(dh.day), MAX(dh.day), COUNT(dh.day)
                FROM tracked_files tf
                LEFT JOIN day_hashes dh ON dh.profile = tf.profile
                WHERE tf.profile = ?
                GROUP BY tf.profile
                """,
                (profile,),
            ).fetchone()
            if not row:
                return None
        return {
            "name": profile,
            "updated_at": row[0],
            "min_day": row[1],
            "max_day": row[2],
            "days_count": row[3],
        }

    def query_range(self, profile: str, day_from: str, day_to: str) -> dict:
        with self._connect() as conn:
            rows = conn.execute(
                """
                SELECT day, hour, work_sec, slack_sec
                FROM hourly_stats
                WHERE profile = ? AND day >= ? AND day <= ?
                ORDER BY day, hour
                """,
                (profile, day_from, day_to),
            ).fetchall()
        return {"rows": [[r[0], r[1], r[2], r[3]] for r in rows]}

    def query_day(self, profile: str, day: str) -> dict:
        with self._connect() as conn:
            rows = conn.execute(
                """
                SELECT hour, work_sec, slack_sec
                FROM hourly_stats
                WHERE profile = ? AND day = ?
                ORDER BY hour
                """,
                (profile, day),
            ).fetchall()
        return {"day": day, "hourly": [[r[0], r[1], r[2]] for r in rows]}


def read_request_body(handler: BaseHTTPRequestHandler, max_bytes: int = MAX_UPLOAD_BYTES) -> bytes:
    length = int(handler.headers.get("Content-Length") or 0)
    if length < 0 or length > max_bytes:
        raise ValueError(f"Payload exceeds limit ({max_bytes} bytes)")
    raw = handler.rfile.read(length) if length else b""
    enc = (handler.headers.get("Content-Encoding") or "").lower().strip()
    if enc == "gzip":
        out = bytearray()
        with gzip.GzipFile(fileobj=io.BytesIO(raw)) as gz:
            while True:
                chunk = gz.read(65536)
                if not chunk:
                    break
                out.extend(chunk)
                if len(out) > max_bytes:
                    raise ValueError("Decompressed payload exceeds limit")
        return bytes(out)
    return raw


def extract_bearer_token(handler: BaseHTTPRequestHandler) -> str:
    auth = handler.headers.get("Authorization") or ""
    if auth.lower().startswith("bearer "):
        return auth[7:].strip()
    return (handler.headers.get("X-Rabbit-Token") or "").strip()


def make_handler(storage: Storage, static_dir: Path, allow_claim: bool):
    class Handler(BaseHTTPRequestHandler):
        def log_message(self, fmt: str, *args: object) -> None:
            if self.command != "GET":
                super().log_message(fmt, *args)

        def _send_json(self, payload: object, status: int = 200) -> None:
            raw = json.dumps(payload, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
            accept_enc = self.headers.get("Accept-Encoding") or ""
            use_gzip = "gzip" in accept_enc and len(raw) > 1024
            if use_gzip:
                raw = gzip.compress(raw, compresslevel=5)
            self.send_response(status)
            self.send_header("Content-Type", "application/json; charset=utf-8")
            self.send_header("Cache-Control", "no-store")
            if use_gzip:
                self.send_header("Content-Encoding", "gzip")
            self.send_header("Content-Length", str(len(raw)))
            self.end_headers()
            self.wfile.write(raw)

        def _send_file(self, path: Path, content_type: str) -> None:
            if not path.exists():
                self._send_json({"error": "Not found"}, HTTPStatus.NOT_FOUND)
                return
            raw = path.read_bytes()
            self.send_response(HTTPStatus.OK)
            self.send_header("Content-Type", content_type)
            self.send_header("Cache-Control", "no-cache")
            self.send_header("Content-Length", str(len(raw)))
            self.end_headers()
            self.wfile.write(raw)

        def do_GET(self) -> None:
            parsed = urllib.parse.urlparse(self.path)
            path = parsed.path
            qs = urllib.parse.parse_qs(parsed.query)

            if path in ("/", "/index.html"):
                return self._send_file(static_dir / "index.html", "text/html; charset=utf-8")
            if path in ("/favicon.png", "/favicon.ico"):
                return self._send_file(static_dir / "favicon.png", "image/png")
            if path == "/rabbit.png":
                return self._send_file(static_dir / "rabbit.png", "image/png")

            if path == "/api/profiles":
                if (qs.get("sync") or [""])[0] == "1":
                    storage.sync_all_files()
                return self._send_json({"profiles": storage.list_profiles()})

            m = re.match(r"^/api/profiles/([a-zA-Z0-9_-]{1,40})/(meta|data|day|csv)$", path)
            if m:
                prof, action = m.group(1), m.group(2)
                if action == "meta":
                    meta = storage.get_profile_meta(prof)
                    if not meta:
                        return self._send_json({"error": "Profile not found"}, HTTPStatus.NOT_FOUND)
                    return self._send_json(meta)
                if action == "data":
                    d_from = (qs.get("from") or ["0000-01-01"])[0]
                    d_to = (qs.get("to") or ["9999-12-31"])[0]
                    return self._send_json(storage.query_range(prof, d_from, d_to))
                if action == "day":
                    date = (qs.get("date") or [""])[0]
                    if not re.match(r"^\d{4}-\d{2}-\d{2}$", date):
                        return self._send_json({"error": "Invalid date"}, HTTPStatus.BAD_REQUEST)
                    return self._send_json(storage.query_day(prof, date))
                if action == "csv":
                    return self._send_file(storage.csv_dir / f"{prof}.csv", "text/csv; charset=utf-8")

            self._send_json({"error": "Not found"}, HTTPStatus.NOT_FOUND)

        def do_PUT(self) -> None:
            parsed = urllib.parse.urlparse(self.path)
            m = re.match(r"^/api/profiles/([a-zA-Z0-9_-]{1,40})/csv$", parsed.path)
            if not m:
                return self._send_json({"error": "Not found"}, HTTPStatus.NOT_FOUND)
            prof = m.group(1)
            token = extract_bearer_token(self)
            ok, reason = storage.verify_or_claim_token(prof, token, allow_claim=allow_claim)
            if not ok:
                return self._send_json({"error": reason}, HTTPStatus.UNAUTHORIZED)

            try:
                body = read_request_body(self)
            except Exception as exc:
                return self._send_json({"error": str(exc)}, HTTPStatus.BAD_REQUEST)

            dst = storage.csv_dir / f"{prof}.csv"
            tmp = storage.csv_dir / f".{prof}.csv.tmp"
            try:
                text_head = body[:4096].decode("utf-8-sig")
                first_line = text_head.splitlines()[0] if text_head else ""
                hdr = [c.strip() for c in next(csv.reader([first_line]), [])]
                find_csv_indices(hdr)
                tmp.write_bytes(body)
                os.replace(tmp, dst)
                stats = storage.sync_csv_file(prof, dst)
                return self._send_json({"ok": True, "profile": prof, "auth": reason, **stats})
            except Exception as exc:
                tmp.unlink(missing_ok=True)
                return self._send_json({"error": str(exc)}, HTTPStatus.BAD_REQUEST)

    return Handler


def start_watcher(storage: Storage, poll_seconds: float, stop_event: threading.Event) -> threading.Thread:
    def loop() -> None:
        while not stop_event.is_set():
            try:
                storage.sync_all_files()
            except Exception as exc:
                print(f"[rabbit-server] watcher error: {exc}", file=sys.stderr)
            stop_event.wait(poll_seconds)

    t = threading.Thread(target=loop, name="csv-watcher", daemon=True)
    t.start()
    return t


def main() -> int:
    parser = argparse.ArgumentParser(description="rabbit activity visualizer server")
    sub = parser.add_subparsers(dest="cmd")

    serve_p = sub.add_parser("serve", help="Run HTTP server and 30s CSV watcher (default)")
    serve_p.add_argument("--host", default="127.0.0.1", help="Bind address (default: 127.0.0.1)")
    serve_p.add_argument("--port", type=int, default=8080, help="Bind port (default: 8080)")
    serve_p.add_argument("--dir", default=os.environ.get("RABBIT_DIR", "~/.config/rabbit"), help="Data directory")
    serve_p.add_argument("--poll-seconds", type=float, default=30.0, help="CSV directory scan interval")
    serve_p.add_argument(
        "--no-self-register",
        action="store_true",
        help="Disable claiming new profile names on first CSV upload",
    )

    tok_p = sub.add_parser("token", help="Create or rotate upload token for a profile")
    tok_p.add_argument("profile", help="Profile slug (letters, digits, _, -)")
    tok_p.add_argument("--token", default="", help="Explicit token (otherwise generated randomly)")
    tok_p.add_argument("--dir", default=os.environ.get("RABBIT_DIR", "~/.config/rabbit"), help="Data directory")

    argv = sys.argv[1:]
    if not argv or argv[0].startswith("-"):
        argv = ["serve", *argv]
    args = parser.parse_args(argv)

    base_dir = Path(args.dir).expanduser()
    storage = Storage(base_dir)

    if args.cmd == "token":
        if not PROFILE_RE.match(args.profile):
            print("Invalid profile name (use a-z, A-Z, 0-9, _, -)", file=sys.stderr)
            return 1
        raw_tok = args.token or secrets.token_urlsafe(24)
        storage.set_token(args.profile, raw_tok)
        print(f"Profile: {args.profile}")
        print(f"Token:   {raw_tok}")
        print(f"Upload:  curl -X PUT -H 'Authorization: Bearer {raw_tok}' --data-binary @activity.csv http://HOST:8080/api/profiles/{args.profile}/csv")
        return 0

    static_dir = Path(__file__).resolve().parent / "static"
    storage.sync_all_files()
    stop_event = threading.Event()
    start_watcher(storage, args.poll_seconds, stop_event)

    handler_cls = make_handler(storage, static_dir, allow_claim=not args.no_self_register)
    httpd = ThreadingHTTPServer((args.host, args.port), handler_cls)
    print(f"[rabbit-server] listening on http://{args.host}:{args.port} (data: {base_dir}, poll: {args.poll_seconds}s)")
    try:
        httpd.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        stop_event.set()
        httpd.server_close()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
