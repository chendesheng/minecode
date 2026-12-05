"""Parse and execute line-oriented installed Minecode E2E scripts."""
from contextlib import ExitStack
from dataclasses import dataclass, field
import json
import math
from pathlib import Path
import re

from wcwidth import wcwidth

from terminal import ENTER, ESC, HOME, END, UP, DOWN, LEFT, RIGHT


class ScriptError(ValueError):
    pass


@dataclass
class Step:
    path: Path
    line: int
    command: str
    source: str
    args: list = field(default_factory=list)
    options: dict = field(default_factory=dict)
    children: list = field(default_factory=list)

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


# Option types and positional arities are checked for the entire script before
# a fixture or terminal is launched.
TIMEOUT = {"timeout": number}
REGION = {"row": row_number, "from-row": integer, "max-col": integer,
          "on-row": str, "exclude-row": str}
SCREEN = {**TIMEOUT, **REGION, "count": lambda value: integer(value, 0)}
SPECS = {
    "file": (2, 2, {}), "settings": (1, 1, {}),
    "launch": (0, None, {"cols": lambda v: integer(v, 1, 65535),
                        "rows": lambda v: integer(v, 1, 65535), "session": None,
                        "no-workspace": None}),
    "install-extension": (1, 1, TIMEOUT),
    "quit": (0, 0, {}), "expect-exit": (0, 0, TIMEOUT),
    "expect-process": (1, 1, TIMEOUT), "expect-no-process": (1, 1, TIMEOUT),
    "type": (1, 1, {}), "press": (1, None, {}),
    "command": (1, 1, {}), "quick-open": (1, 1, {}),
    "expect-pick": (1, 1, TIMEOUT), "click": (1, 1, {**TIMEOUT, **REGION}),
    "resize": (2, 2, {}), "expect": (1, 1, SCREEN),
    "expect-not": (1, 1, {**TIMEOUT, **REGION}),
    "expect-file": (2, 2, TIMEOUT), "expect-host": (0, 0, TIMEOUT),
    "expect-log": (2, None, TIMEOUT), "expect-indent": (2, 2, TIMEOUT),
    "remember-row": (2, 2, TIMEOUT), "expect-same-row": (2, 2, TIMEOUT),
    "expect-all": (0, 0, TIMEOUT), "end": (0, 0, {}),
    "git-init": (0, 0, {}), "git-add": (1, None, {}), "git-commit": (1, 1, {}),
    "expect-git-staged": (0, None, TIMEOUT), "expect-git-status": (1, 1, TIMEOUT),
}
ASSERTIONS = frozenset(name for name in SPECS if name.startswith("expect-")) | {"expect"}
ASSERTIONS -= {"expect-all", "expect-exit", "expect-process", "expect-no-process"}
FIXTURE_ASSERTIONS = {"expect-file", "expect-log", "expect-git-staged", "expect-git-status"}
SETUP = {"install-extension", "file", "settings", "git-init", "git-add", "git-commit"}


