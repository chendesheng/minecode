// Minecode Git installs build the same VSIX an extension author would package.
// This script runs in the shallow checkout, with its output outside the repo.
const fs = require('node:fs');
const path = require('node:path');
const { execFileSync, spawnSync } = require('node:child_process');

function run(tool, args) {
    // npm and the other package managers may be .cmd shims on Windows. Only
    // fixed command names and arguments are passed to the shell.
    execFileSync(tool, args, { stdio: 'inherit', shell: process.platform === 'win32' });
}

// Package scripts choose their own output path. Ignore dependency directories
// and pre-existing archives, so an unrelated checked-in VSIX is never selected.
function archives(directory = '.', found = new Map()) {
    for (const entry of fs.readdirSync(directory, { withFileTypes: true })) {
        const file = path.join(directory, entry.name);
        if (entry.isDirectory()) {
            if (!['node_modules', '.git', '.yarn', '.pnpm-store'].includes(entry.name)) archives(file, found);
        } else if (entry.isFile() && entry.name.toLowerCase().endsWith('.vsix')) {
            const stat = fs.statSync(file, { bigint: true });
            found.set(file, stat.ctimeNs);
        }
    }
    return found;
}

// Some repositories keep gitlinks for test fixtures without declaring them
// as submodules. Initialize only paths actually declared in each .gitmodules.
function initSubmodules(cwd) {
    if (!fs.existsSync(path.join(cwd, '.gitmodules'))) return;
    const result = spawnSync('git', [
        'config', '--null', '--file', '.gitmodules', '--get-regexp', '^submodule[.].+[.]path$',
    ], { cwd, encoding: 'utf8' });
    if (result.error) throw result.error;
    if (result.status === 1) return; // no matching declarations
    if (result.status !== 0) throw new Error(result.stderr || 'Could not read .gitmodules');
    const paths = result.stdout.split('\0').filter(Boolean).map(record => record.slice(record.indexOf('\n') + 1));
    execFileSync('git', ['--literal-pathspecs', 'submodule', 'update', '--init', '--depth=1', '--', ...paths], { cwd, stdio: 'inherit' });
    for (const submodule of paths) initSubmodules(path.join(cwd, submodule));
}

function packageExtension() {
    const manifest = JSON.parse(fs.readFileSync('package.json', 'utf8'));
    if (!manifest.name || !manifest.engines?.vscode) {
        throw new Error('Expected a VS Code extension package.json at the repository root.');
    }

    const scripts = manifest.scripts || {};
    const script = process.argv[1] || (scripts['vscode:package'] ? 'vscode:package' : 'package');
    if (!Object.hasOwn(scripts, script)) {
        throw new Error('Missing npm script ' + JSON.stringify(script) + '. Use --npm-script to select a script that produces a VSIX.');
    }
    if (process.argv[2] === 'declared') initSubmodules(process.cwd());
    const has = fs.existsSync;
    const npmLock = has('package-lock.json') || has('npm-shrinkwrap.json');
    const yarnLock = has('yarn.lock');
    const pnpmLock = has('pnpm-lock.yaml');
    const bunLock = has('bun.lock') || has('bun.lockb');
    const manager = manifest.packageManager?.split('@')[0] ||
        (pnpmLock ? 'pnpm' : yarnLock ? 'yarn' : bunLock ? 'bun' : 'npm');
    switch (manager) {
        case 'npm':
            run('npm', [npmLock ? 'ci' : 'install', '--include=dev']);
            break;
        case 'yarn': {
            const modern = has('.yarnrc.yml') ||
                (yarnLock && fs.readFileSync('yarn.lock', 'utf8').includes('__metadata:'));
            run('yarn', yarnLock ? ['install', modern ? '--immutable' : '--frozen-lockfile'] : ['install']);
            break;
        }
        case 'pnpm':
            run('pnpm', pnpmLock ? ['install', '--frozen-lockfile'] : ['install']);
            break;
        case 'bun':
            run('bun', bunLock ? ['install', '--frozen-lockfile'] : ['install']);
            break;
        default:
            throw new Error('Unsupported package manager: ' + manager);
    }

    const before = archives();
    if (process.platform === 'win32') {
        // npm.cmd invokes a shell. Pass the user-supplied script name to Node
        // directly so characters in it cannot be interpreted by cmd.exe.
        const npmCli = path.join(path.dirname(process.execPath), 'node_modules', 'npm', 'bin', 'npm-cli.js');
        execFileSync(process.execPath, [npmCli, 'run', '--', script], { stdio: 'inherit' });
    } else {
        execFileSync('npm', ['run', '--', script], { stdio: 'inherit' });
    }
    const produced = [...archives()].filter(([file, stamp]) => before.get(file) !== stamp);
    if (produced.length === 0) throw new Error('The script ' + JSON.stringify(script) + ' produced no VSIX. Select a packaging script with --npm-script.');
    if (produced.length > 1) throw new Error('Packaging produced several VSIX files: ' + produced.map(([file]) => file).join(', '));
    fs.renameSync(produced[0][0], '../extension.vsix');
}

try {
    packageExtension();
} catch (error) {
    console.error('Packaging extension: ' + error.message);
    process.exitCode = 1;
}
