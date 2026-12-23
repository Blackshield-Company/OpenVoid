# Security

OpenVoid lets a language model read files, change them and run commands. This
page says what protects you, and what does not.

## What can go wrong

- **Prompt injection.** Text the model reads (a source file, a web page, the
  output of a command) can contain instructions, and the model may follow them.
  OpenVoid cannot detect this. Assume that anyone who can put text in front of
  the model can make it use every tool you allow.
- **A careless model** deletes or overwrites the wrong thing.
- **A hostile project** contains links, file names or settings made to trick
  the harness.

Your user account, the system, OpenVoid itself and the configured API server are
trusted. The API server sees everything the model sees.

## The layers

| Layer | Stops | Does not stop |
| --- | --- | --- |
| Folder trust | Anything being read, run or sent before you agree | Anything after you agree |
| Approval | Writes and commands you decline | What you approve without reading, or everything with `--yes` |
| File tool rules | Paths outside the workspace, credential stores | Other secrets inside the workspace |
| Command sandbox | Changes outside the workspace, reading your home directory | See [below](#the-command-sandbox) |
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
environment and the options.

### File tools

`read_file`, `list_dir` and `write_file` run in OpenVoid itself, not in the
sandbox. They resolve links and `..` first, and then refuse everything outside
the workspace. They also refuse `~/.ssh`, `~/.gnupg`, `~/.aws` and
`~/.config/openvoid`, even if the workspace contains them. Reading `.env` files
and writing in `.git` needs your approval, also with `--yes`.

Other secrets in the workspace are read without asking.

### The command sandbox

Commands run in [bubblewrap](https://github.com/containers/bubblewrap):

- The workspace is writable. `/tmp` is private and empty for each command. The
  rest of the system is read-only.
- Your home directory outside the workspace is hidden, and so are the credential
  stores listed above and `/run` with its sockets.
- Other processes are invisible, and a command leaves none behind.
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
- **Leave a trap in the workspace**: a git hook, a build script, a changed
  dependency. It runs with your full rights when you use it later, outside the
  sandbox. Look at the changes before you run them.
- **Fill the disk** or use all memory and processors until the timeout.
- **Exploit a bug in the kernel.** This is a sandbox, not a virtual machine.

If the workspace is your home directory or a folder above it, the sandbox hides
only the credential stores.

Without a working bubblewrap, OpenVoid says so and asks before every command,
also with `--yes`. With `--no-sandbox`, commands have your full rights, and only
OpenVoid's own API keys are removed from their environment.

### Destructive commands

Commands that look clearly destructive need your approval, also with `--yes`:
recursive deletion of the root or home directory, `sudo` and similar, `dd` to a
device, `mkfs`, running code straight from the network, and forced git pushes.
Without a terminal they are refused.

This compares patterns. A variable, a script or an encoded command gets past it,
so it is a safety net against accidents and not a boundary.

### Terminal output and keys

Control sequences are removed from model text and tool output. In questions they
are shown as visible codes instead, so that you see what you approve.

API keys are replaced with `[redacted]` in tool results, server errors and
transcripts. That does not catch an encoded key. Transcripts are not encrypted
and contain everything else the model saw.

## Advice

- Use `--yes` only together with the sandbox, and add `--no-network` when the
  task allows it.
- Keep the project in git, and review the changes before you run or commit them.
- For code you do not trust at all, use a virtual machine.
