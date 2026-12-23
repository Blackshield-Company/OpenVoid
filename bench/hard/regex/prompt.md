Write rx.py, a regular expression matcher. Do not use the re module or anything built on it; the standard library is otherwise fine.

`rx.search(pattern, text)` returns None or a match object with `span(n=0)`, `group(n=0)` and `groups()`. For the supported syntax it must give exactly what Python's `re.search` gives without flags, including the positions of the groups. A group that did not take part has the span (-1, -1) and the group None.

Supported: literals and escaped punctuation, `\n`, `\t`, `.`, sets such as `[a-z_\d]` and `[^...]`, `\d \D \w \W \s \S \b \B`, `^`, `$`, the quantifiers `* + ? {m} {m,} {m,n}` and their lazy forms with `?`, `(...)`, `(?:...)`, `(?=...)`, `(?!...)`, `|`, and back references `\1` to `\9`. Text is ASCII only.

Raise ValueError for patterns that are not valid: unbalanced parentheses, an unclosed set, a quantifier with nothing to repeat or directly after another quantifier (`a**`), a reversed range, a back reference to a group that does not exist.

It must also cope with long input: `rx.search("(a|b)*c", "ab" * 20000 + "c")` has to work and to finish within a few seconds.

Add test_rx.py with your own tests.
