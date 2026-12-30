# Chats: Telegram, Discord, Slack, Matrix

`openvoid gateway` answers messages until you stop it. Each chat has its own session
and works like the terminal: tools, questions, commands, pictures.

```sh
cd ~/projects/site            # where the chats work at first
openvoid gateway add telegram # asks for the token and who may use it
openvoid gateway
```

`add` says where to get the token for each service: `telegram`, `discord`, `slack` or
`matrix`. You need a bot account of your own there. All connections go out from your
computer; nothing has to be reachable from the internet.

Discord and Slack need a libcurl with WebSockets, which is the default since 8.11.
Debian 12 and Ubuntu 24.04 have older ones without. `curl -V` lists `wss` if yours has
them. Telegram and Matrix work with every version.

## Who may use it

Only the user ids in `users`. Everyone else is ignored, and the gateway shows their id
once, so you can also start with an empty list, write to the bot, and copy your id.

In a group or on a server the bot reacts only when a listed user mentions it (in
Telegram also to an answer to one of its messages). **Everybody in that group sees
what it writes**, also parts of your files. Prefer a private chat.

## In the chat

Write what you want. When OpenVoid needs an answer, it asks: reply `yes`, `no` or
`always`. Nothing else counts as a yes.

| Message | Meaning |
| --- | --- |
| `/new` | a new conversation |
| `/stop` | stop the work |
| `/folder`, `/folder <name>` | the folders, or work in another one |
| `/every 8:30 <text>` | a prompt every day at that time, see below |
| `/help` | the rest |

Most commands of the terminal work too, such as `/status`, `/model`, `/undo` or
`/compact`. Discord, Slack and some Matrix apps keep messages with `/` for
themselves; write a dot there: `.new`. `!command` runs a command yourself.

A chat goes on in the same session after a restart. After 15 quiet minutes its
process ends, and the next message continues it. Telegram messages that are older than ten
minutes when the gateway starts are ignored.

Pictures work in Telegram and Discord. Voice messages and other files do not. Rooms
with encryption do not work in Matrix.

## At a time

A chat can get prompts by itself, as if you had written them then:

| Message | Meaning |
| --- | --- |
| `/every 8:30 what is new in this repository?` | every day |
| `/every mon,thu 8:30 ...`, `/every weekdays 8:30 ...` | on some days |
| `/every 2h ...` | again and again; from `10m` to `30d` |
| `/at 18:00 ...` | once, the next time it is 18:00 |
| `/every`, `/every stop 2` | list them, or end one |

They run in the session of the chat, and may ask you as always. `/new`, `/folder` and
`/stop` cannot be planned. Times are those of the
computer, and the gateway must be running. What is more than an hour late is left out;
for `/at` the bot says so. If you take somebody out of `users`, their prompts stop too.

## Settings

`~/.config/openvoid/gateway.json`, readable only by you:

```json
{
  "folder": "~/projects/site",
  "folders": { "notes": "~/notes" },
  "options": ["--accept-edits", "--model", "fast"],
  "telegram": { "token": "...", "users": ["123456789"] },
  "discord": { "token": "...", "users": ["1122334455"] }
}
```

`options` are those of `openvoid`. The folders in this file count as trusted. Auto
mode and full access from `config.json` do not count here. `--auto` in `options` or
`/auto` in a chat turns on the first; only `"full_access": true` in this
file gives full access to the chats, and then whoever holds one of these accounts can do
anything on this computer. A mistake in the file stops the gateway.

`url` in a channel replaces the address of the service, for a server of your own.

## Always on

As a service of your user, in `~/.config/systemd/user/openvoid.service`:

```ini
[Unit]
Description=OpenVoid gateway

[Service]
ExecStart=%h/.local/bin/openvoid gateway
Restart=on-failure

[Install]
WantedBy=default.target
```

`systemctl --user enable --now openvoid` starts it, and `journalctl --user -u openvoid`
shows its log. The log has no messages and no tokens.
