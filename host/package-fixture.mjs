// Package a checked-in extension for installation by the real Minecode CLI.
// Bundle dependencies here so fixtures work outside host/node_modules.
import { build } from 'esbuild';
import { readFile, readdir, writeFile } from 'node:fs/promises';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { crc32 } from 'node:zlib';

const [name, output] = process.argv.slice(2);
if (!/^[a-z0-9-]+$/.test(name) || !output) throw new Error('expected fixture name and output VSIX');
const root = fileURLToPath(new URL(`./test-fixtures/${name}/`, import.meta.url));
const files = [];
for (const entry of await readdir(root)) {
  const source = join(root, entry);
  if (entry.endsWith('.js')) {
    const bundle = await build({
      entryPoints: [source], platform: 'node', format: 'cjs',
      bundle: true, external: ['vscode'], write: false
    });
    files.push([entry, bundle.outputFiles[0].contents]);
  } else if (entry.endsWith('.json')) files.push([entry, await readFile(source)]);
}

// Store the small, flat fixture without compression. Fixed headers make the
// archive reproducible across platforms without a system zip executable.
const body = [];
const directory = [];
let offset = 0;
for (const [entry, bytes] of files) {
  const filename = Buffer.from('extension/' + entry);
  const local = Buffer.alloc(30);
  local.writeUInt32LE(0x04034b50);
  local.writeUInt16LE(20, 4);
  local.writeUInt16LE(33, 12);
  local.writeUInt32LE(crc32(bytes), 14);
  local.writeUInt32LE(bytes.length, 18);
  local.writeUInt32LE(bytes.length, 22);
  local.writeUInt16LE(filename.length, 26);
  const central = Buffer.alloc(46);
  central.writeUInt32LE(0x02014b50);
  central.writeUInt16LE(20, 4);
  local.copy(central, 6, 4);
  central.writeUInt32LE(offset, 42);
  body.push(local, filename, bytes);
  directory.push(central, filename);
  offset += local.length + filename.length + bytes.length;
}
const end = Buffer.alloc(22);
end.writeUInt32LE(0x06054b50);
end.writeUInt16LE(files.length, 8);
end.writeUInt16LE(files.length, 10);
end.writeUInt32LE(directory.reduce((length, part) => length + part.length, 0), 12);
end.writeUInt32LE(offset, 16);
await writeFile(output, Buffer.concat([...body, ...directory, end]));
