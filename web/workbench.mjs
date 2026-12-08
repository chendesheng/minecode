// Preserve the native installation layout: minecode discovers its built-in
// extension catalog relative to the executable (../share/minecode/extensions).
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
      ].join("\n"),
    ],
    { user: "user" },
  );
  if (result.exitCode !== 0) {
    throw new Error(`failed to install minecode (${result.exitCode}): ${result.stderr}`);
  }
}
