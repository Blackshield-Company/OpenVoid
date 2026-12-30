package tests

import "core:fmt"
import "core:net"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

import "../src/permissions"
import "../src/sandbox"
import "../src/tools"

// These tests run the real bubblewrap.
Box :: struct {
	home, root: string,
	gate:                permissions.Gate,
	readable:            []string,
}

make_box :: proc(t: ^testing.T, root := "project", network := true) -> (box: Box) {
	box.home = make_dir(t)
	box.root = join(box.home, root) if root != "" else box.home
	os.mkdir_all(join(box.home, "project"))
	os.mkdir_all(join(box.home, ".ssh"))
	put(t, join(box.home, ".ssh/id"), "PRIVATE")
	put(t, join(box.home, "secret"), "PRIVATE")
	enclose(t, &box, network)
	return
}

enclose :: proc(t: ^testing.T, box: ^Box, network := true) {
	stores := permissions.credential_stores(box.home, context.temp_allocator)
	wrapper, ok := sandbox.make_wrapper({box.root, box.home, stores, network, box.readable, "", ""}, context.temp_allocator)
	if !ok {
		testing.fail_now(t, "bubblewrap does not work here")
	}
	box.gate = {root = box.root, home = box.home, stores = stores, isolation = .Sandboxed, wrapper = wrapper}
}

in_box :: proc(box: ^Box, command: string, timeout := 20 * time.Second) -> tools.Result {
	return tools.shell(box.root, command, timeout, context.temp_allocator, .Sandboxed, box.gate.wrapper)
}

@(test)
sandbox_lets_ordinary_commands_work :: proc(t: ^testing.T) {
	box := make_box(t)
	result := in_box(&box, "pwd; echo hi > made; echo x > /tmp/scratch && cat /tmp/scratch; ls /usr/bin/env; exit 3")
	testing.expect_value(t, result.output, fmt.tprintf("exit code: 3\n%s\nx\n/usr/bin/env\n", box.root))
	testing.expect_value(t, get(join(box.root, "made")), "hi\n")
}

@(test)
sandbox_hides_the_home_directory :: proc(t: ^testing.T) {
	box := make_box(t)
	testing.expect_value(t, os.symlink("../secret", join(box.root, "link")), nil)
	testing.expect_value(t, os.symlink(join(box.home, ".ssh"), join(box.root, "keys")), nil)
	result := in_box(&box, fmt.tprintf(
		"cat ../secret; cat link; cat keys/id; cat %s/.ssh/id; cat /proc/1/root%s/secret; cat /proc/self/root%s/secret; cat /proc/%d/root%s/secret; ls -A ..",
		box.home, box.home, box.home, os.get_pid(), box.home,
	))
	testing.expect(t, !strings.contains(result.output, "PRIVATE"), result.output)
	testing.expect(t, strings.has_suffix(result.output, "\nproject\n"), result.output)

	// Writes there succeed, but go to a throwaway directory.
	in_box(&box, "echo x > ../planted; echo x > ../secret; echo x > ~/.bashrc; echo x > link")
	testing.expect_value(t, get(join(box.home, "secret")), "PRIVATE")
	testing.expect(t, !os.exists(join(box.home, "planted")) && !os.exists(join(box.home, ".bashrc")))
}

@(test)
sandbox_keeps_the_system_read_only :: proc(t: ^testing.T) {
	box := make_box(t)
	outside := make_dir(t) // not in this home, so visible but read-only
	if permissions.within("/tmp", outside) {
		// The sandbox has a /tmp of its own, where this would prove nothing.
		err: os.Error
		outside, err = os.make_directory_temp("/var/tmp", "openvoid-test-*", context.temp_allocator)
		testing.expect_value(t, err, nil)
	}
	defer os.remove_all(outside)
	put(t, join(outside, "file"), "original")
	testing.expect_value(t, os.symlink(join(outside, "file"), join(box.root, "link")), nil)
	mark := fmt.tprintf("/tmp/openvoid-test-%d", os.get_pid())
	result := in_box(&box, fmt.tprintf(
		"cat link; echo x > link && echo ESCAPED; echo x > %s/new && echo ESCAPED; rm -f %s/file && echo ESCAPED; " +
		// Before mount, because some versions of it make /run/mount.
		"ls -A /tmp; ls -A /run | grep -vxE 'systemd|current-system|NetworkManager|resolvconf' && echo ESCAPED; " +
		"mount -o remount,rw / && echo ESCAPED; echo x > %s; true",
		outside, outside, mark,
	))
	testing.expect(t, strings.contains(result.output, "\noriginal"), result.output)
	testing.expect(t, !strings.contains(result.output, "ESCAPED"), result.output)
	testing.expect_value(t, get(join(outside, "file")), "original")
	testing.expect(t, !os.exists(join(outside, "new")))
	testing.expect(t, !os.exists(mark), "/tmp is shared with the host")
}

