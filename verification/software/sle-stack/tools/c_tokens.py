# SPDX-License-Identifier: AGPL-3.0-only
"""C tokenizer for source boundary checks."""

from dataclasses import dataclass
import json
import re

IDENT = re.compile(r"[A-Za-z_][A-Za-z_0-9]*")
NUMBER = re.compile(r"(?:[0-9]|\.[0-9])(?:[eEpP][+-]|[A-Za-z_0-9.])*")
PUNCT = re.compile(
    r"%:%:|>>=|<<=|\.\.\.|->|\+\+|--|<<|>>|<=|>=|==|!=|&&|\|\||\*=|/=|%=|\+=|-=|&=|\^=|\|=|##|<:|:>|<%|%>|%:|[{}\[\]();,:.?~!%^&*+\-/|<>=#]"
)
LITERAL = re.compile(r'''(?:u8|[uUL])?(?:"(?:[^"\\\n]|\\[^\n])*"|'(?:[^'\\\n]|\\[^\n])*')''')


class CheckError(ValueError):
    """Input cannot safely be compared."""


@dataclass(frozen=True)
class Token:
    kind: str
    text: str
    line: int
    start: int
    end: int


def lex(text, label="<text>", directives=True):
    """Tokenize all input; unknown characters cannot disappear silently."""
    if re.search(r"\\\r?\n|\?\?[=/\'()!<>-]", text):
        raise CheckError(f"{label}: unsupported line splice or trigraph")
    out, i, line, bol = [], 0, 1, True
    while i < len(text):
        c = text[i]
        if c in " \t\r\n\v\f":
            if c == "\n":
                line += 1
                bol = True
            i += 1
            continue
        if text.startswith("//", i):
            end = text.find("\n", i)
            i = len(text) if end < 0 else end
            continue
        if text.startswith("/*", i):
            end = text.find("*/", i + 2)
            if end < 0:
                raise CheckError(f"{label}:{line}: unterminated comment")
            part = text[i : end + 2]
            if "\n" in part:
                bol = True
            line += part.count("\n")
            i = end + 2
            continue
        if c == "#" and directives:
            if not bol:
                raise CheckError(f"{label}:{line}: # outside directive")
            end = text.find("\n", i)
            end = len(text) if end < 0 else end
            raw = text[i + 1 : end]
            items = lex(raw, f"{label}:{line}:directive", False)
            if not items or items[0].text not in {"include", "define", "undef"}:
                raise CheckError(
                    f"{label}:{line}: unsupported directive (only include/define/undef)"
                )
            values = [(t.kind, t.text) for t in items]
            if items[0].text == "define":
                if len(items) < 2 or items[1].kind != "id":
                    raise CheckError(f"{label}:{line}: malformed #define")
                function_like = (
                    len(items) > 2 and items[2].text == "(" and items[1].end == items[2].start
                )
                values.insert(0, ("macro-kind", "function" if function_like else "object"))
            out.append(Token("pp", json.dumps(values), line, i, end))
            i, bol = end, False
            continue
        found = None
        for kind, pattern in (
            ("literal", LITERAL),
            ("id", IDENT),
            ("number", NUMBER),
            ("punct", PUNCT),
        ):
            found = pattern.match(text, i)
            if found:
                value = found.group()
                if kind == "punct" and value in {"<:", ":>", "<%", "%>", "%:", "%:%:"}:
                    raise CheckError(f"{label}:{line}: unsupported digraph")
                out.append(Token(kind, value, line, i, found.end()))
                i, bol = found.end(), False
                break
        if not found:
            raise CheckError(f"{label}:{line}: unrecognized C token at {text[i:i+24]!r}")
    return out
