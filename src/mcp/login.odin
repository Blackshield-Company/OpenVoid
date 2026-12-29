package mcp

import "base:runtime"
import "core:crypto"
import "core:crypto/hash"
import "core:encoding/base64"
import "core:encoding/hex"
import "core:encoding/json"
import "core:fmt"
import "core:net"
import "core:os"
import "core:strings"
import "core:sys/linux"
import "core:time"

import "../interrupt"
import "../textutil"
import "../userfile"
import "../web"

// Logging in to a web service in the browser: OAuth 2.1 with PKCE, as the MCP
// specification describes it (basic/authorization).

LOGIN_TIME  :: 5 * time.Minute
ASK_TIMEOUT :: 30 * time.Second
RENEW_EARLY :: 60 // seconds before a token ends

// What a login left behind. It counts only for the server with this name and
// this address: another one with the same name must not get the token.
Login :: struct {
	url:            string,
	resource:       string,
	issuer:         string,
	token_endpoint: string,
	client_id:      string,
	client_secret:  string,
	client_auth:    string, // "none", "client_secret_basic" or "client_secret_post"
	access:         string,
	refresh:        string,
	expires:        i64, // Unix time; 0: the server did not say
}

// An app that the user registered with the service, for services that do not
// let programs register themselves.
Client_App :: struct {
	id, secret: string,
	port:       int, // of the address that the browser returns to; 0: any
}

logins_path :: proc(home: string, allocator := context.allocator) -> string {
	return fmt.aprintf("%s/.config/openvoid/mcp-logins.json", home, allocator = allocator)
}

// None if there is no such file.
load_logins :: proc(path: string, allocator := context.allocator) -> (logins: map[string]Login, problem: string) {
	data, err := os.read_entire_file(path, allocator)
	if err == .Not_Exist {
		return make(map[string]Login, allocator), ""
	}
	info, stat_err := os.stat(path, context.temp_allocator)
	if err != nil || stat_err != nil {
		return nil, fmt.aprintf("cannot read %s", path, allocator = allocator)
	}
	if info.mode & os.perm(0o077) != {} {
		return nil, fmt.aprintf("%s is accessible to other users; run: chmod 600 %s", path, path, allocator = allocator)
	}
	if json.unmarshal(data, &logins, allocator = allocator) != nil || logins == nil {
		return nil, fmt.aprintf("%s is damaged; delete it and log in again", path, allocator = allocator)
	}
	return
}

// Changes the file while no other OpenVoid does. Without a login, the entry is
// deleted.
@(private)
store_login :: proc(path, name: string, login: Maybe(Login)) -> (existed: bool, problem: string) {
	logins: map[string]Login
	if logins, problem = load_logins(path, context.temp_allocator); problem != "" {
		return
	}
	existed = name in logins
	if new_one, is_set := login.?; is_set {
		logins[name] = new_one
	} else {
		delete_key(&logins, name)
	}
	data, marshal_err := json.marshal(logins, {}, context.temp_allocator)
	if marshal_err != nil || userfile.store(path, data) != nil {
		return existed, fmt.tprintf("cannot write %s", path)
	}
	return
}

// Between sessions: a service may accept each refresh token only once.
@(private)
lock_logins :: proc(path: string) -> (lock: linux.Fd, ok: bool) {
	if userfile.make_folder(os.dir(path)) != nil {
		return
	}
	name := strings.clone_to_cstring(fmt.tprintf("%s.lock", path), context.temp_allocator)
	fd, err := linux.open(name, {.RDWR, .CREAT, .CLOEXEC}, {.IRUSR, .IWUSR})
	if err != .NONE {
		return
	}
	start := time.tick_now()
	for !interrupt.requested() && time.tick_since(start) < 2 * ASK_TIMEOUT {
		if linux.flock(fd, {.EX, .NB}) == .NONE {
			return fd, true
		}
		time.sleep(50 * time.Millisecond)
	}
	linux.close(fd)
	return
}

forget_login :: proc(home, name: string) -> (existed: bool, problem: string) {
	path := logins_path(home, context.temp_allocator)
	lock, ok := lock_logins(path)
	if !ok {
		return false, "another OpenVoid is busy with the logins"
	}
	defer linux.close(lock)
	return store_login(path, name, nil)
}