@(test)
sandbox_separates_processes_and_privileges :: proc(t: ^testing.T) {
	box := make_box(t)
	result := in_box(&box, fmt.tprintf(
		"kill -0 %d && echo ESCAPED; unshare --user true && echo ESCAPED; nsenter --target 1 --user true && echo ESCAPED; " +
		"grep CapEff /proc/self/status",
		os.get_pid(),
	))
	testing.expect(t, !strings.contains(result.output, "ESCAPED"), result.output)
	testing.expect(t, strings.contains(result.output, "CapEff:\t0000000000000000"), result.output)
}

@(test)
sandbox_kills_processes_that_leave_the_group :: proc(t: ^testing.T) {
	box := make_box(t)
	start := time.tick_now()
	result := in_box(&box, "setsid sh -c 'sleep 1; touch survived' & echo done")
	testing.expect_value(t, result.output, "exit code: 0\ndone\n")
	result = in_box(&box, "setsid sh -c 'sleep 1; touch survived' & sleep 30", 200 * time.Millisecond)
	testing.expect(t, strings.has_prefix(result.output, "command was killed after"), result.output)
	testing.expect(t, time.tick_since(start) < 5 * time.Second)
	time.sleep(1500 * time.Millisecond)
	testing.expect(t, !os.exists(join(box.root, "survived")))
}

@(test)
sandbox_removes_secret_variables :: proc(t: ^testing.T) {
	names := []string{"GITHUB_TOKEN", "AWS_SECRET_ACCESS_KEY", "db_password", "SSH_AUTH_SOCK", "OPENVOID_API_KEY", "ANTHROPIC_API_KEY"}
	for name in names {
		os.set_env(name, "PRIVATE")
	}
	os.set_env("DATABASE_URL", "postgres://me:PRIVATE@db/x")
	os.set_env("PLAIN_SETTING", "kept")
	defer {
		for name in names {
			os.unset_env(name)
		}
		os.unset_env("DATABASE_URL")
		os.unset_env("PLAIN_SETTING")
	}
	box := make_box(t)
	result := in_box(&box, "env; cat /proc/*/environ | tr '\\0' '\\n'")
	testing.expect(t, !strings.contains(result.output, "PRIVATE"), result.output)
	testing.expect(t, strings.contains(result.output, "PLAIN_SETTING=kept"), result.output)

	testing.expect(t, !sandbox.is_secret_variable("PATH", "/usr/bin"))
	testing.expect(t, !sandbox.is_secret_variable("GIT_AUTHOR_NAME", "me") && sandbox.is_secret_variable("AUTHORIZATION", "x"))
	testing.expect(t, !sandbox.is_secret_variable("PROXY", "http://host:80/a@b:c"))
	testing.expect(t, sandbox.is_secret_variable("PROXY", "http://me:pw@host"))
}

@(test)
sandbox_can_cut_the_network :: proc(t: ^testing.T) {
	socket, err := net.listen_tcp({net.IP4_Loopback, 0})
	testing.expect_value(t, err, nil)
	defer net.close(socket)
	endpoint, _ := net.bound_endpoint(socket)
	command := fmt.tprintf("bash -c ': < /dev/tcp/127.0.0.1/%d' && echo CONNECTED", endpoint.port)

	online := make_box(t)
	result := in_box(&online, command)
	testing.expect(t, strings.contains(result.output, "CONNECTED"), result.output)
	offline := make_box(t, network = false)
	result = in_box(&offline, command)
	testing.expect(t, !strings.contains(result.output, "CONNECTED"), result.output)
}

