"""Speaks to `openvoid acp` like an editor, with a fake model on 127.0.0.1.
Arguments: openvoid, home, workspace."""
import atexit, base64, hashlib, hmac, json, os, queue, signal, socket, struct, subprocess, sys, threading, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PROGRAM, HOME, WORK = sys.argv[1:4]
asked = []


def model(messages):
    last = messages[-1]
    text = last["content"] if isinstance(last["content"], str) else json.dumps(last["content"])
    call = lambda name, **arguments: ({"tool_calls": [{"index": 0, "id": "c%d" % len(messages), "type": "function", "function": {"name": name, "arguments": json.dumps(arguments)}}]}, "tool_calls")
    if last["role"] == "tool":
        return {"content": "done"}, "stop"
    if "WRITE" in text:
        return call("write_file", path="made.txt", content="hello\n")
    if "PLAN" in text:
        return call("todo", tasks=[{"text": "one", "status": "done"}, {"text": "two", "status": "doing"}])
    if "CHOOSE" in text:
        return call("ask_user", question="Which?", options=["red", "blue"])
    if "OPEN" in text:
        return call("ask_user", question="What name?")
    if "SLOW" in text:
        time.sleep(5)
    return {"content": "echo: " + text}, "stop"


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        asked.append(body)
        if "PARTS" in str(body["messages"][-1]["content"]):
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.end_headers()
            for part in range(12):
                self.wfile.write(("data: %s\n\n" % json.dumps({"choices": [{"delta": {"content": "p%d " % part}}]})).encode())
                time.sleep(0.1)
            self.wfile.write(("data: %s\n\ndata: [DONE]\n\n" % json.dumps({"choices": [{"delta": {}, "finish_reason": "stop"}]})).encode())
            return
        delta, reason = model(body["messages"])
        data = ("data: %s\n\ndata: [DONE]\n\n" % json.dumps({"choices": [{"delta": delta, "finish_reason": reason}]})).encode()
        try:
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)
        except OSError:
            pass


class Editor:
    """What an editor does. Everything the agent sends lands in `updates`,
    `requests` or `answers`."""

    def __init__(self, send, lines):
        self.write, self.number = send, 0
        self.answers, self.requests, self.updates = {}, queue.Queue(), []
        self.changed = threading.Condition()
        threading.Thread(target=self.read, args=(lines,), daemon=True).start()

    def read(self, lines):
        for line in lines:
            message = json.loads(line)
            assert message["jsonrpc"] == "2.0", line
            with self.changed:
                if message.get("method") == "session/update":
                    self.updates.append(message["params"])
                elif "method" in message:
                    self.requests.put(message)
                else:
                    self.answers[message["id"]] = message
                self.changed.notify_all()

    def start(self, method, **params):
        self.number += 1
        self.write(json.dumps({"jsonrpc": "2.0", "id": self.number, "method": method, "params": params}))
        return self.number

    def notify(self, method, **params):
        self.write(json.dumps({"jsonrpc": "2.0", "method": method, "params": params}))

    def wait(self, number, seconds=20):
        with self.changed:
            assert self.changed.wait_for(lambda: number in self.answers, seconds), "no answer to %s; %s" % (number, self.updates[-5:])
        return self.answers.pop(number)

    def ask(self, method, **params):
        answer = self.wait(self.start(method, **params))
        assert "result" in answer, answer
        return answer["result"]

    def fails(self, method, code, **params):
        answer = self.wait(self.start(method, **params))
        assert answer.get("error", {}).get("code") == code, answer

    def prompt(self, session, *blocks):
        blocks = [{"type": "text", "text": block} if isinstance(block, str) else block for block in blocks]
        return self.start("session/prompt", sessionId=session, prompt=blocks)

    def permit(self, option, seconds=20):
        request = self.requests.get(timeout=seconds)
        assert request["method"] == "session/request_permission"
        outcome = {"outcome": "selected", "optionId": option} if option else {"outcome": "cancelled"}
        self.write(json.dumps({"jsonrpc": "2.0", "id": request["id"], "result": {"outcome": outcome}}))
        return request["params"]

    def seen(self, kind, session=None):
        with self.changed:
            return [each["update"] for each in self.updates if each["update"]["sessionUpdate"] == kind and session in (None, each["sessionId"])]

    def until(self, kind, check=lambda update: True, seconds=20):
        with self.changed:
            found = lambda: [each["update"] for each in self.updates if each["update"]["sessionUpdate"] == kind and check(each["update"])]
            assert self.changed.wait_for(found, seconds), (kind, self.updates[-5:])
            return found()[-1]

    def said(self, session=None):
        return "".join(each["content"]["text"] for each in self.seen("agent_message_chunk", session))


