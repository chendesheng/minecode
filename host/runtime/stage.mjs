// Install the locked runtime for the requested package target in a fresh stage.
import { copyFileSync, mkdirSync } from 'node:fs';
import path from 'node:path';
import { execFileSync } from 'node:child_process';

const [manifest, lock, platform, arch, stage] = process.argv.slice(2);
mkdirSync(stage, { recursive: true });
copyFileSync(manifest, path.join(stage, 'package.json'));
copyFileSync(lock, path.join(stage, 'package-lock.json'));

function npm(args) {
    execFileSync('npm', args, { cwd: stage, stdio: 'inherit', shell: process.platform === 'win32' });
}
npm(['ci', '--omit=dev', '--ignore-scripts', '--no-audit', '--no-fund',
    '--os=' + platform, '--cpu=' + arch]);
if (platform === 'darwin') {
    npm(['exec', '--yes', '--package=node-gyp@12.2.0', '--', 'node-gyp', 'rebuild',
        '--arch=' + arch, '--directory', 'node_modules/@vscode/fs-copyfile']);
}
