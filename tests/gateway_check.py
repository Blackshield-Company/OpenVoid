"""Runs `openvoid gateway` against fake versions of Telegram, Discord, Slack,
Matrix and a model on 127.0.0.1. Arguments: openvoid, home, workspace."""
import base64, hashlib, json, os, queue, signal, struct, subprocess, sys, threading, time, urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PROGRAM, HOME, WORK = sys.argv[1:4]
sent = {name: queue.Queue() for name in ("telegram", "discord", "slack", "matrix")}  # by the bot
inbox = {name: queue.Queue() for name in sent}  # for the bot
notes, asked = [], []  # what else happened; requests to the model
BASE = ""


def reply_of_model(messages):
    """The last message decides, so that chats do not disturb each other."""
    last = messages[-1]
    text = last["content"] if isinstance(last["content"], str) else json.dumps(last["content"])
    if last["role"] == "tool":
        return {"content": "result: " + text[:60]}, "stop"
    if "TOUCH" in text:
        name = text.split("TOUCH ")[1].split()[0]
        call = {"index": 0, "id": "c1", "type": "function", "function": {"name": "run_command", "arguments": json.dumps({"command": "touch " + name})}}
        return {"tool_calls": [call]}, "tool_calls"
    if "CHOOSE" in text:
        call = {"index": 0, "id": "c1", "type": "function", "function": {"name": "ask_user", "arguments": json.dumps({"question": "Which?", "options": ["red", "blue"]})}}
        return {"tool_calls": [call]}, "tool_calls"
    if "LONG" in text:
        return {"content": "word " * 1500}, "stop"
    if "SLOW" in text:
        time.sleep(3)
    return {"content": "echo: " + text[:200] + " #%d" % len(messages)}, "stop"


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *_):
        pass

    def answer(self, value, status=200, kind="application/json"):
        data = value if isinstance(value, bytes) else json.dumps(value).encode()
        self.send_response(status)
        self.send_header("Content-Type", kind)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        self.handle_any({})

    def do_POST(self):
        data = self.rfile.read(int(self.headers.get("Content-Length") or 0))
        self.handle_any(json.loads(data) if data else {})

    do_PUT = do_POST

    def handle_any(self, body):
        path = self.path
        authorization = self.headers.get("Authorization", "")
        if path.endswith("/chat/completions"):
            asked.append(body)
            delta, reason = reply_of_model(body["messages"])
            event = json.dumps({"choices": [{"delta": delta, "finish_reason": reason}]})
            return self.answer(f"data: {event}\n\ndata: [DONE]\n\n".encode(), kind="text/event-stream")
        if path.startswith("/telegram/bot123:telegram-secret/"):
            return self.telegram(path.rsplit("/", 1)[1], body)
        if path.startswith("/telegram/file/bot123:telegram-secret/"):
            return self.answer(PICTURE, kind="image/png")
        if path.startswith("/discord/") and authorization == "Bot discord-secret":
            if path.endswith("/gateway/bot"):
                return self.answer({"url": BASE.replace("http", "ws") + "/ws/discord"})
            if path.endswith("/messages"):
                assert body["allowed_mentions"] == {"parse": []}
                sent["discord"].put((path.split("/")[3], body["content"]))
            return self.answer({})
        if path.startswith("/slack/"):
            if path.endswith("apps.connections.open"):
                assert authorization == "Bearer xapp-secret"
                return self.answer({"ok": True, "url": BASE.replace("http", "ws") + "/ws/slack"})
            assert authorization == "Bearer xoxb-secret"
            if path.endswith("chat.postMessage"):
                sent["slack"].put((body["channel"], body["text"]))
            return self.answer({"ok": True, "user_id": "UBOT", "user": "bot"})
        if path.startswith("/matrix/_matrix/client/v3/") and authorization == "Bearer matrix-secret":
            return self.matrix(urllib.parse.unquote(path.split("/v3", 1)[1]), body)
        if path.startswith("/ws/"):
            return self.socket(path.split("/")[2].split("?")[0])
        notes.append("unexpected " + path)
        self.answer({}, 404)

    def telegram(self, method, body):
        if method == "getMe":
            return self.answer({"ok": True, "result": {"id": 99, "username": "test_bot"}})
        if method == "getUpdates":
            try:
                number, message = inbox["telegram"].get(timeout=0.5)
            except queue.Empty:
                return self.answer({"ok": True, "result": []})
            return self.answer({"ok": True, "result": [{"update_id": number, "message": message}]})
        if method == "getFile":
            return self.answer({"ok": True, "result": {"file_path": "photos/1.png"}})
        if method == "sendMessage":
            if not any(n == "limited" for n in notes):
                notes.append("limited")
                return self.answer({"ok": False, "description": "slow down", "parameters": {"retry_after": 1}}, 429)
            sent["telegram"].put((body["chat_id"], body["text"]))
        else:
            notes.append(method)
        self.answer({"ok": True, "result": True})

    def matrix(self, path, body):
        if path == "/account/whoami":
            return self.answer({"user_id": "@bot:x"})
        if path.startswith("/sync"):
            if "since=" not in path:  # an old message, which must not count
                old = {"type": "m.room.message", "sender": "@me:x", "content": {"msgtype": "m.text", "body": "old"}}
                return self.answer({"next_batch": "s1", "rooms": {"join": {"!room:x": {"timeline": {"events": [old]}}}}})
            try:
                rooms = inbox["matrix"].get(timeout=0.5)
            except queue.Empty:
                rooms = {}
            return self.answer({"next_batch": "s2", "rooms": rooms})
        if "/send/m.room.message/" in path:
            sent["matrix"].put((path.split("/")[2], body["body"]))
        elif path.endswith("/join"):
            notes.append("joined " + path.split("/")[2])
        self.answer({})

    def socket(self, name):
        key = self.headers["Sec-WebSocket-Key"] + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
        self.send_response(101)
        self.send_header("Upgrade", "websocket")
        self.send_header("Connection", "Upgrade")
        self.send_header("Sec-WebSocket-Accept", base64.b64encode(hashlib.sha1(key.encode()).digest()).decode())
        self.end_headers()
        self.close_connection = True
        lock = threading.Lock()

        def frame(value, first=0x81):
            data = json.dumps(value).encode()
            head = bytes([first, len(data)]) if len(data) < 126 else bytes([first, 126]) + struct.pack(">H", len(data))
            with lock:
                self.wfile.write(head + data)
                self.wfile.flush()

        def receive():
            try:
                while True:
                    first, size = self.rfile.read(2)
                    size &= 127
                    if size == 126:
                        size = struct.unpack(">H", self.rfile.read(2))[0]
                    mask, data = self.rfile.read(4), self.rfile.read(size)
                    if first & 15 != 1:
                        continue
                    message = json.loads(bytes(b ^ mask[i % 4] for i, b in enumerate(data)))
                    notes.append((name, message))
                    if name == "discord" and message["op"] == 1:
                        frame({"op": 11})
            except (ValueError, OSError):
                pass

        threading.Thread(target=receive, daemon=True).start()
        number = 1
        if name == "discord":
            before = len(notes)
            frame({"op": 10, "d": {"heartbeat_interval": 300}})
            if refused:
                until(lambda: any(n[0] == name and n[1]["op"] == 6 for n in notes[before:] if isinstance(n, tuple)))
                refused.pop()
                return
            until(lambda: any(n[0] == name and n[1]["op"] in (2, 6) for n in notes if isinstance(n, tuple)))
            frame({"op": 0, "s": 1, "t": "READY", "d": {"session_id": "ds", "resume_gateway_url": BASE.replace("http", "ws") + "/ws/discord", "user": {"id": "77", "username": "bot"}}})
        while True:
            message = inbox[name].get()
            if message is None:
                return
            number += 1
            try:
                if name == "discord":
                    frame({"op": 0, "s": number, "t": "MESSAGE_CREATE", "d": message})
                else:
                    frame({"envelope_id": f"e{number}", "type": "events_api", "retry_attempt": message.pop("again", 0), "payload": {"event_id": message.pop("event_id", f"E{number}"), "event": message}})
            except OSError:
                return


