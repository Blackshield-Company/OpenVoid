# Models

`~/.config/openvoid/config.json` names the model that OpenVoid starts with, and as
many others as you like:

```json
{
  "base_url": "http://127.0.0.1:8080/v1",
  "model": "my-model",
  "fallback": ["cloud"],
  "models": {
    "cloud": {"base_url": "https://api.example.com/v1", "model": "big-one",
              "api_key": "...", "context_tokens": 200000, "effort": "high"},
    "claude": {"provider": "anthropic", "model": "claude-opus-5-6"}
  }
}
```

`/model cloud` and `--model cloud` take the one with that name. Any other name is a
model of the server in use. `/model` alone lists them.

| Setting | Meaning |
| --- | --- |
| `provider` | `openai` for any compatible server, the default, or `anthropic` |
| `base_url`, `model`, `api_key` | without `base_url`, the server above. Without any `model` OpenVoid starts with the first one that the server lists |
| `context_tokens` | size of its context; without it, the size set above, or its default |
| `effort` | how hard it works; without it, the server decides. Not every server knows this |

A key goes only to the server it stands next to. Keep the file private: `chmod 600`.
The key for Anthropic is stored with `openvoid auth login anthropic` instead.

## Fallback

When a server fails and retrying does not help, OpenVoid goes on with the first name
in `fallback`, then the next, and says so. **The conversation then goes to that
server too.** It stays there until you use `/model`. Thoughts of the first model are
not passed on.

## A model that goes quiet

Some servers keep a connection open although nothing comes from the model any more.
After a minute without a word OpenVoid says that it is waiting. After ten minutes it
stops the request and sends it once more, unless an answer had already begun.

## Thinking without end

A model can get lost in thought for many minutes. After `max_thinking_tokens`, 24000
by default, OpenVoid stops it, gives it the end of its thoughts, and asks it to act.
Right after that it may think only a quarter as long.
That happens at most three times per prompt. 0 means no limit. It works with
servers that show the thoughts, as `reasoning_content` or `reasoning`.
