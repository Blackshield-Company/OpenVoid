"""Benchmark tasks. Each has a prompt, files, and a hidden check.

`check` is a shell script that runs in a copy of the finished workspace, after
the files in `hidden` were put there. Exit code 0 means solved.
"""
import textwrap

import hard


def d(text):
    return textwrap.dedent(text).lstrip("\n")


TASKS = {}


def task(name, prompt, files, hidden, check, solution=None, hard=False):
    TASKS[name] = dict(prompt=prompt, files=files, hidden=hidden, check=check, solution=solution, hard=hard)


# 1. Find and fix a bug from a failing test.
task(
    "fix-intervals",
    "The test suite fails (python3 -m unittest). Find the bug and fix it. Do not change the tests.",
    {
        "sched/__init__.py": "",
        "sched/intervals.py": d('''
            """Half-open intervals [start, end)."""


            def merge(intervals):
                """Merges overlapping and touching intervals."""
                result = []
                for start, end in sorted(intervals):
                    if result and start <= result[-1][1]:
                        result[-1] = (result[-1][0], end)
                    else:
                        result.append((start, end))
                return result


            def subtract(intervals, busy):
                """Removes the busy intervals from the given ones."""
                free = []
                busy = merge(busy)
                for start, end in merge(intervals):
                    for b_start, b_end in busy:
                        if b_end <= start or b_start >= end:
                            continue
                        if b_start > start:
                            free.append((start, b_start))
                        start = b_end
                    if start < end:
                        free.append((start, end))
                return free
        '''),
        "tests/__init__.py": "",
        "tests/test_intervals.py": d('''
            import unittest
            from sched.intervals import merge, subtract


            class IntervalTest(unittest.TestCase):
                def test_merge(self):
                    self.assertEqual(merge([(5, 7), (1, 3), (3, 4)]), [(1, 4), (5, 7)])

                def test_day(self):
                    self.assertEqual(subtract([(8, 18)], [(9, 12), (10, 11), (13, 14)]), [(8, 9), (12, 13), (14, 18)])
        '''),
    },
    {
        "tests/test_hidden.py": d('''
            import unittest
            from sched.intervals import merge, subtract


            class HiddenTest(unittest.TestCase):
                def test_nested(self):
                    self.assertEqual(merge([(1, 10), (2, 3), (4, 5), (10, 11)]), [(1, 11)])
                    self.assertEqual(merge([]), [])

                def test_subtract(self):
                    self.assertEqual(subtract([(0, 5)], [(0, 9), (1, 2)]), [])
        '''),
    },
    "python3 -m unittest -q",
)

# 2. Rename across files without touching what only looks alike.
task(
    "rename",
    "Rename the function get_user to fetch_user everywhere in this project, including imports, calls and the docs. "
    "Do not touch other names such as get_user_name, and keep the JSON key \"get_user\" in routes.json, because clients depend on it. "
    "handlers.py looks the function up by that key and must keep working.",
    {
        "app/__init__.py": "from .store import get_user, get_user_name\n",
        "app/store.py": d('''
            USERS = {1: {"name": "Ada", "team": 2}, 2: {"name": "Lin", "team": 1}}


            def get_user(user_id):
                return USERS[user_id]


            def get_user_name(user_id):
                return get_user(user_id)["name"]
        '''),
        "app/teams.py": d('''
            from . import store
            from .store import get_user as load


            def team_of(user_id):
                return store.get_user(user_id)["team"]


            def same_team(a, b):
                return load(a)["team"] == load(b)["team"]
        '''),
        "app/handlers.py": d('''
            import json
            import os
            from . import store

            HANDLERS = {"get_user": store.get_user, "get_user_name": store.get_user_name}


            def handle(path, *args):
                with open(os.path.join(os.path.dirname(__file__), "..", "routes.json")) as f:
                    routes = json.load(f)
                return HANDLERS[routes[path]](*args)
        '''),
        "routes.json": '{"/user": "get_user", "/name": "get_user_name"}\n',
        "docs/api.md": "# API\n\n`get_user(id)` returns a user, `get_user_name(id)` only the name.\n",
    },
    {
        "check.py": d('''
            import re, app
            from app import handlers, store, teams
            assert app.fetch_user(1)["name"] == "Ada" and app.get_user_name(2) == "Lin"
            assert not hasattr(store, "get_user") and not hasattr(app, "get_user")
            assert handlers.handle("/user", 2)["name"] == "Lin" and handlers.handle("/name", 1) == "Ada"
            assert teams.team_of(1) == 2 and not teams.same_team(1, 2)
            assert open("routes.json").read().count('"get_user"') == 1
            docs = open("docs/api.md").read()
            assert "fetch_user(id)" in docs and "get_user_name(id)" in docs and not re.search(r"\\bget_user\\b", docs)
        '''),
    },
    "python3 check.py",
)


