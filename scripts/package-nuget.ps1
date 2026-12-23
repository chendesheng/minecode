#!/usr/bin/env pwsh
<#
.SYNOPSIS
Package a Minecode Windows release as a .NET tool for NuGet.

.DESCRIPTION
Creates the two .NET 10 RID-specific tool packages for one release:

  minecode.<version>.nupkg          pointer package (DotnetTool)
  minecode.win-x64.<version>.nupkg  complete Windows x64 app

The RID package keeps the release tree under tools/any/win-x64/ so that
bin/minecode.exe continues to resolve ../share/minecode and ../lib/minecode.

When the input is a release archive, a sibling <archive>.sha256 is verified
if present, and the archive name must be minecode-<version>-windows-x86_64.zip.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true, Position = 0)]
    [string]$Archive,

    [Parameter(Mandatory = $true)]
    [string]$Version,

    [string]$Out = (Join-Path (Split-Path -Parent $PSScriptRoot) 'dist/nuget')
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem

$RepoRoot = Split-Path -Parent $PSScriptRoot
$PkgId = 'minecode'
$Rid = 'win-x64'
$RidPkgId = "$PkgId.$Rid"
$EntryPoint = 'bin/minecode.exe'
$Authors = 'RoyChen'
$ProjectUrl = 'https://github.com/chendesheng/minecode'
$RepositoryUrl = 'https://github.com/chendesheng/minecode'
$ToolFramework = 'net10.0'
$MaxPackageBytes = 250MB
$NuspecNs = 'http://schemas.microsoft.com/packaging/2013/05/nuspec.xsd'
$Utf8 = [System.Text.UTF8Encoding]::new($false)
$ZipDate = [DateTimeOffset]::new(1980, 1, 1, 0, 0, 0, [TimeSpan]::Zero)

$PointerDescription = 'VSCode editor in terminal. Windows x64 .NET tool containing the complete Minecode application; install with dotnet tool install -g minecode.'
$RidDescription = 'The Windows x64 application payload for minecode. This package is selected by the minecode tool package on win-x64 hosts; install minecode instead.'
$Tags = 'editor terminal vscode vim helix dotnet-tool windows'
$RidReadme = @'
# Minecode (win-x64)

