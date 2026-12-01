import json
import os
from pathlib import Path
import queue
import shutil
import subprocess
import tempfile
import unittest
import urllib.error
import urllib.request

import tracker


class NiriTrackerTests(unittest.TestCase):
    def test_timer_http_bridge_and_csrf_header(self):
        q: queue.SimpleQueue[tuple[bool, float]] = queue.SimpleQueue()
        r_fd, w_fd = os.pipe()
        os.set_blocking(r_fd, False)
        os.set_blocking(w_fd, False)
        srv = tracker.HTTPServer(("127.0.0.1", 0), tracker.BaseHTTPRequestHandler)
        free_port = srv.server_port
        srv.server_close()

        t_srv = tracker.start_timer_server(free_port, q, w_fd)
        assert t_srv is not None
        try:
            bad = urllib.request.Request(
                f"http://127.0.0.1:{free_port}/timer",
                data=b'{"running":true}',
                headers={"Content-Type": "application/json"},
                method="POST",
            )
            with self.assertRaises(urllib.error.HTTPError) as ctx:
                urllib.request.urlopen(bad)
            self.assertEqual(ctx.exception.code, 403)
            ctx.exception.close()

            good = urllib.request.Request(
                f"http://127.0.0.1:{free_port}/timer",
                data=b'{"running":true}',
                headers={"Content-Type": "application/json", "X-Rabbit-Ext": "1"},
                method="POST",
            )
            with urllib.request.urlopen(good) as resp:
                self.assertEqual(resp.status, 204)
            running, _ = q.get(timeout=1.0)
            self.assertTrue(running)
        finally:
            t_srv.shutdown()
            t_srv.server_close()
            os.close(r_fd)
            os.close(w_fd)

    def test_pc_and_timer_merge_into_work_and_slack(self):
        with tempfile.TemporaryDirectory() as tmp:
            cfg_path = Path(tmp) / "tracker.json"
            raw_path = Path(tmp) / "raw.csv"
            csv_path = Path(tmp) / "activity.csv"
            timer_log_path = Path(tmp) / "timer_log.csv"

            cfg_path.write_text(
                json.dumps(
                    {
                        "raw_csv_path": str(raw_path),
                        "csv_path": str(csv_path),
                        "timer_log_path": str(timer_log_path),
                        "tz_offset_hours": 3,
                        "min_seconds": 2,
                    }
                ),
                encoding="utf-8",
            )
            cfg = tracker.Config(cfg_path)
            w = tracker.CsvSessionWriter(cfg)

            t0 = 1764435600.0  # 2025-11-29T20:00:00+03:00
            # t0..t0+60: unlocked PC, timer off -> slack
            w.transition((True, False), t0)
            # t0+60..t0+120: unlocked PC, timer on -> work
            w.transition((True, True), t0 + 60)
            # t0+120..t0+150: locked PC, timer still on -> work (offline paper work)
            w.transition((False, True), t0 + 120)
            # t0+150: locked PC, timer off -> AFK
            w.transition((False, False), t0 + 150)

            live = csv_path.read_text(encoding="utf-8").strip().splitlines()
            self.assertEqual(live[0], "start,end,kind")
            self.assertEqual(len(live), 4)
            self.assertTrue(live[1].endswith(",slack"))
            self.assertTrue(live[2].endswith(",work"))
            self.assertTrue(live[3].endswith(",work"))

            # Retroactive manual interval in timer_log.csv slicing middle of slack (20:00:15..20:00:45)
            # plus manual slack during AFK (20:03:00..20:04:00)
            timer_log_path.write_text(
                "session_start,start,end,task,kind\n"
                "2025-11-29T20:00:15+03:00,2025-11-29T20:00:15+03:00,2025-11-29T20:00:45+03:00,—,work\n"
                "2025-11-29T20:01:00+03:00,2025-11-29T20:01:00+03:00,2025-11-29T20:02:30+03:00,—,work\n"
                "2025-11-29T20:03:00+03:00,2025-11-29T20:03:00+03:00,2025-11-29T20:04:00+03:00,—,slack\n",
                encoding="utf-8",
            )
            w.rebuild_activity_csv()
            rebuilt = csv_path.read_text(encoding="utf-8").strip().splitlines()
            # Header + slack (00..15) + work (15..45) + slack (45..60) + work (01:00..02:30) + slack (03:00..04:00)
            self.assertEqual(len(rebuilt), 6)
            self.assertEqual([r.rsplit(",", 1)[-1] for r in rebuilt[1:]], ["slack", "work", "slack", "work", "slack"])

    @unittest.skipUnless(shutil.which("noctalia"), "noctalia CLI not installed")
    def test_noctalia_plugins_lint(self):
        plugins_dir = Path(__file__).resolve().parent / "noctalia-plugins"
        res = subprocess.run(
            ["noctalia", "plugins", "lint", str(plugins_dir / "stopwatch"), str(plugins_dir / "stats")],
            capture_output=True,
            text=True,
        )
        self.assertEqual(res.returncode, 0, msg=res.stdout + res.stderr)


if __name__ == "__main__":
    unittest.main()
