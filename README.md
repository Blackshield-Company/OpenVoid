<p align="center">
  <img src="docs/images/banner.png" alt="OpenVoid: an AI coding agent for your terminal, written in Odin" width="100%">
</p>

<p align="center">
  <a href="#quick-start">Quick start</a> ·
  <a href="#what-it-does">What it does</a> ·
  <a href="#manual">Manual</a> ·
  <a href="SECURITY.md">Security</a> ·
  <a href="docs/ROADMAP.md">Roadmap</a> ·
  <a href="LICENSE">MIT license</a>
</p>

OpenVoid is an AI coding agent that runs on your computer. You say what you want; the
model reads your project, changes files and runs commands, and you approve what
matters. It works with a model on your own machine, with any service that has an
OpenAI-compatible API, and with Claude. It is one program written in
[Odin](https://odin-lang.org), without Node or Python at run time.

![OpenVoid in the terminal: it found a bug, shows the change and asks before making it](docs/images/terminal.png)

It is young: it works and has more than 200 automatic tests, but some parts have
[not been tried for real yet](#status). Linux only.

## Quick start

**1. Get it.** Download the program for 64-bit x86 Linux from the
[latest release](https://github.com/synthalorian/OpenVoid/releases/latest), then:

```sh
tar xzf openvoid-*-linux-x86_64.tar.gz
install -Dm755 openvoid-*/openvoid ~/.local/bin/openvoid   # if that folder is in your PATH
```

It needs glibc 2.34 and libcurl 7.85 or newer, such as in Debian 12, Ubuntu 24.04 or
Fedora. [bubblewrap](https://github.com/containers/bubblewrap) is strongly recommended:
it keeps commands in a sandbox.

<details><summary>Or build it yourself</summary>

You need [Odin](https://odin-lang.org/docs/install/) (developed with `dev-2026-10`),
libcurl 7.85 or newer and zlib with their development files, and `setsid` from
util-linux.

```sh
git clone https://github.com/synthalorian/OpenVoid
cd OpenVoid
./build.sh build
install -Dm755 build/openvoid ~/.local/bin/openvoid
```

</details>

**2. Choose a model.** Pick one:

| You have | Do this |
| --- | --- |
| llama.cpp on port 8080 | nothing, OpenVoid finds it |
| Ollama | `openvoid --base-url http://127.0.0.1:11434/v1` |
| a key for Claude | `openvoid auth login anthropic`, then `openvoid --provider anthropic` |
| another OpenAI-compatible service | put `base_url`, `model` and `api_key` in `~/.config/openvoid/config.json`, see [models](docs/models.md) |

Without a `model` in the settings OpenVoid takes the first one that the server lists.
Choose one that can call tools. `openvoid doctor` checks that all is well.

**3. Start it in a project.**

```sh
cd my-project
openvoid
```

Say what you want, for example "the test in test_orbit.py fails, find the bug and fix
it". `/help` lists the commands, Shift-Tab switches to plan mode, Esc stops, and
`/undo` takes the last changes to files back.

## What it does

- **Works in your project**: reads, searches and edits files, runs commands in the
  foreground and background, reads web pages, and looks at pictures
- **Asks first**: changes and commands need your yes, with [rules](docs/permissions.md)
  for what may go through. Commands run in a sandbox that hides your home directory
- **Uses the model you like**: [several models](docs/models.md), switching in a session,
  and a fallback when a server fails
- **Remembers**: sessions that you can resume, fork and rewind, and notes for a project
- **Can be extended**: [MCP servers](docs/mcp.md), skills, own commands,
  [agents](docs/agents.md), [hooks](docs/hooks.md), [bundles](docs/bundles.md) and
  [language servers](docs/language-servers.md)
- **Goes where you are**: [a page for browser and phone](docs/apps.md),
  [editors](docs/editors.md), [chats](docs/gateway.md) and [scripts](docs/scripts.md)

![OpenVoid in the browser: a session with a change that waits for an answer](docs/images/app.png)

<p align="center"><img src="docs/images/phone.png" alt="The same page in the size of a phone" width="300"></p>

The pictures show real sessions with a local model, in a small demo project. The one in the size of a phone was made in a browser on a computer.

# Manual

## Use

```sh
openvoid                              # full screen; /exit or Ctrl-D quits
openvoid run "what does build.sh do?" # one prompt, then exit
git diff | openvoid run -             # reads the prompt from standard input
openvoid --continue                   # goes on with the latest session here
```

| Option | Meaning |
| --- | --- |
| `--provider <name>` | `openai` (any compatible server, the default) or `anthropic` |
| `--model <name>` | model to use |
| `--base-url <url>` | API base URL of `openai`, including `/v1` |
| `--anthropic-base-url <url>` | API base URL of `anthropic`, without `/v1` |
| `-y`, `--yes` | allow file writes and commands without asking, with [exceptions](#tools-and-permissions) |
| `--accept-edits` | change files without asking, but ask before commands |
| `--full-access` | any file and any command, without asking, see [below](#full-access) |
| `--allow <rule>`, `--deny <rule>` | [rules](docs/permissions.md) for this session, such as `run_command:git log*` |
| `-c`, `--continue` | go on with the latest session in this folder |
| `--resume <id>` | go on with another one, by id or name; `openvoid sessions` lists them |
| `--fork` | with one of these: go on in a copy of the session |
| `--output <format>` | what `run` prints: `text`, `json` or `stream-json`, see [scripts](docs/scripts.md) |
| `--plan` | start in plan mode: change nothing, run nothing |
| `--effort <level>` | how hard the model works: `low`, `medium`, `high`, `xhigh` or `max` |
| `--max-turns <n>` | model turns per prompt, 100 by default |
| `--context-tokens <n>` | size of the model's context |
| `--plain` | line by line instead of full screen |
| `--trust` | trust this folder for this session, without asking |
| `--no-network` | cut commands off from the network, and read no web pages |
| `--no-mcp` | start no [MCP servers](docs/mcp.md) |
| `--no-sandbox` | run commands with your full rights |
| `-h`, `--help` | show help |
| `--version` | show the version |

`openvoid doctor` checks the settings, the server and the sandbox.
`openvoid completion fish > ~/.config/fish/completions/openvoid.fish` lets the shell
complete options; for bash or zsh, put `source <(openvoid completion bash)`, or `zsh`,
into `~/.bashrc` or `~/.zshrc`.

With `run`, the answer goes to stdout and everything else to stderr. Exit codes:
0 success, 1 failure, 2 bad arguments or settings, 130 interrupted.

### Keys

| Key | Meaning |
| --- | --- |
| Enter | send; while OpenVoid works, the prompt waits for its turn |
| Alt-Enter, or `\` and Enter | new line |
| Esc, Ctrl-C | stop the reply or command; prompts that waited come back for editing |
| Shift-Tab | from asking to accepting edits to plan mode, and back |
| `/`, `@` | a menu of commands or files: Up, Down, Tab takes, Enter takes and sends a command, Esc closes |
| Ctrl-R | search your earlier prompts |
| Ctrl-G | write the prompt in `$EDITOR` |
| Ctrl-V | the same as `/paste`; Ctrl-Shift-V pastes text |
| Ctrl-O | show everything: thoughts, whole results and changes |
| Page Up, Page Down, wheel | scroll |
| Mouse | drag to select and copy; two clicks take a word, three a paragraph |
| Up, Down | move between lines, then through earlier prompts of this folder |
| Ctrl-D, Ctrl-Z | quit, suspend |

A question is answered with `y` and Enter, or with `a` for "always" where that is
offered. Keys that you press just as it appears
do not count, because they were meant for something else.

[docs/interface.md](docs/interface.md) has more: copying, themes, your own keys and
status line, and notifications.

`--plain`, or a terminal that cannot do more, gives a simple prompt instead. There
only Ctrl-C and a `\` at the end of a line work.

### Commands

| Command | Meaning |
| --- | --- |
| `/plan` | switch plan mode on or off |
| `/edits` | change files without asking, on or off |
| `/undo` | restore the files that the last prompt changed; not what commands did |
| `/model`, `/model <name>` | list the [models](docs/models.md), or take another one |
| `/effort <level>` | the same as `--effort`; `default` leaves it to the model |
| `/compact` | replace the conversation with a summary |
| `/clear` | start a new conversation |
| `/rewind`, `/rewind <number>` | list your prompts, or go back to before one of them |
| `/resume`, `/resume <number>` | list the [sessions](#sessions) of this folder, or switch to one |
| `/fork`, `/name <text>` | go on in a copy of this session, or name it |
| `/export`, `/export <file>` | write the conversation to a Markdown file in the workspace |
| `/usage` | tokens used since the start, by model |
| `/init` | let the model write `AGENTS.md` for this project, or improve it |
| `/review`, `/review <what>` | look for mistakes in what is not committed, or in `main..HEAD`, a file, a commit |
| `/notes`, `/notes add <text>`, `/notes remove <number>` | [notes](#notes) about this project |
| `/copy` | copy the last answer |
| `/theme`, `/theme <name>` | list the colors, or take others |
| `/paste` | show the model the picture in the clipboard, with your next prompt |
| `/loop 10m <text>`, `/loop stop` | repeat a prompt while OpenVoid is open, or end that |
| `/jobs`, `/jobs stop <number>` | list commands in the background, or end one |
| `/skills`, `/mcp` | list skills, your own commands and agents, or MCP servers and their tools |
| `/status`, `/help`, `/exit` | |

`@src/main.odin` in a prompt adds that file or folder. `!git log -3` runs a
command yourself, contained like those of the model, and the model sees the output
with your next prompt.

A Markdown file is a command of your own: `~/.config/openvoid/commands/fix.md`
becomes `/fix`. Projects can have some in `.agents/commands`, `.claude/commands` or
`.opencode/commands`. `$ARGUMENTS` and `$1` to `$9` stand for what you type after
the name. Shell commands inside such a file are not run.

### Pictures

The model sees PNG, JPEG, GIF and WebP pictures, if it can: name one as `@shot.png`,
press Ctrl-V or type `/paste` for the one in the clipboard (needs `wl-paste` or
`xclip`), or let it read one with `read_file`. MCP tools may return pictures too.
`@/tmp/shot.png` and `@~/Pictures/shot.png` also work for pictures outside the
workspace, after a question. At most 3.7 MB and 8000 pixels a side.

If the server does not take pictures, OpenVoid says so and goes on without them.
They are kept in the [session](#sessions). After more than 20 of them the
conversation is summarized, because every request sends all of them again.

## Chats

`openvoid gateway` answers you in Telegram, Discord, Slack and Matrix, with a session
for each chat, and sends itself prompts at the times you set. Only the people you list
can use it.
[docs/gateway.md](docs/gateway.md) explains how to set it up.

## Editors and apps

`openvoid acp` works in Zed and other editors that speak the Agent Client Protocol, see
[docs/editors.md](docs/editors.md). `openvoid app` opens OpenVoid in
a window of its own; `openvoid serve` brings it to the browser, also on your phone, and offers the same to other apps, see
[docs/apps.md](docs/apps.md).

## Worktrees

`openvoid -w login-page` works in a [git worktree](https://git-scm.com/docs/git-worktree)
of its own, on a branch of that name, so that several sessions do not get in each
other's way. It is made if it does not exist, in `.openvoid/worktrees` of the
repository, and stays when OpenVoid ends. Commands can commit there, but not delete
branches or run `git gc`; git then complains about `packed-refs.lock`, also after a commit
that worked. Files that git ignores, such as `.env`, are not
in it. When the branch is merged: `git worktree remove .openvoid/worktrees/login-page`.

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

After each model turn, OpenVoid shows the tokens used, as it does with other
servers that report them:

```
[tokens] input 5212 (5000 from cache, 200 written to cache), output 345
```

The system prompt, the tools and the conversation so far are cached for five
minutes after their last use, which makes long sessions cheaper. Very short
prompts are not cached.

If the API is overloaded or a rate limit is reached, OpenVoid retries up to four
times and waits as long as the server asks, but at most two minutes.

## Instructions and skills

OpenVoid adds two files to the system prompt: `~/.config/openvoid/AGENTS.md`,
and the project's `AGENTS.md` or, without one, `CLAUDE.md`. Each may have 32 KiB.

A skill is a folder with a `SKILL.md`, which starts with a short header:

```markdown
---
description: Prepares a release. Use when asked to release or tag a version.
---
Steps for the model...
```

OpenVoid looks in `~/.config/openvoid/skills`, and in `.agents/skills` and
`.claude/skills` of the project. The folder's name is the skill's name. The model
sees the descriptions and loads a skill when it needs it. `/name` loads one
yourself, with an optional task after it.

[Bundles](docs/bundles.md) are folders with skills, commands, agents, hooks and MCP
servers; `openvoid bundle add` installs one from a folder or a git repository.
[MCP servers](docs/mcp.md), on this computer or behind a URL, bring tools and prompts;
`openvoid mcp login <server>` logs in to those that want it.

[Language servers](docs/language-servers.md) tell the model about errors right after
an edit; `clangd` works without any settings.

[Hooks](docs/hooks.md) run your own commands before or after a tool, or when the
model says that it is done. They can format files, forbid calls, or send the
model back to work while tests fail.

## Long conversations

When a conversation fills 80% of the model's context, OpenVoid replaces it with a
summary that the model writes. Set `context_tokens` to the size your server
really has. The transcript keeps everything.

## Settings

Later sources override earlier ones: defaults, then
`~/.config/openvoid/config.json`, then environment variables, then options.
Each provider has its own settings:

| In `config.json` | Variable | Default |
| --- | --- | --- |
| `provider` | `OPENVOID_PROVIDER` | `openai` |
| `base_url` | `OPENVOID_BASE_URL` | `http://127.0.0.1:8080/v1` |
| `model` | `OPENVOID_MODEL` | the first one that the server lists |
| `api_key` | `OPENVOID_API_KEY` | none |
| `anthropic_base_url` | `OPENVOID_ANTHROPIC_BASE_URL` | `https://api.anthropic.com` |
| `anthropic_model` | `OPENVOID_ANTHROPIC_MODEL` | `claude-opus-5-6` |
| not allowed | `ANTHROPIC_API_KEY` | the stored key |
| `context_tokens` | `OPENVOID_CONTEXT_TOKENS` | 128000, or 200000 with `anthropic` |
| `max_turns` | `OPENVOID_MAX_TURNS` | 100 |
| `search` | none | none, see [web search](docs/web-search.md) |
| `full_access` | only `--full-access` and `--no-full-access` | `false` |

`--model` applies to the provider in use. `base_url` never applies to
`anthropic`, so the Anthropic key only goes to `anthropic_base_url`. That URL
must use HTTPS unless it is on this computer.

An `api_key` in `config.json` only goes to the `base_url` of that file. If a
variable or an option names another server, OpenVoid sends it no key unless
`OPENVOID_API_KEY` is set.

There is no option for a key, because other users can see command lines. Keys
are replaced with `[redacted]` in tool results, server errors and transcripts,
and are removed from the environment of commands.

## Tools and permissions

| Tool | Asks first | Limits |
| --- | --- | --- |
| `read_file` | no | 64 KiB at a time, text only |
| `list_dir` | no | first 500 entries |
| `grep`, `glob` | no | 200 matches; files that `.gitignore` names are left out |
| `edit_file`, `write_file` | yes | |
| `run_command` | yes | first 8 and last 24 KiB of output, 120 seconds unless the model asks for up to 600 |
| `start_command`, `read_command`, `stop_command` | to start | commands in the background, 8 at a time; they end with OpenVoid |
| `web_fetch` | yes | text of a page, 64 KiB at a time, up to 4 MB; no JavaScript |
| `web_search` | yes | ten results; only with a [service you choose](docs/web-search.md) |
| `todo` | no | the list of tasks you see while the model works |
| `ask_user` | | asks you a question with choices; not offered without a terminal |
| `explore` | no | a helper with its own context that can only search and read; up to 4 at the same time |
| `remember` | yes | keeps a [note](#notes) for later sessions |
| `agent` | as its tools do | one of [your own agents](docs/agents.md), with its own context |
| `skill` | no | 64 KiB |
| tools of [MCP servers](docs/mcp.md) | yes, unless you allow them | 64 KiB |

The workspace is the directory you start in. File tools refuse any path that
leaves it, also through `..` or symlinks. They also refuse `~/.ssh`, `~/.gnupg`,
`~/.aws` and `~/.config/openvoid`, even inside the workspace. Without a terminal
to ask on, writes and commands are refused unless you pass `--yes`.

Commands run in a sandbox: they can change only the workspace and a private
`/tmp`, and cannot see the rest of your home directory. The network stays on
unless you pass `--no-network`. If bubblewrap does not work, OpenVoid says so and
asks before every command.

Some things need your approval even with `--yes`: commands that look clearly
destructive, such as `sudo` or `git push --force`, reading `.env` files,
writing in `.git` with `write_file`, and web pages on this computer or in your
own network.

### Full access

`"full_access": true` in `config.json`, or `--full-access` for one session, lifts
these limits. The model can read and change every file your account can, also
OpenVoid's own settings, `.env` files and key folders such as `~/.ssh`. Commands
run without the sandbox, web pages may be on your own network, and nothing asks first. Paths may start with `~/`.

What stays: your own [rules](docs/permissions.md), plan mode, trusting a new folder
once, and a question before a command that would plainly wipe a disk or your whole
home directory. Deleting a folder in it, such as `~/Projects`, does not ask.
`--no-full-access` turns it off for one session. The full-screen view shows
`FULL ACCESS` while it is on. `config.json` must be private: `chmod 600`.

### What this does not stop

None of this makes a hostile model safe. It can read every other file in the
workspace without asking, and what it reads is sent to the configured API.
[SECURITY.md](SECURITY.md) says what each layer does and does not stop.

## Notes

OpenVoid can keep short notes about a project, such as "the tests need the database
running". The model proposes them and you say yes or no, or you write them with
`/notes add`. The model gets them at the start of every session in that folder.

They are in `~/.local/share/openvoid/notes/`, one text file for each folder that you
can edit, and not in the project. For what the whole team should know, use
`AGENTS.md`, which `/init` writes.

## Sessions

Each session has its own JSONL file in `~/.local/share/openvoid/sessions/`,
readable only by you. It contains prompts, answers and tool results. OpenVoid only
adds to it and never deletes it: what `/rewind` and `/clear` take back is no longer
sent to the model, but stays in the file.

```sh
openvoid sessions                 # the latest 20 of this folder
openvoid --resume "login bug"     # by a name from /name, or by id
openvoid --continue --fork        # go on in a copy of the latest one
openvoid export "login bug" > login.md
```

`/rewind` also puts back the files that OpenVoid changed since that prompt, if you
want, and gives you the prompt back for editing. It cannot take back what commands
did, nor edits from before OpenVoid was started.

## Status

Works: everything above.

Missing or limited:

- The Anthropic provider is tested against a local fake server only, not yet
  against the real API.
- Claude shows a summary of its thinking, not all of it. Older models than 4.6 answer
  without thinking.
- Tool calls run one after another, except helpers that only read.
- The gateway for chats is tested against local copies of the four services only, not
  yet against the real ones.
- Logins to MCP servers are tested against a local copy of such a service only.
- `openvoid app`, the page on a real phone, and editors such as Zed have not been tried
  by hand. The page is tested in Chromium at every change.
- Linux only.

[docs/ROADMAP.md](docs/ROADMAP.md) says what comes next.

## Development

```sh
./build.sh test   # needs bubblewrap and Python 3, and Chromium for the page
```

[AGENTS.md](AGENTS.md) explains the layout of the source. [bench](bench/run.py) runs
coding tasks with OpenVoid and OpenCode on the same model.

## License

[MIT](LICENSE)
