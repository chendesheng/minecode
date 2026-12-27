#!/usr/bin/env node
// Records syntax highlighting from a real VS Code window for
// `syntax/heredoc-languages.e2e` and writes the committed snapshot read by
// the e2e suite. Run this locally after changing the sample, the .e2e grammar,
// the pinned grammars or the theme:
//
//   node scripts/e2e/record-vscode-highlighting.mjs [--code-bin PATH]
//
// The disposable VS Code profile uses pinned Dark+ theme files and pinned
// TextMate grammars copied from `vscode/extensions` (plus the vendored Zig,
// TOML and YAML fallbacks), so colors match what Minecode uses.
import fs from 'node:fs/promises';
import path from 'node:path';
import os from 'node:os';
import net from 'node:net';
import { spawn } from 'node:child_process';
import { fileURLToPath } from 'node:url';

const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '../..');
const SAMPLE = 'scripts/e2e/syntax/heredoc-languages.e2e';
const OUTPUT = 'scripts/e2e/syntax/heredoc-languages.snapshot.json';
const GALLERY = new Set(
  (await fs.readFile(path.join(ROOT, 'src/vs/platform/product/common/galleryExtensions.txt'), 'utf8'))
    .split(/\r?\n/)
    .map((line) => line.trim())
    .filter(Boolean),
);
const DEFERRED = new Set([
  'debug-auto-launch', 'debug-server-ready', 'ipynb', 'notebook-renderers',
  'vscode-api-tests', 'vscode-colorize-tests', 'vscode-colorize-perf-tests',
  'vscode-test-resolver',
]);

function arg(name) {
  const index = process.argv.indexOf(name);
  if (index < 0) return undefined;
  const next = process.argv[index + 1];
  return next && !next.startsWith('--') ? next : '';
}
function flag(name) {
  return process.argv.includes(name);
}

async function exists(file) {
  try {
    await fs.access(file);
    return true;
  } catch {
    return false;
  }
}

async function findCodeBin() {
  const explicit = arg('--code-bin') ?? process.env.VSCODE_BIN;
  if (explicit) return explicit;
  const candidates = [];
  if (process.platform === 'darwin') {
    candidates.push(
      '/Applications/Visual Studio Code.app/Contents/MacOS/Code',
      '/Applications/Visual Studio Code - Insiders.app/Contents/MacOS/Code',
    );
  } else if (process.platform === 'linux') {
    candidates.push('/usr/share/code/code', '/usr/lib/code/code', '/snap/code/current/usr/share/code/code');
  } else if (process.platform === 'win32') {
    if (process.env.LOCALAPPDATA) {
      candidates.push(path.join(process.env.LOCALAPPDATA, 'Programs/Microsoft VS Code/Code.exe'));
    }
  }
  for (const candidate of candidates) {
    if (await exists(candidate)) return candidate;
  }
  throw new Error('Could not find VS Code; pass --code-bin PATH or set VSCODE_BIN');
}

function freePort() {
  return new Promise((resolve, reject) => {
    const server = net.createServer();
    server.once('error', reject);
    server.listen(0, '127.0.0.1', () => {
      const port = server.address().port;
      server.close((error) => (error ? reject(error) : resolve(port)));
    });
  });
}

