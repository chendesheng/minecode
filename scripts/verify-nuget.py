#!/usr/bin/env python3
"""Verify the packaged Minecode .NET tool and optionally smoke-test it on Windows.

Structural verification runs anywhere and checks both packages, their tool
manifests, nuspecs, file layout and the Windows x64 executable header.
`--install` additionally installs the pointer package from the local output
directory on Windows x64 with `dotnet tool install`, then runs both the
generated .cmd shim and the packaged bin/minecode.exe directly.
"""

from __future__ import annotations

import argparse
import os
from pathlib import Path
import platform
import re
import shutil
import struct
import subprocess
import sys
import tempfile
import zipfile
from xml.etree import ElementTree
from xml.sax.saxutils import escape

ROOT = Path(__file__).resolve().parents[1]
PKG_ID = "minecode"
RID = "win-x64"
RID_PKG_ID = f"{PKG_ID}.{RID}"
ENTRY_POINT = "bin/minecode.exe"
NUSPEC_ID = "minecode"
SEMVER_RE = re.compile(
    r"^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)"
    r"(?:-[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?$"
)


class VerificationError(Exception):
    pass


def local_name(tag):
    return tag.rsplit("}", 1)[-1]


def iter_local(node, name):
    for element in node.iter():
        if local_name(element.tag) == name:
            yield element


def one(node, name):
    found = list(iter_local(node, name))
    if len(found) != 1:
        raise VerificationError(f"expected one <{name}> element, found {len(found)}")
    return found[0]


def text(node, name):
    value = one(node, name).text
    if value is None or not value.strip():
        raise VerificationError(f"<{name}> is empty")
    return value.strip()


def parse_xml(data, entry_name):
    try:
        return ElementTree.fromstring(data)
    except ElementTree.ParseError as exc:
        raise VerificationError(f"{entry_name} is not valid XML: {exc}") from exc


def check_nuspec(root, expected_id, version, expected_type):
    metadata = one(root, "metadata")
    if text(metadata, "id") != expected_id:
        raise VerificationError(f"nuspec id is not {expected_id}")
    if text(metadata, "version") != version:
        raise VerificationError(f"nuspec version is not {version}")
    license_element = one(metadata, "license")
    if license_element.text != "MIT" or license_element.attrib.get("type") != "expression":
        raise VerificationError("nuspec license must be the MIT expression")
    if text(metadata, "licenseUrl") != "https://licenses.nuget.org/MIT":
        raise VerificationError("nuspec licenseUrl must point at the MIT expression page")
    if text(metadata, "readme") != "README.md":
        raise VerificationError("nuspec readme must be README.md")
    types = {element.attrib.get("name") for element in iter_local(metadata, "packageType")}
    if expected_type not in types:
        raise VerificationError(f"nuspec package type is missing {expected_type}")


def check_tool_settings(data, entry_name, pointer):
    root = parse_xml(data, entry_name)
    if local_name(root.tag) != "DotNetCliTool" or root.attrib.get("Version") != "2":
        raise VerificationError(f"{entry_name} is not a version 2 tool manifest")
    command = one(root, "Command")
    if command.attrib.get("Name") != PKG_ID:
        raise VerificationError(f"{entry_name} command name is not {PKG_ID}")
    if pointer:
        if "EntryPoint" in command.attrib or "Runner" in command.attrib:
            raise VerificationError(f"{entry_name} pointer command must not have EntryPoint/Runner")
        packages = list(iter_local(root, "RuntimeIdentifierPackage"))
        if len(packages) != 1:
            raise VerificationError(f"{entry_name} must list one runtime identifier package")
        package = packages[0]
        if (
            package.attrib.get("RuntimeIdentifier") != RID
            or package.attrib.get("Id") != RID_PKG_ID
        ):
            raise VerificationError(f"{entry_name} does not map {RID} to {RID_PKG_ID}")
    else:
        if (
            command.attrib.get("EntryPoint") != ENTRY_POINT
            or command.attrib.get("Runner") != "executable"
        ):
            raise VerificationError(
                f"{entry_name} must run {ENTRY_POINT} with Runner=executable"
            )


def pe_problem(data):
    if len(data) < 0x40 or data[:2] != b"MZ":
        return "missing MZ header"
    pe_offset = struct.unpack_from("<I", data, 0x3C)[0]
    if pe_offset + 6 > len(data) or data[pe_offset : pe_offset + 4] != b"PE\0\0":
        return "missing PE signature"
    machine = struct.unpack_from("<H", data, pe_offset + 4)[0]
    if machine != 0x8664:
        return f"PE machine is 0x{machine:04x}, expected x64 (0x8664)"
    return None


