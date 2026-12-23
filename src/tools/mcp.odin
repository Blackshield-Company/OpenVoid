package tools

import "base:runtime"

import "../provider"

// NOT IMPLEMENTED. This is only the interface planned for the next milestone;
// nothing creates or calls an MCP client yet. See docs/mcp.md.
MCP_Client :: struct {
	data:       rawptr,
	// Tools the server offers, to be listed next to the built-in ones.
	list_tools: proc(data: rawptr, allocator: runtime.Allocator) -> (specs: []provider.Tool_Spec, ok: bool),
	// Calls a tool with JSON object arguments. Callers must ask the permission
	// gate first: a server is outside the workspace sandbox.
	call_tool:  proc(data: rawptr, name, arguments: string, allocator: runtime.Allocator) -> Result,
	close:      proc(data: rawptr),
}
