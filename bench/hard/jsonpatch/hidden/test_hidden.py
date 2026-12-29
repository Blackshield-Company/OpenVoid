import copy
import json
import random
import unittest

from jsonpatch import PatchError, apply, diff


def same(a, b):
    return json.dumps(a, sort_keys=True) == json.dumps(b, sort_keys=True)


class Hidden(unittest.TestCase):
    def check(self, document, patch, expected):
        before = copy.deepcopy((document, patch))
        result = apply(document, patch)
        self.assertTrue(same(result, expected), (document, patch, result))
        self.assertTrue(same((document, patch), before), "modified its arguments")

    def fails(self, document, *steps):
        with self.assertRaises(PatchError, msg=repr((document, steps))):
            apply(document, list(steps))

    def test_operations(self):
        self.check({"a": [1, 2]}, [{"op": "add", "path": "/a/1", "value": 9}], {"a": [1, 9, 2]})
        self.check({"a": [1, 2]}, [{"op": "add", "path": "/a/2", "value": 9}], {"a": [1, 2, 9]})
        self.check({"a": [1]}, [{"op": "add", "path": "/a/-", "value": [2]}], {"a": [1, [2]]})
        self.check({"a": 1}, [{"op": "add", "path": "/a", "value": 2}], {"a": 2})
        self.check({"a": 1}, [{"op": "add", "path": "", "value": [1]}], [1])
        self.check({"a": 1}, [{"op": "replace", "path": "", "value": None}], None)
        self.check([1, 2, 3], [{"op": "replace", "path": "/1", "value": 7}], [1, 7, 3])
        self.check({"a": {"b": 1}, "c": {}}, [{"op": "move", "from": "/a/b", "path": "/c/d"}], {"a": {}, "c": {"d": 1}})
        self.check([1, 2, 3, 4], [{"op": "move", "from": "/1", "path": "/3"}], [1, 3, 4, 2])
        self.check({"a": [1]}, [{"op": "copy", "from": "/a", "path": "/b"}, {"op": "add", "path": "/b/-", "value": 2}], {"a": [1], "b": [1, 2]})
        self.check({"a": 1}, [{"op": "move", "from": "/a", "path": "/a"}], {"a": 1})
        self.check({"": 1}, [{"op": "replace", "path": "/", "value": 2}], {"": 2})
        self.check({"a": 1}, [{"op": "add", "path": "/b", "value": 1, "extra": True}], {"a": 1, "b": 1})
        self.check({"a": None}, [{"op": "test", "path": "/a", "value": None}, {"op": "remove", "path": "/a"}], {})
        self.check({"-": 1, "0": 2}, [{"op": "remove", "path": "/-"}, {"op": "remove", "path": "/0"}], {})

    def test_whole_document_operations(self):
        self.check({"a": 1}, [{"op": "remove", "path": ""}], None)
        self.check({"a": {"b": [1]}}, [{"op": "move", "from": "/a", "path": ""}], {"b": [1]})
        self.check({"a": 1}, [{"op": "copy", "from": "", "path": "/snapshot"}], {"a": 1, "snapshot": {"a": 1}})
        self.fails({"a": 1}, {"op": "move", "from": "", "path": "/b"})

    def test_array_update_boundaries(self):
        self.check([1, 2], [{"op": "replace", "path": "/1", "value": 3}], [1, 3])
        self.check([1, 2, 3, 4], [{"op": "move", "from": "/3", "path": "/1"}], [1, 4, 2, 3])
        self.check([1, 2], [{"op": "move", "from": "/1", "path": "/1"}], [1, 2])

    def test_escapes(self):
        self.check({"a/b": 1, "m~n": 2, "~1": 3}, [
            {"op": "replace", "path": "/a~1b", "value": 10}, {"op": "replace", "path": "/m~0n", "value": 20}, {"op": "replace", "path": "/~01", "value": 30},
        ], {"a/b": 10, "m~n": 20, "~1": 30})
        self.fails({"a~2": 1}, {"op": "remove", "path": "/a~2"})
        self.fails({"a~": 1}, {"op": "remove", "path": "/a~"})

    def test_errors(self):
        self.fails({"a": 1}, {"op": "remove", "path": "/b"})
        self.fails({"a": 1}, {"op": "replace", "path": "/b", "value": 1})
        self.fails({"a": 1}, {"op": "add", "path": "/b/c", "value": 1})
        self.fails({"a": 1}, {"op": "add", "path": "/a/c", "value": 1})
        self.fails({"a": 1}, {"op": "add", "path": "b", "value": 1})
        self.fails({"a": 1}, {"op": "add", "path": "/b"})
        self.fails({"a": 1}, {"op": "add", "value": 1})
        self.fails({"a": 1}, {"op": "frobnicate", "path": "/a"})
        self.fails({"a": 1}, {"op": ["add"], "path": "/b", "value": 1})
        self.fails({"a": 1}, {"path": "/a"})
        self.fails({"a": 1}, {"op": "move", "path": "/b"})
        self.fails({"a": 1}, {"op": "copy", "from": "/x", "path": "/b"})
        self.fails({"a": {"b": 1}}, {"op": "move", "from": "/a", "path": "/a/b"})
        self.fails("text", {"op": "remove", "path": "/0"})
        for token in ("3", "-1", "01", "1.0", "+1", " 1", "a", "1e0", "", "\u0661"):
            self.fails([1, 2], {"op": "add", "path": "/" + token, "value": 1})
        for token in ("2", "-"):
            for op in ("remove", "replace", "test"):
                self.fails([1, 2], {"op": op, "path": "/" + token, "value": 1})
        with self.assertRaises(PatchError):
            apply({}, {"op": "add", "path": "/a", "value": 1})
        with self.assertRaises(PatchError):
            apply({}, ["add"])

    def test_test_uses_json_equality(self):
        self.check({"a": 1}, [{"op": "test", "path": "/a", "value": 1.0}], {"a": 1})
        self.check({"a": {"x": 1, "y": [2]}}, [{"op": "test", "path": "/a", "value": {"y": [2], "x": 1}}], {"a": {"x": 1, "y": [2]}})
        self.fails({"a": 1}, {"op": "test", "path": "/a", "value": True})
        self.fails({"a": [0]}, {"op": "test", "path": "/a", "value": [False]})
        self.fails({"a": {"b": True}}, {"op": "test", "path": "/a", "value": {"b": 1}})
        self.fails({"a": "1"}, {"op": "test", "path": "/a", "value": 1})
        self.fails({"a": None}, {"op": "test", "path": "/a", "value": False})

    def test_nothing_is_shared(self):
        document, patch = {"a": [1]}, [{"op": "add", "path": "/b", "value": [2]}]
        result = apply(document, patch)
        result["a"].append(0)
        result["b"].append(0)
        self.assertEqual((document, patch[0]["value"]), ({"a": [1]}, [2]))
        with self.assertRaises(PatchError):
            apply(document, [{"op": "add", "path": "/a/-", "value": 5}, {"op": "remove", "path": "/none"}])
        self.assertEqual(document, {"a": [1]})

    def test_diff(self):
        self.assertEqual(diff({"a": [1, {"b": 2}]}, {"a": [1, {"b": 2}]}), [])
        self.assertEqual(diff({"a": 1}, {"a": 1.0}), [])
        for old, new in [({"a": True}, {"a": 1}), ([0], [False]), ({"a": 1}, []), ([], {}), (1, None), ({"a/b": 1, "~": 2}, {"a/b": 2, "~": 3})]:
            self.assertTrue(same(apply(old, diff(old, new)), new), (old, new, diff(old, new)))
        big = {"keep": list(range(50)), "x": {"y": 1, "z": 2}}
        changed = copy.deepcopy(big)
        changed["x"]["y"] = 5
        steps = diff(big, changed)
        self.assertEqual([step["path"] for step in steps], ["/x/y"])
        for place in (0, 3, 9, 10):
            old = list(range(10))
            new = old[:place] + ["new"] + old[place:]
            self.assertEqual(len(diff(old, new)), 1)
            self.assertEqual(len(diff(new, old)), 1)

    def test_diff_owns_its_values(self):
        new = {"a": [1]}
        patch = diff({}, new)
        new["a"].append(2)
        self.assertEqual(apply({}, patch), {"a": [1]})
        patch[0]["value"].append(3)
        self.assertEqual(new, {"a": [1, 2]})

    def test_diff_of_random_documents(self):
        rng = random.Random(7)

        def value(depth):
            kind = rng.randrange(7 if depth else 5)
            if kind < 5:
                return [None, True, 1, "s", rng.randrange(3)][kind]
            if kind == 5:
                return [value(depth - 1) for _ in range(rng.randrange(5))]
            return {rng.choice(["a", "b/c", "~d", "", "0"]): value(depth - 1) for _ in range(rng.randrange(5))}

        for _ in range(3000):
            old, new = value(3), value(3)
            self.assertTrue(same(apply(old, diff(old, new)), new), (old, new))