def open_package(path):
    try:
        zf = zipfile.ZipFile(path)
    except zipfile.BadZipFile as exc:
        raise VerificationError(f"{path.name} is not a valid zip: {exc}") from exc
    if zf.testzip() is not None:
        zf.close()
        raise VerificationError(f"{path.name} is corrupt")
    names = zf.namelist()
    if len(names) != len(set(names)):
        zf.close()
        raise VerificationError(f"{path.name} contains duplicate entries")
    return zf, names


def verify_packages(packages_dir, version):
    if not SEMVER_RE.fullmatch(version):
        raise VerificationError(f"invalid package version: {version}")
    packages_dir = packages_dir.resolve()
    pointer_path = packages_dir / f"{PKG_ID}.{version}.nupkg"
    rid_path = packages_dir / f"{RID_PKG_ID}.{version}.nupkg"
    actual = sorted(path.name for path in packages_dir.glob("*.nupkg"))
    expected = sorted([pointer_path.name, rid_path.name])
    if actual != expected:
        raise VerificationError(
            f"expected packages {expected} in {packages_dir}, found {actual}"
        )

    zf, names = open_package(pointer_path)
    try:
        required = {
            "[Content_Types].xml",
            "_rels/.rels",
            f"{PKG_ID}.nuspec",
            f"tools/net10.0/any/DotnetToolSettings.xml",
            "README.md",
        }
        if set(names) != required:
            raise VerificationError(
                f"unexpected pointer package entries: {sorted(set(names) - required)}"
            )
        check_nuspec(
            parse_xml(zf.read(f"{PKG_ID}.nuspec"), f"{PKG_ID}.nuspec"),
            PKG_ID,
            version,
            "DotnetTool",
        )
        check_tool_settings(
            zf.read("tools/net10.0/any/DotnetToolSettings.xml"),
            "tools/net10.0/any/DotnetToolSettings.xml",
            pointer=True,
        )
    finally:
        zf.close()

    zf, names = open_package(rid_path)
    try:
        prefix = f"tools/any/{RID}/"
        root_allowed = {
            "[Content_Types].xml",
            "_rels/.rels",
            f"{RID_PKG_ID}.nuspec",
            "README.md",
        }
        for name in names:
            if name in root_allowed or name.startswith(prefix):
                continue
            raise VerificationError(f"unexpected RID package entry: {name}")
        check_nuspec(
            parse_xml(zf.read(f"{RID_PKG_ID}.nuspec"), f"{RID_PKG_ID}.nuspec"),
            RID_PKG_ID,
            version,
            "DotnetToolRidPackage",
        )
        check_tool_settings(
            zf.read(prefix + "DotnetToolSettings.xml"),
            prefix + "DotnetToolSettings.xml",
            pointer=False,
        )

        required_paths = [
            prefix + ENTRY_POINT,
            prefix + "VERSION",
            prefix + "README.md",
            prefix + "THIRD_PARTY_NOTICES.md",
            prefix + "lib/minecode/extensionHost.mjs",
            prefix + "lib/minecode/product.json",
        ]
        for required in required_paths:
            if required not in names:
                raise VerificationError(f"RID package is missing {required}")
        extension_entries = [n for n in names if n.startswith(prefix + "share/minecode/extensions/")]
        if not extension_entries:
            raise VerificationError("RID package has no built-in extensions")
        node_pty_entries = [
            n
            for n in names
            if n.startswith(prefix + "lib/minecode/node_modules/node-pty/prebuilds/")
        ]
        prebuilds = {
            n[len(prefix + "lib/minecode/node_modules/node-pty/prebuilds/") :].split("/")[0]
            for n in node_pty_entries
        }
        if prebuilds != {"win32-x64"}:
            raise VerificationError(
                f"expected only the win32-x64 node-pty prebuild, found {sorted(prebuilds)}"
            )

        product_lines = zf.read(prefix + "VERSION").decode("utf-8").splitlines()
        if not product_lines or not product_lines[0].strip():
            raise VerificationError("packaged VERSION is empty")
        product_version = product_lines[0].strip()
        if not (
            product_version == version or product_version.startswith(version + "+")
        ):
            raise VerificationError(
                f"packaged VERSION {product_version!r} does not match package version {version!r}"
            )
        problem = pe_problem(zf.read(prefix + ENTRY_POINT))
        if problem is not None:
            raise VerificationError(f"bin/minecode.exe is invalid: {problem}")
        return pointer_path, rid_path, product_version
    finally:
        zf.close()


def run_process(command, *, timeout=120):
    return subprocess.run(
        command,
        capture_output=True,
        text=True,
        encoding="utf-8",
        errors="replace",
        timeout=timeout,
        env=dict(os.environ, DOTNET_NOLOGO="1"),
    )