// Gives a server its login. The tokens are added to `keys`.
@(private)
attach_login :: proc(server: ^Server_Config, logins: map[string]Login, path: string, keys: ^[dynamic]string) {
	login, found := logins[server.name]
	if !found || server.url == "" || login.url != server.url || names_header(server.headers, "Authorization") {
		return
	}
	server.login, server.logins = login, path
	for secret in ([]string{login.access, login.refresh, login.client_secret}) {
		if len(secret) >= 8 {
			append(keys, secret)
		}
	}
}

@(private)
names_header :: proc(headers: []string, wanted: string) -> bool {
	for header in headers {
		name, _, _ := strings.partition(header, ":")
		if strings.equal_fold(name, wanted) {
			return true
		}
	}
	return false
}

@(private)
is_old :: proc(login: Login) -> bool {
	return login.expires != 0 && time.to_unix_seconds(time.now()) + RENEW_EARLY >= login.expires
}

// Gets a new access token, or the one that another session got meanwhile.
@(private)
renew :: proc(server: ^Server) -> bool {
	lock, ok := lock_logins(server.logins)
	if !ok {
		return false
	}
	defer linux.close(lock)
	logins, problem := load_logins(server.logins, context.temp_allocator)
	stored, found := logins[server.name]
	if problem != "" || !found || stored.url != server.url {
		return false // logged out
	}
	if stored.access != server.login.access && !is_old(stored) {
		server.login = keep(stored)
		return true
	}
	if stored.refresh == "" {
		return false
	}
	if problem = ask_token(&stored, {{"grant_type", "refresh_token"}, {"refresh_token", stored.refresh}}); problem != "" {
		return false
	}
	server.login = keep(stored)
	store_login(server.logins, server.name, stored) // this session goes on even if that fails
	return true

	// They live as long as the program.
	keep :: proc(login: Login) -> Login {
		result := login
		for text in ([]^string{
			&result.url, &result.resource, &result.issuer, &result.token_endpoint, &result.client_id,
			&result.client_secret, &result.client_auth, &result.access, &result.refresh,
		}) {
			text^ = strings.clone(text^, runtime.heap_allocator())
		}
		return result
	}
}

// Asks the token endpoint and puts the answer into `login`. In the temp
// allocator.
@(private)
ask_token :: proc(login: ^Login, fields: [][2]string) -> (problem: string) {
	body := make([dynamic][2]string, context.temp_allocator)
	append(&body, ..fields)
	append(&body, [2]string{"resource", login.resource})
	headers := make([dynamic]string, context.temp_allocator)
	append(&headers, "Content-Type: application/x-www-form-urlencoded", "Accept: application/json")
	switch login.client_auth {
	case "client_secret_basic":
		pair := strings.concatenate({web.encode(login.client_id), ":", web.encode(login.client_secret)}, context.temp_allocator)
		coded, _ := base64.encode(transmute([]byte)pair, allocator = context.temp_allocator)
		append(&headers, fmt.tprintf("Authorization: Basic %s", coded))
	case "client_secret_post":
		append(&body, [2]string{"client_id", login.client_id}, [2]string{"client_secret", login.client_secret})
	case:
		append(&body, [2]string{"client_id", login.client_id})
	}
	reply := web.request("POST", login.token_endpoint, headers[:], query(body[:]), ASK_TIMEOUT)
	if reply.status == 0 {
		return fmt.tprintf("cannot reach the login service: %s", reply.problem)
	}
	answer, _ := textutil.parse_object(reply.body, context.temp_allocator)
	access, has_access := textutil.string_field(answer, "access_token")
	type, _ := textutil.string_field(answer, "token_type")
	if reply.status != 200 || !has_access {
		return fmt.tprintf("the login service gave no token (status %d)%s", reply.status, complaint_in(answer))
	}
	if !strings.equal_fold(type, "bearer") || !is_token(access) {
		return "the login service gave a token of an unknown kind"
	}
	login.access, login.expires = access, 0
	if refresh, has_refresh := textutil.string_field(answer, "refresh_token"); has_refresh && refresh != "" {
		login.refresh = refresh
	}
	if seconds, has_time := answer["expires_in"].(json.Float); has_time && seconds > 0 && seconds < 1e10 {
		login.expires = time.to_unix_seconds(time.now()) + i64(seconds)
	}
	return ""
}

// ": access_denied: The user said no", or "".
@(private)
complaint_in :: proc(answer: json.Object) -> string {
	code, _ := textutil.string_field(answer, "error")
	detail, _ := textutil.string_field(answer, "error_description")
	return complaint(code, detail)
}

