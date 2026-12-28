"""A small MCP server over HTTP for the tests. Prints its port, then a line for
each request. Its bearer token is the first argument."""
import json
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

TOKEN = sys.argv[1]
sessions = []
recovery_attempts = 0
ponged = threading.Event()
cancelled = threading.Event()


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *_):
        pass

    def answer(self, status, body=b"", type="application/json", **headers):
        self.send_response(status)
        self.send_header("Content-Type", type)
        self.send_header("Content-Length", str(len(body)))
        for name, value in headers.items():
            self.send_header(name.replace("_", "-"), value)
        self.end_headers()
        self.wfile.write(body)

    def event(self, message, end="\n"):
        data = "id: 5\nevent: message\n" + "".join("data: " + line + end for line in json.dumps(message, indent=1).split("\n")) + end
        self.wfile.write(data.encode())
        self.wfile.flush()

    def do_DELETE(self):
        print("DELETE", self.headers["Mcp-Session-Id"], flush=True)
        self.answer(405)

    def do_POST(self):
        global recovery_attempts
        message = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        method, id = message.get("method"), message.get("id")
        session = self.headers["Mcp-Session-Id"]
        print(method, session, self.headers["MCP-Protocol-Version"], flush=True)
        if self.headers["Authorization"] != "Bearer " + TOKEN:
            return self.answer(401)
        assert "text/event-stream" in self.headers["Accept"]

        def reply(result, **headers):
            self.answer(200, json.dumps({"jsonrpc": "2.0", "id": id, "result": result}).encode(), "Application/JSON; charset=utf-8", **headers)

        if method == "initialize":
            assert session is None
            if sessions and sessions[-1] == "unstable":
                sessions.pop()
                recovery_attempts += 1
                if recovery_attempts == 1:
                    return self.answer(500, b"not yet")
            sessions.append("s%d" % (len(sessions) + 1))
            return reply({"protocolVersion": "2025-03-26", "capabilities": {"tools": {}, "prompts": {}}, "serverInfo": {"name": "web", "version": "1"}}, mcp_session_id=sessions[-1])
        if session != sessions[-1]:
            return self.answer(404)
        if method is None:
            assert message == {"jsonrpc": "2.0", "id": "p", "result": {}}
            ponged.set()
            return self.answer(202)
        if method == "notifications/cancelled":
            cancelled.set()
        if id is None:
            return self.answer(202)
        if method == "tools/list":
            return reply({"tools": [{"name": name, "inputSchema": {"type": "object"}} for name in ("plain", "stream", "forget", "hang", "broken", "refuse", "was_cancelled", "recover")]})
        if method == "prompts/list":
            return reply({"prompts": [
                {"name": "review", "description": "Reviews a file", "arguments": [{"name": "file", "required": True}, {"name": "style"}]},
                {"name": "has space"}, {"name": "empty"}]})
        if method == "prompts/get":
            if message["params"]["name"] == "empty":
                return reply({"messages": []})
            return reply({"messages": [
                {"role": "user", "content": {"type": "text", "text": "Review " + json.dumps(message["params"]["arguments"], sort_keys=True)}},
                {"role": "assistant", "content": {"type": "text", "text": "Fine."}},
                {"role": "user", "content": {"type": "image", "data": "x"}}]})
        tool = message["params"]["name"]
        text = lambda text: {"content": [{"type": "text", "text": text}]}
        if tool == "recover":
            sessions.append("unstable")
            return self.answer(404)
        if tool == "plain":
            return reply(text("plain answer"))
        if tool == "was_cancelled":
            return reply(text(str(cancelled.wait(2))))
        if tool == "forget":
            if len(sessions) == 1:
                sessions.append("gone")
                return self.answer(404, json.dumps({"jsonrpc": "2.0", "id": id, "error": {"code": -32001, "message": "Session not found"}}).encode())
            return reply(text("new session"))
        if tool == "broken":
            return self.answer(500, b"it \x1b[31mbroke\nmore", "text/plain")
        if tool == "refuse":
            return self.answer(400, json.dumps({"jsonrpc": "2.0", "id": id, "error": {"code": 1, "message": "not like this"}}).encode())
        if tool == "hang":
            time.sleep(30)
        # A stream that asks something first and stays open after the answer.
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.end_headers()
        self.wfile.write(b": hello\n\n")
        self.event({"jsonrpc": "2.0", "method": "notifications/progress", "params": {}})
        self.event({"jsonrpc": "2.0", "id": "p", "method": "ping"}, "\r\n")
        assert ponged.wait(5)
        self.event({"jsonrpc": "2.0", "id": id, "result": text("streamed")})
        time.sleep(10)


server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
server.daemon_threads = True
print(server.server_port, flush=True)
server.serve_forever()
