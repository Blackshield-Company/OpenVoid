"use strict";
// The app of `openvoid serve`: the Agent Client Protocol over a WebSocket, see
// docs/apps.md. Text from the model, tools and files only becomes text nodes,
// never HTML.

const $ = (id) => document.getElementById(id);

function make(tag, className, ...children) {
  const node = document.createElement(tag);
  if (className) node.className = className;
  node.append(...children);
  return node;
}

// ------------------------------------------------------------------ connection

let socket = null;
let ready = false;
let wait = 500;
let timer = 0;
let cut = null; // a prompt that was not answered when the connection broke
let lastId = 0;
const waiting = new Map(); // id of a request: {resolve, reject}

function send(message) {
  if (socket && socket.readyState === WebSocket.OPEN) socket.send(JSON.stringify({ jsonrpc: "2.0", ...message }));
}

function ask(method, params) {
  return new Promise((resolve, reject) => {
    if (!socket || socket.readyState !== WebSocket.OPEN) return reject(new Error("There is no connection."));
    const id = ++lastId;
    waiting.set(id, { resolve, reject });
    send({ id, method, params });
  });
}

function status(text) {
  $("status").textContent = text;
  $("status").hidden = !text;
}

function login(note) {
  clearTimeout(timer);
  if (note) $("login-note").textContent = note;
  $("shell").hidden = true;
  $("login").hidden = false;
  $("token").focus();
}

// The page keeps the token as a key that can sign but that nobody can read, and it
// never sends it: somebody else may have got the port. See src/app_login.odin.
let key = null;
let code = ""; // from a link, works once

const hex = (bytes) => [...new Uint8Array(bytes)].map((byte) => byte.toString(16).padStart(2, "0")).join("");

function store(work) {
  return new Promise((resolve, reject) => {
    const open = indexedDB.open("openvoid", 1);
    open.onupgradeneeded = () => open.result.createObjectStore("keys");
    open.onerror = () => reject(open.error);
    open.onsuccess = () => {
      const change = open.result.transaction("keys", "readwrite");
      const request = work(change.objectStore("keys"));
      change.oncomplete = () => { open.result.close(); resolve(request.result); };
      change.onerror = change.onabort = () => { open.result.close(); reject(change.error); };
    };
  });
}

async function setToken(token) {
  key = await crypto.subtle.importKey("raw", new TextEncoder().encode(token), { name: "HMAC", hash: "SHA-256" }, false, ["sign"]);
  // Without a store, as in some private windows, it lasts as long as the page.
  await store((keys) => keys.put(key, "token")).catch(() => {});
}

async function forget() {
  key = null;
  await store((keys) => keys.delete("token")).catch(() => {});
}

const sign = async (text) => hex(await crypto.subtle.sign("HMAC", key, new TextEncoder().encode(text)));

// The first messages: both sides show that they know the token.
function handshake(current) {
  const nonce = hex(crypto.getRandomValues(new Uint8Array(32)));
  let expected = "";
  return async (message) => {
    if (message.error) {
      const known = code && key;
      code = "";
      if (known) return; // the link was old, but the page knows the token already
      if (message.forget) await forget();
      login(message.error + " 'openvoid serve token' shows the token.");
    } else if (message.token) {
      code = "";
      await setToken(message.token);
      wait = 50;
    } else if (message.nonce) {
      if (code) return current.send(JSON.stringify({ code }));
      const both = `${message.nonce} ${nonce} ${location.host}`;
      expected = await sign("openvoid server " + both);
      current.send(JSON.stringify({ nonce, host: location.host, proof: await sign("openvoid client " + both) }));
    } else if (expected && message.proof === expected) {
      return true;
    } else {
      status("Something else than OpenVoid answers at this address.");
      $("login-note").textContent = $("status").textContent;
      current.close();
    }
  };
}

