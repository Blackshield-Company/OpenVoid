#!/usr/bin/env python3
"""Tests for the benchmark's upstream connection and credential handling."""
import http.client
import http.server
import json
import pathlib
import sys
import threading
import unittest
import urllib.parse
from unittest import mock

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import run


class UpstreamHandler(http.server.BaseHTTPRequestHandler):
    authorization = None

    def log_message(self, *_):
        pass

    def do_POST(self):
        self.rfile.read(int(self.headers.get("Content-Length", 0)))
        type(self).authorization = self.headers.get("Authorization")
        body = json.dumps({"usage": {"prompt_tokens": 1, "completion_tokens": 1}}).encode() + b"\n"
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


class RunTest(unittest.TestCase):
    def test_api_key_goes_only_to_the_upstream(self):
        UpstreamHandler.authorization = None
        upstream = http.server.HTTPServer(("127.0.0.1", 0), UpstreamHandler)
        thread = threading.Thread(target=upstream.serve_forever, daemon=True)
        thread.start()
        try:
            counter = run.Counter("http://127.0.0.1:%d/v1" % upstream.server_port)
            proxy = run.start_proxy(counter, "test-only-secret")
            target = urllib.parse.urlsplit(proxy)
            connection = http.client.HTTPConnection(target.hostname, target.port, timeout=5)
            connection.request("POST", "/chat/completions", b"{}", {"Content-Type": "application/json"})
            response = connection.getresponse()
            response.read()
            connection.close()
            self.assertEqual(UpstreamHandler.authorization, "Bearer test-only-secret")
            self.assertNotIn("test-only-secret", json.dumps(counter.totals(0)))
        finally:
            upstream.shutdown()
            upstream.server_close()
            thread.join()

    def test_https_upstream_uses_tls(self):
        target = urllib.parse.urlsplit("https://example.test/v1")
        with mock.patch.object(run.http.client, "HTTPSConnection") as connection:
            run.upstream_connection(target)
            connection.assert_called_once_with("example.test", None, timeout=run.TIMEOUT)


if __name__ == "__main__":
    unittest.main()
