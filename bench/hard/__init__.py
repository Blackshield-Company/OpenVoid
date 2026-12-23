"""Harder tasks, one folder each: prompt.md, files, hidden, and a solution that
bench/check_tasks.py uses to prove that the hidden tests can be passed."""
import pathlib

HERE = pathlib.Path(__file__).resolve().parent
CHECK = "python3 -m unittest -q test_hidden"


def read(folder):
    return {str(path.relative_to(folder)): path.read_text() for path in sorted(folder.rglob("*")) if path.is_file() and "__pycache__" not in path.parts}


def load(task):
    for prompt in sorted(HERE.glob("*/prompt.md")):
        folder = prompt.parent
        files = read(folder / "files")
        own = [name[:-3] for name in files if name.startswith("test_") and name.endswith(".py")]
        task(folder.name, prompt.read_text().strip(), files, read(folder / "hidden"), " ".join([CHECK, *own]), read(folder / "solution"), hard=True)
    migrate(task)


# Generated, because its size is the difficulty: 48 modules use an old API in
# several ways, and look-alikes must stay.
NAMES = "orders invoices users stock prices carts coupons returns audits reports labels routes".split()


def module(number, new):
    name, kind = NAMES[number % 12], number // 12
    table = "%s_%d" % (name, kind)
    head = ['"""Access to %s."""' % table]
    if kind == 0:
        head += ["from store import db"]
        call = "db"
    elif kind == 1:
        head += ["from store import db as database"]
        call = "database"
    elif kind == 2:
        head += ["import store.db"]
        call = "store.db"
    else:
        head += ["from store.db import fetch_all, fetch_one" if new else "from store.db import query"]
        call = ""

    def many(sql, *args):
        prefix = call + "." if call else ""
        if new:
            return "%sfetch_all(%s)" % (prefix, ", ".join([sql, *args]))
        return "%squery(%s%s)" % (prefix, sql, ", [%s]" % ", ".join(args) if args else "")

    def one(sql, *args):
        prefix = call + "." if call else ""
        if new:
            return "%sfetch_one(%s)" % (prefix, ", ".join([sql, *args]))
        return "%squery(%s%s, one=True)" % (prefix, sql, ", [%s]" % ", ".join(args) if args else "")

    return "\n".join(head + [
        "", "",
        "def find(key):",
        "    return " + one('"SELECT * FROM %s WHERE id = ?"' % table, "key"),
        "", "",
        "def listing(owner, limit=%d):" % (10 + number),
        "    # query(sql, args) was slow here once, see the wiki",
        "    rows = " + many('"SELECT * FROM %s WHERE owner = ? LIMIT ?"' % table, "owner", "limit"),
        "    return [row[\"id\"] for row in rows]",
        "", "",
        "def count():",
        "    return " + one('"SELECT COUNT(*) AS n FROM %s"' % table) + '["n"]',
        "", "",
        "def search(index, text):",
        '    """The index has a method query, too, which is something else."""',
        "    return index.query(text, one=True) or []",
        "",
    ])


STORE = '''"""The database, here only a recorder."""
calls = []


def %s


def reset():
    del calls[:]
'''
OLD = '''query(sql, args=(), one=False):
    """Returns all rows, or with one=True the first row or None."""
    calls.append((sql, tuple(args), one))
    rows = [{"id": len(calls), "n": 1}]
    return rows[0] if one else rows'''
NEW = '''fetch_all(sql, *args):
    """Returns all rows."""
    calls.append((sql, args, False))
    return [{"id": len(calls), "n": 1}]


def fetch_one(sql, *args):
    """Returns the first row or None."""
    calls.append((sql, args, True))
    return {"id": len(calls), "n": 1}'''


def migrate(task):
    def files(new):
        result = {"store/__init__.py": "", "store/db.py": STORE % (NEW if new else OLD), "app/__init__.py": ""}
        for number in range(48):
            result["app/%s_%d.py" % (NAMES[number % 12], number // 12)] = module(number, new)
        result["app/dynamic.py"] = "\n".join([
            '"""Runs queries that come from the configuration."""', "from store import db", "", "",
            "def run(sql, args, first=False):",
            *(["    return db.fetch_one(sql, *args) if first else db.fetch_all(sql, *args)"] if new else ["    return db.query(sql, args, first)"]), ""])
        return result

    before, after = files(False), files(True)
    prompt = (
        "In store/db.py, replace the function query with two functions: fetch_all(sql, *args) returns all rows, and fetch_one(sql, *args) returns "
        "the first row or None. The values are now separate arguments instead of a sequence. What they record in calls stays the same as before. "
        "Remove query, and change every caller in the package app. Do not change anything else: some objects have a method query that has "
        "nothing to do with this one, and comments stay as they are."
    )
    check = '''
import importlib
import inspect
import unittest

from store import db

BEFORE = %r
TABLES = %r


class Index:
    def query(self, text, one=False):
        return [text, one]


class Hidden(unittest.TestCase):
    def test_store(self):
        self.assertFalse(hasattr(db, "query"))
        db.reset()
        self.assertEqual(db.fetch_all("a", 1, 2), [{"id": 1, "n": 1}])
        self.assertEqual(db.fetch_one("b"), {"id": 2, "n": 1})
        self.assertEqual(db.calls, [("a", (1, 2), False), ("b", (), True)])

    def test_modules(self):
        for number, table in enumerate(TABLES):
            with self.subTest(table=table):
                module = importlib.import_module("app." + table)
                db.reset()
                self.assertEqual(module.find(7)["id"], 1)
                self.assertEqual(module.listing("bob"), [2])
                self.assertEqual(module.count(), 1)
                self.assertEqual(module.search(Index(), "x"), ["x", True])
                self.assertEqual(db.calls, [
                    ("SELECT * FROM %%s WHERE id = ?" %% table, (7,), True),
                    ("SELECT * FROM %%s WHERE owner = ? LIMIT ?" %% table, ("bob", 10 + number), False),
                    ("SELECT COUNT(*) AS n FROM %%s" %% table, (), True),
                ])

    def test_dynamic(self):
        from app import dynamic
        db.reset()
        self.assertEqual(dynamic.run("a", [1]), [{"id": 1, "n": 1}])
        self.assertEqual(dynamic.run("b", (), first=True), {"id": 2, "n": 1})
        self.assertEqual(db.calls, [("a", (1,), False), ("b", (), True)])

    def test_nothing_else_changed(self):
        for name, before in BEFORE.items():
            now = open(name).read()
            for line in before.split("\\n"):
                if "query" not in line or "#" in line or "method" in line or "index." in line:
                    self.assertIn(line, now.split("\\n"), name)
''' % ({k: v for k, v in before.items() if k.startswith("app/")}, ["%s_%d" % (NAMES[n % 12], n // 12) for n in range(48)])
    task("migrate", prompt, before, {"test_hidden.py": check.lstrip("\n")}, CHECK, after, hard=True)
