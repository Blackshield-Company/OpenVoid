// Settings and command-line arguments.
package config

import "core:encoding/json"
import "core:fmt"
import "core:math"
import "core:os"
import "core:strconv"
import "core:strings"

import "../credentials"
import "../textutil"

DEFAULT_BASE_URL :: "http://127.0.0.1:8080/v1"
DEFAULT_MODEL    :: "local-model"

// Conservative: a wrong value on the high side makes long sessions fail.
DEFAULT_CONTEXT_TOKENS           :: 128_000
DEFAULT_ANTHROPIC_CONTEXT_TOKENS :: 200_000
DEFAULT_MAX_TURNS                :: 100

DEFAULT_ANTHROPIC_BASE_URL :: "https://api.anthropic.com"
DEFAULT_ANTHROPIC_MODEL    :: "claude-opus-5-6"

ENV_PROVIDER           :: "OPENVOID_PROVIDER"
ENV_BASE_URL           :: "OPENVOID_BASE_URL"
ENV_MODEL              :: "OPENVOID_MODEL"
ENV_API_KEY            :: "OPENVOID_API_KEY"
ENV_ANTHROPIC_BASE_URL :: "OPENVOID_ANTHROPIC_BASE_URL"
ENV_ANTHROPIC_MODEL    :: "OPENVOID_ANTHROPIC_MODEL"
ENV_ANTHROPIC_API_KEY  :: "ANTHROPIC_API_KEY"

ENV_CONTEXT_TOKENS     :: "OPENVOID_CONTEXT_TOKENS"
ENV_MAX_TURNS          :: "OPENVOID_MAX_TURNS"

Provider_Kind :: enum {
	OpenAI, // any OpenAI-compatible server
	Anthropic,
}

// Holds a secret: never print or log this struct.
Endpoint :: struct {
	base_url: string,
	model:    string,
	api_key:  string,
}

// Holds secrets: never print or log this struct.
Config :: struct {
	provider: Provider_Kind,
	// Settings of the chosen provider only. The two providers have separate
	// settings, so that neither key can end up at the other's URL.
	using endpoint: Endpoint,
	context_tokens: int,
	max_turns:      int,
	// Every known key, also those not in use, for redaction.
	secrets: []string,
}

// One layer of settings. Empty fields are unset and leave lower layers alone.
Overrides :: struct {
	provider:           string,
	base_url:           string,
	model:              string,
	api_key:            string,
	anthropic_base_url: string,
	anthropic_model:    string,
	anthropic_api_key:  string, // environment only
	context_tokens:     string,
	max_turns:          string,
}

// Reads the environment variables.
from_environment :: proc(allocator := context.allocator) -> Overrides {
	return {
		provider           = os.get_env(ENV_PROVIDER, allocator),
		base_url           = os.get_env(ENV_BASE_URL, allocator),
		model              = os.get_env(ENV_MODEL, allocator),
		api_key            = os.get_env(ENV_API_KEY, allocator),
		anthropic_base_url = os.get_env(ENV_ANTHROPIC_BASE_URL, allocator),
		anthropic_model    = os.get_env(ENV_ANTHROPIC_MODEL, allocator),
		anthropic_api_key  = os.get_env(ENV_ANTHROPIC_API_KEY, allocator),
		context_tokens     = os.get_env(ENV_CONTEXT_TOKENS, allocator),
		max_turns          = os.get_env(ENV_MAX_TURNS, allocator),
	}
}

// Only the user's own file, environment and options count. Nothing in a
// workspace may set the provider, a URL, a key, --yes, the sandbox or trust:
// whoever wrote the project would then decide where prompts and keys go.
//
// Resolves settings: defaults < config file < environment < flags. `model` in
// `flags` is for the chosen provider, whichever that is.
// `problem` is empty on success. Results may alias the inputs, so use an
// allocator that lives as long as the config, such as an arena.
load :: proc(home: string, environment, flags: Overrides, allocator := context.allocator) -> (cfg: Config, problem: string) {
	path := fmt.aprintf("%s/.config/openvoid/config.json", home, allocator = allocator)
	file: Overrides
	file, problem = load_file(path, allocator)
	if problem != "" {
		return
	}

	merged := Overrides {
		provider           = "openai",
		base_url           = DEFAULT_BASE_URL,
		model              = DEFAULT_MODEL,
		anthropic_base_url = DEFAULT_ANTHROPIC_BASE_URL,
		anthropic_model    = DEFAULT_ANTHROPIC_MODEL,
	}
	flags := flags
	flag_model := flags.model
	flags.model = ""
	for layer in ([]Overrides{file, environment, flags}) {
		apply(&merged, layer)
	}

	api_key := strings.trim_space(merged.api_key)
	stored_key, stored_problem := credentials.load(home, allocator)
	anthropic_key := strings.trim_space(merged.anthropic_api_key)
	secrets := make([dynamic]string, allocator)
	for secret in ([]string{api_key, anthropic_key, stored_key}) {
		if secret != "" {
			append(&secrets, secret)
		}
	}
	cfg.secrets = secrets[:]

	// The key in the file belongs to the server in the file. When a variable
	// or an option names another server, that one must not get it.
	file_url := file.base_url if file.base_url != "" else DEFAULT_BASE_URL
	if environment.api_key == "" && !same_url(merged.base_url, file_url) {
		api_key = ""
	}

	switch merged.provider {
	case "openai":
		if flags.anthropic_base_url != "" {
			return cfg, "--anthropic-base-url needs --provider anthropic"
		}
		cfg.provider = .OpenAI
		cfg.endpoint = {merged.base_url, merged.model, api_key}

	case "anthropic":
		if flags.base_url != "" {
			return cfg, "--base-url is for the openai provider; use --anthropic-base-url"
		}
		cfg.provider = .Anthropic
		cfg.endpoint = {merged.anthropic_base_url, merged.anthropic_model, anthropic_key}
		if anthropic_key == "" {
			if stored_problem != "" {
				return cfg, stored_problem
			}
			cfg.api_key = stored_key
		}
		if cfg.api_key == "" {
			return cfg, "no Anthropic API key; run 'openvoid auth login anthropic' or set " + ENV_ANTHROPIC_API_KEY
		}

	case:
		return cfg, fmt.aprintf("unknown provider %q; use openai or anthropic", merged.provider, allocator = allocator)
	}

	if flag_model != "" {
		cfg.model = flag_model
	}
	cfg.context_tokens = DEFAULT_ANTHROPIC_CONTEXT_TOKENS if cfg.provider == .Anthropic else DEFAULT_CONTEXT_TOKENS
	cfg.max_turns = DEFAULT_MAX_TURNS
	if !read_number(merged.context_tokens, 4_000, 100_000_000, &cfg.context_tokens) {
		return cfg, "context_tokens must be a whole number of at least 4000"
	}
	if !read_number(merged.max_turns, 1, 1_000_000, &cfg.max_turns) {
		return cfg, "max_turns must be a whole number of at least 1"
	}
	problem = normalize(&cfg)
	return
}

