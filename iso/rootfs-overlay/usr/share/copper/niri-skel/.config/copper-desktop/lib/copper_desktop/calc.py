"""A safe expression calculator and unit converter for Copper Desktop.

The calculator deliberately does not use ``eval``, ``exec`` or ``ast``.  It
tokenises the input with a small explicit scanner and evaluates it with a
recursive-descent parser over a closed set of numeric operators and pure
mathematical functions.  No attribute access, indexing, lambdas, names other
than ``ans`` and a handful of numeric constants, or statements can reach the
evaluator, so pasting a hostile string from a chat window is not a way to run
code.

Features that make it useful as a day-to-day desktop calculator:

* decimal, hex (``0xff``), binary (``0b1010``), octal (``0o17``) and
  underscore-grouped literals;
* ``+ - * / // % ^`` (and ``**``), unary signs, postfix factorial;
* a library of maths functions (trigonometry, logarithms, rounding, roots,
  combinatorics and aggregates);
* degree/radian angle modes for the trigonometric functions;
* an ``ans`` variable and a bounded history file owned by the user;
* a small unit converter with temperature, data-size, length, mass, time
  and speed tables.

Everything here is standard library only.
"""

from __future__ import annotations

import json
import math
import re
from dataclasses import dataclass
from pathlib import Path
from typing import Any, Callable, Iterable

from .core import (
    CopperError,
    atomic_write_text,
    ensure_dir,
    read_json,
    sanitize_multiline,
    xdg_state_home,
)

MAX_EXPRESSION_CHARS = 512
MAX_TOKENS = 256
MAX_HISTORY = 100
MAX_FACTORIAL = 170
MAX_COMBINATORIC_N = 10_000
MAX_POWER_EXPONENT = 1_000_000

HISTORY_FILE = "calc-history.json"


class CalcError(CopperError):
    """An expression could not be parsed or evaluated."""


@dataclass(frozen=True)
class Token:
    kind: str
    value: str
    position: int

    def __repr__(self) -> str:  # pragma: no cover - debugging aid
        return f"Token({self.kind!r}, {self.value!r}, {self.position})"


@dataclass(frozen=True)
class Evaluation:
    expression: str
    value: float
    formatted: str
    angle_mode: str = "rad"

    def as_dict(self) -> dict[str, Any]:
        return {
            "expression": self.expression,
            "value": self.value,
            "formatted": self.formatted,
            "angle_mode": self.angle_mode,
        }


_CONSTANTS: dict[str, float] = {
    "pi": math.pi,
    "tau": math.tau,
    "e": math.e,
    "phi": (1.0 + math.sqrt(5.0)) / 2.0,
    "sqrt2": math.sqrt(2.0),
    "ln2": math.log(2.0),
    "ln10": math.log(10.0),
}

_OPERATORS = "+-*/%^!"
_PAREN = "()"
_IDENT_START = re.compile(r"[A-Za-z_]")
_IDENT_BODY = re.compile(r"[A-Za-z0-9_]")


def _is_ident_start(ch: str) -> bool:
    return bool(_IDENT_START.match(ch))


def _is_ident_body(ch: str) -> bool:
    return bool(_IDENT_BODY.match(ch))


def tokenize(expression: str) -> list[Token]:
    """Split an expression into tokens, rejecting anything unexpected."""

    if not isinstance(expression, str):
        raise CalcError("expression must be text", code="invalid-expression")
    text = expression.strip()
    if not text:
        raise CalcError("expression is empty", code="empty-expression")
    if len(text) > MAX_EXPRESSION_CHARS:
        raise CalcError(
            f"expression is too long ({len(text)} chars; limit {MAX_EXPRESSION_CHARS})",
            code="expression-too-long",
        )
    if any(ord(ch) < 32 or ord(ch) == 127 for ch in text):
        raise CalcError("expression contains control characters", code="invalid-character")

    tokens: list[Token] = []
    index = 0
    length = len(text)
    while index < length:
        ch = text[index]
        if ch.isspace():
            index += 1
            continue
        if len(tokens) >= MAX_TOKENS:
            raise CalcError(f"expression has more than {MAX_TOKENS} tokens", code="too-many-tokens")
        if ch.isdigit() or (ch == "." and index + 1 < length and text[index + 1].isdigit()):
            token, index = _scan_number(text, index)
            tokens.append(token)
            continue
        if _is_ident_start(ch):
            start = index
            index += 1
            while index < length and _is_ident_body(text[index]):
                index += 1
            tokens.append(Token("ident", text[start:index].lower(), start))
            continue
        if ch in _OPERATORS:
            if ch == "*" and index + 1 < length and text[index + 1] == "*":
                tokens.append(Token("op", "^", index))
                index += 2
                continue
            if ch == "/" and index + 1 < length and text[index + 1] == "/":
                tokens.append(Token("op", "//", index))
                index += 2
                continue
            tokens.append(Token("op", ch, index))
            index += 1
            continue
        if ch == "(" or ch == ")":
            tokens.append(Token("paren", ch, index))
            index += 1
            continue
        if ch == ",":
            tokens.append(Token("comma", ch, index))
            index += 1
            continue
        raise CalcError(
            f"unexpected character {ch!r} at position {index + 1}",
            code="invalid-character",
        )
    if not tokens:
        raise CalcError("expression is empty", code="empty-expression")
    return _insert_implicit_multiplication(tokens)