@(test)
sandbox_hides_credential_stores_in_the_workspace :: proc(t: ^testing.T) {
	box := make_box(t, root = "") // the workspace is the home directory
	testing.expect_value(t, os.mkdir_all(join(box.home, "dotfiles/aws")), nil)
	put(t, join(box.home, "dotfiles/aws/credentials"), "PRIVATE")
	testing.expect_value(t, os.symlink("dotfiles/aws", join(box.home, ".aws")), nil)
	put(t, join(box.home, "secret"), "in the workspace")
	enclose(t, &box)

	result := in_box(&box, "cat secret .ssh/id .aws/credentials dotfiles/aws/credentials; umount .ssh; rm -rf .ssh dotfiles; echo x > .ssh/planted")
	testing.expect(t, strings.contains(result.output, "in the workspace"), result.output)
	testing.expect(t, !strings.contains(result.output, "PRIVATE"), result.output)
	testing.expect_value(t, get(join(box.home, ".ssh/id")), "PRIVATE")
	testing.expect_value(t, get(join(box.home, "dotfiles/aws/credentials")), "PRIVATE")
	testing.expect(t, !os.exists(join(box.home, ".ssh/planted")))

	// Nor under a new name.
	in_box(&box, "mv dotfiles moved; mv .ssh moved-ssh; true")
	result = in_box(&box, "cat moved/aws/credentials moved-ssh/id; true")
	testing.expect(t, !strings.contains(result.output, "PRIVATE"), result.output)
	testing.expect_value(t, get(join(box.home, "dotfiles/aws/credentials")), "PRIVATE")
}

@(test)
sandbox_works_for_broad_workspaces :: proc(t: ^testing.T) {
	box := make_box(t)
	for root in ([]string{"/", "/tmp", "/home"}) {
		box.root = root
		enclose(t, &box)
		result := in_box(&box, fmt.tprintf("pwd; cat %s/.ssh/id; true", box.home))
		testing.expect(t, strings.has_prefix(result.output, fmt.tprintf("exit code: 0\n%s\n", root)), result.output)
		testing.expect(t, !strings.contains(result.output, "PRIVATE"), result.output)
	}
}

@(test)
sandbox_shows_the_scripts_of_skills :: proc(t: ^testing.T) {
	box := make_box(t)
	folder := join(box.home, ".config/openvoid/bundles/one")
	testing.expect_value(t, os.mkdir_all(join(folder, "skills/a")), nil)
	put(t, join(folder, "skills/a/run.sh"), "echo works")
	put(t, join(folder, "skills/a/.env"), "PRIVATE")
	put(t, join(folder, "mcp.json"), "PRIVATE")
	put(t, join(box.home, ".config/openvoid/config.json"), "PRIVATE")
	box.readable = {folder}
	enclose(t, &box)
	result := in_box(&box, fmt.tprintf(
		"cd %s; sh skills/a/run.sh; echo x > skills/a/run.sh; cat skills/a/.env mcp.json ../../config.json; ls -A ../..", folder))
	testing.expect(t, strings.contains(result.output, "works"), result.output)
	testing.expect(t, !strings.contains(result.output, "PRIVATE"), result.output)
	testing.expect_value(t, get(join(folder, "skills/a/run.sh")), "echo works")

	// They may change while a session runs.
	options := sandbox.Options{root = box.root, home = box.home, stores = box.gate.stores, readable = box.readable}
	box.gate.wrap, box.gate.wrap_data = sandbox.wrap, &options
	os.remove(join(folder, "mcp.json"))
	put(t, join(folder, ".env"), "PRIVATE")
	box.gate.wrapper = permissions.wrapper(&box.gate)
	result = in_box(&box, fmt.tprintf("cat %s/.env 2>/dev/null; echo fine", folder))
	testing.expect_value(t, result.output, "exit code: 0\nfine\n")
}
