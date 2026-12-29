package tests

import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"

import "../src/config"
import "../src/credentials"

write_config :: proc(t: ^testing.T, home, content: string) {
	dir := join(home, ".config/openvoid")
	if !os.exists(dir) {
		testing.expect_value(t, os.mkdir_all(dir), nil)
	}
	put(t, join(dir, "config.json"), content)
}

@(test)
config_defaults_without_file :: proc(t: ^testing.T) {
	cfg, problem := config.load(make_dir(t), {}, {}, context.temp_allocator)
	testing.expect_value(t, problem, "")
	testing.expect_value(t, cfg.base_url, "http://127.0.0.1:8080/v1")
	testing.expect_value(t, cfg.model, "")
	testing.expect_value(t, cfg.api_key, "")
}

@(test)
config_each_layer_overrides_the_one_below :: proc(t: ^testing.T) {
	home := make_dir(t)
	write_config(t, home, `{"base_url":"http://file/v1/","model":"file-model","api_key":"file-key"}`)

	cfg, problem := config.load(home, {}, {}, context.temp_allocator)
	testing.expect_value(t, problem, "")
	testing.expect_value(t, cfg.endpoint, config.Endpoint{"http://file/v1", "file-model", "file-key"})

	environment := config.Overrides{model = "env-model", api_key = "env-key"}
	cfg, problem = config.load(home, environment, {}, context.temp_allocator)
	testing.expect_value(t, problem, "")
	testing.expect_value(t, cfg.endpoint, config.Endpoint{"http://file/v1", "env-model", "env-key"})

	cfg, problem = config.load(home, environment, {model = "flag-model"}, context.temp_allocator)
	testing.expect_value(t, problem, "")
	testing.expect_value(t, cfg.endpoint, config.Endpoint{"http://file/v1", "flag-model", "env-key"})
}

@(test)
config_keeps_the_key_of_the_file_for_its_server :: proc(t: ^testing.T) {
	home := make_dir(t)
	write_config(t, home, `{"base_url":"http://file/v1/","api_key":"file-key"}`)
	Case :: struct {
		environment, flags: config.Overrides,
		key:                string,
	}
	for c in ([]Case{
		{{}, {base_url = "http://other/v1"}, ""},
		{{base_url = "http://other/v1"}, {}, ""},
		{{}, {base_url = "http://file/v1"}, "file-key"},
		{{base_url = "http://other/v1"}, {base_url = "http://file/v1/"}, "file-key"},
		{{api_key = "env-key"}, {base_url = "http://other/v1"}, "env-key"},
		{{}, {base_url = "http://other/v1", api_key = "flag-key"}, "flag-key"},
	}) {
		cfg, problem := config.load(home, c.environment, c.flags, context.temp_allocator)
		testing.expect_value(t, problem, "")
		testing.expect_value(t, cfg.api_key, c.key)
		testing.expect_value(t, cfg.secrets[0], c.key if c.key != "" else "file-key") // still redacted
	}

	// Without a URL in the file, the key is for the default server.
	home = make_dir(t)
	write_config(t, home, `{"api_key":"file-key"}`)
	cfg, _ := config.load(home, {}, {}, context.temp_allocator)
	testing.expect_value(t, cfg.api_key, "file-key")
	cfg, _ = config.load(home, {}, {base_url = "http://other/v1"}, context.temp_allocator)
	testing.expect_value(t, cfg.api_key, "")
}

@(test)
config_reads_environment_variables :: proc(t: ^testing.T) {
	names := [?]string {
		config.ENV_PROVIDER, config.ENV_BASE_URL, config.ENV_MODEL, config.ENV_API_KEY,
		config.ENV_ANTHROPIC_BASE_URL, config.ENV_ANTHROPIC_MODEL, config.ENV_ANTHROPIC_API_KEY,
		config.ENV_CONTEXT_TOKENS, config.ENV_MAX_TURNS, config.ENV_EFFORT,
	}
	values := [?]string{"anthropic", "http://env/v1", "env-model", "env-key", "https://claude", "claude-env", "claude-key", "9000", "7", "low"}
	for name, i in names {
		testing.expect_value(t, os.set_env(name, values[i]), nil)
	}
	defer for name in names {
		os.unset_env(name)
	}
	testing.expect_value(
		t,
		config.from_environment(context.temp_allocator),
		config.Overrides{"anthropic", "http://env/v1", "env-model", "env-key", "https://claude", "claude-env", "claude-key", "9000", "7", "low", "", false},
	)
}

