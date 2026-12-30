# Security

OpenVoid lets a language model read files, change them and run commands. This
page says what protects you, and what does not.

## Reporting a problem

Please report a way around these protections in private: "Report a vulnerability" on the
[Security page](https://github.com/Blackshield-Company/OpenVoid/security) of the repository.
Leave real keys and private files out of the report.

## What can go wrong

- **Prompt injection.** Text the model reads (a source file, a web page, the
  output of a command) can contain instructions, and the model may follow them.
  OpenVoid cannot detect this. Assume that anyone who can put text in front of
  the model can make it use every tool you allow.
  The project's `AGENTS.md`, `CLAUDE.md` and skills are such text as well, and the
  model is told to follow them. Trusting a folder includes trusting these.
- **A careless model** deletes or overwrites the wrong thing.
- **A hostile project** contains links, file names or settings made to trick
  the harness.

Your user account, the system, OpenVoid itself and the configured API server are
trusted. The API server sees everything the model sees.

## The layers

| Layer | Stops | Does not stop |
| --- | --- | --- |
| Folder trust | Anything being read, run or sent before you agree | Anything after you agree |
| Approval | Writes and commands you decline | What you approve without reading, or everything in auto mode (`--auto`, `--yes`) |
| File tool rules | Paths outside the workspace, credential stores | Other secrets inside the workspace |
| Command sandbox | Changes outside the workspace, reading your home directory | See [below](#the-command-sandbox) |
| Plan mode | All changes, commands and MCP calls | Reading |
| Destructive command check | Common accidents | Any deliberate attempt |
| Output cleaning | Text that drives your terminal | Text that lies |

### Folder trust

OpenVoid asks before it does anything in a new folder. The answer is kept in
`~/.config/openvoid/trust.json` and covers all subfolders, so do not trust a
folder into which you also unpack downloads. `/`, `/home`, `/tmp`, your home
directory and folders above it are never remembered. `--yes` does not trust a
folder; `--trust` does, for one session.

No file in a project can change the API server, the key, `--yes`, the sandbox or
trust. OpenVoid reads its settings only from your home directory, the
environment and the options. The same goes for MCP servers and hooks.

### File tools

`read_file`, `list_dir`, `grep`, `glob`, `edit_file` and `write_file` run in
OpenVoid itself, not in the sandbox. They resolve links and `..` first, and then refuse everything outside
the workspace. They also refuse `~/.ssh`, `~/.gnupg`, `~/.aws` and
`~/.config/openvoid`, even if the workspace contains them. Reading or
writing `.env` files and writing in `.git` needs your approval, also with `--yes`. `grep` skips `.env`
files and follows no links, and `edit_file` refuses `.env` files.

`explore` starts a helper that cannot write, run commands or use MCP servers.
[Agents](docs/agents.md) from files, also those of a trusted project, have at most the
built-in tools, and each use is approved like one of the main model.
The `skill` tool reads files below a skill's own folder without asking.

### Web pages

`web_fetch` runs in OpenVoid itself, not in the sandbox. An address can carry data
out, so OpenVoid shows it and asks. "Always" covers one site. With `--yes` it does
not ask, so a misled model can send away what it has read. With `--no-network`
the tool is off.

- A redirect is not followed. The model gets the new address and has to ask again.
- Addresses on this computer or in a private network need your approval, also with
  `--yes`. A public name that leads to such an address is refused before anything
  is sent. Behind a proxy, OpenVoid cannot see that and does not check it.
- Only `http` and `https` are allowed. No cookies, keys or logins are sent.

A page can contain instructions for the model. Nothing filters them; the questions
before writes, commands and further pages are what stands in between.

### Notes

A note goes into the system prompt of every later session in that folder. A misled
model could try to plant one, so OpenVoid shows each note and asks, unless you pass
`--yes`. `/notes` shows them all. Known API keys are redacted, other secrets are not.

### Plan mode

In plan mode, OpenVoid refuses every write, every command and every MCP call,
whatever the model tries. Reading still works, and still sends what it reads. Web
pages still need your approval, unless auto mode is on underneath, as with
`--plan --auto` or `/plan` in auto mode.

### MCP servers

Servers run outside the sandbox with your full rights, and only you can add them.
OpenVoid asks before each call unless you put the tool in `allow` or pass `--yes`.
A server can put text in front of the model, both in its answers and in the
descriptions of its tools. OpenVoid's own API keys are not in its environment, and
values from `env` that look like keys are redacted from what the model sees, and so
are all `headers` of servers behind a URL. Those get whatever the model sends them.

`openvoid mcp login` uses OAuth with PKCE. The tokens are in
`~/.config/openvoid/mcp-logins.json`, readable only by you, and go only to the
address that you logged in to. The browser's answer must carry a secret of that one
login, and comes in on 127.0.0.1. Addresses for a login need `https://`; a server on
the web cannot send OpenVoid to one on your computer without it.

### Bundles

`openvoid bundle add` shows what a [bundle](docs/bundles.md) contains and asks. After
that, its hooks and MCP servers count as yours. Nobody checks them for you.

Other secrets in the workspace are read without asking.

### The command sandbox

Commands run in [bubblewrap](https://github.com/containers/bubblewrap):

- The workspace is writable. `/tmp` is private and empty for each command. The
  rest of the system is read-only.
- Your home directory outside the workspace is hidden, and so are the credential
  stores listed above and `/run` with its sockets. Your own skills and your bundles
  can be read, without their `.env` files and `mcp.json`.
- Other processes are invisible, and a command leaves none behind. One that the
  model starts in the background runs until it ends, is stopped, or OpenVoid ends.
- Variables that look like secrets are removed, by name (`TOKEN`, `KEY`, ...) or
  because they are a URL with a password.
- Abstract Unix sockets of other programs, such as that of the X server, are out
  of reach. This needs Linux 6.12; on older kernels OpenVoid warns you.

What a sandboxed command can still do:

- **Use the network**, including services on this computer and in your local
  network. It can send away everything it can read. `--no-network` prevents that.
- **Read files outside your home directory** that your account may read, such as
  other disks and `/etc`.
- **Read `.env` files and change `.git`** in the workspace. The questions of the
  file tools do not apply to commands.
- **Change the history of the repository** in a [worktree](README.md#worktrees), which
  shares it with your first checkout. Commands there can write objects, branches and
  their logs. The rest of `.git` is read-only: hooks, settings, submodules.
- **Leave a trap in the workspace**: a git hook, a build script, a changed
  dependency. It runs with your full rights when you use it later, outside the
  sandbox. Look at the changes before you run them.
- **Fill the disk** or use all memory and processors until the timeout.
- **Exploit a bug in the kernel.** This is a sandbox, not a virtual machine.

If the workspace is your home directory or a folder above it, the sandbox hides
only the credential stores. Commands can then still change files that other
programs run, such as `~/.bashrc`, and so get out of the sandbox later. Start
OpenVoid in a project instead.

Without a working bubblewrap, OpenVoid says so and asks before every command,
also with `--yes`. With `--no-sandbox`, commands have your full rights, and only
OpenVoid's own API keys are removed from their environment.

### Auto mode

`auto` in `config.json`, `--auto`, `--yes`, `/auto`, Shift-Tab and the mode menu of an
app or editor turn off the ordinary questions. What this document says about `--yes`
holds for all of them. A project cannot turn it on, and neither can the model, as long
as commands run in the sandbox. OpenVoid refuses `auto` in a `config.json` that others
can write. The network stays on, so a command can send away what is in the workspace,
and an MCP tool can do whatever its server can. Chats do not take it from `config.json`.

### Full access

`full_access` in `config.json` and `--full-access` turn off the file tool rules,
the approvals, the command sandbox and most of the destructive command check. A
project cannot turn it on, and neither can the model: no tool may write OpenVoid's
settings, and the sandbox hides them. This does not hold with `--no-sandbox`, nor
for hooks and MCP servers, which run outside the sandbox. OpenVoid refuses
`full_access` in a `config.json` that others can write. Then the model, and
whoever gets text in front of it through a web page, a file or an MCP server, can
do whatever your account can: read your keys and send them away, change your
shell's startup files, or add MCP servers and hooks for the next start. It can
also change its own rules.

Folder trust, plan mode and your rules still hold for its tools, and a command
that plainly wipes a disk or your whole home directory still asks. That check only
reads the text of the command: `rm -rf ~/Projects`, `chmod -R` or a script that
deletes things run without a question. Links in a project that lead out of it are
still not followed when OpenVoid reads instructions and skills at the start.
OpenVoid still redacts its own API keys from what the model sees. Use it on a
computer you have backups of.

### Language servers

They start without a question after an edit, in the sandbox if commands have one.
Only `clangd` does so by itself; a server that you add may run code of the project,
see [language servers](docs/language-servers.md).

### Rules

[Rules](docs/permissions.md) allow, ask for or forbid uses of tools. They come from
your own file and options only, never from a project. A rule cannot allow what
always needs a question: destructive commands, `.env` files, `.git`, and commands
without a sandbox. A pattern that allows commands never covers a chain of them.

A rule that forbids something is a safety net like the check below: a command can
do in another way what a rule forbids, and `grep` can read what `read_file` may
not.

### Destructive commands

Commands that look clearly destructive need your approval, also with `--yes`:
recursive deletion of the root or home directory, `sudo` and similar, `dd` to a
device, `mkfs`, `chmod -R` on the home directory, running code straight from the
network, and git pushes that force or delete.
Without a terminal they are refused. The same holds for a command such as
`rm -rf "$DIR"/*`, which would delete everything if `DIR` were empty, unless the
command line sets or tests the variable itself.

This compares patterns. Variables, `$'...'` and git aliases inside the command line
are followed, but a script, an encoded command or an alias from elsewhere gets past
it, so it is a safety net against accidents and not a boundary.

### Terminal output and keys

Control sequences are removed from model text and tool output. In questions they
are shown as visible codes instead, so that you see what you approve. Keys that
you press before a question or within a moment after it do not answer it, and a
paste never does.

API keys are replaced with `[redacted]` in tool results, server errors and
transcripts. That does not catch an encoded key. Transcripts are not encrypted
and contain everything else the model saw. The same holds for
`~/.local/share/openvoid/history.jsonl`, which has the prompts you typed.

What you select with the mouse goes to the clipboard, which every program of your
desktop can read. The model cannot write to it.

### Chats

`openvoid gateway` lets in the user ids you list, as the service reports them. So your
account there is a key to this computer: whoever takes it over can give prompts, say
yes to questions and run commands with `!`, inside the same sandbox and rules as in
the terminal. Protect it with two-factor login. The service, and in a group all its
members, can read everything OpenVoid writes there, including the commands and file
contents in questions.

Full access never comes from `config.json` here, only from `gateway.json`. The tokens
are in `gateway.json`, a file only you can read, in a folder that the tools and the
sandbox keep closed. They are taken out of messages and of the log. Others are
ignored before anything of their message is read, except their id and name. Names and
links cannot call a whole server together.

### Editors and apps

An editor that starts `openvoid acp` can do what you can do in the terminal, and may add
MCP servers, which run with your full rights. It is a program of yours anyway.

`openvoid serve` listens only on this computer, for whoever has the token in
`~/.config/openvoid/server-token`. The tools and the sandbox keep that file closed, but
with full access or `--no-sandbox` the model can read it. The token allows as much as
you have in the terminal, without full access. The connection is not encrypted, so use a
tunnel from another device, see [apps](docs/apps.md).

The page of the app is served to everyone who can reach the port; it has no secret. It
never sends the token. The page and the server prove to each other that they know it, so
a program that gets the port while the server is down learns nothing. The browser keeps
the token as a key that no script can read out, until you choose "Forget the token".
Two limits remain. Another user of this computer who has the port can show you a page of
their own there, and a token that you type into it is theirs: start `openvoid serve`
first. And whoever can use your browser profile can use the key in it.

A link or code that lets a browser in (`openvoid app`, `openvoid serve phone`) works
once, for 2 or 10 minutes, so what stays in the history of the browser is worthless.
`openvoid app` hands it over in `~/.config/openvoid/app.html`, which only you can read,
and only after the server on that port has proved that it knows the token.

The page shows text of the model, tools and files only as text, and its rules for the
browser (CSP) allow no scripts and no connections but its own.

### Hooks

Hooks run without a question, so only you can add them. They run in the command
sandbox unless you set `"sandbox": false`. Remember that a hook such as
`npm run lint` runs code from the project.

A hook for `before_tool` can forbid a call, and forbids it as well when the hook
itself fails or takes too long. It compares what the model asks for, so it is a
help and not a boundary.

## Advice

- Use `--yes` only together with the sandbox, and add `--no-network` when the
  task allows it.
- Keep the project in git, and review the changes before you run or commit them.
- For code you do not trust at all, use a virtual machine.