// Leaves `target` alone if there is no text.
@(private)
read_number :: proc(text: string, low, high: int, target: ^int) -> bool {
	if text == "" {
		return true
	}
	number, ok := strconv.parse_int(text, 10)
	if !ok || number < low || number > high {
		return false
	}
	target^ = number
	return true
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
		case "provider":           target = &settings.provider
		case "base_url":           target = &settings.base_url
		case "model":              target = &settings.model
		case "api_key":            target = &settings.api_key
		case "anthropic_base_url": target = &settings.anthropic_base_url
		case "anthropic_model":    target = &settings.anthropic_model
		case "context_tokens":     target = &settings.context_tokens
		case "max_turns":          target = &settings.max_turns
		case:
			return {}, fmt.aprintf("%s: unknown setting %q", path, key, allocator = allocator)
		}
		text, is_string := value.(json.String)
		if number, is_number := value.(json.Float); is_number && (key == "context_tokens" || key == "max_turns") {
			text, is_string = fmt.aprintf("%.0f" if number == math.floor(number) else "%f", number, allocator = allocator), true
		}
		if !is_string {
			return {}, fmt.aprintf("%s: %q must be a string", path, key, allocator = allocator)
		}
		target^ = text
	}
	return
}

@(private)
apply :: proc(settings: ^Overrides, layer: Overrides) {
	set :: proc(target: ^string, value: string) {
		if value != "" {
			target^ = value
		}
	}
	set(&settings.provider, layer.provider)
	set(&settings.base_url, layer.base_url)
	set(&settings.model, layer.model)
	set(&settings.api_key, layer.api_key)
	set(&settings.anthropic_base_url, layer.anthropic_base_url)
	set(&settings.anthropic_model, layer.anthropic_model)
	set(&settings.anthropic_api_key, layer.anthropic_api_key)
	set(&settings.context_tokens, layer.context_tokens)
	set(&settings.max_turns, layer.max_turns)
}

@(private)
same_url :: proc(a, b: string) -> bool {
	return strings.trim_right(strings.trim_space(a), "/") == strings.trim_right(strings.trim_space(b), "/")
}

@(private)
normalize :: proc(cfg: ^Config) -> (problem: string) {
	cfg.base_url = strings.trim_right(strings.trim_space(cfg.base_url), "/")

	if !strings.has_prefix(cfg.base_url, "http://") && !strings.has_prefix(cfg.base_url, "https://") {
		return "base URL must start with http:// or https://"
	}
	if cfg.provider == .Anthropic && !is_safe_for_key(cfg.base_url) {
		return "the Anthropic base URL must use https, except for this computer, and must not contain a user name"
	}
	// The key becomes a header line; a control character could inject another.
	for c in transmute([]byte)cfg.api_key {
		if c < 0x20 || c == 0x7f {
			return "API key contains a control character"
		}
	}
	return ""
}

// Whether a key can be sent there without crossing a network in the clear.
@(private)
is_safe_for_key :: proc(url: string) -> bool {
	// "http://localhost@example.com" goes to example.com.
	if strings.contains_any(url, "@\\") {
		return false
	}
	if strings.has_prefix(url, "https://") {
		return true
	}
	rest := strings.trim_prefix(url, "http://")
	for host in ([]string{"127.0.0.1", "localhost", "[::1]"}) {
		if strings.has_prefix(rest, host) {
			after := rest[len(host):]
			if after == "" || after[0] == ':' || after[0] == '/' {
				return true
			}
		}
	}
	return false
}
