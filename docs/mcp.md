# MCP (not implemented)

OpenVoid cannot talk to MCP servers yet. This is planned for the next milestone.
`src/tools/mcp.odin` only declares the interface, `MCP_Client`; nothing uses it.

To do:

- Start servers over stdio and speak JSON-RPC, including the handshake.
- Decide how servers are configured in `config.json`.
- Offer server tools to the model next to the built-in ones, with names that
  cannot clash. `tools.execute` and `tools.builtin_specs` only know the built-in
  table today.
- Ask the permission gate before every call. A server is a separate process, so
  the workspace limit does not apply to it.
- Apply the usual size cap, timeout, Ctrl-C handling and key redaction.
