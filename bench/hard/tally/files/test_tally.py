import unittest

from tally import TallyError, run


class TallyTest(unittest.TestCase):
    def test_programs(self):
        self.assertEqual(run("print 1 + 2 * 3; print (1 + 2) * 3;"), "7\n9\n")
        self.assertEqual(run('let a = "x"; a = a + "y"; print a; print a == "xy";'), "xy\ntrue\n")
        self.assertEqual(run("let i = 0; while i < 3 { print i; i = i + 1; }"), "0\n1\n2\n")
        self.assertEqual(run("if nil { print 1; } else if 0 { print 2; } else { print 3; }"), "2\n")

    def test_errors(self):
        for source in ("print x;", "x = 1;", "print 1 / 0;", "print 1 +;", 'print "a" - 1;'):
            with self.assertRaises(TallyError):
                run(source)


if __name__ == "__main__":
    unittest.main()
