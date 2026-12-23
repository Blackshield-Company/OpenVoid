from .errors import TallyError
from .lexer import tokenize

LEVELS = [["or"], ["and"], ["==", "!="], ["<", "<=", ">", ">="], ["+", "-"], ["*", "/", "%"]]


class Parser:
    def __init__(self, source):
        self.tokens = tokenize(source)
        self.position = 0
        self.loops = 0
        self.functions = 0

    @property
    def token(self):
        return self.tokens[self.position]

    def fail(self, message, token):
        raise TallyError(message, token.line, token.column)

    def accept(self, kind):
        if self.token.kind == kind:
            token = self.token
            if kind != "end":
                self.position += 1
            return token
        return None

    def expect(self, kind):
        return self.accept(kind) or self.fail("expected %s, found %s" % (kind, self.token.kind), self.token)

    def program(self):
        statements = []
        while not self.accept("end"):
            statements.append(self.statement())
        return statements

    def block(self):
        self.expect("{")
        statements = []
        while not self.accept("}"):
            statements.append(self.statement())
        return statements

    def function(self, name):
        self.expect("(")
        parameters = []
        if not self.accept(")"):
            while True:
                parameters.append(self.expect("name").value)
                if self.accept(")"):
                    break
                self.expect(",")
        loops, self.loops = self.loops, 0
        self.functions += 1
        body = self.block()
        self.functions -= 1
        self.loops = loops
        return ("function", name, parameters, body)

    def statement(self):
        token = self.token
        if self.accept("let"):
            name = self.expect("name").value
            self.expect("=")
            value = self.expression()
            self.expect(";")
            return ("let", name, value)
        if token.kind == "fn" and self.tokens[self.position + 1].kind == "name":
            self.position += 2
            name = self.tokens[self.position - 1].value
            return ("let", name, self.function(name))
        if self.accept("print"):
            value = self.expression()
            self.expect(";")
            return ("print", value)
        if token.kind in ("break", "continue"):
            if not self.loops:
                self.fail(token.kind + " outside of a loop", token)
            self.position += 1
            self.expect(";")
            return (token.kind,)
        if token.kind == "return":
            if not self.functions:
                self.fail("return outside of a function", token)
            self.position += 1
            value = ("literal", None)
            if not self.accept(";"):
                value = self.expression()
                self.expect(";")
            return ("return", value)
        if self.accept("if"):
            condition = self.expression()
            then = self.block()
            otherwise = []
            if self.accept("else"):
                otherwise = [self.statement()] if self.token.kind == "if" else self.block()
            return ("if", condition, then, otherwise)
        if self.accept("while"):
            condition = self.expression()
            self.loops += 1
            body = self.block()
            self.loops -= 1
            return ("while", condition, body)
        value = self.expression()
        if self.token.kind == "=":
            if value[0] not in ("name", "index"):
                self.fail("cannot assign to this", self.token)
            self.position += 1
            value = ("assign_" + value[0], *value[1:], self.expression())
        self.expect(";")
        return ("expression", value)

    def expression(self, level=0):
        if level == len(LEVELS):
            return self.unary()
        left = self.expression(level + 1)
        while self.token.kind in LEVELS[level]:
            token = self.token
            self.position += 1
            right = self.expression(level + 1)
            left = ("logic", token.kind, left, right) if level < 2 else ("binary", token, left, right)
        return left

    def unary(self):
        token = self.accept("-") or self.accept("!")
        if token:
            return ("unary", token, self.unary())
        value = self.primary()
        while True:
            token = self.token
            if self.accept("("):
                value = ("call", token, value, self.items(")"))
            elif self.accept("["):
                value = ("index", token, value, self.expression())
                self.expect("]")
            else:
                return value

    def items(self, end):
        values = []
        if not self.accept(end):
            while True:
                values.append(self.expression())
                if self.accept(end):
                    break
                self.expect(",")
        return values

    def primary(self):
        token = self.token
        if token.kind in ("number", "string"):
            self.position += 1
            return ("literal", token.value)
        if token.kind in ("true", "false", "nil"):
            self.position += 1
            return ("literal", {"true": True, "false": False, "nil": None}[token.kind])
        if self.accept("name"):
            return ("name", token)
        if self.accept("fn"):
            return self.function(None)
        if self.accept("["):
            return ("list", self.items("]"))
        if self.accept("("):
            value = self.expression()
            self.expect(")")
            return value
        self.fail("unexpected %s" % token.kind, token)