# 3. One small change in a long file with many similar functions.
def big_file():
    parts = ['"""Unit conversions, generated once and edited by hand since."""\n']
    for i in range(1, 260):
        rounding = "round(value * %d / 7, 3)" % i if i != 183 else "round(value * 183 / 7)"
        parts.append("\n\ndef convert_%d(value):\n    if value < 0:\n        raise ValueError(\"negative\")\n    return %s\n" % (i, rounding))
    return "".join(parts)


task(
    "big-file",
    "In units.py, exactly one of the convert functions rounds to a whole number instead of three digits. "
    "Fix it. Also make convert_200 accept negative values. Change nothing else.",
    {"units.py": big_file()},
    {
        "check.py": d('''
            import difflib, units
            from original import TEXT
            assert units.convert_183(1) == round(183 / 7, 3)
            assert units.convert_200(-7) == -200 and units.convert_200(7) == 200
            for i in (199, 201, 183):
                try:
                    getattr(units, "convert_%d" % i)(-1)
                except ValueError:
                    continue
                raise AssertionError(i)
            changed = [l for l in difflib.unified_diff(TEXT.split("\\n"), open("units.py").read().split("\\n"), n=0) if l[0] in "+-" and l[:3] not in ("+++", "---")]
            assert len(changed) <= 6, changed
        '''),
        "original.py": "TEXT = %r\n" % big_file(),
    },
    "python3 check.py",
)

# 4. A feature in JavaScript, from a description.
task(
    "cache-ttl",
    "Extend the LRU cache in cache.js: the constructor takes an optional second argument, an options object with ttl in milliseconds "
    "and now, a function that returns the current time (default Date.now). An entry expires ttl ms after it was last set; get does not "
    "prolong it. Expired entries count as missing in get, has and size, and must be dropped before any live entry is evicted. "
    "Without ttl nothing changes. Add tests to cache.test.js and run them with node --test.",
    {
        "package.json": '{"name": "cache", "version": "1.0.0", "type": "commonjs", "scripts": {"test": "node --test"}}\n',
        "cache.js": d('''
            'use strict';

            class LRUCache {
              constructor(capacity) {
                if (!(capacity > 0)) throw new RangeError('capacity must be positive');
                this.capacity = capacity;
                this.map = new Map();
              }

              get size() {
                return this.map.size;
              }

              has(key) {
                return this.map.has(key);
              }

              get(key) {
                if (!this.map.has(key)) return undefined;
                const value = this.map.get(key);
                this.map.delete(key);
                this.map.set(key, value);
                return value;
              }

              set(key, value) {
                this.map.delete(key);
                if (this.map.size >= this.capacity) this.map.delete(this.map.keys().next().value);
                this.map.set(key, value);
                return this;
              }
            }

            module.exports = { LRUCache };
        '''),
        "cache.test.js": d('''
            const test = require('node:test');
            const assert = require('node:assert');
            const { LRUCache } = require('./cache');

            test('evicts the least recently used entry', () => {
              const c = new LRUCache(2);
              c.set('a', 1).set('b', 2);
              c.get('a');
              c.set('c', 3);
              assert.strictEqual(c.get('b'), undefined);
              assert.strictEqual(c.get('a'), 1);
            });
        '''),
    },
    {
        "hidden.test.js": d('''
            const test = require('node:test');
            const assert = require('node:assert');
            const { LRUCache } = require('./cache');

            test('ttl', () => {
              let t = 0;
              const c = new LRUCache(2, { ttl: 10, now: () => t });
              c.set('a', 1);
              t = 5; c.set('b', undefined);
              assert.strictEqual(c.get('a'), 1);
              assert.ok(c.has('b'));
              t = 10;
              assert.strictEqual(c.get('a'), undefined);
              assert.ok(!c.has('a') && c.size === 1);
              c.set('c', 3);
              assert.ok(c.has('b') && c.has('c'));
              t = 14; c.set('b', 2); t = 16;
              assert.strictEqual(c.get('b'), 2);
            });

            test('drops expired entries first', () => {
              let t = 0;
              const c = new LRUCache(2, { ttl: 10, now: () => t });
              c.set('old', 1); t = 8; c.set('live', 2); c.get('old'); t = 11;
              c.set('new', 3);
              assert.ok(c.has('live') && c.has('new') && c.size === 2);
            });

            test('no ttl', () => {
              const c = new LRUCache(1);
              c.set('a', 1); c.set('b', 2);
              assert.ok(!c.has('a') && c.get('b') === 2 && c.size === 1);
              assert.throws(() => new LRUCache(0), RangeError);
            });
        '''),
    },
    "node --test hidden.test.js cache.test.js",
)

