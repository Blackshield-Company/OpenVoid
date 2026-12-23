from .errors import TallyError

KEYWORDS = {"let", "print", "if", "else", "while", "true", "false", "nil", "fn", "return", "and", "or", "break", "continue"}
SYMBOLS = ["==", "!=", "<=", ">=", "+", "-", "*", "/", "%", "<", ">", "=", "!", "(", ")", "{", "}", ";", "[", "]", ","]


class Token:
    def __init__(self, kind, value, line=0, column=0):
        self.line, self.column = line, column
        self.kind = kind  # "number", "string", "name", "end", or the keyword or symbol itself
        self.value = value


def tokenize(source):
    tokens = []

    def place(at):
        return source.count("\n", 0, at) + 1, at - source.rfind("\n", 0, at)

    i = 0
    while i < len(source):
        c = source[i]
        if c.isspace():
            i += 1
        elif c == "#":
            while i < len(source) and source[i] != "\n":
                i += 1
        elif c in "0123456789":
            start = i
            while i < len(source) and source[i] in "0123456789":
                i += 1
            tokens.append(Token("number", int(source[start:i]), *place(start)))
        elif c.isalpha() or c == "_":
            start = i
            while i < len(source) and (source[i].isalnum() or source[i] == "_"):
                i += 1
            word = source[start:i]
            tokens.append(Token(word if word in KEYWORDS else "name", word, *place(start)))
        elif c == '"':
            end = source.find('"', i + 1)
            if end < 0:
                raise TallyError("unterminated string", *place(i))
            tokens.append(Token("string", source[i + 1:end], *place(i)))
            i = end + 1
        else:
            for symbol in SYMBOLS:
                if source.startswith(symbol, i):
                    tokens.append(Token(symbol, symbol, *place(i)))
                    i += len(symbol)
                    break
            else:
                raise TallyError("unexpected character %r" % c, *place(i))
    tokens.append(Token("end", None, *place(len(source))))
    return tokens
