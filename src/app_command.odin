package main

import "core:crypto"
import "core:crypto/hmac"
import "core:encoding/hex"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:time"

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