async function pinnedGrammars() {
  const grammars = new Map();
  const extensionsDir = path.join(ROOT, 'vscode/extensions');
  const entries = (await fs.readdir(extensionsDir, { withFileTypes: true }))
    .filter((entry) => entry.isDirectory())
    .map((entry) => entry.name)
    .sort();
  for (const name of entries) {
    if (GALLERY.has(name) || DEFERRED.has(name)) continue;
    const manifestPath = path.join(extensionsDir, name, 'package.json');
    let manifest;
    try {
      manifest = JSON.parse(await fs.readFile(manifestPath, 'utf8'));
    } catch {
      continue;
    }
    if (!manifest.engines || typeof manifest.engines !== 'object' || !('vscode' in manifest.engines)) continue;
    for (const grammar of manifest.contributes?.grammars ?? []) {
      if (!grammar?.scopeName || !grammar.path) continue;
      const file = path.join(extensionsDir, name, grammar.path);
      if (await exists(file)) grammars.set(grammar.scopeName, file);
    }
  }
  for (const scope of ['source.zig', 'source.toml', 'source.yaml']) {
    const name = scope.split('.')[1];
    grammars.set(scope, path.join(ROOT, 'src/support/grammars', `${name}.json`));
  }
  // Minecode prepends its fence embed patterns to VS Code's markdown grammar;
  // mirror that exact combined grammar when recording in VS Code.
  const markdownFile = grammars.get('text.html.markdown');
  const fenceFile = path.join(ROOT, 'src/support/markdownCodeFences.tmLanguage.json');
  const markdown = JSON.parse(await fs.readFile(markdownFile, 'utf8'));
  const fences = JSON.parse(await fs.readFile(fenceFile, 'utf8'));
  markdown.patterns = [...fences.patterns, ...(markdown.patterns ?? [])];
  grammars.set('text.html.markdown', { json: markdown });
  return grammars;
}

async function prepareProfile(profile, grammarExtension) {
  const userDir = path.join(profile, 'user/User');
  const extensionsDir = path.join(profile, 'extensions');
  await fs.mkdir(userDir, { recursive: true });
  await fs.mkdir(extensionsDir, { recursive: true });

  // Load the workspace .e2e extension as a user extension in VS Code.
  await fs.cp(
    path.join(ROOT, '.minecode/extensions/minecode-e2e'),
    path.join(extensionsDir, 'minecode-e2e'),
    { recursive: true },
  );

  const extensionRoot = path.join(extensionsDir, 'zzzz-minecode-snapshot-grammars');
  await fs.mkdir(path.join(extensionRoot, 'grammars'), { recursive: true });
  const contributions = [];
  let index = 0;
  for (const [scopeName, source] of grammarExtension) {
    let name;
    if (typeof source === 'string') {
      name = `${index++}${source.endsWith('.json') ? '.json' : '.tmLanguage'}`;
      await fs.copyFile(source, path.join(extensionRoot, 'grammars', name));
    } else {
      name = `${index++}.json`;
      await fs.writeFile(path.join(extensionRoot, 'grammars', name), JSON.stringify(source.json));
    }
    contributions.push({ scopeName, path: `./grammars/${name}` });
  }
  await fs.writeFile(
    path.join(extensionRoot, 'package.json'),
    JSON.stringify({
      name: 'minecode-snapshot-grammars',
      publisher: 'minecode',
      version: '1.0.0',
      engines: { vscode: '*' },
      contributes: { grammars: contributions },
    }),
  );

  const themeRoot = path.join(extensionsDir, 'zzzz-minecode-snapshot-theme');
  await fs.mkdir(path.join(themeRoot, 'themes'), { recursive: true });
  await fs.copyFile(
    path.join(ROOT, 'vscode/extensions/theme-defaults/themes/dark_plus.json'),
    path.join(themeRoot, 'themes/dark_plus.json'),
  );
  await fs.copyFile(
    path.join(ROOT, 'vscode/extensions/theme-defaults/themes/dark_vs.json'),
    path.join(themeRoot, 'themes/dark_vs.json'),
  );
  await fs.writeFile(
    path.join(themeRoot, 'package.json'),
    JSON.stringify({
      name: 'minecode-snapshot-theme',
      publisher: 'minecode',
      version: '1.0.0',
      engines: { vscode: '*' },
      contributes: {
        themes: [{
          id: 'Minecode Dark+',
          label: 'Minecode Dark+',
          uiTheme: 'vs-dark',
          path: './themes/dark_plus.json',
        }],
      },
    }),
  );

  await fs.writeFile(
    path.join(userDir, 'settings.json'),
    JSON.stringify({
      'workbench.colorTheme': 'Minecode Dark+',
      'workbench.startupEditor': 'none',
      'workbench.enableExperiments': false,
      'telemetry.telemetryLevel': 'off',
      'update.mode': 'none',
      'extensions.autoUpdate': false,
      'extensions.autoCheckUpdates': false,
      'security.workspace.trust.enabled': false,
      'files.autoSave': 'off',
      'files.eol': '\n',
      'editor.semanticHighlighting.enabled': false,
      'editor.bracketPairColorization.enabled': false,
      'editor.occurrencesHighlight': 'off',
      'editor.selectionHighlight': false,
      'editor.matchBrackets': 'never',
      'editor.stickyScroll.enabled': false,
      'editor.minimap.enabled': false,
      'editor.wordWrap': 'off',
      'editor.links': false,
      'editor.renderWhitespace': 'none',
      'editor.colorDecorators': false,
      'editor.codeLens': false,
      'editor.glyphMargin': false,
      'editor.folding': false,
      'editor.lightbulb.enabled': 'off',
      'editor.hover.enabled': 'off',
      'editor.inlayHints.enabled': 'off',
      'git.enabled': false,
      'git.decorations.enabled': false,
    }, null, 2),
  );
}

