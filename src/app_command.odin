package main

import "core:crypto"
import "core:crypto/hmac"
import "core:encoding/hex"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:time"

import "app"
import "qr"
import "textutil"
import "userfile"
import "web"

@(private = "file")
PROOF_PATH :: "/proof/"

// Shows a program that knows the token that this server knows it too, without
// giving it away: "/proof/<64 hex digits>" gets a code made from both. The port is
// in it, so that nobody can pass the question on to the real server.
app_proof :: proc(token, path: string, port: int) -> (proof: string, ok: bool) {
	if !strings.has_prefix(path, PROOF_PATH) || len(path) != len(PROOF_PATH) + 64 {
		return
	}
	code: [32]byte
	hmac.sum(.SHA256, code[:], transmute([]byte)fmt.tprintf("openvoid app %d %s", port, path[len(PROOF_PATH):]), transmute([]byte)token)
	return string(hex.encode(code[:], context.temp_allocator)), true
}

// Whether the server on this port is an OpenVoid of this user.
app_is_ours :: proc(token: string, port: int) -> bool {
	bytes: [32]byte
	crypto.rand_bytes(bytes[:])
	path := fmt.tprintf("%s%s", PROOF_PATH, string(hex.encode(bytes[:], context.temp_allocator)))
	reply := web.request("GET", fmt.tprintf("http://127.0.0.1:%d%s", port, path), timeout = 3 * time.Second)
	expected, _ := app_proof(token, path, port)
	return reply.status == 200 && crypto.compare_constant_time(transmute([]byte)reply.body, transmute([]byte)expected) == 1
}

// Shows the app. Other users can read the arguments of a program, so the token goes
// to the browser in a file that only this user can read.
open_app :: proc(home, token: string, port: int) -> (problem: string) {
	address := fmt.tprintf("http://127.0.0.1:%d/", port)
	path := fmt.tprintf("%s/.config/openvoid/app.html", home)
	page := fmt.tprintf("<!doctype html><meta charset=\"utf-8\"><meta name=\"referrer\" content=\"no-referrer\"><title>OpenVoid</title><script>location.replace(\"%s#token=%s\")</script>\n", address, token)
	if userfile.store(path, transmute([]byte)page) != nil {
		return fmt.tprintf("cannot write %s", path)
	}
	if os.get_env("DISPLAY", context.temp_allocator) == "" && os.get_env("WAYLAND_DISPLAY", context.temp_allocator) == "" {
		return fmt.tprintf("there is no display here; open %s and enter the token", address)
	}
	encoded, _ := strings.replace_all(web.encode(path), "%2F", "/", context.temp_allocator)
	// These can show a page in a window of its own.
	for browser in ([]string{"chromium", "google-chrome-stable", "google-chrome", "brave", "brave-browser", "microsoft-edge-stable", "vivaldi-stable"}) {
		if _, err := os.process_start({command = {browser, fmt.tprintf("--app=file://%s", encoded)}}); err == nil {
			return
		}
	}
	if _, err := os.process_start({command = {"xdg-open", path}}); err != nil {
		return fmt.tprintf("no browser was found; open %s and enter the token", address)
	}
	return
}

// `openvoid serve phone`: a code for the camera of a phone, with the address of the
// app and the token. Without an address it asks Tailscale for one.
phone_command :: proc(home, port_text, given: string) -> int {
	port, is_number := SERVE_PORT, true
	if port_text != "" {
		port, is_number = strconv.parse_int(port_text, 10)
	}
	if !is_number || port < 1 || port > 65535 {
		fmt.eprintln("openvoid: --port needs a number up to 65535")
		return EXIT_USAGE
	}
	token, problem := server_token(home)
	if problem != "" {
		fmt.eprintfln("openvoid: %s", problem)
		return EXIT_FAILURE
	}
	address := strings.trim_right(given, "/")
	if address == "" {
		public: bool
		address, public = tailscale_address(port)
		if public {
			fmt.eprintfln("openvoid: Tailscale shows port %d to the whole internet (Funnel). End that first: tailscale funnel reset", port)
			return EXIT_FAILURE
		}
		if address == "" {
			fmt.eprintfln("Your phone needs a safe way to this computer. With Tailscale on both:\n\n  tailscale serve --bg %d\n\nThen run this again. Or give the address of another tunnel: openvoid serve phone https://...", port)
			return EXIT_FAILURE
		}
	}
	host := strings.trim_prefix(address, "https://")
	// Anything else would send the token over the network for all to read.
	if host == address || host == "" || strings.contains_any(host, "/#?@ \\") || textutil.printable_line(host, context.temp_allocator) != host {
		fmt.eprintln("openvoid: the address must look like https://computer.example")
		return EXIT_USAGE
	}
	code, fits := qr.encode(fmt.tprintf("https://%s/#token=%s", host, token))
	if !fits {
		fmt.eprintln("openvoid: the address is too long")
		return EXIT_USAGE
	}
	fmt.print(qr.draw(&code, context.temp_allocator))
	fmt.printfln("\nScan this with the camera of your phone. It opens https://%s/ and lets the phone in.\nThe code is a key to this computer: show it to nobody.", host)
	return 0
}

