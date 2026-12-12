"""Parse and execute line-oriented installed Minecode E2E scripts."""
from contextlib import ExitStack
from dataclasses import dataclass, field
import json
import math
import os
from pathlib import Path
import re

from wcwidth import wcwidth

from fswatch import FileChanges
from terminal import ENTER, ESC, HOME, END, UP, DOWN, LEFT, RIGHT, TerminalScreen


class ScriptError(ValueError):
    pass


@dataclass(frozen=True)
class Locator:
    region: str = "screen"
    row: int | str | None = None

    left: int = 1
    top: int = 1
    right: int | None = None
    bottom: int | None = None
    on_row: str | None = None
    exclude_row: str | None = None

    @classmethod
    def parse(cls, token=None, **filters):
        region = None
        row = None
        if token is not None:
            match = re.fullmatch(r"(?:\.(screen|picker|status|sidebar|editor))?(?::([0-9]+|last))?", token)
            if not match or not any(match.groups()):
                raise ValueError(f"invalid screen locator {token!r}")
            region, raw_row = match.groups()
            row = row_number(raw_row) if raw_row else None
        rect = filters.pop("ltrb", None)
        if rect is not None:
            left, top, right, bottom = rect
            if row and (top is not None or bottom is not None):
                raise ValueError("row locator and ltrb vertical bounds cannot be combined")
            if left is not None:
                filters["left"] = left
            if top is not None:
                filters["top"] = top
            if right is not None:
                filters["right"] = right
            if bottom is not None:
                filters["bottom"] = bottom
        if token is None:
            return cls(**filters)
        return cls(region or "screen", row, **filters)

    def rows(self, app):
        if self.region == "picker":
            rows = app.picker_rows()
        elif self.region in {"sidebar", "editor"}:
            rows = app.pane_rows(self.region)
        elif self.region == "status":
            # Layout.statusBarRect spans the bottom row of a workbench at least two rows tall.
            display = app.screen.display
            rows = [(len(display) - 1, 0, display[-1])] if len(display) >= 2 else []
        else:
            rows = [(y, 0, line) for y, line in enumerate(app.screen.display)]
        exact = len(rows) if self.row == "last" else self.row
        for index, (y, x, line) in enumerate(rows, 1):
            if exact is not None and index != exact:
                continue
            if index < self.top:
                continue
            if self.bottom is not None and index > self.bottom:
                continue
            if self.on_row is not None and self.on_row not in line:
                continue
            if self.exclude_row is not None and self.exclude_row in line:
                continue
            offset, clipped = slice_columns(line, self.left, self.right)
            yield y, x + offset, clipped

    @staticmethod
    def occurrences(rows, text):
        for y, x, line in rows:
            start = 0
            while (index := line.find(text, start)) >= 0:
                yield y, x + cell_width(line[:index])
                start = index + len(text)

    def find(self, app, text):
        return next(self.occurrences(self.rows(app), text), None)


@dataclass
class Step:
    path: Path
    line: int
    command: str
    source: str
    args: list = field(default_factory=list)
    options: dict = field(default_factory=dict)
    children: list = field(default_factory=list)
    locator: Locator = Locator()
    negated: bool = False

    def expects_running_process(self):
        return (self.args[1] == "running") != self.negated

    def error(self, message):
        return ScriptError(f"{self.path}:{self.line}: {self.source.strip()}: {message}")


@dataclass(frozen=True)
class Token:
    value: str
    quoted: bool = False


def tokens(text):
    result = []
    while (text := text.lstrip()):
        if text.startswith('"'):
            value, end = json.JSONDecoder().raw_decode(text)
            if end < len(text) and not text[end].isspace():
                raise ValueError("expected whitespace after quoted string")
            result.append(Token(value, True))
            text = text[end:]
        else:
            word = text.split(None, 1)[0]
            if '"' in word:
                raise ValueError("quote an entire argument")
            result.append(Token(word))
            text = text[len(word):]
    return result


def integer(value, minimum=1, maximum=None):
    number = int(value)
    if number < minimum or (maximum is not None and number > maximum):
        raise ValueError(f"expected integer >= {minimum}" +
                         (f" and <= {maximum}" if maximum else ""))
    return number


def number(value):
    result = float(value)
    if not math.isfinite(result) or result <= 0:
        raise ValueError("timeout must be finite and positive")
    return result


def row_number(value):
    return "last" if value == "last" else integer(value)


