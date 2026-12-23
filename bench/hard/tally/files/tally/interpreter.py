from .errors import TallyError
from .parser import Parser


def run(source):
    """Runs a program and returns what it printed."""
    interpreter = Interpreter()
    interpreter.execute(Parser(source).program())
    return "".join(line + "\n" for line in interpreter.output)


def show(value):
    if value is None:
        return "nil"
    if value is True or value is False:
        return "true" if value else "false"
    return str(value)


def truthy(value):
    return value is not None and value is not False


class Interpreter:
    def __init__(self):
        self.variables = {}
        self.output = []

    def execute(self, statements):
        for statement in statements:
            getattr(self, "do_" + statement[0])(*statement[1:])

    def do_let(self, name, value):
        self.variables[name] = self.evaluate(value)

    def do_print(self, value):
        self.output.append(show(self.evaluate(value)))

    def do_if(self, condition, then, otherwise):
        self.execute(then if truthy(self.evaluate(condition)) else otherwise)

    def do_while(self, condition, body):
        while truthy(self.evaluate(condition)):
            self.execute(body)

    def do_expression(self, value):
        self.evaluate(value)

    def evaluate(self, node):
        return getattr(self, "get_" + node[0])(*node[1:])

    def get_literal(self, value):
        return value

    def get_name(self, name):
        if name not in self.variables:
            raise TallyError("undefined variable " + name)
        return self.variables[name]

    def get_assign(self, name, value):
        if name not in self.variables:
            raise TallyError("undefined variable " + name)
        self.variables[name] = self.evaluate(value)

    def get_unary(self, operator, value):
        value = self.evaluate(value)
        if operator == "!":
            return not truthy(value)
        if type(value) is not int:
            raise TallyError("- needs a number")
        return -value

    def get_binary(self, operator, left, right):
        left, right = self.evaluate(left), self.evaluate(right)
        if operator == "==":
            return type(left) is type(right) and left == right
        if operator == "!=":
            return type(left) is not type(right) or left != right
        if operator == "+" and type(left) is str and type(right) is str:
            return left + right
        if type(left) is not int or type(right) is not int:
            raise TallyError(operator + " needs numbers")
        if operator in "/%" and right == 0:
            raise TallyError("division by zero")
        return {
            "+": lambda: left + right, "-": lambda: left - right, "*": lambda: left * right, "/": lambda: left // right,
            "%": lambda: left % right, "<": lambda: left < right, "<=": lambda: left <= right, ">": lambda: left > right,
            ">=": lambda: left >= right,
        }[operator]()