# 5. C with a Makefile: tabs matter, and the bug is not where it shows.
task(
    "c-ring",
    "make test crashes or fails. Fix the ring buffer in ring.c. Then add a target named asan to the Makefile that builds test_ring_asan "
    "from the same sources with -fsanitize=address,undefined and runs it.",
    {
        "Makefile": "CC = cc\nCFLAGS = -std=c11 -Wall -Wextra -g\n\ntest: test_ring\n\t./test_ring\n\ntest_ring: test_ring.c ring.c ring.h\n\t$(CC) $(CFLAGS) -o $@ test_ring.c ring.c\n\n.PHONY: test\n",
        "ring.h": d('''
            #ifndef RING_H
            #define RING_H
            #include <stddef.h>
            #include <stdbool.h>

            typedef struct {
            \tint *items;
            \tsize_t capacity, head, count;
            } Ring;

            bool ring_init(Ring *r, size_t capacity);
            void ring_free(Ring *r);
            /* Grows when full. */
            bool ring_push(Ring *r, int value);
            bool ring_pop(Ring *r, int *value);
            #endif
        '''),
        "ring.c": d('''
            #include "ring.h"
            #include <stdlib.h>

            bool ring_init(Ring *r, size_t capacity) {
            \tr->items = malloc(capacity * sizeof *r->items);
            \tr->capacity = capacity;
            \tr->head = r->count = 0;
            \treturn r->items != NULL;
            }

            void ring_free(Ring *r) {
            \tfree(r->items);
            \tr->items = NULL;
            }

            static bool grow(Ring *r) {
            \tsize_t capacity = r->capacity * 2;
            \tint *items = realloc(r->items, capacity);
            \tif (!items) return false;
            \tr->items = items;
            \tr->capacity = capacity;
            \treturn true;
            }

            bool ring_push(Ring *r, int value) {
            \tif (r->count == r->capacity && !grow(r)) return false;
            \tr->items[(r->head + r->count) % r->capacity] = value;
            \tr->count++;
            \treturn true;
            }

            bool ring_pop(Ring *r, int *value) {
            \tif (r->count == 0) return false;
            \t*value = r->items[r->head];
            \tr->head = (r->head + 1) % r->capacity;
            \tr->count--;
            \treturn true;
            }
        '''),
        "test_ring.c": d('''
            #include "ring.h"
            #include <assert.h>
            #include <stdio.h>

            int main(void) {
            \tRing r;
            \tint v;
            \tassert(ring_init(&r, 4));
            \tfor (int i = 0; i < 4; i++) assert(ring_push(&r, i));
            \tassert(ring_pop(&r, &v) && v == 0);
            \tassert(ring_pop(&r, &v) && v == 1);
            \tfor (int i = 4; i < 100; i++) assert(ring_push(&r, i));
            \tfor (int i = 2; i < 100; i++) assert(ring_pop(&r, &v) && v == i);
            \tassert(!ring_pop(&r, &v));
            \tring_free(&r);
            \tputs("ok");
            }
        '''),
    },
    {
        "hidden.c": d('''
            #include "ring.h"
            #include <assert.h>
            int main(void) {
            \tfor (int skip = 0; skip < 5; skip++) {
            \t\tRing r; int v, next = 0;
            \t\tassert(ring_init(&r, 5));
            \t\tfor (int i = 0; i < 5; i++) ring_push(&r, i);
            \t\tfor (int i = 0; i < skip; i++) assert(ring_pop(&r, &v) && v == next++);
            \t\tfor (int i = 5; i < 60; i++) assert(ring_push(&r, i));
            \t\twhile (ring_pop(&r, &v)) assert(v == next++);
            \t\tassert(next == 60);
            \t\tring_free(&r);
            \t}
            }
        '''),
    },
    "make -s test && rm -f test_ring_asan && make -s asan && test -x test_ring_asan && "
    "cc -std=c11 -g -fsanitize=address,undefined -o hidden hidden.c ring.c && ./hidden",
)