KEYS = {
    "enter": ENTER, "escape": ESC, "esc": ESC, "home": HOME, "end": END,
    "up": UP, "down": DOWN, "left": LEFT, "right": RIGHT,
    "tab": b"\t", "backspace": b"\x7f", "delete": b"\x1b[3~",
    "space": b" ", "pageup": b"\x1b[5~", "pagedown": b"\x1b[6~",
    "ctrl+space": b"\x00", "shift+tab": b"\x1b[Z", "insert": b"\x1b[2~",
}
CURSOR_KEYS = {"up": "A", "down": "B", "right": "C", "left": "D",
               "home": "H", "end": "F"}
NUMBERED_KEYS = {"insert": 2, "delete": 3, "pageup": 5, "pagedown": 6,
                 **{f"f{index}": code for index, code in enumerate(
                     (11, 12, 13, 14, 15, 17, 18, 19, 20, 21, 23, 24), 1)}}
MODIFIERS = {"shift": 1, "alt": 2, "ctrl": 4}


def key_bytes(name):
    name = name.lower()
    if name in KEYS:
        return KEYS[name]
    if re.fullmatch(r"ctrl\+[a-z]", name):
        return bytes([ord(name[-1]) - 96])
    if re.fullmatch(r"alt\+[a-z0-9]", name):
        return ESC + name[-1].encode()
    *mods, key = name.split("+")
    if len(set(mods)) == len(mods) and all(mod in MODIFIERS for mod in mods):
        encoded = 1 + sum(MODIFIERS[mod] for mod in mods)
        if key in CURSOR_KEYS and mods:
            return f"\x1b[1;{encoded}{CURSOR_KEYS[key]}".encode()
        if key in NUMBERED_KEYS:
            suffix = f";{encoded}" if mods else ""
            return f"\x1b[{NUMBERED_KEYS[key]}{suffix}~".encode()
    raise ValueError(f"unknown key {name!r}")


def path_name(name):
    path = Path(name)
    if not name or path.is_absolute() or ".." in path.parts or not path.parts:
        raise ValueError(f"expected a relative fixture path, got {name!r}")
    if "\x00" in name:
        raise ValueError("path contains a NUL")
    return name


def rgb(value):
    if not re.fullmatch(r"#[0-9a-fA-F]{6}", value):
        raise ValueError("expected an RGB color such as #1256ab")
    return value[1:].lower()


def cursor_style(value):
    if not value.startswith("."):
        raise ValueError("expected a dotted cursor style such as .steady-underline")
    value = value[1:]
    if value not in TerminalScreen.cursor_styles.values() and value not in {"block", "bar", "underline"}:
        raise ValueError(f"unknown terminal cursor style {value!r}")
    return value


def ltrb(value):
    if not (value.startswith("[") and value.endswith("]")):
        raise ValueError("ltrb must be formatted as [left,top,right,bottom]")
    parts = [part.strip() for part in value[1:-1].split(",")]
    if len(parts) != 4:
        raise ValueError("ltrb requires 4 comma-separated slots")
    left, top, right, bottom = (integer(part) if part else None for part in parts)
    if left is None and top is None and right is None and bottom is None:
        raise ValueError("ltrb requires at least one bound")
    if left is not None and right is not None and left > right:
        raise ValueError("ltrb left cannot exceed right")
    if top is not None and bottom is not None and top > bottom:
        raise ValueError("ltrb top cannot exceed bottom")
    return left, top, right, bottom


# Option types and positional arities are checked for the entire script before
# a fixture or terminal is launched.
TIMEOUT = {"timeout": number}
REGION = {"ltrb": ltrb, "on-row": str, "exclude-row": str}
SCREEN = {**TIMEOUT, "bg": rgb, "fg": rgb, "right-of": str, "count": lambda value: integer(value, 0)}
SCROLL_DIRECTIONS = {"up", "down", "left", "right"}
SPECS = {
    "fswatch": (2, 2, {}),
    "file": (2, 2, {}), "settings": (1, 1, {}), "crash": (0, 0, {}),
    "launch": (0, None, {"cols": lambda v: integer(v, 1, 65535),
                        "rows": lambda v: integer(v, 1, 65535), "session": None,
                        "no-workspace": None, "shell": None}),
    "install-extension": (1, 1, TIMEOUT),
    "expect app stopped": (0, 0, TIMEOUT), "expect app suspended": (0, 0, TIMEOUT),
    "expect app running": (0, 0, TIMEOUT), "expect children stopped": (0, 0, TIMEOUT),
    "expect process": (2, 2, TIMEOUT),
    "type": (1, None, {}),
    "click": (1, 1, {**TIMEOUT, "right": None, "count": integer}),
    "hover": (1, 1, TIMEOUT), "drag": (1, 1, TIMEOUT), "scroll": (2, 3, TIMEOUT),
    "expect has-cursor": (1, 2, TIMEOUT),
    "resize": (2, 2, {}), "expect": (1, 1, SCREEN),
    "expect file": (3, 3, TIMEOUT), "expect extension-host ready": (0, 0, TIMEOUT),
    "expect log": (3, None, TIMEOUT),
    "remember-row": (2, 2, TIMEOUT), "expect row": (3, 3, TIMEOUT),
    "expect-all": (0, 0, TIMEOUT), "end": (0, 0, {}),
    "sh": (1, 1, {}),
    "expect git staged": (0, None, TIMEOUT), "expect git status": (1, 1, TIMEOUT),
}
ASSERTIONS = {name for name in SPECS if name.startswith("expect ")} | {"expect"}
ASSERTIONS -= {"expect app stopped", "expect app suspended", "expect app running",
               "expect children stopped", "expect process"}
