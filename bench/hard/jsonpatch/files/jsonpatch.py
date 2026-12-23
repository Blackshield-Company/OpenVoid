"""JSON Patch (RFC 6902)."""


class PatchError(ValueError):
    pass


def apply(document, patch):
    raise NotImplementedError


def diff(old, new):
    raise NotImplementedError
