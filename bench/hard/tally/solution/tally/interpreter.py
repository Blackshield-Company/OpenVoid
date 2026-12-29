import sys
import threading

from .errors import TallyError
from .parser import Parser


def run(source):
    result = []

    def work():
        try:
            interpreter = Interpreter()
            interpreter.execute(Parser(source).program(), interpreter.scope)
            result.append("".join(line + "\n" for line in interpreter.output))
        except TallyError as error:
            result.append(error)
        except RecursionError:
            result.append(TallyError("too much recursion", 1, 1))

    limit, size = sys.getrecursionlimit(), threading.stack_size(512 * 1024 * 1024)
    sys.setrecursionlimit(200000)
    try:
        thread = threading.Thread(target=work)
        thread.start()
        thread.join()
    finally:
        threading.stack_size(size)
        sys.setrecursionlimit(limit)
    if isinstance(result[0], TallyError):
        raise result[0]
    return result[0]


class Scope:
    def __init__(self, parent):
        self.parent, self.variables = parent, {}

    def find(self, token):
        scope = self
        while scope:
            if token.value in scope.variables:
                return scope.variables
            scope = scope.parent
        raise TallyError("undefined variable " + token.value, token.line, token.column)


class Function:
    def __init__(self, name, parameters=(), body=(), scope=None):
        self.name, self.parameters, self.body, self.scope = name, parameters, body, scope


class Break(Exception):
    pass


class Continue(Exception):
    pass


class Return(Exception):
    pass


def invoke(function, arguments):
    count = len(arguments)
    if count == 0:
        return function()
    if count == 1:
        return function(arguments[0])
    if count == 2:
        return function(arguments[0], arguments[1])
    if count == 3:
        return function(arguments[0], arguments[1], arguments[2])
    return function(arguments[0], arguments[1], arguments[2], arguments[3])


def show(value, inside=False):
    if value is None:
        return "nil"
    if value is True or value is False:
        return "true" if value else "false"
    if isinstance(value, Function):
        return "<fn %s>" % value.name if value.name else "<fn>"
    if isinstance(value, list):
        return "[%s]" % ", ".join(show(item, True) for item in value)
    return '"%s"' % value if inside and isinstance(value, str) else str(value)


def truthy(value):
    return value is not None and value is not False


def equal(a, b):
    if type(a) is not type(b):
        return False
    if isinstance(a, list):
        return len(a) == len(b) and all(map(equal, a, b))
    return a is b if isinstance(a, Function) else a == b


class Interpreter:
    def __init__(self):
        self.scope = Scope(None)
        self.scope.variables = {"len": Function("len"), "push": Function("push")}
        self.builtins = dict(self.scope.variables)
        self.output = []
        self.depth = 0

    def execute(self, statements, scope):
        outer, self.scope = self.scope, scope
        try:
            for statement in statements:
                invoke(getattr(self, "do_" + statement[0]), statement[1:])
        finally:
            self.scope = outer

    def do_let(self, name, value):
        self.scope.variables[name] = self.evaluate(value)

    def do_print(self, value):
        self.output.append(show(self.evaluate(value)))

    def do_if(self, condition, then, otherwise):
        self.execute(then if truthy(self.evaluate(condition)) else otherwise, Scope(self.scope))

    def do_while(self, condition, body):
        while truthy(self.evaluate(condition)):
            try:
                self.execute(body, Scope(self.scope))
            except Break:
                break
            except Continue:
                pass

    def do_break(self):
        raise Break

    def do_continue(self):
        raise Continue

    def do_return(self, value):
        raise Return(self.evaluate(value))

    def do_expression(self, value):
        self.evaluate(value)

    def evaluate(self, node):
        return invoke(getattr(self, "get_" + node[0]), node[1:])

    def get_literal(self, value):
        return value

    def get_list(self, values):
        return [self.evaluate(value) for value in values]

    def get_function(self, name, parameters, body):
        return Function(name, parameters, body, self.scope)

    def get_name(self, token):
        return self.scope.find(token)[token.value]

    def get_assign_name(self, token, value):
        self.scope.find(token)
        value = self.evaluate(value)
        self.scope.find(token)[token.value] = value

    def element(self, token, target, index):
        target, index = self.evaluate(target), self.evaluate(index)
        if type(target) is not list or type(index) is not int or not 0 <= index < len(target):
            raise TallyError("bad index", token.line, token.column)
        return target, index

    def get_index(self, token, target, index):
        target, index = self.element(token, target, index)
        return target[index]

    def get_assign_index(self, token, target, index, value):
        target, index = self.element(token, target, index)
        target[index] = self.evaluate(value)

    def get_call(self, token, function, arguments):
        function = self.evaluate(function)
        arguments = [self.evaluate(argument) for argument in arguments]
        if function is self.builtins["len"] and len(arguments) == 1 and type(arguments[0]) in (str, list):
            return len(arguments[0])
        if function is self.builtins["push"] and len(arguments) == 2 and type(arguments[0]) is list:
            arguments[0].append(arguments[1])
            return None
        if not isinstance(function, Function) or function.scope is None or len(arguments) != len(function.parameters):
            raise TallyError("bad call", token.line, token.column)
        if self.depth > 9000:
            raise TallyError("too much recursion", token.line, token.column)
        scope = Scope(function.scope)
        scope.variables.update(zip(function.parameters, arguments))
        self.depth += 1
        try:
            self.execute(function.body, scope)
        except Return as result:
            return result.args[0]
        finally:
            self.depth -= 1

    def get_logic(self, operator, left, right):
        left = self.evaluate(left)
        return left if truthy(left) == (operator == "or") else self.evaluate(right)

    def get_unary(self, token, value):
        value = self.evaluate(value)
        if token.kind == "!":
            return not truthy(value)
        if type(value) is not int:
            raise TallyError("- needs a number", token.line, token.column)
        return -value

    def get_binary(self, token, left, right):
        operator, left, right = token.kind, self.evaluate(left), self.evaluate(right)
        if operator in ("==", "!="):
            return equal(left, right) == (operator == "==")
        if operator == "+" and type(left) is str and type(right) is str:
            return left + right
        if type(left) is not int or type(right) is not int or (operator in "/%" and right == 0):
            raise TallyError("bad operands", token.line, token.column)
        return {
            "+": lambda: left + right, "-": lambda: left - right, "*": lambda: left * right, "/": lambda: left // right,
            "%": lambda: left % right, "<": lambda: left < right, "<=": lambda: left <= right, ">": lambda: left > right,
            ">=": lambda: left >= right,
        }[operator]()
