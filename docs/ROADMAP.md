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
6. Full TUI: done.

## What is left until the CLI is finished

Compared on 2026-12-23 with the public docs of OpenCode, Claude Code, Claw Code,
OpenClaw and Hermes Agent. In this order:

1. Typing: own `/commands` from files, `!command`, `@file` with completion. Done.
2. Permission rules: allow, ask and deny by tool and pattern; "always" as an
   answer; a mode that accepts edits but asks for commands. Done.
3. Models: `/model`, named models in the settings, fallback when a server fails,
   effort, and a limit for replies that think without end. Done.
4. Tools: a task list the user can see, questions with choices, reading web pages.
   Done.
5. Sessions: `/resume` with a list, names, forks, going back to an earlier prompt,
   export, `/usage`. Done.
6. Automation: JSON and streamed JSON output of `run`, rules as options. Done.
7. Agents: own agents from files, several at once, commands in the background. Done.
8. Memory: `/init`, notes that OpenVoid keeps for a project. Done.
9. Pictures in prompts, from the clipboard, `read_file` and MCP tools. Done.
10. Code intelligence: errors from language servers after an edit. Done.
11. Interface: themes, key bindings, own status line, external editor, history
    search, diff view, colored source code, notifications, a menu for commands and
    files, copying with the mouse. Done.
12. MCP over HTTP with logins in the browser, MCP prompts, bundles of skills, commands, agents and hooks. Done.
13. A local server and the Agent Client Protocol: editors, and later the desktop
    and mobile apps, connect to it. Done; editors not yet tried by hand.
14. Worktrees, repeated prompts, `openvoid doctor` and shell completion. Done.

15. Chats: a gateway for Telegram, Discord, Slack and Matrix, on top of `openvoid
    stdio`, a session for other programs. Done, not yet tried with the real services.
16. Prompts at a time in chats, web search, `/review`. Done.

Then: the desktop app and the mobile app.

1. A page that `openvoid serve` delivers, for browsers on the computer and the phone.
   Done, tested in Chromium only.
2. `openvoid app`: opens it in a window of its own, without typing the token.
   Done, not yet tried by hand.
3. Getting a phone in with a code, notifications, typed answers, and an entry in the
   menu of the desktop. Done, not yet tried on a real phone.

Not planned for the CLI: voice and image generation.

Speed targets to measure: startup time, idle memory, tool execution overhead. Model latency is outside the harness's control.
