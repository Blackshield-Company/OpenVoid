"""Builds nested tuples: the kind of node first, then its parts."""
from .errors import TallyError
from .lexer import tokenize

LEVELS = [["==", "!="], ["<", "<=", ">", ">="], ["+", "-"], ["*", "/", "%"]]


class Parser:
    def __init__(self, source):
        self.tokens = tokenize(source)
        self.position = 0

    @property
    def token(self):
        return self.tokens[self.position]

    def accept(self, kind):
        if self.token.kind == kind:
            self.position += 1
            return self.tokens[self.position - 1]
        return None

    def expect(self, kind):
        token = self.accept(kind)
        if token is None:
            raise TallyError("expected %s, found %s" % (kind, self.token.kind))
        return token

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

    def statement(self):
        if self.accept("let"):
            name = self.expect("name").value
            self.expect("=")
            value = self.expression()
            self.expect(";")
            return ("let", name, value)
        if self.accept("print"):
            value = self.expression()
            self.expect(";")
            return ("print", value)
        if self.accept("if"):
            condition = self.expression()
            then = self.block()
            otherwise = []
            if self.accept("else"):
                otherwise = [self.statement()] if self.token.kind == "if" else self.block()
            return ("if", condition, then, otherwise)
        if self.accept("while"):
            condition = self.expression()
            return ("while", condition, self.block())
        value = self.expression()
        if self.accept("="):
            if value[0] != "name":
                raise TallyError("cannot assign to this")
            value = ("assign", value[1], self.expression())
        self.expect(";")
        return ("expression", value)

    def expression(self, level=0):
        if level == len(LEVELS):
            return self.unary()
        left = self.expression(level + 1)
        while self.token.kind in LEVELS[level]:
            operator = self.token.kind
            self.position += 1
            left = ("binary", operator, left, self.expression(level + 1))
        return left

    def unary(self):
        for operator in ("-", "!"):
            if self.accept(operator):
                return ("unary", operator, self.unary())
        return self.primary()

    def primary(self):
        token = self.token
        self.position += 1
        if token.kind in ("number", "string"):
            return ("literal", token.value)
        if token.kind in ("true", "false", "nil"):
            return ("literal", {"true": True, "false": False, "nil": None}[token.kind])
        if token.kind == "name":
            return ("name", token.value)
        if token.kind == "(":
            value = self.expression()
            self.expect(")")
            return value
        raise TallyError("unexpected %s" % token.kind)
