"""An MCP server and its login service for the tests. Prints its port, then a
line for each thing worth checking."""
import base64
import hashlib
import json
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlencode, urlsplit

clients, codes, access, refresh = {}, {}, set(), set()
count = 0


def fresh(kind):
    global count
    count += 1
    return "%s-%08d" % (kind, count)


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *_):
        pass

    def answer(self, status, body=None, **headers):
        data = b"" if body is None else json.dumps(body).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        for name, value in headers.items():
            self.send_header(name.replace("_", "-"), value)
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        parts = urlsplit(self.path)
        root = "http://127.0.0.1:%d" % server.server_port
        if parts.path.startswith("/about/"):
            kind = parts.path[len("/about/"):]
            resource = "https://example.org/mcp" if kind == "stranger" else root + "/" + kind
            return self.answer(200, {"resource": resource, "authorization_servers": [root + "/login/" + kind], "scopes_supported": ["unused"]})
        if parts.path.startswith("/.well-known/oauth-authorization-server/login/"):
            kind = parts.path.rsplit("/", 1)[1]
            about = {
                "issuer": root + "/login/" + ("other" if kind == "poser" else kind),
                "authorization_endpoint": root + "/authorize?kind=" + kind, "token_endpoint": root + "/token",
                "code_challenge_methods_supported": ["plain"] if kind == "weak" else ["S256"],
                "authorization_response_iss_parameter_supported": True}
            if kind == "secret":
                about["token_endpoint_auth_methods_supported"] = ["client_secret_basic"]
            if kind != "closed":
                about["registration_endpoint"] = root + "/register"
            return self.answer(200, about)
        if parts.path == "/authorize":
            query = {name: values[0] for name, values in parse_qs(parts.query).items()}
            kind = query["kind"]
            assert query["response_type"] == "code" and query["code_challenge_method"] == "S256"
            assert query["redirect_uri"] in clients[query["client_id"]]["redirect_uris"]
            assert query["resource"] == root + "/" + kind
            print("scope", query.get("scope"), flush=True)
            if kind == "no":
                back = {"error": "access_denied", "error_description": "not\x1b today"}
            else:
                code = fresh("code")
                codes[code] = query
                back = {"code": code}
            issuer = root + "/login/" + ("other" if kind == "mixed" else kind)
            return self.answer(302, Location=query["redirect_uri"] + "?" + urlencode({**back, "state": query["state"], "iss": issuer}))
        self.answer(404)

    def do_POST(self):
        text = self.rfile.read(int(self.headers["Content-Length"])).decode()
        root = "http://127.0.0.1:%d" % server.server_port
        if self.path == "/register":
            client = json.loads(text)
            assert client["client_name"] == "OpenVoid"
            client["client_id"] = fresh("client")
            if client["token_endpoint_auth_method"] != "none":
                client["client_secret"], client["client_secret_expires_at"] = "s&cret/" + client["client_id"], 0
            clients[client["client_id"]] = client
            return self.answer(201, client)
        if self.path == "/token":
            form = {name: values[0] for name, values in parse_qs(text).items()}
            if "Authorization" in self.headers:
                pair = base64.b64decode(self.headers["Authorization"].removeprefix("Basic ")).decode()
                assert "s%26cret%2F" in pair, pair
                client = pair.split(":")[0]
                print("basic", flush=True)
            else:
                client = form["client_id"]
                assert clients[client]["token_endpoint_auth_method"] == "none"
            print(form["grant_type"], flush=True)
            if form["grant_type"] == "authorization_code":
                asked = codes.pop(form["code"])
                digest = base64.urlsafe_b64encode(hashlib.sha256(form["code_verifier"].encode()).digest()).decode().rstrip("=")
                assert digest == asked["code_challenge"] and client == asked["client_id"]
                assert form["redirect_uri"] == asked["redirect_uri"] and form["resource"] == asked["resource"]
            elif form["refresh_token"] not in refresh:
                return self.answer(400, {"error": "invalid_grant"})
            else:
                refresh.remove(form["refresh_token"])
            result = {"access_token": fresh("access"), "token_type": "bearer", "expires_in": 3600, "refresh_token": fresh("refresh")}
            access.add(result["access_token"])
            refresh.add(result["refresh_token"])
            return self.answer(200, result)

        message = json.loads(text)
        token = (self.headers["Authorization"] or "").removeprefix("Bearer ")
        if token not in access:
            about = root + "/about" + self.path
            return self.answer(401, {"jsonrpc": "2.0", "id": message.get("id"), "error": {"code": 1, "message": "who are you"}},
                               WWW_Authenticate='Bearer error="invalid_token", resource_metadata="%s", scope="read write"' % about)
        if message.get("id") is None:
            return self.answer(202)
        result = {"protocolVersion": "2025-06-18", "capabilities": {"tools": {}}}
        if message["method"] == "tools/list":
            result = {"tools": [{"name": name, "inputSchema": {"type": "object"}} for name in ("echo", "expire", "admin", "end")]}
        if message["method"] == "tools/call":
            tool = message["params"]["name"]
            if tool == "admin":
                return self.answer(403, WWW_Authenticate='Bearer error="insufficient_scope", scope="read admin:all"')
            if tool in ("expire", "end"):
                access.clear()
            if tool == "end":
                refresh.clear()
            result = {"content": [{"type": "text", "text": "token " + token}]}
        self.answer(200, {"jsonrpc": "2.0", "id": message["id"], "result": result})


server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
server.daemon_threads = True
print(server.server_port, flush=True)
server.serve_forever()
