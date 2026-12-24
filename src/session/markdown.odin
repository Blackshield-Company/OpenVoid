package session

import "core:fmt"
import "core:strings"

import "../provider"

// A conversation for people to read.
to_markdown :: proc(messages: []provider.Message, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	for message in messages {
		defer for image in message.images {
			fmt.sbprintf(&b, "(Picture: %s, %d x %d pixels)\n\n", image.type, image.width, image.height)
		}
		switch message.role {
		case .System:
		case .User:
			strings.write_string(&b, "## Note\n\n" if message.automatic else "## Prompt\n\n")
			strings.write_string(&b, strings.trim_space(message.content))
			strings.write_string(&b, "\n\n")
		case .Assistant:
			strings.write_string(&b, "## Answer\n\n")
			if text := strings.trim_space(message.content); text != "" {
				fmt.sbprintf(&b, "%s\n\n", text)
			}
			for call in message.tool_calls {
				fmt.sbprintf(&b, "Tool `%s`:\n\n", call.name)
				write_fenced(&b, call.arguments)
			}
		case .Tool:
			strings.write_string(&b, "Result (failed):\n\n" if message.failed else "Result:\n\n")
			write_fenced(&b, message.content)
		}
	}
	return strings.to_string(b)
}

// The fence is longer than any in the text.
@(private)
write_fenced :: proc(b: ^strings.Builder, text: string) {
	longest, run := 2, 0
	for i in 0 ..< len(text) {
		run = run + 1 if text[i] == '`' else 0
		longest = max(longest, run)
	}
	fence := strings.repeat("`", longest + 1, context.temp_allocator)
	fmt.sbprintf(b, "%s\n%s\n%s\n\n", fence, strings.trim_right(text, "\n"), fence)
}