# 6. Find something in a tree with a lot of noise.
def haystack():
    files = {".gitignore": "dist/\n"}
    for i in range(120):
        files["services/s%03d/config.ini" % i] = "[service]\nname = s%03d\nport = %d\nupstream = s%03d\n" % (i, 7000 + i * 3, (i * 37 + 11) % 120)
        files["services/s%03d/main.py" % i] = "# service %d\nimport configparser\n\n\ndef limit():\n    return %d\n" % (i, i % 9 + 1)
    files["services/s042/config.ini"] = "[service]\nname = billing-gateway\nport = 7126\nupstream = s077\n"
    files["services/s077/main.py"] = "# service 77\nimport configparser\n\nBURST = 3\n\n\ndef limit():\n    return BURST * 14 + 5\n"
    files["dist/services/s042/config.ini"] = "[service]\nname = billing-gateway\nport = 1\nupstream = s001\n"
    return files


task(
    "haystack",
    "Every directory in services/ has a config.ini that names the service it sends traffic to (upstream) and a main.py with a limit() function. "
    "What does limit() return for the upstream of the service named billing-gateway? dist/ is outdated build output. "
    "Write only the number to answer.txt.",
    haystack(),
    {},
    'test "$(tr -d "[:space:]" < answer.txt)" = 47',
)

# 7. A small program from a specification.
task(
    "csv-cli",
    "Write report.py as described in SPEC.md. Use only the standard library.",
    {
        "SPEC.md": d('''
            # report.py

            `python3 report.py FILE --by COLUMN [--sum COLUMN] [--desc]`

            Reads a CSV file with a header line and prints one line per distinct value
            of the --by column: the value, a tab, and the number of rows, or with --sum
            the sum of that column.

            - Sums are exact decimals: 0.1 + 0.2 is 0.3. Print them without trailing
              zeros and without an exponent: 1.50 is 1.5, 100 is 100.
            - An empty cell in the --sum column counts as 0.
            - Sort by the number, smallest first, or largest first with --desc. Equal
              numbers are always sorted by the value, from A to Z, also with --desc.
            - Cells may be quoted and contain commas and line breaks. Print a line break
              in a value as a space.
            - An unknown column, a missing file or a cell that is no number: one line on
              stderr that starts with "error:", nothing on stdout, exit code 2.
            - An empty file is an error as well. A header without rows prints nothing.
        '''),
        "sample.csv": 'city,amount,note\nOslo,1.50,"a, b"\nRome,2,\nOslo,0.1,x\n',
    },
    {
        "check.py": d('''
            import subprocess, sys
            def run(text, *args, name="t.csv"):
                if text is not None:
                    open("t.csv", "w", newline="").write(text)
                p = subprocess.run([sys.executable, "report.py", name, *args], capture_output=True, text=True)
                return p.returncode, p.stdout, p.stderr
            T = 'c,n\\nb,0.1\\na,0.2\\nb,0.2\\n"x\\ny",100\\na,\\n"q,r",0.30\\n'
            assert run(T, "--by", "c", "--sum", "n")[:2] == (0, "a\\t0.2\\nb\\t0.3\\nq,r\\t0.3\\nx y\\t100\\n")
            assert run(T, "--by", "c", "--sum", "n", "--desc")[:2] == (0, "x y\\t100\\nb\\t0.3\\nq,r\\t0.3\\na\\t0.2\\n")
            assert run(T, "--by", "c")[:2] == (0, "q,r\\t1\\nx y\\t1\\na\\t2\\nb\\t2\\n")
            assert run("c,n\\n", "--by", "c")[:2] == (0, "")
            assert run("c,n\\na,1000000\\na,-1000000\\n", "--by", "c", "--sum", "n")[:2] == (0, "a\\t0\\n")
            for args in [(T, "--by", "zz"), (T, "--by", "c", "--sum", "zz"), ("c,n\\na,1\\nb,x\\n", "--by", "c", "--sum", "n"), ("", "--by", "c")]:
                code, out, err = run(*args)
                assert code == 2 and out == "" and err.startswith("error:") and err.count("\\n") == 1, (args, code, out, err)
            assert run(None, "--by", "c", name="missing.csv")[0] == 2
        '''),
    },
    "python3 check.py",
)

