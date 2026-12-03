"""Installer option and launcher regressions with a disposable fake build."""
import hashlib
import os
from pathlib import Path
import subprocess
import tarfile
import tempfile
import unittest

INSTALLER = Path(__file__).resolve().parents[2] / "scripts/install.sh"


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
        for directory in ("src", "vscode/src/vs", "vscode-textmate",
                          "third_party/oniguruma/src", "ui/third_party/libwcwidth"):
            (self.repo / directory).mkdir(parents=True)
        for file in ("build.zig", "src/main.zig", "vscode-textmate/package.json"):
            (self.repo / file).touch()
        self.env = dict(os.environ, HOME=str(self.home),
                        PATH=str(self.bin) + os.pathsep + os.environ["PATH"],
                        FIXTURE_TARGET="Darwin", FIXTURE_ARCH="arm64",
                        FIXTURE_EXECUTABLE="minecode", FIXTURE_VERSION="first")
        self.script("uname", """case "$1" in
          -s) echo "$FIXTURE_TARGET" ;;
          -m) echo "$FIXTURE_ARCH" ;;
          *) exit 1 ;;
        esac
        """)
        self.script("zig", """[ "$*" = "build -Doptimize=ReleaseFast" ]
        mkdir -p zig-out/bin zig-out/share/minecode/extensions zig-out/lib/minecode
        printf '#!/bin/sh\\nprintf "%%s\\\\n" "%s"\\n' "$FIXTURE_VERSION" > "zig-out/bin/$FIXTURE_EXECUTABLE"
        chmod +x "zig-out/bin/$FIXTURE_EXECUTABLE"
        touch zig-out/lib/minecode/extensionHost.mjs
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

    def test_relative_custom_dir_reinstall_and_default_isolation(self):
        prefix = self.repo / "install with spaces"
        self.install("--local", "--output-dir", prefix.name)
        self.assertEqual(self.launch(prefix), "first")
        self.assertFalse((self.home / ".local").exists())
        package = prefix / "opt/minecode/minecode-local-macos-arm64"
        self.assertTrue((package / "lib/minecode/extensionHost.mjs").exists())
        self.assertEqual((prefix / "bin/minecode").resolve(), package.resolve() / "bin/minecode")
        self.env["FIXTURE_VERSION"] = "second"
        self.install("--output-dir", str(prefix), "--local")
        self.assertEqual(self.launch(prefix), "second")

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

    def test_download_mode_uses_custom_prefix(self):
        prefix = self.root / "download install"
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
        case "$*" in
          *releases/latest) echo 'https://github.com/chendesheng/minecode/releases/tag/v1.2.3' ;;
          *)
            while [ "$1" != "-o" ]; do shift; done
            shift
            cp "$FIXTURE_ASSETS/$1" "$1" ;;
        esac
        """)
        self.install("--output-dir", str(prefix))
        self.assertEqual(self.launch(prefix), "release")
        self.install("--output-dir", str(prefix))
        self.assertEqual(self.launch(prefix), "release")
        self.assertFalse((self.home / ".local").exists())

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
