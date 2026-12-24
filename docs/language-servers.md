# Language servers

After the model has changed a file, a language server can say at once what is wrong
with it. The model sees the errors, not the warnings, with the result of its edit.

`clangd` starts by itself for C and C++ if it is installed. For others, or to turn it
off, write `~/.config/openvoid/language_servers.json`; a project cannot have one.

```json
{
  "servers": [
    {"command": ["clangd"], "files": [".c", ".h", ".cpp", ".hpp"]},
    {"command": ["gopls"], "files": [".go"]},
    {"command": ["pyright-langserver", "--stdio"], "files": [".py"]}
  ]
}
```

| Member | Meaning |
| --- | --- |
| `command` | the program and its arguments: a name that is looked up in the system's directories, such as `/usr/bin`, or an absolute path |
| `files` | how the names of its files end |

The file replaces the built-in list, so an empty list `[]` turns everything off.

A server starts with the first edit of one of its files and ends with OpenVoid. It
runs like the commands of the model: in the sandbox, without API keys, and not at all
if there is no working sandbox. A server in your home directory needs an
absolute path, and `--no-sandbox` or full access. Some servers run code of the project,
such as build scripts and plugins, and nothing asks before that. This is why only
`clangd` starts by itself.

OpenVoid waits up to 10 seconds for an answer. A server that fails is reported once and
not used again in that session.
