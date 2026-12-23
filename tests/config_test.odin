package tests

import "core:os"
import "core:testing"

import "../src/config"

write_config :: proc(t: ^testing.T, home, content: string) {
	dir := join(home, ".config/openvoid")
	testing.expect_value(t, os.mkdir_all(dir), nil)
	put(t, join(dir, "config.json"), content)
}

@(test)
config_defaults_without_file :: proc(t: ^testing.T) {
	cfg, problem := config.load(make_dir(t), {}, {}, context.temp_allocator)
	testing.expect_value(t, problem, "")
	testing.expect_value(t, cfg.base_url, "http://127.0.0.1:8080/v1")
	testing.expect_value(t, cfg.model, "local-model")
	testing.expect_value(t, cfg.api_key, "")
}

@(test)
config_each_layer_overrides_the_one_below :: proc(t: ^testing.T) {
	home := make_dir(t)
	write_config(t, home, `{"base_url":"http://file/v1/","model":"file-model","api_key":"file-key"}`)

	cfg, problem := config.load(home, {}, {}, context.temp_allocator)
	testing.expect_value(t, problem, "")
	testing.expect_value(t, cfg, config.Config{"http://file/v1", "file-model", "file-key"})

	environment := config.Overrides{model = "env-model", api_key = "env-key"}
	cfg, problem = config.load(home, environment, {}, context.temp_allocator)
	testing.expect_value(t, problem, "")
	testing.expect_value(t, cfg, config.Config{"http://file/v1", "env-model", "env-key"})

	cfg, problem = config.load(home, environment, {model = "flag-model"}, context.temp_allocator)
	testing.expect_value(t, problem, "")
	testing.expect_value(t, cfg, config.Config{"http://file/v1", "flag-model", "env-key"})
}

@(test)
config_reads_environment_variables :: proc(t: ^testing.T) {
	names := [?]string{config.ENV_BASE_URL, config.ENV_MODEL, config.ENV_API_KEY}
	values := [?]string{"http://env/v1", "env-model", "env-key"}
	for name, i in names {
		testing.expect_value(t, os.set_env(name, values[i]), nil)
	}
	defer for name in names {
		os.unset_env(name)
	}
	testing.expect_value(
		t,
		config.from_environment(context.temp_allocator),
		config.Overrides{"http://env/v1", "env-model", "env-key"},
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
