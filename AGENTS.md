# Working on OpenVoid

## Commands

- `./build.sh build` and `./build.sh test` must both pass, without warnings.
- Run tests only through `build.sh`: it sets a temporary `HOME`, and the tests
  refuse to run without one. Tests use fake keys and a local server
  (`tests/fake_server.odin`), never a real API.

## Layout

- `src/main.odin`, `src/ui.odin`: startup, REPL, terminal input and output
- `src/config`: settings and arguments
- `src/credentials`: the stored Anthropic key and the hidden prompt for it
- `src/provider`: chat types, the `Provider` interface, HTTP, SSE, and the
  OpenAI and Anthropic clients
- `src/agent`: the loop between model and tools
- `src/tools`: built-in tools, and the planned MCP interface
- `src/permissions`: workspace paths, approval, and the destructive command check
- `src/sandbox`: the bubblewrap command line and what else contains commands
- `src/trust`: the folders the user trusts
- `src/userfile`: writes OpenVoid's own files in `~/.config/openvoid`
- `src/banner`: the start banner; `banner.txt` is finished art, do not redraw it
- `src/session`: transcripts
- `src/interrupt`: the Ctrl-C flag
- `src/textutil`: strict JSON objects, redaction, removal of terminal codes
- `tests`: one package that tests the packages through their public API

## Rules

- Use only `core:` and `vendor:` packages. Odin changes quickly: read the API in
  `$(odin root)` before you use it.
- A tool must pass every path through `permissions.resolve` and call `approve`
  before any side effect. Cap its output, and return failures as results.
- Read nothing in the workspace and contact no server before `confirm_trust`. No
  project file may set the server, a key, `--yes`, the sandbox or trust.
- When you change what a layer protects, change SECURITY.md and its test too. Break
  the protection once to see the test fail.
- Never print or log a `Config` or an API key. Text that may contain a key goes
  through `textutil.redact` with all known keys, not only the one in use.
- The Anthropic key goes only to `anthropic_base_url`.
- Claude replies go back unchanged (`Message.native`), and the system prompt,
  the tools and earlier messages never change during a session. Otherwise the
  API rejects the thinking blocks and the prompt cache misses.
- Text from the model, a tool or a server goes through `textutil.strip_controls`
  before it reaches the terminal, or `textutil.printable` in a question.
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
