#!/usr/bin/env python3
"""Evaluate GitHub Actions expressions, for the tests that run workflow parts.

  gha_expression.py if '<condition>' < context.json     prints true or false
  gha_expression.py starts '<job as JSON>' < context.json     prints true or false
  gha_expression.py legs '<job as JSON>' < context.json     prints the matrix of each leg
                                                            that starts, one per line
  gha_expression.py render < {"text": ..., "context": ...}

The context holds the objects an expression reads (needs, steps, inputs, github,
env) and "status" (success, failure or cancelled) for the status functions. For a
job, the status comes from the results of its `needs`, and "cancelled": true is a run
that was cancelled.
As on GitHub, a name that does not exist gives an empty value.
"""
import glob
import json
import re
import sys

TOKEN = re.compile(r"\s*(?:(&&|\|\||==|!=|>(?!=)|!|\(|\)|,)|'((?:[^']|'')*)'|(\d+)|([A-Za-z_][\w-]*(?:\.[A-Za-z_][\w-]*)*)|\.([A-Za-z_][\w-]*))")
STATUS = ("always", "success", "failure", "cancelled")


def tokens(text):
    position, found, text = 0, [], text.strip()
    while position < len(text):
        match = TOKEN.match(text, position)
        if not match:
            raise SystemExit(f"unsupported expression near: {text[position:position + 40]}")
        operator, string, number, name, field = match.groups()
        if operator:
            found.append(("op", operator))
        elif string is not None:
            found.append(("value", string.replace("''", "'")))
        elif number:
            found.append(("value", int(number)))
        elif field:
            found.append(("field", field))
        else:
            found.append(("name", name))
        position = match.end()
    return found


def number(value):
    if value is None or value == "":
        return 0
    try:
        return float(value)
    except (TypeError, ValueError):
        return float("nan")


def equal(left, right):
    if isinstance(left, str) and isinstance(right, str):
        return left.lower() == right.lower()
    if isinstance(left, (dict, list)) or isinstance(right, (dict, list)):
        return left is right
    return number(left) == number(right)


def greater(left, right):
    if any(isinstance(value, (dict, list)) for value in (left, right)) or isinstance(left, str) and isinstance(right, str):
        raise SystemExit("unsupported comparison: > is for numbers here")
    return number(left) > number(right)


def true(value):
    """An empty object or array is true for GitHub, not for Python."""
    return isinstance(value, (dict, list)) or bool(value)


def either(left, right):
    def value():
        first = left()
        return first if true(first) else right()
    return value


def both(left, right):
    def value():
        first = left()
        return right() if true(first) else first
    return value


def field(value, key):
    return value.get(key) if isinstance(value, dict) else None


class Expression:
    """Each parsing method returns a function that gives the value, so that the
    right side of && and || is evaluated only when GitHub would evaluate it."""

    def __init__(self, text, context):
        self.tokens, self.context, self.at = tokens(text), context, 0

    def take(self, operator):
        if self.at < len(self.tokens) and self.tokens[self.at] == ("op", operator):
            self.at += 1
            return True
        return False

    def result(self):
        value = self.any()
        if self.at != len(self.tokens):
            raise SystemExit(f"unsupported expression after token {self.at}")
        return value()

    def any(self):
        value = self.all()
        while self.take("||"):
            value = either(value, self.all())
        return value

    def all(self):
        value = self.comparison()
        while self.take("&&"):
            value = both(value, self.comparison())
        return value

    def comparison(self):
        value = self.unary()
        while True:
            if self.take("=="):
                value = (lambda left, right: lambda: equal(left(), right()))(value, self.unary())
            elif self.take("!="):
                value = (lambda left, right: lambda: not equal(left(), right()))(value, self.unary())
            elif self.take(">"):
                value = (lambda left, right: lambda: greater(left(), right()))(value, self.unary())
            else:
                return value

    def unary(self):
        if self.take("!"):
            value = self.unary()
            return lambda: not true(value())
        if self.take("("):
            value = self.any()
            if not self.take(")"):
                raise SystemExit("missing )")
            return value
        kind, value = self.tokens[self.at]
        self.at += 1
        if kind == "value":
            return lambda: value
        if self.take("("):
            arguments = []
            while not self.take(")"):
                arguments.append(self.any())
                self.take(",")
            result = lambda: self.call(value.lower(), [argument() for argument in arguments])
            while self.at < len(self.tokens) and self.tokens[self.at][0] == "field":
                result = (lambda of, key: lambda: field(of(), key))(result, self.tokens[self.at][1])
                self.at += 1
            return result
        if value in ("true", "false", "null"):
            return lambda: {"true": True, "false": False, "null": None}[value]
        return lambda: self.read(value)

    def read(self, name):
        found = self.context
        for key in name.split("."):
            found = field(found, key)
        return found

    def call(self, name, arguments):
        if name == "always":
            return True
        if name in STATUS:
            return self.context.get("status", "success") == name
        if name == "contains":
            searched, item = arguments
            if isinstance(searched, list):
                return any(equal(element, item) for element in searched)
            return str(item or "").lower() in str(searched or "").lower()
        if name == "fromjson":
            return json.loads(arguments[0])
        if name == "tojson":
            return json.dumps(arguments[0])
        if name == "hashfiles":
            return "a hash" if any(glob.glob(pattern) for pattern in arguments) else ""
        if name == "format":
            return re.sub(r"\{(\d+)\}", lambda place: shown(arguments[int(place[1]) + 1]), arguments[0])
        raise SystemExit(f"unsupported function: {name}")