FIXTURE_ASSERTIONS = {"expect file", "expect log", "expect git staged", "expect git status"}
# Fixture mutations that may also run while the app is open. `file` and `sh`
# change the workspace from outside the editor, which is exactly how the tests
# simulate work done in another terminal or by another tool.
SETUP = {"install-extension", "file", "settings", "sh"}
LIVE_SETUP = {"file", "sh"}


def subject_value(text):
    if text.startswith('"'):
        value, end = json.JSONDecoder().raw_decode(text)
        return value, text[end:]
    if text.startswith("["):
        end = text.find("]")
        if end == -1:
            raise ValueError("unterminated bracketed value")
        return text[:end + 1], text[end + 1:]
    bare = re.match(r'[^\s(),"]+', text)
    if not bare:
        raise ValueError("expected a subject argument")
    return bare[0], text[bare.end():]


def screen_locator(text, *, enclosed=False, require_text=False):
    """Read a region and comma-separated filters, plus optional text="..." target."""
    allowed_filters = {**REGION, "text": str}
    region = None
    filters = {}
    rest = text
    while True:
        keyword = re.match(r"([a-z][a-z-]*)\s*=\s*", rest)
        if keyword:
            key = keyword[1]
            field_name = key.replace("-", "_")
            if key not in allowed_filters or field_name in filters:
                raise ValueError(f"unknown or duplicate screen filter {key!r}")
            value, rest = subject_value(rest[keyword.end():])
            filters[field_name] = allowed_filters[key](value)
        elif region is None and not filters:
            if not (rest.startswith((".", ":")) or (enclosed and not rest.startswith(")"))):
                break
            region, rest = subject_value(rest)
        else:
            raise ValueError("expected a named screen filter")
        stripped = rest.lstrip()
        if not stripped.startswith(","):
            if not enclosed and rest and not rest[0].isspace():
                raise ValueError("expected whitespace after locator")
            rest = stripped
            break
        rest = stripped[1:].lstrip()
    target_text = filters.pop("text", None)
    if require_text and target_text is None:
        raise ValueError('expected text="..." target')
    if target_text == "":
        raise ValueError("screen text cannot be empty")
    return Locator.parse(region, **filters), target_text, rest


def subject_tokens(step, text):
    name = re.match(r"([a-z][a-z-]*)\(", text)
    if not name:
        raise ValueError('expected a subject call such as screen() or file("app.ts")')
    subject = name[1]
    rest = text[name.end():].lstrip()
    argument = None
    if subject == "screen":
        step.locator, target_text, rest = screen_locator(rest, enclosed=True)
    elif not rest.startswith(")"):
        argument, rest = subject_value(rest)
        rest = rest.lstrip()
    if not rest.startswith(")"):
        raise ValueError("expected ')' after subject argument")
    if len(rest) > 1 and not rest[1].isspace():
        raise ValueError("expected whitespace after subject call")
    args = tokens(rest[1:])
    if subject == "screen":
        if args and args[0] == Token("has-cursor", False):
            step.command = "expect has-cursor"
            step.args.append(target_text)
            return args[1:]
        if target_text is not None:
            raise ValueError("a screen text= locator requires has-cursor")
        return args
    if subject in {"row", "file", "log", "process"}:
        if argument is None:
            raise ValueError(f"{subject}() requires an argument")
        step.args.append(argument)
    elif subject in {"app", "extension-host", "children", "git"}:
        if argument is not None:
            raise ValueError(f"{subject}() takes no argument")
    else:
        raise ValueError(f"unknown assertion subject {subject!r}")

    command = "expect " + subject
    if command not in SPECS:
        if args and not args[0].quoted:
            command += " " + args.pop(0).value
        if command not in SPECS:
            raise ValueError(f"unknown assertion {command!r}")
    step.command = command
    return args


