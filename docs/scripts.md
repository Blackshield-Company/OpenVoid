# OpenVoid in scripts

`openvoid run "<prompt>"` answers one prompt and exits. Without a terminal, OpenVoid
cannot ask, so it refuses what would need an answer. Allow only what the job needs:

```sh
openvoid run --trust --accept-edits --allow 'run_command:npm test*' "fix the failing test"
git diff | openvoid run --trust -     # the prompt from standard input
```

Exit codes: 0 success, 1 failure, 2 bad arguments or settings, 130 interrupted.

## JSON

`--output json` prints one object on stdout when the work is done:

```json
{"type":"result","ok":true,"exit_code":0,"text":"Fixed.","session":"20261223T...","duration_ms":8120,"requests":3,"usage":{"input":15210,"cache_read":9800,"cache_write":0,"output":412}}
```

`text` is the last answer. If something fails, `ok` is false and `error` says why.
`input` includes the two cache numbers. Problems before the work starts, such as bad
settings, are only on stderr, with the exit code.

`--output stream-json` prints a line for everything that happens, and the same result
at the end:

| `type` | Members |
| --- | --- |
| `start` | `session`, `workspace`, `model` |
| `text`, `thought` | `text`: the next piece |
| `tool_call` | `id`, `name`, `arguments` (JSON as text) |
| `tool_result` | `id` of the call, `text`, `failed` |
| `usage` | `usage`, for one request |
| `notice`, `warning` | `text` |
| `result` | as above |

Members that are empty may be left out, except in the result. Ignore types and
members that you do not know; there will be more.

To go on with a conversation, pass its `session`:
`openvoid run --resume "$id" "and now the docs"`.

## A whole conversation

`openvoid stdio` is for programs that want more than one answer: chats, editors, apps.
It reads one JSON object per line from standard input:

| `type` | Meaning |
| --- | --- |
| `prompt` | `text`: a prompt, or a command such as `/compact`; `images`: files in base64, if any; `context`: more for the model to see, in which `@` names no file |
| `answer` | `text`: the answer to a question |
| `stop` | stop the work, and the prompts that wait; each still gets its `result`, with the error `interrupted` |
| `mode` | `text`: `ask`, `edits` or `plan`. Counts at once, also during work |

It writes the events of `stream-json`, and also:

| `type` | Members |
| --- | --- |
| `question` | `text`. The answer is `y`, or `n`; or `a` if there is `always`, which says what that allows. With `open`, any text or the number of one of the `options`, from 1, is an answer |
| `info` | `text`: what a command says |
| `error` | `text` |
| `draft` | `text`: a prompt that `/rewind` gives back for editing |
| `commands` | `commands`: what can stand after `/`, each with `name` and `description`; once, after `start` |
| `state` | `mode`, `model`, `effort`, `models` (names for `/model`), `context_used`, `context_limit`; whenever it waits for a prompt |
| `mode` | `mode`: it changed |
| `session` | `session`: it changed, after `/resume` or `/fork` |

After `start`, each prompt ends with one `result`; that of a command has no text.
`requests` and `usage` count from the start of the process. It ends when its standard
input is closed. Prompts wait for their turn. An answer that comes before the question
is ignored. Pass `--trust`, or the first question is about the folder.

With `openvoid stdio --setup`, the first line must be
`{"type": "setup", "servers": {...}, "history": true}`. `servers` are more
[MCP servers](mcp.md), in the form of `mcp.json`. With `history` and `--resume`, the
conversation so far comes right after `start`, as `prompt`, `text`, `thought`,
`tool_call` and `tool_result`.

Editors have a protocol for this: [`openvoid acp`](editors.md).
