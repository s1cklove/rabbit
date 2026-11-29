import gzip
from http.server import ThreadingHTTPServer
import json
from pathlib import Path
import tempfile
import threading
import unittest
import urllib.error
import urllib.request

import server


class ServerContractTests(unittest.TestCase):
    def test_day_diff_work_slack_and_midnight_split(self):
        with tempfile.TemporaryDirectory() as tmp:
            st = server.Storage(Path(tmp))
            csv_file = st.csv_dir / "roman.csv"
            csv_file.write_text(
                "start,end,kind\n"
                "2026-11-27T10:00:00+03:00,2026-11-27T11:00:00+03:00,work\n"
                "2026-11-28T23:30:00+03:00,2026-11-29T00:15:00+03:00,slack\n",
                encoding="utf-8",
            )
            r1 = st.sync_csv_file("roman", csv_file)
            self.assertEqual(r1, {"changed_days": 3, "unchanged_days": 0, "removed_days": 0})

            r2 = st.sync_csv_file("roman", csv_file)
            self.assertEqual(r2, {"changed_days": 0, "unchanged_days": 3, "removed_days": 0})

            # Non-append edit on 2026-11-27 only
            csv_file.write_text(
                "start,end,kind\n"
                "2026-11-27T10:00:00+03:00,2026-11-27T12:00:00+03:00,work\n"
                "2026-11-28T23:30:00+03:00,2026-11-29T00:15:00+03:00,slack\n",
                encoding="utf-8",
            )
            r3 = st.sync_csv_file("roman", csv_file)
            self.assertEqual(r3, {"changed_days": 1, "unchanged_days": 2, "removed_days": 0})

            d27 = st.query_day("roman", "2026-11-27")
            self.assertEqual(d27["hourly"], [[10, 3600.0, 0.0], [11, 3600.0, 0.0]])
            d29 = st.query_day("roman", "2026-11-29")
            self.assertEqual(d29["hourly"], [[0, 0.0, 900.0]])

    def test_http_upload_and_auth(self):
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            st = server.Storage(base)
            static_dir = Path(__file__).resolve().parent.parent / "static"
            httpd = ThreadingHTTPServer(("127.0.0.1", 0), server.make_handler(st, static_dir, allow_claim=True))
            port = httpd.server_port
            t = threading.Thread(target=httpd.serve_forever, daemon=True)
            t.start()
            try:
                friend_csv = (
                    "begin,end,kind\n"
                    "2026-11-29T14:00:00+03:00,2026-11-29T15:00:00+03:00,work\n"
                    "2026-11-29T15:00:00+03:00,2026-11-29T15:30:00+03:00,slack\n"
                ).encode("utf-8")
                gz_body = gzip.compress(friend_csv)

                req = urllib.request.Request(
                    f"http://127.0.0.1:{port}/api/profiles/alice/csv",
                    data=gz_body,
                    headers={
                        "Authorization": "Bearer secret123",
                        "Content-Encoding": "gzip",
                        "Content-Type": "text/csv",
                    },
                    method="PUT",
                )
                with urllib.request.urlopen(req) as resp:
                    res = json.loads(resp.read())
                    self.assertTrue(res["ok"])
                    self.assertEqual(res["changed_days"], 1)

                bad_req = urllib.request.Request(
                    f"http://127.0.0.1:{port}/api/profiles/alice/csv",
                    data=friend_csv,
                    headers={"Authorization": "Bearer wrong"},
                    method="PUT",
                )
                with self.assertRaises(urllib.error.HTTPError) as ctx:
                    urllib.request.urlopen(bad_req)
                self.assertEqual(ctx.exception.code, 401)
                ctx.exception.close()

                with urllib.request.urlopen(f"http://127.0.0.1:{port}/api/profiles/alice/day?date=2026-11-29") as resp:
                    day_data = json.loads(resp.read())
                    self.assertEqual(day_data["hourly"], [[14, 3600.0, 0.0], [15, 0.0, 1800.0]])
            finally:
                httpd.shutdown()
                httpd.server_close()


if __name__ == "__main__":
    unittest.main()