function connect() {
  clearTimeout(timer);
  if (!key && !code) return login();
  if (socket) return;
  const current = new WebSocket(location.origin.replace(/^http/, "ws") + "/acp", ["openvoid", "openvoid.login"]);
  const greet = handshake(current);
  let known = false;
  let last = Promise.resolve();
  socket = current;
  current.onmessage = (event) => {
    if (known) return receive(JSON.parse(event.data));
    last = last.then(async () => {
      if (known) return receive(JSON.parse(event.data));
      known = (await greet(JSON.parse(event.data))) === true;
      if (known) start();
    }).catch(() => current.close());
  };
  const start = async () => {
    wait = 500;
    $("login").hidden = true;
    $("login-note").textContent = "";
    $("shell").hidden = false;
    await ask("initialize", { protocolVersion: 1, clientCapabilities: { _meta: { "openvoid/typing": true } }, clientInfo: { name: "openvoid-app", version: "1" } });
    ready = true;
    status("");
    refresh();
    if (view && view.empty) begin(view.folder).catch((error) => note(error.message));
    else if (view && !view.taken) load(view.id, view.folder, view.title);
  };
  current.onclose = async () => {
    await last;
    if (socket !== current) return;
    socket = null;
    ready = false;
    for (const { reject } of waiting.values()) reject(new Error("The connection was lost."));
    waiting.clear();
    if (!key && !code) return login();
    if (!known && $("shell").hidden) $("login-note").textContent ||= "Connecting. Is 'openvoid serve' running?";
    if (!known && $("shell").hidden) $("login").hidden = false;
    if (known) status("No connection to your computer. Trying again. Work that has begun goes on there.");
    timer = setTimeout(connect, wait);
    wait = Math.min(wait * 2, 15000);
  };
}

function receive(message) {
  if (message.method === "session/update") {
    if (view && view.names.has(message.params.sessionId)) update(message.params.update);
  } else if (message.method === "session/request_permission") {
    question(message);
  } else if (message.method) {
    if (message.id !== undefined) send({ id: message.id, error: { code: -32601, message: "there is no such method" } });
  } else {
    const request = waiting.get(message.id);
    waiting.delete(message.id);
    if (request && message.error) request.reject(Object.assign(new Error(message.error.message), { code: message.error.code }));
    else if (request) request.resolve(message.result);
  }
}

// -------------------------------------------------------------------- sessions

// The session on the screen: id for loading it again, the names the server may
// call it, folder, title, the number of prompts at work, and open blocks.
let view = null;

function ago(date) {
  const minutes = Math.round((Date.now() - new Date(date)) / 60000);
  if (minutes < 1) return "now";
  if (minutes < 60) return minutes + " min ago";
  if (minutes < 24 * 60) return Math.round(minutes / 60) + " h ago";
  return new Date(date).toLocaleDateString();
}

async function refresh() {
  if (!ready) return;
  let sessions;
  try {
    ({ sessions } = await ask("session/list", {}));
  } catch {
    return;
  }
  const folders = new Map();
  const before = new Set(asking);
  asking.clear();
  for (const each of sessions) {
    if (each._meta["openvoid/asks"] && !(view && view.names.has(each.sessionId))) asking.add(each.sessionId);
    if (!folders.has(each.cwd)) folders.set(each.cwd, []);
    folders.get(each.cwd).push(each);
  }
  $("folders").replaceChildren(...[...folders.keys()].map((folder) => Object.assign(make("option"), { value: folder })));
  const list = [];
  for (const [folder, members] of folders) {
    const heading = make("h2", "", folder.split("/").pop() || folder);
    heading.title = folder;
    list.push(heading);
    for (const each of members) {
      const working = each._meta && each._meta["openvoid/working"];
      const title = each.title || "Untitled";
      const asks = asking.has(each.sessionId);
      const button = make("button", working ? "working" : "", make("span", "", title), make("small", "", asks ? "❓ waits for your answer" : working ? "working" : ago(each.updatedAt)));
      button.title = title;
      button.dataset.id = each.sessionId;
      button.onclick = () => (view && view.names.has(each.sessionId) && !view.lost ? menu(false) : load(each.sessionId, each.cwd, title));
      list.push(button);
      if (view && view.names.has(each.sessionId) && each.title) $("title").textContent = view.title = title;
    }
  }
  if (!list.length) list.push(make("p", "dim", "There are no sessions yet."));
  $("sessions").replaceChildren(...list);
  mark();
  titleBar();
  for (const id of asking) if (!before.has(id)) notify("asks a question", id);
}

function mark() {
  for (const button of $("sessions").querySelectorAll("button")) button.setAttribute("aria-current", String(!!view && view.names.has(button.dataset.id)));
}

