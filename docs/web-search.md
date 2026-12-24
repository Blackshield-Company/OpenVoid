# Web search

The model can read pages without any setup. To search, it needs a service that you
choose in `~/.config/openvoid/config.json`. Either a [SearXNG](https://docs.searxng.org)
server, which can be your own and needs no key:

```json
{ "search": { "searxng": "http://localhost:8888" } }
```

It must allow the format `json`: in its `settings.yml`, under `search`, put
`formats: [html, json]`. Most public servers do not.

Or the [Brave Search API](https://brave.com/search/api/), which needs a key and may
cost money:

```json
{ "search": { "brave_key": "..." } }
```

Then there is a tool `web_search` with ten results for each search. A query leaves
your computer, so OpenVoid asks first; "always" allows it in that folder. It works in
plan mode, and `--no-network` removes it. Other services work as
[MCP servers](mcp.md).