def condition(text, context):
    text = re.sub(r"^\s*\$\{\{(.*)\}\}\s*$", r"\1", text, flags=re.S) or "success()"
    if not re.search(r"\b(%s)\s*\(" % "|".join(STATUS), text):
        text = f"success() && ({text})"
    return true(Expression(text, context).result())


def before_job(job, context):
    """What the condition of a job reads: the jobs of its `needs` only, and a status.
    After a skipped job, neither success() nor failure() holds."""
    declared = job.get("needs", [])
    declared = [declared] if isinstance(declared, str) else declared
    needs = {name: given for name, given in context["needs"].items() if name in declared}
    results = [given["result"] for given in needs.values()]
    status = "cancelled" if context.get("cancelled") else "failure" if "failure" in results \
        else "success" if all(result == "success" for result in results) else "skipped"
    return {**context, "needs": needs, "status": status}


def legs(job, context):
    """The `matrix` object of each leg: none when the condition of the job does not hold."""
    context = before_job(job, context)
    if not condition(str(job.get("if", "")), context):
        return []
    declared = dict(job["strategy"]["matrix"])
    if "exclude" in declared:
        raise SystemExit("unsupported matrix: exclude")
    include, found = declared.pop("include", []), [{}]
    for name, values in declared.items():
        if isinstance(values, str):
            values = Expression(re.fullmatch(r"\s*\$\{\{(.*)\}\}\s*", values, flags=re.S)[1], context).result()
        found = [{**leg, name: value} for leg in found for value in values]
    alone = []
    for entry in include:
        fitting = [leg for leg in found if all(leg[name] == entry[name] for name in declared if name in entry)]
        for leg in fitting:
            leg.update(entry)
        if not fitting:
            alone.append(entry)
    return found + alone


def shown(value):
    if value is None:
        return ""
    if isinstance(value, bool):
        return str(value).lower()
    return value if isinstance(value, str) else json.dumps(value)


def render(text, context):
    return re.sub(r"\$\{\{(.*?)\}\}", lambda part: shown(Expression(part[1], context).result()), text, flags=re.S)


if __name__ == "__main__":
    if sys.argv[1] == "if":
        print(str(condition(sys.argv[2], json.load(sys.stdin))).lower())
    elif sys.argv[1] == "starts":
        declared = json.loads(sys.argv[2])
        print(str(condition(str(declared.get("if", "")), before_job(declared, json.load(sys.stdin)))).lower())
    elif sys.argv[1] == "legs":
        for leg in legs(json.loads(sys.argv[2]), json.load(sys.stdin)):
            print(json.dumps(leg))
    else:
        request = json.load(sys.stdin)
        print(render(request["text"], request["context"]))
