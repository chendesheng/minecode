"""Common installed launcher selection for standalone POSIX smoke scripts."""
import argparse
import os
from pathlib import Path
import sys
import tempfile


def arguments(with_task_dependencies=False):
    parser = argparse.ArgumentParser()
    parser.add_argument("--install-dir", type=Path, required=True,
                        help="Prefix passed to scripts/install.sh --output-dir")
    if with_task_dependencies:
        parser.add_argument("dependencies", nargs="?", type=Path,
                            help="Directory containing grunt, gulp and jake node_modules")
    args = parser.parse_args()
    args.editor = args.install_dir.resolve() / "bin/minecode"
    if not args.editor.is_file():
        parser.error(f"Installed launcher not found: {args.editor}")
    args.package = args.editor.resolve().parent.parent
    if not args.package.is_relative_to(args.install_dir.resolve() / "opt/minecode"):
        parser.error(f"Launcher is not inside the requested installation: {args.editor}")
    return args


def isolated_environment(root, **overrides):
    """Keep standalone scripts independent of the user's profile and credentials."""
    root = Path(root).resolve()
    result = {
        "HOME": str(root), "XDG_CONFIG_HOME": str(root / "config"),
        "XDG_DATA_HOME": str(root / "data"), "XDG_CACHE_HOME": str(root / "cache"),
        "MINECODE_EXTENSIONS": str(root / "extensions"),
        "PATH": os.environ["PATH"], "TERM": "xterm-256color",
        "COLORTERM": "truecolor", "LANG": "en_US.UTF-8",
        "GIT_CONFIG_NOSYSTEM": "1", "GIT_TERMINAL_PROMPT": "0",
    }
    if "TMPDIR" in os.environ:
        result["TMPDIR"] = os.environ["TMPDIR"]
    result.update(overrides)
    return result


def add_e2e_driver():
    sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts/e2e"))


def run_workflow(installation, name, callback):
    from terminal import Fixture

    artifacts = Path(tempfile.mkdtemp(prefix="minecode-smoke-artifacts-"))
    try:
        with tempfile.TemporaryDirectory(prefix="minecode-smoke-") as root:
            callback(Fixture(Path(root).resolve(), installation, artifacts))
    except Exception:
        print(f"{name}: failure artifacts: {artifacts}", file=sys.stderr)
        raise
    artifacts.rmdir()