PICTURE = base64.b64decode("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==")
updates = iter(range(10_000_000_000, 10_000_001_000))


def until(condition, seconds=12):
    end = time.time() + seconds
    while not condition():
        if time.time() > end:
            raise AssertionError("nothing happened")
        time.sleep(0.02)


def telegram(text, user=5_000_000_001, chat=None, **more):
    kind = "private" if chat is None else "group"
    message = {"from": {"id": user, "username": "name"}, "chat": {"id": chat or user, "type": kind}, "date": int(time.time()), "text": text}
    inbox["telegram"].put((next(updates), {**message, **more}))


refused = []  # one entry: Discord does not resume the next connection


def discord(text, user="42", **more):
    inbox["discord"].put({"author": {"id": user, "username": "name"}, "channel_id": "c" + user, "content": text, **more})


def slack(text, user="UME", **more):
    inbox["slack"].put({"type": "message", "channel_type": "im", "user": user, "channel": "D1", "text": text, **more})


def matrix(text, user="@me:x"):
    event = {"type": "m.room.message", "sender": user, "content": {"msgtype": "m.text", "body": text}}
    inbox["matrix"].put({"join": {"!room:x": {"timeline": {"events": [event]}}}})


def expect(name, part, chat=None):
    try:
        where, text = sent[name].get(timeout=12)
    except queue.Empty:
        raise AssertionError(f"{name}: no message with {part!r}") from None
    assert part in text and chat in (None, where), f"{name}: expected {part!r} in {chat}, got {text!r} in {where}"
    return text


