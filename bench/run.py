#!/usr/bin/env python3
"""Runs the same tasks with OpenVoid and OpenCode on the same model.

usage: bench/run.py [--harness openvoid,opencode] [--task easy|hard|all|a,b] [--runs N]
                    [--url http://127.0.0.1:8080/v1] --model NAME [--out DIR]
OPENVOID_BIN chooses another OpenVoid program than build/openvoid.
BENCH_API_KEY optionally authenticates the proxy to the upstream server. It is
read from the environment, never passed to either harness or written to logs.

Both talk to the model through a counting proxy, so requests and tokens are
measured the same way. Each run gets a fresh workspace and a fresh home.
OpenCode runs inside bubblewrap, because it has no sandbox of its own; checks
run in one without network. One run at a time: a local model has one slot.
"""
import argparse
import http.client
import http.server
import json
import os
import pathlib
import shutil
import signal
import subprocess
import tempfile
import threading
import time
import urllib.parse

from tasks import TASKS

ROOT = pathlib.Path(__file__).resolve().parent.parent
TIMEOUT = 600
HARD_TIMEOUT = 1200


class Counter:
    def __init__(self, url):
        self.target = urllib.parse.urlsplit(url)
        self.lock = threading.Lock()
        self.reset()

    def reset(self):
        with self.lock:
            self.calls = []

    def enter(self):
        """One request. A request that outlives its run stays with that run."""
        call = {"start": time.monotonic(), "first": None, "last": None, "end": None, "chunks": 0, "bytes": 0, "usage": {}}
        with self.lock:
            self.calls.append(call)
        return call

    def totals(self, now):
        """Counts, the seconds with at least one request open, and one line per request."""
        with self.lock:
            calls = [dict(call) for call in self.calls]
        done = [call["usage"] for call in calls if call["end"] is not None and call["usage"]]
        busy, until = 0.0, 0.0
        for call in calls:
            start, end = max(call["start"], until), min(call["end"] or now, now)
            busy += max(end - start, 0.0)
            until = max(until, end)
        begin = calls[0]["start"] if calls else now
        lines = [{key: None if call[key] is None else round(call[key] - begin, 2) for key in ("start", "first", "last", "end")}
                 | {"chunks": call["chunks"], "bytes": call["bytes"], "output": call["usage"].get("completion_tokens")} for call in calls]
        return dict(
            requests=len(done), unfinished=sum(call["end"] is None or not call["usage"] for call in calls),
            input=sum(usage.get("prompt_tokens", 0) for usage in done),
            cached=sum((usage.get("prompt_tokens_details") or {}).get("cached_tokens", 0) for usage in done),
            output=sum(usage.get("completion_tokens", 0) for usage in done)), busy, lines


def says_something(data):
    """Whether an event of the stream has more than an empty piece."""
    try:
        delta = json.loads(data)["choices"][0]["delta"]
    except (ValueError, LookupError, TypeError):
        return False
    return any(delta.get(key) for key in ("content", "reasoning_content", "tool_calls"))


def upstream_connection(target):
    connection = http.client.HTTPSConnection if target.scheme == "https" else http.client.HTTPConnection
    return connection(target.hostname, target.port, timeout=TIMEOUT)


def start_proxy(counter, api_key=None):
    class Handler(http.server.BaseHTTPRequestHandler):
        def log_message(self, *_):
            pass

        def do_POST(self):
            body = self.rfile.read(int(self.headers.get("Content-Length", 0)))
            try:
                request = json.loads(body)
                if request.get("stream"):
                    request["stream_options"] = {"include_usage": True}
                body = json.dumps(request).encode()
            except ValueError:
                pass
            call = counter.enter()
            target = counter.target
            connection = upstream_connection(target)
            headers = {"Content-Type": "application/json", "User-Agent": self.headers.get("User-Agent", "bench")}
            if api_key:
                headers["Authorization"] = "Bearer " + api_key
            try:
                connection.request("POST", target.path + self.path, body, headers)
                reply = connection.getresponse()
                self.send_response(reply.status)
                self.send_header("Content-Type", reply.getheader("Content-Type", "application/json"))
                self.send_header("Connection", "close")
                self.end_headers()
                for line in reply:
                    self.wfile.write(line)
                    self.wfile.flush()
                    text = line.strip().removeprefix(b"data: ")
                    call["bytes"] += len(line)
                    if says_something(text):
                        call["last"] = time.monotonic()
                        call["first"] = call["first"] or call["last"]
                        call["chunks"] += 1
                    if b'"usage"' in text:
                        try:
                            call["usage"] = json.loads(text).get("usage") or call["usage"]
                        except ValueError:
                            pass
            except OSError:
                pass
            finally:
                connection.close()
                call["end"] = time.monotonic()
                self.close_connection = True

    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    return "http://127.0.0.1:%d" % server.server_port


def boxed(home, writable, command, network=True):
    """The command in a sandbox that hides the real home directory."""
    real_home = os.path.expanduser("~")
    prefix = ["bwrap", "--unshare-all", "--die-with-parent", "--ro-bind", "/", "/", "--dev", "/dev", "--proc", "/proc",
              "--tmpfs", "/run", "--tmpfs", "/tmp", "--tmpfs", real_home]
    if os.path.realpath("/etc/resolv.conf").startswith("/run/"):
        prefix += ["--ro-bind", os.path.realpath("/etc/resolv.conf"), os.path.realpath("/etc/resolv.conf")]
    if network:
        prefix += ["--share-net"]
    for tool in ("opencode", "node"):
        path = shutil.which(tool)
        if path and os.path.realpath(path).startswith(real_home):
            install = str(pathlib.Path(os.path.realpath(path)).parent)
            prefix += ["--ro-bind", install, install]
    for path in writable:
        prefix += ["--bind", path, path]
    return prefix + ["--chdir", writable[0], "--"] + command