function show(id, folder, title) {
  const draft = view && view.names.has(id) ? $("prompt").value : "";
  view = { id, names: new Set([id]), folder, title, working: 0, block: null, tools: new Map(), commands: [], loading: false, empty: false, lost: false, taken: false };
  $("title").textContent = title;
  $("where").textContent = folder;
  $("usage").textContent = "";
  $("talk").replaceChildren();
  $("questions").replaceChildren();
  $("plan").hidden = true;
  $("composer").hidden = false;
  $("prompt").value = draft;
  for (const name of ["mode", "model", "effort"]) $(name).hidden = true;
  working(0);
  menu(false);
  mark();
  return view;
}

// Ends a session, unless it is at work: that goes on. Only the server knows for sure.
function closeIdle(id) {
  send({ id: ++lastId, method: "session/close", params: { sessionId: id, _meta: { "openvoid/idle": true } } });
}

function leave() {
  if (view && !view.lost) closeIdle(view.id);
}

async function load(id, folder, title) {
  if (view && !view.names.has(id)) leave();
  const mine = show(id, folder, title);
  mine.loading = true;
  try {
    const result = await ask("session/load", { sessionId: id, cwd: folder, mcpServers: [] });
    if (view !== mine) return;
    settings(result.configOptions || []);
    if (result._meta && result._meta["openvoid/working"]) working(result._meta["openvoid/count"]);
    else giveBack(mine);
  } catch (error) {
    if (view === mine && ready) {
      mine.lost = true;
      note(error.message);
      $("composer").hidden = true;
    }
  }
  mine.loading = false;
  if (view === mine) bottom(true);
  refresh();
}

// OpenVoid forgets a prompt if it ends before the model says anything.
function giveBack(mine) {
  if (!cut || !cut.names.has(mine.id)) return;
  const known = [...$("talk").querySelectorAll(".user")].some((each) => each.textContent.startsWith(cut.text));
  if (!known && !$("prompt").value) {
    $("prompt").value = cut.text;
    size();
    note("OpenVoid ended before it got to your last prompt. Here it is again.");
  }
  cut = null;
}

async function begin(folder) {
  const again = view && view.empty && view.folder === folder;
  const result = await ask("session/new", { cwd: folder, mcpServers: [] });
  const draft = again ? $("prompt").value : "";
  leave();
  show(result.sessionId, folder, "New session").empty = true;
  settings(result.configOptions || []);
  $("prompt").value = draft;
}

$("start").onsubmit = async (event) => {
  event.preventDefault();
  const folder = $("folder").value.trim().replace(/(.)\/+$/, "$1");
  $("start-note").textContent = "";
  try {
    await begin(folder);
    $("start").hidden = true;
    $("prompt").focus();
    refresh();
  } catch (error) {
    $("start-note").textContent = error.message;
  }
};

$("new").onclick = () => {
  $("start").hidden = false;
  if (view && !$("folder").value) $("folder").value = view.folder;
  $("folder").focus();
};
$("start-cancel").onclick = () => ($("start").hidden = true);
$("logout").onclick = async () => {
  await forget();
  view = null;
  if (socket) socket.close();
  else login();
};

function menu(open) {
  $("shell").classList.toggle("open", open);
  $("menu").setAttribute("aria-expanded", String(open));
}
$("menu").onclick = () => { menu(true); refresh(); };
$("shade").onclick = () => menu(false);

// ---------------------------------------------------------------- conversation

let stuck = true; // the end of the conversation stays in sight
$("talk").onscroll = () => {
  const talk = $("talk");
  stuck = talk.scrollHeight - talk.scrollTop - talk.clientHeight < 60;
};

new ResizeObserver(() => bottom()).observe($("talk"));

function bottom(force) {
  if (force) stuck = true;
  if (stuck) $("talk").scrollTop = $("talk").scrollHeight;
}

function add(node) {
  view.block = null;
  $("talk").append(node);
  bottom();
  return node;
}

function note(text) {
  add(make("p", "note", text));
}

function working(count) {
  view.working = Math.max(count, 0);
  $("stop").hidden = !view.working;
  if (!view.working) $("questions").replaceChildren();
  titleBar();
}