def _scan_number(text: str, start: int) -> tuple[Token, int]:
    """Scan one decimal or base-prefixed numeric literal."""

    length = len(text)
    index = start
    if text[index] == "0" and index + 2 < length and text[index + 1] in "xXbBoO":
        prefix = text[index + 1].lower()
        digits = {"x": "0123456789abcdefABCDEF", "b": "01", "o": "01234567"}[prefix]
        index += 2
        digit_start = index
        while index < length and (text[index] in digits or text[index] == "_"):
            index += 1
        raw = text[digit_start:index].replace("_", "")
        if not raw:
            raise CalcError(
                f"malformed base-{ {'x': 16, 'b': 2, 'o': 8}[prefix] } literal at position {start + 1}",
                code="invalid-number",
            )
        if index < length and (text[index].isalnum() or text[index] == "_"):
            raise CalcError(
                f"invalid digit in numeric literal at position {index + 1}",
                code="invalid-number",
            )
        base = {"x": 16, "b": 2, "o": 8}[prefix]
        try:
            value = int(raw, base)
        except ValueError as exc:
            raise CalcError(
                f"malformed numeric literal at position {start + 1}",
                code="invalid-number",
            ) from exc
        return Token("number", str(value), start), index

    seen_dot = False
    seen_exp = False
    digit_start = index
    while index < length:
        ch = text[index]
        if ch.isdigit() or ch == "_":
            index += 1
            continue
        if ch == "." and not seen_dot and not seen_exp:
            seen_dot = True
            index += 1
            continue
        if ch in "eE" and not seen_exp:
            # An `e` is an exponent marker only when a digit or sign follows.
            probe = index + 1
            if probe < length and text[probe] in "+-":
                probe += 1
            if probe < length and text[probe].isdigit():
                seen_exp = True
                index = probe
                continue
            break
        break
    raw = text[digit_start:index].replace("_", "")
    if raw in (".", "", "+", "-"):
        raise CalcError(f"malformed number at position {start + 1}", code="invalid-number")
    if raw.startswith("."):
        raw = "0" + raw
    if raw.endswith("."):
        raw = raw[:-1]
    try:
        value = float(raw) if (seen_dot or seen_exp) else int(raw)
    except ValueError as exc:
        raise CalcError(
            f"malformed number {text[digit_start:index]!r} at position {start + 1}",
            code="invalid-number",
        ) from exc
    if isinstance(value, float) and not math.isfinite(value):
        raise CalcError("numeric literal is out of range", code="number-range")
    # Preserve integers in the token value where possible so big integers
    # remain exact right up to the point an operation needs a float.
    if isinstance(value, int):
        return Token("number", raw, start), index
    return Token("number", repr(value), start), index


_FUNCTION_NAMES = frozenset(
    {
        "sin",
        "cos",
        "tan",
        "asin",
        "acos",
        "atan",
        "atan2",
        "sinh",
        "cosh",
        "tanh",
        "asinh",
        "acosh",
        "atanh",
        "sqrt",
        "cbrt",
        "root",
        "ln",
        "log",
        "log2",
        "log10",
        "exp",
        "abs",
        "sign",
        "floor",
        "ceil",
        "round",
        "trunc",
        "min",
        "max",
        "sum",
        "avg",
        "hypot",
        "pow",
        "clamp",
        "fact",
        "gcd",
        "lcm",
        "comb",
        "perm",
        "deg",
        "rad",
    }
)


def _insert_implicit_multiplication(tokens: list[Token]) -> list[Token]:
    """Insert ``*`` between adjacent values, e.g. ``2pi`` or ``3(4+1)``."""

    out: list[Token] = []
    for index, token in enumerate(tokens):
        if index > 0:
            previous = tokens[index - 1]
            prev_ends_value = previous.kind in ("number", "paren") and not (
                previous.kind == "paren" and previous.value == "("
            )
            if previous.kind == "op" and previous.value == "!":
                prev_ends_value = True
            cur_starts_value = token.kind in ("number", "ident") or (
                token.kind == "paren" and token.value == "("
            )
            starts_call = (
                previous.kind == "ident"
                and previous.value in _FUNCTION_NAMES
                and token.kind == "paren"
                and token.value == "("
            )
            if prev_ends_value and cur_starts_value and not starts_call:
                out.append(Token("op", "*", token.position))
        out.append(token)
    return out


def _require_finite(value: float, *, what: str) -> float:
    if isinstance(value, complex):
        raise CalcError(f"{what} produced a complex result", code="math-domain")
    try:
        number = float(value)
    except (TypeError, ValueError, OverflowError) as exc:
        raise CalcError(f"{what} produced an invalid result", code="math-range") from exc
    if math.isnan(number):
        raise CalcError(f"{what} is undefined", code="math-domain")
    if math.isinf(number):
        raise CalcError(f"{what} overflowed", code="math-range")
    return number


def _exact_int(value: float, *, what: str) -> int:
    number = _require_finite(value, what=what)
    if abs(number - round(number)) > 1e-9:
        raise CalcError(f"{what} expects a whole number", code="math-domain")
    return int(round(number))


def _factorial(number: float) -> float:
    n = _exact_int(number, what="factorial")
    if n < 0 or n > MAX_FACTORIAL:
        raise CalcError(
            f"factorial is limited to 0..{MAX_FACTORIAL}",
            code="math-range",
        )
    return float(math.factorial(n))


def _comb(n_value: float, k_value: float) -> float:
    n = _exact_int(n_value, what="comb")
    k = _exact_int(k_value, what="comb")
    if n < 0 or k < 0 or k > n:
        raise CalcError("comb expects 0 <= k <= n", code="math-domain")
    if n > MAX_COMBINATORIC_N:
        raise CalcError(f"comb is limited to n <= {MAX_COMBINATORIC_N}", code="math-range")
    return float(math.comb(n, k))


