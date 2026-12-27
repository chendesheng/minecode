// Assemble the desktop runtime from the installed CLI assets. Filter at the
// copy boundary so an incremental Zig install cannot reintroduce old files.
import { build, transform } from 'esbuild';
import { copyFile, cp, readFile, readdir, writeFile } from 'node:fs/promises';
import { join, relative } from 'node:path';

const [prefix, contents] = process.argv.slice(2);
const runtime = 'lib/minecode';
const modules = join(runtime, 'node_modules');
const omittedModules = new Set([
    // Search runs in Zig and the extension host uses its RPC logger.
    '@vscode/ripgrep', `@vscode/ripgrep-${process.platform}-${process.arch}`,
    '@vscode/spdlog', 'bindings', 'file-uri-to-path', 'mkdirp',
    // node-pty ships prebuilt. The math helper is bundled separately below.
    'node-addon-api', '@types', 'katex', 'commander', 'parse5',
]);

for (const dir of ['share', 'lib']) {
    const source = join(prefix, dir);
    await cp(source, join(contents, dir), {
        recursive: true,
        filter: file => relative(source, file) !== 'minecode/extensions/microsoft-authentication'
            && !omittedModules.has(relative(join(prefix, modules), file)),
    });
}

// The extension entry points are already bundled, including the Copilot .cjs.
// Minify only the desktop copies, without resolving their external imports.
const extensions = join(contents, runtime, 'extensions');
for (const name of await readdir(extensions)) {
    const root = join(extensions, name);
    const { main } = JSON.parse(await readFile(join(root, 'package.json'), 'utf8'));
    const entry = join(root, main);
    const { code } = await transform(await readFile(entry, 'utf8'), {
        minify: true, legalComments: 'inline', sourcefile: entry,
    });
    await writeFile(entry, code);
}

// Terminal Markdown uses MathML only. Resolve the installed, locked KaTeX
// and parse5 versions without shipping browser assets, fonts or their CLIs.
await build({
    entryPoints: [join(prefix, runtime, 'render-math.mjs')],
    outfile: join(contents, runtime, 'render-math.mjs'),
    platform: 'node', format: 'esm', bundle: true, minify: true,
    // parse5 uses CommonJS to load Node's built-in stream module.
    banner: { js: "import { createRequire } from 'node:module'; const require = createRequire(import.meta.url);" },
});
for (const name of ['katex', 'parse5']) {
    await copyFile(join(prefix, modules, name, 'LICENSE'), join(contents, 'Resources', name + '-LICENSE'));
}
