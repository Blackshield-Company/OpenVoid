package tests

import "core:os"
import "core:testing"

@(test)
acp_serves_an_editor :: proc(t: ^testing.T) {
	home, project := make_project(t)
	program := os.get_env("OPENVOID_BIN", context.temp_allocator)
	state, stdout, stderr, err := os.process_exec({command = {"/usr/bin/python3", "-I", #directory + "acp_check.py", program, home, project}}, context.temp_allocator)
	testing.expect_value(t, err, nil)
	testing.expectf(t, state.exit_code == 0, "%s%s", string(stdout), string(stderr))
}
