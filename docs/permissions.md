# Permissions

OpenVoid asks before it changes a file, runs a command, reads a web page or calls
an MCP tool. Rules
in `~/.config/openvoid/permissions.json` change that; a project cannot have any.

```json
{
  "rules": [
    {"effect": "allow", "tool": "run_command", "pattern": "git log*"},
    {"effect": "allow", "tool": "write_file", "pattern": "docs/*"},
    {"effect": "ask", "tool": "run_command", "pattern": "git commit*"},
    {"effect": "deny", "tool": "read_file", "pattern": "private/*"}
  ]
}
```

| Member | Meaning |
| --- | --- |
| `effect` | `allow`: without asking; `ask`: even with `--yes`; `deny`: never |
| `tool` | name of the tool, such as `edit_file` or `mcp__notes__*` |
| `pattern` | what it is used on; without it, everything |
| `exact` | instead of `pattern`: the text itself, in which `*` means nothing special |
| `folder` | only in this workspace |

`*` stands for any text, also with slashes. A pattern is compared with the whole
command, with the path relative to the workspace, with the address of a web page,
such as `https://odin-lang.org/*`, or with the JSON arguments of an MCP tool.
Rules for `run_command` also hold for commands in the background.

If several rules fit, the strictest one wins: `deny`, then `ask`, then `allow`.

- A pattern that allows commands does not cover chains, pipes, redirections or
  substitutions. `git *` does not allow `git status; make`.
- One that asks or forbids looks at each part of a chain, and at the command behind
  `env`, `xargs`, `sh -c "..."` and the like. For `git push*`, options such as
  `git -C folder push` make no difference. Variables and git aliases that the same
  command line sets are filled in; those from elsewhere, and scripts, still hide a command.
- Destructive commands, `.env` files, `.git`, pages in your own network, and
  commands without a sandbox are asked about whatever a rule allows. Plan mode allows nothing.

## Answers

`y` allows one use. `a`, where it is offered, means "always":

- for a command: exactly this command in this folder, saved in the file;
- for a web page: every page of that site in this folder, saved in the file;
- for an MCP tool: this tool in this folder, saved in the file;
- for an edit: all edits until you leave OpenVoid.

## Options

`--allow` and `--deny` add rules for one session, as `tool` or `tool:pattern`:

```sh
openvoid run --accept-edits --allow 'run_command:npm test*' "fix the failing test"
```

`--accept-edits`, `/edits` and Shift-Tab let OpenVoid change files without asking,
while commands still need a yes.

Auto mode allows both, and web pages and MCP tools as well: `"auto": true` in
`config.json`, `--auto` (the same as `--yes`), `/auto` or Shift-Tab. `ask` and `deny`
rules still count, so a rule can keep a question for `git push*`.
