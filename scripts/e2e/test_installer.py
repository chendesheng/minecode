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

    def make_prerelease(self, sha, created, published, *, complete=True,
                        prerelease=True, draft=False, asset_sha=None):
        tag = "main-" + sha
        package = "minecode-1.2.3-g" + (asset_sha or sha)[:12] + "-macos-arm64"
        archive = package + ".tar.gz"
        metadata = {
            "tag_name": tag, "prerelease": prerelease, "draft": draft,
            "created_at": created, "published_at": published,
            "assets": [{"name": archive, "state": "uploaded"}],
        }
        if complete:
            metadata["assets"].append({"name": archive + ".sha256", "state": "uploaded"})
        return metadata, package

    def prerelease_fixture(self, pages, package):
        assets = self.root / "prerelease-assets"
        assets.mkdir()
        for number, releases in enumerate(pages, 1):
            (assets / f"releases-{number}.json").write_text(json.dumps(releases))
        self.env["FIXTURE_PAGES"] = str(len(pages))
        self.env["FIXTURE_ASSETS"] = str(assets)
        if package:
            stage = assets / package
            (stage / "bin").mkdir(parents=True)
            (stage / "share/minecode/extensions").mkdir(parents=True)
            executable = stage / "bin/minecode"
            executable.write_text("#!/bin/sh\necho prerelease\n")
            executable.chmod(0o700)
            archive = assets / (package + ".tar.gz")
            with tarfile.open(archive, "w:gz") as tar:
                tar.add(stage, arcname=package)
            archive.with_name(archive.name + ".sha256").write_text(
                f"{hashlib.sha256(archive.read_bytes()).hexdigest()}  {archive.name}\n")
        self.script("curl", """
        headers=''
        output=''
        url=''
        while [ "$#" -gt 0 ]; do
            case "$1" in
                -D) headers=$2; shift 2 ;;
                -o) output=$2; shift 2 ;;
                https://*) url=$1; shift ;;
                *) shift ;;
            esac
        done
        case "$url" in
            *api.github.com/repos/chendesheng/minecode/releases?*)
                page=${url##*=}
                cp "$FIXTURE_ASSETS/releases-$page.json" "$output"
                : > "$headers"
                if [ "$page" -lt "$FIXTURE_PAGES" ]; then
                    printf 'Link: <https://api.github.com/repos/chendesheng/minecode/releases?page=%s>; rel="next"\n' "$((page + 1))" > "$headers"
                fi
                ;;
            *releases/download/main-*) cp "$FIXTURE_ASSETS/$output" "$output" ;;
            *) echo "Unexpected request: $url" >&2; exit 1 ;;
        esac
        """)

    def test_prerelease_selects_newest_complete_main_commit_across_pages(self):
        older, _ = self.make_prerelease("a" * 40, "2026-01-01T00:00:00Z",
                                         "2026-01-07T00:00:00Z")
        selected, package = self.make_prerelease("b" * 40, "2026-01-02T00:00:00Z",
                                                 "2026-01-03T00:00:00Z")
        partial, _ = self.make_prerelease("c" * 40, "2026-01-04T00:00:00Z",
                                           "2026-01-04T00:00:00Z", complete=False)
        draft, _ = self.make_prerelease("d" * 40, "2026-01-05T00:00:00Z",
                                         "2026-01-05T00:00:00Z", draft=True)
        wrong_commit, _ = self.make_prerelease("e" * 40, "2026-01-06T00:00:00Z",
                                                "2026-01-06T00:00:00Z", asset_sha="f" * 40)
        stable, _ = self.make_prerelease("1" * 40, "2026-01-08T00:00:00Z",
                                          "2026-01-08T00:00:00Z", prerelease=False)
        self.prerelease_fixture([[older, partial, draft, wrong_commit, stable], [selected]], package)
        prefix = self.root / "prerelease install"
        self.install("--prerelease", "--output-dir", str(prefix))
        self.assertEqual(self.launch(prefix), "prerelease")
        self.assertEqual((prefix / "bin/minecode").resolve(),
                         prefix.resolve() / "opt/minecode" / package / "bin/minecode")
        self.install("--prerelease", "--output-dir", str(prefix))
        self.assertEqual(self.launch(prefix), "prerelease")
        self.assertFalse((self.home / ".local").exists())

    def test_prerelease_python_fallback(self):
        # Run with a deliberately restricted fixture PATH without jq.
        for command in ("sh", "mkdir", "mktemp", "grep", "cut", "cp",
                        "sha256sum", "shasum", "tar", "ln", "mv", "rm",
                        "rmdir", "readlink", "sed", "chmod", "gzip", "perl"):
            path = shutil.which(command)
            if path is not None:
                (self.bin / command).symlink_to(path)
        (self.bin / "python3").symlink_to(sys.executable)
        self.env["PATH"] = str(self.bin)
        selected, package = self.make_prerelease("b" * 40, "2026-01-02T00:00:00Z",
                                                 "2026-01-03T00:00:00Z")
        self.prerelease_fixture([[selected]], package)
        prefix = self.root / "python prerelease"
        self.install("--prerelease", "--output-dir", str(prefix))
        self.assertEqual(self.launch(prefix), "prerelease")

    def test_prerelease_missing_and_conflicting_modes(self):
        for args in (("--local", "--prerelease"), ("--prerelease", "--local"),
                     ("--prerelease", "--prerelease")):
            with self.subTest(args=args):
                self.install(*args, success=False)
        partial, _ = self.make_prerelease("a" * 40, "2026-01-01T00:00:00Z",
                                            "2026-01-01T00:00:00Z", complete=False)
        self.prerelease_fixture([[partial]], None)
        result = self.install("--prerelease", success=False)
        self.assertIn("No complete published main-branch prerelease", result.stderr)
        self.assertFalse((self.home / ".local/bin/minecode").exists())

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
