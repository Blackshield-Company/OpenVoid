# Bundles

A bundle is a folder with things that belong together: skills, commands, agents,
hooks and MCP servers. It is installed and removed as one.

```sh
openvoid bundle add https://git.example.org/me/web-tools.git
openvoid bundle add ./web-tools
openvoid bundle list
openvoid bundle remove web-tools
```

`add` shows what is in it and asks first. A bundle that is already there is
replaced, which is also how to update one. Links and the history of git are left out.
Bundles are in `~/.config/openvoid/bundles`; you can also put a folder there yourself.

```
web-tools/
  skills/deploy/SKILL.md     see the README
  commands/release.md        /release
  agents/reviewer.md         see agents.md
  hooks.json                 see hooks.md
  mcp.json                   see mcp.md
```

Everything is optional. In `hooks.json` and `mcp.json`, `{bundle}` stands for the
folder of the bundle:

```json
{"hooks": [{"event": "finish", "command": "sh '{bundle}/check.sh'"}]}
```

If names are the same, yours win over those of bundles, and bundles win over the
project. The skills, commands and agents of bundles made for Claude Code work;
their hooks and `.mcp.json` have another form and are not used.

**Look at a bundle before you install it.** Its texts tell the model what to do, its
MCP servers run with your full rights, and so do hooks with `"sandbox": false`.
Commands in the sandbox can read bundles and your own skills, so that scripts of a
skill work, but not change them. `.env` files and `mcp.json` in them stay hidden.