@(test)
config_rejects_bad_settings :: proc(t: ^testing.T) {
	for content in ([]string{`{"model":`, `[]`, `{"model":1}`, `{"modle":"x"}`, `{} {}`, `{"base_url":"file:///etc"}`}) {
		home := make_dir(t)
		write_config(t, home, content)
		_, problem := config.load(home, {}, {}, context.temp_allocator)
		testing.expectf(t, problem != "", "accepted %s", content)
	}
	_, problem := config.load(make_dir(t), {api_key = "a\r\nX-Injected: 1"}, {}, context.temp_allocator)
	testing.expect(t, problem != "", "accepted a key with a line break")
}

@(test)
args_accepts_flags_anywhere :: proc(t: ^testing.T) {
	args, problem := config.parse_args({"--model", "m", "run", "--yes", "hello there", "--base-url=http://x/?a=b"}, context.temp_allocator)
	testing.expect_value(t, problem, "")
	testing.expect_value(t, args.command, config.Command.Run)
	testing.expect_value(t, args.prompt, "hello there")
	testing.expect_value(t, args.flags.model, "m")
	testing.expect_value(t, args.flags.base_url, "http://x/?a=b")
	testing.expect(t, args.assume_yes)

	args, problem = config.parse_args({"run", "--", "--yes"}, context.temp_allocator)
	testing.expect_value(t, problem, "")
	testing.expect_value(t, args.prompt, "--yes")
	testing.expect(t, !args.assume_yes)
}

@(test)
args_rejects_misuse :: proc(t: ^testing.T) {
	for argv in ([][]string{{"run"}, {"run", " "}, {"run", "a", "b"}, {"walk"}, {"--nope"}, {"--model"}, {"--model="}, {"--yes=1"}}) {
		_, problem := config.parse_args(argv, context.temp_allocator)
		testing.expectf(t, problem != "", "accepted %v", argv)
	}
}

@(test)
config_keeps_the_providers_apart :: proc(t: ^testing.T) {
	home := make_dir(t)
	write_config(t, home, `{"base_url":"http://file/v1","model":"file-model","api_key":"file-key","anthropic_model":"claude-file"}`)
	environment := config.Overrides{base_url = "http://env/v1", model = "env-model", anthropic_api_key = " claude-key\n"}

	// The local default stays, even with an Anthropic key around.
	cfg, problem := config.load(home, environment, {}, context.temp_allocator)
	testing.expect_value(t, problem, "")
	testing.expect_value(t, cfg.provider, config.Provider_Kind.OpenAI)
	testing.expect_value(t, cfg.endpoint, config.Endpoint{"http://env/v1", "env-model", ""})

	cfg, problem = config.load(home, environment, {provider = "anthropic"}, context.temp_allocator)
	testing.expect_value(t, problem, "")
	testing.expect_value(t, cfg.provider, config.Provider_Kind.Anthropic)
	testing.expect_value(t, cfg.endpoint, config.Endpoint{"https://api.anthropic.com", "claude-file", "claude-key"})
	testing.expect_value(t, len(cfg.secrets), 2)

	cfg, problem = config.load(home, environment, {provider = "anthropic", model = "claude-flag", anthropic_base_url = "https://proxy/"}, context.temp_allocator)
	testing.expect_value(t, problem, "")
	testing.expect_value(t, cfg.endpoint, config.Endpoint{"https://proxy", "claude-flag", "claude-key"})

	_, problem = config.load(home, environment, {provider = "anthropic", base_url = "http://other/v1"}, context.temp_allocator)
	testing.expect(t, problem != "", "--base-url was accepted for anthropic")
	_, problem = config.load(home, environment, {anthropic_base_url = "https://proxy"}, context.temp_allocator)
	testing.expect(t, problem != "", "--anthropic-base-url was accepted for openai")
	_, problem = config.load(home, environment, {provider = "other"}, context.temp_allocator)
	testing.expect(t, problem != "", "unknown provider was accepted")
}

@(test)
config_selects_the_provider_by_layer :: proc(t: ^testing.T) {
	home := make_dir(t)
	write_config(t, home, `{"provider":"anthropic"}`)
	key := config.Overrides{anthropic_api_key = "k"}
	cfg, _ := config.load(home, key, {}, context.temp_allocator)
	testing.expect_value(t, cfg.provider, config.Provider_Kind.Anthropic)
	testing.expect_value(t, cfg.model, config.DEFAULT_ANTHROPIC_MODEL)
	cfg, _ = config.load(home, {provider = "openai"}, {}, context.temp_allocator)
	testing.expect_value(t, cfg.provider, config.Provider_Kind.OpenAI)
	key.provider = "openai"
	cfg, _ = config.load(home, key, {provider = "anthropic"}, context.temp_allocator)
	testing.expect_value(t, cfg.provider, config.Provider_Kind.Anthropic)
}

