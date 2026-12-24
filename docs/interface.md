# The full screen

`openvoid` in a terminal fills the screen; `--plain` does not. The README lists the
[keys](../README.md#keys).

## Menu

`/` at the start of a prompt shows the commands, your own ones and the skills. `@`
shows the files and folders of the project, without what `.gitignore` excludes.
`/model `, `/effort ` and `/theme ` show their choices. The letters need not follow
each other: `@stv` finds `src/tui/view.odin`.

Up and Down choose. Tab takes the choice and lets you go on typing. Enter takes it,
and sends it if it is a command. Esc closes the menu. A path outside the project has
no menu, but Tab completes it.

## Copy

Drag with the mouse to select text; releasing the button copies it. The selection
goes on when you drag past the edge. Two clicks take a word or a path, three a
paragraph. Rows that were broken to fit the screen are copied as one line. `/copy`
takes the whole last answer, as Markdown.

This uses `wl-copy` (Wayland) or `xclip` (X11). Without them, and over SSH, the
terminal gets the text (OSC 52); some terminals do not allow that, or ask first.
Holding Shift leaves the selection to the terminal, as in other programs.

## Earlier prompts

Up and Down go through what you typed in this folder, also in earlier sessions.
Ctrl-R searches the prompts of all folders: type a part, choose, and Enter puts it
in the input without sending it.

They are in `~/.local/share/openvoid/history.jsonl`, readable only by you, and the
last 1000 or more are kept. API keys that OpenVoid knows are taken out. A prompt
that starts with a space is not added to that file, as in a shell; like every prompt
it is in the file of its session.

## Repeat

`/loop 10m check the build and tell me what broke` sends that prompt now and every ten
minutes, as long as the full screen is open and nothing else is waiting. `/loop` shows
it, `/loop stop` ends it. For something that runs without a terminal, use `openvoid
run` with cron or a systemd timer.

## Settings

`~/.config/openvoid/ui.json`:

```json
{
  "theme": "synthwave",
  "status": "{state}  {folder} {branch}  {model}  {context}%",
  "notifications": true,
  "keys": { "ctrl-t": "details", "ctrl-n": "newline" }
}
```

- `theme`: `neon`, `synthwave`, `ocean`, `amber`, or `light` for a bright
  background. `/theme <name>` changes it at once and writes it here. `NO_COLOR` turns
  colors off.
- `status`: the line above the input. It can have `{state}`, `{model}`, `{context}`
  (percent used), `{tokens}`, `{mode}`, `{folder}` and `{branch}`. The state and the
  mode, such as `FULL ACCESS`, are always shown.
- `notifications`: when the terminal is not in front, a message of the terminal
  (OSC 9) says that a question waits, or that a reply is done that took more than
  five seconds. It makes no sound. Not every terminal supports that.
- `keys`: Ctrl and a letter, except C, D, I, J and M. The actions are `details`,
  `history`, `editor`, `paste_image`, `redraw`, `suspend`, `newline`, `mode`, `stop`,
  `page_up`, `page_down`, `delete_word`, `word_left` and `word_right`.

A mistake in the file is reported at the start, and the rest of it still counts.

A project cannot change any of this.
