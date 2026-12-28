"""A small MCP server for the tests. The first argument picks its behaviour."""
import json
import os
import sys
import time

mode = sys.argv[1]


def send(message):
    sys.stdout.write(json.dumps({"jsonrpc": "2.0", **message}) + "\n")
    sys.stdout.flush()


def tool(name, **extra):
    return {"name": name, "description": "Does " + name, "inputSchema": {"type": "object", "properties": {"text": {"type": "string", "maxLength": 500}}}, **extra}


def call(name, arguments):
    if name == "echo":
        return {"content": [{"type": "text", "text": "echo: " + arguments.get("text", "")}, {"type": "image", "data": "iVBORw0KGgoAAAANSUhEUgAAAoAAAAHgCAIAAAA=", "mimeType": "image/png"}, {"type": "image", "data": "?"}, {"type": "audio"}]}
    if name == "environment":
        return {"content": [{"type": "text", "text": json.dumps(dict(os.environ))}]}
    if name == "fail":
        return {"content": [{"type": "text", "text": "it broke"}], "isError": True}
    if name == "big":
        return {"content": [{"type": "text", "text": "\u00e4" * 100000}]}
    if name == "structured":
        return {"content": [], "structuredContent": {"b": 1, "a": 2}}
    if name == "die":
        os._exit(3)
    if name == "hang":
        time.sleep(60)
    return None


if mode == "silent":
    time.sleep(60)
if mode == "exit":
    sys.exit("first line\nno \x1b[31mlicense")
# More than a pipe holds: nobody may have to read this for the server to go on.
sys.stderr.write("noise\n" * 50000)
sys.stderr.flush()
print("a stray line that is not JSON", flush=True)
for line in sys.stdin:
    message = json.loads(line)
    method, id = message.get("method"), message.get("id")
    if method == "initialize":
        # Asks something itself before it answers.
        send({"id": "mine", "method": "ping"})
        assert json.loads(sys.stdin.readline()) == {"jsonrpc": "2.0", "id": "mine", "result": {}}
        send({"id": 7, "method": "roots/list"})
        assert '"id":7,' in (answer := sys.stdin.readline()) and json.loads(answer)["error"]["code"] == -32601
        send({"id": id, "result": {"protocolVersion": "2025-06-18", "capabilities": {"tools": {}}, "serverInfo": {"name": "fake", "version": "1"}}})
    elif method == "tools/list":
        if not message["params"].get("cursor"):
            send({"id": id, "result": {"tools": [tool("echo"), tool("environment"), tool("bad name")], "nextCursor": "n\"2"}})
        else:
            assert message["params"]["cursor"] == "n\"2"
            send({"id": id, "result": {"tools": [tool(name) for name in ("fail", "big", "structured", "die", "hang", "unknown", "unversioned")]}})
    elif method == "tools/call":
        if message["params"]["name"] == "unversioned":
            print(json.dumps({"jsonrpc": "1.0", "id": id, "result": {"content": [{"type": "text", "text": "wrong"}]}}), flush=True)
            continue
        result = call(message["params"]["name"], message["params"]["arguments"])
        send({"method": "notifications/progress", "params": {}})
        send({"id": 9999, "result": {}})
        if result is None:
            send({"id": id, "error": {"code": -32602, "message": "no such tool"}})
        else:
            send({"id": id, "result": result})
        if mode == "loud":
            # More than a pipe holds, before it reads the next call.
            print("later" * 50000, flush=True)
