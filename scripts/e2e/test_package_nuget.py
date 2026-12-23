"""Package the whole Windows Minecode app as a .NET tool and verify the packages."""

import hashlib
import os
from pathlib import Path
import shutil
import struct
import subprocess
import sys
import tempfile
import unittest
import zipfile

REPO = Path(__file__).resolve().parents[2]
PACKAGER = REPO / "scripts/package-nuget.py"
VERIFIER = REPO / "scripts/verify-nuget.py"
VERSION = "1.2.3"


def fake_pe(machine=0x8664):
    """A minimal PE header with the requested machine type."""
    data = bytearray(512)
    data[:2] = b"MZ"
    struct.pack_into("<I", data, 0x3C, 0x80)
    data[0x80:0x84] = b"PE\0\0"
    struct.pack_into("<H", data, 0x84, machine)
    return bytes(data)


class PackerTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.app = self.root / f"minecode-{VERSION}-windows-x86_64"
        self.make_app(self.app)
        self.out = self.root / "nuget"

    def make_app(self, app, *, version=VERSION, product_version=None):
        for directory in (
            "bin",
            "share/minecode/extensions/typescript-basics/syntaxes",
            "lib/minecode/extensions/theme-defaults",
            "lib/minecode/node_modules/node-pty/prebuilds/win32-x64",
            "licenses",
        ):
            (app / directory).mkdir(parents=True, exist_ok=True)
        (app / "bin/minecode.exe").write_bytes(fake_pe())
        (app / "share/minecode/extensions/typescript-basics/syntaxes/TypeScript.tmLanguage.json").write_text("{}")
        (app / "lib/minecode/extensionHost.mjs").write_text("console.log('host')\n")
        (app / "lib/minecode/product.json").write_text('{"name":"minecode"}\n')
        (app / "lib/minecode/extensions/theme-defaults/package.json").write_text("{}\n")
        (app / "lib/minecode/node_modules/node-pty/package.json").write_text("{}\n")
        (app / "lib/minecode/node_modules/node-pty/prebuilds/win32-x64/pty.prebuild.node").write_bytes(b"native")
        (app / "licenses/MIT.txt").write_text("MIT\n")
        (app / "README.md").write_text("# Minecode\n")
        (app / "THIRD_PARTY_NOTICES.md").write_text("notices\n")
        (app / "VERSION").write_text((product_version or f"{version}+gabcdef123456") + "\n")

    def make_zip(self, name=None, *, checksum=None):
        archive = self.root / (name or f"minecode-{VERSION}-windows-x86_64.zip")
        with zipfile.ZipFile(archive, "w", zipfile.ZIP_DEFLATED) as zf:
            for path in sorted(self.app.rglob("*")):
                if path.is_file():
                    zf.write(path, f"{self.app.name}/{path.relative_to(self.app).as_posix()}")
        if checksum is not None:
            archive.with_name(archive.name + ".sha256").write_text(
                f"{checksum}  {archive.name}\n"
            )
        return archive

    def pack(self, input_path, version=VERSION, out=None, success=True):
        result = subprocess.run(
            [
                sys.executable,
                str(PACKAGER),
                str(input_path),
                "--version",
                version,
                "--out",
                str(out or self.out),
            ],
            cwd=REPO,
            capture_output=True,
            text=True,
        )
        self.assertEqual(result.returncode == 0, success, result.stdout + result.stderr)
        return result

    def pointer(self):
        return self.out / f"minecode.{VERSION}.nupkg"

    def rid(self):
        return self.out / f"minecode.win-x64.{VERSION}.nupkg"

    def test_packages_whole_app_as_pointer_and_rid_package(self):
        self.pack(self.make_zip())
        self.assertEqual(sorted(p.name for p in self.out.iterdir()), [
            f"minecode.{VERSION}.nupkg",
            f"minecode.win-x64.{VERSION}.nupkg",
        ])

        with zipfile.ZipFile(self.pointer()) as zf:
            self.assertEqual(set(zf.namelist()), {
                "[Content_Types].xml",
                "_rels/.rels",
                "minecode.nuspec",
                "tools/net10.0/any/DotnetToolSettings.xml",
                "README.md",
            })
            settings = zf.read("tools/net10.0/any/DotnetToolSettings.xml").decode()
            self.assertIn('<DotNetCliTool Version="2">', settings)
            self.assertIn('<Command Name="minecode" />', settings)
            self.assertIn(
                '<RuntimeIdentifierPackage RuntimeIdentifier="win-x64" Id="minecode.win-x64" />',
                settings,
            )
            nuspec = zf.read("minecode.nuspec").decode()
            self.assertIn('<packageType name="DotnetTool" />', nuspec)
            self.assertIn("<licenseUrl>https://licenses.nuget.org/MIT</licenseUrl>", nuspec)
            self.assertIn("<readme>README.md</readme>", nuspec)

        prefix = "tools/any/win-x64/"
        with zipfile.ZipFile(self.rid()) as zf:
            names = set(zf.namelist())
            self.assertIn(prefix + "DotnetToolSettings.xml", names)
            settings = zf.read(prefix + "DotnetToolSettings.xml").decode()
            self.assertIn(
                '<Command Name="minecode" EntryPoint="bin/minecode.exe" Runner="executable" />',
                settings,
            )
            nuspec = zf.read("minecode.win-x64.nuspec").decode()
            self.assertIn('<packageType name="DotnetToolRidPackage" />', nuspec)
            for path in self.app.rglob("*"):
                if path.is_file():
                    arc = prefix + path.relative_to(self.app).as_posix()
                    self.assertIn(arc, names)
                    self.assertEqual(zf.read(arc), path.read_bytes())
            exe = zf.getinfo(prefix + "bin/minecode.exe")
            self.assertTrue(exe.external_attr >> 16 & 0o111)
            readme = zf.getinfo(prefix + "README.md")
            self.assertFalse(readme.external_attr >> 16 & 0o111)

    def test_pack_from_directory_and_rebuild_is_deterministic(self):
        first_out = self.root / "first"
        second_out = self.root / "second"
        self.pack(self.app, out=first_out)
        self.pack(self.app, out=second_out)
        for name in ("minecode.1.2.3.nupkg", "minecode.win-x64.1.2.3.nupkg"):
            first = hashlib.sha256((first_out / name).read_bytes()).hexdigest()
            second = hashlib.sha256((second_out / name).read_bytes()).hexdigest()
            self.assertEqual(first, second, name)

    def test_accepts_matching_checksum_and_rejects_mismatch(self):
        archive = self.make_zip()
        digest = hashlib.sha256(archive.read_bytes()).hexdigest()
        archive.with_name(archive.name + ".sha256").write_text(
            f"{digest}  {archive.name}\n"
        )
        self.pack(archive)
        bad = self.make_zip(name=f"minecode-{VERSION}-windows-x86_64.zip", checksum="0" * 64)
        result = self.pack(bad, out=self.root / "bad", success=False)
        self.assertIn("checksum mismatch", result.stderr)

    def test_rejects_wrong_layout_and_version(self):
        missing_host = self.root / "missing-host"
        shutil.copytree(self.app, missing_host)
        (missing_host / "lib/minecode/extensionHost.mjs").unlink()
        result = self.pack(missing_host, out=self.root / "a", success=False)
        self.assertIn("extensionHost.mjs", result.stderr)

        mismatch = self.root / "mismatch"
        shutil.copytree(self.app, mismatch)
        (mismatch / "VERSION").write_text("9.9.9+g000000000000\n")
        result = self.pack(mismatch, out=self.root / "b", success=False)
        self.assertIn("does not match package version", result.stderr)

        wrong_arch = self.root / "wrong-arch"
        shutil.copytree(self.app, wrong_arch)
        (wrong_arch / "bin/minecode.exe").write_bytes(fake_pe(0xAA64))
        result = self.pack(wrong_arch, out=self.root / "c", success=False)
        self.assertIn("expected x64", result.stderr)

        good_zip = self.make_zip()
        result = self.pack(good_zip, version="2.0.0", out=self.root / "d", success=False)
        self.assertIn("archive name has version", result.stderr)

    def test_rejects_unsafe_archive_paths(self):
        archive = self.root / f"minecode-{VERSION}-windows-x86_64.zip"
        with zipfile.ZipFile(archive, "w") as zf:
            zf.writestr("../escape.txt", "bad")
        result = self.pack(archive, out=self.root / "unsafe", success=False)
        self.assertIn("unsafe archive path", result.stderr)
        self.assertFalse((self.root / "escape.txt").exists())

    def test_verifier_accepts_packages_and_reports_tampering(self):
        self.pack(self.app)
        result = subprocess.run(
            [
                sys.executable,
                str(VERIFIER),
                "--version",
                VERSION,
                "--packages",
                str(self.out),
            ],
            cwd=REPO,
            capture_output=True,
            text=True,
        )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

        tampered = self.root / "tampered"
        shutil.copytree(self.out, tampered)
        with zipfile.ZipFile(tampered / f"minecode.win-x64.{VERSION}.nupkg") as zin:
            entries = [(info, zin.read(info.filename)) for info in zin.infolist()]
        path = tampered / f"minecode.win-x64.{VERSION}.nupkg"
        with zipfile.ZipFile(path, "w") as zout:
            for info, data in entries:
                if not info.filename.endswith("lib/minecode/extensionHost.mjs"):
                    zout.writestr(info, data)
        result = subprocess.run(
            [
                sys.executable,
                str(VERIFIER),
                "--version",
                VERSION,
                "--packages",
                str(tampered),
            ],
            cwd=REPO,
            capture_output=True,
            text=True,
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("extensionHost.mjs", result.stderr)


if __name__ == "__main__":
    unittest.main()
