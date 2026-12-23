# Minecode

VSCode editor in terminal.

This is the complete Windows x64 Minecode application packaged as a .NET
tool: the native `minecode.exe`, built-in declarative extensions, extension
host runtime, third-party notices and licenses.

## Install

Installing a RID-specific .NET tool requires the **.NET 10 SDK** or newer.

```powershell
dotnet tool install --global minecode
minecode
```

`dotnet tool install` adds a `minecode.cmd` shim to `~/.dotnet/tools`. You
can also invoke the packaged `bin/minecode.exe` directly from a shell script
or launcher.

Only the Windows x64 (`win-x64`) payload is published to NuGet. Linux and
macOS builds are distributed through the GitHub releases.

## Links

- [Source repository](https://github.com/chendesheng/minecode)
- [Releases](https://github.com/chendesheng/minecode/releases)
- [License (MIT)](https://github.com/chendesheng/minecode/blob/main/LICENSE)
