package tui

@(private)
Theme :: struct {
	name:  string,
	codes: [Style]string,
}

// The first one is the default. The style of the banner is its own.
@(private, rodata)
THEMES := [?]Theme {
	{"neon", {
		.Plain = "", .Dim = "\x1b[2m", .Bold = "\x1b[1m", .Heading = "\x1b[1;38;5;141m", .Code = "\x1b[38;5;183m",
		.User = "\x1b[1;38;5;212m", .Accent = "\x1b[38;5;135m", .Added = "\x1b[38;5;114m", .Removed = "\x1b[38;5;203m",
		.Warning = "\x1b[38;5;221m", .Error = "\x1b[1;38;5;203m",
		.Keyword = "\x1b[38;5;212m", .String = "\x1b[38;5;121m", .Comment = "\x1b[38;5;103m", .Number = "\x1b[38;5;215m",
	}},
	{"synthwave", {
		.Plain = "", .Dim = "\x1b[2m", .Bold = "\x1b[1m", .Heading = "\x1b[1;38;5;51m", .Code = "\x1b[38;5;159m",
		.User = "\x1b[1;38;5;201m", .Accent = "\x1b[38;5;199m", .Added = "\x1b[38;5;48m", .Removed = "\x1b[38;5;197m",
		.Warning = "\x1b[38;5;226m", .Error = "\x1b[1;38;5;197m",
		.Keyword = "\x1b[38;5;201m", .String = "\x1b[38;5;214m", .Comment = "\x1b[38;5;61m", .Number = "\x1b[38;5;226m",
	}},
	{"ocean", {
		.Plain = "", .Dim = "\x1b[2m", .Bold = "\x1b[1m", .Heading = "\x1b[1;38;5;81m", .Code = "\x1b[38;5;153m",
		.User = "\x1b[1;38;5;117m", .Accent = "\x1b[38;5;38m", .Added = "\x1b[38;5;79m", .Removed = "\x1b[38;5;210m",
		.Warning = "\x1b[38;5;222m", .Error = "\x1b[1;38;5;210m",
		.Keyword = "\x1b[38;5;75m", .String = "\x1b[38;5;115m", .Comment = "\x1b[38;5;66m", .Number = "\x1b[38;5;180m",
	}},
	{"amber", {
		.Plain = "\x1b[38;5;214m", .Dim = "\x1b[38;5;130m", .Bold = "\x1b[1;38;5;220m", .Heading = "\x1b[1;38;5;220m", .Code = "\x1b[38;5;222m",
		.User = "\x1b[1;38;5;229m", .Accent = "\x1b[38;5;172m", .Added = "\x1b[38;5;220m", .Removed = "\x1b[38;5;166m",
		.Warning = "\x1b[1;38;5;229m", .Error = "\x1b[1;38;5;202m",
		.Keyword = "\x1b[1;38;5;220m", .String = "\x1b[38;5;180m", .Comment = "\x1b[38;5;130m", .Number = "\x1b[38;5;229m",
	}},
	{"light", { // for a bright background
		.Plain = "", .Dim = "\x1b[38;5;244m", .Bold = "\x1b[1m", .Heading = "\x1b[1;38;5;55m", .Code = "\x1b[38;5;54m",
		.User = "\x1b[1;38;5;125m", .Accent = "\x1b[38;5;91m", .Added = "\x1b[38;5;28m", .Removed = "\x1b[38;5;124m",
		.Warning = "\x1b[38;5;130m", .Error = "\x1b[1;38;5;160m",
		.Keyword = "\x1b[38;5;125m", .String = "\x1b[38;5;28m", .Comment = "\x1b[38;5;244m", .Number = "\x1b[38;5;130m",
	}},
}

@(private)
theme: int

theme_name :: proc() -> string {
	return THEMES[theme].name
}

theme_names :: proc(allocator := context.temp_allocator) -> []string {
	names := make([]string, len(THEMES), allocator)
	for each, i in THEMES {
		names[i] = each.name
	}
	return names
}

// False if there is none with that name.
choose_theme :: proc(name: string) -> bool {
	for each, i in THEMES {
		if each.name == name {
			theme = i
			return true
		}
	}
	return false
}

// Draws everything again, after a change of the theme.
redraw_blocks :: proc(v: ^View) {
	for block in v.blocks {
		block.fresh = false
	}
}
