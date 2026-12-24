# MCP servers

OpenVoid can use the tools and prompts of [MCP](https://modelcontextprotocol.io)
servers: programs on this computer that speak over standard input and output, and
web services behind a URL ("Streamable HTTP"). Resources, the older HTTP with SSE
transport and requests from a server to the model are not supported.

List them in `~/.config/openvoid/mcp.json`:

```json
{
  "servers": {
    "notes": {
      "command": ["/home/me/bin/notes-mcp", "--stdio"],
      "env": {"NOTES_TOKEN": "..."},
      "tools": ["search", "add"],
      "allow": ["search"]
    },
    "tracker": {
      "url": "https://tracker.example.org/mcp",
      "headers": {"Authorization": "Bearer ..."}
    }
  }
}
```

| Member | Meaning |
| --- | --- |
| `command` | the program and its arguments; there is no shell |
| `env` | more environment variables |
| `url` | the address of a web service, instead of `command` and `env` |
| `headers` | what to send along with each request, such as a token |
| `tools` | offer only these tools; without it, all of them |
| `allow` | run these tools without asking |
| `enabled` | `false` leaves the server out |

The model sees a tool as `mcp__notes__search`. Every offered tool costs tokens in
each request, so use `tools` with servers that have many. `/mcp` shows the
servers and their tools, and `--no-mcp` starts none.

A prompt of a server is a command: `/notes:review main.odin strict`. Each argument
is one word, and the last one is the rest of the line. The menu that `/` opens has
the prompts too. Files that a prompt names with `@` are not attached.

A program starts in your home directory after you trust the folder, and ends with
OpenVoid. If it does not start within 15 seconds, OpenVoid goes on without it and
shows the last line of its error output. A call may take 5 minutes, and Ctrl-C
ends it. A result is cut after 64 KiB.

For a web service, `headers` need `https://`, except on this computer. Redirects
are not followed, so a token only goes to the host you named. OpenVoid replaces
every header value with `[redacted]` in what the model gets to see. If the service
loses the session, OpenVoid starts a new one.

Programs run **outside the sandbox** with your full rights, and a web service gets
whatever the model sends to it. OpenVoid therefore asks before each call that is not in `allow`, unless you pass `--yes`. In plan
mode no server tool runs. A project cannot add a server.
