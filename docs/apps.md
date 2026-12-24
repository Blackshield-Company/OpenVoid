# Apps

`openvoid serve` brings OpenVoid to a browser, on this computer or on your phone.

```sh
openvoid app                   # opens it in a window of its own
openvoid serve                 # http://127.0.0.1:4747/
openvoid serve --port 5000 --model fast
openvoid serve token           # what an app needs to get in
```

`openvoid app` starts the server, if it does not run yet, and shows the page in
Chromium, Chrome, Brave, Edge or Vivaldi without the frame of a browser, or in your
default browser. You need no token for that. The server ends with `openvoid app`;
closing the window does not end it.

Elsewhere, open the address and enter the token once; the browser keeps it. Then you have your
sessions of all folders, and can start new ones. You see answers, thoughts, tools and
changes, answer questions, add pictures, and choose the mode, model and effort. In
Chromium, "Install" puts the page in a window of its own.

Work goes on when you close the page or lose the connection. When you come back, the
page shows what happened since, and the question if there is one. A question of
another session is marked in the list.

## Your own app

The same server lets other programs have sessions, over a WebSocket at `/acp`.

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
| `openvoid/session` in `session_info_update` | the name for `session/load`, for a session that began with a question and is called `new-1` or the like |
| `openvoid/working: false` in `session_info_update` | the work that you did not start here is done |

A session without work ends with its connection. The next `session/load` starts it again.

## From another device

The server only listens on this computer, and it has no encryption of its own. Use
something that brings both, such as `ssh -L 4747:127.0.0.1:4747 you@computer` or
`tailscale serve 4747`. Then open the address it gives on your phone. Do not put it on the open internet.

**The token is a key to this computer.** Whoever has it can trust folders, answer
questions and run commands, inside the same sandbox and rules as you in the terminal.
It is in `~/.config/openvoid/server-token`; delete the file and start the server again
to get a new one. `full_access` in `config.json` does not count here, only
`openvoid serve --full-access`.
