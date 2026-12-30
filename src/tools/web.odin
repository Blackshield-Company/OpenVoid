package tools

import "base:runtime"
import "core:c"
import "core:encoding/json"
import "core:fmt"
import "core:net"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:unicode/utf8"
import "vendor:curl"

import "../interrupt"
import "../permissions"
import "../textutil"

MAX_PAGE_BYTES   :: 4 * 1024 * 1024
WEB_TIMEOUT      :: 60 // seconds

@(private)
Download :: struct {
	ctx:   runtime.Context,
	body:  [dynamic]byte,
	large: bool,
	local: bool, // may lead to a private address
	refused: bool,
}

// Reads a web page. An address can carry data out, so the user is asked, also
// about every redirect: the model has to come back with the new address.
@(private)
web_fetch :: proc(gate: ^permissions.Gate, args: json.Object, allocator: runtime.Allocator) -> Result {
	url, has_url := textutil.string_field(args, "url")
	if !has_url {
		return failure(allocator, "missing string argument \"url\"")
	}
	site, problem := url_site(url)
	if problem != "" {
		return failure(allocator, "%s", problem)
	}
	url = strings.concatenate({site, url[len(site):]}, context.temp_allocator)
	if gate.no_network {
		return failure(allocator, "the user turned the network off")
	}
	first, limit: int
	ok: bool
	if first, ok = count_argument(args, "offset", 1); !ok {
		return failure(allocator, "offset must be a line number, starting at 1")
	}
	if limit, ok = count_argument(args, "limit", max(int)); !ok {
		return failure(allocator, "limit must be a positive number of lines")
	}
	local := is_local_site(site)
	danger := "this address is on this computer or in your own network" if local && !gate.full_access else ""
	if denied, allowed := approve(gate, "web_fetch", url, fmt.tprintf("Read this web page?\n%s", url), allocator, danger, site); !allowed {
		return denied
	}

	handle := curl.easy_init()
	if handle == nil {
		return failure(allocator, "cannot initialise libcurl")
	}
	defer curl.easy_cleanup(handle)
	download := Download{ctx = context, local = local || gate.full_access || uses_proxy(), body = make([dynamic]byte, context.temp_allocator)}
	error_buffer: [curl.ERROR_SIZE]byte
	curl.easy_setopt(handle, .URL, strings.clone_to_cstring(url, context.temp_allocator))
	curl.easy_setopt(handle, .PROTOCOLS_STR, cstring("http,https"))
	curl.easy_setopt(handle, .USERAGENT, cstring("OpenVoid"))
	curl.easy_setopt(handle, .ACCEPT_ENCODING, cstring(""))
	curl.easy_setopt(handle, .TIMEOUT, c.long(WEB_TIMEOUT))
	curl.easy_setopt(handle, .ERRORBUFFER, &error_buffer[0])
	curl.easy_setopt(handle, .WRITEFUNCTION, curl.write_callback(on_page))
	curl.easy_setopt(handle, .WRITEDATA, &download)
	curl.easy_setopt(handle, .PREREQFUNCTION, curl.prereq_callback(on_connected))
	curl.easy_setopt(handle, .PREREQDATA, &download)
	curl.easy_setopt(handle, .NOPROGRESS, c.long(0))
	curl.easy_setopt(handle, .XFERINFOFUNCTION, curl.xferinfo_callback(on_wait))
	code := curl.easy_perform(handle)
	if interrupt.requested() {
		return failure(allocator, "cancelled by the user")
	}
	if download.refused {
		return failure(allocator, "not read: this name leads to an address on this computer or in the user's own network")
	}
	if code != .E_OK && !download.large {
		detail := string(cstring(&error_buffer[0]))
		return failure(allocator, "cannot read the page: %s", detail if detail != "" else string(curl.easy_strerror(code)))
	}

	status: c.long
	curl.easy_getinfo(handle, .RESPONSE_CODE, &status)
	target: cstring
	curl.easy_getinfo(handle, .REDIRECT_URL, &target)
	if target != nil {
		return failure(allocator, "the page has moved to %s; read that address if you still need it", target)
	}
	if status != 200 {
		return failure(allocator, "the server answered with status %d", status)
	}
	type_pointer: cstring
	curl.easy_getinfo(handle, .CONTENT_TYPE, &type_pointer)
	type := strings.to_lower(string(type_pointer), context.temp_allocator)

	text := string(download.body[:])
	if strings.contains(type, "html") || type == "" && strings.contains(text[:min(len(text), 1000)], "<html") {
		text = html_text(strings.to_valid_utf8(text, "\ufffd", context.temp_allocator), context.temp_allocator)
	} else if strings.index_byte(text, 0) >= 0 {
		return failure(allocator, "that is no text but %s", type if type != "" else "binary data")
	}
	if strings.trim_space(text) == "" {
		return failure(allocator, "the page has no text; it may need JavaScript")
	}
	shown := page(text, first, limit, allocator)
	if download.large {
		shown = strings.concatenate({shown, "\n[truncated: the page is larger than 4 MB]"}, allocator)
	}
	return {output = shown}
}

