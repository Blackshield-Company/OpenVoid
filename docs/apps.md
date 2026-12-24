# Apps

`openvoid serve` lets programs on this computer have sessions over a WebSocket. It is
the base of the desktop and mobile apps, and open to yours.

```sh
openvoid serve                 # ws://127.0.0.1:4747/acp
openvoid serve --port 5000 --model fast
openvoid serve token           # what an app needs to get in
```

The messages are those of the [Agent Client Protocol](https://agentclientprotocol.com),
one JSON-RPC message in each text message: everything that [editors](editors.md) can do.
An app sends the token as `Authorization: Bearer <token>`. A web page cannot set
headers, so it offers two protocols instead: `openvoid` and `openvoid.token.<token>`.

## Coming back

Work goes on when the connection ends, for a phone that sleeps, for example. A question
waits until somebody can answer it. To come back, open the session with `session/load`:
it brings the conversation so far, then what happens next, and the question. If another
app has the session, it moves to the new one.

| Member of `_meta` | Meaning |
| --- | --- |
| `openvoid/working` in `session/list` and in the answer to `session/load` | it is at work now |
| `openvoid/working: false` in `session_info_update` | the work that you did not start here is done |

A session without work ends with its connection. The next `session/load` starts it again.

## From another device

The server only listens on this computer, and it has no encryption of its own. Use
something that brings both, such as `ssh -L 4747:127.0.0.1:4747 you@computer` or
`tailscale serve 4747`. Do not put it on the open internet.

**The token is a key to this computer.** Whoever has it can trust folders, answer
questions and run commands, inside the same sandbox and rules as you in the terminal.
It is in `~/.config/openvoid/server-token`; delete the file and start the server again
to get a new one. `full_access` in `config.json` does not count here, only
`openvoid serve --full-access`.
