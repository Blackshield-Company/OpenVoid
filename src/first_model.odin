package main

import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:time"

import "config"
import "textutil"
import "web"

@(private = "file")
NO_MODEL :: `OpenVoid needs a model, and no server answers at %s.

A model on this computer: start llama.cpp, Ollama, LM Studio or the like, and name its
address if it is another one. For Ollama:
  openvoid --base-url http://127.0.0.1:11434/v1

Claude, with a key from https://platform.claude.com:
  openvoid auth login anthropic
  openvoid --provider anthropic

Any other service with an OpenAI-compatible API, and settings that stay:
~/.config/openvoid/config.json, see "Settings" in the README. 'openvoid doctor' checks them.`

// Without a model in the settings, takes the first one that the server has. The model
// is allocated with `allocator`; the texts are in the temp allocator.
find_model :: proc(cfg: ^config.Config, allocator := context.allocator) -> (notice, problem: string) {
	if cfg.model != "" {
		return
	}
	headers := make([dynamic]string, context.temp_allocator)
	if cfg.api_key != "" {
		append(&headers, fmt.tprintf("Authorization: Bearer %s", cfg.api_key))
	}
	reply := web.request("GET", fmt.tprintf("%s/models", strings.trim_right(cfg.base_url, "/")), headers[:], timeout = 10 * time.Second)
	if reply.status == 0 {
		return "", fmt.tprintf(NO_MODEL, cfg.base_url)
	}
	list, _ := textutil.parse_object(reply.body, context.temp_allocator)
	models, _ := list["data"].(json.Array)
	for value in models {
		model, _ := value.(json.Object)
		name, _ := textutil.string_field(model, "id")
		if reply.status == 200 && name != "" && textutil.printable_line(name, context.temp_allocator) == name {
			cfg.model = strings.clone(name, allocator)
			if len(models) > 1 {
				notice = fmt.tprintf("using %s, the first of %d models of the server; --model takes another one", name, len(models))
			}
			return
		}
	}
	// Servers with only one model often take any name.
	cfg.model = "default"
	return
}