def check_telegram():
    telegram("let me in", user=666)
    telegram("old", date=int(time.time()) - 3600)
    telegram("hello")
    expect("telegram", "echo: hello #2", "5000000001")
    telegram("again")
    expect("telegram", "echo: again #4")
    telegram("TOUCH first")
    question = expect("telegram", "touch first")
    assert "yes or no, or always" in question, question
    telegram("maybe")
    expect("telegram", "Answer yes or no")
    assert not os.path.exists(WORK + "/first")
    telegram("Yes")
    expect("telegram", "result: exit code: 0")
    assert os.path.exists(WORK + "/first")
    telegram("TOUCH second")
    expect("telegram", "touch second")
    telegram("no")
    expect("telegram", "permission denied")
    assert not os.path.exists(WORK + "/second")
    telegram("/status@test_bot")
    assert WORK in expect("telegram", "Workspace:")
    telegram("/folder other")
    expect("telegram", WORK + "/sub")
    telegram("TOUCH here")
    expect("telegram", "touch here")
    telegram("yes")
    expect("telegram", "result:")
    assert os.path.exists(WORK + "/sub/here")
    telegram("LONG")
    parts = expect("telegram", "word") + " " + expect("telegram", "word")
    assert parts.split() == ["word"] * 1500, len(parts.split())
    # In a group only what is for the bot.
    telegram("just talking", chat=-100)
    telegram("@test_bot in the group", chat=-100)
    expect("telegram", "echo: in the group #2", "-100")
    telegram(None, caption="look", photo=[{"file_id": "small"}, {"file_id": "big"}])
    expect("telegram", "echo: ")
    assert any("data:image/png;base64" in json.dumps(a["messages"][-1]) for a in asked), "no picture"
    telegram("SLOW")
    time.sleep(1)
    telegram("/stop")
    expect("telegram", "Stopped.")
    until(lambda: "sendChatAction" in notes)


def check_schedule():
    """In the chat of Matrix, which nothing else uses then."""
    matrix("/every 5m too often")
    expect("matrix", "/every 8:30 TEXT")
    matrix("/every weekdays 8:30 good morning")
    expect("matrix", "I will. The first time is ")
    matrix(".every 8:30 .new")
    expect("matrix", "/new cannot be planned")
    matrix(".at 23:59 good night")
    expect("matrix", "23:59, if the gateway")
    matrix("/every")
    text = expect("matrix", "1. every weekdays 8:30: good morning (next: ")
    assert "2. at 23:59: good night (next: " in text, text
    matrix("/every stop 2")
    expect("matrix", "Ended: good night")


