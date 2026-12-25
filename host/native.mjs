// Keep machine-local paths and target binaries out of the portable host bundle.
import { lstatSync, symlinkSync, unlinkSync } from 'node:fs';
import { cp, readdir } from 'node:fs/promises';
import path from 'node:path';

export function linkHostModules() {
    // The upstream require interceptor resolves appRoot/node_modules directly.
    const link = path.join(import.meta.dirname, 'dist', 'node_modules');
    const target = path.join(import.meta.dirname, 'node_modules');
    try {
        const stat = lstatSync(link);
        if (!stat.isSymbolicLink()) return;
        unlinkSync(link);
    } catch (error) {
        if (error.code !== 'ENOENT') throw error;
    }
    symlinkSync(target, link, process.platform === 'win32' ? 'junction' : 'dir');
}

export async function stageMsal(source, extensions) {
    // A cross-compiled package needs its target's binaries, even when the
    // runner has a working native module of its own.
    const platform = process.env.MINECODE_TARGET_PLATFORM || process.platform;
    const arch = process.env.MINECODE_TARGET_ARCH || process.arch;
    const folder = { darwin: 'macos', win32: 'windows', linux: 'linux' }[platform];
    if (!folder) return;
    const dir = path.join(source, folder, arch);
    const binaries = await readdir(dir).catch(error => {
        if (error.code === 'ENOENT') return []; // No upstream build for e.g. Linux ARM64.
        throw error;
    });
    for (const binary of binaries.filter(name => /^(lib)?msal.*\.(node|dll|dylib|so)$/.test(name))) {
        await cp(path.join(dir, binary), path.join(extensions, 'microsoft-authentication/dist', binary));
    }
}
