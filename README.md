# OpenVoid

A terminal AI agent harness written in [Odin](https://odin-lang.org). It sends
your prompt to an OpenAI-compatible chat API, streams the answer, and lets the
model read, list and write files and run commands in the current directory.

Status: first milestone, a small working skeleton. See [Status](#status).

## Build

You need Linux, Odin (developed with `dev-2026-10`), libcurl 7.85 or newer with
its development files, zlib, and `setsid` from util-linux.

```sh
./build.sh build        # writes build/openvoid
./build.sh test
./build.sh run --help   # builds, then runs with the given arguments
```

## Use

```sh
openvoid                              # interactive; /exit or Ctrl-D quits
openvoid run "what does build.sh do?" # one prompt, then exit
```

| Option | Meaning |
| --- | --- |
| `--model <name>` | model to use |
| `--base-url <url>` | API base URL, including `/v1` |
| `-y`, `--yes` | allow file writes and commands without asking |
| `-h`, `--help` | show help |
| `--version` | show the version |

Ctrl-C stops the current reply or command. The answer goes to stdout and
everything else to stderr. Exit codes: 0 success, 1 failure, 2 bad arguments or
settings, 130 interrupted.

## Settings

Later sources override earlier ones:

1. Defaults: `http://127.0.0.1:8080/v1`, model `local-model`, no API key
2. `~/.config/openvoid/config.json`
3. `OPENVOID_BASE_URL`, `OPENVOID_MODEL`, `OPENVOID_API_KEY`
4. Options

```json
{
	"base_url": "http://127.0.0.1:8080/v1",
	"model": "local-model",
	"api_key": "optional"
}
```

There is no option for the key, because other users can see command lines. The
key is replaced with `[redacted]` in tool results, server errors and
transcripts, and is removed from the environment of commands.

## Tools and permissions

| Tool | Asks first | Limits |
| --- | --- | --- |
| `read_file` | no | first 64 KiB, text only |
| `list_dir` | no | first 500 entries |
| `write_file` | yes | |
| `run_command` | yes | first 32 KiB of output, 120 seconds |

The workspace is the directory you start in. File tools refuse any path that
leaves it, also through `..` or symlinks. Without a terminal to ask on, writes
and commands are refused unless you pass `--yes`.

**`run_command` is not sandboxed.** An approved command runs with your full
rights and can reach files outside the workspace, so with `--yes` the model can
too. The model can read every file in the workspace without asking, and what it
reads is sent to the configured API.

## Transcripts

Each run appends to its own JSONL file in `~/.local/share/openvoid/sessions/`,
readable only by you. Transcripts contain prompts, answers and tool results.
Nothing deletes them.

## Status

Works: everything above.

Missing or limited:

- No MCP support, only a planned interface: [docs/mcp.md](docs/mcp.md).
- One provider type: OpenAI-compatible streaming chat completions.
- A conversation is never shortened, so a long session can exceed the model's
  context and fail. Transcripts cannot be resumed.
- A prompt gets at most 16 model turns.
- The prompt has basic terminal line editing only, and no history.
- `write_file` replaces whole files and does not write atomically.
- Linux only.