def parse_step(path, line, source):
    # Accept tabs as well as spaces between command and argument.
    words = source.strip().split(None, 1)
    negated = words[0] == "expect-not"
    command = "expect" if negated else words[0]
    rest = words[1] if len(words) == 2 else ""
    step = Step(path, line, command, source, negated=negated)
    try:
        if command not in SPECS:
            raise ValueError(f"unknown command {command!r}")
        if command == "settings":
            value = json.loads(rest)
            if not isinstance(value, dict):
                raise ValueError("settings requires a JSON object")
            step.args = [value]
            return step
        if command in {"click", "hover", "drag", "scroll"}:
            step.locator, target_text, rest = screen_locator(rest, require_text=True)
            step.args.append(target_text)
        args = subject_tokens(step, rest) if command == "expect" else tokens(rest)
        command = step.command
        minimum, maximum, allowed = SPECS[command]
        index = 0
        while index < len(args):
            token = args[index]
            index += 1
            if not token.quoted and token.value.startswith("--"):
                name = token.value[2:]
                if name not in allowed or name in step.options:
                    raise ValueError(f"unknown or duplicate option --{name}")
                convert = allowed[name]
                if convert is None:
                    step.options[name] = True
                    continue
                if index >= len(args) or (not args[index].quoted and args[index].value.startswith("--")):
                    raise ValueError(f"missing value for --{name}")
                step.options[name] = convert(args[index].value)
                index += 1
            elif command == "type" and not token.quoted:
                step.args.append(key_bytes(token.value))
            else:
                step.args.append(token.value)
        if len(step.args) < minimum or (maximum is not None and len(step.args) > maximum):
            raise ValueError("wrong number of arguments")
        if command in {"expect file", "expect log", "expect row"}:
            operator = step.args.pop(1)
            if command == "expect log":
                if operator not in {"contains", "matches"}:
                    raise ValueError("expect log requires 'contains' or 'matches'")
                if operator == "matches":
                    for pattern in step.args[1:]:
                        try:
                            re.compile(pattern)
                        except re.error as error:
                            raise ValueError(f"invalid log pattern: {error}") from error
                    step.options["regex"] = True
            elif operator != "equals":
                raise ValueError(f"{command} requires 'equals'")
        if command in {"file", "expect file", "expect log"}:
            path_name(step.args[0])
        if command in {"launch", "expect git staged", "fswatch"}:
            for arg in step.args:
                path_name(arg)
        if command == "install-extension":
            segment = r"[A-Za-z0-9][A-Za-z0-9-]*"
            version = r"[0-9]+\.[0-9]+\.[0-9]+(?:-[A-Za-z0-9.-]+)?"
            if not re.fullmatch(rf"{segment}\.{segment}(?:@(?:{version}|prerelease))?", step.args[0]):
                raise ValueError("expected publisher.name or publisher.name@version")
        if command == "resize":
            step.args = [integer(arg, 1, 65535) for arg in step.args]
        if command == "expect has-cursor" and len(step.args) == 2:
            step.args[1] = cursor_style(step.args[1])
        if command == "expect row":
            locator, snapshot = step.args
            step.locator = Locator.parse(locator)
            if step.locator.row is None and step.locator.region != "status":
                raise ValueError("expected a single row locator")
            step.args = [snapshot]
        if command in {"remember-row", "expect row"}:
            if not re.fullmatch(r"[A-Za-z_][A-Za-z0-9_-]*", step.args[0]):
                raise ValueError("invalid remembered row name")
        if command == "remember-row":
            step.args[1] = row_number(step.args[1])
        if command == "expect process":
            if not step.args[0]:
                raise ValueError("process match cannot be empty")
            if step.args[1] not in {"running", "absent"}:
                raise ValueError("expected process state running or absent")
        if command in {"expect", "click", "hover", "drag"} and (not all(step.args) or step.options.get("right-of") == ""):
            raise ValueError("screen text cannot be empty")
        if command == "scroll":
            if not step.args[0]:
                raise ValueError("screen text cannot be empty")
            if step.args[1] not in SCROLL_DIRECTIONS:
                raise ValueError("expected scroll direction up, down, left, or right")
            if len(step.args) == 3:
                step.args[2] = integer(step.args[2], 1)
        return step
    except (ValueError, TypeError) as error:
        raise step.error(str(error)) from error