def parse_step(path, line, source):
    # Accept tabs as well as spaces between command and argument.
    words = source.strip().split(None, 1)
    command = words[0]
    rest = words[1] if len(words) == 2 else ""
    step = Step(path, line, command, source)
    try:
        if command not in SPECS:
            raise ValueError(f"unknown command {command!r}")
        if command == "settings":
            value = json.loads(rest)
            if not isinstance(value, dict):
                raise ValueError("settings requires a JSON object")
            step.args = [value]
            return step
        minimum, maximum, allowed = SPECS[command]
        args = tokens(rest)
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
            else:
                step.args.append(token.value)
        if len(step.args) < minimum or (maximum is not None and len(step.args) > maximum):
            raise ValueError("wrong number of arguments")
        if "row" in step.options and "from-row" in step.options:
            raise ValueError("--row and --from-row cannot be combined")
        if command in {"file", "expect-file", "expect-log"}:
            path_name(step.args[0])
        if command in {"launch", "git-add", "expect-git-staged"}:
            for arg in step.args:
                path_name(arg)
        if command == "install-extension":
            segment = r"[A-Za-z0-9][A-Za-z0-9-]*"
            version = r"[0-9]+\.[0-9]+\.[0-9]+(?:-[A-Za-z0-9.-]+)?"
            if not re.fullmatch(rf"{segment}\.{segment}(?:@(?:{version}|prerelease))?", step.args[0]):
                raise ValueError("expected publisher.name or publisher.name@version")
        if command == "press":
            step.args = [key_bytes(arg) for arg in step.args]
        if command == "resize":
            step.args = [integer(arg, 1, 65535) for arg in step.args]
        if command in {"remember-row", "expect-same-row"}:
            if not re.fullmatch(r"[A-Za-z_][A-Za-z0-9_-]*", step.args[0]):
                raise ValueError("invalid remembered row name")
            step.args[1] = row_number(step.args[1])
        if command in {"expect-process", "expect-no-process"} and not step.args[0]:
            raise ValueError("process match cannot be empty")
        if command in {"expect", "expect-not", "click", "expect-pick", "expect-indent"} and not all(step.args):
            raise ValueError("screen text cannot be empty")
        return step
    except (ValueError, TypeError) as error:
        raise step.error(str(error)) from error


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
    i = 0
    while i < len(lines):
        source = lines[i].rstrip("\r\n")
        i += 1
        if not source.strip() or source.lstrip().startswith("#"):
            continue
        step = parse_step(path, i, source)
        cmd = step.command
        if cmd == "file":
            # Only an unquoted <<NAME argument starts a heredoc.
            content_token = tokens(source.strip().split(None, 1)[1])[-1]
            if not content_token.quoted and content_token.value.startswith("<<"):
                delimiter = content_token.value[2:]
                if not re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*", delimiter):
                    raise step.error("invalid heredoc delimiter")
                body = []
                while i < len(lines) and lines[i].rstrip("\r\n") != delimiter:
                    body.append(lines[i])
                    i += 1
                if i == len(lines):
                    raise step.error(f"missing heredoc terminator {delimiter}")
                i += 1
                step.args[1] = "".join(body)
        if group is not None:
            if cmd == "end":
                if not group.children:
                    raise group.error("empty expect-all block")
                steps.append(group)
                group = None
                continue
            if cmd not in ASSERTIONS or "timeout" in step.options:
                raise step.error("expect-all accepts only assertions without individual timeouts")
            if cmd == "expect-same-row" and step.args[0] not in remembered:
                raise step.error("unknown remembered row")
            group.children.append(step)
            continue
        if cmd == "end":
            raise step.error("unexpected end")
        if cmd == "launch":
            if active:
                raise step.error("quit the active session before launching again")
            active = True
        elif cmd == "quit":
            if not active:
                raise step.error("no active session")
            active = False
            closed = True
        elif cmd == "expect-exit" or (cmd == "expect-no-process" and not active):
            if active or not closed:
                raise step.error("command requires a session closed by quit")
        elif cmd in SETUP:
            if active:
                raise step.error("fixture setup requires a closed session")
        elif cmd not in FIXTURE_ASSERTIONS and not active:
            raise step.error("command requires an active session")
        if cmd == "remember-row":
            remembered.add(step.args[0])
        if cmd == "expect-same-row" and step.args[0] not in remembered:
            raise step.error("unknown remembered row")
        if cmd == "expect-all":
            group = step
        else:
            steps.append(step)
    if group is not None:
        raise group.error("missing end for expect-all")
    if not any(step.command == "launch" for step in steps):
        raise ScriptError(f"{path}: script must launch Minecode")
    return steps


def fixture_path(base, name):
    path_name(name)
    # Base paths come from the fixture, never from an argument. Resolve the
    # candidate to reject traversal through existing symlinks as well.
    base = Path(base)
    path = (base / name).resolve()
    if not path.is_relative_to(base.absolute()):
        raise ValueError(f"path escapes fixture directory: {name!r}")
    return path


def cell_width(text):
    return sum(max(0, wcwidth(char)) for char in text)


def clip_columns(line, limit):
    if limit is None:
        return line
    width = 0
    for index, char in enumerate(line):
        width += max(0, wcwidth(char))
        if width > limit:
            return line[:index]
    return line


def screen_rows(app, options):
    rows = app.screen.display
    exact = options.get("row")
    if exact == "last":
        exact = len(rows)
    for index, line in enumerate(rows, 1):
        if exact is not None and index != exact:
            continue
        if index < options.get("from-row", 1):
            continue
        if "on-row" in options and options["on-row"] not in line:
            continue
        if "exclude-row" in options and options["exclude-row"] in line:
            continue
        yield index - 1, clip_columns(line, options.get("max-col"))


def locate(app, text, options):
    for row, line in screen_rows(app, options):
        col = line.find(text)
        if col >= 0:
            return row, cell_width(line[:col])
    return None


