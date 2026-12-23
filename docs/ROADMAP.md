# OpenVoid roadmap

Goal: a quick agent harness in Odin, with the features that people know from others.

Rule: "as good as OpenCode" is a measured claim. Same model, same tasks, both harnesses: pass rate, wall time, tokens/cost. No claim without numbers.

1. Skeleton (m1.md): CLI, streaming OpenAI-compatible provider, tool loop, permission gate, sessions.
1b. Claude API key support (m2.md): Anthropic provider, `openvoid auth login`, prompt caching. Goes before the coding core.
1c. Folder trust, command sandbox, destructive command check, banner (m3.md): see SECURITY.md.
2. Coding core: reliable edit/patch tool, grep and glob, parallel tool calls, context compaction, AGENTS.md loading.
3. Benchmark: a fixed set of real coding tasks with test-based scoring, run against OpenCode. Re-run after every milestone.
4. MCP client.
5. Subagents, skills, plan mode, session resume, hooks.
6. Full TUI: done, except coloring of source code.
Later: the rest of the feature survey (research from public sources).

Speed targets to measure: startup time, idle memory, tool execution overhead. Model latency is outside the harness's control.