@(private)
on_page :: proc "c" (buffer: [^]byte, size, count: c.size_t, user: rawptr) -> c.size_t {
	download := (^Download)(user)
	context = download.ctx
	total := int(size * count)
	if len(download.body) + total > MAX_PAGE_BYTES {
		append(&download.body, ..buffer[:MAX_PAGE_BYTES - len(download.body)])
		download.large = true
		return c.size_t(curl.WRITEFUNC_ERROR)
	}
	append(&download.body, ..buffer[:total])
	return size * count
}

@(private)
on_wait :: proc "c" (_: rawptr, _, _, _, _: curl.off_t) -> c.int {
	return 1 if interrupt.requested() else 0
}

// A public name can lead to a private address, which is only known now. Nothing
// has been sent yet.
@(private)
on_connected :: proc "c" (user: rawptr, primary_ip, _: cstring, _, _: c.int) -> c.int {
	download := (^Download)(user)
	context = download.ctx
	if !download.local && is_private(net.parse_address(string(primary_ip))) {
		download.refused = true
		return curl.PREREQFUNC_ABORT
	}
	return curl.PREREQFUNC_OK
}

// Then the address of the connection is that of the proxy.
@(private)
uses_proxy :: proc() -> bool {
	for name in ([?]string{"http_proxy", "https_proxy", "HTTPS_PROXY", "all_proxy", "ALL_PROXY"}) {
		if os.get_env(name, context.temp_allocator) != "" {
			return true
		}
	}
	return false
}

// "https://example.org:8080", with the name in small letters, in the temp
// allocator.
@(private)
url_site :: proc(url: string) -> (site, problem: string) {
	rest := strings.trim_prefix(strings.trim_prefix(url, "https://"), "http://")
	if len(rest) == len(url) || rest == "" {
		return "", "the address must start with https:// or http://"
	}
	for i in 0 ..< len(url) {
		if url[i] <= 0x20 || url[i] >= 0x7f || url[i] == '\\' {
			return "", "the address contains a character that must be encoded"
		}
	}
	host := rest
	if end := strings.index_any(host, "/?#"); end >= 0 {
		host = host[:end]
	}
	// "https://docs.example.com@other.com" would show one name and read another,
	// and a * would widen the rule that "always" makes.
	for i in 0 ..< len(host) {
		switch host[i] {
		case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '.', '-', '_', ':', '[', ']':
		case:
			return "", "the address must have a plain host name, without a user name"
		}
	}
	if host == "" {
		return "", "the address has no host name"
	}
	return strings.to_lower(url[:len(url) - len(rest) + len(host)], context.temp_allocator), ""
}

@(private)
is_local_site :: proc(site: string) -> bool {
	_, _, host := strings.partition(site, "://")
	if address := net.parse_address(host); address != nil {
		return is_private(address)
	}
	if strings.has_prefix(host, "[") {
		end := strings.index_byte(host, ']')
		return end < 0 || is_private(net.parse_address(host[1:end]))
	}
	if colon := strings.index_byte(host, ':'); colon >= 0 {
		host = host[:colon]
		if address := net.parse_address(host); address != nil {
			return is_private(address)
		}
	}
	host = strings.trim_suffix(host, ".")
	return !strings.contains(host, ".") || strings.has_suffix(host, ".localhost") || strings.has_suffix(host, ".local")
}

