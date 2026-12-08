// Preserve the native installation layout: minecode discovers its built-in
// extension catalog and host relative to the executable (../share/minecode/extensions,
// ../lib/minecode).
export const MINECODE_PATH = "/home/user/bin/minecode";

export async function installWorkbench(vm) {
  const result = await vm.exec(
    "sh",
    [
      "-euc",
      [
        "mkdir -p /home/user/bin",
        "cp /mnt/host/minecode /home/user/bin/minecode",
        "chmod +x /home/user/bin/minecode",
        "tar -xzf /mnt/host/builtin-extensions.tar.gz -C /home/user",
        "tar -xzf /mnt/host/extension-host.tar.gz -C /home/user",
        "mkdir -p /home/user/.minecode/User",
        // Use the preinstalled tools instead of the extension's download manager.
        'if [ ! -e /home/user/.minecode/User/settings.json ]; then',
        String.raw`  printf '%s\n' '{"zig.path":"/usr/bin/zig","zig.zls.path":"/usr/bin/zls","zig.zls.enabled":"on"}' > /home/user/.minecode/User/settings.json`,
        "fi",
      ].join("\n"),
    ],
    { user: "user" },
  );
  if (result.exitCode !== 0) {
    throw new Error(`failed to install minecode (${result.exitCode}): ${result.stderr}`);
  }
}