def make_due():
    """While the gateway is off: what is due, late, and of someone who may no longer ask."""
    path = HOME + "/.local/share/openvoid/gateway.json"
    with open(path) as file:
        state = json.load(file)
    jobs = state["matrix:!room:x"]["jobs"]
    assert [job["text"] for job in jobs] == ["good morning"], jobs
    now = int(time.time())
    jobs[0]["next"] = now - 60
    jobs.append({**jobs[0], "text": "too late", "times": "8:30", "next": now - 7200, "once": True})
    jobs.append({**jobs[0], "text": "after days", "times": "2h", "next": now - 200000})
    jobs.append({**jobs[0], "text": "not allowed", "user": "@evil:x"})
    with open(path, "w") as file:
        json.dump(state, file)


def check_due():
    got = [sent["matrix"].get(timeout=15)[1] for _ in range(3)]
    assert any("Now: good morning" in text for text in got), got
    assert any("echo: good morning #6" in text for text in got), got
    assert any("I was not running when this was due: too late" in text for text in got), got
    matrix("/every")
    text = expect("matrix", "1. every weekdays 8:30: good morning")
    assert "too late" not in text, text


def check_discord():
    until(lambda: any(isinstance(n, tuple) and n[0] == "discord" and n[1]["op"] == 1 for n in notes))
    discord("hi", user="1")
    discord("general talk", guild_id="g", mentions=[])
    discord("a bot", author={"id": "42", "bot": True})
    discord("<@77> hello", guild_id="g", mentions=[{"id": "77"}])
    expect("discord", "echo: hello #2", "c42")
    discord(".status")
    expect("discord", "Workspace:")
    discord(".gitignore is wrong")
    expect("discord", "echo: .gitignore is wrong")
    inbox["discord"].put(None)  # the connection breaks and is resumed
    until(lambda: any(isinstance(n, tuple) and n[0] == "discord" and n[1]["op"] == 6 for n in notes))
    resume = next(n[1] for n in notes if isinstance(n, tuple) and n[0] == "discord" and n[1]["op"] == 6)
    assert resume["d"]["session_id"] == "ds" and resume["d"]["seq"] >= 5, resume
    discord("back")
    expect("discord", "echo: back #6")
    discord(".new")
    expect("discord", "new conversation")
    discord("fresh")
    expect("discord", "echo: fresh #2")
    discord("CHOOSE")
    expect("discord", "Which?\n1: red\n2: blue")
    discord("2")
    expect("discord", "blue")
    # If Discord does not resume, a new connection takes its place.
    count = sum(isinstance(n, tuple) and n[0] == "discord" and n[1]["op"] == 2 for n in notes)
    refused.append(True)
    inbox["discord"].put(None)
    until(lambda: sum(isinstance(n, tuple) and n[0] == "discord" and n[1]["op"] == 2 for n in notes) > count, 25)
    discord("new line")
    expect("discord", "echo: new line")


def check_slack():
    slack("who", user="UNO")
    slack("x", bot_id="B")
    slack("a &lt;b&gt; &amp; c")
    expect("slack", "echo: a &lt;b&gt; &amp; c #2", "D1")
    slack("<@UBOT> in a channel", type="app_mention", channel_type="channel", channel="C9")
    expect("slack", "echo: in a channel #2", "C9")
    # Links as they were typed. What Slack repeats counts once, but it does count.
    slack("see <https://x.org/a?b=1&amp;c=2> <http://x.org|x.org> <mailto:a@x.org|a@x.org> <#C1|general>", event_id="one", again=1)
    expect("slack", "echo: see https://x.org/a?b=1&amp;c=2 x.org a@x.org &lt;#C1|general&gt; #4", "D1")
    slack("again", event_id="one", again=2)
    slack("last")
    expect("slack", "echo: last #6", "D1")
    until(lambda: any(isinstance(n, tuple) and n[0] == "slack" and n[1].get("envelope_id") for n in notes))


