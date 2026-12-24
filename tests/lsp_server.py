# A language server for tests: every line with BUG is an error, with MAYBE a warning.
import json, sys

mode, asked = sys.argv[1], 0

def read():
    length = 0
    while True:
        line = sys.stdin.buffer.readline()
        if not line:
            sys.exit()
        if line == b"\r\n":
            return json.loads(sys.stdin.buffer.read(length))
        if line.lower().startswith(b"content-length:"):
            length = int(line.split(b":")[1])

def send(message):
    data = json.dumps({"jsonrpc": "2.0", **message}).encode()
    sys.stdout.buffer.write(b"Content-Length: %d\r\nContent-Type: x\r\n\r\n" % len(data) + data)
    sys.stdout.buffer.flush()

def report(uri, text, version):
    found = [{"range": {"start": {"line": i, "character": 0}}, "severity": 1 if "BUG" in line else 2, "message": f"bad\n{line}\x1b"}
             for i, line in enumerate(text.split("\n")) if "BUG" in line or "MAYBE" in line]
    message = {"uri": uri, "diagnostics": found}
    if mode == "exact":
        message["version"] = version
    send({"method": "textDocument/publishDiagnostics", "params": message})

while True:
    message = read()
    method, params = message.get("method"), message.get("params")
    if method == "initialize":
        send({"id": 9, "method": "workspace/configuration", "params": {"items": [{}, {}]}})
        assert read()["result"] == [None, None]
        send({"id": message["id"], "result": {}})
    elif method in ("textDocument/didOpen", "textDocument/didChange"):
        if mode == "dies":
            sys.exit(1)
        document = params["textDocument"]
        text = document["text"] if "text" in document else params["contentChanges"][0]["text"]
        if mode == "vague":
            report(document["uri"], "", 0) # first an empty answer, as some do
        else:
            report(document["uri"], "BUG old", document["version"] - 1)
        report("file:///elsewhere", "BUG", 1)
        report(document["uri"].replace("/a", "/%61"), text, document["version"])
