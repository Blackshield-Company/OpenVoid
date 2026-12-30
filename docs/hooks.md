# Hooks

Hooks are your own commands that OpenVoid runs at certain moments. List them in
`~/.config/openvoid/hooks.json`; a project cannot have any.
[Bundles](bundles.md) can bring some along.

```json
{
  "hooks": [
    {"event": "after_tool", "tools": ["edit_file", "write_file"],
     "command": "prettier --write \"$(jq -r .arguments.path)\""},
    {"event": "before_tool", "tools": ["run_command"],
     "command": "! jq -r .arguments.command | grep -q 'npm publish'"},
    {"event": "finish", "command": "npm test", "timeout": 300}
  ]
}
```

| Event | When | What the exit code means |
| --- | --- | --- |
| `before_tool` | before a tool, and before you are asked | not 0: the call is refused, and the model sees the output |
| `after_tool` | after a tool that succeeded | the model sees the output in any case |
| `finish` | when the model says it is done, if it did more than read | not 0: the model sees the output and goes on, at most 3 times per prompt |

| Member | Meaning |
| --- | --- |
| `event`, `command` | required; `/bin/sh` runs the command in the workspace |
| `tools` | patterns of tool names, such as `mcp__notes__*`; without it, every tool. A `before_tool` hook for `run_command` also runs for `start_command`, which starts commands in the background |
| `timeout` | seconds, 60 by default and 600 at most |
| `sandbox` | `false` runs the hook with your full rights; otherwise it runs like a command of the model |

The command gets a JSON object on standard input with `event`, `workspace`,
`tool`, `arguments` and, for `after_tool`, `result`.

If a hook changes a file that the model has just written, `/undo` restores it as
well. In plan mode, `finish` does not run.
