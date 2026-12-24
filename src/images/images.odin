// Pictures for the model. Only the header is read here, for the type and the
// size; the server decodes the rest.
package images

import "core:encoding/base64"
import "core:fmt"
import "core:strings"

import "../provider"

// What the Anthropic API takes: 5 MB as base64 and 8000 pixels a side.
MAX_BYTES :: 3_700_000
MAX_SIDE  :: 8000

// Whether the data starts like a picture that models can read: PNG, JPEG, GIF
// or WebP.
identify :: proc(data: []byte) -> (type: string, width, height: int, ok: bool) {
	text := string(data)
	switch {
	case strings.has_prefix(text, "\x89PNG\r\n\x1a\n"):
		if len(data) < 24 || text[12:16] != "IHDR" {
			return
		}
		type, width, height = "image/png", big(data[16:20]), big(data[20:24])
	case strings.has_prefix(text, "GIF87a"), strings.has_prefix(text, "GIF89a"):
		if len(data) < 10 {
			return
		}
		type, width, height = "image/gif", little(data[6:8]), little(data[8:10])
	case strings.has_prefix(text, "\xff\xd8\xff"):
		type = "image/jpeg"
		width, height = jpeg_size(data)
	case len(data) >= 30 && text[:4] == "RIFF" && text[8:12] == "WEBP":
		type = "image/webp"
		switch text[12:16] {
		case "VP8X": width, height = little(data[24:27]) + 1, little(data[27:30]) + 1
		case "VP8 ": width, height = little(data[26:28]) & 0x3fff, little(data[28:30]) & 0x3fff
		case "VP8L":
			bits := little(data[21:25])
			width, height = bits & 0x3fff + 1, bits >> 14 & 0x3fff + 1
		}
	}
	return type, width, height, width > 0 && height > 0
}

// Makes a picture for a message out of a file that `identify` knows.
encode :: proc(data: []byte, allocator := context.allocator) -> (image: provider.Image, problem: string) {
	type, width, height, ok := identify(data)
	if !ok {
		return {}, "this is not a PNG, JPEG, GIF or WebP picture"
	}
	if len(data) > MAX_BYTES || width > MAX_SIDE || height > MAX_SIDE {
		return {}, fmt.tprintf(
			"the picture is too large (%d x %d pixels, %.1f MB); at most %d pixels a side and %.1f MB. " +
			"Make a smaller copy, for example with: magick IN -resize 1600x1600 OUT.jpg",
			width, height, f64(len(data)) / 1e6, MAX_SIDE, f64(MAX_BYTES) / 1e6,
		)
	}
	text, err := base64.encode(data, allocator = allocator)
	if err != nil {
		return {}, "out of memory"
	}
	return {type = type, data = text, width = width, height = height}, ""
}

// From a server that sends base64.
decode :: proc(text: string, allocator := context.allocator) -> (image: provider.Image, problem: string) {
	if len(text) > MAX_BYTES * 2 {
		return {}, "the picture is too large"
	}
	for c in transmute([]byte)text {
		switch c {
		case 'A' ..= 'Z', 'a' ..= 'z', '0' ..= '9', '+', '/', '=':
		case:
			return {}, "the picture is not valid base64"
		}
	}
	data, err := base64.decode(text, allocator = context.temp_allocator)
	if err != nil {
		return {}, "the picture is not valid base64"
	}
	return encode(data, allocator)
}

// For people, and for models that cannot see it.
describe :: proc(image: provider.Image) -> string {
	return fmt.tprintf("%s, %d x %d pixels", image.type, image.width, image.height)
}

// Walks over the segments to the one with the size.
@(private)
jpeg_size :: proc(data: []byte) -> (width, height: int) {
	at := 2
	for at + 9 <= len(data) {
		if data[at] != 0xff {
			return
		}
		marker := data[at + 1]
		switch marker {
		case 0xff: // padding
			at += 1
			continue
		case 0xc0 ..= 0xc3, 0xc5 ..= 0xc7, 0xc9 ..= 0xcb, 0xcd ..= 0xcf:
			return big(data[at + 7:at + 9]), big(data[at + 5:at + 7])
		}
		at += 2 + max(big(data[at + 2:at + 4]), 2)
	}
	return
}

@(private)
big :: proc(bytes: []byte) -> (value: int) {
	for b in bytes {
		value = value << 8 | int(b)
	}
	return
}

@(private)
little :: proc(bytes: []byte) -> (value: int) {
	#reverse for b in bytes {
		value = value << 8 | int(b)
	}
	return
}
