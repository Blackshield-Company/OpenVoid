// Writes OpenVoid's own files in ~/.config/openvoid, readable only by their
// owner.
package userfile

import "core:fmt"
import "core:os"

DIRECTORY_MODE :: 0o700
FILE_MODE      :: 0o600

// Replaces a file. The new one is complete and private before it gets its
// final name, so no reader sees a partial or public one.
store :: proc(name: string, data: []byte) -> os.Error {
	dir := os.dir(name)
	if err := os.mkdir_all(dir, os.perm(DIRECTORY_MODE)); err != nil && err != .Exist {
		return err
	}
	os.change_mode(dir, os.perm(DIRECTORY_MODE)) or_return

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
