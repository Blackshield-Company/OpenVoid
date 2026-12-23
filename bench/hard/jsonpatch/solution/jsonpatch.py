import copy


class PatchError(ValueError):
    pass


def equal(a, b):
    if isinstance(a, bool) or isinstance(b, bool):
        return a is b
    if isinstance(a, dict) and isinstance(b, dict):
        return a.keys() == b.keys() and all(equal(a[k], b[k]) for k in a)
    if isinstance(a, list) and isinstance(b, list):
        return len(a) == len(b) and all(map(equal, a, b))
    if isinstance(a, (dict, list)) or isinstance(b, (dict, list)):
        return False
    return a == b


def parse(pointer):
    if not isinstance(pointer, str) or (pointer and pointer[0] != "/"):
        raise PatchError("bad pointer")
    tokens = []
    for token in pointer.split("/")[1:]:
        rest = token.replace("~0", "").replace("~1", "")
        if "~" in rest:
            raise PatchError("bad escape")
        tokens.append(token.replace("~1", "/").replace("~0", "~"))
    return tokens


def index(token, limit):
    if not (token.isascii() and token.isdigit()) or (len(token) > 1 and token[0] == "0"):
        raise PatchError("bad index")
    if int(token) > limit:
        raise PatchError("index out of range")
    return int(token)


def get(document, tokens):
    for token in tokens:
        if isinstance(document, list):
            document = document[index(token, len(document) - 1)]
        elif isinstance(document, dict) and token in document:
            document = document[token]
        else:
            raise PatchError("no such location")
    return document


def add(document, tokens, value):
    if not tokens:
        return value
    parent, last = get(document, tokens[:-1]), tokens[-1]
    if isinstance(parent, list):
        parent.insert(len(parent) if last == "-" else index(last, len(parent)), value)
    elif isinstance(parent, dict):
        parent[last] = value
    else:
        raise PatchError("not a container")
    return document


def remove(document, tokens):
    if not tokens:
        return None
    get(document, tokens)
    parent, last = get(document, tokens[:-1]), tokens[-1]
    del parent[int(last) if isinstance(parent, list) else last]
    return document


def apply(document, patch):
    document = copy.deepcopy(document)
    if not isinstance(patch, list):
        raise PatchError("not a list")
    for step in patch:
        if not isinstance(step, dict):
            raise PatchError("not an object")
        op = step.get("op")
        if op not in ("add", "remove", "replace", "move", "copy", "test") or not isinstance(op, str):
            raise PatchError("bad op")
        path = parse(step.get("path"))
        if op in ("add", "replace", "test") and "value" not in step:
            raise PatchError("no value")
        value = copy.deepcopy(step.get("value"))
        if op == "add":
            document = add(document, path, value)
        elif op == "remove":
            document = remove(document, path)
        elif op == "replace":
            get(document, path)
            document = add(remove(document, path), path, value)
        elif op == "test":
            if not equal(get(document, path), value):
                raise PatchError("test failed")
        else:
            source = parse(step.get("from"))
            value = copy.deepcopy(get(document, source))
            if op == "move":
                if path[:len(source)] == source and len(path) > len(source):
                    raise PatchError("into itself")
                if path == source:
                    continue
                document = remove(document, source)
            document = add(document, path, value)
    return document


def diff(old, new):
    steps = []
    walk(old, new, "", steps)
    return copy.deepcopy(steps)


def walk(old, new, path, steps):
    if equal(old, new):
        return
    if isinstance(old, dict) and isinstance(new, dict):
        for key in old:
            place = path + "/" + key.replace("~", "~0").replace("/", "~1")
            if key not in new:
                steps.append({"op": "remove", "path": place})
            else:
                walk(old[key], new[key], place, steps)
        for key in new:
            if key not in old:
                steps.append({"op": "add", "path": path + "/" + key.replace("~", "~0").replace("/", "~1"), "value": new[key]})
    elif isinstance(old, list) and isinstance(new, list):
        start = 0
        while start < min(len(old), len(new)) and equal(old[start], new[start]):
            start += 1
        end = 0
        while end < min(len(old), len(new)) - start and equal(old[-1 - end], new[-1 - end]):
            end += 1
        middle_old, middle_new = len(old) - start - end, len(new) - start - end
        for i in range(min(middle_old, middle_new)):
            walk(old[start + i], new[start + i], "%s/%d" % (path, start + i), steps)
        for i in range(middle_old, middle_new):
            steps.append({"op": "add", "path": "%s/%d" % (path, start + i), "value": new[start + i]})
        for i in reversed(range(middle_new, middle_old)):
            steps.append({"op": "remove", "path": "%s/%d" % (path, start + i)})
    else:
        steps.append({"op": "replace", "path": path, "value": new})
