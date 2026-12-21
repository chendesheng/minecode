// Install the locked runtime for the requested package target in a fresh stage.
import { copyFileSync, mkdirSync, readdirSync, rmSync } from 'node:fs';
import path from 'node:path';
import { spawnSync } from 'node:child_process';

const [manifest, lock, platform, arch, stage] = process.argv.slice(2);
if (!process.versions.bun) {
    throw new Error('host/runtime/stage.mjs must run under Bun');
}
mkdirSync(stage, { recursive: true });
copyFileSync(manifest, path.join(stage, 'package.json'));
copyFileSync(lock, path.join(stage, 'bun.lock'));

// Capture stderr so the Zig build runner does not report benign warnings from
// a successful install as a failed command. Surface it only on failure.
const install = spawnSync(process.execPath, ['install', '--production', '--ignore-scripts',
    '--frozen-lockfile', '--no-progress',
    '--os=' + platform, '--cpu=' + arch], {
    cwd: stage,
    stdio: ['inherit', 'inherit', 'pipe'],
    encoding: 'utf8',
});
if (install.error) throw install.error;
if (install.status !== 0) {
    if (install.stderr) process.stderr.write(install.stderr);
    throw new Error(install.signal
        ? `bun install terminated with signal ${install.signal}`
        : `bun install failed with exit code ${install.status}`);
}

// npm selects optional packages by target, but node-pty ships all targets
// in one tarball. Swift loads it directly from the extension host's appRoot.
function keepOnly(directory, required) {
    const entries = readdirSync(directory);
    for (const name of required) {
        if (!entries.includes(name)) {
            throw new Error(`Missing node-pty runtime file: ${path.join(directory, name)}`);
        }
    }
    for (const name of entries) {
        if (!required.includes(name)) rmSync(path.join(directory, name), { recursive: true });
    }
}

const pty = path.join(stage, 'node_modules', 'node-pty');
const target = `${platform}-${arch}`;
const native = path.join(pty, 'prebuilds', target);
keepOnly(pty, ['LICENSE', 'package.json', 'lib', 'prebuilds']);
const terminal = platform === 'win32'
    ? ['windowsTerminal.js', 'windowsPtyAgent.js', 'windowsConoutConnection.js',
        'conpty_console_list_agent.js', 'shared', 'worker']
    : ['unixTerminal.js'];
keepOnly(path.join(pty, 'lib'), ['index.js', 'terminal.js', 'eventEmitter2.js', 'utils.js', ...terminal]);
keepOnly(path.join(pty, 'prebuilds'), [target]);
if (platform === 'win32') {
    keepOnly(native, ['conpty.node', 'conpty_console_list.node', 'conpty']);
    keepOnly(path.join(native, 'conpty'), ['conpty.dll', 'OpenConsole.exe']);
} else {
    keepOnly(native, platform === 'darwin' ? ['pty.node', 'spawn-helper'] : ['pty.node']);
}