const EXTRACT = `(() => {
  const root = document.querySelector('.editor-instance .monaco-editor') || document.querySelector('.monaco-editor');
  if (!root) return null;
  const lines = [...root.querySelectorAll('.view-lines .view-line')];
  if (lines.length === 0) return null;
  const heights = lines.map((el) => parseFloat(el.style.height || '0')).filter((n) => n > 0);
  const lineHeight = heights[0] || 18;
  const byLine = new Map();
  for (const el of lines) {
    const index = Math.round(parseFloat(el.style.top || '0') / lineHeight);
    if (byLine.has(index)) continue;
    const runs = [];
    const push = (text, style) => {
      if (!text) return;
      const last = runs[runs.length - 1];
      if (last && last[1] === style.fg && last[2] === style.style) {
        last[0] += text;
      } else {
        runs.push([text, style.fg, style.style]);
      }
    };
    const styleOf = (element) => {
      const cs = getComputedStyle(element);
      const bold = Number(cs.fontWeight) >= 600 || cs.fontWeight === 'bold';
      const italic = cs.fontStyle === 'italic' || cs.fontStyle === 'oblique';
      const decoration = cs.textDecorationLine || cs.textDecoration || '';
      const underline = decoration.includes('underline');
      const strikethrough = decoration.includes('line-through');
      return { fg: cs.color, style: (bold ? 'b' : '') + (italic ? 'i' : '') + (underline ? 'u' : '') + (strikethrough ? 's' : '') };
    };
    const walk = (node, owner) => {
      if (node.nodeType === Node.TEXT_NODE) {
        push(node.nodeValue.replace(/\\u00a0/g, ' '), styleOf(owner));
      } else if (node.nodeType === Node.ELEMENT_NODE) {
        for (const child of node.childNodes) walk(child, node);
      }
    };
    for (const child of el.childNodes) walk(child, el);
    byLine.set(index, runs.map(([text, color, style]) => [text, styleOfColor(color), style]));
  }
  function styleOfColor(color) {
    const match = /^rgba?\\((\\d+),\\s*(\\d+),\\s*(\\d+)(?:,\\s*([\\d.]+))?\\)$/.exec(color);
    if (!match) throw new Error('Unexpected color: ' + color);
    if (match[4] !== undefined && Number(match[4]) !== 1) throw new Error('Translucent token color: ' + color);
    return '#' + [match[1], match[2], match[3]].map((part) => Number(part).toString(16).padStart(2, '0')).join('').toUpperCase();
  }
  return JSON.stringify({
    title: document.title,
    lineHeight,
    lines: [...byLine.entries()].sort((a, b) => a[0] - b[0]).map(([index, runs]) => ({ index, runs })),
  });
})()`;

class Cdp {
  constructor(ws) {
    this.ws = ws;
    this.nextId = 0;
    this.pending = new Map();
    ws.addEventListener('message', (event) => {
      const message = JSON.parse(event.data);
      if (!message.id || !this.pending.has(message.id)) return;
      const { resolve, reject } = this.pending.get(message.id);
      this.pending.delete(message.id);
      if (message.error) reject(new Error(JSON.stringify(message.error)));
      else resolve(message.result);
    });
  }

  static async connect(url) {
    const ws = new WebSocket(url);
    await new Promise((resolve, reject) => {
      ws.addEventListener('open', resolve, { once: true });
      ws.addEventListener('error', reject, { once: true });
    });
    return new Cdp(ws);
  }