def check_matrix():
    member = {"type": "m.room.member", "state_key": "@bot:x"}
    inbox["matrix"].put({"invite": {"!bad:x": {"invite_state": {"events": [{**member, "sender": "@evil:x"}]}},
                                    "!room:x": {"invite_state": {"events": [{**member, "sender": "@me:x"}]}}}})
    matrix("who", user="@evil:x")
    matrix("hello")
    expect("matrix", "echo: hello #2", "!room:x")
    assert "joined !room:x" in notes and "joined !bad:x" not in notes


server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
server.daemon_threads = True
server.handle_error = lambda *_: None  # the bot cut the connection
BASE = f"http://127.0.0.1:{server.server_port}"
threading.Thread(target=server.serve_forever, daemon=True).start()
settings = {
    "folder": WORK,
    "folders": {"other": WORK + "/sub"},
    "options": ["--base-url", BASE + "/v1", "--no-sandbox"],
    "telegram": {"url": BASE + "/telegram", "token": "123:telegram-secret", "users": [5_000_000_001]},
    "discord": {"url": BASE + "/discord", "token": "discord-secret", "users": ["42"]},
    "slack": {"url": BASE + "/slack", "app_token": "xapp-secret", "token": "xoxb-secret", "users": ["UME"]},
    "matrix": {"url": BASE + "/matrix", "token": "matrix-secret", "users": ["@me:x"]},
}
os.makedirs(HOME + "/.config/openvoid", exist_ok=True)
with open(HOME + "/.config/openvoid/gateway.json", "w", opener=lambda p, f: os.open(p, f, 0o600)) as file:
    json.dump(settings, file)
log = open(HOME + "/gateway.log", "w+")
environment = {"HOME": HOME, "PATH": "/usr/bin:/bin", "OPENVOID_MODEL": "fake-model"}
gateway = subprocess.Popen([PROGRAM, "gateway"], cwd=HOME, env=environment, stdin=subprocess.DEVNULL, stderr=log)
failed = []


def has_websockets():
    """Whether the libcurl of this system knows ws. If not, OpenVoid has to say so."""
    import ctypes
    curl = ctypes.CDLL("libcurl.so.4")
    curl.curl_easy_init.restype = ctypes.c_void_p
    handle = ctypes.c_void_p(curl.curl_easy_init())
    return curl.curl_easy_setopt(handle, 10318, ctypes.c_char_p(b"ws")) == 0  # CURLOPT_PROTOCOLS_STR


WEBSOCKETS = has_websockets()


def run(check):
    try:
        check()
    except Exception as problem:  # noqa: BLE001 - all of them are reported
        failed.append(f"{check.__name__}: {problem!r}")


try:
    checks = [threading.Thread(target=run, args=(c,)) for c in ((check_telegram, check_discord, check_slack, check_matrix) if WEBSOCKETS else (check_telegram, check_matrix))]
    [c.start() for c in checks]
    [c.join() for c in checks]
    run(check_schedule)
    # After a restart a chat goes on where it was.
    gateway.send_signal(signal.SIGTERM)
    if gateway.wait(5) != 0:
        failed.append(f"exit code {gateway.returncode}")
    run(make_due)
    gateway = subprocess.Popen([PROGRAM, "gateway"], cwd=HOME, env=environment, stdin=subprocess.DEVNULL, stderr=log)
    inbox["matrix"].put({})
    time.sleep(1)
    run(lambda: (matrix("later"), expect("matrix", "echo: later #4")))
    run(check_due)
finally:
    gateway.terminate()
    gateway.wait(5)
log.seek(0)
text = log.read()
for secret in ("telegram-secret", "discord-secret", "xoxb-secret", "xapp-secret", "matrix-secret"):
    if secret in text:
        failed.append(secret + " is in the log")
for wanted in ("the user id is 666", "the user id is @evil:x"):
    if wanted not in text:
        failed.append(wanted + " is not in the log")
if not WEBSOCKETS and text.count("built without WebSockets") < 2:
    failed.append("the log does not explain why Discord and Slack do not work")
for name, left in sent.items():
    while not left.empty():
        failed.append(f"{name}: unexpected {left.get()}")
failed += [n for n in notes if isinstance(n, str) and n.startswith("unexpected")]
if failed:
    print("\n".join(failed), text, sep="\n--- log\n")
    sys.exit(1)
