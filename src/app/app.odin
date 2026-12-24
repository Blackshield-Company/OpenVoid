// The files of the app that `openvoid serve` delivers. They are part of the program.
package app

File :: struct {
	path, type: string,
	data:       string,
}

@(rodata)
FILES := [?]File {
	{"/", "text/html; charset=utf-8", #load("page.html", string)},
	{"/app.js", "text/javascript; charset=utf-8", #load("app.js", string)},
	{"/app.css", "text/css; charset=utf-8", #load("app.css", string)},
	{"/manifest.json", "application/manifest+json", #load("manifest.json", string)},
	{"/worker.js", "text/javascript; charset=utf-8", #load("worker.js", string)},
	{"/icon.svg", "image/svg+xml", #load("icon.svg", string)},
}

// Only these files, no scripts in the page, and nothing from elsewhere: text of a
// model that got into the page as HTML could still not run or send anything.
HEADERS :: "Content-Security-Policy: default-src 'none'; script-src 'self'; style-src 'self'; img-src 'self' data:; " +
	"connect-src 'self'; manifest-src 'self'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'\r\n" +
	"X-Content-Type-Options: nosniff\r\n" +
	"Referrer-Policy: no-referrer\r\n" +
	"Cross-Origin-Resource-Policy: same-origin\r\n" +
	"Cache-Control: no-cache\r\n"

find :: proc(path: string) -> (file: File, ok: bool) {
	for each in FILES {
		if each.path == path {
			return each, true
		}
	}
	return
}
