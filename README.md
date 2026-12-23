# OpenVoid

A terminal AI agent harness written in [Odin](https://odin-lang.org). It sends
your prompt to an OpenAI-compatible chat API or to Claude, streams the answer,
and lets the model read, list and write files and run commands in the current
directory.

Status: an early version, a small working skeleton. See [Status](#status).

## Build

You need Linux, Odin (developed with `dev-2026-10`), libcurl 7.85 or newer with
its development files, zlib, and `setsid` from util-linux. To sandbox commands
you also need [bubblewrap](https://github.com/containers/bubblewrap), and the
tests need it as well as Python 3.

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
| `--provider <name>` | `openai` (any compatible server, the default) or `anthropic` |
| `--model <name>` | model to use |
| `--base-url <url>` | API base URL of `openai`, including `/v1` |
| `--anthropic-base-url <url>` | API base URL of `anthropic`, without `/v1` |
| `-y`, `--yes` | allow file writes and commands without asking, with [exceptions](#tools-and-permissions) |
| `--trust` | trust this folder for this session, without asking |
| `--no-network` | cut commands off from the network |
| `--no-sandbox` | run commands with your full rights |
| `-h`, `--help` | show help |
| `--version` | show the version |

Ctrl-C stops the current reply or command. The answer goes to stdout and
everything else to stderr. Exit codes: 0 success, 1 failure, 2 bad arguments or
settings, 130 interrupted.

## Trust

The first time you start OpenVoid in a folder, it asks whether you trust it.
Until you say yes, it reads nothing there and contacts no model. The answer
covers all subfolders and is remembered, except for very broad folders such as
your home directory and `/tmp`.

```sh
openvoid trust list
openvoid trust remove <path>
```

Without a terminal, OpenVoid refuses to run in a folder you do not trust, unless
you pass `--trust`. `--yes` does not trust a folder.

## Claude

```sh
openvoid auth login anthropic   # asks for the API key without showing it
openvoid --provider anthropic
openvoid auth logout anthropic  # deletes the stored key
```

The key is stored in `~/.config/openvoid/credentials.json`, readable only by
you. `ANTHROPIC_API_KEY` overrides the stored key.

After each model turn, OpenVoid shows the tokens used:

```
[tokens] input 5212 (5000 from cache, 200 written to cache), output 345
```

The system prompt, the tools and the conversation so far are cached for five
minutes after their last use, which makes long sessions cheaper. Very short
prompts are not cached.

If the API is overloaded or a rate limit is reached, OpenVoid retries up to four
times and waits as long as the server asks, but at most two minutes.

## Settings

Later sources override earlier ones: defaults, then
`~/.config/openvoid/config.json`, then environment variables, then options.
Each provider has its own settings:

| In `config.json` | Variable | Default |
| --- | --- | --- |
| `provider` | `OPENVOID_PROVIDER` | `openai` |
| `base_url` | `OPENVOID_BASE_URL` | `http://127.0.0.1:8080/v1` |
| `model` | `OPENVOID_MODEL` | `local-model` |
| `api_key` | `OPENVOID_API_KEY` | none |
| `anthropic_base_url` | `OPENVOID_ANTHROPIC_BASE_URL` | `https://api.anthropic.com` |
| `anthropic_model` | `OPENVOID_ANTHROPIC_MODEL` | `claude-opus-5-6` |
| not allowed | `ANTHROPIC_API_KEY` | the stored key |

`--model` applies to the provider in use. `base_url` never applies to
`anthropic`, so the Anthropic key only goes to `anthropic_base_url`. That URL
must use HTTPS unless it is on this computer.

There is no option for a key, because other users can see command lines. Keys
are replaced with `[redacted]` in tool results, server errors and transcripts,
and are removed from the environment of commands.

## Tools and permissions

| Tool | Asks first | Limits |
| --- | --- | --- |
| `read_file` | no | first 64 KiB, text only |
| `list_dir` | no | first 500 entries |
| `write_file` | yes | |
| `run_command` | yes | first 32 KiB of output, 120 seconds |

The workspace is the directory you start in. File tools refuse any path that
leaves it, also through `..` or symlinks. They also refuse `~/.ssh`, `~/.gnupg`,
`~/.aws` and `~/.config/openvoid`, even inside the workspace. Without a terminal
to ask on, writes and commands are refused unless you pass `--yes`.

Commands run in a sandbox: they can change only the workspace and a private
`/tmp`, and cannot see the rest of your home directory. The network stays on
unless you pass `--no-network`. If bubblewrap does not work, OpenVoid says so and
asks before every command.

Some things need your approval even with `--yes`: commands that look clearly
destructive, such as `sudo` or `git push --force`, reading `.env` files, and
writing in `.git` with `write_file`.

None of this makes a hostile model safe. It can read every other file in the
workspace without asking, and what it reads is sent to the configured API.
[SECURITY.md](SECURITY.md) says what each layer does and does not stop.

## Transcripts

Each run appends to its own JSONL file in `~/.local/share/openvoid/sessions/`,
readable only by you. Transcripts contain prompts, answers and tool results.
Nothing deletes them.

## Status

Works: everything above.

Missing or limited:

- No MCP support, only a planned interface: [docs/mcp.md](docs/mcp.md).
- The Anthropic provider is tested against a local fake server only, not yet
  against the real API.
- Claude's effort and thinking settings are the model's defaults. A reply is
  limited to 64,000 tokens; a longer one ends in an error.
- Token counts are shown for `anthropic` only.
- A conversation is never shortened, so a long session can exceed the model's
  context and fail. Transcripts cannot be resumed.
- A prompt gets at most 16 model turns.
- The prompt has basic terminal line editing only, and no history.
- `write_file` replaces whole files and does not write atomically.
- Linux only.