def conversation(e, project):
    """`project` is trusted."""
    e.fails("session/new", -32600, cwd=project, mcpServers=[])
    hello = e.ask("initialize", protocolVersion=1, clientCapabilities={})
    assert hello["protocolVersion"] == 1 and hello["agentCapabilities"]["loadSession"]
    e.fails("nonsense", -32601)
    e.fails("session/new", -32602, cwd="relative", mcpServers=[])
    e.fails("session/new", -32602, cwd=project, mcpServers=[{"type": "sse", "name": "x", "url": "http://127.0.0.1:1/"}])
    e.fails("session/prompt", -32002, sessionId="none", prompt=[])

    script = os.path.join(os.path.dirname(os.path.abspath(__file__)), "mcp_server.py")
    new = e.ask("session/new", cwd=project, mcpServers=[{"name": "my server", "command": "/usr/bin/python3", "args": ["-I", script, "normal"], "env": [{"name": "EXTRA", "value": "1"}]}])
    session = new["sessionId"]
    assert session.startswith("20"), session
    assert new["modes"]["currentModeId"] == "ask" and [m["id"] for m in new["modes"]["availableModes"]] == ["ask", "edits", "auto", "plan"]
    assert [o["id"] for o in new["configOptions"]] == ["mode", "model", "effort"]
    commands = [c["name"] for c in e.until("available_commands_update")["availableCommands"]]
    assert "compact" in commands and "exit" not in commands, commands

    # What the editor adds is no command, and "@" in it names no file.
    open(os.path.join(project, "note.txt"), "w").write("NOTE-CONTENT")
    done = e.wait(e.prompt(session, "look at ", {"type": "resource_link", "name": "n", "uri": "file://" + project + "/note.txt"},
        {"type": "resource", "resource": {"uri": "file:///a%20b.txt", "text": "@secret.txt ADDED"}}, {"type": "image", "mimeType": "image/gif", "data": "R0lGODlhAQABAAAAACw="}))
    assert done["result"] == {"stopReason": "end_turn"}, done
    sent = json.dumps(asked[-1]["messages"])
    assert "NOTE-CONTENT" in sent and "/a b.txt" in sent and "ADDED" in sent and "data:image/gif" in sent, sent
    assert any(t["function"]["name"] == "mcp__my_server__echo" for t in asked[-1]["tools"])
    assert "echo: " in e.said(session)

    number = e.prompt(session, "WRITE")
    question = e.permit("n")
    call = e.seen("tool_call")[-1]
    assert question["toolCall"]["toolCallId"] == call["toolCallId"] and question["sessionId"] == session
    assert call["kind"] == "edit" and call["content"] == [{"type": "diff", "path": project + "/made.txt", "oldText": None, "newText": "hello\n"}], call
    assert call["locations"] == [{"path": project + "/made.txt"}]
    assert e.wait(number)["result"]["stopReason"] == "end_turn"
    assert e.seen("tool_call_update")[-1]["status"] == "failed" and not os.path.exists(project + "/made.txt")
    number = e.prompt(session, "WRITE")
    e.permit(None)
    e.wait(number)
    assert not os.path.exists(project + "/made.txt")
    number = e.prompt(session, "WRITE")
    e.permit("y")
    e.wait(number)
    assert open(project + "/made.txt").read() == "hello\n" and e.seen("tool_call_update")[-1]["status"] == "completed"

    # Modes and settings.
    e.ask("session/set_mode", sessionId=session, modeId="edits")
    e.until("current_mode_update", lambda u: u["currentModeId"] == "edits")
    os.remove(project + "/made.txt")
    e.wait(e.prompt(session, "WRITE"))
    assert os.path.exists(project + "/made.txt") and e.requests.empty()
    e.fails("session/set_mode", -32602, sessionId=session, modeId="full")
    e.fails("session/set_config_option", -32602, sessionId=session, configId="mode", value="full")
    e.fails("session/set_config_option", -32602, sessionId=session, configId="model", value="nothing")
    options = e.ask("session/set_config_option", sessionId=session, configId="effort", value="high")["configOptions"]
    assert options[2]["currentValue"] == "high" and options[0]["currentValue"] == "edits", options
    e.ask("session/set_config_option", sessionId=session, configId="mode", value="ask")
    assert e.ask("session/set_title", sessionId=session, title="My talk") == {"title": "My talk"}

    e.wait(e.prompt(session, "PLAN"))
    assert [t["status"] for t in e.seen("plan")[-1]["entries"]] == ["completed", "in_progress"]
    number = e.prompt(session, "CHOOSE")
    question = e.permit("2")
    assert [o["name"] for o in question["options"]] == ["red", "blue", "None of these"], question
    e.wait(number)
    assert "blue" in json.dumps(asked[-1]["messages"][-1])
    e.wait(e.prompt(session, "OPEN"))
    assert "cannot type here" in json.dumps(asked[-1]["messages"][-1])
    e.wait(e.prompt(session, "/status"))
    assert "Context:" in e.said(session)

    # Stopping, also what waits.
    started = time.time()
    first, second = e.prompt(session, "SLOW"), e.prompt(session, "later")
    time.sleep(0.3)
    e.notify("session/cancel", sessionId=session)
    assert e.wait(second)["result"] == e.wait(first)["result"] == {"stopReason": "cancelled"}
    assert time.time() - started < 3
    number = e.prompt(session, "quick stop")
    e.notify("session/cancel", sessionId=session)
    assert e.wait(number)["result"]["stopReason"] in ("cancelled", "end_turn")
    number = e.prompt(session, "SLOW")
    e.notify("$/cancel_request", requestId=number)
    assert e.wait(number)["result"]["stopReason"] == "cancelled"

    # Going on with it.
    listed = e.ask("session/list", cwd=project)["sessions"]
    assert [s["title"] for s in listed if s["sessionId"] == session] == ["My talk"], listed
    e.ask("session/close", sessionId=session)
    e.fails("session/prompt", -32002, sessionId=session, prompt=[{"type": "text", "text": "x"}])
    e.fails("session/load", -32002, sessionId="20200101T000000.000Z-1", cwd=project, mcpServers=[])
    e.updates.clear()
    e.ask("session/load", sessionId=session, cwd=project, mcpServers=[])
    past = [u["update"]["sessionUpdate"] for u in e.updates]
    assert past[0] == "user_message_chunk" and "tool_call" in past and past.count("tool_call") == past.count("tool_call_update"), past
    e.wait(e.prompt(session, "again"))
    assert "NOTE-CONTENT" in json.dumps(asked[-1]["messages"])
    e.updates.clear()
    e.ask("session/resume", sessionId=session, cwd=project)
    assert not e.seen("user_message_chunk")
    return session


