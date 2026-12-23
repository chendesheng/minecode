#!/usr/bin/env python3
"""Package a Minecode Windows release as a .NET tool for NuGet.

A .nupkg is a zip with an OPC content-types part, a nuspec and, for .NET
tools, a DotnetToolSettings.xml. .NET SDK 10 reads tool manifest version 2
and resolves RID-specific packages (DotnetToolRidPackage) whose command uses
Runner="executable", so the native Windows application can be installed with
`dotnet tool install` without any .NET wrapper code.

This script builds the two packages for one release:

  minecode.<version>.nupkg          pointer package (DotnetTool)
  minecode.win-x64.<version>.nupkg  complete Windows x64 app

The RID package keeps the release tree under tools/any/win-x64/ so that
bin/minecode.exe continues to resolve ../share/minecode and ../lib/minecode.

Usage:
    scripts/package-nuget.py <windows-release.zip|app-dir> --version <version> [--out <dir>]

When the input is a release archive, a sibling <archive>.sha256 is verified
if present, and the archive name must be minecode-<version>-windows-x86_64.zip.
Standard library only; no .NET SDK is needed to package.
"""

from __future__ import annotations

import argparse
import hashlib
import os
import posixpath
from pathlib import Path, PurePosixPath
import re
import shutil
import stat
import struct
import sys
import tempfile
import zipfile
from xml.sax.saxutils import escape, quoteattr

ROOT = Path(__file__).resolve().parents[1]

PKG_ID = "minecode"
RID = "win-x64"
RID_PKG_ID = f"{PKG_ID}.{RID}"
COMMAND = "minecode"
ENTRY_POINT = "bin/minecode.exe"
AUTHORS = "RoyChen"
PROJECT_URL = "https://github.com/chendesheng/minecode"
REPOSITORY_URL = "https://github.com/chendesheng/minecode"
DESCRIPTION_POINTER = (
    "VSCode editor in terminal. Windows x64 .NET tool containing the complete "
    "Minecode application; install with dotnet tool install -g minecode."
)
DESCRIPTION_RID = (
    "The Windows x64 application payload for minecode. This package is selected "
    "by the minecode tool package on win-x64 hosts; install minecode instead."
)
TAGS = "editor terminal vscode vim helix dotnet-tool windows"

# The pointer manifest lives under tools/<tfm>/any/ (the SDK reads the target
# framework from its path); the RID package uses tools/any/<rid>/.
TOOL_FRAMEWORK = "net10.0"

NUSPEC_NS = "http://schemas.microsoft.com/packaging/2013/05/nuspec.xsd"
ZIP_DATE = (1980, 1, 1, 0, 0, 0)
NUGET_ORG_MAX_PACKAGE_BYTES = 250 * 1024 * 1024

README_PATH = ROOT / "Packaging/NUGET-README.md"
RID_README = """# Minecode (win-x64)

The Windows x64 payload package for [Minecode](https://www.nuget.org/packages/minecode).
The `minecode` pointer package selects this package on `win-x64` hosts; install
`minecode` instead:

```powershell
dotnet tool install --global minecode
```
"""

SEMVER_RE = re.compile(
    r"^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)"
    r"(?:-[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?$"
)
ARCHIVE_RE = re.compile(r"^minecode-(.+)-windows-x86_64\.zip$")


class PackagingError(Exception):
    pass


def validate_version(version):
    if not SEMVER_RE.fullmatch(version):
        raise PackagingError(f"invalid NuGet package version: {version}")


def product_version_matches(product_version, package_version):
    # Stable release archives carry the product version with build metadata
    # (0.11.0+g<commit>) while their NuGet package version is 0.11.0. Main
    # branch builds use 0.11.0-g<commit> for both.
    return product_version == package_version or product_version.startswith(
        package_version + "+"
    )


def verify_checksum(archive):
    sidecar = archive.with_name(archive.name + ".sha256")
    if not sidecar.exists():
        return
    match = re.search(r"\b([0-9a-fA-F]{64})\b", sidecar.read_text(encoding="utf-8"))
    if match is None:
        raise PackagingError(f"malformed checksum file: {sidecar}")
    expected = match.group(1).lower()
    digest = hashlib.sha256()
    with archive.open("rb") as source:
        for chunk in iter(lambda: source.read(1024 * 1024), b""):
            digest.update(chunk)
    actual = digest.hexdigest()
    if actual != expected:
        raise PackagingError(
            f"checksum mismatch for {archive.name}: expected {expected}, got {actual}"
        )