  call(method, params = {}) {
    return new Promise((resolve, reject) => {
      const id = ++this.nextId;
      this.pending.set(id, { resolve, reject });
      this.ws.send(JSON.stringify({ id, method, params }));
    });
  }

  async evaluate(expression) {
    const result = await this.call('Runtime.evaluate', { expression, returnByValue: true, awaitPromise: true });
    if (result.exceptionDetails) throw new Error(JSON.stringify(result.exceptionDetails));
    return result.result.value;
  }

  close() {
    this.ws.close();
  }
}

async function waitForPage(port, deadline) {
  while (Date.now() < deadline) {
    try {
      const response = await fetch(`http://127.0.0.1:${port}/json/list`);
      if (response.ok) {
        const targets = await response.json();
        const page = targets.find((target) => target.type === 'page' && target.url.includes('workbench.html'));
        if (page) return page;
      }
    } catch {}
    await new Promise((resolve) => setTimeout(resolve, 200));
  }
  throw new Error('Timed out waiting for the VS Code renderer');
}

function stopProcess(child) {
  if (!child.pid) return Promise.resolve();
  return new Promise((resolve) => {
    let done = false;
    const finish = () => {
      if (done) return;
      done = true;
      resolve();
    };
    child.once('exit', finish);
    try {
      if (process.platform === 'win32') {
        spawn('taskkill', ['/pid', String(child.pid), '/T', '/F'], { stdio: 'ignore' });
      } else {
        process.kill(-child.pid, 'SIGTERM');
      }
    } catch {
      try { child.kill('SIGTERM'); } catch {}
    }
    setTimeout(() => {
      try {
        if (process.platform !== 'win32') process.kill(-child.pid, 'SIGKILL');
        else child.kill('SIGKILL');
      } catch {}
      finish();
    }, 3000);
  });
}

