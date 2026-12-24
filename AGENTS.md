# Working on OpenVoid

## Commands

- `./build.sh build` and `./build.sh test` must both pass, without warnings.
- Run tests only through `build.sh`: it sets a temporary `HOME`, and the tests
  refuse to run without one. Tests use fake keys and a local server
  (`tests/fake_server.odin`), never a real API.

## Layout

- `src/main.odin`: startup. `src/repl.odin`: the commands of a session
- `src/ui.odin`: output and questions, line by line or handed to the screen
- `src/fullscreen.odin`: the full-screen interface and its two threads
- `src/tui`: keys, editor, wrapping and drawing; only `terminal.odin` needs a
  terminal
- `src/config`: settings and arguments
- `src/credentials`: the stored Anthropic key and the hidden prompt for it
- `src/provider`: chat types, the `Provider` interface, HTTP, SSE, and the
  OpenAI and Anthropic clients
- `src/models`: which model answers, switching, and falling back to another
- `src/agent`: the loop between model and tools, summaries, project
  instructions, and the helpers
- `src/tools`: built-in tools and commands in the background
- `src/search`: glob patterns, `.gitignore` rules and the directory walker
- `src/mcp`: the client for MCP servers; `tests/mcp_server.py` is a fake one
- `src/hooks`: the user's commands around tools and at the end
- `src/skills`: finds and loads skills, own commands and own agents
- `src/notes`: notes about a project for later sessions
- `src/undo`: the journal behind `/undo`
- `src/permissions`: workspace paths, approval, and the destructive command check
- `src/sandbox`: the bubblewrap command line and what else contains commands
- `src/trust`: the folders the user trusts
- `src/userfile`: writes OpenVoid's own files in `~/.config/openvoid`
- `src/app`: the page that `openvoid serve` delivers, compiled into the program; no
  library, no build step, and text from outside only as text nodes
- `src/qr`: draws a text as a QR code
- `src/banner`: the start banner; `banner.txt` is finished art, do not redraw it
- `src/session`: transcripts
- `src/interrupt`: the Ctrl-C flag
- `src/textutil`: strict JSON objects, redaction, removal of terminal codes
- `bench`: tasks with hidden checks, run with OpenVoid and OpenCode. After a change
  to a hard task run `bench/check_tasks.py`
- `tests`: one package that tests the packages through their public API

## Rules

- Use only `core:` and `vendor:` packages. Odin changes quickly: read the API in
  `$(odin root)` before you use it.
- A tool must pass every path through `permissions.resolve` and call `approve`
  before any side effect. Cap its output, and return failures as results.
- `Gate.full_access` lifts limits because the user asked for it. A new limit must
  respect it, and only the user's own settings may turn it on.
- Tools from elsewhere (`tools.External`) are not covered by `tools.execute`. They
  must ask the gate themselves.
- Read nothing in the workspace and contact no server before `confirm_trust`. No
  project file may set the server, a key, `--yes`, the sandbox, trust, an MCP
  server or a hook.
- When you change what a layer protects, change SECURITY.md and its test too. Break
  the protection once to see the test fail.
- Claim "faster" or "as good as" only with numbers from `bench/run.py`.
- Never print or log a `Config` or an API key. Text that may contain a key goes
  through `textutil.redact` with all known keys, not only the one in use.
- The Anthropic key goes only to `anthropic_base_url`.
- Keys, thoughts and native replies of one server never go to another
  (`models.for_current`, `config.load`).
- Claude replies go back unchanged (`Message.native`), and the system prompt,
  the tools and earlier messages never change during a session. Otherwise the
  API rejects the thinking blocks and the prompt cache misses.
- Helpers that run at the same time have a connection of their own
  (`Provider.branch`), a gate that never asks, and nothing else to write to. What
  crosses threads is on `runtime.heap_allocator()`.
- Text from the model, a tool or a server goes through `textutil.strip_controls`
  before it reaches the terminal, or `textutil.printable` in a question.
- In the full-screen interface the worker thread owns the agent and everything it
  touches, the other one the terminal and the view. They only meet in `Screen`,
  under its mutex. Nothing may print to the terminal while it runs.
- Strings must be valid UTF-8 before `json.marshal`, which otherwise writes
  invalid JSON. Parse with `textutil.parse_object`: the `core` parser defaults
  to JSON5, ignores trailing data and cuts strings with bad escapes short.

## Memory

- Results use the `allocator` parameter; scratch data uses the temp allocator.
- The history lives in the agent's arena. The temp allocator is rolled back
  after every model turn and every stream event.
- Tests fail on leaks.

## Style

- Tabs, `-vet -strict-style`, `snake_case` procedures, `Ada_Case` types.
- Comments explain why, not what.
