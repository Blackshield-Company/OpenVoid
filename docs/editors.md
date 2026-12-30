# Editors

`openvoid acp` speaks the [Agent Client Protocol](https://agentclientprotocol.com), so
OpenVoid works inside editors that know it, such as Zed, and in Neovim, Emacs or
JetBrains with a plugin for it. The editor starts the program itself.

For Zed, in `settings.json`:

```json
{
  "agent_servers": {
    "OpenVoid": {"type": "custom", "command": "/path/to/openvoid", "args": ["acp"]}
  }
}
```

Model, keys, rules, hooks, skills and MCP servers come from your OpenVoid settings, as
in the terminal. Options work too: `["acp", "--model", "fast", "--accept-edits"]`.

What you get in the editor:

- answers, thoughts, the task list, each tool with its files, and changes as a diff;
- questions before writes and commands, with the same meaning as in the terminal. For a
  folder that you have not trusted yet, the first question is about that;
- modes: ask, accept edits, auto, and plan; the model and its effort;
- most commands with `/`, also your own ones, skills and prompts of MCP servers;
- files and pictures that you add to a prompt, and MCP servers of the editor;
- your earlier sessions, also those from the terminal, and several at once.

OpenVoid reads and writes files itself, not through the editor, so save before you ask.
If the model has a question without choices, it puts it into its reply, because the
protocol has no field for an answer.

Each session is a process of its own (`openvoid stdio`, see
[scripts](scripts.md#a-whole-conversation)). Problems at the start, such as a mistake in
the settings, are in the log of the editor.
