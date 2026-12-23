// Settings and command-line arguments.
package config

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"

import "../textutil"

DEFAULT_BASE_URL :: "http://127.0.0.1:8080/v1"
DEFAULT_MODEL    :: "local-model"

ENV_BASE_URL :: "OPENVOID_BASE_URL"
ENV_MODEL    :: "OPENVOID_MODEL"
ENV_API_KEY  :: "OPENVOID_API_KEY"

// Holds a secret: never print or log this struct.
Config :: struct {
	base_url: string,
	model:    string,
	api_key:  string,
}

// One layer of settings. Empty fields are unset and leave lower layers alone.
Overrides :: struct {
	base_url: string,
	model:    string,
	api_key:  string,
}

// Reads the OPENVOID_* environment variables.
from_environment :: proc(allocator := context.allocator) -> Overrides {
	return {
		base_url = os.get_env(ENV_BASE_URL, allocator),
		model    = os.get_env(ENV_MODEL, allocator),
		api_key  = os.get_env(ENV_API_KEY, allocator),
	}
}

// Resolves settings: defaults < config file < environment < flags.
// `problem` is empty on success. Results may alias the inputs, so use an
// allocator that lives as long as the config, such as an arena.
load :: proc(home: string, environment, flags: Overrides, allocator := context.allocator) -> (cfg: Config, problem: string) {
	cfg = {
		base_url = DEFAULT_BASE_URL,
		model    = DEFAULT_MODEL,
	}

	path := fmt.aprintf("%s/.config/openvoid/config.json", home, allocator = allocator)
	file: Overrides
	file, problem = load_file(path, allocator)
	if problem != "" {
		return
	}

	apply(&cfg, file)
	apply(&cfg, environment)
	apply(&cfg, flags)
	problem = normalize(&cfg)
	return
}

@(private)
load_file :: proc(path: string, allocator := context.allocator) -> (settings: Overrides, problem: string) {
	data, err := os.read_entire_file(path, allocator)
	if err == .Not_Exist {
		return
	}
	if err != nil {
		return {}, fmt.aprintf("cannot read %s: %s", path, os.error_string(err), allocator = allocator)
	}

	object, ok := textutil.parse_object(string(data), allocator)
	if !ok {
		return {}, fmt.aprintf("%s is not a valid JSON object", path, allocator = allocator)
	}
	for key, value in object {
		target: ^string
		switch key {
		case "base_url": target = &settings.base_url
		case "model":    target = &settings.model
		case "api_key":  target = &settings.api_key
		case:
			return {}, fmt.aprintf("%s: unknown setting %q", path, key, allocator = allocator)
		}
		text, is_string := value.(json.String)
		if !is_string {
			return {}, fmt.aprintf("%s: %q must be a string", path, key, allocator = allocator)
		}
		target^ = text
	}
	return
}

@(private)
apply :: proc(cfg: ^Config, layer: Overrides) {
	if layer.base_url != "" { cfg.base_url = layer.base_url }
	if layer.model != ""    { cfg.model = layer.model }
	if layer.api_key != ""  { cfg.api_key = layer.api_key }
}

@(private)
normalize :: proc(cfg: ^Config) -> (problem: string) {
	cfg.base_url = strings.trim_right(strings.trim_space(cfg.base_url), "/")
	cfg.api_key = strings.trim_space(cfg.api_key)

	if !strings.has_prefix(cfg.base_url, "http://") && !strings.has_prefix(cfg.base_url, "https://") {
		return "base URL must start with http:// or https://"
	}
	// The key becomes a header line; a control character could inject another.
	for c in transmute([]byte)cfg.api_key {
		if c < 0x20 || c == 0x7f {
			return "API key contains a control character"
		}
	}
	return ""
}