// Unknown ones count as private.
is_private :: proc(address: net.Address) -> bool {
	switch a in address {
	case net.IP4_Address:
		return is_private_ip4(a)
	case net.IP6_Address:
		first := u16(a[0])
		if first == 0 || first == 0x64 {
			// ::, ::1, and the ones with an IPv4 address inside
			for i in 1 ..< 5 {
				if a[i] != 0 && first == 0 {
					return true
				}
			}
			high, low := u16(a[6]), u16(a[7])
			return is_private_ip4({u8(high >> 8), u8(high), u8(low >> 8), u8(low)})
		}
		return first & 0xfe00 == 0xfc00 || first & 0xffc0 == 0xfe80 || first & 0xff00 == 0xff00
	}
	return true
}

@(private)
is_private_ip4 :: proc(a: net.IP4_Address) -> bool {
	switch a[0] {
	case 0, 10, 127, 224 ..= 255: return true
	case 100: return a[1] & 0xc0 == 64
	case 169: return a[1] == 254
	case 172: return a[1] & 0xf0 == 16
	case 192: return a[1] == 168
	}
	return false
}

// The readable text of a page: headings, lists and links as in Markdown. No
// real parser, but it copes with what is broken.
html_text :: proc(html: string, allocator := context.allocator) -> string {
	b := strings.builder_make(context.temp_allocator)
	link := ""
	preformatted := false
	rest := html
	for rest != "" {
		at := strings.index_byte(rest, '<')
		piece := rest if at < 0 else rest[:at]
		write_words(&b, piece, preformatted)
		if at < 0 {
			break
		}
		rest = rest[at:]
		if strings.has_prefix(rest, "<!--") {
			end := strings.index(rest, "-->")
			rest = rest[end + 3:] if end >= 0 else ""
			continue
		}
		if len(rest) < 2 || !is_tag_start(rest[1]) {
			strings.write_byte(&b, '<')
			rest = rest[1:]
			continue
		}
		end := tag_end(rest)
		tag := rest[1:end]
		rest = rest[min(end + 1, len(rest)):]
		closing := strings.has_prefix(tag, "/")
		name := strings.trim_prefix(tag, "/")
		if cut := strings.index_any(name, " \t\r\n/"); cut >= 0 {
			name = name[:cut]
		}
		name = strings.to_lower(name, context.temp_allocator)
		switch name {
		case "script", "style", "noscript", "svg", "template", "iframe":
			if !closing && !strings.has_suffix(tag, "/") {
				rest = after_element(rest, name)
			}
		case "title":
			if !closing {
				strings.write_string(&b, "Title: ")
			} else {
				break_line(&b, 2)
			}
		case "h1", "h2", "h3", "h4", "h5", "h6":
			break_line(&b, 2)
			if !closing {
				for _ in '0' ..< rune(name[1]) {
					strings.write_byte(&b, '#')
				}
				strings.write_byte(&b, ' ')
			}
		case "p", "div", "section", "article", "table", "ul", "ol", "blockquote", "header", "footer", "nav", "main", "dl":
			break_line(&b, 2 if name == "p" || name == "table" else 1)
		case "tr", "dt", "dd":
			break_line(&b, 1)
		case "td", "th":
			if closing {
				strings.write_string(&b, " | ")
			}
		case "br", "hr":
			strings.write_byte(&b, '\n')
		case "li":
			break_line(&b, 1)
			if !closing {
				strings.write_string(&b, "- ")
			}
		case "pre":
			break_line(&b, 1)
			strings.write_string(&b, "```\n")
			preformatted = !closing
		case "a":
			if closing && link != "" {
				fmt.sbprintf(&b, " (%s)", link)
			}
			link = ""
			if !closing {
				address := attribute(tag, "href")
				if strings.has_prefix(address, "http") || strings.has_prefix(address, "/") {
					link = address
				}
			}
		}
	}
	return strings.clone(strings.trim_space(strings.to_string(b)), allocator)
}

@(private)
is_tag_start :: proc(c: byte) -> bool {
	return c == '/' || c == '!' || c == '?' || c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z'
}

// Index of the ">" that ends the tag; quoted ones do not count.
@(private)
tag_end :: proc(text: string) -> int {
	quote: byte
	for i in 1 ..< len(text) {
		c := text[i]
		switch {
		case quote != 0:
			if c == quote {
				quote = 0
			}
		case c == '"' || c == '\'':
			quote = c
		case c == '>':
			return i
		}
	}
	// A stray quote: take the first one.
	first := strings.index_byte(text, '>')
	return first if first > 0 else len(text)
}