def environment(home):
    paths = {str(pathlib.Path(os.path.realpath(shutil.which(t))).parent) for t in ("opencode", "node") if shutil.which(t)}
    return {"HOME": home, "PATH": ":".join(["/usr/bin", "/bin", *sorted(paths)]), "TERM": "dumb", "LANG": "C.UTF-8"}


def openvoid(prompt, workspace, home, url, model):
    command = [os.environ.get("OPENVOID_BIN", str(ROOT / "build/openvoid")), "--trust", "--yes", "--base-url", url, "--model", model, "run", prompt]
    return command, environment(home)


def opencode(prompt, workspace, home, url, model):
    config = pathlib.Path(home, ".config/opencode")
    config.mkdir(parents=True)
    (config / "opencode.json").write_text(json.dumps({
        "autoupdate": False,
        "model": "local/" + model,
        "small_model": "local/" + model,
        "providers": {"local": {
            "name": "Local",
            "package": "@opencode/ai/providers/openai-compatible",
            "settings": {"baseURL": url, "apiKey": "none"},
            "models": {model: {"name": model}},
        }},
    }))
    command = [os.path.realpath(shutil.which("opencode")), "run", "--standalone", "--auto", "--model", "local/" + model, prompt]
    return boxed(home, [workspace, home], command), environment(home)


def measure(harness, name, url, model, counter, logs, number):
    task = TASKS[name]
    base = pathlib.Path(tempfile.mkdtemp(prefix="%s-%s-" % (harness, name), dir=logs))
    workspace, home = base / "work", base / "home"
    home.mkdir()
    for path, text in task["files"].items():
        target = workspace / path
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(text)
    subprocess.run("git init -q && git add -A && git -c user.name=b -c user.email=b@b commit -qm start", shell=True, cwd=workspace, check=True)

    command, env = {"openvoid": openvoid, "opencode": opencode}[harness](task["prompt"], str(workspace), str(home), url, model)
    counter.reset()
    started = time.monotonic()
    timed_out = False
    with open(base / "log.txt", "wb") as log:
        process = subprocess.Popen(command, cwd=workspace, env=env, stdin=subprocess.DEVNULL, stdout=log, stderr=log, start_new_session=True)
        try:
            process.wait(HARD_TIMEOUT if task["hard"] else TIMEOUT)
        except subprocess.TimeoutExpired:
            timed_out = True
            os.killpg(process.pid, signal.SIGKILL)
            process.wait()
    ended = time.monotonic()
    seconds = ended - started
    totals, busy, calls = counter.totals(ended)
    (base / "requests.jsonl").write_text("".join(json.dumps(call) + "\n" for call in calls))

    checked = base / "check"
    shutil.copytree(workspace, checked, symlinks=True)
    for path, text in task["hidden"].items():
        (checked / path).parent.mkdir(parents=True, exist_ok=True)
        (checked / path).write_text(text)
    with open(base / "check.txt", "wb") as log:
        try:
            solved = subprocess.run(boxed(str(home), [str(checked)], ["/bin/sh", "-c", task["check"]], network=False),
                                    env=environment(str(home)), stdin=subprocess.DEVNULL, stdout=log, stderr=log, timeout=60).returncode == 0
        except subprocess.TimeoutExpired:
            solved = False
    return dict(harness=harness, task=name, run=number, solved=solved, timed_out=timed_out, exit=process.returncode, seconds=round(seconds, 1),
                overhead=round(seconds - busy, 2), **totals, log=str(base))


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--harness", default="openvoid,opencode")
    parser.add_argument("--task", default="easy", help="names, or easy, hard or all")
    parser.add_argument("--runs", type=int, default=1)
    parser.add_argument("--url", default="http://127.0.0.1:8080/v1")
    parser.add_argument("--model", required=True)
    parser.add_argument("--out", default=str(ROOT / "build/bench"))
    args = parser.parse_args()
    names = [name for name, task in TASKS.items() if args.task == "all" or args.task == ("hard" if task["hard"] else "easy")] or args.task.split(",")
    out = pathlib.Path(args.out)
    out.mkdir(parents=True, exist_ok=True)
    counter = Counter(args.url)
    url = start_proxy(counter, os.environ.get("BENCH_API_KEY"))
    results = []
    with open(out / "results.jsonl", "a") as log:
        for number in range(args.runs):
            for name in names:
                harnesses = args.harness.split(",")
                for harness in harnesses if number % 2 == 0 else reversed(harnesses):
                    result = measure(harness, name, url, args.model, counter, out, number)
                    results.append(result)
                    log.write(json.dumps(result) + "\n")
                    log.flush()
                    print("%-9s %-14s %-6s %6.1f s  %3d requests  in %7d (%7d cached)  out %6d  overhead %5.2f s" % (
                        harness, name, "ok" if result["solved"] else "FAILED", result["seconds"], result["requests"], result["input"],
                        result["cached"], result["output"], result["overhead"]), flush=True)
    for harness in args.harness.split(","):
        mine = [r for r in results if r["harness"] == harness]
        print("%-9s solved %d of %d, %.0f s, %d requests, input %d (%d not cached), output %d" % (
            harness, sum(r["solved"] for r in mine), len(mine), sum(r["seconds"] for r in mine), sum(r["requests"] for r in mine),
            sum(r["input"] for r in mine), sum(r["input"] - r["cached"] for r in mine), sum(r["output"] for r in mine)))


if __name__ == "__main__":
    main()
