// Settings and command-line arguments.
package config

import "core:encoding/json"
import "core:fmt"
import "core:math"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"

import "../credentials"
import "../textutil"

DEFAULT_BASE_URL :: "http://127.0.0.1:8080/v1"

// Conservative: a wrong value on the high side makes long sessions fail.
DEFAULT_CONTEXT_TOKENS           :: 128_000
DEFAULT_ANTHROPIC_CONTEXT_TOKENS :: 200_000
DEFAULT_MAX_TURNS                :: 100
// A model that thinks longer than this is nearly always lost.
DEFAULT_MAX_THINKING             :: 24_000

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
ENV_EFFORT             :: "OPENVOID_EFFORT"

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
Choice :: struct {
	name:     string, // in "models" of the settings, or ""
	provider: Provider_Kind,
	// Settings of the chosen provider only. The two providers have separate
	// settings, so that neither key can end up at the other's URL.
	using endpoint: Endpoint,
	context_tokens: int,
	effort:         string, // one of EFFORTS, or "" for the default of the server
}

EFFORTS :: "low, medium, high, xhigh or max"

// Holds secrets: never print or log this struct.
Config :: struct {
	using choice:   Choice,
	models:         []Choice, // others to switch to, sorted by name
	fallback:       []string, // names in `models`, tried in this order
	max_thinking:   int,      // tokens before the model must act; 0: any
	max_turns:      int,
	full_access:    bool, // see `permissions.Gate`
	auto:           bool, // start in auto mode, `permissions.Gate.assume_yes`
	search:         Search,
	// Every known key, also those not in use, for redaction.
	secrets: []string,
}

// The service behind the tool web_search.
Search :: struct {
	kind:     enum { None, Searxng, Brave },
	url, key: string,
}

BRAVE_URL :: "https://api.search.brave.com/res/v1/web/search"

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
	effort:             string,
	max_thinking:       string,
	full_access:        bool, // config file only
	auto:               bool, // config file only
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
		effort             = os.get_env(ENV_EFFORT, allocator),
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
	more: More
	file, more, problem = load_file(path, allocator)
	if problem != "" {
		return
	}

	merged := Overrides {
		provider           = "openai",
		base_url           = DEFAULT_BASE_URL,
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
	choices := make([dynamic]Choice, allocator)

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

	case:
		return cfg, fmt.aprintf("unknown provider %q; use openai or anthropic", merged.provider, allocator = allocator)
	}

	cfg.context_tokens = DEFAULT_ANTHROPIC_CONTEXT_TOKENS if cfg.provider == .Anthropic else DEFAULT_CONTEXT_TOKENS
	cfg.max_turns = DEFAULT_MAX_TURNS
	cfg.max_thinking = DEFAULT_MAX_THINKING
	if !read_number(merged.context_tokens, 4_000, 100_000_000, &cfg.context_tokens) {
		return cfg, "context_tokens must be a whole number of at least 4000"
	}
	if !read_number(merged.max_turns, 1, 1_000_000, &cfg.max_turns) {
		return cfg, "max_turns must be a whole number of at least 1"
	}
	if !read_number(merged.max_thinking, 0, 100_000_000, &cfg.max_thinking) {
		return cfg, "max_thinking_tokens must be a whole number; 0 means no limit"
	}
	cfg.effort = merged.effort
	cfg.full_access = file.full_access
	cfg.auto = file.auto
	cfg.search = more.search
	if more.search.key != "" {
		append(&secrets, more.search.key)
	}

	// The others. Each key goes to its own server only.
	for name, object in more.models {
		choice := Choice{name = name, context_tokens = cfg.context_tokens}
		if problem = read_choice(object, &choice); problem != "" {
			return cfg, fmt.aprintf("%s: model %q: %s", path, name, problem, allocator = allocator)
		}
		if choice.api_key != "" {
			append(&secrets, choice.api_key)
		}
		switch choice.provider {
		case .OpenAI:
			if choice.base_url == "" {
				choice.base_url = file_url
			}
			if choice.api_key == "" && same_url(choice.base_url, file_url) {
				choice.api_key = strings.trim_space(file.api_key)
			}
		case .Anthropic:
			if choice.api_key != "" {
				return cfg, fmt.aprintf("%s: model %q: an Anthropic key is stored with 'openvoid auth login anthropic', not here", path, name, allocator = allocator)
			}
			if choice.base_url == "" {
				choice.base_url = merged.anthropic_base_url
			}
			choice.api_key = anthropic_key if anthropic_key != "" else stored_key
		}
		if problem = normalize(&choice); problem != "" {
			return cfg, fmt.aprintf("%s: model %q: %s", path, name, problem, allocator = allocator)
		}
		append(&choices, choice)
	}
	slice.sort_by(choices[:], proc(a, b: Choice) -> bool { return a.name < b.name })
	cfg.models, cfg.fallback, cfg.secrets = choices[:], more.fallback, secrets[:]
	for name in cfg.fallback {
		if _, known := more.models[name]; !known {
			return cfg, fmt.aprintf("%s: the fallback %q is not in \"models\"", path, name, allocator = allocator)
		}
	}

	limit := cfg.context_tokens
	if flag_model != "" {
		cfg.model = flag_model
		if flags.provider == "" && flags.base_url == "" && flags.anthropic_base_url == "" {
			for choice in cfg.models {
				if choice.name == flag_model {
					cfg.choice = choice
				}
			}
		}
	}
	if flags.effort != "" {
		cfg.effort = flags.effort
	}
	if flags.context_tokens != "" {
		cfg.context_tokens = limit
	}
	if problem = normalize(&cfg.choice); problem == "" {
		problem = choice_problem(cfg.choice)
	}
	return
}