// The address under which Tailscale brings other devices of the user to this port.
@(private = "file")
tailscale_address :: proc(port: int) -> (address: string, public: bool) {
	state, stdout, _, err := os.process_exec({command = {"tailscale", "serve", "status", "--json"}}, context.temp_allocator)
	if err != nil || state.exit_code != 0 {
		return
	}
	status, ok := textutil.parse_object(string(stdout), context.temp_allocator)
	if !ok {
		return
	}
	look :: proc(part: json.Object, port: int) -> (address: string, public: bool) {
		hosts, _ := part["Web"].(json.Object)
		funnels, _ := part["AllowFunnel"].(json.Object)
		for host, value in hosts {
			web, _ := value.(json.Object)
			handlers, _ := web["Handlers"].(json.Object)
			root, _ := handlers["/"].(json.Object)
			target, _ := textutil.string_field(root, "Proxy")
			if target != fmt.tprintf("http://127.0.0.1:%d", port) && target != fmt.tprintf("http://localhost:%d", port) {
				continue
			}
			if open, _ := funnels[host].(json.Boolean); open {
				return "", true
			}
			// Another port may be without encryption.
			if name := strings.trim_suffix(host, ":443"); name != host {
				address = fmt.tprintf("https://%s", name)
			}
		}
		return
	}
	address, public = look(status, port)
	sessions, _ := status["Foreground"].(json.Object) // `tailscale serve` without --bg
	for _, value in sessions {
		part, _ := value.(json.Object)
		other, other_public := look(part, port)
		address = other if address == "" else address
		public ||= other_public
	}
	return
}

// `openvoid app install`: an entry for the menu of the desktop.
install_app :: proc(home: string) -> int {
	MARK :: "X-OpenVoid=true"
	program, err := os.get_executable_path(context.allocator)
	if err != nil {
		fmt.eprintln("openvoid: cannot find its own program")
		return EXIT_FAILURE
	}
	// A script of the user with the same name may add options, so it goes first.
	paths := os.get_env("PATH", context.temp_allocator)
	for folder in strings.split_iterator(&paths, ":") {
		candidate := fmt.tprintf("%s/openvoid", folder)
		if info, stat_err := os.stat(candidate, context.temp_allocator); strings.has_prefix(folder, "/") && stat_err == nil && info.type == .Regular && info.mode & os.perm(0o100) != {} {
			program = strings.clone(candidate)
			break
		}
	}
	if strings.contains_any(program, "\"`$\\%\n") {
		fmt.eprintfln("openvoid: the path of the program has characters that a menu entry cannot have")
		return EXIT_FAILURE
	}
	entry := fmt.tprintf("%s/.local/share/applications/openvoid.desktop", home)
	icon := fmt.tprintf("%s/.local/share/icons/hicolor/scalable/apps/openvoid.svg", home)
	if old, read_err := os.read_entire_file(entry, context.temp_allocator); read_err == nil && !strings.contains(string(old), MARK) {
		fmt.eprintfln("openvoid: %s is not from OpenVoid, so it stays as it is", entry)
		return EXIT_FAILURE
	}
	drawing, _ := app.find("/icon.svg")
	text := fmt.tprintf("[Desktop Entry]\nType=Application\nName=OpenVoid\nComment=Coding agent\nExec=\"%s\" app\nIcon=openvoid\nTerminal=false\nCategories=Development;\n%s\n", program, MARK)
	for file in ([][2]string{{icon, drawing.data}, {entry, text}}) {
		if make_err := os.make_directory_all(os.dir(file[0])); make_err != nil && make_err != .Exist {
			fmt.eprintfln("openvoid: cannot make the folder of %s", file[0])
			return EXIT_FAILURE
		}
		if os.write_entire_file(file[0], transmute([]byte)file[1]) != nil {
			fmt.eprintfln("openvoid: cannot write %s", file[0])
			return EXIT_FAILURE
		}
	}
	fmt.printfln("OpenVoid is in the menu of your desktop now. To take it out, delete\n%s\n%s", entry, icon)
	return 0
}