@(private)
complaint :: proc(code, detail: string) -> string {
	text := strings.join({code, detail}, ": ", context.temp_allocator) if code != "" && detail != "" else strings.concatenate({code, detail}, context.temp_allocator)
	if text == "" {
		return ""
	}
	text = strings.to_valid_utf8(textutil.cut_text(text, 300), "\ufffd", context.temp_allocator)
	return fmt.tprintf(": %s", textutil.printable_line(text, context.temp_allocator))
}

@(private)
query :: proc(fields: [][2]string) -> string {
	b := strings.builder_make(context.temp_allocator)
	for field, i in fields {
		if i > 0 {
			strings.write_byte(&b, '&')
		}
		strings.write_string(&b, field[0])
		strings.write_byte(&b, '=')
		strings.write_string(&b, web.encode(field[1]))
	}
	return strings.to_string(b)
}

// It becomes a part of a header line.
@(private)
is_token :: proc(text: string) -> bool {
	for i in 0 ..< len(text) {
		if text[i] <= ' ' || text[i] >= 0x7f {
			return false
		}
	}
	return text != ""
}

// Where to log in, and how.
@(private)
Service :: struct {
	resource, issuer:   string,
	authorize, token:   string,
	register:           string, // "" if programs cannot register themselves
	scope:              string,
	auth_methods:       []string,
	names_itself:       bool, // in the address that the browser returns to
}

// Logs in to a server in the browser and stores the result. `show` gets the
// address to open. `typed` is a terminal on which the user may paste the address
// that the browser ended at, for a browser on another computer; or -1.
login :: proc(home: string, config: Server_Config, scope: string, typed: linux.Fd, show: proc(address: string)) -> (problem: string) {
	service: Service
	if service, problem = discover(config, scope); problem != "" {
		return
	}
	listener, listen_err := net.listen_tcp({net.IP4_Loopback, config.app.port})
	if listen_err != nil {
		return fmt.tprintf("cannot listen on port %d", config.app.port)
	}
	defer net.close(listener)
	endpoint, _ := net.bound_endpoint(listener)
	redirect := fmt.tprintf("http://127.0.0.1:%d/callback", endpoint.port)

	result := Login{url = config.url, resource = service.resource, issuer = service.issuer, token_endpoint = service.token}
	if config.app.id != "" {
		result.client_id, result.client_secret = config.app.id, config.app.secret
		result.client_auth = "none"
		if config.app.secret != "" {
			only_post := has(service.auth_methods, "client_secret_post") && !has(service.auth_methods, "client_secret_basic")
			result.client_auth = "client_secret_post" if only_post else "client_secret_basic"
		}
	} else if problem = register(&result, service, redirect); problem != "" {
		return
	}

	verifier, state := random_text(), random_text()
	digest := hash.hash_string(.SHA256, verifier, context.temp_allocator)
	challenge, _ := base64.encode(digest, base64.ENC_URL_TABLE, allocator = context.temp_allocator)
	fields := make([dynamic][2]string, context.temp_allocator)
	append(&fields, ..[][2]string{
		{"response_type", "code"}, {"client_id", result.client_id}, {"redirect_uri", redirect}, {"state", state},
		{"code_challenge", strings.trim_right(challenge, "=")}, {"code_challenge_method", "S256"}, {"resource", service.resource},
	})
	if service.scope != "" {
		append(&fields, [2]string{"scope", service.scope})
	}
	show(fmt.tprintf("%s%s%s", service.authorize, "&" if strings.contains(service.authorize, "?") else "?", query(fields[:])))

	code: string
	if code, problem = wait_for_code(listener, typed, state, service); problem != "" {
		return
	}
	if problem = ask_token(&result, {{"grant_type", "authorization_code"}, {"code", code}, {"redirect_uri", redirect}, {"code_verifier", verifier}}); problem != "" {
		return
	}
	path := logins_path(home, context.temp_allocator)
	lock, locked := lock_logins(path)
	if !locked {
		return "another OpenVoid is busy with the logins"
	}
	defer linux.close(lock)
	_, problem = store_login(path, config.name, result)
	return
}

@(private)
random_text :: proc() -> string {
	bytes: [32]byte
	crypto.rand_bytes(bytes[:])
	return string(hex.encode(bytes[:], context.temp_allocator))
}

@(private)
has :: proc(list: []string, wanted: string) -> bool {
	for each in list {
		if each == wanted {
			return true
		}
	}
	return false
}