function titleBar() {
  const asks = $("questions").childElementCount > 0 || asking.size > 0;
  document.title = (asks ? "❓ " : view && view.working ? "● " : "") + (view ? view.title + " · " : "") + "OpenVoid";
}

// Text that grows. It is drawn at most once per frame.
function grow(kind, text) {
  if (!view.block || view.block.kind !== kind) {
    let node, body;
    if (kind === "thought") {
      body = make("div");
      node = make("details", "thought", make("summary", "", "Thoughts"), body);
    } else {
      node = body = make("div", "answer");
    }
    add(node);
    view.block = { kind, body, text: "", drawn: true };
  }
  const block = view.block;
  block.text += text;
  if (!block.drawn) return;
  block.drawn = false;
  requestAnimationFrame(() => {
    block.drawn = true;
    if (kind === "thought") block.body.textContent = block.text;
    else block.body.replaceChildren(...markdown(block.text));
    bottom();
  });
}

const textOf = (content) => (content && content.type === "text" ? content.text : "");

function update(change) {
  switch (change.sessionUpdate) {
    case "user_message_chunk":
      add(make("div", "user", textOf(change.content)));
      break;
    case "agent_message_chunk":
      grow("answer", textOf(change.content));
      break;
    case "agent_thought_chunk":
      grow("thought", textOf(change.content));
      break;
    case "tool_call":
    case "tool_call_update":
      tool(change);
      break;
    case "plan":
      $("plan").replaceChildren(...change.entries.map((entry) => make("li", entry.status, entry.content)));
      $("plan").hidden = !change.entries.some((entry) => entry.status !== "completed");
      break;
    case "available_commands_update":
      view.commands = change.availableCommands;
      break;
    case "config_option_update":
      settings(change.configOptions);
      break;
    case "current_mode_update":
      $("mode").value = change.currentModeId;
      break;
    case "usage_update":
      $("usage").textContent = change.size ? Math.round((100 * change.used) / change.size) + "% of context" : "";
      break;
    case "session_info_update": {
      const meta = change._meta || {};
      if (meta["openvoid/session"]) {
        view.id = meta["openvoid/session"];
        view.names.add(view.id);
        refresh();
      }
      if (meta["openvoid/taken"]) {
        view.lost = view.taken = true;
        working(0);
        note("This session is open somewhere else now. Choose it in the list to have it here again.");
        $("composer").hidden = true;
      }
      if (meta["openvoid/working"] === true) working(Math.max(view.working - 1, 1));
      if (meta["openvoid/working"] === false) {
        working(0);
        notify("is done", view.id);
        refresh();
      }
    }
  }
}

function tool(change) {
  let entry = view.tools.get(change.toolCallId);
  if (!entry) {
    const summary = make("summary", "", change.title || "Tool");
    const node = make("details", "tool", summary);
    entry = { node };
    view.tools.set(change.toolCallId, entry);
    add(node);
  }
  if (change.status) entry.node.className = "tool " + change.status;
  for (const part of change.content || []) {
    entry.node.append(part.type === "diff" ? diff(part) : make("pre", "", textOf(part.content)));
  }
  bottom();
}

function diff(part) {
  const box = make("pre");
  const before = part.oldText ? part.oldText.split("\n") : [];
  const after = part.newText ? part.newText.split("\n") : [];
  let start = 0;
  while (start < before.length && start < after.length && before[start] === after[start]) start++;
  let end = 0;
  while (end < before.length - start && end < after.length - start && before[before.length - 1 - end] === after[after.length - 1 - end]) end++;
  const line = (className, sign, text) => box.append(make("span", className, sign + text + "\n"));
  before.slice(0, start).forEach((text) => line("", "  ", text));
  before.slice(start, before.length - end).forEach((text) => line("del", "- ", text));
  after.slice(start, after.length - end).forEach((text) => line("add", "+ ", text));
  after.slice(after.length - end).forEach((text) => line("", "  ", text));
  return box;
}

// ------------------------------------------------------------------- questions

const asking = new Set(); // sessions in the list that wait for an answer but are not on the screen

