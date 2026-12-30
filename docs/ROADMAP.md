# Roadmap

OpenVoid is an agent harness in Odin: quick to start, small in memory, with the
features that people know from other harnesses.

## Done

- Terminal: full screen and line by line, themes, own keys and status line, history
  search, menus for commands and files, copying with the mouse, pictures
- Tools: files, search, commands in the foreground and background, web pages, web
  search, a task list, questions with choices
- Safety: folder trust, permission rules, a sandbox for commands, plan mode,
  auto mode, undo
- Models: any OpenAI-compatible server and Claude, several models, fallback, effort
- Sessions: resume, fork, rewind, export, summaries of long conversations
- Extending: `AGENTS.md`, skills, own commands and agents, hooks, bundles, MCP
  servers, language servers
- Elsewhere: editors through the Agent Client Protocol, a page for browsers and
  phones, chats, JSON output for scripts, git worktrees

## Next

- Try by hand what only has automatic tests so far: a phone, editors, the four chat
  services, and Claude's real API. Reports are welcome.
- Downloads for more kinds of computers. For 64-bit ARM Linux, `./build.sh arm64`
  builds the program; it still has to be tried on a real one. macOS and Windows need
  their own code for the terminal, processes and searching folders, and another sandbox.

Not planned: voice and image generation.
