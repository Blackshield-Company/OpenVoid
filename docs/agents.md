# Your own agents

An agent is a helper with instructions of its own. The model gives it a task; it
works with a context of its own and returns only a report. That keeps long searches
and reviews out of the main conversation.

Each one is a Markdown file, for example `~/.config/openvoid/agents/reviewer.md`:

```markdown
---
description: Reviews a change for bugs. Use it before you say that you are done.
tools: read_file, grep, glob, list_dir
model: fast
---
Look for wrong logic, missing error handling and missing tests. Report each problem
with file and line, the worst first. Do not praise.
```

The name of the file is the name of the agent. Projects can have some in
`.agents/agents`, `.claude/agents` or `.opencode/agents`; yours win when names are the
same. `/skills` lists them. To use one, say so: "let the reviewer look at this".

| Header | Meaning |
| --- | --- |
| `description` | tells the model when to use it |
| `tools` | what it may use; without this line, all in the list below |
| `disallowedTools` | what it may not use, for agents made for Claude Code |
| `model` | a name from `models` in [your settings](models.md); otherwise the current one |

Tools: `read_file`, `list_dir`, `grep`, `glob`, `edit_file`, `write_file`,
`run_command`, `web_fetch`. The names of Claude Code (`Read`, `Edit`, `Bash`, ...) work
too. An unknown name gives nothing, and a table such as `write: false` gives no tools
at all. Agents have no MCP tools and cannot start other agents.

An agent has no more rights than the main model: it asks for the same approvals, and
your [rules](permissions.md) and plan mode hold for it.

Agents that only read, like the built-in `explore`, run at the same time when the
model asks for several in one reply, up to 4. Others run one after another.
