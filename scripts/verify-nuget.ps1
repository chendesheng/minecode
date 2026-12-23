#!/usr/bin/env pwsh
<#
.SYNOPSIS
Verify the packaged Minecode .NET tool and optionally smoke-test it on Windows.

.DESCRIPTION
Checks both packages, their tool manifests, nuspecs, file layout and the
Windows x64 executable header. Unless -SkipInstall is passed, also installs
the pointer package from the local output directory on Windows x64 with
dotnet tool install, then runs both the generated .cmd shim and the packaged
bin/minecode.exe directly.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$Version,

    [string]$Packages = (Join-Path (Split-Path -Parent $PSScriptRoot) 'dist/nuget'),

    [switch]$SkipInstall
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem

$PkgId = 'minecode'
$Rid = 'win-x64'
$RidPkgId = "$PkgId.$Rid"
$EntryPoint = 'bin/minecode.exe'

function Stop-Verification([string]$Message) {
    throw $Message
}

function Read-ZipText(
    [System.IO.Compression.ZipArchive]$Zip,
    [string]$Name
) {
    $entry = $Zip.GetEntry($Name)
    if ($null -eq $entry) {
        Stop-Verification "missing package entry: $Name"
    }
    $reader = [System.IO.StreamReader]::new($entry.Open(), [System.Text.Encoding]::UTF8, $true)
    try {
        return $reader.ReadToEnd()
    } finally {
        $reader.Dispose()
    }
}

function Read-ZipBytes(
    [System.IO.Compression.ZipArchive]$Zip,
    [string]$Name
) {
    $entry = $Zip.GetEntry($Name)
    if ($null -eq $entry) {
        Stop-Verification "missing package entry: $Name"
    }
    $inputStream = $entry.Open()
    try {
        $memory = [System.IO.MemoryStream]::new()
        try {
            $inputStream.CopyTo($memory)
            return ,$memory.ToArray()
        } finally {
            $memory.Dispose()
        }
    } finally {
        $inputStream.Dispose()
    }
}

function Get-SingleNode([xml]$Document, [string]$LocalName, [string]$Context) {
    $nodes = @($Document.SelectNodes("//*[local-name()='$LocalName']"))
    if ($nodes.Count -ne 1) {
        Stop-Verification "expected one <$LocalName> element in $Context, found $($nodes.Count)"
    }
    return $nodes[0]
}