The Windows x64 payload package for [Minecode](https://www.nuget.org/packages/minecode).
The `minecode` pointer package selects this package on `win-x64` hosts; install
`minecode` instead:

```powershell
dotnet tool install --global minecode
```
'@

function Stop-Packaging([string]$Message) {
    throw $Message
}

function Test-SemVer([string]$Value) {
    return [regex]::IsMatch(
        $Value,
        '^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(?:-[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?$'
    )
}

function Test-ProductVersion([string]$ProductVersion, [string]$PackageVersion) {
    return $ProductVersion -eq $PackageVersion -or
        $ProductVersion.StartsWith($PackageVersion + '+')
}

function ConvertTo-XmlText([string]$Value) {
    return [System.Security.SecurityElement]::Escape($Value)
}

function Test-IsReparsePoint([System.IO.FileSystemInfo]$Item) {
    return (($Item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0)
}

function Test-ChecksumSidecar([string]$ArchivePath) {
    $sidecar = "$ArchivePath.sha256"
    if (-not (Test-Path -LiteralPath $sidecar -PathType Leaf)) {
        return
    }
    $content = [System.IO.File]::ReadAllText($sidecar)
    $match = [regex]::Match($content, '\b[0-9a-fA-F]{64}\b')
    if (-not $match.Success) {
        Stop-Packaging "malformed checksum file: $sidecar"
    }
    $expected = $match.Value.ToLowerInvariant()
    $actual = (Get-FileHash -LiteralPath $ArchivePath -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($actual -ne $expected) {
        Stop-Packaging "checksum mismatch for $(Split-Path -Leaf $ArchivePath): expected $expected, got $actual"
    }
}

function Expand-ReleaseArchive([string]$ArchivePath, [string]$Destination) {
    $zip = [System.IO.Compression.ZipFile]::OpenRead($ArchivePath)
    try {
        $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
        foreach ($entry in $zip.Entries) {
            $name = $entry.FullName
            if ([string]::IsNullOrEmpty($name) -or $name.StartsWith('/') -or
                $name.Contains('\') -or $name -match '^[A-Za-z]:') {
                Stop-Packaging "unsafe archive path: '$name'"
            }
            $trimmed = $name.TrimEnd('/')
            if ($trimmed.Length -eq 0) {
                Stop-Packaging "unsafe archive path: '$name'"
            }
            foreach ($part in $trimmed.Split('/')) {
                if ($part -eq '' -or $part -eq '.' -or $part -eq '..') {
                    Stop-Packaging "unsafe archive path: '$name'"
                }
            }
            if ($name.EndsWith('/')) {
                continue
            }
            if (-not $seen.Add($name)) {
                Stop-Packaging "duplicate archive entry: $name"
            }
            $mode = ($entry.ExternalAttributes -shr 16) -band 0xF000
            if ($mode -eq 0xA000) {
                Stop-Packaging "archive contains a symlink: $name"
            }
        }
    } finally {
        $zip.Dispose()
    }

    $extractDir = Join-Path $Destination 'extract'
    [System.IO.Compression.ZipFile]::ExtractToDirectory($ArchivePath, $extractDir)
    $directExe = Join-Path $extractDir 'bin/minecode.exe'
    if (Test-Path -LiteralPath $directExe -PathType Leaf) {
        return $extractDir
    }
    $top = @(Get-ChildItem -LiteralPath $extractDir -Force)
    if ($top.Count -eq 1 -and $top[0].PSIsContainer -and -not (Test-IsReparsePoint $top[0])) {
        return $top[0].FullName
    }
    Stop-Packaging 'release archive must contain one top-level directory with bin/minecode.exe'
}

function Get-PeProblem([byte[]]$Data) {
    if ($Data.Length -lt 0x40 -or $Data[0] -ne 0x4D -or $Data[1] -ne 0x5A) {
        return 'missing MZ header'
    }
    $peOffset = [BitConverter]::ToUInt32($Data, 0x3C)
    if ($peOffset + 6 -gt $Data.Length) {
        return 'missing PE signature'
    }
    if ($Data[$peOffset] -ne 0x50 -or $Data[$peOffset + 1] -ne 0x45 -or
        $Data[$peOffset + 2] -ne 0 -or $Data[$peOffset + 3] -ne 0) {
        return 'missing PE signature'
    }
    $machine = [BitConverter]::ToUInt16($Data, $peOffset + 4)
    if ($machine -ne 0x8664) {
        return ('PE machine is 0x{0:x4}, expected x64 (0x8664)' -f $machine)
    }
    return $null
}

function Get-ReleaseFiles([string]$AppRoot, [string]$PackageVersion) {
    if (-not (Test-Path -LiteralPath $AppRoot -PathType Container)) {
        Stop-Packaging "application directory not found: $AppRoot"
    }
    $appItem = Get-Item -LiteralPath $AppRoot -Force
    if (Test-IsReparsePoint $appItem) {
        Stop-Packaging "application directory is a symlink: $AppRoot"
    }

    $requiredFiles = @(
        $EntryPoint,
        'lib/minecode/extensionHost.mjs',
        'lib/minecode/product.json',
        'README.md',
        'THIRD_PARTY_NOTICES.md',
        'VERSION'
    )
    $requiredDirs = @(
        'share/minecode/extensions',
        'lib/minecode/extensions',
        'lib/minecode/node_modules',
        'licenses'
    )
    foreach ($relative in $requiredFiles) {
        $path = Join-Path $AppRoot $relative
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
            Stop-Packaging "release is missing required file: $relative"
        }
        if (Test-IsReparsePoint (Get-Item -LiteralPath $path -Force)) {
            Stop-Packaging "release contains a symlink: $relative"
        }
    }
    foreach ($relative in $requiredDirs) {
        $path = Join-Path $AppRoot $relative
        if (-not (Test-Path -LiteralPath $path -PathType Container)) {
            Stop-Packaging "release is missing required directory: $relative"
        }
        if (Test-IsReparsePoint (Get-Item -LiteralPath $path -Force)) {
            Stop-Packaging "release contains a symlink: $relative"
        }
        if (@(Get-ChildItem -LiteralPath $path -Force).Count -eq 0) {
            Stop-Packaging "release has an empty $relative directory"
        }
    }

    $exeBytes = [System.IO.File]::ReadAllBytes((Join-Path $AppRoot $EntryPoint))
    $problem = Get-PeProblem $exeBytes
    if ($null -ne $problem) {
        Stop-Packaging "bin/minecode.exe is not a valid Windows x64 executable: $problem"
    }

    $versionText = [System.IO.File]::ReadAllText((Join-Path $AppRoot 'VERSION'))
    $productLines = $versionText -split '\r?\n'
    $productVersion = $productLines[0].Trim()
    if ([string]::IsNullOrEmpty($productVersion)) {
        Stop-Packaging 'release VERSION file is empty'
    }
    if (-not (Test-ProductVersion $productVersion $PackageVersion)) {
        Stop-Packaging "release VERSION '$productVersion' does not match package version '$PackageVersion'"
    }

    $rootPrefix = [System.IO.Path]::GetFullPath($AppRoot).TrimEnd(
        [System.IO.Path]::DirectorySeparatorChar,
        [System.IO.Path]::AltDirectorySeparatorChar
    ) + [System.IO.Path]::DirectorySeparatorChar
    $files = [System.Collections.Generic.List[object]]::new()
    foreach ($item in Get-ChildItem -LiteralPath $AppRoot -Recurse -Force) {
        if (Test-IsReparsePoint $item) {
            Stop-Packaging "release contains a symlink: $($item.FullName)"
        }
        if ($item.PSIsContainer) {
            continue
        }
        $relative = $item.FullName.Substring($rootPrefix.Length).Replace('\', '/')
        $files.Add([pscustomobject]@{
            Relative = $relative
            FullName = $item.FullName
        })
    }
    if ($files.Count -eq 0) {
        Stop-Packaging 'release directory is empty'
    }
    return @($files | Sort-Object -Property Relative -CaseSensitive)
}

function Get-NuspecXml(
    [string]$Id,
    [string]$PackageVersion,
    [string]$Description,
    [string[]]$PackageTypes
) {
    $types = ($PackageTypes | ForEach-Object {
        '      <packageType name="{0}" />' -f (ConvertTo-XmlText $_)
    }) -join "`n"
    return @"
<?xml version="1.0" encoding="utf-8"?>
<package xmlns="$NuspecNs">
  <metadata>
    <id>$(ConvertTo-XmlText $Id)</id>
    <version>$(ConvertTo-XmlText $PackageVersion)</version>
    <authors>$(ConvertTo-XmlText $Authors)</authors>
    <description>$(ConvertTo-XmlText $Description)</description>
    <license type="expression">MIT</license>
    <licenseUrl>https://licenses.nuget.org/MIT</licenseUrl>
    <projectUrl>$(ConvertTo-XmlText $ProjectUrl)</projectUrl>
    <repository type="git" url="$([System.Security.SecurityElement]::Escape($RepositoryUrl))" />
    <readme>README.md</readme>
    <tags>$(ConvertTo-XmlText $Tags)</tags>
    <packageTypes>
$types
    </packageTypes>
  </metadata>
</package>
"@
}

function Get-PointerSettingsXml {
    return @"
<?xml version="1.0" encoding="utf-8"?>
<DotNetCliTool Version="2">
  <Commands>
    <Command Name="minecode" />
  </Commands>
  <RuntimeIdentifierPackages>
    <RuntimeIdentifierPackage RuntimeIdentifier="$Rid" Id="$RidPkgId" />
  </RuntimeIdentifierPackages>
</DotNetCliTool>
"@
}

function Get-RidSettingsXml {
    return @"
<?xml version="1.0" encoding="utf-8"?>
<DotNetCliTool Version="2">
  <Commands>
    <Command Name="minecode" EntryPoint="$EntryPoint" Runner="executable" />
  </Commands>
</DotNetCliTool>
"@
}

function Get-RelationshipsXml([string]$Id) {
    return @"
<?xml version="1.0" encoding="utf-8"?>
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
  <Relationship Type="http://schemas.microsoft.com/packaging/2010/07/manifest" Target="/$Id.nuspec" Id="R1" />
</Relationships>
"@
}

function Get-ContentTypesXml([string[]]$EntryNames) {
    $extensions = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($name in $EntryNames) {
        $base = $name.Substring($name.LastIndexOf('/') + 1)
        $dot = $base.LastIndexOf('.')
        $extension = if ($dot -ge 0) { $base.Substring($dot + 1).ToLowerInvariant() } else { '' }
        [void]$extensions.Add($extension)
    }
    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add('<?xml version="1.0" encoding="utf-8"?>')
    $lines.Add('<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">')
    foreach ($extension in @($extensions | Sort-Object -CaseSensitive)) {
        $contentType = if ($extension -eq 'rels') {
            'application/vnd.openxmlformats-package.relationships+xml'
        } else {
            'application/octet'
        }
        $lines.Add(('  <Default Extension="{0}" ContentType="{1}" />' -f
            (ConvertTo-XmlText $extension), $contentType))
    }
    $lines.Add('</Types>')
    return ($lines -join "`n") + "`n"
}

function Add-ZipBytes(
    [System.IO.Compression.ZipArchive]$Zip,
    [string]$Name,
    [byte[]]$Bytes
) {
    $entry = $Zip.CreateEntry($Name, [System.IO.Compression.CompressionLevel]::Optimal)
    $entry.LastWriteTime = $ZipDate
    $stream = $entry.Open()
    try {
        $stream.Write($Bytes, 0, $Bytes.Length)
    } finally {
        $stream.Dispose()
    }
}

function Add-ZipText(
    [System.IO.Compression.ZipArchive]$Zip,
    [string]$Name,
    [string]$Text
) {
    Add-ZipBytes $Zip $Name $Utf8.GetBytes($Text)
}

function New-PointerPackage([string]$Path, [string]$PackageVersion) {
    $readme = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'Packaging/NUGET-README.md'))
    $nuspec = Get-NuspecXml -Id $PkgId -PackageVersion $PackageVersion `
        -Description $PointerDescription -PackageTypes @('DotnetTool')
    $settingsName = "tools/$ToolFramework/any/DotnetToolSettings.xml"
    $names = @('[Content_Types].xml', '_rels/.rels', "$PkgId.nuspec", $settingsName, 'README.md')
    $contentTypes = Get-ContentTypesXml -EntryNames $names
    $zip = [System.IO.Compression.ZipFile]::Open($Path, [System.IO.Compression.ZipArchiveMode]::Create)
    try {
        Add-ZipText $zip '[Content_Types].xml' $contentTypes
        Add-ZipText $zip '_rels/.rels' (Get-RelationshipsXml -Id $PkgId)
        Add-ZipText $zip "$PkgId.nuspec" $nuspec
        Add-ZipText $zip $settingsName (Get-PointerSettingsXml)
        Add-ZipText $zip 'README.md' $readme
    } finally {
        $zip.Dispose()
    }
}

function New-RidPackage([string]$Path, [string]$PackageVersion, [object[]]$Files) {
    $prefix = "tools/any/$Rid/"
    $nuspec = Get-NuspecXml -Id $RidPkgId -PackageVersion $PackageVersion `
        -Description $RidDescription -PackageTypes @('DotnetToolRidPackage')
    $settingsName = $prefix + 'DotnetToolSettings.xml'
    $names = @(
        '[Content_Types].xml',
        '_rels/.rels',
        "$RidPkgId.nuspec",
        'README.md',
        $settingsName
    )
    foreach ($file in $Files) {
        $names += $prefix + $file.Relative
    }
    $contentTypes = Get-ContentTypesXml -EntryNames $names
    $zip = [System.IO.Compression.ZipFile]::Open($Path, [System.IO.Compression.ZipArchiveMode]::Create)
    try {
        Add-ZipText $zip '[Content_Types].xml' $contentTypes
        Add-ZipText $zip '_rels/.rels' (Get-RelationshipsXml -Id $RidPkgId)
        Add-ZipText $zip "$RidPkgId.nuspec" $nuspec
        Add-ZipText $zip 'README.md' $RidReadme
        Add-ZipText $zip $settingsName (Get-RidSettingsXml)
        foreach ($file in $Files) {
            Add-ZipBytes $zip ($prefix + $file.Relative) ([System.IO.File]::ReadAllBytes($file.FullName))
        }
    } finally {
        $zip.Dispose()
    }
}

function Test-PackageSize([string]$Path) {
    $size = (Get-Item -LiteralPath $Path).Length
    if ($size -gt $MaxPackageBytes) {
        Stop-Packaging "$(Split-Path -Leaf $Path) is $size bytes, exceeding nuget.org's 250 MB package limit"
    }
    return $size
}

$temp = $null
$pointerPath = $null
$ridPath = $null
$failure = $null
try {
    if (-not (Test-SemVer $Version)) {
        Stop-Packaging "invalid NuGet package version: $Version"
    }
    if (-not (Test-Path -LiteralPath $Archive)) {
        Stop-Packaging "input not found: $Archive"
    }
    $inputPath = (Resolve-Path -LiteralPath $Archive).Path
    if (Test-Path -LiteralPath $inputPath -PathType Container) {
        $appRoot = $inputPath
    } elseif (Test-Path -LiteralPath $inputPath -PathType Leaf) {
        if ([System.IO.Path]::GetExtension($inputPath).ToLowerInvariant() -ne '.zip') {
            Stop-Packaging "expected a .zip Windows release archive: $inputPath"
        }
        $fileName = Split-Path -Leaf $inputPath
        $match = [regex]::Match($fileName, '^minecode-(.+)-windows-x86_64\.zip$')
        if (-not $match.Success) {
            Stop-Packaging "archive name must be minecode-<version>-windows-x86_64.zip: $fileName"
        }
        $archiveVersion = $match.Groups[1].Value
        if ($archiveVersion -ne $Version) {
            Stop-Packaging "archive name has version '$archiveVersion', expected '$Version'"
        }
        Test-ChecksumSidecar $inputPath
        $temp = Join-Path ([System.IO.Path]::GetTempPath()) ("minecode-nuget-" + [guid]::NewGuid().ToString('N'))
        [void](New-Item -ItemType Directory -Path $temp)
        $appRoot = Expand-ReleaseArchive -ArchivePath $inputPath -Destination $temp
    } else {
        Stop-Packaging "input is neither a file nor a directory: $inputPath"
    }

    if (-not (Test-Path -LiteralPath (Join-Path $RepoRoot 'Packaging/NUGET-README.md') -PathType Leaf)) {
        Stop-Packaging "missing package README: $(Join-Path $RepoRoot 'Packaging/NUGET-README.md')"
    }
    $files = @(Get-ReleaseFiles -AppRoot $appRoot -PackageVersion $Version)
    [void](New-Item -ItemType Directory -Force -Path $Out)
    $outFull = (Resolve-Path -LiteralPath $Out).Path
    Get-ChildItem -LiteralPath $outFull -Filter "$PkgId*.nupkg" -File -ErrorAction SilentlyContinue |
        Remove-Item -Force

    $pointerPath = Join-Path $outFull "$PkgId.$Version.nupkg"
    $ridPath = Join-Path $outFull "$RidPkgId.$Version.nupkg"
    New-PointerPackage -Path $pointerPath -PackageVersion $Version
    $pointerSize = Test-PackageSize -Path $pointerPath
    New-RidPackage -Path $ridPath -PackageVersion $Version -Files $files
    $ridSize = Test-PackageSize -Path $ridPath
    Write-Host "packaged $pointerPath ($pointerSize bytes)"
    Write-Host "packaged $ridPath ($ridSize bytes)"
} catch {
    $failure = $_.Exception.Message
} finally {
    if ($null -ne $temp -and (Test-Path -LiteralPath $temp)) {
        Remove-Item -LiteralPath $temp -Recurse -Force -ErrorAction SilentlyContinue
    }
}

if ($null -ne $failure) {
    foreach ($path in @($pointerPath, $ridPath)) {
        if ($null -ne $path -and (Test-Path -LiteralPath $path)) {
            Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
        }
    }
    [Console]::Error.WriteLine("package-nuget: $failure")
    exit 1
}
