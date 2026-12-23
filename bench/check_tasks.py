#!/usr/bin/env python3
"""Checks the hard tasks themselves: the hidden tests must fail on the files as
they are given, and pass with the solution."""
import os
import pathlib
import subprocess
import sys
import tempfile

from tasks import TASKS


def passes(*layers, check):
    with tempfile.TemporaryDirectory() as folder:
        for files in layers:
            for name, text in files.items():
                path = pathlib.Path(folder, name)
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text(text)
        env = {**os.environ, "BENCH_REFERENCE": "1", "PYTHONDONTWRITEBYTECODE": "1"}
        result = subprocess.run(["/bin/sh", "-c", check], cwd=folder, env=env, capture_output=True, text=True, timeout=120)
        return result.returncode == 0, result.stderr


wrong = 0
for name, task in TASKS.items():
    if not task["hard"]:
        continue
    given, _ = passes(task["files"], task["hidden"], check=task["check"])
    solved, output = passes(task["files"], task["solution"], task["hidden"], check=task["check"])
    print("%-10s %s" % (name, "ok" if solved and not given else "WRONG: passes unsolved" if given else "WRONG: the solution fails"))
    if not solved:
        print(output[-3000:])
    wrong += given or not solved
sys.exit(1 if wrong else 0)
