package tests

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

import "../src/images"
import "../src/permissions"
import "../src/provider"
import "../src/tools"
import "../src/trust"

PNG :: "\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR\x00\x00\x02\x80\x00\x00\x01\xe0\x08\x02\x00\x00\x00"

@(test)
pictures_are_known_by_their_header :: proc(t: ^testing.T) {
	for c in ([]struct{data, type: string, width, height: int} {
		{PNG, "image/png", 640, 480},
		{"GIF89a\x80\x02\xe0\x01rest", "image/gif", 640, 480},
		{"\xff\xd8\xff\xe0\x00\x04ab\xff\xff\xc4\x00\x02\xff\xc2\x00\x0b\x08\x01\xe0\x02\x80\x03", "image/jpeg", 640, 480},
		{"RIFF\x00\x00\x00\x00WEBPVP8X\x0a\x00\x00\x00\x00\x00\x00\x00\x7f\x02\x00\xdf\x01\x00", "image/webp", 640, 480},
		{"RIFF\x00\x00\x00\x00WEBPVP8L\x0a\x00\x00\x00\x2f\x7f\xc2\x77\x00\x00\x00\x00\x00\x00", "image/webp", 640, 480},
		{"RIFF\x00\x00\x00\x00WEBPVP8 \x0a\x00\x00\x00\x00\x00\x00\x9d\x01\x2a\x80\x02\xe0\x01", "image/webp", 640, 480},
	}) {
		type, width, height, ok := images.identify(transmute([]byte)c.data)
		testing.expectf(t, ok && type == c.type && width == c.width && height == c.height, "%q: %v %v %v %v", c.data, ok, type, width, height)
		// Cut off anywhere, it must neither crash nor invent a size.
		for end in 0 ..< len(c.data) {
			_, w, h, whole := images.identify(transmute([]byte)c.data[:end])
			testing.expect(t, !whole || w == c.width && h == c.height)
		}
	}
	for text in ([]string{"", "text", "%PDF-1.7", "\xff\xd8\xff", "RIFF\x00\x00\x00\x00WAVEfmt 0000000000000000", "\xff\xd8\xff\xe0\x00\x00\x00\x00\x00\x00\x00\x00\x00"}) {
		_, _, _, ok := images.identify(transmute([]byte)text)
		testing.expectf(t, !ok, "%q", text)
	}
	_, problem := images.encode(transmute([]byte)strings.concatenate({PNG, strings.repeat("x", images.MAX_BYTES, context.temp_allocator)}, context.temp_allocator), context.temp_allocator)
	testing.expect(t, strings.contains(problem, "too large"), problem)
	for text in ([]string{"", "abc", "?", "aGVsbG8="}) {
		_, problem = images.decode(text, context.temp_allocator)
		testing.expectf(t, problem != "", "%q", text)
	}
}

@(test)
pictures_reach_both_providers :: proc(t: ^testing.T) {
	picture := []provider.Image{{"image/png", "QUJD", 640, 480}}
	request := provider.Request{messages = {
		{role = .User, content = "look", images = picture},
		{role = .Assistant, tool_calls = {{"a", "read_file", "{}"}, {"b", "read_file", "{}"}}},
		{role = .Tool, content = "first", tool_call_id = "a", images = picture},
		{role = .Tool, content = "second", tool_call_id = "b"},
	}}
	body, ok := provider.encode_request("m", request, context.temp_allocator)
	text := string(body)
	testing.expect(t, ok && strings.contains(text, `"content":[{"type":"text","text":"look"},{"type":"image_url","image_url":{"url":"data:image/png;base64,QUJD"}}]`), text)
	testing.expect(t, strings.contains(text, `"content":"first"`), text)
	// After both results, not between them.
	testing.expect(t, strings.index(text, "pictures from the tool results") > strings.index(text, `"content":"second"`), text)

	body, ok = provider.anthropic_encode("m", request, context.temp_allocator)
	text = string(body)
	IMAGE :: `{"type":"image","source":{"type":"base64","media_type":"image/png","data":"QUJD"}},`
	testing.expect(t, ok && strings.contains(text, `"content":[` + IMAGE + `{"type":"text","text":"look"}]`), text)
	testing.expect(t, strings.contains(text, `"tool_use_id":"a","content":[` + IMAGE + `{"type":"text","text":"first"}]}`), text)
}

@(private = "file")
count_pictures :: proc(request: string) -> int {
	return strings.count(request, "data:image/png;base64,iVBOR")
}

