// Writes OpenVoid's own files in the home directory, readable only by their
// owner.
package userfile

import "core:fmt"
import "core:os"

DIRECTORY_MODE :: 0o700
FILE_MODE      :: 0o600

// Makes a private folder and those above it, if they are missing.
make_folder :: proc(path: string) -> os.Error {
	for _ in 0 ..< 20 {
		// It gives up with .Exist when another OpenVoid makes one of the folders at
		// the same moment, although those below are still missing.
		err := os.mkdir_all(path, os.perm(DIRECTORY_MODE))
		if err != nil && err != .Exist {
			return err
		}
		if os.is_directory(path) {
			return nil
		}
	}
	return .Not_Exist
}

// Replaces a file. The new one is complete and private before it gets its
// final name, so no reader sees a partial or public one.
store :: proc(path: string, data: []byte) -> os.Error {
	dir := os.dir(path)
	make_folder(dir) or_return
	os.change_mode(dir, os.perm(DIRECTORY_MODE)) or_return

	// Settings may be links to a folder that the user keeps in git. The link stays.
	name := path
	for _ in 0 ..< 10 {
		target, err := os.read_link(name, context.temp_allocator)
		if err != nil {
			break // no link
		}
		name = target if os.is_absolute_path(target) else fmt.tprintf("%s/%s", os.dir(name), target)
	}
	if _, err := os.read_link(name, context.temp_allocator); err == nil {
		return .Invalid_Path
	}

	temporary := fmt.tprintf("%s.%d.tmp", name, os.get_pid())
	os.remove(temporary) // left by a crashed process with the same id
	file := os.open(temporary, {.Write, .Create, .Excl}, os.perm(FILE_MODE)) or_return
	err := write_private(file, data)
	if close_err := os.close(file); err == nil {
		err = close_err
	}
	if err == nil {
		err = os.rename(temporary, name)
	}
	if err != nil {
		os.remove(temporary)
	}
	return err
}

@(private)
write_private :: proc(file: ^os.File, data: []byte) -> os.Error {
	os.fchange_mode(file, os.perm(FILE_MODE)) or_return // whatever the umask
	os.write(file, data) or_return
	return os.sync(file)
}