@(private)
after_element :: proc(text, name: string) -> string {
	for i := 0; i + len(name) + 2 <= len(text); i += 1 {
		if text[i] == '<' && text[i + 1] == '/' && strings.equal_fold(text[i + 2:][:len(name)], name) {
			end := strings.index_byte(text[i:], '>')
			return text[i + end + 1:] if end >= 0 else ""
		}
	}
	return ""
}

// The value of an attribute, "" if it has none. The name must not be found
// inside another one, such as "data-href", or inside a value.
@(private)
attribute :: proc(tag, name: string) -> string {
	SPACE :: " \t\r\n\f"
	at := strings.index_any(tag, SPACE)
	rest := tag[at:] if at >= 0 else ""
	for {
		rest = strings.trim_left(rest, SPACE + "/")
		if rest == "" {
			return ""
		}
		end := strings.index_any(rest[1:], SPACE + "/=") + 1 // a "=" at the start is part of the name
		if end == 0 {
			return "" // a last name without a value
		}
		found := rest[:end]
		rest = strings.trim_left(rest[end:], SPACE)
		if !strings.has_prefix(rest, "=") {
			continue
		}
		rest = strings.trim_left(rest[1:], SPACE)
		value: string
		if rest != "" && (rest[0] == '"' || rest[0] == '\'') {
			end = strings.index_byte(rest[1:], rest[0])
			if end < 0 {
				return ""
			}
			value, rest = rest[1:][:end], rest[end + 2:]
		} else {
			end = strings.index_any(rest, SPACE)
			end = end if end >= 0 else len(rest)
			value, rest = rest[:end], rest[end:]
		}
		if strings.equal_fold(found, name) {
			return decode_entities(value)
		}
	}
}

// Ends the line, and leaves `lines` - 1 empty ones.
@(private)
break_line :: proc(b: ^strings.Builder, lines: int) {
	text := strings.to_string(b^)
	have := len(text) - len(strings.trim_right(text, "\n"))
	if len(text) == have {
		return
	}
	for _ in have ..< lines {
		strings.write_byte(b, '\n')
	}
}

@(private)
write_words :: proc(b: ^strings.Builder, text: string, preformatted: bool) {
	decoded := decode_entities(text)
	if preformatted {
		strings.write_string(b, decoded)
		return
	}
	for r in decoded {
		if r == ' ' || r == '\n' || r == '\t' || r == '\r' || r == 0xa0 {
			sofar := strings.to_string(b^)
			if sofar != "" && sofar[len(sofar) - 1] != ' ' && sofar[len(sofar) - 1] != '\n' {
				strings.write_byte(b, ' ')
			}
		} else {
			strings.write_rune(b, r)
		}
	}
}

// In the temp allocator. Unknown ones stay as they are.
@(private)
decode_entities :: proc(text: string) -> string {
	if strings.index_byte(text, '&') < 0 {
		return text
	}
	b := strings.builder_make(context.temp_allocator)
	rest := text
	for {
		at := strings.index_byte(rest, '&')
		if at < 0 {
			break
		}
		strings.write_string(&b, rest[:at])
		rest = rest[at:]
		end := strings.index_byte(rest[:min(len(rest), 12)], ';')
		decoded: rune
		if end > 1 {
			switch name := rest[1:end]; name {
			case "amp":    decoded = '&'
			case "lt":     decoded = '<'
			case "gt":     decoded = '>'
			case "quot":   decoded = '"'
			case "apos":   decoded = '\''
			case "nbsp":   decoded = ' '
			case "mdash":  decoded = '\u2014'
			case "ndash":  decoded = '\u2013'
			case "hellip": decoded = '\u2026'
			case "copy":   decoded = '\u00a9'
			case "rarr":   decoded = '\u2192'
			case "lsquo":  decoded = '\u2018'
			case "rsquo":  decoded = '\u2019'
			case "ldquo":  decoded = '\u201c'
			case "rdquo":  decoded = '\u201d'
			case:
				if name[0] == '#' {
					hex := len(name) > 2 && (name[1] == 'x' || name[1] == 'X')
					number, ok := strconv.parse_int(name[2:] if hex else name[1:], 16 if hex else 10)
					if ok && number > 0 && utf8.valid_rune(rune(number)) {
						decoded = rune(number)
					}
				}
			}
		}
		if decoded == 0 {
			strings.write_byte(&b, '&')
			rest = rest[1:]
		} else {
			strings.write_rune(&b, decoded)
			rest = rest[end + 1:]
		}
	}
	strings.write_string(&b, rest)
	return strings.to_string(b)
}
