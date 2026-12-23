Implement JSON Patch (RFC 6902) with JSON Pointer (RFC 6901) in jsonpatch.py. Use only the Python standard library.

- `apply(document, patch)` returns the patched document. `document` and `patch` are what json.loads returns. Neither may be modified, also not later through the result.
- `diff(old, new)` returns a patch for which `apply(old, diff(old, new)) == new` in the sense of JSON equality. Equal documents give `[]`. When one member of an object changes, the patch must only touch that member. When one element is inserted at or removed from any place in an array of different scalars, the patch must consist of one operation.
- Every error raises `PatchError`, a subclass of ValueError: anything the two RFCs do not allow, and a `test` that fails.

Follow the RFCs exactly, including their rules for array indices, escapes, the whole document as target, and equality in `test`. Remember that JSON's true is not the number 1, although Python disagrees.

The existing tests in test_jsonpatch.py must pass. Add more of your own.
