"""Installer option and launcher regressions with a disposable fake build."""
import hashlib
import json
import os
import shutil
import sys
from pathlib import Path
import subprocess
import tarfile
import tempfile
import unittest

INSTALLER = Path(__file__).resolve().parents[2] / "scripts/install.sh"


@unittest.skipUnless(os.name == "posix", "POSIX installer script")
class InstallerTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.repo = self.root / "checkout"
        self.home = self.root / "home"
        self.bin = self.root / "bin"
        for directory in (self.repo, self.home, self.bin):
            directory.mkdir()
        for directory in ("src", "vscode/src/vs",
                          "third_party/oniguruma/src", "ui/third_party/libwcwidth"):
            (self.repo / directory).mkdir(parents=True)
        for file in ("build.zig", "src/main.zig"):
            (self.repo / file).touch()
        self.env = dict(os.environ, HOME=str(self.home),
                        PATH=str(self.bin) + os.pathsep + os.environ["PATH"],
                        FIXTURE_TARGET="Darwin", FIXTURE_ARCH="arm64",
                        FIXTURE_EXECUTABLE="minecode", FIXTURE_VERSION="first")
        self.env.pop("MINECODE_GITHUB_TOKEN", None)
        self.curl_log = self.root / "curl.log"
        self.env["FIXTURE_CURL_LOG"] = str(self.curl_log)
        self.script("uname", """case "$1" in
          -s) echo "$FIXTURE_TARGET" ;;
          -m) echo "$FIXTURE_ARCH" ;;
          *) exit 1 ;;
        esac
        """)
        self.script("zig", """[ "$1 $2" = "build install" ]
        shift 2
        if [ "${1:-}" = host ]; then with_host=yes; shift; else with_host=no; fi
        [ "$1 $2 $3" = "-Doptimize=ReleaseFast -Dstrip=${FIXTURE_STRIP:-true} --prefix" ]
        prefix=$4
        mkdir -p "$prefix/bin" "$prefix/share/minecode/extensions"
        if [ "$with_host" = yes ]; then
            mkdir -p "$prefix/lib/minecode"
            touch "$prefix/lib/minecode/extensionHost.mjs"
        fi
        printf '#!/bin/sh\\nprintf "%%s\\\\n" "%s"\\n' "$FIXTURE_VERSION" > "$prefix/bin/$FIXTURE_EXECUTABLE"
        chmod +x "$prefix/bin/$FIXTURE_EXECUTABLE"
        """)
        self.script("curl", """echo 'https://github.com/chendesheng/minecode/releases/tag/v1.2.3'""")

    def script(self, name, content):
        path = self.bin / name
        path.write_text("#!/bin/sh\nset -eu\n" + content + "\n")
        path.chmod(0o700)

    def install(self, *args, success=True):
        result = subprocess.run(["sh", INSTALLER, *args], cwd=self.repo, env=self.env,
                                capture_output=True, text=True)
        self.assertEqual(result.returncode == 0, success, result.stdout + result.stderr)
        return result

    def launch(self, prefix):
        return subprocess.check_output([prefix / "bin/minecode"], cwd=self.root,
                                       env=self.env, text=True).strip()

    def restricted_path(self, *, extra=(), python=True):
        """PATH with only the listed tools, so the fallbacks run."""
        restricted = self.root / "restricted-bin"
        restricted.mkdir(exist_ok=True)
        for command in ("sh", "dirname", "mkdir", "mktemp", "grep", "cut",
                        "cp", "sha256sum", "shasum", "tar", "ln", "mv",
                        "rm", "rmdir", "readlink", "sed", "chmod", "gzip",
                        "perl") + tuple(extra):
            path = shutil.which(command)
            if path is not None:
                (restricted / command).symlink_to(path)
        if python:
            (restricted / "python3").symlink_to(sys.executable)
        self.env["PATH"] = str(self.bin) + os.pathsep + str(restricted)
        return restricted

    def test_relative_custom_dir_reinstall_and_default_isolation(self):
        prefix = self.repo / "install with spaces"
        stale = self.repo / "zig-out/lib/minecode"
        (stale / "node_modules/typescript").mkdir(parents=True)
        (stale / "extensionHost.mjs").touch()
        self.install("--local", "--output-dir", prefix.name)
        self.assertEqual(self.launch(prefix), "first")
        self.assertFalse((self.home / ".local").exists())
        package = prefix / "opt/minecode/minecode-local-macos-arm64"
        self.assertTrue((package / "lib/minecode/extensionHost.mjs").exists())
        self.assertFalse((package / "lib/minecode/node_modules/typescript").exists())
        self.assertEqual((prefix / "bin/minecode").resolve(), package.resolve() / "bin/minecode")
        self.env["FIXTURE_VERSION"] = "second"
        self.install("--output-dir", str(prefix), "--local")
        self.assertEqual(self.launch(prefix), "second")

    def test_local_debug_info(self):
        self.env["FIXTURE_STRIP"] = "false"
        self.install("--local", "--debug-info")
        self.assertEqual(self.launch(self.home / ".local"), "first")

    def test_debug_info_requires_local(self):
        for args in (("--debug-info",), ("--prerelease", "--debug-info")):
            with self.subTest(args=args):
                result = self.install(*args, success=False)
                self.assertIn("--debug-info requires --local", result.stderr)

    def test_default_and_foreign_launcher(self):
        self.install("--local")
        self.assertEqual(self.launch(self.home / ".local"), "first")
        prefix = self.root / "foreign"
        (prefix / "bin").mkdir(parents=True)
        launcher = prefix / "bin/minecode"
        launcher.write_text("not owned by Minecode")
        self.install("--local", "--output-dir", str(prefix), success=False)
        self.assertEqual(launcher.read_text(), "not owned by Minecode")

    def test_missing_and_duplicate_output_dir(self):
        for args in (("--output-dir",), ("--output-dir", ""), ("--output-dir", "--local"),
                     ("--output-dir", "a", "--output-dir", "b")):
            with self.subTest(args=args):
                self.install(*args, success=False)

    def stable_fixture(self):
        assets = self.root / "release-assets"
        assets.mkdir()
        package = assets / "minecode-1.2.3-macos-arm64"
        (package / "bin").mkdir(parents=True)
        (package / "share/minecode/extensions").mkdir(parents=True)
        executable = package / "bin/minecode"
        executable.write_text("#!/bin/sh\necho release\n")
        executable.chmod(0o700)
        archive = assets / (package.name + ".tar.gz")
        with tarfile.open(archive, "w:gz") as tar:
            tar.add(package, arcname=package.name)
        archive.with_name(archive.name + ".sha256").write_text(
            f"{hashlib.sha256(archive.read_bytes()).hexdigest()}  {archive.name}\n")
        self.env["FIXTURE_ASSETS"] = str(assets)
        self.script("curl", """
        printf '%s\\n' "$*" >> "$FIXTURE_CURL_LOG"
        case "$*" in
          *releases/latest) echo 'https://github.com/chendesheng/minecode/releases/tag/v1.2.3' ;;
          *)
            while [ "$1" != "-o" ]; do shift; done
            shift
            cp "$FIXTURE_ASSETS/$1" "$1" ;;
        esac
        """)

    def test_download_mode_uses_custom_prefix(self):
        self.stable_fixture()
        prefix = self.root / "download install"
        result = self.install("--output-dir", str(prefix))
        self.assertIn("Downloading minecode-1.2.3-macos-arm64.tar.gz", result.stderr)
        self.assertIn("Verifying checksum", result.stderr)
        self.assertIn("Extracting", result.stderr)
        self.assertIn("Installing launcher", result.stderr)
        requests = self.curl_log.read_text().splitlines()
        self.assertEqual(len(requests), 3)
        self.assertNotIn("--progress-bar", "\n".join(requests))
        self.assertIn("-fLSs", requests[1])
        self.assertEqual(self.launch(prefix), "release")
        result = self.install("--output-dir", str(prefix))
        self.assertIn("Reusing installed package", result.stderr)
        self.assertNotIn("Downloading", result.stderr)
        self.assertEqual(len(self.curl_log.read_text().splitlines()), 4)
        self.assertEqual(self.launch(prefix), "release")
        self.assertFalse((self.home / ".local").exists())

    def make_prerelease(self, sha, *, complete=True, prerelease=True, draft=False,
                        asset_sha=None, tag="nightly", target="macos-arm64",
                        extension="tar.gz", archive_state="uploaded",
                        checksum_state="uploaded",
                        published_at="2026-01-01T00:00:00Z"):
        package = "minecode-1.2.3-g" + (asset_sha or sha)[:12] + "-" + target
        archive = package + "." + extension
        assets = [{"name": archive, "state": archive_state,
                   "uploader": {"login": "github-actions[bot]", "id": 1}}]
        if complete:
            assets.append({"name": archive + ".sha256",
                           "state": checksum_state})
        # Release notes are JSON strings in the API response. Text that looks
        # like metadata must not be treated as fields by the fallback scanner.
        body = ('Development notes {"assets": ['
                '{"name": "minecode-9.9.9-g' + sha[:12] + '-' + target + '.' + extension + '", "state": "uploaded"},'
                '{"name": "minecode-9.9.9-g' + sha[:12] + '-' + target + '.' + extension + '.sha256", "state": "uploaded"}'
                ']}')
        metadata = {
            "assets": assets,
            "tag_name": tag, "name": "Main build " + sha,
            "prerelease": prerelease, "draft": draft,
            "published_at": published_at, "body": body,
            "author": {"login": "github-actions[bot]"},
        }
        return metadata, package

    def prerelease_fixture(self, release, package, *, target="macos-arm64",
                           extension="tar.gz", executable_name="minecode",
                           indent=2):
        assets = self.root / "prerelease-assets"
        assets.mkdir(exist_ok=True)
        (assets / "nightly.json").write_text(json.dumps(release, indent=indent))
        self.env["FIXTURE_ASSETS"] = str(assets)
        if package:
            stage = assets / package
            (stage / "bin").mkdir(parents=True, exist_ok=True)
            (stage / "share/minecode/extensions").mkdir(parents=True, exist_ok=True)
            executable = stage / "bin" / executable_name
            executable.write_text("#!/bin/sh\necho prerelease\n")
            executable.chmod(0o700)
            archive = assets / (package + "." + extension)
            if extension == "zip":
                import zipfile
                # Zip stores no directory entries; keep the otherwise empty
                # extensions directory in the archive.
                (stage / "share/minecode/extensions/.keep").write_text("")
                with zipfile.ZipFile(archive, "w") as zipped:
                    for directory in (stage / "bin", stage / "share/minecode/extensions"):
                        for file in directory.rglob("*"):
                            if file.is_file():
                                zipped.write(file, arcname=str(Path(package) / file.relative_to(stage)))
            else:
                with tarfile.open(archive, "w:gz") as tar:
                    tar.add(stage, arcname=package)
            archive.with_name(archive.name + ".sha256").write_text(
                f"{hashlib.sha256(archive.read_bytes()).hexdigest()}  {archive.name}\n")
        self.script("curl", """
        printf '%s\\n' "$*" >> "$FIXTURE_CURL_LOG"
        output=''
        url=''
        while [ "$#" -gt 0 ]; do
            case "$1" in
                -o) output=$2; shift 2 ;;
                https://*) url=$1; shift ;;
                *) shift ;;
            esac
        done
        case "$url" in
            *api.github.com/repos/chendesheng/minecode/releases/tags/nightly)
                cp "$FIXTURE_ASSETS/nightly.json" "$output" ;;
            *releases/download/nightly/*) cp "$FIXTURE_ASSETS/$output" "$output" ;;
            *) echo "Unexpected request: $url" >&2; exit 1 ;;
        esac
        """)

    @unittest.skipUnless(os.name == "posix", "requires a pseudo-terminal")
    def test_release_download_progress_on_terminal(self):
        import pty

        for mode in ("stable", "prerelease"):
            with self.subTest(mode=mode):
                if mode == "stable":
                    self.stable_fixture()
                    args = []
                else:
                    selected, package = self.make_prerelease("b" * 40)
                    self.prerelease_fixture(selected, package)
                    args = ["--prerelease"]
                self.curl_log.write_text("")
                prefix = self.root / mode
                # Only stderr is a terminal, as with `curl ... | sh`.
                master, slave = pty.openpty()
                try:
                    result = subprocess.run(
                        ["sh", INSTALLER, *args, "--output-dir", str(prefix)],
                        cwd=self.repo, env=self.env, stdin=subprocess.DEVNULL,
                        stdout=subprocess.PIPE, stderr=slave, text=True, timeout=15)
                    self.assertEqual(result.returncode, 0, result.stdout)
                finally:
                    os.close(slave)
                    os.close(master)
                requests = self.curl_log.read_text().splitlines()
                self.assertEqual(len(requests), 3)
                self.assertNotIn("--progress-bar", requests[0])
                self.assertIn("--progress-bar", requests[1])
                self.assertNotIn("-fLSs", requests[1])
                self.assertTrue(requests[1].endswith(".tar.gz"))
                self.assertNotIn("--progress-bar", requests[2])
                self.assertTrue(requests[2].endswith(".tar.gz.sha256"))
                self.assertEqual(self.launch(prefix), "release" if mode == "stable" else mode)

    def test_prerelease_selects_advertised_commit_during_rollover(self):
        selected, package = self.make_prerelease("b" * 40)
        newer, new_package = self.make_prerelease("c" * 40)
        selected["assets"] += newer["assets"]
        self.prerelease_fixture(selected, package)
        prefix = self.root / "prerelease install"
        self.install("--prerelease", "--output-dir", str(prefix))
        self.assertEqual(self.launch(prefix), "prerelease")
        self.assertEqual((prefix / "bin/minecode").resolve(),
                         prefix.resolve() / "opt/minecode" / package / "bin/minecode")
        self.install("--prerelease", "--output-dir", str(prefix))
        self.assertEqual(self.launch(prefix), "prerelease")

        self.prerelease_fixture(newer, new_package)
        self.install("--prerelease", "--output-dir", str(prefix))
        self.assertEqual((prefix / "bin/minecode").resolve(),
                         prefix.resolve() / "opt/minecode" / new_package / "bin/minecode")
        self.assertFalse((self.home / ".local").exists())

    def test_prerelease_token_only_authenticates_metadata(self):
        selected, package = self.make_prerelease("b" * 40)
        self.prerelease_fixture(selected, package)
        self.env["MINECODE_GITHUB_TOKEN"] = "fixture-token"
        self.install("--prerelease")
        requests = self.curl_log.read_text().splitlines()
        self.assertEqual(len(requests), 3)
        self.assertIn("Authorization: Bearer fixture-token", requests[0])
        self.assertNotIn("fixture-token", "\n".join(requests[1:]))

    def test_prerelease_awk_fallback(self):
        # jq is absent from PATH; the installer must not invoke Python at all.
        restricted = self.restricted_path(extra=("awk",), python=False)
        python_log = self.root / "python.log"
        self.env["PYTHON_LOG"] = str(python_log)
        for name in ("python", "python3"):
            trap = restricted / name
            trap.write_text("#!/bin/sh\n"
                            "printf '%s\\n' \"$0\" >> \"$PYTHON_LOG\"\n"
                            "exit 1\n")
            trap.chmod(0o700)

        for indent in (None, 2):
            with self.subTest(indent=indent):
                selected, package = self.make_prerelease("b" * 40)
                self.prerelease_fixture(selected, package, indent=indent)
                prefix = self.root / f"awk prerelease {indent}"
                self.install("--prerelease", "--output-dir", str(prefix))
                self.assertEqual(self.launch(prefix), "prerelease")

        for options in ({"draft": True}, {"archive_state": "starter"},
                        {"checksum_state": "starter"},
                        {"published_at": None}, {"published_at": ""}):
            with self.subTest(options=options):
                invalid, _ = self.make_prerelease("a" * 40, **options)
                self.prerelease_fixture(invalid, None)
                result = self.install("--prerelease", success=False)
                self.assertIn("No complete published main-branch prerelease",
                              result.stderr)
        self.assertFalse(python_log.exists())

    def test_prerelease_requires_jq_or_awk(self):
        self.restricted_path(python=False)
        selected, _ = self.make_prerelease("b" * 40)
        self.prerelease_fixture(selected, None)
        result = self.install("--prerelease", success=False)
        self.assertIn("requires jq or awk", result.stderr)

    def test_prerelease_missing_and_conflicting_modes(self):
        for args in (("--local", "--prerelease"), ("--prerelease", "--local"),
                     ("--prerelease", "--prerelease")):
            with self.subTest(args=args):
                self.install(*args, success=False)
        for options in ({"complete": False}, {"draft": True}, {"prerelease": False},
                        {"asset_sha": "f" * 40}, {"tag": "main-" + "a" * 40},
                        {"archive_state": "starter"}, {"checksum_state": "starter"},
                        {"published_at": None}, {"published_at": ""}):
            with self.subTest(options=options):
                invalid, _ = self.make_prerelease("a" * 40, **options)
                self.prerelease_fixture(invalid, None)
                result = self.install("--prerelease", success=False)
                self.assertIn("No complete published main-branch prerelease", result.stderr)
                self.assertFalse((self.home / ".local/bin/minecode").exists())

    def test_prerelease_windows_zip_uses_system_tar(self):
        self.env.update(FIXTURE_TARGET="MSYS_NT", FIXTURE_ARCH="x86_64",
                        FIXTURE_EXECUTABLE="minecode.exe",
                        SYSTEMROOT="C:\\Windows")
        self.restricted_path(extra=("awk",))
        log = self.root / "extract.log"
        self.env["FIXTURE_EXTRACT_LOG"] = str(log)
        self.env["FIXTURE_WIN_TAR"] = str(self.bin / "system-tar")
        # A PATH tar.exe may be GNU tar; cygpath resolves the System32 bsdtar
        # and that extractor must be used before PowerShell.
        self.script("cygpath", """printf '%s\\n' "$FIXTURE_WIN_TAR" """)
        self.script("system-tar", """
        printf 'system-tar %s\\n' "$*" >> "$FIXTURE_EXTRACT_LOG"
        [ "$1" = "-xf" ] || exit 2
        python3 - "$2" <<'PYCODE'
import sys, zipfile
zipfile.ZipFile(sys.argv[1]).extractall(".")
PYCODE
        chmod +x "${2%.zip}/bin/$FIXTURE_EXECUTABLE"
        """)
        selected, package = self.make_prerelease(
            "b" * 40, target="windows-x86_64", extension="zip")
        self.prerelease_fixture(selected, package, target="windows-x86_64",
                                extension="zip", executable_name="minecode.exe")
        prefix = self.root / "windows prerelease"
        self.install("--prerelease", "--output-dir", str(prefix))
        self.assertEqual(self.launch(prefix), "prerelease")
        self.assertIn("system-tar", log.read_text())
        self.assertNotIn("powershell", log.read_text())
        self.assertNotIn("unzip", log.read_text())

    def test_prerelease_windows_zip_prefers_powershell(self):
        self.env.update(FIXTURE_TARGET="MSYS_NT", FIXTURE_ARCH="x86_64",
                        FIXTURE_EXECUTABLE="minecode.exe")
        self.env.pop("SYSTEMROOT", None)
        self.restricted_path(extra=("awk",))
        log = self.root / "extract.log"
        self.env["FIXTURE_EXTRACT_LOG"] = str(log)
        # Git Bash resolves tar.exe to GNU tar; Expand-Archive stays the
        # fallback when neither unzip nor the System32 bsdtar is available.
        self.script("powershell.exe", """
        printf 'powershell %s\n' "$*" >> "$FIXTURE_EXTRACT_LOG"
        command=
        while [ "$#" -gt 0 ]; do
            if [ "$1" = "-Command" ]; then shift; command=$1; fi
            shift
        done
        archive=$(printf '%s' "$command" | sed -n "s/.*-LiteralPath '\\([^']*\\)'.*/\\1/p")
        [ -n "$archive" ] || exit 2
        python3 - "$archive" <<'PYCODE'
import sys, zipfile
zipfile.ZipFile(sys.argv[1]).extractall(".")
PYCODE
        chmod +x "${archive%.zip}/bin/$FIXTURE_EXECUTABLE"
        """)
        selected, package = self.make_prerelease(
            "b" * 40, target="windows-x86_64", extension="zip")
        self.prerelease_fixture(selected, package, target="windows-x86_64",
                                extension="zip", executable_name="minecode.exe")
        prefix = self.root / "windows prerelease"
        self.install("--prerelease", "--output-dir", str(prefix))
        self.assertEqual(self.launch(prefix), "prerelease")
        self.assertIn("Expand-Archive", log.read_text())
        self.assertNotIn("system-tar", log.read_text())

    def test_windows_generated_launcher_resolves_custom_prefix(self):
        self.env.update(FIXTURE_TARGET="MINGW64_NT", FIXTURE_ARCH="x86_64",
                        FIXTURE_EXECUTABLE="minecode.exe")
        prefix = self.root / "custom windows installation"
        self.install("--local", "--output-dir", str(prefix))
        self.assertEqual(self.launch(prefix), "first")
        self.env["FIXTURE_VERSION"] = "second"
        self.install("--local", "--output-dir", str(prefix))
        self.assertEqual(self.launch(prefix), "second")


if __name__ == "__main__":
    unittest.main()
