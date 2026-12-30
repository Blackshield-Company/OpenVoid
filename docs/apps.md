# Apps

`openvoid serve` brings OpenVoid to a browser, on this computer or on your phone.

```sh
openvoid app                   # opens it in a window of its own
openvoid app install           # adds it to the menu of the desktop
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
The page of OpenVoid does not send the token at all; `src/app_login.odin` has its way.

## Coming back

Work goes on when the connection ends, for a phone that sleeps, for example. A question
waits until somebody can answer it. To come back, open the session with `session/load`:
it brings the conversation so far, then what happens next, and the question. If another
app has the session, it moves to the new one.

| Member of `_meta` | Meaning |
| --- | --- |
| `openvoid/typing: true` in `clientCapabilities` of `initialize` | your user can type an answer. Questions that take one have the same member in the `params` of `session/request_permission`; answer with an `outcome` of `{"outcome":"selected","optionId":"text","_meta":{"openvoid/text":"..."}}` |
| `openvoid/working` in `session/list` and in the answer to `session/load` | it is at work now; the answer also has the number of prompts, `openvoid/count` |
| `openvoid/asks` in `session/list` | it waits for an answer |
| `openvoid/idle: true` in `session/close` | end it only if it is not at work; the answer has `openvoid/working` if it goes on |
| `openvoid/session` in `session_info_update` | the name for `session/load`, for a session that began with a question and is called `new-1` or the like |
| `openvoid/working` in `session_info_update` | a prompt that you did not send on this connection is done; `true` if more follow |
| `openvoid/taken: true` in `session_info_update` | another app has opened the session, so it is no longer yours |

A session without work ends with its connection. The next `session/load` starts it again.

## On your phone

The server only listens on this computer, and it has no encryption of its own, so a
phone needs something that brings both. With [Tailscale](https://tailscale.com) on
both devices:

```sh
openvoid serve                 # leave it running
tailscale serve --bg 4747      # only your own devices can reach it
openvoid serve phone           # shows a code; scan it with the camera
```

With another tunnel, give its address: `openvoid serve phone https://computer.example`.
From another computer, `ssh -L 4747:127.0.0.1:4747 you@computer` does as well. Do not
put the server on the open internet; `serve phone` refuses if Tailscale does (Funnel).

The code works once, for 10 minutes. Add the page to the home screen to have it like any
other app. An iPhone keeps a store of its own for that, so it asks for the token once
more: `openvoid serve token` shows it.

"Notify me" shows a notification when OpenVoid asks something or is done while you look
elsewhere. It has the title of the session and nothing else. This works while the page
is open in the background; phones stop pages after a while. For messages at any time
use a [chat](gateway.md).

**The token is a key to this computer.** Whoever has it can trust folders, answer
questions and run commands, inside the same sandbox and rules as you in the terminal.
It is in `~/.config/openvoid/server-token`; delete the file and start the server again
to get a new one. `full_access` in `config.json` does not count here, only
`openvoid serve --full-access`. `auto` does count, and the app can switch to auto mode
itself.
