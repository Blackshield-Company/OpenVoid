# MCP servers

OpenVoid can use the tools of [MCP](https://modelcontextprotocol.io) servers
that run on this computer and speak over standard input and output. Servers
behind a URL are not supported, and neither are resources, prompts and requests
from a server to the model.

List them in `~/.config/openvoid/mcp.json`:

```json
{
  "servers": {
    "notes": {
      "command": ["/home/me/bin/notes-mcp", "--stdio"],
      "env": {"NOTES_TOKEN": "..."},
      "tools": ["search", "add"],
      "allow": ["search"]
    }
  }
}
```

| Member | Meaning |
| --- | --- |
| `command` | the program and its arguments; there is no shell |
| `env` | more environment variables |
| `tools` | offer only these tools; without it, all of them |
| `allow` | run these tools without asking |
| `enabled` | `false` leaves the server out |

The model sees a tool as `mcp__notes__search`. Every offered tool costs tokens in
each request, so use `tools` with servers that have many. `/mcp` shows the
servers and their tools, and `--no-mcp` starts none.

A server starts in your home directory after you trust the folder, and ends with
OpenVoid. If it does not start within 15 seconds, OpenVoid goes on without it and
shows the last line of its error output. A call may take 5 minutes, and Ctrl-C
ends it. A result is cut after 64 KiB.

Servers run **outside the sandbox** with your full rights. OpenVoid therefore
asks before each call that is not in `allow`, unless you pass `--yes`. In plan
mode no server tool runs. A project cannot add a server.