def _perm(n_value: float, k_value: float) -> float:
    n = _exact_int(n_value, what="perm")
    k = _exact_int(k_value, what="perm")
    if n < 0 or k < 0 or k > n:
        raise CalcError("perm expects 0 <= k <= n", code="math-domain")
    if n > MAX_COMBINATORIC_N:
        raise CalcError(f"perm is limited to n <= {MAX_COMBINATORIC_N}", code="math-range")
    return float(math.perm(n, k))


def _gcd(first: float, second: float) -> float:
    return float(math.gcd(_exact_int(first, what="gcd"), _exact_int(second, what="gcd")))


def _lcm(first: float, second: float) -> float:
    a = _exact_int(first, what="lcm")
    b = _exact_int(second, what="lcm")
    if a == 0 or b == 0:
        return 0.0
    return float(abs(a // math.gcd(a, b) * b))


def _round_half_away(value: float, digits: float = 0.0) -> float:
    places = _exact_int(digits, what="round")
    if places < -12 or places > 12:
        raise CalcError("round digits must be between -12 and 12", code="math-range")
    factor = 10.0 ** places
    scaled = value * factor
    rounded = math.floor(scaled + 0.5) if scaled >= 0 else math.ceil(scaled - 0.5)
    return rounded / factor


def _cbrt(value: float) -> float:
    if value < 0:
        return -((-value) ** (1.0 / 3.0))
    return value ** (1.0 / 3.0)


class Parser:
    """Recursive-descent evaluator over a closed numeric grammar."""

    def __init__(
        self,
        tokens: list[Token],
        *,
        ans: float = 0.0,
        angle_mode: str = "rad",
        functions: dict[str, Callable[..., float]] | None = None,
    ) -> None:
        self.tokens = tokens
        self.index = 0
        self.ans = float(ans)
        self.angle_mode = "deg" if angle_mode == "deg" else "rad"
        self.functions = functions or {}
        self.steps = 0

    # ---- token helpers ---------------------------------------------------
    def peek(self) -> Token | None:
        if self.index < len(self.tokens):
            return self.tokens[self.index]
        return None

    def take(self) -> Token:
        token = self.peek()
        if token is None:
            raise CalcError("expression ended unexpectedly", code="unexpected-end")
        self.index += 1
        return token

    def match_op(self, *values: str) -> Token | None:
        token = self.peek()
        if token is not None and token.kind == "op" and token.value in values:
            self.index += 1
            return token
        return None

    def expect(self, kind: str, value: str | None = None) -> Token:
        token = self.take()
        if token.kind != kind or (value is not None and token.value != value):
            expected = value if value is not None else kind
            raise CalcError(
                f"expected {expected!r} at position {token.position + 1}",
                code="syntax-error",
            )
        return token

    def _step(self) -> None:
        self.steps += 1
        if self.steps > 4096:
            raise CalcError("expression is too deeply nested", code="too-complex")

    # ---- grammar ---------------------------------------------------------
    def parse(self) -> float:
        value = self.expression()
        trailing = self.peek()
        if trailing is not None:
            raise CalcError(
                f"unexpected {trailing.value!r} at position {trailing.position + 1}",
                code="syntax-error",
            )
        return _require_finite(value, what="expression")

    def expression(self) -> float:
        self._step()
        value = self.term()
        while True:
            op = self.match_op("+", "-")
            if op is None:
                return value
            right = self.term()
            value = value + right if op.value == "+" else value - right
            value = _require_finite(value, what="addition")

    def term(self) -> float:
        self._step()
        value = self.unary()
        while True:
            op = self.match_op("*", "/", "//", "%")
            if op is None:
                return value
            right = self.unary()
            if op.value == "*":
                value = _require_finite(value * right, what="multiplication")
            elif op.value == "/":
                if right == 0:
                    raise CalcError("division by zero", code="division-by-zero")
                value = _require_finite(value / right, what="division")
            elif op.value == "//":
                if right == 0:
                    raise CalcError("integer division by zero", code="division-by-zero")
                value = _require_finite(float(math.floor(value / right)), what="integer division")
            else:
                if right == 0:
                    raise CalcError("modulo by zero", code="division-by-zero")
                value = _require_finite(math.fmod(value, right), what="modulo")

    def unary(self) -> float:
        self._step()
        op = self.match_op("+", "-")
        if op is not None:
            value = self.unary()
            return value if op.value == "+" else -value
        return self.power()

    def power(self) -> float:
        self._step()
        base = self.postfix()
        op = self.match_op("^")
        if op is not None:
            exponent = self.unary()
            if abs(exponent) > MAX_POWER_EXPONENT and abs(base) not in (0.0, 1.0):
                raise CalcError("exponent is out of range", code="math-range")
            if base < 0 and abs(exponent - round(exponent)) > 1e-12:
                raise CalcError(
                    "a negative base with a fractional exponent is not real",
                    code="math-domain",
                )
            if base == 0 and exponent < 0:
                raise CalcError("zero cannot be raised to a negative power", code="division-by-zero")
            try:
                value = base ** exponent
            except (OverflowError, ValueError, ZeroDivisionError) as exc:
                raise CalcError(f"power failed: {exc}", code="math-domain") from exc
            return _require_finite(value, what="power")
        return base

    def postfix(self) -> float:
        value = self.primary()
        while True:
            op = self.match_op("!")
            if op is None:
                return value
            value = _factorial(value)

    def primary(self) -> float:
        self._step()
        token = self.take()
        if token.kind == "number":
            try:
                return float(token.value)
            except ValueError as exc:
                raise CalcError(f"malformed number {token.value!r}", code="invalid-number") from exc
        if token.kind == "paren" and token.value == "(":
            value = self.expression()
            closing = self.peek()
            if closing is None or closing.kind != "paren" or closing.value != ")":
                position = closing.position + 1 if closing is not None else len(self.tokens)
                raise CalcError(
                    f"missing closing parenthesis near token {position}",
                    code="unbalanced-parenthesis",
                )
            self.index += 1
            return value
        if token.kind == "ident":
            name = token.value
            following = self.peek()
            if following is not None and following.kind == "paren" and following.value == "(":
                self.index += 1
                arguments = self.arguments()
                return self.call(name, arguments, position=token.position)
            if name == "ans":
                return self.ans
            if name in _CONSTANTS:
                return _CONSTANTS[name]
            raise CalcError(
                f"unknown name {name!r} at position {token.position + 1}",
                code="unknown-name",
            )
        if token.kind == "paren" and token.value == ")":
            raise CalcError(
                f"unexpected closing parenthesis at position {token.position + 1}",
                code="unbalanced-parenthesis",
            )
        raise CalcError(
            f"unexpected {token.value!r} at position {token.position + 1}",
            code="syntax-error",
        )

    def arguments(self) -> list[float]:
        args: list[float] = []
        closing = self.peek()
        if closing is not None and closing.kind == "paren" and closing.value == ")":
            self.index += 1
            return args
        while True:
            args.append(self.expression())
            separator = self.peek()
            if separator is None:
                raise CalcError("unterminated function call", code="unbalanced-parenthesis")
            if separator.kind == "comma":
                self.index += 1
                continue
            if separator.kind == "paren" and separator.value == ")":
                self.index += 1
                return args
            raise CalcError(
                f"expected ',' or ')' at position {separator.position + 1}",
                code="syntax-error",
            )

    # ---- function dispatch ----------------------------------------------
    def call(self, name: str, args: list[float], *, position: int) -> float:
        if name not in _FUNCTION_NAMES and name not in self.functions:
            raise CalcError(
                f"unknown function {name!r} at position {position + 1}",
                code="unknown-function",
            )

        def need(minimum: int, maximum: int | None = None) -> None:
            high = minimum if maximum is None else maximum
            if len(args) < minimum or len(args) > high:
                if minimum == high:
                    expected = str(minimum)
                else:
                    expected = f"{minimum}..{high}"
                raise CalcError(
                    f"{name}() expects {expected} argument(s), got {len(args)}",
                    code="arity-error",
                )

        def trig_in(value: float) -> float:
            return math.radians(value) if self.angle_mode == "deg" else value

        def trig_out(value: float) -> float:
            return math.degrees(value) if self.angle_mode == "deg" else value

        extra = self.functions.get(name)
        if extra is not None:
            try:
                return _require_finite(extra(*args), what=f"{name}()")
            except CalcError:
                raise
            except (ValueError, OverflowError, ZeroDivisionError) as exc:
                raise CalcError(f"{name}() failed: {exc}", code="math-domain") from exc

        try:
            if name == "sin":
                need(1)
                return _require_finite(math.sin(trig_in(args[0])), what="sin()")
            if name == "cos":
                need(1)
                return _require_finite(math.cos(trig_in(args[0])), what="cos()")
            if name == "tan":
                need(1)
                value = trig_in(args[0])
                cosine = math.cos(value)
                if abs(cosine) < 1e-15:
                    raise CalcError("tan() is undefined at this angle", code="math-domain")
                return _require_finite(math.tan(value), what="tan()")
            if name in ("asin", "acos"):
                need(1)
                if args[0] < -1 or args[0] > 1:
                    raise CalcError(f"{name}() expects a value between -1 and 1", code="math-domain")
                fn = math.asin if name == "asin" else math.acos
                return _require_finite(trig_out(fn(args[0])), what=f"{name}()")
            if name == "atan":
                need(1)
                return _require_finite(trig_out(math.atan(args[0])), what="atan()")
            if name == "atan2":
                need(2)
                return _require_finite(trig_out(math.atan2(args[0], args[1])), what="atan2()")
            if name == "sinh":
                need(1)
                return _require_finite(math.sinh(args[0]), what="sinh()")
            if name == "cosh":
                need(1)
                return _require_finite(math.cosh(args[0]), what="cosh()")
            if name == "tanh":
                need(1)
                return _require_finite(math.tanh(args[0]), what="tanh()")
            if name == "asinh":
                need(1)
                return _require_finite(math.asinh(args[0]), what="asinh()")
            if name == "acosh":
                need(1)
                return _require_finite(math.acosh(args[0]), what="acosh()")
            if name == "atanh":
                need(1)
                return _require_finite(math.atanh(args[0]), what="atanh()")
            if name == "sqrt":
                need(1)
                if args[0] < 0:
                    raise CalcError("sqrt() of a negative number is not real", code="math-domain")
                return _require_finite(math.sqrt(args[0]), what="sqrt()")
            if name == "cbrt":
                need(1)
                return _require_finite(_cbrt(args[0]), what="cbrt()")
            if name == "root":
                need(2)
                degree = args[1]
                if degree == 0:
                    raise CalcError("root() degree cannot be zero", code="math-domain")
                if args[0] < 0:
                    rounded = _exact_int(degree, what="root")
                    if rounded % 2 == 0:
                        raise CalcError("even root of a negative number is not real", code="math-domain")
                    return _require_finite(-((-args[0]) ** (1.0 / rounded)), what="root()")
                return _require_finite(args[0] ** (1.0 / degree), what="root()")
            if name == "ln":
                need(1)
                return _require_finite(math.log(args[0]), what="ln()")
            if name == "log":
                need(1, 2)
                if len(args) == 1:
                    return _require_finite(math.log10(args[0]), what="log()")
                return _require_finite(math.log(args[0], args[1]), what="log()")
            if name == "log2":
                need(1)
                return _require_finite(math.log2(args[0]), what="log2()")
            if name == "log10":
                need(1)
                return _require_finite(math.log10(args[0]), what="log10()")
            if name == "exp":
                need(1)
                return _require_finite(math.exp(args[0]), what="exp()")
            if name == "abs":
                need(1)
                return _require_finite(abs(args[0]), what="abs()")
            if name == "sign":
                need(1)
                return 1.0 if args[0] > 0 else (-1.0 if args[0] < 0 else 0.0)
            if name == "floor":
                need(1)
                return _require_finite(float(math.floor(args[0])), what="floor()")
            if name == "ceil":
                need(1)
                return _require_finite(float(math.ceil(args[0])), what="ceil()")
            if name == "trunc":
                need(1)
                return _require_finite(float(math.trunc(args[0])), what="trunc()")
            if name == "round":
                need(1, 2)
                return _require_finite(
                    _round_half_away(args[0], args[1] if len(args) == 2 else 0.0),
                    what="round()",
                )
            if name == "min":
                need(1, 64)
                return _require_finite(min(args), what="min()")
            if name == "max":
                need(1, 64)
                return _require_finite(max(args), what="max()")
            if name == "sum":
                need(1, 64)
                return _require_finite(sum(args), what="sum()")
            if name == "avg":
                need(1, 64)
                return _require_finite(sum(args) / len(args), what="avg()")
            if name == "hypot":
                need(2, 16)
                return _require_finite(math.hypot(*args), what="hypot()")
            if name == "pow":
                need(2)
                if args[0] < 0 and abs(args[1] - round(args[1])) > 1e-12:
                    raise CalcError("pow() negative base needs a whole exponent", code="math-domain")
                return _require_finite(args[0] ** args[1], what="pow()")
            if name == "clamp":
                need(3)
                low, high = sorted((args[1], args[2]))
                return _require_finite(min(high, max(low, args[0])), what="clamp()")
            if name == "fact":
                need(1)
                return _factorial(args[0])
            if name == "gcd":
                need(2)
                return _gcd(args[0], args[1])
            if name == "lcm":
                need(2)
                return _lcm(args[0], args[1])
            if name == "comb":
                need(2)
                return _comb(args[0], args[1])
            if name == "perm":
                need(2)
                return _perm(args[0], args[1])
            if name == "deg":
                need(1)
                return _require_finite(math.degrees(args[0]), what="deg()")
            if name == "rad":
                need(1)
                return _require_finite(math.radians(args[0]), what="rad()")
        except CalcError:
            raise
        except (ValueError, OverflowError, ZeroDivisionError) as exc:
            raise CalcError(f"{name}() failed: {exc}", code="math-domain") from exc
        raise CalcError(f"unknown function {name!r}", code="unknown-function")


def format_number(value: float, *, grouping: bool = True) -> str:
    """Format a result compactly and deterministically for display."""

    number = _require_finite(value, what="result")
    if abs(number) < 1e-12:
        return "0"
    rounded = round(number)
    if abs(number - rounded) < 1e-9 and abs(rounded) < 1e18:
        if grouping and abs(rounded) >= 10_000:
            return f"{int(rounded):,}"
        return str(int(rounded))
    # Twelve significant digits hides most binary-float noise such as
    # 0.1 + 0.2 = 0.30000000000000004 while staying readable.
    text = f"{number:.12g}"
    if "e" in text or "E" in text:
        mantissa, exponent = text.lower().split("e", 1)
        sign = "-" if exponent.startswith("-") else "+"
        digits = exponent.lstrip("+-").lstrip("0") or "0"
        return f"{mantissa}e{sign}{digits}"
    if "." in text:
        text = text.rstrip("0").rstrip(".")
    return text


def evaluate(
    expression: str,
    *,
    ans: float = 0.0,
    angle_mode: str = "rad",
    functions: dict[str, Callable[..., float]] | None = None,
) -> Evaluation:
    """Evaluate one expression safely and return its structured result."""

    if angle_mode not in ("rad", "deg"):
        raise CalcError("angle mode must be 'rad' or 'deg'", code="invalid-angle-mode")
    tokens = tokenize(expression)
    parser = Parser(tokens, ans=ans, angle_mode=angle_mode, functions=functions)
    value = parser.parse()
    return Evaluation(expression.strip(), value, format_number(value), angle_mode)


def evaluate_many(
    expressions: Iterable[str],
    *,
    ans: float = 0.0,
    angle_mode: str = "rad",
) -> tuple[list[Evaluation], list[dict[str, str]]]:
    """Evaluate several lines, collecting failures instead of stopping early."""

    results: list[Evaluation] = []
    errors: list[dict[str, str]] = []
    running = float(ans)
    for expression in expressions:
        raw = str(expression)
        if not raw.strip() or raw.strip().startswith("#"):
            continue
        try:
            item = evaluate(raw, ans=running, angle_mode=angle_mode)
        except CalcError as exc:
            errors.append({"expression": raw.strip(), "error": exc.message, "code": exc.code})
            continue
        results.append(item)
        running = item.value
    return results, errors


# ---------------------------------------------------------------------------
# Unit conversion
# ---------------------------------------------------------------------------


@dataclass(frozen=True)
class UnitDef:
    symbol: str
    name: str
    dimension: str
    to_base: float
    offset: float = 0.0

    def to_base_value(self, value: float) -> float:
        return value * self.to_base + self.offset

    def from_base_value(self, base: float) -> float:
        return (base - self.offset) / self.to_base


def _linear(symbol: str, name: str, dimension: str, to_base: float) -> UnitDef:
    return UnitDef(symbol, name, dimension, to_base)


def _temperature(symbol: str, name: str, to_base: float, offset: float) -> UnitDef:
    return UnitDef(symbol, name, "temperature", to_base, offset)


UNITS: tuple[UnitDef, ...] = (
    # Temperature (base: degrees Celsius)
    _temperature("c", "Celsius", 1.0, 0.0),
    _temperature("f", "Fahrenheit", 5.0 / 9.0, -160.0 / 9.0),
    _temperature("k", "Kelvin", 1.0, -273.15),
    _temperature("r", "Rankine", 5.0 / 9.0, -273.15),
    # Length (base: metre)
    _linear("mm", "millimetre", "length", 0.001),
    _linear("cm", "centimetre", "length", 0.01),
    _linear("m", "metre", "length", 1.0),
    _linear("km", "kilometre", "length", 1000.0),
    _linear("in", "inch", "length", 0.0254),
    _linear("ft", "foot", "length", 0.3048),
    _linear("yd", "yard", "length", 0.9144),
    _linear("mi", "mile", "length", 1609.344),
    _linear("nmi", "nautical mile", "length", 1852.0),
    # Mass (base: kilogram)
    _linear("mg", "milligram", "mass", 1e-6),
    _linear("g", "gram", "mass", 1e-3),
    _linear("kg", "kilogram", "mass", 1.0),
    _linear("t", "tonne", "mass", 1000.0),
    _linear("oz", "ounce", "mass", 0.028349523125),
    _linear("lb", "pound", "mass", 0.45359237),
    _linear("st", "stone", "mass", 6.35029318),
    # Time (base: second)
    _linear("ms", "millisecond", "time", 0.001),
    _linear("s", "second", "time", 1.0),
    _linear("min", "minute", "time", 60.0),
    _linear("h", "hour", "time", 3600.0),
    _linear("d", "day", "time", 86400.0),
    _linear("wk", "week", "time", 604800.0),
    _linear("yr", "Julian year", "time", 31557600.0),
    # Data size (base: byte; decimal SI for kB/MB, binary for KiB/MiB)
    _linear("b", "byte", "data", 1.0),
    _linear("bit", "bit", "data", 0.125),
    _linear("kb", "kilobyte (1000 B)", "data", 1000.0),
    _linear("mb", "megabyte (1000^2 B)", "data", 1000.0 ** 2),
    _linear("gb", "gigabyte (1000^3 B)", "data", 1000.0 ** 3),
    _linear("tb", "terabyte (1000^4 B)", "data", 1000.0 ** 4),
    _linear("kib", "kibibyte (1024 B)", "data", 1024.0),
    _linear("mib", "mebibyte (1024^2 B)", "data", 1024.0 ** 2),
    _linear("gib", "gibibyte (1024^3 B)", "data", 1024.0 ** 3),
    _linear("tib", "tebibyte (1024^4 B)", "data", 1024.0 ** 4),
    # Speed (base: metre per second)
    _linear("mps", "metre/second", "speed", 1.0),
    _linear("kmh", "kilometre/hour", "speed", 1000.0 / 3600.0),
    _linear("mph", "mile/hour", "speed", 1609.344 / 3600.0),
    _linear("knot", "knot", "speed", 1852.0 / 3600.0),
    # Angles (base: radian)
    _linear("rad", "radian", "angle", 1.0),
    _linear("deg", "degree", "angle", math.pi / 180.0),
    _linear("turn", "turn", "angle", math.tau),
)

_UNIT_ALIASES: dict[str, str] = {
    "celsius": "c",
    "centigrade": "c",
    "fahrenheit": "f",
    "kelvin": "k",
    "rankine": "r",
    "meter": "m",
    "metre": "m",
    "meters": "m",
    "metres": "m",
    "kilometer": "km",
    "kilometre": "km",
    "kilometers": "km",
    "kilometres": "km",
    "centimeter": "cm",
    "centimetre": "cm",
    "millimeter": "mm",
    "millimetre": "mm",
    "inch": "in",
    "inches": "in",
    "foot": "ft",
    "feet": "ft",
    "yards": "yd",
    "yard": "yd",
    "miles": "mi",
    "mile": "mi",
    "gram": "g",
    "grams": "g",
    "kilogram": "kg",
    "kilograms": "kg",
    "kilo": "kg",
    "kilos": "kg",
    "pound": "lb",
    "pounds": "lb",
    "lbs": "lb",
    "ounces": "oz",
    "ounce": "oz",
    "stone": "st",
    "stones": "st",
    "tonne": "t",
    "tonnes": "t",
    "milliseconds": "ms",
    "seconds": "s",
    "second": "s",
    "secs": "s",
    "sec": "s",
    "minutes": "min",
    "minute": "min",
    "hours": "h",
    "hour": "h",
    "hrs": "h",
    "hr": "h",
    "days": "d",
    "day": "d",
    "weeks": "wk",
    "week": "wk",
    "years": "yr",
    "year": "yr",
    "bytes": "b",
    "byte": "b",
    "bits": "bit",
    "kilobyte": "kb",
    "kilobytes": "kb",
    "megabyte": "mb",
    "megabytes": "mb",
    "gigabyte": "gb",
    "gigabytes": "gb",
    "terabyte": "tb",
    "terabytes": "tb",
    "kibibytes": "kib",
    "mebibytes": "mib",
    "gibibytes": "gib",
    "tebibytes": "tib",
    "kilobits": "kbit",
    "megabits": "mbit",
    "gigabits": "gbit",
    "km/h": "kmh",
    "kph": "kmh",
    "mph": "mph",
    "m/s": "mps",
    "knots": "knot",
    "kt": "knot",
    "degrees": "deg",
    "degree": "deg",
    "radians": "rad",
    "radian": "rad",
    "turns": "turn",
}

# Data-rate units are byte-per-second scaled and kept in a separate table so
# the plain "mb" size unit keeps its documented meaning.
_DATA_RATES: tuple[UnitDef, ...] = (
    _linear("bps", "bit/second", "rate", 0.125),
    _linear("kbps", "kilobit/second", "rate", 125.0),
    _linear("mbps", "megabit/second", "rate", 125_000.0),
    _linear("gbps", "gigabit/second", "rate", 125_000_000.0),
    _linear("b/s", "byte/second", "rate", 1.0),
    _linear("kb/s", "kilobyte/second", "rate", 1000.0),
    _linear("mb/s", "megabyte/second", "rate", 1_000_000.0),
    _linear("gb/s", "gigabyte/second", "rate", 1_000_000_000.0),
    _linear("kib/s", "kibibyte/second", "rate", 1024.0),
    _linear("mib/s", "mebibyte/second", "rate", 1024.0 ** 2),
    _linear("gib/s", "gibibyte/second", "rate", 1024.0 ** 3),
    _linear("kbit", "kilobit", "data", 1000.0 / 8.0),
    _linear("mbit", "megabit", "data", 1000.0 ** 2 / 8.0),
    _linear("gbit", "gigabit", "data", 1000.0 ** 3 / 8.0),
)

_ALL_UNITS: dict[str, UnitDef] = {}
for _unit in UNITS + _DATA_RATES:
    _ALL_UNITS[_unit.symbol] = _unit
for _alias, _target in _UNIT_ALIASES.items():
    if _target in _ALL_UNITS:
        _ALL_UNITS.setdefault(_alias, _ALL_UNITS[_target])


def list_units(dimension: str | None = None) -> list[UnitDef]:
    """Return known units, optionally filtered to one dimension."""

    seen: set[str] = set()
    units: list[UnitDef] = []
    for unit in list(_ALL_UNITS.values()):
        if dimension and unit.dimension != dimension:
            continue
        if unit.symbol in seen:
            continue
        seen.add(unit.symbol)
        units.append(unit)
    return sorted(units, key=lambda item: (item.dimension, item.symbol))


def dimensions() -> list[str]:
    return sorted({unit.dimension for unit in _ALL_UNITS.values()})


def convert(value: float, source: str, target: str) -> dict[str, Any]:
    """Convert ``value`` from ``source`` unit to ``target`` unit."""

    source_key = source.strip().lower()
    target_key = target.strip().lower()
    origin = _ALL_UNITS.get(source_key)
    destination = _ALL_UNITS.get(target_key)
    if origin is None:
        raise CalcError(f"unknown unit {source!r}; try 'copper-hub convert list'", code="unknown-unit")
    if destination is None:
        raise CalcError(f"unknown unit {target!r}; try 'copper-hub convert list'", code="unknown-unit")
    if origin.dimension != destination.dimension:
        raise CalcError(
            f"cannot convert {origin.dimension} ({origin.symbol}) to {destination.dimension} ({destination.symbol})",
            code="dimension-mismatch",
        )
    number = _require_finite(float(value), what="input value")
    base = origin.to_base_value(number)
    converted = destination.from_base_value(base)
    converted = _require_finite(converted, what="converted value")
    return {
        "value": number,
        "from": origin.symbol,
        "to": destination.symbol,
        "result": converted,
        "formatted": format_number(converted, grouping=False),
        "dimension": origin.dimension,
    }


def parse_conversion(text: str) -> dict[str, Any]:
    """Parse friendly conversion text such as ``10 km to mi`` or ``32f in c``."""

    pattern = re.compile(
        r"^\s*(?P<value>[+-]?(?:\d+(?:\.\d*)?|\.\d+))\s*(?P<src>[A-Za-z°/]+)\s*(?:to|in|as|->)\s*(?P<dst>[A-Za-z°/]+)\s*$"
    )
    match = pattern.match(text)
    if not match:
        raise CalcError(
            "expected a conversion like '10 km to mi' or '72 f to c'",
            code="syntax-error",
        )
    try:
        value = float(match.group("value"))
    except ValueError as exc:
        raise CalcError("invalid conversion value", code="invalid-number") from exc
    return convert(value, match.group("src"), match.group("dst"))


def format_conversion(result: dict[str, Any]) -> str:
    return (
        f"{format_number(result['value'], grouping=False)} {result['from']} = "
        f"{result['formatted']} {result['to']}"
    )


def format_unit_table(dimension: str | None = None) -> str:
    dims_filter = dimension.strip().lower() if dimension else None
    if dims_filter and dims_filter not in dimensions():
        raise CalcError(
            f"unknown dimension {dimension!r}; known: {', '.join(dimensions())}",
            code="unknown-dimension",
        )
    rows = ["dimension   unit    name"]
    for unit in list_units(dims_filter):
        rows.append(f"{unit.dimension:<11} {unit.symbol:<7} {unit.name}")
    return "\n".join(rows)


# ---------------------------------------------------------------------------
# History
# ---------------------------------------------------------------------------


def history_path() -> Path:
    return xdg_state_home() / "copper-desktop" / HISTORY_FILE


def _read_history_document() -> dict[str, Any]:
    payload = read_json(history_path(), default={})
    if not isinstance(payload, dict):
        return {"version": 1, "ans": 0.0, "angle_mode": "rad", "entries": []}
    entries = payload.get("entries")
    if not isinstance(entries, list):
        entries = []
    cleaned: list[dict[str, Any]] = []
    for item in entries[-MAX_HISTORY:]:
        if not isinstance(item, dict):
            continue
        expression = item.get("expression")
        formatted = item.get("formatted")
        value = item.get("value")
        if not isinstance(expression, str) or not isinstance(formatted, str):
            continue
        if not isinstance(value, (int, float)) or isinstance(value, bool):
            continue
        cleaned.append(
            {
                "expression": sanitize_multiline(expression, limit=MAX_EXPRESSION_CHARS),
                "value": float(value),
                "formatted": sanitize_multiline(formatted, limit=80),
            }
        )
    ans = payload.get("ans", 0.0)
    if not isinstance(ans, (int, float)) or isinstance(ans, bool) or not math.isfinite(float(ans)):
        ans = 0.0
    angle_mode = payload.get("angle_mode", "rad")
    if angle_mode not in ("rad", "deg"):
        angle_mode = "rad"
    return {"version": 1, "ans": float(ans), "angle_mode": angle_mode, "entries": cleaned}


def load_history() -> dict[str, Any]:
    return _read_history_document()


def save_history(document: dict[str, Any]) -> Path:
    payload = {
        "version": 1,
        "ans": float(document.get("ans", 0.0)),
        "angle_mode": document.get("angle_mode", "rad")
        if document.get("angle_mode") in ("rad", "deg")
        else "rad",
        "entries": list(document.get("entries", []))[-MAX_HISTORY:],
    }
    path = history_path()
    ensure_dir(path.parent, 0o700)
    atomic_write_text(
        path,
        json.dumps(payload, indent=2, ensure_ascii=False, sort_keys=True) + "\n",
        mode=0o600,
    )
    return path


def record_history(
    evaluation: Evaluation,
    *,
    document: dict[str, Any] | None = None,
    save: bool = True,
) -> dict[str, Any]:
    doc = document if document is not None else load_history()
    entries = [item for item in doc.get("entries", []) if isinstance(item, dict)]
    entries.append(
        {
            "expression": evaluation.expression,
            "value": evaluation.value,
            "formatted": evaluation.formatted,
        }
    )
    doc["entries"] = entries[-MAX_HISTORY:]
    doc["ans"] = evaluation.value
    doc["angle_mode"] = evaluation.angle_mode
    doc["version"] = 1
    if save:
        save_history(doc)
    return doc


def clear_history(*, save: bool = True) -> dict[str, Any]:
    doc: dict[str, Any] = {"version": 1, "ans": 0.0, "angle_mode": "rad", "entries": []}
    if save:
        save_history(doc)
    return doc


def format_history(document: dict[str, Any], *, limit: int = 20) -> str:
    entries = [item for item in document.get("entries", []) if isinstance(item, dict)]
    if not entries:
        return "Calculator history is empty."
    shown = entries[-max(1, int(limit)) :]
    rows: list[str] = []
    for item in shown:
        rows.append(f"{item.get('expression', '?')} = {item.get('formatted', '?')}")
    return "\n".join(rows)


HELP_TEXT = """Calculator syntax
  numbers      12, 1_000_000, 0xff, 0b1010, 0o17, 1.5e3, .25
  operators    +  -  *  /  //  %  ^  **  !  (implicit multiplication works: 2pi)
  constants    pi  tau  e  phi  sqrt2  ln2  ln10  ans
  functions    sin cos tan asin acos atan atan2 sinh cosh tanh asinh acosh atanh
               sqrt cbrt root ln log log2 log10 exp abs sign floor ceil round trunc
               min max sum avg hypot pow clamp fact gcd lcm comb perm deg rad
  angle modes  rad (default) or deg; trig functions honour the active mode
  conversions  copper-hub convert '10 km to mi'   |   copper-hub convert list
  REPL         :help  :history  :clear  :deg  :rad  :quit
"""


def repl(
    *,
    input_fn: Callable[[str], str] = input,
    output_fn: Callable[[str], None] = print,
) -> int:
    """Interactive calculator loop used by ``copper-hub calc`` with no args."""

    document = load_history()
    ans = float(document.get("ans", 0.0))
    angle_mode = str(document.get("angle_mode", "rad"))
    output_fn("Copper calculator — type :help for syntax, :quit to leave.")
    while True:
        try:
            raw = input_fn("calc> ")
        except (EOFError, KeyboardInterrupt):
            output_fn("")
            return 0
        line = raw.strip()
        if not line:
            continue
        if line in (":quit", ":q", "quit", "exit"):
            return 0
        if line in (":help", "help", "?"):
            output_fn(HELP_TEXT.rstrip())
            continue
        if line in (":history", "history"):
            output_fn(format_history(document, limit=20))
            continue
        if line in (":clear", "clear"):
            document = clear_history()
            ans = 0.0
            output_fn("History cleared.")
            continue
        if line in (":deg", "deg"):
            angle_mode = "deg"
            document["angle_mode"] = angle_mode
            save_history(document)
            output_fn("Angle mode: degrees")
            continue
        if line in (":rad", "rad"):
            angle_mode = "rad"
            document["angle_mode"] = angle_mode
            save_history(document)
            output_fn("Angle mode: radians")
            continue
        if re.search(r"\b(?:to|in|as)\b|->", line) and re.match(r"^[+-]?[\d.]+\s*[A-Za-z°/]+", line):
            try:
                conversion = parse_conversion(line)
            except CalcError:
                conversion = None
            if conversion is not None:
                output_fn(format_conversion(conversion))
                continue
        try:
            evaluation = evaluate(line, ans=ans, angle_mode=angle_mode)
        except CalcError as exc:
            output_fn(f"error: {exc.message}")
            continue
        ans = evaluation.value
        document = record_history(evaluation, document=document)
        output_fn(f"= {evaluation.formatted}")