class Socket:
    """A WebSocket client that sends each message in two frames."""

    def __init__(self, port, headers, status=b"101"):
        self.socket = socket.create_connection(("127.0.0.1", port))
        key = base64.b64encode(os.urandom(16)).decode()
        self.socket.sendall(("GET /acp HTTP/1.1\r\nHost: x\r\nUpgrade: websocket\r\nConnection: keep-alive, Upgrade\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Key: %s\r\n%s\r\n" % (key, headers)).encode())
        self.file = self.socket.makefile("rb")
        self.head = b""
        while not self.head.endswith(b"\r\n\r\n"):
            line = self.file.readline()
            assert line, self.head
            self.head += line
        assert self.head.split()[1] == status, self.head
        if status == b"101":
            assert base64.b64encode(hashlib.sha1((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").encode()).digest()) in self.head

    def frame(self, first, data):
        size = bytes([0x80 | len(data)]) if len(data) < 126 else b"\xfe" + struct.pack(">H", len(data)) if len(data) < 65536 else b"\xff" + struct.pack(">Q", len(data))
        mask = os.urandom(4)
        self.socket.sendall(bytes([first]) + size + mask + bytes(c ^ mask[i & 3] for i, c in enumerate(data)))

    def send(self, text):
        data = text.encode()
        self.frame(0x01, data[:7])
        self.frame(0x89, b"hi")  # a ping between the parts
        self.frame(0x80, data[7:])

    def lines(self):
        try:
            while head := self.file.read(2):
                size = head[1]
                assert size < 128
                if size == 126:
                    size = struct.unpack(">H", self.file.read(2))[0]
                elif size == 127:
                    size = struct.unpack(">Q", self.file.read(8))[0]
                data = self.file.read(size)
                if head[0] == 0x81:
                    yield data.decode()
                elif head[0] == 0x8a:
                    assert data == b"hi"
        except (OSError, ValueError):
            pass

    def close(self):
        self.socket.shutdown(socket.SHUT_RDWR)
        self.socket.close()


def apps(model_port):
    """`openvoid serve`: the same over a WebSocket, and coming back later."""
    environment = {"HOME": HOME, "PATH": "/usr/bin:/bin"}
    token = subprocess.run([PROGRAM, "serve", "token"], env=environment, capture_output=True, text=True).stdout.strip()
    assert len(token) == 64
    process = subprocess.Popen([PROGRAM, "serve", "--port", "0", "--no-sandbox", "--base-url", "http://127.0.0.1:%d/v1" % model_port], stdout=subprocess.PIPE, env=environment, cwd="/", text=True)
    atexit.register(process.kill)
    first = process.stdout.readline()
    assert token not in first
    port = int(first.split("127.0.0.1:")[1].split("/")[0])
    Socket(port, "", b"401")
    Socket(port, "Authorization: Bearer %s\r\n" % ("0" * 64), b"401")
    connect = lambda: Socket(port, "Authorization: Bearer %s\r\n" % token)
    web = Socket(port, "Sec-WebSocket-Protocol: openvoid, openvoid.token.%s\r\n" % token)
    assert b"Sec-WebSocket-Protocol: openvoid\r\n" in web.head
    conversation(Editor(web.send, web.lines()), WORK)
    web.frame(0x81, b"x" * 70000)  # not JSON, but a message
    web.frame(0x82, b"binary")  # against the rules

    # The phone goes away while OpenVoid works, and comes back twice.
    one = connect()
    phone = Editor(one.send, one.lines())
    phone.ask("initialize", protocolVersion=1)
    session = phone.ask("session/new", cwd=WORK, mcpServers=[])["sessionId"]
    os.remove(WORK + "/made.txt")
    phone.prompt(session, "WRITE please")
    phone.requests.get(timeout=20)
    one.close()
    two = connect()
    phone = Editor(two.send, two.lines())
    phone.ask("initialize", protocolVersion=1)
    assert [s["_meta"]["openvoid/working"] for s in phone.ask("session/list", cwd=WORK)["sessions"] if s["sessionId"] == session] == [True]
    phone.fails("session/prompt", -32002, sessionId=session, prompt=[{"type": "text", "text": "x"}])  # not opened here
    assert phone.ask("session/load", sessionId=session, cwd=WORK, mcpServers=[])["_meta"] == {"openvoid/working": True, "openvoid/count": 1}
    assert phone.seen("user_message_chunk")[-1]["content"]["text"] == "WRITE please" and len(phone.seen("tool_call")) == 1 and not phone.seen("tool_call_update")
    phone.permit("y")
    phone.until("session_info_update", lambda u: u["_meta"] == {"openvoid/working": False})
    assert open(WORK + "/made.txt").read() == "hello\n" and phone.said(session) == "done"
    # Another device takes a session that is at work.
    number = phone.prompt(session, "SLOW")
    three = connect()
    desk = Editor(three.send, three.lines())
    desk.ask("initialize", protocolVersion=1)
    time.sleep(0.3)
    desk.ask("session/load", sessionId=session, cwd=WORK, mcpServers=[])
    assert "somewhere else" in phone.wait(number)["error"]["message"]
    phone.until("session_info_update", lambda u: u["_meta"] == {"openvoid/taken": True})
    # A prompt that waits behind work of somebody else.
    waits = desk.prompt(session, "still here")
    desk.notify("$/cancel_request", requestId=waits)
    assert desk.wait(waits)["result"]["stopReason"] == "cancelled"
    # An app that thinks there is no work does not end any.
    assert desk.ask("session/close", sessionId=session, _meta={"openvoid/idle": True})["_meta"]["openvoid/working"]
    desk.notify("session/cancel", sessionId=session)
    desk.until("session_info_update")
    assert desk.wait(desk.prompt(session, "still here"))["result"]["stopReason"] == "end_turn"

    # What the model said before the connection broke.
    desk.prompt(session, "PARTS")
    desk.until("agent_message_chunk", lambda u: "p4" in u["content"]["text"])
    three.close()
    time.sleep(0.2)
    four = connect()
    desk = Editor(four.send, four.lines())
    desk.ask("initialize", protocolVersion=1)
    desk.ask("session/load", sessionId=session, cwd=WORK, mcpServers=[])
    follows = desk.prompt(session, "after that")
    desk.until("session_info_update", lambda u: u["_meta"] == {"openvoid/working": True})  # one is done, one is left
    assert desk.said(session).endswith("".join("p%d " % part for part in range(12))), desk.said(session)[-200:]
    assert desk.wait(follows)["result"]["stopReason"] == "end_turn"

    # Another device opens a session without work.
    five = connect()
    phone = Editor(five.send, five.lines())
    phone.ask("initialize", protocolVersion=1)
    phone.ask("session/load", sessionId=session, cwd=WORK, mcpServers=[])
    desk.until("session_info_update", lambda u: u["_meta"] == {"openvoid/taken": True})
    assert phone.ask("session/close", sessionId=session, _meta={"openvoid/idle": True}) == {}
    phone.fails("session/prompt", -32002, sessionId=session, prompt=[{"type": "text", "text": "x"}])

    # The connection breaks while a new folder waits for trust.
    other = HOME + "/other"
    os.mkdir(other)
    name = phone.ask("session/new", cwd=other, mcpServers=[])["sessionId"]
    phone.prompt(name, "first words")
    phone.requests.get(timeout=20)
    five.close()
    time.sleep(0.2)
    row = [s for s in desk.ask("session/list")["sessions"] if s["cwd"] == other]
    assert [(s["sessionId"], s["title"], s["_meta"]) for s in row] == [(name, "first words", {"openvoid/working": True, "openvoid/asks": True})], row
    back = desk.ask("session/load", sessionId=name, cwd=other, mcpServers=[])
    assert back["modes"] is None and desk.seen("user_message_chunk", name)[-1]["content"]["text"] == "first words"
    assert "trust" in desk.permit("y")["toolCall"]["title"]
    desk.until("session_info_update", lambda u: "openvoid/session" in u["_meta"])
    desk.until("session_info_update", lambda u: u["_meta"] == {"openvoid/working": False})
    assert "first words" in desk.said(name)

    login(port, token)
    strangers = [socket.create_connection(("127.0.0.1", port)) for _ in range(60)]  # they say nothing
    time.sleep(0.5)
    connect().close()
    for stranger in strangers:
        stranger.close()

    process.send_signal(signal.SIGTERM)
    assert process.wait(5) == 0


def login(port, token):
    """How the page logs in. It never sends the token."""
    sign = lambda text, key=token: hmac.new(key.encode(), text.encode(), "sha256").hexdigest()

    def begin():
        web = Socket(port, "Sec-WebSocket-Protocol: openvoid, openvoid.login\r\n")
        lines = web.lines()
        return web, lines, json.loads(next(lines))["nonce"]

    def refused(message):
        web, lines, _ = begin()
        web.send(message if isinstance(message, str) else json.dumps(message))
        web.send(json.dumps({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {}}))
        return [json.loads(line) for line in lines]

    mine = "ab" * 32
    for host, key, about in (("127.0.0.1:%d" % port, token, None), ("box.example", token, None), ("127.0.0.1:1", token, "port of the server"), ("localhost", token, "port of the server"), ("127.0.0.1:%d" % port, "wrong", "did not accept")):
        web, lines, nonce = begin()
        web.send(json.dumps({"nonce": mine, "host": host, "proof": sign("openvoid client %s %s %s" % (nonce, mine, host), key)}))
        answer = json.loads(next(lines))
        if about:
            assert about in answer["error"] and not list(lines), answer
            continue
        assert answer == {"proof": sign("openvoid server %s %s %s" % (nonce, mine, host))}
        assert Editor(web.send, lines).ask("initialize", protocolVersion=1)["protocolVersion"] == 1
        web.close()
    code = lambda until, name, key=token: "%d.%s.%s" % (until, name, sign("openvoid code %d %s" % (until, name), key))
    soon = int(time.time()) + 60
    assert refused({"code": code(soon, "a")}) == [{"token": token}]
    for bad in (code(soon, "a"), code(soon - 120, "b"), code(soon, "c", "wrong"), "", "1.2", "x.y.z"):
        answers = refused({"code": bad})
        assert len(answers) == 1 and "too old" in answers[0]["error"], answers
    for bad in ("{}", "[]", "x", "y" * 5000):
        assert not any("token" in answer or "proof" in answer for answer in refused(bad))


def main():
    server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    server.daemon_threads = True
    threading.Thread(target=server.serve_forever, daemon=True).start()
    process = subprocess.Popen([PROGRAM, "--no-sandbox", "acp", "--base-url", "http://127.0.0.1:%d/v1" % server.server_port], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
        env={"HOME": HOME, "PATH": "/usr/bin:/bin"}, cwd="/", text=True, bufsize=1)
    write = lambda text: (process.stdin.write(text + "\n"), process.stdin.flush())
    editor = Editor(write, process.stdout)
    editor.fails("session/new", -32600, cwd=WORK, mcpServers=[])
    editor.ask("initialize", protocolVersion=1)

    # A folder that is not trusted: nothing happens before the first yes.
    new = editor.ask("session/new", cwd=WORK, mcpServers=[])
    assert new["sessionId"].startswith("new-") and new["modes"] is None, new
    assert editor.requests.empty() and not asked
    number = editor.prompt(new["sessionId"], "hello")
    assert "trust" in editor.permit("n")["toolCall"]["title"]
    assert "error" in editor.wait(number) and not asked
    new = editor.ask("session/new", cwd=WORK, mcpServers=[])
    number = editor.prompt(new["sessionId"], "hello")
    editor.permit("y")
    assert editor.wait(number)["result"]["stopReason"] == "end_turn"
    editor.until("config_option_update")
    assert "echo: hello" in editor.said(new["sessionId"])

    # Each time the session goes on in another transcript, an app hears its name.
    # The first one can be opened again, while the other goes on.
    # Until then it can be opened under the first name too, also after a wrong try.
    editor.fails("session/load", -32002, sessionId=new["sessionId"], cwd="/usr", mcpServers=[])
    slow = editor.prompt(new["sessionId"], "PARTS")
    editor.until("agent_message_chunk", lambda u: "p0" in u["content"]["text"])
    editor.ask("session/load", sessionId=new["sessionId"], cwd=WORK, mcpServers=[])
    assert "error" not in editor.wait(slow)
    assert "error" not in editor.wait(editor.prompt(new["sessionId"], "hello"))
    names = lambda: list(dict.fromkeys(u["update"]["_meta"]["openvoid/session"] for u in editor.updates if "openvoid/session" in u["update"].get("_meta", {})))
    for word in ("second", "third"):
        assert "error" not in editor.wait(editor.prompt(new["sessionId"], "/fork"))
        assert "error" not in editor.wait(editor.prompt(new["sessionId"], word))
    first, second, third = names()
    assert len({first, second, third}) == 3
    slow = editor.prompt(new["sessionId"], "PARTS of the third")
    editor.until("agent_message_chunk", lambda u: "p0" in u["content"]["text"])
    editor.updates.clear()
    editor.ask("session/load", sessionId=first, cwd=WORK, mcpServers=[])
    assert "hello" in editor.said(first) and "second" not in editor.said(first), editor.updates
    assert "error" not in editor.wait(slow)
    editor.ask("session/close", sessionId=first)
    editor.ask("session/close", sessionId=third)
    new = editor.ask("session/new", cwd=WORK, mcpServers=[])

    process2 = subprocess.Popen([PROGRAM, "--no-sandbox", "acp", "--base-url", "http://127.0.0.1:%d/v1" % server.server_port], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
        env={"HOME": HOME, "PATH": "/usr/bin:/bin"}, cwd="/", text=True, bufsize=1)
    conversation(Editor(lambda text: (process2.stdin.write(text + "\n"), process2.stdin.flush()), process2.stdout), WORK)

    # The end of the input ends everything, also in the middle of work.
    editor.prompt(new["sessionId"], "SLOW")
    time.sleep(0.3)
    for each in (process, process2):
        each.stdin.close()
        assert each.wait(5) == 0
    os.remove(WORK + "/made.txt")
    asked.clear()

    # Full access from the settings: out of plan mode and back. Two that open a
    # session at the same time both get an answer.
    with open(HOME + "/.config/openvoid/config.json", "w", opener=lambda p, f: os.open(p, f, 0o600)) as file:
        json.dump({"full_access": True}, file)
    full = subprocess.Popen([PROGRAM, "acp", "--base-url", "http://127.0.0.1:%d/v1" % server.server_port], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
        env={"HOME": HOME, "PATH": "/usr/bin:/bin"}, cwd="/", text=True, bufsize=1)
    editor = Editor(lambda text: (full.stdin.write(text + "\n"), full.stdin.flush()), full.stdout)
    editor.ask("initialize", protocolVersion=1)
    new = editor.ask("session/new", cwd=WORK, mcpServers=[])
    assert new["modes"]["currentModeId"] == "full", new["modes"]
    editor.ask("session/set_mode", sessionId=new["sessionId"], modeId="plan")
    editor.fails("session/set_mode", -32602, sessionId=new["sessionId"], modeId="ask")
    editor.ask("session/set_mode", sessionId=new["sessionId"], modeId="full")
    assert "error" not in editor.wait(editor.prompt(new["sessionId"], "hello"))
    session = editor.ask("session/list", cwd=WORK)["sessions"][0]["sessionId"]
    both = [editor.start("session/load", sessionId=session, cwd=WORK, mcpServers=[]) for _ in range(2)]
    answers = [editor.wait(each) for each in both]
    assert "result" in answers[1], answers
    full.stdin.close()
    assert full.wait(5) == 0
    os.remove(HOME + "/.config/openvoid/config.json")
    apps(server.server_port)


main()