@(private)
discover :: proc(config: Server_Config, scope: string) -> (service: Service, problem: string) {
	local := is_local(config.url)
	if !local && !strings.has_prefix(config.url, "https://") {
		return {}, "a login needs a \"url\" that starts with https://"
	}
	// The refusal says where to go.
	headers := make([dynamic]string, context.temp_allocator)
	append(&headers, "Content-Type: application/json", "Accept: application/json, text/event-stream")
	append(&headers, ..config.headers)
	reply := web.request("POST", config.url, headers[:], INITIALIZE, ASK_TIMEOUT, watch = proc(_: rawptr, _: string) -> bool { return true })
	if reply.status == 0 {
		return {}, fmt.tprintf("cannot reach the MCP server: %s", reply.problem)
	}

	plain := config.url
	if end := strings.index_any(plain, "?#"); end >= 0 {
		plain = plain[:end]
	}
	origin, path := split_address(plain)
	places := make([dynamic]string, context.temp_allocator)
	if named := challenge_value(reply.challenge, "resource_metadata"); named != "" {
		append(&places, named)
	} else {
		if path != "" {
			append(&places, fmt.tprintf("%s/.well-known/oauth-protected-resource%s", origin, path))
		}
		append(&places, fmt.tprintf("%s/.well-known/oauth-protected-resource", origin))
	}
	// Older servers only have what their own login service says.
	service.resource, service.issuer = plain, origin
	about, found := fetch_first(places[:], local)
	if found {
		service.resource, _ = textutil.string_field(about, "resource")
		if !covers(service.resource, plain) {
			return {}, "the MCP server describes the login of another server"
		}
		services := texts(about, "authorization_servers")
		if len(services) == 0 {
			return {}, "the MCP server does not name a login service"
		}
		service.issuer = services[0]
	}
	if !may_visit(service.issuer, local) || strings.contains_any(service.issuer, "?#") {
		return {}, "the address of the login service does not start with https://"
	}

	base, tenant := split_address(strings.trim_suffix(service.issuer, "/"))
	clear(&places)
	append(&places, fmt.tprintf("%s/.well-known/oauth-authorization-server%s", base, tenant), fmt.tprintf("%s/.well-known/openid-configuration%s", base, tenant))
	if tenant != "" {
		append(&places, fmt.tprintf("%s%s/.well-known/openid-configuration", base, tenant))
	}
	details, has_details := fetch_first(places[:], local)
	if !has_details {
		if !found && reply.status < 400 {
			return {}, "the MCP server answers without a login"
		}
		return {}, fmt.tprintf("the login service %s does not describe itself", service.issuer)
	}
	// Otherwise one service could pose as another.
	issuer, _ := textutil.string_field(details, "issuer")
	if strings.trim_suffix(issuer, "/") != strings.trim_suffix(service.issuer, "/") {
		return {}, "the login service has the description of another one"
	}
	service.issuer = issuer
	service.authorize, _ = textutil.string_field(details, "authorization_endpoint")
	service.token, _ = textutil.string_field(details, "token_endpoint")
	service.register, _ = textutil.string_field(details, "registration_endpoint")
	for address in ([]string{service.authorize, service.token, service.register}) {
		if !may_visit(address, local) && !(address == service.register && address == "") {
			return {}, "the login service has an address that does not start with https://"
		}
	}
	if !has(texts(details, "code_challenge_methods_supported"), "S256") {
		return {}, "the login service does not support PKCE, so a login would not be safe"
	}
	service.auth_methods = texts(details, "token_endpoint_auth_methods_supported")
	service.names_itself, _ = details["authorization_response_iss_parameter_supported"].(json.Boolean)

	service.scope = scope
	if service.scope == "" {
		service.scope = challenge_value(reply.challenge, "scope")
	}
	if service.scope == "" {
		service.scope = strings.join(texts(about, "scopes_supported"), " ", context.temp_allocator)
	}
	return
}

// The first of the addresses that has a JSON object.
@(private)
fetch_first :: proc(places: []string, local: bool) -> (object: json.Object, ok: bool) {
	for place in places {
		if !may_visit(place, local) {
			continue
		}
		reply := web.request("GET", place, {"Accept: application/json"}, timeout = ASK_TIMEOUT)
		if reply.status != 200 {
			continue
		}
		if object, ok = textutil.parse_object(reply.body, context.temp_allocator); ok {
			return
		}
	}
	return nil, false
}