@(test)
config_finds_the_anthropic_key :: proc(t: ^testing.T) {
	home := make_dir(t)
	flags := config.Overrides{provider = "anthropic"}
	_, problem := config.load(home, {}, flags, context.temp_allocator)
	testing.expect(t, strings.contains(problem, "auth login anthropic"), problem)

	testing.expect_value(t, credentials.store(home, "stored-key"), nil)
	cfg: config.Config
	cfg, problem = config.load(home, {}, flags, context.temp_allocator)
	testing.expect_value(t, problem, "")
	testing.expect_value(t, cfg.api_key, "stored-key")

	// The variable wins, but the stored key is still redacted.
	cfg, problem = config.load(home, {anthropic_api_key = "env-key"}, flags, context.temp_allocator)
	testing.expect_value(t, problem, "")
	testing.expect_value(t, cfg.api_key, "env-key")
	testing.expect(t, slice.contains(cfg.secrets, "stored-key"))

	// The other provider never gets it as its own key.
	cfg, problem = config.load(home, {anthropic_api_key = "env-key"}, {}, context.temp_allocator)
	testing.expect_value(t, problem, "")
	testing.expect_value(t, cfg.api_key, "")
	testing.expect_value(t, len(cfg.secrets), 2)
}

@(test)
config_sends_the_anthropic_key_only_to_safe_urls :: proc(t: ^testing.T) {
	home := make_dir(t)
	key := config.Overrides{anthropic_api_key = "k"}
	for url in ([]string{"https://proxy.example/x", "http://127.0.0.1:1", "http://localhost", "http://[::1]:80/"}) {
		_, problem := config.load(home, key, {provider = "anthropic", anthropic_base_url = url}, context.temp_allocator)
		testing.expectf(t, problem == "", "refused %s: %s", url, problem)
	}
	for url in ([]string{
		"http://proxy.example", "http://localhost.example", "http://127.0.0.1.example", "http://127.0.0.1@example",
		"http://localhost:x@example", "https://api.anthropic.com@example", "http://localhost\\@example", "ftp://localhost",
	}) {
		_, problem := config.load(home, key, {provider = "anthropic", anthropic_base_url = url}, context.temp_allocator)
		testing.expectf(t, problem != "", "accepted %s", url)
	}
}

@(test)
args_auth_never_takes_or_repeats_a_key :: proc(t: ^testing.T) {
	args, problem := config.parse_args({"auth", "login", "anthropic"}, context.temp_allocator)
	testing.expect_value(t, problem, "")
	testing.expect_value(t, args.command, config.Command.Login)
	args, problem = config.parse_args({"auth", "logout", "anthropic"}, context.temp_allocator)
	testing.expect_value(t, problem, "")
	testing.expect_value(t, args.command, config.Command.Logout)

	for argv in ([][]string {
		{"auth"}, {"auth", "login"}, {"auth", "login", "openai"},
		{"auth", "login", "sk-fake"}, {"auth", "login", "anthropic", "sk-fake"}, {"auth", "login", "anthropic", "--key=sk-fake"},
		{"--api-key=sk-fake"}, {"--api-key", "sk-fake"}, {"--anthropic-api-key=sk-fake", "auth", "login", "anthropic"},
	}) {
		_, problem = config.parse_args(argv, context.temp_allocator)
		testing.expectf(t, problem != "", "accepted %v", argv)
		testing.expectf(t, !strings.contains(problem, "sk-fake"), "repeated the key: %s", problem)
	}
}

@(test)
config_checks_numbers :: proc(t: ^testing.T) {
	home := make_dir(t)
	cfg, problem := config.load(home, {}, {}, context.temp_allocator)
	testing.expect(t, problem == "" && cfg.context_tokens == 128_000 && cfg.max_turns == 100)
	write_config(t, home, `{"context_tokens":50000,"max_turns":"5"}`)
	cfg, problem = config.load(home, {}, {max_turns = "6"}, context.temp_allocator)
	testing.expect(t, problem == "" && cfg.context_tokens == 50_000 && cfg.max_turns == 6, problem)
	write_config(t, home, `{"models":{"big":{"model":"x","context_tokens":200000}}}`)
	cfg, problem = config.load(home, {}, {model = "big"}, context.temp_allocator)
	testing.expect(t, problem == "" && cfg.context_tokens == 200_000, problem)
	cfg, problem = config.load(home, {}, {model = "big", context_tokens = "32000"}, context.temp_allocator)
	testing.expect(t, problem == "" && cfg.context_tokens == 32_000 && cfg.model == "x", problem)
	for flags in ([]config.Overrides{{context_tokens = "100"}, {context_tokens = "x"}, {max_turns = "0"}, {max_turns = "1.5"}}) {
		_, problem = config.load(home, {}, flags, context.temp_allocator)
		testing.expect(t, strings.contains(problem, "whole number"), problem)
	}
	put(t, join(home, ".config/openvoid/config.json"), `{"context_tokens":50000.5}`)
	_, problem = config.load(home, {}, {}, context.temp_allocator)
	testing.expect(t, problem != "")
}