# 8. Behaviour that is spread over several files.
task(
    "discount",
    "Add a coupon system to the shop package. Order gets a method apply_coupon(code). Coupons live in a dict COUPONS in shop/coupons.py: "
    "SAVE10 takes 10 percent off, MINUS5 takes 5.00 off but only if the subtotal is at least 20.00. Money is in integer cents everywhere; "
    "round a percentage discount down. Unknown codes and unmet conditions raise CouponError from shop/errors.py. Only one coupon per order: "
    "a second apply_coupon raises CouponError, too. The condition is checked when the coupon is applied, but the discount always "
    "follows the subtotal: items added after the coupon change it. Shipping is not discounted, but free shipping depends on the subtotal after the discount. Show the discount as its own "
    "line in the receipt, between Subtotal and Shipping, only if there is one. Keep the existing tests passing.",
    {
        "shop/__init__.py": "from .order import Order\n",
        "shop/errors.py": "class ShopError(Exception):\n    pass\n\n\nclass StockError(ShopError):\n    pass\n",
        "shop/shipping.py": "FREE_FROM = 5000\nFLAT = 499\n\n\ndef shipping_cost(amount):\n    return 0 if amount >= FREE_FROM else FLAT\n",
        "shop/order.py": d('''
            from .shipping import shipping_cost


            class Order:
                def __init__(self):
                    self.lines = []

                def add(self, name, cents, quantity=1):
                    self.lines.append((name, cents, quantity))

                @property
                def subtotal(self):
                    return sum(cents * quantity for _, cents, quantity in self.lines)

                @property
                def shipping(self):
                    return shipping_cost(self.subtotal)

                @property
                def total(self):
                    return self.subtotal + self.shipping
        '''),
        "shop/receipt.py": d('''
            def money(cents):
                return "%d.%02d" % divmod(cents, 100)


            def receipt(order):
                rows = [("%dx %s" % (quantity, name), cents * quantity) for name, cents, quantity in order.lines]
                rows += [("Subtotal", order.subtotal), ("Shipping", order.shipping), ("Total", order.total)]
                return "\\n".join("%-20s%10s" % (label, money(cents)) for label, cents in rows)
        '''),
        "test_shop.py": d('''
            import unittest
            from shop import Order
            from shop.receipt import receipt


            class ShopTest(unittest.TestCase):
                def test_total(self):
                    order = Order()
                    order.add("Tea", 1250, 2)
                    self.assertEqual(order.total, 2999)
                    self.assertEqual(receipt(order).split("\\n")[1].split(), ["Subtotal", "25.00"])
        '''),
    },
    {
        "test_hidden.py": d('''
            import unittest
            from shop import Order
            from shop.errors import CouponError, ShopError
            from shop.receipt import receipt


            def order(*prices):
                result = Order()
                for price in prices:
                    result.add("Item", price)
                return result


            class Hidden(unittest.TestCase):
                def test_percent(self):
                    o = order(5009)
                    self.assertEqual(o.total, 5009)
                    o.apply_coupon("SAVE10")
                    self.assertEqual(o.subtotal, 5009)
                    self.assertEqual(o.shipping, 499)
                    self.assertEqual(o.total, 5009 - 500 + 499)
                    o.add("More", 1000)
                    self.assertEqual(o.total, 6009 - 600)

                def test_minus(self):
                    self.assertTrue(issubclass(CouponError, ShopError))
                    with self.assertRaises(CouponError):
                        order(1999).apply_coupon("MINUS5")
                    o = order(2000)
                    o.apply_coupon("MINUS5")
                    self.assertEqual(o.total, 1500 + 499)
                    for code in ("SAVE10", "MINUS5"):
                        with self.assertRaises(CouponError):
                            o.apply_coupon(code)
                    self.assertEqual(o.total, 1999)

                def test_failed_coupon_does_not_count(self):
                    o = order(3000)
                    with self.assertRaises(CouponError):
                        o.apply_coupon("NOPE")
                    o.apply_coupon("SAVE10")
                    self.assertEqual(o.total, 2700 + 499)

                def test_receipt(self):
                    o = order(3000)
                    self.assertNotIn("iscount", receipt(o))
                    o.apply_coupon("SAVE10")
                    rows = receipt(o).split("\\n")
                    self.assertEqual(len(rows), 5)
                    self.assertTrue(rows[1].startswith("Subtotal") and rows[3].startswith("Shipping"))
                    self.assertIn("3.00", rows[2])
        '''),
    },
    "python3 -m unittest -q test_shop test_hidden",
)


hard.load(task)
