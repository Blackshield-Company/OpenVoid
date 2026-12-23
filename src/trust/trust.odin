// The folders the user trusts: ~/.config/openvoid/trust.json. Paths are
// canonical, and trust covers everything below a folder.
package trust

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:unicode/utf8"

import "../permissions"
import "../textutil"
import "../userfile"

@(private)
Stored :: struct {
	folders: []string,
}

path :: proc(home: string, allocator := context.allocator) -> string {
	return fmt.aprintf("%s/.config/openvoid/trust.json", home, allocator = allocator)
}

// Folders that hold far more than one project: /tmp, and the home directory
// with everything above it, such as /home and /. Trust in them is for one
// session only. Both arguments must be canonical.
never_remembered :: proc(folder, home: string) -> bool {
	if folder == "/" || folder == "/home" || folder == "/tmp" {
		return true
	}
	if tmp, ok := permissions.canonical("/tmp", context.temp_allocator); ok && folder == tmp {
		return true
	}
	return permissions.within(folder, home)
}

// Reads the list. A missing file is an empty list. With a problem the list is
// empty, so a damaged or exposed file trusts nothing.
load :: proc(home: string, allocator := context.allocator) -> (folders: []string, problem: string) {
	name := path(home, context.temp_allocator)
	file, open_err := os.open(name)
	if open_err == .Not_Exist {
		return
	}
	if open_err != nil {
		return nil, fmt.aprintf("cannot read %s: %s", name, os.error_string(open_err), allocator = allocator)
	}
	defer os.close(file)

	info, stat_err := os.fstat(file, context.temp_allocator)
	if stat_err != nil || info.mode & os.perm(0o022) != {} {
		return nil, fmt.aprintf("%s can be changed by other users; check it, then run: chmod 600 %s", name, name, allocator = allocator)
	}
	data, read_err := os.read_entire_file(file, context.temp_allocator)
	if read_err != nil {
		return nil, fmt.aprintf("cannot read %s: %s", name, os.error_string(read_err), allocator = allocator)
	}

	object, _ := textutil.parse_object(string(data), allocator)
	list, is_list := object["folders"].(json.Array)
	valid := is_list && len(object) == 1
	result := make([dynamic]string, allocator)
	for value in list {
		folder, is_string := value.(json.String)
		valid &&= is_string && os.is_absolute_path(folder)
		append(&result, folder)
	}
	if !valid {
		return nil, fmt.aprintf("%s is damaged; correct or delete it", name, allocator = allocator)
	}
	return result[:], ""
}

// Whether a canonical folder or one above it was remembered. Entries that may
// not be remembered do not count, in case the file was edited by hand.
is_trusted :: proc(home, folder: string) -> (trusted: bool, problem: string) {
	if never_remembered(folder, home) {
		return false, ""
	}
	folders: []string
	folders, problem = load(home, context.temp_allocator)
	for known in folders {
		if !never_remembered(known, home) && permissions.within(known, folder) {
			return true, problem
		}
	}
	return false, problem
}

// Adds a canonical folder to the list. `problem` is empty on success.
remember :: proc(home, folder: string) -> (problem: string) {
	if never_remembered(folder, home) {
		return "this folder is never remembered"
	}
	// The JSON encoder would write something else than this name.
	if !utf8.valid_string(folder) {
		return "the folder name is not valid UTF-8"
	}
	folders: []string
	folders, problem = load(home, context.temp_allocator)
	if problem != "" {
		return
	}
	for known in folders {
		if known == folder {
			return ""
		}
	}
	list := make([dynamic]string, context.temp_allocator)
	append(&list, ..folders)
	append(&list, folder)
	return save(home, list[:])
}

// Removes exactly this folder; one above or below it stays on the list.
forget :: proc(home, folder: string) -> (found: bool, problem: string) {
	folders: []string
	folders, problem = load(home, context.temp_allocator)
	if problem != "" {
		return
	}
	kept := make([dynamic]string, context.temp_allocator)
	for known in folders {
		if known == folder {
			found = true
		} else {
			append(&kept, known)
		}
	}
	if found {
		problem = save(home, kept[:])
	}
	return
}

@(private)
save :: proc(home: string, folders: []string) -> (problem: string) {
	name := path(home, context.temp_allocator)
	data, marshal_err := json.marshal(Stored{folders}, {pretty = true}, context.temp_allocator)
	if marshal_err != nil {
		return "cannot encode the list"
	}
	if err := userfile.store(name, data); err != nil {
		return fmt.tprintf("cannot write %s: %s", name, os.error_string(err))
	}
	return ""
}
