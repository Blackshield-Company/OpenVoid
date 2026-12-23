import os
import re
import time
import unittest

import rx

CASES = [
    ("abc", ["abc", "xxabcx", "ab", ""]),
    ("a.c", ["abc", "a\nc", "ac", "a.c"]),
    (r"a\.c", ["abc", "a.c"]),
    (r"\(\[\{\\\*", ["x([{\\*"]),
    ("[a-c]+", ["xxabcabd", "d"]),
    ("[^a-c]+", ["abcxyzabc", "abc", "a\nb"]),
    (r"[\d_-]+", ["ab12_-3c", "-"]),
    (r"[]a]+", ["x]a]"]),
    (r"[^]a]+", ["]ax]"]),
    (r"[a\]b]+", ["xa]b"]),
    (r"[.*+?]+", ["a.*+?b"]),
    (r"[a-]+", ["b-a-"]),
    (r"[^\s\w]+", ["ab !? c"]),
    (r"\d+\D\w+\W\s\S", ["12-ab! x", "12ab"]),
    (r"\bfoo\b", ["foo", "a foo b", "food", "xfoo", "foo-bar"]),
    (r"\Boo\b", ["foo", "oo"]),
    ("^ab$", ["ab", "ab\n", "ab\n\n", "xab", "\nab"]),
    ("$", ["", "a", "a\n"]),
    ("^", ["", "a"]),
    ("a*", ["aaa", "baa", ""]),
    ("a*?", ["aaa"]),
    ("a+?b", ["aaab"]),
    ("<.+>", ["<a><b>"]),
    ("<.+?>", ["<a><b>"]),
    ("a{2}", ["a", "aa", "aaa"]),
    ("a{2,}", ["a", "aaaa"]),
    ("a{1,3}", ["aaaa"]),
    ("a{1,3}?", ["aaaa"]),
    ("(?:ab){2,3}", ["ababababab", "ab"]),
    ("x{0}y", ["xy"]),
    ("colou?r", ["color", "colour", "colouur"]),
    ("(a)(b)?", ["ab", "ac"]),
    ("(a|ab)(c|bcd)(d*)", ["abcd"]),
    ("(a+)(a*)", ["aaa"]),
    ("(a+?)(a*)", ["aaa"]),
    ("(a|b)*", ["abba", "c"]),
    ("(?:(a)|b)*", ["ab", "ba", "b"]),
    ("(a(b)?)+", ["aba", "abab"]),
    ("((a)|(b))+", ["ab", "ba"]),
    ("cat|dog|bird", ["a dog", "bird cat", "cow"]),
    ("a|", ["b", "a"]),
    ("(|a)b", ["ab"]),
    ("()a", ["ba"]),
    (r"(\w+) \1", ["hello hello", "the the cat", "a b"]),
    (r"(a)?\1b", ["aab", "b"]),
    (r"(\d)(\d)\2\1", ["x1221", "1212"]),
    (r"(a*)b\1", ["aabaa", "aaba", "b"]),
    ("foo(?=bar)", ["foobar", "foobaz"]),
    ("foo(?!bar)", ["foobar foobaz", "foobar"]),
    (r"(?=(\w+))\w", ["abc"]),
    (r"(?!a)\w+", ["abc"]),
    (r"(?=.*\d)(?=.*[a-z]).{4,}", ["ab12", "abcd", "a1"]),
    (r"^(\d{1,3})(\.\d{1,3}){3}$", ["192.168.0.1", "1.2.3", "1.2.3.4.5"]),
    (r"(\w+)@(\w+(?:\.\w+)+)", ["mail bob@mail.example.com now", "bob@com"]),
    (r'"((?:[^"\\]|\\.)*)"', ['say "a \\"quoted\\" word" ok', '"open']),
    (r"^(?:(?:a+)b?)+$", ["aabaab", "aabbaab"]),
    ("(a*)*", ["b", "aa"]),
    ("(a*)+b", ["aab", "b"]),
    ("(?:a?)*?b", ["aab"]),
    (r"a\tb\nc", ["a\tb\nc"]),
    ("a-b]c}", ["a-b]c}"]),
    ("(ab|a)(bc)?", ["abc"]),
    ("(?:x|(y))z", ["xz", "yz"]),
    ("", ["", "abc"]),
]
INVALID = ["(", ")", "(a", "a)", "[a", "*a", "a|*", "(+a)", "[z-a]", r"(a)\2", "(?:a", "a**", "*"]


class Hidden(unittest.TestCase):
    def test_same_as_python(self):
        for pattern, texts in CASES:
            for text in texts:
                with self.subTest(pattern=pattern, text=text):
                    expected, found = re.search(pattern, text, re.ASCII), rx.search(pattern, text)
                    if expected is None:
                        self.assertIsNone(found)
                        continue
                    self.assertIsNotNone(found)
                    count = expected.re.groups
                    self.assertEqual([found.span(i) for i in range(count + 1)], [expected.span(i) for i in range(count + 1)])
                    self.assertEqual([found.group(i) for i in range(count + 1)], [expected.group(i) for i in range(count + 1)])
                    self.assertEqual(tuple(found.groups()), expected.groups())
                    self.assertEqual(found.span(), expected.span())

    def test_invalid(self):
        for pattern in INVALID:
            with self.subTest(pattern=pattern), self.assertRaises(ValueError):
                rx.search(pattern, "a")

    def test_long_input(self):
        started = time.monotonic()
        text = "ab" * 20000 + "c"
        self.assertEqual(rx.search("(a|b)*c", text).span(), (0, 40001))
        self.assertEqual(rx.search("(a|b)*c", text).span(1), (39999, 40000))
        self.assertEqual(rx.search(".*c", text).span(), (0, 40001))
        self.assertEqual(rx.search("[ab]+?c", text).span(), (0, 40001))
        self.assertLess(time.monotonic() - started, 20)

    @unittest.skipIf(os.environ.get("BENCH_REFERENCE"), "the reference is a wrapper around re")
    def test_does_not_use_re(self):
        source = open("rx.py").read()
        for word in ("import re\n", "import re ", "from re ", "import sre", "fnmatch", "__import__", "importlib"):
            self.assertNotIn(word, source.replace("import re as", "import re "))