class Interpreter:
    def __init__(self, fixture):
        self.fixture = fixture
        self.app = None
        self.remembered = {}
        self.closed_session = None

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
        cmd, args, options = step.command, step.args, step.options
        if cmd in {"expect", "expect-not"}:
            rows = list(screen_rows(self.app, options))
            if not rows:
                return False
            count = "\n".join(line for _, line in rows).count(args[0])
            return count == 0 if cmd == "expect-not" else (
                count == options["count"] if "count" in options else count > 0)
        if cmd == "expect-pick":
            return any(args[0] in row for row in self.app.picker_rows())
        if cmd == "expect-file":
            path = self.workspace_path(args[0])
            return path.is_file() and path.read_bytes() == args[1].encode("utf-8")
        if cmd in {"expect-host", "expect-log"}:
            log = self.log_path("main.log" if cmd == "expect-host" else args[0])
            needles = ["startup: extension-host-ready="] if cmd == "expect-host" else args[1:]
            if not log.is_file():
                return False
            text = log.read_text(encoding="utf-8", errors="replace")
            return all(needle in text for needle in needles)
        if cmd == "expect-indent":
            deeper = locate(self.app, args[0], {})
            parent = locate(self.app, args[1], {})
            return deeper is not None and parent is not None and deeper[1] > parent[1]
        if cmd == "expect-same-row":
            rows = list(screen_rows(self.app, {"row": args[1]}))
            return bool(rows) and rows[0][1] == self.remembered[args[0]]
        if cmd == "expect-git-staged":
            return self.git("diff", "--cached", "--name-only").splitlines() == args
        if cmd == "expect-git-status":
            return self.git("status", "--porcelain") == args[0]
        raise step.error("not an assertion")

    def wait(self, step, predicate, description=None, default=20):
        description = description or step.source.strip()
        if self.app is not None:
            self.app.wait(predicate, description, step.options.get("timeout", default))
        elif not predicate():
            raise AssertionError(description)

    def execute_step(self, step, stack):
        cmd, args, options = step.command, step.args, step.options
        if cmd == "file":
            path = self.workspace_path(args[0])
            self.fixture.file(path.relative_to(self.fixture.workspace), args[1])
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
                no_workspace=options.get("no-workspace", False)))
        elif cmd == "quit":
            self.app.process_tree.observe()
            self.closed_session = self.app
            try:
                stack.close()
            finally:
                self.app = None
        elif cmd == "expect-process" or (cmd == "expect-no-process" and self.app is not None):
            present = cmd == "expect-process"
            self.app.expect_process(args[0], present, options.get("timeout", 20 if present else 1))
        elif cmd in {"expect-no-process", "expect-exit"}:
            try:
                self.closed_session.process_tree.expect_stopped(
                    args[0] if args else None, options.get("timeout", 15))
            except AssertionError:
                self.closed_session.dump()
                raise
        elif cmd == "type":
            self.app.send(args[0])
        elif cmd == "press":
            self.app.send(*args)
        elif cmd == "command":
            self.app.command(args[0])
        elif cmd == "quick-open":
            self.app.quick_open(args[0])
        elif cmd == "resize":
            self.app.resize(*args)
        elif cmd == "click":
            self.wait(step, lambda: locate(self.app, args[0], options) is not None)
            self.app.click(*locate(self.app, args[0], options))
        elif cmd == "remember-row":
            def capture():
                rows = list(screen_rows(self.app, {"row": args[1]}))
                if not rows:
                    return False
                self.remembered[args[0]] = rows[0][1]
                return True
            self.wait(step, capture)
        elif cmd == "git-init":
            self.git("init", "-q")
        elif cmd == "git-add":
            self.git("add", "--", *(self.workspace_path(arg).relative_to(self.fixture.workspace).as_posix()
                                  for arg in args))
        elif cmd == "git-commit":
            self.git("-c", "user.name=E2E Fixture", "-c", "user.email=e2e@example.invalid",
                     "commit", "-qm", args[0])
        elif cmd == "expect-all":
            def all_ready():
                return all(self.predicate(child) for child in step.children)
            details = "\n".join(f"  line {child.line}: {child.source.strip()}" for child in step.children)
            self.wait(step, all_ready, "all assertions:\n" + details)
        elif cmd in ASSERTIONS:
            self.wait(step, lambda: self.predicate(step), default=45 if cmd == "expect-host" else 20)
        else:
            raise step.error("unsupported command")

    def run(self, steps):
        try:
            with ExitStack() as stack:
                for step in steps:
                    try:
                        self.execute_step(step, stack)
                    except Exception as error:
                        raise step.error(str(error)) from error
                if self.app is not None:
                    try:
                        stack.close()
                    except Exception as error:
                        raise steps[-1].error(f"implicit quit failed: {error}") from error
        finally:
            self.app = None
            if self.closed_session is not None:
                self.closed_session.process_tree.cleanup()


CASE_DIR = Path(__file__).resolve().parent / "cases"


def run_case(name, fixture):
    Interpreter(fixture).run(parse_script(CASE_DIR / (name + ".e2e")))
