package tests

import "core:testing"

import "../src/provider"
import "../src/session"

@(test)
markdown_formats_messages_tools_and_images :: proc(t: ^testing.T) {
	messages := []provider.Message{
		{role = .System, content = "not exported"},
		{role = .User, content = " \nhello \n", images = {{type = "image/png", width = 10, height = 20}}},
		{role = .User, content = "remember", automatic = true},
		{role = .Assistant, content = "\n answer \t"},
		{role = .Assistant, tool_calls = {{id = "call-1", name = "read_file", arguments = `{"path":"x"}`}}},
		{role = .Tool, content = "done\n\n", tool_call_id = "call-1"},
		{role = .Tool, content = "bad", failed = true},
	}
	expected := "## Prompt\n\nhello\n\n" +
		"(Picture: image/png, 10 x 20 pixels)\n\n" +
		"## Note\n\nremember\n\n" +
		"## Answer\n\nanswer\n\n" +
		"## Answer\n\nTool `read_file`:\n\n```\n{\"path\":\"x\"}\n```\n\n" +
		"Result:\n\n```\ndone\n```\n\n" +
		"Result (failed):\n\n```\nbad\n```\n\n"
	testing.expect_value(t, session.to_markdown(messages, context.temp_allocator), expected)
}

@(test)
markdown_fence_is_longer_than_embedded_backticks :: proc(t: ^testing.T) {
	messages := []provider.Message{{role = .Tool, content = "before\n```\nafter\n````\n\n"}}
	expected := "Result:\n\n`````\nbefore\n```\nafter\n````\n`````\n\n"
	testing.expect_value(t, session.to_markdown(messages, context.temp_allocator), expected)
}