@(private)
texts :: proc(object: json.Object, name: string) -> []string {
	list, _ := object[name].(json.Array)
	result := make([dynamic]string, context.temp_allocator)
	for value in list {
		if text, is_text := value.(json.String); is_text {
			append(&result, text)
		}
	}
	return result[:]
}

// Only a server on this computer may send OpenVoid to others on it, or to
// addresses without encryption.
@(private)
may_visit :: proc(url: string, local: bool) -> bool {
	return check_url(url, true) == "" && (strings.has_prefix(url, "https://") || local)
}

@(private)
is_local :: proc(url: string) -> bool {
	return strings.has_prefix(url, "http://") && check_url(url, true) == ""
}

// "https://a.b/c/d" to "https://a.b" and "/c/d".
@(private)
split_address :: proc(url: string) -> (origin, path: string) {
	at := strings.index(url, "://") + 3
	end := strings.index_byte(url[at:], '/')
	if end < 0 {
		return url, ""
	}
	origin, path = url[:at + end], url[at + end:]
	return origin, "" if path == "/" else path
}

// Whether a token for `resource` is meant for `url`. RFC 9728 wants them to be
// identical, but many servers name only the first part of their address.
@(private)
covers :: proc(resource, url: string) -> bool {
	if check_url(resource, false) != "" || strings.contains_any(resource, "?#") {
		return false
	}
	origin, path := split_address(resource)
	own_origin, own_path := split_address(url)
	path = strings.trim_suffix(path, "/")
	return strings.equal_fold(origin, own_origin) &&
		(strings.trim_suffix(own_path, "/") == path || strings.has_prefix(own_path, strings.concatenate({path, "/"}, context.temp_allocator)))
}

// Of `Bearer error="invalid_token", scope="a b"`. In the temp allocator.
challenge_value :: proc(challenge, name: string) -> string {
	rest := challenge
	for rest != "" {
		equals := strings.index_byte(rest, '=')
		if equals < 0 {
			break
		}
		key := rest[:equals]
		if start := strings.last_index_any(key, " ,\t"); start >= 0 {
			key = key[start + 1:]
		}
		rest = rest[equals + 1:]
		value := strings.builder_make(context.temp_allocator)
		if strings.has_prefix(rest, "\"") {
			i := 1
			for ; i < len(rest) && rest[i] != '"'; i += 1 {
				if rest[i] == '\\' && i + 1 < len(rest) {
					i += 1
				}
				strings.write_byte(&value, rest[i])
			}
			rest = rest[min(i + 1, len(rest)):]
		} else {
			end := strings.index_any(rest, " ,\t")
			end = len(rest) if end < 0 else end
			strings.write_string(&value, rest[:end])
			rest = rest[end:]
		}
		if strings.equal_fold(key, name) {
			return strings.to_string(value)
		}
	}
	return ""
}

@(private)
register :: proc(login: ^Login, service: Service, redirect: string) -> (problem: string) {
	if service.register == "" {
		return "the login service wants an app that you registered there; put its id into mcp.json, see docs/mcp.md"
	}
	method := "none"
	if len(service.auth_methods) > 0 && !has(service.auth_methods, "none") {
		method = "client_secret_basic" if has(service.auth_methods, "client_secret_basic") else "client_secret_post"
	}
	Request :: struct {
		client_name:                string,
		redirect_uris:              []string,
		grant_types:                []string,
		response_types:             []string,
		token_endpoint_auth_method: string,
		scope:                      string `json:"scope,omitempty"`,
	}
	body, _ := json.marshal(Request{
		"OpenVoid", {redirect}, {"authorization_code", "refresh_token"}, {"code"}, method, service.scope,
	}, {}, context.temp_allocator)
	reply := web.request("POST", service.register, {"Content-Type: application/json", "Accept: application/json"}, string(body), ASK_TIMEOUT)
	if reply.status == 0 {
		return fmt.tprintf("cannot reach the login service: %s", reply.problem)
	}
	answer, _ := textutil.parse_object(reply.body, context.temp_allocator)
	has_id: bool
	login.client_id, has_id = textutil.string_field(answer, "client_id")
	if (reply.status != 201 && reply.status != 200) || !has_id || login.client_id == "" {
		return fmt.tprintf("the login service does not register OpenVoid (status %d)%s", reply.status, complaint_in(answer))
	}
	// The service may have decided otherwise.
	login.client_secret, _ = textutil.string_field(answer, "client_secret")
	if chosen, says := textutil.string_field(answer, "token_endpoint_auth_method"); says {
		method = chosen
	}
	switch {
	case login.client_secret == "": method = "none"
	case method == "none":          login.client_secret = ""
	case method != "client_secret_basic" && method != "client_secret_post":
		return "the login service wants a kind of client that OpenVoid is not"
	}
	login.client_auth = method
	return ""
}

