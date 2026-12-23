from .errors import TallyError

KEYWORDS = {"let", "print", "if", "else", "while", "true", "false", "nil"}
SYMBOLS = ["==", "!=", "<=", ">=", "+", "-", "*", "/", "%", "<", ">", "=", "!", "(", ")", "{", "}", ";"]


class Token:
    def __init__(self, kind, value):
        self.kind = kind  # "number", "string", "name", "end", or the keyword or symbol itself
        self.value = value


def tokenize(source):
    tokens = []
    i = 0
    while i < len(source):
        c = source[i]
        if c.isspace():
            i += 1
        elif c == "#":
            while i < len(source) and source[i] != "\n":
                i += 1
        elif c.isdigit():
            start = i
            while i < len(source) and source[i].isdigit():
                i += 1
            tokens.append(Token("number", int(source[start:i])))
        elif c.isalpha() or c == "_":
            start = i
            while i < len(source) and (source[i].isalnum() or source[i] == "_"):
                i += 1
            word = source[start:i]
            tokens.append(Token(word if word in KEYWORDS else "name", word))
        elif c == '"':
            end = source.find('"', i + 1)
            if end < 0:
                raise TallyError("unterminated string")
            tokens.append(Token("string", source[i + 1:end]))
            i = end + 1
        else:
            for symbol in SYMBOLS:
                if source.startswith(symbol, i):
                    tokens.append(Token(symbol, symbol))
                    i += len(symbol)
                    break
            else:
                raise TallyError("unexpected character %r" % c)
    tokens.append(Token("end", None))
    return tokens