function question(message) {
  const { sessionId, toolCall, options } = message.params;
  if (!view || !view.names.has(sessionId)) {
    refresh(); // it asks again when it is opened
    return;
  }
  notify("asks a question", view.id);
  const card = make("div", "question", make("p", "", toolCall.title));
  for (const part of toolCall.content || []) card.append(make("pre", "", textOf(part.content)));
  const row = make("div", "row");
  card.answer = (outcome) => {
    send({ id: message.id, result: { outcome } });
    card.remove();
    titleBar();
  };
  for (const option of options) {
    const button = make("button", option.kind === "allow_once" ? "main" : "", option.name);
    button.type = "button";
    button.onclick = () => card.answer({ outcome: "selected", optionId: option.optionId });
    row.append(button);
  }
  card.append(row);
  if (message.params._meta && message.params._meta["openvoid/typing"]) {
    const field = make("input");
    field.setAttribute("aria-label", "Your answer");
    field.placeholder = "Your answer";
    const form = make("form", "", field, make("button", "", "Answer"));
    form.onsubmit = (event) => {
      event.preventDefault();
      const text = field.value.trim();
      if (text) card.answer({ outcome: "selected", optionId: "text", _meta: { "openvoid/text": text } });
    };
    card.append(form);
  }
  // A tap that was meant for something else must not answer.
  for (const button of row.children) button.disabled = true;
  setTimeout(() => { for (const button of row.children) button.disabled = false; }, 400);
  $("questions").append(card);
  titleBar();
  bottom();
}

// --------------------------------------------------------------- notifications

// The computer and the phone may show them on a locked screen, so they only have
// the title of the session.
async function notify(what, id) {
  if (!document.hidden || !("Notification" in window) || Notification.permission !== "granted") return;
  const button = [...$("sessions").querySelectorAll("button")].find((each) => each.dataset.id === id);
  const title = view && view.names.has(id) ? view.title : button ? button.title : "A session";
  const worker = await navigator.serviceWorker.ready;
  worker.showNotification("OpenVoid", { body: title + " " + what, tag: id, data: id, icon: "/icon.svg" });
}

if ("serviceWorker" in navigator && "Notification" in window) {
  navigator.serviceWorker.register("/worker.js").then(() => ($("notify").hidden = Notification.permission !== "default"), () => {});
  navigator.serviceWorker.onmessage = (event) => {
    const button = [...$("sessions").querySelectorAll("button")].find((each) => each.dataset.id === event.data.open);
    if (button) button.click();
  };
  $("notify").onclick = async () => {
    await Notification.requestPermission();
    $("notify").hidden = Notification.permission !== "default";
  };
}

// ------------------------------------------------------------------ the prompt

const pictures = []; // {type, data}

function drawPictures() {
  $("pictures").replaceChildren(...pictures.map((picture, i) => {
    const image = make("img");
    image.src = "data:" + picture.type + ";base64," + picture.data;
    image.alt = "Picture " + (i + 1);
    const button = make("button", "", image);
    button.type = "button";
    button.title = "Remove this picture";
    button.onclick = () => { pictures.splice(i, 1); drawPictures(); };
    return button;
  }));
}

function addPictures(files) {
  for (const file of files) {
    if (!file.type.startsWith("image/")) continue;
    const reader = new FileReader();
    reader.onload = () => { pictures.push({ type: file.type, data: reader.result.split(",")[1] }); drawPictures(); };
    reader.readAsDataURL(file);
  }
}
$("picture").onchange = () => { addPictures($("picture").files); $("picture").value = ""; };
$("prompt").onpaste = (event) => {
  if (event.clipboardData.files.length) {
    event.preventDefault();
    addPictures(event.clipboardData.files);
  }
};

