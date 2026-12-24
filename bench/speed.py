#!/usr/bin/env python3
"""How much time and memory OpenVoid itself takes, without a real model.
Run ./build.sh first. Takes about 10 seconds. Linux only."""
import json, os, pty, signal, statistics, subprocess, sys, tempfile, threading, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PROGRAM = os.path.abspath(sys.argv[1] if len(sys.argv) > 1 else os.path.dirname(__file__) + "/../build/openvoid")
TURNS = 200


class Model(BaseHTTPRequestHandler):
    """Asks for a file TURNS times if the prompt is "many", and else answers at once."""

    def log_message(self, *_):
        pass

    def do_POST(self):
        self.server.first = self.server.first or time.perf_counter()
        messages = json.loads(self.rfile.read(int(self.headers["Content-Length"])))["messages"]
        done = sum(message["role"] == "tool" for message in messages)
        more = messages[1]["content"].startswith("many") and done < TURNS
        delta, reason = {"content": "end"}, "stop"
        if more:
            call = {"name": "read_file", "arguments": json.dumps({"path": "%d.txt" % (done % 7)})}
            delta, reason = {"tool_calls": [{"index": 0, "id": "c%d" % done, "type": "function", "function": call}]}, "tool_calls"
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.end_headers()
        for choice in ({"delta": delta}, {"delta": {}, "finish_reason": reason}):
            self.wfile.write(b"data: " + json.dumps({"choices": [choice]}).encode() + b"\n\n")
        self.wfile.write(b"data: [DONE]\n\n")


def main(home):
    model = ThreadingHTTPServer(("127.0.0.1", 0), Model)
    model.daemon_threads, model.first = True, None
    threading.Thread(target=model.serve_forever, daemon=True).start()
    work = home + "/work"
    os.mkdir(work)
    for i in range(7):
        with open(work + "/%d.txt" % i, "w") as file:
            file.write("line\n" * 100)
    environment = {"HOME": home, "PATH": "/usr/bin:/bin", "TERM": "xterm-256color"}
    options = ["--trust", "--base-url", "http://127.0.0.1:%d/v1" % model.server_port]

    def run(prompt):
        model.first, start = None, time.perf_counter()
        subprocess.run([PROGRAM, "run", "--yes", "--max-turns", "500", *options, prompt], env=environment, cwd=work, check=True, capture_output=True)
        return model.first - start, time.perf_counter() - start

    print("start to the first request: %.1f ms (median of 20)" % (1000 * statistics.median(run("go")[0] for _ in range(20))))
    first, whole = run("many")
    print("a turn with a tool call:    %.1f ms, the fake model included" % (1000 * (whole - first) / TURNS))

    child, terminal = pty.fork()
    if child == 0:
        os.chdir(work)
        os.execve(PROGRAM, [PROGRAM, *options], environment)

    def drain():
        try:
            while os.read(terminal, 65536):
                pass
        except OSError:
            pass

    threading.Thread(target=drain, daemon=True).start()
    ticks = lambda: sum(map(int, open("/proc/%d/stat" % child).read().rsplit(")", 1)[1].split()[11:13]))
    time.sleep(2)
    before = ticks()
    time.sleep(5)
    memory = next(int(line.split()[1]) for line in open("/proc/%d/smaps_rollup" % child) if line.startswith("Pss:"))
    print("idle in full screen:        %.1f MiB, %d ms of processor time in 5 s" % (memory / 1024, (ticks() - before) * 1000 // os.sysconf("SC_CLK_TCK")))
    os.kill(child, signal.SIGKILL)
    os.waitpid(child, 0)


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as home:
        main(home)