// Why this model cannot be used, or "".
choice_problem :: proc(choice: Choice) -> string {
	if choice.effort != "" && !is_effort(choice.effort) {
		return "the effort is " + EFFORTS
	}
	if choice.provider == .Anthropic && choice.api_key == "" {
		return "no Anthropic API key; run 'openvoid auth login anthropic' or set " + ENV_ANTHROPIC_API_KEY
	}
	return ""
}

is_effort :: proc(text: string) -> bool {
	switch text {
	case "low", "medium", "high", "xhigh", "max":
		return true
	}
	return false
}

@(private)
read_choice :: proc(object: json.Object, choice: ^Choice) -> (problem: string) {
	for key, value in object {
		if key == "context_tokens" {
			number, is_number := value.(json.Float)
			if !is_number || number < 4000 || number > 1e8 || number != math.floor(number) {
				return "context_tokens must be a whole number of at least 4000"
			}
			choice.context_tokens = int(number)
			continue
		}
		text, is_text := value.(json.String)
		if !is_text {
			return fmt.tprintf("%q must be a string", key)
		}
		switch key {
		case "provider":
			switch text {
			case "openai":    choice.provider = .OpenAI
			case "anthropic": choice.provider = .Anthropic
			case:             return "the provider is openai or anthropic"
			}
		case "base_url": choice.base_url = text
		case "model":    choice.model = text
		case "api_key":  choice.api_key = strings.trim_space(text)
		case "effort":   choice.effort = text
		case:            return fmt.tprintf("unknown setting %q", key)
		}
	}
	if choice.model == "" {
		return "\"model\" is missing"
	}
	if choice.effort != "" && !is_effort(choice.effort) {
		return "the effort is " + EFFORTS
	}
	return ""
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

// What only the file can have.
@(private)
More :: struct {
	models:   map[string]json.Object,
	fallback: []string,
	search:   Search,
}

@(private)
read_search :: proc(value: json.Value) -> (search: Search, problem: string) {
	object, _ := value.(json.Object)
	url, has_url := textutil.string_field(object, "searxng")
	key, has_key := textutil.string_field(object, "brave_key")
	url, key = strings.trim_right(strings.trim_space(url), "/"), strings.trim_space(key)
	switch {
	case len(object) != 1 || !has_url && !has_key:
		return {}, "\"search\" needs either \"searxng\", an address, or \"brave_key\""
	case has_url:
		if !strings.has_prefix(url, "https://") && !strings.has_prefix(url, "http://") || strings.contains_any(url, " ?#\r\n") {
			return {}, "\"searxng\" must be an address with http:// or https://"
		}
		return {.Searxng, url, ""}, ""
	case credentials.key_problem(key) != "":
		return {}, "\"brave_key\" is not a key"
	}
	return {.Brave, BRAVE_URL, key}, ""
}

@(private)
load_file :: proc(path: string, allocator := context.allocator) -> (settings: Overrides, more: More, problem: string) {
	data, err := os.read_entire_file(path, allocator)
	if err == .Not_Exist {
		return
	}
	if err != nil {
		return {}, {}, fmt.aprintf("cannot read %s: %s", path, os.error_string(err), allocator = allocator)
	}

	object, ok := textutil.parse_object(string(data), allocator)
	if !ok {
		return {}, {}, fmt.aprintf("%s is not a valid JSON object", path, allocator = allocator)
	}
	for key, value in object {
		if key == "full_access" || key == "auto" {
			is_full := key == "full_access"
			on, is_boolean := value.(json.Boolean)
			if !is_boolean {
				return {}, {}, fmt.aprintf("%s: %q must be true or false", path, key, allocator = allocator)
			}
			if info, stat_err := os.stat(path, context.temp_allocator); on && (stat_err != nil || info.mode & os.perm(0o022) != {}) {
				return {}, {}, fmt.aprintf("%s turns on %s, but other users can change it; check it, then run: chmod 600 %s", path, "full access" if is_full else "auto mode", path, allocator = allocator)
			}
			if is_full {
				settings.full_access = on
			} else {
				settings.auto = on
			}
			continue
		}
		target: ^string
		if key == "models" {
			list, is_object := value.(json.Object)
			more.models = make(map[string]json.Object, 16, allocator)
			for name, model in list {
				choice, is_choice := model.(json.Object)
				is_object &&= is_choice && name != ""
				more.models[name] = choice
			}
			if !is_object {
				return {}, {}, fmt.aprintf("%s: \"models\" must be an object of objects", path, allocator = allocator)
			}
			continue
		}
		if key == "search" {
			if more.search, problem = read_search(value); problem != "" {
				return {}, {}, fmt.aprintf("%s: %s", path, problem, allocator = allocator)
			}
			continue
		}
		if key == "fallback" {
			list, is_list := value.(json.Array)
			names := make([]string, len(list), allocator)
			for name, i in list {
				is_name: bool
				names[i], is_name = name.(json.String)
				is_list &&= is_name
			}
			if !is_list {
				return {}, {}, fmt.aprintf("%s: \"fallback\" must be a list of names", path, allocator = allocator)
			}
			more.fallback = names
			continue
		}
		switch key {
		case "provider":           target = &settings.provider
		case "base_url":           target = &settings.base_url
		case "model":              target = &settings.model
		case "api_key":            target = &settings.api_key
		case "anthropic_base_url": target = &settings.anthropic_base_url
		case "anthropic_model":    target = &settings.anthropic_model
		case "context_tokens":     target = &settings.context_tokens
		case "max_turns":          target = &settings.max_turns
		case "effort":             target = &settings.effort
		case "max_thinking_tokens": target = &settings.max_thinking
		case:
			return {}, {}, fmt.aprintf("%s: unknown setting %q", path, key, allocator = allocator)
		}
		text, is_string := value.(json.String)
		if number, is_number := value.(json.Float); is_number && (key == "context_tokens" || key == "max_turns" || key == "max_thinking_tokens") {
			text, is_string = fmt.aprintf("%.0f" if number == math.floor(number) else "%f", number, allocator = allocator), true
		}
		if !is_string {
			return {}, {}, fmt.aprintf("%s: %q must be a string", path, key, allocator = allocator)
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
	set(&settings.effort, layer.effort)
	set(&settings.max_thinking, layer.max_thinking)
}

@(private)
same_url :: proc(a, b: string) -> bool {
	return strings.trim_right(strings.trim_space(a), "/") == strings.trim_right(strings.trim_space(b), "/")
}

@(private)
normalize :: proc(cfg: ^Choice) -> (problem: string) {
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