@(private)
MAX_VISITS :: 16

// Waits for the browser to come back. Browsers open connections that they do
// not use, so it listens to several.
@(private)
wait_for_code :: proc(listener: net.TCP_Socket, typed: linux.Fd, state: string, service: Service) -> (code, problem: string) {
	visits := make([dynamic]net.TCP_Socket, context.temp_allocator)
	defer for visit in visits {
		net.close(visit)
	}
	pasted := typed
	start := time.tick_now()
	for time.tick_since(start) < LOGIN_TIME {
		if interrupt.requested() {
			return "", "cancelled"
		}
		// A negative one is skipped.
		polls: [2 + MAX_VISITS]linux.Poll_Fd
		polls[0] = {fd = linux.Fd(listener) if len(visits) < MAX_VISITS else -1, events = {.IN}}
		polls[1] = {fd = pasted, events = {.IN}}
		for visit, i in visits {
			polls[2 + i] = {fd = linux.Fd(visit), events = {.IN}}
		}
		if count, _ := linux.poll(polls[:2 + len(visits)], 200); count <= 0 {
			continue
		}
		#reverse for visit, i in visits {
			if polls[2 + i].revents == {} {
				continue
			}
			head, ok := web.read_head(visit)
			done: bool
			if ok {
				path, _, parameters := strings.partition(head.path, "?")
				if head.method == "GET" && path == "/callback" {
					code, problem, done = read_answer(parameters, state, service)
				}
				page := "This is not the answer to the login that OpenVoid waits for."
				status := "400 Bad Request"
				if done {
					status = "200 OK"
					page = "OpenVoid has the answer. You can close this page." if problem == "" else "The login failed. OpenVoid says more."
				}
				web.send_all(visit, transmute([]byte)fmt.tprintf(
					"HTTP/1.1 %s\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Length: %d\r\nReferrer-Policy: no-referrer\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n%s",
					status, len(page), page))
			}
			net.close(visit)
			ordered_remove(&visits, i)
			if done {
				return
			}
		}
		if .IN in polls[0].revents {
			if visit, _, err := net.accept_tcp(listener); err == nil {
				append(&visits, visit)
			}
		}
		if polls[1].revents != {} {
			buffer: [8192]byte
			count, err := linux.read(pasted, buffer[:])
			if err == .EINTR {
				continue
			}
			if err != .NONE || count <= 0 {
				pasted = -1
				continue
			}
			text := strings.clone(strings.trim_space(string(buffer[:count])), context.temp_allocator)
			_, _, parameters := strings.partition(text, "?")
			done: bool
			if code, problem, done = read_answer(parameters, state, service); done {
				return
			}
		}
	}
	return "", "nobody logged in within 5 minutes"
}

// Not `done` if it does not belong to this login: anybody could send it.
@(private)
read_answer :: proc(parameters, state: string, service: Service) -> (code, problem: string, done: bool) {
	values: struct { code, state, iss, error, error_description: string }
	plain, _, _ := strings.partition(parameters, "#")
	for field in strings.split(plain, "&", context.temp_allocator) {
		name, _, coded := strings.partition(field, "=")
		spaced, _ := strings.replace_all(coded, "+", " ", context.temp_allocator)
		value, ok := net.percent_decode(spaced, context.temp_allocator)
		if !ok {
			return
		}
		switch name {
		case "code":              values.code = value
		case "state":             values.state = value
		case "iss":               values.iss = value
		case "error":             values.error = value
		case "error_description": values.error_description = value
		}
	}
	if crypto.compare_constant_time(transmute([]byte)values.state, transmute([]byte)state) != 1 {
		return
	}
	switch {
	case values.iss != service.issuer && (values.iss != "" || service.names_itself):
		return "", "the answer came from another login service", true
	case values.error != "":
		return "", fmt.tprintf("the login service refused%s", complaint(values.error, values.error_description)), true
	case values.code == "":
		return "", "the login service sent no code", true
	}
	return values.code, "", true
}
