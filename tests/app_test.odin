package tests

import "core:log"
import "core:os"
import "core:testing"

@(test)
app_works_in_a_browser :: proc(t: ^testing.T) {
	if !os.exists("/usr/bin/chromium") {
		log.warn("not tested: there is no /usr/bin/chromium")
		return
	}
	home, project := make_project(t)
	program := os.get_env("OPENVOID_BIN", context.temp_allocator)
	state, stdout, stderr, err := os.process_exec({command = {"/usr/bin/python3", "-I", #directory + "app_check.py", program, home, project}}, context.temp_allocator)
	testing.expect_value(t, err, nil)
	testing.expectf(t, state.exit_code == 0, "%s%s", string(stdout), string(stderr))
}