// From the prompt, from a tool, after a restart, and to a server that has no use
// for them.
@(test)
pictures_in_a_session :: proc(t: ^testing.T) {
	home := make_dir(t)
	project := join(home, "project")
	testing.expect_value(t, os.mkdir_all(project), nil)
	put(t, join(project, "a.png"), PNG)
	put(t, join(home, "shot.png"), PNG)
	put(t, join(home, "private.txt"), "PRIVATE")
	READ :: `{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"a","function":{"name":"read_file","arguments":"{\"path\":\"a.png\"}"}}]},"finish_reason":"tool_calls"}]}`
	fine := event_stream(OK_REPLY, "[DONE]")
	server: Fake_Server
	server_start(t, &server, {
		event_stream(READ, "[DONE]"), fine,
		fine,
		error_reply(400, `{"error":{"message":"this model takes no image input"}}`), fine,
		fine,
		fine,
	})
	url := fmt.tprintf("%s/v1", server.url)
	run :: proc(t: ^testing.T, home, project, url: string, options: ..string) {
		argv := make([dynamic]string, context.temp_allocator)
		append(&argv, "--trust", "--base-url", url)
		append(&argv, ..options)
		code, _, stderr := run_program(t, home, project, {}, argv[:])
		testing.expect(t, code == 0, stderr)
	}
	run(t, home, project, url, "--yes", "run", "see @a.png and @~/shot.png, @~/private.txt")
	run(t, home, project, url, "-c", "run", "again")
	run(t, home, project, url, "-c", "run", "now @a.png")
	run(t, home, project, url, "-c", "run", "and now")
	run(t, home, project, url, "run", "not without a yes: @~/shot.png")
	requests := server_stop(&server)
	if !testing.expect_value(t, len(requests), 7) {
		return
	}
	for count, i in ([]int{2, 3, 3, 4, 3, 3, 0}) {
		testing.expectf(t, count_pictures(requests[i]) == count, "request %d has %d pictures, not %d", i, count_pictures(requests[i]), count)
	}
	testing.expect(t, !strings.contains(requests[0], "PRIVATE"))
	testing.expect(t, strings.contains(requests[4], "did not accept the pictures") && strings.contains(requests[5], "did not accept the pictures"))
	testing.expect(t, strings.contains(requests[6], "not readable"))
}

@(test)
only_some_errors_are_about_pictures :: proc(t: ^testing.T) {
	for text in ([]string{"HTTP 400 from the server: image input is not supported", "HTTP 500 from the server: Multimodal data", "HTTP 422 from the server: unknown variant `image_url`"}) {
		testing.expect(t, provider.is_about_images({.Failed, text}), text)
	}
	for text in ([]string{"HTTP 400 from the server: too long", "HTTP 503 from the server: image", "request failed: image", ""}) {
		testing.expect(t, !provider.is_about_images({.Failed, text}), text)
	}
	gate := permissions.Gate{root = make_dir(t)}
	put(t, join(gate.root, "a.png"), PNG)
	result := tools.execute(&gate, "read_file", `{"path":"a.png"}`, context.temp_allocator)
	testing.expect(t, len(result.images) == 1 && result.output == "image/png, 640 x 480 pixels", result.output)
}

@(test)
pictures_from_the_clipboard :: proc(t: ^testing.T) {
	home, project := make_project(t)
	testing.expect_value(t, trust.remember(home, project), "")
	put(t, join(home, "clip"), PNG)
	put(t, join(home, "wl-paste"), fmt.tprintf("#!/bin/sh\ncat %s/clip\n", home))
	testing.expect_value(t, os.change_mode(join(home, "wl-paste"), os.perm(0o700)), nil)
	server: Fake_Server
	server_start(t, &server, {event_stream(OK_REPLY, "[DONE]"), event_stream(OK_REPLY, "[DONE]")})
	_, screen := converse(t, home, project, {fmt.tprintf("PATH=%s:/usr/bin:/bin", home)}, {"--base-url", fmt.tprintf("%s/v1", server.url)}, {
		{"\n> ", "/paste\n"}, {"640 x 480", ""}, {"> ", "first\n"}, {"fine", ""}, {"> ", "second\n"}, {"fine", "/exit\n"},
	})
	requests := server_stop(&server)
	if testing.expect(t, len(requests) == 2, screen) {
		// Once in the conversation, not again with every prompt.
		testing.expect(t, count_pictures(requests[0]) == 1 && count_pictures(requests[1]) == 1)
	}
}