$("composer").onsubmit = async (event) => {
  event.preventDefault();
  const text = $("prompt").value.trim();
  if ((!text && !pictures.length) || !view || view.loading) return;
  if (!ready) return status("There is no connection, so nothing was sent.");
  const mine = view;
  const sent = pictures.splice(0);
  mine.empty = false;
  const prompt = sent.map((picture) => ({ type: "image", mimeType: picture.type, data: picture.data }));
  add(make("div", "user", text + (prompt.length ? `\n[${prompt.length} picture${prompt.length > 1 ? "s" : ""}]` : "")));
  if (text) prompt.push({ type: "text", text });
  $("prompt").value = "";
  drawPictures();
  suggest();
  size();
  working(mine.working + 1);
  bottom(true);
  // The answer may come when another session is on the screen, or this one again.
  const here = () => view && view.names.has(mine.id);
  try {
    const result = await ask("session/prompt", { sessionId: mine.id, prompt });
    if (here() && result.stopReason === "cancelled") note("Stopped.");
    else notify("is done", mine.id);
  } catch (error) {
    if (here() && ready) note(error.message);
    if (here() && error.code === -32002) { // it ended, so open it again and try there
      if (!$("prompt").value) $("prompt").value = text;
      pictures.unshift(...sent);
      drawPictures();
      load(view.id, view.folder, view.title);
    } else if (!ready && text) cut = { names: mine.names, text };
  }
  if (here()) working(view.working - 1);
  else if (ready) closeIdle(mine.id);
  refresh();
};

$("stop").onclick = () => {
  send({ method: "session/cancel", params: { sessionId: view.id } });
  for (const card of [...$("questions").children]) card.answer({ outcome: "cancelled" });
};

function size() {
  const box = $("prompt");
  box.rows = Math.min(Math.max(box.value.split("\n").length, 1), 10);
}

function suggest() {
  const typed = /^\/(\S*)$/.exec($("prompt").value);
  const found = typed && view ? view.commands.filter((command) => command.name.startsWith(typed[1])).slice(0, 30) : [];
  $("commands").replaceChildren(...found.map((command) => {
    const button = make("button", "", "/" + command.name + " ", make("small", "", command.description));
    button.type = "button";
    button.onclick = () => { $("prompt").value = "/" + command.name + " "; suggest(); $("prompt").focus(); };
    return make("li", "", button);
  }));
  $("commands").hidden = !found.length;
}

$("prompt").oninput = () => { suggest(); size(); };
$("prompt").onkeydown = (event) => {
  if (event.isComposing) return;
  if (event.key === "Escape") $("commands").hidden = true;
  if (event.key === "Tab" && !$("commands").hidden) {
    event.preventDefault();
    $("commands").querySelector("button").click();
  }
  // On a phone Enter is a new line, because there is no Shift+Enter.
  if (event.key === "Enter" && !event.shiftKey && !matchMedia("(pointer: coarse)").matches) {
    event.preventDefault();
    $("composer").requestSubmit();
  }
};

function settings(options) {
  for (const option of options || []) {
    const box = $(option.id);
    if (!box) continue;
    box.replaceChildren(...option.options.map((each) => {
      const node = Object.assign(make("option", "", each.name), { value: each.value });
      if (each.description) node.title = each.description;
      return node;
    }));
    if (!option.options.some((each) => each.value === option.currentValue)) box.append(Object.assign(make("option", "", option.currentValue), { value: option.currentValue }));
    box.value = option.currentValue;
    box.hidden = option.options.length < 2;
    box.title = option.name;
  }
}
for (const name of ["mode", "model", "effort"]) {
  $(name).onchange = async () => {
    const mine = view;
    try {
      const result = await ask("session/set_config_option", { sessionId: mine.id, configId: name, value: $(name).value });
      if (view === mine) settings(result.configOptions);
    } catch (error) {
      if (view === mine) note(error.message);
    }
  };
}

// -------------------------------------------------------------------- Markdown

