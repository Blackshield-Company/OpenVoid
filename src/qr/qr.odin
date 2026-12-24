// Draws a text as a QR code for a terminal: bytes, error correction level M,
// versions 1 to 10 of ISO/IEC 18004. That is enough for an address with a token.
package qr

import "core:strings"

MAX_SIZE :: 57
QUIET    :: 4 // light modules around it

Code :: struct {
	size:  int,
	dark:  [MAX_SIZE][MAX_SIZE]bool, // row, column
	fixed: [MAX_SIZE][MAX_SIZE]bool, // not for data
}

@(private)
Layout :: struct {
	check:  int, // bytes for error correction in each block
	blocks: int, // of `data` bytes
	data:   int,
	larger: int, // further blocks with one more byte
}

@(rodata, private)
LAYOUTS := [11]Layout {
	{},
	{10, 1, 16, 0}, {16, 1, 28, 0}, {26, 1, 44, 0}, {18, 2, 32, 0}, {24, 2, 43, 0},
	{16, 4, 27, 0}, {18, 4, 31, 0}, {22, 2, 38, 2}, {22, 3, 36, 2}, {26, 4, 43, 1},
}

// The centers of the small squares, besides 6.
@(rodata, private)
CENTERS := [11][2]int{{}, {}, {18, 0}, {22, 0}, {26, 0}, {30, 0}, {34, 0}, {22, 38}, {24, 42}, {26, 46}, {28, 50}}

// Fails if the text is longer than 213 bytes.
encode :: proc(text: string) -> (code: Code, ok: bool) {
	version, room := 0, 0
	for v in 1 ..= 10 {
		layout := LAYOUTS[v]
		room = layout.blocks * layout.data + layout.larger * (layout.data + 1)
		if len(text) + (2 if v < 10 else 3) <= room {
			version = v
			break
		}
	}
	if version == 0 {
		return
	}

	stream := make([dynamic]byte, 0, room, context.temp_allocator)
	put :: proc(stream: ^[dynamic]byte, used: ^int, value, count: int) {
		for i := count - 1; i >= 0; i -= 1 {
			if used^ % 8 == 0 {
				append(stream, 0)
			}
			stream[len(stream) - 1] |= u8(value >> uint(i) & 1) << uint(7 - used^ % 8)
			used^ += 1
		}
	}
	used := 0
	put(&stream, &used, 4, 4)
	put(&stream, &used, len(text), 8 if version < 10 else 16)
	for i in 0 ..< len(text) {
		put(&stream, &used, int(text[i]), 8)
	}
	put(&stream, &used, 0, 4)
	for filler := 0xec; len(stream) < room; filler ~= 0xec ~ 0x11 {
		append(&stream, u8(filler))
	}

	code.size = 17 + 4 * version
	draw_fixed(&code, version)
	draw_data(&code, interleave(stream[:], LAYOUTS[version]))
	best, least := 0, max(int)
	for mask in 0 ..< 8 {
		apply_mask(&code, mask)
		draw_format(&code, mask)
		if cost := penalty(&code); cost < least {
			best, least = mask, cost
		}
		apply_mask(&code, mask) // takes it back
	}
	apply_mask(&code, best)
	draw_format(&code, best)
	return code, true
}

// Two rows in each line, dark on light whatever the colors of the terminal are.
draw :: proc(code: ^Code, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	is_dark :: proc(code: ^Code, row, column: int) -> bool {
		return row >= 0 && column >= 0 && row < code.size && column < code.size && code.dark[row][column]
	}
	for row := -QUIET; row < code.size + QUIET; row += 2 {
		strings.write_string(&b, "\x1b[38;5;16;48;5;231m")
		for column in -QUIET ..< code.size + QUIET {
			above, below := is_dark(code, row, column), is_dark(code, row + 1, column)
			strings.write_string(&b, "█" if above && below else "▀" if above else "▄" if below else " ")
		}
		strings.write_string(&b, "\x1b[0m\n")
	}
	return strings.to_string(b)
}

@(private)
multiply :: proc(a, b: u8) -> (product: u8) {
	a, b := a, b
	for b != 0 {
		if b & 1 != 0 {
			product ~= a
		}
		a = a << 1 ~ (0x1d if a & 0x80 != 0 else 0)
		b >>= 1
	}
	return
}

// The data of all blocks in turns, then their error correction in turns.
@(private)
interleave :: proc(data: []byte, layout: Layout) -> []byte {
	divisor: [32]u8 // without the leading 1
	divisor[layout.check - 1] = 1
	root := u8(1)
	for _ in 0 ..< layout.check {
		for i in 0 ..< layout.check {
			divisor[i] = multiply(divisor[i], root)
			if i + 1 < layout.check {
				divisor[i] ~= divisor[i + 1]
			}
		}
		root = multiply(root, 2)
	}
	count := layout.blocks + layout.larger
	parts := make([][]byte, count, context.temp_allocator)
	checks := make([][32]u8, count, context.temp_allocator)
	at := 0
	for &part, i in parts {
		length := layout.data + (1 if i >= layout.blocks else 0)
		part = data[at:][:length]
		at += length
		for value in part {
			factor := value ~ checks[i][0]
			copy(checks[i][:], checks[i][1:layout.check])
			checks[i][layout.check - 1] = 0
			for &check, j in checks[i][:layout.check] {
				check ~= multiply(divisor[j], factor)
			}
		}
	}
	result := make([dynamic]byte, context.temp_allocator)
	for column in 0 ..= layout.data {
		for part in parts {
			if column < len(part) {
				append(&result, part[column])
			}
		}
	}
	for column in 0 ..< layout.check {
		for check in checks {
			append(&result, check[column])
		}
	}
	return result[:]
}