def dedent_heredoc(content):
    """Strip the common leading indentation of an embedded shell body.

    Shell scripts in `sh` heredocs are indented inside the DSL block like the
    children of `expect-all`; the terminator closes the block. File heredocs
    stay literal.
    """
    lines = content.splitlines(keepends=True)
    indents = [line[:len(line) - len(line.lstrip(" \t"))] for line in lines if line.strip()]
    if not indents:
        return content
    prefix = indents[0]
    for indent in indents[1:]:
        length = 0
        while length < len(prefix) and length < len(indent) and prefix[length] == indent[length]:
            length += 1
        prefix = prefix[:length]
    if not prefix:
        return content
    out = []
    for line in lines:
        if line.startswith(prefix):
            out.append(line[len(prefix):])
        elif line.strip():
            out.append(line.lstrip(" \t"))
        else:
            out.append(line)
    return "".join(out)


def parse_script(path):
    path = Path(path)
    try:
        lines = path.read_text(encoding="utf-8").splitlines(keepends=True)
    except UnicodeError as error:
        raise ScriptError(f"{path}: invalid UTF-8: {error}") from error
    steps = []
    group = None
    active = False
    closed = False
    remembered = set()
    watching = None
    i = 0
    while i < len(lines):
        source = lines[i].rstrip("\r\n")
        i += 1
        if not source.strip() or source.lstrip().startswith("#"):
            continue
        step = parse_step(path, i, source)
        cmd = step.command
        if cmd in {"file", "sh"}:
            # Only an unquoted <<NAME argument starts a heredoc.
            content_token = tokens(source.strip().split(None, 1)[1])[-1]
            if not content_token.quoted and content_token.value.startswith("<<"):
                delimiter = content_token.value[2:]
                if not re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*", delimiter):
                    raise step.error("invalid heredoc delimiter")
                body = []
                while i < len(lines):
                    line = lines[i].rstrip("\r\n")
                    if line == delimiter or (cmd == "sh" and line.strip() == delimiter):
                        break
                    body.append(lines[i])
                    i += 1
                if i == len(lines):
                    raise step.error(f"missing heredoc terminator {delimiter}")
                i += 1
                content = "".join(body)
                # `sh` blocks indent their script like other DSL block children;
                # the terminator stays at the command's indentation.
                step.args[-1] = dedent_heredoc(content) if cmd == "sh" else content
        if group is not None:
            if cmd == "end":
                if not group.children:
                    raise group.error("empty expect-all block")
                steps.append(group)
                group = None
                continue
            if cmd not in ASSERTIONS or "timeout" in step.options:
                raise step.error("expect-all accepts only assertions without individual timeouts")
            if cmd == "expect row" and step.args[0] not in remembered:
                raise step.error("unknown remembered row")
            group.children.append(step)
            continue
        if cmd == "end":
            # Any inner expect-all has already handled its own end above.
            if watching is None:
                raise step.error("unexpected end")
            watching = None
        elif cmd == "fswatch":
            if watching is not None:
                raise step.error("nested fswatch is not supported")
            watching = step
        elif cmd == "launch":
            if active:
                raise step.error("wait for the active session to exit before launching again")
            active = True
        elif cmd in {"expect app stopped", "crash"}:
            if step.negated:
                raise step.error("use a screen assertion to observe a running session")
            if not active:
                raise step.error("no active session")
            active = False
            closed = True
        elif cmd in {"expect app suspended", "expect app running"}:
            if step.negated:
                raise step.error("use the opposite app state assertion")
            if not active:
                raise step.error("no active session")
        elif cmd == "expect children stopped" or (cmd == "expect process" and not active and not step.expects_running_process()):
            if active or not closed:
                raise step.error("command requires a confirmed app exit")
        elif cmd in SETUP:
            if active and cmd not in LIVE_SETUP:
                raise step.error("fixture setup requires a closed session")
        elif cmd not in FIXTURE_ASSERTIONS and not active:
            raise step.error("command requires an active session")
        if cmd == "remember-row":
            remembered.add(step.args[0])
        if cmd == "expect row" and step.args[0] not in remembered:
            raise step.error("unknown remembered row")
        if cmd == "expect-all":
            group = step
        else:
            steps.append(step)
    if group is not None:
        raise group.error("missing end for expect-all")
    if watching is not None:
        raise watching.error("missing end for fswatch")
    if not any(step.command == "launch" for step in steps):
        raise ScriptError(f"{path}: script must launch Minecode")
    return steps


def _fixture_path_has_symlink(base, name):
    current = base
    for part in Path(name).parts:
        current = current / part
        if current.is_symlink():
            return True
    return False


