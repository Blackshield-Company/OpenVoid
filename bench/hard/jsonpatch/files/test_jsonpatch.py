import unittest

import jsonpatch


class JsonPatchTest(unittest.TestCase):
    def test_add_and_remove(self):
        self.assertEqual(jsonpatch.apply({"a": 1}, [{"op": "add", "path": "/b", "value": [2]}]), {"a": 1, "b": [2]})
        self.assertEqual(jsonpatch.apply({"a": 1}, [{"op": "remove", "path": "/a"}]), {})

    def test_diff(self):
        old, new = {"a": 1, "b": 2}, {"a": 1, "b": 3}
        self.assertEqual(jsonpatch.apply(old, jsonpatch.diff(old, new)), new)


if __name__ == "__main__":
    unittest.main()