@(private)
fix :: proc(code: ^Code, row, column: int, dark: bool) {
	if row >= 0 && column >= 0 && row < code.size && column < code.size {
		code.dark[row][column], code.fixed[row][column] = dark, true
	}
}

@(private)
draw_fixed :: proc(code: ^Code, version: int) {
	last := code.size - 1
	for i in 0 ..< code.size {
		fix(code, 6, i, i % 2 == 0)
		fix(code, i, 6, i % 2 == 0)
	}
	for corner in ([][2]int{{3, 3}, {3, last - 3}, {last - 3, 3}}) {
		for y in -4 ..= 4 {
			for x in -4 ..= 4 {
				distance := max(abs(x), abs(y))
				fix(code, corner[0] + y, corner[1] + x, distance != 2 && distance != 4)
			}
		}
	}
	centers := [3]int{6, CENTERS[version][0], CENTERS[version][1]}
	for row in centers {
		for column in centers {
			if row == 0 || column == 0 || code.fixed[row][column] && (row == 6) == (column == 6) || row == 6 && column > last - 9 || column == 6 && row > last - 9 {
				continue
			}
			for y in -2 ..= 2 {
				for x in -2 ..= 2 {
					fix(code, row + y, column + x, max(abs(x), abs(y)) != 1)
				}
			}
		}
	}
	draw_format(code, 0)
	if version >= 7 {
		rest := version
		for _ in 0 ..< 12 {
			rest = rest << 1 ~ (rest >> 11) * 0x1f25
		}
		value := version << 12 | rest
		for i in 0 ..< 18 {
			dark := value >> uint(i) & 1 != 0
			fix(code, i / 3, last - 10 + i % 3, dark)
			fix(code, last - 10 + i % 3, i / 3, dark)
		}
	}
}

@(private)
draw_format :: proc(code: ^Code, mask: int) {
	rest := mask // level M is 00
	for _ in 0 ..< 10 {
		rest = rest << 1 ~ (rest >> 9) * 0x537
	}
	value := (mask << 10 | rest) ~ 0x5412
	last := code.size - 1
	for i in 0 ..< 15 {
		dark := value >> uint(i) & 1 != 0
		switch {
		case i < 6:  fix(code, i, 8, dark)
		case i < 8:  fix(code, i + 1, 8, dark)
		case i == 8: fix(code, 8, 7, dark)
		case:        fix(code, 8, 14 - i, dark)
		}
		if i < 8 {
			fix(code, 8, last - i, dark)
		} else {
			fix(code, last - 14 + i, 8, dark)
		}
	}
	fix(code, last - 7, 8, true)
}

@(private)
draw_data :: proc(code: ^Code, data: []byte) {
	at := 0
	for right := code.size - 1; right >= 1; right -= 2 {
		if right == 6 {
			right = 5
		}
		up := (right + 1) & 2 == 0
		for i in 0 ..< code.size {
			row := code.size - 1 - i if up else i
			for column in ([2]int{right, right - 1}) {
				if !code.fixed[row][column] && at < len(data) * 8 {
					code.dark[row][column] = data[at / 8] >> uint(7 - at % 8) & 1 != 0
					at += 1
				}
			}
		}
	}
}

@(private)
apply_mask :: proc(code: ^Code, mask: int) {
	for y in 0 ..< code.size {
		for x in 0 ..< code.size {
			flip: bool
			switch mask {
			case 0: flip = (x + y) % 2 == 0
			case 1: flip = y % 2 == 0
			case 2: flip = x % 3 == 0
			case 3: flip = (x + y) % 3 == 0
			case 4: flip = (x / 3 + y / 2) % 2 == 0
			case 5: flip = x * y % 2 + x * y % 3 == 0
			case 6: flip = (x * y % 2 + x * y % 3) % 2 == 0
			case 7: flip = ((x + y) % 2 + x * y % 3) % 2 == 0
			}
			if flip && !code.fixed[y][x] {
				code.dark[y][x] = !code.dark[y][x]
			}
		}
	}
}

// How hard it is to read: long runs, blocks, false corners, and too much of one color.
@(private)
penalty :: proc(code: ^Code) -> (cost: int) {
	count := 0
	for turned in ([2]bool{false, true}) {
		for a in 0 ..< code.size {
			run := 0
			history: u16
			for b in 0 ..< code.size {
				dark := code.dark[b][a] if turned else code.dark[a][b]
				count += int(dark) if !turned else 0
				same := b > 0 && (history & 1 != 0) == dark
				run = run + 1 if same else 1
				cost += 3 if run == 5 else 1 if run > 5 else 0
				history = history << 1 | u16(dark)
				if b >= 10 && (history & 0x7ff == 0b10111010000 || history & 0x7ff == 0b00001011101) {
					cost += 40
				}
				if !turned && a > 0 && b > 0 && code.dark[a - 1][b] == dark && code.dark[a][b - 1] == dark && code.dark[a - 1][b - 1] == dark {
					cost += 3
				}
			}
		}
	}
	total := code.size * code.size
	return cost + abs(count * 20 - total * 10) / total * 10
}