def read_file_bytes(path):
    """Read a fixture file without blocking the editor's atomic save.

    A Windows read handle that does not share delete makes the editor's
    replace-based save fail with a sharing violation. Fixture assertions must
    share read, write and delete so they can race a save safely.
    """
    if os.name != "nt":
        try:
            return path.read_bytes()
        except OSError:
            return None
    import ctypes
    from ctypes import wintypes
    kernel32 = ctypes.WinDLL("kernel32", use_last_error=True)
    kernel32.CreateFileW.argtypes = [wintypes.LPCWSTR, wintypes.DWORD, wintypes.DWORD,
                                     ctypes.c_void_p, wintypes.DWORD, wintypes.DWORD,
                                     wintypes.HANDLE]
    kernel32.CreateFileW.restype = wintypes.HANDLE
    kernel32.ReadFile.argtypes = [wintypes.HANDLE, ctypes.c_void_p, wintypes.DWORD,
                                  ctypes.POINTER(wintypes.DWORD), ctypes.c_void_p]
    kernel32.ReadFile.restype = wintypes.BOOL
    kernel32.CloseHandle.argtypes = [wintypes.HANDLE]
    GENERIC_READ = 0x80000000
    SHARE_ALL = 0x1 | 0x2 | 0x4
    OPEN_EXISTING = 3
    FILE_ATTRIBUTE_NORMAL = 0x80
    handle = kernel32.CreateFileW(str(path), GENERIC_READ, SHARE_ALL, None,
                                  OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, None)
    if handle == ctypes.c_void_p(-1).value:
        return None
    try:
        data = bytearray()
        buffer = ctypes.create_string_buffer(65536)
        read = wintypes.DWORD(0)
        while kernel32.ReadFile(handle, buffer, len(buffer), ctypes.byref(read), None):
            if read.value == 0:
                break
            data.extend(buffer.raw[:read.value])
        return bytes(data)
    finally:
        kernel32.CloseHandle(handle)


def fixture_path(base, name):
    path_name(name)
    # Base paths come from the fixture, never from an argument. Resolve the
    # candidate to reject traversal through existing symlinks as well.
    base = Path(base).resolve()
    candidate = base / name
    if os.name == "nt":
        # Windows paths are case-insensitive, and resolve() can return a
        # different spelling (short name, junction in the CI temp directory)
        # for the candidate than for the base. A contained resolved path is
        # preferred. If resolution crosses a symlink inside the fixture, reject
        # it; otherwise accept the lexical path.
        base_text = os.path.normcase(str(base))
        resolved = candidate.resolve()
        resolved_text = os.path.normcase(str(resolved))
        if resolved_text == base_text or resolved_text.startswith(base_text + os.sep):
            return resolved
        if _fixture_path_has_symlink(base, name):
            raise ValueError(f"path escapes fixture directory: {name!r} (base={base})")
        lexical = Path(os.path.normpath(str(candidate)))
        lexical_text = os.path.normcase(str(lexical))
        if lexical_text == base_text or lexical_text.startswith(base_text + os.sep):
            return lexical
        raise ValueError(f"path escapes fixture directory: {name!r} (base={base})")
    path = candidate.resolve()
    if not path.is_relative_to(base):
        raise ValueError(f"path escapes fixture directory: {name!r}")
    return path


def cell_width(text):
    return sum(max(0, wcwidth(char)) for char in text)


def slice_columns(line, left=1, right=None):
    if left <= 1 and right is None:
        return 0, line
    col_start = max(0, left - 1)
    width = 0
    start_index = None
    start_width = 0
    end_index = len(line)
    for index, char in enumerate(line):
        char_width = max(0, wcwidth(char))
        if start_index is None:
            if width < col_start:
                width += char_width
                continue
            start_index = index
            start_width = width
        if right is not None and width + char_width > right:
            end_index = index
            break
        width += char_width
    if start_index is None:
        return 0, ""
    return start_width, line[start_index:end_index]


def clip_columns(line, limit):
    _, sliced = slice_columns(line, 1, limit)
    return sliced