def require_success(result, action):
    if result.returncode != 0:
        output = (result.stdout or "") + (result.stderr or "")
        raise VerificationError(
            f"{action} failed with exit code {result.returncode}:\n{output.strip()}"
        )


def verify_install(packages_dir, version, product_version):
    if sys.platform != "win32":
        raise VerificationError("--install requires Windows x64")
    if platform.machine().lower() not in ("amd64", "x86_64"):
        raise VerificationError("--install requires Windows x64")
    dotnet = shutil.which("dotnet")
    if dotnet is None:
        raise VerificationError("dotnet is not on PATH")

    with tempfile.TemporaryDirectory(prefix="minecode-nuget-") as temp_name:
        temp = Path(temp_name)
        packages_dir = packages_dir.resolve()
        config = temp / "NuGet.Config"
        config.write_text(
            '<?xml version="1.0" encoding="utf-8"?>\n'
            "<configuration>\n"
            "  <packageSources>\n"
            "    <clear />\n"
            f'    <add key="local" value="{escape(str(packages_dir))}" />\n'
            "  </packageSources>\n"
            "</configuration>\n",
            encoding="utf-8",
        )
        tool_path = temp / "tool"
        install = run_process(
            [
                dotnet,
                "tool",
                "install",
                PKG_ID,
                "--version",
                version,
                "--tool-path",
                str(tool_path),
                "--configfile",
                str(config),
                "--no-cache",
            ]
        )
        require_success(install, "dotnet tool install")

        shim = tool_path / f"{PKG_ID}.cmd"
        if not shim.is_file():
            raise VerificationError(f"expected dotnet tool shim {shim}")
        comspec = os.environ.get("COMSPEC", r"C:\Windows\System32\cmd.exe")

        def run_shim(*args):
            return run_process([comspec, "/d", "/c", str(shim), *args])

        shim_version = run_shim("--version")
        require_success(shim_version, "installed shim --version")
        first_line = (shim_version.stdout.splitlines() or [""])[0].strip()
        if first_line != product_version:
            raise VerificationError(
                f"shim --version printed {first_line!r}, expected {product_version!r}"
            )
        shim_help = run_shim("--help")
        require_success(shim_help, "installed shim --help")
        if "Usage: minecode" not in shim_help.stdout or "--session <file>" not in shim_help.stdout:
            raise VerificationError("shim --help output is incomplete")

        exes = [
            path
            for path in tool_path.rglob("minecode.exe")
            if path.parts[-5:] == ("tools", "any", RID, "bin", "minecode.exe")
        ]
        if len(exes) != 1:
            raise VerificationError(f"expected one packaged minecode.exe, found {exes}")
        exe = exes[0]
        app_root = exe.parents[1]
        if not (app_root / "share/minecode/extensions").is_dir():
            raise VerificationError("installed app is missing share/minecode/extensions")
        if not (app_root / "lib/minecode/extensionHost.mjs").is_file():
            raise VerificationError("installed app is missing lib/minecode/extensionHost.mjs")

        direct_version = run_process([str(exe), "--version"])
        require_success(direct_version, "packaged minecode.exe --version")
        first_line = (direct_version.stdout.splitlines() or [""])[0].strip()
        if first_line != product_version:
            raise VerificationError(
                f"minecode.exe --version printed {first_line!r}, expected {product_version!r}"
            )
        direct_help = run_process([str(exe), "--help"])
        require_success(direct_help, "packaged minecode.exe --help")
        if "Usage: minecode" not in direct_help.stdout or "--session <file>" not in direct_help.stdout:
            raise VerificationError("minecode.exe --help output is incomplete")


def main(argv=None):
    parser = argparse.ArgumentParser(
        description="Verify packaged Minecode NuGet .NET tool packages."
    )
    parser.add_argument("--version", required=True, help="package version to verify")
    parser.add_argument(
        "--packages", type=Path, default=ROOT / "dist/nuget", help="package output directory"
    )
    parser.add_argument(
        "--install",
        action="store_true",
        help="also install and run the tool on Windows x64",
    )
    args = parser.parse_args(argv)
    try:
        pointer, rid, product_version = verify_packages(args.packages, args.version)
        if args.install:
            verify_install(args.packages, args.version, product_version)
    except VerificationError as exc:
        print(f"verify-nuget: {exc}", file=sys.stderr)
        return 1
    print(f"verified {pointer} ({pointer.stat().st_size} bytes)")
    print(f"verified {rid} ({rid.stat().st_size} bytes)")
    if args.install:
        print(f"installed and ran minecode {product_version} on Windows x64")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