function inline(text) {
  const nodes = [];
  const pattern = /(`+)(.+?)\1(?!`)|\*\*(.+?)\*\*|(?<![\w*])\*([^*\s](?:[^*]*[^*\s])?)\*(?![\w*])|\[([^\]]+)\]\((https?:\/\/[^\s)]+)\)|(https?:\/\/[^\s<>()"'`]+[^\s<>()"'`.,;:!?])/g;
  let at = 0;
  const link = (address, label) => Object.assign(make("a", "", label), { href: address, target: "_blank", rel: "noopener noreferrer" });
  for (const found of text.matchAll(pattern)) {
    if (found.index > at) nodes.push(text.slice(at, found.index));
    if (found[1]) nodes.push(make("code", "", found[2]));
    else if (found[3]) nodes.push(make("strong", "", ...inline(found[3])));
    else if (found[4]) nodes.push(make("em", "", ...inline(found[4])));
    // The address is shown, so that a label cannot hide where it leads.
    else if (found[5]) nodes.push(link(found[6], found[5]), found[5] === found[6] ? "" : " (" + found[6].split("/")[2] + ")");
    else nodes.push(link(found[7], found[7]));
    at = found.index + found[0].length;
  }
  if (at < text.length) nodes.push(text.slice(at));
  return nodes;
}

function markdown(text) {
  const nodes = [];
  const lines = text.split("\n");
  const cells = (line) => line.trim().replace(/^\||\|$/g, "").split("|").map((cell) => cell.trim());
  const LIST = /^(\s*)([-*+]|\d+[.)])\s+(.*)$/;
  const FENCE = /^\s*(`{3,}|~{3,})/;
  for (let i = 0; i < lines.length; ) {
    const line = lines[i];
    const fence = FENCE.exec(line);
    const heading = /^(#{1,6})\s+(.*)$/.exec(line);
    if (fence) {
      const code = [];
      for (i++; i < lines.length && !lines[i].trim().startsWith(fence[1]); i++) code.push(lines[i]);
      i++;
      nodes.push(make("pre", "", make("code", "", code.join("\n"))));
    } else if (heading) {
      nodes.push(make("h" + Math.min(heading[1].length + 1, 4), "", ...inline(heading[2])));
      i++;
    } else if (line.includes("|") && /^\s*\|?\s*:?-+:?\s*(\|\s*:?-+:?\s*)*\|?\s*$/.test(lines[i + 1] || "") && lines[i + 1].includes("|")) {
      const table = make("table", "", make("tr", "", ...cells(line).map((cell) => make("th", "", ...inline(cell)))));
      for (i += 2; i < lines.length && lines[i].includes("|"); i++) table.append(make("tr", "", ...cells(lines[i]).map((cell) => make("td", "", ...inline(cell)))));
      nodes.push(table);
    } else if (LIST.test(line)) {
      const first = LIST.exec(line);
      const root = make(/\d/.test(first[2]) ? "ol" : "ul");
      if (root.tagName === "OL") root.start = parseInt(first[2], 10);
      const levels = [{ indent: first[1].length, list: root }];
      for (; i < lines.length; i++) {
        const item = LIST.exec(lines[i]);
        if (item) {
          while (levels.length > 1 && item[1].length < levels.at(-1).indent) levels.pop();
          if (item[1].length > levels.at(-1).indent + 1 && levels.at(-1).list.lastChild) {
            const inner = make(/\d/.test(item[2]) ? "ol" : "ul");
            levels.at(-1).list.lastChild.append(inner);
            levels.push({ indent: item[1].length, list: inner });
          }
          levels.at(-1).list.append(make("li", "", ...inline(item[3])));
        } else if (/^\s+\S/.test(lines[i]) && !FENCE.test(lines[i])) {
          levels.at(-1).list.lastChild.append(" ", ...inline(lines[i].trim()));
        } else {
          break;
        }
      }
      nodes.push(root);
    } else if (!line.trim()) {
      i++;
    } else {
      const words = [line];
      for (i++; i < lines.length && lines[i].trim() && !FENCE.test(lines[i]) && !LIST.test(lines[i]) && !/^#{1,6}\s/.test(lines[i]) && !lines[i].includes("|"); i++) words.push(lines[i]);
      nodes.push(make("p", "", ...inline(words.join("\n"))));
    }
  }
  return nodes;
}

// ----------------------------------------------------------------------- start

$("login").onsubmit = async (event) => {
  event.preventDefault();
  const token = $("token").value.trim();
  $("token").value = "";
  if (!token) return;
  await setToken(token);
  wait = 500;
  connect();
};

document.addEventListener("visibilitychange", () => {
  if (document.hidden) return;
  if (!socket) connect();
  else refresh();
});
setInterval(() => { if (!document.hidden) refresh(); }, 30000);

// A link brings a code behind "#", which no server gets to see.
if (location.hash.startsWith("#code=")) {
  code = location.hash.slice("#code=".length);
  history.replaceState(null, "", "/");
}
if (window.isSecureContext) {
  store((keys) => keys.get("token")).then((kept) => { key = kept || null; }, () => {}).then(connect);
} else {
  login("This address is not encrypted. OpenVoid needs https:// or an address on this computer.");
}
