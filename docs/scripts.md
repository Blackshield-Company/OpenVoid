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

Members that are empty or false are left out, except in the result. Ignore types and
members that you do not know; there will be more.

To go on with a conversation, pass its `session`:
`openvoid run --resume "$id" "and now the docs"`.
