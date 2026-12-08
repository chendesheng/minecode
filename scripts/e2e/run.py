#!/usr/bin/env python3
"""Run real installed Minecode workbench workflows on Linux and macOS."""
import argparse
import fnmatch
from pathlib import Path
import tempfile
import time
import traceback

from terminal import Fixture, Installation
from dsl import CASE_DIR, Interpreter, ScriptError, parse_script


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    location = parser.add_mutually_exclusive_group()
    location.add_argument("--package-dir", type=Path, help="Package staged by zig build --prefix")
    location.add_argument("--install-dir", type=Path, help="Prefix passed to install.sh --output-dir")
    parser.add_argument("--test", action="append", default=[], help="Test name or glob (repeatable)")
    parser.add_argument("--artifacts-dir", type=Path)
    parser.add_argument("--list", action="store_true")
    parser.add_argument("--check", action="store_true", help="Validate syntax without launching Minecode")
    parser.add_argument("scripts", nargs="*", type=Path, help="Explicit .e2e scripts (default: discover built-in cases)")
    args = parser.parse_args(argv)
    paths = args.scripts or sorted(CASE_DIR.glob("*.e2e"))
    tests = {}
    for path in paths:
        if path.suffix != ".e2e" or not path.is_file() or path.stem in {".", "..", ""}:
            parser.error(f"Not an E2E script: {path}")
        if path.stem in tests:
            parser.error(f"Duplicate test name: {path.stem}")
        tests[path.stem] = path
    if not tests:
        parser.error("No E2E scripts found")
    unmatched = [pattern for pattern in args.test
                 if not any(fnmatch.fnmatchcase(name, pattern) for name in tests)]
    if unmatched:
        parser.error("No matching tests for: " + ", ".join(unmatched))
    selected = [name for name in tests if not args.test or
                any(fnmatch.fnmatchcase(name, pattern) for pattern in args.test)]
    if args.list:
        print("\n".join(selected))
        return 0
    try:
        # Parse every selected script before starting any application process.
        scripts = {name: parse_script(tests[name]) for name in selected}
    except (ScriptError, OSError) as error:
        parser.error(str(error))
    if args.check:
        print(f"{len(scripts)} scripts validated")
        return 0
    if args.install_dir is None and args.package_dir is None:
        parser.error("--install-dir or --package-dir is required")
    installation = Installation(args.install_dir or args.package_dir, staged=args.package_dir is not None)
    artifacts = args.artifacts_dir or Path(tempfile.mkdtemp(prefix="minecode-e2e-artifacts-"))
    artifacts = artifacts.resolve()
    failures = []
    print(f"Installed launcher: {installation.launcher}", flush=True)
    for name in selected:
        start = time.monotonic()
        try:
            with tempfile.TemporaryDirectory(prefix="minecode-e2e-") as root:
                Interpreter(Fixture(Path(root).resolve(), installation, artifacts / name)).run(scripts[name])
            print(f"PASS {name} ({time.monotonic() - start:.1f}s)", flush=True)
        except Exception:
            failures.append(name)
            print(f"FAIL {name} ({time.monotonic() - start:.1f}s)", flush=True)
            target = artifacts / name
            target.mkdir(parents=True, exist_ok=True)
            (target / "failure.txt").write_text(traceback.format_exc())
            traceback.print_exc()
    print(f"{len(selected) - len(failures)} passed, {len(failures)} failed", flush=True)
    if failures:
        print(f"Failure artifacts: {artifacts}", flush=True)
    elif artifacts.exists() and any(artifacts.iterdir()):
        print(f"Artifacts: {artifacts}", flush=True)
    elif args.artifacts_dir is None:
        artifacts.rmdir()
    return bool(failures)


if __name__ == "__main__":
    raise SystemExit(main())