function Get-SingleText([xml]$Document, [string]$LocalName, [string]$Context) {
    $node = Get-SingleNode $Document $LocalName $Context
    $value = $node.InnerText
    if ($null -eq $value -or $value.Trim().Length -eq 0) {
        Stop-Verification "<$LocalName> is empty in $Context"
    }
    return $value.Trim()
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

function Assert-Nuspec(
    [System.IO.Compression.ZipArchive]$Zip,
    [string]$EntryName,
    [string]$ExpectedId,
    [string]$PackageVersion,
    [string]$ExpectedType
) {
    $raw = Read-ZipText $Zip $EntryName
    try {
        [xml]$document = $raw
    } catch {
        Stop-Verification "$EntryName is not valid XML: $($_.Exception.Message)"
    }
    if ((Get-SingleText $document 'id' $EntryName) -ne $ExpectedId) {
        Stop-Verification "nuspec id is not $ExpectedId"
    }
    if ((Get-SingleText $document 'version' $EntryName) -ne $PackageVersion) {
        Stop-Verification "nuspec version is not $PackageVersion"
    }
    $license = Get-SingleNode $document 'license' $EntryName
    if ($license.InnerText -ne 'MIT' -or $license.GetAttribute('type') -ne 'expression') {
        Stop-Verification 'nuspec license must be the MIT expression'
    }
    if ((Get-SingleText $document 'licenseUrl' $EntryName) -ne 'https://licenses.nuget.org/MIT') {
        Stop-Verification 'nuspec licenseUrl must point at the MIT expression page'
    }
    if ((Get-SingleText $document 'readme' $EntryName) -ne 'README.md') {
        Stop-Verification 'nuspec readme must be README.md'
    }
    $types = @($document.SelectNodes("//*[local-name()='packageType']") |
        ForEach-Object { $_.GetAttribute('name') })
    if ($types -notcontains $ExpectedType) {
        Stop-Verification "nuspec package type is missing $ExpectedType"
    }
}

function Assert-ToolSettings(
    [System.IO.Compression.ZipArchive]$Zip,
    [string]$EntryName,
    [bool]$Pointer
) {
    $raw = Read-ZipText $Zip $EntryName
    try {
        [xml]$document = $raw
    } catch {
        Stop-Verification "$EntryName is not valid XML: $($_.Exception.Message)"
    }
    $root = $document.DocumentElement
    if ($root.LocalName -ne 'DotNetCliTool' -or $root.GetAttribute('Version') -ne '2') {
        Stop-Verification "$EntryName is not a version 2 tool manifest"
    }
    $commands = @($document.SelectNodes("//*[local-name()='Command']"))
    if ($commands.Count -ne 1) {
        Stop-Verification "$EntryName must contain one command"
    }
    $command = $commands[0]
    if ($command.GetAttribute('Name') -ne $PkgId) {
        Stop-Verification "$EntryName command name is not $PkgId"
    }
    if ($Pointer) {
        if ($command.HasAttribute('EntryPoint') -or $command.HasAttribute('Runner')) {
            Stop-Verification "$EntryName pointer command must not have EntryPoint/Runner"
        }
        $ridPackages = @($document.SelectNodes("//*[local-name()='RuntimeIdentifierPackage']"))
        if ($ridPackages.Count -ne 1) {
            Stop-Verification "$EntryName must list one runtime identifier package"
        }
        if ($ridPackages[0].GetAttribute('RuntimeIdentifier') -ne $Rid -or
            $ridPackages[0].GetAttribute('Id') -ne $RidPkgId) {
            Stop-Verification "$EntryName does not map $Rid to $RidPkgId"
        }
    } else {
        if ($command.GetAttribute('EntryPoint') -ne $EntryPoint -or
            $command.GetAttribute('Runner') -ne 'executable') {
            Stop-Verification "$EntryName must run $EntryPoint with Runner=executable"
        }
    }
}

function Test-Packages([string]$PackagesDir, [string]$PackageVersion) {
    if (-not [regex]::IsMatch(
        $PackageVersion,
        '^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(?:-[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?$'
    )) {
        Stop-Verification "invalid package version: $PackageVersion"
    }
    if (-not (Test-Path -LiteralPath $PackagesDir -PathType Container)) {
        Stop-Verification "package directory not found: $PackagesDir"
    }
    $packagesFull = (Resolve-Path -LiteralPath $PackagesDir).Path
    $pointerPath = Join-Path $packagesFull "$PkgId.$PackageVersion.nupkg"
    $ridPath = Join-Path $packagesFull "$RidPkgId.$PackageVersion.nupkg"
    $actual = @(Get-ChildItem -LiteralPath $packagesFull -Filter '*.nupkg' -File |
        ForEach-Object { $_.Name } | Sort-Object -CaseSensitive)
    $expected = @("$PkgId.$PackageVersion.nupkg", "$RidPkgId.$PackageVersion.nupkg") |
        Sort-Object -CaseSensitive
    if ($actual.Count -ne $expected.Count -or
        (Compare-Object -ReferenceObject $expected -DifferenceObject $actual -CaseSensitive)) {
        Stop-Verification "expected packages $($expected -join ', ') in $packagesFull, found $($actual -join ', ')"
    }

    $pointerZip = [System.IO.Compression.ZipFile]::OpenRead($pointerPath)
    try {
        $pointerNames = @($pointerZip.Entries | ForEach-Object { $_.FullName })
        $requiredPointer = @(
            '[Content_Types].xml',
            '_rels/.rels',
            "$PkgId.nuspec",
            'tools/net10.0/any/DotnetToolSettings.xml',
            'README.md'
        )
        $extra = @($pointerNames | Where-Object { $requiredPointer -notcontains $_ })
        $missing = @($requiredPointer | Where-Object { $pointerNames -notcontains $_ })
        if ($extra.Count -ne 0 -or $missing.Count -ne 0 -or
            $pointerNames.Count -ne $requiredPointer.Count) {
            Stop-Verification "unexpected pointer package entries: extra=[$($extra -join ', ')] missing=[$($missing -join ', ')]"
        }
        Assert-Nuspec $pointerZip "$PkgId.nuspec" $PkgId $PackageVersion 'DotnetTool'
        Assert-ToolSettings $pointerZip 'tools/net10.0/any/DotnetToolSettings.xml' $true
    } finally {
        $pointerZip.Dispose()
    }

    $ridZip = [System.IO.Compression.ZipFile]::OpenRead($ridPath)
    try {
        $prefix = "tools/any/$Rid/"
        $rootAllowed = @(
            '[Content_Types].xml',
            '_rels/.rels',
            "$RidPkgId.nuspec",
            'README.md'
        )
        $names = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
        foreach ($entry in $ridZip.Entries) {
            $name = $entry.FullName
            [void]$names.Add($name)
            if ($rootAllowed -contains $name -or $name.StartsWith($prefix)) {
                continue
            }
            Stop-Verification "unexpected RID package entry: $name"
        }
        Assert-Nuspec $ridZip "$RidPkgId.nuspec" $RidPkgId $PackageVersion 'DotnetToolRidPackage'
        Assert-ToolSettings $ridZip ($prefix + 'DotnetToolSettings.xml') $false

        $required = @(
            ($prefix + $EntryPoint),
            ($prefix + 'VERSION'),
            ($prefix + 'README.md'),
            ($prefix + 'THIRD_PARTY_NOTICES.md'),
            ($prefix + 'lib/minecode/extensionHost.mjs'),
            ($prefix + 'lib/minecode/product.json')
        )
        foreach ($name in $required) {
            if (-not $names.Contains($name)) {
                Stop-Verification "RID package is missing $name"
            }
        }
        $extensionsPrefix = $prefix + 'share/minecode/extensions/'
        if (-not ($names | Where-Object { $_.StartsWith($extensionsPrefix) })) {
            Stop-Verification 'RID package has no built-in extensions'
        }
        $prebuildPrefix = $prefix + 'lib/minecode/node_modules/node-pty/prebuilds/'
        $prebuilds = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
        foreach ($name in $names) {
            if ($name.StartsWith($prebuildPrefix)) {
                $rest = $name.Substring($prebuildPrefix.Length)
                [void]$prebuilds.Add($rest.Split('/')[0])
            }
        }
        if ($prebuilds.Count -ne 1 -or -not $prebuilds.Contains('win32-x64')) {
            Stop-Verification "expected only the win32-x64 node-pty prebuild, found [$($prebuilds -join ', ')]"
        }

        $productLines = (Read-ZipText $ridZip ($prefix + 'VERSION')) -split '\r?\n'
        $productVersion = $productLines[0].Trim()
        if ([string]::IsNullOrEmpty($productVersion)) {
            Stop-Verification 'packaged VERSION is empty'
        }
        if ($productVersion -ne $PackageVersion -and
            -not $productVersion.StartsWith($PackageVersion + '+')) {
            Stop-Verification "packaged VERSION '$productVersion' does not match package version '$PackageVersion'"
        }
        $exeBytes = Read-ZipBytes $ridZip ($prefix + $EntryPoint)
        $problem = Get-PeProblem $exeBytes
        if ($null -ne $problem) {
            Stop-Verification "bin/minecode.exe is invalid: $problem"
        }
        return [pscustomobject]@{
            PointerPath = $pointerPath
            RidPath = $ridPath
            ProductVersion = $productVersion
        }
    } finally {
        $ridZip.Dispose()
    }
}

function Invoke-Tool([string]$Command, [string[]]$Arguments) {
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $output = @(& $Command @Arguments 2>&1)
        $exitCode = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $previous
    }
    if ($exitCode -ne 0) {
        Stop-Verification "$Command $($Arguments -join ' ') failed with exit code ${exitCode}: $($output -join "`n")"
    }
    return @($output | ForEach-Object { [string]$_ })
}

function Test-Install(
    [string]$PackagesDir,
    [string]$PackageVersion,
    [string]$ProductVersion
) {
    if (-not $IsWindows) {
        Stop-Verification 'installation smoke test requires Windows x64'
    }
    if ([System.Runtime.InteropServices.RuntimeInformation]::ProcessArchitecture -ne
        [System.Runtime.InteropServices.Architecture]::X64) {
        Stop-Verification 'installation smoke test requires Windows x64'
    }
    $dotnet = Get-Command dotnet -ErrorAction SilentlyContinue
    if ($null -eq $dotnet) {
        Stop-Verification 'dotnet is not on PATH'
    }
    $packagesFull = (Resolve-Path -LiteralPath $PackagesDir).Path
    $temp = Join-Path ([System.IO.Path]::GetTempPath()) (
        'minecode-nuget-' + [guid]::NewGuid().ToString('N')
    )
    [void](New-Item -ItemType Directory -Path $temp)
    try {
        $config = Join-Path $temp 'NuGet.Config'
        $packagesXml = [System.Security.SecurityElement]::Escape($packagesFull)
        @"
<?xml version="1.0" encoding="utf-8"?>
<configuration>
  <packageSources>
    <clear />
    <add key="local" value="$packagesXml" />
  </packageSources>
</configuration>
"@ | Set-Content -LiteralPath $config -Encoding utf8

        $toolPath = Join-Path $temp 'tool'
        [void](Invoke-Tool $dotnet.Source @(
            'tool', 'install', $PkgId,
            '--version', $PackageVersion,
            '--tool-path', $toolPath,
            '--configfile', $config,
            '--no-cache'
        ))

        $shim = Join-Path $toolPath 'minecode.cmd'
        if (-not (Test-Path -LiteralPath $shim -PathType Leaf)) {
            Stop-Verification "expected dotnet tool shim $shim"
        }
        $shimVersion = Invoke-Tool $shim @('--version')
        if ($shimVersion.Count -eq 0 -or $shimVersion[0].Trim() -ne $ProductVersion) {
            $got = if ($shimVersion.Count -gt 0) { $shimVersion[0] } else { '' }
            Stop-Verification "shim --version printed '$got', expected '$ProductVersion'"
        }
        $shimHelp = (Invoke-Tool $shim @('--help')) -join "`n"
        if (-not ($shimHelp.Contains('Usage: minecode') -and
            $shimHelp.Contains('--session <file>'))) {
            Stop-Verification 'shim --help output is incomplete'
        }

        $exes = @(
            Get-ChildItem -LiteralPath $toolPath -Recurse -Filter 'minecode.exe' -File |
                Where-Object { $_.FullName -match '\\tools\\any\\win-x64\\bin\\minecode\.exe$' }
        )
        if ($exes.Count -ne 1) {
            Stop-Verification "expected one packaged minecode.exe, found $($exes.Count)"
        }
        $exe = $exes[0].FullName
        $appRoot = Split-Path -Parent (Split-Path -Parent $exe)
        if (-not (Test-Path -LiteralPath (Join-Path $appRoot 'share/minecode/extensions') -PathType Container)) {
            Stop-Verification 'installed app is missing share/minecode/extensions'
        }
        if (-not (Test-Path -LiteralPath (Join-Path $appRoot 'lib/minecode/extensionHost.mjs') -PathType Leaf)) {
            Stop-Verification 'installed app is missing lib/minecode/extensionHost.mjs'
        }

        $directVersion = Invoke-Tool $exe @('--version')
        if ($directVersion.Count -eq 0 -or $directVersion[0].Trim() -ne $ProductVersion) {
            $got = if ($directVersion.Count -gt 0) { $directVersion[0] } else { '' }
            Stop-Verification "minecode.exe --version printed '$got', expected '$ProductVersion'"
        }
        $directHelp = (Invoke-Tool $exe @('--help')) -join "`n"
        if (-not ($directHelp.Contains('Usage: minecode') -and
            $directHelp.Contains('--session <file>'))) {
            Stop-Verification 'minecode.exe --help output is incomplete'
        }
    } finally {
        Remove-Item -LiteralPath $temp -Recurse -Force -ErrorAction SilentlyContinue
    }
}

try {
    $result = Test-Packages -PackagesDir $Packages -PackageVersion $Version
    if (-not $SkipInstall) {
        Test-Install -PackagesDir $Packages -PackageVersion $Version `
            -ProductVersion $result.ProductVersion
    }
} catch {
    [Console]::Error.WriteLine("verify-nuget: $($_.Exception.Message)")
    exit 1
}

Write-Host "verified $($result.PointerPath) ($((Get-Item -LiteralPath $result.PointerPath).Length) bytes)"
Write-Host "verified $($result.RidPath) ($((Get-Item -LiteralPath $result.RidPath).Length) bytes)"
if (-not $SkipInstall) {
    Write-Host "installed and ran minecode $($result.ProductVersion) on Windows x64"
}
