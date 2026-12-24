# Contributing

Reports and changes are welcome. OpenVoid is young, so it helps most to hear what
happens on your computer.

## Reports

Say what you did, what you expected and what happened, and add the output of
`openvoid --version` and `openvoid doctor`. Remove keys and private paths first.
Security problems go to the private form, see [SECURITY.md](SECURITY.md).

Some parts only have automatic tests so far. Reports about these are the most useful:
a real phone, editors such as Zed, Telegram, Discord, Slack and Matrix, logins to MCP
servers, and Claude's real API.

## Changes

- Ask in an issue before a large change.
- `./build.sh build` and `./build.sh test` must pass without warnings. The tests need
  Python 3 and bubblewrap, and Chromium for the page. They use no real service or key.
- A new behavior comes with a test, and with a line in the docs if users see it.
- [AGENTS.md](AGENTS.md) explains the layout of the source and its rules. They hold for
  people as well as for models.
- Write your own code; do not copy it from other harnesses.

Changes are under the [MIT license](LICENSE), like the rest.
