import unittest

from tally import TallyError, run


class Hidden(unittest.TestCase):
    def prints(self, source, *lines):
        self.assertEqual(run(source), "".join(line + "\n" for line in lines), source)

    def fails(self, source, line, column):
        with self.assertRaises(TallyError, msg=source) as caught:
            run(source)
        self.assertEqual((caught.exception.line, caught.exception.column), (line, column), source)
        self.assertTrue(str(caught.exception).startswith("line %d, column %d: " % (line, column)), str(caught.exception))

    def test_scope(self):
        self.prints("let a = 1; if true { let a = 2; print a; a = 3; print a; } print a;", "2", "3", "1")
        self.prints("let a = 1; if true { a = 2; } print a;", "2")
        self.fails("if true { let a = 1; }\nprint a;", 2, 7)
        self.prints("let i = 0; let fs = []; while i < 3 { let j = i; push(fs, fn() { return j; }); i = i + 1; } print fs[0]() + fs[1]() * 10 + fs[2]() * 100;", "210")
        self.prints("let a = 1; if true { let a = a + 1; print a; }", "2")

    def test_functions(self):
        self.prints("fn add(a, b) { return a + b; } print add(1, 2); print add; print fn() {}; print add(1, 2) == 3;", "3", "<fn add>", "<fn>", "true")
        self.prints("fn f() { } print f(); fn g() { return; } print g();", "nil", "nil")
        self.prints("fn counter() { let n = 0; return fn() { n = n + 1; return n; }; } let a = counter(); let b = counter(); a(); a(); print a(); print b();", "3", "1")
        self.prints("fn add(a) { return fn(b) { return a + b; }; } print add(1)(2);", "3")
        self.prints("fn fib(n) { if n < 2 { return n; } return fib(n - 1) + fib(n - 2); } print fib(15);", "610")
        self.prints("fn even(n) { if n == 0 { return true; } return odd(n - 1); } fn odd(n) { if n == 0 { return false; } return even(n - 1); } print even(10);", "true")
        self.prints("fn f(n) { while true { if n > 3 { return n; } n = n + 1; } } print f(0);", "4")
        self.prints("let x = 1; fn show() { print x; } x = 2; show(); if true { let x = 3; show(); }", "2", "2")
        self.prints("fn t(x) { print x; return x; } fn f(a, b, c) { } f(t(1), t(2), t(3));", "1", "2", "3")
        self.prints("fn f(a) { let b = a; a = 5; return b + a; } print f(1);", "6")
        self.prints("fn f() {} print f == f; print f == fn() {}; let g = f; print g;", "true", "false", "<fn f>")
        self.prints("print fn(a) { return a * 2; }(4);", "8")

    def test_deep_recursion(self):
        self.prints("fn down(n) { if n == 0 { return 0; } return 1 + down(n - 1); } print down(5000);", "5000")

    def test_endless_recursion_is_an_error(self):
        with self.assertRaises(TallyError):
            run("fn f() { return f(); } f();")

    def test_logic(self):
        self.prints("print nil or 5; print 0 and 7; print false and 1; print 1 or 2; print nil and 1;", "5", "7", "false", "1", "nil")
        self.prints("fn t(x) { print x; return x; } t(false) and t(1); t(2) or t(3); print true or 1 / 0;", "false", "2", "true")
        self.prints("print true or false and false; print 1 == 2 or 3 == 3; print !nil and 4;", "true", "true", "4")

    def test_loops(self):
        self.prints("let i = 0; while true { i = i + 1; if i == 2 { continue; } if i > 4 { break; } print i; }", "1", "3", "4")
        self.prints("let i = 0; while i < 2 { i = i + 1; while true { break; } print i; }", "1", "2")
        self.fails("break;", 1, 1)
        self.fails("while true { fn f() { continue; } }", 1, 23)
        self.fails("print 1;\n  return 2;", 2, 3)
        self.fails("fn f() { break; }", 1, 10)

    def test_lists(self):
        self.prints('print [1, "a", [nil, true]]; print []; print "a"; print [fn() {}, len];', '[1, "a", [nil, true]]', "[]", "a", "[<fn>, <fn len>]")
        self.prints("let xs = [1, 2]; let ys = xs; ys[0] = 5; push(xs, 3); print xs; print len(ys); print xs[2];", "[5, 2, 3]", "3", "3")
        self.prints("let m = [[1], [2, 3]]; m[1][0] = 9; print m; print m[1][1];", "[[1], [9, 3]]", "3")
        self.prints('print [1, [2]] == [1, [2]]; print [1] == [true]; print [0] != [false]; print [1] == [1, 2]; print len("abc"); print push([], 1);', "true", "false", "true", "false", "3", "nil")
        self.prints("fn f() { return [1, 2]; } print f()[1]; let len = 3; print len;", "2", "3")
        self.prints("fn f(xs) { push(xs, 1); } let a = []; f(a); f(a); print a;", "[1, 1]")

    def test_runtime_positions(self):
        self.fails("let a = 1;\n  print a + b;", 2, 13)
        self.fails("x = 1;", 1, 1)
        self.fails('print 1 +\n  2 * "a";', 2, 5)
        self.fails("print -nil;", 1, 7)
        self.fails("print 6 / (3 - 3);", 1, 9)
        self.fails("let xs = [1];\nprint xs[1];", 2, 9)
        self.fails("let xs = [1]; xs[-1] = 2;", 1, 17)
        self.fails("let xs = [1]; print xs[true];", 1, 23)
        self.fails("let n = 5; print n[0];", 1, 19)
        self.fails("fn f(a) { }\nf(1, 2);", 2, 2)
        self.fails("let n = 5; n();", 1, 13)
        self.fails("print len(5);", 1, 10)
        self.fails("push(1, 2);", 1, 5)
        self.fails("len();", 1, 4)
        self.fails("fn f() {\n  return y;\n}\nf();", 2, 10)

    def test_syntax_positions(self):
        self.fails("print 1 +;", 1, 10)
        self.fails("print 1", 1, 8)
        self.fails("print 1;\nprint @;", 2, 7)
        self.fails('print 1;\n let a = "abc;', 2, 10)
        self.fails("1 = 2;", 1, 3)
        self.fails("let = 2;", 1, 5)
        self.fails("if true { print 1;", 1, 19)
        self.fails("fn f(a b) { }", 1, 8)
        self.fails("print [1, 2;", 1, 12)
        self.fails('let s = "two\nlines"; print ;', 2, 15)

    def test_syntax_errors_come_first(self):
        with self.assertRaises(TallyError) as caught:
            run("print x; print 2 +;")
        self.assertEqual(caught.exception.column, 19)

    def test_postfix_calls_and_indexes_compose(self):
        self.prints("fn make(x) { return [fn() { return x; }]; } print make(7)[0]();", "7")

    def test_builtin_scoping_and_identity(self):
        self.prints('print len("ab"); if true { let len = fn(x) { return 9; }; print len([]); } print len([1, 2]);', "2", "9", "2")
        self.prints("print len == len; print len == push; print push;", "true", "false", "<fn push>")

    def test_comments_preserve_output_and_positions(self):
        self.prints("let a = 1; # print 99;\nprint a; # ignored", "1")
        self.fails("# comment\n  print @;", 2, 9)

    def test_more_runtime_error_positions(self):
        self.fails("print 8 % 0;", 1, 9)
        self.fails("push([], 1, 2);", 1, 5)
        self.fails('len("a", 2);', 1, 4)