class Interpreter:
    def __init__(self, fixture):
        self.fixture = fixture
        self.app = None
        self.remembered = {}
        self.observations = {}
        self.closed_session = None
        self.watcher = None

    def workspace_path(self, name):
        return fixture_path(self.fixture.workspace, name)

    def log_path(self, name):
        return fixture_path(self.fixture.profile, "logs/" + name)

    def git(self, *args):
        marker = self.workspace_path(".git")
        if marker.exists() and not marker.is_dir():
            raise ValueError("fixture Git repository must be a local directory")
        return self.fixture.git(*args)

    def predicate(self, step):
        return self.matches(step) != step.negated

    def styled_occurrences(self, step, rows):
        text = step.args[0]
        width = cell_width(text)
        locations = []
        observed = []
        for y, x in step.locator.occurrences(rows, text):
            row = self.app.screen.buffer[y]
            cells = [row[col] for col in range(x, x + width)]
            colors = {
                "bg": {cell.fg if cell.reverse else cell.bg for cell in cells},
                "fg": {cell.bg if cell.reverse else cell.fg for cell in cells},
            }
            if all(colors[channel] == {step.options[channel]}
                   for channel in ("bg", "fg") if channel in step.options):
                locations.append((y, x))
            elif len(observed) < 4:
                detail = "; ".join(f"{channel}: {', '.join(sorted(colors[channel]))}"
                                   for channel in ("bg", "fg") if channel in step.options)
                observed.append(f"row {y + 1}, col {x + 1}: {detail}")
        self.observations[step.line] = "; ".join(observed) or f"{len(locations)} matching spans"
        return locations

    def matches(self, step):
        cmd, args, options = step.command, step.args, step.options
        if cmd == "expect":
            rows = list(step.locator.rows(self.app))
            if not rows:
                return False
            if "bg" in options or "fg" in options:
                locations = self.styled_occurrences(step, rows)
                count = len(locations)
                target = next(iter(locations), None)
            else:
                count = "\n".join(line for _, _, line in rows).count(args[0])
                if "right-of" in options:
                    target = next(Locator.occurrences(rows, args[0]), None)
            if "right-of" in options:
                anchor = next(Locator.occurrences(rows, options["right-of"]), None)
                if target is None or anchor is None or target[1] <= anchor[1]:
                    return False
            return count == options["count"] if "count" in options else count > 0
        if cmd == "expect has-cursor":
            cursor = self.app.screen.cursor
            style = self.app.terminal.cursor_style
            if cursor.hidden:
                self.observations[step.line] = "cursor hidden"
                return False
            # Pyte parks x one past the right margin while autowrap is pending.
            col = min(cursor.x, self.app.screen.columns - 1)
            self.observations[step.line] = f"{style} cursor at row {cursor.y + 1}, col {col + 1}"
            if len(args) == 2 and args[1] not in {style, style.split("-")[-1]}:
                return False
            rows = step.locator.rows(self.app)
            if args[0] is not None:
                return (cursor.y, col) in Locator.occurrences(rows, args[0])
            return any(y == cursor.y and x <= col < x + cell_width(text) for y, x, text in rows)
        if cmd == "expect file":
            path = self.workspace_path(args[0])
            data = read_file_bytes(path)
            return data is not None and data == args[1].encode("utf-8")
        if cmd in {"expect extension-host ready", "expect log"}:
            log = self.log_path("main.log" if cmd == "expect extension-host ready" else args[0])
            needles = ["startup: extension-host-ready="] if cmd == "expect extension-host ready" else args[1:]
            if not log.is_file():
                return False
            text = log.read_text(encoding="utf-8", errors="replace")
            if options.get("regex"):
                return all(re.search(needle, text) is not None for needle in needles)
            return all(needle in text for needle in needles)
        if cmd == "expect row":
            rows = list(step.locator.rows(self.app))
            return bool(rows) and rows[0][2] == self.remembered[args[0]]
        if cmd == "expect git staged":
            return self.git("diff", "--cached", "--name-only").splitlines() == args
        if cmd == "expect git status":
            return self.git("--no-optional-locks", "status", "--porcelain") == args[0]
        raise step.error("not an assertion")

    def wait(self, step, predicate, description=None, default=20):
        description = description or step.source.strip()
        if self.app is not None:
            self.observations.clear()
            try:
                self.app.wait(predicate, description, step.options.get("timeout", default))
            except AssertionError as error:
                if self.observations:
                    details = "\n".join(f"line {line}: {value}" for line, value in self.observations.items())
                    raise AssertionError(f"{error}\nObserved terminal state:\n{details}") from error
                raise
        elif not predicate():
            raise AssertionError(description)

    def execute_step(self, step, stack):
        cmd, args, options = step.command, step.args, step.options
        if cmd == "fswatch":
            root = fixture_path(self.fixture.root, args[0])
            log = self.log_path(args[1])
            if log.is_relative_to(root):
                raise ValueError("filesystem log must be outside the watched directory")
            watcher = FileChanges(root, log, self.fixture.artifacts / "logs" / args[1])
            watcher.start()
            self.watcher = watcher
        elif cmd == "end":
            self.watcher.close()
            self.watcher = None
        elif cmd == "file":
            path = self.workspace_path(args[0])
            self.fixture.file(path.relative_to(self.fixture.workspace), args[1])
        elif cmd == "sh":
            self.fixture.sh(args[0])
        elif cmd == "settings":
            fixture_path(self.fixture.profile, "User/settings.json")
            self.fixture.settings(args[0])
        elif cmd == "install-extension":
            self.fixture.install_extension(args[0], options.get("timeout", 120))
        elif cmd == "launch":
            if self.closed_session is not None:
                self.closed_session.process_tree.cleanup()
                self.closed_session = None
            self.app = stack.enter_context(self.fixture.launch(
                *(self.workspace_path(name) for name in args),
                cols=options.get("cols", 140), rows=options.get("rows", 40),
                session=options.get("session", False),
                no_workspace=options.get("no-workspace", False),
                shell=options.get("shell", False)))
        elif cmd in {"expect app stopped", "crash"}:
            if cmd == "crash":
                self.app.crash()
            else:
                self.app.wait_for_exit(options.get("timeout", 15))
            self.closed_session = self.app
            try:
                stack.close()
            finally:
                self.app = None
        elif cmd == "expect app suspended":
            self.app.wait_suspended(options.get("timeout", 10))
        elif cmd == "expect app running":
            self.app.wait_running(options.get("timeout", 10))
        elif cmd == "expect process" and self.app is not None:
            present = step.expects_running_process()
            self.app.expect_process(args[0], present, options.get("timeout", 20 if present else 1))
        elif cmd in {"expect process", "expect children stopped"}:
            try:
                tree = self.closed_session.process_tree
                if cmd == "expect children stopped" and step.negated:
                    # After quit the tracked set can only lose live processes.
                    if not tree.running():
                        raise AssertionError("All observed child processes have stopped")
                else:
                    tree.expect_stopped(args[0] if args else None, options.get("timeout", 15))
            except AssertionError:
                self.closed_session.dump()
                raise
        elif cmd == "type":
            self.app.send(*args)
        elif cmd == "resize":
            self.app.resize(*args)
        elif cmd == "click":
            self.wait(step, lambda: step.locator.find(self.app, args[0]) is not None)
            self.app.click(
                *step.locator.find(self.app, args[0]),
                right=options.get("right", False),
                count=options.get("count", 1),
            )
        elif cmd == "hover":
            self.wait(step, lambda: step.locator.find(self.app, args[0]) is not None)
            self.app.hover(*step.locator.find(self.app, args[0]))
        elif cmd == "drag":
            self.wait(step, lambda: step.locator.find(self.app, args[0]) is not None)
            row, col = step.locator.find(self.app, args[0])
            self.app.drag(row, col, col + cell_width(args[0]))
        elif cmd == "scroll":
            self.wait(step, lambda: step.locator.find(self.app, args[0]) is not None)
            row, col = step.locator.find(self.app, args[0])
            self.app.scroll(row, col, args[1], args[2] if len(args) == 3 else 1)
        elif cmd == "remember-row":
            def capture():
                rows = list(Locator(row=args[1]).rows(self.app))
                if not rows:
                    return False
                self.remembered[args[0]] = rows[0][2]
                return True
            self.wait(step, capture)
        elif cmd == "expect-all":
            def all_ready():
                return all(self.predicate(child) for child in step.children)
            details = "\n".join(f"  line {child.line}: {child.source.strip()}" for child in step.children)
            self.wait(step, all_ready, "all assertions:\n" + details)
        elif cmd in ASSERTIONS:
            self.wait(step, lambda: self.predicate(step), default=45 if cmd == "expect extension-host ready" else 20)
        else:
            raise step.error("unsupported command")

    def run(self, steps):
        track_children = any(step.command in {"expect process", "expect children stopped"} for step in steps)
        try:
            with ExitStack() as stack:
                for step in steps:
                    try:
                        if track_children and step.command in {"type", "click", "drag", "scroll"}:
                            self.app.process_tree.observe()
                        self.execute_step(step, stack)
                    except Exception as error:
                        raise step.error(str(error)) from error
                if self.app is not None:
                    try:
                        stack.close()
                    except Exception as error:
                        raise steps[-1].error(f"implicit quit failed: {error}") from error
        finally:
            if self.watcher is not None:
                self.watcher.close()
                self.watcher = None
            self.app = None
            if self.closed_session is not None:
                self.closed_session.process_tree.cleanup()


CASE_DIR = Path(__file__).resolve().parent / "cases"


def run_case(name, fixture):
    Interpreter(fixture).run(parse_script(CASE_DIR / (name + ".e2e")))