async function main() {
  const codeBin = await findCodeBin();
  const sampleRel = arg('--sample') ?? SAMPLE;
  const outputRel = arg('--out') ?? OUTPUT;
  const samplePath = path.resolve(ROOT, sampleRel);
  const outputPath = path.resolve(ROOT, outputRel);
  const source = await fs.readFile(samplePath, 'utf8');
  const expectedLines = source.split('\n');
  if (expectedLines[expectedLines.length - 1] === '') expectedLines.pop();

  const tempParent = process.platform === 'win32' ? os.tmpdir() : '/tmp';
  const tempRoot = await fs.mkdtemp(path.join(tempParent, 'minecode-vscode-highlight-'));
  const profile = path.join(tempRoot, 'profile');
  const workspace = path.join(tempRoot, 'workspace');
  await fs.mkdir(workspace, { recursive: true });
  const targetSample = path.join(workspace, path.basename(samplePath));
  await fs.writeFile(targetSample, source);
  const grammarExtension = await pinnedGrammars();
  await prepareProfile(profile, grammarExtension);

  const port = await freePort();
  const logPath = path.join(tempRoot, 'vscode.log');
  const log = await fs.open(logPath, 'w');
  const child = spawn(codeBin, [
    '--user-data-dir', path.join(profile, 'user'),
    '--extensions-dir', path.join(profile, 'extensions'),
    `--remote-debugging-port=${port}`,
    '--skip-welcome',
    '--skip-release-notes',
    '--disable-workspace-trust',
    '--disable-gpu',
    '--new-window',
    targetSample,
  ], {
    cwd: workspace,
    detached: process.platform !== 'win32',
    stdio: ['ignore', log.fd, log.fd],
  });
  let cdp;
  let succeeded = false;
  try {
    const deadline = Date.now() + 90_000;
    const page = await waitForPage(port, deadline);
    cdp = await Cdp.connect(page.webSocketDebuggerUrl);

    // Make the window tall enough to virtualize every sample line at once.
    const height = Math.ceil((expectedLines.length + 16) * 22);
    await cdp.call('Emulation.setDeviceMetricsOverride', {
      width: 1800,
      height,
      deviceScaleFactor: 1,
      mobile: false,
    });
    await new Promise((resolve) => setTimeout(resolve, 500));
    let extracted = null;
    let lastDiagnostic = '';
    while (Date.now() < deadline) {
      const raw = await cdp.evaluate(EXTRACT);
      if (raw) {
        const value = JSON.parse(raw);
        const indices = new Set(value.lines.map((line) => line.index));
        const first = value.lines.find((line) => line.index === 0);
        const header = value.lines.find((line) => line.index === 1);
        const tokenized = first && first.runs.some(([text, color]) => text.includes('Built-in') && color === '#6A9955')
          && header && header.runs.length >= 4;
        const complete = expectedLines.every((_, index) => indices.has(index));
        const filesColored = expectedLines.every((line, index) => {
          if (!line.startsWith('file ')) return true;
          const rendered = value.lines.find((entry) => entry.index === index);
          return rendered && rendered.runs.length >= 4 && rendered.runs[0][0].startsWith('file') && rendered.runs[0][1] === '#C586C0';
        });
        if (tokenized && complete && filesColored) {
          // VS Code paints tokenized lines incrementally; let background
          // tokenization finish before reading the rendered spans.
          await new Promise((resolve) => setTimeout(resolve, 2000));
          const settled = JSON.parse(await cdp.evaluate(EXTRACT));
          const settledFiles = expectedLines.every((line, index) => {
            if (!line.startsWith('file ')) return true;
            const rendered = settled.lines.find((entry) => entry.index === index);
            return rendered && rendered.runs.length >= 4 && rendered.runs[0][0].startsWith('file') && rendered.runs[0][1] === '#C586C0';
          });
          if (settledFiles) {
            extracted = settled;
            break;
          }
        }
        const missing = [];
        for (let i = 0; i < expectedLines.length; i++) if (!indices.has(i)) missing.push(i);
        lastDiagnostic = JSON.stringify({ title: value.title, lineHeight: value.lineHeight, rendered: value.lines.length, maxIndex: Math.max(-1, ...indices), missing: missing.slice(0, 10), first: value.lines[0] });
      } else {
        lastDiagnostic = 'no .view-line elements';
      }
      await new Promise((resolve) => setTimeout(resolve, 250));
    }
    if (!extracted) throw new Error('Timed out waiting for fully rendered VS Code syntax tokens: ' + lastDiagnostic);

    const lines = [];
    for (let index = 0; index < expectedLines.length; index++) {
      const rendered = extracted.lines.find((line) => line.index === index);
      if (!rendered) throw new Error(`VS Code did not render line ${index + 1}`);
      const text = rendered.runs.map(([runText]) => runText).join('');
      if (text !== expectedLines[index]) {
        throw new Error(`Line ${index + 1} mismatch:\n  expected: ${JSON.stringify(expectedLines[index])}\n  rendered: ${JSON.stringify(text)}`);
      }
      lines.push({ runs: rendered.runs });
    }

    const snapshot = {
      theme: 'Dark+',
      grammars: 'pinned vscode/extensions + vendored zig/toml/yaml',
      lines,
    };
    let out = '{\n';
    out += `  "theme": ${JSON.stringify(snapshot.theme)},\n`;
    out += `  "grammars": ${JSON.stringify(snapshot.grammars)},\n`;
    out += '  "lines": [\n';
    lines.forEach((line, index) => {
      out += `    ${JSON.stringify(line)}${index + 1 < lines.length ? ',' : ''}\n`;
    });
    out += '  ]\n}\n';
    await fs.mkdir(path.dirname(outputPath), { recursive: true });
    await fs.writeFile(outputPath, out);
    succeeded = true;
    console.log(`Wrote ${path.relative(ROOT, outputPath)} (${lines.length} lines)`);
  } catch (error) {
    console.error(`Recording failed; temporary profile kept at ${tempRoot}`);
    console.error(await fs.readFile(logPath, 'utf8').catch(() => ''));
    throw error;
  } finally {
    if (cdp) cdp.close();
    await stopProcess(child);
    await log.close();
    if (succeeded && !flag('--keep-temp')) await fs.rm(tempRoot, { recursive: true, force: true });
  }
}

await main();