def validate_zip_entry(name):
    if not name or name.startswith("/") or "\\" in name:
        raise PackagingError(f"unsafe archive path: {name!r}")
    trimmed = name.rstrip("/")
    parts = trimmed.split("/")
    if not trimmed or any(part in ("", ".", "..") for part in parts):
        raise PackagingError(f"unsafe archive path: {name!r}")
    if ":" in parts[0]:
        raise PackagingError(f"unsafe archive path: {name!r}")


def extract_release_zip(archive, destination):
    with zipfile.ZipFile(archive) as zf:
        seen = set()
        for info in zf.infolist():
            validate_zip_entry(info.filename)
            if info.filename.endswith("/"):
                continue
            if info.filename in seen:
                raise PackagingError(f"duplicate archive entry: {info.filename}")
            seen.add(info.filename)
            mode = info.external_attr >> 16
            if stat.S_ISLNK(mode):
                raise PackagingError(f"archive contains a symlink: {info.filename}")
        bad = zf.testzip()
        if bad is not None:
            raise PackagingError(f"corrupt archive entry: {bad}")
        zf.extractall(destination)

    entries = list(destination.iterdir())
    if (destination / "bin/minecode.exe").is_file():
        return destination
    if len(entries) == 1 and entries[0].is_dir() and not entries[0].is_symlink():
        return entries[0]
    raise PackagingError(
        "release archive must contain one top-level directory with bin/minecode.exe"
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


def validate_app(app, version):
    if not app.is_dir():
        raise PackagingError(f"application directory not found: {app}")

    required_files = [
        ENTRY_POINT,
        "lib/minecode/extensionHost.mjs",
        "lib/minecode/product.json",
        "README.md",
        "THIRD_PARTY_NOTICES.md",
        "VERSION",
    ]
    required_dirs = [
        "share/minecode/extensions",
        "lib/minecode/extensions",
        "lib/minecode/node_modules",
        "licenses",
    ]
    for relative in required_files:
        path = app / relative
        if path.is_symlink() or not path.is_file():
            raise PackagingError(f"release is missing required file: {relative}")
    for relative in required_dirs:
        path = app / relative
        if path.is_symlink() or not path.is_dir():
            raise PackagingError(f"release is missing required directory: {relative}")
    if not any((app / "share/minecode/extensions").iterdir()):
        raise PackagingError("release has an empty built-in extension catalog")
    if not any((app / "lib/minecode/extensions").iterdir()):
        raise PackagingError("release has an empty extension host extensions directory")
    if not any((app / "licenses").iterdir()):
        raise PackagingError("release has an empty licenses directory")

    problem = pe_problem((app / ENTRY_POINT).read_bytes())
    if problem is not None:
        raise PackagingError(f"bin/minecode.exe is not a valid Windows x64 executable: {problem}")

    product_version = (app / "VERSION").read_text(encoding="utf-8").splitlines()
    if not product_version or not product_version[0].strip():
        raise PackagingError("release VERSION file is empty")
    product_version = product_version[0].strip()
    if not product_version_matches(product_version, version):
        raise PackagingError(
            f"release VERSION {product_version!r} does not match package version {version!r}"
        )

    files = []
    for path in sorted(app.rglob("*")):
        if path.is_symlink():
            raise PackagingError(f"release contains a symlink: {path.relative_to(app)}")
        if path.is_dir():
            continue
        if not path.is_file():
            raise PackagingError(f"release contains a non-regular file: {path.relative_to(app)}")
        relative = path.relative_to(app).as_posix()
        files.append((relative, path))
    if not files:
        raise PackagingError("release directory is empty")
    return product_version, files


def nuspec_xml(pkg_id, version, description, package_types):
    types = "".join(
        f'      <packageType name="{quoteattr(package_type)[1:-1]}" />\n'
        for package_type in package_types
    )
    return (
        '<?xml version="1.0" encoding="utf-8"?>\n'
        f'<package xmlns="{NUSPEC_NS}">\n'
        "  <metadata>\n"
        f"    <id>{escape(pkg_id)}</id>\n"
        f"    <version>{escape(version)}</version>\n"
        f"    <authors>{escape(AUTHORS)}</authors>\n"
        f"    <description>{escape(description)}</description>\n"
        '    <license type="expression">MIT</license>\n'
        # nuget.org rejects a license expression unless the deprecated
        # licenseUrl also points at the expression's page.
        "    <licenseUrl>https://licenses.nuget.org/MIT</licenseUrl>\n"
        f"    <projectUrl>{escape(PROJECT_URL)}</projectUrl>\n"
        f'    <repository type="git" url="{quoteattr(REPOSITORY_URL)[1:-1]}" />\n'
        "    <readme>README.md</readme>\n"
        f"    <tags>{escape(TAGS)}</tags>\n"
        "    <packageTypes>\n"
        f"{types}"
        "    </packageTypes>\n"
        "  </metadata>\n"
        "</package>\n"
    ).encode("utf-8")


def pointer_settings_xml():
    return (
        '<?xml version="1.0" encoding="utf-8"?>\n'
        '<DotNetCliTool Version="2">\n'
        "  <Commands>\n"
        f'    <Command Name="{escape(COMMAND)}" />\n'
        "  </Commands>\n"
        "  <RuntimeIdentifierPackages>\n"
        f'    <RuntimeIdentifierPackage RuntimeIdentifier="{escape(RID)}" Id="{escape(RID_PKG_ID)}" />\n'
        "  </RuntimeIdentifierPackages>\n"
        "</DotNetCliTool>\n"
    ).encode("utf-8")


def rid_settings_xml():
    return (
        '<?xml version="1.0" encoding="utf-8"?>\n'
        '<DotNetCliTool Version="2">\n'
        "  <Commands>\n"
        f'    <Command Name="{escape(COMMAND)}" EntryPoint="{escape(ENTRY_POINT)}" Runner="executable" />\n'
        "  </Commands>\n"
        "</DotNetCliTool>\n"
    ).encode("utf-8")


def relationships_xml(pkg_id):
    return (
        '<?xml version="1.0" encoding="utf-8"?>\n'
        '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">\n'
        f'  <Relationship Type="http://schemas.microsoft.com/packaging/2010/07/manifest" Target="/{escape(pkg_id)}.nuspec" Id="R1" />\n'
        "</Relationships>\n"
    ).encode("utf-8")


def content_types_xml(entry_names):
    extensions = set()
    for name in entry_names:
        extension = posixpath.splitext(posixpath.basename(name))[1].lstrip(".").lower()
        extensions.add(extension)
    lines = [
        '<?xml version="1.0" encoding="utf-8"?>',
        '<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">',
    ]
    for extension in sorted(extensions):
        content_type = (
            "application/vnd.openxmlformats-package.relationships+xml"
            if extension == "rels"
            else "application/octet"
        )
        lines.append(
            f"  <Default Extension={quoteattr(extension)} ContentType={quoteattr(content_type)} />"
        )
    lines.append("</Types>")
    return ("\n".join(lines) + "\n").encode("utf-8")


def zip_info(name, executable=False):
    info = zipfile.ZipInfo(name, date_time=ZIP_DATE)
    info.create_system = 3
    info.external_attr = (0o100755 if executable else 0o100644) << 16
    info.compress_type = zipfile.ZIP_DEFLATED
    return info


def add_entry(zf, name, data, executable=False):
    if isinstance(data, str):
        data = data.encode("utf-8")
    zf.writestr(
        zip_info(name, executable),
        data,
        compress_type=zipfile.ZIP_DEFLATED,
        compresslevel=9,
    )


def build_pointer_package(out_path, version):
    readme = README_PATH.read_bytes()
    entries = {
        "[Content_Types].xml": None,
        "_rels/.rels": relationships_xml(PKG_ID),
        f"{PKG_ID}.nuspec": nuspec_xml(
            PKG_ID, version, DESCRIPTION_POINTER, ("DotnetTool",)
        ),
        f"tools/{TOOL_FRAMEWORK}/any/DotnetToolSettings.xml": pointer_settings_xml(),
        "README.md": readme,
    }
    entries["[Content_Types].xml"] = content_types_xml(entries)
    with zipfile.ZipFile(out_path, "w", compression=zipfile.ZIP_DEFLATED) as zf:
        for name in sorted(entries):
            add_entry(zf, name, entries[name])


def build_rid_package(out_path, version, files):
    prefix = f"tools/any/{RID}/"
    entries = {
        "[Content_Types].xml": None,
        "_rels/.rels": relationships_xml(RID_PKG_ID),
        f"{RID_PKG_ID}.nuspec": nuspec_xml(
            RID_PKG_ID, version, DESCRIPTION_RID, ("DotnetToolRidPackage",)
        ),
        "README.md": RID_README,
        f"{prefix}DotnetToolSettings.xml": rid_settings_xml(),
    }
    app_entries = [(f"{prefix}{relative}", path) for relative, path in files]
    entry_names = list(entries) + [name for name, _ in app_entries]
    entries["[Content_Types].xml"] = content_types_xml(entry_names)
    with zipfile.ZipFile(out_path, "w", compression=zipfile.ZIP_DEFLATED) as zf:
        for name in sorted(entries):
            add_entry(zf, name, entries[name])
        for name, path in sorted(app_entries):
            add_entry(zf, name, path.read_bytes(), executable=(name == f"{prefix}{ENTRY_POINT}"))


def enforce_size_limit(path):
    size = path.stat().st_size
    if size > NUGET_ORG_MAX_PACKAGE_BYTES:
        path.unlink()
        raise PackagingError(
            f"{path.name} is {size} bytes, exceeding nuget.org's 250 MB package limit"
        )
    return size


def package_nuget(input_path, version, out_dir):
    validate_version(version)
    input_path = input_path.resolve()
    if not input_path.exists():
        raise PackagingError(f"input not found: {input_path}")
    if not README_PATH.is_file():
        raise PackagingError(f"missing package README: {README_PATH}")

    temp = None
    try:
        if input_path.is_dir():
            app = input_path
        else:
            if not input_path.is_file():
                raise PackagingError(f"input is neither a file nor a directory: {input_path}")
            if input_path.suffix.lower() != ".zip":
                raise PackagingError(f"expected a .zip Windows release archive: {input_path}")
            match = ARCHIVE_RE.fullmatch(input_path.name)
            if match is None:
                raise PackagingError(
                    f"archive name must be minecode-<version>-windows-x86_64.zip: {input_path.name}"
                )
            archive_version = match.group(1)
            if archive_version != version:
                raise PackagingError(
                    f"archive name has version {archive_version!r}, expected {version!r}"
                )
            verify_checksum(input_path)
            temp = tempfile.TemporaryDirectory(prefix="minecode-nuget-")
            app = extract_release_zip(input_path, Path(temp.name))

        _, files = validate_app(app, version)
        out_dir.mkdir(parents=True, exist_ok=True)
        for old in out_dir.glob(f"{PKG_ID}*.nupkg"):
            old.unlink()

        pointer_path = out_dir / f"{PKG_ID}.{version}.nupkg"
        rid_path = out_dir / f"{RID_PKG_ID}.{version}.nupkg"
        build_pointer_package(pointer_path, version)
        pointer_size = enforce_size_limit(pointer_path)
        build_rid_package(rid_path, version, files)
        rid_size = enforce_size_limit(rid_path)
        return pointer_path, rid_path, pointer_size, rid_size
    except Exception:
        if temp is not None:
            temp.cleanup()
        raise
    else:
        if temp is not None:
            temp.cleanup()


def main(argv=None):
    parser = argparse.ArgumentParser(
        description="Package a Minecode Windows release as a .NET tool for NuGet."
    )
    parser.add_argument("input", type=Path, help="Windows release .zip or unpacked application directory")
    parser.add_argument("--version", required=True, help="NuGet package version (for example 0.11.0)")
    parser.add_argument("--out", type=Path, default=Path("dist/nuget"), help="output directory")
    args = parser.parse_args(argv)
    try:
        pointer, rid, pointer_size, rid_size = package_nuget(
            args.input, args.version, args.out
        )
    except PackagingError as exc:
        print(f"package-nuget: {exc}", file=sys.stderr)
        return 1
    print(f"packaged {pointer} ({pointer_size} bytes)")
    print(f"packaged {rid} ({rid_size} bytes)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
