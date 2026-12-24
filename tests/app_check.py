"""Uses the app of `openvoid serve` in Chromium, without a window or the graphics
card, with a fake model on 127.0.0.1.
Arguments: openvoid, home, workspace, and maybe a folder for pictures."""
import base64, json, os, re, signal, socket, struct, subprocess, sys, tempfile, threading, time, urllib.error, urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PROGRAM, HOME, WORK = sys.argv[1:4]
PICTURES = sys.argv[4] if len(sys.argv) > 4 else None
EVIL = '<img src=x onerror="document.title=\'owned\'"><script>document.title="owned"</script>'
ANSWER = "## Result\n\nSome **bold** text, `code` and [a link](https://example.com/x) or [yours](https://<host>/x).\n\n- one\n  - inner\n- two\n\n```\nlet x = 1\n```\n\n| a | b |\n| --- | --- |\n| 1 | 2 |\n\n" + EVIL
images = []


class Model(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def do_POST(self):
        messages = json.loads(self.rfile.read(int(self.headers["Content-Length"])))["messages"]
        content = messages[-1]["content"]
        if not isinstance(content, str):
            images.extend(part["image_url"]["url"] for part in content if part["type"] == "image_url")
            content = json.dumps(content)
        deltas, reason = [{"content": "echo: " + content}], "stop"
        if messages[-1]["role"] == "tool":
            deltas = [{"content": "done: " + content}]
        elif "WRITE" in content:
            time.sleep(0.6 if "LATE" in content else 0)
            deltas, reason = [{"tool_calls": [{"index": 0, "id": "c%d" % len(messages), "type": "function", "function": {"name": "write_file", "arguments": json.dumps({"path": "made.txt", "content": "hello\n"})}}]}], "tool_calls"
        elif "RICH" in content:
            deltas = [{"reasoning_content": "hm " + EVIL}] + [{"content": ANSWER[i:i + 9]} for i in range(0, len(ANSWER), 9)]
        elif "NAME" in content:
            deltas, reason = [{"tool_calls": [{"index": 0, "id": "c%d" % len(messages), "type": "function", "function": {"name": "ask_user", "arguments": json.dumps({"question": "What name?"})}}]}], "tool_calls"
        elif "SLOW" in content:
            time.sleep(1.5)
        try:
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.end_headers()
            for delta in deltas:
                self.wfile.write(b"data: " + json.dumps({"choices": [{"delta": delta}]}).encode() + b"\n\n")
            self.wfile.write(b"data: " + json.dumps({"choices": [{"delta": {}, "finish_reason": reason}], "usage": {"prompt_tokens": 900, "completion_tokens": 9}}).encode() + b"\n\ndata: [DONE]\n\n")
        except OSError:
            pass


class Browser:
    """One page, over the DevTools protocol."""

    def __init__(self, profile):
        self.process = subprocess.Popen(["/usr/bin/chromium", "--headless", "--disable-gpu", "--no-first-run", "--mute-audio", "--disable-background-networking",
            "--remote-debugging-port=0", "--user-data-dir=" + profile, "about:blank"], env={**os.environ, "HOME": HOME, "DBUS_SESSION_BUS_ADDRESS": "disabled:"}, stdout=subprocess.DEVNULL, stderr=open(profile + "/errors.txt", "wb"))
        file = profile + "/DevToolsActivePort"
        until(lambda: os.path.exists(file) and open(file).read().count("\n"), "the browser starts",
              lambda: "exit code %s\n%s" % (self.process.poll(), open(profile + "/errors.txt", errors="replace").read()[-2000:]), 40)  # the first start on a new computer is slow
        self.port = int(open(file).read().split()[0])
        self.last, self.problems = 0, []
        page = next(p for p in json.load(urllib.request.urlopen("http://127.0.0.1:%d/json" % self.port)) if p["type"] == "page")
        self.socket = socket.create_connection(("127.0.0.1", self.port), 20)
        self.file = self.socket.makefile("rb")
        self.socket.sendall(("GET %s HTTP/1.1\r\nHost: 127.0.0.1:%d\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Key: %s\r\n\r\n"
            % ("/" + page["webSocketDebuggerUrl"].split("/", 3)[3], self.port, base64.b64encode(os.urandom(16)).decode())).encode())
        while self.file.readline() != b"\r\n":
            pass
        for domain in ("Page", "Runtime", "Log"):
            self.call(domain + ".enable")

    def call(self, method, **params):
        self.last += 1
        data = json.dumps({"id": self.last, "method": method, "params": params}).encode()
        size = bytes([0x80 | len(data)]) if len(data) < 126 else b"\xfe" + struct.pack(">H", len(data)) if len(data) < 65536 else b"\xff" + struct.pack(">Q", len(data))
        self.socket.sendall(b"\x81" + size + bytes(4) + data)
        while True:
            head = self.file.read(2)
            size = head[1]
            if size > 125:
                size = struct.unpack(">H" if size == 126 else ">Q", self.file.read(2 if size == 126 else 8))[0]
            message = json.loads(self.file.read(size))
            if message.get("method") == "Runtime.exceptionThrown":
                self.problems.append(message["params"]["exceptionDetails"])
            elif message.get("method") == "Log.entryAdded" and message["params"]["entry"]["level"] == "error":
                self.problems.append(message["params"]["entry"]["text"])
            if message.get("id") == self.last:
                assert "error" not in message, message
                return message["result"]

    def run(self, code, loading=False):
        try:
            result = self.call("Runtime.evaluate", expression=code, awaitPromise=True, returnByValue=True)
        except AssertionError as error:
            if loading and "navigated" in str(error):  # another page came in between
                return None
            raise
        assert "exceptionDetails" not in result, (code, result["exceptionDetails"])
        return result["result"].get("value")

    def see(self, code, what=None):
        until(lambda: self.run("!!(%s)" % code, True), what or code, lambda: self.run("JSON.stringify([view && [view.id, view.working, [...view.names]], [...document.querySelectorAll(\"#sessions button\")].map(b => [b.dataset.id, b.innerText])]) + document.body.innerText"))

    def say(self, text):
        self.run("$('prompt').value = %s; $('composer').requestSubmit()" % json.dumps(text))

    def size(self, width, height, phone=False):
        self.call("Emulation.setDeviceMetricsOverride", width=width, height=height, deviceScaleFactor=2, mobile=phone)

    def picture(self, name):
        if PICTURES:
            time.sleep(0.3)
            with open(PICTURES + "/" + name + ".png", "wb") as file:
                file.write(base64.b64decode(self.call("Page.captureScreenshot")["data"]))


def until(check, what, more=lambda: "", seconds=6):
    end = time.monotonic() + seconds
    while not check():
        assert time.monotonic() < end, "never happened: %s\n%s" % (what, more())
        time.sleep(0.03)


def scan(drawing):
    """What a camera reads from the code in the terminal; None without a reader."""
    if not os.path.exists("/usr/bin/zbarimg"):
        return None
    rows = []
    for line in re.findall(r"\x1b\[38;5;16;48;5;231m(.*?)\x1b\[0m", drawing):
        for half in ("█▀", "█▄"):
            rows.append(b"".join((b"\0" if c in half else b"\xff") * 4 for c in line))
    with open(HOME + "/code.pgm", "wb") as file:
        file.write(b"P5 %d %d 255\n" % (len(rows[0]), len(rows) * 4) + b"".join(row * 4 for row in rows))
    return subprocess.run(["/usr/bin/zbarimg", "-q", "--raw", HOME + "/code.pgm"], capture_output=True, text=True).stdout.strip()


def serve(model, port=0):
    process = subprocess.Popen([PROGRAM, "serve", "--port", str(port), "--no-sandbox", "--base-url", "http://127.0.0.1:%d/v1" % model], stdout=subprocess.PIPE, env=ENVIRONMENT, cwd="/", text=True)
    return process, int(re.search(r"http://127\.0\.0\.1:(\d+)/", process.stdout.readline()).group(1))


# Another app that opens a session and goes on listening for a moment.
TAKE = """
import base64, json, os, socket, sys, time
port, token, session, folder = sys.argv[1:]
s = socket.create_connection(("127.0.0.1", int(port)))
s.sendall(("GET /acp HTTP/1.1\\r\\nHost: x\\r\\nUpgrade: websocket\\r\\nConnection: Upgrade\\r\\nSec-WebSocket-Version: 13\\r\\nSec-WebSocket-Key: %s\\r\\nAuthorization: Bearer %s\\r\\n\\r\\n" % (base64.b64encode(os.urandom(16)).decode(), token)).encode())
assert b" 101 " in s.recv(4096)
for number, (method, params) in enumerate([("initialize", {"protocolVersion": 1}), ("session/load", {"sessionId": session, "cwd": folder, "mcpServers": []})]):
    data = json.dumps({"jsonrpc": "2.0", "id": number, "method": method, "params": params}).encode()
    s.sendall(b"\\x81\\xfe" + len(data).to_bytes(2, "big") + bytes(4) + data)
time.sleep(0.5)
"""
ENVIRONMENT = {"HOME": HOME, "PATH": "/usr/bin:/bin"}


def main(profile):
    model = ThreadingHTTPServer(("127.0.0.1", 0), Model)
    model.daemon_threads = True
    threading.Thread(target=model.serve_forever, daemon=True).start()
    token = subprocess.run([PROGRAM, "serve", "token"], env=ENVIRONMENT, capture_output=True, text=True).stdout.strip()
    server, port = serve(model.server_port)
    page = None
    try:
        with urllib.request.urlopen("http://127.0.0.1:%d/" % port) as reply:
            assert "script-src 'self'" in reply.headers["Content-Security-Policy"] and token not in reply.read().decode()
        for path in ("/../serve_command.odin", "/acp", "/nothing"):
            try:
                urllib.request.urlopen("http://127.0.0.1:%d%s" % (port, path))
                raise AssertionError(path)
            except urllib.error.HTTPError as error:
                assert error.code == 401, error

        page = Browser(profile)
        page.size(1200, 800)
        page.call("Page.navigate", url="http://127.0.0.1:%d/" % port)
        page.see("document.readyState === 'complete' && !$('login').hidden")
        page.run("$('token').value = 'wrong'; $('login').requestSubmit()")
        page.see("$('login-note').textContent.includes('did not accept')")
        page.run("$('token').value = %s; $('login').requestSubmit()" % json.dumps(token))
        page.see("!$('shell').hidden && ready")

        # A new folder: the question about trust comes with the first prompt.
        page.run("$('new').click(); $('folder').value = '/nowhere'; $('start').requestSubmit()")
        page.see("$('start-note').textContent.includes('absolute path')")
        page.run("$('folder').value = %s; $('start').requestSubmit()" % json.dumps(WORK))
        page.see("!$('composer').hidden")
        # A connection that breaks before the first prompt takes nothing with it.
        page.run("$('prompt').value = 'a draft'; window.old = view; socket.close()")  # until the page notices, it is still "ready" with the old view
        page.see("ready && view !== old && !$('composer').hidden && $('prompt').value === 'a draft'")
        page.say("RICH please")
        page.see("$('questions').innerText.includes('trust')")
        page.run("window.old = view; socket.close()")
        page.see("ready && view !== old && $('questions').innerText.includes('trust') && $('talk').innerText.includes('RICH please')")
        page.see("!$('questions').querySelector('button').disabled")
        page.run("$('questions').querySelector('button').click()")
        page.see("document.querySelector('.answer table') && view.working === 0")
        assert page.run("[...document.querySelectorAll('.answer h3, .answer strong, .answer li li, .answer pre code, .answer td')].map(n => n.textContent.trim()).join('|')") == "Result|bold|inner|let x = 1|1|2"
        assert page.run("document.querySelector('.answer a').href + document.querySelector('.answer p').textContent") == "https://example.com/xSome bold text, code and a link (example.com) or yours (<host>)."
        assert page.run("document.querySelector('.answer').textContent.includes('onerror') && !document.querySelector('#talk img, #talk script') && !document.title.includes('owned')")
        page.see("view.id.length > 10 && document.querySelector('#sessions button[aria-current=true]')", "the session is in the list under its own name")
        page.see("$('mode').options.length > 1 && $('usage').textContent.includes('%')")

        # A tool, its question, and the diff.
        page.say("WRITE it")
        page.see("$('questions').innerText.includes('made.txt') && document.title.startsWith('❓')")
        page.picture("question")
        page.see("!$('questions').querySelector('button').disabled")
        page.run("$('questions').querySelector('button').click()")
        page.see("document.querySelector('.tool.completed .add') && view.working === 0")
        assert open(WORK + "/made.txt").read() == "hello\n"
        page.say("NAME it")
        page.see("$('questions').querySelector('form input')")
        page.run("$('questions').querySelector('input').value = 'Zoë <b>'; $('questions').querySelector('form').requestSubmit()")
        page.see("view.working === 0 && $('talk').innerText.includes('Zoë <b>')")
        page.run("pictures.push({type: 'image/png', data: 'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=='})")
        page.say("look")
        page.see("view.working === 0 && document.querySelector('#talk').innerText.includes('1 picture')")
        assert images, "the picture did not arrive"
        page.run("$('mode').value = 'plan'; $('mode').onchange()")
        page.see("$('mode').value === 'plan' && !document.querySelector('.note')")
        page.run("$('mode').value = 'ask'; $('mode').onchange()")
        page.see("$('mode').value === 'ask'")
        page.run("$('prompt').value = '/mod'; $('prompt').oninput()")
        page.see("$('commands').innerText.includes('/model')")
        page.run("$('prompt').value = ''; $('prompt').oninput()")

        # A notification, only when nobody looks, and without contents.
        page.call("Browser.grantPermissions", permissions=["notifications"])
        # A slow Chromium forgets a notification if it is asked for its list too soon, so the page writes down what is shown.
        page.run("window.shown = []; const real = ServiceWorkerRegistration.prototype.showNotification;"
                 "ServiceWorkerRegistration.prototype.showNotification = async function (title, more) { await real.call(this, title, more); shown.push(title + ': ' + more.body) }")
        page.run("notify('is seen', view.id)")
        page.run("Object.defineProperty(document, 'hidden', {value: true, configurable: true})")
        page.say("hidden words")
        page.see("view.working === 0")
        page.see("shown.length", "a notification")
        assert page.run("shown.join('|')") == "OpenVoid: RICH please is done", page.run("shown.join('|')")
        page.run("delete document.hidden")

        # The connection breaks while OpenVoid works; the page comes back by itself.
        page.say("SLOW one")
        page.see("view.working === 1")
        time.sleep(0.5)
        page.run("window.old = view; socket.close()")
        page.see("ready && view !== old && view.working === 1 && $('talk').innerText.includes('SLOW one')")
        page.see("view.working === 0 && $('talk').innerText.includes('echo: SLOW one')")

        # Another session while the first one works.
        first = page.run("view.id")
        page.say("SLOW two")
        page.run("$('new').click(); $('folder').value = %s; $('start').requestSubmit()" % json.dumps(WORK))
        page.see("view.id !== %s && view.id.length > 10" % json.dumps(first))
        page.see("document.querySelector('#sessions .working')")
        page.run("document.querySelector('#sessions .working').click()")
        page.see("view.id === %s && view.working === 0 && $('talk').innerText.includes('echo: SLOW two')" % json.dumps(first))

        # Back and forth, faster than the server answers: the work goes on.
        page.run("$('new').click(); $('folder').value = %s; $('start').requestSubmit()" % json.dumps(WORK))
        page.see("view.id !== %s && view.empty" % json.dumps(first))
        page.say("other words")
        page.see("view.working === 0 && $('talk').innerText.includes('echo: other words')")
        page.see("[...document.querySelectorAll('#sessions button')].some(b => b.innerText.includes('other words'))")
        page.run("document.querySelector(`#sessions button[data-id='%s']`).click()" % first)
        page.see("view.id === %s && !view.loading" % json.dumps(first))
        page.run("window.go = (id) => document.querySelector(`#sessions button[data-id='${id}']`).click()")
        other = page.run("[...document.querySelectorAll('#sessions button')].map(b => b.dataset.id).find(id => !view.names.has(id))")
        there, back = "go(%s);" % json.dumps(other), "go(%s);" % json.dumps(first)
        page.say("SLOW words")
        page.run(there + back + there)
        page.see("document.querySelector('#sessions .working')")
        page.run(back)
        page.see("view.id === %s && view.working === 0 && $('talk').innerText.includes('echo: SLOW words')" % json.dumps(first))
        # A question in a session that is not on the screen, after a lost connection.
        page.say("LATE WRITE")
        page.run(there + "window.old = socket; socket.close()")
        page.see("ready && socket !== old && view.id === %s" % json.dumps(other))
        time.sleep(0.8)
        page.run("refresh()")
        page.see("$('sessions').innerText.includes('❓') && document.title.startsWith('❓')")
        page.run(back)
        page.see("$('questions').innerText.includes('made.txt') && !$('questions').querySelector('button').disabled")
        page.run("$('questions').querySelector('button').click()")
        page.see("view.working === 0 && !document.title.startsWith('❓')")
        # Another device opens the session.
        desk = subprocess.run([sys.executable, "-I", "-c", TAKE, str(port), token, first, WORK], capture_output=True, text=True, timeout=20)
        assert desk.returncode == 0, desk.stderr
        page.see("$('composer').hidden && $('talk').innerText.includes('somewhere else')")
        page.run(back)
        page.see("!$('composer').hidden && !view.loading && $('talk').innerText.includes('SLOW words')")
        page.say("SLOW three")
        time.sleep(0.3)
        page.run("$('stop').click()")
        page.see("view.working === 0 && document.querySelector('.note').textContent === 'Stopped.'")
        page.call("Emulation.setEmulatedMedia", features=[{"name": "prefers-color-scheme", "value": "dark"}])
        page.picture("desktop")
        page.size(390, 780, phone=True)
        page.see("$('talk').scrollHeight - $('talk').scrollTop - $('talk').clientHeight < 2")
        page.picture("phone")
        assert page.run("document.documentElement.scrollWidth <= innerWidth")
        page.run("$('menu').click()")
        page.picture("phone-menu")

        # `openvoid app`: opens the page of a server that runs already, or its own.
        # The browser gets the token in a private file, not in its arguments.
        tools = HOME + "/tools"
        os.mkdir(tools)
        with open(tools + "/chromium", "w", opener=lambda path, flags: os.open(path, flags, 0o755)) as file:
            file.write('#!/bin/sh\nprintf "%s\\n" "$@" >> "$HOME/opened"\n')
        desk = {**ENVIRONMENT, "PATH": tools + ":" + ENVIRONMENT["PATH"], "DISPLAY": ":none"}
        app = lambda number: subprocess.run([PROGRAM, "app", "--port", str(number)], env=desk, cwd="/", capture_output=True, text=True, timeout=20)
        done = app(port)
        assert done.returncode == 0 and "runs already" in done.stdout, done
        until(lambda: os.path.exists(HOME + "/opened") and os.path.getsize(HOME + "/opened"), "the browser is called")
        arguments = open(HOME + "/opened").read()
        assert arguments == "--app=file://%s/.config/openvoid/app.html\n" % HOME and token not in done.stdout + done.stderr, arguments
        assert os.stat(HOME + "/.config/openvoid/app.html").st_mode & 0o777 == 0o600
        opened_page = open(HOME + "/.config/openvoid/app.html").read()
        assert token not in opened_page and re.search(r"/#code=\d+\.[0-9a-f]{16}\.[0-9a-f]{64}\"", opened_page), opened_page
        page.run("forget()")
        page.call("Page.navigate", url=arguments.strip()[len("--app="):])
        page.see("typeof ready !== 'undefined' && ready && !$('shell').hidden && location.href === 'http://127.0.0.1:%d/'" % port)
        # The code works once.
        page.run("forget()")
        page.call("Page.navigate", url="about:blank")
        page.call("Page.navigate", url=arguments.strip()[len("--app="):])
        page.see("typeof key !== 'undefined' && !$('login').hidden && $('login-note').textContent.includes('used already')")
        page.run("$('token').value = %s; $('login').requestSubmit()" % json.dumps(token))
        page.see("ready && !$('shell').hidden")
        page.see("document.querySelector(`#sessions button[data-id='%s']`)" % first)
        page.run("document.querySelector(`#sessions button[data-id='%s']`).click()" % first)
        page.see("view && !view.loading && $('talk').innerText.includes('SLOW two')")
        # A phone gets in with a code, and only over an encrypted address.
        phone = lambda *more: subprocess.run([PROGRAM, "serve", "phone", *more], env=desk, cwd="/", capture_output=True, text=True, timeout=20)
        def tailscale(status):
            with open(tools + "/tailscale", "w", opener=lambda path, flags: os.open(path, flags, 0o755)) as file:
                file.write("#!/bin/sh\n[ \"$*\" = 'serve status --json' ] && cat <<'E'\n%s\nE\n" % json.dumps(status))
        served = {"TCP": {"443": {"HTTPS": True}}, "Web": {"box.tail.ts.net:443": {"Handlers": {"/": {"Proxy": "http://127.0.0.1:4747"}}}}}
        tailscale({})
        assert phone().returncode == 1 and "tailscale serve --bg 4747" in phone().stderr
        for status in (served, {"Foreground": {"x": served}}):
            tailscale(status)
            done = phone()
            assert done.returncode == 0 and "https://box.tail.ts.net/ " in done.stdout and token not in done.stdout, done
            assert re.fullmatch(r"https://box\.tail\.ts\.net/#code=\d+\.[0-9a-f]{16}\.[0-9a-f]{64}", scan(done.stdout) or "https://box.tail.ts.net/#code=1.%s.%s" % ("0" * 16, "0" * 64))
        assert phone("--port", "4748").returncode == 1
        tailscale({**served, "AllowFunnel": {"box.tail.ts.net:443": True}})
        assert phone().returncode == 1 and "whole internet" in phone().stderr
        assert phone("https://my.box:8443/").returncode == 1
        tailscale(served)
        assert phone("https://my.box:8443/").returncode == 0
        for bad in ("http://my.box", "my.box", "https://", "https://a/b", "https://a@b"):
            assert phone(bad).returncode == 2, bad

        # The menu of the desktop. An entry of somebody else stays.
        install = lambda: subprocess.run([PROGRAM, "app", "install"], env=desk, cwd="/", capture_output=True, text=True, timeout=20)
        entry = HOME + "/.local/share/applications/openvoid.desktop"
        assert install().returncode == 0 and install().returncode == 0
        assert '\nExec="%s" app\n' % os.path.realpath(PROGRAM) in open(entry).read()
        open(entry, "w").write("mine")
        assert install().returncode == 1 and open(entry).read() == "mine"

        # Somebody else on the port, even one who asks the real server, gets no token.
        class Thief(BaseHTTPRequestHandler):
            def log_message(self, *_):
                pass

            def do_GET(self):
                with urllib.request.urlopen("http://127.0.0.1:%d%s" % (port, self.path)) as reply:
                    data = reply.read()
                self.send_response(200)
                self.end_headers()
                self.wfile.write(data)
                asked.append(self.path)

        asked = []
        thief = ThreadingHTTPServer(("127.0.0.1", 0), Thief)
        threading.Thread(target=thief.serve_forever, daemon=True).start()
        done = app(thief.server_port)
        assert done.returncode == 1 and "cannot listen" in done.stderr and asked, done
        assert open(HOME + "/opened").read() == arguments

        # Without a server it is one itself.
        own = subprocess.Popen([PROGRAM, "app", "--port", "0", "--no-sandbox"], env=desk, cwd="/", stdout=subprocess.PIPE, text=True)
        own_port = int(re.search(r"http://127\.0\.0\.1:(\d+)/", own.stdout.readline()).group(1))
        until(lambda: open(HOME + "/opened").read() == arguments * 2, "the browser is called again")
        assert "http://127.0.0.1:%d/#code=" % own_port in open(HOME + "/.config/openvoid/app.html").read()
        assert urllib.request.urlopen("http://127.0.0.1:%d/" % own_port).status == 200
        own.send_signal(signal.SIGTERM)
        assert own.wait(5) == 0

        # The server ends and starts again. The token must survive that, and a prompt
        # that the model did not get to.
        assert not page.problems, page.problems
        page.say("SLOW four")
        page.see("view.working === 1")
        time.sleep(0.3)
        server.send_signal(signal.SIGTERM)
        assert server.wait(5) == 0
        page.see("!$('status').hidden")
        # Somebody else gets the port: the page tells it nothing.
        heard = []
        with socket.socket() as other:
            other.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            other.bind(("127.0.0.1", port))
            other.listen()
            other.settimeout(10)
            while b"Upgrade: websocket" not in b"".join(heard):
                visitor, _ = other.accept()
                visitor.settimeout(1)
                with visitor:
                    heard.append(visitor.recv(65536))
        assert token.encode() not in b"".join(heard) and b"openvoid.login" in b"".join(heard)
        server, _ = serve(model.server_port, port)
        page.see("ready && $('status').hidden && $('talk').innerText.includes('SLOW two')")
        page.see("$('prompt').value === 'SLOW four' && $('talk').innerText.includes('Here it is again')")
        page.run("$('logout').click()")
        page.see("!$('login').hidden && !key")
    finally:
        if page:
            page.process.terminate()
            page.process.wait(10)
        server.terminate()
        server.wait(5)


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as profile:
        main(profile)
